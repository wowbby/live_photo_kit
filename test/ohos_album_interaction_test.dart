import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_photo_kit/src/api/photo_picker_options.dart';
import 'package:live_photo_kit/src/media/media_bridge.dart';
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
  Future<void> open(
    WidgetTester tester, {
    bool video = false,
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
      embeddedInHostRoute: true,
      allowEditing: !video,
      showOriginalChoice: !video,
      albumMode: video ? PhotoMediaMode.videoOnly : PhotoMediaMode.photoOnly,
    ));
    await tester.pumpWidget(MaterialApp(
        home: OhosPhotoPickerScreen(
      bridge: bridge,
      maxAssets: video ? 1 : 3,
      referencesOnly: video,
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
      'upload feedback stays outside the native grid and cancels only the attempt',
      (tester) async {
    final album = _Album();
    final pending = Completer<void>();
    await album.open(tester, confirm: (_) async {
      final progress = album.bridge.preparation..begin(3, uploading: true);
      try {
        await progress.waitForRead(pending.future);
      } finally {
        progress.finish();
      }
    });
    await tester.tap(find.byKey(const Key('album-complete')));
    await tester.pump();
    expect(find.text('正在上传…'), findsOneWidget);
    album.bridge.preparation.advance(2);
    album.bridge.preparation.reportUpload(completed: 1);
    await tester.pump();
    expect(find.text('正在上传… 1/3'), findsOneWidget);
    final grid = tester.getRect(find.byType(OhosView));
    expect(tester.getRect(find.text('取消上传')).top, greaterThan(grid.bottom));
    final viewport =
        album.calls.lastWhere((c) => c.method == 'setViewport').arguments;
    expect(viewport, containsPair('visible', true));
    expect(viewport, containsPair('interactive', false));
    await album.emit(tester, 'selectionChanged', {'uris': <String>[]});
    await tester.binding.handlePopRoute();
    await tester.pump();
    await tester.tap(find.text('取消上传'));
    await tester.pumpAndSettle();
    expect(find.text('取消上传'), findsNothing);
    expect(
        tester
            .widget<FilledButton>(find.byKey(const Key('album-complete')))
            .onPressed,
        isNotNull);
    pending.complete();
  });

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
