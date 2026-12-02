import 'dart:io';
import 'dart:async';
import 'package:live_photo_kit/src/api/photo_picker.dart'
    show capturePhotoResult;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_photo_kit/live_photo_kit.dart';
import 'package:live_photo_kit/src/media/media_bridge.dart';

class _CaptureBridge extends MediaBridge {
  _CaptureBridge(this.root);
  final Directory root;
  @override
  Future<Directory> exportDirectory() async => root;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('live_photo_kit/media');
  late Directory root;
  final calls = <MethodCall>[];
  setUp(() async {
    root = await Directory.systemTemp.createTemp('capture-test-');
    calls.clear();
  });
  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    await root.delete(recursive: true);
  });
  test('camera and album saving default to disabled', () {
    expect(const PhotoPickerOptions().enableCamera, false);
    expect(const PhotoPickerOptions().saveCapturedToAlbum, false);
  });
  test(
      'capture uses managed destination, preserves original and forwards album policy',
      () async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (call.method != 'capturePhoto') {
        throw StateError('Unexpected native call');
      }
      final path = (call.arguments as Map)['destinationPath'] as String;
      await File(path).writeAsBytes([1, 2, 3]);
      return {
        'path': path,
        'mimeType': 'image/jpeg',
        'width': 10,
        'height': 20,
        'bytes': 3,
        'albumSaved': false,
        'albumSaveError': 'denied'
      };
    });
    final bridge = MediaBridge();
    await bridge.withEditDirectory(root, () async {
      final photo = (await bridge.capturePhoto(saveToAlbum: true))!;
      expect(photo.capture!.isMotion, false);
      final inspected = await bridge.inspect(photo.id, refresh: true);
      expect(inspected.resources.single.isOriginal, true);
      expect(inspected.warnings, ['denied']);
      await bridge.withRetainedResources(inspected, () async {});
      expect((calls.single.arguments as Map)['saveToAlbum'], true);
    });
  });
  test('cancelled camera produces no selection and no leftover file', () async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      await File((call.arguments as Map)['destinationPath'] as String)
          .writeAsBytes([1]);
      return null;
    });
    final bridge = MediaBridge();
    await bridge.withEditDirectory(root, () async {
      expect(await bridge.capturePhoto(), isNull);
      expect(await root.list().toList(), isEmpty);
    });
  });
  test(
      'public capture retains draft, persists status and disposes only its draft',
      () async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      final path = (call.arguments as Map)['destinationPath'] as String;
      expect((call.arguments as Map)['saveToAlbum'], true);
      expect(await File(path).exists(), false);
      await File(path).writeAsBytes([1, 2, 3]);
      return {
        'path': path,
        'mimeType': 'image/jpeg',
        'width': 10,
        'height': 20,
        'bytes': 3,
        'albumSaved': false,
        'albumSaveError': 'permission denied'
      };
    });
    final result =
        await capturePhotoResult(_CaptureBridge(root), saveToAlbum: true);
    final item = result.items.single;
    expect(item.kind, PhotoKind.still);
    expect(item.isEdited, false);
    expect(item.captureInfo!.saveRequested, true);
    expect(item.captureInfo!.savedToAlbum, false);
    expect(await File(item.previewFile.path).exists(), true);
    final saved = await result.persistTo(Directory('${root.path}/saved'));
    await result.dispose();
    expect(await File(item.previewFile.path).exists(), false);
    final restored = await PhotoPackage.open(Directory(saved.directory));
    expect(restored.items.single.captureInfo!.saveError, 'permission denied');
    expect(await File(restored.items.single.previewFile.path).readAsBytes(),
        [1, 2, 3]);
  });
  test('camera cancellation releases session and failure maps to storage error',
      () async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (_) async => null);
    expect((await capturePhotoResult(_CaptureBridge(root))).isCancelled, true);
    final drafts = Directory('${root.path}/.photo_kit_drafts');
    expect(await drafts.list().toList(), isEmpty);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (_) async {
      throw PlatformException(code: 'storage_failed', message: 'disk full');
    });
    await expectLater(
        capturePhotoResult(_CaptureBridge(root)),
        throwsA(isA<PhotoKitException>()
            .having((e) => e.code, 'code', PhotoKitErrorCode.storageFailure)));
    expect(await drafts.list().toList(), isEmpty);
  });
  test('closing session waits for pending camera, rejects concurrent capture',
      () async {
    final native = Completer<Object?>();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (_) => native.future);
    final bridge = _CaptureBridge(root);
    var closed = false;
    late Future<SelectedAsset?> capture;
    final scope = bridge.withEditDirectory(root, () async {
      capture = bridge.capturePhoto();
      expect(
          () => bridge.capturePhoto(),
          throwsA(
              isA<PlatformException>().having((e) => e.code, 'code', 'busy')));
    }).then((_) => closed = true);
    await Future<void>.delayed(Duration.zero);
    expect(closed, false);
    native.complete(null);
    await capture;
    await scope;
    expect(closed, true);
  });
}
