import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;
import 'support/failing_directory.dart';
import 'package:live_photo_kit/src/media/edit_draft_store.dart';
import 'package:live_photo_kit/src/media/photo_submission.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_photo_kit/live_photo_kit.dart';
import 'package:live_photo_kit/src/api/photo_picker.dart'
    show openPhotoPicker, createPhotoPickerResult;
import 'package:live_photo_kit/src/media/media_asset.dart';
import 'package:live_photo_kit/src/media/media_bridge.dart';
import 'package:live_photo_kit/src/media/photo_edit.dart';

class DraftBridge extends MediaBridge {
  DraftBridge(this.root, this.source);
  final Directory root;
  final File source;
  bool cancel = false;
  bool makeEdit = true;
  final paths = <String>[];
  Future<void> Function()? beforeReturn;
  Future<void> Function()? beforeLease;
  Future<void> Function()? beforeInspect;
  Future<void>? detachedConfirmation;
  Object? confirmationError;
  bool cancelDuringConfirmation = false;
  @override
  Future<Directory> exportDirectory() async => root;
  @override
  Future<T> withRetainedResources<T>(
      MediaAsset asset, Future<T> Function() action) async {
    await beforeLease?.call();
    return action();
  }

  @override
  Future<MediaAsset> inspect(String id, {bool refresh = false}) async {
    await beforeInspect?.call();
    return MediaAsset.fromMap({
      'assetId': 'a',
      'format': 'still',
      'status': 'still',
      'stillPath': source.path,
      'exportReady': true,
      'resources': [
        {
          'path': source.path,
          'name': 'a.jpg',
          'role': 'originalPhoto',
          'mimeType': 'image/jpeg',
          'bytes': await source.length(),
          'isOriginal': true
        }
      ]
    });
  }

  @override
  Future<List<SelectedAsset>?> pick(
      BuildContext context, List<SelectedAsset> selected,
      {int maxAssets = 9,
      String completionLabel = '完成',
      bool enableCamera = false,
      bool saveCapturedToAlbum = false,
      Future<void> Function(List<SelectedAsset>)? onConfirm}) async {
    var item = selected.isEmpty
        ? const SelectedAsset(id: 'a', name: 'a.jpg')
        : selected.single;
    if (makeEdit) {
      final directory = await editDirectory();
      // Exercise pruning a replaced edit from this same visit.
      for (var n = 0; n < 2; n++) {
        final job = await directory.createTemp('photo_edit_');
        final file = await File('${job.path}/edited.png').writeAsBytes([8, 9]);
        paths.add(file.path);
        item = item.withEdit(PhotoEditResult(
            sourceAssetId: 'a',
            path: file.path,
            width: 1,
            height: 1,
            bytes: 2,
            sourceSha256: 'source',
            recipe: PhotoEditRecipe()));
      }
    }
    await beforeReturn?.call();
    if (cancelDuringConfirmation) {
      detachedConfirmation = onConfirm!([item.withMotionEnabled(false)])
          .catchError((Object error) {
        confirmationError = error;
      });
      return null;
    }
    if (cancel) return null;
    await onConfirm?.call([item]);
    return [item];
  }
}

void main() {
  late Directory root;
  late File source;
  late BuildContext context;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('draft-api-');
    source = await File('${root.path}/original.jpg').writeAsBytes([1, 2, 3, 4]);
  });
  tearDown(() async {
    await root.delete(recursive: true);
  });
  Future<void> mount(WidgetTester tester) async {
    await tester.pumpWidget(MaterialApp(home: Builder(builder: (value) {
      context = value;
      return const SizedBox();
    })));
  }

  testWidgets('cancel removes only current visit edits', (tester) async {
    await mount(tester);
    await tester.runAsync(() async {
      final business =
          await File('${root.path}/business.png').writeAsBytes([1]);
      final bridge = DraftBridge(root, source)..cancel = true;
      final result = await openPhotoPicker(context, bridge: bridge);
      expect(result.isCancelled, true);
      for (final path in bridge.paths) {
        expect(await File(path).exists(), false);
      }
      expect(await business.exists(), true);
      expect(await source.exists(), true);
    });
  });

  testWidgets('failed pruning cannot discard a confirmed picker result',
      (tester) async {
    await mount(tester);
    await tester.runAsync(() async {
      final parentZone = Zone.current;
      var fail = true;
      var failures = 0;
      await IOOverrides.runZoned(() async {
        final bridge = DraftBridge(root, source);
        final result = await openPhotoPicker(context, bridge: bridge);
        expect(result.isCancelled, false);
        expect(result.items.single.previewFile.path, bridge.paths.last);
        expect(await File(bridge.paths.last).exists(), true);
        expect(failures, greaterThan(0));
        fail = false;
        await result.dispose();
        expect(await File(bridge.paths.last).exists(), false);
      },
          fseGetType: (path, followLinks) => parentZone
              .run(() => FileSystemEntity.type(path, followLinks: followLinks)),
          createDirectory: (path) =>
              FailingDirectory(parentZone.run(() => Directory(path)), (path) {
                if (fail && path.contains('/photo_edit_')) {
                  failures++;
                  return true;
                }
                return false;
              }));
    });
  });

  testWidgets('failed physical deletion does not make dispose fail forever',
      (tester) async {
    await mount(tester);
    await tester.runAsync(() async {
      final parentZone = Zone.current;
      var failures = 0;
      await IOOverrides.runZoned(() async {
        final session =
            await EditDraftStore(Directory('${root.path}/.photo_kit_drafts'))
                .createSession();
        final job = await session.directory.createTemp('photo_edit_');
        final copy = await File('${job.path}/edit.png').writeAsBytes([8, 9]);
        final bridge = DraftBridge(root, source);
        final result = createPhotoPickerResult(
            [
              PreparedPhoto(
                  selected: SelectedAsset(
                      id: 'a',
                      name: 'a',
                      edit: PhotoEditResult(
                          sourceAssetId: 'a',
                          path: copy.path,
                          width: 1,
                          height: 1,
                          bytes: 2,
                          sourceSha256: '',
                          recipe: PhotoEditRecipe())),
                  media: await bridge.inspect('a'))
            ],
            bridge,
            drafts: {session});
        await session.release();
        await result.dispose();
        await result.dispose();
        expect(result.isDisposed, true);
        expect(failures, greaterThan(0));
        await expectLater(
            result.persistTo(root), throwsA(isA<PhotoKitException>()));
      },
          fseGetType: (path, followLinks) => parentZone
              .run(() => FileSystemEntity.type(path, followLinks: followLinks)),
          createDirectory: (path) =>
              FailingDirectory(parentZone.run(() => Directory(path)), (path) {
                if (path.contains('/session_') &&
                    !path.contains('/photo_edit_')) {
                  failures++;
                  return true;
                }
                return false;
              }));
    });
  });
  testWidgets(
      'completed visit prunes replaced edit, dispose preserves persisted package',
      (tester) async {
    await mount(tester);
    await tester.runAsync(() async {
      final bridge = DraftBridge(root, source);
      final result = await openPhotoPicker(context, bridge: bridge);
      expect(await File(bridge.paths.first).exists(), false);
      expect(await File(bridge.paths.last).exists(), true);
      final package =
          await result.persistTo(Directory('${root.path}/packages'));
      await result.dispose();
      await result.dispose();
      expect(result.isDisposed, true);
      expect(await File(bridge.paths.last).exists(), false);
      expect(
          (await PhotoPackage.open(Directory(package.directory)))
              .items
              .single
              .isEdited,
          true);
      expect(await source.exists(), true);
      await expectLater(
          result.persistTo(root), throwsA(isA<PhotoKitException>()));
    });
  });
  testWidgets('inherited selection survives disposing previous result',
      (tester) async {
    await mount(tester);
    await tester.runAsync(() async {
      final bridge = DraftBridge(root, source);
      final first = await openPhotoPicker(context, bridge: bridge);
      bridge.makeEdit = false;
      final second = await openPhotoPicker(context,
          bridge: bridge, initialSelection: first.items);
      await first.dispose();
      expect(await File(bridge.paths.last).exists(), true);
      await second.dispose();
      expect(await File(bridge.paths.last).exists(), false);
    });
  });
  testWidgets('cancelled reselect cannot delete previous result edit',
      (tester) async {
    await mount(tester);
    await tester.runAsync(() async {
      final bridge = DraftBridge(root, source);
      final first = await openPhotoPicker(context, bridge: bridge);
      final old = bridge.paths.last;
      bridge.cancel = true;
      final cancelled = await openPhotoPicker(context,
          bridge: bridge, initialSelection: first.items);
      expect(cancelled.isCancelled, true);
      expect(await File(old).exists(), true);
      expect(await File(bridge.paths.last).exists(), false);
      await first.dispose();
      expect(await File(old).exists(), false);
    });
  });
  testWidgets(
      'dispose during persist delays file deletion until copying completes',
      (tester) async {
    await mount(tester);
    await tester.runAsync(() async {
      final bridge = DraftBridge(root, source);
      final result = await openPhotoPicker(context, bridge: bridge);
      final entered = Completer<void>();
      final resume = Completer<void>();
      bridge.beforeLease = () async {
        entered.complete();
        await resume.future;
      };
      final persist = result.persistTo(Directory('${root.path}/packages'));
      await entered.future;
      await result.dispose();
      expect(await File(bridge.paths.last).exists(), true);
      resume.complete();
      final package = await persist;
      expect(await File(bridge.paths.last).exists(), false);
      expect(
          await File(package.items.single.deliveryFiles.single.path).exists(),
          true);
    });
  });
  testWidgets(
      'reselect holds inherited drafts even if old result is disposed in flight',
      (tester) async {
    await mount(tester);
    await tester.runAsync(() async {
      final bridge = DraftBridge(root, source);
      final first = await openPhotoPicker(context, bridge: bridge);
      bridge.makeEdit = false;
      bridge.beforeReturn = () async {
        await first.dispose();
        expect(await File(bridge.paths.last).exists(), true);
      };
      final second = await openPhotoPicker(context,
          bridge: bridge, initialSelection: first.items);
      expect(await File(bridge.paths.last).exists(), true);
      await second.dispose();
      expect(await File(bridge.paths.last).exists(), false);
    });
  });
  testWidgets('failed persistence retains drafts for retry', (tester) async {
    await mount(tester);
    await tester.runAsync(() async {
      final bridge = DraftBridge(root, source);
      final result = await openPhotoPicker(context, bridge: bridge);
      final invalid =
          await File('${root.path}/not-a-directory').writeAsString('keep');
      await expectLater(result.persistTo(Directory(invalid.path)),
          throwsA(isA<PhotoKitException>()));
      expect(result.isDisposed, false);
      expect(await File(bridge.paths.last).exists(), true);
      final package = await result.persistTo(Directory('${root.path}/retry'));
      await result.dispose();
      expect(await File(package.manifestPath).exists(), true);
      expect(await invalid.readAsString(), 'keep');
    });
  });
  testWidgets('disposed unedited results cannot be selected again',
      (tester) async {
    await mount(tester);
    await tester.runAsync(() async {
      final bridge = DraftBridge(root, source)..makeEdit = false;
      final result = await openPhotoPicker(context, bridge: bridge);
      await result.dispose();
      await expectLater(
          openPhotoPicker(context,
              bridge: bridge, initialSelection: result.items),
          throwsA(isA<PhotoKitException>()));
      expect(await source.exists(), true);
    });
  });
  testWidgets(
      'forced route removal waits for confirmation then reclaims automatic copy',
      (tester) async {
    await mount(tester);
    await tester.runAsync(() async {
      final recorder = ui.PictureRecorder();
      ui.Canvas(recorder)
          .drawColor(const ui.Color(0xff00ff00), ui.BlendMode.src);
      final picture = recorder.endRecording();
      final image = await picture.toImage(4, 4);
      final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
      await source.writeAsBytes(bytes!.buffer.asUint8List());
      image.dispose();
      picture.dispose();
      final entered = Completer<void>();
      final resume = Completer<void>();
      final bridge = DraftBridge(root, source)
        ..makeEdit = false
        ..cancelDuringConfirmation = true;
      bridge.beforeInspect = () async {
        entered.complete();
        await resume.future;
      };
      var returned = false;
      final picking = openPhotoPicker(context, bridge: bridge).then((result) {
        returned = true;
        return result;
      });
      await entered.future;
      await Future<void>.delayed(const Duration(milliseconds: 30));
      final returnedBeforeConfirmation = returned;
      resume.complete();
      final result = await picking;
      await bridge.detachedConfirmation;
      expect(returnedBeforeConfirmation, false);
      expect(result.isCancelled, true);
      expect(bridge.confirmationError, isNull);
      expect(await Directory('${root.path}/.edits').exists(), false);
      expect(await Directory('${root.path}/.photo_kit_drafts').list().toList(),
          isEmpty);
    });
  });
}
