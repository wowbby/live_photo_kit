import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

/// Owns only marked sessions inside the dedicated `.photo_kit_drafts` root.
class EditDraftStore {
  EditDraftStore(Directory root) : root = Directory(_key(root.path));

  final Directory root;
  static final Map<String, EditDraftSession> _active = {};
  static final Set<String> _creating = {};
  static final Set<String> _cleaning = {};
  static const _markerName = '.owner.json';
  static const _lockName = '.lock';

  static String _key(String path) => p.normalize(p.absolute(path));

  static bool _inUse(String key) =>
      _creating.contains(key) || _active.containsKey(key);

  /// Pins a renderer synchronously, before its first asynchronous operation.
  /// Only the exact active session path is accepted, never descendants/aliases.
  static EditDraftWriteLease? retainDirectory(Directory directory) {
    final key = _key(directory.path);
    final session = _active[key];
    if (session == null || session._owners == 0 || session._closed) {
      // A late UI callback must never recreate a managed directory after its
      // owner released it. Unmanaged destinations still support the legacy API.
      if (session != null ||
          (p.basename(p.dirname(key)) == '.photo_kit_drafts' &&
              p.basename(key).startsWith('session_'))) {
        throw StateError('Draft session has been released');
      }
      return null;
    }
    session._writers++;
    return EditDraftWriteLease._(session);
  }

  Future<EditDraftSession> createSession() async {
    final type = await FileSystemEntity.type(root.path, followLinks: false);
    if (type != FileSystemEntityType.notFound &&
        type != FileSystemEntityType.directory) {
      throw FileSystemException(
          'Draft root must be a real directory', root.path);
    }
    await root.create(recursive: true);
    final directory = await root.createTemp('session_');
    final key = _key(directory.path);
    // Protect the directory before publishing its marker. POSIX locks belong
    // to the process, so they cannot exclude another cleanup in this isolate.
    _creating.add(key);
    RandomAccessFile? lock;
    try {
      lock = await File(p.join(directory.path, _lockName))
          .open(mode: FileMode.append);
      await lock.lock(FileLock.exclusive);
      await File(p.join(directory.path, _markerName)).writeAsString(
          jsonEncode({
            'owner': 'live_photo_kit',
            'schemaVersion': 1,
            'processId': pid,
            'createdAt': DateTime.now().toUtc().toIso8601String(),
          }),
          flush: true);
      final session = EditDraftSession._(directory, lock);
      _active[key] = session;
      return session;
    } catch (_) {
      await lock?.close();
      if (await directory.exists()) await directory.delete(recursive: true);
      rethrow;
    } finally {
      _creating.remove(key);
    }
  }

  /// Returns the number of recognized expired sessions removed.
  /// Unknown, active, locked or symbolic-link entries are always preserved.
  Future<int> cleanup({Duration maxAge = const Duration(days: 7)}) async {
    if (maxAge.isNegative) throw ArgumentError.value(maxAge, 'maxAge');
    if (await FileSystemEntity.type(root.path, followLinks: false) !=
        FileSystemEntityType.directory) {
      return 0;
    }
    final cutoff = DateTime.now().toUtc().subtract(maxAge);
    var removed = 0;
    await for (final entity in root.list(followLinks: false)) {
      if (entity is! Directory ||
          !p.basename(entity.path).startsWith('session_')) {
        continue;
      }
      final key = _key(entity.path);
      if (_inUse(key) || !_cleaning.add(key)) continue;
      RandomAccessFile? lock;
      try {
        if (!await _expired(entity, cutoff)) continue;
        if (_inUse(key)) continue;
        final lockFile = File(p.join(entity.path, _lockName));
        if (await FileSystemEntity.type(lockFile.path, followLinks: false) !=
            FileSystemEntityType.file) {
          continue;
        }
        // Recheck after every filesystem await before opening the lock file:
        // closing any descriptor can release this process's existing lock.
        if (_inUse(key)) continue;
        lock = await lockFile.open(mode: FileMode.append);
        // Nonblocking: another process can continue rendering indefinitely.
        await lock.lock(FileLock.exclusive);
        if (!await _expired(entity, cutoff)) continue;
        if (_inUse(key)) continue;
        await entity.delete(recursive: true);
        removed++;
      } on FileSystemException {
        // Concurrent removal, a held lock, or inaccessible data is not ours to fix.
      } finally {
        await lock?.close();
        _cleaning.remove(key);
      }
    }
    return removed;
  }

  static Future<bool> _expired(Directory directory, DateTime cutoff) async {
    if (await FileSystemEntity.type(directory.path, followLinks: false) !=
        FileSystemEntityType.directory) {
      return false;
    }
    final marker = File(p.join(directory.path, _markerName));
    if (await FileSystemEntity.type(marker.path, followLinks: false) !=
        FileSystemEntityType.file) {
      return false;
    }
    // A marker is tiny; malformed/unrecognized files never grant ownership.
    if (await marker.length() > 4096) return false;
    try {
      final value = jsonDecode(await marker.readAsString());
      if (value is! Map<String, dynamic> ||
          value['owner'] != 'live_photo_kit' ||
          value['schemaVersion'] != 1 ||
          value['createdAt'] is! String) {
        return false;
      }
      // fcntl locks are process-wide, while the registry is isolate-local.
      // Never open another isolate's lock: even closing it would drop that
      // engine's protection. A crashed isolate is reclaimed after app restart.
      if (value['processId'] == pid) return false;
      final created = DateTime.tryParse(value['createdAt'] as String);
      return created != null && !created.isAfter(cutoff);
    } on FormatException {
      return false;
    }
  }
}

/// Reference-counted ownership of the temporary edit files in one picker flow.
class EditDraftSession {
  EditDraftSession._(this.directory, this._lock);

  final Directory directory;
  final RandomAccessFile _lock;
  int _owners = 1;
  int _writers = 0;
  bool _closed = false;
  Set<String>? _pendingKeep;
  Future<void> _tail = Future<void>.value();

  void retain() {
    if (_owners == 0 || _closed) {
      throw StateError('Draft session has been released');
    }
    _owners++;
  }

  /// Decrements ownership immediately. An outstanding writer delays deletion.
  /// Failed physical deletion leaves an inactive marked session for cleanup.
  Future<void> release() {
    if (_owners == 0) return _tail;
    _owners--;
    return _enqueue(_settle);
  }

  /// Keeps whole renderer jobs containing the supplied files or directories.
  /// A later call replaces the previous keep set while writers are active.
  Future<void> prune(Set<String> keepPaths) {
    if (_closed || _owners == 0) return Future<void>.value();
    _pendingKeep = keepPaths.map(EditDraftStore._key).toSet();
    return _enqueue(_settle);
  }

  Future<void> _enqueue(Future<void> Function() action) {
    final operation = _tail.then((_) => action());
    _tail = operation.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    return operation;
  }

  Future<void> _settle() async {
    if (_closed || _writers != 0) return;
    if (_owners == 0) {
      _closed = true;
      try {
        if (await FileSystemEntity.type(directory.path, followLinks: false) ==
            FileSystemEntityType.directory) {
          await directory.delete(recursive: true);
        }
      } finally {
        try {
          await _lock.close();
        } finally {
          EditDraftStore._active.remove(EditDraftStore._key(directory.path));
        }
      }
      return;
    }
    final keep = _pendingKeep;
    if (keep == null) return;
    await for (final entity in directory.list(followLinks: false)) {
      // A writer may have pinned this session while directory enumeration yielded.
      if (_writers != 0 || !identical(_pendingKeep, keep)) return;
      final capture = entity is File &&
          RegExp(r'^capture-[0-9]+-[0-9]+\.(?:jpg|mp4)$')
              .hasMatch(p.basename(entity.path));
      if (!capture &&
          (entity is! Directory ||
              !(p.basename(entity.path).startsWith('photo_edit_') ||
                  p.basename(entity.path).startsWith('album_image_')))) {
        continue;
      }
      final job = EditDraftStore._key(entity.path);
      if (!keep.any((path) => path == job || p.isWithin(job, path))) {
        try {
          await entity.delete(recursive: true);
        } on FileSystemException {
          // A confirmed selection must survive a failed housekeeping deletion.
          // The last owner or a later expired-session cleanup reclaims leftovers.
        }
      }
    }
    if (identical(_pendingKeep, keep)) _pendingKeep = null;
  }
}

/// Independent, idempotent pin for an asynchronous renderer.
class EditDraftWriteLease {
  EditDraftWriteLease._(this._session);
  EditDraftSession? _session;

  Future<void> release() {
    final session = _session;
    if (session == null) return Future<void>.value();
    _session = null;
    session._writers--;
    return session._enqueue(session._settle);
  }
}
