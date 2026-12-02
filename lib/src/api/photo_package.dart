part of 'photo_picker.dart';

const _pendingPrefix = '.pending-photo-';
Future<PhotoPackage> _persist(List<PhotoItem> items, Directory root,
    {required bool includeOriginals}) async {
  Directory? stage;
  try {
    await root.create(recursive: true);
    stage = await root.createTemp(_pendingPrefix);
    await _markPending(stage);
    final entries = <Map<String, Object?>>[];
    await _withBatchResources(items, includeOriginals: includeOriginals,
        action: () async {
      for (var index = 0; index < items.length; index++) {
        final item = items[index];
        Future<void> copyItem() async {
          final stored = <String, Map<String, Object?>>{};
          final folder = Directory(p.join(stage!.path, 'items', '$index'));
          await folder.create(recursive: true);
          Future<Map<String, Object?>> copy(PhotoFile file) async {
            final previous = stored[file.path];
            if (previous != null) return previous;
            if (file.path.isEmpty || file.bytes <= 0) {
              throw const FileSystemException('无效资源。');
            }
            // Names from platform metadata never become path components.
            final extension = _extension(file.mimeType);
            final destination =
                File(p.join(folder.path, '${stored.length}$extension'));
            final digest = await copyVerifiedFile(
                File(file.path), destination, file.bytes);
            final entry = <String, Object?>{
              'path': p.relative(destination.path, from: stage!.path),
              'name': _safeName(file.name),
              'role': file.role.name,
              'mimeType': file.mimeType,
              'bytes': file.bytes,
              'isOriginal': file.isOriginal,
              'sha256': digest.toString()
            };
            stored[file.path] = entry;
            return entry;
          }

          final delivery = <Map<String, Object?>>[];
          for (final file in item.deliveryFiles) {
            delivery.add(await copy(file));
          }
          final originals = <Map<String, Object?>>[];
          if (includeOriginals) {
            for (final file in item.originalFiles) {
              originals.add(await copy(file));
            }
          }
          final preview = await copy(item.previewFile);
          entries.add({
            'sourceId': item.sourceId,
            'name': item.name,
            'sourceFormat': item.sourceFormat.name,
            'kind': item.kind.name,
            'isEdited': item.isEdited,
            'videoInfo': item.videoInfo?.toMap(),
            if (item.captureInfo != null)
              'captureInfo': {
                'saveRequested': item.captureInfo!.saveRequested,
                'savedToAlbum': item.captureInfo!.savedToAlbum,
                'saveError': item.captureInfo!.saveError,
              },
            'deliveryFiles': delivery,
            'originalFiles': originals,
            'previewFile': preview
          });
        }

        try {
          await copyItem();
        } catch (error) {
          throw _kitError(error,
              fallback: PhotoKitErrorCode.storageFailure,
              assetId: item.sourceId);
        }
      }
    });
    await File(p.join(stage.path, 'manifest.json')).writeAsString(
        const JsonEncoder.withIndent('  ').convert({
          'schemaVersion': 2,
          if (entries.length > 9) 'itemCount': entries.length,
          'items': entries
        }),
        flush: true);
    // Files were verified by copyVerifiedFile. Validate model conversion before
    // publication without reading every original a fourth time.
    _packageFromEntries(stage.absolute.path, entries);
    final destination = p.join(root.path,
        'photos_${p.basename(stage.path).substring(_pendingPrefix.length)}');
    stage = await stage.rename(destination);
    // Keep ownership through publication: a crash before rename must still leave
    // a reclaimable staging directory. A cleanup failure rolls back this new package.
    await File(p.join(stage.path, _pendingMarker)).delete();
    final published = _packageFromEntries(stage.absolute.path, entries);
    stage = null;
    return published;
  } catch (error) {
    if (stage != null) {
      try {
        if (await stage.exists()) await stage.delete(recursive: true);
      } on FileSystemException {
        // Keep the original failure; marked leftovers support later cleanup.
      }
    }
    throw _kitError(error, fallback: PhotoKitErrorCode.storageFailure);
  }
}

String _extension(String mime) => switch (mime) {
      'image/jpeg' => '.jpg',
      'image/png' => '.png',
      'image/heic' => '.heic',
      'image/heif' => '.heif',
      'image/avif' => '.avif',
      'image/webp' => '.webp',
      'video/mp4' => '.mp4',
      'video/quicktime' => '.mov',
      'video/webm' => '.webm',
      'video/x-matroska' => '.mkv',
      'video/3gpp' => '.3gp',
      'video/3gpp2' => '.3g2',
      'video/mpeg' => '.mpeg',
      'video/mp2t' => '.ts',
      _ => '.bin'
    };

Future<PhotoPackage> _openPackage(Directory directory) async {
  try {
    final root = await directory.resolveSymbolicLinks();
    final manifest = File(p.join(root, 'manifest.json'));
    if (await manifest.length() > 4 * 1024 * 1024) {
      throw const FormatException('清单过大。');
    }
    if (await manifest.resolveSymbolicLinks() != manifest.path) {
      throw const FormatException('清单不能为链接。');
    }
    final data =
        jsonDecode(await manifest.readAsString()) as Map<String, dynamic>;
    if (data['schemaVersion'] != 1 && data['schemaVersion'] != 2) {
      throw const FormatException('不支持的照片包版本。');
    }
    final entries = (data['items'] as List).cast<Map<String, dynamic>>();
    if (entries.isEmpty ||
        (entries.length > 9 && data['itemCount'] != entries.length)) {
      throw const FormatException('无效照片数量。');
    }
    final checked = <String>{};
    for (final entry in entries) {
      final delivery =
          (entry['deliveryFiles'] as List).cast<Map<String, dynamic>>();
      final originals =
          (entry['originalFiles'] as List).cast<Map<String, dynamic>>();
      if (delivery.isEmpty || delivery.length + originals.length > 256) {
        throw const FormatException('无效文件数量。');
      }
      final all = [
        ...delivery,
        ...originals,
        entry['previewFile'] as Map<String, dynamic>
      ];
      for (final file in all) {
        final relative = file['path'] as String;
        if (relative.isEmpty ||
            p.isAbsolute(relative) ||
            relative.contains('\\') ||
            p.split(relative).any((s) => s == '.' || s == '..') ||
            relative.contains('\u0000')) {
          throw const FormatException('照片包包含不安全路径。');
        }
        final path = p.join(root, relative);
        if (!p.isWithin(root, path) ||
            await File(path).resolveSymbolicLinks() != path) {
          throw const FormatException('资源不能越出照片包或使用链接。');
        }
        final bytes = file['bytes'];
        final hash = file['sha256'];
        if (bytes is! int ||
            bytes <= 0 ||
            hash is! String ||
            !RegExp(r'^[a-f0-9]{64}$').hasMatch(hash) ||
            await File(path).length() != bytes ||
            (checked.add('$path:$bytes:$hash') &&
                (await sha256.bind(File(path).openRead()).first).toString() !=
                    hash)) {
          throw const FormatException('照片包内容校验失败。');
        }
      }
      // Validate enums, required fields and delivery semantics, not merely JSON shape.
      final item = _itemFromEntry(root, entry);
      if (data['schemaVersion'] == 2 &&
          item.kind == PhotoKind.live &&
          (item.deliveryFiles.length != 2 ||
              item.deliveryFiles.map((f) => f.path).toSet().length != 2 ||
              item.deliveryFiles
                      .where((f) => f.role == PhotoFileRole.image)
                      .length !=
                  1 ||
              item.deliveryFiles
                      .where((f) => f.role == PhotoFileRole.video)
                      .length !=
                  1)) {
        throw const FormatException('实况交付必须是独立图片和视频。');
      }
      if (item.kind == PhotoKind.live &&
          !item.deliveryFiles.any((f) => f.role == PhotoFileRole.container) &&
          !(item.deliveryFiles.any((f) => f.role == PhotoFileRole.image) &&
              item.deliveryFiles.any((f) => f.role == PhotoFileRole.video))) {
        throw const FormatException('实况照片缺少动态资源。');
      }
      if (item.kind == PhotoKind.video &&
          (item.sourceFormat != PhotoSourceFormat.video ||
              item.isEdited ||
              item.deliveryFiles.length != 1 ||
              item.deliveryFiles.single.role != PhotoFileRole.video ||
              item.previewFile.role != PhotoFileRole.image ||
              item.previewFile.path == item.deliveryFiles.single.path)) {
        throw const FormatException('视频交付需要独立视频文件和图片封面。');
      }
      if (item.kind == PhotoKind.still &&
          (item.deliveryFiles.length != 1 ||
              item.deliveryFiles.single.role != PhotoFileRole.image)) {
        throw const FormatException('静态交付必须是一张图片。');
      }
    }
    return _packageFromEntries(root, entries);
  } catch (error) {
    throw PhotoKitException(PhotoKitErrorCode.invalidPackage, '照片包无效或文件已损坏。',
        cause: error);
  }
}

PhotoPackage _packageFromEntries(
        String root, List<Map<String, Object?>> entries) =>
    PhotoPackage._(
        root, entries.map((entry) => _itemFromEntry(root, entry)).toList());

PhotoItem _itemFromEntry(String root, Map<String, Object?> entry) {
  PhotoFile file(Object? value) {
    final data = value as Map;
    final role = PhotoFileRole.values.byName(data['role'] as String);
    final mime = data['mimeType'] as String;
    if (mime.isEmpty ||
        (role == PhotoFileRole.image && !mime.startsWith('image/')) ||
        (role == PhotoFileRole.video && !mime.startsWith('video/'))) {
      throw const FormatException('资源角色与 MIME 不一致。');
    }
    return PhotoFile._(
        path: p.join(root, data['path'] as String),
        name: _safeName(data['name'] as String),
        role: role,
        mimeType: mime,
        bytes: data['bytes'] as int,
        isOriginal: data['isOriginal'] as bool,
        sha256: data['sha256'] as String);
  }

  return PhotoItem._(
      sourceId: entry['sourceId'] as String,
      name: _safeName(entry['name'] as String),
      sourceFormat:
          PhotoSourceFormat.values.byName(entry['sourceFormat'] as String),
      kind: PhotoKind.values.byName(entry['kind'] as String),
      isEdited: entry['isEdited'] as bool,
      isTemporary: false,
      videoInfo: _readVideoInfo(entry['videoInfo']),
      captureInfo: _readCaptureInfo(entry['captureInfo']),
      deliveryFiles: (entry['deliveryFiles'] as List).map(file).toList(),
      originalFiles: (entry['originalFiles'] as List).map(file).toList(),
      previewFile: file(entry['previewFile']));
}

PhotoCaptureInfo? _readCaptureInfo(Object? value) {
  if (value == null) return null;
  if (value is! Map ||
      value['saveRequested'] is! bool ||
      value['savedToAlbum'] is! bool ||
      (value['saveError'] != null && value['saveError'] is! String)) {
    throw const FormatException('无效拍摄信息。');
  }
  return PhotoCaptureInfo(
      saveRequested: value['saveRequested'] as bool,
      savedToAlbum: value['savedToAlbum'] as bool,
      saveError: value['saveError'] as String?);
}

String _safeName(String value) {
  final safe = value.replaceAll(RegExp(r'[\x00-\x1f\x7f/\\:]'), '_').trim();
  return safe.isEmpty || safe == '.' || safe == '..' ? 'photo' : safe;
}

// Acquire the entire batch before the first asynchronous copy. Nesting keeps
// earlier leases held until all copies complete, and unwinds on any failure.
Future<T> _withBatchResources<T>(List<PhotoItem> items,
    {required bool includeOriginals, required Future<T> Function() action}) {
  Future<T> acquire(int index) async {
    if (index == items.length) return action();
    final item = items[index];
    final nativePaths =
        item._media?.resources.map((r) => r.path).toSet() ?? <String>{};
    final files = [
      ...item.deliveryFiles,
      item.previewFile,
      if (includeOriginals) ...item.originalFiles
    ];
    if (item._bridge == null ||
        !files.any((file) => nativePaths.contains(file.path))) {
      return acquire(index + 1);
    }
    var retained = false;
    try {
      return await item._bridge.withRetainedResources(item._media!, () {
        retained = true;
        return acquire(index + 1);
      });
    } catch (error) {
      if (retained) rethrow;
      throw _kitError(error,
          fallback: PhotoKitErrorCode.sourceUnavailable,
          assetId: item.sourceId);
    }
  }

  return acquire(0);
}

Future<void> _validatePreparedResult(PhotoPickerResult result) =>
    _withBatchResources(result.items, includeOriginals: false,
        action: () async {
      for (final item in result.items) {
        try {
          for (final file in {...item.deliveryFiles, item.previewFile}) {
            final stat = await File(file.path).stat();
            if (stat.type != FileSystemEntityType.file ||
                stat.size != file.bytes ||
                file.bytes <= 0) {
              throw const FileSystemException('交付文件已失效');
            }
          }
        } catch (error) {
          throw PhotoKitException(PhotoKitErrorCode.sourceUnavailable,
              '本批次照片资源已失效，请减少照片数量或重新选择后重试。',
              assetId: item.sourceId, retryable: true, cause: error);
        }
      }
    });

PhotoVideoInfo? _readVideoInfo(Object? raw) {
  if (raw == null) return null;
  final map = Map<String, Object?>.from(raw as Map);
  for (final key in ['width', 'height', 'durationMs', 'frameRate']) {
    final value = map[key];
    if (value != null &&
        (value is! num ||
            !value.isFinite ||
            value <= 0 ||
            (key != 'frameRate' && value is! int))) {
      throw const FormatException('视频尺寸或时长无效。');
    }
  }
  for (final key in ['mimeType', 'codec']) {
    if (map[key] != null && map[key] is! String) {
      throw const FormatException('视频格式无效。');
    }
  }
  for (final key in ['hasAudio', 'isHdr']) {
    if (map[key] != null && map[key] is! bool) {
      throw const FormatException('视频属性无效。');
    }
  }
  if (map['rotationDegrees'] != null && map['rotationDegrees'] is! int) {
    throw const FormatException('视频方向无效。');
  }
  return PhotoVideoInfo.fromMetadata(map);
}
