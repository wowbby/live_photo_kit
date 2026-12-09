import 'dart:ui';

import '../api/photo_crop_ratio.dart';

/// Points are normalized against the entire image after rotation and mirroring.
class EditStroke {
  EditStroke({
    required List<Offset> points,
    required this.color,
    this.width = .008,
  }) : points = List.unmodifiable(points);

  final List<Offset> points;
  final Color color;

  /// Fraction of the full rotated image's shorter dimension.
  final double width;
}

class EditLabel {
  const EditLabel({
    required this.id,
    required this.text,
    required this.center,
    required this.color,
    this.size = .06,
    this.quarterTurns = 0,
    this.mirrored = false,
  });

  final String id;
  final String text;
  final Offset center;
  final Color color;

  /// Font size as a fraction of the full rotated image's shorter dimension.
  final double size;

  /// The label's own rotation is applied before its horizontal mirror.
  final int quarterTurns;
  final bool mirrored;
}

/// The original is rotated, then mirrored horizontally in displayed coordinates.
/// Crop and annotations use normalized coordinates of that complete image.
class PhotoEditRecipe {
  PhotoEditRecipe({
    int quarterTurns = 0,
    this.mirrored = false,
    this.cropRatio,
    this.crop = const Rect.fromLTWH(0, 0, 1, 1),
    List<EditStroke> strokes = const [],
    List<EditLabel> labels = const [],
  })  : quarterTurns = quarterTurns % 4,
        strokes = List.unmodifiable(strokes),
        labels = List.unmodifiable(labels);

  final int quarterTurns;
  final bool mirrored;
  final Rect crop;
  final PhotoCropRatio? cropRatio;
  final List<EditStroke> strokes;
  final List<EditLabel> labels;

  bool get isIdentity =>
      quarterTurns == 0 &&
      !mirrored &&
      crop == const Rect.fromLTWH(0, 0, 1, 1) &&
      strokes.isEmpty &&
      labels.isEmpty;

  PhotoEditRecipe copyWith({
    int? quarterTurns,
    bool? mirrored,
    Rect? crop,
    PhotoCropRatio? cropRatio,
    List<EditStroke>? strokes,
    List<EditLabel>? labels,
  }) =>
      PhotoEditRecipe(
        quarterTurns: quarterTurns ?? this.quarterTurns,
        mirrored: mirrored ?? this.mirrored,
        crop: crop ?? this.crop,
        cropRatio: cropRatio ?? this.cropRatio,
        strokes: strokes ?? this.strokes,
        labels: labels ?? this.labels,
      );

  PhotoEditRecipe flipHorizontal() => PhotoEditRecipe(
        quarterTurns: quarterTurns,
        mirrored: !mirrored,
        cropRatio: cropRatio,
        crop:
            Rect.fromLTRB(1 - crop.right, crop.top, 1 - crop.left, crop.bottom),
        strokes: strokes
            .map((stroke) => EditStroke(
                  points: stroke.points
                      .map((point) => Offset(1 - point.dx, point.dy))
                      .toList(),
                  color: stroke.color,
                  width: stroke.width,
                ))
            .toList(),
        labels: labels
            .map((label) => EditLabel(
                  id: label.id,
                  text: label.text,
                  center: Offset(1 - label.center.dx, label.center.dy),
                  color: label.color,
                  size: label.size,
                  quarterTurns: label.quarterTurns,
                  mirrored: !label.mirrored,
                ))
            .toList(),
      );

  PhotoEditRecipe rotateClockwise() => _rotate(clockwise: true);
  PhotoEditRecipe rotateCounterclockwise() => _rotate(clockwise: false);

  PhotoEditRecipe _rotate({required bool clockwise}) {
    final step = clockwise ? 1 : -1;
    Offset rotatePoint(Offset point) => clockwise
        ? Offset(1 - point.dy, point.dx)
        : Offset(point.dy, 1 - point.dx);
    return PhotoEditRecipe(
      // R * M = M * R^-1: keep the turn in displayed coordinates.
      quarterTurns: quarterTurns + (mirrored ? -step : step),
      mirrored: mirrored,
      cropRatio: cropRatio,
      crop: Rect.fromPoints(
          rotatePoint(crop.topLeft), rotatePoint(crop.bottomRight)),
      strokes: strokes
          .map((stroke) => EditStroke(
                points: stroke.points.map(rotatePoint).toList(),
                color: stroke.color,
                width: stroke.width,
              ))
          .toList(),
      labels: labels
          .map((label) => EditLabel(
                id: label.id,
                text: label.text,
                center: rotatePoint(label.center),
                color: label.color,
                size: label.size,
                quarterTurns:
                    (label.quarterTurns + (label.mirrored ? -step : step)) % 4,
                mirrored: label.mirrored,
              ))
          .toList(),
    );
  }
}

/// A separate static PNG. It does not replace or complete the original media.
class PhotoEditResult {
  const PhotoEditResult({
    required this.sourceAssetId,
    required this.path,
    required this.width,
    required this.height,
    required this.bytes,
    required this.sourceSha256,
    required this.recipe,
  });

  final String sourceAssetId;
  final String path;
  final int width;
  final int height;
  final int bytes;
  final String sourceSha256;
  final PhotoEditRecipe recipe;
}
