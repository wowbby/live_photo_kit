import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:wechat_assets_picker/wechat_assets_picker.dart';

import 'album_grid_size.dart';

/// Preview and grid share one Photos thumbnail. A panorama may need a centre
/// crop to keep the grid sharp without decoding thousands of extra pixels.
class IosAlbumThumbnail extends ImageProvider<IosAlbumThumbnail> {
  const IosAlbumThumbnail(this.entity, this.size);
  static const _media = MethodChannel('live_photo_kit/media');
  static final _mountedReads = <IosAlbumThumbnail, _MountedRead>{};
  static int _nextId = 0;

  final AssetEntity entity;
  final ThumbnailSize size;

  int? get _fitPixelSize {
    final width = entity.width, height = entity.height;
    if (width <= 0 || height <= 0 || width == height) return null;
    final longEdge =
        (size.width * math.max(width, height) / math.min(width, height)).ceil();
    return longEdge <= math.min(3 * size.width, 2048) ? longEdge : null;
  }

  void retain() {
    (_mountedReads[this] ??= _MountedRead()).cells++;
  }

  void release() {
    final read = _mountedReads[this]!;
    if (--read.cells > 0) return;
    _mountedReads.remove(this);
    if (read.completed) return;
    read.cancelled = true;
    PaintingBinding.instance.imageCache.evict(this);
    final id = read.nativeId;
    if (id != null) unawaited(_cancelLocal(id));
    if (read.token != null) unawaited(_cancelCloud(read.token!));
  }

  static Future<void> _cancelCloud(PMCancelToken token) async {
    try {
      await token.cancelRequest();
    } on MissingPluginException {
      // The previous host may not expose cancellation.
    } on PlatformException {
      // The request might have completed as its final cell left the grid.
    }
  }

  static Future<void> _cancelLocal(int id) async {
    try {
      await _media.invokeMethod<void>(
          'cancelLocalAlbumGridThumbnail', {'requestId': id});
    } on MissingPluginException {
      // Older native hosts do not have a local request to cancel.
    } on PlatformException {
      // Photos may have already completed the read.
    }
  }

  /// Borrow a frame from this enumeration without starting a new Photos read.
  static IosAlbumThumbnail? cachedCover(AssetEntity entity) {
    final cache = PaintingBinding.instance.imageCache;
    for (final edge in albumGridPixelEdges.reversed) {
      final provider = IosAlbumThumbnail(entity, ThumbnailSize.square(edge));
      final status = cache.statusForKey(provider);
      if (status.keepAlive) return provider;
    }
    return null;
  }

  @override
  Future<IosAlbumThumbnail> obtainKey(ImageConfiguration configuration) =>
      SynchronousFuture(this);

  @override
  ImageStreamCompleter loadImage(
      IosAlbumThumbnail key, ImageDecoderCallback decode) {
    final chunks = StreamController<ImageChunkEvent>();
    return _ThumbnailCompleter(
        codec: _load(decode, chunks), scale: 1, chunkEvents: chunks.stream);
  }

  Future<ui.Codec> _load(ImageDecoderCallback decode,
      StreamController<ImageChunkEvent> chunks) async {
    final read = _mountedReads[this];
    if (read != null) read.completed = false;
    final requestId = ++_nextId;
    read?.nativeId = requestId;
    try {
      Uint8List? data;
      try {
        final fitPixels = _fitPixelSize;
        data = await _media
            .invokeMethod<Uint8List>('readLocalAlbumGridThumbnail', {
          'assetId': entity.id,
          'pixelSize': size.width,
          if (fitPixels != null) 'fitPixelSize': fitPixels,
          'requestId': requestId
        });
      } on MissingPluginException {
        // An older native host can still provide a final Photos thumbnail.
      } on PlatformException {
        // The asset may require iCloud or may have changed since enumeration.
      }
      read?.nativeId = null;
      if (read?.cancelled == true) throw const _CancelledThumbnail();
      data ??= await _photosThumbnail(chunks, read);
      if (read?.cancelled == true) throw const _CancelledThumbnail();
      if (data == null) throw StateError('无法读取缩略图：${entity.id}');
      return await decode(await ui.ImmutableBuffer.fromUint8List(data));
    } catch (_) {
      // A remounted cell can already have replaced this cancelled read.
      if (read?.cancelled == true) throw const _CancelledThumbnail();
      scheduleMicrotask(() => PaintingBinding.instance.imageCache.evict(this));
      rethrow;
    } finally {
      read?.completed = true;
      read?.nativeId = null;
      unawaited(chunks.close());
    }
  }

  Future<Uint8List?> _photosThumbnail(
      StreamController<ImageChunkEvent> chunks, _MountedRead? read) async {
    final fitPixels = _fitPixelSize;
    final option = ThumbnailOption.ios(
        size: fitPixels == null ? size : ThumbnailSize.square(fitPixels),
        resizeMode: ResizeMode.exact,
        resizeContentMode:
            fitPixels == null ? ResizeContentMode.fill : ResizeContentMode.fit,
        deliveryMode: DeliveryMode.highQualityFormat);
    final local = await entity.isLocallyAvailable();
    if (read?.cancelled == true) throw const _CancelledThumbnail();
    final token = PMCancelToken();
    read?.token = token;
    if (local) {
      return entity.thumbnailDataWithOption(option, cancelToken: token);
    }
    void report(double progress) => chunks.add(ImageChunkEvent(
        cumulativeBytesLoaded: (progress.clamp(0.0, 1.0) * 100).round(),
        expectedTotalBytes: 100));
    report(0);
    final handler = PMProgressHandler();
    final subscription =
        handler.stream.listen((state) => report(state.progress));
    try {
      // The bytes fetched with cloud progress are also the displayed image.
      return await entity.thumbnailDataWithOption(option,
          progressHandler: handler, cancelToken: token);
    } finally {
      await subscription.cancel();
    }
  }

  // AssetEntity equality compares ID/flags and omits the Photos modification
  // date. Keep the decoded image through scrolling and preview in this visit,
  // but ask Photos again when a fresh permission check enumerates the album.
  @override
  bool operator ==(Object other) =>
      other is IosAlbumThumbnail &&
      identical(entity, other.entity) &&
      size == other.size;
  @override
  int get hashCode => Object.hash(identityHashCode(entity), size);
}

class _CancelledThumbnail implements Exception {
  const _CancelledThumbnail();
}

/// A disposed grid cell is no longer listening for a result. Cancelling it is
/// normal scroll behaviour, unlike an unreadable thumbnail for a visible cell.
class _ThumbnailCompleter extends MultiFrameImageStreamCompleter {
  _ThumbnailCompleter(
      {required super.codec, required super.scale, required super.chunkEvents});
  @override
  void reportError(
      {DiagnosticsNode? context,
      required Object exception,
      StackTrace? stack,
      InformationCollector? informationCollector,
      bool silent = false}) {
    if (exception is _CancelledThumbnail) return;
    super.reportError(
        context: context,
        exception: exception,
        stack: stack,
        informationCollector: informationCollector,
        silent: silent);
  }
}

class _MountedRead {
  int cells = 0;
  int? nativeId;
  PMCancelToken? token;
  bool completed = true, cancelled = false;
}

/// Flutter's ImageCache also listens to pending codecs, after the actual cells
/// leave the sliver. Count cell owners so a fast scroll can cancel Photos work.
class IosAlbumThumbnailOwner extends StatefulWidget {
  const IosAlbumThumbnailOwner(
      {super.key, required this.thumbnail, required this.child});
  final IosAlbumThumbnail thumbnail;
  final Widget child;
  @override
  State<IosAlbumThumbnailOwner> createState() => _OwnerState();
}

class _OwnerState extends State<IosAlbumThumbnailOwner> {
  @override
  void initState() {
    super.initState();
    widget.thumbnail.retain();
  }

  @override
  void didUpdateWidget(IosAlbumThumbnailOwner oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.thumbnail != widget.thumbnail) {
      oldWidget.thumbnail.release();
      widget.thumbnail.retain();
    }
  }

  @override
  Widget build(BuildContext context) => widget.child;

  @override
  void dispose() {
    widget.thumbnail.release();
    super.dispose();
  }
}
