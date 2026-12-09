import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import 'package:wechat_assets_picker/wechat_assets_picker.dart';

import '../media/media_asset.dart';
import '../media/media_bridge.dart';
import 'album_grid_size.dart';
import 'ios_album_thumbnail.dart';
import 'media_style.dart';

/// Badge for an album cell or a selected thumbnail in the preview strip.
class PhotoMotionBadge extends StatelessWidget {
  const PhotoMotionBadge(
      {super.key,
      required this.bridge,
      required this.selected,
      this.media,
      required this.child});

  final MediaBridge bridge;
  final SelectedAsset selected;
  final MediaAsset? media;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (!bridge.options.allowLivePhoto || selected.displaysStatic) {
      return const SizedBox.shrink();
    }
    final entity = selected.entity;
    if (media != null ||
        entity == null ||
        entity.isLivePhoto ||
        bridge.platform != 'android' ||
        entity.type != AssetType.image) {
      return (media?.isMotion ?? entity?.isLivePhoto ?? false)
          ? child
          : const SizedBox.shrink();
    }
    return ValueListenableBuilder<bool?>(
        valueListenable: bridge.albumMotionBadge(entity),
        child: child,
        builder: (_, marked, badge) =>
            marked == true ? badge! : const SizedBox.shrink());
  }
}

class PhotoThumbnail extends StatelessWidget {
  const PhotoThumbnail({
    super.key,
    required this.selected,
    this.media,
    this.fit = BoxFit.cover,
    this.backgroundColor = MediaStyle.surface,
  });

  final SelectedAsset selected;
  final MediaAsset? media;
  final BoxFit fit;
  final Color backgroundColor;

  // The system gallery owns the grid pixels on HarmonyOS. Decode a small
  // cover before handing its viewport to the Flutter preview.
  static ImageProvider _previewCover(String path) =>
      _ViewportFileImage(File(path), 512, 512, false);

  static Future<void> precachePreviewCover(BuildContext context, String path) =>
      precacheImage(_previewCover(path), context, onError: (_, __) {});

  String? get _coverPath =>
      selected.displayedCopy?.path ??
      selected.capture?.stillPath ??
      selected.previewPath ??
      media?.stillPath;

  Size? get coverSize {
    final edited = selected.displayedCopy;
    if (edited != null) {
      return edited.width > 0 && edited.height > 0
          ? Size(edited.width.toDouble(), edited.height.toDouble())
          : null;
    }
    final albumSize = selected.entity?.orientatedSize;
    if (albumSize != null && !albumSize.isEmpty) return albumSize;
    final metadata = (selected.capture ?? media)?.metadata;
    final width = metadata?['width'] ?? metadata?['pixelWidth'];
    final height = metadata?['height'] ?? metadata?['pixelHeight'];
    if (width is num &&
        height is num &&
        width.isFinite &&
        height.isFinite &&
        width > 0 &&
        height > 0) {
      return Size(width.toDouble(), height.toDouble());
    }
    return null;
  }

  static AssetEntityImageProvider _albumPreview(AssetEntity entity) =>
      AssetEntityImageProvider(entity,
          isOriginal: false, thumbnailSize: const ThumbnailSize.square(600));

  /// Starts the same fit-sized read used by the preview during the route push.
  Future<void> warmPreview(BuildContext context) async {
    final path = _coverPath;
    if (path != null && path.isNotEmpty) {
      await precachePreviewCover(context, path);
    } else if (selected.entity != null) {
      await precacheImage(_albumPreview(selected.entity!), context,
          onError: (_, __) {});
    }
  }

  ImageProvider? imageProvider(BoxConstraints constraints, double pixelRatio) {
    final path = _coverPath;
    if (path != null && path.isNotEmpty) {
      return _fileProvider(path, constraints, pixelRatio);
    }
    final entity = selected.entity;
    return entity == null ? null : _albumPreview(entity);
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
        builder: (context, constraints) {
          final path = _coverPath;
          final provider = imageProvider(
              constraints, MediaQuery.devicePixelRatioOf(context));
          ImageProvider? fitCover;
          IosAlbumThumbnail? gridCover;
          final cache = PaintingBinding.instance.imageCache;
          final smallFile = path == null ? null : _previewCover(path);
          if (smallFile != null && cache.containsKey(smallFile)) {
            fitCover = smallFile;
          }
          final entity = selected.entity;
          if (entity != null &&
              selected.displayedCopy == null &&
              constraints.hasBoundedWidth &&
              constraints.hasBoundedHeight) {
            final preview = _albumPreview(entity);
            if (fitCover == null &&
                preview != provider &&
                cache.containsKey(preview)) {
              fitCover = preview;
            }
            fitCover ??= _cachedFitThumbnail(entity);
            gridCover = IosAlbumThumbnail.cachedCover(entity);
          }
          Widget placeholder({bool failed = false}) {
            Widget empty() => failed ? _fallback() : const SizedBox.shrink();
            Widget gridFrame() {
              if (gridCover == null) return empty();
              final image = Image(
                  image: gridCover,
                  fit: fit,
                  errorBuilder: (_, __, ___) => _fallback());
              if (fit != BoxFit.contain) return image;
              final size = coverSize;
              if (size == null) return empty();
              // Regular thumbnails contain the full frame. Older hosts and
              // panoramas may supply only a centre crop; contain it inside
              // the real frame so its content stays at the same scale.
              final frame =
                  applyBoxFit(BoxFit.contain, size, constraints.biggest)
                      .destination;
              return Center(
                  child: SizedBox.fromSize(size: frame, child: image));
            }

            if (fitCover == null) return gridFrame();
            return Image(
                image: fitCover,
                fit: fit,
                frameBuilder: (_, image, frame, __) =>
                    frame == null ? gridFrame() : image,
                errorBuilder: (_, __, ___) => gridFrame());
          }

          return ColoredBox(
            color: backgroundColor,
            child: provider == null
                ? _fallback()
                : _CoverImage(
                    key: ValueKey((selected.id, selected.displayedCopy?.path)),
                    provider: provider,
                    fit: fit,
                    placeholder: placeholder,
                    onError: () => placeholder(failed: true),
                  ),
          );
        },
      );

  ImageProvider? _cachedFitThumbnail(AssetEntity entity) {
    for (final size in [
      for (final edge in albumGridPixelEdges.reversed)
        ThumbnailSize.square(edge),
      defaultAssetGridPreviewSize,
    ]) {
      final provider = AssetEntityImageProvider(entity,
          isOriginal: false, thumbnailSize: size);
      if (PaintingBinding.instance.imageCache
          .statusForKey(provider)
          .keepAlive) {
        return provider;
      }
    }
    return null;
  }

  ImageProvider _fileProvider(
      String path, BoxConstraints constraints, double pixelRatio) {
    final provider = FileImage(File(path));
    if (!constraints.hasBoundedWidth ||
        !constraints.hasBoundedHeight ||
        constraints.maxWidth <= 0 ||
        constraints.maxHeight <= 0) {
      return provider;
    }
    final oversample = fit == BoxFit.contain ? 2.0 : 1.0;
    return _ViewportFileImage(
        File(path),
        constraints.maxWidth * pixelRatio * oversample,
        constraints.maxHeight * pixelRatio * oversample,
        fit == BoxFit.cover);
  }

  Widget _fallback() => Center(
        child: selected.displayedCopy != null
            ? const Text('静态副本不可读取',
                textAlign: TextAlign.center,
                style: TextStyle(color: MediaStyle.muted, fontSize: 12))
            : const Icon(Icons.photo_outlined, color: Colors.white38, size: 36),
      );
}

/// Keep the previously painted full frame during an upgrade of the same asset.
class _CoverImage extends StatefulWidget {
  const _CoverImage(
      {super.key,
      required this.provider,
      required this.fit,
      required this.placeholder,
      required this.onError});
  final ImageProvider provider;
  final BoxFit fit;
  final Widget Function() placeholder, onError;
  @override
  State<_CoverImage> createState() => _CoverImageState();
}

class _CoverImageState extends State<_CoverImage> {
  bool _hasFrame = false;

  @override
  Widget build(BuildContext context) => Image(
        image: widget.provider,
        fit: widget.fit,
        gaplessPlayback: true,
        frameBuilder: (_, image, frame, __) {
          if (frame != null) _hasFrame = true;
          return _hasFrame ? image : widget.placeholder();
        },
        errorBuilder: (_, __, ___) => widget.onError(),
      );
}

/// Use codec-reported dimensions before decoding: downloaded covers often have
/// no album entity. Bound decoded pixels while preserving crop resolution.
class _ViewportFileImage extends FileImage {
  const _ViewportFileImage(super.file, this.width, this.height, this.cover);
  final double width, height;
  final bool cover;
  @override
  ImageStreamCompleter loadImage(FileImage key, ImageDecoderCallback decode) =>
      super.loadImage(
          key,
          (buffer, {getTargetSize}) => decode(buffer, getTargetSize: (w, h) {
                final ratio = cover
                    ? math.max(width / w, height / h)
                    : math.min(width / w, height / h);
                final memoryBound = math.sqrt((8 * 1024 * 1024) / (w * h));
                final factor = math.min(1.0, math.min(ratio, memoryBound));
                return ui.TargetImageSize(
                    width: math.max(1, (w * factor).ceil()),
                    height: math.max(1, (h * factor).ceil()));
              }));
  @override
  bool operator ==(Object other) =>
      other is _ViewportFileImage &&
      file.path == other.file.path &&
      width == other.width &&
      height == other.height &&
      cover == other.cover;
  @override
  int get hashCode => Object.hash(file.path, width, height, cover);
}
