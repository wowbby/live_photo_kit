import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter_test/flutter_test.dart';
import 'package:live_photo_kit/src/media/edit_draft_store.dart';
import 'package:path/path.dart' as p;
import 'support/failing_directory.dart';

void main() {
  late Directory temporary;
  late EditDraftStore store;

  setUp(() async {
    temporary = await Directory.systemTemp.createTemp('edit_draft_store_test_');
    store =
        EditDraftStore(Directory(p.join(temporary.path, '.photo_kit_drafts')));
  });

  tearDown(() async {
    if (await temporary.exists()) await temporary.delete(recursive: true);
  });

  Future<File> job(EditDraftSession session, String name) async {
    final directory =
        await Directory(p.join(session.directory.path, name)).create();
    return File(p.join(directory.path, 'preview.jpg'))..writeAsStringSync(name);
  }

  test(
      'prune removes unselected captures but keeps selected originals and unknown files',
      () async {
    final session = await store.createSession();
    final keep = await File('${session.directory.path}/capture-123-1.jpg')
        .writeAsBytes([1]);
    final unused = await File('${session.directory.path}/capture-124-2.jpg')
        .writeAsBytes([2]);
    final unknown =
        await File('${session.directory.path}/other.jpg').writeAsBytes([3]);
    await session.prune({keep.path});
    expect(await keep.exists(), true);
    expect(await unused.exists(), false);
    expect(await unknown.exists(), true);
    await session.release();
  });

  test('last owner removes session; another owner keeps files usable',
      () async {
    final session = await store.createSession();
    final file = await job(session, 'photo_edit_one');
    session.retain();
    await session.release();
    expect(await file.readAsString(), 'photo_edit_one');
    await session.release();
    expect(await session.directory.exists(), isFalse);
    expect(session.retain, throwsStateError);
    await session.release();
  });

  test('another isolate cannot reclaim a backdated live session', () async {
    final session = await store.createSession();
    final file = await job(session, 'photo_edit_active');
    final markerFile = File(p.join(session.directory.path, '.owner.json'));
    final marker = jsonDecode(await markerFile.readAsString()) as Map;
    marker['createdAt'] = DateTime.now()
        .subtract(const Duration(days: 30))
        .toUtc()
        .toIso8601String();
    await markerFile.writeAsString(jsonEncode(marker));
    final rootPath = store.root.path;
    final removed = await Isolate.run(() =>
        EditDraftStore(Directory(rootPath)).cleanup(maxAge: Duration.zero));
    expect(removed, 0);
    expect(await file.exists(), true);
    await session.release();
  });

  test('prune failure is housekeeping and preserves confirmed files', () async {
    final parentZone = Zone.current;
    var fail = true;
    await IOOverrides.runZoned(() async {
      final failingStore = EditDraftStore(Directory(store.root.path));
      final session = await failingStore.createSession();
      final keep = await job(session, 'photo_edit_keep');
      final obsolete = await job(session, 'photo_edit_obsolete');
      await session.prune({keep.path});
      expect(await keep.exists(), true);
      expect(await obsolete.exists(), true);
      fail = false;
      await session.release();
      expect(await File(keep.path).exists(), false);
    },
        fseGetType: (path, followLinks) => parentZone
            .run(() => FileSystemEntity.type(path, followLinks: followLinks)),
        createDirectory: (path) => FailingDirectory(
            parentZone.run(() => Directory(path)),
            (path) => fail && p.basename(path) == 'photo_edit_obsolete'));
  });

  test('writer finishing after last owner exits cannot leave a directory',
      () async {
    final session = await store.createSession();
    final writer = EditDraftStore.retainDirectory(session.directory)!;
    expect(
        EditDraftStore.retainDirectory(
            Directory('${session.directory.path}/child')),
        isNull);
    await session.release();
    expect(await session.directory.exists(), isTrue);
    expect(() => EditDraftStore.retainDirectory(session.directory),
        throwsStateError);
    await job(session, 'photo_edit_late');
    await writer.release();
    expect(await session.directory.exists(), isFalse);
    await writer.release();
  });

  test('prune keeps referenced jobs and defers all pruning during writes',
      () async {
    final session = await store.createSession();
    final first = await job(session, 'photo_edit_first');
    final writer = EditDraftStore.retainDirectory(session.directory)!;
    final second = await job(session, 'photo_edit_second');
    final foreign = await job(session, 'business_files');
    final outside = await Directory(p.join(temporary.path, 'outside')).create();
    final outsideFile = File(p.join(outside.path, 'keep'))
      ..writeAsStringSync('keep');
    await Link(p.join(session.directory.path, 'photo_edit_link'))
        .create(outside.path);
    await session.prune({first.path});
    expect(await second.exists(), isTrue);
    await session.prune({second.path});
    await writer.release();
    expect(await first.exists(), isFalse);
    expect(await second.exists(), isTrue);
    expect(await foreign.exists(), isTrue);
    expect(await outsideFile.exists(), isTrue);
    await session.release();
    expect(await outsideFile.exists(), isTrue);
  });

  test('cleanup skips active, unknown, linked, and fresh sessions', () async {
    final active = await store.createSession();
    final root = active.directory.parent;
    final marker = jsonDecode(
        await File(p.join(active.directory.path, '.owner.json'))
            .readAsString()) as Map<String, dynamic>;
    marker['createdAt'] = DateTime.now()
        .subtract(const Duration(days: 10))
        .toUtc()
        .toIso8601String();
    await File(p.join(active.directory.path, '.owner.json'))
        .writeAsString(jsonEncode(marker));
    final stale = await Directory(p.join(root.path, 'session_stale')).create();
    marker.remove('processId'); // Simulate a session from a previous process.
    await File(p.join(stale.path, '.owner.json'))
        .writeAsString(jsonEncode(marker));
    await File(p.join(stale.path, '.lock')).writeAsString('');
    final unknown =
        await Directory(p.join(root.path, 'session_unknown')).create();
    await File(p.join(unknown.path, '.owner.json'))
        .writeAsString('{"schemaVersion":999}');
    final legacy = await Directory(p.join(root.path, '.edits')).create();
    final business =
        await Directory(p.join(root.path, 'photos_business')).create();
    final fresh = await Directory(p.join(root.path, 'session_fresh')).create();
    marker['createdAt'] = DateTime.now().toUtc().toIso8601String();
    await File(p.join(fresh.path, '.owner.json'))
        .writeAsString(jsonEncode(marker));
    await File(p.join(fresh.path, '.lock')).writeAsString('');
    await Link(p.join(root.path, 'session_link')).create(temporary.path);
    expect(await store.cleanup(), 1);
    expect(await stale.exists(), isFalse);
    for (final directory in [
      active.directory,
      unknown,
      legacy,
      business,
      fresh
    ]) {
      expect(await directory.exists(), isTrue);
    }
    expect(await Link(p.join(root.path, 'session_link')).exists(), isTrue);
    await active.release();
  });

  test('cleanup refuses a linked root and rejects negative max age', () async {
    final target = await Directory(p.join(temporary.path, 'target')).create();
    final link = Link(p.join(temporary.path, 'linked'));
    await link.create(target.path);
    final linkedStore = EditDraftStore(Directory(link.path));
    expect(await linkedStore.cleanup(), 0);
    await expectLater(
        linkedStore.createSession(), throwsA(isA<FileSystemException>()));
    await expectLater(store.cleanup(maxAge: const Duration(seconds: -1)),
        throwsArgumentError);
  });

  test('linked ownership and lock files never authorize cleanup', () async {
    final session = await store.createSession();
    final root = session.directory.parent;
    final marker = File(p.join(session.directory.path, '.owner.json'));
    final linkedMarker =
        await Directory(p.join(root.path, 'session_marker_link')).create();
    await Link(p.join(linkedMarker.path, '.owner.json')).create(marker.path);
    await File(p.join(linkedMarker.path, '.lock')).writeAsString('');
    final linkedLock =
        await Directory(p.join(root.path, 'session_lock_link')).create();
    await marker.copy(p.join(linkedLock.path, '.owner.json'));
    await Link(p.join(linkedLock.path, '.lock'))
        .create(p.join(session.directory.path, '.lock'));
    final futureVersion =
        await Directory(p.join(root.path, 'session_future_version')).create();
    final metadata =
        jsonDecode(await marker.readAsString()) as Map<String, dynamic>;
    metadata['schemaVersion'] = 2;
    await File(p.join(futureVersion.path, '.owner.json'))
        .writeAsString(jsonEncode(metadata));
    await File(p.join(futureVersion.path, '.lock')).writeAsString('');
    expect(await store.cleanup(maxAge: Duration.zero), 0);
    expect(await linkedMarker.exists(), isTrue);
    expect(await linkedLock.exists(), isTrue);
    expect(await futureVersion.exists(), isTrue);
    await session.release();
  });

  test('session creation holds a lock visible to another cleanup process',
      () async {
    final session = await store.createSession();
    final script = File(p.join(temporary.path, 'cleanup.dart'));
    final production = File('lib/src/media/edit_draft_store.dart').absolute.uri;
    await script.writeAsString('''
import 'dart:io';
import '$production';
Future<void> main(List<String> args) async {
  final count = await EditDraftStore(Directory(args.single)).cleanup(maxAge: Duration.zero);
  stdout.writeln(count);
}
''');
    final result = await Process.run(await dartExecutable(), [
      '--packages=${File('.dart_tool/package_config.json').absolute.path}',
      script.path,
      session.directory.parent.path,
    ]).timeout(const Duration(seconds: 10));
    expect(result.exitCode, 0, reason: result.stderr.toString());
    expect(result.stdout.toString().trim(), '0');
    expect(await session.directory.exists(), isTrue);
    await session.release();
  });

  test('cleanup cannot remove a session while its marker is being published',
      () async {
    final published = Completer<void>();
    final finishPublication = Completer<void>();
    final parentZone = Zone.current;
    await IOOverrides.runZoned(() async {
      final creation = store.createSession();
      await published.future;
      late int removed;
      try {
        removed =
            await parentZone.run(() => store.cleanup(maxAge: Duration.zero));
      } finally {
        finishPublication.complete();
      }
      final session = await creation;
      try {
        expect(removed, 0);
        expect(await session.directory.exists(), isTrue);
      } finally {
        await session.release();
      }
    }, createFile: (path) {
      final file = parentZone.run(() => File(path));
      return p.basename(path) == '.owner.json'
          ? PausedMarkerFile(file, published, finishPublication.future)
          : file;
    });
  });

  test(
      'concurrent creation and zero-age cleanup preserve all 1500 live sessions',
      () async {
    final sessions = <EditDraftSession>[];
    var creating = true;
    var removed = 0;
    final cleaning = () async {
      while (creating) {
        removed += await store.cleanup(maxAge: Duration.zero);
        await Future<void>.delayed(Duration.zero);
      }
    }();
    try {
      for (var index = 0; index < 1500; index++) {
        sessions.add(await store.createSession());
      }
    } finally {
      creating = false;
      await cleaning;
    }
    try {
      expect(removed, 0);
      for (final session in sessions) {
        expect(await session.directory.exists(), isTrue,
            reason: 'Active session lost: ${session.directory.path}');
      }
    } finally {
      for (final session in sessions) {
        await session.release();
      }
    }
  });

  test(
      'cleanup does not block on another process and reclaims after lock closes',
      () async {
    final active = await store.createSession();
    final stale =
        await Directory(p.join(active.directory.parent.path, 'session_process'))
            .create();
    final marker = jsonDecode(
        await File(p.join(active.directory.path, '.owner.json'))
            .readAsString()) as Map<String, dynamic>;
    marker.remove('processId');
    marker['createdAt'] = DateTime.now()
        .subtract(const Duration(days: 10))
        .toUtc()
        .toIso8601String();
    await File(p.join(stale.path, '.owner.json'))
        .writeAsString(jsonEncode(marker));
    final lock = File(p.join(stale.path, '.lock'));
    await lock.writeAsString('');
    final script = File(p.join(temporary.path, 'hold_lock.dart'));
    await script.writeAsString('''
import 'dart:io';
Future<void> main(List<String> args) async {
  final lock = await File(args.single).open(mode: FileMode.append);
  await lock.lock(FileLock.exclusive);
  stdout.writeln('ready');
  await stdin.first;
  await lock.close();
}
''');
    final process =
        await Process.start(await dartExecutable(), [script.path, lock.path]);
    final errors = process.stderr.transform(utf8.decoder).join();
    try {
      expect(
          await process.stdout
              .transform(utf8.decoder)
              .transform(const LineSplitter())
              .first
              .timeout(const Duration(seconds: 10)),
          'ready');
      expect(await store.cleanup().timeout(const Duration(seconds: 3)), 0);
      expect(await stale.exists(), isTrue);
      process.stdin.writeln('release');
      await process.stdin.flush();
      expect(await process.exitCode.timeout(const Duration(seconds: 10)), 0,
          reason: await errors);
      expect(await store.cleanup(), 1);
      expect(await stale.exists(), isFalse);
    } finally {
      process.kill();
      await active.release();
    }
  });
}

Future<String> dartExecutable() async {
  final configFile = File('.dart_tool/package_config.json').absolute;
  final config =
      jsonDecode(await configFile.readAsString()) as Map<String, dynamic>;
  final flutter = (config['packages'] as List)
      .cast<Map<String, dynamic>>()
      .singleWhere((package) => package['name'] == 'flutter');
  final flutterUri = Directory(
          configFile.uri.resolve(flutter['rootUri'] as String).toFilePath())
      .uri;
  return flutterUri.resolve('../../bin/cache/dart-sdk/bin/dart').toFilePath();
}

/// Keeps actual filesystem behavior, delaying only publication's completion.
class PausedMarkerFile implements File {
  PausedMarkerFile(this.file, this.published, this.finishPublication);

  final File file;
  final Completer<void> published;
  final Future<void> finishPublication;

  @override
  String get path => file.path;

  @override
  Future<int> length() => file.length();

  @override
  Future<String> readAsString({Encoding encoding = utf8}) =>
      file.readAsString(encoding: encoding);

  @override
  Future<File> writeAsString(String contents,
      {FileMode mode = FileMode.write,
      Encoding encoding = utf8,
      bool flush = false}) async {
    await file.writeAsString(contents,
        mode: mode, encoding: encoding, flush: flush);
    published.complete();
    await finishPublication;
    return this;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
