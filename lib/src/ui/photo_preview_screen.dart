import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show PlatformException;

import '../media/media_asset.dart';
import '../media/media_bridge.dart';
import '../media/photo_edit.dart';
import '../media/photo_preparation.dart';
import 'photo_editor_screen.dart';
import 'picker_route_completion.dart';
import 'photo_thumbnail.dart';
import 'photo_wall_album_style.dart';
import 'photo_wall_edit_dialog.dart';
import 'photo_wall_grid_marks.dart';
import 'photo_wall_preview_motion.dart';
import 'recorded_video_preview.dart';
import 'media_style.dart';

class PhotoPreviewScreen extends StatefulWidget {
  const PhotoPreviewScreen({
    super.key,
    required this.bridge,
    required this.assets,
    this.initialIndex = 0,
    this.initialInspection,
    this.beforeInspect,
    this.onRemove,
    this.onEdited,
    this.onSelectionChanged,
    this.initialSelection,
    this.maxSelection = 9,
    this.validateSelection,
    this.albumCount,
    this.loadMore,
    this.onComplete,
    this.onConfirmed,
    this.completionLabel = '完成',
    this.autoPlayOnEntry = true,
    this.editOnEntry = false,
    this.pickerRoutes,
    this.showResourceDetails = false,
    this.initialNotice,
    this.recordedVideoId,
  })  : assert(assets.length > 0),
        assert(maxSelection >= 0);

  final MediaBridge bridge;
  final List<SelectedAsset> assets;
  final int initialIndex;
  final Future<MediaAsset>? initialInspection;

  /// Register a visible gallery URI before its first media read.
  final Future<void> Function(SelectedAsset)? beforeInspect;
  final ValueChanged<String>? onRemove;

  /// Records draft changes (image edits or the choice to keep motion).
  /// Read-only previews leave this unset.
  final ValueChanged<SelectedAsset>? onEdited;
  final ValueChanged<List<SelectedAsset>>? onSelectionChanged;
  final List<SelectedAsset>? initialSelection;
  final int maxSelection;
  final Future<void>? Function(SelectedAsset, Future<MediaAsset>?)?
      validateSelection;
  final int? albumCount;
  final Future<List<SelectedAsset>> Function(int loaded)? loadMore;
  final FutureOr<void> Function(List<SelectedAsset>)? onComplete;

  /// Commits the prepared selection once this route is visible again.
  final ValueChanged<List<SelectedAsset>>? onConfirmed;
  final String completionLabel;
  final bool autoPlayOnEntry;
  final bool editOnEntry;
  final PickerChildRoutes? pickerRoutes;

  /// Kept for callers compiled against the previous preview constructor.
  @Deprecated('Photo previews no longer present resource details.')
  final bool showResourceDetails;
  final String? initialNotice;

  /// Only the video just produced by this camera visit gets immediate replay.
  final String? recordedVideoId;

  @override
  State<PhotoPreviewScreen> createState() => _PhotoPreviewScreenState();
}

class _PhotoPreviewScreenState extends State<PhotoPreviewScreen>
    with WidgetsBindingObserver {
  // Insertion order is selection order, including items from other albums.
  // Candidates are independent so deselecting never removes a preview page.
  late final _selection = <String, SelectedAsset>{
    for (final asset in widget.initialSelection ?? widget.assets)
      asset.id: asset,
  };
  // Photo-wall thumbnails keep their slot for this preview visit, even when
  // unchecked. Only _selection determines the upload order and count.
  late final _wallThumbnails = Map.of(_selection);
  static const _thumbnailInset = 16.0;
  static const _thumbnailWidth = 64.0;
  static const _thumbnailGap = 10.0;
  final _wallThumbnailScroll = ScrollController();
  double? _thumbnailViewportWidth;
  late final List<SelectedAsset> _assets = [
    ...widget.assets.map((asset) => _selection[asset.id] ?? asset),
    ..._selection.values.where((selected) =>
        !widget.assets.any((candidate) => candidate.id == selected.id)),
  ];
  late int _index = widget.initialIndex.clamp(0, _assets.length - 1);
  late PageController _pages =
      PageController(initialPage: _index, keepPage: false);
  late final _albumIds = widget.assets.map((item) => item.id).toSet();
  late int _albumOffset = widget.assets.length;
  late int _albumEnd = widget.assets.length;
  bool _loadingPage = false;
  bool _albumExhausted = false;
  bool _pageFailed = false;
  Object? _selectionCheck;
  final _transforms = <String, TransformationController>{};
  Animation<double>? _routeAnimation;
  bool _pageScrolling = false;
  final _details = <String, Future<MediaAsset>>{};
  final _refreshRequested = <String>{};
  final _autoAttempted = <String>{};
  final _autoQueued = <String>{};
  bool _playing = false;
  bool _inlineReady = false;
  MediaAsset? _inlineAsset;
  bool _routeIsCurrent = true;
  bool _foreground = true;
  int _playGeneration = 0;
  int _inlineGeneration = 0;
  bool _navigating = false;
  bool _submitting = false;
  bool _cancelRequested = false;
  bool _selectionWasChanged = false;
  List<SelectedAsset>? _pendingConfirmation;
  late String? _notice = widget.initialNotice;

  bool get _photoWall => widget.bridge.options.photoWallAlbum;
  String get _completionLabel => _photoWall ? '完成' : widget.completionLabel;

  bool get _canEdit =>
      widget.onEdited != null && widget.bridge.options.allowEditing;
  bool get _canEditCurrent =>
      _canEdit && (!_photoWall || _selection.containsKey(_assets[_index].id));
  bool get _canToggleMotion =>
      widget.onEdited != null && widget.bridge.options.allowLivePhoto;
  bool get _canSubmit =>
      widget.onComplete != null || widget.onConfirmed != null;
  bool get _allowsSelection => widget.onSelectionChanged != null || _canSubmit;

  // Retained unchecked slots become interactive again as soon as space opens.
  bool _wallSelectionBlocked(SelectedAsset asset) =>
      _photoWall &&
      _selection.length >= widget.maxSelection &&
      !_selection.containsKey(asset.id);

  bool get _quickConfirm =>
      _selection.isEmpty &&
      !_selectionWasChanged &&
      widget.maxSelection > 0 &&
      _canSubmit;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final initial = widget.initialInspection;
    if (initial != null) _details[_assets[_index].id] = initial;
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    _foreground = lifecycle == null || lifecycle == AppLifecycleState.resumed;
    if (widget.loadMore != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _loadMoreIfNeeded());
    }
    if (widget.editOnEntry) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _edit();
      });
    }
  }

  Future<void> _loadMoreIfNeeded({bool retry = false}) async {
    if (!mounted) return;
    final load = widget.loadMore;
    if (load == null ||
        _loadingPage ||
        _albumExhausted ||
        (_pageFailed && !retry) ||
        _index < _albumEnd - 3 ||
        _index >= _albumEnd) {
      return;
    }
    _loadingPage = true;
    try {
      final next = await load(_albumOffset);
      if (!mounted) return;
      // Only selected items from outside the loaded album can follow its last page.
      final tail = _assets.skip(_albumEnd).toList();
      final previous = {for (final asset in tail) asset.id: asset};
      final additions = [
        for (final asset in next)
          if (_albumIds.add(asset.id))
            previous[asset.id] ?? _selection[asset.id] ?? asset,
      ];
      final currentTailId = _index >= _albumEnd ? _assets[_index].id : null;
      final oldIndex = _index;
      setState(() {
        _albumOffset += next.length;
        _albumExhausted = next.isEmpty;
        _pageFailed = false;
        _assets.replaceRange(_albumEnd, _assets.length, [
          ...additions,
          ...tail.where((asset) => !_albumIds.contains(asset.id)),
        ]);
        _albumEnd += additions.length;
        if (currentTailId != null) {
          _index = _assets.indexWhere((item) => item.id == currentTailId);
        }
      });
      if (_index != oldIndex) {
        // A tail item can move beyond the old scroll extent. Start the new
        // viewport at its actual index without animating through other assets.
        final oldPages = _pages;
        _pages = PageController(initialPage: _index, keepPage: false);
        _pageScrolling = false;
        WidgetsBinding.instance.addPostFrameCallback((_) => oldPages.dispose());
      }
    } catch (_) {
      if (mounted) setState(() => _pageFailed = true);
    } finally {
      _loadingPage = false;
    }
    // The user may have swiped to the new boundary while the read was pending.
    if (mounted && !_albumExhausted && !_pageFailed) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _loadMoreIfNeeded());
    }
  }

  int get _pageCount {
    final total = widget.albumCount;
    return !_albumExhausted && total != null && total > _assets.length
        ? total
        : _assets.length;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final animation = ModalRoute.of(context)?.animation;
    if (!identical(animation, _routeAnimation)) {
      _routeAnimation?.removeStatusListener(_routeStatusChanged);
      _routeAnimation = animation;
      animation?.addStatusListener(_routeStatusChanged);
    }
    _routeIsCurrent = ModalRoute.isCurrentOf(context) ?? true;
    if (!_routeIsCurrent) _stopPlayback();
    if (_routeIsCurrent && _pendingConfirmation != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _publishIfCurrent());
    }
  }

  void _routeStatusChanged(AnimationStatus status) {
    if (mounted &&
        (status == AnimationStatus.completed ||
            widget.recordedVideoId != null)) {
      setState(() {});
    }
  }

  bool get _settled =>
      !_pageScrolling && (_routeAnimation?.isCompleted ?? true);

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    if (_submitting) widget.bridge.preparation.cancelUploadOnRemoval();
    _playGeneration++;
    _routeAnimation?.removeStatusListener(_routeStatusChanged);
    for (final controller in _transforms.values) {
      controller.dispose();
    }
    _wallThumbnailScroll.dispose();
    _pages.dispose();
    super.dispose();
  }

  bool _isCurrentAlbumPhoto(SelectedAsset item) =>
      widget.bridge.preloadsCurrentAlbumImages && item.capture == null;

  Future<MediaAsset> _inspect(SelectedAsset selected) =>
      _details.putIfAbsent(selected.id, () {
        final refresh = _refreshRequested.remove(selected.id) ||
            (selected.id == _assets[_index].id &&
                _isCurrentAlbumPhoto(selected));
        final authorize = widget.beforeInspect;
        if (authorize == null) {
          return widget.bridge.inspect(selected.id, refresh: refresh);
        }
        return authorize(selected).then((_) {
          if (!mounted) throw const PhotoPreparationCancelled();
          return widget.bridge.inspect(selected.id, refresh: refresh);
        });
      });

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final wasForeground = _foreground;
    _foreground = state == AppLifecycleState.resumed;
    if (_foreground) {
      final current = _assets[_index];
      if (!wasForeground &&
          _routeIsCurrent &&
          !_navigating &&
          !_submitting &&
          _isCurrentAlbumPhoto(current)) {
        // Photos may have applied a system edit while this preview was hidden.
        _details.remove(current.id);
      }
      setState(() {});
    } else {
      _stopPlayback();
    }
  }

  void _stopPlayback() {
    final generation = ++_playGeneration;
    if (!mounted) return;
    setState(() {
      _playing = false;
      _inlineReady = false;
    });
    _removePlayerAfterCover(generation);
  }

  void _removePlayerAfterCover(int generation) {
    if (_inlineAsset == null) return;
    // Let Flutter paint the existing cover before native disposal clears its
    // surface. A newer playback owns its own generation and must not be removed.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && generation == _playGeneration && !_playing) {
        setState(() => _inlineAsset = null);
      }
    });
  }

  // OHOS can identify a moving photo before both resources are available.
  // Retry once on settled entry, or when the user explicitly re-enables it.
  bool _needsMotionRefresh(MediaAsset asset) =>
      _photoWall &&
      widget.bridge.platform == 'ohos' &&
      asset.format == 'movingPhoto' &&
      asset.status == 'incomplete';

  Future<void> _play(MediaAsset asset, {bool revalidate = false}) async {
    final refresh = _needsMotionRefresh(asset);
    if (!_foreground ||
        !_routeIsCurrent ||
        _playing ||
        _navigating ||
        (!asset.canPreview && !refresh) ||
        _assets[_index].displaysStatic ||
        _assets[_index].id != asset.assetId) {
      return;
    }
    final generation = ++_playGeneration;
    _transforms[asset.assetId]?.value = Matrix4.identity();
    setState(() {
      _playing = true;
      _inlineReady = false;
      _notice = null;
    });
    try {
      // Keep the existing snapshot for normal autoplay. An incomplete pair
      // must bypass the cache, including on a user-initiated retry.
      final current = revalidate || refresh
          ? await widget.bridge.inspect(asset.assetId, refresh: refresh)
          : asset;
      if (!mounted ||
          generation != _playGeneration ||
          _assets[_index].id != current.assetId ||
          _assets[_index].displaysStatic) {
        return;
      }
      // A retry can lose the image as well as the video. Keep the visible
      // partial cover until a fresh image is available.
      final lostCover =
          refresh && current.stillPath == null && !current.canPreview;
      if ((revalidate || refresh) && !lostCover) {
        _details[asset.assetId] = Future.value(current);
      }
      if (!current.canPreview) throw StateError('原始动态资源不可播放，请重新读取照片。');
      setState(() {
        _inlineAsset = current;
        _inlineGeneration = generation;
      });
    } catch (error) {
      if (refresh &&
          error is PlatformException &&
          error.code == 'permission_denied' &&
          mounted &&
          generation == _playGeneration) {
        // Force the normal pre-inspection authorization check on rebuild.
        _details.remove(asset.assetId);
      }
      _finishPlayback(generation, false, error);
    }
  }

  void _finishPlayback(int generation, bool played, [Object? error]) {
    if (!mounted || generation != _playGeneration) return;
    setState(() {
      _playing = false;
      _inlineReady = false;
      _notice = error != null
          ? '${describeMediaError(error)}${!_canToggleMotion ? ' 点击动态照片可重试。' : ''}'
          : played
              ? null
              : !_canToggleMotion
                  ? '未能播放动态照片，点击可重试。'
                  : '未能播放动态照片，请关闭后重新开启动效。';
    });
    _removePlayerAfterCover(generation);
  }

  Widget _inlinePlayer(SelectedAsset selected) {
    final generation = _inlineGeneration;
    return IgnorePointer(
        child: KeyedSubtree(
            key: ValueKey('inline-${selected.id}-$generation'),
            child: widget.bridge.buildInlinePreview(_inlineAsset!,
                onReady: () {
                  if (mounted && generation == _playGeneration && _playing) {
                    setState(() => _inlineReady = true);
                  }
                },
                onCompleted: (played) => _finishPlayback(generation, played),
                onError: (error) =>
                    _finishPlayback(generation, false, error))));
  }

  void _maybeAutoPlay(SelectedAsset selected, MediaAsset media) {
    if (!_foreground ||
        !_routeIsCurrent ||
        !_settled ||
        !widget.autoPlayOnEntry ||
        !widget.bridge.options.allowLivePhoto ||
        selected.displaysStatic ||
        media.assetId != selected.id ||
        (!media.canPreview && !_needsMotionRefresh(media)) ||
        _playing ||
        _navigating ||
        _autoAttempted.contains(selected.id) ||
        !_autoQueued.add(selected.id)) {
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _autoQueued.remove(selected.id);
      if (!mounted ||
          !_foreground ||
          !_routeIsCurrent ||
          !_settled ||
          _playing ||
          _navigating ||
          _assets[_index].id != selected.id ||
          _assets[_index].displaysStatic ||
          ModalRoute.of(context)?.isCurrent != true) {
        return;
      }
      _autoAttempted.add(selected.id);
      _play(media);
    });
  }

  List<SelectedAsset> get _selected => List.unmodifiable(_selection.values);

  void _notifySelection() => widget.onSelectionChanged?.call(_selected);

  void _updateSelected(SelectedAsset asset) {
    if (_selection.containsKey(asset.id)) _selection[asset.id] = asset;
    if (_photoWall && _wallThumbnails.containsKey(asset.id)) {
      _wallThumbnails[asset.id] = asset;
    }
  }

  void _showSelectionLimit() => setState(() {
        _notice = '最多选择 ${widget.maxSelection} 张照片，请先取消其他选择。';
      });

  Future<bool>? _checkAddition(SelectedAsset asset) {
    final check = widget.validateSelection?.call(asset, _details[asset.id]);
    if (check == null) return null;
    final token = Object();
    setState(() => _selectionCheck = token);
    bool current() =>
        mounted &&
        identical(token, _selectionCheck) &&
        ModalRoute.of(context)?.isCurrent != false &&
        _assets[_index].id == asset.id;
    return () async {
      try {
        await check;
        return current();
      } catch (error) {
        if (current()) setState(() => _notice = describeMediaError(error));
        return false;
      } finally {
        if (mounted && identical(token, _selectionCheck)) {
          setState(() => _selectionCheck = null);
        }
      }
    }();
  }

  Future<void> _toggleSelection() async {
    if (_navigating || _selectionCheck != null || !_allowsSelection) return;
    final asset = _assets[_index];
    if (_wallSelectionBlocked(asset)) return;
    if (!_selection.containsKey(asset.id) &&
        _selection.length >= widget.maxSelection &&
        widget.maxSelection != 1) {
      _showSelectionLimit();
      return;
    }
    if (!_selection.containsKey(asset.id)) {
      final check = _checkAddition(asset);
      if (check != null && !await check) return;
    }
    setState(() {
      _selectionWasChanged = true;
      if (_selection.remove(asset.id) == null) {
        if (widget.maxSelection == 1) _selection.clear();
        _selection[asset.id] = asset;
        if (_photoWall) _wallThumbnails[asset.id] = asset;
      }
      _notice = null;
    });
    _notifySelection();
  }

  Future<void> _completeSelection() async {
    if (_navigating || _selectionCheck != null || !_allowsSelection) return;
    _stopPlayback();
    if (!_canSubmit) {
      _navigating = true;
      Navigator.pop(context);
      return;
    }
    if (_selection.length > widget.maxSelection ||
        (_selection.isEmpty && widget.maxSelection == 0)) {
      _showSelectionLimit();
      return;
    }
    if (_selection.isEmpty && !_quickConfirm) return;
    if (_quickConfirm) {
      final check = _checkAddition(_assets[_index]);
      if (check != null && !await check) return;
    }
    final selection = _quickConfirm
        ? List<SelectedAsset>.unmodifiable([_assets[_index]])
        : _selected;
    setState(() {
      _navigating = true;
      _submitting = true;
      _cancelRequested = false;
      _notice = null;
    });
    try {
      await widget.onComplete?.call(selection);
      if (!mounted) return;
      if (_cancelRequested) throw const PhotoPreparationCancelled();
      _pendingConfirmation = selection;
      _publishIfCurrent();
    } catch (error) {
      if (mounted) {
        final notice = switch (error) {
          _ when _cancelRequested || error is PhotoPreparationCancelled => null,
          _ => showPhotoConfirmationError(context, widget.bridge, error),
        };
        setState(() {
          _pendingConfirmation = null;
          _navigating = false;
          _submitting = false;
          _notice = notice;
        });
      }
    }
  }

  void _publishIfCurrent() {
    if (!mounted || ModalRoute.of(context)?.isCurrent == false) return;
    final selection = _pendingConfirmation;
    if (selection == null) return;
    _pendingConfirmation = null;
    if (_quickConfirm) {
      _selection[selection.single.id] = selection.single;
      _notifySelection();
    }
    widget.onConfirmed?.call(selection);
  }

  void _cancelPreparation() {
    if (_cancelRequested) return;
    setState(() => _cancelRequested = true);
    widget.bridge.preparation.cancel();
  }

  void _toggleMotion() {
    if (_navigating || !_canToggleMotion) return;
    _stopPlayback();
    final current = _assets[_index];
    if (current.edit != null) return;
    final updated = current.withMotionEnabled(!current.motionEnabled);
    setState(() {
      _assets[_index] = updated;
      _updateSelected(updated);
      _notice = null;
    });
    widget.onEdited!(updated);
    _notifySelection();
    if (updated.motionEnabled) {
      _autoAttempted.add(updated.id);
      _playEnabledMotion(updated, _playGeneration);
    }
  }

  Future<void> _playEnabledMotion(
      SelectedAsset selected, int generation) async {
    try {
      final media = await _inspect(selected);
      if (!mounted ||
          generation != _playGeneration ||
          _assets[_index].id != selected.id ||
          _assets[_index].displaysStatic) {
        return;
      }
      await _play(media, revalidate: true);
    } catch (error) {
      _finishPlayback(generation, false, error);
    }
  }

  Future<void> _playVideo(MediaAsset video) async {
    if (_navigating || video.videoPath == null) return;
    setState(() {
      _navigating = true;
      _notice = null;
    });
    try {
      await widget.bridge.playVideo(video.videoPath!);
    } catch (error) {
      if (mounted) setState(() => _notice = describeMediaError(error));
    } finally {
      if (mounted) setState(() => _navigating = false);
    }
  }

  Future<void> _edit() async {
    if (_navigating || !_canEditCurrent) return;
    _stopPlayback();
    final selected = _assets[_index];
    setState(() {
      _navigating = true;
      _notice = null;
    });
    try {
      // The first preview frame and entry into the editor must use the same
      // checked Photos rendition, including while its version check is pending.
      final original = _isCurrentAlbumPhoto(selected)
          ? await _inspect(selected)
          : await widget.bridge.inspect(selected.id);
      _details[selected.id] = Future.value(original);
      if (!mounted || widget.pickerRoutes?.closed == true) return;
      if (original.isVideo) {
        setState(() => _notice = '视频可预览和选择。');
        return;
      }
      if (original.isMotion &&
          selected.edit == null &&
          (!_photoWall ||
              (widget.bridge.options.allowLivePhoto &&
                  selected.motionEnabled))) {
        final proceed = await (_photoWall
            ? showPhotoWallEditDialog(context, routes: widget.pickerRoutes)
            : showDialog<bool>(
                context: context,
                builder: (context) => Theme(
                    data: MediaStyle.theme,
                    child: AlertDialog(
                      title: const Text('编辑将关闭动态效果'),
                      content: const Text('编辑后将使用静态副本，原始动态照片仍会保留。'),
                      actions: [
                        TextButton(
                            onPressed: () => Navigator.pop(context, false),
                            child: const Text('取消')),
                        TextButton(
                            key: const Key('preview-confirm-static-edit'),
                            onPressed: () => Navigator.pop(context, true),
                            child: const Text('继续编辑')),
                      ],
                    )),
              ));
        if (!mounted || proceed != true || widget.pickerRoutes?.closed == true) return;
      }
      final navigator = Navigator.of(context);
      final route = MaterialPageRoute<PhotoEditResult>(
          builder: (_) => PhotoEditorScreen(
                bridge: widget.bridge,
                selected: selected,
                original: original,
                initialEdit: selected.edit,
              ));
      final edit = await (widget.pickerRoutes?.push(navigator, route) ??
          navigator.push(route));
      if (!mounted || edit == null || widget.pickerRoutes?.closed == true) return;
      if (edit.sourceAssetId != selected.id) {
        throw StateError('编辑副本与原照片不匹配，请重新编辑。');
      }
      if (_photoWall) {
        await PhotoThumbnail.precachePreviewCover(context, edit.path);
        if (!mounted || widget.pickerRoutes?.closed == true) return;
      }
      final sourceIndex =
          _assets.indexWhere((asset) => asset.id == selected.id);
      if (sourceIndex < 0) return;
      final updated = selected.withEdit(edit);
      setState(() {
        _assets[sourceIndex] = updated;
        _updateSelected(updated);
      });
      widget.onEdited!(updated);
      _notifySelection();
    } catch (error) {
      if (mounted) setState(() => _notice = describeMediaError(error));
    } finally {
      if (mounted) setState(() => _navigating = false);
    }
  }

  void _restoreOriginal() {
    if (_navigating || !_canEdit) return;
    _stopPlayback();
    final selected = _assets[_index].withEdit(null);
    setState(() {
      _assets[_index] = selected;
      _updateSelected(selected);
      _notice = null;
    });
    widget.onEdited!(selected);
    _notifySelection();
  }

  void _remove() {
    if (_navigating || widget.onRemove == null) return;
    _stopPlayback();
    final id = _assets[_index].id;
    if (_selection.remove(id) != null) _selectionWasChanged = true;
    if (_photoWall) _wallThumbnails.remove(id);
    widget.onRemove!(id);
    _notifySelection();
    if (_assets.length == 1) {
      _navigating = true;
      Navigator.of(context).pop();
      return;
    }
    setState(() {
      _assets.removeAt(_index);
      _index = _index.clamp(0, _assets.length - 1);
      _notice = null;
    });
    _revealBrowsingThumbnail();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _pages.jumpToPage(_index);
    });
  }

  void _showSelected(SelectedAsset asset) {
    if (_navigating || _wallSelectionBlocked(asset)) return;
    _stopPlayback();
    final index = _assets.indexWhere((item) => item.id == asset.id);
    if (index >= 0) _pages.jumpToPage(index);
  }

  void _revealBrowsingThumbnail() {
    if (!_photoWall || !_allowsSelection) return;
    final id = _assets[_index].id;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted ||
          _assets[_index].id != id ||
          !_wallThumbnailScroll.hasClients) {
        return;
      }
      // Unchecked thumbnails retain their slot. An unselected album photo
      // that has no slot is shown temporarily just after the retained ones.
      final slot = _wallThumbnails.keys.takeWhile((key) => key != id).length;
      final start = _thumbnailInset + slot * (_thumbnailWidth + _thumbnailGap);
      final end = start + _thumbnailWidth;
      final position = _wallThumbnailScroll.position;
      final edge = position.pixels + position.viewportDimension;
      var target = position.pixels;
      if (start < position.pixels) {
        target = start - _thumbnailInset;
      } else if (end > edge) {
        target = end + _thumbnailInset - position.viewportDimension;
      } else if (!position.isScrollingNotifier.value) {
        return;
      }
      // A page change supersedes any earlier fling, even if the slot is
      // visible at this instant. Normal strip browsing never enters here.
      position.jumpTo(
          target.clamp(position.minScrollExtent, position.maxScrollExtent));
    });
  }

  @override
  Widget build(BuildContext context) {
    final selected = _assets[_index];
    final selectedItems = _selected;
    final selectedIndex =
        selectedItems.indexWhere((item) => item.id == selected.id);
    final previewItems = _photoWall
        ? _wallThumbnails.values.toList(growable: false)
        : selectedItems;
    final previewIndex = _photoWall
        ? previewItems.indexWhere((item) => item.id == selected.id)
        : _index;
    final thumbnails = _photoWall && previewIndex < 0
        ? [...previewItems, selected]
        : previewItems;
    final busy = _navigating;
    final reviewingRecording = selected.id == widget.recordedVideoId;
    final singleRecording = reviewingRecording && _assets.length == 1;
    final VoidCallback? goBack =
        busy && (!_cancelRequested || widget.bridge.preparation.isUploading)
            ? null
            : () => Navigator.maybePop(context);
    final chrome = _photoWall ? Colors.black : MediaStyle.canvas;
    final page = PopScope(
      canPop: !busy ||
          (_submitting &&
              _cancelRequested &&
              !widget.bridge.preparation.isUploading),
      child: Theme(
        data: MediaStyle.theme,
        child: Scaffold(
          backgroundColor: Colors.black,
          extendBodyBehindAppBar: singleRecording,
          appBar: AppBar(
            backgroundColor: singleRecording ? Colors.transparent : chrome,
            elevation: 0,
            foregroundColor: Colors.white,
            surfaceTintColor: Colors.transparent,
            centerTitle: true,
            leading: Center(
                child: _photoWall
                    ? IconButton(
                        tooltip:
                            MaterialLocalizations.of(context).backButtonTooltip,
                        icon: const Icon(Icons.arrow_back_ios_new_rounded,
                            size: 21, color: Colors.white),
                        onPressed: goBack,
                      )
                    : BackButton(
                        color: Colors.white,
                        style: singleRecording
                            ? IconButton.styleFrom(
                                backgroundColor: Colors.black45)
                            : null,
                        onPressed: goBack)),
            title: singleRecording || previewIndex < 0
                ? null
                : Text(
                    _photoWall
                        ? '${previewIndex + 1}/${previewItems.length}'
                        : '${_index + 1} / $_pageCount',
                    style: const TextStyle(
                        fontSize: 17,
                        fontWeight: FontWeight.w600,
                        fontFeatures: [FontFeature.tabularFigures()])),
            actions: [
              if (_allowsSelection && !singleRecording)
                MergeSemantics(
                    child: Semantics(
                  value:
                      selectedIndex < 0 ? null : '已选第 ${selectedIndex + 1} 项',
                  child: IconButton(
                    key: const Key('preview-selection-toggle'),
                    tooltip: selectedIndex >= 0
                        ? (selected.isKnownVideo ? '取消选择视频' : '取消选择这张照片')
                        : (selected.isKnownVideo ? '选择视频' : '选择这张照片'),
                    isSelected: selectedIndex >= 0,
                    onPressed: busy ||
                            _selectionCheck != null ||
                            _wallSelectionBlocked(selected)
                        ? null
                        : _toggleSelection,
                    icon: _photoWall
                        ? const PhotoWallCheckIcon(selected: false)
                        : const MediaGridCheck(checked: false),
                    selectedIcon: _photoWall
                        ? const PhotoWallCheckIcon(selected: true)
                        : const MediaGridCheck(checked: true),
                  ),
                )),
              const SizedBox(width: 8),
            ],
          ),
          body: FutureBuilder<MediaAsset>(
            future: _inspect(selected),
            builder: (context, snapshot) {
              final media =
                  snapshot.data?.assetId == selected.id ? snapshot.data : null;
              if (media != null) _maybeAutoPlay(selected, media);
              return Column(children: [
                Expanded(
                  child: Stack(fit: StackFit.expand, children: [
                    NotificationListener<ScrollNotification>(
                      key: ObjectKey(_pages),
                      onNotification: (notification) {
                        if (notification.depth != 0) return false;
                        if (notification is ScrollStartNotification) {
                          _pageScrolling = true;
                          _stopPlayback();
                        } else if (notification is ScrollEndNotification) {
                          setState(() => _pageScrolling = false);
                        }
                        return false;
                      },
                      child: PageView.builder(
                        key: const Key('photo-preview-pages'),
                        controller: _pages,
                        physics:
                            busy ? const NeverScrollableScrollPhysics() : null,
                        itemCount: _assets.length,
                        onPageChanged: (index) {
                          _stopPlayback();
                          setState(() {
                            _index = index;
                            _selectionCheck = null;
                            _autoAttempted.remove(_assets[index].id);
                            _details.remove(_assets[index].id);
                            _notice = null;
                          });
                          _revealBrowsingThumbnail();
                          _loadMoreIfNeeded();
                        },
                        itemBuilder: (context, index) {
                          final item = _assets[index];
                          if (item.id == widget.recordedVideoId &&
                              item.capture?.isVideo == true) {
                            if (index == _index &&
                                _settled &&
                                _routeIsCurrent &&
                                _foreground &&
                                !busy) {
                              return RecordedVideoPreview(
                                  key: ValueKey((item.id, _playGeneration)),
                                  recording: item,
                                  bridge: widget.bridge);
                            }
                            return PhotoThumbnail(
                                selected: item,
                                fit: BoxFit.contain,
                                backgroundColor: Colors.black);
                          }
                          return FutureBuilder<MediaAsset>(
                            // Merely building the adjacent page must not export
                            // its entire live pair. Inspect when it becomes current.
                            future: _details[item.id],
                            builder: (context, page) {
                              final thumbnail = PhotoThumbnail(
                                selected: item,
                                media: page.data?.assetId == item.id
                                    ? page.data
                                    : null,
                                fit: BoxFit.contain,
                                backgroundColor: Colors.black,
                              );
                              final transform = _transforms.putIfAbsent(
                                  item.id, TransformationController.new);
                              return Semantics(
                                label: '${item.name}，可双指缩放',
                                child: Stack(fit: StackFit.expand, children: [
                                  // Prepare the native player behind the current cover.
                                  if (_inlineAsset?.assetId == item.id)
                                    _inlinePlayer(item),
                                  Opacity(
                                    key: ValueKey('cover-${item.id}'),
                                    opacity: _inlineAsset?.assetId == item.id &&
                                            _inlineReady
                                        ? 0
                                        : 1,
                                    child: InteractiveViewer(
                                      transformationController: transform,
                                      onInteractionStart: (_) {
                                        if (_playing) _stopPlayback();
                                      },
                                      minScale: 1,
                                      maxScale: 4,
                                      child: SizedBox.expand(child: thumbnail),
                                    ),
                                  ),
                                  if (_photoWall &&
                                      _canToggleMotion &&
                                      index == _index &&
                                      media?.isMotion == true)
                                    PhotoWallPreviewMotion(
                                      thumbnail: thumbnail,
                                      transform: transform,
                                      enabled: !item.displaysStatic,
                                      onPressed: busy || item.edit != null
                                          ? null
                                          : _toggleMotion,
                                    ),
                                ]),
                              );
                            },
                          );
                        },
                      ),
                    ),
                    if (!reviewingRecording && media?.canPlayVideo == true)
                      Center(
                          child: IconButton.filledTonal(
                        key: const Key('preview-video-play'),
                        tooltip: '播放视频',
                        iconSize: 44,
                        onPressed: busy ? null : () => _playVideo(media!),
                        icon: const Icon(Icons.play_arrow_rounded),
                      )),
                    if ((!_photoWall || !_canToggleMotion) &&
                        widget.bridge.options.allowLivePhoto &&
                        media?.isMotion == true &&
                        (_canToggleMotion || !selected.displaysStatic))
                      Positioned(
                          left: 16,
                          bottom: 16,
                          child: Material(
                            color: const Color(0xd9202627),
                            borderRadius: BorderRadius.circular(24),
                            child:
                                Row(mainAxisSize: MainAxisSize.min, children: [
                              if (_canToggleMotion)
                                Semantics(
                                  toggled: !selected.displaysStatic,
                                  child: TextButton.icon(
                                    key: const Key('preview-motion-toggle'),
                                    onPressed: busy || selected.edit != null
                                        ? null
                                        : _toggleMotion,
                                    style: TextButton.styleFrom(
                                        foregroundColor: Colors.white,
                                        disabledForegroundColor:
                                            Colors.white54),
                                    icon: Icon(
                                        selected.displaysStatic
                                            ? Icons.radio_button_unchecked
                                            : Icons.motion_photos_on,
                                        size: 21),
                                    label: Text(selected.edit == null &&
                                            !selected.motionEnabled
                                        ? '动态已关闭 · 仅使用静态照片'
                                        : '动态'),
                                  ),
                                ),
                              if (!_canToggleMotion)
                                TextButton.icon(
                                  key: const Key('preview-motion-replay'),
                                  onPressed: busy ||
                                          _playing ||
                                          media?.canPreview != true
                                      ? null
                                      : () => _play(media!, revalidate: true),
                                  style: TextButton.styleFrom(
                                      foregroundColor: Colors.white,
                                      disabledForegroundColor: Colors.white70),
                                  icon: const Icon(Icons.motion_photos_on,
                                      size: 21),
                                  label: const Text('播放动态照片'),
                                ),
                            ]),
                          )),
                    if (snapshot.connectionState != ConnectionState.done &&
                        selected.displayedCopy == null)
                      Positioned(
                          key: ValueKey('loading-${selected.id}'),
                          top: 0,
                          left: 0,
                          right: 0,
                          child: DelayedPickerFeedback(
                              delay: const Duration(milliseconds: 200),
                              builder: (visible) => visible
                                  ? const LinearProgressIndicator()
                                  : const SizedBox.shrink())),
                  ]),
                ),
                ColoredBox(
                    color:
                        reviewingRecording ? Colors.black : MediaStyle.surface,
                    child: SafeArea(
                        top: false,
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            if (!singleRecording &&
                                _allowsSelection &&
                                thumbnails.isNotEmpty)
                              _thumbnailStrip(
                                  selected, thumbnails, selectedItems),
                            if (!_photoWall && selected.edit != null)
                              Padding(
                                  padding: const EdgeInsets.symmetric(
                                      horizontal: 16),
                                  child: Row(children: [
                                    Expanded(
                                        child: Text('已编辑 · 静态照片',
                                            style: const TextStyle(
                                                color: MediaStyle.muted,
                                                fontSize: 12))),
                                    if (_canEdit)
                                      TextButton(
                                          key: const Key(
                                              'preview-restore-original'),
                                          onPressed:
                                              busy ? null : _restoreOriginal,
                                          child: const Text('恢复原片')),
                                  ])),
                            if (snapshot.hasError)
                              Padding(
                                  padding: const EdgeInsets.symmetric(
                                      horizontal: 16),
                                  child: Row(children: [
                                    Expanded(
                                        child: Text(
                                            '${selected.displayedCopy != null ? '原片暂不可读取：' : ''}${describeMediaError(snapshot.error!)}',
                                            maxLines: 3,
                                            overflow: TextOverflow.ellipsis,
                                            style: const TextStyle(
                                                color: MediaStyle.warning,
                                                fontSize: 12))),
                                    TextButton(
                                        onPressed: busy
                                            ? null
                                            : () => setState(() {
                                                  _details.remove(selected.id);
                                                  _refreshRequested
                                                      .add(selected.id);
                                                }),
                                        child: const Text('重新读取')),
                                  ])),
                            if (_pageFailed &&
                                _index >= _albumEnd - 3 &&
                                _index < _albumEnd)
                              TextButton(
                                  onPressed: () =>
                                      _loadMoreIfNeeded(retry: true),
                                  child: const Text('加载后续照片失败，重试')),
                            if (_selectionCheck != null)
                              const LinearProgressIndicator(
                                  semanticsLabel: '正在检查视频'),
                            if (_notice != null &&
                                (!snapshot.hasError ||
                                    _notice !=
                                        describeMediaError(snapshot.error!)))
                              Padding(
                                  padding:
                                      const EdgeInsets.fromLTRB(16, 8, 16, 0),
                                  child: Text(_notice!,
                                      maxLines: 3,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                          color: MediaStyle.warning,
                                          fontSize: 12))),
                            if (_allowsSelection)
                              _selectionActions(
                                  selected, media, busy, reviewingRecording)
                            else
                              Padding(
                                  padding:
                                      const EdgeInsets.fromLTRB(16, 4, 16, 8),
                                  child: _reviewTools(selected, media, busy,
                                      reviewingRecording)),
                          ],
                        ))),
              ]);
            },
          ),
        ),
      ),
    );
    return UploadConfirmationLayer(
      photoWall: _photoWall,
      ownsConfirmation: _submitting,
      progress: widget.bridge.preparation,
      indicatorBuilder: widget.bridge.options.uploadIndicatorBuilder,
      onCancel: _cancelPreparation,
      child: page,
    );
  }

  Widget _selectionActions(SelectedAsset selected, MediaAsset? media, bool busy,
      bool reviewingRecording) {
    final embedded = widget.bridge.options.embeddedInHostRoute;
    Widget actions(bool showProgress) => Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (showProgress && !embedded)
              TextButton(
                onPressed: _cancelRequested ? null : _cancelPreparation,
                child: Text(_cancelRequested ? '正在取消…' : '取消准备'),
              ),
            MediaActionBar(
              confirmLabel: _completionLabel,
              leading: showProgress && embedded
                  ? CancelPickerConfirmation(
                      onPressed: _cancelRequested ? null : _cancelPreparation)
                  : _reviewTools(selected, media, busy, reviewingRecording),
              confirm: _completionButton(
                  busy, media?.isVideo ?? selected.isKnownVideo, showProgress),
            ),
          ],
        );

    if (!_submitting || widget.bridge.preparation.isUploading) {
      return actions(false);
    }
    return embedded ? DelayedPickerFeedback(builder: actions) : actions(true);
  }

  Widget _reviewTools(SelectedAsset selected, MediaAsset? media, bool busy,
          bool reviewingRecording) =>
      Row(
        mainAxisSize: _allowsSelection ? MainAxisSize.min : MainAxisSize.max,
        children: [
          if (_canEdit && !(media?.isVideo ?? selected.isKnownVideo))
            if (_photoWall)
              TextButton(
                  key: const Key('preview-edit'),
                  onPressed: busy || !_canEditCurrent ? null : _edit,
                  style: TextButton.styleFrom(
                      foregroundColor: Colors.white,
                      disabledForegroundColor: Colors.white38),
                  child: const Text('编辑'))
            else
              TextButton.icon(
                  key: const Key('preview-edit'),
                  onPressed: busy ? null : _edit,
                  style: TextButton.styleFrom(foregroundColor: MediaStyle.ink),
                  icon: const Icon(Icons.tune_rounded, size: 20),
                  label: const Text('编辑'))
          else if (!reviewingRecording && !_allowsSelection)
            Expanded(child: _assetName(selected)),
          if (_canEdit && !_allowsSelection) const Spacer(),
          if (widget.onRemove != null)
            IconButton(
                key: const Key('preview-remove'),
                tooltip: (media?.isVideo ?? selected.isKnownVideo)
                    ? '移除视频'
                    : '移除这张照片',
                onPressed: busy ? null : _remove,
                icon: const Icon(Icons.delete_outline)),
        ],
      );

  Widget _assetName(SelectedAsset asset) => Text(asset.name,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: const TextStyle(color: MediaStyle.muted, fontSize: 13));

  Widget _completionButton(bool busy, bool video, bool showProgress) {
    final explicitlyEmpty =
        _canSubmit && _selectionWasChanged && _selection.isEmpty;
    final suffix = widget.recordedVideoId != null && _assets.length == 1
        ? ''
        : _quickConfirm
            ? '（${video ? '当前视频' : '当前照片'}）'
            : ' (${_selection.length})';
    final progress = widget.bridge.preparation;
    final embedded = widget.bridge.options.embeddedInHostRoute;
    return FilledButton(
      key: const Key('preview-selection-done'),
      onPressed: busy || _selectionCheck != null || explicitlyEmpty
          ? null
          : _completeSelection,
      style: _photoWall
          ? PhotoWallAlbumStyle.uploadColors(MediaStyle.primary.copyWith(
              shape: const WidgetStatePropertyAll(StadiumBorder()),
            ))
          : _submitting && embedded
              ? MediaStyle.submitting
              : MediaStyle.primary,
      child: showProgress && !embedded
          ? ListenableBuilder(
              listenable: progress,
              builder: (_, __) =>
                  Text(progress.isActive ? progress.label : '正在准备…'))
          : MediaConfirmLabel(_completionLabel, suffix,
              spinning: showProgress && embedded),
    );
  }

  Widget _thumbnailList({
    required int itemCount,
    required IndexedWidgetBuilder itemBuilder,
  }) {
    if (!_photoWall) {
      return ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(
            horizontal: _thumbnailInset, vertical: 8),
        itemCount: itemCount,
        separatorBuilder: (_, __) => const SizedBox(width: _thumbnailGap),
        itemBuilder: itemBuilder,
      );
    }
    return LayoutBuilder(builder: (context, bounds) {
      if (_thumbnailViewportWidth != bounds.maxWidth) {
        _thumbnailViewportWidth = bounds.maxWidth;
        _revealBrowsingThumbnail();
      }
      // Fixed slots give an exact scroll extent before the last tile is built.
      // Split each gap across its neighbours, keeping both edge insets intact.
      return ListView.builder(
        controller: _wallThumbnailScroll,
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(
            horizontal: _thumbnailInset - _thumbnailGap / 2, vertical: 8),
        itemExtent: _thumbnailWidth + _thumbnailGap,
        itemCount: itemCount,
        itemBuilder: (context, index) => Padding(
          padding: const EdgeInsets.symmetric(horizontal: _thumbnailGap / 2),
          child: itemBuilder(context, index),
        ),
      );
    });
  }

  Widget _thumbnailStrip(SelectedAsset current, List<SelectedAsset> thumbnails,
      List<SelectedAsset> selection) {
    return SizedBox(
        height: 80,
        child: _thumbnailList(
          itemCount: thumbnails.length,
          itemBuilder: (context, index) {
            final item = thumbnails[index];
            final disabled = _navigating || _wallSelectionBlocked(item);
            final rank = _photoWall
                ? selection.indexWhere((asset) => asset.id == item.id)
                : index;
            return Semantics(
              label: rank < 0
                  ? '未选择，${item.name}'
                  : '已选第 ${rank + 1} 张，${item.name}',
              button: true,
              enabled: _photoWall ? !disabled : null,
              child: InkWell(
                key: ValueKey('preview-thumbnail-${item.id}'),
                onTap: disabled ? null : () => _showSelected(item),
                child: Container(
                  width: _thumbnailWidth,
                  clipBehavior: Clip.antiAlias,
                  padding: const EdgeInsets.all(2),
                  decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(
                          width: 2,
                          color: item.id == current.id
                              ? MediaStyle.accent
                              : Colors.transparent)),
                  child: FutureBuilder<MediaAsset>(
                      // Album thumbnails already exist on iOS/Android. Do not
                      // start full original/video extraction just for this strip.
                      future: item.entity != null || rank < 0
                          ? _details[item.id]
                          : _inspect(item),
                      builder: (_, snapshot) => Stack(
                            fit: StackFit.expand,
                            children: [
                              PhotoThumbnail(
                                  selected: item, media: snapshot.data),
                              PhotoMotionBadge(
                                  bridge: widget.bridge,
                                  selected: item,
                                  media: snapshot.data,
                                  child: const Positioned(
                                      left: 2,
                                      bottom: 2,
                                      child: Icon(Icons.motion_photos_on,
                                          size: 16, color: Colors.white))),
                              if (rank < 0)
                                ColoredBox(
                                    key: ValueKey(
                                        'preview-deselected-${item.id}'),
                                    color: const Color(0x99808080)),
                            ],
                          )),
                ),
              ),
            );
          },
        ));
  }
}
