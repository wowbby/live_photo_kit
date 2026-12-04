import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_photo_kit/src/api/photo_picker.dart';
import 'package:live_photo_kit/src/media/media_asset.dart';
import 'package:live_photo_kit/src/media/media_bridge.dart';
import 'package:live_photo_kit/src/media/photo_edit.dart';
import 'package:live_photo_kit/src/media/photo_preparation.dart';
import 'package:live_photo_kit/src/ui/photo_editor_screen.dart';

class _Selection extends MediaBridge {
  _Selection(this.root, this.platform, this.liveFormat, this.image, this.movie,
      {this.retryCancelled = false});

  final Directory root;
  @override
  final String platform;
  final String liveFormat;
  final File image, movie;
  final bool retryCancelled;
  int cancellations = 0;
  final inspections = <String>[];

  PhotoEditResult copy(String id) => PhotoEditResult(
        sourceAssetId: id,
        path: image.path,
        width: 120,
        height: 80,
        bytes: image.lengthSync(),
        sourceSha256: '',
        recipe: PhotoEditRecipe(),
      );

  @override
  Future<Directory> exportDirectory() async => root;

  @override
  Future<List<SelectedAsset>?> pick(
      BuildContext context, List<SelectedAsset> selected,
      {int maxAssets = 9,
      String completionLabel = '完成',
      bool enableCamera = false,
      bool saveCapturedToAlbum = false,
      Future<void> Function(List<SelectedAsset>)? onConfirm}) async {
    final items = [
      const SelectedAsset(id: 'live', name: 'live'),
      const SelectedAsset(id: 'video', name: 'video'),
      const SelectedAsset(id: 'still', name: 'still'),
      SelectedAsset(id: 'edited', name: 'edited', edit: copy('edited')),
      SelectedAsset(
          id: 'off',
          name: 'off',
          motionEnabled: false,
          staticCopy: copy('off')),
    ];
    try {
      await onConfirm!(items);
    } on PhotoPreparationCancelled {
      cancellations++;
      if (!retryCancelled) return null;
      await onConfirm!(items);
    }
    return items;
  }

  @override
  Future<T> withRetainedResources<T>(
          MediaAsset asset, Future<T> Function() action) =>
      action();

  @override
  Future<MediaAsset> inspectForSubmission(String id) async {
    inspections.add(id);
    final live = id == 'live' || id == 'off';
    final video = id == 'video';
    Map<String, Object> resource(
            File file, String role, String mime, bool original) =>
        {
          'path': file.path,
          'role': role,
          'mimeType': mime,
          'bytes': file.lengthSync(),
          'name': file.uri.pathSegments.last,
          'isOriginal': original,
        };
    return MediaAsset.fromMap({
      'assetId': id,
      'platform': platform,
      'format': live
          ? liveFormat
          : video
              ? 'video'
              : 'still',
      'status': live || video ? 'verified' : 'still',
      'exportReady': true,
      'stillPath': image.path,
      if (live || video) 'videoPath': movie.path,
      'resources': [
        resource(
            image, video ? 'poster' : 'originalPhoto', 'image/png', !video),
        if (live || video)
          resource(
              movie, live ? 'pairedVideo' : 'originalVideo', 'video/mp4', true),
        if (live && liveFormat == 'motionPhoto')
          resource(image, 'originalContainer', 'image/png', true),
      ],
    });
  }
}

class _OpenAlbum extends _Selection {
  _OpenAlbum(Directory dir, File still, File video)
      : super(dir, 'ios', 'livePhoto', still, video);

  final route = Completer<List<SelectedAsset>?>();
  final ready = Completer<void>();
  late Future<void> Function(List<SelectedAsset>) confirm;
  final versions = <String, String>{};
  int retained = 0;
  Future<void> Function(String id)? beforeRetain;

  @override
  Future<List<SelectedAsset>?> pick(
      BuildContext context, List<SelectedAsset> selected,
      {int maxAssets = 9,
      String completionLabel = '完成',
      bool enableCamera = false,
      bool saveCapturedToAlbum = false,
      Future<void> Function(List<SelectedAsset>)? onConfirm}) async {
    confirm = onConfirm!;
    ready.complete();
    return route.future;
  }

  @override
  Future<MediaAsset> inspectForSubmission(String id) async =>
      MediaAsset.fromMap({
        ...(await super.inspectForSubmission(id)).toMap(),
        'metadata': {
          if (versions.containsKey(id)) 'sourceVersion': versions[id]
        }
      });

  @override
  Future<T> withRetainedResources<T>(
      MediaAsset asset, Future<T> Function() action) async {
    await beforeRetain?.call(asset.assetId);
    retained++;
    try {
      return await action();
    } finally {
      retained--;
    }
  }
}

void main() {
  late Directory root;
  late File image, movie;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('ess-still-crop-');
    final recorder = ui.PictureRecorder();
    Canvas(recorder).drawColor(Colors.blue, BlendMode.src);
    final picture = recorder.endRecording();
    final rendered = await picture.toImage(120, 80);
    final data = await rendered.toByteData(format: ui.ImageByteFormat.png);
    image = await File('${root.path}/image.png')
        .writeAsBytes(data!.buffer.asUint8List());
    movie = await File('${root.path}/movie.mp4').writeAsBytes([4, 2]);
    rendered.dispose();
    picture.dispose();
  });
  tearDown(() => root.delete(recursive: true));

  Future<void> wait(WidgetTester tester, bool Function() ready) async {
    for (var frame = 0; frame < 120; frame++) {
      await tester.pump(const Duration(milliseconds: 40));
      await Future<void>.delayed(const Duration(milliseconds: 10));
      if (ready()) return;
    }
    fail('Picker did not reach the expected state');
  }

  testWidgets(
      'cancelling an in-flight native retain skips the rest of the batch',
      (tester) async {
    await tester.pumpWidget(const SizedBox());
    final context = tester.element(find.byType(SizedBox));
    await tester.runAsync(() async {
      // Exercise both snapshot protection and delivery-file validation.
      for (final slowCall in [1, 3]) {
        final bridge = _OpenAlbum(root, image, movie);
        final started = Completer<void>(), resume = Completer<void>();
        final calls = <String>[];
        bridge.beforeRetain = (id) async {
          calls.add(id);
          if (calls.length == slowCall) {
            started.complete();
            await resume.future;
          }
        };
        final visit = openUploadingPhotoPicker(context,
            bridge: bridge,
            options: const PhotoPickerOptions(),
            uploadSelection: (_, __) async => fail('unexpected upload'));
        await bridge.ready.future;
        final pending = expectLater(
            bridge.confirm(const [
              SelectedAsset(id: 'one', name: 'one'),
              SelectedAsset(id: 'two', name: 'two')
            ]),
            throwsA(isA<PhotoPreparationCancelled>()));
        await started.future.timeout(const Duration(seconds: 3));
        bridge.preparation.cancel();
        resume.complete();
        await pending;
        expect(calls, hasLength(slowCall));
        expect(bridge.retained, 0);
        bridge.route.complete(null);
        expect((await visit).isCancelled, isTrue);
      }
    });
  });

  testWidgets(
      'rejects forced still cropping with editing disabled before picking',
      (tester) async {
    late BuildContext context;
    await tester.pumpWidget(MaterialApp(home: Builder(builder: (value) {
      context = value;
      return const Scaffold();
    })));
    final bridge = _Selection(root, 'ios', 'livePhoto', image, movie);
    await expectLater(
        openPhotoPicker(context,
            bridge: bridge,
            options: const PhotoPickerOptions(
                requireStillCropOnConfirm: true, allowEditing: false)),
        throwsA(isA<PhotoKitException>().having(
            (error) => error.code, 'code', PhotoKitErrorCode.invalidArgument)));
    expect(bridge.inspections, isEmpty);
    expect(find.byType(PhotoEditorScreen), findsNothing);
  });

  testWidgets(
      'upload retries keep completed crops and recheck each current source',
      (tester) async {
    late BuildContext context;
    await tester.pumpWidget(MaterialApp(home: Builder(builder: (value) {
      context = value;
      return const Scaffold();
    })));
    await tester.runAsync(() async {
      // A trailing byte lets the test change PNG contents without changing its size.
      await image.writeAsBytes([0], mode: FileMode.append);
      final bridge = _OpenAlbum(root, image, movie)
        ..versions['a'] = 'version-1';
      final files = <List<String>>[];
      final picker = openUploadingPhotoPicker(context,
          options: const PhotoPickerOptions(requireStillCropOnConfirm: true),
          bridge: bridge, uploadSelection: (items, activity) async {
        expect(activity.isUploading, true);
        expect(bridge.retained, items.length);
        files.add(items.map((i) => i.deliveryFiles.single.path).toList());
        if (files.length <= 2) throw StateError('retry');
      });
      await bridge.ready.future;
      const initial = [
        SelectedAsset(id: 'a', name: 'a'),
        SelectedAsset(id: 'b', name: 'b'),
      ];
      Future<void> editor(String id, {bool cancel = false}) async {
        final done = find.byKey(const Key('editor-apply')).hitTestable();
        await wait(tester, () {
          final shown = find.byType(PhotoEditorScreen).evaluate().lastOrNull;
          if (shown == null ||
              (shown.widget as PhotoEditorScreen).selected.id != id) {
            return false;
          }
          final route = ModalRoute.of(shown);
          return route?.isCurrent == true &&
              route?.animation?.isCompleted == true &&
              done.evaluate().length == 1 &&
              tester.widget<TextButton>(done).onPressed != null;
        });
        await tester.tap(cancel
            ? find.byKey(const Key('editor-cancel')).hitTestable()
            : done);
      }

      final cancelled = expectLater(
          bridge.confirm(initial), throwsA(isA<PhotoPreparationCancelled>()));
      await editor('a');
      await editor('b', cancel: true);
      await cancelled;
      expect(files, isEmpty);
      final failed = expectLater(
          bridge.confirm(initial), throwsA(isA<PhotoKitException>()));
      // The first crop survived cancelling the second.
      await editor('b');
      await wait(tester, () => files.isNotEmpty);
      await failed;

      // A Photos version change invalidates even an identical byte rendition.
      bridge.versions['a'] = 'version-2';
      final again = expectLater(
          bridge.confirm(initial), throwsA(isA<PhotoKitException>()));
      await editor('a');
      await wait(tester, () => files.length == 2);
      await again;
      expect(files[0][0], isNot(files[1][0]));
      expect(files[0][1], files[1][1]);

      // New preview edits take precedence. A source with no version may be
      // replaced in-place; the editor hashes the source each time it renders.
      final changed = await image.readAsBytes();
      changed.last = 1;
      await image.writeAsBytes(changed);
      final last = [
        initial[0].withEdit(bridge.copy('a')),
        initial[1],
        const SelectedAsset(id: 'new', name: 'new')
      ];
      final success = bridge.confirm(last);
      await editor('b');
      await editor('new');
      await wait(tester, () => files.length == 3);
      await success;
      bridge.route.complete(last);
      final result = await picker;
      expect(result.isCancelled, false);
      expect(files.last.first, image.path);
      expect(files.last[1], isNot(files[1][1]));
      expect(result.items.map((i) => i.sourceId), ['a', 'b', 'new']);
      await result.dispose();
      expect(bridge.retained, 0);
    });
  });

  testWidgets('removing the album while cropping closes only its active editor',
      (tester) async {
    late BuildContext context;
    await tester.pumpWidget(MaterialApp(home: Builder(builder: (value) {
      context = value;
      return const Scaffold();
    })));
    await tester.runAsync(() async {
      final bridge = _OpenAlbum(root, image, movie);
      var uploads = 0;
      final picker = openUploadingPhotoPicker(context,
          bridge: bridge,
          options: const PhotoPickerOptions(requireStillCropOnConfirm: true),
          uploadSelection: (_, __) async {
        uploads++;
      });
      await bridge.ready.future;
      final attempt = expectLater(
          bridge.confirm([const SelectedAsset(id: 'still', name: 'still')]),
          throwsA(isA<PhotoPreparationCancelled>()));
      await wait(
          tester, () => find.byType(PhotoEditorScreen).evaluate().isNotEmpty);
      bridge.route.complete(null);
      await wait(
          tester, () => find.byType(PhotoEditorScreen).evaluate().isEmpty);
      await attempt;
      expect((await picker).isCancelled, true);
      expect(uploads, 0);
      expect(bridge.retained, 0);
      expect(context.mounted, true);
    });
  });

  testWidgets('route exit cancels an active upload and awaits its file readers',
      (tester) async {
    late BuildContext context;
    await tester.pumpWidget(MaterialApp(home: Builder(builder: (value) {
      context = value;
      return const Scaffold();
    })));
    await tester.runAsync(() async {
      final bridge = _OpenAlbum(root, image, movie);
      final reading = Completer<void>();
      final drained = Completer<void>();
      var closed = false;
      final picker = openUploadingPhotoPicker(context,
          bridge: bridge, options: const PhotoPickerOptions(),
          uploadSelection: (_, activity) async {
        reading.complete();
        await drained.future;
        // A late success cannot win after the route has been removed.
      }).whenComplete(() => closed = true);
      await bridge.ready.future;
      final attempt = expectLater(
          bridge.confirm([const SelectedAsset(id: 'still', name: 'still')]),
          throwsA(isA<PhotoPreparationCancelled>()));
      await reading.future;
      final session = await bridge.editDirectory();
      final cancelled = bridge.preparation.whenCancelled!;
      bridge.route.complete(null);
      await cancelled;
      expect(closed, false);
      expect(bridge.retained, 1);
      expect(session.existsSync(), true);
      drained.complete();
      await attempt;
      expect((await picker).isCancelled, true);
      expect(bridge.retained, 0);
      expect(session.existsSync(), false);
    });
  });

  for (final (platform, format) in [
    ('ios', 'livePhoto'),
    ('android', 'motionPhoto'),
    ('ohos', 'movingPhoto'),
  ]) {
    testWidgets(
        '$platform confirms only the unedited still in a mixed selection',
        (tester) async {
      late BuildContext context;
      await tester.pumpWidget(MaterialApp(home: Builder(builder: (value) {
        context = value;
        return const Scaffold();
      })));
      await tester.runAsync(() async {
        final bridge = _Selection(root, platform, format, image, movie,
            retryCancelled: platform == 'android');
        final done = find.byKey(const Key('editor-apply'));
        final editor = find.byType(PhotoEditorScreen);
        bool published = false;
        final pending = openPhotoPicker(context,
                bridge: bridge,
                options: const PhotoPickerOptions(
                    albumMode: PhotoMediaMode.photoAndVideo,
                    requireStillCropOnConfirm: true))
            .whenComplete(() => published = true);
        Future<void> waitForEditor() async {
          await wait(tester, () {
            final current = editor.evaluate().lastOrNull;
            final route = current == null ? null : ModalRoute.of(current);
            return route?.isCurrent == true &&
                route?.animation?.isCompleted == true &&
                done.hitTestable().evaluate().length == 1 &&
                tester.widget<TextButton>(done.hitTestable()).onPressed != null;
          });
          expect(
              (editor.evaluate().last.widget as PhotoEditorScreen).selected.id,
              'still');
          expect(find.text('原比例'), findsOneWidget);
        }

        await waitForEditor();
        if (bridge.retryCancelled) {
          await tester.tap(find.byKey(const Key('editor-cancel')));
          await wait(tester, () => bridge.cancellations == 1);
          expect(published, false);
          await waitForEditor();
        }
        final saved =
            ModalRoute.of<PhotoEditResult>(editor.evaluate().last)!.popped;
        final dragCrop = platform == 'ios';
        if (dragCrop) {
          final bounds = tester.getRect(find.byKey(const Key('editor-canvas')));
          final pan = await tester.startGesture(bounds.centerRight);
          await pan.moveBy(Offset(-bounds.width / 8, 0));
          await tester.pump();
          await pan.moveBy(Offset(-bounds.width / 8, 0));
          await tester.pump();
          await pan.up();
          await tester.pump();
        }
        await tester.tap(done.hitTestable());
        await wait(tester, () => published);
        final result = await pending;
        expect(result.items.map((i) => i.sourceId),
            ['live', 'video', 'still', 'edited', 'off']);
        expect(result.items.map((i) => i.kind), [
          PhotoKind.live,
          PhotoKind.video,
          PhotoKind.still,
          PhotoKind.still,
          PhotoKind.still
        ]);
        expect(result.items.first.deliveryFiles.map((f) => f.role),
            [PhotoFileRole.image, PhotoFileRole.video]);
        expect(result.items[1].deliveryFiles.single.path, movie.path);
        final edited = result.items[2];
        expect(edited.isEdited, true);
        expect(edited.deliveryFiles.single.path, isNot(image.path));
        expect(edited.deliveryFiles.single.mimeType, 'image/png');
        final edit = (await saved)!;
        expect(edit.recipe.crop.left, 0);
        expect(edit.recipe.crop.right, closeTo(dragCrop ? .75 : 1.0, .001));
        final codec = await ui.instantiateImageCodec(
            await File(edited.deliveryFiles.single.path).readAsBytes());
        final frame = await codec.getNextFrame();
        expect(frame.image.width, dragCrop ? 90 : 120);
        expect(frame.image.height, 80);
        frame.image.dispose();
        codec.dispose();
        expect(result.items[3].deliveryFiles.single.path, image.path);
        expect(result.items[4].deliveryFiles.single.path, image.path);
        expect(bridge.inspections.where((id) => id == 'live').length,
            bridge.cancellations + 1);
        await result.dispose();
        expect(File(edited.deliveryFiles.single.path).existsSync(), false);
      });
    });
  }
}
