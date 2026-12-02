import 'dart:async';

import 'package:flutter/material.dart';

import '../media/media_bridge.dart';
import 'photo_thumbnail.dart';

/// Playback for the newly recorded clip on its confirmation page. The picker
/// session owns both draft files for the entire route, including retries.
class RecordedVideoPreview extends StatefulWidget {
  const RecordedVideoPreview({
    super.key,
    required this.recording,
    required this.bridge,
  });

  final SelectedAsset recording;
  final MediaBridge bridge;

  @override
  State<RecordedVideoPreview> createState() => _RecordedVideoPreviewState();
}

class _RecordedVideoPreviewState extends State<RecordedVideoPreview> {
  int _attempt = 0;
  bool _ready = false;
  String? _failure;
  Timer? _startup;

  @override
  void initState() {
    super.initState();
    _armStartupTimer();
  }

  void _armStartupTimer() {
    final attempt = _attempt;
    _startup =
        Timer(const Duration(seconds: 15), () => _failed(attempt, '视频回放未能启动'));
  }

  void _failed(int attempt, String message) {
    if (!mounted || attempt != _attempt || _failure != null) return;
    _startup?.cancel();
    setState(() {
      _ready = false;
      _failure = message;
    });
  }

  void _retry() {
    setState(() {
      _attempt++;
      _failure = null;
    });
    _armStartupTimer();
  }

  @override
  void dispose() {
    _startup?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final attempt = _attempt;
    final recording = widget.recording;
    return Stack(fit: StackFit.expand, children: [
      if (_failure == null)
        IgnorePointer(
          child: KeyedSubtree(
            key: ValueKey(attempt),
            child: widget.bridge.buildInlinePreview(
              recording.capture!,
              onReady: () {
                if (!mounted ||
                    attempt != _attempt ||
                    _failure != null ||
                    _ready) {
                  return;
                }
                _startup?.cancel();
                setState(() => _ready = true);
              },
              onCompleted: (_) => _failed(attempt, '视频回放已停止'),
              onError: (error) => _failed(attempt, describeMediaError(error)),
            ),
          ),
        ),
      if (!_ready)
        PhotoThumbnail(
            selected: recording,
            fit: BoxFit.contain,
            backgroundColor: Colors.black),
      if (_failure != null)
        Center(
          child: Tooltip(
            message: _failure!,
            child: FilledButton.tonalIcon(
              onPressed: _retry,
              icon: const Icon(Icons.replay),
              label: const Text('重试回放'),
            ),
          ),
        ),
    ]);
  }
}
