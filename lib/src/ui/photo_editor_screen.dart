import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../media/media_asset.dart';
import '../media/media_bridge.dart';
import '../media/photo_edit.dart';
import '../media/photo_editor_service.dart';
import 'media_style.dart';

enum _Tool { crop, draw, text }

class PhotoEditorScreen extends StatefulWidget {
  const PhotoEditorScreen({
    super.key,
    required this.bridge,
    required this.selected,
    required this.original,
    this.initialEdit,
  });

  final MediaBridge bridge;
  final SelectedAsset selected;
  final MediaAsset original;
  final PhotoEditResult? initialEdit;

  @override
  State<PhotoEditorScreen> createState() => _PhotoEditorScreenState();
}

class _PhotoEditorScreenState extends State<PhotoEditorScreen> {
  final _service = PhotoEditorService();
  late final _initial = widget.initialEdit?.recipe ?? PhotoEditRecipe();
  late PhotoEditRecipe _recipe = _initial;
  final _undo = <PhotoEditRecipe>[];
  final _redo = <PhotoEditRecipe>[];
  ui.Image? _image;
  String? _error;
  bool _loading = true;
  bool _saving = false;
  bool _allowPop = false;
  bool _askingToLeave = false;
  _Tool? _tool;
  Color _color = Colors.red;
  double _brush = .012;
  double _textSize = .075;
  double? _slidingTextSize;
  String? _selectedLabel;
  PhotoEditRecipe? _gestureStart;
  Offset? _panStart;
  int _cropHandle = 4;
  int _labelSequence = 0;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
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
      });
    } catch (error) {
      if (mounted) {
        setState(() => _error = '无法打开原始图片：${describeMediaError(error)}');
      }
    } finally {
      if (mounted) setState(() => _loading = false);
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

  Future<void> _cancel() async {
    if (_saving || _askingToLeave) return;
    _askingToLeave = true;
    final changed = !identical(_recipe, _initial);
    final discard = !changed ||
        await showDialog<bool>(
              context: context,
              builder: (context) => Theme(
                  data: MediaStyle.theme,
                  child: AlertDialog(
                    title: const Text('放弃本次修改？'),
                    content: const Text('照片会保留进入编辑器前的版本。'),
                    actions: [
                      TextButton(
                          onPressed: () => Navigator.pop(context, false),
                          child: const Text('继续编辑')),
                      TextButton(
                          onPressed: () => Navigator.pop(context, true),
                          child: const Text('放弃修改')),
                    ],
                  )),
            ) ==
            true;
    _askingToLeave = false;
    if (!mounted || !discard) return;
    setState(() => _allowPop = true);
    await WidgetsBinding.instance.endOfFrame;
    if (mounted) Navigator.pop(context);
  }

  Future<void> _apply() async {
    if (_saving || _image == null || _gestureStart != null) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final result = await _service.render(
          asset: widget.original,
          recipe: _recipe,
          directory: await widget.bridge.editDirectory());
      if (!mounted) return;
      setState(() => _allowPop = true);
      await WidgetsBinding.instance.endOfFrame;
      if (mounted) Navigator.pop(context, result);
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

  void _setAspect(double? ratio) {
    final imageRatio = _rotatedSize.aspectRatio;
    final normalizedRatio = (ratio ?? imageRatio) / imageRatio;
    final width = math.min(1.0, normalizedRatio);
    final height = math.min(1.0, 1 / normalizedRatio);
    _commit(_recipe.copyWith(
        crop: Rect.fromCenter(
            center: const Offset(.5, .5), width: width, height: height)));
  }

  Offset _normalized(Offset point, Size size) => Offset(
      (point.dx / size.width).clamp(0.0, 1.0),
      (point.dy / size.height).clamp(0.0, 1.0));

  void _startPan(Offset point, Size size) {
    setState(() {
      _panStart = point;
      _gestureStart = _recipe;
    });
    if (_tool == _Tool.crop) {
      final crop = _recipe.crop;
      final corners = [
        crop.topLeft,
        crop.topRight,
        crop.bottomRight,
        crop.bottomLeft
      ];
      _cropHandle = 4;
      double closest = 36;
      for (var i = 0; i < corners.length; i++) {
        final delta = point - corners[i];
        final distance =
            Offset(delta.dx * size.width, delta.dy * size.height).distance;
        if (distance < closest) {
          closest = distance;
          _cropHandle = i;
        }
      }
    } else if (_tool == _Tool.draw) {
      setState(() => _recipe = _recipe.copyWith(strokes: [
            ..._recipe.strokes,
            EditStroke(points: [point], color: _color, width: _brush),
          ]));
    } else {
      _selectedLabel = _nearestLabel(point, size);
      if (_selectedLabel == null) _gestureStart = null;
      setState(() {});
    }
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
      var crop = before.crop;
      if (_cropHandle == 4) {
        final delta = point - _panStart!;
        crop = crop.shift(Offset(delta.dx.clamp(-crop.left, 1 - crop.right),
            delta.dy.clamp(-crop.top, 1 - crop.bottom)));
      } else {
        final minWidth = math.min(.06, crop.width);
        final minHeight = math.min(.06, crop.height);
        final left = _cropHandle == 0 || _cropHandle == 3
            ? point.dx.clamp(0.0, crop.right - minWidth)
            : crop.left;
        final right = _cropHandle == 1 || _cropHandle == 2
            ? point.dx.clamp(crop.left + minWidth, 1.0)
            : crop.right;
        final top = _cropHandle == 0 || _cropHandle == 1
            ? point.dy.clamp(0.0, crop.bottom - minHeight)
            : crop.top;
        final bottom = _cropHandle == 2 || _cropHandle == 3
            ? point.dy.clamp(crop.top + minHeight, 1.0)
            : crop.bottom;
        crop = Rect.fromLTRB(left, top, right, bottom);
      }
      setState(() => _recipe = before.copyWith(crop: crop));
    }
  }

  void _endPan() {
    final before = _gestureStart;
    setState(() {
      if (before != null && !identical(before, _recipe)) {
        _undo.add(before);
        _redo.clear();
      }
      _gestureStart = null;
      _panStart = null;
    });
  }

  void _cancelPan() {
    setState(() {
      if (_gestureStart != null) _recipe = _gestureStart!;
      _gestureStart = null;
      _panStart = null;
    });
  }

  Future<void> _addText({EditLabel? existing}) async {
    setState(() => _tool = _Tool.text);
    final controller = TextEditingController(text: existing?.text ?? '');
    final text = await showDialog<String>(
      context: context,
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
        final visible = _tool == _Tool.crop
            ? const Rect.fromLTWH(0, 0, 1, 1)
            : _recipe.crop;
        final scale = math.min(
            constraints.maxWidth / (source.width * visible.width),
            constraints.maxHeight / (source.height * visible.height));
        final size = Size(source.width * scale, source.height * scale);
        final crop = Rect.fromLTRB(
            visible.left * size.width,
            visible.top * size.height,
            visible.right * size.width,
            visible.bottom * size.height);
        final top = (centerY - crop.height / 2)
            .clamp(0.0, math.max(0.0, constraints.maxHeight - crop.height))
            .toDouble();
        Offset imagePoint(Offset local) =>
            _normalized(local + crop.topLeft, size);
        return Stack(children: [
          Positioned(
            left: (constraints.maxWidth - crop.width) / 2,
            top: top,
            width: crop.width,
            height: crop.height,
            child: GestureDetector(
              key: const Key('editor-canvas'),
              behavior: HitTestBehavior.opaque,
              onPanStart: _tool == null
                  ? null
                  : (event) => _startPan(imagePoint(event.localPosition), size),
              onPanUpdate: _tool == null
                  ? null
                  : (event) => _updatePan(imagePoint(event.localPosition)),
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
              child: CustomPaint(
                  painter: _EditorPainter(_image!, _recipe,
                      imageSize: size,
                      origin: crop.topLeft,
                      showHandles: _tool == _Tool.crop,
                      selectedLabel:
                          _tool == _Tool.text ? _activeLabel : null)),
            ),
          ),
        ]);
      });

  Widget _toolOptions() => Column(mainAxisSize: MainAxisSize.min, children: [
        if (_tool == _Tool.crop)
          Wrap(alignment: WrapAlignment.center, children: [
            for (final entry in <String, double?>{
              '原比例': null,
              '1:1': 1,
              '4:3': 4 / 3,
              '3:4': 3 / 4,
              '16:9': 16 / 9
            }.entries)
              TextButton(
                  onPressed: () => _setAspect(entry.value),
                  child: Text(entry.key)),
            TextButton(
                key: const Key('editor-reset'),
                onPressed: _recipe.isIdentity
                    ? null
                    : () => _commit(PhotoEditRecipe()),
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
    if (_tool == next) {
      setState(() => _tool = null);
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
          color: selected == true ? MediaGridCheck.selectedColor : Colors.white,
          icon: Icon(icon, size: 26),
        ),
      );

  Widget _toolRow() => Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10),
        child: SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            _toolButton(
                '涂鸦', Icons.edit, 'editor-draw', () => _toggleTool(_Tool.draw),
                selected: _tool == _Tool.draw),
            _toolButton('文字', Icons.text_fields, 'editor-text',
                () => _toggleTool(_Tool.text),
                selected: _tool == _Tool.text),
            _toolButton(
                '裁剪', Icons.crop, 'editor-crop', () => _toggleTool(_Tool.crop),
                selected: _tool == _Tool.crop),
            _toolButton('镜像', Icons.flip, 'editor-mirror',
                () => _commit(_recipe.flipHorizontal()),
                selected: _recipe.mirrored),
            _toolButton('旋转', Icons.rotate_right, 'editor-rotate',
                () => _commit(_recipe.rotateClockwise())),
          ]),
        ),
      );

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
          ]),
        ),
      );

  Widget _applyButton() => Align(
        alignment: Alignment.centerRight,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
          child: TextButton(
            key: const Key('editor-apply'),
            onPressed:
                _loading || _saving || _image == null || _gestureStart != null
                    ? null
                    : _apply,
            style: TextButton.styleFrom(
              foregroundColor: Colors.white,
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
                        : MediaGridCheck.selectedColor)),
            child: _saving
                ? const SizedBox.square(
                    dimension: 16,
                    child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: Colors.white,
                        semanticsLabel: '正在保存'))
                : const Text('完成'),
          ),
        ),
      );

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
                    child: SingleChildScrollView(child: _toolOptions()),
                  ),
                ),
            ]);
      });

  @override
  Widget build(BuildContext context) {
    final padding = MediaQuery.paddingOf(context);
    final headerHeight =
        math.max(48.0, MediaQuery.textScalerOf(context).scale(16) * 1.5 + 12);
    return Theme(
      data: MediaStyle.theme,
      child: AnnotatedRegion<SystemUiOverlayStyle>(
        value: SystemUiOverlayStyle.light,
        child: PopScope(
          canPop: _allowPop,
          onPopInvokedWithResult: (didPop, result) {
            if (!didPop) _cancel();
          },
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
      {required this.imageSize,
      required this.origin,
      required this.showHandles,
      this.selectedLabel});
  final ui.Image image;
  final PhotoEditRecipe recipe;
  final Size imageSize;
  final Offset origin;
  final bool showHandles;
  final EditLabel? selectedLabel;

  @override
  void paint(Canvas canvas, Size viewport) {
    final size = imageSize;
    canvas.save();
    canvas.clipRect(Offset.zero & viewport);
    canvas.translate(-origin.dx, -origin.dy);
    paintPhotoEdit(canvas, size, image, recipe);
    final crop = Rect.fromLTRB(
        recipe.crop.left * size.width,
        recipe.crop.top * size.height,
        recipe.crop.right * size.width,
        recipe.crop.bottom * size.height);
    if (showHandles) {
      final shade = Path()
        ..fillType = PathFillType.evenOdd
        ..addRect(Offset.zero & size)
        ..addRect(crop);
      canvas.drawPath(shade, Paint()..color = Colors.black54);
      canvas.drawRect(
          crop,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1.5
            ..color = Colors.white);
      final grid = Paint()
        ..color = Colors.white38
        ..strokeWidth = .7;
      for (var i = 1; i < 3; i++) {
        final x = crop.left + crop.width * i / 3;
        final y = crop.top + crop.height * i / 3;
        canvas.drawLine(Offset(x, crop.top), Offset(x, crop.bottom), grid);
        canvas.drawLine(Offset(crop.left, y), Offset(crop.right, y), grid);
      }
      for (final point in [
        crop.topLeft,
        crop.topRight,
        crop.bottomLeft,
        crop.bottomRight
      ]) {
        canvas.drawCircle(point, 6, Paint()..color = Colors.white);
      }
    }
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
  bool shouldRepaint(covariant _EditorPainter oldDelegate) => true;
}
