import AVFoundation
import Vision
import VideoToolbox

#if os(iOS)
  import Flutter
  import UIKit
  import MobileCoreServices
#else
  import AppKit
  import FlutterMacOS
#endif

public class MobileScannerPlugin: NSObject, FlutterPlugin, FlutterStreamHandler, FlutterTexture, AVCaptureVideoDataOutputSampleBufferDelegate {
    
    let registry: FlutterTextureRegistry
    
    // Sink for publishing event changes
    var sink: FlutterEventSink!

    // Texture id of the camera preview
    var textureId: Int64!

    // Capture session of the camera
    var captureSession: AVCaptureSession?

    // The selected camera
    weak var device: AVCaptureDevice!

    // Image to be sent to the texture
    var latestBuffer: CVImageBuffer!

    // optional window to limit scan search
    var scanWindow: CGRect?

    /// Whether to return the input image with the barcode event.
    /// This is static to avoid accessing `self` in the `VNDetectBarcodesRequest` callback.
    private static var returnImage: Bool = false

    /// The dispatch queue that will process ``captureOutput(_:didOutput:from:)`` calls.
    ///
    /// This queue is user initiated because it is tied to an ``AVCaptureSession``.
    private let sampleBufferQueue = DispatchQueue(label: "com.juliansteenbakker.mobile_scanner.captureOutputQueue", qos: .userInitiated)

    /// The dispatch queue that calls ``AVCaptureSession/startRunning()`` and ``AVCaptureSession/stopRunning()``.
    ///
    /// This queue is user initiated because the user is waiting for the preview.
    /// iOS can starve background QoS work for many seconds when the system is busy (#1828),
    /// which keeps `start` from answering.
    private let sessionQueue = DispatchQueue(label: "com.juliansteenbakker.mobile_scanner.sessionQueue", qos: .userInitiated)

    var detectionSpeed: DetectionSpeed = DetectionSpeed.noDuplicates

    var timeoutSeconds: Double = 0

    var symbologies:[VNBarcodeSymbology] = []

    var position = AVCaptureDevice.Position.back
    
    var standardZoomFactor: CGFloat = 1

#if os(iOS)
    var interfaceOrientationObserver: NSObjectProtocol?

    /// The `AVCaptureDevice.RotationCoordinator` of the current camera, on iOS 17 and later.
    ///
    /// Typed as `Any?` because a stored property cannot be marked with `@available`.
    private var rotationCoordinator: Any?

    private var rotationAngleObservation: NSKeyValueObservation?

    private let deviceOrientationStreamHandler = DeviceOrientationStreamHandler()

    /// The size that was last reported to the Dart code, while the camera is started.
    private var reportedCameraSize: CGSize?
#endif

    /// Observer for the notification that the app is about to terminate.
    private var willTerminateObserver: NSObjectProtocol?

    /// Whether the app is terminating, and the engine is therefore being destroyed.
    ///
    /// Only read and written on the main thread.
    private var terminating = false

    /// Whether a frame notification is already queued on the main queue.
    ///
    /// Written from ``sampleBufferQueue`` and cleared on the main queue, so it is guarded by
    /// ``frameNotificationLock``.
    private var pendingFrameNotification = false

    private let frameNotificationLock = NSLock()

    private var stopped: Bool {
        return device == nil || captureSession == nil
    }

    private var paused: Bool {
        return stopped && textureId != nil
    }

    public static func register(with registrar: FlutterPluginRegistrar) {
#if os(iOS)
        let textures = registrar.textures()
        let messenger = registrar.messenger()
#else
        let textures = registrar.textures
        let messenger = registrar.messenger
#endif

        let instance = MobileScannerPlugin(textures)
        let method = FlutterMethodChannel(name:
                                            "dev.steenbakker.mobile_scanner/scanner/method", binaryMessenger: messenger)
        let event = FlutterEventChannel(name:
                                            "dev.steenbakker.mobile_scanner/scanner/event", binaryMessenger: messenger)

        registrar.addMethodCallDelegate(instance, channel: method)
        event.setStreamHandler(instance)

#if os(iOS)
        let orientationEvent = FlutterEventChannel(name:
                                            "dev.steenbakker.mobile_scanner/scanner/deviceOrientation", binaryMessenger: messenger)
        orientationEvent.setStreamHandler(instance.deviceOrientationStreamHandler)
#endif
    }
    
    init(_ registry: FlutterTextureRegistry) {
        self.registry = registry
        super.init()

#if os(iOS)
        let willTerminate = UIApplication.willTerminateNotification
#else
        let willTerminate = NSApplication.willTerminateNotification
#endif
        // Stop the camera as soon as the app starts terminating. The engine destroys its shell
        // during termination, after which any call into the texture registry dereferences
        // released memory, and the plugin has no way to observe that from the registry itself.
        willTerminateObserver = NotificationCenter.default.addObserver(
            forName: willTerminate, object: nil, queue: .main
        ) { [weak self] _ in
            self?.terminating = true
            self?.releaseCamera()
        }
    }

    deinit {
        if let willTerminateObserver {
            NotificationCenter.default.removeObserver(willTerminateObserver)
        }
    }

    public func detachFromEngine(for registrar: FlutterPluginRegistrar) {
        // Release the camera and texture when the engine detaches this plugin, so the capture
        // session cannot outlive the engine. Termination is covered by the observer above, but an
        // engine can also be destroyed while the app keeps running, for example in add-to-app.
        releaseCamera()
        releaseTexture()
    }
    
    public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        switch call.method {
        case "state":
            checkPermission(call, result)
        case "request":
            requestPermission(call, result)
        case "start":
            start(call, result)
        case "toggleTorch":
            toggleTorch(result)
        case "getSupportedLenses":
            getSupportedLenses(call, result)
        case "getBestCloseRangeScanningLens":
            getBestCloseRangeScanningLens(call, result)
        case "setScale":
            setScale(call, result)
        case "setFocus":
            setFocus(call, result)
        case "resetScale":
            resetScale(call, result)
        case "pause":
            pause(call, result)
        case "stop":
            stop(call, result)
        case "updateScanWindow":
            updateScanWindow(call, result)
        case "analyzeImage":
            analyzeImage(call, result)
        default:
            result(FlutterMethodNotImplemented)
        }
    }
    
    // FlutterStreamHandler
    public func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
        sink = events
        return nil
    }
    
    // FlutterStreamHandler
    public func onCancel(withArguments arguments: Any?) -> FlutterError? {
        sink = nil
        return nil
    }
    
    // FlutterTexture
    public func copyPixelBuffer() -> Unmanaged<CVPixelBuffer>? {
        guard let buffer = latestBuffer else {
            return nil
        }

        return Unmanaged<CVPixelBuffer>.passRetained(buffer)
    }
    
    /// Notifies the texture registry that a new frame is available.
    ///
    /// This is called from ``sampleBufferQueue``, while the Flutter engine is torn down on the
    /// main thread, so the notification is hopped to the main queue to serialize it against that
    /// teardown. `FlutterTextureRegistryRelay` holds its parent weakly, but the engine object
    /// outlives the shell that actually backs the registry, so the weak reference does not guard
    /// against a call that arrives during teardown.
    ///
    /// At most one notification is in flight at a time. The registry always reads the newest
    /// buffer, so queueing one block per captured frame would only pile up redundant work on a
    /// main thread that is already behind.
    private func notifyFrameAvailable(for frameTextureId: Int64) {
        frameNotificationLock.lock()
        if pendingFrameNotification {
            frameNotificationLock.unlock()

            return
        }
        pendingFrameNotification = true
        frameNotificationLock.unlock()

        DispatchQueue.main.async { [weak self] in
            guard let self else {
                return
            }

            self.frameNotificationLock.lock()
            self.pendingFrameNotification = false
            self.frameNotificationLock.unlock()

            // Drop the frame if the engine is going away, or if the texture was released or
            // replaced while this block was queued.
            guard !self.terminating, self.textureId == frameTextureId else {
                return
            }

            self.registry.textureFrameAvailable(frameTextureId)
#if os(iOS)
            // The interface orientation is not only sent on a rotation of the device,
            // because it also changes without one, for example when a foldable device is opened or closed.
            // It is sent before the size, because the Dart code swaps the width and height of the size with it.
            self.deviceOrientationStreamHandler.sendCurrentOrientation()
            self.reportCameraSizeIfChanged()
#endif
        }
    }

    var nextScanTime = 0.0
    var imagesCurrentlyBeingProcessed = false
    
    // Gets called when a new image is added to the buffer
    public func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        // Read the texture id once, because the main thread can release it at any time.
        guard let frameTextureId = textureId else {
            return
        }
        guard let imageBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            return
        }
        latestBuffer = imageBuffer
        notifyFrameAvailable(for: frameTextureId)

        let currentTime = Date().timeIntervalSince1970
        let eligibleForScan = currentTime > nextScanTime && !imagesCurrentlyBeingProcessed
        if ((detectionSpeed == DetectionSpeed.normal || detectionSpeed == DetectionSpeed.noDuplicates) && eligibleForScan || detectionSpeed == DetectionSpeed.unrestricted) {
            nextScanTime = currentTime + timeoutSeconds
            imagesCurrentlyBeingProcessed = true
            let bufferToProcess = latestBuffer
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let self = self else {
                    return
                }

                guard let buffer = bufferToProcess else {
                    self.imagesCurrentlyBeingProcessed = false
                    return
                }
                
                var cgImage: CGImage? = nil
                
                let status = VTCreateCGImageFromCVPixelBuffer(buffer, options: nil, imageOut: &cgImage)
                
                guard status == kCVReturnSuccess, let currentImage = cgImage else {
                    self.imagesCurrentlyBeingProcessed = false
                    return
                }
                
                let imageRequestHandler = VNImageRequestHandler(cgImage: currentImage)
                
                do {
                    let barcodeRequest: VNDetectBarcodesRequest = VNDetectBarcodesRequest(completionHandler: { [weak self] (request, error) in
                        self?.imagesCurrentlyBeingProcessed = false

                        if error != nil {
                            DispatchQueue.main.async {
                                guard let self, !self.stopped else {
                                    return
                                }

                                self.sink?(FlutterError(
                                    code: MobileScannerErrorCodes.BARCODE_ERROR,
                                    message: error?.localizedDescription, details: nil))
                            }
                            return
                        }

                        guard let results: [VNBarcodeObservation] = request.results as? [VNBarcodeObservation] else {
                            return
                        }

                        if results.isEmpty {
                            return
                        }

                        let barcodes: [VNBarcodeObservation] = results.compactMap({ barcode in
                            return barcode
                        })
                        
                        var bytes: FlutterStandardTypedData? = nil
                        
                        if MobileScannerPlugin.returnImage,
                           let imageBytes = currentImage.jpegData(compressionQuality: 0.8) {
                            bytes = FlutterStandardTypedData(bytes: imageBytes)
                        }

                        DispatchQueue.main.async {
                            // Drop barcodes from a scan that finished after the camera was paused or stopped.
                            guard let self, !self.stopped else {
                                return
                            }

#if os(iOS)
                            // Always report portrait-ized dimensions on iOS,
                            // matching the convention used in start().
                            // The Dart-side BarcodePainter flips these back
                            // when the device is in landscape orientation.
                            let imageSize = MobileScannerPlugin.portraitInterfaceSize(
                                ofFrame: CGSize(width: currentImage.width, height: currentImage.height))
                            let imageData: [String: Any?] = [
                                "bytes": bytes,
                                "width": Double(imageSize.width),
                                "height": Double(imageSize.height),
                            ]
#else
                            let imageData: [String: Any?] = [
                                "bytes": bytes,
                                "width": Double(currentImage.width),
                                "height": Double(currentImage.height),
                            ]
#endif

                            self.sink?([
                                "name": "barcode",
                                "image": imageData,
                                "data": barcodes.map({
                                    $0.toMap(
                                        imageWidth: currentImage.width,
                                        imageHeight: currentImage.height,
                                        scanWindow: self.scanWindow
                                    )
                                }),
                            ])
                        }
                    })

                    if self.symbologies.isEmpty == false {
                        // Add the symbologies the user wishes to support.
                        barcodeRequest.symbologies = self.symbologies
                    }

                    // Set the region of interest to match scanWindow
                    if let scanWindow = self.scanWindow {
                        barcodeRequest.regionOfInterest = scanWindow
                    }

                    try imageRequestHandler.perform([barcodeRequest])
                } catch let error {
                    imagesCurrentlyBeingProcessed = false
                    
                    DispatchQueue.main.async {
                        guard !self.stopped else {
                            return
                        }

                        self.sink?(FlutterError(
                            code: MobileScannerErrorCodes.BARCODE_ERROR,
                            message: error.localizedDescription, details: nil))
                    }
                }
            }
        }
    }
    
    func checkPermission(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
        if #available(iOS 12.0, macOS 10.14, *) {
            let status = AVCaptureDevice.authorizationStatus(for: .video)
            switch status {
            case .notDetermined:
                result(0)
            case .authorized:
                result(1)
            default:
                result(2)
            }
        } else {
            result(1)
        }
    }
    
    func requestPermission(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
        if #available(iOS 12.0, macOS 10.14, *) {
            AVCaptureDevice.requestAccess(for: .video, completionHandler: { result($0) })
        } else {
            result(0)
        }
    }

    func updateScanWindow(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
        let argReader = MapArgumentReader(call.arguments as? [String: Any])
        let scanWindowData: [CGFloat]? = argReader.floatArray(key: "rect")

        if (scanWindowData == nil) {
            scanWindow = nil
            result(nil)
            return
        }
        
        let left = scanWindowData![0]
        let top = scanWindowData![1]
        let right = scanWindowData![2]
        let bottom = scanWindowData![3]
        
        scanWindow = CGRect(
            x: left,                  // Normalized x-position (left)
            y: 1.0 - bottom,          // Flip Y-axis since Vision uses a different coordinate system
            width: right - left,      // Width (difference between right and left)
            height: bottom - top      // Height (difference between bottom and top)
        )
        
        result(nil)
    }

    private static func getVideoOrientation() -> AVCaptureVideoOrientation {
#if os(iOS)
        // Set video orientation to match interface orientation
        // This ensures the camera feed is correctly oriented
        if #available(iOS 13.0, *) {
            if let windowScene = MobileScannerPlugin.windowScene {
                let orientation = windowScene.interfaceOrientation
                switch orientation {
                case .portrait:
                    return .portrait
                case .portraitUpsideDown:
                    return .portraitUpsideDown
                case .landscapeLeft:
                    return .landscapeLeft
                case .landscapeRight:
                    return .landscapeRight
                default:
                    return .portrait
                }
            }
        }
        return .portrait
#else
        return .portrait
#endif
    }

    func start(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
        if (device != nil || captureSession != nil) {
            result(FlutterError(code: MobileScannerErrorCodes.ALREADY_STARTED_ERROR,
                                message: MobileScannerErrorCodes.ALREADY_STARTED_ERROR_MESSAGE,
                                details: nil))
            return
        }

        textureId = textureId ?? registry.register(self)
        captureSession = AVCaptureSession()

        let argReader = MapArgumentReader(call.arguments as? [String: Any])

        let torch:Bool = argReader.bool(key: "torch") ?? false
        let autoTorch:Bool = argReader.bool(key: "autoTorch") ?? false
        let facing:Int = argReader.int(key: "facing") ?? 1
        let lensType:Int = argReader.int(key: "lensType") ?? -1
        let speed:Int = argReader.int(key: "speed") ?? 0
        let timeoutMs:Int = argReader.int(key: "timeout") ?? 0
        let initialZoom: CGFloat? = {
            if let zoomValue = argReader.float(key: "initialZoom") {
                return CGFloat(zoomValue)
            } else {
                return nil
            }
        }()
        symbologies = argReader.toSymbology()
        MobileScannerPlugin.returnImage = argReader.bool(key: "returnImage") ?? false

        timeoutSeconds = Double(timeoutMs) / 1000.0
        detectionSpeed = DetectionSpeed(rawValue: speed)!

        // Set the camera to use. In macOS only a front camera is available.
#if os(iOS)
        position = facing == 0 ? AVCaptureDevice.Position.front : .back
#else
        position = AVCaptureDevice.Position.front
#endif

        // Open the camera device based on position and lens type
        device = MobileScannerCameraSelector.selectCamera(position: position, lensType: lensType)

        if (device == nil) {
            failStart(result, FlutterError(code: MobileScannerErrorCodes.NO_CAMERA_ERROR,
                                           message: MobileScannerErrorCodes.NO_CAMERA_ERROR_MESSAGE,
                                           details: nil))
            return
        }

        device.addObserver(self, forKeyPath: #keyPath(AVCaptureDevice.torchMode), options: .new, context: nil)
#if os(iOS)
        device.addObserver(self, forKeyPath: #keyPath(AVCaptureDevice.videoZoomFactor), options: [.new, .initial], context: nil)
#endif
        captureSession!.beginConfiguration()
        
        // Check the zoom factor at switching from ultra wide camera to wide camera.
        standardZoomFactor = 1
#if os(iOS)
        if #available(iOS 13.0, *) {
            for (index, actualDevice) in device.constituentDevices.enumerated() {
                if (actualDevice.deviceType != .builtInUltraWideCamera) {
                    if index > 0 && index <= device.virtualDeviceSwitchOverVideoZoomFactors.count {
                        standardZoomFactor = CGFloat(truncating: device.virtualDeviceSwitchOverVideoZoomFactors[index - 1])
                    }
                    break
                }
            }
        }
#endif

        // Add device input
        do {
            let input = try AVCaptureDeviceInput(device: device)
            
            if (!(captureSession!.canAddInput(input))) {
                // Commit the open configuration before releasing the camera,
                // because `stopRunning()` throws an `NSGenericException` inside it.
                captureSession!.commitConfiguration()
                failStart(result, FlutterError(
                    code: MobileScannerErrorCodes.CAMERA_ERROR,
                    message: MobileScannerErrorCodes.CAMERA_ERROR_CAPTURE_SESSION_INPUT_OCCUPIED_MESSAGE,
                    details: nil))
                return
            }
            
            captureSession!.addInput(input)
        } catch {
            captureSession!.commitConfiguration()
            failStart(result, FlutterError(
                code: MobileScannerErrorCodes.CAMERA_ERROR,
                message: error.localizedDescription, details: nil))
            return
        }
        captureSession!.sessionPreset = AVCaptureSession.Preset.high

        let videoOutput = AVCaptureVideoDataOutput()

        let format = getPreferredVideoFormat(videoOutput: videoOutput)
        videoOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: format]
        videoOutput.alwaysDiscardsLateVideoFrames = true
        videoOutput.setSampleBufferDelegate(self, queue: self.sampleBufferQueue)
        captureSession!.addOutput(videoOutput)
        let deviceVideoOrientation = MobileScannerPlugin.getVideoOrientation()

#if os(iOS)
        setupRotationCoordinator()
#endif

        if let connection = videoOutput.connections.first {
            applyVideoRotation(to: connection)

            if position == .front && connection.isVideoMirroringSupported {
                connection.isVideoMirrored = true
            }
        }

        captureSession!.commitConfiguration()

#if os(iOS)
        // Set up observer to update video orientation when interface orientation changes
        setupInterfaceOrientationObserver()
#endif

        let session = captureSession!
        sessionQueue.async {
            session.startRunning()

            DispatchQueue.main.async {
                let dimensions: CMVideoDimensions

                if let device = self.device {
                    dimensions = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription)
                } else {
                    dimensions = CMVideoDimensions()
                }

                // Always set the mode, since the device can keep it from an earlier start.
                self.setTorchMode(torch ? .on : autoTorch ? .auto : .off)
                
                if (initialZoom != nil) {
                    do {
                        try self.setScaleInternal(initialZoom!)
                    } catch {
                        // Do nothing.
                    }
                }
       
#if os(iOS)
                // The size of the frames is only derived from the format while no frame has arrived yet.
                // A later frame with another size is reported with an event.
                let frameSize = MobileScannerPlugin.portraitInterfaceSize(
                    ofFrame: self.latestFrameSize ?? self.rotatedFrameSize(for: dimensions))
                self.reportedCameraSize = frameSize
                let size = MobileScannerPlugin.sizeMap(frameSize)
#else
                let size = ["width": Double(dimensions.width), "height": Double(dimensions.height)]
#endif
                // Return the result on the main thread after the session starts.
                let answer: [String : Any?]

                if let device = self.device {
                    let cameraDirection: Int? = switch(device.position) {
                        case .back: 1
                        case .unspecified: nil
                        case .front: 0
                        @unknown default: nil
                    }
                    
                    answer = [
                        "textureId": self.textureId,
                        "size": size,
                        "currentTorchState": device.hasTorch ? device.torchMode.rawValue : -1,
                        "cameraDirection": cameraDirection,
                        "initialDeviceOrientation": deviceVideoOrientation.toOrientationString
                    ]
                } else {
                    answer = [
                        "textureId": self.textureId,
                        "size": size,
                        "currentTorchState": -1,
                    ]
                }

                result(answer)
            }
        }
    }

    /// Get the preferred video format for the given video output.
    private func getPreferredVideoFormat(videoOutput: AVCaptureVideoDataOutput) -> OSType {
        // Define preferred pixel formats in order of preference
        let preferredFormats: [OSType] = [
            kCVPixelFormatType_32BGRA,
            kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        ]
        
        // Get available formats and convert from NSNumber to OSType
        let availableFormats = videoOutput.availableVideoPixelFormatTypes
        let availablePixelFormats = availableFormats.compactMap { ($0 as NSNumber).uint32Value }
        
        // Find the first preferred format that is available
        for format in preferredFormats {
            if availablePixelFormats.contains(format) {
                return format
            }
        }
        
        if let firstAvailable = availablePixelFormats.first {
            return firstAvailable
        }
        
        // Ultimate fallback: use the original default format
        return kCVPixelFormatType_32BGRA
    }

    private func getSupportedLenses(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
        let argReader = MapArgumentReader(call.arguments as? [String: Any])
        let facing: AVCaptureDevice.Position? = switch argReader.int(key: "facing") {
        case 0?: .front
        case 1?: .back
        default: nil
        }
        result(MobileScannerCameraSelector.getSupportedLenses(facing: facing))
    }

    private func getBestCloseRangeScanningLens(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
        let argReader = MapArgumentReader(call.arguments as? [String: Any])
        let position: AVCaptureDevice.Position = switch argReader.int(key: "facing") {
        case 0?: .front
        default: .back
        }
        result(MobileScannerCameraSelector.getBestCloseRangeScanningLens(position: position))
    }

    /// Set the torch mode, if the device supports it.
    private func setTorchMode(_ mode: AVCaptureDevice.TorchMode) {
        guard let device = self.device else {
            return
        }

        if (!device.hasTorch || !device.isTorchModeSupported(mode) || device.torchMode == mode) {
            return
        }

        if #available(macOS 15.0, *) {
            if(mode != .off && !device.isTorchAvailable) {
                return
            }
        }

        do {
            try device.lockForConfiguration()
            device.torchMode = mode
            device.unlockForConfiguration()
        } catch(_) {
            // Do nothing.
        }
    }

    /// Sets the zoomScale.
    private func setScale(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
        let scale = call.arguments as? CGFloat
        if (scale == nil) {
            result(FlutterError(code: MobileScannerErrorCodes.GENERIC_ERROR,
                                message: MobileScannerErrorCodes.INVALID_ZOOM_SCALE_ERROR_MESSAGE,
                                details: "The invalid zoom scale was nil."))
            return
        }
        do {
            try setScaleInternal(scale!)
            result(nil)
        } catch MobileScannerError.zoomWhenStopped {
            result(FlutterError(code: MobileScannerErrorCodes.SET_SCALE_WHEN_STOPPED_ERROR,
                                message: MobileScannerErrorCodes.SET_SCALE_WHEN_STOPPED_ERROR_MESSAGE,
                                details: nil))
        } catch MobileScannerError.zoomError(let error) {
            result(FlutterError(code: MobileScannerErrorCodes.GENERIC_ERROR,
                                message: error.localizedDescription,
                                details: nil))
        } catch {
            result(FlutterError(code: MobileScannerErrorCodes.GENERIC_ERROR,
                                message: MobileScannerErrorCodes.GENERIC_ERROR_MESSAGE,
                                details: nil))
        }
    }

    /// Reset the zoomScale.
    private func resetScale(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
        do {
            try resetScaleInternal()
            result(nil)
        } catch MobileScannerError.zoomWhenStopped {
            result(FlutterError(code: MobileScannerErrorCodes.SET_SCALE_WHEN_STOPPED_ERROR,
                                message: MobileScannerErrorCodes.SET_SCALE_WHEN_STOPPED_ERROR_MESSAGE,
                                details: nil))
        } catch MobileScannerError.zoomError(let error) {
            result(FlutterError(code: MobileScannerErrorCodes.GENERIC_ERROR,
                                message: error.localizedDescription,
                                details: nil))
        } catch {
            result(FlutterError(code: MobileScannerErrorCodes.GENERIC_ERROR,
                                message: MobileScannerErrorCodes.GENERIC_ERROR_MESSAGE,
                                details: nil))
        }
    }

    /// Set the zoom factor of the camera
    func setScaleInternal(_ scale: CGFloat) throws {
        if (device == nil) {
            throw MobileScannerError.zoomWhenStopped
        }

        do {
#if os(iOS)
                try device.lockForConfiguration()
                // Limit to 1.0 scale
                device.videoZoomFactor = getSafeZoomFactor(scale: scale)

                device.unlockForConfiguration()
#endif
        } catch {
            throw MobileScannerError.zoomError(error)
        }

    }
    
    private func setFocus(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
        guard let args = call.arguments as? [String: Any],
                  let dx = args["dx"] as? CGFloat,
                  let dy = args["dy"] as? CGFloat else {
                result(FlutterError(code: MobileScannerErrorCodes.INVALID_FOCUS_POINT,
                                    message: MobileScannerErrorCodes.INVALID_FOCUS_POINT_MESSAGE,
                                    details: nil))
                return
            }
            let focusPoint = CGPoint(x: dx, y: dy)
        
        do {
            if (device == nil) {
                throw MobileScannerError.zoomWhenStopped
            }

    #if os(iOS)
                if device.isFocusPointOfInterestSupported {
                    do {
                        try device.lockForConfiguration()
                        device.focusPointOfInterest = focusPoint
                        device.focusMode = .autoFocus
                        device.unlockForConfiguration()
                    } catch {
                        throw MobileScannerError.zoomError(error)
                    }
                }
    #endif
        
            result(nil)
        } catch {
            result(FlutterError(code: MobileScannerErrorCodes.GENERIC_ERROR,
                                message: MobileScannerErrorCodes.GENERIC_ERROR_MESSAGE,
                                details: nil))
        }
    }

#if os(iOS)
    /// Set up observer for interface orientation changes
    private func setupInterfaceOrientationObserver() {
        if #available(iOS 13.0, *) {
            interfaceOrientationObserver = NotificationCenter.default.addObserver(
                forName: UIDevice.orientationDidChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.updateVideoRotation()
            }
        }
    }

    /// Remove interface orientation observer
    private func removeInterfaceOrientationObserver() {
        if let observer = interfaceOrientationObserver {
            NotificationCenter.default.removeObserver(observer)
            interfaceOrientationObserver = nil
        }
    }

    /// Update the video rotation of the running camera.
    private func updateVideoRotation() {
        for connection in videoDataOutput?.connections ?? [] {
            applyVideoRotation(to: connection)
        }
    }

    /// Report the size of the video frames to the Dart code, if it differs from the size that the Dart code has.
    ///
    /// The size is not fixed after the start of the camera,
    /// because the Dart code only swaps the width and height for the interface orientation,
    /// while the rotation of the frames also changes without a change of the interface orientation,
    /// for example when the display of a foldable device changes.
    private func reportCameraSizeIfChanged() {
        guard let frameSize = latestFrameSize, let reportedSize = reportedCameraSize else {
            return
        }

        let size = MobileScannerPlugin.portraitInterfaceSize(ofFrame: frameSize)

        if size == reportedSize {
            return
        }

        reportedCameraSize = size
        sink?(["name": "cameraSize", "data": MobileScannerPlugin.sizeMap(size)])
    }

    /// The size of the latest video frame.
    private var latestFrameSize: CGSize? {
        return latestBuffer.map { CGSize(width: CVPixelBufferGetWidth($0), height: CVPixelBufferGetHeight($0)) }
    }

    private static func sizeMap(_ size: CGSize) -> [String: Double] {
        return ["width": Double(size.width), "height": Double(size.height)]
    }

    /// Create the rotation coordinator for the current camera, and follow its rotation angle.
    private func setupRotationCoordinator() {
        guard #available(iOS 17.0, *), let device = device, let layer = MobileScannerPlugin.flutterViewLayer else {
            return
        }

        let coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: layer)
        rotationCoordinator = coordinator
        rotationAngleObservation = coordinator.observe(\.videoRotationAngleForHorizonLevelPreview) { [weak self] _, _ in
            DispatchQueue.main.async {
                self?.updateVideoRotation()
            }
        }
    }

    private func removeRotationCoordinator() {
        rotationAngleObservation = nil
        rotationCoordinator = nil
    }

    @available(iOS 13.0, *)
    private static var windowScene: UIWindowScene? {
        return UIApplication.shared.connectedScenes.first as? UIWindowScene
    }

    /// The layer of the view that displays the Flutter texture of the camera preview.
    @available(iOS 13.0, *)
    private static var flutterViewLayer: CALayer? {
        let windows = windowScene?.windows
        let window = windows?.first(where: { $0.isKeyWindow }) ?? windows?.first
        return window?.rootViewController?.view.layer
    }

    private var videoDataOutput: AVCaptureVideoDataOutput? {
        return captureSession?.outputs.compactMap({ $0 as? AVCaptureVideoDataOutput }).first
    }

    /// The size of the video frames for the given format dimensions, after the rotation of the connection.
    private func rotatedFrameSize(for dimensions: CMVideoDimensions) -> CGSize {
        let connection = videoDataOutput?.connections.first
        let isQuarterTurn: Bool

        if #available(iOS 17.0, *), let angle = connection?.videoRotationAngle {
            isQuarterTurn = angle == 90 || angle == 270
        } else {
            let orientation = connection?.videoOrientation ?? .portrait
            isQuarterTurn = orientation == .portrait || orientation == .portraitUpsideDown
        }

        // The dimensions of a camera format are in landscape.
        let width = CGFloat(dimensions.width)
        let height = CGFloat(dimensions.height)
        return isQuarterTurn ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
    }

    /// The size that the Dart code expects for video frames of the given size.
    ///
    /// The Dart code expects the size while the interface is in portrait,
    /// and swaps the width and height itself while the interface is in landscape.
    ///
    /// The frames are not assumed to be tall in portrait,
    /// because they are wide on a display where the camera is upright without a quarter turn,
    /// for example on the inner display of iPhone Duo.
    private static func portraitInterfaceSize(ofFrame size: CGSize) -> CGSize {
        let orientation = getVideoOrientation()
        let interfaceIsLandscape = orientation == .landscapeLeft || orientation == .landscapeRight
        return interfaceIsLandscape ? CGSize(width: size.height, height: size.width) : size
    }
#endif

    /// Rotate the video frames of the connection, so that the preview is upright.
    private func applyVideoRotation(to connection: AVCaptureConnection) {
#if os(iOS)
        // A fixed mapping from the interface orientation is not used on iOS 17 and later,
        // because the rotation that makes a camera upright differs between cameras and displays.
        if #available(iOS 17.0, *), let coordinator = rotationCoordinator as? AVCaptureDevice.RotationCoordinator {
            let angle = coordinator.videoRotationAngleForHorizonLevelPreview

            if connection.isVideoRotationAngleSupported(angle) {
                connection.videoRotationAngle = angle
                return
            }
        }
#endif

        if connection.isVideoOrientationSupported {
            connection.videoOrientation = MobileScannerPlugin.getVideoOrientation()
        }
    }

    /// Reset the zoom factor of the camera
    func resetScaleInternal() throws {
        if (device == nil) {
            throw MobileScannerError.zoomWhenStopped
        }

        do {
#if os(iOS)
                try device.lockForConfiguration()
                device.videoZoomFactor = standardZoomFactor
                device.unlockForConfiguration()
#endif
        } catch {
            throw MobileScannerError.zoomError(error)
        }
    }
    
    func getSafeZoomFactor(scale: CGFloat) -> CGFloat {
        var scaleToUse = scale
#if os(iOS)
        var actualScale = (scale * 4) + 1
        
        // Set a maximum zoom limit of 5x
        actualScale = min(5.0, actualScale)
        
        // Ensure it does not exceed the camera's max zoom capability
        scaleToUse = min(device.activeFormat.videoMaxZoomFactor, actualScale)
#endif
        return scaleToUse
    }
    
    func getScaleFromZoomFactor(actualScale: CGFloat) -> CGFloat {
        return (actualScale - 1) / 4
    }

    private func toggleTorch(_ result: @escaping FlutterResult) {
        guard let device = self.device else {
            result(nil)
            return
        }
        
        if (!device.hasTorch) {
            result(nil)
            return
        }
        
        if #available(macOS 15.0, *) {
            if(!device.isTorchAvailable) {
                result(nil)
                return
            }
        }
        
        var newTorchMode: AVCaptureDevice.TorchMode = device.torchMode
        
        switch(device.torchMode) {
        case AVCaptureDevice.TorchMode.auto:
            if #available(macOS 10.15, *) {
                newTorchMode = device.isTorchActive ? AVCaptureDevice.TorchMode.off : AVCaptureDevice.TorchMode.on
            }
            break;
        case AVCaptureDevice.TorchMode.off:
            newTorchMode = AVCaptureDevice.TorchMode.on
            break;
        case AVCaptureDevice.TorchMode.on:
            newTorchMode = AVCaptureDevice.TorchMode.off
            break;
        default:
            result(nil)
            return;
        }
        
        if (!device.isTorchModeSupported(newTorchMode) || device.torchMode == newTorchMode) {
            result(nil)
            return;
        }

        do {
            try device.lockForConfiguration()
            device.torchMode = newTorchMode
            device.unlockForConfiguration()
        } catch(_) {
            // Do nothing.
        }

        result(nil)
    }

    func pause(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
        let force = (call.arguments as? Bool) ?? false
        if (!force) {
            if (paused || stopped) {
                afterPendingStop {
                    result(nil)
                }

                return
            }
        }

        releaseCamera {
            result(nil)
        }
    }

    func stop(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
        let force = (call.arguments as? Bool) ?? false
        if (!paused && stopped && !force) {
            afterPendingStop {
                result(nil)
            }

            return
        }
        releaseCamera {
            result(nil)
        }
        releaseTexture()
    }

    /// Release the camera of a start that failed after creating the session, then report the error.
    ///
    /// Otherwise `device` and `captureSession` stay set, and every later start fails
    /// with ``MobileScannerErrorCodes/ALREADY_STARTED_ERROR`` until the app restarts.
    private func failStart(_ result: @escaping FlutterResult, _ error: FlutterError) {
        releaseCamera {
            result(error)
        }
    }

    /// Release the camera and stop the capture session.
    ///
    /// `stopRunning()` blocks until the session has stopped, which can take seconds,
    /// so it runs on ``sessionQueue`` instead of the main thread.
    /// `completion` is called on the main thread once the session has stopped,
    /// so that the camera is free for the next user when the caller answers.
    private func releaseCamera(completion: (() -> Void)? = nil) {
#if os(iOS)
        removeInterfaceOrientationObserver()
        removeRotationCoordinator()
        reportedCameraSize = nil
#endif

        let session = captureSession
        // Clear the session right away, so the plugin reads as stopped.
        captureSession = nil

        if let session {
            // Stop delivering frames right away, as the session keeps running until it has stopped.
            for case let output as AVCaptureVideoDataOutput in session.outputs {
                output.setSampleBufferDelegate(nil, queue: nil)
            }
        }

        if let device = device {
            device.removeObserver(self, forKeyPath: #keyPath(AVCaptureDevice.torchMode))
#if os(iOS)
            device.removeObserver(self, forKeyPath: #keyPath(AVCaptureDevice.videoZoomFactor))
#endif
            self.device = nil
        }
        latestBuffer = nil
        // A frame callback that was already running can still set the buffer, so clear it again after it.
        sampleBufferQueue.async { [weak self] in
            self?.latestBuffer = nil
        }

        guard let session else {
            if let completion {
                afterPendingStop(completion)
            }

            return
        }

        let stopSession = {
            session.stopRunning()
            for input in session.inputs {
                session.removeInput(input)
            }
            for output in session.outputs {
                session.removeOutput(output)
            }
        }

        // `sessionQueue` is serial, so a later `start()` only starts its session after this one stopped.
        sessionQueue.async {
            stopSession()

            if let completion {
                DispatchQueue.main.async(execute: completion)
            }
        }
    }

    /// Call `completion` on the main thread once a stop that is already queued on ``sessionQueue`` has run.
    private func afterPendingStop(_ completion: @escaping () -> Void) {
        sessionQueue.async {
            DispatchQueue.main.async(execute: completion)
        }
    }

    private func releaseTexture() {
        if (textureId == nil) {
            return
        }

        registry.unregisterTexture(textureId)
        textureId = nil
    }

    func analyzeImage(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
        // The iOS Simulator cannot use some of the GPU features that are required for the Vision API.
        // Thus analyzing images is not supported on the iOS Simulator.
        //
        // See https://forums.developer.apple.com/forums/thread/696714
#if os(iOS) && targetEnvironment(simulator)
        result(FlutterError(
            code: MobileScannerErrorCodes.UNSUPPORTED_OPERATION_ERROR,
            message: MobileScannerErrorCodes.ANALYZE_IMAGE_IOS_SIMULATOR_NOT_SUPPORTED_ERROR_MESSAGE,
            details: nil
        ))
        return
#else
        let argReader = MapArgumentReader(call.arguments as? [String: Any])
        let symbologies:[VNBarcodeSymbology] = argReader.toSymbology()

        guard let filePath: String = argReader.string(key: "filePath") else {
            result(nil)
            return
        }

        let fileUrl = URL(fileURLWithPath: filePath)

        guard let ciImage = CIImage(contentsOf: fileUrl) else {
            result(FlutterError(
                code: MobileScannerErrorCodes.BARCODE_ERROR,
                message: MobileScannerErrorCodes.ANALYZE_IMAGE_NO_VALID_IMAGE_ERROR_MESSAGE,
                details: nil
            ))
            return
        }

        let imageRequestHandler = VNImageRequestHandler(ciImage: ciImage, orientation: CGImagePropertyOrientation.up, options: [:])

        do {
            let barcodeRequest: VNDetectBarcodesRequest = VNDetectBarcodesRequest(
                completionHandler: { [] (request, error) in

                if error != nil {
                    DispatchQueue.main.async {
                        result(FlutterError(
                            code: MobileScannerErrorCodes.BARCODE_ERROR,
                            message: error?.localizedDescription, details: nil))
                    }
                    return
                }

                guard let barcodes: [VNBarcodeObservation] = request.results as? [VNBarcodeObservation] else {
                    DispatchQueue.main.async {
                        result([
                            "name": "barcode",
                            "data": [],
                        ])
                    }
                    return
                }

                if barcodes.isEmpty {
                    DispatchQueue.main.async {
                        result([
                            "name": "barcode",
                            "data": [],
                        ])
                    }
                    return
                }
                    
                DispatchQueue.main.async {
                    result([
                        "name": "barcode",
                        "data": barcodes.map({ $0.toMap(imageWidth: Int(ciImage.extent.width), imageHeight: Int(ciImage.extent.height), scanWindow: self.scanWindow) }),
                    ])
                }
            })

            if !symbologies.isEmpty {
                // Add the symbologies the user wishes to support.
                barcodeRequest.symbologies = symbologies
            }

            try imageRequestHandler.perform([barcodeRequest])
        } catch let error {
            DispatchQueue.main.async {
                result(FlutterError(
                    code: MobileScannerErrorCodes.BARCODE_ERROR,
                    message: error.localizedDescription, details: nil))
            }
        }
#endif
    }

    // Observer for torch state
    public override func observeValue(forKeyPath keyPath: String?, of object: Any?, change: [NSKeyValueChangeKey : Any]?, context: UnsafeMutableRawPointer?) {
        switch keyPath {
        case #keyPath(AVCaptureDevice.torchMode):
            // Off = 0, On = 1, Auto = 2
            let state = change?[.newKey] as? Int
            let event: [String: Any?] = ["name": "torchState", "data": state]
            sink?(event)
#if os(iOS)
        case #keyPath(AVCaptureDevice.videoZoomFactor):
            if let zoomScale = change?[.newKey] as? CGFloat,
               object is AVCaptureDevice {
                
                let scale = getScaleFromZoomFactor(actualScale: zoomScale)

                let event: [String: Any?] = ["name": "zoomScaleState", "data":scale]
                sink?(event)
            }
#endif
        default:
            break
        }
    }
}

class MapArgumentReader {
    let args: [String: Any]?

    init(_ args: [String: Any]?) {
        self.args = args
    }

    func string(key: String) -> String? {
        return args?[key] as? String
    }

    func int(key: String) -> Int? {
        return (args?[key] as? NSNumber)?.intValue
    }
    
    func float(key: String) -> Float? {
        return (args?[key] as? NSNumber)?.floatValue
    }

    func bool(key: String) -> Bool? {
        return (args?[key] as? NSNumber)?.boolValue
    }

    func stringArray(key: String) -> [String]? {
        return args?[key] as? [String]
    }

    func toSymbology() -> [VNBarcodeSymbology] {
        guard let syms:[Int] = args?["formats"] as? [Int] else {
            return []
        }
        if(syms.contains(0)){
            return []
        }
        var barcodeFormats:[VNBarcodeSymbology] = []
        syms.forEach { id in
            if let bc: VNBarcodeSymbology = VNBarcodeSymbology.fromInt(id) {
                barcodeFormats.append(bc)
            }
        }
        return barcodeFormats
    }

    func floatArray(key: String) -> [CGFloat]? {
        return args?[key] as? [CGFloat]
    }

}

extension CGImage {
    public func jpegData(compressionQuality: CGFloat) -> Data? {
        let mutableData = CFDataCreateMutable(nil, 0)

        let formatHint: CFString
        
        if #available(iOS 14.0, macOS 11.0, *) {
            formatHint = UTType.jpeg.identifier as CFString
        } else {
            formatHint = kUTTypeJPEG
        }

        guard let destination = CGImageDestinationCreateWithData(mutableData!, formatHint, 1, nil) else {
            return nil
        }

        let options: NSDictionary = [
            kCGImageDestinationLossyCompressionQuality: compressionQuality,
        ]

        CGImageDestinationAddImage(destination, self, options)

        if !CGImageDestinationFinalize(destination) {
            return nil
        }

        return mutableData as Data?
    }
}

extension VNBarcodeObservation {
    private func distanceBetween(_ p1: CGPoint, _ p2: CGPoint) -> CGFloat {
        return sqrt(pow(p1.x - p2.x, 2) + pow(p1.y - p2.y, 2))
    }
    
    /// Map this `VNBarcodeObservation` to a dictionary.
    ///
    /// The `imageWidth` and `imageHeight` indicate the width and height of the input image that contains this observation.
    public func toMap(imageWidth: Int, imageHeight: Int, scanWindow: CGRect?) -> [String: Any?] {

        // Calculate adjusted points based on whether scanWindow is set
        let adjustedTopLeft: CGPoint
        let adjustedTopRight: CGPoint
        let adjustedBottomRight: CGPoint
        let adjustedBottomLeft: CGPoint

        if let scanWindow = scanWindow {
            // When a scanWindow is set, adjust the barcode coordinates to the full image
            func adjustPoint(_ point: CGPoint) -> CGPoint {
                let x = scanWindow.minX + point.x * scanWindow.width
                let y = scanWindow.minY + point.y * scanWindow.height
                return CGPoint(x: x, y: y)
            }

            adjustedTopLeft = adjustPoint(topLeft)
            adjustedTopRight = adjustPoint(topRight)
            adjustedBottomRight = adjustPoint(bottomRight)
            adjustedBottomLeft = adjustPoint(bottomLeft)
        } else {
            // If no scanWindow, use original points (already normalized to the full image)
            adjustedTopLeft = topLeft
            adjustedTopRight = topRight
            adjustedBottomRight = bottomRight
            adjustedBottomLeft = bottomLeft
        }

        // Convert adjusted points from normalized coordinates to image pixel coordinates
        let topLeftX = adjustedTopLeft.x * CGFloat(imageWidth)
        let topRightX = adjustedTopRight.x * CGFloat(imageWidth)
        let bottomRightX = adjustedBottomRight.x * CGFloat(imageWidth)
        let bottomLeftX = adjustedBottomLeft.x * CGFloat(imageWidth)
        let topLeftY = (1 - adjustedTopLeft.y) * CGFloat(imageHeight)
        let topRightY = (1 - adjustedTopRight.y) * CGFloat(imageHeight)
        let bottomRightY = (1 - adjustedBottomRight.y) * CGFloat(imageHeight)
        let bottomLeftY = (1 - adjustedBottomLeft.y) * CGFloat(imageHeight)

        // Calculate the width and height of the barcode based on adjusted coordinates
        let width = distanceBetween(adjustedTopLeft, adjustedTopRight) * CGFloat(imageWidth)
        let height = distanceBetween(adjustedTopLeft, adjustedBottomLeft) * CGFloat(imageHeight)
        var rawBytes: FlutterStandardTypedData? = nil
        var rawPayloadData: FlutterStandardTypedData? = nil
        var displayValue: String? = payloadStringValue

        // QR codes: parse the error-corrected payload bit stream directly.
        // This correctly recovers the original bytes from Byte-mode segments,
        // including non-ASCII content such as UTF-8 encoded text.
        if let qrDescriptor = barcodeDescriptor as? CIQRCodeDescriptor,
           let parsed = BarcodePayloadParser.parseQRPayload(from: qrDescriptor) {
            rawBytes = FlutterStandardTypedData(bytes: parsed)
            if let utf8String = String(data: parsed, encoding: .utf8) {
                displayValue = utf8String
            }
        }

        // Aztec, DataMatrix, PDF417, and linear formats: use the ISO-Latin-1
        // round-trip. Apple Vision decodes raw payload bytes as Latin-1
        // characters in payloadStringValue, so re-encoding back to Latin-1
        // recovers the original bytes for values in the range 0x00–0x7F and
        // 0xA0–0xFF. Bytes in 0x80–0x9F are not recoverable this way. see
        // README for the full platform limitation note.
        if rawBytes == nil, let string = payloadStringValue {
            if let data = string.data(using: .isoLatin1) {
                rawBytes = FlutterStandardTypedData(bytes: data)
                if let utf8String = String(data: data, encoding: .utf8) {
                    displayValue = utf8String
                }
            }
        }

        if #available(iOS 17.0, macOS 14.0, *) {
            if let payloadData = payloadData {
                rawPayloadData = FlutterStandardTypedData(bytes: payloadData)
            }
        }

        // Detect barcode type from payload string value using heuristics
        let barcodeType = payloadStringValue?.detectBarcodeType()

        // On macOS, the front camera image is horizontally mirrored relative to
        // Vision's coordinate labels, so topLeft/topRight (and bottomLeft/bottomRight)
        // are swapped in screen space. Swap them here so that corners[0]→corners[1]
        // points left-to-right in screen space, which is required for correct
        // overlay text angle calculation.
#if os(macOS)
        let corners: [[String: CGFloat]] = [
            ["x": topRightX, "y": topRightY],
            ["x": topLeftX, "y": topLeftY],
            ["x": bottomLeftX, "y": bottomLeftY],
            ["x": bottomRightX, "y": bottomRightY],
        ]
#else
        let corners: [[String: CGFloat]] = [
            ["x": topLeftX, "y": topLeftY],
            ["x": topRightX, "y": topRightY],
            ["x": bottomRightX, "y": bottomRightY],
            ["x": bottomLeftX, "y": bottomLeftY],
        ]
#endif
        let data = [
            // Clockwise, starting from the top-left corner.
            "corners": corners,
            "format": symbology.toInt ?? -1,
            "rawBytes": rawBytes,
            "rawPayloadData": rawPayloadData,
            "rawValue": payloadStringValue,
            "displayValue": displayValue,
            "size": [
                "width": width,
                "height": height,
            ],
            "type": barcodeType,
        ] as [String : Any?]
        return data
    }
}

extension VNBarcodeSymbology {
    static func fromInt(_ mapValue:Int) -> VNBarcodeSymbology? {
        if #available(iOS 15.0, macOS 12.0, *) {
            switch(mapValue){
            case 8:
                return VNBarcodeSymbology.codabar
            case 32768:
                return VNBarcodeSymbology.gs1DataBar
            case 65536:
                return VNBarcodeSymbology.gs1DataBarExpanded
            case 131072:
                return VNBarcodeSymbology.gs1DataBarLimited
            default:
                break
            }
        }
        switch(mapValue){
        case 1:
            return VNBarcodeSymbology.code128
        case 2:
            return VNBarcodeSymbology.code39
        case 4:
            return VNBarcodeSymbology.code93
        case 16:
            return VNBarcodeSymbology.dataMatrix
        case 32:
            return VNBarcodeSymbology.ean13
        case 64:
            return VNBarcodeSymbology.ean8
        case 126:
            return VNBarcodeSymbology.i2of5
        case 127:
            return VNBarcodeSymbology.i2of5Checksum
        case 128:
            return VNBarcodeSymbology.itf14
        case 256:
            return VNBarcodeSymbology.qr
        case 1024:
            return VNBarcodeSymbology.upce
        case 2048:
            return VNBarcodeSymbology.pdf417
        case 4096:
            return VNBarcodeSymbology.aztec
        default:
            return nil
        }
    }

    var toInt: Int? {
        if #available(iOS 15.0, macOS 12.0, *) {
            switch(self){
            case VNBarcodeSymbology.codabar:
                return 8
            case VNBarcodeSymbology.gs1DataBar:
                return 32768
            case VNBarcodeSymbology.gs1DataBarExpanded:
                return 65536
            case VNBarcodeSymbology.gs1DataBarLimited:
                return 131072
            default:
                break
            }
        }
        switch(self){
        case VNBarcodeSymbology.code128:
            return 1
        case VNBarcodeSymbology.code39:
            return 2
        case VNBarcodeSymbology.code93:
            return 4
        case VNBarcodeSymbology.dataMatrix:
            return 16
        case VNBarcodeSymbology.ean13:
            return 32
        case VNBarcodeSymbology.ean8:
            return 64
        case VNBarcodeSymbology.i2of5:
            return 126
        case VNBarcodeSymbology.i2of5Checksum:
            return 127
        case VNBarcodeSymbology.itf14:
            return 128
        case VNBarcodeSymbology.qr:
            return 256
        case VNBarcodeSymbology.upce:
            return 1024
        case VNBarcodeSymbology.pdf417:
            return 2048
        case VNBarcodeSymbology.aztec:
            return 4096
        default:
            return -1
        }
    }
}

extension AVCaptureVideoOrientation {
    var toOrientationString: String {
        switch self {
        case .portrait:
            return "PORTRAIT_UP"
        case .portraitUpsideDown:
            return "PORTRAIT_DOWN"
        case .landscapeLeft:
            return "LANDSCAPE_LEFT"
        case .landscapeRight:
            return "LANDSCAPE_RIGHT"
        default:
            return "PORTRAIT_UP"
        }
    }
}

#if os(iOS)
extension UIDeviceOrientation {
    var toOrientationString: String {
        switch self {
        case .portrait:
            return "PORTRAIT_UP"
        case .portraitUpsideDown:
            return "PORTRAIT_DOWN"
        case .landscapeLeft:
            return "LANDSCAPE_LEFT"
        case .landscapeRight:
            return "LANDSCAPE_RIGHT"
        case .faceUp:
            return "PORTRAIT_UP"
        case .faceDown:
            return "PORTRAIT_DOWN"
        default:
            return "PORTRAIT_UP"
        }
    }
    
    /// Converts UIDeviceOrientation to correct VideoOrientation
    var videoOrientation: AVCaptureVideoOrientation {
        switch self {
        case .portrait:
            return .portrait
        case .landscapeLeft:
            return .landscapeRight
        case .landscapeRight:
            return .landscapeLeft
        case .portraitUpsideDown:
            return .portraitUpsideDown
        default:
            return .portrait
        }
    }
}
#endif
