import 'dart:convert';
import 'dart:math' as math;
import 'package:flutter/services.dart';
import 'package:wechat_assets_picker/wechat_assets_picker.dart';
import 'package:live_photo_kit/src/media/media_asset.dart';
import 'package:live_photo_kit/src/media/media_bridge.dart';

class TestAlbumBridge extends MediaBridge {
  @override
  String get platform => 'ios';
  @override
  Future<MediaAsset> inspect(String id, {bool refresh = false}) async =>
      MediaAsset.fromMap({'assetId': id});
}

class TestPhotoLibrary {
  TestPhotoLibrary(this.total, this.video);
  final int total;
  final bool video;
  final pages = <int>[];
  final reads = <String>[];
  String id(int i) => '${video ? 'video' : 'photo'}-$i';

  Map<String, Object> range(int start, int end) => {
        'data': [
          for (var i = start; i < math.min(total, end); i++)
            {
              'id': id(i),
              'type': video ? 2 : 1,
              'width': 32,
              'height': 32,
              'duration': video ? 7 : 0,
              'title': '${id(i)}.${video ? 'mp4' : 'jpg'}'
            },
        ]
      };
  Future<dynamic> call(MethodCall call) async {
    switch (call.method) {
      case 'requestPermissionExtend':
        return PermissionState.authorized.index;
      case 'getAssetPathList':
        return {
          'data': [
            {'id': 'all', 'name': '最近项目', 'isAll': true, 'assetCount': total}
          ]
        };
      case 'getAssetCountFromPath':
        return total;
      case 'getAssetListPaged':
        final page = call.arguments['page'] as int;
        final size = call.arguments['size'] as int;
        pages.add(page);
        return range(page * size, (page + 1) * size);
      case 'getAssetListRange':
        return range(
            call.arguments['start'] as int, call.arguments['end'] as int);
      case 'isLocallyAvailable':
        reads.add(call.arguments['id'] as String);
        return true;
      case 'getThumb':
        return base64Decode('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwC'
            'AAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=');
    }
    return null;
  }
}
