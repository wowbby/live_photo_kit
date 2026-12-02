import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:live_photo_kit/src/ui/video_reference_preview.dart';

void main() {
  testWidgets('missing video returns to the album and another video plays',
      (tester) async {
    late VoidCallback ready, finished;
    late ValueChanged<Object> fail;
    var isPaused = false;
    await tester.pumpWidget(MaterialApp(
        home: Builder(
            builder: (context) => Scaffold(
                    body: Column(children: [
                  for (final id in ['first', 'second'])
                    TextButton(
                        onPressed: () =>
                            Navigator.of(context).push(MaterialPageRoute<void>(
                                builder: (_) => Scaffold(
                                    body: VideoReferencePreview(
                                        poster: Text('poster-$id'),
                                        player: (loaded, done, error, paused) {
                                          ready = loaded;
                                          finished = done;
                                          fail = error;
                                          isPaused = paused;
                                          return const SizedBox.expand();
                                        })))),
                        child: Text(id))
                ])))));
    await tester.tap(find.text('first'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('播放视频'));
    await tester.pump();
    final stale = ready;
    fail(StateError('deleted'));
    await tester.pump();
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(find.text('视频已移除或暂时无法读取。'), findsOneWidget);
    await tester.tap(find.text('重试'));
    await tester.pump();
    stale();
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    fail(StateError('still missing'));
    await tester.pump();
    await tester.tap(find.text('返回相册'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('second'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('播放视频'));
    await tester.pump();
    ready();
    await tester.pump();
    expect(find.byType(CircularProgressIndicator), findsNothing);
    await tester.tap(find.byTooltip('暂停视频'));
    await tester.pump();
    expect(isPaused, isTrue);
    await tester.tap(find.byTooltip('播放视频'));
    await tester.pump();
    expect(isPaused, isFalse);
    finished();
    await tester.pump();
    expect(find.byTooltip('播放视频'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('an interrupted album read leaves the loading state',
      (tester) async {
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: VideoReferencePreview(
      poster: const SizedBox.expand(),
      player: (_, __, ___, ____) => const SizedBox.expand(),
    ))));
    await tester.tap(find.byTooltip('播放视频'));
    await tester.pump(const Duration(seconds: 126));
    expect(find.text('视频加载超时。'), findsOneWidget);
    expect(find.text('返回相册'), findsOneWidget);
  });
}
