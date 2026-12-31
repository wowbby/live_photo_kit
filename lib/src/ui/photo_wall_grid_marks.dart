import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'photo_wall_album_style.dart';

/// Keep the thumbnail mounted while blocking both preview and selection.
/// The surrounding scroll view must still receive drag gestures.
class PhotoWallGridTile extends StatelessWidget {
  const PhotoWallGridTile({
    super.key,
    required this.disabled,
    required this.child,
  });

  final bool disabled;
  final Widget child;

  @override
  Widget build(BuildContext context) => Semantics(
        container: disabled,
        excludeSemantics: disabled,
        enabled: disabled ? false : null,
        label: disabled ? '已达到选择上限' : null,
        child: AbsorbPointer(
          absorbing: disabled,
          child: DecoratedBox(
            position: DecorationPosition.foreground,
            decoration: BoxDecoration(
              color: disabled
                  ? PhotoWallAlbumStyle.theme.colorScheme.surface
                      .withValues(alpha: .85)
                  : null,
            ),
            child: child,
          ),
        ),
      );
}

/// The corner target stays larger than the visible check mark.
class PhotoWallSelectionMark extends StatelessWidget {
  const PhotoWallSelectionMark({
    super.key,
    required this.selected,
    required this.onTap,
    required this.semanticLabel,
    this.targetSize = 48,
    this.selectedColor = PhotoWallAlbumStyle.accent,
  });

  final bool selected;
  final VoidCallback onTap;
  final String semanticLabel;
  final double targetSize;
  final Color selectedColor;

  @override
  Widget build(BuildContext context) => Semantics(
        label: semanticLabel,
        checked: selected,
        button: true,
        onTap: onTap,
        child: ClipRRect(
            borderRadius:
                BorderRadius.only(topLeft: Radius.circular(targetSize)),
            child: GestureDetector(
              excludeFromSemantics: true,
              behavior: HitTestBehavior.opaque,
              onTap: onTap,
              child: SizedBox.square(
                dimension: targetSize,
                child: Align(
                  alignment: Alignment.bottomRight,
                  child: Padding(
                    padding: const EdgeInsets.only(right: 6, bottom: 6),
                    child: PhotoWallCheckIcon(
                        selected: selected, selectedColor: selectedColor),
                  ),
                ),
              ),
            )),
      );
}

class PhotoWallCheckIcon extends StatelessWidget {
  const PhotoWallCheckIcon({
    super.key,
    required this.selected,
    this.selectedColor = PhotoWallAlbumStyle.accent,
  });
  final bool selected;
  final Color selectedColor;

  @override
  Widget build(BuildContext context) => Container(
        width: 20,
        height: 20,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: selected ? selectedColor : const Color(0x38000000),
          border: selected ? null : Border.all(color: const Color(0xccffffff)),
        ),
        child: selected
            ? const CustomPaint(painter: _PhotoWallCheckPainter())
            : null,
      );
}

class _PhotoWallCheckPainter extends CustomPainter {
  const _PhotoWallCheckPainter();

  @override
  void paint(Canvas canvas, Size size) {
    // MasterGo's check is the union of two rounded bars rotated about
    // their top-left origin on the 40 px circle.
    final white = Paint()..color = Colors.white;
    canvas.save();
    canvas.scale(size.width / 40, size.height / 40);
    canvas.translate(9.5, 20.29);
    canvas.rotate(-math.pi / 4);
    const corner = Radius.circular(2);
    canvas.drawRRect(
        RRect.fromRectAndRadius(const Rect.fromLTWH(0, 0, 3.33, 11.11), corner),
        white);
    canvas.drawRRect(
        RRect.fromRectAndRadius(
            const Rect.fromLTWH(.01, 7.82, 18.89, 3.33), corner),
        white);
    canvas.restore();
  }

  @override
  bool shouldRepaint(_PhotoWallCheckPainter oldDelegate) => false;
}

class PhotoWallLiveMark extends StatelessWidget {
  const PhotoWallLiveMark({super.key});

  @override
  Widget build(BuildContext context) => const IgnorePointer(
        child: Align(
          alignment: Alignment.topLeft,
          child: Padding(
            padding: EdgeInsets.only(left: 6, top: 6),
            child: PhotoWallLiveIcon(),
          ),
        ),
      );
}

class PhotoWallLiveIcon extends StatelessWidget {
  const PhotoWallLiveIcon({super.key, this.enabled = true, this.size = 24});
  final bool enabled;
  final double size;
  @override
  Widget build(BuildContext context) =>
      CustomPaint(size: Size.square(size), painter: _LiveMarkPainter(enabled));
}

class _LiveMarkPainter extends CustomPainter {
  const _LiveMarkPainter(this.enabled);
  final bool enabled;

  @override
  void paint(Canvas canvas, Size size) {
    final center = size.center(Offset.zero);
    // The artwork is 48 px at 2x, with three concentric inner strokes.
    final scale = size.shortestSide / 48;
    final paint = Paint()
      ..color = Colors.white
      ..style = PaintingStyle.stroke;
    paint.strokeWidth = 4 * scale;
    canvas.drawCircle(center, 5.5 * scale, paint);
    paint.strokeWidth = 2.5 * scale;
    canvas.drawCircle(center, 13.75 * scale, paint);
    paint.strokeWidth = 2 * scale;
    final outer = Rect.fromCircle(center: center, radius: 20 * scale);
    // Each dash and gap spans two design pixels along the outer circle.
    const step = 2 * math.pi / 31;
    for (var i = 0; i < 31; i++) {
      canvas.drawArc(outer, -math.pi / 2 + i * step, step / 2, false, paint);
    }
    if (!enabled) {
      paint.strokeWidth = 4 * scale;
      paint.strokeCap = StrokeCap.round;
      final offset = Offset(16 * scale, 16 * scale);
      canvas.drawLine(center - offset, center + offset, paint);
    }
  }

  @override
  bool shouldRepaint(_LiveMarkPainter oldDelegate) =>
      oldDelegate.enabled != enabled;
}

/// Label the displayed still copy without changing the original asset.
class PhotoWallStaticMark extends StatelessWidget {
  const PhotoWallStaticMark({super.key, required this.edited});
  final bool edited;

  @override
  Widget build(BuildContext context) => Positioned(
      left: 4,
      bottom: 4,
      child: IgnorePointer(
        child: DecoratedBox(
          decoration: BoxDecoration(
              color: Colors.black54, borderRadius: BorderRadius.circular(3)),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
            child: Text(edited ? '已编辑' : '静态',
                style: const TextStyle(color: Colors.white, fontSize: 11)),
          ),
        ),
      ));
}
