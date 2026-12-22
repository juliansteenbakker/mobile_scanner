import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_scanner/mobile_scanner.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(MobileScannerController.resetPlatformSessionOwner);

  // See https://github.com/juliansteenbakker/mobile_scanner/issues/1599
  testWidgets('scanWindowUpdateThreshold is measured in logical pixels', (
    tester,
  ) async {
    final platform = FakeScanWindowPlatform();
    MobileScannerPlatform.instance = platform;

    final controller = MobileScannerController();
    addTearDown(controller.dispose);

    // The 200x200 camera output is shown at 400x400.
    Future<void> pumpScanner(double windowSize) async {
      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: Center(
            child: SizedBox.square(
              dimension: 400,
              child: MobileScanner(
                controller: controller,
                scanWindow: Rect.fromLTWH(0, 0, windowSize, windowSize),
                scanWindowUpdateThreshold: 10,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    await pumpScanner(100);
    expect(platform.scanWindows, const [Rect.fromLTRB(0, 0, 0.25, 0.25)]);

    // A change below the threshold is ignored.
    await pumpScanner(108);
    expect(platform.scanWindows, hasLength(1));

    // A change of at least the threshold is applied.
    await pumpScanner(110);
    expect(platform.scanWindows, hasLength(2));
    expect(platform.scanWindows.last, const Rect.fromLTRB(0, 0, 0.275, 0.275));

    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
  });
}

class FakeScanWindowPlatform extends MobileScannerPlatform {
  final List<Rect?> scanWindows = <Rect?>[];

  @override
  Stream<BarcodeCapture?> get barcodesStream => const Stream.empty();

  @override
  Stream<TorchState> get torchStateStream =>
      Stream.value(TorchState.unavailable);

  @override
  Stream<double> get zoomScaleStateStream => Stream.value(1);

  @override
  Future<MobileScannerViewAttributes> start(StartOptions startOptions) async {
    return const MobileScannerViewAttributes(
      cameraDirection: CameraFacing.back,
      currentTorchMode: TorchState.unavailable,
      size: Size(200, 200),
      numberOfCameras: 1,
    );
  }

  @override
  Future<void> updateScanWindow(Rect? window) async {
    scanWindows.add(window);
  }

  @override
  Widget buildCameraView() {
    return const SizedBox.square(dimension: 100);
  }

  @override
  Future<void> stop() => Future.value();

  @override
  Future<void> dispose() => Future.value();
}
