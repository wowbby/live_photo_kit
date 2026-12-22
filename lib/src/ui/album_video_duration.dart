import 'package:flutter/material.dart';

/// Reserve the bottom-right corner for the selection mark, including on
/// narrow grids and when a long duration needs an extra pair of digits.
class AlbumVideoDuration extends StatelessWidget {
  const AlbumVideoDuration({super.key, required this.seconds});

  final int seconds;

  @override
  Widget build(BuildContext context) {
    final duration = Duration(seconds: seconds < 0 ? 0 : seconds);
    String two(int n) => n.toString().padLeft(2, '0');
    final label = [
      if (duration.inHours > 0) two(duration.inHours),
      two(duration.inMinutes.remainder(60)),
      two(duration.inSeconds.remainder(60)),
    ].join(':');
    return IgnorePointer(
      child: Align(
        alignment: Alignment.bottomLeft,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(6, 0, 32, 6),
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: Colors.black54,
                borderRadius: BorderRadius.circular(4),
              ),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                child: Text(label,
                    maxLines: 1,
                    textDirection: TextDirection.ltr,
                    style: const TextStyle(
                        color: Colors.white,
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        height: 1.3)),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
