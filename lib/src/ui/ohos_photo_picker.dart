import 'dart:async';

import 'package:flutter/foundation.dart' show SynchronousFuture;
import 'package:flutter/material.dart';

import 'package:flutter/services.dart';

import '../media/media_bridge.dart';
import '../api/photo_picker_options.dart';
import 'photo_preview_screen.dart';
import 'photo_thumbnail.dart';
import 'photo_wall_album_style.dart';
import 'ohos_photo_wall_grid.dart';
import 'picker_route_completion.dart';
import '../media/photo_preparation.dart';
import '../media_colors.dart';
import 'captured_photo_strip.dart';
import 'capture_photo_review.dart';
import 'media_style.dart';

/// The system grid grants access as the user selects each photo. Edits and
/// selection remain local to this route until the user explicitly completes it.
class OhosPhotoPickerScreen extends StatefulWidget {
  const OhosPhotoPickerScreen({
    super.key,
    required this.bridge,
    required this.initialSelection,
    required this.maxAssets,
    this.completionLabel = '完成',
    this.selectionRequestId,
    this.referencesOnly = false,
    this.minDurationSeconds,
    this.maxDurationSeconds,
    this.onConfirm,
    this.onWallAccessDenied,
    this.enableCamera = false,
    this.saveCapturedToAlbum = false,
  });

  final bool enableCamera, saveCapturedToAlbum;
  final VoidCallback? onWallAccessDenied;
  final MediaBridge bridge;
  final List<SelectedAsset> initialSelection;
  final int maxAssets;
  final String? selectionRequestId;
  final bool referencesOnly;
  final int? minDurationSeconds, maxDurationSeconds;
  final String completionLabel;
  final Future<void> Function(List<SelectedAsset>)? onConfirm;

  @override
  State<OhosPhotoPickerScreen> createState() => _OhosPhotoPickerScreenState();
}

class _OhosPhotoPickerScreenState extends State<OhosPhotoPickerScreen>
    with WidgetsBindingObserver {
  late final _versions = <String, SelectedAsset>{
    for (final asset in widget.initialSelection) asset.id: asset,
  };
  late List<String> _ids = _versions.keys.toList();
  final _displayedPaths = <String, String>{};
  final _uploadCardKey = GlobalKey();
  final _gridKey = GlobalKey();
  Animation<double>? _routeAnimation;
  Animation<double>? _coverAnimation;
  Map<String, Object>? _lastViewport;
  Future<void> _viewportUpdates = Future.value();
  bool _viewportScheduled = false;
  bool _foreground = true;
  MethodChannel? _channel;
  bool _ready = false;
  bool _viewing = false;
  bool _warmingPreview = false;
  bool _completing = false;
  bool _capturing = false;
  final _completion = PickerRouteCompletion<List<SelectedAsset>?>();
  final _children = PickerChildRoutes();
  bool _closing = false;
  bool _inNativePreview = false;
  String _albumName = '最近项目';
  bool _choosingAlbum = false;
  bool _checkingVideo = false;
  bool _clearedSelection = false;
  int _nativeRevision = 0;
  Future<void> _nativeUpdates = Future.value();
  String? _currentUri;
  bool _browserMotion = false;
  bool _changingMotion = false;
  String? _notice;

  bool get _isWallAlbum =>
      widget.bridge.options.photoWallAlbum &&
      widget.bridge.options.albumMode == PhotoMediaMode.photoOnly &&
      !widget.referencesOnly;
  // The H5 photo wall checks access before pushing Flutter. Never switch
  // this visit to a system grid if access changes while it is open.
  bool get _hostWall =>
      _isWallAlbum &&
      widget.bridge.options.embeddedInHostRoute &&
      widget.selectionRequestId == null;

  // Local lists can reuse the wall gallery only with an existing full grant.
  // Host-owned URI pickers and limited-access visits stay on the system grid.
  bool get _localGrid =>
      widget.bridge.options.usePhotoWallGrid &&
      !_isWallAlbum &&
      !widget.referencesOnly &&
      widget.selectionRequestId == null;
  PhotoMediaMode get _mode => widget.bridge.options.albumMode;
  bool? _directWall;
  Future<void>? _accessCheck;
  bool _checkAgain = false;
  String _wallAlbumId = '';
  Future<void> _wallSelections = Future.value();
  int _pendingSelections = 0;

  Future<void> _checkWallAccess({bool request = false}) async {
    if (!mounted || _closing || !(_isWallAlbum || _localGrid)) return;
    if (_accessCheck != null) {
      // A second resume can invalidate an earlier, still pending grant.
      if (_hostWall) _checkAgain = true;
      return;
    }
    final check = _readWallAccess(request);
    _accessCheck = check;
    if (_hostWall) widget.bridge.preparation.pendingAlbumCheck = check;
    try {
      await check;
    } finally {
      _clearAccessCheck();
    }
  }

  void _clearAccessCheck() {
    if (_accessCheck == null) return;
    final preparation = widget.bridge.preparation;
    if (identical(preparation.pendingAlbumCheck, _accessCheck)) {
      preparation.pendingAlbumCheck = null;
    }
    _accessCheck = null;
  }

  Future<void> _readWallAccess(bool request) async {
    bool granted;
    do {
      _checkAgain = false;
      granted = false;
      try {
        final status = ohosWallChannel
            .invokeMethod<bool>('wallAlbumPermission', {'request': request});
        // Bound only the host's silent check, never a user-facing prompt.
        final result = _hostWall
            ? await status.timeout(const Duration(seconds: 10),
                onTimeout: () => false)
            : await status;
        granted = result == true;
      } on PlatformException {
        // Limited gallery access still works through the system picker.
      } on MissingPluginException {
        // Older hosts can keep using their embedded picker.
      }
    } while (_checkAgain && granted && mounted && !_closing);
    if (!mounted || _closing || _directWall == granted) return;
    if (_hostWall && !granted) {
      _markClosing();
      // Confirmation can be awaiting a crop or upload while the grid is
      // covered. Cancel it now, before any route completion can resume work.
      widget.bridge.preparation.cancel();
      if (_directWall == true) _closeWallLibrary();
      setState(() {
        _directWall = null;
        _ready = false;
      });
      widget.onWallAccessDenied?.call();
      _children.close();
      _completion.finish(ModalRoute.of(context)!, null);
      return;
    }
    if (_directWall == true && !granted) _closeWallLibrary();
    setState(() {
      _directWall = granted;
      _ready = granted;
      _albumName = '最近项目';
      _wallAlbumId = '';
    });
    _updatePreloads();
  }

  void _closeWallLibrary() =>
      ohosWallChannel.invokeMethod<void>('wallAlbumClose').ignore();

  void _wallReadError(Object error) {
    if (error is PlatformException && error.code == 'permission_denied') {
      unawaited(_checkWallAccess());
    }
  }

  Future<void> _authorizeWall(SelectedAsset asset) async {
    if (asset.capture != null) return;
    try {
      final granted =
          await ohosWallChannel.invokeMethod<bool>('wallAlbumAuthorize', {
        'id': asset.id,
        'maxAssets': widget.maxAssets,
        if (_mode != PhotoMediaMode.photoOnly) 'albumMode': _mode.name,
        if (widget.selectionRequestId != null)
          'requestId': widget.selectionRequestId,
      });
      if (granted != true) {
        throw PlatformException(
            code: 'permission_denied', message: '未能读取这张照片，请重新选择。');
      }
    } catch (error) {
      _wallReadError(error);
      rethrow;
    }
  }

  bool get _wallSelectionFull =>
      _isWallAlbum && _ids.length >= widget.maxAssets;

  void _toggleWall(String id) {
    if (!_ready || _closing || _viewing || _completing || _directWall != true) {
      return;
    }
    setState(() => _pendingSelections++);
    _wallSelections = _wallSelections
        .then<void>((_) async {
          if (!mounted || _closing || _directWall != true) return;
          if (_ids.contains(id)) {
            _setSelection(_ids.where((v) => v != id).toList());
            return;
          }
          // Check again after any earlier taps waiting for native access.
          if (_wallSelectionFull) return;
          if (_ids.length >= widget.maxAssets && widget.maxAssets != 1) {
            setState(() => _notice = '最多选择 ${widget.maxAssets} 张照片。');
            return;
          }
          await _authorizeWall(_asset(id));
          if (mounted && !_closing && _directWall == true) {
            _setSelection([if (widget.maxAssets != 1) ..._ids, id]);
          }
        })
        .catchError(_showError)
        .whenComplete(() {
          if (mounted) setState(() => _pendingSelections--);
        });
  }

  Future<void> _chooseWallAlbum() async {
    if (_choosingAlbum || _closing) return;
    setState(() => _choosingAlbum = true);
    try {
      final albums = await ohosWallChannel.invokeListMethod<Map>(
              'wallAlbums',
              _mode == PhotoMediaMode.photoOnly
                  ? null
                  : {'albumMode': _mode.name}) ??
          const [];
      if (!mounted || _closing || _directWall != true) return;
      final available = <String, String>{
        '': '最近项目',
        for (final a in albums) a['id'] as String: a['name'] as String,
      };
      final navigator = Navigator.of(context);
      final labels = MaterialLocalizations.of(context);
      final next = await _children.push(
          navigator,
          ModalBottomSheetRoute<String>(
              capturedThemes:
                  InheritedTheme.capture(from: context, to: navigator.context),
              isScrollControlled: false,
              barrierLabel: labels.scrimLabel,
              barrierOnTapHint: labels.scrimOnTapHint(labels.bottomSheetLabel),
              modalBarrierColor:
                  Theme.of(context).bottomSheetTheme.modalBarrierColor,
              backgroundColor: Colors.white,
              builder: (sheet) => SafeArea(
                      child: ListView(shrinkWrap: true, children: [
                    for (final entry in available.entries)
                      ListTile(
                          title: Text(entry.value,
                              style: const TextStyle(color: Colors.black87)),
                          selected: entry.key == _wallAlbumId,
                          onTap: () => Navigator.pop(sheet, entry.key)),
                  ]))));
      if (mounted && !_closing && next != null) {
        setState(() {
          _wallAlbumId = next;
          _albumName = available[next]!;
        });
      }
    } catch (error) {
      _wallReadError(error);
      _showError(error);
    } finally {
      if (mounted) setState(() => _choosingAlbum = false);
    }
  }

  Future<void> _confirmWallItems(List<SelectedAsset> selected) async {
    for (final item in selected) {
      await _authorizeWall(item);
      if (!mounted || _closing) throw const PhotoPreparationCancelled();
    }
    await widget.onConfirm?.call(selected);
  }

  SelectedAsset? get _browserMotionAsset {
    final uri = _currentUri;
    if (uri == null ||
        !_inNativePreview ||
        !_browserMotion ||
        widget.referencesOnly ||
        !widget.bridge.options.allowLivePhoto) {
      return null;
    }
    return _asset(uri);
  }

  List<SelectedAsset> get _selection =>
      _ids.map((id) => _versions[id]!).toList(growable: false);

  String? get _unselectedCurrent => _ids.isEmpty &&
          !_clearedSelection &&
          _inNativePreview &&
          !(widget.referencesOnly &&
              widget.bridge.options.albumMode == PhotoMediaMode.videoOnly)
      ? _currentUri
      : null;

  SelectedAsset _asset(String uri) {
    final prior = _versions[uri];
    if (prior != null) return prior;
    final name = Uri.tryParse(uri)?.pathSegments.lastOrNull;
    return SelectedAsset(
        id: uri, name: name == null || name.isEmpty ? '照片' : name);
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (_isWallAlbum || _localGrid) {
      unawaited(_checkWallAccess(request: _isWallAlbum && !_hostWall));
    }
    widget.bridge.preparation.addListener(_preparationChanged);
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    _foreground = lifecycle == null || lifecycle == AppLifecycleState.resumed;
  }

  void _preparationChanged() {
    if ((_completing || _capturing) && mounted) setState(() {});
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final route = ModalRoute.of(context);
    final animation = route?.animation;
    if (!identical(animation, _routeAnimation)) {
      _routeAnimation?.removeStatusListener(_routeStatusChanged);
      _routeAnimation = animation;
      animation?.addStatusListener(_routeStatusChanged);
    }
    final coverAnimation = route?.secondaryAnimation;
    if (!identical(coverAnimation, _coverAnimation)) {
      _coverAnimation?.removeStatusListener(_routeStatusChanged);
      _coverAnimation = coverAnimation;
      coverAnimation?.addStatusListener(_routeStatusChanged);
    }
    _scheduleViewport();
  }

  void _routeStatusChanged(AnimationStatus _) => _scheduleViewport();

  @override
  void didChangeMetrics() => _scheduleViewport();

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _foreground = state == AppLifecycleState.resumed;
    if (_foreground && _directWall == true) unawaited(_checkWallAccess());
    _updatePreloads();
    _scheduleViewport();
  }

  void _scheduleViewport() {
    if (_viewportScheduled || !mounted) return;
    _viewportScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _viewportScheduled = false;
      if (mounted) _updateViewport().catchError(_showError);
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  Future<void> _updateViewport() {
    _viewportUpdates =
        _viewportUpdates.catchError((Object _) {}).then((_) async {
      final channel = _channel;
      if (!mounted || channel == null) return;
      final box = _gridKey.currentContext?.findRenderObject();
      if (box is! RenderBox || !box.attached || !box.hasSize) return;
      final origin = box.localToGlobal(Offset.zero);
      final scale = View.of(context).devicePixelRatio;
      final route = ModalRoute.of(context);
      final visible = _foreground &&
          !_closing &&
          (!_viewing || _warmingPreview) &&
          !_capturing &&
          (route?.isCurrent ?? true) &&
          (_routeAnimation == null || _routeAnimation!.isCompleted) &&
          // OHOS shifts the underlying route left while a preview covers it.
          // Navigator.pop completes before that secondary animation settles.
          // Keep the native sibling hidden until its global bounds are final.
          (_coverAnimation == null || _coverAnimation!.isDismissed);
      final card = _uploadCardKey.currentContext?.findRenderObject();
      Rect? cutout;
      if (_completing &&
          widget.bridge.preparation.isUploading &&
          card is RenderBox &&
          card.attached &&
          card.hasSize) {
        cutout = (card.localToGlobal(Offset.zero) - origin) & card.size;
      }
      final viewport = <String, Object>{
        'left': origin.dx * scale,
        'top': origin.dy * scale,
        'width': box.size.width * scale,
        'height': box.size.height * scale,
        'visible': visible,
        'interactive': !_completing && !_viewing,
        // The real system grid is above Flutter. Keep its thumbnails visible
        // around the part occupied by the Flutter card and pass taps through.
        if (cutout != null) ...{
          'cardLeft': cutout.left * scale,
          'cardTop': cutout.top * scale,
          'cardWidth': cutout.width * scale,
          'cardHeight': cutout.height * scale,
          'cardRadius': _isWallAlbum
              ? UploadConfirmationLayer.wallRadius * scale
              : 13 * scale,
          if (_isWallAlbum)
            'cardScrim': _arkColor(UploadConfirmationLayer.wallScrimArgb),
        },
      };
      if (_lastViewport != null &&
          viewport.entries
              .every((entry) => _lastViewport![entry.key] == entry.value) &&
          viewport.length == _lastViewport!.length) {
        return;
      }
      // System PhotoPicker cannot export pixels into OhosView's texture. Its
      // real ArkUI view is positioned over this slot in the app's native page.
      await channel.invokeMethod<void>('setViewport', viewport);
      _lastViewport = viewport;
    });
    return _viewportUpdates;
  }

  @override
  void dispose() {
    _clearAccessCheck();
    if (_directWall == true) _closeWallLibrary();
    widget.bridge.preloadSelection(const []);
    widget.bridge.preparation.removeListener(_preparationChanged);
    if (_completing && !_closing) {
      widget.bridge.preparation.cancelUploadOnRemoval();
    }
    WidgetsBinding.instance.removeObserver(this);
    _routeAnimation?.removeStatusListener(_routeStatusChanged);
    _coverAnimation?.removeStatusListener(_routeStatusChanged);
    final viewport = _lastViewport;
    if (viewport != null) {
      _channel?.invokeMethod<void>('setViewport', {
        ...viewport,
        'visible': false,
      }).catchError((Object _) {});
    }
    _channel?.setMethodCallHandler(null);
    super.dispose();
  }

  void _showError(Object error) {
    if (mounted) setState(() => _notice = describeMediaError(error));
  }

  Future<void> _created(int id) async {
    final channel = MethodChannel('live_photo_kit/photo_picker/$id');
    _channel = channel;
    channel.setMethodCallHandler(_onNativeEvent);
    try {
      await _updateViewport();
      final revision = _nativeRevision;
      final state = await channel.invokeMapMethod<Object?, Object?>('getState');
      if (!mounted) return;
      if (state != null) {
        // Events arriving during this request are newer than its snapshot.
        if (revision == _nativeRevision) _setSelection(state['uris']);
        setState(() {
          _ready = _ready || state['ready'] == true;
          if (revision == _nativeRevision) {
            _checkingVideo = state['checkingVideo'] == true;
            _inNativePreview = state['inPreview'] == true;
            _currentUri = state['uri'] as String?;
            _browserMotion = state['browserMotion'] == true;
            _albumName = state['albumName'] as String? ?? _albumName;
            _choosingAlbum = state['choosingAlbum'] == true;
          }
        });
      }
      if (_ready) {
        await _syncNative();
        final item = _browserMotionAsset;
        if (item != null && item.displaysStatic) {
          await _setBrowserMotion(item, false);
        }
      }
    } catch (error) {
      _showError(error);
    }
  }

  void _setSelection(Object? value) {
    if (value is! List || value.any((uri) => uri is! String || uri.isEmpty)) {
      throw PlatformException(
          code: 'invalid_picker_result', message: '图库未返回有效的照片标识，请重新选择。');
    }
    final incoming = value.cast<String>().toSet();
    // A system single selection replaces a captured photo as well.
    final ids = (widget.maxAssets == 1 && incoming.isNotEmpty) ||
            !_ids.any((id) => _versions[id]?.capture != null)
        ? incoming.toList()
        : [
            ..._ids.where((id) =>
                _versions[id]?.capture != null || incoming.contains(id)),
            ...incoming.where((id) => !_ids.contains(id)),
          ];
    if (ids.length > widget.maxAssets) {
      unawaited(_syncNative());
      throw PlatformException(
          code: 'selection_limit', message: '最多选择 ${widget.maxAssets} 张照片。');
    }
    for (final id in ids) {
      _versions[id] ??= _asset(id);
    }
    _displayedPaths.removeWhere((id, _) => !ids.contains(id));
    setState(() {
      if (_inNativePreview && _ids.isNotEmpty && ids.isEmpty) {
        _clearedSelection = true;
      }
      _ids = ids;
      _notice = null;
    });
    _updatePreloads();
  }

  bool get _validateVideoDuration =>
      widget.bridge.options.albumMode == PhotoMediaMode.videoOnly &&
      (widget.minDurationSeconds != null || widget.maxDurationSeconds != null);

  void _updatePreloads() {
    if (!mounted || widget.referencesOnly) return;
    widget.bridge.preloadSelection(_ready &&
            _foreground &&
            !_closing &&
            !_viewing &&
            !_capturing &&
            !_completing
        ? _selection
            .where((asset) => !asset.displaysStatic)
            .map((asset) => asset.id)
        : const <String>[]);
  }

  void _markClosing() {
    _closing = true;
    _updatePreloads();
    _scheduleViewport();
  }

  Future<Object?> _onNativeEvent(MethodCall call) async {
    if (!mounted || _closing) return null;
    if (_completing &&
        widget.bridge.preparation.isUploading &&
        const {'selectionChanged', 'albumChanged', 'browserChanged'}
            .contains(call.method)) {
      return null;
    }
    _nativeRevision++;
    final args = call.arguments;
    try {
      switch (call.method) {
        case 'selectionChanged':
          final selection = args as Map;
          if (!_viewing &&
              !_capturing &&
              (!_completing || _validateVideoDuration)) {
            _setSelection(selection['uris']);
            setState(() {
              _checkingVideo = selection['checkingVideo'] == true;
              final message = selection['message'];
              if (message is String && message.isNotEmpty) _notice = message;
            });
            await _queueNativeUpdate(syncSelection: false);
          }
          break;
        case 'albumChanged':
          setState(() {
            _albumName = (args as Map)['albumName'] as String? ?? _albumName;
            _choosingAlbum = args['choosingAlbum'] == true;
          });
          break;
        case 'browserChanged':
          final previousMotionId = _browserMotionAsset?.id;
          setState(() {
            _inNativePreview = (args as Map)['inPreview'] == true;
            final nextUri = args['uri'] as String?;
            if (!_inNativePreview || _currentUri != nextUri) {
              _clearedSelection = false;
            }
            _currentUri = nextUri;
            _browserMotion = args['browserMotion'] == true;
          });
          final item = _browserMotionAsset;
          if (item != null &&
              item.id != previousMotionId &&
              item.displaysStatic) {
            await _setBrowserMotion(item, false);
          }
          break;
        case 'ready':
          setState(() => _ready = true);
          await _syncNative();
          break;
        case 'error':
          setState(() => _notice =
              (args as Map)['message'] as String? ?? '图库暂时不可用，请返回后重试。');
          break;
      }
    } catch (error) {
      _showError(error);
    }
    return null;
  }

  Future<bool> _setBrowserMotion(SelectedAsset item, bool enabled) async =>
      await _channel?.invokeMethod<bool>(
          'setBrowserMotion', {'uri': item.id, 'enabled': enabled}) ??
      false;

  Future<void> _toggleBrowserMotion() async {
    final item = _browserMotionAsset;
    if (item == null || item.edit != null || _changingMotion || _completing) {
      return;
    }
    final enabled = !item.motionEnabled;
    setState(() => _changingMotion = true);
    try {
      if (await _setBrowserMotion(item, enabled) && mounted) {
        setState(() => _versions[item.id] = item.withMotionEnabled(enabled));
        _updatePreloads();
      }
    } catch (error) {
      _showError(error);
    } finally {
      if (mounted) setState(() => _changingMotion = false);
    }
  }

  Future<void> _syncNative() async {
    await _queueNativeUpdate(syncSelection: true);
  }

  Future<void> _queueNativeUpdate({required bool syncSelection}) {
    _nativeUpdates = _nativeUpdates.then<void>((_) async {
      if (!mounted) return;
      if (syncSelection && _ready) {
        await _channel?.invokeMethod<void>('syncSelection', {
          'uris': _ids.where((id) => _versions[id]?.capture == null).toList(),
          'externalCount':
              _ids.where((id) => _versions[id]?.capture != null).length,
        });
      }
      await _replaceSelectedPreviews();
      _updatePreloads();
    }).catchError((Object error) => _showError(error));
    return _nativeUpdates;
  }

  Future<void> _replaceSelectedPreviews() async {
    final channel = _channel;
    if (channel == null || !_ready) return;
    // A replacement only changes the picker's display. Original URIs remain
    // the identity used for inspection and full Live Photo export.
    for (final asset in _selection) {
      if (asset.capture != null) continue;
      if (!mounted || !_ids.contains(asset.id)) continue;
      final path = asset.displayedCopy?.path;
      if (path == _displayedPaths[asset.id]) continue;
      try {
        await channel.invokeMethod<void>('replacePreview', {
          'assetId': asset.id,
          'path': path,
        });
        if (path == null) {
          _displayedPaths.remove(asset.id);
        } else {
          _displayedPaths[asset.id] = path;
        }
      } catch (error) {
        // One failed thumbnail must not prevent other edited photos updating.
        _showError(error);
      }
    }
  }

  bool? _videoType(SelectedAsset asset) {
    if (asset.capture != null) return asset.capture!.isVideo;
    if (asset.displaysStatic) return false;
    return switch (widget.bridge.options.albumMode) {
      PhotoMediaMode.photoOnly => false,
      PhotoMediaMode.videoOnly => true,
      PhotoMediaMode.photoAndVideo =>
        widget.bridge.inspectedVideoType(asset.id),
    };
  }

  Future<void> _preview(
      {bool edit = false,
      String? focusId,
      List<String>? albumCandidates}) async {
    if (!_ready ||
        _closing ||
        _viewing ||
        _capturing ||
        _completing ||
        _changingMotion ||
        (_ids.isEmpty && focusId == null)) {
      return;
    }
    if (_inNativePreview && edit && !_ids.contains(_currentUri)) return;
    final direct = _directWall == true;
    final albumId = _wallAlbumId;
    final candidates = albumCandidates == null
        ? List<SelectedAsset>.of(_selection)
        : albumCandidates.map(_asset).toList();
    if (focusId != null && !candidates.any((item) => item.id == focusId)) {
      candidates.add(_asset(focusId));
    }
    final current = focusId ?? (_inNativePreview ? _currentUri : _ids.first);
    var index = candidates.indexWhere((asset) => asset.id == current);
    setState(() {
      _viewing = true;
      _warmingPreview = true;
      _notice = null;
    });
    _updatePreloads();
    try {
      if (edit) {
        // In a mixed album the system only gives us URIs. Use cached types
        // first, inspecting an unknown candidate only when edit is requested.
        final editable = _inNativePreview
            ? candidates.where((a) => a.id == current)
            : candidates.reversed;
        index = -1;
        for (final asset in editable) {
          final video = _videoType(asset) ??
              (await widget.bridge.inspect(asset.id)).isVideo;
          if (!mounted || _closing) return;
          if (!video) {
            index = candidates.indexOf(asset);
            break;
          }
        }
        if (index < 0) {
          setState(() => _notice = '请选择照片进行编辑。');
          return;
        }
      }
      final first = candidates[index < 0 ? 0 : index];
      if (direct) {
        await _authorizeWall(first);
        if (!mounted || _closing || !_foreground) return;
      }
      final media = await widget.bridge.inspect(first.id);
      if (!mounted || _closing || !_foreground) return;
      final path = first.displayedCopy?.path ??
          first.capture?.stillPath ??
          first.previewPath ??
          media.stillPath;
      if (path != null && path.isNotEmpty) {
        await PhotoThumbnail.precachePreviewCover(context, path);
      }
      if (!mounted || _closing || !_foreground) return;
      if (_isWallAlbum && _inNativePreview) {
        // A review opened from the system browser should return to the grid.
        await _channel?.invokeMethod<void>('exitPreview');
        if (!mounted || _closing || !_foreground) return;
      }
      _warmingPreview = false;
      await _updateViewport();
      if (!mounted || _closing || !_foreground) return;
      Widget preview(BuildContext previewContext) => PhotoPreviewScreen(
            bridge: widget.bridge,
            pickerRoutes: _hostWall ? _children : null,
            completionLabel: _isWallAlbum ? '完成' : widget.completionLabel,
            assets: candidates,
            initialIndex: index < 0 ? 0 : index,
            initialInspection: SynchronousFuture(media),
            initialSelection: _selection,
            beforeInspect: direct ? _authorizeWall : null,
            validateSelection:
                direct ? (asset, _) => _authorizeWall(asset) : null,
            loadMore: direct && albumCandidates != null
                ? (loaded) async =>
                    (await readWallPhotos(albumId, loaded, mode: _mode))
                        .map((p) => _asset(p.id))
                        .toList()
                : null,
            maxSelection: widget.maxAssets,
            editOnEntry: edit,
            onEdited: (asset) => _versions[asset.id] = asset,
            onSelectionChanged: (selection) {
              for (final asset in selection) {
                _versions[asset.id] = asset;
              }
              _ids = selection.map((asset) => asset.id).toList();
            },
            onComplete: _isWallAlbum ? null : widget.onConfirm,
            onConfirmed: _isWallAlbum
                ? null
                : (selection) {
                    if (previewContext.mounted) {
                      Navigator.of(previewContext).pop(selection);
                    }
                  },
          );
      // The system grid is a native overlay. Once it hides, sliding the
      // Flutter page in would expose the empty area underneath it.
      final route = widget.bridge.options.embeddedInHostRoute
          ? PageRouteBuilder<List<SelectedAsset>>(
              transitionDuration: Duration.zero,
              reverseTransitionDuration: Duration.zero,
              pageBuilder: (context, _, __) => preview(context))
          : MaterialPageRoute<List<SelectedAsset>>(builder: preview);
      final result = await _children.push(Navigator.of(context), route);
      if (!mounted || _closing) return;
      if (result != null) {
        _markClosing();
        _completion.finish(ModalRoute.of(context)!, result);
        return;
      }
      await _syncNative();
      final item = _browserMotionAsset;
      if (item != null) await _setBrowserMotion(item, !item.displaysStatic);
    } catch (error) {
      _showError(error);
    } finally {
      if (mounted && !_closing) {
        setState(() {
          _warmingPreview = false;
          _viewing = false;
        });
        _updatePreloads();
        _scheduleViewport();
      }
    }
  }

  Future<void> _capture() async {
    if (!_ready ||
        _viewing ||
        _capturing ||
        _completing ||
        _ids.length >= widget.maxAssets) {
      return;
    }
    setState(() {
      _capturing = true;
      _notice = null;
    });
    _updatePreloads();
    try {
      await _updateViewport();
      if (!mounted || _closing) return;
      final selection = await captureAndReviewPhotos(context,
          bridge: widget.bridge,
          initialSelection: _selection,
          maxSelection: widget.maxAssets,
          completionLabel: widget.completionLabel,
          saveToAlbum: widget.saveCapturedToAlbum,
          onConfirm: widget.onConfirm);
      if (!mounted || _closing || selection == null) return;
      _markClosing();
      _completion.finish(ModalRoute.of(context)!, selection);
    } catch (error) {
      _showError(error);
    } finally {
      if (mounted) {
        setState(() => _capturing = false);
        _updatePreloads();
        _scheduleViewport();
      }
    }
  }

  Future<void> _complete() async {
    final current = _unselectedCurrent;
    if (!_ready ||
        _closing ||
        _viewing ||
        _capturing ||
        _completing ||
        _changingMotion ||
        (_ids.isEmpty && current == null)) {
      return;
    }
    final albumRoute = ModalRoute.of(context)!;
    var selected = _selection;
    setState(() {
      _completing = true;
      _notice = null;
    });
    _updatePreloads();
    try {
      if (current != null) {
        final granted = await _channel
            ?.invokeMethod<bool>('authorizeCurrent', {'uri': current});
        if (!mounted || _closing || _unselectedCurrent != current) return;
        if (granted != true) {
          setState(() => _notice = '请在系统预览中勾选当前项目后继续。');
          return;
        }
        selected = [_asset(current)];
      }
      if (_validateVideoDuration) {
        for (final asset in selected) {
          final message = await _channel!.invokeMethod<String>(
              'checkVideoForCompletion', {'uri': asset.id});
          if (!mounted || _closing) return;
          if (message != null) {
            setState(() => _notice = message);
            return;
          }
        }
      }
      await _updateViewport();
      if (_directWall == true) {
        await _confirmWallItems(selected);
      } else {
        await widget.onConfirm?.call(selected);
      }
      if (mounted && !_closing) {
        _markClosing();
        _completion.finish(albumRoute, selected);
      }
    } on PhotoPreparationCancelled {
      // Keep the existing selection for retry.
    } catch (error) {
      if (mounted) {
        _notice = showPhotoConfirmationError(context, widget.bridge, error);
      }
    } finally {
      if (mounted && !_closing) {
        setState(() => _completing = false);
        _updatePreloads();
        _scheduleViewport();
      }
    }
  }

  Future<void> _back() async {
    if (_closing ||
        _viewing ||
        _capturing ||
        (_completing &&
            (!widget.bridge.preparation.isCancelled ||
                widget.bridge.preparation.isUploading))) {
      return;
    }
    if (_choosingAlbum) {
      await _setAlbumChooser(false);
    } else if (_inNativePreview) {
      try {
        await _channel?.invokeMethod<void>('exitPreview');
      } catch (error) {
        _showError(error);
      }
    } else {
      _markClosing();
      Navigator.of(context).pop();
    }
  }

  Future<void> _setAlbumChooser(bool visible) async {
    if (_directWall == true) return _chooseWallAlbum();
    try {
      await _channel
          ?.invokeMethod<void>('setAlbumChooser', {'visible': visible});
    } catch (error) {
      _showError(error);
    }
  }

  Future<void> _previewSelected() async {
    if (!widget.referencesOnly) return _preview();
    try {
      await _channel?.invokeMethod<void>('previewSelected');
    } catch (error) {
      _showError(error);
    }
  }

  @override
  Widget build(BuildContext context) {
    _completion.observe(context);
    _scheduleViewport();
    final available = _pendingSelections == 0 &&
        _ready &&
        !_viewing &&
        !_capturing &&
        !_completing &&
        !_changingMotion;
    final enabled = available && !_checkingVideo && _ids.isNotEmpty;
    final current = _unselectedCurrent;
    final editCandidates =
        _selection.where((a) => !_inNativePreview || a.id == _currentUri);
    final canEdit = enabled && editCandidates.any((a) => _videoType(a) != true);
    final motion = _browserMotionAsset;
    final wallAlbum = _isWallAlbum;
    final wallGrid = wallAlbum &&
        !_inNativePreview &&
        (!_choosingAlbum || _directWall == true);
    final background =
        wallGrid ? PhotoWallAlbumStyle.background : MediaStyle.canvas;
    final page = Theme(
        data: MediaStyle.theme,
        child: PopScope(
          canPop: !_inNativePreview &&
              !_choosingAlbum &&
              !_viewing &&
              !_capturing &&
              (!_completing ||
                  (widget.bridge.preparation.isCancelled &&
                      !widget.bridge.preparation.isUploading)),
          onPopInvokedWithResult: (didPop, _) {
            if (didPop) {
              if (_completing && !_closing) {
                widget.bridge.preparation.cancelUploadOnRemoval();
              }
              _markClosing();
            } else {
              _back();
            }
          },
          child: Scaffold(
            backgroundColor: background,
            appBar: AppBar(
              backgroundColor: background,
              foregroundColor: wallGrid ? Colors.black87 : Colors.white,
              systemOverlayStyle: wallGrid ? SystemUiOverlayStyle.dark : null,
              centerTitle: true,
              title: _inNativePreview
                  ? Text(widget.bridge.options.albumMode ==
                          PhotoMediaMode.videoOnly
                      ? '视频预览'
                      : widget.bridge.options.albumMode ==
                              PhotoMediaMode.photoOnly
                          ? '照片预览'
                          : '预览')
                  : TextButton(
                      onPressed: available
                          ? () => _setAlbumChooser(!_choosingAlbum)
                          : null,
                      style: wallGrid
                          ? _buttonStyle.copyWith(
                              foregroundColor:
                                  const WidgetStatePropertyAll(Colors.black87))
                          : _buttonStyle,
                      child: Row(mainAxisSize: MainAxisSize.min, children: [
                        Flexible(
                            child: Text(
                                wallGrid && _albumName == '最近项目'
                                    ? '选择图片'
                                    : _albumName,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis)),
                        if (_directWall != true)
                          Icon(_choosingAlbum
                              ? Icons.arrow_drop_up
                              : Icons.arrow_drop_down),
                      ])),
              actions: [
                if (motion != null)
                  Semantics(
                    toggled: !motion.displaysStatic,
                    child: TextButton.icon(
                      key: const Key('browser-motion-toggle'),
                      onPressed: available && motion.edit == null
                          ? _toggleBrowserMotion
                          : null,
                      style: _buttonStyle,
                      icon: Icon(motion.displaysStatic
                          ? Icons.motion_photos_off
                          : Icons.motion_photos_on),
                      label: Text(motion.displaysStatic ? '动态已关闭' : '动态'),
                    ),
                  ),
              ],
              leading: wallGrid || _inNativePreview || _choosingAlbum
                  ? BackButton(onPressed: _back)
                  : CloseButton(onPressed: _back),
            ),
            body: SafeArea(
              top: false,
              // The wall bar paints behind the gesture inset, not its buttons.
              bottom: !wallGrid,
              child: Column(children: [
                Expanded(
                  child: (wallAlbum || _localGrid) && _directWall == null
                      ? const Center(child: CircularProgressIndicator())
                      : _directWall == true
                          ? OhosPhotoWallGrid(
                              key: ValueKey(_wallAlbumId),
                              albumId: _wallAlbumId,
                              mode: _mode,
                              dark: _localGrid,
                              selectedColor: _localGrid
                                  ? MediaStyle.accent
                                  : PhotoWallAlbumStyle.accent,
                              selectedIds: _ids,
                              selectionFull: _wallSelectionFull,
                              allowLivePhoto:
                                  widget.bridge.options.allowLivePhoto,
                              assetFor: _asset,
                              onSelect: _toggleWall,
                              onPreview: (id, ids) {
                                if (_pendingSelections == 0 &&
                                    (!_wallSelectionFull ||
                                        _ids.contains(id))) {
                                  _preview(
                                      focusId: id,
                                      albumCandidates:
                                          _isWallAlbum && _ids.contains(id)
                                              ? null
                                              : ids);
                                }
                              },
                              onAccessError: _wallReadError,
                            )
                          : OhosView(
                              key: _gridKey,
                              viewType: 'live_photo_kit/photo_picker',
                              creationParams: {
                                if (widget.selectionRequestId != null)
                                  'selectionRequestId':
                                      widget.selectionRequestId,
                                if (widget.selectionRequestId != null &&
                                    !widget.referencesOnly)
                                  'editableAlbum': true,
                                if (_localGrid) ...{
                                  'usePhotoWallGrid': true,
                                  'gridInset': PhotoWallAlbumStyle.gridInset,
                                  'photoWallAccent':
                                      _arkColor(MediaColors.accentArgb),
                                },
                                if (wallAlbum) ...{
                                  'photoWallAlbum': true,
                                  'photoWallAccent':
                                      _arkColor(PhotoWallAlbumStyle.accentArgb),
                                  'photoWallBackground': _arkColor(
                                      PhotoWallAlbumStyle.backgroundArgb),
                                },
                                'maxAssets': widget.maxAssets,
                                if (widget.minDurationSeconds != null)
                                  'minVideoSeconds': widget.minDurationSeconds!,
                                if (widget.maxDurationSeconds != null)
                                  'maxVideoSeconds': widget.maxDurationSeconds!,
                                'albumMode':
                                    widget.bridge.options.albumMode.name,
                                'allowLivePhoto':
                                    widget.bridge.options.allowLivePhoto,
                                if (widget.bridge.options.maxVideoBytes != null)
                                  'maxVideoBytes':
                                      widget.bridge.options.maxVideoBytes,
                                if (widget.bridge.options.maxVideoDuration !=
                                    null)
                                  'maxVideoDurationMs': widget.bridge.options
                                      .maxVideoDuration!.inMilliseconds,
                                'selectedUris': _selection
                                    .where((asset) => asset.capture == null)
                                    .map((asset) => asset.id)
                                    .toSet()
                                    .toList(),
                              },
                              creationParamsCodec: const StandardMessageCodec(),
                              onPlatformViewCreated: _created,
                            ),
                ),
                if (widget.enableCamera ||
                    _versions.values.any((a) => a.capture != null))
                  CapturedPhotoStrip(
                    showCamera: widget.enableCamera,
                    captureMode: widget.bridge.options.captureMode,
                    captures: _versions.values
                        .where((a) => a.capture != null)
                        .toList(),
                    selectedIds: _ids.toSet(),
                    canCapture: _ready &&
                        !_viewing &&
                        !_capturing &&
                        !_completing &&
                        _ids.length < widget.maxAssets,
                    onCapture: _capture,
                    onPreview: (asset) => _preview(focusId: asset.id),
                    onToggle: (asset) {
                      if (_viewing || _capturing || _completing || _closing) {
                        return;
                      }
                      setState(() {
                        _notice = null;
                        if (_ids.contains(asset.id)) {
                          _ids.remove(asset.id);
                          if (_inNativePreview && _ids.isEmpty) {
                            _clearedSelection = true;
                          }
                        } else if (widget.maxAssets == 1) {
                          _ids = [asset.id];
                        } else if (_ids.length < widget.maxAssets) {
                          _ids.add(asset.id);
                        } else {
                          _notice = '最多选择 ${widget.maxAssets} 张照片。';
                        }
                      });
                      unawaited(_syncNative());
                    },
                  ),
                if (_notice != null)
                  Padding(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                    child: Text(_notice!,
                        style: TextStyle(
                            color: wallGrid
                                ? const Color(0xff922d19)
                                : MediaStyle.warning)),
                  ),
                if (widget.bridge.options.allowEditing &&
                    _inNativePreview &&
                    _currentUri != null &&
                    !_ids.contains(_currentUri) &&
                    widget.bridge.options.albumMode != PhotoMediaMode.videoOnly)
                  const Padding(
                    padding: EdgeInsets.only(top: 8),
                    child: Text('勾选这张照片后可编辑',
                        style: TextStyle(color: Colors.white70, fontSize: 12)),
                  ),
                if (wallGrid)
                  ColoredBox(
                    color: Colors.white,
                    child: SafeArea(
                      top: false,
                      child: PhotoWallAlbumBar(
                        count: _ids.length,
                        onPreview: enabled ? _previewSelected : null,
                        onUpload: enabled ? _complete : null,
                      ),
                    ),
                  )
                else if (!_choosingAlbum)
                  if (_completing && !widget.bridge.preparation.isUploading)
                    DelayedPickerFeedback(
                        builder: (spinning) => _actionBar(
                            available, enabled, current, canEdit, spinning))
                  else
                    _actionBar(available, enabled, current, canEdit, false),
              ]),
            ),
          ),
        ));
    return NotificationListener<ScrollUpdateNotification>(
      onNotification: (_) {
        // At large text sizes the card may scroll within a short viewport.
        if (_completing && _uploadCardKey.currentContext != null) {
          _scheduleViewport();
        }
        return false;
      },
      child: UploadConfirmationLayer(
        progress: widget.bridge.preparation,
        photoWall: _isWallAlbum,
        ownsConfirmation: _completing,
        onCancel: widget.bridge.preparation.cancel,
        indicatorBuilder: widget.bridge.options.uploadIndicatorBuilder,
        cardBoundsKey: _uploadCardKey,
        child: page,
      ),
    );
  }

  String _arkColor(int argb) => '#${argb.toRadixString(16).padLeft(8, '0')}';

  Widget _actionBar(bool available, bool enabled, String? current, bool canEdit,
      bool spinning) {
    final video = widget.bridge.options.albumMode == PhotoMediaMode.videoOnly;
    final finishPreview = _isWallAlbum && _inNativePreview;
    final label = finishPreview
        ? '完成'
        : widget.referencesOnly && video && widget.completionLabel == '完成'
            ? '确认'
            : widget.completionLabel;
    return MediaActionBar(
      confirmLabel: label,
      leading: spinning && widget.bridge.preparation.isActive
          ? CancelPickerConfirmation(
              onPressed: widget.bridge.preparation.isCancelled
                  ? null
                  : widget.bridge.preparation.cancel)
          : Row(mainAxisSize: MainAxisSize.min, children: [
              TextButton(
                  key: const Key('album-preview'),
                  onPressed: enabled ? _previewSelected : null,
                  style: _buttonStyle,
                  child: Text(_ids.isEmpty ? '预览' : '预览 (${_ids.length})')),
              if (widget.bridge.options.allowEditing && !video)
                TextButton(
                    key: const Key('album-edit'),
                    onPressed: canEdit ? () => _preview(edit: true) : null,
                    style: _buttonStyle,
                    child: const Text('编辑')),
              if (!widget.referencesOnly &&
                  widget.bridge.options.showOriginalChoice &&
                  !video)
                TextButton.icon(
                    onPressed: available
                        ? () => setState(() => widget.bridge.originalSelected =
                            !widget.bridge.originalSelected)
                        : null,
                    style: _buttonStyle,
                    icon: Icon(
                        widget.bridge.originalSelected
                            ? Icons.check_circle
                            : Icons.radio_button_unchecked,
                        size: 18),
                    label: const Text('原图')),
            ]),
      confirm: FilledButton(
          key: const Key('album-complete'),
          onPressed: available &&
                  !_checkingVideo &&
                  (finishPreview || _ids.isNotEmpty || current != null)
              ? (finishPreview ? _back : _complete)
              : null,
          style: finishPreview
              ? PhotoWallAlbumStyle.uploadColors(MediaStyle.primary)
              : _completing
                  ? MediaStyle.submitting
                  : MediaStyle.primary,
          child: MediaConfirmLabel(
              label,
              finishPreview || (widget.referencesOnly && video)
                  ? ''
                  : current != null
                      ? '（当前${video ? '视频' : widget.bridge.options.albumMode == PhotoMediaMode.photoOnly ? '照片' : '项目'}）'
                      : label == '发送'
                          ? ' (${_ids.length})'
                          : ' (${_ids.length}/${widget.maxAssets})',
              spinning: spinning)),
    );
  }

  ButtonStyle get _buttonStyle => TextButton.styleFrom(
        foregroundColor: Colors.white,
        disabledForegroundColor: Colors.white38,
        minimumSize: const Size(48, 48),
        textStyle: const TextStyle(fontSize: 15, fontWeight: FontWeight.w500),
      );
}
