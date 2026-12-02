import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_photo_kit/src/media/media_asset.dart';
import 'package:live_photo_kit/src/ui/inline_motion_view.dart';

/// The widget and channel protocol are real; only platform view creation and
/// native playback responses are controlled by this harness.
class _NativePlayback {
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final created = <Map<Object?, Object?>>[];
  final nativeCalls = <String>[];
  final platformCalls = <String>[];
  late final Completer<Object?> result;
  final channels = <String>[];

  String get channel => channels.single;
  Map<Object?, Object?> get snapshot =>
      const StandardMessageCodec().decodeMessage(
              ByteData.sublistView(created.single['params']! as Uint8List))
          as Map<Object?, Object?>;

  void install() {
    messenger.setMockMethodCallHandler(SystemChannels.platform_views,
        (call) async {
      platformCalls.add(call.method);
      if (call.method == 'create') {
        result = Completer<Object?>();
        final args = Map<Object?, Object?>.from(call.arguments as Map);
        created.add(args);
        final name = 'live_photo_kit/inline_motion/${args['id']}';
        channels.add(name);
        messenger.setMockMethodCallHandler(MethodChannel(name), (call) async {
          nativeCalls.add(call.method);
          if (call.method == 'play') return result.future;
          return null;
        });
        return args['id'];
      }
      if (call.method == 'resize') {
        final args = call.arguments as Map;
        return {'width': args['width'], 'height': args['height']};
      }
      return null;
    });
  }

  Future<ByteData?> emitReady() => messenger.handlePlatformMessage(
      channel,
      const StandardMethodCodec().encodeMethodCall(const MethodCall('ready')),
      null);

  void remove() {
    messenger.setMockMethodCallHandler(SystemChannels.platform_views, null);
    for (final channel in channels) {
      messenger.setMockMethodCallHandler(MethodChannel(channel), null);
    }
  }
}

final _asset = MediaAsset.fromMap({
  'assetId': 'verified-snapshot',
  'format': 'livePhoto',
  'status': 'verified',
  'stillPath': '/cache/exact-version/cover.heic',
  'videoPath': '/cache/exact-version/paired.mov',
  'canPreview': true,
});

Future<void> _mount(WidgetTester tester, String platform, List<String> events,
    {List<Object>? errors, MediaAsset? asset}) async {
  await tester.pumpWidget(Directionality(
    textDirection: TextDirection.ltr,
    child: Center(
      child: SizedBox(
        width: 300,
        height: 400,
        child: InlineMotionView(
          asset: asset ?? _asset,
          platform: platform,
          onReady: () => events.add('ready'),
          onCompleted: (played) => events.add('completed:$played'),
          onError: (error) {
            events.add('error');
            errors?.add(error);
          },
        ),
      ),
    ),
  ));
  await tester.pump();
}

void main() {
  late _NativePlayback native;
  setUp(() => native = _NativePlayback()..install());
  tearDown(() => native.remove());

  for (final platform in ['ios', 'android', 'ohos']) {
    testWidgets('$platform recorded replay stays active after two minutes',
        (tester) async {
      final recording = MediaAsset.fromMap({
        'assetId': 'capture-1-1',
        'format': 'video',
        'status': 'verified',
        'stillPath': '/draft/capture-1-1.jpg',
        'videoPath': '/draft/capture-1-1.mp4',
        'metadata': {'source': 'camera'},
      });
      final events = <String>[];
      await _mount(tester, platform, events, asset: recording);
      expect(native.snapshot['recordedReview'], true);
      await native.emitReady();
      await tester.pump(const Duration(minutes: 3));
      expect(events, ['ready']);
      await tester.pumpWidget(const SizedBox());
      expect(native.nativeCalls, ['play', 'stop']);
      native.result.complete({'played': true});
    });

    testWidgets('$platform forwards ready once before terminal completion',
        (tester) async {
      final events = <String>[];
      await _mount(tester, platform, events);
      expect(native.created, hasLength(1));
      expect(native.created.single['viewType'], 'live_photo_kit/inline_motion');
      expect(native.snapshot, {
        'assetId': _asset.assetId,
        'format': _asset.format,
        'stillPath': _asset.stillPath,
        'videoPath': _asset.videoPath,
      });
      expect(native.nativeCalls, ['play']);
      expect(events, isEmpty);
      expect(await native.emitReady(), isNotNull);
      await native.emitReady();
      expect(events, ['ready']);
      native.result.complete({'played': true});
      await tester.pump();
      expect(events, ['ready', 'completed:true']);
      await native.emitReady();
      expect(events, ['ready', 'completed:true']);
      await tester.pumpWidget(const SizedBox());
      expect(native.nativeCalls, ['play', 'stop']);
      expect(native.platformCalls, contains('dispose'));
    });

    testWidgets('$platform ignores ready after completion even if never ready',
        (tester) async {
      final events = <String>[];
      await _mount(tester, platform, events);
      native.result.complete({'played': false});
      await tester.pump();
      expect(events, ['completed:false']);
      await native.emitReady();
      expect(events, ['completed:false']);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('$platform disposal removes handler and stops pending playback',
        (tester) async {
      final events = <String>[];
      await _mount(tester, platform, events);
      await tester.pumpWidget(const SizedBox());
      expect(native.nativeCalls, ['play', 'stop']);
      // Null is the messenger's absent-handler response, distinct from the
      // encoded null envelope returned by a registered method handler.
      expect(await native.emitReady(), isNull);
      native.result.complete({'played': true});
      await tester.pump();
      expect(events, isEmpty);
    });

    testWidgets('$platform stops on inactive before another frame can render',
        (tester) async {
      final events = <String>[];
      await _mount(tester, platform, events);
      addTearDown(() => tester.binding
          .handleAppLifecycleStateChanged(AppLifecycleState.resumed));
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      // Do not pump: entering background can suspend frames before the parent
      // rebuild removes this view. Native playback must stop immediately.
      expect(native.nativeCalls, ['play', 'stop']);
      await native.emitReady();
      native.result.complete({'played': true});
      await tester.pump();
      expect(events, isEmpty);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      expect(native.nativeCalls.where((call) => call == 'play'), hasLength(1));
      expect(events, isEmpty,
          reason: 'Returning must not resume this instance');
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('$platform late ready cannot revive failed playback',
        (tester) async {
      final events = <String>[];
      final errors = <Object>[];
      await _mount(tester, platform, events, errors: errors);
      native.result.completeError(
          PlatformException(code: 'decode_failed', message: 'invalid video'));
      await tester.pump();
      expect(events, ['error']);
      expect(errors.single, isA<PlatformException>());
      await native.emitReady();
      expect(events, ['error']);
      await tester.pumpWidget(const SizedBox());
    });
  }
}
