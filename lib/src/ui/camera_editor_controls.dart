part of 'photo_editor_screen.dart';

/// Only the chrome changes. Edits, gesture history and export use the existing
/// photo editor; the wall and standard album keep their original controls.
extension _CameraEditorControls on _PhotoEditorScreenState {
  void _toggleCrop(PhotoEditorOptions config) {
    if (_tool != _Tool.crop && _recipe.cropRatio == null) {
      final next = _presetCrop(
          _recipe, config.defaultCropRatio ?? config.cropRatios.first);
      if (next.crop == _recipe.crop || config.lockCropRatio) {
        _recipe = next;
      } else {
        _commit(next);
      }
    }
    _toggleTool(_Tool.crop);
  }

  Widget _configuredTool(PhotoEditorOptions config, PhotoEditorTool tool) {
    final (String label, IconData icon, VoidCallback? onPressed, bool active) =
        switch (tool) {
      PhotoEditorTool.crop => (
          '裁剪',
          Icons.crop,
          () => _toggleCrop(config),
          _tool == _Tool.crop
        ),
      PhotoEditorTool.mirror => (
          '水平镜像',
          Icons.flip,
          () => _commit(_recipe.flipHorizontal()),
          _recipe.mirrored
        ),
      PhotoEditorTool.rotate => ('旋转', Icons.rotate_right, _rotate, false),
      PhotoEditorTool.undo => (
          '撤销',
          Icons.undo,
          _undo.isEmpty ? null : _undoEdit,
          false
        ),
      PhotoEditorTool.redo => (
          '重做',
          Icons.redo,
          _redo.isEmpty ? null : _redoEdit,
          false
        ),
    };
    return IconButton(
      key: Key('editor-${tool.name}'),
      tooltip: label,
      onPressed: _canApply ? onPressed : null,
      icon: Icon(config.icons[tool] ?? icon),
      color: active ? config.accent : config.foreground,
      disabledColor: config.foreground.withValues(alpha: .58),
    );
  }

  Widget _ratioStrip(PhotoEditorOptions config) => SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: Row(children: [
        for (final ratio in config.cropRatios)
          TextButton(
              key: Key('editor-ratio-${ratio.value}'),
              onPressed: !_canApply || _recipe.cropRatio == ratio
                  ? null
                  : () => _commit(_presetCrop(_recipe, ratio)),
              style: TextButton.styleFrom(
                  foregroundColor: config.foreground,
                  disabledForegroundColor: config.accent,
                  minimumSize: const Size(44, 44),
                  padding: const EdgeInsets.symmetric(horizontal: 6)),
              child: Text(ratio.label)),
      ]));

  Widget _actions(PhotoEditorOptions config, List<PhotoEditorTool> tools) {
    final actions = tools
        .where((t) => t != PhotoEditorTool.undo && t != PhotoEditorTool.redo);
    final ratios = _tool == _Tool.crop &&
        !config.lockCropRatio &&
        config.cropRatios.length > 1;
    return SafeArea(
        top: false,
        minimum: const EdgeInsets.symmetric(horizontal: 12),
        child: Center(
            child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 600),
                child: SingleChildScrollView(
                    child: Column(mainAxisSize: MainAxisSize.min, children: [
                  if (actions.isNotEmpty) ...[
                    Row(children: [
                      for (final tool in actions) _configuredTool(config, tool),
                      if (ratios) Expanded(child: _ratioStrip(config)),
                    ]),
                    Divider(
                        height: 1,
                        color: config.foreground.withValues(alpha: .14)),
                  ],
                  Align(
                      alignment: Alignment.centerRight,
                      child: FilledButton(
                          key: const Key('editor-apply'),
                          onPressed: _canApply ? _apply : null,
                          style: FilledButton.styleFrom(
                              backgroundColor: config.accent,
                              foregroundColor: config.foreground,
                              minimumSize: const Size(76, 36),
                              shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(6))),
                          child: _saving
                              ? const SizedBox.square(
                                  dimension: 18,
                                  child: CircularProgressIndicator(
                                      color: Colors.white,
                                      strokeWidth: 2,
                                      semanticsLabel: '正在处理'))
                              : Text(
                                  _camera
                                      ? widget.bridge.options.confirmText
                                      : config.applyText,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis))),
                ])))));
  }

  bool _lightControls(PhotoEditorOptions config) =>
      ThemeData.estimateBrightnessForColor(config.foreground) ==
      Brightness.light;

  Widget _topBar(PhotoEditorOptions config, List<PhotoEditorTool> tools) {
    // Keep the gradient opaque enough behind the entire row, even when a
    // bright photo fills the safe area. Fade below the controls only.
    final surface = _lightControls(config) ? Colors.black : Colors.white;
    final shade = surface.withValues(alpha: .68);
    final crop = _tool == _Tool.crop;
    return Stack(children: [
      Positioned.fill(
        child: IgnorePointer(
          child: DecoratedBox(
            key: const Key('editor-top-scrim'),
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                stops: const [0, .72, 1],
                colors: [
                  surface.withValues(alpha: .76),
                  shade,
                  crop ? shade : surface.withValues(alpha: 0),
                ],
              ),
            ),
          ),
        ),
      ),
      SafeArea(
        bottom: false,
        minimum: const EdgeInsets.symmetric(horizontal: 8),
        child: Padding(
          padding: EdgeInsets.only(bottom: crop ? 0 : 24),
          child: Row(children: [
            Flexible(
              child: TextButton(
                key: const Key('editor-cancel'),
                onPressed: _saving ? null : widget.onRetake ?? _cancel,
                style: TextButton.styleFrom(foregroundColor: config.foreground),
                child: Text(_camera ? config.retakeText : config.cancelText,
                    maxLines: 1, overflow: TextOverflow.ellipsis),
              ),
            ),
            const Spacer(),
            for (final tool in tools)
              if (tool == PhotoEditorTool.undo || tool == PhotoEditorTool.redo)
                _configuredTool(config, tool),
          ]),
        ),
      ),
    ]);
  }

  Widget _cameraFrame(BoxConstraints bounds, PhotoEditorOptions config,
      List<PhotoEditorTool> tools) {
    final crop = _tool == _Tool.crop;
    final top = crop
        ? math.min(
            52 + MediaQuery.viewPaddingOf(context).top, bounds.maxHeight * .4)
        : 0.0;
    final fit =
        bounds.maxWidth >= bounds.maxHeight ? BoxFit.contain : BoxFit.cover;
    return Stack(fit: StackFit.expand, children: [
      if (_image != null)
        Positioned.fill(
            top: top,
            child: AbsorbPointer(
                absorbing: _saving,
                child: _camera && !crop && _recipe.isIdentity
                    ? RawImage(
                        key: const Key('editor-canvas'),
                        image: _image,
                        fit: fit)
                    : _canvas((bounds.maxHeight - top) / 2))),
      if (_loading) const Center(child: CircularProgressIndicator()),
      Align(alignment: Alignment.topCenter, child: _topBar(config, tools)),
      if (_error != null)
        Align(
            alignment: Alignment.bottomCenter,
            child: Container(
                padding: const EdgeInsets.all(12),
                color: Colors.black87,
                child: SingleChildScrollView(
                    child: Column(mainAxisSize: MainAxisSize.min, children: [
                  Text(_error!,
                      textAlign: TextAlign.center,
                      style: const TextStyle(color: Colors.white)),
                  if (_image == null)
                    TextButton(onPressed: _load, child: const Text('重试读取原图')),
                ])))),
    ]);
  }

  Widget _configuredEditor(BuildContext context) {
    final config =
        widget.bridge.options.editorOptions ?? const PhotoEditorOptions();
    final tools = _config?.tools ?? const <PhotoEditorTool>[];
    return PopScope<Object?>(
        canPop: !_camera && !_saving,
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop && _camera && !_saving) widget.onRetake?.call();
        },
        child: AnnotatedRegion<SystemUiOverlayStyle>(
            value: (_lightControls(config)
                    ? SystemUiOverlayStyle.light
                    : SystemUiOverlayStyle.dark)
                .copyWith(
                    statusBarColor: Colors.transparent,
                    systemNavigationBarColor: config.background),
            child: Scaffold(
                backgroundColor: config.background,
                body: DisplayFeatureSubScreen(
                    child: LayoutBuilder(builder: (context, bounds) {
                  // Match the actual native viewport. An unfolded screen may change both
                  // axes in-place, without recreating this route or losing its edit history.
                  final available = math.max(
                      0.0,
                      bounds.maxHeight -
                          MediaQuery.viewPaddingOf(context).bottom -
                          112);
                  final height = math.min(bounds.maxWidth * 16 / 9, available);
                  return Column(children: [
                    SizedBox(
                        height: height,
                        child: LayoutBuilder(
                            builder: (_, frame) =>
                                _cameraFrame(frame, config, tools))),
                    Expanded(child: _actions(config, tools)),
                  ]);
                })))));
  }
}
