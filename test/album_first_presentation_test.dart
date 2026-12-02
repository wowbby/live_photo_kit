import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_photo_kit/src/ui/album_first_presentation.dart';
import 'package:live_photo_kit/src/ui/media_style.dart';

class _Frame extends ImageProvider<_Frame> {
  final decoded = Completer<ImageInfo>();
  @override
  Future<_Frame> obtainKey(ImageConfiguration configuration) =>
      SynchronousFuture(this);
  @override
  ImageStreamCompleter loadImage(_Frame key, ImageDecoderCallback decode) =>
      OneFrameImageStreamCompleter(decoded.future);

  void complete(Color color) {
    final record = ui.PictureRecorder();
    Canvas(record).drawColor(color, BlendMode.src);
    final picture = record.endRecording();
    decoded.complete(ImageInfo(image: picture.toImageSync(1, 1)));
    picture.dispose();
    addTearDown(() => evict());
  }
}

class _Screen {
  final a = _Frame(), b = _Frame(), outside = _Frame();
  final cloud = ValueNotifier(false);
  int shown = 0;
  static const pixels = ValueKey('group raster');
  Widget build({String album = 'recent', bool accessible = false}) =>
      MaterialApp(
        home: Center(
            child: SizedBox(
          width: 100,
          height: 80,
          child: RepaintBoundary(
              key: pixels,
              child: AlbumFirstPresentation(
                album: album,
                insets: const EdgeInsets.only(bottom: 20),
                alreadyShown: accessible,
                onShown: () => shown++,
                child: Stack(children: [
                  cell(a, 0, 0), cell(b, 20, 0),
                  // This real cell is mounted in the scroll cache but hidden by the toolbar.
                  cell(outside, 0, 60),
                  Positioned(
                      left: 40,
                      top: 0,
                      width: 20,
                      height: 20,
                      child: AlbumFirstCell(
                          child: ValueListenableBuilder(
                              valueListenable: cloud,
                              builder: (context, remote, _) {
                                if (remote) {
                                  AlbumFirstCell.showIndependently(context);
                                }
                                return ColoredBox(
                                    color: remote
                                        ? const Color(0xff0000ff)
                                        : MediaStyle.surface);
                              }))),
                ]),
              )),
        )),
      );
  Widget cell(_Frame frame, double x, double y) => Positioned(
        left: x,
        top: y,
        width: 20,
        height: 20,
        child: AlbumFirstCell(
            child: ColoredBox(
                color: MediaStyle.surface,
                child: Image(
                  image: frame,
                  fit: BoxFit.cover,
                  frameBuilder: (context, child, index, _) {
                    if (index != null) AlbumFirstCell.thumbnailReady(context);
                    return child;
                  },
                ))),
      );

  Future<List<Color>> sample(WidgetTester tester) async {
    final image = tester
        .renderObject<RenderRepaintBoundary>(find.byKey(pixels))
        .toImageSync();
    try {
      final bytes = (await tester.runAsync(() => image.toByteData()))!;
      return [
        for (final x in [10, 30, 50])
          Color.fromARGB(
              255,
              bytes.getUint8((10 * image.width + x) * 4),
              bytes.getUint8((10 * image.width + x) * 4 + 1),
              bytes.getUint8((10 * image.width + x) * 4 + 2))
      ];
    } finally {
      image.dispose();
    }
  }
}

void main() {
  testWidgets(
      'visible local frames replace surfaces together without waiting on cloud or hidden rows',
      (tester) async {
    final grid = _Screen();
    await tester.pumpWidget(grid.build());
    expect(await grid.sample(tester), List.filled(3, MediaStyle.surface));
    grid.cloud.value = true;
    grid.b.complete(const Color(0xff00ff00));
    await tester.pump();
    await tester.pump();
    expect(await grid.sample(tester),
        [MediaStyle.surface, MediaStyle.surface, const Color(0xff0000ff)]);
    grid.a.complete(const Color(0xffff0000));
    await tester.pump();
    await tester.pumpAndSettle(const Duration(milliseconds: 1));
    expect(grid.shown, 1);
    expect(await grid.sample(tester), [
      const Color(0xffff0000),
      const Color(0xff00ff00),
      const Color(0xff0000ff)
    ]);
    expect(grid.shown, 1);
    expect(grid.outside.decoded.isCompleted, isFalse);
  });

  testWidgets(
      'the normal burst is released together when one visible asset stalls',
      (tester) async {
    final grid = _Screen();
    await tester.pumpWidget(grid.build());
    // The third visible asset never reports local readiness or cloud progress.
    // A second good image arrives near the end of the first idle window.
    grid.a.complete(const Color(0xffff0000));
    await tester.pump();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 65));
    grid.b.complete(const Color(0xff00ff00));
    await tester.pump();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 60));
    expect(await grid.sample(tester), List.filled(3, MediaStyle.surface));
    await tester.pump(const Duration(milliseconds: 20));
    expect(await grid.sample(tester),
        [const Color(0xffff0000), const Color(0xff00ff00), MediaStyle.surface]);
    expect(grid.shown, 1);
  });

  testWidgets(
      'a stalled local resource cannot indefinitely cover decoded photos',
      (tester) async {
    final grid = _Screen();
    await tester.pumpWidget(grid.build());
    grid.a.complete(const Color(0xffff0000));
    await tester.pump();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 111));
    expect((await grid.sample(tester)).first, const Color(0xffff0000));
    expect(grid.shown, 1);
  });

  testWidgets(
      'unresponsive media checks always release the first batch by its hard deadline',
      (tester) async {
    final grid = _Screen();
    await tester.pumpWidget(grid.build());
    await tester.pump(const Duration(milliseconds: 319));
    expect(grid.shown, 0);
    await tester.pump(const Duration(milliseconds: 1));
    expect(grid.shown, 1);
  });

  testWidgets(
      'touch, switched albums, accessibility and disposal bypass the initial batch',
      (tester) async {
    final grid = _Screen();
    await tester.pumpWidget(grid.build());
    grid.a.complete(const Color(0xffff0000));
    await tester.pump();
    await tester.pump();
    final pointer = await tester.startGesture(
        tester.getTopLeft(find.byKey(_Screen.pixels)) + const Offset(12, 12));
    await tester.pump();
    expect((await grid.sample(tester)).first, const Color(0xffff0000));
    await pointer.up();
    expect(grid.shown, 1);
    await tester.pumpWidget(const SizedBox());
    final next = _Screen();
    await tester.pumpWidget(next.build());
    await tester.pumpWidget(next.build(album: 'second'));
    expect(next.shown, 1);
    await tester.pumpWidget(const SizedBox());
    final accessible = _Screen();
    await tester.pumpWidget(accessible.build(accessible: true));
    accessible.a.complete(const Color(0xffff0000));
    await tester.pump();
    await tester.pump();
    expect((await accessible.sample(tester)).first, const Color(0xffff0000));
    await tester.pumpWidget(const SizedBox());
    final closing = _Screen();
    await tester.pumpWidget(closing.build());
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
    expect(closing.shown, 0);
  });
}
