import 'dart:math' as math;

import 'package:flutter/material.dart';

abstract final class PhotoWallAlbumStyle {
  static const columns = 3;
  static const gridInset = 15.0;
  static const gridSpacing = 12.0;
  static const tileRadius = 10.0;
  static const backgroundArgb = 0xfff7f6f8;
  static const accentArgb = 0xff26d0d4;
  static const background = Color(backgroundArgb);
  static const accent = Color(accentArgb);
  // MasterGo's 294-degree gradient on the 95×34 upload button.
  static const uploadGradient = LinearGradient(
    begin: Alignment(.96, 1.2),
    end: Alignment(-.96, -1.2),
    colors: [accent, Color(0xff46dde0)],
    stops: [.26, .92],
  );

  static ButtonStyle uploadColors(ButtonStyle base) => base.copyWith(
        foregroundColor: WidgetStateProperty.resolveWith((states) =>
            states.contains(WidgetState.disabled)
                ? const Color(0xff757575)
                : Colors.white),
        backgroundColor: WidgetStateProperty.resolveWith((states) =>
            states.contains(WidgetState.disabled)
                ? const Color(0xffe4e4e4)
                : accent),
        backgroundBuilder: (context, states, child) {
          if (states.contains(WidgetState.disabled)) return child!;
          return Ink(
            decoration: const ShapeDecoration(
                shape: StadiumBorder(), gradient: uploadGradient),
            child: child,
          );
        },
      );
}

class PhotoWallAlbumBar extends StatelessWidget {
  const PhotoWallAlbumBar({
    super.key,
    required this.count,
    required this.onPreview,
    required this.onUpload,
  });

  final int count;
  final VoidCallback? onPreview, onUpload;

  // The iOS grid accounts for this bar when scrolling the last row into view.
  static double heightFor(BuildContext context) =>
      math.max(60, MediaQuery.textScalerOf(context).scale(15) * 1.3 + 28);

  @override
  Widget build(BuildContext context) {
    const label =
        TextStyle(fontSize: 15, height: 1.3, fontWeight: FontWeight.w500);
    const horizontal = EdgeInsets.symmetric(horizontal: 12);
    final uploadLabel = count == 0 ? '上传' : '上传（$count）';
    return ColoredBox(
      color: Colors.white,
      child: SizedBox(
        height: heightFor(context),
        child: Padding(
          padding: const EdgeInsets.symmetric(
              horizontal: PhotoWallAlbumStyle.gridInset),
          child:
              Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
            Flexible(
              child: OutlinedButton(
                key: const Key('album-preview'),
                onPressed: onPreview,
                style: OutlinedButton.styleFrom(
                  foregroundColor: const Color(0xff262626),
                  disabledForegroundColor: const Color(0xff929292),
                  side: const BorderSide(color: Color(0x33000000), width: .5),
                  minimumSize: const Size(80, 34),
                  padding: horizontal,
                  shape: const StadiumBorder(),
                  tapTargetSize: MaterialTapTargetSize.padded,
                  textStyle: label,
                ),
                child: const Text('预览'),
              ),
            ),
            const SizedBox(width: 12),
            Flexible(
              child: FilledButton(
                key: const Key('album-confirm'),
                onPressed: onUpload,
                style: PhotoWallAlbumStyle.uploadColors(FilledButton.styleFrom(
                  minimumSize: const Size(95, 34),
                  padding: horizontal,
                  shape: const StadiumBorder(),
                  tapTargetSize: MaterialTapTargetSize.padded,
                  textStyle: label,
                )),
                child: Text(uploadLabel,
                    maxLines: 1, overflow: TextOverflow.ellipsis),
              ),
            ),
          ]),
        ),
      ),
    );
  }
}
