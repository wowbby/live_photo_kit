import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_photo_kit/src/api/photo_picker_options.dart';
import 'package:live_photo_kit/src/media/media_asset.dart';
import 'package:live_photo_kit/src/media/media_bridge.dart';
import 'package:live_photo_kit/src/ui/photo_preview_screen.dart';
import 'package:live_photo_kit/src/ui/photo_wall_album_style.dart';
import 'package:live_photo_kit/src/ui/photo_thumbnail.dart';
import 'package:live_photo_kit/src/ui/photo_wall_grid_marks.dart';
import 'package:live_photo_kit/src/ui/photo_wall_preview_motion.dart';
import 'package:photo_manager/photo_manager.dart';

class _WallBridge extends MediaBridge {
  _WallBridge({this.wall = true});
  final bool wall;

  @override
  PhotoPickerOptions get options => PhotoPickerOptions(photoWallAlbum: wall);

  @override
  Future<MediaAsset> inspect(String id, {bool refresh = false}) async =>
      MediaAsset.fromMap({
        'assetId': id,
        'format': id == 'still' ? 'still' : 'livePhoto',
        'status': 'verified'
      });
}

void main() {
  for (final limit in [1, 2]) {
    testWidgets('full wall preview disables unchecked taps at limit $limit',
        (tester) async {
      const first = SelectedAsset(id: 'first', name: 'first');
      const second = SelectedAsset(id: 'second', name: 'second');
      const third = SelectedAsset(id: 'third', name: 'third');
      final changes = <List<String>>[];
      final validations = <String>[];
      await tester.pumpWidget(MaterialApp(
          home: PhotoPreviewScreen(
        bridge: _WallBridge(),
        assets: const [first, second, third],
        initialSelection: [first, if (limit == 2) third],
        maxSelection: limit,
        autoPlayOnEntry: false,
        validateSelection: (asset, _) async => validations.add(asset.id),
        onSelectionChanged: (items) =>
            changes.add(items.map((item) => item.id).toList()),
      )));
      await tester.pumpAndSettle();
      final pages = find.byKey(const Key('photo-preview-pages'));
      final toggle = find.byKey(const Key('preview-selection-toggle'));
      final firstThumb = find.byKey(const Key('preview-thumbnail-first'));
      final secondThumb = find.byKey(const Key('preview-thumbnail-second'));
      Future<void> tap(Finder target) async {
        await tester.tap(target);
        await tester.pumpAndSettle();
      }

      // Keep the old slot, then fill the last vacancy from a different page.
      await tap(toggle);
      await tester.drag(pages, const Offset(-600, 0));
      await tester.pumpAndSettle();
      await tap(toggle);
      expect(changes.last, [if (limit == 2) 'third', 'second']);
      expect(find.byKey(const Key('preview-deselected-first')), findsOneWidget);
      await tap(firstThumb);
      expect(tester.widget<PageView>(pages).controller!.page, 1);
      expect(tester.widget<InkWell>(firstThumb).onTap, isNull);

      // Browsing still works. An unchecked page cannot replace a full selection.
      await tester.drag(pages, const Offset(600, 0));
      await tester.pumpAndSettle();
      expect(tester.widget<PageView>(pages).controller!.page, 0);
      expect(tester.widget<IconButton>(toggle).onPressed, isNull);
      await tap(toggle);
      expect(changes, hasLength(2));
      expect(validations, ['second']);
      expect(find.textContaining('最多选择'), findsNothing);

      await tap(secondThumb);
      await tap(toggle);
      await tap(firstThumb);
      expect(tester.widget<PageView>(pages).controller!.page, 0);
      await tap(toggle);
      expect(changes.last, [if (limit == 2) 'third', 'first']);
      expect(validations, ['second', 'first']);
    });
  }

  testWidgets('non-wall single selection still allows direct replacement',
      (tester) async {
    const first = SelectedAsset(id: 'first', name: 'first');
    const second = SelectedAsset(id: 'second', name: 'second');
    final changes = <String>[];
    await tester.pumpWidget(MaterialApp(
        home: PhotoPreviewScreen(
      bridge: _WallBridge(wall: false),
      assets: const [first, second],
      initialSelection: const [first],
      initialIndex: 1,
      maxSelection: 1,
      autoPlayOnEntry: false,
      onSelectionChanged: (items) => changes.add(items.single.id),
    )));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('preview-selection-toggle')));
    await tester.pumpAndSettle();
    expect(changes, ['second']);
  });

  testWidgets(
      'direct album preview shows the current photo in a temporary slot',
      (tester) async {
    const items = [
      SelectedAsset(id: 'a', name: 'A'),
      SelectedAsset(id: 'b', name: 'B'),
      SelectedAsset(id: 'c', name: 'C'),
    ];
    final changes = <List<String>>[];
    await tester.pumpWidget(MaterialApp(
        home: PhotoPreviewScreen(
      bridge: _WallBridge(),
      assets: items,
      initialIndex: 1,
      initialSelection: const [],
      autoPlayOnEntry: false,
      onEdited: (_) {},
      onSelectionChanged: (items) =>
          changes.add(items.map((item) => item.id).toList()),
    )));
    await tester.pumpAndSettle();
    final pages = find.byKey(const Key('photo-preview-pages'));
    final toggle = find.byKey(const Key('preview-selection-toggle'));
    final edit = find.byKey(const Key('preview-edit'));
    Finder thumb(String id) => find.byKey(ValueKey('preview-thumbnail-$id'));
    Finder gray(String id) => find.byKey(ValueKey('preview-deselected-$id'));
    Future<void> swipe(double distance) async {
      await tester.drag(pages, Offset(distance, 0));
      await tester.pumpAndSettle();
    }

    expect(thumb('a'), findsNothing);
    expect(thumb('c'), findsNothing);
    expect(gray('b'), findsOneWidget);
    final slot = tester.getRect(thumb('b'));
    expect(tester.widget<AppBar>(find.byType(AppBar)).title, isNull);
    expect(find.text('完成 (0)'), findsOneWidget);
    expect(tester.widget<TextButton>(edit).onPressed, isNull);

    await swipe(-600);
    expect(thumb('b'), findsNothing);
    expect(gray('c'), findsOneWidget);
    expect(tester.getRect(thumb('c')), slot);
    expect(tester.widget<AppBar>(find.byType(AppBar)).title, isNull);
    expect(find.text('完成 (0)'), findsOneWidget);
    expect(tester.widget<TextButton>(edit).onPressed, isNull);
    expect(changes, isEmpty);

    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(gray('c'), findsNothing);
    expect(thumb('c'), findsOneWidget);
    expect(tester.getRect(thumb('c')), slot);
    expect(tester.widget<TextButton>(edit).onPressed, isNotNull);
    expect(find.text('1/1'), findsOneWidget);

    await swipe(600);
    expect(thumb('c'), findsOneWidget);
    expect(gray('c'), findsNothing);
    expect(gray('b'), findsOneWidget);
    expect(tester.widget<AppBar>(find.byType(AppBar)).title, isNull);
    expect(find.text('完成 (1)'), findsOneWidget);
    await swipe(600);
    expect(thumb('b'), findsNothing);
    expect(gray('a'), findsOneWidget);
    expect(thumb('c'), findsOneWidget);
    await tester.tap(thumb('c'));
    await tester.pumpAndSettle();
    expect(thumb('a'), findsNothing);
    expect(find.text('1/1'), findsOneWidget);
    expect(changes, [
      ['c']
    ]);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    await swipe(600);
    expect(gray('c'), findsOneWidget);
    expect(tester.getRect(thumb('c')), slot);
    expect(gray('b'), findsOneWidget);
    expect(tester.widget<AppBar>(find.byType(AppBar)).title, isNull);
    expect(find.text('完成 (0)'), findsOneWidget);
    expect(changes.last, isEmpty);
  });

  testWidgets(
      'direct preview scrolls the temporary thumbnail into view on a narrow screen',
      (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 720);
    addTearDown(tester.view.reset);
    final items = List.generate(
        9, (i) => SelectedAsset(id: 'photo-$i', name: 'Photo $i'));
    final changes = <List<SelectedAsset>>[];
    await tester.pumpWidget(MaterialApp(
        home: PhotoPreviewScreen(
      bridge: _WallBridge(),
      assets: items,
      initialSelection: items.take(6).toList(),
      initialIndex: 8,
      autoPlayOnEntry: false,
      onSelectionChanged: changes.add,
    )));
    await tester.pumpAndSettle();
    final current = find.byKey(const Key('preview-thumbnail-photo-8'));
    expect(current.hitTestable(), findsOneWidget);
    expect(find.byKey(const Key('preview-deselected-photo-8')), findsOneWidget);
    await tester.tap(current);
    await tester.pumpAndSettle();
    expect(changes, isEmpty);
    expect(tester.widget<PageView>(find.byType(PageView)).controller!.page, 8);
    expect(tester.widget<AppBar>(find.byType(AppBar)).title, isNull);
    expect(find.text('完成 (6)'), findsOneWidget);
  });

  testWidgets(
      'deselected wall thumbnails stay in place while the selection count changes',
      (tester) async {
    const first = SelectedAsset(id: 'first', name: 'first');
    const second = SelectedAsset(id: 'second', name: 'second');
    final selections = <List<String>>[];
    await tester.pumpWidget(MaterialApp(
        home: PhotoPreviewScreen(
      bridge: _WallBridge(),
      assets: const [first, second],
      initialSelection: const [],
      autoPlayOnEntry: false,
      onSelectionChanged: (items) =>
          selections.add(items.map((asset) => asset.id).toList()),
    )));
    await tester.pumpAndSettle();
    final pages = find.byKey(const Key('photo-preview-pages'));
    final toggle = find.byKey(const Key('preview-selection-toggle'));
    final firstThumb = find.byKey(const Key('preview-thumbnail-first'));
    final secondThumb = find.byKey(const Key('preview-thumbnail-second'));
    final firstMask = find.byKey(const Key('preview-deselected-first'));
    final secondMask = find.byKey(const Key('preview-deselected-second'));
    Future<void> tap(Finder target) async {
      await tester.tap(target);
      await tester.pumpAndSettle();
    }

    expect(firstThumb, findsOneWidget);
    expect(firstMask, findsOneWidget);
    expect(secondThumb, findsNothing);
    await tap(toggle);
    expect(firstThumb, findsOneWidget);
    expect(secondThumb, findsNothing);
    await tester.drag(pages, const Offset(-600, 0));
    await tester.pumpAndSettle();
    expect(tester.widget<AppBar>(find.byType(AppBar)).title, isNull);
    await tap(toggle);
    expect(find.text('2/2'), findsOneWidget);
    final firstSlot = tester.getRect(firstThumb);
    final secondSlot = tester.getRect(secondThumb);
    final imageArea = tester.getRect(pages);

    await tap(firstThumb);
    await tap(toggle);
    expect(selections.last, ['second']);
    expect(find.text('完成 (1)'), findsOneWidget);
    expect(find.text('1/2'), findsOneWidget);
    expect(tester.getRect(firstThumb), firstSlot);
    expect(tester.getRect(secondThumb), secondSlot);
    expect(secondMask, findsNothing);
    final color = tester.widget<ColoredBox>(firstMask).color;
    expect(color.a, allOf(greaterThan(0), lessThan(1)));
    expect(color.r, color.g);
    expect(color.g, color.b);

    await tap(secondThumb);
    expect(find.text('2/2'), findsOneWidget);
    final changeCount = selections.length;
    await tap(firstThumb);
    expect(tester.widget<PageView>(pages).controller!.page, 0);
    expect(selections, hasLength(changeCount));
    expect(find.text('1/2'), findsOneWidget);
    await tap(toggle);
    expect(selections.last, ['second', 'first']);
    expect(find.text('1/2'), findsOneWidget);
    expect(firstMask, findsNothing);
    expect(tester.getRect(firstThumb), firstSlot);
    expect(tester.getRect(secondThumb), secondSlot);

    await tap(toggle);
    await tap(secondThumb);
    await tap(toggle);
    expect(selections.last, isEmpty);
    expect(find.text('完成 (0)'), findsOneWidget);
    expect(find.text('2/2'), findsOneWidget);
    expect(firstMask, findsOneWidget);
    expect(secondMask, findsOneWidget);
    expect(tester.getRect(pages), imageArea);
    expect(tester.getRect(firstThumb), firstSlot);
    expect(tester.getRect(secondThumb), secondSlot);
  });

  testWidgets('the third slot keeps 3/3 when deselected in a selected preview',
      (tester) async {
    const items = [
      SelectedAsset(id: 'later', name: 'later'),
      SelectedAsset(id: 'earlier', name: 'earlier'),
      SelectedAsset(id: 'middle', name: 'middle'),
    ];
    var selected = <SelectedAsset>[...items];
    await tester.pumpWidget(MaterialApp(
        home: PhotoPreviewScreen(
      bridge: _WallBridge(),
      assets: items,
      initialSelection: items,
      autoPlayOnEntry: false,
      onSelectionChanged: (items) => selected = items,
    )));
    await tester.pumpAndSettle();
    final pages = find.byKey(const Key('photo-preview-pages'));
    for (var page = 1; page < items.length; page++) {
      await tester.drag(pages, const Offset(-600, 0));
      await tester.pumpAndSettle();
    }
    expect(find.text('3/3'), findsOneWidget);
    final toggle = find.byKey(const Key('preview-selection-toggle'));
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(find.text('3/3'), findsOneWidget);
    expect(find.text('完成 (2)'), findsOneWidget);
    expect(selected.map((item) => item.id), ['later', 'earlier']);
    final overlay = find.byKey(const Key('preview-deselected-middle'));
    expect(overlay, findsOneWidget);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(find.text('3/3'), findsOneWidget);
    expect(find.text('完成 (3)'), findsOneWidget);
    expect(overlay, findsNothing);
  });

  testWidgets(
      'wall preview preserves selection and anchors both live states to the wide photo',
      (tester) async {
    final items = [
      SelectedAsset(
          id: 'wide',
          name: 'wide',
          entity:
              AssetEntity(id: 'wide', typeInt: 1, width: 1600, height: 400)),
      const SelectedAsset(id: 'still', name: 'still')
    ];
    final updates = <SelectedAsset>[];
    await tester.pumpWidget(MaterialApp(
        home: PhotoPreviewScreen(
      bridge: _WallBridge(),
      assets: items,
      autoPlayOnEntry: false,
      onEdited: updates.add,
      onConfirmed: (_) {},
      onSelectionChanged: (_) {},
    )));
    await tester.pumpAndSettle();
    expect(find.text('1/2'), findsOneWidget);
    expect(find.byIcon(Icons.arrow_back_ios_new_rounded), findsOneWidget);
    expect(
        find.byTooltip(
            MaterialLocalizations.of(tester.element(find.byType(AppBar)))
                .backButtonTooltip),
        findsOneWidget);
    expect(find.byKey(const Key('preview-selection-toggle')), findsOneWidget);
    final edit = find.byKey(const Key('preview-edit'));
    expect(
        find.descendant(of: edit, matching: find.byType(Icon)), findsNothing);
    final done = find.byKey(const Key('preview-selection-done'));
    expect(
        tester.widget<FilledButton>(done).style!.backgroundColor!.resolve({}),
        PhotoWallAlbumStyle.accent);
    expect(
        find.byKey(const ValueKey('preview-thumbnail-wide')), findsOneWidget);

    final page = tester.getRect(find.byKey(const Key('photo-preview-pages')));
    final picture = Alignment.center.inscribe(
        applyBoxFit(BoxFit.contain, const Size(1600, 400), page.size)
            .destination,
        page);
    final pill = find.text('实况');
    expect(pill, findsOneWidget);
    expect(tester.getRect(pill).bottom,
        inInclusiveRange(picture.bottom - 35, picture.bottom));
    expect(tester.getRect(pill).left,
        inInclusiveRange(picture.left, picture.left + 65));
    final toggle = find.byKey(const Key('preview-motion-toggle'));
    expect(
        tester
            .widget<PhotoWallLiveIcon>(find.descendant(
                of: toggle, matching: find.byType(PhotoWallLiveIcon)))
            .enabled,
        isTrue);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(find.text('实况'), findsOneWidget);
    expect(updates.last.motionEnabled, isFalse);
    expect(
        tester
            .widget<PhotoWallLiveIcon>(find.descendant(
                of: toggle, matching: find.byType(PhotoWallLiveIcon)))
            .enabled,
        isFalse);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(updates.last.motionEnabled, isTrue);
    await tester.tap(find.byKey(const ValueKey('preview-thumbnail-still')));
    await tester.pumpAndSettle();
    expect(find.text('2/2'), findsOneWidget);
    expect(toggle, findsNothing);
  });
  testWidgets(
      'file-only portrait cover keeps control on the picture after rotation or zoom',
      (tester) async {
    await tester.runAsync(() async {
      final dir = Directory.systemTemp.createTempSync('picker-preview-style-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final file = File('${dir.path}/portrait.png')
        ..writeAsBytesSync(base64Decode(
            'iVBORw0KGgoAAAANSUhEUgAAAAQAAAAQCAIAAAC+1EmkAAAADElEQVR4nGNgGF4AAADQAAH7fvGTAAAAAElFTkSuQmCC'));
      final cover = PhotoThumbnail(
          selected: SelectedAsset(
              id: 'portrait', name: 'portrait', previewPath: file.path),
          fit: BoxFit.contain);
      final transform = TransformationController();
      addTearDown(transform.dispose);
      for (final viewport in [const Size(400, 560), const Size(600, 300)]) {
        await tester.pumpWidget(MaterialApp(
            home: Center(
                child: SizedBox.fromSize(
          size: viewport,
          child: Stack(fit: StackFit.expand, children: [
            cover,
            PhotoWallPreviewMotion(
              thumbnail: cover,
              transform: transform,
              enabled: true,
              onPressed: () {},
            )
          ]),
        ))));
        final context = tester.element(find.byType(PhotoWallPreviewMotion));
        final provider = cover.imageProvider(BoxConstraints.tight(viewport),
            MediaQuery.devicePixelRatioOf(context))!;
        await precacheImage(provider, context, onError: (error, stack) {
          fail(error.toString());
        });
        await tester.pump();
        final page = tester.getRect(find.byType(PhotoWallPreviewMotion));
        final rect = Alignment.center.inscribe(
            applyBoxFit(BoxFit.contain, const Size(4, 16), viewport)
                .destination,
            page);
        final label = tester.getRect(find.text('实况'));
        expect(label.left, inInclusiveRange(rect.left + 8, rect.left + 60));
        expect(label.bottom, inInclusiveRange(rect.bottom - 36, rect.bottom));
      }
      final page = tester.getRect(find.byType(PhotoWallPreviewMotion));
      transform.value = Matrix4.identity()
        ..translate(-230.0, -200.0)
        ..scale(2.0);
      await tester.pump();
      expect(
          tester.getRect(find.text('实况')).left, greaterThan(page.left + 290));
    });
  });
}
