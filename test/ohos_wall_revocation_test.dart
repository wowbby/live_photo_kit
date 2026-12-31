import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_photo_kit/ess_preview_upload.dart';
import 'package:live_photo_kit/src/ess/ess_preview_transport.dart';
import 'package:live_photo_kit/src/media/media_asset.dart';
import 'package:live_photo_kit/src/media/media_bridge.dart';
import 'package:live_photo_kit/src/ui/photo_editor_screen.dart';
import 'package:live_photo_kit/src/ui/photo_preview_screen.dart';

import 'support/photo_editor_fixture.dart';

class _Gallery extends MediaBridge {
  _Gallery(this.fixture, this.moving);
  final EditorFixture fixture;
  final bool moving;
  Completer<void>? pendingRead;
  bool reading = false;

  @override
  String get platform => 'ohos';
  @override
  Future<Directory> exportDirectory() async => fixture.root;
  @override
  void preloadSelection(Iterable<String> assetIds) {}
  @override
  Future<MediaAsset> inspect(String id, {bool refresh = false}) async {
    if (pendingRead != null) {
      reading = true;
      await pendingRead!.future;
    }
    return MediaAsset.fromMap({
      ...fixture.original.toMap(),
      'platform': 'ohos',
      'exportReady': true,
      if (moving) 'format': 'movingPhoto',
    });
  }

  @override
  Future<T> withRetainedResources<T>(
          MediaAsset asset, Future<T> Function() action) =>
      action();
}

class _OfflineTransport extends EssPreviewTransport {
  _OfflineTransport(this.calls)
      : super(requestUploadUrl: (_) async {
          calls.add('sign');
          return {
            'data': {
              'url': 'https://upload.example/photo',
              'objectId': 'sample',
              'callback': 'sample',
            }
          };
        });

  final List<String> calls;
  @override
  Future<String> put({
    required File file,
    required EssPreviewTicket ticket,
    EssUploadAttempt? attempt,
    void Function(int, int)? onProgress,
  }) async {
    calls.add('put');
    attempt?.checkCancelled();
    return 'https://preview.example/photo';
  }
}

void main() {
  for (final stage in [
    'edit',
    'confirm',
    'crop',
    'crop-denied',
    'crop-allowed',
    'crop-resumed-twice',
    'text',
    'albums',
    'covered',
    'pending'
  ]) {
    final slowCheck = stage.startsWith('crop-');
    final crop = stage == 'crop' || slowCheck;
    testWidgets(
        slowCheck
            ? 'forced crop waits for pending access check at $stage'
            : 'revoking photo access closes owned routes at $stage',
        (tester) async {
      final fixture = EditorFixture();
      await tester.runAsync(() => fixture.create());
      addTearDown(fixture.dispose);
      final bridge = _Gallery(fixture, stage == 'confirm');
      var allowed = true;
      Completer<bool>? pendingCheck;
      var checking = false;
      final uploads = <String>[];
      const media = MethodChannel('live_photo_kit/media');
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(media, (call) async {
        switch (call.method) {
          case 'wallAlbumPermission':
            if (pendingCheck != null) {
              checking = true;
              return pendingCheck!.future;
            }
            return allowed;
          case 'wallAlbums':
            return [
              {'id': 'trip', 'name': '旅行'}
            ];
          case 'wallAlbumPage':
            return [
              {'id': 'sample', 'moving': bridge.moving}
            ];
          case 'wallAlbumThumbnail':
            return base64Decode(
                'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=');
          case 'wallAlbumAuthorize':
            return allowed;
          case 'normalizeEssMedia':
            uploads.add('normalize');
            return 'original';
        }
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(media, null));
      await tester
          .pumpWidget(const MaterialApp(home: Scaffold(body: Text('照片墙'))));
      final uploader = EssPreviewUploader.withTransport(
          transport: _OfflineTransport(uploads),
          pickerBridge: bridge,
          getAccessToken: () async {
            uploads.add('token');
            return 'test-token';
          });
      final replies = <Map<String, Object?>>[];
      await tester.runAsync(() async {
        Future<void> wait(bool Function() ready) async {
          for (var frame = 0; frame < 120; frame++) {
            await tester.pump(const Duration(milliseconds: 40));
            await Future<void>.delayed(const Duration(milliseconds: 10));
            if (ready()) return;
          }
          fail(
              'Expected picker state at $stage, replies=$replies uploads=$uploads');
        }

        Future<void> tap(String key) async {
          final button = find.byKey(Key(key)).hitTestable();
          await wait(() => button.evaluate().isNotEmpty);
          await tester.tap(button);
        }

        final result = uploader
            .handleH5Call(
                tester.element(find.text('照片墙')),
                {
                  'mediaTypes': ['photo'],
                  'allowLivePhoto': true,
                  'requireCropOnConfirm': crop,
                  'allowText': stage == 'text',
                },
                embeddedInHostRoute: true)
            .then(replies.add);
        await tap('album-select-sample');
        await wait(() => find.text('上传（1）').evaluate().isNotEmpty);
        if (stage == 'albums') {
          await tester.tap(find.text('选择图片'));
          await wait(() => find.text('旅行').evaluate().isNotEmpty);
        } else {
          if (crop || stage == 'pending') {
            if (stage == 'pending') bridge.pendingRead = Completer<void>();
            await tap('album-confirm');
          } else {
            await tap('sample');
            await tap('preview-edit');
          }
          if (stage == 'pending') {
            await wait(() => bridge.reading);
          } else if (stage == 'confirm') {
            await wait(() => find.text('继续编辑').evaluate().isNotEmpty);
          } else {
            await wait(() => control('canvas').evaluate().isNotEmpty);
            if (stage == 'covered') {
              unawaited(showDialog<void>(
                context: tester.element(control('canvas')),
                builder: (context) => AlertDialog(
                  actions: [
                    TextButton(
                      onPressed: () => Navigator.pop(context),
                      child: const Text('宿主弹窗'),
                    ),
                  ],
                ),
              ));
              await wait(
                  () => find.text('宿主弹窗').hitTestable().evaluate().isNotEmpty);
            } else if (stage == 'text') {
              await tap('editor-text');
              await wait(() => control('text-input').evaluate().isNotEmpty);
            }
          }
        }
        final cancelled = bridge.preparation.whenCancelled;
        var stopped = false;
        cancelled?.then((_) => stopped = true);
        if (crop || stage == 'pending') expect(cancelled, isNotNull);
        tester.binding
            .handleAppLifecycleStateChanged(AppLifecycleState.inactive);
        allowed = stage == 'crop-allowed';
        if (slowCheck) pendingCheck = Completer<bool>();
        tester.binding
            .handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        if (slowCheck) {
          await wait(() => checking);
          await tap('editor-apply');
          // Let the crop finish while the platform still holds the response.
          await wait(() => find
              .byType(PhotoEditorScreen, skipOffstage: false)
              .evaluate()
              .isEmpty);
          expect(uploads, isEmpty);
          expect(replies, isEmpty);
          final delayed = pendingCheck!;
          pendingCheck = null;
          if (stage == 'crop-resumed-twice') {
            tester.binding
                .handleAppLifecycleStateChanged(AppLifecycleState.inactive);
            tester.binding
                .handleAppLifecycleStateChanged(AppLifecycleState.resumed);
            // The old grant is already stale after the second trip to settings.
            delayed.complete(true);
          } else {
            delayed.complete(allowed);
          }
        }
        if (stage == 'covered') {
          await wait(() => find
              .byType(PhotoEditorScreen, skipOffstage: false)
              .evaluate()
              .isEmpty);
          expect(replies, isEmpty);
          await tester.tap(find.text('宿主弹窗'));
        }
        if (cancelled != null && !allowed) await wait(() => stopped);
        bridge.pendingRead?.complete();
        await wait(
            () => replies.isNotEmpty && find.text('照片墙').evaluate().isNotEmpty);
        await result;
        await tester.pumpAndSettle();
        if (allowed) {
          expect(replies.single['status'], 'success');
          expect(uploads, ['token', 'normalize', 'sign', 'put']);
        } else {
          expect(replies.single['code'], 'permissionDenied');
          expect(uploads, isEmpty);
        }
        expect(
            find.byType(PhotoEditorScreen, skipOffstage: false), findsNothing);
        expect(
            find.byType(PhotoPreviewScreen, skipOffstage: false), findsNothing);
        expect(find.text('继续编辑'), findsNothing);
        expect(find.text('旅行'), findsNothing);
        expect(control('text-input'), findsNothing);
        expect(find.text('照片墙'), findsOneWidget);
        if (stage == 'crop') {
          // The same bridge must accept a new visit after the user grants access.
          allowed = true;
          final reopened = uploader.handleH5Call(
              tester.element(find.text('照片墙')),
              {
                'mediaTypes': ['photo'],
              },
              embeddedInHostRoute: true);
          await tap('album-select-sample');
          await wait(() => find.text('上传（1）').evaluate().isNotEmpty);
          await tap('sample');
          await wait(
              () => find.byType(PhotoPreviewScreen).evaluate().isNotEmpty);
          await tester.pageBack();
          await wait(() =>
              find.byType(BackButton).hitTestable().evaluate().isNotEmpty);
          await tester.tap(find.byType(BackButton).hitTestable());
          await wait(() => find.text('照片墙').evaluate().isNotEmpty);
          expect((await reopened)['status'], 'cancelled');
          expect(uploads, isEmpty);
        }
      });
    });
  }
}
