import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:live_photo_kit/live_photo_kit.dart';
import 'package:live_photo_kit/src/api/photo_picker.dart'
    show createPhotoPickerResult;
import 'package:live_photo_kit/src/media/media_asset.dart';
import 'package:live_photo_kit/src/media/media_bridge.dart';
import 'package:live_photo_kit/src/media/photo_edit.dart';
import 'package:live_photo_kit/src/media/photo_submission.dart';

class LeaseBridge extends MediaBridge {
  int retained = 0;
  int released = 0;
  bool unavailable = false;
  @override
  Future<T> withRetainedResources<T>(
      MediaAsset asset, Future<T> Function() action) async {
    if (unavailable) throw StateError('expired');
    retained++;
    try {
      return await action();
    } finally {
      released++;
    }
  }
}

class RacingBridge extends MediaBridge {
  RacingBridge(this.laterPath);
  final String laterPath;
  final active = <String>{};
  bool? protectedWhenCopyStarted;
  @override
  Future<T> withRetainedResources<T>(
      MediaAsset asset, Future<T> Function() action) async {
    active.add(asset.assetId);
    if (asset.assetId == 'a') {
      scheduleMicrotask(() {
        protectedWhenCopyStarted = active.contains('b');
        if (!protectedWhenCopyStarted!) File(laterPath).deleteSync();
      });
    }
    try {
      return await action();
    } finally {
      active.remove(asset.assetId);
    }
  }
}

void main() {
  late Directory source;
  late Directory target;
  late LeaseBridge bridge;
  setUp(() async {
    source = await Directory.systemTemp.createTemp('kit-source-');
    target = await Directory.systemTemp.createTemp('kit-target-');
    bridge = LeaseBridge();
  });
  tearDown(() async {
    await source.delete(recursive: true);
    await target.delete(recursive: true);
  });

  Future<PreparedPhoto> photo(String id,
      {bool live = false, bool edit = false, bool unavailable = false}) async {
    final image =
        await File('${source.path}/$id.jpg').writeAsBytes([1, 2, 3, 4]);
    final video = await File('${source.path}/$id.mov').writeAsBytes([5, 6, 7]);
    final copy = await File('${source.path}/$id-edit.png').writeAsBytes([8, 9]);
    final resources = [
      {
        'path': image.path,
        'name': '$id.jpg',
        'role': 'originalPhoto',
        'mimeType': 'image/jpeg',
        'bytes': 4,
        'isOriginal': true
      },
      if (live)
        {
          'path': video.path,
          'name': '$id.mov',
          'role': 'pairedVideo',
          'mimeType': 'video/quicktime',
          'bytes': 3,
          'isOriginal': true
        },
    ];
    return PreparedPhoto(
      selected: SelectedAsset(
          id: id,
          name: '$id.jpg',
          edit: edit
              ? PhotoEditResult(
                  sourceAssetId: id,
                  path: copy.path,
                  width: 1,
                  height: 1,
                  bytes: 2,
                  sourceSha256: 'source',
                  recipe: PhotoEditRecipe())
              : null),
      media: MediaAsset.fromMap({
        'assetId': id,
        'platform': 'ios',
        'format': live ? 'livePhoto' : 'still',
        'status': unavailable
            ? 'unavailable'
            : live
                ? 'verified'
                : 'still',
        'displayName': '$id.jpg',
        'stillPath': image.path,
        if (live) 'videoPath': video.path,
        'canPreview': live,
        'exportReady': !unavailable,
        'resources': resources
      }),
    );
  }

  test('edited live delivers only static while preserving original pair',
      () async {
    final result = createPhotoPickerResult(
        [await photo('a', live: true, edit: true)], bridge);
    final item = result.items.single;
    expect(item.kind, PhotoKind.still);
    expect(item.sourceFormat, PhotoSourceFormat.appleLivePhoto);
    expect(item.deliveryFiles.single.mimeType, 'image/png');
    expect(item.originalFiles.length, 2);
    expect(item.isEdited, true);
    expect(item.isTemporary, true);
    expect(() => result.items.clear(), throwsUnsupportedError);
  });

  test('native motion delivers pair and persists byte-identically with lease',
      () async {
    final result =
        createPhotoPickerResult([await photo('a', live: true)], bridge);
    final package = await result.persistTo(target);
    expect(package.items.single.kind, PhotoKind.live);
    expect(package.items.single.isTemporary, false);
    expect(await File('${package.directory}/.photo-kit-pending.json').exists(),
        false);
    expect(package.items.single.deliveryFiles.length, 2);
    expect(bridge.retained, 1);
    expect(bridge.released, 1);
    await source.delete(recursive: true);
    await source.create();
    final reopened = await PhotoPackage.open(Directory(package.directory));
    expect(
        await File(reopened.items.single.deliveryFiles.first.path)
            .readAsBytes(),
        [1, 2, 3, 4]);
    expect(
        reopened.items.single.deliveryFiles.last.mimeType, 'video/quicktime');
    final manifest = await File(package.manifestPath).readAsString();
    expect(manifest.contains(source.path), false);
    expect(manifest.contains(target.path), false);
  });

  test('later file failure rolls back whole batch and releases leases',
      () async {
    final first = await photo('a');
    final second = await photo('b');
    await File(second.media.stillPath!).delete();
    final keep =
        await File('${target.path}/business.txt').writeAsString('keep');
    await expectLater(
        createPhotoPickerResult([first, second], bridge).persistTo(target),
        throwsA(isA<PhotoKitException>()));
    expect(await target.list().map((e) => e.path).toList(), [keep.path]);
    expect(bridge.retained, bridge.released);
  });

  test('expired resource lease refuses publishing', () async {
    final result = createPhotoPickerResult([await photo('a')], bridge);
    bridge.unavailable = true;
    await expectLater(
        result.persistTo(target), throwsA(isA<PhotoKitException>()));
    expect(await target.list().isEmpty, true);
  });

  test('edited copy persists without an unavailable original', () async {
    final result = createPhotoPickerResult(
        [await photo('a', live: true, edit: true, unavailable: true)], bridge);
    expect(result.items.single.originalFiles, isEmpty);
    final package = await result.persistTo(target);
    expect(package.items.single.deliveryFiles.single.mimeType, 'image/png');
    expect(bridge.retained, 0);
  });

  test('caller may persist edited delivery without originals', () async {
    final result = createPhotoPickerResult(
        [await photo('a', live: true, edit: true)], bridge);
    bridge.unavailable = true;
    final package = await result.persistTo(target, includeOriginals: false);
    expect(package.items.single.originalFiles, isEmpty);
    expect(bridge.retained, 0);
  });

  test('restoring rejects corrupted stored content', () async {
    final package = await createPhotoPickerResult([await photo('a')], bridge)
        .persistTo(target);
    await File(package.items.single.deliveryFiles.first.path)
        .writeAsBytes([4, 3, 2, 1]);
    await expectLater(
        PhotoPackage.open(Directory(package.directory)),
        throwsA(isA<PhotoKitException>()
            .having((e) => e.code, 'code', PhotoKitErrorCode.invalidPackage)));
  });

  test('reopened filenames are safe even when manifest names are tampered',
      () async {
    final package = await createPhotoPickerResult([await photo('a')], bridge)
        .persistTo(target);
    final file = File(package.manifestPath);
    final manifest =
        jsonDecode(await file.readAsString()) as Map<String, dynamic>;
    final item = (manifest['items'] as List).single;
    for (final name in [
      '../escape.jpg',
      r'C:\outside.jpg',
      '..',
      '\u0000bad\n.jpg'
    ]) {
      item['name'] = name;
      for (final resource in [
        ...item['deliveryFiles'],
        ...item['originalFiles'],
        item['previewFile']
      ]) {
        resource['name'] = name;
      }
      await file.writeAsString(jsonEncode(manifest));
      final reopened = await PhotoPackage.open(Directory(package.directory));
      for (final safe in [
        reopened.items.single.name,
        reopened.items.single.deliveryFiles.single.name
      ]) {
        expect(safe, isNotEmpty);
        expect(safe, isNot(anyOf('.', '..')));
        expect(RegExp(r'[\x00-\x1f\x7f/\\:]').hasMatch(safe), false);
      }
    }
  });

  test(
      'pending cleanup preserves current process, unknown, fresh, and linked data',
      () async {
    Future<Directory> pending(String suffix,
        {int? process, bool old = true, bool marked = true}) async {
      final directory =
          await Directory('${target.path}/.pending-photo-$suffix').create();
      await File('${directory.path}/payload').writeAsBytes([1]);
      if (marked) {
        await File('${directory.path}/.photo-kit-pending.json')
            .writeAsString(jsonEncode({
          'owner': 'live_photo_kit',
          'schemaVersion': 1,
          'processId': process ?? pid + 1,
          'createdAt': DateTime.now()
              .subtract(Duration(days: old ? 10 : 0))
              .toUtc()
              .toIso8601String(),
        }));
      }
      return directory;
    }

    final stale = await pending('stale');
    final active = await pending('active', process: pid);
    final unknown = await pending('unknown', marked: false);
    final fresh = await pending('fresh', old: false);
    final outside = await Directory('${source.path}/outside').create();
    await Link('${target.path}/.pending-photo-link').create(outside.path);
    expect(await PhotoPackage.cleanupPending(target), 1);
    expect(await stale.exists(), false);
    for (final directory in [active, unknown, fresh, outside]) {
      expect(await directory.exists(), true);
    }
    await expectLater(
        PhotoPackage.cleanupPending(target,
            maxAge: const Duration(seconds: -1)),
        throwsA(isA<PhotoKitException>()));
  });

  test('restoring rejects traversal and symlinks', () async {
    final package = await createPhotoPickerResult([await photo('a')], bridge)
        .persistTo(target);
    final manifestFile = File(package.manifestPath);
    final manifest =
        jsonDecode(await manifestFile.readAsString()) as Map<String, dynamic>;
    final items = manifest['items'] as List;
    (items.first['deliveryFiles'] as List).first['path'] = '../outside.jpg';
    await manifestFile.writeAsString(jsonEncode(manifest));
    await expectLater(PhotoPackage.open(Directory(package.directory)),
        throwsA(isA<PhotoKitException>()));
  });

  test('restoring rejects a symbolic link even with identical bytes', () async {
    final package = await createPhotoPickerResult([await photo('a')], bridge)
        .persistTo(target);
    final saved = File(package.items.single.deliveryFiles.single.path);
    final outside = await File('${source.path}/outside.jpg')
        .writeAsBytes(await saved.readAsBytes());
    await saved.delete();
    await Link(saved.path).create(outside.path);
    await expectLater(PhotoPackage.open(Directory(package.directory)),
        throwsA(isA<PhotoKitException>()));
  });

  test(
      'restoring rejects unknown schema version and contradictory delivery metadata',
      () async {
    final package = await createPhotoPickerResult([await photo('a')], bridge)
        .persistTo(target);
    final file = File(package.manifestPath);
    final original =
        jsonDecode(await file.readAsString()) as Map<String, dynamic>;
    await file.writeAsString(jsonEncode({...original, 'schemaVersion': 99}));
    await expectLater(PhotoPackage.open(Directory(package.directory)),
        throwsA(isA<PhotoKitException>()));
    final item = (original['items'] as List).single;
    (item['deliveryFiles'] as List).single['mimeType'] = 'video/quicktime';
    await file.writeAsString(jsonEncode(original));
    await expectLater(PhotoPackage.open(Directory(package.directory)),
        throwsA(isA<PhotoKitException>()));
  });

  test(
      'Android motion delivers independent pair and retains original container',
      () async {
    final base = await photo('a', live: true);
    final resources = base.media.resources.map((r) => r.toMap()).toList();
    resources.first['role'] = 'originalContainer';
    resources.last['isOriginal'] = false;
    final still =
        await File('${source.path}/standalone.jpg').writeAsBytes([4, 3, 2]);
    resources.add({
      'path': still.path,
      'name': 'standalone.jpg',
      'role': 'deliveryImage',
      'mimeType': 'image/jpeg',
      'bytes': 3,
      'isOriginal': false
    });
    final media = MediaAsset.fromMap({
      ...base.media.toMap(),
      'format': 'motionPhoto',
      'stillPath': still.path,
      'resources': resources
    });
    final result = createPhotoPickerResult(
        [PreparedPhoto(selected: base.selected, media: media)], bridge);
    expect(result.items.single.deliveryFiles.map((f) => f.role),
        [PhotoFileRole.video, PhotoFileRole.image]);
    expect(
        result.items.single.originalFiles.single.role, PhotoFileRole.container);
    final package = await result.persistTo(target);
    expect(package.items.single.deliveryFiles.length, 2);
    expect(
        (await PhotoPackage.open(Directory(package.directory)))
            .items
            .single
            .kind,
        PhotoKind.live);
  });

  test('v2 persists video metadata and rejects duplicate live roles', () async {
    final base = await photo('metadata', live: true);
    final media = MediaAsset.fromMap({
      ...base.media.toMap(),
      'metadata': {
        'videoCodec': 'video/avc',
        'width': 640,
        'height': 360,
        'durationUs': 2500000,
        'frameRate': 30,
        'rotationDegrees': 90,
        'hasAudio': false
      }
    });
    final result = createPhotoPickerResult(
        [PreparedPhoto(selected: base.selected, media: media)], bridge);
    final package = await result.persistTo(target);
    final manifest = File(package.manifestPath);
    final data =
        jsonDecode(await manifest.readAsString()) as Map<String, dynamic>;
    expect(data['schemaVersion'], 2);
    final restored = await PhotoPackage.open(Directory(package.directory));
    expect(restored.items.single.videoInfo!.codec, 'h264');
    expect(restored.items.single.videoInfo!.durationMs, 2500);
    final item = (data['items'] as List).single as Map;
    item['deliveryFiles'] = [item['previewFile'], item['previewFile']];
    await manifest.writeAsString(jsonEncode(data));
    await expectLater(PhotoPackage.open(Directory(package.directory)),
        throwsA(isA<PhotoKitException>()));
  });

  test('motion disabled delivers automatic static copy and preserves the pair',
      () async {
    final base = await photo('a', live: true, edit: true);
    final selected = SelectedAsset(
        id: 'a',
        name: 'a.jpg',
        motionEnabled: false,
        staticCopy: base.selected.edit);
    final result = createPhotoPickerResult(
        [PreparedPhoto(selected: selected, media: base.media)], bridge);
    expect(result.items.single.kind, PhotoKind.still);
    expect(result.items.single.isEdited, false);
    expect(result.items.single.originalFiles.length, 2);
    expect(result.items.single.deliveryFiles.single.isOriginal, false);
  });

  test('all batch snapshots are retained before first copy yields', () async {
    final first = await photo('a');
    final second = await photo('b');
    final racing = RacingBridge(second.media.stillPath!);
    final result = createPhotoPickerResult([first, second], racing);
    final package = await result.persistTo(target);
    expect(package.items.length, 2);
    expect(racing.protectedWhenCopyStarted, true);
    expect(racing.active, isEmpty);
  });

  test('cancel is a distinct result and cannot create a package', () async {
    const result = PhotoPickerResult.cancelled();
    expect(result.isCancelled, true);
    expect(result.items, isEmpty);
    await expectLater(
        result.persistTo(target),
        throwsA(isA<PhotoKitException>()
            .having((e) => e.code, 'code', PhotoKitErrorCode.invalidArgument)));
    expect(await target.list().isEmpty, true);
  });
}
