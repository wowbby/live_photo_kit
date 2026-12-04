/// Presets available in the photo editor.
enum PhotoCropRatio {
  original('original', '原比例', null),
  square('1x1', '1:1', 1),
  landscape('4x3', '4:3', 4 / 3),
  portrait('3x4', '3:4', 3 / 4),
  widescreen('16x9', '16:9', 16 / 9);

  const PhotoCropRatio(this.value, this.label, this.aspectRatio);
  final String value;
  final String label;
  final double? aspectRatio;
}
