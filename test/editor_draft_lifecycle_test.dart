import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:live_photo_kit/src/media/edit_draft_store.dart';
import 'package:live_photo_kit/src/media/media_asset.dart';
import 'package:live_photo_kit/src/media/photo_edit.dart';
import 'package:live_photo_kit/src/media/photo_editor_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late MediaAsset asset;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('editor-draft-');
    final recorder = ui.PictureRecorder();
    ui.Canvas(recorder).drawColor(const ui.Color(0xff00ff00), ui.BlendMode.src);
    final picture = recorder.endRecording();
    final image = await picture.toImage(4, 4);
    final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
    image.dispose();
    picture.dispose();
    final file = await File('${root.path}/source.png')
        .writeAsBytes(bytes!.buffer.asUint8List());
    asset = MediaAsset.fromMap({
      'assetId': 'source',
      'format': 'still',
      'status': 'still',
      'resources': [
        {
          'path': file.path,
          'name': 'source.png',
          'mimeType': 'image/png',
          'role': 'originalPhoto',
          'isOriginal': true,
          'bytes': await file.length()
        }
      ]
    });
  });
  tearDown(() async {
    await root.delete(recursive: true);
  });

  test('render finishing after picker exits cannot leak its directory',
      () async {
    final session =
        await EditDraftStore(Directory('${root.path}/.photo_kit_drafts'))
            .createSession();
    final rendering = PhotoEditorService().render(
        asset: asset, recipe: PhotoEditRecipe(), directory: session.directory);
    await session.release();
    final result = await rendering;
    expect(result.bytes, greaterThan(0));
    expect(await session.directory.exists(), false);
    expect(await File('${root.path}/source.png').exists(), true);
  });

  test('late render cannot recreate an already released session', () async {
    final session =
        await EditDraftStore(Directory('${root.path}/.photo_kit_drafts'))
            .createSession();
    await session.release();
    await expectLater(
        PhotoEditorService().render(
            asset: asset,
            recipe: PhotoEditRecipe(),
            directory: session.directory),
        throwsA(anything));
    expect(await session.directory.exists(), false);
  });
}
