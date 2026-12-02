import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../media/media_asset.dart';

/// One native playback instance in the current photo's bounds. Native factories
/// validate and retain the exact cached resources until the view is disposed.
class InlineMotionView extends StatefulWidget {
  const InlineMotionView(
      {super.key,
      required this.asset,
      required this.platform,
      this.onReady,
      required this.onCompleted,
      required this.onError})
      : albumVideoId = null,
        paused = false;
  const InlineMotionView.albumVideo({
    super.key,
    required String id,
    required this.paused,
    this.onReady,
    required this.onCompleted,
    required this.onError,
  })  : albumVideoId = id,
        platform = 'ios',
        asset = null;

  final MediaAsset? asset;
  final String? albumVideoId;
  final bool paused;
  final String platform;
  final VoidCallback? onReady;
  final ValueChanged<bool> onCompleted;
  final ValueChanged<Object> onError;
  @override
  State<InlineMotionView> createState() => _InlineMotionViewState();
}

class _InlineMotionViewState extends State<InlineMotionView>
    with WidgetsBindingObserver {
  static const viewType = 'live_photo_kit/inline_motion';
  MethodChannel? _channel;
  bool _reported = false;
  bool _ready = false;
  bool _stopRequested = false;

  bool get _recordedReview =>
      widget.asset?.isVideo == true &&
      widget.asset?.metadata['source'] == 'camera';

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    if (lifecycle != null && lifecycle != AppLifecycleState.resumed) {
      _reported = true;
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) return;
    // Backgrounding can suspend frames before the parent's cover restoration
    // rebuild disposes this view. Stop native playback without waiting a frame.
    _reported = true;
    final channel = _channel;
    if (channel != null) {
      channel.setMethodCallHandler(null);
      unawaited(_stop(channel));
    }
  }

  @override
  void didUpdateWidget(InlineMotionView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.albumVideoId != null && oldWidget.paused != widget.paused) {
      _setPaused(widget.paused);
    }
  }

  Future<void> _setPaused(bool paused) async {
    try {
      await _channel?.invokeMethod<void>('setPaused', paused);
    } on PlatformException catch (error) {
      if (mounted && !_reported) widget.onError(error);
    } on MissingPluginException {
      // A dismissed platform view may already have released its channel.
    }
  }

  Future<void> _created(int id) async {
    final channel = MethodChannel('$viewType/$id');
    if (!mounted || _reported) {
      unawaited(_stop(channel));
      return;
    }
    _channel = channel;
    channel.setMethodCallHandler((call) async {
      if (call.method == 'ready' && mounted && !_reported && !_ready) {
        _ready = true;
        widget.onReady?.call();
      }
    });
    try {
      final play = channel.invokeMapMethod<String, Object?>('play');
      // A recording loops until the review page releases the view. The
      // startup watchdog belongs to RecordedVideoPreview and ends at first frame.
      final result = await (_recordedReview || widget.albumVideoId != null
          ? play
          : play.timeout(const Duration(seconds: 120)));
      if (!mounted || _reported) return;
      _reported = true;
      widget.onCompleted(result?['played'] == true);
    } catch (error) {
      if (!mounted || _reported) return;
      _reported = true;
      widget.onError(error);
    }
  }

  Future<void> _stop(MethodChannel channel) async {
    if (_stopRequested) return;
    _stopRequested = true;
    try {
      await channel.invokeMethod<void>('stop');
    } catch (_) {/* platform disposal may already have removed the channel */}
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _reported = true;
    final channel = _channel;
    if (channel != null) {
      channel.setMethodCallHandler(null);
      unawaited(_stop(channel));
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final params = <String, Object?>{
      if (widget.albumVideoId != null) 'albumVideoId': widget.albumVideoId,
      'assetId': widget.asset?.assetId,
      if (_recordedReview) 'recordedReview': true,
      'format': widget.asset?.format,
      'stillPath': widget.asset?.stillPath,
      'videoPath': widget.asset?.videoPath
    };
    switch (widget.platform) {
      case 'ios':
        return UiKitView(
            viewType: viewType,
            creationParams: params,
            creationParamsCodec: const StandardMessageCodec(),
            onPlatformViewCreated: _created);
      case 'android':
        return AndroidView(
            viewType: viewType,
            creationParams: params,
            creationParamsCodec: const StandardMessageCodec(),
            onPlatformViewCreated: _created);
      case 'ohos':
        return OhosView(
            viewType: viewType,
            creationParams: params,
            creationParamsCodec: const StandardMessageCodec(),
            onPlatformViewCreated: _created);
      default:
        if (!_reported) {
          _reported = true;
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) widget.onError(UnsupportedError('当前平台不支持内嵌播放。'));
          });
        }
        return const SizedBox.expand();
    }
  }
}
