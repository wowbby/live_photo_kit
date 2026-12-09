import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_photo_kit/src/api/photo_picker_options.dart';
import 'package:live_photo_kit/src/media/media_asset.dart';
import 'package:live_photo_kit/src/media/media_bridge.dart';
import 'package:live_photo_kit/src/ui/photo_editor_screen.dart';
import 'package:live_photo_kit/src/ui/photo_preview_screen.dart';

import 'support/photo_editor_fixture.dart';

class _Bridge extends MediaBridge {
  _Bridge(this.asset, this.options, this.root);
  final MediaAsset asset;
  @override
  final PhotoPickerOptions options;
  final Directory root;
  @override
  Future<MediaAsset> inspect(String id, {bool refresh = false}) async =>
      id == asset.assetId
          ? asset
          : MediaAsset.fromMap({...asset.toMap(), 'assetId': id});
  @override
  Future<Directory> exportDirectory() async => root;
}

void main() {
  late EditorFixture fixture;
  late List<SelectedAsset> edits;
  final previewEdit = find.byKey(const Key('preview-edit'));
  final warning = find.text('编辑将关闭实况效果');

  void expectNoEditBanner() {
    expect(find.text('已编辑 · 静态照片'), findsNothing);
    expect(find.text('恢复原片'), findsNothing);
    expect(find.byKey(const Key('preview-restore-original')), findsNothing);
  }

  Future<void> open(WidgetTester tester,
      {bool allowLive = true,
      bool live = true,
      bool unselectedAlbum = false}) async {
    fixture = EditorFixture();
    await tester.runAsync(() => fixture.create());
    addTearDown(fixture.dispose);
    edits = [];
    final media = MediaAsset.fromMap(
        {...fixture.original.toMap(), if (live) 'format': 'livePhoto'});
    final bridge = _Bridge(
        media,
        PhotoPickerOptions(photoWallAlbum: true, allowLivePhoto: allowLive),
        fixture.root);
    final selected = SelectedAsset(id: media.assetId, name: '照片');
    await tester.pumpWidget(MaterialApp(
        home: PhotoPreviewScreen(
      bridge: bridge,
      assets: [
        selected,
        if (unselectedAlbum) const SelectedAsset(id: 'other', name: '另一张')
      ],
      initialSelection: unselectedAlbum ? [] : [selected],
      autoPlayOnEntry: false,
      onEdited: edits.add,
      onSelectionChanged: (_) {},
    )));
    await tester.pumpAndSettle();
  }

  Future<void> press(WidgetTester tester, Finder button) async {
    await tester.tap(button);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    if (find.byType(PhotoEditorScreen).evaluate().isNotEmpty) {
      await fixture.waitFor(
          tester, () => control('canvas').evaluate().isNotEmpty);
    }
    await tester.pumpAndSettle();
  }

  for (final live in [false, true]) {
    testWidgets(
        'photo-wall edit follows the current ${live ? "live photo" : "still"} selection',
        (tester) async {
      await open(tester, live: live, unselectedAlbum: true);
      final toggle = find.byKey(const Key('preview-selection-toggle'));
      Color? editColor() => tester
          .widget<RichText>(
              find.descendant(of: previewEdit, matching: find.byType(RichText)))
          .text
          .style
          ?.color;

      Future<void> expectDisabled() async {
        expect(previewEdit, findsOneWidget);
        expect(tester.widget<TextButton>(previewEdit).onPressed, isNull);
        await press(tester, previewEdit);
        expect(warning, findsNothing);
        expect(find.byType(PhotoEditorScreen), findsNothing);
      }

      // The album opens directly on a photo before anything is checked.
      await expectDisabled();
      final disabled = editColor();
      await press(tester, toggle);
      expect(tester.widget<TextButton>(previewEdit).onPressed, isNotNull);
      expect(editColor(), isNot(disabled));
      // Keep the first selected and browse a different, unchecked photo.
      await tester.drag(find.byType(PageView), const Offset(-620, 0));
      await tester.pumpAndSettle();
      await expectDisabled();
      expect(editColor(), disabled);
      await press(tester, toggle);
      expect(tester.widget<TextButton>(previewEdit).onPressed, isNotNull);
      await press(tester, previewEdit);
      if (live) {
        expect(warning, findsOneWidget);
        await press(tester, find.text('继续编辑'));
      }
      expect(find.byType(PhotoEditorScreen), findsOneWidget);
      await press(tester, control('cancel'));
      await press(tester, toggle);
      await expectDisabled();
      expect(editColor(), disabled);
      expect(edits, isEmpty);
    });
  }

  testWidgets(
      'active Live Photo asks before editing and only a saved edit changes delivery',
      (tester) async {
    await open(tester);
    await press(tester, previewEdit);
    expect(warning, findsOneWidget);
    final cancel = find.text('取消');
    final proceed = find.text('继续编辑');
    expect(tester.getCenter(cancel).dx, lessThan(tester.getCenter(proceed).dx));
    final dialog = tester.widget<Dialog>(find.byType(Dialog));
    expect(dialog.backgroundColor, Colors.white);
    expect((dialog.shape! as RoundedRectangleBorder).borderRadius,
        BorderRadius.circular(13));
    final buttons = tester.widgetList<TextButton>(find.descendant(
        of: find.byType(Dialog), matching: find.byType(TextButton)));
    expect(buttons.map((b) => b.style!.foregroundColor!.resolve({})),
        [const Color(0xff666666), const Color(0xff13bdc0)]);
    await press(tester, cancel);
    expect(find.byType(PhotoEditorScreen), findsNothing);
    expect(edits, isEmpty);

    await press(tester, previewEdit);
    await press(tester, proceed);
    expect(find.byType(PhotoEditorScreen), findsOneWidget);
    await press(tester, control('cancel'));
    expect(edits, isEmpty);

    await press(tester, previewEdit);
    expect(warning, findsOneWidget);
    await press(tester, proceed);
    final source = File(fixture.original.stillPath!);
    final bytes = source.readAsBytesSync();
    await tester.tap(control('apply'));
    await fixture.waitFor(tester, () => edits.isNotEmpty);
    await tester.pumpAndSettle();
    expect(edits.single.displaysStatic, isTrue);
    expect(edits.single.edit!.path, isNot(source.path));
    expect(File(edits.single.edit!.path).existsSync(), isTrue);
    expect(source.readAsBytesSync(), bytes);
    expectNoEditBanner();
    await press(tester, previewEdit);
    expect(find.byType(PhotoEditorScreen), findsOneWidget);
    expect(
        tester
            .widget<PhotoEditorScreen>(find.byType(PhotoEditorScreen))
            .initialEdit,
        same(edits.single.edit));
    expect(warning, findsNothing);
    await press(tester, control('cancel'));
    expectNoEditBanner();

    // A later read-only preview can still show the saved static copy.
    final saved = edits.single;
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpWidget(MaterialApp(
        home: PhotoPreviewScreen(
      bridge: _Bridge(
          fixture.original,
          const PhotoPickerOptions(photoWallAlbum: true, allowEditing: false),
          fixture.root),
      assets: [saved],
      initialSelection: [saved],
      autoPlayOnEntry: false,
    )));
    await tester.pumpAndSettle();
    expect(find.byType(PhotoPreviewScreen), findsOneWidget);
    expect(previewEdit, findsNothing);
    expectNoEditBanner();
  });

  for (final (description, allowLive, live, toggleOff) in [
    ('manually switched off', true, true, true),
    ('live delivery disabled by caller', false, true, false),
    ('ordinary still', true, false, false),
  ]) {
    testWidgets('$description opens the editor directly', (tester) async {
      await open(tester, allowLive: allowLive, live: live);
      if (toggleOff) {
        await press(tester, find.byKey(const Key('preview-motion-toggle')));
      }
      await press(tester, previewEdit);
      expect(warning, findsNothing);
      expect(find.byType(PhotoEditorScreen), findsOneWidget);
      await press(tester, control('cancel'));
      if (toggleOff) expect(edits.single.motionEnabled, isFalse);
    });
  }
}
