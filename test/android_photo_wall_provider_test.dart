import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_photo_kit/src/api/photo_picker_options.dart';
import 'package:live_photo_kit/src/media/android_photo_wall_provider.dart';
import 'package:wechat_assets_picker/wechat_assets_picker.dart';
import 'support/mock_grid_library.dart';

class _AndroidBridge extends TestAlbumBridge {
  @override
  String get platform => 'android';
}

void main() {
  const channel = MethodChannel('com.fluttercandies/photo_manager');
  void mock(WidgetTester tester, Future<dynamic> Function(MethodCall) call) {
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, call);
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
  }

  AndroidPhotoWallProvider provider() {
    final album = AndroidPhotoWallProvider(
        selectedAssets: const [],
        maxAssets: 9,
        permission: PermissionState.authorized);
    addTearDown(album.dispose);
    return album;
  }

  testWidgets('first page stays concurrent and keeps normal paging',
      (tester) async {
    final library = TestPhotoLibrary(100, false);
    final count = Completer<int>();
    mock(tester, (call) async {
      if (call.method == 'getAssetCountFromPath') return count.future;
      if (call.method == 'getAssetsByRange') fail('Unexpected fallback');
      return library.call(call);
    });
    final album = provider();
    await tester.pump(const Duration(milliseconds: 1));
    expect(library.pages, [0]);
    count.complete(100);
    await tester.pump(const Duration(milliseconds: 1));
    expect(album.currentPath?.assetCount, 100);
    expect(album.currentAssets.length, 80);
    await album.loadMoreAssets();
    expect(library.pages, [0, 1]);
    expect(album.currentAssets.length, 100);
  });

  testWidgets('transient query error recovers on second request',
      (tester) async {
    final library = TestPhotoLibrary(7, false);
    var attempts = 0;
    mock(tester, (call) async {
      if (call.method == 'getAssetListPaged' && ++attempts == 1) {
        throw PlatformException(code: 'query');
      }
      return library.call(call);
    });
    final album = provider();
    await tester.pump(const Duration(milliseconds: 1));
    expect(album.isAssetsEmpty, isFalse);
    await tester.pump(const Duration(milliseconds: 200));
    expect(attempts, 2);
    expect(album.currentAssets.length, 7);
    expect(album.readFailed, isFalse);
  });

  for (final noAlbum in [true, false]) {
    testWidgets('range recovers and pages in order, no album=$noAlbum',
        (tester) async {
      final library = TestPhotoLibrary(92, false);
      final starts = <int>[];
      var attempts = 0;
      mock(tester, (call) async {
        if (call.method == 'getAssetPathList') {
          if (call.arguments['onlyAll'] == true) attempts++;
          if (noAlbum) return {'data': []};
        }
        if (call.method == 'getAssetListPaged') return {'data': []};
        if (call.method == 'getAssetCount') return library.total;
        if (call.method == 'fetchEntityProperties') {
          return {
            'id': call.arguments['id'],
            'type': 1,
            'width': 32,
            'height': 32
          };
        }
        if (call.method == 'getAssetsByRange') {
          expectSync(call.arguments['type'], RequestType.image.value);
          final start = call.arguments['start'] as int;
          starts.add(start);
          return library.range(start, call.arguments['end']);
        }
        return library.call(call);
      });
      final album = provider();
      await tester.pump(const Duration(milliseconds: 1));
      await tester.pump(const Duration(milliseconds: 200));
      expect(attempts, 2);
      expect(album.currentPath?.assetCount, 92);
      expect(album.paths.first.path.isAll, isTrue);
      expect(album.currentAssets.length, 80);
      await album.loadMoreAssets();
      expect(starts, [0, 80]);
      expect(
          album.currentAssets.map((a) => a.id), List.generate(92, library.id));
    });
  }

  testWidgets('range drops orphan rows and keeps selectable photo thumbnails',
      (tester) async {
    final library = TestPhotoLibrary(2, false);
    mock(tester, (call) async {
      if (call.method == 'getAssetPathList') return {'data': []};
      if (call.method == 'getAssetCount') return 2;
      if (call.method == 'getAssetsByRange') return library.range(0, 2);
      if (call.method == 'fetchEntityProperties') {
        if (call.arguments['id'] == library.id(0)) {
          throw PlatformException(code: 'missing');
        }
        return {'id': library.id(1), 'type': 1, 'width': 32, 'height': 32};
      }
      return library.call(call);
    });
    final album = provider();
    await tester.pump(const Duration(milliseconds: 200));
    final only = album.currentAssets.single;
    expect(only.id, library.id(1));
    expect(await only.thumbnailData, isNotEmpty);
    album.selectAsset(only);
    expect(album.selectedAssets.single.id, only.id);
  });

  testWidgets('skips a filtered page without repeating the next one',
      (tester) async {
    final library = TestPhotoLibrary(181, false);
    mock(tester, (call) async {
      if (call.method == 'getAssetListPaged' && call.arguments['page'] == 0) {
        return {'data': []};
      }
      return library.call(call);
    });
    final album = provider();
    await tester.pump(const Duration(milliseconds: 200));
    expect(album.currentPath?.assetCount, 101);
    expect(album.currentAssets.first.id, library.id(80));
    await album.loadMoreAssets();
    expect(library.pages, [1, 2]);
    expect(album.currentAssets.map((a) => a.id),
        List.generate(101, (i) => library.id(80 + i)));
  });

  testWidgets('short pages advance by source offset and stop at the end',
      (tester) async {
    final library = TestPhotoLibrary(175, false);
    final pages = <int>[];
    mock(tester, (call) async {
      if (call.method == 'getAssetListPaged') {
        final page = call.arguments['page'] as int;
        pages.add(page);
        return library.range(page * 80, page * 80 + 12);
      }
      return library.call(call);
    });
    final album = provider();
    await tester.pump(const Duration(milliseconds: 1));
    await album.loadMoreAssets();
    await album.loadMoreAssets();
    await album.loadMoreAssets();
    expect(pages, [0, 1, 2]);
    expect(album.hasMoreToLoad, isFalse);
    expect(album.currentAssets.map((a) => a.id).toSet().length, 36);
  });

  testWidgets('a stuck count does not permanently mask the first page',
      (tester) async {
    final library = TestPhotoLibrary(6, false);
    final count = Completer<int>();
    mock(tester, (call) async {
      if (call.method == 'getAssetCountFromPath') return count.future;
      return library.call(call);
    });
    final album = provider();
    await tester.pump(const Duration(seconds: 5));
    expect(album.currentAssets.length, 6);
    expect(album.currentPath?.assetCount, 6);
    count.complete(0);
    await tester.pump(const Duration(milliseconds: 1));
    expect(album.currentPath?.assetCount, 6);
  });

  testWidgets('ignores delayed replies after disposal', (tester) async {
    final delayed = Completer<dynamic>();
    final calls = <String>[];
    mock(tester, (call) async {
      calls.add(call.method);
      return delayed.future;
    });
    final album = AndroidPhotoWallProvider(
        selectedAssets: const [],
        maxAssets: 9,
        permission: PermissionState.authorized);
    await tester.pump(const Duration(milliseconds: 1));
    album.dispose();
    delayed.complete({'data': []});
    await tester.pump(const Duration(seconds: 1));
    expect(calls, ['getAssetPathList']);
  });

  for (final limited in [true, false]) {
    testWidgets('empty state and manual retry, limited=$limited',
        (tester) async {
      final library = TestPhotoLibrary(3, false);
      var restored = false;
      mock(tester, (call) async {
        if (call.method == 'requestPermissionExtend' && limited) {
          return PermissionState.limited.index;
        }
        if (!restored) {
          if (call.method == 'getAssetPathList') return {'data': []};
          if (call.method == 'getAssetCount') return limited ? 0 : 3;
          if (call.method == 'getAssetsByRange') return {'data': []};
        }
        return library.call(call);
      });
      const home = Key('home');
      await tester.pumpWidget(const MaterialApp(home: Scaffold(key: home)));
      final context = tester.element(find.byKey(home));
      final bridge = _AndroidBridge();
      final pick = bridge.withEditDirectory(
          Directory.systemTemp, () => bridge.pick(context, const []),
          options: const PhotoPickerOptions(
              embeddedInHostRoute: true, photoWallAlbum: true));
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pumpAndSettle();
      expect(find.text(limited ? '暂无可访问的照片，请调整照片访问权限' : '照片读取失败，请重试'),
          findsOneWidget);
      expect(find.text('管理可访问的照片'), limited ? findsOneWidget : findsNothing);
      if (limited) {
        await tester.tap(find.text('继续访问部分资源'));
        await tester.pumpAndSettle();
      }
      restored = true;
      await tester.tap(find.text('重新加载'));
      await tester.pumpAndSettle();
      expect(find.byKey(ValueKey(library.id(0))), findsOneWidget);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      await pick;
    }, variant: TargetPlatformVariant.only(TargetPlatform.android));
  }
}
