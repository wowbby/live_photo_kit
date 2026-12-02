import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_photo_kit/src/media/media_asset.dart';
import 'package:live_photo_kit/src/media/media_bridge.dart';
import 'package:live_photo_kit/src/media/photo_edit.dart';
import 'package:live_photo_kit/src/ui/photo_editor_screen.dart';

class _EditorBridge extends MediaBridge {
  _EditorBridge(this.root);
  final Directory root;

  @override
  Future<Directory> exportDirectory() async => root;
}

Finder control(String name) => find.byKey(Key('editor-$name'));

void main() {
  late Directory root;
  late MediaAsset original;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('photo-toolbar-');
    final recorder = ui.PictureRecorder();
    Canvas(recorder).drawColor(Colors.blue, BlendMode.src);
    final picture = recorder.endRecording();
    final image = await picture.toImage(80, 40);
    final data = await image.toByteData(format: ui.ImageByteFormat.png);
    image.dispose();
    picture.dispose();
    final file = await File('${root.path}/source.png')
        .writeAsBytes(data!.buffer.asUint8List());
    original = MediaAsset.fromMap({
      'assetId': 'sample',
      'format': 'still',
      'status': 'still',
      'stillPath': file.path,
      'resources': [
        {
          'path': file.path,
          'name': 'sample.png',
          'role': 'originalPhoto',
          'mimeType': 'image/png',
          'isOriginal': true,
          'bytes': await file.length(),
        }
      ]
    });
  });
  tearDown(() => root.delete(recursive: true));

  Future<void> waitFor(WidgetTester tester, bool Function() condition) async {
    for (var i = 0; i < 100 && !condition(); i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump(const Duration(milliseconds: 30));
    }
    expect(condition(), isTrue);
  }

  Future<void> open(
    WidgetTester tester, {
    required Size size,
    required EdgeInsets insets,
    required double textScale,
    ValueChanged<PhotoEditResult?>? onResult,
  }) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(MaterialApp(
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(
          padding: insets,
          viewPadding: insets,
          textScaler: TextScaler.linear(textScale),
        ),
        child: child!,
      ),
      home: Builder(
          builder: (context) => Scaffold(
                  body: TextButton(
                onPressed: () async {
                  final result = await Navigator.push<PhotoEditResult>(
                      context,
                      MaterialPageRoute(
                        builder: (_) => PhotoEditorScreen(
                          bridge: _EditorBridge(root),
                          selected: const SelectedAsset(
                              id: 'sample', name: 'sample.png'),
                          original: original,
                        ),
                      ));
                  onResult?.call(result);
                },
                child: const Text('Open editor'),
              ))),
    ));
    await tester.tap(find.text('Open editor'));
    await tester.pump();
    await waitFor(tester, () => control('canvas').evaluate().isNotEmpty);
    await tester.pumpAndSettle();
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
      await open(tester, size: size, insets: insets, textScale: textScale);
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
      expect(control('reset'), findsOneWidget);
      expect(control('apply').hitTestable(), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets(
      'undo and redo affect the file returned by the bottom confirmation',
      (tester) async {
    PhotoEditResult? output;
    await open(tester,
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
    await waitFor(tester, () => output != null);
    expect(output!.recipe.quarterTurns, 1);
    expect([output!.width, output!.height], [40, 80]);
    expect(File(output!.path).lengthSync(), output!.bytes);
    expect(output!.path, isNot(original.stillPath));
  });

  testWidgets(
      'default canvas drag leaves the source untouched and cancel returns immediately',
      (tester) async {
    var returned = false;
    await open(tester,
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
    expect(root.listSync().whereType<File>().single.path, original.stillPath);
  });

  for (final systemBack in [false, true]) {
    testWidgets(
        '${systemBack ? 'system back' : 'cancel'} exits a changed draft immediately',
        (tester) async {
      final results = <PhotoEditResult?>[];
      await open(tester,
          size: const Size(390, 760),
          insets: EdgeInsets.zero,
          textScale: 1,
          onResult: results.add);
      final file = File(original.stillPath!);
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
      expect(root.listSync(recursive: true).whereType<File>().single.path,
          file.path);
      expect(file.readAsBytesSync(), before);
    });
  }
}
