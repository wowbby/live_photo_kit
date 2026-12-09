import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../api/photo_crop_ratio.dart';

class PhotoWallCropControls extends StatelessWidget {
  const PhotoWallCropControls({
    super.key,
    required this.selectedRatio,
    required this.onRatio,
    required this.onMirror,
    required this.onRotateLeft,
    required this.onUndo,
    required this.mirrored,
    this.extraTools,
  });

  final PhotoCropRatio? selectedRatio;
  final ValueChanged<PhotoCropRatio> onRatio;
  final VoidCallback onMirror;
  final VoidCallback onRotateLeft;
  final VoidCallback? onUndo;
  final bool mirrored;
  final Widget? extraTools;

  Widget _ratioButton(PhotoCropRatio ratio) {
    final selected = ratio == selectedRatio;
    return Semantics(
      selected: selected,
      button: true,
      child: InkWell(
        key: Key('editor-ratio-${ratio.value}'),
        borderRadius: BorderRadius.circular(24),
        onTap: () => onRatio(ratio),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minWidth: 52, minHeight: 48),
          child: Center(
            widthFactor: 1,
            child: DecoratedBox(
              decoration: ShapeDecoration(
                color: selected ? const Color(0xff5b5b5b) : Colors.transparent,
                shape: const StadiumBorder(),
              ),
              child: Padding(
                padding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 2),
                child: Text(
                  ratio.label,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                    color: selected ? Colors.white : const Color(0xffa9a9a9),
                    height: 1.25,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _action(_CropIcon icon, String key, String label, VoidCallback? onTap,
      {bool? selected}) {
    return IconButton(
      key: Key(key),
      tooltip: label,
      isSelected: selected,
      onPressed: onTap,
      style: IconButton.styleFrom(minimumSize: const Size(52, 48)),
      icon: CustomPaint(
        size: const Size.square(28),
        painter: _CropIconPainter(icon, enabled: onTap != null),
      ),
    );
  }

  Widget _ratioColumn(
          PhotoCropRatio ratio, _CropIcon icon, String key, String tooltip) =>
      Column(mainAxisSize: MainAxisSize.min, children: [
        _ratioButton(ratio),
        _action(icon, key, tooltip, () => onRatio(ratio),
            selected: selectedRatio == ratio),
      ]);

  @override
  Widget build(BuildContext context) => Material(
        color: Colors.black,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  _action(_CropIcon.mirror, 'editor-mirror', '水平镜像', onMirror,
                      selected: mirrored),
                  _action(_CropIcon.rotateLeft, 'editor-rotate', '向左旋转 90 度',
                      onRotateLeft),
                  _ratioColumn(PhotoCropRatio.portrait, _CropIcon.portrait,
                      'editor-portrait', '竖向裁剪 3:4'),
                  _ratioColumn(PhotoCropRatio.landscape, _CropIcon.landscape,
                      'editor-landscape', '横向裁剪 4:3'),
                  _action(_CropIcon.undo, 'editor-reset', '撤销上一步', onUndo),
                ],
              ),
            ),
            if (extraTools != null) extraTools!,
          ],
        ),
      );
}

enum _CropIcon { mirror, rotateLeft, portrait, landscape, undo }

class _CropIconPainter extends CustomPainter {
  const _CropIconPainter(this.icon, {required this.enabled});
  final _CropIcon icon;
  final bool enabled;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.save();
    canvas.scale(size.width / 28, size.height / 28);
    final outline = Paint()
      ..color = enabled ? const Color(0xffc3c3c3) : const Color(0xff666666)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    final arrow = Paint()..color = outline.color;
    final fill = Paint()..color = const Color(0xff444444);
    void panel(Rect bounds, double radius) {
      final rect = RRect.fromRectAndRadius(bounds, Radius.circular(radius));
      canvas.drawRRect(rect, fill);
      canvas.drawRRect(rect, outline);
    }

    void arrowHead(Offset tip, Offset left, Offset right) {
      canvas.drawPath(
          Path()
            ..moveTo(tip.dx, tip.dy)
            ..lineTo(left.dx, left.dy)
            ..lineTo(right.dx, right.dy)
            ..close(),
          arrow);
    }

    switch (icon) {
      case _CropIcon.mirror:
        canvas.drawLine(const Offset(5, 4.5), const Offset(23, 4.5), outline);
        arrowHead(
            const Offset(3, 4.5), const Offset(7.5, 2), const Offset(7.5, 7));
        arrowHead(const Offset(25, 4.5), const Offset(20.5, 7),
            const Offset(20.5, 2));
        // Two facing triangles beneath the double-headed arrow.
        final halves = Path()
          ..moveTo(12, 11)
          ..lineTo(12, 24)
          ..lineTo(2.5, 24)
          ..close()
          ..moveTo(16, 11)
          ..lineTo(25.5, 24)
          ..lineTo(16, 24)
          ..close();
        canvas.drawPath(halves, fill);
        canvas.drawPath(halves, outline);
      case _CropIcon.rotateLeft:
        panel(const Rect.fromLTWH(4, 11.5, 14.5, 15), 1.5);
        canvas.drawPath(
            Path()
              ..moveTo(24, 12)
              ..quadraticBezierTo(24, 4.5, 17, 4.5),
            outline);
        arrowHead(const Offset(14, 4.5), const Offset(19.2, 1.2),
            const Offset(19.2, 8));
      case _CropIcon.portrait:
        panel(const Rect.fromLTWH(6, 1.8, 16, 24.4), 2.6);
      case _CropIcon.landscape:
        panel(const Rect.fromLTWH(1.8, 6, 24.4, 16), 2.6);
      case _CropIcon.undo:
        canvas.drawArc(const Rect.fromLTWH(5.3, 5.5, 18, 18), math.pi,
            math.pi * 1.6, false, outline);
        arrowHead(const Offset(5.3, 18), const Offset(2.6, 12.4),
            const Offset(8.4, 12.4));
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_CropIconPainter oldDelegate) =>
      icon != oldDelegate.icon || enabled != oldDelegate.enabled;
}
