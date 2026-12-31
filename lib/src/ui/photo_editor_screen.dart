import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../api/camera_options.dart';
import '../api/photo_crop_ratio.dart';
import '../media/media_asset.dart';
import '../media/media_bridge.dart';
import '../media/photo_edit.dart';
import '../media/photo_editor_service.dart';
import 'media_style.dart';
import 'photo_wall_crop_controls.dart';
import 'picker_route_completion.dart';

part 'camera_editor_controls.dart';

enum _Tool { crop, draw, text }

class PhotoEditorScreen extends StatefulWidget {
  const PhotoEditorScreen({
    super.key,
    required this.bridge,
    required this.selected,
    required this.original,
    this.initialEdit,
    this.startInCropMode = false,
    this.onCaptureUse,
    this.onRetake,
    this.onCoverReady,
  });

  final MediaBridge bridge;
  final SelectedAsset selected;
  final MediaAsset original;
  final PhotoEditResult? initialEdit;
  final bool startInCropMode;
  final Future<void> Function(SelectedAsset)? onCaptureUse;
  final VoidCallback? onRetake, onCoverReady;

  @override
  State<PhotoEditorScreen> createState() => _PhotoEditorScreenState();
}

class _PhotoEditorScreenState extends State<PhotoEditorScreen>
    with SingleTickerProviderStateMixin {
  late final AnimationController _gridOpacity;
  final _service = PhotoEditorService();
  late PhotoEditRecipe _recipe =
      widget.initialEdit?.recipe ?? PhotoEditRecipe();
  final _undo = <PhotoEditRecipe>[];
  final _redo = <PhotoEditRecipe>[];
  ui.Image? _image;
  String? _error;
  bool _loading = true;
  bool _saving = false;
  _Tool? _tool;
  Color _color = Colors.red;
  double _brush = .012;
  double _textSize = .075;
  double? _slidingTextSize;
  String? _selectedLabel;
  PhotoEditRecipe? _gestureStart;
  Offset? _panStart;
  Alignment _cropHandle = Alignment.center;
  bool _draggingCrop = false;
  int _labelSequence = 0;

  bool get _photoWall => widget.bridge.options.photoWallAlbum;
  late final _dialogs = _photoWall &&
          widget.bridge.options.embeddedInHostRoute &&
          widget.bridge.platform == 'ohos'
      ? PickerChildRoutes()
      : null;
  bool get _camera => widget.onCaptureUse != null;
  PhotoEditorOptions? get _config =>
      _photoWall || !widget.bridge.options.allowEditing
          ? null
          : widget.bridge.options.editorOptions;

  @override
  void initState() {
    super.initState();
    if (_config != null
        ? (_config!.tools.contains(PhotoEditorTool.crop) &&
            (_config!.startInCropMode || widget.startInCropMode))
        : (!_camera &&
            (_photoWall ||
                widget.startInCropMode ||
                widget.bridge.options.defaultCropRatio != null))) {
      _tool = _Tool.crop;
    }
    _gridOpacity = AnimationController(
        vsync: this, duration: const Duration(milliseconds: 320));
    _load();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (MediaQuery.disableAnimationsOf(context) && _gridOpacity.isAnimating) {
      _gridOpacity.value = 0;
    }
  }

  @override
  void dispose() {
    // A revoked album can remove this route while text input is still open.
    // Remove only its own dialog after Navigator has finished disposal.
    final dialogs = _dialogs;
    if (dialogs != null) scheduleMicrotask(dialogs.close);
    _gridOpacity.dispose();
    _image?.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final image = await _service.loadSource(widget.original);
      if (!mounted) {
        image.dispose();
        return;
      }
      setState(() {
        _image?.dispose();
        _image = image;
        final preset = _config != null
            ? (_tool == _Tool.crop
                ? _config!.defaultCropRatio ?? _config!.cropRatios.first
                : null)
            : widget.bridge.options.defaultCropRatio ??
                (_photoWall ? PhotoCropRatio.portrait : null);
        if (widget.initialEdit == null && preset != null) {
          _recipe = _presetCrop(_recipe, preset);
        } else if (_photoWall &&
            _recipe.cropRatio == null &&
            _recipe.crop == const Rect.fromLTWH(0, 0, 1, 1)) {
          _recipe = _recipe.copyWith(cropRatio: PhotoCropRatio.original);
        }
      });
    } catch (error) {
      if (mounted) {
        setState(() => _error = '无法打开原始图片：${describeMediaError(error)}');
      }
    } finally {
      if (mounted) {
        setState(() => _loading = false);
        if (widget.onCoverReady != null) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) widget.onCoverReady!();
          });
        }
      }
    }
  }

  void _commit(PhotoEditRecipe next) {
    setState(() {
      _undo.add(_recipe);
      _redo.clear();
      _recipe = next;
      _error = null;
    });
  }

  void _undoEdit() {
    if (_undo.isEmpty) return;
    setState(() {
      _redo.add(_recipe);
      _recipe = _undo.removeLast();
      _selectedLabel = null;
    });
  }

  void _redoEdit() {
    if (_redo.isEmpty) return;
    setState(() {
      _undo.add(_recipe);
      _recipe = _redo.removeLast();
      _selectedLabel = null;
    });
  }

  void _cancel() {
    if (!_saving && ModalRoute.of(context)?.isCurrent == true) {
      Navigator.pop(context);
    }
  }

  Future<void> _apply() async {
    if (_saving || _image == null || _gestureStart != null) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final bridge = widget.bridge;
      final original = widget.original;
      Future<PhotoEditResult> render() async => _service.render(
          asset: original,
          recipe: _recipe,
          directory: await bridge.editDirectory());
      if (_camera && _recipe.isIdentity) {
        await widget.onCaptureUse!(widget.selected);
        return;
      }
      final result = bridge.preparation.isUploading
          ? await bridge.withRetainedResources(original, render)
          : await render();
      if (!mounted ||
          (_dialogs != null && ModalRoute.of(context)?.isActive != true)) {
        return;
      }
      if (_camera) {
        try {
          await widget.onCaptureUse!(widget.selected.withEdit(result));
        } catch (_) {
          await bridge.discardCaptureReviewEdits({result.path});
          rethrow;
        }
      } else {
        Navigator.pop(context, result);
      }
    } catch (error) {
      if (mounted) {
        setState(() {
          _saving = false;
          _error = '保存失败：${describeMediaError(error)}';
        });
      }
    }
  }

  Size get _rotatedSize => _recipe.quarterTurns.isOdd
      ? Size(_image!.height.toDouble(), _image!.width.toDouble())
      : Size(_image!.width.toDouble(), _image!.height.toDouble());

  // The recipe uses normalized image coordinates; the requested ratio is in pixels.
  PhotoEditRecipe _presetCrop(PhotoEditRecipe recipe, PhotoCropRatio ratio,
      {Rect? around}) {
    final sourceRatio = recipe.quarterTurns.isOdd
        ? _image!.height / _image!.width
        : _image!.width / _image!.height;
    final normalizedRatio = (ratio.aspectRatio ?? sourceRatio) / sourceRatio;
    final maxWidth = math.min(1.0, normalizedRatio);
    final width = around == null
        ? maxWidth
        : math.min(maxWidth,
            math.sqrt(around.width * around.height * normalizedRatio));
    final height = width / normalizedRatio;
    final center = around?.center ?? const Offset(.5, .5);
    final left = (center.dx - width / 2).clamp(0.0, 1.0 - width);
    final top = (center.dy - height / 2).clamp(0.0, 1.0 - height);
    return recipe.copyWith(
        cropRatio: ratio, crop: Rect.fromLTWH(left, top, width, height));
  }

  void _rotate() {
    final rotated = _photoWall
        ? _recipe.rotateCounterclockwise()
        : _recipe.rotateClockwise();
    final ratio = rotated.cropRatio;
    // Rotate the content while retaining the chosen output ratio.
    _commit(ratio == null || ratio == PhotoCropRatio.original
        ? rotated
        : _presetCrop(rotated, ratio, around: rotated.crop));
  }

  Rect _resizeFixedCrop(Rect crop, Offset delta) {
    // Scale about the opposite edge or corner. For a single-edge drag the
    // opposite midpoint stays put and the other dimension expands symmetrically.
    final handle = _cropHandle;
    final anchor = Alignment(-handle.x, -handle.y).withinRect(crop);
    final grip = handle.withinRect(crop);
    final ray = grip - anchor;
    final target = grip + delta - anchor;
    final scale =
        (target.dx * ray.dx + target.dy * ray.dy) / ray.distanceSquared;
    double scaleLimit(double coordinate, double extent, double direction) {
      if (direction < 0) return coordinate / extent;
      if (direction > 0) return (1 - coordinate) / extent;
      return 2 * math.min(coordinate, 1 - coordinate) / extent;
    }

    final maxScale = math.min(scaleLimit(anchor.dx, crop.width, handle.x),
        scaleLimit(anchor.dy, crop.height, handle.y));
    final minScale =
        math.min(1.0, math.max(.06 / crop.width, .06 / crop.height));
    final factor =
        scale.clamp(math.min(minScale, maxScale), maxScale).toDouble();
    return Rect.fromPoints(anchor + (crop.topLeft - anchor) * factor,
            anchor + (crop.bottomRight - anchor) * factor)
        .intersect(const Rect.fromLTWH(0, 0, 1, 1));
  }

  Offset _normalized(Offset point, Size size) => Offset(
      (point.dx / size.width).clamp(0.0, 1.0),
      (point.dy / size.height).clamp(0.0, 1.0));

  void _startPan(Offset point, Size size) {
    if (_tool == _Tool.crop) {
      final handle = _cropHandleAt(point, size);
      if (handle == null) return;
      _cropHandle = handle;
    }
    setState(() {
      _panStart = point;
      _gestureStart = _recipe;
    });
    if (_tool == _Tool.draw) {
      setState(() => _recipe = _recipe.copyWith(strokes: [
            ..._recipe.strokes,
            EditStroke(points: [point], color: _color, width: _brush),
          ]));
    } else if (_tool == _Tool.text) {
      _selectedLabel = _nearestLabel(point, size);
      if (_selectedLabel == null) _gestureStart = null;
      setState(() {});
    }
  }

  Alignment? _cropHandleAt(Offset point, Size size) {
    final crop = _recipe.crop;
    final rect = Rect.fromLTRB(crop.left * size.width, crop.top * size.height,
        crop.right * size.width, crop.bottom * size.height);
    final touch = Offset(point.dx * size.width, point.dy * size.height);
    const reach = 22.0;
    if (!rect.inflate(reach).contains(touch)) return null;
    // Preserve a movable interior even when the crop is small. An entire edge
    // can be dragged; its midpoint handle identifies which axis it controls.
    double edge(double value, double start, double end) {
      final inside = math.min(reach, (end - start) / 3);
      if (value <= start + inside) return -1;
      if (value >= end - inside) return 1;
      return 0;
    }

    return Alignment(edge(touch.dx, rect.left, rect.right),
        edge(touch.dy, rect.top, rect.bottom));
  }

  String? _nearestLabel(Offset point, Size size) {
    String? id;
    double closest = math.max(52, size.shortestSide * .16);
    for (final label in _recipe.labels.reversed) {
      final delta = point - label.center;
      final distance =
          Offset(delta.dx * size.width, delta.dy * size.height).distance;
      if (distance < closest) {
        closest = distance;
        id = label.id;
      }
    }
    return id;
  }

  void _updatePan(Offset point) {
    final before = _gestureStart;
    if (before == null || _panStart == null) return;
    if (_tool == _Tool.draw) {
      final last = _recipe.strokes.last;
      setState(() => _recipe = _recipe.copyWith(strokes: [
            ..._recipe.strokes.take(_recipe.strokes.length - 1),
            EditStroke(
                points: [...last.points, point],
                color: last.color,
                width: last.width),
          ]));
    } else if (_tool == _Tool.text) {
      final delta = point - _panStart!;
      setState(() => _recipe = before.copyWith(
              labels: before.labels.map((label) {
            if (label.id != _selectedLabel) return label;
            return EditLabel(
                id: label.id,
                text: label.text,
                center: Offset((label.center.dx + delta.dx).clamp(0.0, 1.0),
                    (label.center.dy + delta.dy).clamp(0.0, 1.0)),
                color: label.color,
                size: label.size,
                quarterTurns: label.quarterTurns,
                mirrored: label.mirrored);
          }).toList()));
    } else {
      if (!_draggingCrop) {
        _draggingCrop = true;
        _gridOpacity.value = 1;
      }
      var crop = before.crop;
      final delta = point - _panStart!;
      if (_cropHandle == Alignment.center) {
        crop = crop.shift(Offset(delta.dx.clamp(-crop.left, 1 - crop.right),
            delta.dy.clamp(-crop.top, 1 - crop.bottom)));
      } else if (_photoWall || before.cropRatio != null) {
        crop = _resizeFixedCrop(crop, delta);
      } else {
        final minWidth = math.min(.06, crop.width);
        final minHeight = math.min(.06, crop.height);
        final left = _cropHandle.x < 0
            ? (crop.left + delta.dx).clamp(0.0, crop.right - minWidth)
            : crop.left;
        final right = _cropHandle.x > 0
            ? (crop.right + delta.dx).clamp(crop.left + minWidth, 1.0)
            : crop.right;
        final top = _cropHandle.y < 0
            ? (crop.top + delta.dy).clamp(0.0, crop.bottom - minHeight)
            : crop.top;
        final bottom = _cropHandle.y > 0
            ? (crop.bottom + delta.dy).clamp(crop.top + minHeight, 1.0)
            : crop.bottom;
        crop = Rect.fromLTRB(left, top, right, bottom);
      }
      if (crop != _recipe.crop) {
        setState(() => _recipe = before.copyWith(crop: crop));
      }
    }
  }

  void _endPan() {
    final before = _gestureStart;
    if (before == null) return;
    if (_draggingCrop) {
      _draggingCrop = false;
      if (MediaQuery.disableAnimationsOf(context)) {
        _gridOpacity.value = 0;
      } else {
        _gridOpacity.animateTo(0, curve: Curves.easeInOut);
      }
    }
    setState(() {
      if (!identical(before, _recipe)) {
        if (_tool == _Tool.crop && before.crop == _recipe.crop) {
          _recipe = before;
        } else {
          _undo.add(before);
          _redo.clear();
        }
      }
      _gestureStart = null;
      _panStart = null;
    });
  }

  void _cancelPan() {
    if (_draggingCrop) {
      _draggingCrop = false;
      _gridOpacity.value = 0;
    }
    setState(() {
      if (_gestureStart != null) _recipe = _gestureStart!;
      _gestureStart = null;
      _panStart = null;
    });
  }

  Future<void> _addText({EditLabel? existing}) async {
    setState(() => _tool = _Tool.text);
    final controller = TextEditingController(text: existing?.text ?? '');
    final text = await showPickerDialog<String>(
      context: context,
      routes: _dialogs,
      builder: (context) => Theme(
          data: MediaStyle.theme,
          child: AlertDialog(
            title: Text(existing == null ? '添加文字' : '修改文字'),
            content: TextField(
                key: const Key('editor-text-input'),
                controller: controller,
                autofocus: true,
                maxLength: 100,
                maxLines: 3,
                decoration: const InputDecoration(hintText: '写点什么')),
            actions: [
              TextButton(
                  onPressed: () => Navigator.pop(context),
                  child: const Text('取消')),
              TextButton(
                  onPressed: () =>
                      Navigator.pop(context, controller.text.trim()),
                  child: Text(existing == null ? '添加' : '确定')),
            ],
          )),
    );
    // The dialog's closing animation may still reference its controller.
    Future<void>.delayed(const Duration(milliseconds: 250), controller.dispose);
    if (!mounted || text == null || text.isEmpty) return;
    final label = EditLabel(
        id: existing?.id ??
            '${DateTime.now().microsecondsSinceEpoch}_${_labelSequence++}',
        text: text,
        center: existing?.center ?? _recipe.crop.center,
        color: existing?.color ?? _color,
        size: existing?.size ?? _textSize,
        quarterTurns: existing?.quarterTurns ?? 0,
        mirrored: existing?.mirrored ?? false);
    _selectedLabel = label.id;
    _commit(_recipe.copyWith(labels: [
      ..._recipe.labels.where((e) => e.id != label.id),
      label,
    ]));
  }

  EditLabel? get _activeLabel {
    for (final label in _recipe.labels) {
      if (label.id == _selectedLabel) return label;
    }
    return null;
  }

  void _changeLabel({Color? color, double? size}) {
    final label = _activeLabel;
    if (label == null) return;
    _commit(_recipe.copyWith(
        labels: _recipe.labels
            .map((item) => item.id != label.id
                ? item
                : EditLabel(
                    id: item.id,
                    text: item.text,
                    center: item.center,
                    color: color ?? item.color,
                    size: size ?? item.size,
                    quarterTurns: item.quarterTurns,
                    mirrored: item.mirrored))
            .toList()));
  }

  Widget _canvas(double centerY) =>
      LayoutBuilder(builder: (context, constraints) {
        final source = _rotatedSize;
        final cropping = _tool == _Tool.crop;
        final visible =
            cropping ? const Rect.fromLTWH(0, 0, 1, 1) : _recipe.crop;
        final gutter = cropping
            ? math.min(24.0, constraints.biggest.shortestSide / 6)
            : 0.0;
        // The wall image fills the available width. Keep the touch gutter in
        // any letterboxing so handles can still be grabbed from outside.
        final margin = _photoWall ? 0.0 : gutter;
        final scale = math.min(
            (constraints.maxWidth - 2 * margin) /
                (source.width * visible.width),
            (constraints.maxHeight - 2 * margin) /
                (source.height * visible.height));
        final size = Size(source.width * scale, source.height * scale);
        final crop = Rect.fromLTRB(
            visible.left * size.width,
            visible.top * size.height,
            visible.right * size.width,
            visible.bottom * size.height);
        final top = (centerY - crop.height / 2)
            .clamp(margin,
                math.max(margin, constraints.maxHeight - margin - crop.height))
            .toDouble();
        final inset = Offset(gutter, gutter);
        Offset imagePoint(Offset local) =>
            _normalized(local - inset + crop.topLeft, size);
        final photoRect = Rect.fromLTWH((constraints.maxWidth - crop.width) / 2,
            top, crop.width, crop.height);
        return Stack(children: [
          Positioned.fromRect(
            rect: photoRect.inflate(gutter),
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              dragStartBehavior:
                  cropping ? DragStartBehavior.down : DragStartBehavior.start,
              onPanStart: _tool == null
                  ? null
                  : (event) => _startPan(imagePoint(event.localPosition), size),
              onPanUpdate: _tool == null
                  ? null
                  : (event) {
                      if (event.delta != Offset.zero) {
                        _updatePan(imagePoint(event.localPosition));
                      }
                    },
              onPanEnd: _tool == null ? null : (_) => _endPan(),
              onPanCancel: _tool == null ? null : _cancelPan,
              onTapUp: _tool != _Tool.text && _tool != _Tool.draw
                  ? null
                  : (event) {
                      final point = imagePoint(event.localPosition);
                      if (_tool == _Tool.text) {
                        setState(
                            () => _selectedLabel = _nearestLabel(point, size));
                      } else {
                        _commit(_recipe.copyWith(strokes: [
                          ..._recipe.strokes,
                          EditStroke(
                              points: [point], color: _color, width: _brush),
                        ]));
                      }
                    },
              child: Listener(
                  // An accepted pan can report onPanEnd for a platform cancel.
                  // Restore the crop before the recognizer finalizes that drag.
                  behavior: HitTestBehavior.opaque,
                  onPointerCancel: !cropping
                      ? null
                      : (_) {
                          if (_gestureStart != null) _cancelPan();
                        },
                  child: Stack(fit: StackFit.expand, children: [
                    Padding(
                      padding: EdgeInsets.all(gutter),
                      child: RepaintBoundary(
                        child: CustomPaint(
                          key: const Key('editor-canvas'),
                          painter: _EditorPainter(_image!,
                              cropping ? _gestureStart ?? _recipe : _recipe,
                              imageSize: size,
                              origin: crop.topLeft,
                              selectedLabel:
                                  _tool == _Tool.text ? _activeLabel : null),
                        ),
                      ),
                    ),
                    if (cropping)
                      IgnorePointer(
                          child: CustomPaint(
                              painter: _CropFramePainter(
                                  imageRect: inset & size,
                                  selection: _recipe.crop,
                                  photoWall: _photoWall,
                                  gridOpacity: _gridOpacity))),
                  ])),
            ),
          ),
        ]);
      });

  Widget _toolOptions() => Column(mainAxisSize: MainAxisSize.min, children: [
        if (_tool == _Tool.crop)
          Wrap(alignment: WrapAlignment.center, children: [
            for (final ratio in PhotoCropRatio.values)
              Semantics(
                selected: _recipe.cropRatio == ratio,
                child: TextButton(
                    style: _recipe.cropRatio == ratio
                        ? TextButton.styleFrom(
                            backgroundColor:
                                MediaStyle.accent.withValues(alpha: .18))
                        : null,
                    onPressed: () => _commit(_presetCrop(_recipe, ratio)),
                    child: Text(ratio.label)),
              ),
            TextButton(
                key: const Key('editor-reset'),
                onPressed: _recipe.isIdentity
                    ? null
                    : () => _commit(PhotoEditRecipe(
                        cropRatio: _recipe.cropRatio == null
                            ? null
                            : PhotoCropRatio.original)),
                child: const Text('还原')),
          ])
        else ...[
          Wrap(alignment: WrapAlignment.center, children: [
            for (final entry in <String, Color>{
              '白色': Colors.white,
              '黑色': Colors.black,
              '红色': Colors.red,
              '黄色': Colors.yellow,
              '绿色': Colors.green,
              '蓝色': Colors.blue
            }.entries)
              Semantics(
                  label: entry.key,
                  button: true,
                  selected: _color == entry.value,
                  child: InkWell(
                      onTap: () {
                        setState(() => _color = entry.value);
                        if (_tool == _Tool.text) {
                          _changeLabel(color: entry.value);
                        }
                      },
                      child: SizedBox(
                          width: 48,
                          height: 48,
                          child: Center(
                              child: Container(
                                  width: 24,
                                  height: 24,
                                  decoration: BoxDecoration(
                                      color: entry.value,
                                      shape: BoxShape.circle,
                                      border: Border.all(
                                          color: _color == entry.value
                                              ? Colors.white
                                              : Colors.grey,
                                          width: _color == entry.value
                                              ? 3
                                              : 1))))))),
          ]),
          Row(children: [
            const SizedBox(width: 20),
            Text(_tool == _Tool.draw ? '粗细' : '字号'),
            Expanded(
                child: Slider(
              label: _tool == _Tool.draw ? '画笔粗细' : '文字大小',
              min: _tool == _Tool.draw ? .004 : .03,
              max: _tool == _Tool.draw ? .045 : .18,
              value: _tool == _Tool.draw
                  ? _brush
                  : (_slidingTextSize ?? _activeLabel?.size ?? _textSize)
                      .clamp(.03, .18),
              onChanged: (value) => setState(() {
                if (_tool == _Tool.draw) {
                  _brush = value;
                } else {
                  _textSize = value;
                  _slidingTextSize = value;
                }
              }),
              onChangeEnd: (value) {
                if (_tool == _Tool.text) {
                  _changeLabel(size: value);
                  setState(() => _slidingTextSize = null);
                }
              },
            )),
            if (_tool == _Tool.text)
              IconButton(
                  tooltip: '添加文字',
                  onPressed: () => _addText(),
                  icon: const Icon(Icons.add)),
            if (_tool == _Tool.text && _activeLabel != null) ...[
              IconButton(
                  tooltip: '修改文字',
                  onPressed: () => _addText(existing: _activeLabel),
                  icon: const Icon(Icons.edit)),
              IconButton(
                  tooltip: '删除文字',
                  onPressed: () {
                    _commit(_recipe.copyWith(
                        labels: _recipe.labels
                            .where((e) => e.id != _selectedLabel)
                            .toList()));
                    setState(() => _selectedLabel = null);
                  },
                  icon: const Icon(Icons.delete_outline)),
            ],
          ]),
        ],
      ]);

  void _toggleTool(_Tool next) {
    if (_tool == _Tool.crop) _gridOpacity.value = 0;
    if (_tool == next) {
      setState(() => _tool = _photoWall ? _Tool.crop : null);
    } else if (next == _Tool.text && _recipe.labels.isEmpty) {
      _addText();
    } else {
      setState(() => _tool = next);
    }
  }

  Widget _toolButton(
          String label, IconData icon, String key, VoidCallback action,
          {bool? selected}) =>
      Semantics(
        selected: selected,
        child: IconButton(
          key: Key(key),
          tooltip: label,
          onPressed: action,
          color: selected == true ? MediaStyle.accent : Colors.white,
          icon: Icon(icon, size: 26),
        ),
      );

  Widget _toolRow() => Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10),
        child: SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            if (widget.bridge.options.allowDoodle)
              _toolButton('涂鸦', Icons.edit, 'editor-draw',
                  () => _toggleTool(_Tool.draw),
                  selected: _tool == _Tool.draw),
            if (widget.bridge.options.allowText)
              _toolButton('文字', Icons.text_fields, 'editor-text',
                  () => _toggleTool(_Tool.text),
                  selected: _tool == _Tool.text),
            _toolButton(
                '裁剪', Icons.crop, 'editor-crop', () => _toggleTool(_Tool.crop),
                selected: _tool == _Tool.crop),
            _toolButton('镜像', Icons.flip, 'editor-mirror',
                () => _commit(_recipe.flipHorizontal()),
                selected: _recipe.mirrored),
            _toolButton('旋转', Icons.rotate_right, 'editor-rotate', _rotate),
          ]),
        ),
      );

  Widget _wallTools() {
    final options = widget.bridge.options;
    final annotations = options.allowDoodle || options.allowText;
    final extraTools = annotations
        ? Wrap(alignment: WrapAlignment.center, children: [
            if (_tool != _Tool.crop)
              _toolButton('裁剪', Icons.crop, 'editor-crop',
                  () => _toggleTool(_Tool.crop)),
            if (options.allowDoodle)
              _toolButton('涂鸦', Icons.edit, 'editor-draw',
                  () => _toggleTool(_Tool.draw),
                  selected: _tool == _Tool.draw),
            if (options.allowText)
              _toolButton('文字', Icons.text_fields, 'editor-text',
                  () => _toggleTool(_Tool.text),
                  selected: _tool == _Tool.text),
            if (_tool != _Tool.crop) ...[
              IconButton(
                  key: const Key('editor-undo'),
                  tooltip: '撤销',
                  onPressed: _undo.isEmpty ? null : _undoEdit,
                  icon: const Icon(Icons.undo)),
              IconButton(
                  key: const Key('editor-redo'),
                  tooltip: '重做',
                  onPressed: _redo.isEmpty ? null : _redoEdit,
                  icon: const Icon(Icons.redo)),
            ],
          ])
        : null;
    if (_tool != _Tool.crop) {
      return Column(mainAxisSize: MainAxisSize.min, children: [
        _toolOptions(),
        if (extraTools != null) extraTools,
      ]);
    }
    return PhotoWallCropControls(
      selectedRatio: _recipe.cropRatio,
      onRatio: (ratio) {
        if (_recipe.cropRatio != ratio) _commit(_presetCrop(_recipe, ratio));
      },
      mirrored: _recipe.mirrored,
      onMirror: () => _commit(_recipe.flipHorizontal()),
      onRotateLeft: _rotate,
      onUndo: _undo.isEmpty ? null : _undoEdit,
      extraTools: extraTools,
    );
  }

  Widget _topBar(double height) => Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8),
        child: SizedBox(
          height: height,
          child: Row(children: [
            TextButton(
                key: const Key('editor-cancel'),
                onPressed: _saving ? null : _cancel,
                style: TextButton.styleFrom(
                    foregroundColor: Colors.white,
                    textStyle: const TextStyle(fontSize: 16),
                    padding: const EdgeInsets.symmetric(horizontal: 8)),
                child: const Text('取消')),
            const Spacer(),
            if (_photoWall)
              TextButton(
                  key: const Key('editor-apply'),
                  style: TextButton.styleFrom(
                      foregroundColor: Colors.white,
                      textStyle: const TextStyle(fontSize: 16)),
                  onPressed: _canApply ? _apply : null,
                  child: _saving
                      ? const SizedBox.square(
                          dimension: 16,
                          child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: Colors.white,
                              semanticsLabel: '正在保存'))
                      : const Text('确认'))
            else ...[
              IconButton(
                  key: const Key('editor-undo'),
                  tooltip: '撤销',
                  color: Colors.white,
                  disabledColor: Colors.white54,
                  onPressed: _saving || _undo.isEmpty || _gestureStart != null
                      ? null
                      : _undoEdit,
                  icon: const Icon(Icons.undo)),
              IconButton(
                  key: const Key('editor-redo'),
                  tooltip: '重做',
                  color: Colors.white,
                  disabledColor: Colors.white54,
                  onPressed: _saving || _redo.isEmpty || _gestureStart != null
                      ? null
                      : _redoEdit,
                  icon: const Icon(Icons.redo)),
            ],
          ]),
        ),
      );

  Widget _applyButton() => Align(
        alignment: Alignment.centerRight,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
          child: TextButton(
            key: const Key('editor-apply'),
            onPressed: _canApply ? _apply : null,
            style: TextButton.styleFrom(
              foregroundColor: MediaStyle.onAccent,
              minimumSize: const Size(51, 32),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
              tapTargetSize: MaterialTapTargetSize.padded,
              textStyle:
                  const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
              shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(6)),
            ).copyWith(
                backgroundColor: WidgetStateProperty.resolveWith((states) =>
                    states.contains(WidgetState.disabled) && !_saving
                        ? Colors.white24
                        : MediaStyle.accent)),
            child: _saving
                ? const SizedBox.square(
                    dimension: 16,
                    child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: MediaStyle.onAccent,
                        semanticsLabel: '正在保存'))
                : const Text('完成'),
          ),
        ),
      );

  bool get _canApply =>
      !_loading && !_saving && _image != null && _gestureStart == null;

  Widget _workspace(double centerY) => LayoutBuilder(builder: (context, space) {
        return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (_error != null)
                ConstrainedBox(
                  constraints: BoxConstraints(maxHeight: space.maxHeight * .4),
                  child: SingleChildScrollView(
                      child: Semantics(
                    liveRegion: true,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 16, vertical: 4),
                      child: Text(_error!,
                          style: const TextStyle(color: MediaStyle.warning)),
                    ),
                  )),
                ),
              Expanded(
                  child: _loading
                      ? const Center(child: CircularProgressIndicator())
                      : _image == null
                          ? Center(
                              child: TextButton(
                                  onPressed: _load,
                                  child: const Text('重试读取原图')))
                          : AbsorbPointer(
                              absorbing: _saving, child: _canvas(centerY))),
              if (_image != null && _tool != null)
                ConstrainedBox(
                  constraints: BoxConstraints(maxHeight: space.maxHeight * .48),
                  child: AbsorbPointer(
                    absorbing: _saving || _gestureStart != null,
                    child: SingleChildScrollView(
                        child: _photoWall ? _wallTools() : _toolOptions()),
                  ),
                ),
            ]);
      });

  @override
  Widget build(BuildContext context) {
    if (_camera || _config != null) return _configuredEditor(context);
    final padding = MediaQuery.paddingOf(context);
    final headerHeight =
        math.max(48.0, MediaQuery.textScalerOf(context).scale(16) * 1.5 + 12);
    return Theme(
      data: MediaStyle.theme,
      child: AnnotatedRegion<SystemUiOverlayStyle>(
        value: SystemUiOverlayStyle.light,
        child: PopScope<PhotoEditResult>(
          canPop: !_saving,
          child: Scaffold(
            backgroundColor: Colors.black,
            resizeToAvoidBottomInset: false,
            body: SafeArea(
              child: LayoutBuilder(builder: (context, bounds) {
                // Keep a landscape photograph on the screen centre, even though
                // the controls below it occupy more space than those above it.
                final centerY =
                    (bounds.maxHeight + padding.bottom - padding.top) / 2 -
                        headerHeight;
                return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      _topBar(headerHeight),
                      Expanded(child: _workspace(centerY)),
                      if (!_photoWall) ...[
                        if (_image != null)
                          Align(
                            alignment: Alignment.centerLeft,
                            child: AbsorbPointer(
                                absorbing: _saving || _gestureStart != null,
                                child: _toolRow()),
                          ),
                        const Divider(
                            height: 1, thickness: .5, color: Colors.white24),
                        _applyButton(),
                      ],
                    ]);
              }),
            ),
          ),
        ),
      ),
    );
  }
}

class _EditorPainter extends CustomPainter {
  _EditorPainter(this.image, this.recipe,
      {required this.imageSize, required this.origin, this.selectedLabel});
  final ui.Image image;
  final PhotoEditRecipe recipe;
  final Size imageSize;
  final Offset origin;
  final EditLabel? selectedLabel;

  @override
  void paint(Canvas canvas, Size viewport) {
    final size = imageSize;
    canvas.save();
    canvas.clipRect(Offset.zero & viewport);
    canvas.translate(-origin.dx, -origin.dy);
    paintPhotoEdit(canvas, size, image, recipe);
    if (selectedLabel != null) {
      final label = selectedLabel!;
      canvas.drawCircle(
          Offset(label.center.dx * size.width, label.center.dy * size.height),
          size.shortestSide * label.size * .75 + 6,
          Paint()
            ..color = MediaStyle.accent
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1.5);
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _EditorPainter old) =>
      old.image != image ||
      old.recipe != recipe ||
      old.imageSize != imageSize ||
      old.origin != origin ||
      old.selectedLabel != selectedLabel;
}

/// The overlay owns the space around the image so the outside handles and
/// their dark keylines are fully visible even when the crop is the full image.
class _CropFramePainter extends CustomPainter {
  _CropFramePainter(
      {required this.imageRect,
      required this.selection,
      required this.photoWall,
      required this.gridOpacity})
      : super(repaint: gridOpacity);
  final Rect imageRect;
  final Rect selection;
  final bool photoWall;
  final Animation<double> gridOpacity;

  @override
  void paint(Canvas canvas, Size size) {
    if (imageRect.isEmpty) return;
    final crop = Rect.fromLTRB(
      imageRect.left + selection.left * imageRect.width,
      imageRect.top + selection.top * imageRect.height,
      imageRect.left + selection.right * imageRect.width,
      imageRect.top + selection.bottom * imageRect.height,
    );
    final shade = Path()
      ..fillType = PathFillType.evenOdd
      ..addRect(imageRect)
      ..addRect(crop);
    canvas.drawPath(shade,
        Paint()..color = photoWall ? const Color(0x99000000) : Colors.black54);

    final strength = gridOpacity.value;
    if (strength > 0) {
      final thirds = Path();
      for (var i = 1; i < 3; i++) {
        final x = crop.left + crop.width * i / 3;
        final y = crop.top + crop.height * i / 3;
        thirds
          ..moveTo(x, crop.top)
          ..lineTo(x, crop.bottom)
          ..moveTo(crop.left, y)
          ..lineTo(crop.right, y);
      }
      final pen = Paint()..style = PaintingStyle.stroke;
      canvas.drawPath(
          thirds,
          pen
            ..strokeWidth = 1.5
            ..color = Colors.black.withValues(alpha: .50 * strength));
      canvas.drawPath(
          thirds,
          pen
            ..strokeWidth = .7
            ..color = Colors.white.withValues(alpha: .92 * strength));
    }

    final pen = Paint()..style = PaintingStyle.stroke;
    if (!photoWall) {
      canvas.drawRect(
          crop,
          pen
            ..strokeWidth = 2.5
            ..color = Colors.black87);
    }
    final frameColor = photoWall ? Colors.white70 : Colors.white;
    canvas.drawRect(
        photoWall ? crop.deflate(.5) : crop,
        pen
          ..strokeWidth = 1
          ..color = frameColor);
    final outer =
        photoWall ? crop.inflate(3).intersect(imageRect) : crop.inflate(3);
    final handleLength = photoWall ? 20.0 : 16.0;
    final armX = math.min(handleLength, outer.width / 4);
    final armY = math.min(handleLength, outer.height / 4);
    final midX = photoWall ? math.min(24.0, outer.width / 4) : armX;
    final midY = photoWall ? math.min(24.0, outer.height / 4) : armY;
    final depth = math.min(4.0, outer.shortestSide / 4);
    final handles = Path();
    for (final y in [outer.top, outer.bottom - depth]) {
      handles
        ..addRect(Rect.fromLTWH(outer.left, y, armX, depth))
        ..addRect(Rect.fromLTWH(outer.center.dx - midX / 2, y, midX, depth))
        ..addRect(Rect.fromLTWH(outer.right - armX, y, armX, depth));
    }
    for (final x in [outer.left, outer.right - depth]) {
      handles
        ..addRect(Rect.fromLTWH(x, outer.top, depth, armY))
        ..addRect(Rect.fromLTWH(x, outer.center.dy - midY / 2, depth, midY))
        ..addRect(Rect.fromLTWH(x, outer.bottom - armY, depth, armY));
    }
    if (!photoWall) {
      canvas.drawPath(
          handles,
          pen
            ..strokeWidth = 1.5
            ..color = Colors.black87);
    }
    canvas.drawPath(handles, Paint()..color = frameColor);
  }

  @override
  bool shouldRepaint(covariant _CropFramePainter old) =>
      old.photoWall != photoWall ||
      old.imageRect != imageRect ||
      old.selection != selection ||
      old.gridOpacity != gridOpacity;
}
