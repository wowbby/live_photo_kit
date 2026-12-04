import 'dart:async';

import 'package:flutter/foundation.dart' show SynchronousFuture;
import 'package:flutter/material.dart';

import 'package:flutter/services.dart';

import '../media/media_bridge.dart';
import '../api/photo_picker_options.dart';
import 'photo_preview_screen.dart';
import 'photo_thumbnail.dart';
import 'picker_route_completion.dart';
import '../media/photo_preparation.dart';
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
    this.enableCamera = false,
    this.saveCapturedToAlbum = false,
  });

  final bool enableCamera, saveCapturedToAlbum;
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
  final _completion = PickerRouteCompletion<List<SelectedAsset>>();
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
          'cardRadius': 13 * scale,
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

  Future<void> _preview({bool edit = false, String? focusId}) async {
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
    final candidates = List<SelectedAsset>.of(_selection);
    if (focusId != null && !_ids.contains(focusId)) {
      candidates.add(_versions[focusId]!);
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
      _warmingPreview = false;
      await _updateViewport();
      if (!mounted || _closing || !_foreground) return;
      Widget preview(BuildContext previewContext) => PhotoPreviewScreen(
            bridge: widget.bridge,
            completionLabel: widget.completionLabel,
            assets: candidates,
            initialIndex: index < 0 ? 0 : index,
            initialInspection: SynchronousFuture(media),
            initialSelection: _selection,
            maxSelection: widget.maxAssets,
            editOnEntry: edit,
            onEdited: (asset) => _versions[asset.id] = asset,
            onSelectionChanged: (selection) {
              for (final asset in selection) {
                _versions[asset.id] = asset;
              }
              _ids = selection.map((asset) => asset.id).toList();
            },
            onComplete: widget.onConfirm,
            onConfirmed: (selection) {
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
      final result = await Future.any(
          [Navigator.of(context).push(route), route.completed]);
      if (!mounted) return;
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
      await widget.onConfirm?.call(selected);
      if (mounted && !_closing) {
        _markClosing();
        _completion.finish(albumRoute, selected);
      }
    } on PhotoPreparationCancelled {
      // Keep the existing selection for retry.
    } on PhotoUploadSizeExceeded catch (error) {
      if (mounted) {
        final fallback = showPhotoUploadSizeToast(context, error);
        if (fallback != null) setState(() => _notice = fallback);
      }
    } catch (error) {
      _showError(error);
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
    final available =
        _ready && !_viewing && !_capturing && !_completing && !_changingMotion;
    final enabled = available && !_checkingVideo && _ids.isNotEmpty;
    final current = _unselectedCurrent;
    final editCandidates =
        _selection.where((a) => !_inNativePreview || a.id == _currentUri);
    final canEdit = enabled && editCandidates.any((a) => _videoType(a) != true);
    final motion = _browserMotionAsset;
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
            backgroundColor: MediaStyle.canvas,
            appBar: AppBar(
              backgroundColor: MediaStyle.canvas,
              foregroundColor: Colors.white,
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
                      style: _buttonStyle,
                      child: Row(mainAxisSize: MainAxisSize.min, children: [
                        Flexible(
                            child: Text(_albumName,
                                maxLines: 1, overflow: TextOverflow.ellipsis)),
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
              leading: _inNativePreview || _choosingAlbum
                  ? BackButton(onPressed: _back)
                  : CloseButton(onPressed: _back),
            ),
            body: SafeArea(
              top: false,
              child: Column(children: [
                Expanded(
                  child: OhosView(
                    key: _gridKey,
                    viewType: 'live_photo_kit/photo_picker',
                    creationParams: {
                      if (widget.selectionRequestId != null)
                        'selectionRequestId': widget.selectionRequestId,
                      if (widget.selectionRequestId != null &&
                          !widget.referencesOnly)
                        'editableAlbum': true,
                      'maxAssets': widget.maxAssets,
                      if (widget.minDurationSeconds != null)
                        'minVideoSeconds': widget.minDurationSeconds!,
                      if (widget.maxDurationSeconds != null)
                        'maxVideoSeconds': widget.maxDurationSeconds!,
                      'albumMode': widget.bridge.options.albumMode.name,
                      'allowLivePhoto': widget.bridge.options.allowLivePhoto,
                      if (widget.bridge.options.maxVideoBytes != null)
                        'maxVideoBytes': widget.bridge.options.maxVideoBytes,
                      if (widget.bridge.options.maxVideoDuration != null)
                        'maxVideoDurationMs': widget
                            .bridge.options.maxVideoDuration!.inMilliseconds,
                      'selectedUris': widget.initialSelection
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
                        style: const TextStyle(color: MediaStyle.warning)),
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
                if (!_choosingAlbum)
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
    return UploadConfirmationLayer(
      progress: widget.bridge.preparation,
      ownsConfirmation: _completing,
      onCancel: widget.bridge.preparation.cancel,
      indicatorBuilder: widget.bridge.options.uploadIndicatorBuilder,
      cardBoundsKey: _uploadCardKey,
      child: page,
    );
  }

  Widget _actionBar(bool available, bool enabled, String? current, bool canEdit,
      bool spinning) {
    final video = widget.bridge.options.albumMode == PhotoMediaMode.videoOnly;
    final label =
        widget.referencesOnly && video && widget.completionLabel == '完成'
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
                  (_ids.isNotEmpty || current != null)
              ? _complete
              : null,
          style: _completing ? MediaStyle.submitting : MediaStyle.primary,
          child: MediaConfirmLabel(
              label,
              widget.referencesOnly && video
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
