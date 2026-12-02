import 'dart:io';

import 'media_asset.dart';

class _ImageRead {
  late final Future<MediaAsset> result;
  MediaAsset? ready;
  bool claimed = false;
}

/// One picker visit. The preview, selection warm-up and confirmation share
/// each Photos export. Reads made solely for deselected items can be discarded.
class CurrentAlbumImageReads {
  CurrentAlbumImageReads(this._export);

  final Future<MediaAsset> Function(String) _export;
  final _reads = <String, _ImageRead>{};
  final _queued = <String>{};
  Set<String> _selected = {};
  int _active = 0;
  bool _closed = false;

  void select(Iterable<String> ids, {required bool paused}) {
    if (_closed) return;
    _selected = ids.toSet();
    _queued.clear();
    for (final id in _reads.keys.toList()) {
      _discardIfUnused(id, _reads[id]!);
    }
    if (paused) return;
    _queued.addAll(_selected.where((id) => !_reads.containsKey(id)));
    _startNext();
  }

  void _startNext() {
    // Full-resolution photos may be large. Limit simultaneous background
    // exports while allowing a local photo to start alongside an iCloud read.
    while (_queued.isNotEmpty && _active < 2) {
      final id = _queued.first;
      _queued.remove(id);
      if (_reads.containsKey(id)) continue;
      _active++;
      _start(id).result.then<void>((_) {}, onError: (Object _, StackTrace __) {
        // A foreground read can retry, and reports any persistent error.
      }).whenComplete(() {
        _active--;
        _startNext();
      });
    }
  }

  _ImageRead _start(String id) {
    final read = _ImageRead();
    _reads[id] = read;
    read.result = _export(id).then((image) {
      read.ready = image;
      _discardIfUnused(id, read);
      return image;
    }, onError: (Object error, StackTrace stack) {
      if (identical(_reads[id], read)) _reads.remove(id);
      Error.throwWithStackTrace(error, stack);
    });
    return read;
  }

  void _discardIfUnused(String id, _ImageRead read) {
    final path = read.ready?.stillPath;
    if (read.claimed ||
        _selected.contains(id) ||
        path == null ||
        !identical(_reads[id], read)) {
      return;
    }
    _reads.remove(id);
    // The exporter validated this file inside its own unique draft directory.
    // The visit's draft cleanup also handles interrupted or failed deletions.
    File(path).parent.delete(recursive: true).ignore();
  }

  Future<MediaAsset> read(String id) {
    if (_closed) return Future.error(StateError('照片选择已结束。'));
    _queued.remove(id);
    final read = _reads[id] ?? _start(id);
    read.claimed = true;
    return read.result;
  }

  Future<MediaAsset> readCurrent(
      String id, Future<bool> Function(MediaAsset) isCurrent) async {
    final prior = _reads[id];
    if (prior == null) return read(id);
    final image = await read(id);
    if (await isCurrent(image)) return image;
    if (identical(_reads[id], prior)) _reads.remove(id);
    return read(id);
  }

  void close() {
    _closed = true;
    _selected.clear();
    _queued.clear();
    // Draft ownership handles completed files and outstanding native writers.
    _reads.clear();
  }
}
