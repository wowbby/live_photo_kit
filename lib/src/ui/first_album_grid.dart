import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:wechat_assets_picker/wechat_assets_picker.dart';

/// Present the first visible batch together. The picker still owns every
/// thumbnail request, its iCloud progress/errors, selection and scroll state.
mixin EmbeddedAlbumGridPresentation
    on DefaultAssetPickerBuilderDelegate<DefaultAssetPickerProvider> {
  bool get embeddedAlbum;
  bool _presented = false;

  @override
  Duration get switchingPathDuration =>
      embeddedAlbum ? Duration.zero : super.switchingPathDuration;

  @override
  Widget assetsGridBuilder(BuildContext context) {
    final grid = super.assetsGridBuilder(context);
    if (!embeddedAlbum || !provider.hasAssetsToDisplay) return grid;
    final album = provider.currentPath?.path.id;
    return FirstAlbumGrid(
      album: album,
      alreadyPresented:
          _presented || MediaQuery.accessibleNavigationOf(context),
      onPresented: () => _presented = true,
      thumbnailKeys: (size) {
        if (!size.isFinite || size.width <= 0) {
          return const [];
        }
        final rows = (size.height / (size.width / gridCount)).ceil();
        final count = math.min(rows * gridCount, 32);
        return provider.currentAssets.take(count).map((asset) =>
            AssetEntityImageProvider(asset,
                isOriginal: false, thumbnailSize: gridThumbnailSize));
      },
      child: grid,
    );
  }
}

class FirstAlbumGrid extends StatefulWidget {
  const FirstAlbumGrid(
      {super.key,
      required this.album,
      required this.alreadyPresented,
      required this.thumbnailKeys,
      required this.onPresented,
      required this.child});
  final String? album;
  final bool alreadyPresented;
  final Iterable<Object> Function(Size viewport) thumbnailKeys;
  final VoidCallback onPresented;
  final Widget child;

  @override
  State<FirstAlbumGrid> createState() => _FirstAlbumGridState();
}

class _FirstAlbumGridState extends State<FirstAlbumGrid> {
  static const _maximumWait = Duration(milliseconds: 200);
  Timer? _poll, _deadline;
  bool _visible = false;
  List<Object> _initialKeys = const [];

  @override
  void initState() {
    super.initState();
    _visible = widget.alreadyPresented;
  }

  void _prepare(Size size) {
    if (_visible || _initialKeys.isNotEmpty) return;
    _initialKeys = widget.thumbnailKeys(size).toList(growable: false);
    if (_initialKeys.isEmpty || _ready()) {
      _visible = true;
      widget.onPresented();
      return;
    }
    _deadline = Timer(_maximumWait, _reveal);
    _poll = Timer.periodic(const Duration(milliseconds: 16), (_) {
      if (_ready()) _reveal();
    });
  }

  // AssetEntityImageProvider is its own cache key. Observe decoded frames
  // already requested by the real grid, without resolving an image a second time.
  bool _ready() => _initialKeys.every(
      (key) => PaintingBinding.instance.imageCache.statusForKey(key).keepAlive);

  void _reveal() {
    if (!mounted || _visible) return;
    _poll?.cancel();
    _deadline?.cancel();
    widget.onPresented();
    setState(() => _visible = true);
  }

  @override
  void didUpdateWidget(FirstAlbumGrid oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.alreadyPresented || widget.album != oldWidget.album) _reveal();
  }

  @override
  Widget build(BuildContext context) =>
      LayoutBuilder(builder: (context, constraints) {
        _prepare(constraints.biggest);
        return Listener(
          behavior: HitTestBehavior.opaque,
          onPointerDown: _visible ? null : (_) => _reveal(),
          onPointerSignal: _visible ? null : (_) => _reveal(),
          child: IgnorePointer(
              ignoring: !_visible,
              child: ExcludeSemantics(
                  excluding: !_visible,
                  child:
                      Opacity(opacity: _visible ? 1 : 0, child: widget.child))),
        );
      });

  @override
  void dispose() {
    if (!_visible) widget.onPresented();
    _poll?.cancel();
    _deadline?.cancel();
    super.dispose();
  }
}
