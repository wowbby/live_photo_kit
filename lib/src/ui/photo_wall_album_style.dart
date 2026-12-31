import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

abstract final class PhotoWallAlbumStyle {
  static const columns = 3;
  static const gridInset = 15.0;
  static const gridSpacing = 12.0;
  static const tileRadius = 10.0;
  static const backgroundArgb = 0xfff7f6f8;
  static const accentArgb = 0xff26d0d4;
  static const background = Color(backgroundArgb);
  static const thumbnailPlaceholder = Color(0xffe4e3e7);
  static const accent = Color(accentArgb);
  static const titleStyle =
      TextStyle(fontSize: 17, fontWeight: FontWeight.w600);
  static final theme = ThemeData(
    useMaterial3: true,
    colorScheme: ColorScheme.fromSeed(seedColor: accent),
    primaryColor: Colors.white,
    scaffoldBackgroundColor: background,
    canvasColor: background,
    appBarTheme: const AppBarTheme(
      backgroundColor: background,
      foregroundColor: Colors.black87,
      systemOverlayStyle: SystemUiOverlayStyle.dark,
    ),
  );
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

/// First frame for a host route while the photo-wall picker is opening.
/// The host owns dismissal; this surface does not request album permission or media.
class PhotoWallAlbumPlaceholder extends StatelessWidget {
  const PhotoWallAlbumPlaceholder({super.key, this.onBack});
  final VoidCallback? onBack;

  @override
  Widget build(BuildContext context) => Theme(
        data: PhotoWallAlbumStyle.theme,
        child: AnnotatedRegion<SystemUiOverlayStyle>(
          value: SystemUiOverlayStyle.dark,
          child: Material(
            color: PhotoWallAlbumStyle.background,
            child: Column(children: [
              SafeArea(
                  bottom: false,
                  child: SizedBox(
                      height: kToolbarHeight,
                      child: Stack(alignment: Alignment.center, children: [
                        Center(
                            child: Text('选择图片',
                                style: PhotoWallAlbumStyle.titleStyle
                                    .copyWith(color: Colors.black54))),
                        Align(
                            alignment: AlignmentDirectional.centerStart,
                            child: IconButton(
                                onPressed: onBack,
                                tooltip: MaterialLocalizations.of(context)
                                    .backButtonTooltip,
                                icon: const Icon(
                                    Icons.arrow_back_ios_new_rounded,
                                    size: 21))),
                      ]))),
              const Expanded(
                  child: Padding(
                padding: EdgeInsets.symmetric(
                    horizontal: PhotoWallAlbumStyle.gridInset),
                child: PhotoWallLoadingGrid(),
              )),
              const ColoredBox(
                  color: Colors.white,
                  child: SafeArea(
                      top: false,
                      child: PhotoWallAlbumBar(
                          count: 0, onPreview: null, onUpload: null))),
            ]),
          ),
        ),
      );
}

/// Uses the real tile geometry while the library is still being enumerated.
/// It paints only the viewport and never requests media or intercepts a tap.
class PhotoWallLoadingGrid extends StatelessWidget {
  const PhotoWallLoadingGrid({super.key, this.assetCount});
  final int? assetCount;

  @override
  Widget build(BuildContext context) => IgnorePointer(
        child: Semantics(
          label: '正在加载照片',
          excludeSemantics: true,
          child: LayoutBuilder(builder: (context, bounds) {
            const columns = PhotoWallAlbumStyle.columns;
            const spacing = PhotoWallAlbumStyle.gridSpacing;
            final tileExtent =
                (bounds.maxWidth - (columns - 1) * spacing) / columns;
            if (tileExtent <= 0 || bounds.maxHeight <= 0) {
              return const SizedBox.shrink();
            }
            final visible =
                ((bounds.maxHeight + spacing) / (tileExtent + spacing)).ceil() *
                    columns;
            final count = assetCount;
            return GridView.builder(
              key: const Key('photo-wall-loading-grid'),
              primary: false,
              padding: EdgeInsets.zero,
              physics: const NeverScrollableScrollPhysics(),
              itemCount: count != null && count > 0
                  ? math.min(count, visible)
                  : visible,
              gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: columns,
                  mainAxisSpacing: spacing,
                  crossAxisSpacing: spacing),
              itemBuilder: (_, __) => const DecoratedBox(
                  decoration: BoxDecoration(
                color: PhotoWallAlbumStyle.thumbnailPlaceholder,
                borderRadius: BorderRadius.all(
                    Radius.circular(PhotoWallAlbumStyle.tileRadius)),
              )),
            );
          }),
        ),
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

  // The design uses 15 at a 375-wide phone. Bound the base size, not the
  // user's text scale, and keep it stable across orientation changes.
  static double _labelSize(BuildContext context) =>
      (MediaQuery.sizeOf(context).shortestSide * 15 / 375).clamp(14.0, 17.0);

  // The iOS grid accounts for this bar when scrolling the last row into view.
  static double heightFor(BuildContext context) => math.max(60,
      MediaQuery.textScalerOf(context).scale(_labelSize(context)) * 1.3 + 28);

  @override
  Widget build(BuildContext context) {
    final label = TextStyle(
        fontSize: _labelSize(context),
        height: 1.3,
        fontWeight: FontWeight.w500);
    const horizontal = EdgeInsets.symmetric(horizontal: 12);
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
                // Full-width closing punctuation adds invisible trailing space.
                // Center one run with a gap of two nonbreaking spaces before
                // the compact count (about 10 logical pixels at PingFang 15).
                child: count == 0
                    ? const Text('上传',
                        maxLines: 1, overflow: TextOverflow.ellipsis)
                    : Text.rich(
                        TextSpan(
                            text: '上传\u00a0\u00a0($count)',
                            semanticsLabel: '上传（$count）'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
              ),
            ),
          ]),
        ),
      ),
    );
  }
}
