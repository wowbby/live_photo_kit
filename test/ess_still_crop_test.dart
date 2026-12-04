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
