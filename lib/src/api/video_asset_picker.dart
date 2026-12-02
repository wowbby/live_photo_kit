import 'package:flutter/material.dart';
import 'package:wechat_assets_picker/wechat_assets_picker.dart';

import '../ui/media_style.dart';
import 'photo_picker.dart' show PhotoKitException, PhotoKitErrorCode;

Future<String?> selectVideoReference(BuildContext context,
    {required Future<String?> Function(String id) validate,
    AssetPickerDelegate delegate = const _VideoAlbumDelegate()}) async {
  final assets = await delegate.pickAssets(context,
      useRootNavigator: false,
      pickerConfig: AssetPickerConfig(
        maxAssets: 1,
        requestType: RequestType.video,
        pickerTheme: MediaStyle.theme,
        // PhotoKit duration is checked by the caller at selection time.
        filterOptions: CustomFilter.sql(
            where: '', orderBy: [OrderByItem.desc('creationDate')]),
        selectPredicate: (pickerContext, asset, isSelected) async {
          if (isSelected) return true;
          String? message;
          try {
            message = await validate(asset.id);
          } catch (error) {
            message = error is PhotoKitException ? error.message : '无法读取所选视频。';
          }
          if (!pickerContext.mounted) return false;
          if (message == null) return true;
          ScaffoldMessenger.of(pickerContext)
            ..hideCurrentSnackBar()
            ..showSnackBar(SnackBar(content: Text(message)));
          return false;
        },
      ));
  return assets == null || assets.isEmpty ? null : assets.single.id;
}

class _VideoAlbumDelegate extends AssetPickerDelegate {
  const _VideoAlbumDelegate();

  @override
  Future<PermissionState> permissionCheck({
    PermissionRequestOption requestOption = const PermissionRequestOption(),
  }) async {
    try {
      return await super.permissionCheck(requestOption: requestOption);
    } on StateError {
      throw const PhotoKitException(
          PhotoKitErrorCode.permissionDenied, '未获得照片访问权限。');
    }
  }
}
