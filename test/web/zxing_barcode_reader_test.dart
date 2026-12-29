@TestOn('browser')
library;

import 'dart:js_interop';

import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_scanner/src/enums/barcode_format.dart';
import 'package:mobile_scanner/src/web/zxing/zxing_barcode_reader.dart';

void main() {
  const characterSetHintKey = 4;
  const possibleFormatsHintKey = 2;

  group('ZXingBarcodeReader.createReaderHints', () {
    test('sets UTF-8 character set hint when formats are empty', () {
      final reader = ZXingBarcodeReader();

      final hints = reader.createReaderHints(const []);

      expect(
        (hints.get(characterSetHintKey.toJS) as JSString?)?.toDart,
        'UTF-8',
      );
      expect(hints.get(possibleFormatsHintKey.toJS), isNull);
    });

    test(
      'sets UTF-8 character set hint when BarcodeFormat.all is requested',
      () {
        final reader = ZXingBarcodeReader();

        final hints = reader.createReaderHints(const [BarcodeFormat.all]);

        expect(
          (hints.get(characterSetHintKey.toJS) as JSString?)?.toDart,
          'UTF-8',
        );
        expect(hints.get(possibleFormatsHintKey.toJS), isNull);
      },
    );

    test('sets both UTF-8 character set and possible formats hints', () {
      final reader = ZXingBarcodeReader();

      final hints = reader.createReaderHints(const [
        BarcodeFormat.qrCode,
        BarcodeFormat.ean13,
      ]);

      expect(
        (hints.get(characterSetHintKey.toJS) as JSString?)?.toDart,
        'UTF-8',
      );
      final formats =
          (hints.get(possibleFormatsHintKey.toJS) as JSArray<JSNumber>?)?.toDart
              .map((format) => format.toDartInt)
              .toList();
      expect(formats, [11, 7]);
    });
  });
}
