/// Presets available in the photo editor.
enum PhotoCropRatio {
  original('original', null),
  square('1:1', 1),
  landscape('4:3', 4 / 3),
  portrait('3:4', 3 / 4),
  widescreen('16:9', 16 / 9);

  const PhotoCropRatio(this.value, this.aspectRatio);
  final String value;
  final double? aspectRatio;

  String get label => this == original ? '原比例' : value;
}
