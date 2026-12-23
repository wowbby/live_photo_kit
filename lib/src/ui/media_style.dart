import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../api/photo_picker.dart' show PhotoUploadFailed;
import '../media/media_bridge.dart' show MediaBridge, describeMediaError;
import '../media/photo_preparation.dart';
import '../media_colors.dart';

/// Return an inline message only when the error has no transient presentation.
String? showPhotoConfirmationError(
    BuildContext context, MediaBridge bridge, Object error) {
  if (error is PhotoUploadFailed) {
    if (ModalRoute.of(context)?.isCurrent == false) return null;
    final showToast = bridge.options.showUploadFailureToast;
    if (showToast != null) {
      showToast(error.message);
    } else {
      _showUploadToast(context, error.message);
    }
    return null;
  }
  if (error is! PhotoUploadSizeExceeded) return describeMediaError(error);
  final messenger = ScaffoldMessenger.maybeOf(context);
  if (messenger == null) return error.toString();
  messenger.removeCurrentSnackBar();
  messenger.showSnackBar(SnackBar(
      content: Text(error.toString()), duration: const Duration(seconds: 2)));
  return null;
}

void _showUploadToast(BuildContext context, String message) {
  final entry = OverlayEntry(
    builder: (_) => IgnorePointer(
      child: Center(
        child: Material(
          color: const Color(0xbf000000),
          borderRadius: BorderRadius.circular(8),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
            child: Semantics(
              liveRegion: true,
              child: Text(message,
                  textAlign: TextAlign.center,
                  style: const TextStyle(color: Colors.white, fontSize: 15)),
            ),
          ),
        ),
      ),
    ),
  );
  Overlay.of(context).insert(entry);
  Timer(const Duration(seconds: 2), () {
    entry.remove();
    entry.dispose();
  });
}

/// The picker owns its surfaces. Never change the host application's theme.
abstract final class MediaStyle {
  static const canvas = Color(0xff111516);
  static const surface = Color(0xff202627);
  static const raised = Color(0xff303839);
  static const line = Color(0xff394344);
  static const ink = Color(0xfff3f7f6);
  static const muted = Color(0xffb5c1bf);
  static const accent = MediaColors.accent;
  static const onAccent = Colors.white;
  static const warning = Color(0xffffc799);

  static final primary = FilledButton.styleFrom(
    foregroundColor: onAccent,
    backgroundColor: accent,
    disabledBackgroundColor: raised,
    disabledForegroundColor: muted,
    minimumSize: const Size(64, 42),
    padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 8),
    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
    textStyle: const TextStyle(
        fontSize: 15, fontWeight: FontWeight.w600, height: 1.25),
  );

  // Keep the same appearance during submission while disabling taps and
  // exposing the real button state to assistive technologies.
  static final submitting = primary.copyWith(
    backgroundColor: const WidgetStatePropertyAll(accent),
    foregroundColor: const WidgetStatePropertyAll(onAccent),
  );

  static final theme = ThemeData(
    useMaterial3: true,
    brightness: Brightness.dark,
    primaryColor: surface,
    canvasColor: canvas,
    scaffoldBackgroundColor: canvas,
    cardColor: surface,
    dividerColor: line,
    colorScheme: const ColorScheme.dark(
      primary: accent,
      onPrimary: onAccent,
      secondary: accent,
      onSecondary: onAccent,
      surface: canvas,
      onSurface: ink,
      surfaceContainer: surface,
      surfaceContainerHighest: raised,
      onSurfaceVariant: muted,
      outline: muted,
      outlineVariant: line,
      error: warning,
    ),
    appBarTheme: const AppBarTheme(
      backgroundColor: canvas,
      foregroundColor: ink,
      centerTitle: true,
      elevation: 0,
      scrolledUnderElevation: 0,
      surfaceTintColor: Colors.transparent,
      titleTextStyle:
          TextStyle(color: ink, fontSize: 18, fontWeight: FontWeight.w600),
      systemOverlayStyle: SystemUiOverlayStyle.light,
    ),
    filledButtonTheme: FilledButtonThemeData(style: primary),
    bottomAppBarTheme: const BottomAppBarTheme(color: surface, elevation: 0),
    dividerTheme: const DividerThemeData(color: line, space: 1, thickness: 1),
    progressIndicatorTheme: const ProgressIndicatorThemeData(color: accent),
    textButtonTheme: TextButtonThemeData(
        style: TextButton.styleFrom(
      foregroundColor: accent,
      minimumSize: const Size(48, 48),
      textStyle: const TextStyle(fontSize: 15, fontWeight: FontWeight.w500),
    )),
  );
}

/// Keeps the current UI in place during fast operations without delaying the work.
class DelayedPickerFeedback extends StatefulWidget {
  const DelayedPickerFeedback({
    super.key,
    this.delay = const Duration(milliseconds: 400),
    required this.builder,
  });

  final Duration delay;
  final Widget Function(bool visible) builder;

  @override
  State<DelayedPickerFeedback> createState() => _DelayedPickerFeedbackState();
}

class _DelayedPickerFeedbackState extends State<DelayedPickerFeedback> {
  Timer? _timer;
  late bool _visible;

  @override
  void initState() {
    super.initState();
    _visible = widget.delay == Duration.zero;
    if (!_visible) {
      _timer = Timer(widget.delay, () => setState(() => _visible = true));
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.builder(_visible);
}

/// Reuses the action bar's leading slot so the trailing button keeps its bounds.
class CancelPickerConfirmation extends StatelessWidget {
  const CancelPickerConfirmation({super.key, required this.onPressed});
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) => TextButton(
        key: const Key('picker-cancel-confirmation'),
        onPressed: onPressed,
        child: const Text('取消', semanticsLabel: '取消本次提交'),
      );
}

/// Keeps the full picker mounted behind its modal upload feedback. Wrap the
/// whole page, including its app bar, so the barrier covers every control.
class UploadConfirmationLayer extends StatelessWidget {
  static const wallRadius = 20.0;
  static const wallScrimArgb = 0x80000000;

  const UploadConfirmationLayer({
    super.key,
    required this.child,
    required this.progress,
    required this.ownsConfirmation,
    required this.onCancel,
    this.photoWall = false,
    this.indicatorBuilder,
    this.cardBoundsKey,
  });

  final Widget child;
  final PhotoPreparation progress;
  final bool ownsConfirmation;
  final bool photoWall;
  final VoidCallback onCancel;
  final WidgetBuilder? indicatorBuilder;
  final GlobalKey? cardBoundsKey;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: progress,
        child: child,
        builder: (context, page) {
          final visible = ownsConfirmation && progress.isUploading;
          final padding = MediaQuery.paddingOf(context);
          return PopScope(
            canPop: !visible,
            child: Stack(fit: StackFit.expand, children: [
              ExcludeFocus(
                excluding: visible,
                child: ExcludeSemantics(excluding: visible, child: page!),
              ),
              if (visible) ...[
                ModalBarrier(
                  key: const Key('picker-upload-overlay'),
                  color:
                      photoWall ? const Color(wallScrimArgb) : Colors.black38,
                  dismissible: false,
                  barrierSemanticsDismissible: false,
                ),
                Align(
                  alignment:
                      photoWall ? const Alignment(0, -.2) : Alignment.center,
                  child: Padding(
                    // Symmetric clearance keeps the visual center even on devices
                    // with a deeper top inset or a side cutout in landscape.
                    padding: EdgeInsets.symmetric(
                      horizontal: math.max(padding.left, padding.right),
                      vertical: math.max(padding.top, padding.bottom),
                    ),
                    child: SingleChildScrollView(
                      child: photoWall
                          ? _PhotoWallUploadCard(
                              progress: progress,
                              onCancel: onCancel,
                              cardBoundsKey: cardBoundsKey,
                            )
                          : _UploadConfirmationCard(
                              progress: progress,
                              onCancel: onCancel,
                              indicatorBuilder: indicatorBuilder,
                              cardBoundsKey: cardBoundsKey,
                            ),
                    ),
                  ),
                ),
              ],
            ]),
          );
        },
      );
}

class _PhotoWallUploadCard extends StatelessWidget {
  const _PhotoWallUploadCard({
    required this.progress,
    required this.onCancel,
    this.cardBoundsKey,
  });

  final PhotoPreparation progress;
  final VoidCallback onCancel;
  final GlobalKey? cardBoundsKey;

  @override
  Widget build(BuildContext context) {
    const ink = Color(0xff1a1a1a);
    final cancelling = progress.isCancelled;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: SizedBox(
        key: const Key('picker-upload-card'),
        width: 281,
        child: Material(
          key: cardBoundsKey,
          color: Colors.white,
          borderRadius:
              BorderRadius.circular(UploadConfirmationLayer.wallRadius),
          clipBehavior: Clip.antiAlias,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(24, 32, 24, 24),
                child: Column(children: [
                  Text(cancelling ? '正在取消…' : '正在上传',
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                          fontSize: 16,
                          height: 22 / 16,
                          color: ink,
                          fontWeight: FontWeight.w500)),
                  const SizedBox(height: 16),
                  Semantics(
                    liveRegion: true,
                    child: Text('${progress.uploaded}/${progress.total}',
                        style: const TextStyle(
                            fontSize: 14, height: 20 / 14, color: ink)),
                  ),
                  const SizedBox(height: 14),
                  ValueListenableBuilder<double>(
                    valueListenable: progress.photoProgress,
                    builder: (context, fraction, _) {
                      final confirmed = progress.isActive
                          ? progress.uploaded / progress.total
                          : 0.0;
                      return TweenAnimationBuilder<double>(
                        tween: Tween(begin: confirmed, end: fraction),
                        duration: const Duration(milliseconds: 150),
                        curve: Curves.easeOut,
                        builder: (context, value, _) => LinearProgressIndicator(
                          // Never lag behind the visible count or final frame.
                          value: math.max(confirmed, value),
                          minHeight: 12,
                          borderRadius: BorderRadius.circular(6),
                          backgroundColor: const Color(0xfff5f5f5),
                          color: const Color(0xff16dce0),
                        ),
                      );
                    },
                  ),
                ]),
              ),
              DecoratedBox(
                decoration: const BoxDecoration(
                    border: Border(
                        top: BorderSide(color: Color(0xffe6e6e6), width: .5))),
                child: TextButton(
                  key: const Key('picker-cancel-upload'),
                  onPressed: cancelling || progress.uploaded == progress.total
                      ? null
                      : onCancel,
                  style: TextButton.styleFrom(
                    foregroundColor: const Color(0xff666666),
                    disabledForegroundColor: const Color(0xffaaaaaa),
                    minimumSize: const Size(0, 50),
                    shape: const RoundedRectangleBorder(),
                  ),
                  child: const Text('取消上传',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                          fontSize: 17,
                          height: 24 / 17,
                          fontWeight: FontWeight.w400)),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _UploadConfirmationCard extends StatelessWidget {
  const _UploadConfirmationCard({
    required this.progress,
    required this.onCancel,
    this.indicatorBuilder,
    this.cardBoundsKey,
  });
  final PhotoPreparation progress;
  final VoidCallback onCancel;
  final WidgetBuilder? indicatorBuilder;
  final GlobalKey? cardBoundsKey;

  @override
  Widget build(BuildContext context) {
    final family = Theme.of(context).platform == TargetPlatform.android
        ? 'SourceHanSansCN'
        : 'PingFang SC';
    return Align(
      heightFactor: 1,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        child: ClipRRect(
          key: const Key('picker-upload-card'),
          borderRadius: BorderRadius.circular(13),
          child: BackdropFilter(
            filter: ImageFilter.blur(sigmaX: 20, sigmaY: 20),
            child: Material(
              key: cardBoundsKey,
              color: const Color(0x99000000),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(18, 16, 18, 4),
                child: Column(mainAxisSize: MainAxisSize.min, children: [
                  ExcludeSemantics(
                      child: SizedBox.square(
                    dimension: 28,
                    child: indicatorBuilder?.call(context) ??
                        const CircularProgressIndicator(
                            strokeWidth: 2.5, color: Colors.white),
                  )),
                  const SizedBox(height: 10),
                  Semantics(
                      liveRegion: true,
                      child: Text(
                        progress.label,
                        textAlign: TextAlign.center,
                        style: TextStyle(
                            fontFamily: family,
                            fontWeight: FontWeight.w400,
                            color: Colors.white,
                            fontSize: 16),
                      )),
                  TextButton(
                    key: const Key('picker-cancel-upload'),
                    style: TextButton.styleFrom(
                      foregroundColor: Colors.white,
                      disabledForegroundColor: Colors.white60,
                      side: const BorderSide(color: Colors.white54),
                      shape: const StadiumBorder(),
                      minimumSize: const Size(96, 36),
                      textStyle: TextStyle(
                          fontFamily: family,
                          fontSize: 15,
                          fontWeight: FontWeight.w400),
                    ),
                    onPressed: progress.isCancelled ? null : onCancel,
                    child: const Text('取消上传'),
                  ),
                ]),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Album and review actions move onto separate rows when their native-size
/// controls no longer fit. The album grid also uses [heightFor] for its inset.
class MediaActionBar extends StatelessWidget {
  const MediaActionBar(
      {super.key,
      required this.leading,
      required this.confirm,
      required this.confirmLabel});
  final Widget leading;
  final Widget confirm;
  final String confirmLabel;

  static bool _stacked(BuildContext context, double width, String label) =>
      width <
      96 +
          (8 + label.runes.length) * MediaQuery.textScalerOf(context).scale(15);

  static double heightFor(BuildContext context, double width, String label) {
    final line = MediaQuery.textScalerOf(context).scale(15);
    final row = (line * 1.5 + 16).clamp(48.0, double.infinity);
    return row * (_stacked(context, width, label) ? 2 : 1) + 8;
  }

  @override
  Widget build(BuildContext context) =>
      LayoutBuilder(builder: (context, bounds) {
        final stack = _stacked(context, bounds.maxWidth, confirmLabel);
        return Container(
          height: heightFor(context, bounds.maxWidth, confirmLabel),
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
          decoration: const BoxDecoration(
              color: MediaStyle.surface,
              border:
                  Border(top: BorderSide(color: MediaStyle.line, width: .5))),
          child: stack
              ? Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                      Expanded(
                          child: Align(
                              alignment: AlignmentDirectional.centerStart,
                              child: leading)),
                      Expanded(
                          child: Align(
                              alignment: AlignmentDirectional.centerEnd,
                              child: confirm)),
                    ])
              : Row(children: [
                  leading,
                  const SizedBox(width: 8),
                  Expanded(
                      child: Align(
                          alignment: AlignmentDirectional.centerEnd,
                          child: confirm)),
                ]),
        );
      });
}

/// Keep a short selection count visible even when the host supplies a long verb.
class MediaConfirmLabel extends StatelessWidget {
  const MediaConfirmLabel(this.label, this.suffix,
      {super.key, this.spinning = false});
  final bool spinning;
  final String label, suffix;

  @override
  Widget build(BuildContext context) {
    final label = _label(context);
    if (!spinning) return label;
    return Stack(alignment: Alignment.center, children: [
      Visibility(
          visible: false,
          maintainSize: true,
          maintainAnimation: true,
          maintainState: true,
          child: label),
      const Positioned.fill(
          child: Center(
              child: SizedBox.square(
        dimension: 16,
        child: CircularProgressIndicator(
            key: Key('picker-confirm-spinner'),
            color: MediaStyle.onAccent,
            strokeWidth: 2,
            semanticsLabel: '处理中'),
      ))),
    ]);
  }

  Widget _label(BuildContext context) {
    final full = '$label$suffix';
    if (suffix.isEmpty || label.runes.length <= 4) {
      return Text(full, maxLines: 1, overflow: TextOverflow.ellipsis);
    }
    return LayoutBuilder(builder: (context, bounds) {
      final painter = TextPainter(
          text: TextSpan(text: full, style: DefaultTextStyle.of(context).style),
          textDirection: Directionality.of(context),
          textScaler: MediaQuery.textScalerOf(context),
          maxLines: 1)
        ..layout();
      final fits = painter.width <= bounds.maxWidth;
      painter.dispose();
      if (fits) return Text(full, maxLines: 1);
      return Semantics(
          label: full,
          excludeSemantics: true,
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            Flexible(
                child:
                    Text(label, maxLines: 1, overflow: TextOverflow.ellipsis)),
            Text(suffix, maxLines: 1),
          ]));
    });
  }
}

/// The order is already announced by [MediaSelectionCorner]. Keep this layer
/// decorative so a tap in the middle still opens the asset preview.
class MediaSelectionBackdrop extends StatelessWidget {
  static const selectedShade = Color(0x80000000);
  const MediaSelectionBackdrop({super.key, required this.order});
  final int? order;

  @override
  Widget build(BuildContext context) {
    if (order == null) return const SizedBox.expand();
    return IgnorePointer(
      child: ExcludeSemantics(
        child: ColoredBox(
          color: selectedShade,
          child: Align(
            alignment: AlignmentDirectional.topStart,
            child: Padding(
              padding: const EdgeInsetsDirectional.only(start: 8, top: 8),
              child: Text('$order',
                  maxLines: 1,
                  style: const TextStyle(
                      color: Colors.white70,
                      fontSize: 14,
                      fontWeight: FontWeight.w500,
                      height: 1.2)),
            ),
          ),
        ),
      ),
    );
  }
}

/// Grid check mark. The order number lives independently on the other corner.
class MediaGridCheck extends StatelessWidget {
  static const selectedColor = MediaStyle.accent;
  static const _emptyRing = Color(0xe6ffffff);
  static const _emptyFill = Color(0x1a000000);
  const MediaGridCheck({super.key, required this.checked});
  final bool checked;

  @override
  Widget build(BuildContext context) => ExcludeSemantics(
        child: Container(
          width: 24,
          height: 24,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: checked ? selectedColor : _emptyFill,
            border: checked ? null : Border.all(color: _emptyRing, width: 1.5),
          ),
          child: checked
              ? const CustomPaint(
                  size: Size.square(24), painter: _AlbumCheckPainter())
              : null,
        ),
      );
}

class _AlbumCheckPainter extends CustomPainter {
  const _AlbumCheckPainter();

  @override
  void paint(Canvas canvas, Size size) {
    canvas.save();
    canvas.scale(size.width / 24, size.height / 24);
    final check = Path()
      ..moveTo(6.7, 11.9)
      ..lineTo(10.6, 15.8)
      ..lineTo(18, 8.4);
    canvas.drawPath(
        check,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.8
          ..strokeJoin = StrokeJoin.round
          ..color = Colors.white);
    canvas.restore();
  }

  @override
  bool shouldRepaint(_AlbumCheckPainter oldDelegate) => false;
}

/// A rounded inward edge keeps the middle of the thumbnail available for preview.
class MediaSelectionCorner extends StatelessWidget {
  const MediaSelectionCorner(
      {super.key,
      required this.label,
      required this.order,
      required this.onTap,
      this.targetSize = 48});
  final String label;
  final int? order;
  final VoidCallback onTap;
  final double targetSize;

  @override
  Widget build(BuildContext context) => Semantics(
        container: true,
        button: true,
        checked: order != null,
        label: label,
        value: order == null ? null : '已选第 $order 项',
        onTap: onTap,
        child: ClipPath(
          clipper: ShapeBorderClipper(
              textDirection: Directionality.of(context),
              shape: RoundedRectangleBorder(
                  borderRadius: BorderRadiusDirectional.only(
                      bottomStart: Radius.circular(targetSize)))),
          child: Material(
              type: MaterialType.transparency,
              child: InkWell(
                  onTap: onTap,
                  splashFactory: NoSplash.splashFactory,
                  highlightColor: Colors.transparent,
                  excludeFromSemantics: true,
                  child: SizedBox.square(
                      dimension: targetSize,
                      child: Align(
                          alignment: AlignmentDirectional.topEnd,
                          child: Padding(
                              padding: const EdgeInsetsDirectional.only(
                                  top: 8, end: 8),
                              child:
                                  MediaGridCheck(checked: order != null)))))),
        ),
      );
}
