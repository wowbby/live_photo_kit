import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_photo_kit/src/ui/first_album_grid.dart';

class _Visit {
  final keys = [Object(), Object()];
  int presentations = 0, selections = 0, batches = 0;
  final tile = const Key('first-grid-tile');

  Widget grid({String album = 'all', bool presented = false}) => MaterialApp(
        home: FirstAlbumGrid(
          album: album,
          alreadyPresented: presented,
          onPresented: () => presentations++,
          thumbnailKeys: (viewport) {
            batches++;
            return keys;
          },
          child: Semantics(
            label: 'First photo',
            child: GestureDetector(
              key: tile,
              behavior: HitTestBehavior.opaque,
              onTap: () => selections++,
            ),
          ),
        ),
      );

  double opacity(WidgetTester tester) => tester
      .widget<Opacity>(find.descendant(
          of: find.byType(FirstAlbumGrid), matching: find.byType(Opacity)))
      .opacity;

  void cacheFrame(Object key) {
    final recorder = ui.PictureRecorder();
    ui.Canvas(recorder).drawColor(Colors.red, BlendMode.src);
    final picture = recorder.endRecording();
    final image = picture.toImageSync(1, 1);
    picture.dispose();
    PaintingBinding.instance.imageCache.putIfAbsent(
        key,
        () => OneFrameImageStreamCompleter(
            Future.value(ImageInfo(image: image))));
    addTearDown(() => PaintingBinding.instance.imageCache.evict(key));
  }
}

void main() {
  testWidgets(
      'reveals the first viewport together after all decoded frames are cached',
      (tester) async {
    final visit = _Visit();
    await tester.pumpWidget(visit.grid());
    expect(visit.opacity(tester), 0);
    visit.cacheFrame(visit.keys.first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
    expect(visit.opacity(tester), 0);
    visit.cacheFrame(visit.keys.last);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
    expect(visit.opacity(tester), 1);
    expect(visit.presentations, 1);
    expect(visit.batches, 1);
  });

  testWidgets('already cached thumbnails are shown on the first frame',
      (tester) async {
    final visit = _Visit();
    visit.keys.forEach(visit.cacheFrame);
    await tester.pump();
    await tester.pumpWidget(visit.grid());
    expect(visit.opacity(tester), 1);
    expect(visit.presentations, 1);
  });

  testWidgets(
      'slow or unavailable thumbnails are revealed after at most 200 ms',
      (tester) async {
    final visit = _Visit();
    await tester.pumpWidget(visit.grid());
    await tester.pump(const Duration(milliseconds: 199));
    expect(visit.opacity(tester), 0);
    await tester.pump(const Duration(milliseconds: 1));
    expect(visit.opacity(tester), 1);
    expect(visit.presentations, 1);
  });

  testWidgets('the first touch reveals hidden tiles without activating them',
      (tester) async {
    final semantics = tester.ensureSemantics();
    final visit = _Visit();
    await tester.pumpWidget(visit.grid());
    expect(find.bySemanticsLabel('First photo'), findsNothing);
    await tester.tapAt(tester.getCenter(find.byKey(visit.tile)));
    await tester.pump();
    expect(visit.opacity(tester), 1);
    expect(visit.selections, 0);
    expect(find.bySemanticsLabel('First photo'), findsOneWidget);
    await tester.tap(find.byKey(visit.tile));
    expect(visit.selections, 1);
    expect(visit.presentations, 1);
    semantics.dispose();
  });

  testWidgets('album change, accessibility and an empty viewport skip the wait',
      (tester) async {
    final switching = _Visit();
    await tester.pumpWidget(switching.grid());
    await tester.pumpWidget(switching.grid(album: 'another'));
    expect(switching.opacity(tester), 1);
    expect(switching.presentations, 1);
    await tester.pumpWidget(const SizedBox());
    final accessible = _Visit();
    await tester.pumpWidget(accessible.grid(presented: true));
    expect(accessible.opacity(tester), 1);
    expect(accessible.batches, 0);
    await tester.pumpWidget(const SizedBox());
    final empty = _Visit()..keys.clear();
    await tester.pumpWidget(empty.grid());
    expect(empty.opacity(tester), 1);
    expect(empty.presentations, 1);
  });
}
