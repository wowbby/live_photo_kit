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

  ImageProvider? imageProvider(BoxConstraints constraints, double pixelRatio) {
    final path = _coverPath;
    if (path != null && path.isNotEmpty) {
      return _fileProvider(path, constraints, pixelRatio);
    }
    final entity = selected.entity;
    return entity == null
        ? null
        : AssetEntityImageProvider(entity,
            isOriginal: false, thumbnailSize: const ThumbnailSize.square(600));
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
        builder: (context, constraints) {
          final path = _coverPath;
          final provider = imageProvider(
              constraints, MediaQuery.devicePixelRatioOf(context));
          // The grid has already decoded this image. Its key differs from the
          // larger preview request, so gaplessPlayback alone cannot cover the
          // first frame of a newly mounted preview. Reuse only cached pixels;
          // never start another album request or show an original over an edit.
          final fileCover = path == null ? null : _previewCover(path);
          final prepared = fileCover != null &&
              PaintingBinding.instance.imageCache.containsKey(fileCover);
          final albumCover = prepared
              ? fileCover
              : constraints.hasBoundedWidth &&
                      constraints.hasBoundedHeight &&
                      selected.displayedCopy == null
                  ? _cachedAlbumCover()
                  : null;
          Widget pendingCover() => Image(
                image: albumCover!,
                fit: fit,
                errorBuilder: (_, __, ___) => _fallback(),
              );
          return ColoredBox(
            color: backgroundColor,
            child: provider == null
                ? _fallback()
                : Image(
                    // Keep a decoded album cover during recognition/file
                    // decode, but never carry it into another selected photo.
                    key: ValueKey(selected.id),
                    image: provider,
                    gaplessPlayback: true,
                    fit: fit,
                    frameBuilder: (_, child, frame, __) =>
                        frame == null && albumCover != null
                            ? Stack(
                                fit: StackFit.expand,
                                children: [pendingCover(), child])
                            : child,
                    errorBuilder: (_, __, ___) =>
                        albumCover != null ? pendingCover() : _fallback(),
                  ),
          );
        },
      );

  ImageProvider? _cachedAlbumCover() {
    final entity = selected.entity;
    if (entity == null) return null;
    final current = IosAlbumThumbnail.cachedCover(entity);
    if (current != null) return current;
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
