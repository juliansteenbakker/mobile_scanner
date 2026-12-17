package dev.steenbakker.mobile_scanner

import android.app.Activity
import android.content.Context
import android.graphics.Bitmap
import android.graphics.Rect
import android.hardware.SensorManager
import android.media.Image
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.util.Log
import android.util.Size
import android.view.Surface
import androidx.annotation.VisibleForTesting
import androidx.camera.camera2.Camera2Config
import androidx.camera.core.Camera
import androidx.camera.core.CameraSelector
import androidx.camera.core.CameraState
import androidx.camera.core.CameraXConfig
import androidx.camera.core.ExperimentalGetImage
import androidx.camera.core.ExperimentalLensFacing
import androidx.camera.core.FocusMeteringAction
import androidx.camera.core.ImageAnalysis
import androidx.camera.core.ImageAnalysis.OUTPUT_IMAGE_FORMAT_YUV_420_888
import androidx.camera.core.ImageProxy
import androidx.camera.core.MeteringPoint
import androidx.camera.core.MeteringPointFactory
import androidx.camera.core.Preview
import androidx.camera.core.SurfaceOrientedMeteringPointFactory
import androidx.camera.core.SurfaceRequest
import androidx.camera.core.TorchState
import androidx.camera.core.resolutionselector.ResolutionSelector
import androidx.camera.core.resolutionselector.ResolutionStrategy
import androidx.camera.lifecycle.ExperimentalCameraProviderConfiguration
import androidx.camera.lifecycle.ProcessCameraProvider
import androidx.core.content.ContextCompat
import androidx.lifecycle.LifecycleOwner
import com.google.common.util.concurrent.ListenableFuture
import com.google.mlkit.vision.barcode.BarcodeScanner
import com.google.mlkit.vision.barcode.BarcodeScannerOptions
import com.google.mlkit.vision.barcode.BarcodeScanning
import com.google.mlkit.vision.barcode.common.Barcode
import com.google.mlkit.vision.common.InputImage
import dev.steenbakker.mobile_scanner.objects.DetectionSpeed
import dev.steenbakker.mobile_scanner.objects.MobileScannerErrorCodes
import dev.steenbakker.mobile_scanner.objects.MobileScannerStartParameters
import dev.steenbakker.mobile_scanner.utils.invertBitmapColors
import dev.steenbakker.mobile_scanner.utils.rotateBitmap
import dev.steenbakker.mobile_scanner.utils.serialize
import io.flutter.view.TextureRegistry
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import java.io.ByteArrayOutputStream
import java.io.IOException
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.math.roundToInt

class MobileScanner(
    private val activity: Activity,
    private val textureRegistry: TextureRegistry,
    private val mobileScannerCallback: MobileScannerCallback,
    private val mobileScannerErrorCallback: MobileScannerErrorCallback,
    private val deviceOrientationListener: DeviceOrientationListener,
    private val barcodeScannerFactory: (options: BarcodeScannerOptions?) -> BarcodeScanner = ::defaultBarcodeScannerFactory,
    private val inputImageFactory: (image: Image, rotationDegrees: Int) -> InputImage = InputImage::fromMediaImage,
    private val cameraProviderFactory: (context: Context) -> ListenableFuture<ProcessCameraProvider> = { ProcessCameraProvider.getInstance(it) },
) {

    init {
        configureCameraProcessProvider()
    }

    /// Internal variables
    private var cameraProvider: ProcessCameraProvider? = null
    @VisibleForTesting
    internal var camera: Camera? = null
    private var cameraSelector: CameraSelector? = null
    @VisibleForTesting
    internal var preview: Preview? = null
    @VisibleForTesting
    internal var surfaceProducer: TextureRegistry.SurfaceProducer? = null
    @VisibleForTesting
    internal var scanner: BarcodeScanner? = null
    private var lastScanned: List<String?>? = null
    private var scannerTimeout = false
    private var imageAnalysis: ImageAnalysis? = null
    private var analysisExecutor = Executors.newSingleThreadExecutor()
    private var autoTorch: AutoTorch? = null
    private var torchStateCallback: TorchStateCallback? = null

    /// Configurable variables
    var scanWindow: List<Float>? = null
    private var invertImage: Boolean = false
    private var detectionSpeed: DetectionSpeed = DetectionSpeed.NO_DUPLICATES
    private var detectionTimeout: Long = 250
    private var returnImage = false
    private var isPaused = false

    // Bumped by every start and release, so a start whose camera provider arrives after a stop,
    // a dispose or a newer start can tell that it was cancelled.
    private var startGeneration = 0

    // Whether a start is waiting for the camera provider.
    private var isStartPending = false

    companion object {
        // Configure the `ProcessCameraProvider` to only log errors.
        // This prevents the informational log spam from CameraX.
        @androidx.annotation.OptIn(ExperimentalCameraProviderConfiguration::class)
        private fun configureCameraProcessProvider() {
            try {
                val config = CameraXConfig.Builder.fromConfig(Camera2Config.defaultConfig()).apply {
                    setMinimumLoggingLevel(Log.ERROR)
                }
                ProcessCameraProvider.configureInstance(config.build())
            } catch (_: IllegalStateException) {
                // The ProcessCameraProvider was already configured.
                // Do nothing.
            }
        }

        /**
         * Create a barcode scanner from the given options.
         */
        fun defaultBarcodeScannerFactory(options: BarcodeScannerOptions?) : BarcodeScanner {
            return if (options == null) BarcodeScanning.getClient() else BarcodeScanning.getClient(options)
        }
    }

    /**
     * callback for the camera. Every frame is passed through this function.
     */
    val captureOutput = ImageAnalysis.Analyzer { imageProxy ->
        @androidx.annotation.OptIn(ExperimentalGetImage::class)
        val mediaImage = imageProxy.image
        if (mediaImage == null) {
            imageProxy.close()
            return@Analyzer
        }

        if (detectionSpeed == DetectionSpeed.NORMAL && scannerTimeout) {
            imageProxy.close()
            return@Analyzer
        } else if (detectionSpeed == DetectionSpeed.NORMAL) {
            scannerTimeout = true
            Handler(Looper.getMainLooper()).postDelayed({
                scannerTimeout = false
            }, detectionTimeout)
        }

        // Create InputImage directly from ImageProxy for better performance
        // Only convert to Bitmap if we need to invert colors
        var invertedBitmap: Bitmap? = null

        // CameraX will not deliver the next frame until this ImageProxy is
        // closed. Every exit path below, synchronous or asynchronous, must
        // release it exactly once, otherwise barcode analysis stalls while
        // the preview keeps running.
        val frameReleased = AtomicBoolean(false)
        fun releaseFrame() {
            if (!frameReleased.compareAndSet(false, true)) return
            invertedBitmap?.let { bitmap ->
                if (!bitmap.isRecycled) bitmap.recycle()
            }
            imageProxy.close()
        }

        val inputImage = try {
            if (invertImage) {
                val bitmap = imageProxy.toBitmap()
                try {
                    invertedBitmap = invertBitmapColors(bitmap)
                } finally {
                    bitmap.recycle()
                }
                InputImage.fromBitmap(invertedBitmap, imageProxy.imageInfo.rotationDegrees)
            } else {
                inputImageFactory(mediaImage, imageProxy.imageInfo.rotationDegrees)
            }
        } catch (error: Exception) {
            releaseFrame()
            mobileScannerErrorCallback(error.localizedMessage ?: error.toString())
            return@Analyzer
        }

        val barcodeScanner = scanner
        if (barcodeScanner == null) {
            releaseFrame()
            return@Analyzer
        }

        try {
            barcodeScanner.process(inputImage).addOnSuccessListener { barcodes ->
                try {
                    if (detectionSpeed == DetectionSpeed.NO_DUPLICATES) {
                        val newScannedBarcodes = barcodes.mapNotNull {
                            barcode -> barcode.rawValue
                        }.sorted()

                        if (newScannedBarcodes == lastScanned) {
                            // New scanned is duplicate, returning
                            releaseFrame()
                            return@addOnSuccessListener
                        }
                        if (newScannedBarcodes.isNotEmpty()) {
                            lastScanned = newScannedBarcodes
                        }
                    }

                    val barcodeMap: MutableList<Map<String, Any?>> = mutableListOf()

                    for (barcode in barcodes) {
                        if (scanWindow == null) {
                            barcodeMap.add(barcode.data)
                            continue
                        }

                        if (isBarcodeInScanWindow(scanWindow!!, barcode, imageProxy)) {
                            barcodeMap.add(barcode.data)
                        }
                    }

                    if (barcodeMap.isEmpty()) {
                        releaseFrame()
                        return@addOnSuccessListener
                    }

                    val portrait = (camera?.cameraInfo?.sensorRotationDegrees ?: 0) % 180 == 0

                    if (!returnImage) {
                        try {
                            mobileScannerCallback(
                                barcodeMap,
                                null,
                                if (portrait) inputImage.width else inputImage.height,
                                if (portrait) inputImage.height else inputImage.width)
                        } finally {
                            releaseFrame()
                        }
                        return@addOnSuccessListener
                    }

                    // Use a Coroutine to process the image and prevent dropping frames on the main thread.
                    CoroutineScope(Dispatchers.IO).launch {
                        var baseBitmap: Bitmap? = null
                        var outputBitmap: Bitmap? = null
                        try {
                            // Get bitmap for image return. reuse inverted bitmap if available, otherwise create from imageProxy
                            baseBitmap = invertedBitmap ?: imageProxy.toBitmap()

                            // Rotate the bitmap based on the camera's rotation degrees
                            outputBitmap = rotateBitmap(baseBitmap, camera?.cameraInfo?.sensorRotationDegrees ?: 90)

                            // Revert inverted image colors for the returned image (MLKit already scanned the inverted version)
                            if (invertImage) {
                                val revertedBitmap = invertBitmapColors(outputBitmap)
                                outputBitmap.recycle()
                                outputBitmap = revertedBitmap
                            }

                            // Convert the final bitmap to JPEG byte array
                            val stream = ByteArrayOutputStream()
                            outputBitmap.compress(Bitmap.CompressFormat.JPEG, 80, stream)
                            val byteArray = stream.toByteArray()

                            // Call the callback with the result
                            mobileScannerCallback(
                                barcodeMap,
                                byteArray,
                                outputBitmap.width,
                                outputBitmap.height
                            )
                        } catch (error: Exception) {
                            mobileScannerErrorCallback(error.localizedMessage ?: error.toString())
                        } finally {
                            outputBitmap?.let { bitmap ->
                                if (!bitmap.isRecycled) bitmap.recycle()
                            }
                            baseBitmap?.let { bitmap ->
                                if (!bitmap.isRecycled) bitmap.recycle()
                            }
                            releaseFrame()
                        }
                    }
                } catch (error: Exception) {
                    releaseFrame()
                    mobileScannerErrorCallback(error.localizedMessage ?: error.toString())
                }
            }.addOnFailureListener { e ->
                releaseFrame()
                mobileScannerErrorCallback(
                    e.localizedMessage ?: e.toString()
                )
            }.addOnCanceledListener {
                // A canceled task calls neither the success nor the failure
                // listener, so the frame must be released here as well.
                releaseFrame()
            }
        } catch (error: Exception) {
            releaseFrame()
            mobileScannerErrorCallback(error.localizedMessage ?: error.toString())
        }
    }

    /**
     * Create a {@link Preview.SurfaceProvider} that specifies how to provide a {@link Surface} to a
     * {@code Preview}.
     */
    @VisibleForTesting
    fun createSurfaceProvider(surfaceProducer: TextureRegistry.SurfaceProducer): Preview.SurfaceProvider {
        return Preview.SurfaceProvider {
            request: SurfaceRequest ->
            run {
                // CameraX delivers the request asynchronously on the main thread.
                // If the camera was stopped or restarted in the meantime,
                // the captured surface producer was released and must not be used.
                if (this.surfaceProducer !== surfaceProducer) {
                    request.willNotProvideSurface()
                    return@SurfaceProvider
                }

                // Set the callback for the surfaceProducer to invalidate Surfaces that it produces
                // when they get destroyed.
                surfaceProducer.setCallback(
                    object : TextureRegistry.SurfaceProducer.Callback {
                        override fun onSurfaceAvailable() {
                            // Do nothing. The Preview.SurfaceProvider will handle this
                            // whenever a new Surface is needed.
                        }

                        override fun onSurfaceCleanup() {
                            // Invalidate the SurfaceRequest so that CameraX knows to to make a new request
                            // for a surface.
                            request.invalidate()
                        }
                    }
                )

                // Provide the surface.
                surfaceProducer.setSize(request.resolution.width, request.resolution.height)

                val surface: Surface = surfaceProducer.surface

                // The single thread executor is only used to invoke the result callback.
                // Thus it is safe to use a new executor,
                // instead of reusing the executor that is passed to the camera process provider.
                request.provideSurface(surface, Executors.newSingleThreadExecutor()) {
                    // Handle the result of the request for a surface.
                    // See: https://developer.android.com/reference/androidx/camera/core/SurfaceRequest.Result

                    // Always attempt a release.
                    surface.release()

                    val resultCode: Int = it.resultCode

                    when(resultCode) {
                        SurfaceRequest.Result.RESULT_REQUEST_CANCELLED,
                        SurfaceRequest.Result.RESULT_WILL_NOT_PROVIDE_SURFACE,
                        SurfaceRequest.Result.RESULT_SURFACE_ALREADY_PROVIDED,
                        SurfaceRequest.Result.RESULT_SURFACE_USED_SUCCESSFULLY -> {
                            // Only need to release, do nothing.
                        }
                        SurfaceRequest.Result.RESULT_INVALID_SURFACE -> {
                            // The surface was invalid, so it is not clear how to recover from this.
                        }
                        else -> {
                            // Fallthrough, in case any result codes are added later.
                        }
                    }
                }
            }
        }
    }

    @ExperimentalLensFacing
    private fun getCameraLensFacing(camera: Camera?): Int? {
        return when(camera?.cameraInfo?.lensFacing) {
            CameraSelector.LENS_FACING_BACK -> 1
            CameraSelector.LENS_FACING_FRONT -> 0
            CameraSelector.LENS_FACING_EXTERNAL -> 2
            CameraSelector.LENS_FACING_UNKNOWN -> null
            else -> null
        }
    }

    // Scales the scanWindow to the provided inputImage and checks if that scaled
    // scanWindow contains the barcode.
    @VisibleForTesting
    fun isBarcodeInScanWindow(
        scanWindow: List<Float>,
        barcode: Barcode,
        inputImage: ImageProxy
    ): Boolean {
        val cornerPoints = barcode.cornerPoints ?: return false

        try {
            val rotationDegrees = inputImage.imageInfo.rotationDegrees
            val imageWidth = if (rotationDegrees % 180 == 0) inputImage.width else inputImage.height
            val imageHeight = if (rotationDegrees % 180 == 0) inputImage.height else inputImage.width

            val left = (scanWindow[0] * imageWidth).roundToInt()
            val top = (scanWindow[1] * imageHeight).roundToInt()
            val right = (scanWindow[2] * imageWidth).roundToInt()
            val bottom = (scanWindow[3] * imageHeight).roundToInt()

            val scaledScanWindow = Rect(left, top, right, bottom)

            return cornerPoints.all { scaledScanWindow.contains(it.x, it.y) }
        } catch (_: IllegalArgumentException) {
            // Rounding of the scan window dimensions can fail, due to encountering NaN.
            // If we get NaN, rather than give a false positive, just return false.
            return false
        }
    }

    /**
     * Start barcode scanning by initializing the camera and barcode scanner.
     */
    @ExperimentalLensFacing
    fun start(
        barcodeScannerOptions: BarcodeScannerOptions?,
        returnImage: Boolean,
        cameraPosition: CameraSelector,
        torch: Boolean,
        autoTorchEnabled: Boolean,
        detectionSpeed: DetectionSpeed,
        torchStateCallback: TorchStateCallback,
        zoomScaleStateCallback: ZoomScaleStateCallback,
        mobileScannerStartedCallback: MobileScannerStartedCallback,
        mobileScannerErrorCallback: (exception: Exception) -> Unit,
        detectionTimeout: Long,
        cameraResolutionWanted: Size?,
        invertImage: Boolean,
        initialZoom: Double?,
    ) {
        this.detectionSpeed = detectionSpeed
        this.detectionTimeout = detectionTimeout
        this.torchStateCallback = torchStateCallback
        this.returnImage = returnImage
        this.invertImage = invertImage

        
        if (camera?.cameraInfo != null && preview != null && surfaceProducer != null && !isPaused) {

// TODO: resume here for seamless transition
//            if (isPaused) {
//                resumeCamera()
//                val cameraDirection = getCameraLensFacing(camera)
//                mobileScannerStartedCallback(
//                  MobileScannerStartParameters(
//                    if (portrait) width else height,
//                    if (portrait) height else width,
//                    deviceOrientationListener.getOrientation().serialize(),
//                    sensorRotationDegrees,
//                    surfaceProducer!!.handlesCropAndRotation(),
//                    currentTorchState,
//                    surfaceProducer!!.id(),
//                    numberOfCameras ?: 0,
//                    cameraDirection
//                  )
//                )
//                return
//            }
            mobileScannerErrorCallback(AlreadyStarted())

            return
        }

        isPaused = false

        lastScanned = null
        // pause() keeps the scanner of the previous start open.
        scanner?.close()
        scanner = barcodeScannerFactory(barcodeScannerOptions)

        val generation = ++startGeneration
        isStartPending = true
        val cameraProviderFuture = cameraProviderFactory(activity)
        val mainExecutor = ContextCompat.getMainExecutor(activity)

        cameraProviderFuture.addListener({
            // A stop or dispose ran while the camera provider was loading.
            // Don't bind the camera, but still answer the start call.
            if (generation != startGeneration) {
                mobileScannerErrorCallback(AlreadyStopped())

                return@addListener
            }

            isStartPending = false

            try {
                cameraProvider = cameraProviderFuture.get()
            } catch (e: Exception) {
                // CameraX can fail to initialize on some devices (e.g.
                // "Available cameras: 0", camera held by another process, or a
                // transient HAL error). get() rethrows that as an uncaught
                // ExecutionException here, which crashes the host app. Route it
                // through the normal error callback instead so the Dart side can
                // surface it via errorBuilder rather than terminating.
                mobileScannerErrorCallback(NoCamera())

                return@addListener
            }
            // Listing the cameras can throw. Example (#1872): a production crash,
            // seen sporadically during start, where this call threw
            // "NullPointerException: Attempt to invoke interface method
            // 'CameraInfo CameraInternal.getCameraInfo()' on a null object
            // reference", which escaped this listener and terminated the host app.
            // The count is only passed on in the start parameters and is not
            // needed to bind the camera, so report it as unknown (null) and
            // continue binding the camera as usual.
            val numberOfCameras = try {
                cameraProvider?.availableCameraInfos?.size
            } catch (_: Exception) {
                null
            }

            if (cameraProvider == null) {
                mobileScannerErrorCallback(CameraError())

                return@addListener
            }

            cameraProvider?.unbindAll()
            surfaceProducer = surfaceProducer ?: textureRegistry.createSurfaceProducer()
            val surfaceProvider: Preview.SurfaceProvider = createSurfaceProvider(surfaceProducer!!)

            // Preview

            // Build the preview to be shown on the Flutter texture
            val previewBuilder = Preview.Builder()
            preview = previewBuilder.build().apply { setSurfaceProvider(surfaceProvider) }

            // Build the analyzer to be passed on to MLKit
            val analysisBuilder = ImageAnalysis.Builder()
                .setBackpressureStrategy(ImageAnalysis.STRATEGY_KEEP_ONLY_LATEST)
                .setOutputImageFormat(OUTPUT_IMAGE_FORMAT_YUV_420_888)

            val cameraResolution =  cameraResolutionWanted ?: Size(1920, 1080)

            val selectorBuilder = ResolutionSelector.Builder()
            selectorBuilder.setResolutionStrategy(
                ResolutionStrategy(
                    cameraResolution,
                    ResolutionStrategy.FALLBACK_RULE_CLOSEST_HIGHER_THEN_LOWER
                )
            )
            analysisBuilder.setResolutionSelector(selectorBuilder.build()).build()

            deviceOrientationListener.onDisplayRotationChanged = { rotation ->
                imageAnalysis?.targetRotation = rotation
            }

            val analysis = analysisBuilder.build().apply { setAnalyzer(analysisExecutor, captureOutput) }
            imageAnalysis = analysis

            try {
                camera = cameraProvider?.bindToLifecycle(
                    activity as LifecycleOwner,
                    cameraPosition,
                    preview,
                    analysis
                )
                cameraSelector = cameraPosition
            } catch(_: Exception) {
                mobileScannerErrorCallback(NoCamera())

                return@addListener
            }

            camera?.let {
                if (autoTorchEnabled && !torch && it.cameraInfo.hasFlashUnit()) {
                    startAutoTorch(it)
                }

                // Register the torch listener
                it.cameraInfo.torchState.observe(activity as LifecycleOwner) { state ->
                    // TorchState.OFF = 0; TorchState.ON = 1
                    torchStateCallback(if (autoTorch != null) AutoTorch.TORCH_STATE_AUTO else state)
                }

                // Register the zoom scale listener
                it.cameraInfo.zoomState.observe(activity) { state ->
                    zoomScaleStateCallback(state.linearZoom.toDouble())
                }

                // Enable torch if provided
                if (it.cameraInfo.hasFlashUnit()) {
                    it.cameraControl.enableTorch(torch)
                }

                if (initialZoom != null) {
                    try {
                        if (initialZoom in 0.0..1.0) {
                            it.cameraControl.setLinearZoom(initialZoom.toFloat())
                        } else {
                            it.cameraControl.setZoomRatio(initialZoom.toFloat())
                        }
                    } catch (e: Exception) {
                        stopAutoTorch()
                        mobileScannerErrorCallback(ZoomNotInRange())

                        return@addListener
                    }
                }
            }

            val resolution = analysis.resolutionInfo!!.resolution
            val width = resolution.width.toDouble()
            val height = resolution.height.toDouble()
            val sensorRotationDegrees = camera?.cameraInfo?.sensorRotationDegrees ?: 0
            val portrait = sensorRotationDegrees % 180 == 0
            val cameraDirection = getCameraLensFacing(camera)

            // Start with 'unavailable' torch state.
            var currentTorchState: Int = -1

            camera?.cameraInfo?.let {
                if (!it.hasFlashUnit()) {
                    return@let
                }

                currentTorchState = if (autoTorch != null) {
                    AutoTorch.TORCH_STATE_AUTO
                } else {
                    it.torchState.value ?: -1
                }
            }

            deviceOrientationListener.start()

            mobileScannerStartedCallback(
                MobileScannerStartParameters(
                    if (portrait) width else height,
                    if (portrait) height else width,
                    deviceOrientationListener.getOrientation().serialize(),
                    sensorRotationDegrees,
                    surfaceProducer!!.handlesCropAndRotation(),
                    currentTorchState,
                    surfaceProducer!!.id(),
                    numberOfCameras,
                    cameraDirection,
                )
            )
        }, mainExecutor)

    }

    /**
     * Pause barcode scanning.
     */
    fun pause(force: Boolean = false) {
        if (!force) {
            if (isPaused) {
                throw AlreadyPaused()
            } else if (isStopped()) {
                throw AlreadyStopped()
            }
        }

        deviceOrientationListener.stop()
        pauseCamera()
    }

    /**
     * Stop barcode scanning.
     */
    fun stop(force: Boolean = false) {
        if (!force) {
            if (!isPaused && isStopped() && !isStartPending) {
                throw AlreadyStopped()
            }
        }

        deviceOrientationListener.stop()
        releaseCamera()
    }

    private fun pauseCamera() {
        stopAutoTorch()
        // CameraX reuses the camera on the next start, which registers its own observers.
        removeCameraObservers()

        // Pause camera by unbinding all use cases
        cameraProvider?.unbindAll()
        isPaused = true
    }

//    private fun resumeCamera() {
//        // Resume camera by rebinding use cases
//        cameraProvider?.let { provider ->
//            val owner = activity as LifecycleOwner
//            cameraSelector?.let { provider.bindToLifecycle(owner, it, preview) }
//        }
//        isPaused = false
//    }

    private fun releaseCamera() {
        // Cancel a start that is still waiting for the camera provider.
        startGeneration++
        isStartPending = false
        stopAutoTorch()

        // Release the camera observers first.
        removeCameraObservers()

        // Unbind the camera use cases, the preview is a use case.
        // The camera will be closed when the last use case is unbound.
        cameraProvider?.unbindAll()
        camera = null
        preview = null
        imageAnalysis = null
        isPaused = false

        // Release the surface for the preview.
        surfaceProducer?.release()
        surfaceProducer = null

        // Release the scanner.
        scanner?.close()
        scanner = null
        lastScanned = null

        // Shutdown the analysis executor
        analysisExecutor.shutdown()
        // Create a new executor for potential restart
        analysisExecutor = Executors.newSingleThreadExecutor()
    }

    private fun removeCameraObservers() {
        val owner = activity as LifecycleOwner
        camera?.cameraInfo?.let {
            it.torchState.removeObservers(owner)
            it.zoomState.removeObservers(owner)
            it.cameraState.removeObservers(owner)
        }
    }

    private fun startAutoTorch(camera: Camera) {
        val sensorManager = activity.getSystemService(Context.SENSOR_SERVICE) as? SensorManager
        val candidate = AutoTorch(sensorManager) { enabled, onFailure ->
            val future = this.camera?.cameraControl?.enableTorch(enabled)
            if (future == null) onFailure() else future.onFailure(onFailure)
        }

        // Without a light sensor, the torch state is reported as is.
        if (!candidate.start()) {
            return
        }

        autoTorch = candidate

        // The torch is turned off while the camera is closed, so only listen while it is open.
        camera.cameraInfo.cameraState.observe(activity as LifecycleOwner) { state ->
            when (state.type) {
                CameraState.Type.OPEN -> autoTorch?.resume()
                CameraState.Type.OPENING -> {}
                else -> autoTorch?.stop()
            }
        }
    }

    private fun stopAutoTorch() {
        autoTorch?.stop()
        autoTorch = null
    }

    private fun ListenableFuture<Void>.onFailure(block: () -> Unit) {
        addListener({
            try {
                get()
            } catch (_: Exception) {
                block()
            }
        }, ContextCompat.getMainExecutor(activity))
    }

    private fun isStopped() = camera == null && preview == null

    /**
     * Toggles the flash light on or off.
     */
    fun toggleTorch() {
        camera?.let {
            if (!it.cameraInfo.hasFlashUnit()) {
                return@let
            }

            // A manual toggle ends the automatic mode.
            val wasAuto = autoTorch != null
            stopAutoTorch()

            val future = when(it.cameraInfo.torchState.value) {
                TorchState.OFF -> it.cameraControl.enableTorch(true)
                TorchState.ON -> it.cameraControl.enableTorch(false)
                else -> null
            }

            if (wasAuto) {
                // Dart still shows the auto state, which only a torch change would replace.
                val reportTorchState: () -> Unit = {
                    torchStateCallback?.invoke(it.cameraInfo.torchState.value ?: TorchState.OFF)
                }
                if (future == null) reportTorchState() else future.onFailure(reportTorchState)
            }
        }
    }

    /**
     * Analyze a single image.
     */
    fun analyzeImage(
        image: Uri,
        scannerOptions: BarcodeScannerOptions?,
        onSuccess: AnalyzerSuccessCallback,
        onError: AnalyzerErrorCallback) {
        val inputImage: InputImage

        try {
            inputImage = InputImage.fromFilePath(activity, image)
        } catch (_: IOException) {
            onError(MobileScannerErrorCodes.ANALYZE_IMAGE_NO_VALID_IMAGE_ERROR_MESSAGE)

            return
        }

        // Use a short lived scanner instance, which is closed when the analysis is done.
        val barcodeScanner: BarcodeScanner = barcodeScannerFactory(scannerOptions)

        barcodeScanner.process(inputImage).addOnSuccessListener { barcodes ->
            val barcodeMap = barcodes.map { barcode -> barcode.data }

            onSuccess(barcodeMap)
        }.addOnFailureListener { e ->
            onError(e.localizedMessage ?: e.toString())
        }.addOnCompleteListener {
            barcodeScanner.close()
        }
    }

    /**
     * Set the zoom rate of the camera.
     */
    fun setScale(scale: Double) {
        if (scale > 1.0 || scale < 0) throw ZoomNotInRange()
        if (camera == null) throw ZoomWhenStopped()
        camera?.cameraControl?.setLinearZoom(scale.toFloat())
    }

    fun setZoomRatio(zoomRatio: Double) {
        if (camera == null) throw ZoomWhenStopped()
        camera?.cameraControl?.setZoomRatio(zoomRatio.toFloat())
    }

    /**
     * Reset the zoom rate of the camera.
     */
    fun resetScale() {
        if (camera == null) throw ZoomWhenStopped()
        camera?.cameraControl?.setZoomRatio(1f)
    }

    fun setFocus(x: Float, y: Float) {
        val cam = camera ?: throw ZoomWhenStopped()

        // Ensure x,y are normalized (0f..1f)
        if (x !in 0f..1f || y !in 0f..1f) {
            throw IllegalArgumentException("Focus coordinates must be between 0.0 and 1.0")
        }

        val factory: MeteringPointFactory = SurfaceOrientedMeteringPointFactory(1f, 1f)
        val afPoint: MeteringPoint = factory.createPoint(x, y)

        val action = FocusMeteringAction.Builder(afPoint, FocusMeteringAction.FLAG_AF)
            .build()

        cam.cameraControl.startFocusAndMetering(action)
    }

    /**
     * Dispose of this scanner instance.
     */
    fun dispose() {
        if (isStopped() && !isStartPending) {
            return
        }

        stop() // Defer to the stop method, which disposes all resources anyway.
    }
}
