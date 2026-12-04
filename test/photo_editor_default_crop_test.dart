import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_photo_kit/live_photo_kit.dart';
import 'package:live_photo_kit/src/ess/ess_picker_options.dart';
import 'package:live_photo_kit/src/media/photo_edit.dart';

import 'support/photo_editor_fixture.dart';

void main() {
  test('H5 crop ratios accept exactly the five editor presets or omission', () {
    for (final (value, ratio, label) in [
      ('original', PhotoCropRatio.original, '原比例'),
      ('1x1', PhotoCropRatio.square, '1:1'),
      ('4x3', PhotoCropRatio.landscape, '4:3'),
      ('3x4', PhotoCropRatio.portrait, '3:4'),
      ('16x9', PhotoCropRatio.widescreen, '16:9'),
    ]) {
      final options = parseEssPickerOptions({'defaultCropRatio': value},
          embeddedInHostRoute: true);
      expect(options!.defaultCropRatio, ratio);
      expect(ratio.label, label);
    }
    expect(
        parseEssPickerOptions({}, embeddedInHostRoute: true)!.defaultCropRatio,
        isNull);
    for (final raw in [null, 1, '4/3', '4:3', '4X3', '4×3']) {
      expect(
          parseEssPickerOptions({'defaultCropRatio': raw},
              embeddedInHostRoute: true),
          isNull);
    }
  });

  testWidgets(
      'default crop opens on entry and an edge drag preserves it in the exported pixels',
      (tester) async {
    final fixture = EditorFixture();
    await tester.runAsync(() => fixture.create(width: 240, height: 320));
    addTearDown(fixture.dispose);
    PhotoEditResult? result;
    await fixture.open(tester,
        size: const Size(420, 780),
        insets: EdgeInsets.zero,
        textScale: 1,
        options: const PhotoPickerOptions(
            defaultCropRatio: PhotoCropRatio.landscape),
        onResult: (edit) => result = edit);
    expect(find.text('4:3').hitTestable(), findsOneWidget);
    final canvas = tester.getRect(control('canvas'));
    await tester.dragFrom(
        canvas.centerRight - const Offset(2, 0), const Offset(-80, 0));
    await tester.pumpAndSettle();
    await tester.tap(control('apply'));
    await fixture.waitFor(tester, () => result != null);
    final crop = result!.recipe.crop;
    expect(crop.width, lessThan(.9));
    expect((crop.width * 240) / (crop.height * 320), closeTo(4 / 3, .000001));
    expect(result!.width / result!.height, closeTo(4 / 3, .02));
    expect(result!.recipe.cropRatio, PhotoCropRatio.landscape);
  });

  testWidgets('re-enter keeps the last crop and another ratio can be selected',
      (tester) async {
    final fixture = EditorFixture();
    await tester.runAsync(() => fixture.create(width: 240, height: 240));
    addTearDown(fixture.dispose);
    PhotoEditResult? result;
    final prior = PhotoEditRecipe(
        crop: const Rect.fromLTWH(.23, .12, .45, .6),
        cropRatio: PhotoCropRatio.portrait);
    Future<void> open() => fixture.open(tester,
        size: const Size(420, 780),
        insets: EdgeInsets.zero,
        textScale: 1,
        options: const PhotoPickerOptions(
            defaultCropRatio: PhotoCropRatio.landscape),
        initialRecipe: prior,
        onResult: (edit) => result = edit);
    await open();
    await tester.tap(control('apply'));
    await fixture.waitFor(tester, () => result != null);
    expect(result!.recipe.crop, prior.crop);
    expect(result!.recipe.cropRatio, PhotoCropRatio.portrait);
    await tester.pumpAndSettle();
    result = null;
    await open();
    await tester.tap(find.text('16:9'));
    await tester.pumpAndSettle();
    await tester.tap(control('rotate'));
    await tester.pumpAndSettle();
    await tester.tap(control('apply'));
    await fixture.waitFor(tester, () => result != null);
    expect(result!.recipe.cropRatio, PhotoCropRatio.widescreen);
    expect(result!.width / result!.height, closeTo(16 / 9, .04));
  });
  for (final (handle, preset) in [
    (Alignment.centerLeft, PhotoCropRatio.original),
    (Alignment.centerRight, PhotoCropRatio.landscape),
    (Alignment.topCenter, PhotoCropRatio.portrait),
    (Alignment.bottomCenter, PhotoCropRatio.square),
    (Alignment.topLeft, PhotoCropRatio.widescreen),
    (Alignment.topRight, PhotoCropRatio.original),
    (Alignment.bottomLeft, PhotoCropRatio.portrait),
    (Alignment.bottomRight, PhotoCropRatio.landscape),
  ]) {
    testWidgets('manual ${preset.value} locks ratio when dragging $handle',
        (tester) async {
      final fixture = EditorFixture();
      await tester.runAsync(() => fixture.create(width: 240, height: 160));
      addTearDown(fixture.dispose);
      PhotoEditResult? result;
      await fixture.open(tester,
          size: const Size(420, 780),
          insets: EdgeInsets.zero,
          textScale: 1,
          onResult: (value) => result = value);
      await tester.tap(control('crop'));
      await tester.pumpAndSettle();
      await tester.tap(find.text(preset.label));
      await tester.pumpAndSettle();
      final canvas = tester.getRect(control('canvas'));
      final aspect = preset.aspectRatio ?? fixture.sourceSize.aspectRatio;
      final width = math.min(canvas.width, canvas.height * aspect);
      final crop = Rect.fromCenter(
          center: canvas.center, width: width, height: width / aspect);
      // Start away from midpoint grips to check that the edge itself also resizes.
      final position = Alignment(
          handle.x == 0 ? .22 : handle.x, handle.y == 0 ? -.22 : handle.y);
      await tester.dragFrom(position.withinRect(crop.deflate(2)),
          Offset(-handle.x * 48, -handle.y * 48));
      await tester.pumpAndSettle();
      await tester.tap(control('apply'));
      await fixture.waitFor(tester, () => result != null);
      final changed = result!.recipe.crop;
      final rect = Rect.fromLTRB(
          canvas.left + changed.left * canvas.width,
          canvas.top + changed.top * canvas.height,
          canvas.left + changed.right * canvas.width,
          canvas.top + changed.bottom * canvas.height);
      expect(rect.width, lessThan(crop.width - 10));
      expect(rect.height, lessThan(crop.height - 10));
      expect(rect.width / rect.height, closeTo(aspect, .00001));
      final anchor = Alignment(-handle.x, -handle.y);
      expect((anchor.withinRect(rect) - anchor.withinRect(crop)).distance,
          lessThan(.001));
      expect(result!.recipe.cropRatio, preset);
    });
  }

  for (final resize in [false, true]) {
    testWidgets(
        'fixed crop ${resize ? "resize" : "move"} stops at the image boundary',
        (tester) async {
      final fixture = EditorFixture();
      await tester.runAsync(() => fixture.create(width: 240, height: 160));
      addTearDown(fixture.dispose);
      PhotoEditResult? result;
      const prior = Rect.fromLTWH(.2, .3, .4, .4);
      await fixture.open(tester,
          size: const Size(420, 780),
          insets: EdgeInsets.zero,
          textScale: 1,
          initialRecipe:
              PhotoEditRecipe(crop: prior, cropRatio: PhotoCropRatio.original),
          onResult: (value) => result = value);
      await tester.tap(control('crop'));
      await tester.pumpAndSettle();
      final canvas = tester.getRect(control('canvas'));
      final start =
          resize ? prior.bottomRight : prior.center + const Offset(.04, -.03);
      await tester.dragFrom(
          canvas.topLeft +
              Offset(start.dx * canvas.width, start.dy * canvas.height),
          Offset(canvas.width, canvas.height));
      await tester.pumpAndSettle();
      await tester.tap(control('apply'));
      await fixture.waitFor(tester, () => result != null);
      final crop = result!.recipe.crop;
      expect(crop.bottom, closeTo(1, .000001));
      if (resize) {
        expect((crop.topLeft - prior.topLeft).distance, lessThan(.000001));
        expect(crop.width, closeTo(.7, .000001));
        expect(crop.right, lessThan(1));
      } else {
        expect(crop.right, closeTo(1, .000001));
        expect(crop.width, closeTo(prior.width, .000001));
        expect(crop.height, closeTo(prior.height, .000001));
      }
      expect(crop.width / crop.height,
          closeTo(prior.width / prior.height, .000001));
    });
  }
}
