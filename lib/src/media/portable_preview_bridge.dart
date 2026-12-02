import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../ui/inline_motion_view.dart';
import 'media_asset.dart';
import 'media_bridge.dart';

/// A route-owned, lazy import cache. One copy at a time, at most two idle pairs.
/// The business downloads files; native code validates and owns playback copies.
class PortablePreviewBridge extends MediaBridge {
  static const _channel = MethodChannel('live_photo_kit/media');
  final _pending = <String, Future<MediaAsset>>{};
  final _ready = <String, MediaAsset>{};
  final _wanted = <String, int>{};
  Future<void> _tail = Future.value();
  bool _closed = false;

  Future<MediaAsset> prepare(MediaAsset source) {
    if (_closed) return Future.error(StateError('预览页面已关闭'));
    final id = source.assetId;
    _wanted.update(id, (count) => count + 1, ifAbsent: () => 1);
    final ready = _ready.remove(id);
    if (ready != null) {
      _ready[id] = ready;
      return Future.value(ready);
    }
    return _pending[id] ??= _enqueue(source);
  }

  Future<MediaAsset> _enqueue(MediaAsset source) {
    final id = source.assetId;
    final future = _tail.then((_) async {
      try {
        if (_closed || !_wanted.containsKey(id)) throw StateError('照片已离开预览区域');
        Future<Map<Object?, Object?>?> importPair() =>
            _channel.invokeMapMethod<Object?, Object?>('importLocalPair', {
              'stillPath': source.stillPath,
              'videoPath': source.videoPath,
              for (final key in const [
                'expectedStillSha256',
                'expectedVideoSha256',
                'expectedStillBytes',
                'expectedVideoBytes'
              ])
                if (source.metadata[key] != null) key: source.metadata[key],
            });
        Map<Object?, Object?>? value;
        try {
          value = await importPair();
        } on PlatformException catch (error) {
          if (error.code != 'cache_full') rethrow;
          final idle =
              _ready.keys.where((key) => !_wanted.containsKey(key)).toList();
          if (idle.isEmpty) rethrow;
          for (final key in idle) {
            await _release(_ready.remove(key)!);
          }
          if (_closed || !_wanted.containsKey(id)) {
            throw StateError('照片已离开预览区域');
          }
          value =
              await importPair(); // Budget retry once, before any file copy starts.
        }
        if (value == null) throw StateError('未返回可播放资源');
        final asset = MediaAsset.fromMap(value);
        if (_closed) {
          await _release(asset);
          throw StateError('预览页面已关闭');
        }
        if (!asset.canPreview) {
          await _release(asset);
          throw StateError('导入资源无法动态播放');
        }
        _ready[id] = asset;
        _trim();
        return asset;
      } finally {
        _pending.remove(id);
      }
    });
    _tail = future.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    return future;
  }

  void releaseView(String id) {
    final count = _wanted[id] ?? 0;
    if (count <= 1) {
      _wanted.remove(id);
    } else {
      _wanted[id] = count - 1;
    }
    _trim();
  }

  void _trim() {
    for (final id in _ready.keys.toList()) {
      if (_ready.length <= 2) break;
      if (!_wanted.containsKey(id)) unawaited(_release(_ready.remove(id)!));
    }
  }

  Future<void> _release(MediaAsset asset) async {
    try {
      await _channel.invokeMethod<void>(
          'releaseImportedPair', {'assetId': asset.assetId});
    } on PlatformException {
      /* Engine teardown also owns all import leases. */
    } on MissingPluginException {
      /* No surviving engine can play these copies. */
    }
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _wanted.clear();
    for (final asset in _ready.values) {
      unawaited(_release(asset));
    }
    _ready.clear();
    // A pending native copy cleans up on completion; returning is never blocked.
  }

  @override
  Widget buildInlinePreview(MediaAsset asset,
          {VoidCallback? onReady,
          required ValueChanged<bool> onCompleted,
          required ValueChanged<Object> onError}) =>
      _ImportedMotion(
          key: ValueKey(asset.assetId),
          bridge: this,
          source: asset,
          onReady: onReady,
          onCompleted: onCompleted,
          onError: onError);
}

class _ImportedMotion extends StatefulWidget {
  const _ImportedMotion(
      {super.key,
      required this.bridge,
      required this.source,
      this.onReady,
      required this.onCompleted,
      required this.onError});
  final PortablePreviewBridge bridge;
  final MediaAsset source;
  final VoidCallback? onReady;
  final ValueChanged<bool> onCompleted;
  final ValueChanged<Object> onError;
  @override
  State<_ImportedMotion> createState() => _ImportedMotionState();
}

class _ImportedMotionState extends State<_ImportedMotion> {
  MediaAsset? _asset;
  @override
  void initState() {
    super.initState();
    widget.bridge.prepare(widget.source).then((asset) {
      if (mounted) setState(() => _asset = asset);
    }, onError: (Object error, StackTrace _) {
      if (mounted) widget.onError(error);
    });
  }

  @override
  void dispose() {
    widget.bridge.releaseView(widget.source.assetId);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => _asset == null
      ? const SizedBox.expand()
      : InlineMotionView(
          asset: _asset!,
          platform: widget.bridge.platform,
          onReady: widget.onReady,
          onCompleted: widget.onCompleted,
          onError: widget.onError);
}
