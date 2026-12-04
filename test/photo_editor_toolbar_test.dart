import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_photo_kit/src/api/photo_picker_options.dart';
import 'package:live_photo_kit/src/media/photo_edit.dart';

import 'support/photo_editor_fixture.dart';

void main() {
  late EditorFixture fixture;
  setUp(() async {
    fixture = EditorFixture();
    await fixture.create();
  });
  tearDown(() => fixture.dispose());
  for (final (label, options) in [
    ('default', const PhotoPickerOptions()),
    ('drawing only', const PhotoPickerOptions(allowDoodle: true)),
    ('text only', const PhotoPickerOptions(allowText: true)),
  ]) {
    testWidgets('editor toolbar respects $label annotation policy',
        (tester) async {
      await fixture.open(tester,
          size: const Size(390, 760),
          insets: EdgeInsets.zero,
          textScale: 1,
          options: options);
      expect(
          control('draw'), options.allowDoodle ? findsOneWidget : findsNothing);
      expect(
          control('text'), options.allowText ? findsOneWidget : findsNothing);
      expect(control('crop').hitTestable(), findsOneWidget);
    });
  }

  for (final (name, size, insets, textScale) in [
    (
      'compact portrait',
      const Size(320, 568),
      const EdgeInsets.fromLTRB(0, 24, 0, 22),
      2.0
    ),
    (
      'landscape',
      const Size(640, 320),
      const EdgeInsets.fromLTRB(32, 10, 30, 18),
      2.5
    ),
  ]) {
    testWidgets(
        '$name respects safe areas and keeps tools reachable at large text',
        (tester) async {
      await fixture.open(tester,
          size: size,
          insets: insets,
          textScale: textScale,
          options:
              const PhotoPickerOptions(allowDoodle: true, allowText: true));
      final safe = insets.deflateRect(Offset.zero & size);
      final cancel = tester.getRect(control('cancel'));
      final apply = tester.getRect(control('apply'));
      final undo = tester.getRect(find.byTooltip('撤销'));
      final redo = tester.getRect(find.byTooltip('重做'));
      for (final box in [cancel, undo, redo, apply]) {
        expect(safe.contains(box.center), isTrue);
        expect(box.left, greaterThanOrEqualTo(safe.left));
        expect(box.top, greaterThanOrEqualTo(safe.top));
        expect(box.right, lessThanOrEqualTo(safe.right));
        expect(box.bottom, lessThanOrEqualTo(safe.bottom));
      }
      expect(cancel.center.dx, lessThan(safe.center.dx));
      expect([cancel, undo, redo].every((r) => r.center.dy < safe.top + 50),
          isTrue);
      expect(apply.center.dx, greaterThan(safe.center.dx));
      expect(apply.center.dy, greaterThan(safe.bottom - 62));
      expect(control('apply').hitTestable(), findsOneWidget);
      expect(find.bySemanticsLabel(RegExp(r'AI|人工智能', caseSensitive: false)),
          findsNothing);
      expect(find.text('1:1'), findsNothing);
      expect(control('reset'), findsNothing);
      for (final (tool, label) in [
        ('draw', '涂鸦'),
        ('text', '文字'),
        ('crop', '裁剪'),
        ('mirror', '镜像'),
        ('rotate', '旋转'),
      ]) {
        final button = control(tool);
        await tester.ensureVisible(button);
        expect(button.hitTestable(), findsOneWidget);
        expect(find.byTooltip(label), findsOneWidget);
      }
      await tester.tap(control('crop'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('1:1'));
      expect(find.text('1:1').hitTestable(), findsOneWidget);
      final ratioLabel = tester.widget<RichText>(find.descendant(
          of: find.text('1:1'), matching: find.byType(RichText)));
      expect(ratioLabel.text.style?.color, const Color(0xff02c160));
      expect(tester.widget<IconButton>(control('crop')).color,
          const Color(0xff02c160));
      expect(control('reset'), findsOneWidget);
      expect(control('apply').hitTestable(), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets(
      'undo and redo affect the file returned by the bottom confirmation',
      (tester) async {
    PhotoEditResult? output;
    await fixture.open(tester,
        size: const Size(390, 760),
        insets: const EdgeInsets.symmetric(vertical: 22),
        textScale: 1,
        onResult: (result) => output = result);
    bool historyEnabled(String name) =>
        tester.getSemantics(control(name)).hasFlag(ui.SemanticsFlag.isEnabled);
    expect(historyEnabled('undo'), isFalse);
    expect(historyEnabled('redo'), isFalse);
    await tester.tap(control('rotate'));
    await tester.pump();
    expect(historyEnabled('undo'), isTrue);
    await tester.tap(find.byTooltip('撤销'));
    await tester.pump();
    expect(historyEnabled('undo'), isFalse);
    expect(historyEnabled('redo'), isTrue);
    await tester.tap(find.byTooltip('重做'));
    await tester.pump();
    expect(historyEnabled('redo'), isFalse);
    await tester.tap(control('crop'));
    await tester.pumpAndSettle();
    await tester.tap(control('reset'));
    await tester.pump();
    await tester.tap(find.byTooltip('撤销'));
    await tester.pump();
    await tester.tap(control('apply'));
    await fixture.waitFor(tester, () => output != null);
    expect(output!.recipe.quarterTurns, 1);
    expect([output!.width, output!.height], [40, 80]);
    expect(File(output!.path).lengthSync(), output!.bytes);
    expect(output!.path, isNot(fixture.original.stillPath));
  });

  testWidgets(
      'default canvas drag leaves the source untouched and cancel returns immediately',
      (tester) async {
    var returned = false;
    await fixture.open(tester,
        size: const Size(390, 760),
        insets: EdgeInsets.zero,
        textScale: 1, onResult: (result) {
      expect(result, isNull);
      returned = true;
    });
    final canvas = control('canvas');
    await tester.dragFrom(
        tester.getTopLeft(canvas) + const Offset(2, 2), const Offset(46, 15));
    await tester.pump();
    await tester.tap(control('cancel'));
    await tester.pumpAndSettle();
    expect(find.text('放弃本次修改？'), findsNothing);
    expect(returned, isTrue);
    expect(fixture.root.listSync().whereType<File>().single.path,
        fixture.original.stillPath);
  });

  for (final systemBack in [false, true]) {
    testWidgets(
        '${systemBack ? 'system back' : 'cancel'} exits a changed draft immediately',
        (tester) async {
      final results = <PhotoEditResult?>[];
      await fixture.open(tester,
          size: const Size(390, 760),
          insets: EdgeInsets.zero,
          textScale: 1,
          onResult: results.add);
      final file = File(fixture.original.stillPath!);
      final before = file.readAsBytesSync();
      await tester.tap(control('rotate'));
      await tester.pump();
      if (systemBack) {
        await tester.binding.handlePopRoute();
      } else {
        await tester.tap(control('cancel'));
      }
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      expect(find.text('Open editor').hitTestable(), findsOneWidget);
      expect(results, [null]);
      expect(
          fixture.root.listSync(recursive: true).whereType<File>().single.path,
          file.path);
      expect(file.readAsBytesSync(), before);
    });
  }
}
