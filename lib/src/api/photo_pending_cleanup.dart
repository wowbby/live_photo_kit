part of 'photo_picker.dart';

const _pendingMarker = '.photo-kit-pending.json';

Future<void> _markPending(Directory directory) =>
    File(p.join(directory.path, _pendingMarker)).writeAsString(
        jsonEncode({
          'owner': 'live_photo_kit',
          'schemaVersion': 1,
          'createdAt': DateTime.now().toUtc().toIso8601String(),
          'processId': pid,
        }),
        flush: true);

Future<int> _cleanupPending(Directory directory,
    {required Duration maxAge}) async {
  if (maxAge.isNegative) {
    throw const PhotoKitException(
        PhotoKitErrorCode.invalidArgument, '暂存保留时间不能为负数。');
  }
  try {
    if (await FileSystemEntity.type(directory.path, followLinks: false) !=
        FileSystemEntityType.directory) {
      return 0;
    }
    final cutoff = DateTime.now().toUtc().subtract(maxAge);
    var removed = 0;
    await for (final entry in directory.list(followLinks: false)) {
      if (entry is! Directory ||
          !p.basename(entry.path).startsWith(_pendingPrefix)) {
        continue;
      }
      try {
        final marker = File(p.join(entry.path, _pendingMarker));
        if (await FileSystemEntity.type(marker.path, followLinks: false) !=
                FileSystemEntityType.file ||
            await marker.length() > 4096) {
          continue;
        }
        final data = jsonDecode(await marker.readAsString());
        if (data is! Map ||
            data['owner'] != 'live_photo_kit' ||
            data['schemaVersion'] != 1 ||
            data['processId'] is! int ||
            data['processId'] == pid ||
            data['createdAt'] is! String) {
          continue;
        }
        final created = DateTime.tryParse(data['createdAt'] as String);
        if (created == null || created.isAfter(cutoff)) continue;
        await entry.delete(recursive: true);
        removed++;
      } on FormatException {
        // An invalid marker does not authorize deletion.
      } on FileSystemException {
        // Leave inaccessible data for a later explicit cleanup.
      }
    }
    return removed;
  } catch (error) {
    throw _kitError(error, fallback: PhotoKitErrorCode.storageFailure);
  }
}
