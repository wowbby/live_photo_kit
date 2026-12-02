import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_photo_kit/live_photo_kit.dart';
import 'package:live_photo_kit/src/api/video_asset_picker.dart';
import 'package:wechat_assets_picker/wechat_assets_picker.dart';

class _Album extends AssetPickerDelegate {
  _Album(this.cancel);
  final bool cancel;

  @override
  Future<List<AssetEntity>?> pickAssets(
    BuildContext context, {
    Key? key,
    AssetPickerConfig pickerConfig = const AssetPickerConfig(),
    PermissionRequestOption? permissionRequestOption,
    bool useRootNavigator = true,
    RouteSettings? pageRouteSettings,
    AssetPickerPageRouteBuilder<List<AssetEntity>>? pageRouteBuilder,
  }) async {
    expect(pickerConfig.requestType, RequestType.video);
    expect(pickerConfig.maxAssets, 1);
    if (cancel) return null;
    final check = pickerConfig.selectPredicate!;
    AssetEntity video(String id) =>
        AssetEntity(id: id, typeInt: 2, width: 0, height: 0);
    expect(await check(context, video('too-long'), false), false);
    expect(await check(context, video('unavailable'), false), false);
    final edited = video('edited');
    expect(await check(context, edited, false), true);
    return [edited];
  }
}

void main() {
  test('a native provider is exclusive and releases its slot after errors',
      () async {
    final gate = Completer<void>();
    final first = PhotoPicker.withPlatformPicker(() => gate.future);
    await expectLater(
        PhotoPicker.withPlatformPicker(() async => fail('duplicate')),
        throwsA(isA<PhotoKitException>()
            .having((e) => e.code, 'code', PhotoKitErrorCode.busy)));
    gate.completeError(StateError('closed'));
    await expectLater(first, throwsA(isA<PhotoKitException>()));
    expect(await PhotoPicker.withPlatformPicker(() async => 1), 1);
  });

  testWidgets(
      'video reference selection validates IDs and returns only the selected identifier',
      (tester) async {
    await tester
        .pumpWidget(const MaterialApp(home: Scaffold(body: SizedBox())));
    final context = tester.element(find.byType(SizedBox).last);
    final seen = <String>[];
    Future<String?> check(String id) async {
      seen.add(id);
      if (id == 'unavailable') throw StateError('deleted');
      return id == 'too-long' ? '时长超限' : null;
    }

    expect(
        await selectVideoReference(context,
            validate: check, delegate: _Album(false)),
        'edited');
    expect(
        await selectVideoReference(context,
            validate: check, delegate: _Album(true)),
        isNull);
    expect(seen, ['too-long', 'unavailable', 'edited']);
  });
}
