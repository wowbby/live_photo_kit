import 'package:flutter/widgets.dart';

import '../api/photo_picker_options.dart';

PhotoPickerOptions? parseEssPickerOptions(Map<String, dynamic> arguments,
    {required bool embeddedInHostRoute,
    WidgetBuilder? uploadIndicatorBuilder}) {
  final maxCount = arguments['maxCount'] ?? 9;
  final types = arguments['mediaTypes'] ?? ['photo', 'video'];
  final allowEditing =
      arguments.containsKey('allowEditing') ? arguments['allowEditing'] : true;
  final requireCrop = arguments.containsKey('requireCropOnConfirm')
      ? arguments['requireCropOnConfirm']
      : false;
  if (maxCount is! int ||
      types is! List ||
      types.isEmpty ||
      types.any((type) => type != 'photo' && type != 'video') ||
      allowEditing is! bool ||
      requireCrop is! bool ||
      (requireCrop && !allowEditing)) {
    return null;
  }

  final mode = !types.contains('photo')
      ? PhotoMediaMode.videoOnly
      : types.contains('video')
          ? PhotoMediaMode.photoAndVideo
          : PhotoMediaMode.photoOnly;
  return PhotoPickerOptions(
      maxCount: maxCount,
      albumMode: mode,
      allowEditing: allowEditing,
      requireStillCropOnConfirm: requireCrop,
      uploadIndicatorBuilder: uploadIndicatorBuilder,
      currentIOSAlbumMedia: true,
      embeddedInHostRoute: embeddedInHostRoute);
}
