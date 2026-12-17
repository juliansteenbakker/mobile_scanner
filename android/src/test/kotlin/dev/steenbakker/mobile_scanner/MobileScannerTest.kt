package dev.steenbakker.mobile_scanner

import android.app.Activity
import android.content.Context
import android.graphics.Point
import android.media.Image
import android.util.Size
import android.view.Surface
import androidx.camera.core.Camera
import androidx.camera.core.CameraInfo
import androidx.camera.core.CameraSelector
import androidx.camera.core.CameraState
import androidx.camera.core.ExperimentalLensFacing
import androidx.camera.core.ImageInfo
import androidx.camera.core.ImageProxy
import androidx.camera.core.Preview
import androidx.camera.core.SurfaceRequest
import androidx.camera.core.ZoomState
import androidx.camera.lifecycle.ProcessCameraProvider
import androidx.lifecycle.LiveData
import androidx.lifecycle.LifecycleOwner
import com.google.common.util.concurrent.ListenableFuture
import com.google.android.gms.tasks.OnCanceledListener
import com.google.android.gms.tasks.OnFailureListener
import com.google.android.gms.tasks.OnSuccessListener
import com.google.android.gms.tasks.Task
import com.google.mlkit.vision.barcode.BarcodeScanner
import com.google.mlkit.vision.barcode.BarcodeScannerOptions
import com.google.mlkit.vision.barcode.common.Barcode
import com.google.mlkit.vision.common.InputImage
import dev.steenbakker.mobile_scanner.objects.DetectionSpeed
import io.flutter.view.TextureRegistry
import java.util.concurrent.Executor
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.mockito.ArgumentCaptor
import org.mockito.Mockito
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/*
 * This demonstrates a simple unit test of the Kotlin portion of this plugin's implementation.
 *
 * These run on Robolectric, which provides working implementations of the Android framework
 * classes that `isBarcodeInScanWindow` depends on. Against the stub `android.jar` that plain
 * JVM unit tests use, `Rect` and `Point` throw on every call.
 *
 * Once you have built the plugin's example app, you can run these tests from the command
 * line by running `./gradlew :mobile_scanner:testDebugUnitTest` in the `example/android/`
 * directory, or you can run them directly from IDEs that support JUnit such as Android Studio.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
internal class MobileScannerTest {

    private fun createMobileScanner(
        barcodeScanner: BarcodeScanner = Mockito.mock(BarcodeScanner::class.java),
        // Stopping the scanner casts the activity to a LifecycleOwner,
        // and starting it asks the activity for its main executor.
        activity: Activity = Mockito.mock(
            Activity::class.java,
            Mockito.withSettings().extraInterfaces(LifecycleOwner::class.java),
        ).also { Mockito.`when`(it.mainExecutor).thenReturn(Executor { task -> task.run() }) },
        textureRegistry: TextureRegistry = Mockito.mock(TextureRegistry::class.java),
        deviceOrientationListener: DeviceOrientationListener =
            Mockito.mock(DeviceOrientationListener::class.java),
        cameraProviderFactory: (Context) -> ListenableFuture<ProcessCameraProvider> = {
            throw AssertionError("The camera provider was not expected to be requested")
        },
        inputImageFactory: (Image, Int) -> InputImage = { _, _ ->
            Mockito.mock(InputImage::class.java)
        },
    ): MobileScanner {
        return MobileScanner(
            activity,
            textureRegistry,
            { _: List<Map<String, Any?>>, _: ByteArray?, _: Int?, _: Int? -> },
            { _: String -> },
            deviceOrientationListener,
            { _: BarcodeScannerOptions? -> barcodeScanner },
            inputImageFactory,
            cameraProviderFactory,
        ).also { it.scanner = barcodeScanner }
    }

    @OptIn(ExperimentalLensFacing::class)
    private fun MobileScanner.startWithDefaults(
        onStarted: () -> Unit,
        onError: (Exception) -> Unit,
    ) {
        start(
            barcodeScannerOptions = null,
            returnImage = false,
            cameraPosition = CameraSelector.DEFAULT_BACK_CAMERA,
            torch = false,
            autoTorchEnabled = false,
            detectionSpeed = DetectionSpeed.NORMAL,
            torchStateCallback = {},
            zoomScaleStateCallback = {},
            mobileScannerStartedCallback = { onStarted() },
            mobileScannerErrorCallback = onError,
            detectionTimeout = 250,
            cameraResolutionWanted = null,
            invertImage = false,
            initialZoom = null,
        )
    }

    private fun createBarcode(vararg cornerPoints: Point): Barcode {
        val barcode = Mockito.mock(Barcode::class.java)

        Mockito.`when`(barcode.cornerPoints).thenReturn(arrayOf(*cornerPoints))

        return barcode
    }

    private fun createImage(width: Int, height: Int): ImageProxy {
        val imageInfo = Mockito.mock(ImageInfo::class.java)

        Mockito.`when`(imageInfo.rotationDegrees).thenReturn(0)

        val image = Mockito.mock(ImageProxy::class.java)

        Mockito.`when`(image.imageInfo).thenReturn(imageInfo)
        Mockito.`when`(image.width).thenReturn(width)
        Mockito.`when`(image.height).thenReturn(height)

        return image
    }

    // A barcode occupying the middle of a 400x400 image.
    private fun createBarcodeInCenter(): Barcode = createBarcode(
        Point(150, 150),
        Point(250, 150),
        Point(250, 250),
        Point(150, 250),
    )

    @Test
    fun isBarcodeInScanWindow_canHandleNaNValues() {
        // Intentional suppression for the mock value in the test,
        // since there is no NaN constant.
        @Suppress("DIVISION_BY_ZERO")
        val notANumber = 0.0f / 0.0f

        // A scan window that covers the entire image, and so would contain the barcode,
        // except that one of its dimensions is invalid. Rounding NaN fails, and we want
        // `false` rather than a false positive.
        val scanWindow: List<Float> = listOf(0f, notANumber, 1f, 1f)

        assertFalse(
            createMobileScanner().isBarcodeInScanWindow(
                scanWindow,
                createBarcodeInCenter(),
                createImage(400, 400),
            )
        )
    }

    @Test
    fun isBarcodeInScanWindow_barcodeInsideScanWindow_returnsTrue() {
        // A scan window that covers the entire image.
        val scanWindow: List<Float> = listOf(0f, 0f, 1f, 1f)

        assertTrue(
            createMobileScanner().isBarcodeInScanWindow(
                scanWindow,
                createBarcodeInCenter(),
                createImage(400, 400),
            )
        )
    }

    @Test
    fun isBarcodeInScanWindow_barcodeOutsideScanWindow_returnsFalse() {
        // A scan window that covers only the top left quarter of the image,
        // which the barcode in the center falls outside of.
        val scanWindow: List<Float> = listOf(0f, 0f, 0.25f, 0.25f)

        assertFalse(
            createMobileScanner().isBarcodeInScanWindow(
                scanWindow,
                createBarcodeInCenter(),
                createImage(400, 400),
            )
        )
    }

    @Test
    fun isBarcodeInScanWindow_barcodeWithoutCornerPoints_returnsFalse() {
        val scanWindow: List<Float> = listOf(0f, 0f, 1f, 1f)

        val barcode = Mockito.mock(Barcode::class.java)

        Mockito.`when`(barcode.cornerPoints).thenReturn(null)

        assertFalse(
            createMobileScanner().isBarcodeInScanWindow(
                scanWindow,
                barcode,
                createImage(400, 400),
            )
        )
    }

    @Test
    fun captureOutput_closesImageProxyWhenMediaImageIsNull() {
        val mobileScanner = createMobileScanner()
        val imageProxy = Mockito.mock(ImageProxy::class.java)

        Mockito.`when`(imageProxy.image).thenReturn(null)

        mobileScanner.captureOutput.analyze(imageProxy)

        Mockito.verify(imageProxy).close()
    }

    @Test
    fun captureOutput_closesImageProxyWhenBarcodeProcessingFails() {
        val barcodeScanner = Mockito.mock(BarcodeScanner::class.java)
        @Suppress("UNCHECKED_CAST")
        val processingTask = Mockito.mock(Task::class.java) as Task<List<Barcode>>
        val inputImage = Mockito.mock(InputImage::class.java)
        val mobileScanner = createMobileScanner(barcodeScanner) { _, _ -> inputImage }
        val imageProxy = Mockito.mock(ImageProxy::class.java)
        val imageInfo = Mockito.mock(ImageInfo::class.java)

        Mockito.`when`(imageProxy.image).thenReturn(Mockito.mock(Image::class.java))
        Mockito.`when`(imageProxy.imageInfo).thenReturn(imageInfo)
        Mockito.`when`(imageInfo.rotationDegrees).thenReturn(0)
        Mockito.`when`(barcodeScanner.process(inputImage)).thenReturn(processingTask)
        Mockito.`when`(processingTask.addOnSuccessListener(Mockito.any())).thenReturn(processingTask)
        Mockito.`when`(processingTask.addOnFailureListener(Mockito.any())).thenReturn(processingTask)

        mobileScanner.captureOutput.analyze(imageProxy)

        val failureListener = ArgumentCaptor.forClass(OnFailureListener::class.java)
        Mockito.verify(processingTask).addOnFailureListener(failureListener.capture())
        failureListener.value.onFailure(IllegalStateException("ML Kit failure"))

        Mockito.verify(imageProxy, Mockito.times(1)).close()
    }

    @Test
    fun captureOutput_closesImageProxyWhenNoBarcodeIsDetected() {
        val barcodeScanner = Mockito.mock(BarcodeScanner::class.java)
        @Suppress("UNCHECKED_CAST")
        val processingTask = Mockito.mock(Task::class.java) as Task<List<Barcode>>
        val inputImage = Mockito.mock(InputImage::class.java)
        val mobileScanner = createMobileScanner(barcodeScanner) { _, _ -> inputImage }
        val imageProxy = Mockito.mock(ImageProxy::class.java)
        val imageInfo = Mockito.mock(ImageInfo::class.java)

        Mockito.`when`(imageProxy.image).thenReturn(Mockito.mock(Image::class.java))
        Mockito.`when`(imageProxy.imageInfo).thenReturn(imageInfo)
        Mockito.`when`(imageInfo.rotationDegrees).thenReturn(0)
        Mockito.`when`(barcodeScanner.process(inputImage)).thenReturn(processingTask)
        Mockito.`when`(processingTask.addOnSuccessListener(Mockito.any())).thenReturn(processingTask)
        Mockito.`when`(processingTask.addOnFailureListener(Mockito.any())).thenReturn(processingTask)

        mobileScanner.captureOutput.analyze(imageProxy)

        @Suppress("UNCHECKED_CAST")
        val successListener = ArgumentCaptor.forClass(OnSuccessListener::class.java)
            as ArgumentCaptor<OnSuccessListener<List<Barcode>>>
        Mockito.verify(processingTask).addOnSuccessListener(successListener.capture())
        successListener.value.onSuccess(emptyList())

        Mockito.verify(imageProxy, Mockito.times(1)).close()
    }

    @Test
    fun captureOutput_closesImageProxyWhenBarcodeProcessingIsCanceled() {
        val barcodeScanner = Mockito.mock(BarcodeScanner::class.java)
        @Suppress("UNCHECKED_CAST")
        val processingTask = Mockito.mock(Task::class.java) as Task<List<Barcode>>
        val inputImage = Mockito.mock(InputImage::class.java)
        val mobileScanner = createMobileScanner(barcodeScanner) { _, _ -> inputImage }
        val imageProxy = Mockito.mock(ImageProxy::class.java)
        val imageInfo = Mockito.mock(ImageInfo::class.java)

        Mockito.`when`(imageProxy.image).thenReturn(Mockito.mock(Image::class.java))
        Mockito.`when`(imageProxy.imageInfo).thenReturn(imageInfo)
        Mockito.`when`(imageInfo.rotationDegrees).thenReturn(0)
        Mockito.`when`(barcodeScanner.process(inputImage)).thenReturn(processingTask)
        Mockito.`when`(processingTask.addOnSuccessListener(Mockito.any())).thenReturn(processingTask)
        Mockito.`when`(processingTask.addOnFailureListener(Mockito.any())).thenReturn(processingTask)
        Mockito.`when`(processingTask.addOnCanceledListener(Mockito.any())).thenReturn(processingTask)

        mobileScanner.captureOutput.analyze(imageProxy)

        val canceledListener = ArgumentCaptor.forClass(OnCanceledListener::class.java)
        Mockito.verify(processingTask).addOnCanceledListener(canceledListener.capture())
        canceledListener.value.onCanceled()

        Mockito.verify(imageProxy, Mockito.times(1)).close()
    }

    @Test
    fun captureOutput_closesImageProxyWhenProcessingThrowsSynchronously() {
        val barcodeScanner = Mockito.mock(BarcodeScanner::class.java)
        val inputImage = Mockito.mock(InputImage::class.java)
        val mobileScanner = createMobileScanner(barcodeScanner) { _, _ -> inputImage }
        val imageProxy = Mockito.mock(ImageProxy::class.java)
        val imageInfo = Mockito.mock(ImageInfo::class.java)

        Mockito.`when`(imageProxy.image).thenReturn(Mockito.mock(Image::class.java))
        Mockito.`when`(imageProxy.imageInfo).thenReturn(imageInfo)
        Mockito.`when`(imageInfo.rotationDegrees).thenReturn(0)
        Mockito.`when`(barcodeScanner.process(inputImage))
            .thenThrow(IllegalStateException("Synchronous ML Kit failure"))

        mobileScanner.captureOutput.analyze(imageProxy)

        Mockito.verify(imageProxy, Mockito.times(1)).close()
    }

    @Test
    fun createSurfaceProvider_skipsRequestWhenSurfaceProducerWasReleased() {
        val mobileScanner = createMobileScanner()
        val surfaceProducer = Mockito.mock(TextureRegistry.SurfaceProducer::class.java)
        val request = Mockito.mock(SurfaceRequest::class.java)

        mobileScanner.surfaceProducer = surfaceProducer
        val surfaceProvider = mobileScanner.createSurfaceProvider(surfaceProducer)

        // Simulate `stop()` / `dispose()` releasing the camera before CameraX
        // delivers the pending surface request.
        mobileScanner.surfaceProducer = null

        surfaceProvider.onSurfaceRequested(request)

        Mockito.verify(request).willNotProvideSurface()
        Mockito.verifyNoInteractions(surfaceProducer)
    }

    @Test
    fun createSurfaceProvider_skipsRequestWhenSurfaceProducerWasReplaced() {
        val mobileScanner = createMobileScanner()
        val staleSurfaceProducer = Mockito.mock(TextureRegistry.SurfaceProducer::class.java)
        val request = Mockito.mock(SurfaceRequest::class.java)

        mobileScanner.surfaceProducer = staleSurfaceProducer
        val surfaceProvider = mobileScanner.createSurfaceProvider(staleSurfaceProducer)

        // Simulate a fast `stop()` followed by `start()`, which creates a new surface producer.
        mobileScanner.surfaceProducer = Mockito.mock(TextureRegistry.SurfaceProducer::class.java)

        surfaceProvider.onSurfaceRequested(request)

        Mockito.verify(request).willNotProvideSurface()
        Mockito.verifyNoInteractions(staleSurfaceProducer)
    }

    @Test
    fun createSurfaceProvider_providesSurfaceFromActiveSurfaceProducer() {
        val mobileScanner = createMobileScanner()
        val surfaceProducer = Mockito.mock(TextureRegistry.SurfaceProducer::class.java)
        val request = Mockito.mock(SurfaceRequest::class.java)
        val surface = Mockito.mock(Surface::class.java)

        Mockito.`when`(request.resolution).thenReturn(Size(640, 480))
        Mockito.`when`(surfaceProducer.surface).thenReturn(surface)

        mobileScanner.surfaceProducer = surfaceProducer
        mobileScanner.createSurfaceProvider(surfaceProducer).onSurfaceRequested(request)

        Mockito.verify(surfaceProducer).setSize(640, 480)
        Mockito.verify(request).provideSurface(
            Mockito.eq(surface),
            Mockito.any(),
            Mockito.any(),
        )
        Mockito.verify(request, Mockito.never()).willNotProvideSurface()
    }

    @Test
    @androidx.annotation.OptIn(ExperimentalLensFacing::class)
    fun start_continuesWhenAvailableCameraInfosThrows() {
        val activity = Mockito.mock(Activity::class.java)
        val cameraProvider = Mockito.mock(ProcessCameraProvider::class.java)
        @Suppress("UNCHECKED_CAST")
        val cameraProviderFuture = Mockito.mock(ListenableFuture::class.java)
            as ListenableFuture<ProcessCameraProvider>
        val mobileScanner = createMobileScanner(
            activity = activity,
            cameraProviderFactory = { cameraProviderFuture },
        )

        // CameraX can throw while listing the cameras (issue #1872).
        Mockito.`when`(cameraProvider.availableCameraInfos)
            .thenThrow(NullPointerException("CameraInternal.getCameraInfo() on a null object"))
        Mockito.`when`(cameraProviderFuture.get()).thenReturn(cameraProvider)
        Mockito.`when`(activity.mainExecutor).thenReturn(Mockito.mock(Executor::class.java))
        mobileScanner.surfaceProducer = Mockito.mock(TextureRegistry.SurfaceProducer::class.java)

        mobileScanner.start(
            null, false, CameraSelector.DEFAULT_BACK_CAMERA, false, false, DetectionSpeed.NORMAL,
            {}, {}, {}, {}, 250, null, false, null,
        )

        val listener = ArgumentCaptor.forClass(Runnable::class.java)
        Mockito.verify(cameraProviderFuture).addListener(listener.capture(), Mockito.any())
        listener.value.run()

        // Startup carried on past the camera count lookup.
        Mockito.verify(cameraProvider).unbindAll()
    }

    @Test
    fun stop_cancelsAStartThatIsStillWaitingForTheCameraProvider() {
        // The widget stops the scanner before CameraX has loaded the camera provider.
        assertCancelsPendingStart { it.stop(force = true) }
    }

    @Test
    fun stopWithoutForce_cancelsAStartThatIsStillWaitingForTheCameraProvider() {
        assertCancelsPendingStart { it.stop() }
    }

    @Test
    fun dispose_cancelsAStartThatIsStillWaitingForTheCameraProvider() {
        assertCancelsPendingStart { it.dispose() }
    }

    private fun assertCancelsPendingStart(cancel: (MobileScanner) -> Unit) {
        val textureRegistry = Mockito.mock(TextureRegistry::class.java)
        @Suppress("UNCHECKED_CAST")
        val cameraProviderFuture =
            Mockito.mock(ListenableFuture::class.java) as ListenableFuture<ProcessCameraProvider>
        val mobileScanner = createMobileScanner(
            textureRegistry = textureRegistry,
            cameraProviderFactory = { cameraProviderFuture },
        )
        var started = false
        val errors = mutableListOf<Exception>()

        mobileScanner.startWithDefaults(onStarted = { started = true }, onError = { errors.add(it) })

        val listener = ArgumentCaptor.forClass(Runnable::class.java)
        Mockito.verify(cameraProviderFuture).addListener(listener.capture(), Mockito.any())

        cancel(mobileScanner)
        listener.value.run()

        // The camera is not bound and no surface is created, but the start call still gets an answer.
        Mockito.verify(cameraProviderFuture, Mockito.never()).get()
        Mockito.verifyNoInteractions(textureRegistry)
        assertFalse(started)
        assertTrue(errors.single() is AlreadyStopped)
    }

    @Test
    fun stop_clearsTheCameraSoTheScannerReportsItIsStopped() {
        val deviceOrientationListener = Mockito.mock(DeviceOrientationListener::class.java)
        val mobileScanner = createMobileScanner(deviceOrientationListener = deviceOrientationListener)
        mobileScanner.camera = Mockito.mock(Camera::class.java)
        mobileScanner.preview = Mockito.mock(Preview::class.java)

        mobileScanner.stop()

        assertNull(mobileScanner.camera)
        assertNull(mobileScanner.preview)
        assertThrows(AlreadyStopped::class.java) { mobileScanner.stop() }

        // dispose() after stop() doesn't release the camera a second time.
        mobileScanner.dispose()
        Mockito.verify(deviceOrientationListener, Mockito.times(1)).stop()
    }

    @Test
    fun startAfterPause_closesTheScannerOfThePreviousStart() {
        val previousScanner = Mockito.mock(BarcodeScanner::class.java)
        val newScanner = Mockito.mock(BarcodeScanner::class.java)
        @Suppress("UNCHECKED_CAST")
        val cameraProviderFuture =
            Mockito.mock(ListenableFuture::class.java) as ListenableFuture<ProcessCameraProvider>
        val mobileScanner = createMobileScanner(
            barcodeScanner = newScanner,
            cameraProviderFactory = { cameraProviderFuture },
        )
        mobileScanner.startedWith(previousScanner)
        val errors = mutableListOf<Exception>()

        mobileScanner.pause()
        mobileScanner.startWithDefaults(onStarted = {}, onError = { errors.add(it) })

        Mockito.verify(previousScanner).close()
        Mockito.verify(newScanner, Mockito.never()).close()
        assertSame(newScanner, mobileScanner.scanner)
        assertTrue(errors.isEmpty())
    }

    @Test
    fun pause_removesTheCameraObservers() {
        val mobileScanner = createMobileScanner()
        val cameraInfo = mobileScanner.startedWith(Mockito.mock(BarcodeScanner::class.java))

        mobileScanner.pause()

        // The next start registers new observers on the same camera.
        Mockito.verify(cameraInfo.torchState).removeObservers(Mockito.any())
        Mockito.verify(cameraInfo.zoomState).removeObservers(Mockito.any())
        Mockito.verify(cameraInfo.cameraState).removeObservers(Mockito.any())
    }

    /**
     * Puts the scanner in the state of a finished start, and returns the camera info
     * the start registered its observers on.
     */
    @Suppress("UNCHECKED_CAST")
    private fun MobileScanner.startedWith(barcodeScanner: BarcodeScanner): CameraInfo {
        val cameraInfo = Mockito.mock(CameraInfo::class.java)
        Mockito.`when`(cameraInfo.torchState)
            .thenReturn(Mockito.mock(LiveData::class.java) as LiveData<Int>)
        Mockito.`when`(cameraInfo.zoomState)
            .thenReturn(Mockito.mock(LiveData::class.java) as LiveData<ZoomState>)
        Mockito.`when`(cameraInfo.cameraState)
            .thenReturn(Mockito.mock(LiveData::class.java) as LiveData<CameraState>)
        val camera = Mockito.mock(Camera::class.java)
        Mockito.`when`(camera.cameraInfo).thenReturn(cameraInfo)

        this.camera = camera
        preview = Mockito.mock(Preview::class.java)
        surfaceProducer = Mockito.mock(TextureRegistry.SurfaceProducer::class.java)
        scanner = barcodeScanner

        return cameraInfo
    }
}
