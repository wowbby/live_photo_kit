import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:wechat_assets_picker/wechat_assets_picker.dart';
import 'package:wechat_picker_library/wechat_picker_library.dart'
    show LocallyAvailableBuilder;

import 'album_first_presentation.dart';
import 'album_grid_size.dart';
import 'ios_album_thumbnail.dart';
import 'media_style.dart';

/// Embedded galleries keep the host transition and share the SDK's actual
/// thumbnails. On iOS the first visible local frames appear together.
mixin EmbeddedAlbumGridPresentation
    on DefaultAssetPickerBuilderDelegate<DefaultAssetPickerProvider> {
  bool get embeddedAlbum;
  Color get thumbnailPlaceholderColor => MediaStyle.surface;
  bool _presented = false, _shownFirstFrames = false;
  bool get _groupLocalFrames =>
      embeddedAlbum && defaultTargetPlatform == TargetPlatform.iOS;

  Widget groupAlbumCell(AssetEntity asset, Widget child) => _groupLocalFrames
      ? AlbumFirstCell(
          key: ValueKey('first-cell-${asset.id}'),
          placeholderColor: thumbnailPlaceholderColor,
          child: child)
      : child;

  @override
  Widget assetGridItemSemanticsBuilder(
          BuildContext context,
          int index,
          AssetEntity asset,
          Widget child,
          List<SpecialItemFinalized> specialItemsFinalized) =>
      super.assetGridItemSemanticsBuilder(context, index, asset,
          groupAlbumCell(asset, child), specialItemsFinalized);

  @override
  Duration get switchingPathDuration =>
      embeddedAlbum ? Duration.zero : super.switchingPathDuration;

  AssetEntityImageProvider _thumbnail(AssetEntity asset) =>
      AssetEntityImageProvider(asset,
          isOriginal: false, thumbnailSize: gridThumbnailSize);

  Widget firstAlbumSelection(AssetEntity asset, Widget child) =>
      !embeddedAlbum || _groupLocalFrames
          ? child
          : FirstAlbumBadge(thumbnailKey: _thumbnail(asset), child: child);

  @override
  Widget imageAndVideoItemBuilder(
      BuildContext context, int index, AssetEntity asset) {
    final original = super.imageAndVideoItemBuilder(context, index, asset);
    if (defaultTargetPlatform == TargetPlatform.android) {
      // The upstream StatefulWidget retains its first Image in the State. A
      // new physical-size bucket must also replace that image after resizing.
      return KeyedSubtree(key: ValueKey(gridThumbnailSize), child: original);
    }
    if (defaultTargetPlatform != TargetPlatform.iOS ||
        original is! LocallyAvailableBuilder) {
      return original;
    }
    final progressBuilder = original.progressBuilder;
    return ColoredBox(
      color: thumbnailPlaceholderColor,
      child: LayoutBuilder(builder: (context, bounds) {
        final size = albumGridThumbnailSize(
            bounds.maxWidth, MediaQuery.devicePixelRatioOf(context));
        final thumbnail = IosAlbumThumbnail(asset, size);
        return IosAlbumThumbnailOwner(
            thumbnail: thumbnail,
            child: Stack(fit: StackFit.expand, children: [
              RepaintBoundary(
                  child: Image(
                image: thumbnail,
                fit: BoxFit.cover,
                excludeFromSemantics: true,
                frameBuilder: (context, child, frame, _) {
                  if (frame != null) AlbumFirstCell.thumbnailReady(context);
                  return child;
                },
                loadingBuilder: (context, child, cloud) {
                  if (cloud == null) return child;
                  AlbumFirstCell.showIndependently(context);
                  return progressBuilder?.call(
                          context,
                          PMRequestState.loading,
                          cloud.cumulativeBytesLoaded /
                              (cloud.expectedTotalBytes ?? 100)) ??
                      child;
                },
                errorBuilder: (context, _, __) {
                  AlbumFirstCell.showIndependently(context);
                  return failedItemBuilder(context);
                },
              )),
              if (asset.type == AssetType.image)
                FutureBuilder(
                  future: AssetEntityImageProvider(asset, isOriginal: false)
                      .imageFileType,
                  builder: (context, snapshot) =>
                      snapshot.data == ImageFileType.gif
                          ? gifIndicator(context, asset)
                          : const SizedBox.shrink(),
                ),
              if (asset.type == AssetType.video) videoIndicator(context, asset),
              if (enableLivePhoto && asset.isLivePhoto)
                buildLivePhotoIndicator(context, asset),
            ]));
      }),
    );
  }

  ThumbnailSize? _androidThumbnailSize;
  @override
  ThumbnailSize get gridThumbnailSize =>
      _androidThumbnailSize ?? super.gridThumbnailSize;

  @override
  Widget assetsGridBuilder(BuildContext context) {
    if (defaultTargetPlatform != TargetPlatform.android) {
      return _albumGrid(context);
    }
    return LayoutBuilder(builder: (context, bounds) {
      final edge =
          (bounds.maxWidth - (gridCount - 1) * itemSpacing) / gridCount;
      // The upstream grid and our pending badge derive their cache keys from
      // this same delegate getter, including after a resize.
      _androidThumbnailSize =
          albumGridThumbnailSize(edge, MediaQuery.devicePixelRatioOf(context));
      return _albumGrid(context);
    });
  }

  Widget _albumGrid(BuildContext context) {
    final grid = super.assetsGridBuilder(context);
    if (!embeddedAlbum || !provider.hasAssetsToDisplay) return grid;
    if (_groupLocalFrames) {
      return AlbumFirstPresentation(
          album: provider.currentPath?.path.id,
          insets: EdgeInsets.only(
            top: MediaQuery.paddingOf(context).top +
                (appBarPreferredSize?.height ?? kToolbarHeight),
            bottom: MediaQuery.paddingOf(context).bottom + bottomSectionHeight,
          ),
          alreadyShown:
              _shownFirstFrames || MediaQuery.accessibleNavigationOf(context),
          onShown: () => _shownFirstFrames = true,
          child: grid);
    }
    return FirstAlbumGrid(
      album: provider.currentPath?.path.id,
      alreadyPresented:
          _presented || MediaQuery.accessibleNavigationOf(context),
      onPresented: () => _presented = true,
      thumbnailKeys: (size) {
        if (!size.isFinite || size.width <= 0) return const [];
        final rows = (size.height / (size.width / gridCount)).ceil();
        return provider.currentAssets
            .take(math.min(rows * gridCount, 32))
            .map(_thumbnail);
      },
      child: grid,
    );
  }
}

class FirstAlbumGrid extends StatefulWidget {
  const FirstAlbumGrid(
      {super.key,
      required this.album,
      required this.alreadyPresented,
      required this.thumbnailKeys,
      required this.onPresented,
      required this.child});
  final String? album;
  final bool alreadyPresented;
  final Iterable<Object> Function(Size viewport) thumbnailKeys;
  final VoidCallback onPresented;
  final Widget child;
  @override
  State<FirstAlbumGrid> createState() => _FirstAlbumGridState();
}

class _FirstAlbumGridState extends State<FirstAlbumGrid> {
  Timer? _poll, _deadline;
  bool _started = false;
  Set<Object> _pending = const {};

  bool _uncached(Object key) =>
      !PaintingBinding.instance.imageCache.statusForKey(key).keepAlive;

  void _prepare(Size size) {
    if (_started || widget.alreadyPresented) return;
    _started = true;
    _pending = widget.thumbnailKeys(size).where(_uncached).toSet();
    if (_pending.isEmpty) {
      widget.onPresented();
      return;
    }
    // The limit only releases selection controls for failed, uncached or
    // iCloud-only images. It never delays painting media or navigating back.
    _deadline = Timer(const Duration(milliseconds: 200), _finish);
    _poll = Timer.periodic(const Duration(milliseconds: 16), (_) {
      final remaining = _pending.where(_uncached).toSet();
      if (remaining.isEmpty) {
        _finish();
      } else if (remaining.length != _pending.length) {
        setState(() => _pending = remaining);
      }
    });
  }

  void _finish() {
    if (_pending.isEmpty) return;
    _poll?.cancel();
    _deadline?.cancel();
    widget.onPresented();
    setState(() => _pending = const {});
  }

  @override
  void didUpdateWidget(FirstAlbumGrid oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.alreadyPresented || widget.album != oldWidget.album) _finish();
  }

  @override
  Widget build(BuildContext context) =>
      LayoutBuilder(builder: (_, constraints) {
        _prepare(constraints.biggest);
        return _PendingBadges(pending: _pending, child: widget.child);
      });

  @override
  void dispose() {
    if (_pending.isNotEmpty) widget.onPresented();
    _poll?.cancel();
    _deadline?.cancel();
    super.dispose();
  }
}

class _PendingBadges extends InheritedWidget {
  const _PendingBadges({required this.pending, required super.child});
  final Set<Object> pending;
  @override
  bool updateShouldNotify(_PendingBadges oldWidget) =>
      pending != oldWidget.pending;
}

class FirstAlbumBadge extends StatelessWidget {
  const FirstAlbumBadge(
      {super.key, required this.thumbnailKey, required this.child});
  final Object thumbnailKey;
  final Widget child;
  @override
  Widget build(BuildContext context) {
    if (!(context
            .dependOnInheritedWidgetOfExactType<_PendingBadges>()
            ?.pending
            .contains(thumbnailKey) ??
        false)) {
      return child;
    }
    return AbsorbPointer(
        child: ExcludeSemantics(child: Opacity(opacity: 0, child: child)));
  }
}
