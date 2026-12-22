import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../media/media_bridge.dart';
import 'photo_editor_screen.dart';

/// Keep one route for all retakes. The native camera owns video replay. This
/// route never goes through the album preview or its upload confirmation.
Future<List<SelectedAsset>?> openCameraSession(BuildContext context,
    {required MediaBridge bridge,
    required Future<void> Function(List<SelectedAsset>) onConfirm}) async {
  final origin = ModalRoute.of(context);
  if (origin?.isCurrent == false) return null;
  final photo = await bridge.captureInSession(retake: false);
  if (photo == null || !context.mounted || origin?.isCurrent == false) {
    if (photo != null) await releaseCameraCover(photo);
    return null;
  }
  final route = PageRouteBuilder<List<SelectedAsset>>(
    transitionDuration: Duration.zero,
    reverseTransitionDuration: Duration.zero,
    pageBuilder: (_, __, ___) =>
        _CameraSession(bridge: bridge, initial: photo, onConfirm: onConfirm),
  );
  // Flutter 3.27 does not resolve the push future on removeRoute.
  final result =
      await Future.any([Navigator.of(context).push(route), route.completed]);
  await route.completed;
  return result;
}

Future<void> releaseCameraCover(SelectedAsset selected) async {
  if (selected.isKnownVideo) return;
  try {
    await const MethodChannel('live_photo_kit/media').invokeMethod<void>(
        'releaseCameraCover', {'sourcePath': selected.capture?.stillPath});
  } on MissingPluginException {
    // Native overlays are optional and have a short fail-safe timeout.
  } on PlatformException {
    // A detached camera must not invalidate a verified photo.
  }
}

class _CameraSession extends StatefulWidget {
  const _CameraSession(
      {required this.bridge, required this.initial, required this.onConfirm});
  final MediaBridge bridge;
  final SelectedAsset initial;
  final Future<void> Function(List<SelectedAsset>) onConfirm;

  @override
  State<_CameraSession> createState() => _CameraSessionState();
}

class _CameraSessionState extends State<_CameraSession> {
  late SelectedAsset _current = widget.initial;
  bool _opening = false;
  bool _confirming = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _checkVideo();
  }

  void _checkVideo() {
    if (!_current.isKnownVideo) return;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      if (_current.capture?.metadata['videoReviewed'] != true) {
        setState(() => _error = '视频尚未经过确认，请重新拍摄。');
        return;
      }
      try {
        await _confirm(_current);
      } catch (error) {
        if (mounted) setState(() => _error = describeMediaError(error));
      }
    });
  }

  Future<void> _confirm(SelectedAsset selected) async {
    if (_opening || _confirming || !mounted) return;
    setState(() => _confirming = true);
    try {
      await widget.onConfirm([selected]);
      if (!mounted) return;
      if (ModalRoute.of(context)?.isCurrent != true) {
        throw StateError('当前页面已切换，请返回后重新确认。');
      }
      Navigator.of(context).pop([selected]);
    } catch (_) {
      if (mounted) setState(() => _confirming = false);
      rethrow;
    }
  }

  Future<void> _retake() async {
    if (_opening || _confirming) return;
    final route = ModalRoute.of(context);
    if (route == null || !route.isCurrent) return;
    setState(() => _opening = true);
    try {
      final next = await widget.bridge.captureInSession(retake: true);
      if (!mounted || !route.isCurrent) {
        if (next != null) await releaseCameraCover(next);
        if (route.isActive) route.navigator?.removeRoute(route);
        return;
      }
      if (next == null) {
        Navigator.of(context).pop();
        return;
      }
      final previous = _current;
      setState(() {
        _current = next;
        _error = null;
        _opening = false;
      });
      _checkVideo();
      await widget.bridge.discardCapture(previous.id);
    } catch (error) {
      if (mounted) {
        setState(() => _opening = false);
        ScaffoldMessenger.maybeOf(context)
            ?.showSnackBar(SnackBar(content: Text(describeMediaError(error))));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final video = _current.isKnownVideo;
    return PopScope<Object?>(
        canPop: !_confirming && !_opening,
        child: AbsorbPointer(
            absorbing: _opening || _confirming,
            child: video
                ? Scaffold(
                    backgroundColor: Colors.black,
                    body: Stack(fit: StackFit.expand, children: [
                      Image.file(File(_current.capture!.stillPath!),
                          fit: BoxFit.contain,
                          errorBuilder: (_, __, ___) => const SizedBox()),
                      const ColoredBox(color: Colors.black54),
                      Center(
                          child: _error == null
                              ? const CircularProgressIndicator(
                                  semanticsLabel: '正在处理视频')
                              : Padding(
                                  padding: const EdgeInsets.all(24),
                                  child: Column(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Text(_error!,
                                            style: const TextStyle(
                                                color: Colors.white),
                                            textAlign: TextAlign.center),
                                        const SizedBox(height: 16),
                                        FilledButton(
                                            onPressed: _retake,
                                            child: const Text('重新拍摄')),
                                        TextButton(
                                            onPressed: () =>
                                                Navigator.pop(context),
                                            child: const Text('取消',
                                                style: TextStyle(
                                                    color: Colors.white)))
                                      ])))
                    ]))
                : PhotoEditorScreen(
                    key: ValueKey(_current.id),
                    bridge: widget.bridge,
                    selected: _current,
                    original: _current.capture!,
                    onCaptureUse: _confirm,
                    onRetake: _retake,
                    onCoverReady: () => unawaited(releaseCameraCover(_current)),
                  )));
  }
}
