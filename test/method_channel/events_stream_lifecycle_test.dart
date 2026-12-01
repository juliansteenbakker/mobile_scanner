import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_scanner/src/method_channel/mobile_scanner_method_channel.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('eventsStream lifecycle across stop()', () {
    late MethodChannelMobileScanner platform;
    late int listenCount;
    late int cancelCount;
    late bool isStreamActive;
    late bool cancelledInactiveStream;
    _TestEventSink? activeSink;

    setUp(() {
      platform = MethodChannelMobileScanner();
      listenCount = 0;
      cancelCount = 0;
      isStreamActive = false;
      cancelledInactiveStream = false;
      activeSink = null;

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(platform.methodChannel, (call) async {
            return null;
          });

      // Simulate iOS FlutterEventChannel behavior: cancelling when no stream
      // is active fails with "No active stream to cancel".
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            MethodChannel(platform.eventChannel.name),
            (call) async {
              if (call.method == 'listen') {
                listenCount++;
                isStreamActive = true;
                activeSink = _TestEventSink(platform.eventChannel.name);
                return null;
              }
              if (call.method == 'cancel') {
                cancelCount++;
                if (!isStreamActive) {
                  cancelledInactiveStream = true;
                  throw PlatformException(
                    code: 'error',
                    message: 'No active stream to cancel',
                  );
                }
                isStreamActive = false;
                activeSink = null;
                return null;
              }
              return null;
            },
          );
    });

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        ..setMockMethodCallHandler(platform.methodChannel, null)
        ..setMockMethodCallHandler(
          MethodChannel(platform.eventChannel.name),
          null,
        );
    });

    test(
      'late cancel of a pre-stop subscription does not tear down a newer '
      'subscription or cancel an inactive platform stream',
      () async {
        final receivedBySecond = <Object?>[];

        final sub1 = platform.barcodesStream.listen((_) {});
        await pumpEventQueue();
        expect(listenCount, 1);
        expect(isStreamActive, isTrue);

        // Screen 1 stops while its subscription is still active.
        await platform.stop(force: true);

        // Screen 2 subscribes before Screen 1 cancels its subscription.
        final sub2 = platform.barcodesStream.listen(receivedBySecond.add);
        await pumpEventQueue();

        // Screen 1 cancels its subscription late.
        await sub1.cancel();
        await pumpEventQueue();

        // The platform stream must remain active for Screen 2.
        expect(isStreamActive, isTrue);
        expect(cancelCount, 0);

        activeSink?.success(<Object?, Object?>{
          'name': MethodChannelMobileScanner.kBarcodeEventName,
          'data': <Object?>[],
        });
        await pumpEventQueue();
        expect(receivedBySecond, hasLength(1));

        // Cancelling the final subscription tears down the platform stream
        // cleanly once, without triggering "No active stream to cancel".
        await sub2.cancel();
        await pumpEventQueue();
        expect(isStreamActive, isFalse);
        expect(listenCount, 1);
        expect(cancelCount, 1);
        expect(cancelledInactiveStream, isFalse);
      },
    );

    test(
      'keeps the same eventsStream instance across stop() and re-listens '
      'cleanly after all listeners cancel',
      () async {
        final streamBeforeStop = platform.eventsStream;
        final sub1 = platform.barcodesStream.listen((_) {});
        await pumpEventQueue();
        expect(listenCount, 1);

        await platform.stop(force: true);
        expect(identical(platform.eventsStream, streamBeforeStop), isTrue);

        await sub1.cancel();
        await pumpEventQueue();
        expect(cancelCount, 1);
        expect(isStreamActive, isFalse);

        // Subscribing again after full cancellation must send a fresh listen.
        final sub2 = platform.barcodesStream.listen((_) {});
        await pumpEventQueue();
        expect(listenCount, 2);
        expect(isStreamActive, isTrue);

        await sub2.cancel();
        await pumpEventQueue();
        expect(cancelCount, 2);
        expect(isStreamActive, isFalse);
        expect(cancelledInactiveStream, isFalse);
      },
    );
  });
}

/// Helper to push mock events onto an [EventChannel] from tests.
class _TestEventSink {
  _TestEventSink(this._channelName);

  final String _channelName;

  void success(Object? event) {
    const codec = StandardMethodCodec();
    unawaited(
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .handlePlatformMessage(
            _channelName,
            codec.encodeSuccessEnvelope(event),
            (_) {},
          ),
    );
  }
}
