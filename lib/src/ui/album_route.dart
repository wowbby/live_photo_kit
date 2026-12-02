import 'package:flutter/material.dart';
import 'package:wechat_assets_picker/wechat_assets_picker.dart';

/// The host already animates its own page; the initial album uses that transition.
AssetPickerPageRoute<List<AssetEntity>> embeddedAlbumRoute(Widget picker) =>
    AssetPickerPageRoute<List<AssetEntity>>(
      builder: (_) => picker,
      transitionDuration: Duration.zero,
    );

const embeddedAlbumGridSwitchDuration = Duration(milliseconds: 80);
