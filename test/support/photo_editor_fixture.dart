import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_photo_kit/src/api/photo_picker_options.dart';
import 'package:live_photo_kit/src/media/media_asset.dart';
import 'package:live_photo_kit/src/media/media_bridge.dart';
import 'package:live_photo_kit/src/media/photo_edit.dart';
import 'package:live_photo_kit/src/ui/photo_editor_screen.dart';

class _EditorBridge extends MediaBridge {
  _EditorBridge(this.root, this.options);
  @override
  final PhotoPickerOptions options;
  final Directory root;

  @override
  Future<Directory> exportDirectory() async => root;
}

Finder control(String name) => find.byKey(Key('editor-$name'));

class EditorFixture {
  late Directory root;
  late MediaAsset original;
  late Size sourceSize;
  Future<void> create(
      {Color color = Colors.blue, int width = 80, int height = 40}) async {
    sourceSize = Size(width.toDouble(), height.toDouble());
    root = await Directory.systemTemp.createTemp('photo-editor-');
    final recorder = ui.PictureRecorder();
    Canvas(recorder).drawColor(color, BlendMode.src);
    final picture = recorder.endRecording();
    final image = await picture.toImage(width, height);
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
  }

  Future<void> dispose() async {
    await root.delete(recursive: true);
  }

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
    PhotoEditRecipe? initialRecipe,
    bool reduceMotion = false,
    PhotoPickerOptions options = const PhotoPickerOptions(),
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
          disableAnimations: reduceMotion,
        ),
        child: RepaintBoundary(
            key: const Key('editor-test-surface'), child: child!),
      ),
      home: Builder(
          builder: (context) => Scaffold(
                  body: TextButton(
                onPressed: () async {
                  final result = await Navigator.push<PhotoEditResult>(
                      context,
                      MaterialPageRoute(
                        builder: (_) => PhotoEditorScreen(
                          bridge: _EditorBridge(root, options),
                          selected: const SelectedAsset(
                              id: 'sample', name: 'sample.png'),
                          original: original,
                          initialEdit: initialRecipe == null
                              ? null
                              : PhotoEditResult(
                                  sourceAssetId: 'sample',
                                  path: original.stillPath!,
                                  width: (sourceSize.width *
                                          initialRecipe.crop.width)
                                      .round(),
                                  height: (sourceSize.height *
                                          initialRecipe.crop.height)
                                      .round(),
                                  bytes: File(original.stillPath!).lengthSync(),
                                  sourceSha256: '',
                                  recipe: initialRecipe,
                                ),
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
}
