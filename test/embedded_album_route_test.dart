import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_photo_kit/src/api/photo_picker_options.dart';
import 'package:live_photo_kit/src/api/video_asset_picker.dart';
import 'package:live_photo_kit/src/media/media_bridge.dart';
import 'package:wechat_assets_picker/wechat_assets_picker.dart';

class _IosBridge extends MediaBridge {
  @override
  String get platform => 'ios';
}

class _RouteObserver extends NavigatorObserver {
  final albums = <AssetPickerPageRoute>[];

  @override
  void didPush(Route route, Route? previousRoute) {
    if (route is AssetPickerPageRoute) albums.add(route);
  }
}

void main() {
  for (final embedded in [true, false]) {
    for (final (video, removed) in [
      (false, false),
      (false, true),
      (true, false)
    ]) {
      testWidgets(
          'album route and startup timing (embedded=$embedded, video=$video, removed=$removed)',
          (tester) async {
        const channel = MethodChannel('com.fluttercandies/photo_manager');
        var permissions = 0, reads = 0;
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel,
            (call) async {
          if (call.method == 'requestPermissionExtend') {
            permissions++;
            return PermissionState.authorized.index;
          }
          if (call.method == 'getAssetPathList') {
            reads++;
            return {'data': []};
          }
          return null;
        });
        addTearDown(() => tester.binding.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null));
        final observer = _RouteObserver();
        await tester.pumpWidget(MaterialApp(
            navigatorObservers: [observer],
            home: const Scaffold(body: SizedBox())));
        final context = tester.element(find.byType(SizedBox).last);
        final bridge = _IosBridge();
        final result = video
            ? selectVideoReference(context,
                validate: (_) async => null, embeddedInHostRoute: embedded)
            : bridge.withEditDirectory(
                Directory.systemTemp, () => bridge.pick(context, []),
                options: PhotoPickerOptions(embeddedInHostRoute: embedded));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 1));
        expect(observer.albums.single.transitionDuration,
            embedded ? Duration.zero : const Duration(milliseconds: 250));
        expect(observer.albums.single.reverseTransitionDuration,
            observer.albums.single.transitionDuration);
        final picker = tester.widget<AssetPicker>(
            find.byWidgetPredicate((widget) => widget is AssetPicker));
        final delegate = picker.builder as DefaultAssetPickerBuilderDelegate;
        expect(delegate.switchingPathDuration,
            embedded ? Duration.zero : const Duration(milliseconds: 300));
        if (embedded) {
          expect(permissions, 1);
          expect(reads, greaterThan(0));
        } else {
          expect(reads, 0);
          await tester.pump(const Duration(milliseconds: 250));
          expect(reads, greaterThan(0));
        }
        if (removed) {
          observer.navigator!.removeRoute(observer.albums.single);
        } else {
          observer.navigator!.pop();
        }
        await tester.pumpAndSettle();
        expect(await result, isNull);
      });
    }
  }
}
