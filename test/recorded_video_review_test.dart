import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_photo_kit/src/media/media_asset.dart';
import 'package:live_photo_kit/src/media/media_bridge.dart';
import 'package:live_photo_kit/src/ui/capture_photo_review.dart';
import 'package:live_photo_kit/src/ui/photo_thumbnail.dart';

class _ReviewBridge extends MediaBridge {
  _ReviewBridge(this.cover);

  final String cover;
  final discarded = <String>[];
  late VoidCallback ready;
  late ValueChanged<Object> fail;
  int captureCount = 0;
  bool confirmedInCamera = false;
  late SelectedAsset recording;

  @override
  Future<SelectedAsset?> capturePhoto(
      {bool saveToAlbum = false, String? videoConfirmText}) async {
    expect(videoConfirmText, '使用视频');
    final id = 'capture-${++captureCount}';
    return recording = SelectedAsset(
        id: id,
        name: '录制视频',
        capture: MediaAsset.fromMap({
          'assetId': id,
          'format': 'video',
          'status': 'verified',
          'stillPath': cover,
          'videoPath': '$cover.mp4',
          'canPreview': true,
          'metadata': {'source': 'camera', 'videoReviewed': confirmedInCamera},
        }));
  }

  @override
  Future<MediaAsset> inspect(String id, {bool refresh = false}) async =>
      id == recording.id
          ? recording.capture!
          : MediaAsset.fromMap({
              'assetId': id,
              'format': 'still',
              'status': 'still',
              'stillPath': cover,
            });

  @override
  Widget buildInlinePreview(MediaAsset asset,
      {VoidCallback? onReady,
      required ValueChanged<bool> onCompleted,
      required ValueChanged<Object> onError}) {
    expect(asset.assetId, recording.id);
    ready = onReady!;
    fail = onError;
    return const ColoredBox(key: Key('native-replay'), color: Colors.blue);
  }

  @override
  Future<void> discardCapture(String id) async => discarded.add(id);
}

void main() {
  late Directory temp;
  late _ReviewBridge bridge;
  late BuildContext context;
  setUp(() async {
    temp = await Directory.systemTemp.createTemp('recorded-preview-test-');
    final image = File('${temp.path}/cover.png');
    await image.writeAsBytes(base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII='));
    bridge = _ReviewBridge(image.path);
  });
  tearDown(() => temp.delete(recursive: true));

  Future<void> mount(WidgetTester tester) =>
      tester.pumpWidget(MaterialApp(home: Builder(builder: (value) {
        context = value;
        return const Scaffold(body: Text('业务页面'));
      })));

  Future<List<SelectedAsset>?> open(
          {List<SelectedAsset> previous = const [],
          Future<void> Function(List<SelectedAsset>)? onConfirm}) =>
      captureAndReviewPhotos(context,
          bridge: bridge,
          initialSelection: previous,
          maxSelection: 9,
          completionLabel: '使用视频',
          saveToAlbum: false,
          onConfirm: onConfirm);

  final player = find.byKey(const Key('native-replay'));
  final done = find.byKey(const Key('preview-selection-done'));

  testWidgets(
      'native confirmation prepares the selection once without a new route',
      (tester) async {
    await mount(tester);
    bridge.confirmedInCamera = true;
    final originalRoute = ModalRoute.of(context);
    final prepared = <List<SelectedAsset>>[];
    const earlier = SelectedAsset(id: 'earlier', name: '已有照片');
    final visit = open(
        previous: [earlier],
        onConfirm: (selection) async {
          prepared.add(List.of(selection));
        });
    await tester.pumpAndSettle();
    expect(originalRoute!.isCurrent, isTrue);
    expect(player, findsNothing);
    expect(done, findsNothing);
    expect(prepared.single.map((asset) => asset.id), ['earlier', 'capture-1']);
    expect(await visit, prepared.single);
    expect(bridge.discarded, isEmpty);
  });

  testWidgets(
      'delivery failure keeps the accepted recording available for retry',
      (tester) async {
    await mount(tester);
    bridge.confirmedInCamera = true;
    int attempts = 0;
    final visit = open(onConfirm: (_) async {
      if (++attempts == 1) throw StateError('准备视频失败');
    });
    await tester.pumpAndSettle();
    expect(find.textContaining('准备视频失败'), findsOneWidget);
    await tester.tap(done);
    await tester.pumpAndSettle();
    expect((await visit)!.single.id, bridge.recording.id);
    expect(bridge.captureCount, 1);
    expect(attempts, 2);
    expect(bridge.discarded, isEmpty);
  });

  testWidgets(
      'legacy native capture shows the Flutter cover until ready and confirms in one tap',
      (tester) async {
    await mount(tester);
    final visit = open();
    await tester.pumpAndSettle();
    expect(player, findsOneWidget);
    expect(find.byType(PhotoThumbnail), findsOneWidget);
    expect(find.byKey(const Key('preview-video-play')), findsNothing);
    expect(find.text('使用视频'), findsOneWidget);
    bridge.ready();
    await tester.pump();
    expect(find.byType(PhotoThumbnail), findsNothing);
    await tester.tap(done);
    await tester.pumpAndSettle();
    expect((await visit)!.single.id, bridge.recording.id);
    expect(bridge.discarded, isEmpty);
  });

  testWidgets(
      'timeout can retry in place and a cancelled take can be recorded again',
      (tester) async {
    await mount(tester);
    final first = open();
    await tester.pumpAndSettle();
    final staleReady = bridge.ready;
    await tester.pump(const Duration(seconds: 16));
    expect(player, findsNothing);
    await tester.tap(find.text('重试回放'));
    await tester.pump();
    staleReady();
    await tester.pump();
    expect(find.byType(PhotoThumbnail), findsOneWidget);
    bridge.ready();
    await tester.pump();
    expect(find.byType(PhotoThumbnail), findsNothing);
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(await first, isNull);
    expect(bridge.discarded, ['capture-1']);
    final next = open();
    await tester.pumpAndSettle();
    expect(player, findsOneWidget);
    bridge.fail(StateError('test'));
    await tester.pump();
    // A local playback failure does not discard the valid recording.
    await tester.tap(done);
    await tester.pumpAndSettle();
    expect((await next)!.single.id, 'capture-2');
  });

  testWidgets(
      'mixed selection stops offscreen replay and preserves delivery order',
      (tester) async {
    await mount(tester);
    const photo = SelectedAsset(id: 'earlier', name: '已有照片');
    final visit = open(previous: [photo]);
    await tester.pumpAndSettle();
    expect(player, findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('preview-thumbnail-earlier')));
    await tester.pumpAndSettle();
    expect(player, findsNothing);
    await tester.tap(find.byKey(const ValueKey('preview-thumbnail-capture-1')));
    await tester.pumpAndSettle();
    expect(player, findsOneWidget);
    await tester.tap(done);
    await tester.pumpAndSettle();
    expect((await visit)!.map((item) => item.id), ['earlier', 'capture-1']);
  });

  testWidgets(
      'returning to foreground starts a fresh replay after a rapid interruption',
      (tester) async {
    await mount(tester);
    final visit = open();
    await tester.pumpAndSettle();
    final oldReady = bridge.ready;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    oldReady();
    await tester.pump();
    expect(find.byType(PhotoThumbnail), findsOneWidget);
    bridge.ready();
    await tester.pump();
    expect(find.byType(PhotoThumbnail), findsNothing);
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(await visit, isNull);
  });
}
