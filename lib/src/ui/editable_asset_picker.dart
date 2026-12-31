import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'package:wechat_assets_picker/wechat_assets_picker.dart';

import '../media/android_photo_wall_provider.dart';
import '../media/media_asset.dart';
import '../media/media_bridge.dart';
import '../api/photo_picker_options.dart';
import 'photo_preview_screen.dart';
import 'first_album_grid.dart';
import 'photo_thumbnail.dart';
import 'captured_photo_strip.dart';
import 'capture_photo_review.dart';
import 'picker_route_completion.dart';
import '../media/photo_preparation.dart';
import 'media_style.dart';
import 'photo_wall_album_style.dart';
import 'photo_wall_grid_marks.dart';
import 'album_video_duration.dart';

/// Keeps edits local to this picker visit. Only the final result leaves it.
class EditableAssetPickerDelegate
    extends DefaultAssetPickerBuilderDelegate<DefaultAssetPickerProvider>
    with WidgetsBindingObserver, EmbeddedAlbumGridPresentation {
  EditableAssetPickerDelegate({
    required super.provider,
    required super.initialPermission,
    required this.bridge,
    required List<SelectedAsset> initialSelection,
    this.completionLabel = '完成',
    this.onConfirm,
    this.enableCamera = false,
    this.saveCapturedToAlbum = false,
  })  : _versions = {for (final asset in initialSelection) asset.id: asset},
        _capturedSelected = initialSelection
            .where((a) => a.capture != null)
            .map((a) => a.id)
            .toSet(),
        _selectionOrder = initialSelection.map((a) => a.id).toList(),
        super(
          gridCount:
              bridge.options.photoWallAlbum || bridge.options.usePhotoWallGrid
                  ? PhotoWallAlbumStyle.columns
                  : 4,
          pickerTheme: bridge.options.photoWallAlbum
              ? PhotoWallAlbumStyle.theme
              : MediaStyle.theme,
          shouldRevertGrid: bridge.options.embeddedInHostRoute &&
                  defaultTargetPlatform == TargetPlatform.android
              ? true
              : null,
          pathNameBuilder: (album) => album.isAll ? '最近项目' : album.name,
          textDelegate: const _CompletionTextDelegate(),
          enableLivePhoto: bridge.options.allowLivePhoto,
        ) {
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    _foreground = lifecycle == null || lifecycle == AppLifecycleState.resumed;
    WidgetsBinding.instance.addObserver(this);
    provider.addListener(_updatePreloads);
    _updatePreloads();
  }

  final MediaBridge bridge;
  bool get _photoWall => bridge.options.photoWallAlbum;
  // Reuse tile geometry and marks without changing preview, completion or uploads.
  bool get _wallGrid => _photoWall || bridge.options.usePhotoWallGrid;

  @override
  Color interactiveTextColor(BuildContext context) =>
      _photoWall ? super.interactiveTextColor(context) : MediaStyle.accent;

  @override
  Color get thumbnailPlaceholderColor => _wallGrid
      ? PhotoWallAlbumStyle.thumbnailPlaceholder
      : super.thumbnailPlaceholderColor;

  @override
  double get itemSpacing =>
      _wallGrid ? PhotoWallAlbumStyle.gridSpacing : super.itemSpacing;

  static const _noticePadding = EdgeInsets.all(12);

  @override
  Widget assetsGridBuilder(BuildContext context) {
    final grid = super.assetsGridBuilder(context);
    final content = _wallGrid
        ? Padding(
            padding: const EdgeInsets.symmetric(
                horizontal: PhotoWallAlbumStyle.gridInset),
            child: grid)
        : grid;
    if (!isAppleOS(context) || _photoWall) return content;

    // The Apple picker overlays its toolbar. Leave the last row selectable
    // even when the notice wraps or the user increases the text size.
    return LayoutBuilder(builder: (context, bounds) {
      final message = _error;
      var bottom = 0.0;
      if (message != null) {
        final painter = TextPainter(
          text: TextSpan(
              text: message, style: DefaultTextStyle.of(context).style),
          textDirection: Directionality.of(context),
          textScaler: MediaQuery.textScalerOf(context),
          locale: Localizations.maybeLocaleOf(context),
        )..layout(
            maxWidth: (bounds.maxWidth - _noticePadding.horizontal)
                .clamp(0.0, double.infinity));
        bottom = painter.height + _noticePadding.vertical;
        painter.dispose();
      }
      return Padding(padding: EdgeInsets.only(bottom: bottom), child: content);
    });
  }

  @override
  Widget backButton(BuildContext context) => _photoWall
      ? IconButton(
          tooltip: MaterialLocalizations.of(context).backButtonTooltip,
          icon: const Icon(Icons.arrow_back_ios_new_rounded, size: 21),
          onPressed: () => Navigator.maybeOf(context)?.maybePop())
      : super.backButton(context);

  @override
  Widget buildLivePhotoIndicator(BuildContext context, AssetEntity asset) =>
      _wallGrid
          ? const PhotoWallLiveMark()
          : super.buildLivePhotoIndicator(context, asset);

  @override
  Widget videoIndicator(BuildContext context, AssetEntity asset) =>
      bridge.options.usePhotoWallGrid
          ? AlbumVideoDuration(seconds: asset.duration)
          : super.videoIndicator(context, asset);

  final bool enableCamera, saveCapturedToAlbum;
  bool _capturing = false;
  bool _checkingVideo = false;
  final Set<String> _capturedSelected;
  final List<String> _selectionOrder;
  List<SelectedAsset>? confirmedSelection;
  List<SelectedAsset> get _selection {
    final values = {
      for (final entity in provider.selectedAssets) entity.id: assetFor(entity),
      for (final id in _capturedSelected) id: _versions[id]!
    };
    _selectionOrder.removeWhere((id) => !values.containsKey(id));
    for (final id in values.keys) {
      if (!_selectionOrder.contains(id)) _selectionOrder.add(id);
    }
    return _selectionOrder.map((id) => values[id]!).toList();
  }

  final String completionLabel;
  final Future<void> Function(List<SelectedAsset>)? onConfirm;
  final _completion = PickerRouteCompletion<List<AssetEntity>?>();
  Future<void> Function()? get _beforeAlbumPop =>
      _photoWall && bridge.options.embeddedInHostRoute
          ? bridge.options.onAlbumWillClose
          : null;

  bool get _canLeaveAlbum =>
      (!_completing ||
          (bridge.preparation.isCancelled &&
              !bridge.preparation.isUploading)) &&
      !_capturing;

  void _finishAlbum(ModalRoute<dynamic> route, List<AssetEntity>? result) {
    _markClosing();
    if (_beforeAlbumPop != null) _revision.value++;
    _completion.finish(route, result, beforePop: _beforeAlbumPop);
  }

  bool _completing = false;
  bool get _canComplete =>
      _selection.isNotEmpty ||
      (onConfirm == null && provider.previousSelectedAssets.isNotEmpty);
  String? _error;
  final Map<String, SelectedAsset> _versions;
  final _revision = ValueNotifier(0);
  bool _viewing = false;
  bool _foreground = true;
  bool _disposed = false;
  bool _closing = false;
  List<String> _preloadIds = const [];
  bool _currentPreloadsPaused = false;

  void _updatePreloads() {
    if (_disposed) return;
    final active = _foreground && !_closing && !_capturing && !_completing;
    final selected = provider.selectedAssets
        .where((entity) => !assetFor(entity).displaysStatic)
        .map((entity) => entity.id);
    if (bridge.preloadsCurrentAlbumImages) {
      // The preview updates this same provider. A confirmation or background
      // transition pauses new work without discarding selected snapshots.
      final ids = selected.toList();
      if (_currentPreloadsPaused == !active && listEquals(ids, _preloadIds)) {
        return;
      }
      _preloadIds = ids;
      _currentPreloadsPaused = !active;
      bridge.preloadCurrentAlbumImages(ids, paused: !active);
      return;
    }
    final ids = active && !_viewing ? selected.toList() : <String>[];
    if (listEquals(ids, _preloadIds)) return;
    _preloadIds = ids;
    bridge.preloadSelection(ids);
  }

  void _markClosing() {
    _closing = true;
    _updatePreloads();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _foreground = state == AppLifecycleState.resumed;
    _updatePreloads();
  }

  SelectedAsset assetFor(AssetEntity entity) {
    final previous = _versions[entity.id];
    final title = entity.title?.trim();
    return SelectedAsset(
      id: entity.id,
      name: title != null && title.isNotEmpty
          ? title
          : previous?.name ?? (entity.type == AssetType.video ? '视频' : '照片'),
      entity: entity,
      edit: previous?.edit,
      motionEnabled: previous?.motionEnabled ?? true,
      staticCopy: previous?.staticCopy,
      capture: previous?.capture,
    );
  }

  void _remember(SelectedAsset asset) {
    _versions[asset.id] = asset;
    if (!_disposed) _revision.value++;
  }

  List<AssetEntity> _syncSelection(List<SelectedAsset> selection) {
    _error = null;
    for (final asset in selection) {
      _versions[asset.id] = asset;
    }
    _capturedSelected
      ..clear()
      ..addAll(selection.where((a) => a.capture != null).map((a) => a.id));
    _selectionOrder
      ..clear()
      ..addAll(selection.map((a) => a.id));
    final entities = selection
        .map((asset) => asset.entity)
        .whereType<AssetEntity>()
        .toList();
    if (!_disposed) provider.selectedAssets = entities;
    return entities;
  }

  bool _wallLimitBlocks(AssetEntity asset) =>
      _photoWall &&
      provider.selectedAssets.length + _capturedSelected.length >=
          provider.maxAssets &&
      !provider.selectedAssets.contains(asset);

  @override
  Future<void> viewAsset(
          BuildContext context, int? index, AssetEntity currentAsset) =>
      _openAsset(context, index, currentAsset);

  Future<void> editSelected(BuildContext context) async {
    final selected = _selection;
    final index = selected.lastIndexWhere((asset) => !asset.isKnownVideo);
    if (index >= 0) {
      await _openPhotos(context, selected, index, editOnEntry: true);
    }
  }

  Future<void> _openAsset(
      BuildContext context, int? index, AssetEntity currentAsset,
      {bool editOnEntry = false}) {
    if (_wallLimitBlocks(currentAsset)) return Future.value();
    // Tapping a checked photo follows the same order as the Preview button.
    // Keep album paging available when browsing from an unchecked photo.
    final selectedOnly = index == null ||
        (_photoWall &&
            provider.selectedAssets.any((a) => a.id == currentAsset.id));
    final candidates = selectedOnly
        ? _selection
        : provider.currentAssets.map(assetFor).toList();
    return _openPhotos(context, candidates,
        candidates.indexWhere((a) => a.id == currentAsset.id),
        editOnEntry: editOnEntry, browseAlbum: !selectedOnly);
  }

  Future<void> _openPhotos(
      BuildContext context, List<SelectedAsset> candidates, int initialIndex,
      {bool editOnEntry = false, bool browseAlbum = false}) async {
    if (_disposed ||
        _closing ||
        _viewing ||
        _capturing ||
        _completing ||
        initialIndex < 0) {
      return;
    }
    final albumRoute = ModalRoute.of(context)!;
    final album = browseAlbum ? provider.currentPath?.path.id : null;
    _viewing = true;
    _updatePreloads();
    // Start the current read in the tap handler, overlapping route construction.
    // The preview joins the same future; this observer only consumes early errors.
    final current = candidates[initialIndex];
    if (_photoWall) {
      unawaited(PhotoThumbnail(selected: current).warmPreview(context));
    }
    final initialInspection = bridge.inspect(current.id,
        refresh: bridge.preloadsCurrentAlbumImages && current.capture == null);
    initialInspection.ignore();
    _revision.value++;
    try {
      final previewRoute = MaterialPageRoute<List<AssetEntity>>(
        builder: (previewContext) => PhotoPreviewScreen(
          bridge: bridge,
          completionLabel: completionLabel,
          assets: candidates,
          initialIndex: initialIndex,
          initialInspection: initialInspection,
          editOnEntry: editOnEntry,
          initialSelection: _selection,
          maxSelection: provider.maxAssets,
          validateSelection: _validateSelection,
          albumCount: album == null ? null : provider.totalAssetsCount,
          loadMore: album == null
              ? null
              : (loaded) async {
                  if (_disposed || provider.currentPath?.path.id != album) {
                    return [];
                  }
                  if (provider.currentAssets.length <= loaded &&
                      provider.hasMoreToLoad) {
                    await provider.loadMoreAssets();
                  }
                  if (_disposed || provider.currentPath?.path.id != album) {
                    return [];
                  }
                  return provider.currentAssets
                      .skip(loaded)
                      .map(assetFor)
                      .toList();
                },
          onEdited: _remember,
          onSelectionChanged: _syncSelection,
          onComplete: _photoWall ? null : onConfirm,
          onConfirmed: _photoWall
              ? null
              : (selection) {
                  confirmedSelection = List.of(selection);
                  if (!previewContext.mounted) return;
                  Navigator.of(previewContext).pop(_syncSelection(selection));
                },
        ),
      );
      final result = await Future.any(
          [Navigator.of(context).push(previewRoute), previewRoute.completed]);
      // Back returns to the album; only the explicit Complete action commits.
      if (!_disposed && !_closing && result != null) {
        _finishAlbum(albumRoute, result);
      }
    } finally {
      if (!_disposed) {
        _viewing = false;
        _updatePreloads();
        if (provider.mounted) _revision.value++;
      }
    }
  }

  Future<void> _confirm(BuildContext context) async {
    if (_disposed ||
        _closing ||
        _completing ||
        _capturing ||
        _viewing ||
        !_canComplete) {
      return;
    }
    final albumRoute = ModalRoute.of(context)!;
    final selection = _selection;
    _completing = true;
    _updatePreloads();
    _error = null;
    _revision.value++;
    try {
      await onConfirm?.call(selection);
      confirmedSelection = List.of(selection);
      if (!_disposed && !_closing) {
        _finishAlbum(albumRoute, _syncSelection(selection));
      }
    } on PhotoPreparationCancelled {
      // The current selection remains available for retry.
    } catch (error) {
      if (!_disposed && context.mounted) {
        _error = showPhotoConfirmationError(context, bridge, error);
      }
    } finally {
      if (!_disposed) {
        _completing = false;
        _updatePreloads();
        if (provider.mounted) _revision.value++;
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    _completion.observe(context);
    _toolbarHeight = _photoWall
        ? PhotoWallAlbumBar.heightFor(context)
        : MediaActionBar.heightFor(
            context, MediaQuery.sizeOf(context).width, completionLabel);
    return AnimatedBuilder(
      animation: Listenable.merge([_revision, bridge.preparation]),
      builder: (context, _) => PopScope(
        canPop: _canLeaveAlbum && _beforeAlbumPop == null,
        onPopInvokedWithResult: (didPop, _) {
          if (didPop) {
            if (_completing && !_closing) {
              bridge.preparation.cancelUploadOnRemoval();
            }
            _markClosing();
          } else if (_beforeAlbumPop != null && _canLeaveAlbum && !_closing) {
            _finishAlbum(ModalRoute.of(context)!, null);
          }
        },
        child: UploadConfirmationLayer(
          photoWall: _photoWall,
          ownsConfirmation: _completing,
          progress: bridge.preparation,
          indicatorBuilder: bridge.options.uploadIndicatorBuilder,
          onCancel: bridge.preparation.cancel,
          child: Stack(children: [
            AbsorbPointer(
              absorbing: _closing ||
                  (_completing && !embeddedAlbum) ||
                  _capturing ||
                  _checkingVideo,
              child: super.build(context),
            ),
            if (_checkingVideo)
              const Align(
                  alignment: Alignment.topCenter,
                  child: LinearProgressIndicator(color: MediaStyle.accent)),
            if (_capturing ||
                (_completing &&
                    !embeddedAlbum &&
                    !bridge.preparation.isUploading))
              Positioned.fill(child: _preparationOverlay()),
          ]),
        ),
      ),
    );
  }

  Widget _preparationOverlay() {
    final progress = bridge.preparation;
    return Theme(
      data: MediaStyle.theme,
      child: Material(
        color: Colors.black54,
        child: Center(
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            const CircularProgressIndicator(color: MediaStyle.accent),
            if (!_capturing || progress.isActive) ...[
              const SizedBox(height: 12),
              Semantics(
                liveRegion: true,
                child: Text(progress.isActive ? progress.label : '正在准备…'),
              ),
              if (progress.isActive)
                TextButton(
                    onPressed: progress.isCancelled ? null : progress.cancel,
                    child: const Text('取消准备')),
            ],
          ]),
        ),
      ),
    );
  }

  @override
  Widget pathEntitySelector(BuildContext context) => AnimatedBuilder(
        animation:
            Listenable.merge([provider, permissionNotifier, isSwitchingPath]),
        builder: (context, _) {
          final path = provider.currentPath?.path;
          final limited = isPermissionLimited && provider.isAssetsEmpty;
          final title = _photoWall && (path == null || path.isAll) && !limited
              ? '选择图片'
              : path == null
                  ? (isPermissionLimited
                      ? textDelegate.changeAccessibleLimitedAssets
                      : '相册')
                  : (isPermissionLimited && path.isAll
                      ? textDelegate.accessiblePathName
                      : pathNameBuilder?.call(path) ?? path.name);
          return Center(
              child: ConstrainedBox(
                  constraints: BoxConstraints(
                      maxWidth: MediaQuery.sizeOf(context).width * .65),
                  child: TextButton(
                    onPressed: _completing
                        ? null
                        : limited
                            ? () => PhotoManager.presentLimited()
                            : path == null
                                ? null
                                : () => isSwitchingPath.value =
                                    !isSwitchingPath.value,
                    style: TextButton.styleFrom(
                        foregroundColor:
                            _photoWall ? Colors.black87 : MediaStyle.ink,
                        disabledForegroundColor:
                            _photoWall ? Colors.black54 : MediaStyle.muted,
                        minimumSize: const Size(48, 48),
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                        textStyle: PhotoWallAlbumStyle.titleStyle),
                    child: Row(mainAxisSize: MainAxisSize.min, children: [
                      Flexible(
                          child: Text(title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              semanticsLabel: path == null &&
                                      isPermissionLimited
                                  ? semanticsTextDelegate
                                      .changeAccessibleLimitedAssets
                                  : path?.isAll == true && isPermissionLimited
                                      ? semanticsTextDelegate.accessiblePathName
                                      : title)),
                      if (!_photoWall && (path != null || limited)) ...[
                        const SizedBox(width: 4),
                        Icon(
                            isSwitchingPath.value
                                ? Icons.keyboard_arrow_up_rounded
                                : Icons.keyboard_arrow_down_rounded,
                            color: MediaStyle.muted,
                            size: 20),
                      ],
                    ]),
                  )));
        },
      );

  @override
  Widget confirmButton(BuildContext context, {bool spinning = false}) =>
      AnimatedBuilder(
        animation: Listenable.merge([provider, _revision]),
        // Keep the album context when preparation replaces the button subtree.
        builder: (_, __) => FilledButton(
          key: const Key('album-complete'),
          onPressed: _canComplete && !_viewing && !_completing
              ? () => _confirm(context)
              : null,
          style: _completing && embeddedAlbum
              ? MediaStyle.submitting
              : MediaStyle.primary,
          child: MediaConfirmLabel(
              completionLabel,
              completionLabel == '发送'
                  ? ' (${_selection.length})'
                  : ' (${_selection.length}/${provider.maxAssets})',
              spinning: spinning),
        ),
      );

  @override
  Widget emptyIndicator(BuildContext context) =>
      Column(mainAxisSize: MainAxisSize.min, children: [
        const Icon(Icons.photo_library_outlined,
            color: MediaStyle.muted, size: 36),
        const SizedBox(height: 12),
        if (provider case final AndroidPhotoWallProvider album) ...[
          Text(album.readFailed
              ? '照片读取失败，请重试'
              : isPermissionLimited
                  ? '暂无可访问的照片，请调整照片访问权限'
                  : '暂无照片'),
          if (isPermissionLimited)
            TextButton(
                onPressed: () =>
                    PhotoManager.presentLimited(type: RequestType.image),
                child: const Text('管理可访问的照片')),
          TextButton(
              key: const Key('photo-wall-retry'),
              onPressed: album.retry,
              child: const Text('重新加载')),
        ] else
          super.emptyIndicator(context),
      ]);

  @override
  bool get embeddedAlbum => bridge.options.embeddedInHostRoute;

  @override
  Widget loadingIndicator(BuildContext context) {
    if (_wallGrid && !provider.isAssetsEmpty) {
      // The SDK can mount the real grid and toolbar before its asynchronous
      // album count arrives. In that case it calls us *inside* the padded grid.
      final insideGrid = provider.hasAssetsToDisplay;
      final side = insideGrid ? 0.0 : PhotoWallAlbumStyle.gridInset;
      final apple = isAppleOS(context);
      final safe = MediaQuery.paddingOf(context);
      final grid = Padding(
        padding: EdgeInsets.fromLTRB(
          side,
          apple
              ? safe.top + (appBarPreferredSize?.height ?? kToolbarHeight)
              : 0,
          side,
          insideGrid && apple ? safe.bottom + bottomSectionHeight : 0,
        ),
        child:
            PhotoWallLoadingGrid(assetCount: provider.currentPath?.assetCount),
      );
      return insideGrid
          ? grid
          : Column(children: [Expanded(child: grid), bottomActionBar(context)]);
    }
    if (!provider.isAssetsEmpty ||
        provider.hasAssetsToDisplay ||
        (!_photoWall &&
            !enableCamera &&
            !_versions.values.any((a) => a.capture != null))) {
      return super.loadingIndicator(context);
    }
    return Column(children: [
      Expanded(child: super.loadingIndicator(context)),
      bottomActionBar(context),
    ]);
  }

  double _toolbarHeight = 56;
  @override
  double get bottomActionBarHeight => _toolbarHeight;

  @override
  double get bottomSectionHeight =>
      super.bottomSectionHeight +
      (_versions.values.any((a) => a.capture != null)
          ? CapturedPhotoStrip.stripHeight
          : enableCamera
              ? 48
              : 0);

  @override
  Widget bottomActionBar(BuildContext context) => Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (enableCamera || _versions.values.any((a) => a.capture != null))
            AnimatedBuilder(
                animation: Listenable.merge([provider, _revision]),
                builder: (context, _) => CapturedPhotoStrip(
                      showCamera: enableCamera,
                      captureMode: bridge.options.captureMode,
                      captures: _versions.values
                          .where((a) => a.capture != null)
                          .toList(),
                      selectedIds: _selection.map((a) => a.id).toSet(),
                      canCapture: !_capturing &&
                          !_viewing &&
                          !_completing &&
                          _selection.length < provider.maxAssets,
                      onCapture: () => _capture(context),
                      onPreview: (asset) => _openPhotos(
                          context,
                          _versions.values
                              .where((a) => a.capture != null)
                              .toList(),
                          _versions.values
                              .where((a) => a.capture != null)
                              .toList()
                              .indexWhere((a) => a.id == asset.id)),
                      onToggle: (asset) {
                        if (_viewing || _capturing || _completing || _closing) {
                          return;
                        }
                        if (_capturedSelected.contains(asset.id)) {
                          _capturedSelected.remove(asset.id);
                        } else if (provider.maxAssets == 1 ||
                            _selection.length < provider.maxAssets) {
                          if (provider.maxAssets == 1) _syncSelection([]);
                          _capturedSelected.add(asset.id);
                        } else {
                          _error = '最多选择 ${provider.maxAssets} 张照片。';
                          _revision.value++;
                          return;
                        }
                        _error = null;
                        _revision.value++;
                      },
                    )),
          if (_error != null)
            Container(
              alignment: Alignment.center,
              color: _photoWall ? Colors.white : MediaStyle.canvas,
              padding: _noticePadding,
              child: Text(_error!,
                  style: TextStyle(
                      color: _photoWall
                          ? PhotoWallAlbumStyle.theme.colorScheme.error
                          : MediaStyle.warning)),
            ),
          if (isPermissionLimited) accessLimitedBottomTip(context),
          ColoredBox(
              color: _photoWall ? Colors.white : MediaStyle.surface,
              child: Padding(
                  padding: EdgeInsets.only(
                      bottom: MediaQuery.paddingOf(context).bottom),
                  child: _completing &&
                          embeddedAlbum &&
                          !bridge.preparation.isUploading
                      ? DelayedPickerFeedback(
                          builder: (spinning) => _actionBar(context, spinning))
                      : _actionBar(context, false))),
        ],
      );

  Widget _actionBar(BuildContext context, bool spinning) {
    if (_photoWall) {
      return AnimatedBuilder(
        animation: Listenable.merge([provider, _revision]),
        builder: (context, _) {
          final selected = _selection;
          final available = !_viewing && !_completing && !_closing;
          return PhotoWallAlbumBar(
            count: selected.length,
            onPreview: available && selected.isNotEmpty
                ? () => _openPhotos(context, selected, 0)
                : null,
            onUpload:
                available && _canComplete ? () => _confirm(context) : null,
          );
        },
      );
    }
    return MediaActionBar(
        leading: spinning
            ? CancelPickerConfirmation(
                onPressed: bridge.preparation.isActive &&
                        !bridge.preparation.isCancelled
                    ? bridge.preparation.cancel
                    : null)
            : Row(mainAxisSize: MainAxisSize.min, children: [
                previewButton(context),
                if (bridge.options.showOriginalChoice)
                  ValueListenableBuilder<int>(
                      valueListenable: _revision,
                      builder: (context, _, __) => TextButton.icon(
                            onPressed: _closing || _completing
                                ? null
                                : () {
                                    bridge.originalSelected =
                                        !bridge.originalSelected;
                                    _revision.value++;
                                  },
                            icon: Icon(
                                bridge.originalSelected
                                    ? Icons.check_circle
                                    : Icons.radio_button_unchecked,
                                size: 18),
                            label: const Text('原图'),
                          )),
              ]),
        confirm: confirmButton(context, spinning: spinning),
        confirmLabel: completionLabel);
  }

  @override
  Widget previewButton(BuildContext context) => Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          AnimatedBuilder(
              animation: Listenable.merge([provider, _revision]),
              builder: (context, _) => TextButton(
                    key: const Key('album-preview'),
                    onPressed:
                        _selection.isNotEmpty && !_viewing && !_completing
                            ? () => _openPhotos(context, _selection, 0)
                            : null,
                    style: _bottomTextButtonStyle,
                    child: Text(_selection.isEmpty
                        ? '预览'
                        : '预览 (${_selection.length})'),
                  )),
          const SizedBox(width: 12),
          if (bridge.options.allowEditing &&
              (bridge.options.albumMode != PhotoMediaMode.videoOnly ||
                  _selection.any((asset) => !asset.isKnownVideo)))
            editButton(context),
        ],
      );

  Widget editButton(BuildContext context) => AnimatedBuilder(
        animation: Listenable.merge([provider, _revision]),
        builder: (context, _) => TextButton(
          key: const Key('album-edit'),
          onPressed: _selection.any((a) => !a.isKnownVideo) &&
                  !_viewing &&
                  !_completing
              ? () => editSelected(context)
              : null,
          style: _bottomTextButtonStyle,
          child: const Text('编辑'),
        ),
      );

  ButtonStyle get _bottomTextButtonStyle => TextButton.styleFrom(
        foregroundColor: Colors.white,
        disabledForegroundColor: Colors.white38,
        padding: const EdgeInsets.symmetric(horizontal: 8),
        minimumSize: const Size(48, 48),
        textStyle: const TextStyle(fontSize: 15, fontWeight: FontWeight.w500),
      );

  @override
  Widget imageAndVideoItemBuilder(
      BuildContext context, int index, AssetEntity asset) {
    return ValueListenableBuilder<int>(
      valueListenable: _revision,
      builder: (context, _, __) {
        final selected = assetFor(asset);
        if (!selected.displaysStatic) {
          final thumbnail =
              super.imageAndVideoItemBuilder(context, index, asset);
          if (!bridge.options.allowLivePhoto ||
              bridge.platform != 'android' ||
              asset.type != AssetType.image ||
              asset.isLivePhoto) {
            return thumbnail;
          }
          return Stack(fit: StackFit.expand, children: [
            thumbnail,
            PhotoMotionBadge(
                bridge: bridge,
                selected: selected,
                child: KeyedSubtree(
                    key: ValueKey('album-motion-${asset.id}'),
                    child: buildLivePhotoIndicator(context, asset))),
          ]);
        }
        return Stack(fit: StackFit.expand, children: [
          PhotoThumbnail(selected: selected),
          PhotoWallStaticMark(edited: selected.edit != null),
        ]);
      },
    );
  }

  @override
  Widget itemBannedIndicator(BuildContext context, AssetEntity asset) =>
      _photoWall || provider.maxAssets == 1
          ? const SizedBox.shrink()
          : IgnorePointer(child: super.itemBannedIndicator(context, asset));

  int? _orderOf(AssetEntity asset) => provider.selectedAssets.contains(asset)
      ? _selection.indexWhere((item) => item.id == asset.id) + 1
      : null;

  @override
  Widget selectIndicator(BuildContext context, int index, AssetEntity asset) {
    // A rounded inner corner leaves the centre free for preview while the
    // selection target still spans 48 logical pixels on narrow phones.
    final gridWidth = MediaQuery.sizeOf(context).width -
        (_wallGrid ? 2 * PhotoWallAlbumStyle.gridInset : 0);
    final cellWidth = (gridWidth - (gridCount - 1) * itemSpacing) / gridCount;
    final targetSize = (cellWidth * .65).clamp(0.0, 48.0);
    final indicator = AnimatedBuilder(
      animation: Listenable.merge([provider, _revision]),
      builder: (context, _) {
        final order = _orderOf(asset);
        final label =
            '${order != null ? '取消选择' : '选择'}${asset.type == AssetType.video ? '视频' : '照片'}';
        void toggle() => selectAsset(context, asset, index, order != null);
        final corner = _wallGrid
            ? PhotoWallSelectionMark(
                key: ValueKey('album-select-${asset.id}'),
                selected: order != null,
                selectedColor:
                    _photoWall ? PhotoWallAlbumStyle.accent : MediaStyle.accent,
                semanticLabel: label,
                targetSize: targetSize,
                onTap: toggle,
              )
            : MediaSelectionCorner(
                key: ValueKey('album-select-${asset.id}'),
                label: label,
                order: order,
                targetSize: targetSize,
                onTap: toggle,
              );
        return assetFor(asset).displaysStatic
            ? corner
            : firstAlbumSelection(asset, corner);
      },
    );
    return _wallGrid
        ? Positioned(bottom: 0, right: 0, child: indicator)
        : PositionedDirectional(top: 0, end: 0, child: indicator);
  }

  @override
  Widget selectedBackdrop(BuildContext context, int index, AssetEntity asset) =>
      Positioned.fill(
        child: GestureDetector(
          excludeFromSemantics: true,
          behavior: HitTestBehavior.opaque,
          onTap: () => viewAsset(context, index, asset),
          child: _wallGrid
              ? const SizedBox.expand()
              : AnimatedBuilder(
                  animation: Listenable.merge([provider, _revision]),
                  builder: (context, _) =>
                      MediaSelectionBackdrop(order: _orderOf(asset)),
                ),
        ),
      );

  @override
  Widget assetGridItemSemanticsBuilder(
      BuildContext context,
      int index,
      AssetEntity asset,
      Widget child,
      List<SpecialItemFinalized> specialItemsFinalized) {
    return ValueListenableBuilder<bool>(
      valueListenable: isSwitchingPath,
      builder: (context, switching, _) => AnimatedBuilder(
        animation: provider,
        builder: (context, _) {
          final cell = Semantics(
            key: ValueKey('${asset.id}-semantics'),
            container: true,
            explicitChildNodes: true,
            image: true,
            hidden: switching,
            selected: provider.selectedAssets.contains(asset),
            label:
                '${asset.type == AssetType.video ? '视频' : '照片'} ${assetGridItemSemanticIndex(index, specialItemsFinalized)}，${assetFor(asset).name}',
            onTapHint: asset.type == AssetType.video ? '预览视频' : '预览照片',
            onTap: () => viewAsset(context, index, asset),
            child: assetFor(asset).displaysStatic
                ? child
                : groupAlbumCell(asset, child),
          );
          return _albumCell(asset, cell);
        },
      ),
    );
  }

  Widget _albumCell(AssetEntity asset, Widget child) {
    if (!_wallGrid) return child;
    if (_photoWall) {
      final disabled = _wallLimitBlocks(asset);
      // The picker starts range selection above the grid. Consume only these
      // gestures on disabled tiles, leaving vertical scrolling available.
      child = GestureDetector(
        excludeFromSemantics: true,
        onLongPress: disabled ? () {} : null,
        onHorizontalDragStart: disabled ? (_) {} : null,
        child: PhotoWallGridTile(disabled: disabled, child: child),
      );
    }
    return ClipRRect(
      borderRadius: BorderRadius.circular(PhotoWallAlbumStyle.tileRadius),
      child: ColoredBox(color: thumbnailPlaceholderColor, child: child),
    );
  }

  Future<void>? _validateSelection(SelectedAsset asset,
      [Future<MediaAsset>? inspection]) {
    if (!bridge.options.selectionEnabled) {
      return Future.error(
          PlatformException(code: 'selection_limit', message: '已达到本次选择数量上限。'));
    }
    if (asset.capture != null ||
        asset.entity?.type != AssetType.video ||
        bridge.platform != 'ios' ||
        bridge.options.maxVideoBytes == null) {
      return null;
    }
    return _checkVideo(inspection ?? bridge.inspect(asset.id));
  }

  Future<void> _checkVideo(Future<MediaAsset> inspection) async {
    final media = await inspection;
    final original =
        media.resources.singleWhere((r) => r.path == media.videoPath);
    final problem = albumVideoLimitError(bridge.options,
        bytes: original.bytes,
        durationMs: (media.metadata['videoDurationMs'] as num?)?.toInt());
    if (problem != null) {
      throw PlatformException(code: 'invalid_argument', message: problem);
    }
  }

  @override
  Future<void> selectAsset(
      BuildContext context, AssetEntity asset, int index, bool selected) async {
    if (_viewing || _capturing || _completing || _checkingVideo) return;
    // The outer grid's drag callbacks and already-started taps bypass hit testing.
    if (_wallLimitBlocks(asset)) return;
    _error = null;
    if (!selected &&
        provider.maxAssets != 1 &&
        _selection.length >= provider.maxAssets) {
      _error = '最多选择 ${provider.maxAssets} 张照片。';
      _revision.value++;
      return;
    }
    final check = selected ? null : _validateSelection(assetFor(asset));
    if (check != null) {
      _checkingVideo = true;
      _revision.value++;
      try {
        await check;
      } catch (error) {
        _error = describeMediaError(error);
        return;
      } finally {
        _checkingVideo = false;
        if (!_disposed) _revision.value++;
      }
      if (_disposed || _closing || !context.mounted) return;
    }
    if (selected) {
      provider.unSelectAsset(asset);
    } else if (provider.maxAssets == 1) {
      _syncSelection([assetFor(asset)]);
    } else {
      provider.selectAsset(asset);
    }
    _revision.value++;
  }

  Future<void> _capture(BuildContext context) async {
    if (_capturing ||
        _viewing ||
        _completing ||
        _selection.length >= provider.maxAssets) {
      return;
    }
    final albumRoute = ModalRoute.of(context)!;
    _capturing = true;
    _error = null;
    _updatePreloads();
    _revision.value++;
    try {
      final selection = await captureAndReviewPhotos(
          albumRoute.subtreeContext ?? context,
          bridge: bridge,
          initialSelection: _selection,
          maxSelection: provider.maxAssets,
          completionLabel: completionLabel,
          saveToAlbum: saveCapturedToAlbum,
          onConfirm: onConfirm);
      if (_disposed || _closing || selection == null) {
        return;
      }
      confirmedSelection = List.of(selection);
      _finishAlbum(albumRoute, _syncSelection(selection));
    } catch (error) {
      if (!_disposed) _error = describeMediaError(error);
    } finally {
      if (!_disposed) {
        _capturing = false;
        _updatePreloads();
        _revision.value++;
      }
    }
  }

  @override
  void dispose() {
    _disposed = true;
    if (_completing && !_closing) bridge.preparation.cancelUploadOnRemoval();
    WidgetsBinding.instance.removeObserver(this);
    provider.removeListener(_updatePreloads);
    bridge.preloadSelection(const []);
    _revision.dispose();
    super.dispose();
  }
}

class _CompletionTextDelegate extends AssetPickerTextDelegate {
  const _CompletionTextDelegate();
  @override
  String get confirm => '完成';
}
