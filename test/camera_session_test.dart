import 'dart:convert';
import 'dart:io';
import 'dart:ui' show DisplayFeature, DisplayFeatureType, DisplayFeatureState;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_photo_kit/live_photo_kit.dart';

void main() {
  const channel = MethodChannel('live_photo_kit/media');
  const apply = Key('editor-apply');
  final pixels = base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=');
  late Directory root;
  late BuildContext context;
  final calls = <MethodCall>[];
  final captures = <Map>[];
  final saved = <String>[];
  bool cancel = false;
  bool saveSuccess = true;
  int? duration;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('camera-session-');
    calls.clear();
    captures.clear();
    saved.clear();
    duration = null;
    cancel = false;
    saveSuccess = true;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (call.method == 'getExportDirectory') return root.path;
      final args = call.arguments as Map;
      switch (call.method) {
        case 'capturePhoto':
          captures.add(args);
          if (cancel) return null;
          final cover = File(args['destinationPath'] as String);
          await cover.writeAsBytes(pixels);
          final movie = duration == null
              ? null
              : File(args['videoDestinationPath'] as String);
          await movie?.writeAsBytes([1, 2, 3]);
          return {
            'path': (movie ?? cover).path,
            'mimeType': movie == null ? 'image/png' : 'video/mp4',
            'bytes': await (movie ?? cover).length(),
            'width': 1,
            'height': 1,
            if (movie != null) ...{
              'durationMs': duration,
              'videoReviewed': true,
              'hasAudio': true
            },
          };
        case 'releaseCameraCover':
          return null;
        case 'saveConfirmedMedia':
          final file = args['sourcePath'] as String;
          expect(await File(file).exists(), true);
          saved.add(file);
          return saveSuccess;
        case 'prepareLocalMedia':
          final out = File(args['outputPath'] as String);
          expect(out.path, isNot(args['sourcePath']));
          await out.writeAsBytes(args['isVideo'] == true ? [5, 6] : pixels);
          return {
            'width': 1,
            'height': 1,
            if (duration != null) ...{'durationMs': duration, 'hasAudio': true}
          };
        default:
          throw StateError('Unexpected native call: ${call.method}');
      }
    });
  });
  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    await root.delete(recursive: true);
  });

  Future<void> mount(WidgetTester tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 844);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(home: Builder(builder: (value) {
      context = value;
      return const Scaffold(body: Text('业务页面'));
    })));
  }

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 16; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  testWidgets(
      'default local camera and subsequent legacy calls have separate options',
      (tester) async {
    await tester.runAsync(() async {
      await mount(tester);
      final pending = PhotoPicker.openCamera(context);
      await settle(tester);
      expect(captures.single, containsPair('cameraSession', true));
      expect(captures.single, containsPair('saveToAlbum', false));
      expect(find.byKey(const Key('editor-crop')), findsNothing);
      expect(find.text('使用'), findsOneWidget);
      expect(
          tester
              .widget<FilledButton>(find.byKey(apply))
              .style!
              .backgroundColor!
              .resolve({}),
          const Color(0xff13bdc0));
      RawImage frame() =>
          tester.widget<RawImage>(find.byKey(const Key('editor-canvas')));
      expect(frame().fit, BoxFit.cover);
      tester.view.physicalSize = const Size(900, 660);
      await tester.pumpAndSettle();
      expect(frame().fit, BoxFit.contain);
      tester.view.physicalSize = const Size(360, 740);
      await tester.pumpAndSettle();
      expect(frame().fit, BoxFit.cover);
      await tester.tap(find.byKey(apply));
      await settle(tester);
      final result = await pending;
      expect(result.items.single.isEdited, false);
      expect(result.items.single.deliveryFiles.single.path,
          captures.single['destinationPath']);
      expect(calls.where((c) => c.method == 'prepareLocalMedia'), isEmpty);
      expect(saved, isEmpty);
      await result.dispose();
      cancel = true;
      expect(
          (await PhotoPicker.captureAndReview(context, saveToAlbum: true))
              .isCancelled,
          true);
      expect(captures.last.containsKey('cameraSession'), false);
      expect(captures.last.containsKey('retake'), false);
      expect(captures.last['saveToAlbum'], true);
    });
  });

  testWidgets('editor controls stay legible on a matching photo background',
      (tester) async {
    await tester.runAsync(() async {
      await mount(tester);
      for (final foreground in [Colors.white, Colors.black]) {
        final pending = PhotoPicker.openCamera(context,
            allowEditing: true,
            editorOptions: PhotoEditorOptions(
                foreground: foreground,
                background:
                    foreground == Colors.white ? Colors.black : Colors.white));
        await settle(tester);
        final scrim = find.byKey(const Key('editor-top-scrim'));
        final decoration =
            tester.widget<DecoratedBox>(scrim).decoration as BoxDecoration;
        final gradient = decoration.gradient! as LinearGradient;
        final rect = tester.getRect(scrim);
        final undo = find.byKey(const Key('editor-undo'));
        final retake = find.byKey(const Key('editor-cancel'));
        final button = tester.widget<IconButton>(undo);
        expect(button.onPressed, isNull);
        // Check the weakest shade under the controls, including disabled icons.
        final fade = rect.top + rect.height * gradient.stops![1];
        for (final control in [undo, retake]) {
          expect(tester.getCenter(control).dy + 12, lessThanOrEqualTo(fade));
        }
        final surface = Color.alphaBlend(gradient.colors[1], foreground);
        double contrast(Color ink) {
          final a = Color.alphaBlend(ink, surface).computeLuminance() + .05;
          final b = surface.computeLuminance() + .05;
          return a > b ? a / b : b / a;
        }

        expect(contrast(foreground), greaterThanOrEqualTo(4.5));
        expect(contrast(button.disabledColor!), greaterThanOrEqualTo(3));
        await tester.tap(find.byKey(const Key('editor-rotate')));
        await tester.pumpAndSettle();
        expect(tester.widget<IconButton>(undo).onPressed, isNotNull);
        await tester.tap(undo);
        await tester.pumpAndSettle();
        expect(tester.widget<IconButton>(undo).onPressed, isNull);
        await tester.tap(find.byKey(apply));
        await settle(tester);
        final result = await pending;
        expect(result.items.single.isEdited, isFalse);
        await result.dispose();
      }
    });
  });

  testWidgets(
      'recompute the viewfinder on every resize and respect an opaque hinge',
      (tester) async {
    await tester.runAsync(() async {
      await mount(tester);
      final pending = PhotoPicker.openCamera(context, allowEditing: true);
      await settle(tester);
      final frame = find.byKey(const Key('editor-canvas'));
      for (final size in [
        const Size(280, 590),
        const Size(512, 512),
        const Size(960, 720),
        const Size(680, 704),
        const Size(378, 275),
        const Size(720, 960),
        const Size(904, 472),
        const Size(280, 590),
      ]) {
        tester.view.physicalSize = size;
        await tester.pumpAndSettle();
        final viewport = tester.getSize(frame);
        expect(viewport.width, size.width);
        expect(viewport.height, lessThanOrEqualTo(size.height - 112));
        expect(tester.widget<RawImage>(frame).fit,
            viewport.width >= viewport.height ? BoxFit.contain : BoxFit.cover);
        expect(tester.getRect(find.byKey(apply)).bottom,
            lessThanOrEqualTo(size.height));
        expect(tester.takeException(), isNull);
      }
      tester.view.physicalSize = const Size(800, 650);
      tester.view.displayFeatures = const [
        DisplayFeature(
            bounds: Rect.fromLTWH(390, 0, 20, 650),
            type: DisplayFeatureType.hinge,
            state: DisplayFeatureState.postureFlat)
      ];
      await tester.pumpAndSettle();
      expect(tester.getRect(frame).right, lessThanOrEqualTo(390));
      expect(tester.getRect(find.byKey(apply)).right, lessThanOrEqualTo(390));
      expect(captures, hasLength(1));
      await tester.tap(find.byKey(apply));
      await settle(tester);
      await (await pending).dispose();
    });
  });

  testWidgets(
      'host route removal releases the shared picker for the next visit',
      (tester) async {
    await tester.runAsync(() async {
      await mount(tester);
      final pending = PhotoPicker.openCamera(context, saveToAlbum: true);
      await settle(tester);
      final review = ModalRoute.of(tester.element(find.byKey(apply)))!;
      Navigator.of(context).removeRoute(review);
      await settle(tester);
      expect((await pending.timeout(const Duration(seconds: 2))).isCancelled,
          isTrue);
      cancel = true;
      expect((await PhotoPicker.captureAndReview(context)).isCancelled, isTrue);
      expect(saved, isEmpty);
    });
  });

  testWidgets('review retains the save status without writing twice',
      (tester) async {
    await tester.runAsync(() async {
      await mount(tester);
      final pending = PhotoPicker.openCamera(context,
          saveToAlbum: true,
          outputOptions:
              const PhotoOutputOptions(enableImageCompression: true));
      await settle(tester);
      await tester.tap(find.byKey(apply));
      await settle(tester);
      final result = await pending;
      final reviewing = PhotoPicker.review(context, items: result.items);
      await settle(tester);
      await tester.tap(find.byKey(const Key('preview-selection-done')));
      await settle(tester);
      final reviewed = await reviewing;
      expect(reviewed.items.single.captureInfo!.savedToAlbum, true);
      expect(saved, hasLength(1));
      expect(reviewed.items.single.deliveryFiles.single.mimeType, 'image/jpeg');
      expect(calls.where((c) => c.method == 'prepareLocalMedia'), hasLength(2));
      await result.dispose();
      await reviewed.dispose();
    });
  });

  testWidgets(
      'retake discards drafts and system back never saves a cancelled shot',
      (tester) async {
    await tester.runAsync(() async {
      await mount(tester);
      final pending = PhotoPicker.openCamera(context, saveToAlbum: true);
      await settle(tester);
      await tester.tap(find.text('重拍'));
      await settle(tester);
      expect(captures.map((c) => c['retake']), [false, true]);
      expect(File(captures.first['destinationPath'] as String).existsSync(),
          false);
      cancel = true;
      await tester.binding.handlePopRoute();
      await settle(tester);
      expect((await pending).isCancelled, true);
      expect(saved, isEmpty);
      expect(await Directory('${root.path}/.photo_kit_drafts').list().toList(),
          isEmpty);
    });
  });

  testWidgets(
      'custom editor persists across resize and saves only validated output',
      (tester) async {
    await tester.runAsync(() async {
      await mount(tester);
      final validated = <String>[];
      final pending = PhotoPicker.openCamera(context,
          saveToAlbum: true,
          allowEditing: true,
          confirmText: '使用此图',
          editorOptions: const PhotoEditorOptions(
              accent: Color(0xff7546ab),
              tools: [
                PhotoEditorTool.rotate,
                PhotoEditorTool.undo,
                PhotoEditorTool.crop
              ],
              defaultCropRatio: PhotoCropRatio.portrait,
              startInCropMode: true,
              lockCropRatio: true),
          outputOptions: const PhotoOutputOptions(enableImageCompression: true),
          validateSelection: (items) async {
        expect(saved, isEmpty);
        expect(items.single.isEdited, true);
        validated.add(items.single.deliveryFiles.single.path);
      });
      await settle(tester);
      expect(find.text('使用此图'), findsOneWidget);
      expect(
          tester
              .widget<FilledButton>(find.byKey(apply))
              .style!
              .backgroundColor!
              .resolve({}),
          const Color(0xff7546ab));
      expect(find.byKey(const Key('editor-mirror')), findsNothing);
      expect(find.text('1:1'), findsNothing);
      await tester.tap(find.byKey(const Key('editor-rotate')));
      for (final size in [
        const Size(820, 610),
        const Size(640, 320),
        const Size(320, 640)
      ]) {
        tester.view.physicalSize = size;
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(
            tester
                .widget<IconButton>(find.byKey(const Key('editor-undo')))
                .onPressed,
            isNotNull);
      }
      expect(saved, isEmpty);
      await tester.tap(find.byKey(apply));
      await settle(tester);
      final result = await pending;
      final item = result.items.single;
      expect(item.captureInfo!.savedToAlbum, true);
      expect(
          item.originalFiles.single.path, captures.single['destinationPath']);
      final processed = calls
          .singleWhere((c) => c.method == 'prepareLocalMedia')
          .arguments as Map;
      expect(processed['sourcePath'], isNot(item.originalFiles.single.path));
      expect(saved.single, processed['outputPath']);
      expect(validated, saved);
      expect(item.deliveryFiles.single.path, saved.single);
      await result.dispose();
      expect(File(saved.single).existsSync(), false);
    });
  });

  testWidgets('an oversize compressed photo blocks use, saving and delivery',
      (tester) async {
    await tester.runAsync(() async {
      await mount(tester);
      bool validated = false;
      final pending = PhotoPicker.openCamera(context,
          saveToAlbum: true,
          outputOptions: const PhotoOutputOptions(
              enableImageCompression: true,
              maxImageBytes: 1), validateSelection: (items) async {
        validated = true;
      });
      await settle(tester);
      await tester.tap(find.byKey(apply));
      await settle(tester);
      expect(find.textContaining('图片压缩后仍超过 1 字节'), findsOneWidget);
      expect(saved, isEmpty);
      expect(validated, false);
      expect(
          root
              .listSync(recursive: true)
              .where((e) => e.path.contains('photo_edit_output_')),
          isEmpty);
      cancel = true;
      await tester.tap(find.text('重拍'));
      await settle(tester);
      expect((await pending).isCancelled, true);
    });
  });

  testWidgets(
      'video is reviewed natively once, compressed and save failure keeps local copy',
      (tester) async {
    await tester.runAsync(() async {
      await mount(tester);
      duration = 2000;
      saveSuccess = false;
      final pending = PhotoPicker.openCamera(context,
          captureMode: PhotoMediaMode.videoOnly,
          allowEditing: true,
          saveToAlbum: true,
          minRecordingDuration: const Duration(seconds: 1),
          maxRecordingDuration: const Duration(seconds: 3),
          outputOptions: const PhotoOutputOptions(
              enableVideoCompression: true, maxRecordingBytes: 2));
      await settle(tester);
      expect(find.byKey(apply), findsNothing);
      expect(captures.single['minRecordingDurationMs'], 1000);
      expect(captures.single['maxRecordingDurationMs'], 3000);
      final result = await pending;
      final item = result.items.single;
      expect(item.kind, PhotoKind.video);
      expect(item.videoInfo?.durationMs, 2000);
      expect(item.deliveryFiles.single.bytes, 2);
      expect(item.captureInfo!.savedToAlbum, false);
      expect(item.captureInfo!.saveError, isNotNull);
      expect(item.deliveryFiles.single.path, saved.single);
      await result.dispose();
    });
  });

  testWidgets('invalid limits are rejected before starting capture',
      (tester) async {
    await tester.runAsync(() async {
      await mount(tester);
      for (final future in [
        PhotoPicker.openCamera(context,
            minRecordingDuration: const Duration(seconds: 60)),
        PhotoPicker.openCamera(context,
            editorOptions: const PhotoEditorOptions(cropRatios: [])),
        PhotoPicker.openCamera(context,
            outputOptions: const PhotoOutputOptions(maxVideoBytes: 0)),
      ]) {
        await expectLater(future, throwsA(isA<PhotoKitException>()));
      }
      expect(calls, isEmpty);
    });
  });
}
