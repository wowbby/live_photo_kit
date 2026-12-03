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
    Future<int> Function(String)? duration,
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
          if (request.method == 'selectedVideoDurationMs') {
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
  testWidgets('a stale duration reply cannot reject the replacement selection',
      (tester) async {
    final album = _Album();
    final stale = Completer<int>(), fresh = Completer<int>();
    var confirmed = false;
    await album.open(tester,
        video: true,
        duration: (id) => id == uri ? stale.future : fresh.future,
        confirm: (items) async {
          confirmed = items.single.id == other;
        });
    await album.emit(tester, 'selectionChanged', {
      'uris': [other]
    });
    stale.complete(11500);
    fresh.complete(10499); // 10.499s rounds down to the inclusive upper bound.
    await tester.pump();
    expect(find.textContaining('不能超过'), findsNothing);
    await tester.tap(find.text('确认'));
    await tester.pumpAndSettle();
    expect(confirmed, isTrue);
    expect(album.calls.where((c) => c.method == 'selectedVideoDurationMs'),
        hasLength(2));
  });

  for (final tooLong in [false, true]) {
    testWidgets(
        'rejecting an out-of-range duration keeps the picker open (tooLong=$tooLong)',
        (tester) async {
      final album = _Album();
      await album.open(tester,
          video: true,
          duration: (_) async => tooLong ? 10500 : 499,
          confirm: (_) async => fail('Should reject before delivery'));
      final error = find.textContaining(tooLong ? '不能超过' : '不能少于');
      expect(error, findsOneWidget);
      await tester.tap(find.text('确认'));
      await tester.pumpAndSettle();
      expect(error, findsOneWidget);
      expect(find.text('预览 (1)'), findsOneWidget);
    });
  }
}
