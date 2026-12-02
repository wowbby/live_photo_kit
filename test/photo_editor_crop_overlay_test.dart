import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_photo_kit/src/media/photo_edit.dart';

import 'support/photo_editor_fixture.dart';

const _inset = Rect.fromLTRB(.2, .2, .8, .8);
const _dark = Color(0xff202020);

class _Pixels {
  _Pixels(this.bytes, this.width);
  final ByteData bytes;
  final int width;

  // All fixtures and crop overlays in these tests have neutral RGB values.
  int gray(Offset point) =>
      bytes.getUint8((point.dy.floor() * width + point.dx.floor()) * 4);

  bool matches(_Pixels other, Rect area) {
    for (var y = area.top.ceil(); y < area.bottom.floor(); y++) {
      for (var x = area.left.ceil(); x < area.right.floor(); x++) {
        final position = 4 * (y * width + x);
        if (bytes.getUint32(position) != other.bytes.getUint32(position)) {
          return false;
        }
      }
    }
    return true;
  }

  List<int> profile(Offset center, Offset normal) => [
        for (var offset = -7; offset <= 7; offset++)
          gray(center + normal * offset.toDouble()),
      ];

  // Sample across a 5px strip to account for antialiasing at subpixel stops.
  // The two vertical and two horizontal lines are measured away from crossings.
  List<int> thirds(Rect crop, int background) {
    return [
      for (final fraction in [1 / 3, 2 / 3])
        for (final vertical in [true, false])
          [
            for (int dx = -2; dx <= 2; dx++)
              (gray(Offset(
                              crop.left +
                                  crop.width * (vertical ? fraction : .23),
                              crop.top +
                                  crop.height * (vertical ? .23 : fraction)) +
                          (vertical
                              ? Offset(dx.toDouble(), 0)
                              : Offset(0, dx.toDouble()))) -
                      background)
                  .abs(),
          ].reduce(math.max),
    ];
  }
}

Future<_Pixels> _frame(WidgetTester tester) async {
  final canvas = tester.renderObject<RenderRepaintBoundary>(
      find.byKey(const Key('editor-test-surface')));
  final image = canvas.toImageSync();
  try {
    final data = await tester
        .runAsync(() => image.toByteData(format: ui.ImageByteFormat.rawRgba));
    return _Pixels(data!, image.width);
  } finally {
    image.dispose();
  }
}

Rect _fromImage(Rect image, Rect fraction) => Rect.fromLTRB(
    image.left + image.width * fraction.left,
    image.top + image.height * fraction.top,
    image.left + image.width * fraction.right,
    image.top + image.height * fraction.bottom);

Future<TestGesture> _drag(
    WidgetTester tester, Offset from, Offset delta) async {
  final pan = await tester.startGesture(from);
  await pan.moveTo(from + delta * .65);
  await tester.pump();
  await pan.moveTo(from + delta);
  await tester.pump();
  return pan;
}

Future<void> _openCrop(WidgetTester tester, EditorFixture fixture,
    {Rect? preset,
    bool reduceMotion = false,
    ValueChanged<PhotoEditResult?>? onResult}) async {
  await fixture.open(tester,
      size: const Size(400, 760),
      insets: EdgeInsets.zero,
      textScale: 1,
      initialRecipe: preset == null ? null : PhotoEditRecipe(crop: preset),
      reduceMotion: reduceMotion,
      onResult: onResult);
  await tester.tap(control('crop'));
  await tester.pumpAndSettle();
}

void main() {
  for (final value in [255, 24]) {
    testWidgets(
        'frame and eight handles stand out over gray value $value, without a resting grid',
        (tester) async {
      final fixture = EditorFixture();
      await tester.runAsync(() => fixture.create(
          color: Color.fromARGB(255, value, value, value),
          width: 120,
          height: 120));
      addTearDown(fixture.dispose);
      await _openCrop(tester, fixture, preset: _inset);
      final image = tester.getRect(control('canvas'));
      final rect = _fromImage(image, _inset);
      final frame = await _frame(tester);
      expect(frame.thirds(rect, value), everyElement(lessThanOrEqualTo(2)));

      for (final (start, tangent, inward, length) in [
        (rect.topLeft, const Offset(1, 0), const Offset(0, 1), rect.width),
        (rect.topRight, const Offset(0, 1), const Offset(-1, 0), rect.height),
        (
          rect.bottomRight,
          const Offset(-1, 0),
          const Offset(0, -1),
          rect.width
        ),
        (rect.bottomLeft, const Offset(0, -1), const Offset(1, 0), rect.height),
      ]) {
        final edge = frame.profile(start + tangent * (length * .28), inward);
        // Compare each side of the outline with its own background. The outside
        // mask alone must not satisfy this visible-border assertion.
        final contrast = [
          for (int i = 2; i <= 12; i++)
            (edge[i] - (i < 7 ? edge.first : edge.last)).abs(),
        ].reduce(math.max);
        expect(contrast, greaterThan(22), reason: 'outline at $start');
        for (final distance in [6.0, length / 2]) {
          final grip = frame.profile(start + tangent * distance, inward);
          final difference =
              List.generate(grip.length, (i) => (grip[i] - edge[i]).abs())
                  .reduce((a, b) => a + b);
          expect(difference, greaterThan(55),
              reason: 'distinct corner or midpoint at $start + $distance');
        }
      }
      final drag = await _drag(tester, rect.center, const Offset(36, 0));
      await drag.moveTo(rect.center);
      await tester.pump();
      expect((await _frame(tester)).thirds(rect, value),
          everyElement(greaterThan(8)));
      await drag.moveTo(rect.center + const Offset(24, 9));
      await tester.pump();
      await drag.cancel();
      await tester.pump();
      expect(frame.matches(await _frame(tester), image), isTrue,
          reason:
              'a cancelled drag restores both the draft crop and the idle frame');
    });
  }

  for (final reduced in [false, true]) {
    testWidgets(
        'grid appears on drag, re-enters cleanly and never reaches the exported pixels (reduce motion $reduced)',
        (tester) async {
      final fixture = EditorFixture();
      await tester.runAsync(
          () => fixture.create(color: _dark, width: 120, height: 120));
      addTearDown(fixture.dispose);
      PhotoEditResult? output;
      await _openCrop(tester, fixture,
          reduceMotion: reduced, onResult: (item) => output = item);
      final image = tester.getRect(control('canvas'));
      Future<List<int>> strengths() async =>
          (await _frame(tester)).thirds(image, 32);
      expect(await strengths(), everyElement(lessThanOrEqualTo(2)));
      await tester.tapAt(image.center);
      await tester.pump();
      expect(await strengths(), everyElement(lessThanOrEqualTo(2)));

      var drag = await _drag(tester, image.center, const Offset(44, 0));
      final active = await strengths();
      expect(active, everyElement(greaterThan(20)));
      await drag.up();
      await tester.pump();
      if (reduced) {
        expect(await strengths(), everyElement(lessThanOrEqualTo(2)));
      } else {
        await tester.pump(const Duration(milliseconds: 130));
        final fading = await strengths();
        for (int i = 0; i < active.length; i++) {
          expect(fading[i], inInclusiveRange(3, active[i] - 3));
        }
      }
      drag = await _drag(tester, image.center, const Offset(-46, 0));
      expect(await strengths(), active);
      await drag.up();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 340));
      expect(await strengths(), everyElement(lessThanOrEqualTo(2)));
      if (!reduced) {
        drag = await _drag(tester, image.center, const Offset(36, 0));
        await drag.up();
        await tester.pump();
        await tester.tap(control('crop'));
        await tester.pump();
        await tester.tap(control('crop'));
        await tester.pump();
        expect(await strengths(), everyElement(lessThanOrEqualTo(2)));
      }

      // Save while a normal-motion grid is still fading. The output must
      // contain neither grid strokes nor frame/handles, including the edges.
      drag = await _drag(tester, image.center, const Offset(0, 46));
      await drag.up();
      await tester.pump();
      await tester.tap(control('apply'));
      await fixture.waitFor(tester, () => output != null);
      final actual = await tester.runAsync(() async {
        final codec = await ui
            .instantiateImageCodec(await File(output!.path).readAsBytes());
        final info = await codec.getNextFrame();
        try {
          return await info.image
              .toByteData(format: ui.ImageByteFormat.rawRgba);
        } finally {
          info.image.dispose();
          codec.dispose();
        }
      });
      final rgba = actual!.buffer
          .asUint8List(actual.offsetInBytes, actual.lengthInBytes);
      expect([output!.width, output!.height], [120, 120]);
      for (var i = 0; i < rgba.length; i += 4) {
        if (rgba[i] != 32 ||
            rgba[i + 1] != 32 ||
            rgba[i + 2] != 32 ||
            rgba[i + 3] != 255) {
          fail(
              'The editor overlay reached exported pixel ${i ~/ 4}: ${rgba.sublist(i, i + 4)}');
        }
      }
    });
  }

  for (final edge in ['left', 'top', 'right', 'bottom']) {
    for (final sign in [-1, 1]) {
      testWidgets('$edge midpoint can move independently in direction $sign',
          (tester) async {
        final fixture = EditorFixture();
        await tester.runAsync(
            () => fixture.create(color: _dark, width: 120, height: 120));
        addTearDown(fixture.dispose);
        PhotoEditResult? output;
        await _openCrop(tester, fixture,
            preset: _inset, onResult: (item) => output = item);
        final image = tester.getRect(control('canvas'));
        final crop = _fromImage(image, _inset);
        final start = switch (edge) {
          'left' => crop.centerLeft,
          'top' => crop.topCenter,
          'right' => crop.centerRight,
          _ => crop.bottomCenter
        };
        final horizontal = edge == 'left' || edge == 'right';
        // Include tangential motion. It must not drag the entire rectangle.
        final delta =
            horizontal ? Offset(sign * 36.0, 8) : Offset(-8, sign * 36.0);
        final drag = await _drag(tester, start, delta);
        await drag.up();
        await tester.pump();
        await tester.tap(control('apply'));
        await fixture.waitFor(tester, () => output != null);
        final result = output!.recipe.crop;
        for (final (name, original, updated) in [
          ('left', _inset.left, result.left),
          ('right', _inset.right, result.right),
          ('top', _inset.top, result.top),
          ('bottom', _inset.bottom, result.bottom),
        ]) {
          final adjustment = name == edge
              ? (horizontal ? delta.dx / image.width : delta.dy / image.height)
              : 0.0;
          expect(updated, closeTo(original + adjustment, .005),
              reason: '$name after moving $edge');
        }
      });
    }
  }
}
