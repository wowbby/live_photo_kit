import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_photo_kit/src/api/photo_picker_options.dart';
import 'package:live_photo_kit/src/media/photo_edit.dart';

import 'support/photo_editor_fixture.dart';

void main() {
  testWidgets('wall crop keeps full-width edge grips visible and draggable',
      (tester) async {
    final fixture = EditorFixture();
    await tester.runAsync(() => fixture.create(
        color: const Color(0xff808080), width: 240, height: 320));
    addTearDown(fixture.dispose);
    PhotoEditResult? result;
    await fixture.open(tester,
        size: const Size(375, 812),
        insets: const EdgeInsets.only(top: 44, bottom: 34),
        textScale: 1,
        options: const PhotoPickerOptions(
            photoWallAlbum: true, defaultCropRatio: PhotoCropRatio.original),
        onResult: (value) => result = value);
    final photo = tester.getRect(control('canvas'));
    expect(photo.left, closeTo(0, .01));
    expect(photo.right, closeTo(375, .01));
    expect(photo.size.aspectRatio, closeTo(3 / 4, .00001));

    Future<ByteData> pixels() async {
      final boundary = tester.renderObject<RenderRepaintBoundary>(
          find.byKey(const Key('editor-test-surface')));
      final image = boundary.toImageSync();
      try {
        return (await tester.runAsync(
            () => image.toByteData(format: ui.ImageByteFormat.rawRgba)))!;
      } finally {
        image.dispose();
      }
    }

    int gray(ByteData bytes, Offset point) =>
        bytes.getUint8(4 * (375 * point.dy.floor() + point.dx.floor()));
    final before = await pixels();
    for (final align in [
      Alignment.topLeft,
      Alignment.topCenter,
      Alignment.topRight,
      Alignment.centerLeft,
      Alignment.centerRight,
      Alignment.bottomLeft,
      Alignment.bottomCenter,
      Alignment.bottomRight
    ]) {
      expect(gray(before, align.withinRect(photo.deflate(2))), greaterThan(200),
          reason: 'Visible inward grip at $align');
    }
    expect(gray(before, photo.center), 128);

    await tester.dragFrom(
        photo.centerRight - const Offset(2, 0), const Offset(-83, 0));
    await tester.pumpAndSettle();
    final resized = await pixels();
    expect(gray(resized, photo.center), 128);
    expect(gray(resized, photo.centerRight - const Offset(7, 0)),
        inInclusiveRange(49, 54));
    await tester.dragFrom(photo.center, const Offset(24, 12));
    await tester.pumpAndSettle();
    await tester.tap(control('apply'));
    await fixture.waitFor(tester, () => result != null);
    final crop = result!.recipe.crop;
    expect(crop.left, greaterThan(0));
    expect(crop.right, lessThan(.98));
    expect(crop.width / crop.height, closeTo(1, .00001));
    expect(result!.width / result!.height, closeTo(3 / 4, .01));
  });
}
