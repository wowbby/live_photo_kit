import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_photo_kit/src/api/photo_picker.dart'
    show PhotoUploadFailed;
import 'package:live_photo_kit/src/api/photo_picker_options.dart';
import 'package:live_photo_kit/src/media/media_bridge.dart';
import 'package:live_photo_kit/src/media/photo_preparation.dart';
import 'package:live_photo_kit/src/ui/ohos_photo_picker.dart';

const uri = 'file://media/Photo/1/test.jpg';
const other = 'file://media/Photo/2/test.jpg';

class _Bridge extends MediaBridge {
  _Bridge(this.options);
  @override
  final PhotoPickerOptions options;
  @override
  void preloadSelection(Iterable<String> ids) {}
}

class _Album {
  final calls = <MethodCall>[];
  late MethodChannel channel;
  late _Bridge bridge;

  Map get viewport =>
      calls.lastWhere((c) => c.method == 'setViewport').arguments as Map;

  void checkCutout(WidgetTester tester, Finder card) {
    final grid = tester.getRect(find.byType(OhosView));
    final bounds = tester.getRect(card);
    final scale = tester.view.devicePixelRatio;
    final native = viewport;
    expect(grid.overlaps(bounds), isTrue);
    expect(native['visible'], isTrue);
    expect(native['interactive'], isFalse);
    expect(
        native['cardLeft'], closeTo((bounds.left - grid.left) * scale, 0.01));
    expect(native['cardTop'], closeTo((bounds.top - grid.top) * scale, 0.01));
    expect(native['cardWidth'], closeTo(bounds.width * scale, 0.01));
    expect(native['cardHeight'], closeTo(bounds.height * scale, 0.01));
  }

  Future<void> open(
    WidgetTester tester, {
    bool video = false,
    bool allowEditing = true,
    bool allowLivePhoto = true,
    bool grantCurrent = false,
    bool photoWallAlbum = false,
    ValueChanged<String>? showUploadFailureToast,
    Future<String?> Function(String)? duration,
    Future<void> Function(List<SelectedAsset>)? confirm,
  }) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform_views,
        (call) async {
      if (call.method == 'create') {
        channel = MethodChannel(
            'live_photo_kit/photo_picker/${call.arguments['id']}');
        messenger.setMockMethodCallHandler(channel, (request) async {
          calls.add(request);
          if (request.method == 'setBrowserMotion') return true;
          if (request.method == 'authorizeCurrent') return grantCurrent;
          if (request.method == 'checkVideoForCompletion') {
            return await duration!(request.arguments['uri'] as String);
          }
          return request.method == 'getState'
              ? {
                  'ready': true,
                  'uris': [uri],
                  'inPreview': false,
                  'albumName': '最近项目',
                }
              : null;
        });
        return 1;
      }
      if (call.method == 'resize') {
        return {
          'width': (call.arguments['width'] as num).round(),
          'height': (call.arguments['height'] as num).round(),
        };
      }
      return null;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(SystemChannels.platform_views, null);
      messenger.setMockMethodCallHandler(channel, null);
    });
    bridge = _Bridge(PhotoPickerOptions(
      photoWallAlbum: photoWallAlbum,
      showUploadFailureToast: showUploadFailureToast,
      embeddedInHostRoute: true,
      allowEditing: !video && allowEditing,
      allowLivePhoto: allowLivePhoto,
      showOriginalChoice: !video,
      albumMode: video ? PhotoMediaMode.videoOnly : PhotoMediaMode.photoOnly,
    ));
    await tester.pumpWidget(MaterialApp(
        home: OhosPhotoPickerScreen(
      bridge: bridge,
      maxAssets: video ? 1 : 3,
      referencesOnly: video,
      completionLabel: photoWallAlbum ? '上传' : '完成',
      minDurationSeconds: duration == null ? null : 1,
      maxDurationSeconds: duration == null ? null : 10,
      initialSelection: const [],
      selectionRequestId: 'test',
      onConfirm: confirm,
    )));
    await tester.pumpAndSettle();
  }

  Future<void> emit(
      WidgetTester tester, String method, Map<String, Object?> args) async {
    await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
        channel.name,
        channel.codec.encodeMethodCall(MethodCall(method, args)),
        (_) {});
    await tester.pump();
  }
}

void main() {
  testWidgets(
      'photo wall list shows preview and upload, with editing accessible in preview',
      (tester) async {
    // This host only grants individually selected URIs through the system picker.
    const media = MethodChannel('live_photo_kit/media');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(media,
        (call) async => call.method == 'wallAlbumPermission' ? false : null);
    addTearDown(() => messenger.setMockMethodCallHandler(media, null));
    final album = _Album();
    await album.open(tester, photoWallAlbum: true);
    expect(find.text('选择图片'), findsOneWidget);
    expect(find.text('预览'), findsOneWidget);
    expect(find.textContaining('上传'), findsOneWidget);
    expect(find.byKey(const Key('album-edit')), findsNothing);
    await album.emit(tester, 'browserChanged', {'inPreview': true, 'uri': uri});
    expect(find.text('照片预览'), findsOneWidget);
    expect(find.byKey(const Key('album-edit')), findsOneWidget);
    await album.emit(tester, 'browserChanged', {'inPreview': false});
    expect(find.textContaining('上传'), findsOneWidget);
    expect(find.byKey(const Key('album-edit')), findsNothing);
  });

  testWidgets(
      'photo wall Done closes the system browser until a manual list upload',
      (tester) async {
    const media = MethodChannel('live_photo_kit/media');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(media,
        (call) async => call.method == 'wallAlbumPermission' ? false : null);
    addTearDown(() => messenger.setMockMethodCallHandler(media, null));
    final album = _Album();
    final attempts = <List<SelectedAsset>>[];
    final toasts = <String>[];
    final pending = Completer<void>();
    await album.open(tester,
        photoWallAlbum: true,
        grantCurrent: true,
        showUploadFailureToast: toasts.add, confirm: (items) async {
      attempts.add(List.of(items));
      if (attempts.length == 2) throw const PhotoUploadFailed();
      final progress = album.bridge.preparation..begin(1, uploading: true);
      try {
        await progress.waitForRead(pending.future);
      } finally {
        progress.finish();
      }
    });
    await album.emit(tester, 'selectionChanged', {'uris': <String>[]});
    await album.emit(tester, 'browserChanged',
        {'inPreview': true, 'uri': other, 'browserMotion': true});
    expect(find.text('完成'), findsOneWidget);
    await tester.tap(find.byKey(const Key('album-complete')));
    await album.emit(tester, 'browserChanged', {'inPreview': false});
    await tester.pumpAndSettle();
    expect(album.calls.where((c) => c.method == 'authorizeCurrent'), isEmpty);
    expect(attempts, isEmpty);
    expect(
        tester
            .widget<FilledButton>(find.byKey(const Key('album-confirm')))
            .onPressed,
        isNull);
    await album.emit(tester, 'selectionChanged', {
      'uris': [other]
    });
    await album.emit(tester, 'browserChanged',
        {'inPreview': true, 'uri': other, 'browserMotion': true});
    await tester.tap(find.byKey(const Key('browser-motion-toggle')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('album-complete')));
    await tester.pump();
    expect(attempts, isEmpty);
    expect(album.calls.where((c) => c.method == 'exitPreview'), hasLength(2));
    await album.emit(tester, 'browserChanged', {'inPreview': false});
    await tester.pump();
    await tester.pump();
    expect(find.text('选择图片'), findsOneWidget);
    expect(attempts, isEmpty);
    expect(find.byKey(const Key('picker-upload-overlay')), findsNothing);
    await tester.tap(find.text('上传（1）'));
    await tester.pump();
    await tester.pump();
    expect(find.byKey(const Key('picker-upload-overlay')), findsOneWidget);
    expect(find.text('正在上传'), findsOneWidget);
    expect(find.text('0/1'), findsOneWidget);
    final card = find.byKey(const Key('picker-upload-card'));
    album.checkCutout(tester, card);
    expect(album.viewport['cardScrim'], '#80000000');
    expect(album.viewport['cardRadius'], 20 * tester.view.devicePixelRatio);
    await tester.tap(find.text('取消上传'));
    await tester.pumpAndSettle();
    expect(card, findsNothing);
    expect(album.viewport['interactive'], isTrue);
    expect(album.viewport.containsKey('cardWidth'), isFalse);
    expect(album.viewport.containsKey('cardScrim'), isFalse);
    pending.complete();
    expect(attempts.single.single.id, other);
    expect(attempts.single.single.motionEnabled, isFalse);
    expect(find.text('上传（1）'), findsOneWidget);
    expect(toasts, isEmpty);
    await tester.tap(find.text('上传（1）'));
    await tester.pumpAndSettle();
    expect(toasts, ['上传失败，请重试']);
    expect(find.textContaining('上传失败'), findsNothing);
    expect(find.text('上传（1）'), findsOneWidget);
  });

  testWidgets(
      'Harmony native browser and selected preview share the motion choice without editing',
      (tester) async {
    final album = _Album();
    List<SelectedAsset>? delivered;
    await album.open(tester,
        allowEditing: false, confirm: (items) async => delivered = items);
    const media = MethodChannel('live_photo_kit/media');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(media,
        (call) async {
      return call.method == 'inspect'
          ? {'assetId': uri, 'format': 'movingPhoto', 'status': 'verified'}
          : null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(media, null));
    Future<void> browse(String id, {bool supported = true}) => album.emit(
        tester,
        'browserChanged',
        {'inPreview': true, 'uri': id, if (supported) 'browserMotion': true});
    final native = find.byKey(const Key('browser-motion-toggle'));
    final toggle = find.byKey(const Key('preview-motion-toggle'));
    await browse(uri, supported: false);
    expect(native, findsNothing);
    await browse(uri);
    expect(find.byKey(const Key('album-edit')), findsNothing);
    await tester.tap(native);
    await tester.pumpAndSettle();
    expect(find.text('动态已关闭'), findsOneWidget);
    await browse(other);
    expect(find.text('动态已关闭'), findsNothing);
    await browse(uri);
    expect(find.text('动态已关闭'), findsOneWidget);
    expect(
        album.calls.lastWhere((c) => c.method == 'setBrowserMotion').arguments,
        {'uri': uri, 'enabled': false});
    await tester.tap(find.byKey(const Key('album-preview')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('preview-edit')), findsNothing);
    expect(find.text('动态已关闭 · 仅使用静态照片'), findsOneWidget);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('动态已关闭'), findsNothing);
    expect(
        album.calls.lastWhere((c) => c.method == 'setBrowserMotion').arguments,
        {'uri': uri, 'enabled': true});
    await tester.tap(find.byKey(const Key('album-complete')));
    await tester.pumpAndSettle();
    expect(delivered!.single.motionEnabled, true);
  });

  for (final grant in [false, true]) {
    testWidgets(
        'Harmony motion switch leaves an unselected current photo subject to its URI grant ($grant)',
        (tester) async {
      final album = _Album();
      List<SelectedAsset>? delivered;
      await album.open(tester,
          allowEditing: false,
          grantCurrent: grant,
          confirm: (items) async => delivered = items);
      await album.emit(tester, 'selectionChanged', {'uris': <String>[]});
      // The user has navigated to a different, unselected system item.
      await album.emit(tester, 'browserChanged',
          {'inPreview': true, 'uri': other, 'browserMotion': true});
      await tester.tap(find.byKey(const Key('browser-motion-toggle')));
      await tester.pumpAndSettle();
      expect(album.calls.where((c) => c.method == 'authorizeCurrent'), isEmpty);
      await tester.tap(find.byKey(const Key('album-complete')));
      await tester.pumpAndSettle();
      expect(
          album.calls
              .lastWhere((c) => c.method == 'authorizeCurrent')
              .arguments,
          {'uri': other});
      if (grant) {
        expect(delivered!.single.id, other);
        expect(delivered!.single.motionEnabled, false);
      } else {
        expect(delivered, isNull);
        expect(find.text('请在系统预览中勾选当前项目后继续。'), findsOneWidget);
      }
    });
  }

  testWidgets('Harmony suppresses native motion for still-only sessions',
      (tester) async {
    final album = _Album();
    await album.open(tester, allowLivePhoto: false);
    await album.emit(tester, 'browserChanged',
        {'inPreview': true, 'uri': uri, 'browserMotion': true});
    expect(find.byKey(const Key('browser-motion-toggle')), findsNothing);
    expect(album.calls.where((c) => c.method == 'setBrowserMotion'), isEmpty);
  });

  testWidgets('Harmony grid edit opens the newest selected photo',
      (tester) async {
    final album = _Album();
    await album.open(tester);
    await album.emit(tester, 'selectionChanged', {
      'uris': [uri, other]
    });
    final inspected = <String>[];
    const media = MethodChannel('live_photo_kit/media');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(media,
        (call) async {
      if (call.method == 'inspect') {
        final id = call.arguments['assetId'] as String;
        inspected.add(id);
        return {'assetId': id, 'format': 'movingPhoto', 'status': 'verified'};
      }
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(media, null));
    await tester.tap(find.byKey(const Key('album-edit')));
    await tester.pumpAndSettle();
    expect(inspected.first, other);
    expect(find.text('编辑将关闭动态效果'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(find.text('2 / 2'), findsOneWidget);
  });

  testWidgets(
      'Harmony grid keeps both original selections after a size rejection',
      (tester) async {
    final album = _Album();
    late List<String> confirmed;
    await album.open(tester, confirm: (items) async {
      confirmed = items.map((item) => item.id).toList();
      throw const PhotoUploadSizeExceeded();
    });
    await album.emit(tester, 'selectionChanged', {
      'uris': [uri, other]
    });
    final done = find.byKey(const Key('album-complete'));
    await tester.tap(done);
    await tester.pumpAndSettle();
    expect(confirmed, [uri, other]);
    expect(find.text('超过单次可上传的照片大小上限'), findsOneWidget);
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    await album.emit(tester, 'selectionChanged', {
      'uris': [uri]
    });
    await tester.tap(done);
    await tester.pumpAndSettle();
    expect(confirmed, [uri]);
  });

  for (final count in [1, 9]) {
    testWidgets(
        'centered upload card tracks native cutout and cancellation, count $count',
        (tester) async {
      final album = _Album();
      final pending = Completer<void>();
      final drained = Completer<void>();
      await album.open(tester, confirm: (_) async {
        final progress = album.bridge.preparation
          ..begin(count, uploading: true);
        try {
          await progress.waitForRead(pending.future);
        } finally {
          await drained.future;
          progress.finish();
        }
      });
      final complete = find.byKey(const Key('album-complete'));
      final overlay = find.byKey(const Key('picker-upload-overlay'));
      final card = find.byKey(const Key('picker-upload-card'));
      void checkCutout() {
        album.checkCutout(tester, card);
        expect(album.viewport['cardRadius'], 13 * tester.view.devicePixelRatio);
        expect(album.viewport.containsKey('cardScrim'), isFalse);
        expect(tester.getCenter(card), tester.getCenter(overlay));
      }

      await tester.tap(complete);
      await tester.pump();
      await tester.pump();
      checkCutout();
      album.bridge.preparation
          .reportUpload(completed: count == 1 ? 0 : 1, percent: 99);
      await tester.pump();
      await tester.pump();
      expect(find.text(count == 1 ? '正在上传… 99%' : '正在上传… 1/9'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.byKey(const Key('picker-cancel-confirmation')), findsNothing);
      checkCutout();
      tester.view.physicalSize =
          const Size(800, 1100) * tester.view.devicePixelRatio;
      addTearDown(tester.view.resetPhysicalSize);
      await tester.pump();
      await tester.pump();
      checkCutout();
      await album.emit(tester, 'selectionChanged', {'uris': <String>[]});
      await tester.binding.handlePopRoute();
      await tester.pump();
      await tester.tap(find.text('取消上传'));
      await tester.pump();
      await tester.pump();
      expect(find.text('正在取消…'), findsOneWidget);
      checkCutout();
      drained.complete();
      await tester.pumpAndSettle();
      expect(card, findsNothing);
      expect(album.viewport.containsKey('cardWidth'), isFalse);
      expect(album.viewport['interactive'], true);
      expect(tester.widget<FilledButton>(complete).onPressed, isNotNull);
      pending.complete();
    });
  }

  testWidgets('slow completion keeps the system grid and action bar in place',
      (tester) async {
    final album = _Album();
    final pending = Completer<void>();
    await album.open(tester, confirm: (_) => pending.future);
    final complete = find.byKey(const Key('album-complete'));
    final bounds = tester.getRect(complete);
    await tester.tap(complete);
    await tester.pump();
    expect(find.text('正在准备…'), findsNothing);
    expect(find.byType(LinearProgressIndicator), findsNothing);
    await tester.pump(const Duration(milliseconds: 399));
    expect(find.byKey(const Key('picker-confirm-spinner')), findsNothing);
    await tester.pump(const Duration(milliseconds: 1));
    expect(find.byKey(const Key('picker-confirm-spinner')), findsOneWidget);
    expect(tester.getRect(complete), bounds);
    expect(album.calls.lastWhere((c) => c.method == 'setViewport').arguments,
        containsPair('visible', true));
    pending.completeError(PlatformException(code: 'retry', message: '请重试'));
    await tester.pumpAndSettle();
    expect(tester.widget<FilledButton>(complete).onPressed, isNotNull);
  });
  testWidgets(
      'reference video previews the selected item and uses video controls',
      (tester) async {
    final album = _Album();
    await album.open(tester, video: true);
    expect(find.text('确认'), findsOneWidget);
    await tester.tap(find.byKey(const Key('album-preview')));
    await tester.pump();
    expect(
        album.calls.where((c) => c.method == 'previewSelected'), hasLength(1));
    await album.emit(tester, 'browserChanged', {'inPreview': true, 'uri': uri});
    expect(find.text('视频预览'), findsOneWidget);
  });
  testWidgets('album chooser and preview preserve the selected photo identity',
      (tester) async {
    final album = _Album();
    await album.open(tester);
    await tester.tap(find.text('原图'));
    await tester.pump();
    expect(album.bridge.originalSelected, isTrue);
    await tester.tap(find.text('最近项目'));
    await tester.pump();
    expect(
        album.calls.lastWhere((c) => c.method == 'setAlbumChooser').arguments,
        {'visible': true});
    await album.emit(
        tester, 'albumChanged', {'choosingAlbum': false, 'albumName': '收藏'});
    expect(find.text('收藏'), findsOneWidget);
    await album
        .emit(tester, 'browserChanged', {'inPreview': true, 'uri': other});
    final edit = find.byKey(const Key('album-edit'));
    expect(tester.widget<TextButton>(edit).onPressed, isNull);
    await album.emit(tester, 'browserChanged', {'inPreview': true, 'uri': uri});
    expect(tester.widget<TextButton>(edit).onPressed, isNotNull);
    expect(find.text('勾选这张照片后可编辑'), findsNothing);
  });
  testWidgets('bounded video toolbar follows the validated native selection',
      (tester) async {
    final album = _Album();
    final delivered = <String>[];
    await album.open(tester,
        video: true,
        duration: (_) async => null,
        confirm: (items) async => delivered.add(items.single.id));
    final complete = find.byKey(const Key('album-complete'));
    final preview = find.byKey(const Key('album-preview'));
    Future<void> selection(List<String> ids,
            {bool pending = false, String message = ''}) =>
        album.emit(tester, 'selectionChanged',
            {'uris': ids, 'checkingVideo': pending, 'message': message});
    await selection([uri], pending: true);
    expect(tester.widget<FilledButton>(complete).onPressed, isNull);
    expect(tester.widget<TextButton>(preview).onPressed, isNull);
    await selection([uri], message: '视频时长不能少于 1 秒，请重新选择。');
    expect(find.textContaining('不能少于'), findsOneWidget);
    expect(find.text('预览 (1)'), findsOneWidget);
    await selection([]);
    await album
        .emit(tester, 'browserChanged', {'inPreview': true, 'uri': other});
    await selection([], message: '视频时长不能超过 10 秒，请重新选择。');
    expect(find.textContaining('不能超过'), findsOneWidget);
    expect(tester.widget<FilledButton>(complete).onPressed, isNull);
    expect(tester.widget<TextButton>(preview).onPressed, isNull);
    await selection([other]);
    await tester.tap(complete);
    await tester.pumpAndSettle();
    expect(delivered, [other]);
  });

  testWidgets(
      'a video changing at confirmation can be reselected without closing the album',
      (tester) async {
    final album = _Album();
    final check = Completer<String?>();
    var deliveries = 0;
    await album.open(tester,
        video: true,
        duration: (id) async => id == uri ? check.future : null,
        confirm: (_) async {
          deliveries++;
        });
    final complete = find.byKey(const Key('album-complete'));
    await tester.tap(complete);
    await tester.pump();
    const message = '视频时长不能超过 10 秒，请重新选择。';
    await album.emit(
        tester, 'selectionChanged', {'uris': <String>[], 'message': message});
    check.complete(message);
    await tester.pumpAndSettle();
    expect(deliveries, 0);
    expect(find.text(message), findsOneWidget);
    expect(tester.widget<FilledButton>(complete).onPressed, isNull);
    await album.emit(tester, 'selectionChanged', {
      'uris': [other]
    });
    await tester.tap(complete);
    await tester.pumpAndSettle();
    expect(deliveries, 1);
  });
}
