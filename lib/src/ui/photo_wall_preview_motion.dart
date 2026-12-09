import 'package:flutter/material.dart';

import 'photo_wall_grid_marks.dart';
import 'photo_thumbnail.dart';

/// Keeps the live control on the visible cover even when a landscape photo
/// is letterboxed, or the user zooms in. The cover shares this image stream.
class PhotoWallPreviewMotion extends StatefulWidget {
  const PhotoWallPreviewMotion({
    super.key,
    required this.thumbnail,
    required this.transform,
    required this.enabled,
    required this.onPressed,
  });

  final PhotoThumbnail thumbnail;
  final TransformationController transform;
  final bool enabled;
  final VoidCallback? onPressed;

  @override
  State<PhotoWallPreviewMotion> createState() => _PhotoWallPreviewMotionState();
}

class _PhotoWallPreviewMotionState extends State<PhotoWallPreviewMotion> {
  ImageStream? _stream;
  Size? _decodedSize;
  late final _listener = ImageStreamListener((info, synchronous) {
    final size =
        Size(info.image.width.toDouble(), info.image.height.toDouble());
    info.dispose();
    if (_decodedSize == size) return;
    if (synchronous) {
      _decodedSize = size;
    } else {
      setState(() => _decodedSize = size);
    }
  }, onError: (Object _, StackTrace? __) {
    // The cover displays its own fallback. Its album dimensions can still
    // position a control without attempting another file read.
  });

  ImageProvider? _provider;
  void _resolve(ImageProvider? provider) {
    if (_provider == provider) return;
    _provider = provider;
    _stream?.removeListener(_listener);
    _stream = provider?.resolve(createLocalImageConfiguration(context));
    _stream?.addListener(_listener);
  }

  @override
  void didUpdateWidget(PhotoWallPreviewMotion oldWidget) {
    super.didUpdateWidget(oldWidget);
    final previous = oldWidget.thumbnail.selected;
    final current = widget.thumbnail.selected;
    if (previous.id != current.id ||
        previous.displayedCopy?.path != current.displayedCopy?.path) {
      _decodedSize = null;
    }
  }

  @override
  void dispose() {
    _stream?.removeListener(_listener);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final padding = MediaQuery.paddingOf(context);
    final button = Semantics(
      toggled: widget.enabled,
      child: TextButton(
        key: const Key('preview-motion-toggle'),
        onPressed: widget.onPressed,
        style: TextButton.styleFrom(
          foregroundColor: Colors.white,
          disabledForegroundColor: Colors.white54,
          minimumSize: const Size(48, 40),
          padding: EdgeInsets.zero,
        ),
        child: DecoratedBox(
          decoration: const ShapeDecoration(
              color: Color(0x80000000), shape: StadiumBorder()),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              PhotoWallLiveIcon(enabled: widget.enabled, size: 14),
              const SizedBox(width: 4),
              const Flexible(
                  child: Text('实况',
                      maxLines: 1,
                      style: TextStyle(
                          fontSize: 12,
                          height: 1.25,
                          fontWeight: FontWeight.w500))),
            ]),
          ),
        ),
      ),
    );
    return LayoutBuilder(builder: (context, bounds) {
      final viewport = bounds.biggest;
      _resolve(widget.thumbnail
          .imageProvider(bounds, MediaQuery.devicePixelRatioOf(context)));
      final imageSize = _decodedSize ?? widget.thumbnail.coverSize;
      final coverSize = imageSize == null || imageSize.isEmpty
          ? viewport
          : applyBoxFit(BoxFit.contain, imageSize, viewport).destination;
      final cover =
          Alignment.center.inscribe(coverSize, Offset.zero & viewport);
      final safe = Rect.fromLTRB(
          padding.left, 0, viewport.width - padding.right, viewport.height);
      return AnimatedBuilder(
          animation: widget.transform,
          child: button,
          builder: (context, button) {
            final visible =
                MatrixUtils.transformRect(widget.transform.value, cover)
                    .intersect(safe);
            if (visible.isEmpty) return const SizedBox.shrink();
            return Stack(children: [
              Positioned(
                  left: visible.left + 8,
                  bottom: viewport.height - visible.bottom,
                  right: padding.right,
                  child: Align(alignment: Alignment.bottomLeft, child: button)),
            ]);
          });
    });
  }
}
