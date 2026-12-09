import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_photo_kit/src/api/photo_picker_options.dart';
import 'package:live_photo_kit/src/media/photo_edit.dart';

import 'support/photo_editor_fixture.dart';

void main() {
  late EditorFixture fixture;
  setUp(() => fixture = EditorFixture());

  Future<void> open(WidgetTester tester,
      {PhotoCropRatio? preset,
      PhotoEditRecipe? previous,
      bool annotations = false,
      Size size = const Size(390, 844),
      double textScale = 1,
      ValueChanged<PhotoEditResult?>? onResult}) async {
    await tester.runAsync(() => fixture.create(width: 240, height: 160));
    addTearDown(fixture.dispose);
    await fixture.open(tester,
        size: size,
        insets: const EdgeInsets.only(top: 44, bottom: 34),
        textScale: textScale,
        initialRecipe: previous,
        options: PhotoPickerOptions(
            photoWallAlbum: true,
            defaultCropRatio: preset,
            allowText: annotations,
            allowDoodle: annotations),
        onResult: onResult);
  }

  Future<void> tap(WidgetTester tester, Finder target) async {
    await tester.tap(target);
    await tester.pumpAndSettle();
  }

  void expectColumnsAligned(WidgetTester tester) {
    for (final (label, icon) in [('3:4', 'portrait'), ('4:3', 'landscape')]) {
      final textCenter = tester.getCenter(find.text(label));
      final iconCenter = tester.getCenter(control(icon));
      expect(textCenter.dx, closeTo(iconCenter.dx, .5), reason: label);
      expect(textCenter.dy, lessThan(iconCenter.dy));
    }
  }

  bool selected(WidgetTester tester, Finder target) =>
      tester.getSemantics(target).hasFlag(ui.SemanticsFlag.isSelected);

  void expectRatio(WidgetTester tester, PhotoCropRatio? expected) {
    for (final (ratio, icon) in [
      (PhotoCropRatio.portrait, 'portrait'),
      (PhotoCropRatio.landscape, 'landscape'),
    ]) {
      expect(
          selected(tester, control('ratio-${ratio.value}')), ratio == expected);
      expect(selected(tester, control(icon)), ratio == expected);
    }
  }

  Future<int> blueAt(WidgetTester tester, Offset position) async {
    final surface = tester.renderObject<RenderRepaintBoundary>(
        find.byKey(const Key('editor-test-surface')));
    final image = surface.toImageSync();
    try {
      final bytes = await tester
          .runAsync(() => image.toByteData(format: ui.ImageByteFormat.rawRgba));
      return bytes!.getUint8(
          4 * (image.width * position.dy.floor() + position.dx.floor()) + 2);
    } finally {
      image.dispose();
    }
  }

  testWidgets('plain header, aligned ratio columns and default 3:4 export',
      (tester) async {
    PhotoEditResult? saved;
    await open(tester, onResult: (value) => saved = value);
    expect(find.text('裁剪'), findsNothing);
    final cancel = tester.getCenter(control('cancel'));
    final confirm = tester.getCenter(find.text('确认'));
    expect(confirm.dy, closeTo(cancel.dy, 1));
    expect(cancel.dx, lessThan(confirm.dx));
    expectColumnsAligned(tester);
    expectRatio(tester, PhotoCropRatio.portrait);
    for (final label in ['原尺寸', '1:1', '16:9']) {
      expect(find.text(label), findsNothing);
    }
    expect(control('draw'), findsNothing);
    expect(control('text'), findsNothing);
    await tester.tap(control('apply'));
    await fixture.waitFor(tester, () => saved != null);
    expect(saved!.recipe.cropRatio, PhotoCropRatio.portrait);
    expect([saved!.width, saved!.height], [120, 160]);
  });

  testWidgets(
      'ratio labels stay above their icons on a narrow scrolled toolbar',
      (tester) async {
    await open(tester, size: const Size(210, 650), textScale: 2);
    expectColumnsAligned(tester);
    final before = tester.getCenter(find.text('3:4'));
    await tester.dragFrom(Offset(120, before.dy), const Offset(-120, 0));
    await tester.pumpAndSettle();
    expect(tester.getCenter(find.text('3:4')).dx, lessThan(before.dx - 10));
    expectColumnsAligned(tester);
    await tap(tester, control('landscape'));
    expectRatio(tester, PhotoCropRatio.landscape);
    expect(tester.takeException(), isNull);
  });

  for (final (ratio, icon, chooseText) in [
    (PhotoCropRatio.portrait, 'portrait', true),
    (PhotoCropRatio.landscape, 'landscape', false),
  ]) {
    testWidgets(
        'both ${ratio.label} targets preserve a manually tightened crop',
        (tester) async {
      PhotoEditResult? saved;
      await open(tester,
          preset: PhotoCropRatio.square, onResult: (value) => saved = value);
      final label = find.text(ratio.label);
      final shortcut = control(icon);
      await tap(tester, chooseText ? label : shortcut);
      expectRatio(tester, ratio);
      final source = tester.getRect(control('canvas'));
      final frame = Alignment.center.inscribe(
          applyBoxFit(BoxFit.contain, Size(ratio.aspectRatio!, 1), source.size)
              .destination,
          source);
      await tester.dragFrom(
          frame.centerRight - const Offset(2, 0), const Offset(-40, 0));
      await tester.pumpAndSettle();
      await tap(tester, chooseText ? shortcut : label);
      await tester.tap(control('apply'));
      await fixture.waitFor(tester, () => saved != null);
      expect(saved!.recipe.cropRatio, ratio);
      expect(saved!.width / saved!.height, closeTo(ratio.aspectRatio!, .02));
      expect(
          saved!.recipe.crop.width, lessThan(frame.width / source.width - .03));
    });
  }

  for (final ratio in [
    PhotoCropRatio.original,
    PhotoCropRatio.square,
    PhotoCropRatio.widescreen,
  ]) {
    testWidgets('H5 ${ratio.value} export honors preset without a third label',
        (tester) async {
      PhotoEditResult? saved;
      await open(tester, preset: ratio, onResult: (value) => saved = value);
      for (final label in ['原尺寸', '原比例', '1:1', '16:9']) {
        expect(find.text(label), findsNothing);
      }
      expectRatio(tester, null);
      await tester.tap(control('apply'));
      await fixture.waitFor(tester, () => saved != null);
      expect(saved!.recipe.cropRatio, ratio);
      expect(saved!.width / saved!.height,
          closeTo(ratio.aspectRatio ?? fixture.sourceSize.aspectRatio, .02));
    });
  }

  testWidgets('undo unwinds each edit and returns to the incoming H5 crop',
      (tester) async {
    PhotoEditResult? saved;
    await open(tester,
        preset: PhotoCropRatio.square, onResult: (value) => saved = value);
    final undo = control('reset');
    bool canUndo() =>
        tester.getSemantics(undo).hasFlag(ui.SemanticsFlag.isEnabled);
    expect(canUndo(), isFalse);
    await tap(tester, control('landscape'));
    await tap(tester, control('mirror'));
    await tap(tester, control('rotate'));
    expect(canUndo(), isTrue);
    final image = tester.getRect(control('canvas'));
    expect(image.size.aspectRatio, closeTo(2 / 3, .001));
    final sample = image.centerRight - const Offset(18, 5);
    final initialBlue = await blueAt(tester, sample);
    await tester.dragFrom(
        image.centerRight - const Offset(2, 0), const Offset(-65, 0));
    await tester.pumpAndSettle();
    expect(await blueAt(tester, sample), lessThan(initialBlue - 30));

    await tap(tester, undo);
    expect(await blueAt(tester, sample), initialBlue);
    expect(tester.getSize(control('canvas')).aspectRatio, closeTo(2 / 3, .001));
    await tap(tester, undo);
    expect(tester.getSize(control('canvas')).aspectRatio, closeTo(1.5, .001));
    expect(selected(tester, control('mirror')), isTrue);
    await tap(tester, undo);
    expect(selected(tester, control('mirror')), isFalse);
    expectRatio(tester, PhotoCropRatio.landscape);
    await tap(tester, undo);
    expectRatio(tester, null);
    expect(canUndo(), isFalse);
    await tester.tap(control('apply'));
    await fixture.waitFor(tester, () => saved != null);
    expect(saved!.recipe.cropRatio, PhotoCropRatio.square);
    expect([saved!.width, saved!.height], [160, 160]);
  });

  testWidgets('cancel discards the current crop', (tester) async {
    var closed = false;
    PhotoEditResult? saved;
    await open(tester, onResult: (value) {
      closed = true;
      saved = value;
    });
    await tap(tester, control('landscape'));
    await tap(tester, control('cancel'));
    expect(closed, isTrue);
    expect(saved, isNull);
  });

  testWidgets('saved framing wins over H5 default and tools remain opt in',
      (tester) async {
    PhotoEditResult? saved;
    const retained = Rect.fromLTWH(.25, .125, .5, .75);
    await open(tester,
        preset: PhotoCropRatio.portrait,
        previous:
            PhotoEditRecipe(crop: retained, cropRatio: PhotoCropRatio.square),
        annotations: true,
        onResult: (result) => saved = result);
    expectRatio(tester, null);
    expect(find.text('1:1'), findsNothing);
    expect(control('draw'), findsOneWidget);
    expect(control('text'), findsOneWidget);
    await tester.tap(control('apply'));
    await fixture.waitFor(tester, () => saved != null);
    expect(saved!.recipe.crop, retained);
    expect(saved!.recipe.cropRatio, PhotoCropRatio.square);
    expect([saved!.width, saved!.height], [120, 120]);
  });
}
