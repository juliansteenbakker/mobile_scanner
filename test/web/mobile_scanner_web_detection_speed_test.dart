@TestOn('browser')
library;

import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_scanner/src/enums/barcode_format.dart';
import 'package:mobile_scanner/src/enums/camera_facing.dart';
import 'package:mobile_scanner/src/enums/camera_lens_type.dart';
import 'package:mobile_scanner/src/enums/detection_speed.dart';
import 'package:mobile_scanner/src/enums/web_barcode_reader.dart';
import 'package:mobile_scanner/src/mobile_scanner_exception.dart';
import 'package:mobile_scanner/src/objects/start_options.dart';
import 'package:mobile_scanner/src/web/mobile_scanner_web.dart';
import 'package:web/web.dart' as web;

import 'utils/media_stream_test_utils.dart';

StartOptions _startOptions(DetectionSpeed detectionSpeed) => StartOptions(
  cameraDirection: CameraFacing.back,
  cameraLensType: CameraLensType.any,
  cameraResolution: const Size(32, 32),
  detectionSpeed: detectionSpeed,
  detectionTimeoutMs: 0,
  formats: const [BarcodeFormat.qrCode],
  returnImage: false,
  torchEnabled: false,
  invertImage: false,
  autoZoom: false,
  initialZoom: 1,
);

void main() {
  late GetUserMediaStub getUserMedia;
  late DetectingBarcodeDetectorStub detector;
  late MobileScannerWeb plugin;

  /// The values of the barcodes in each capture that was delivered.
  late List<List<String?>> captures;

  setUp(() {
    web.window.localStorage.clear();
    getUserMedia = GetUserMediaStub()..resolve();
    detector = DetectingBarcodeDetectorStub();
    plugin =
        MobileScannerWeb()
          ..setWebBarcodeReader(WebBarcodeReader.barcodeDetector);

    captures = [];
    final subscription = plugin.barcodesStream.listen((capture) {
      // Starting the scanner delivers an empty capture.
      if (capture != null && capture.barcodes.isNotEmpty) {
        captures.add([
          for (final barcode in capture.barcodes) barcode.rawValue,
        ]);
      }
    });

    addTearDown(() async {
      await subscription.cancel();
      await plugin.stop();
      detector.restore();
      getUserMedia.restore();
    });
  });

  /// Waits until several more frames have been scanned.
  Future<void> scanFrames() async {
    final target = detector.frameCount + 5;
    final deadline = DateTime.now().add(const Duration(seconds: 5));

    while (detector.frameCount < target) {
      if (DateTime.now().isAfter(deadline)) {
        fail('the scanner stopped scanning frames');
      }
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  group('DetectionSpeed.noDuplicates', () {
    final startOptions = _startOptions(DetectionSpeed.noDuplicates);

    test('delivers a barcode that stays in view once', () async {
      detector.rawValues = ['a'];
      await plugin.start(startOptions);
      await scanFrames();

      expect(captures, [
        ['a'],
      ]);
    });

    test('does not deliver a barcode again after it left the view', () async {
      detector.rawValues = ['a'];
      await plugin.start(startOptions);
      await scanFrames();
      detector.rawValues = [];
      await scanFrames();
      detector.rawValues = ['a'];
      await scanFrames();

      expect(captures, [
        ['a'],
      ]);
    });

    test('delivers a barcode again after another barcode', () async {
      detector.rawValues = ['a'];
      await plugin.start(startOptions);
      await scanFrames();
      detector.rawValues = ['b'];
      await scanFrames();
      detector.rawValues = ['a'];
      await scanFrames();

      expect(captures, [
        ['a'],
        ['b'],
        ['a'],
      ]);
    });

    test('ignores the order of the barcodes in a frame', () async {
      detector.rawValues = ['a', 'b'];
      await plugin.start(startOptions);
      await scanFrames();
      detector.rawValues = ['b', 'a'];
      await scanFrames();

      expect(captures, [
        ['a', 'b'],
      ]);
    });

    test('a start() that fails while scanning changes nothing', () async {
      detector.rawValues = ['a'];
      await plugin.start(startOptions);
      await scanFrames();
      await expectLater(
        plugin.start(startOptions),
        throwsA(isA<MobileScannerException>()),
      );
      await scanFrames();

      expect(captures, [
        ['a'],
      ]);
    });

    test('delivers the same barcode again after a restart', () async {
      detector.rawValues = ['a'];
      await plugin.start(startOptions);
      await scanFrames();
      await plugin.stop();
      getUserMedia.restore();
      getUserMedia = GetUserMediaStub()..resolve();
      await plugin.start(startOptions);
      await scanFrames();

      expect(captures, [
        ['a'],
        ['a'],
      ]);
    });

    test('delivers the same barcode again after a pause', () async {
      detector.rawValues = ['a'];
      await plugin.start(startOptions);
      await scanFrames();
      await plugin.pause();
      await plugin.start(startOptions);
      await scanFrames();

      expect(captures, [
        ['a'],
        ['a'],
      ]);
    });
  });

  for (final speed in [DetectionSpeed.normal, DetectionSpeed.unrestricted]) {
    test('$speed keeps delivering the same barcode', () async {
      detector.rawValues = ['a'];
      await plugin.start(_startOptions(speed));
      await scanFrames();

      expect(captures.length, greaterThan(1));
    });
  }
}
