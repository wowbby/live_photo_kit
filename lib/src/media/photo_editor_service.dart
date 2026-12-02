import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:crypto/crypto.dart';
import 'package:flutter/painting.dart';

import 'edit_draft_store.dart';
import 'media_asset.dart';
import 'photo_edit.dart';

class PhotoEditException implements Exception {
  const PhotoEditException(this.message);
  final String message;
  @override
  String toString() => message;
}

class PhotoEditorService {
  static const _maximumSide = 4096;
  static const _maximumSourceBytes = 1024 * 1024 * 1024;

  /// Uses original resource descriptions, never a picker thumbnail or stillPath fallback.
  String sourcePath(MediaAsset asset) => _sourceResource(asset).path;

  MediaResource _sourceResource(MediaAsset asset) {
    final originals = asset.resources
        .where(
          (resource) =>
              resource.isOriginal &&
              resource.path.isNotEmpty &&
              resource.mimeType.startsWith('image/') &&
              !const {
                'thumbnail',
                'previewImage',
                'previewStill',
                'editedStill'
              }.contains(resource.role),
        )
        .toList();
    for (final role in const [
      'originalPhoto',
      'stillImage',
      'originalContainer'
    ]) {
      for (final resource in originals) {
        if (resource.role == role) return resource;
      }
    }
    if (originals.isNotEmpty) return originals.first;
    throw const PhotoEditException('没有可用于编辑的原始图片资源，请重新读取照片。');
  }

  Future<File> _sourceFile(MediaAsset asset) async {
    final resource = _sourceResource(asset);
    final file = File(resource.path);
    try {
      final stat = await file.stat();
      if (stat.type != FileSystemEntityType.file ||
          stat.size <= 0 ||
          resource.bytes <= 0 ||
          stat.size != resource.bytes) {
        throw const PhotoEditException('原始图片缺失或字节数已变化，请重新读取照片。');
      }
      if (stat.size > _maximumSourceBytes) {
        throw const PhotoEditException('原始图片超过 1 GiB，暂不支持编辑。');
      }
    } on FileSystemException {
      throw const PhotoEditException('无法读取原始图片，请重新读取照片。');
    }
    return file;
  }

  int _decodeLimit(int maxSide) {
    if (maxSide <= 0) throw const PhotoEditException('图片尺寸上限必须大于零。');
    return math.min(maxSide, _maximumSide);
  }

  /// The caller owns and must dispose the returned image. The codec applies its
  /// supported orientation handling; EXIF is not applied a second time here.
  Future<ui.Image> loadSource(MediaAsset asset, {int maxSide = 2048}) async {
    final limit = _decodeLimit(maxSide);
    return _decode(await _sourceFile(asset), limit);
  }

  Future<ui.Image> _decode(File file, int maxSide) async {
    ui.ImmutableBuffer? buffer;
    ui.ImageDescriptor? descriptor;
    ui.Codec? codec;
    try {
      buffer = await ui.ImmutableBuffer.fromFilePath(file.path);
      descriptor = await ui.ImageDescriptor.encoded(buffer);
      if (descriptor.width <= 0 || descriptor.height <= 0) {
        throw const PhotoEditException('原始图片尺寸无效。');
      }
      final scale = math.min(
          1.0, maxSide / math.max(descriptor.width, descriptor.height));
      codec = await descriptor.instantiateCodec(
        targetWidth: math.max(1, (descriptor.width * scale).round()),
        targetHeight: math.max(1, (descriptor.height * scale).round()),
      );
      final frame = await codec.getNextFrame();
      return frame.image;
    } on PhotoEditException {
      rethrow;
    } catch (_) {
      throw const PhotoEditException('原始图片无法解码，文件可能损坏或当前平台不支持该格式。');
    } finally {
      codec?.dispose();
      descriptor?.dispose();
      buffer?.dispose();
    }
  }

  Future<String> _hash(File file) async =>
      (await sha256.bind(file.openRead()).first).toString();

  /// Renders from the original each time into its own job directory. PNG carries
  /// no original EXIF or Live Photo pairing identifiers. maxSide is capped at 4096.
  Future<PhotoEditResult> render({
    required MediaAsset asset,
    required PhotoEditRecipe recipe,
    required Directory directory,
    int maxSide = 4096,
  }) async {
    final draftWriter = EditDraftStore.retainDirectory(directory);
    Directory? job;
    ui.Image? source;
    ui.Picture? picture;
    ui.Image? rendered;
    var complete = false;
    try {
      _validateRecipe(recipe);
      final limit = _decodeLimit(maxSide);
      final file = await _sourceFile(asset);
      final sourceHash = await _hash(file);
      source = await _decode(file, limit);
      final width = recipe.quarterTurns.isOdd ? source.height : source.width;
      final height = recipe.quarterTurns.isOdd ? source.width : source.height;
      // Cover all intersecting source pixels: floor left/top and ceil right/bottom.
      final left =
          _pixelBoundary(recipe.crop.left * width).floor().clamp(0, width - 1);
      final top =
          _pixelBoundary(recipe.crop.top * height).floor().clamp(0, height - 1);
      final right = _pixelBoundary(recipe.crop.right * width)
          .ceil()
          .clamp(left + 1, width);
      final bottom = _pixelBoundary(recipe.crop.bottom * height)
          .ceil()
          .clamp(top + 1, height);
      final outputWidth = right - left;
      final outputHeight = bottom - top;

      await directory.create(recursive: true);
      job = await directory.createTemp('photo_edit_');
      final recorder = ui.PictureRecorder();
      final canvas = Canvas(recorder);
      canvas.clipRect(
          Rect.fromLTWH(0, 0, outputWidth.toDouble(), outputHeight.toDouble()));
      canvas.translate(-left.toDouble(), -top.toDouble());
      try {
        paintPhotoEdit(
            canvas, Size(width.toDouble(), height.toDouble()), source, recipe);
      } finally {
        picture = recorder.endRecording();
      }
      rendered = await picture.toImage(outputWidth, outputHeight);
      final encoded = await rendered.toByteData(format: ui.ImageByteFormat.png);
      if (encoded == null || encoded.lengthInBytes == 0) {
        throw const PhotoEditException('无法编码编辑后的 PNG 图片。');
      }
      final partial = File('${job.path}/edited.png.partial');
      await partial.writeAsBytes(
          encoded.buffer
              .asUint8List(encoded.offsetInBytes, encoded.lengthInBytes),
          flush: true);
      if (await _hash(file) != sourceHash) {
        throw const PhotoEditException('编辑期间原始图片发生变化，请重新读取后再试。');
      }
      final resultFile = await partial.rename('${job.path}/edited.png');
      final result = PhotoEditResult(
        sourceAssetId: asset.assetId,
        path: resultFile.path,
        width: outputWidth,
        height: outputHeight,
        bytes: await resultFile.length(),
        sourceSha256: sourceHash,
        recipe: recipe,
      );
      complete = true;
      return result;
    } on PhotoEditException {
      rethrow;
    } on FileSystemException {
      throw const PhotoEditException('无法读取原始图片或保存编辑副本，请检查可用空间后重试。');
    } catch (_) {
      throw const PhotoEditException('无法生成编辑副本，请重新读取原始图片后重试。');
    } finally {
      rendered?.dispose();
      picture?.dispose();
      source?.dispose();
      try {
        if (!complete && job != null && await job.exists()) {
          await job.delete(recursive: true);
        }
      } finally {
        await draftWriter?.release();
      }
    }
  }
}

// Snap only floating-point noise from repeated quarter-turns before quantization.
double _pixelBoundary(double value) {
  final nearest = value.roundToDouble();
  return (value - nearest).abs() < 1e-9 ? nearest : value;
}

bool _normalized(Offset point) =>
    point.dx.isFinite &&
    point.dy.isFinite &&
    point.dx >= 0 &&
    point.dx <= 1 &&
    point.dy >= 0 &&
    point.dy <= 1;

void _validateRecipe(PhotoEditRecipe recipe) {
  final crop = recipe.crop;
  if (!_normalized(crop.topLeft) ||
      !_normalized(crop.bottomRight) ||
      crop.width <= 0 ||
      crop.height <= 0) {
    throw const PhotoEditException('裁剪范围无效，请在图片范围内重新选择。');
  }
  for (final stroke in recipe.strokes) {
    if (!stroke.width.isFinite ||
        stroke.width <= 0 ||
        stroke.width > 1 ||
        !stroke.points.every(_normalized)) {
      throw const PhotoEditException('涂画坐标或线宽无效。');
    }
  }
  for (final label in recipe.labels) {
    if (!_normalized(label.center) ||
        !label.size.isFinite ||
        label.size <= 0 ||
        label.size > 1) {
      throw const PhotoEditException('文字坐标或字号无效。');
    }
  }
}

/// Paints the complete rotated image and overlays. It intentionally ignores crop;
/// UI callers clip their view, and the renderer clips the final pixel bounds.
void paintPhotoEdit(
    Canvas canvas, Size size, ui.Image image, PhotoEditRecipe recipe) {
  if (size.isEmpty) return;
  _validateRecipe(recipe);
  final turns = recipe.quarterTurns;
  final odd = turns.isOdd;
  final imageSize = odd ? Size(size.height, size.width) : size;
  canvas.save();
  canvas.translate(size.width / 2, size.height / 2);
  if (recipe.mirrored) canvas.scale(-1, 1);
  canvas.rotate(turns * math.pi / 2);
  canvas.drawImageRect(
    image,
    Rect.fromLTWH(0, 0, image.width.toDouble(), image.height.toDouble()),
    Rect.fromCenter(
        center: Offset.zero, width: imageSize.width, height: imageSize.height),
    Paint()..filterQuality = FilterQuality.low,
  );
  canvas.restore();

  final shorter = math.min(size.width, size.height);
  for (final stroke in recipe.strokes) {
    if (stroke.points.isEmpty) continue;
    final paint = Paint()
      ..color = stroke.color
      ..strokeWidth = stroke.width * shorter
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..style = PaintingStyle.stroke;
    Offset position(Offset p) => Offset(p.dx * size.width, p.dy * size.height);
    if (stroke.points.length == 1) {
      canvas.drawCircle(position(stroke.points.single), paint.strokeWidth / 2,
          Paint()..color = stroke.color);
    } else {
      final first = position(stroke.points.first);
      final path = Path()..moveTo(first.dx, first.dy);
      for (final point in stroke.points.skip(1)) {
        final next = position(point);
        path.lineTo(next.dx, next.dy);
      }
      canvas.drawPath(path, paint);
    }
  }
  for (final label in recipe.labels) {
    if (label.text.isEmpty) continue;
    final text = TextPainter(
      text: TextSpan(
          text: label.text,
          style: TextStyle(color: label.color, fontSize: label.size * shorter)),
      textDirection: TextDirection.ltr,
    );
    try {
      // Unbounded layout avoids reflow when the full image rotates or is cropped.
      text.layout();
      canvas.save();
      canvas.translate(
          label.center.dx * size.width, label.center.dy * size.height);
      if (label.mirrored) canvas.scale(-1, 1);
      canvas.rotate((label.quarterTurns % 4) * math.pi / 2);
      text.paint(canvas, Offset(-text.width / 2, -text.height / 2));
      canvas.restore();
    } finally {
      text.dispose();
    }
  }
}
