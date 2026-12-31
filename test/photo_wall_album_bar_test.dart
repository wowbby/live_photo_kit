import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_photo_kit/src/ui/photo_wall_album_style.dart';

void main() {
  final upload = find.byKey(const Key('album-confirm'));
  final preview = find.byKey(const Key('album-preview'));

  Future<void> showBar(WidgetTester tester, int count,
      {double width = 375, double scale = 1}) async {
    await tester.pumpWidget(MaterialApp(
      theme: PhotoWallAlbumStyle.theme,
      home: MediaQuery(
        data: MediaQueryData(
            size: Size(width, 812), textScaler: TextScaler.linear(scale)),
        child: Scaffold(
          body: Align(
            child: SizedBox(
              width: width,
              child: PhotoWallAlbumBar(
                count: count,
                onPreview: count == 0 ? null : () {},
                onUpload: count == 0 ? null : () {},
              ),
            ),
          ),
        ),
      ),
    ));
    await tester.pumpAndSettle();
  }

  Finder labelOf(Finder button) =>
      find.descendant(of: button, matching: find.byType(RichText));

  testWidgets('upload and its compact count are one centered, accessible label',
      (tester) async {
    for (final count in [0, 1, 2, 9]) {
      await showBar(tester, count);
      final label = labelOf(upload);
      final span = tester.widget<RichText>(label).text;
      expect(
          tester.getSemantics(upload).label, count == 0 ? '上传' : '上传（$count）');
      expect(span.toPlainText(includeSemanticsLabels: false),
          count == 0 ? '上传' : '上传\u00a0\u00a0($count)');
      final center = tester.getCenter(label) - tester.getCenter(upload);
      expect(center.distance, lessThan(1));
      expect(tester.widget<FilledButton>(upload).enabled, count != 0);
      expect(
          tester.widget<FilledButton>(upload).style!.minimumSize!.resolve({}),
          const Size(95, 34));
    }
  });

  testWidgets('both actions use the same proportional type on phone widths',
      (tester) async {
    for (final width in [360.0, 375.0, 390.0, 414.0, 440.0]) {
      await showBar(tester, 2, width: width);
      final a = tester.widget<RichText>(labelOf(upload)).text.style!;
      final b = tester.widget<RichText>(labelOf(preview)).text.style!;
      expect(a.fontSize, b.fontSize);
      expect(a.fontWeight, FontWeight.w500);
      expect(a.fontSize! / width, closeTo(15 / 375, .002));
      if (width == 375) expect(a.fontSize, 15);
    }
  });

  testWidgets('floor and cap respect accessibility scaling and bar height',
      (tester) async {
    for (final width in [320.0, 768.0]) {
      await showBar(tester, 9, width: width, scale: 2);
      final label = tester.widget<RichText>(labelOf(upload));
      final fontSize = label.text.style!.fontSize!;
      expect(fontSize, width == 320 ? 14 : 17);
      expect(label.textScaler.scale(fontSize), fontSize * 2);
      final bar = tester.getSize(find.byType(PhotoWallAlbumBar));
      expect(bar.height, closeTo(fontSize * 2 * 1.3 + 28, .01));
      expect(tester.takeException(), isNull);
    }
  });
}
