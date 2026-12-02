import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_photo_kit/src/media/media_bridge.dart';
import 'package:live_photo_kit/src/ui/captured_photo_strip.dart';
import 'package:live_photo_kit/src/ui/media_style.dart';

Future<Uint8List> _pixels(WidgetTester tester) async {
  final region = tester.renderObject<RenderRepaintBoundary>(
      find.byKey(const Key('thumbnail-pixels')));
  final image = region.toImageSync();
  try {
    final bytes = await tester
        .runAsync(() => image.toByteData(format: ui.ImageByteFormat.rawRgba));
    return bytes!.buffer.asUint8List(bytes.offsetInBytes, bytes.lengthInBytes);
  } finally {
    image.dispose();
  }
}

class _Thumbnail extends StatefulWidget {
  const _Thumbnail();

  @override
  State<_Thumbnail> createState() => _ThumbnailState();
}

class _ThumbnailState extends State<_Thumbnail> {
  var selected = false;
  @override
  Widget build(BuildContext context) => RepaintBoundary(
        key: const Key('thumbnail-pixels'),
        child: SizedBox(
          width: 120,
          child: CapturedPhotoStrip(
            captures: const [SelectedAsset(id: 'capture', name: '照片')],
            selectedIds: selected ? {'capture'} : {},
            showCamera: false,
            canCapture: false,
            onCapture: () {},
            onPreview: (_) {},
            onToggle: (_) => setState(() => selected = !selected),
          ),
        ),
      );
}

void main() {
  testWidgets('pressing a grid check preserves every pixel until release',
      (tester) async {
    await tester.pumpWidget(MaterialApp(
        theme: MediaStyle.theme,
        home: const Scaffold(body: Center(child: _Thumbnail()))));
    final handle = find.byType(MediaSelectionCorner);
    final position = tester.getCenter(find.byType(MediaGridCheck));
    for (final expected in [false, true]) {
      final baseline = await _pixels(tester);
      final gesture = await tester.startGesture(position);
      await tester.pump();
      for (final duration in [30, 100, 300]) {
        await tester.pump(Duration(milliseconds: duration));
        expect(listEquals(await _pixels(tester), baseline), isTrue,
            reason:
                'holding a ${expected ? "selected" : "clear"} check changed thumbnail pixels');
      }
      await gesture.up();
      await tester.pumpAndSettle();
      expect(tester.widget<MediaSelectionCorner>(handle).order,
          expected ? isNull : 1);
      expect(listEquals(await _pixels(tester), baseline), isFalse);
      expect(
          tester
              .getSemantics(handle)
              .getSemanticsData()
              .hasAction(ui.SemanticsAction.tap),
          isTrue);
    }
  });

  testWidgets('keyboard focus remains visible and can toggle the thumbnail',
      (tester) async {
    await tester.pumpWidget(MaterialApp(
        theme: MediaStyle.theme,
        home: const Scaffold(body: Center(child: _Thumbnail()))));
    final baseline = await _pixels(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pumpAndSettle();
    expect(listEquals(await _pixels(tester), baseline), isFalse,
        reason: 'keyboard focus should still be visible on the thumbnail');
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(
        tester
            .widget<MediaSelectionCorner>(find.byType(MediaSelectionCorner))
            .order,
        1);
  });
}
