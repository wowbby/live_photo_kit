import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import 'media_style.dart';

/// Keep the album chrome and its real cell surfaces visible while coalescing
/// decoded local thumbnails on the first viewport. The gallery keeps requesting
/// images normally, including the SDK's availability checks and cloud progress.
class AlbumFirstPresentation extends StatefulWidget {
  const AlbumFirstPresentation(
      {super.key,
      required this.album,
      required this.insets,
      required this.alreadyShown,
      required this.onShown,
      required this.child});
  final String? album;
  final EdgeInsets insets;
  final bool alreadyShown;
  final VoidCallback onShown;
  final Widget child;

  @override
  State<AlbumFirstPresentation> createState() => _PresentationState();
}

class _PresentationState extends State<AlbumFirstPresentation> {
  final _cells = <_CellState>{};
  final _observedReady = <_CellState>{};
  bool _sealed = false, _done = false, _scheduled = false;
  Timer? _deadline, _idle;

  bool register(_CellState cell) {
    if (_done || _sealed || widget.alreadyShown) return false;
    _cells.add(cell);
    scheduleCheck();
    return true;
  }

  void scheduleCheck() {
    if (_done || _scheduled) return;
    _scheduled = true;
    SchedulerBinding.instance.addPostFrameCallback((_) {
      _scheduled = false;
      if (mounted && !_done) _check();
    });
  }

  void _check() {
    if (!_sealed) {
      if (_cells.isEmpty) return;
      final viewport = context.findRenderObject() as RenderBox;
      final bounds = widget.insets.deflateRect(Offset.zero & viewport.size);
      // The SliverGrid also mounts cache-extent cells. They must never become
      // dependencies for the first screen, which can grow upward on iOS.
      for (final cell in _cells.toList()) {
        final box = cell.context.findRenderObject() as RenderBox;
        if (!box.hasSize ||
            !(box.localToGlobal(Offset.zero, ancestor: viewport) & box.size)
                .overlaps(bounds)) {
          _cells.remove(cell);
          cell.reveal();
        }
      }
      _sealed = true;
      _deadline = Timer(const Duration(milliseconds: 320), _finish);
    }
    for (final cell in _cells.where((c) => c.independent).toList()) {
      _cells.remove(cell);
      cell.reveal();
    }
    if (_cells.every((c) => c.ready)) {
      _finish();
      return;
    }
    // Fast photos can finish in several waves while one asset is stalled.
    // Start the fallback window from the *latest* new visible frame.
    final previous = _observedReady.length;
    _observedReady.addAll(_cells.where((c) => c.ready));
    if (_observedReady.length > previous) {
      _idle?.cancel();
      _idle = Timer(const Duration(milliseconds: 80), _finish);
    }
  }

  void _finish() {
    if (_done) return;
    _done = true;
    _deadline?.cancel();
    _idle?.cancel();
    widget.onShown();
    for (final cell in _cells) {
      cell.reveal();
    }
    _cells.clear();
    _observedReady.clear();
  }

  @override
  void didUpdateWidget(AlbumFirstPresentation oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.alreadyShown || widget.album != oldWidget.album) _finish();
  }

  @override
  Widget build(BuildContext context) => Listener(
        onPointerDown: (_) => _finish(),
        onPointerSignal: (_) => _finish(),
        child: NotificationListener<ScrollStartNotification>(
            onNotification: (_) {
              _finish();
              return false;
            },
            child: widget.child),
      );

  @override
  void dispose() {
    _deadline?.cancel();
    _idle?.cancel();
    super.dispose();
  }
}

class AlbumFirstCell extends StatefulWidget {
  const AlbumFirstCell(
      {super.key,
      required this.child,
      this.placeholderColor = MediaStyle.surface});
  final Widget child;
  final Color placeholderColor;

  static void thumbnailReady(BuildContext context) =>
      context.findAncestorStateOfType<_CellState>()?.report();
  static void showIndependently(BuildContext context) =>
      context.findAncestorStateOfType<_CellState>()?.report(independent: true);

  @override
  State<AlbumFirstCell> createState() => _CellState();
}

class _CellState extends State<AlbumFirstCell> {
  _PresentationState? _group;
  bool _held = false, ready = false, independent = false;

  @override
  void initState() {
    super.initState();
    _group = context.findAncestorStateOfType<_PresentationState>();
    _held = _group?.register(this) ?? false;
  }

  void report({bool independent = false}) {
    if (!_held || ready || this.independent) return;
    ready = !independent;
    this.independent = independent;
    _group?.scheduleCheck();
  }

  void reveal() {
    if (_held && mounted) setState(() => _held = false);
  }

  @override
  Widget build(BuildContext context) => Stack(fit: StackFit.expand, children: [
        ExcludeSemantics(excluding: _held, child: widget.child),
        if (_held)
          Positioned.fill(
              child: AbsorbPointer(
                  child: ColoredBox(color: widget.placeholderColor))),
      ]);

  @override
  void dispose() {
    _group?._cells.remove(this);
    super.dispose();
  }
}
