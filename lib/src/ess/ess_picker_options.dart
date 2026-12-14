import 'package:flutter/widgets.dart';

import '../api/photo_picker_options.dart';

PhotoPickerOptions? parseEssPickerOptions(Map<String, dynamic> arguments,
    {required bool embeddedInHostRoute,
    Future<void> Function()? onAlbumWillClose,
    ValueChanged<String>? showUploadFailureToast,
    WidgetBuilder? uploadIndicatorBuilder}) {
  final maxCount = arguments['maxCount'] ?? 9;
  final types = arguments['mediaTypes'] ?? ['photo', 'video'];
  final allowLivePhoto = arguments.containsKey('allowLivePhoto')
      ? arguments['allowLivePhoto']
      : false;
  final allowDoodle =
      arguments.containsKey('allowDoodle') ? arguments['allowDoodle'] : false;
  final allowText =
      arguments.containsKey('allowText') ? arguments['allowText'] : false;
  final allowEditing =
      arguments.containsKey('allowEditing') ? arguments['allowEditing'] : true;
  final requireCrop = arguments.containsKey('requireCropOnConfirm')
      ? arguments['requireCropOnConfirm']
      : false;
  // WebKit sends JavaScript numbers as doubles for object message bodies.
  if (maxCount is! num ||
      !maxCount.isFinite ||
      maxCount != maxCount.truncate() ||
      types is! List ||
      types.isEmpty ||
      types.any((type) => type != 'photo' && type != 'video') ||
      allowLivePhoto is! bool ||
      allowDoodle is! bool ||
      allowText is! bool ||
      allowEditing is! bool ||
      requireCrop is! bool ||
      (requireCrop && !allowEditing)) {
    return null;
  }

  final defaultRatio = PhotoCropRatio.values
      .where((ratio) => ratio.value == arguments['defaultCropRatio'])
      .firstOrNull;
  if (arguments.containsKey('defaultCropRatio') && defaultRatio == null) {
    return null;
  }
  final mode = !types.contains('photo')
      ? PhotoMediaMode.videoOnly
      : types.contains('video')
          ? PhotoMediaMode.photoAndVideo
          : PhotoMediaMode.photoOnly;
  return PhotoPickerOptions(
      maxCount: maxCount.toInt(),
      albumMode: mode,
      photoWallAlbum: mode == PhotoMediaMode.photoOnly,
      onAlbumWillClose: onAlbumWillClose,
      defaultCropRatio: defaultRatio,
      allowLivePhoto: allowLivePhoto,
      allowDoodle: allowDoodle,
      allowText: allowText,
      allowEditing: allowEditing,
      requireStillCropOnConfirm: requireCrop,
      uploadIndicatorBuilder: uploadIndicatorBuilder,
      showUploadFailureToast: showUploadFailureToast,
      currentIOSAlbumMedia: true,
      embeddedInHostRoute: embeddedInHostRoute);
}
