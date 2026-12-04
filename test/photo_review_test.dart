import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_photo_kit/live_photo_kit.dart';
import 'package:live_photo_kit/src/api/photo_picker.dart'
    show createPhotoPickerResult;
import 'package:live_photo_kit/src/media/edit_draft_store.dart';
import 'package:live_photo_kit/src/media/media_asset.dart';
import 'package:live_photo_kit/src/media/media_bridge.dart';
import 'package:live_photo_kit/src/media/photo_edit.dart';
import 'package:live_photo_kit/src/media/photo_preparation.dart';
import 'package:live_photo_kit/src/media/photo_submission.dart';
import 'package:live_photo_kit/src/ui/media_style.dart';
import 'package:live_photo_kit/src/ui/photo_preview_screen.dart';

class ReviewBridge extends MediaBridge {
  ReviewBridge(this.root, this.media);
  final Directory root;
  final Map<String, MediaAsset> media;
  int picks = 0;
  int edits = 0;
  int inspections = 0;
  bool failPreparation = false;
  Completer<void>? preparing;
  @override
  Future<Directory> exportDirectory() async => root;
  @override
  Future<Directory> editDirectory() {
    edits++;
    return super.editDirectory();
  }

  @override
  Future<MediaAsset> inspect(String id, {bool refresh = false}) async {
    inspections++;
    if (refresh && preparing != null) await preparing!.future;
    if (refresh && failPreparation) {
      throw StateError('review preparation failed');
    }
    return media[id]!;
  }

  @override
  Future<T> withRetainedResources<T>(
          MediaAsset asset, Future<T> Function() action) =>
      action();
  @override
  Future<List<SelectedAsset>?> pick(
      BuildContext context, List<SelectedAsset> selected,
      {int maxAssets = 9,
      String completionLabel = '完成',
      bool enableCamera = false,
      bool saveCapturedToAlbum = false,
      Future<void> Function(List<SelectedAsset>)? onConfirm}) async {
    picks++;
    throw StateError('review must not open album picker');
  }

  @override
  Widget buildInlinePreview(MediaAsset asset,
          {VoidCallback? onReady,
          required ValueChanged<bool> onCompleted,
          required ValueChanged<Object> onError}) =>
      const SizedBox();
}

void main() {
  late Directory root;
  late File image;
  late ReviewBridge bridge;
  late BuildContext context;
  late int bytes;
  MediaAsset media(String id, {bool live = false}) => MediaAsset.fromMap({
        'assetId': id,
        'format': live ? 'livePhoto' : 'still',
        'status': live ? 'verified' : 'still',
        'exportReady': true,
        'stillPath': image.path,
        if (live) 'videoPath': '${root.path}/video.mov',
        'resources': [
          {
            'path': image.path,
            'name': '$id.png',
            'role': 'originalPhoto',
            'mimeType': 'image/png',
            'bytes': bytes,
            'isOriginal': true
          },
          if (live)
            {
              'path': '${root.path}/video.mov',
              'name': 'video.mov',
              'role': 'pairedVideo',
              'mimeType': 'video/quicktime',
              'bytes': 3,
              'isOriginal': true
            },
        ],
      });
  PhotoPickerResult result(
          {List<String> ids = const ['a'],
          Set<EditDraftSession> drafts = const {},
          PhotoEditResult? edit}) =>
      createPhotoPickerResult([
        for (final id in ids)
          PreparedPhoto(
              selected: SelectedAsset(id: id, name: id, edit: edit),
              media: bridge.media[id]!)
      ], bridge, drafts: drafts);
  Future<void> mount(WidgetTester tester) async {
    await tester.pumpWidget(MaterialApp(home: Builder(builder: (value) {
      context = value;
      return const SizedBox();
    })));
  }

  Future<void> settle(WidgetTester tester) async {
    // Native file/image decoding uses real async work; yield between frames
    // instead of spinning pumpAndSettle while the editor shows its progress.
    for (var frame = 0; frame < 10; frame++) {
      await Future<void>.delayed(const Duration(milliseconds: 15));
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  setUp(() async {
    root = await Directory.systemTemp.createTemp('photo-review-');
    final recorder = ui.PictureRecorder();
    Canvas(recorder).drawColor(Colors.blue, BlendMode.src);
    final picture = recorder.endRecording();
    final rendered = await picture.toImage(4, 4);
    final data = await rendered.toByteData(format: ui.ImageByteFormat.png);
    rendered.dispose();
    picture.dispose();
    image = await File('${root.path}/image.png')
        .writeAsBytes(data!.buffer.asUint8List());
    bytes = await image.length();
    await File('${root.path}/video.mov').writeAsBytes([1, 2, 3]);
    bridge = ReviewBridge(root, {'a': media('a'), 'b': media('b')});
  });
  tearDown(() async {
    await root.delete(recursive: true);
  });

  testWidgets(
      'review validates empty duplicate index bridge and disposed items',
      (tester) async {
    await mount(tester);
    final old = result();
    final otherBridge = ReviewBridge(root, bridge.media);
    final other = createPhotoPickerResult([
      PreparedPhoto(
          selected: const SelectedAsset(id: 'b', name: 'b'),
          media: bridge.media['b']!)
    ], otherBridge);
    for (final operation in <Future<PhotoPickerResult> Function()>[
      () => PhotoPicker.review(context, items: []),
      () => PhotoPicker.review(context,
          items: [old.items.single, old.items.single]),
      () => PhotoPicker.review(context, items: old.items, initialIndex: 1),
      () => PhotoPicker.review(context, items: old.items, confirmText: ' '),
      () => PhotoPicker.review(context, items: [...old.items, ...other.items]),
    ]) {
      await expectLater(
          operation(),
          throwsA(isA<PhotoKitException>().having(
              (e) => e.code, 'code', PhotoKitErrorCode.invalidArgument)));
    }
    await old.dispose();
    await expectLater(
        PhotoPicker.review(context, items: old.items),
        throwsA(isA<PhotoKitException>().having(
            (e) => e.code, 'code', PhotoKitErrorCode.sourceUnavailable)));
    expect(bridge.picks, 0);
    await other.dispose();
  });

  testWidgets('review confirms reordered selection without opening album',
      (tester) async {
    await tester.runAsync(() async {
      await mount(tester);
      final old = result(ids: ['a', 'b']);
      final pending = PhotoPicker.review(context,
          items: old.items, initialIndex: 1, confirmText: '使用照片');
      await settle(tester);
      expect(find.text('2 / 2'), findsOneWidget);
      expect(find.byKey(const Key('preview-edit')), findsOneWidget);
      final toggle = find.byKey(const Key('preview-selection-toggle'));
      final check =
          find.descendant(of: toggle, matching: find.byType(MediaGridCheck));
      expect(tester.widget<MediaGridCheck>(check).checked, isTrue);
      expect(tester.getSemantics(toggle).value, '已选第 2 项');
      await tester.tap(toggle);
      await settle(tester);
      expect(tester.widget<MediaGridCheck>(check).checked, isFalse);
      expect(tester.getSemantics(toggle).value, isEmpty);
      await tester.tap(find.byKey(const Key('preview-selection-done')));
      await settle(tester);
      final updated = await pending;
      expect(updated.items.map((i) => i.sourceId), ['a']);
      expect(old.items.length, 2);
      expect(old.isDisposed, false);
      expect(bridge.picks, 0);
      await updated.dispose();
      await old.dispose();
    });
  });

  testWidgets('covered confirmation returns only after host dialog closes',
      (tester) async {
    await tester.runAsync(() async {
      await mount(tester);
      final original = result();
      final pending = PhotoPicker.review(context, items: original.items);
      await settle(tester);
      bridge.preparing = Completer<void>();
      await tester.tap(find.byKey(const Key('preview-selection-done')));
      await settle(tester);
      final dialog = showDialog<void>(
          context: context,
          builder: (_) => const AlertDialog(content: Text('Host dialog')));
      await settle(tester);
      bridge.preparing!.complete();
      await settle(tester);
      expect(find.text('Host dialog'), findsOneWidget);
      Navigator.of(context).pop();
      await settle(tester);
      await dialog;
      expect(find.text('1 / 1'), findsNothing);
      final returned = await pending;
      expect(returned.items.single.sourceId, 'a');
      await returned.dispose();
      await original.dispose();
    });
  });

  testWidgets('embedded preview keeps the action bar stable on a fast return',
      (tester) async {
    await mount(tester);
    final ready = Completer<void>();
    final visit = bridge.withEditDirectory(
        root,
        () => Navigator.of(context).push<List<SelectedAsset>>(MaterialPageRoute(
              builder: (page) => PhotoPreviewScreen(
                bridge: bridge,
                assets: const [SelectedAsset(id: 'a', name: 'Photo')],
                onComplete: (_) => ready.future,
                onConfirmed: (selection) => Navigator.pop(page, selection),
              ),
            )),
        options: const PhotoPickerOptions(embeddedInHostRoute: true));
    await tester.pumpAndSettle();
    final done = find.byKey(const Key('preview-selection-done'));
    final label = find.descendant(of: done, matching: find.byType(RichText));
    expect(tester.widget<RichText>(label).text.style?.color, Colors.white);
    final fill = find.descendant(of: done, matching: find.byType(Material));
    expect(tester.widget<Material>(fill).color, const Color(0xff02c160));
    final initialBounds = tester.getRect(done);
    await tester.tap(done);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.textContaining('正在准备'), findsNothing);
    expect(find.text('取消准备'), findsNothing);
    expect(tester.getRect(done), initialBounds);
    ready.complete();
    await tester.pumpAndSettle();
    expect((await visit)!.single.id, 'a');
  });

  testWidgets(
      'embedded preview retries cloud cancellation and an error in place',
      (tester) async {
    await mount(tester);
    final cloud = Completer<void>();
    var calls = 0;
    final visit = bridge.withEditDirectory(
        root,
        () => Navigator.of(context).push<List<SelectedAsset>>(MaterialPageRoute(
              builder: (page) => PhotoPreviewScreen(
                bridge: bridge,
                assets: const [SelectedAsset(id: 'a', name: 'Photo')],
                onComplete: (_) async {
                  calls++;
                  bridge.preparation.begin(1);
                  try {
                    if (calls == 1) {
                      await bridge.preparation.waitForRead(cloud.future);
                    }
                    if (calls == 2) throw StateError('failed to read photo');
                  } finally {
                    bridge.preparation.finish();
                  }
                },
                onConfirmed: (selection) => Navigator.pop(page, selection),
              ),
            )),
        options: const PhotoPickerOptions(embeddedInHostRoute: true));
    await tester.pumpAndSettle();
    final done = find.byKey(const Key('preview-selection-done'));
    final bounds = tester.getRect(done);
    final spinner = find.byKey(const Key('picker-confirm-spinner'));
    final cancel = find.byKey(const Key('picker-cancel-confirmation'));
    await tester.tap(done);
    await tester.tap(done);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 399));
    expect(spinner, findsNothing);
    await tester.pump(const Duration(milliseconds: 1));
    expect(calls, 1);
    expect(spinner, findsOneWidget);
    expect(tester.getSize(spinner), const Size.square(16));
    expect(tester.getRect(done), bounds);
    expect(tester.getRect(cancel).center.dy, closeTo(bounds.center.dy, 1));
    expect(find.textContaining('正在准备'), findsNothing);
    expect(find.text('取消准备'), findsNothing);
    await tester.tap(cancel);
    await tester.pumpAndSettle();
    expect(spinner, findsNothing);
    expect(tester.getRect(done), bounds);
    await tester.tap(done);
    await tester.pumpAndSettle();
    expect(find.textContaining('failed to read photo'), findsOneWidget);
    cloud.complete();
    await tester.tap(done);
    await tester.pumpAndSettle();
    expect((await visit)!.single.id, 'a');
    expect(calls, 3);
  });

  testWidgets('upload size rejection keeps the selected preview open for retry',
      (tester) async {
    await mount(tester);
    final submitted = <List<String>>[];
    const selected = [
      SelectedAsset(id: 'a', name: 'A'),
      SelectedAsset(id: 'b', name: 'B'),
    ];
    final route = MaterialPageRoute<void>(
        builder: (page) => PhotoPreviewScreen(
              bridge: bridge,
              assets: selected,
              initialSelection: selected,
              onComplete: (items) async {
                submitted.add(items.map((item) => item.id).toList());
                if (submitted.length == 1) {
                  throw const PhotoUploadSizeExceeded();
                }
              },
              onConfirmed: (_) => Navigator.pop(page),
            ));
    Navigator.of(context).push(route);
    await tester.pumpAndSettle();
    final done = find.byKey(const Key('preview-selection-done'));
    await tester.tap(done);
    await tester.pumpAndSettle();
    expect(route.isCurrent, isTrue);
    expect(find.text('超过单次可上传的照片大小上限'), findsOneWidget);
    await tester.drag(find.byType(SnackBar), const Offset(0, 150));
    await tester.pumpAndSettle();
    expect(find.text('超过单次可上传的照片大小上限'), findsNothing);
    await tester.tap(find.byKey(const Key('preview-selection-toggle')));
    await tester.pump();
    await tester.tap(done);
    await tester.pumpAndSettle();
    expect(submitted, [
      ['a', 'b'],
      ['b']
    ]);
    expect(route.isActive, isFalse);
  });

  testWidgets(
      'preview owns its upload, retains it under a cover and cancels on removal',
      (tester) async {
    tester.view.padding = const FakeViewPadding(top: 47, bottom: 21);
    addTearDown(tester.view.resetPadding);
    await mount(tester);
    final pending = Completer<void>();
    final preview = MaterialPageRoute<void>(
        builder: (page) => PhotoPreviewScreen(
              bridge: bridge,
              assets: const [SelectedAsset(id: 'a', name: 'Photo')],
              onComplete: (_) async {
                final progress = bridge.preparation..begin(2, uploading: true);
                try {
                  await progress.waitForRead(pending.future);
                } finally {
                  progress.finish();
                }
              },
            ));
    final nav = Navigator.of(context);
    nav.push(preview);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('preview-selection-done')));
    await tester.pump();
    expect(find.text('正在上传…'), findsOneWidget);
    final screen =
        Offset.zero & (tester.view.physicalSize / tester.view.devicePixelRatio);
    expect(
        tester.getRect(find.byKey(const Key('picker-upload-overlay'))), screen);
    expect(tester.getCenter(find.byKey(const Key('picker-upload-card'))),
        screen.center);
    // A tap on the obscured toolbar or bottom selection controls stays in this attempt.
    await tester.tapAt(screen.topLeft + const Offset(24, 56));
    await tester.tapAt(screen.bottomRight - const Offset(32, 32));
    await tester.pump();
    expect(find.text('取消上传'), findsOneWidget);
    bridge.preparation.reportUpload(completed: 1);
    await tester.pump();
    expect(find.text('正在上传… 1/2'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pump();
    expect(preview.isCurrent, isTrue);
    final cover = MaterialPageRoute<void>(builder: (_) => const Scaffold());
    nav.push(cover);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump(const Duration(milliseconds: 400));
    expect(bridge.preparation.isCancelled, isFalse);
    nav.pop();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.text('取消上传'));
    await tester.pumpAndSettle();
    expect(preview.isCurrent, isTrue);
    await tester.tap(find.byKey(const Key('preview-selection-done')));
    await tester.pump();
    var cancelled = false;
    bridge.preparation.whenCancelled!.then((_) => cancelled = true);
    nav.removeRoute(preview);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();
    expect(cancelled, isTrue);
    pending.complete();
  });

  testWidgets('cancel preparation keeps the selection available to retry',
      (tester) async {
    await tester.runAsync(() async {
      await mount(tester);
      final original = result(ids: ['a', 'b']);
      final pending = PhotoPicker.review(context, items: original.items);
      await settle(tester);
      bridge.preparing = Completer<void>();
      await tester.tap(find.byKey(const Key('preview-selection-done')));
      await settle(tester);
      expect(find.textContaining('1/2'), findsOneWidget);
      await tester.tap(find.text('取消准备'));
      await settle(tester);
      // The native reader is still blocked. The user can already select or retry.
      expect(find.text('完成 (2)'), findsOneWidget);
      expect(find.text('取消准备'), findsNothing);
      bridge.preparing!.complete();
      await settle(tester);
      bridge.preparing = null;
      await tester.tap(find.byKey(const Key('preview-selection-done')));
      await settle(tester);
      final returned = await pending;
      expect(returned.items.map((item) => item.sourceId), ['a', 'b']);
      await returned.dispose();
      await original.dispose();
    });
  });

  testWidgets('review preparation failure stays on page and retries',
      (tester) async {
    await tester.runAsync(() async {
      await mount(tester);
      final old = result();
      final pending = PhotoPicker.review(context, items: old.items);
      await settle(tester);
      bridge.failPreparation = true;
      await tester.tap(find.byKey(const Key('preview-selection-done')));
      await settle(tester);
      expect(find.textContaining('review preparation failed'), findsOneWidget);
      expect(find.byKey(const Key('preview-selection-done')), findsOneWidget);
      bridge.failPreparation = false;
      await tester.tap(find.byKey(const Key('preview-selection-done')));
      await settle(tester);
      final updated = await pending;
      expect(updated.isCancelled, false);
      await updated.dispose();
      await old.dispose();
    });
  });

  testWidgets(
      'review borrows inherited draft after source disposal and retains new result',
      (tester) async {
    await tester.runAsync(() async {
      final session =
          await EditDraftStore(Directory('${root.path}/.photo_kit_drafts'))
              .createSession();
      final copy = await image.copy('${session.directory.path}/edit.png');
      final old = result(
          drafts: {session},
          edit: PhotoEditResult(
              sourceAssetId: 'a',
              path: copy.path,
              width: 4,
              height: 4,
              bytes: bytes,
              sourceSha256: '',
              recipe: PhotoEditRecipe()));
      await session.release();
      await mount(tester);
      final pending = PhotoPicker.review(context, items: old.items);
      await old.dispose();
      await settle(tester);
      expect(await copy.exists(), true);
      await tester.tap(find.byKey(const Key('preview-selection-done')));
      await settle(tester);
      final updated = await pending;
      expect(updated.items.single.isEdited, true);
      expect(await copy.exists(), true);
      await updated.dispose();
      expect(await copy.exists(), false);
    });
  });
  testWidgets(
      'editing then cancelling review does not change old item or leak new draft',
      (tester) async {
    await tester.runAsync(() async {
      await mount(tester);
      final old = result();
      final pending = PhotoPicker.review(context, items: old.items);
      await settle(tester);
      await tester.tap(find.byKey(const Key('preview-edit')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('editor-apply')));
      await settle(tester);
      await settle(tester);
      expect(find.text('已编辑 · 静态照片'), findsOneWidget);
      expect(bridge.edits, 1,
          reason: 'editor must use owning bridge and active draft scope');
      final drafts = Directory('${root.path}/.photo_kit_drafts');
      final created = await drafts
          .list(recursive: true)
          .where((f) => f.path.endsWith('edited.png'))
          .toList();
      expect(created, isNotEmpty);
      expect(old.items.single.isEdited, false);
      await tester.pageBack();
      await settle(tester);
      final cancelled = await pending;
      expect(cancelled.isCancelled, true);
      expect(old.items.single.isEdited, false);
      for (final file in created) {
        expect(await file.exists(), false);
      }
      expect(await image.exists(), true);
      await old.dispose();
    });
  });

  testWidgets(
      'live toggle cancels privately and confirmation creates static delivery',
      (tester) async {
    await tester.runAsync(() async {
      bridge.media['a'] = media('a', live: true);
      await mount(tester);
      final old = result();
      var pending = PhotoPicker.review(context, items: old.items);
      await settle(tester);
      await tester.tap(find.byKey(const Key('preview-motion-toggle')));
      await tester.pageBack();
      await settle(tester);
      expect((await pending).isCancelled, true);
      expect(old.items.single.kind, PhotoKind.live);
      pending = PhotoPicker.review(context, items: old.items);
      await settle(tester);
      await tester.tap(find.byKey(const Key('preview-motion-toggle')));
      await tester.tap(find.byKey(const Key('preview-selection-done')));
      await settle(tester);
      await settle(tester);
      final updated = await pending;
      expect(updated.items.single.kind, PhotoKind.still);
      expect(old.items.single.kind, PhotoKind.live);
      expect(bridge.edits, 1);
      await updated.dispose();
      await old.dispose();
    });
  });

  testWidgets(
      'captured items review from owned snapshot and persisted packages cannot edit',
      (tester) async {
    await tester.runAsync(() async {
      await mount(tester);
      final captured = createPhotoPickerResult([
        PreparedPhoto(
            selected:
                SelectedAsset(id: 'a', name: 'a', capture: bridge.media['a']),
            media: bridge.media['a']!)
      ], bridge);
      final pending = PhotoPicker.review(context, items: captured.items);
      await settle(tester);
      await tester.tap(find.byKey(const Key('preview-selection-done')));
      await settle(tester);
      final updated = await pending;
      expect(bridge.inspections, 0,
          reason: 'the old capture lookup may already be cleared');
      final package =
          await updated.persistTo(Directory('${root.path}/packages'));
      await expectLater(
          PhotoPicker.review(context, items: package.items),
          throwsA(isA<PhotoKitException>().having(
              (e) => e.code, 'code', PhotoKitErrorCode.sourceUnavailable)));
      await updated.dispose();
      await captured.dispose();
    });
  });
}
