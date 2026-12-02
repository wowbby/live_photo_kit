import 'dart:async';

import 'package:flutter/material.dart';

/// A video page inside the album viewer. Switching pages disposes its active playback.
class VideoReferencePreview extends StatefulWidget {
  const VideoReferencePreview(
      {super.key, required this.poster, required this.player});
  final Widget poster;
  final Widget Function(VoidCallback ready, VoidCallback complete,
      ValueChanged<Object> error, bool paused) player;

  @override
  State<VideoReferencePreview> createState() => _VideoReferencePreviewState();
}

class _VideoReferencePreviewState extends State<VideoReferencePreview>
    with WidgetsBindingObserver {
  bool _playing = false, _ready = false, _paused = false;
  String? _error;
  int _visit = 0;
  Timer? _startup;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  bool current(int visit) => mounted && _playing && _visit == visit;

  void _play() {
    _startup?.cancel();
    final visit = ++_visit;
    setState(() {
      _playing = true;
      _ready = false;
      _paused = false;
      _error = null;
    });
    _startup =
        Timer(const Duration(seconds: 125), () => _finish(visit, '视频加载超时。'));
  }

  void _finish(int visit, [String? error]) {
    if (!current(visit)) return;
    _startup?.cancel();
    setState(() {
      _playing = false;
      _ready = false;
      _error = error;
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) _finish(_visit);
  }

  @override
  void dispose() {
    _startup?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final visit = _visit;
    return Stack(fit: StackFit.expand, children: [
      widget.poster,
      if (_playing)
        IgnorePointer(
            child: widget.player(() {
          if (!current(visit) || _ready) return;
          _startup?.cancel();
          setState(() => _ready = true);
        }, () => _finish(visit), (_) => _finish(visit, '视频已移除或暂时无法读取。'),
                _paused)),
      Center(
          child: _error != null
              ? Column(mainAxisSize: MainAxisSize.min, children: [
                  Text(_error!, style: const TextStyle(color: Colors.white)),
                  TextButton(onPressed: _play, child: const Text('重试')),
                  TextButton(
                      onPressed: () => Navigator.of(context).maybePop(),
                      child: const Text('返回相册')),
                ])
              : _playing && !_ready
                  ? const CircularProgressIndicator()
                  : IconButton.filledTonal(
                      tooltip: !_playing || _paused ? '播放视频' : '暂停视频',
                      onPressed: !_playing
                          ? _play
                          : () => setState(() => _paused = !_paused),
                      icon: Icon(!_playing || _paused
                          ? Icons.play_arrow
                          : Icons.pause))),
    ]);
  }
}
