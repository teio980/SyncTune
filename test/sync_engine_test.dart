import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:synctune/sync/local_store.dart';
import 'package:synctune/sync/state_store.dart';
import 'package:synctune/sync/sync_engine.dart';
import 'package:synctune/sync/sync_diagnostics.dart';
import 'package:synctune/sync/sync_model.dart';
import 'package:synctune/sync/webdav_client.dart';

import 'flac_test_data.dart';

void main() {
  late Directory directory;
  late MemoryWebDav server;
  late SyncSettings settings;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('synctune-engine-');
    server = await MemoryWebDav.start();
    settings = SyncSettings(
      localRoot: '${directory.path}${Platform.pathSeparator}music',
      localRootId: 'test-root',
      localGeneration: 'test-generation',
      serverUrl: server.url,
      remoteRoot: '',
      username: 'user',
      language: 'en',
    );
    await Directory(settings.localRoot).create(recursive: true);
  });

  tearDown(() async {
    SyncDiagnostics.writer = null;
    await server.close();
    await directory.delete(recursive: true);
  });

  test(
    'equivalent FLAC preserves both sides and tracks later real edits',
    () async {
      final state = SqliteStateStore('${directory.path}/flac.sqlite');
      await state.open();
      addTearDown(state.close);
      final engine = SyncEngine(
        localStore: FileLocalStore(settings.localRoot),
        webDav: WebDavClient(),
        stateStore: state,
      );
      final file = File('${settings.localRoot}/song.flac');
      final local = testFlac(['TITLE=Song', 'artist=Artist']);
      final remote = testFlac(['ARTIST=Artist', 'title=Song']);
      await file.writeAsBytes(local);
      server.set('song.flac', remote);
      await _run(engine, settings);
      expect(await file.readAsBytes(), local);
      expect(server.read('song.flac'), remote);
      expect(server.mutations, isEmpty);
      final baseline = state.loadBaseline()[SyncPath.parse('song.flac')]!;
      expect(baseline.sha256, hashBytes(local));
      expect(baseline.remoteSha256, hashBytes(remote));
      expect(baseline.comparisonHash, isNotNull);
      await _run(engine, settings);
      expect(server.mutations, isEmpty);
      expect(await file.readAsBytes(), local);

      final localEdit = testFlac(['TITLE=Changed', 'ARTIST=Artist']);
      await file.writeAsBytes(localEdit);
      await _run(engine, settings);
      expect(server.read('song.flac'), localEdit);
      expect(await file.readAsBytes(), localEdit);

      final remoteEdit = testFlac(['TITLE=Remote', 'ARTIST=Artist']);
      server.set('song.flac', remoteEdit);
      await _run(engine, settings);
      expect(await file.readAsBytes(), remoteEdit);
      expect(server.read('song.flac'), remoteEdit);
    },
  );

  test(
    'tag reordering does not mask a simultaneous real remote edit',
    () async {
      final state = SqliteStateStore(
        '${directory.path}/flac-concurrent.sqlite',
      );
      await state.open();
      addTearDown(state.close);
      final engine = SyncEngine(
        localStore: FileLocalStore(settings.localRoot),
        webDav: WebDavClient(),
        stateStore: state,
      );
      final file = File('${settings.localRoot}/song.flac');
      final initial = testFlac(['TITLE=Song', 'ARTIST=A']);
      await file.writeAsBytes(initial);
      server.set('song.flac', initial);
      await _run(engine, settings);
      await file.writeAsBytes(testFlac(['artist=A', 'title=Song']));
      final remoteEdit = testFlac(['ARTIST=A', 'TITLE=Changed']);
      server.set('song.flac', remoteEdit);
      await _run(engine, settings);
      expect(await file.readAsBytes(), remoteEdit);
      expect(server.read('song.flac'), remoteEdit);
      expect(
        Directory(settings.localRoot)
            .listSync()
            .where((e) => e.path.contains('conflict')),
        isEmpty,
      );
    },
  );

  test('distinct FLAC audio still creates a conflict copy', () async {
    final state = SqliteStateStore('${directory.path}/flac-conflict.sqlite');
    await state.open();
    addTearDown(state.close);
    final engine = SyncEngine(
      localStore: FileLocalStore(settings.localRoot),
      webDav: WebDavClient(),
      stateStore: state,
    );
    final local = testFlac(['TITLE=Song'], audio: [1, 2, 3]);
    final remote = testFlac(['TITLE=Song'], audio: [1, 2, 4]);
    final file = File('${settings.localRoot}/song.flac');
    await file.writeAsBytes(local);
    server.set('song.flac', remote);
    await _run(engine, settings);
    expect(await file.readAsBytes(), remote);
    final conflict = 'song (SyncTune conflict ${hashBytes(local)}).flac';
    expect(await File('${settings.localRoot}/$conflict').readAsBytes(), local);
    expect(server.read(conflict), local);
  });

  test(
    'diagnostics distinguish timestamp edits, reset reads and local uploads',
    () async {
      final state = SqliteStateStore('${directory.path}/diagnostics.sqlite');
      await state.open();
      addTearDown(state.close);
      final engine = SyncEngine(
        localStore: FileLocalStore(settings.localRoot),
        webDav: WebDavClient(),
        stateStore: state,
      );
      final file = File('${settings.localRoot}/song.mp3');
      await file.writeAsString('shared song');
      server.set('song.mp3', utf8.encode('shared song'));
      final lines = <String>[];
      SyncDiagnostics.writer = lines.add;
      await _run(engine, settings);

      lines.clear();
      final gets = server.getCount('song.mp3');
      await file.setLastModified(DateTime(2025));
      await _run(engine, settings);
      final timestampEvents = lines
          .map((s) => jsonDecode(s) as Map<String, dynamic>)
          .toList();
      final decision = timestampEvents.singleWhere(
        (e) => e['event'] == 'decision',
      );
      expect(decision['needsLocalWrite'], false);
      expect(decision['needsRemoteWrite'], false);
      expect(
        timestampEvents.where((e) => e['event'] == 'download_start'),
        isEmpty,
      );
      expect(server.getCount('song.mp3'), gets);

      lines.clear();
      await engine.resetForFreshSync();
      await _run(engine, settings);
      final resetEvents = lines
          .map((s) => jsonDecode(s) as Map<String, dynamic>)
          .toList();
      expect(resetEvents.any((e) => e['event'] == 'reset_completed'), true);
      expect(
        resetEvents.any(
          (e) => e['event'] == 'remote_scan' && e['reason'] == 'no_baseline',
        ),
        true,
      );
      expect(
        resetEvents.singleWhere(
          (e) => e['event'] == 'download_complete',
        )['purpose'],
        'scan_hash',
      );
      expect(server.getCount('song.mp3'), gets + 1);

      lines.clear();
      await file.writeAsString('edited local song');
      await _run(engine, settings);
      final editEvents = lines
          .map((s) => jsonDecode(s) as Map<String, dynamic>)
          .toList();
      expect(
        editEvents
            .where((e) => e['event'] == 'download_start')
            .map((e) => e['purpose']),
        ['backup_before_upload'],
      );
      expect(
        editEvents
            .where((e) => e['event'] == 'download_start')
            .any((e) => e['purpose'] == 'transfer_source'),
        false,
      );
      expect(editEvents.last['event'], 'run_end');
      expect(editEvents.last['result'], 'complete');
      final text = lines.join('\n');
      expect(text, isNot(contains(settings.serverUrl)));
      expect(text, isNot(contains(settings.localRoot)));
      expect(text, isNot(contains('test-secret')));
      expect(text, isNot(contains('Authorization')));
    },
  );

  test(
    'a failing diagnostic sink cannot break synchronization or reset',
    () async {
      final state = SqliteStateStore('${directory.path}/broken-log.sqlite');
      await state.open();
      addTearDown(state.close);
      final engine = SyncEngine(
        localStore: FileLocalStore(settings.localRoot),
        webDav: WebDavClient(),
        stateStore: state,
      );
      server.set('song.mp3', utf8.encode('cloud song'));
      SyncDiagnostics.writer = (_) =>
          throw const FileSystemException('disk unavailable');
      await _run(engine, settings);
      expect(
        await File('${settings.localRoot}/song.mp3').readAsString(),
        'cloud song',
      );
      await engine.resetForFreshSync();
      expect(state.loadBaseline(), isEmpty);
    },
  );

  test(
    'local checkpoints reuse hashes while a non-reusing scan rereads files',
    () async {
      final state = SqliteStateStore(
        '${directory.path}${Platform.pathSeparator}local-checkpoint.sqlite',
      );
      await state.open();
      addTearDown(state.close);
      final store = FileLocalStore(settings.localRoot);
      final file = File(
        '${settings.localRoot}${Platform.pathSeparator}song.mp3',
      );
      await file.writeAsString('first content');
      var bytesRead = 0;

      final first = await store.scan(
        CancellationToken(),
        checkpoint: state.scanCheckpoint(reuse: false),
        onBytes: (_, bytes) => bytesRead += bytes,
      );
      expect(
        first.files.single.sha256,
        hashBytes(utf8.encode('first content')),
      );
      expect(bytesRead, greaterThan(0));
      expect(state.scanCheckpointCount(), 1);

      bytesRead = 0;
      final resumed = await store.scan(
        CancellationToken(),
        checkpoint: state.scanCheckpoint(reuse: true),
        onBytes: (_, bytes) => bytesRead += bytes,
      );
      expect(resumed.files.single.sha256, first.files.single.sha256);
      expect(bytesRead, 0);

      await file.writeAsString('changed content with a different size');
      bytesRead = 0;
      final changed = await store.scan(
        CancellationToken(),
        checkpoint: state.scanCheckpoint(reuse: true),
        onBytes: (_, bytes) => bytesRead += bytes,
      );
      expect(
        changed.files.single.sha256,
        hashBytes(utf8.encode('changed content with a different size')),
      );
      expect(bytesRead, greaterThan(0));

      bytesRead = 0;
      final verified = await store.scan(
        CancellationToken(),
        checkpoint: state.scanCheckpoint(reuse: false),
        onBytes: (_, bytes) => bytesRead += bytes,
      );
      expect(verified.files.single.sha256, changed.files.single.sha256);
      expect(bytesRead, greaterThan(0));
    },
  );

  test(
    'a changed cloud file is downloaded once unless the scan cache is full',
    () async {
      for (final budget in [2 * 1024 * 1024 * 1024, 0]) {
        final name = 'song-$budget.mp3';
        server.set(name, utf8.encode('cloud song $budget'));
        final state = SqliteStateStore(
          '${directory.path}${Platform.pathSeparator}cache-$budget.sqlite',
        );
        await state.open();
        addTearDown(state.close);
        final engine = SyncEngine(
          localStore: FileLocalStore(settings.localRoot),
          webDav: WebDavClient(scanCacheBudgetBytes: budget),
          stateStore: state,
        );

        await _run(engine, settings);

        expect(
          await File('${settings.localRoot}${Platform.pathSeparator}$name')
              .readAsString(),
          'cloud song $budget',
        );
        // Within budget the scan's copy is the transfer source; with no budget
        // the scan only hashes and the transfer downloads again.
        expect(server.getCount(name), budget == 0 ? 2 : 1);
      }
    },
  );

  test('remote scan resumes after a process restart', () async {
    server.set('first.mp3', utf8.encode('first cloud song'));
    server.set('later/song.mp3', utf8.encode('later cloud song'));
    server.rejectListingPath = '/dav/later';
    final state = SqliteStateStore(
      '${directory.path}${Platform.pathSeparator}remote-checkpoint.sqlite',
    );
    await state.open();
    addTearDown(state.close);
    final engine = SyncEngine(
      localStore: FileLocalStore(settings.localRoot),
      webDav: WebDavClient(),
      stateStore: state,
    );

    await expectLater(_run(engine, settings), throwsA(isA<SyncFailure>()));
    expect(server.getCount('first.mp3'), 1);
    expect(state.scanCheckpointCount(), 1);

    // Closing and reopening the database simulates a process restart between
    // the interrupted scan and its retry.
    state.close();
    await state.open();
    server.rejectListingPath = null;
    await _run(engine, settings);

    // first.mp3 was hashed by the interrupted scan; the resumed scan reuses
    // that hash and downloads it once more to copy it. later/song.mp3 is read
    // once by the resumed scan, and that copy is reused for the transfer.
    expect(server.getCount('first.mp3'), 2);
    expect(server.getCount('later/song.mp3'), 1);
    expect(state.scanCheckpointCount(), 0);
    expect(
      await File('${settings.localRoot}${Platform.pathSeparator}first.mp3')
          .readAsString(),
      'first cloud song',
    );
  });

  test(
    'concurrent edits retain both versions at matching relative paths',
    () async {
      final path = File(
        '${settings.localRoot}${Platform.pathSeparator}song.mp3',
      );
      await path.writeAsString('shared');
      server.set('song.mp3', utf8.encode('shared'));
      final state = SqliteStateStore(
        '${directory.path}${Platform.pathSeparator}state.sqlite',
      );
      await state.open();
      addTearDown(state.close);
      final engine = SyncEngine(
        localStore: FileLocalStore(settings.localRoot),
        webDav: WebDavClient(),
        stateStore: state,
      );

      await _run(engine, settings);
      await path.writeAsString('phone edit');
      server.set('song.mp3', utf8.encode('cloud edit'));
      await _run(engine, settings);

      expect(await path.readAsString(), 'cloud edit');
      final localFiles = await FileLocalStore(settings.localRoot)
          .scan(CancellationToken());
      final conflict = localFiles.files.singleWhere(
        (file) => file.path != SyncPath.parse('song.mp3'),
      );
      expect(conflict.path.value, contains('SyncTune conflict'));
      expect(
        await File(
          '${settings.localRoot}${Platform.pathSeparator}'
          '${conflict.path.value.replaceAll('/', Platform.pathSeparator)}',
        ).readAsString(),
        'phone edit',
      );
      expect(server.read('song.mp3'), utf8.encode('cloud edit'));
      expect(server.read(conflict.path.value), utf8.encode('phone edit'));
      expect(state.loadPending(), isEmpty);
    },
  );

  test(
    'a local commit interrupted after publication is reconciled on next start',
    () async {
      server.set('song.mp3', utf8.encode('cloud song'));
      final state = SqliteStateStore(
        '${directory.path}${Platform.pathSeparator}state.sqlite',
      );
      await state.open();
      addTearDown(state.close);
      final fileStore = FileLocalStore(settings.localRoot);
      final engine = SyncEngine(
        localStore: _CrashAfterCommitOnce(fileStore),
        webDav: WebDavClient(),
        stateStore: state,
      );

      await expectLater(_run(engine, settings), throwsA(isA<SyncFailure>()));
      expect(state.loadPending(), hasLength(1));
      expect(
        await File('${settings.localRoot}${Platform.pathSeparator}song.mp3')
            .readAsString(),
        'cloud song',
      );

      await _run(engine, settings);

      expect(state.loadPending(), isEmpty);
      expect(
        state.loadBaseline()[SyncPath.parse('song.mp3')]?.sha256,
        hashBytes(utf8.encode('cloud song')),
      );
    },
  );

  test('scan and final verification use separate progress counters', () async {
    final bytes = utf8.encode('cloud-only song');
    server.set('song.mp3', bytes);
    final state = SqliteStateStore(
      '${directory.path}${Platform.pathSeparator}progress.sqlite',
    );
    await state.open();
    addTearDown(state.close);
    final engine = SyncEngine(
      localStore: FileLocalStore(settings.localRoot),
      webDav: WebDavClient(),
      stateStore: state,
    );
    final progress = <SyncProgress>[];

    await engine.run(
      settings,
      secret: 'test-secret',
      cancellation: CancellationToken(),
      onProgress: progress.add,
    );

    final scan = progress.where((item) => item.phase == SyncPhase.scanning);
    expect(scan, isNotEmpty);
    expect(scan.every((item) => item.fileCount == null), isTrue);
    expect(scan.any((item) => item.bytesDone == bytes.length), isTrue);

    final comparison = progress.firstWhere(
      (item) => item.phase == SyncPhase.comparing,
    );
    // Scan hashing is shown separately. The scan kept its copy of this
    // remote-only file, so materializing it needs no further network data.
    expect(comparison.fileCount, 1);
    expect(comparison.totalBytes, 0);

    final verifyScan = progress.where(
      (item) => item.phase == SyncPhase.verifying && item.fileCount == null,
    );
    expect(verifyScan, isNotEmpty);
    expect(verifyScan.every((item) => item.totalBytes == null), isTrue);
    // The verified baseline from this run is reused instead of downloading
    // every remote file again.
    expect(verifyScan.every((item) => item.bytesDone == 0), isTrue);

    final verifyPaths = progress.where(
      (item) =>
          item.phase == SyncPhase.verifying &&
          item.fileCount != null &&
          item.totalBytes == null,
    );
    expect(verifyPaths, isNotEmpty);
    expect(verifyPaths.every((item) => item.bytesDone == 0), isTrue);
    expect(verifyPaths.last.filesDone, 1);
  });

  test('recovery network reads do not change the recovering phase', () async {
    server.set('song.mp3', utf8.encode('cloud-only song'));
    final state = SqliteStateStore(
      '${directory.path}${Platform.pathSeparator}recovery-progress.sqlite',
    );
    await state.open();
    addTearDown(state.close);
    final engine = SyncEngine(
      localStore: _CrashAfterCommitOnce(
        FileLocalStore(settings.localRoot),
        crashAtStage: true,
      ),
      webDav: WebDavClient(),
      stateStore: state,
    );

    await expectLater(_run(engine, settings), throwsA(isA<SyncFailure>()));
    final resumed = <SyncProgress>[];
    await engine.run(
      settings,
      secret: 'test-secret',
      cancellation: CancellationToken(),
      onProgress: resumed.add,
    );

    expect(resumed.first.phase, SyncPhase.recovering);
    expect(
      resumed
          .takeWhile((item) => item.phase != SyncPhase.scanning)
          .every((item) => item.phase == SyncPhase.recovering),
      isTrue,
    );
  });

  test('reset abandons recovery and copies back a missing target', () async {
    final state = SqliteStateStore(
      '${directory.path}${Platform.pathSeparator}reset.sqlite',
    );
    await state.open();
    addTearDown(state.close);
    final store = FileLocalStore(settings.localRoot);
    final engine = SyncEngine(
      localStore: store,
      webDav: WebDavClient(),
      stateStore: state,
    );
    server.set('song.mp3', utf8.encode('shared song'));
    await _run(engine, settings);
    expect(state.loadBaseline(), isNotEmpty);

    // Model a commit interrupted after moving the target into its backup.
    const id = '12345678-1234-1234-1234-123456789abc';
    final path = SyncPath.parse('song.mp3');
    final backup = File(
      '${settings.localRoot}${Platform.pathSeparator}.synctune-local-v2/sync'
      '${Platform.pathSeparator}$id.backup',
    );
    await backup.parent.create(recursive: true);
    await File('${settings.localRoot}${Platform.pathSeparator}song.mp3')
        .rename(backup.path);
    state.begin(
      PendingOperation(
        id: id,
        path: path,
        kind: 'write',
        expectedLocalHash: hashBytes(utf8.encode('outdated pending content')),
        expectedRemoteHash: hashBytes(utf8.encode('outdated pending content')),
        expectedSize: 24,
        previousLocalHash: hashBytes(utf8.encode('shared song')),
        previousRemoteHash: hashBytes(utf8.encode('shared song')),
        previousRemoteEtag: null,
        sourcePath: path,
        sourceSide: 'remote',
        localStage: id,
        localBackup: id,
        remoteBackup: null,
      ),
    );
    state
        .scanCheckpoint(reuse: false)
        .recordRemote(
          path,
          sha256: hashBytes(utf8.encode('cached song')),
          size: 11,
          etag: '"old"',
        );

    await engine.resetForFreshSync();
    state.close();
    await state.open();
    expect(state.loadPending(), isEmpty);
    expect(state.scanCheckpointCount(), 0);
    expect(state.loadBaseline(), isEmpty);
    final progress = <SyncProgress>[];
    await engine.run(
      settings,
      secret: 'test-secret',
      cancellation: CancellationToken(),
      onProgress: progress.add,
    );
    expect(progress.first.phase, SyncPhase.preparing);
    expect(progress.any((item) => item.phase == SyncPhase.recovering), isFalse);
    expect(progress.last.phase, SyncPhase.complete);
    expect(
      await File('${settings.localRoot}${Platform.pathSeparator}song.mp3')
          .readAsString(),
      'shared song',
    );
    expect(await backup.readAsString(), 'shared song');
    expect(state.loadBaseline().keys, <SyncPath>[path]);
  });

  test(
    'a one-sided local edit replaces the cloud file using its scanned ETag',
    () async {
      final local = File(
        '${settings.localRoot}${Platform.pathSeparator}song.mp3',
      );
      await local.writeAsString('old');
      final state = SqliteStateStore(
        '${directory.path}${Platform.pathSeparator}local-edit.sqlite',
      );
      await state.open();
      addTearDown(state.close);
      final engine = SyncEngine(
        localStore: FileLocalStore(settings.localRoot),
        webDav: WebDavClient(),
        stateStore: state,
      );

      await _run(engine, settings);
      final baselineTag = state
          .loadBaseline()[SyncPath.parse('song.mp3')]!
          .remoteEtag;
      expect(baselineTag, isNotNull);
      server.mutations.clear();
      server.rejectHttpIfMatchOnWrites = true;
      await local.writeAsString('local edit');

      await _run(engine, settings);

      expect(server.read('song.mp3'), utf8.encode('local edit'));
      expect(server.mutations, hasLength(1));
      expect(server.mutations.single.method, 'PUT');
      expect(server.mutations.single.path, '/dav/song.mp3');
      expect(server.mutations.single.ifMatch, isNull);
      expect(
        server.mutations.single.davIf,
        '<${server.url}/song.mp3> ([$baselineTag])',
      );
      expect(state.loadPending(), isEmpty);
    },
  );

  for (final oldPath in <String>['song.mp3', '旧曲 #1 [标签].mp3']) {
    test(
      'a local rename uploads the new path and conditionally deletes $oldPath',
      () async {
        final oldFile = File(
          '${settings.localRoot}${Platform.pathSeparator}$oldPath',
        );
        await oldFile.writeAsString('same song');
        final state = SqliteStateStore(
          '${directory.path}${Platform.pathSeparator}rename.sqlite',
        );
        await state.open();
        addTearDown(state.close);
        final engine = SyncEngine(
          localStore: FileLocalStore(settings.localRoot),
          webDav: WebDavClient(),
          stateStore: state,
        );

        await _run(engine, settings);
        final baselineTag = state
            .loadBaseline()[SyncPath.parse(oldPath)]!
            .remoteEtag;
        server.mutations.clear();
        server.rejectHttpIfMatchOnWrites = true;
        await oldFile.rename(
          '${settings.localRoot}${Platform.pathSeparator}new-song.mp3',
        );

        await _run(engine, settings);

        expect(server.read('new-song.mp3'), utf8.encode('same song'));
        expect(server.read(oldPath), isNull);
        expect(
          server.mutations.map((item) => item.method),
          containsAll(<String>['PUT', 'DELETE']),
        );
        expect(
          server.mutations
              .where((item) => item.method == 'DELETE')
              .single
              .davIf,
          '<${server.url}/${Uri(path: oldPath)}> ([$baselineTag])',
        );
        expect(state.loadPending(), isEmpty);
      },
    );
  }

  test('a 412 on local-edit PUT schedules a safe rescan', () async {
    final local = File(
      '${settings.localRoot}${Platform.pathSeparator}song.mp3',
    );
    await local.writeAsString('old');
    final state = SqliteStateStore(
      '${directory.path}${Platform.pathSeparator}put-race.sqlite',
    );
    await state.open();
    addTearDown(state.close);
    final engine = SyncEngine(
      localStore: FileLocalStore(settings.localRoot),
      webDav: WebDavClient(),
      stateStore: state,
    );

    await _run(engine, settings);
    server.replaceBeforeConditionalPut = utf8.encode('remote concurrent edit');
    await local.writeAsString('local edit');

    await expectLater(
      _run(engine, settings),
      throwsA(
        isA<SyncFailure>().having((error) => error.statusCode, 'status', 412),
      ),
    );

    expect(server.read('song.mp3'), utf8.encode('remote concurrent edit'));
    expect(state.loadPending(), hasLength(1));
    expect(state.loadPending().single.needsRescan, isTrue);
  });

  test('a rename keeps the uploaded song when the old-path DELETE races, then resumes', () async {
    final oldFile = File(
      '${settings.localRoot}${Platform.pathSeparator}song.mp3',
    );
    await oldFile.writeAsString('old song');
    final state = SqliteStateStore(
      '${directory.path}${Platform.pathSeparator}delete-race.sqlite',
    );
    await state.open();
    addTearDown(state.close);
    final engine = SyncEngine(
      localStore: FileLocalStore(settings.localRoot),
      webDav: WebDavClient(),
      stateStore: state,
    );
    await _run(engine, settings);
    final renamed = await oldFile.rename(
      '${settings.localRoot}${Platform.pathSeparator}new-song.mp3',
    );
    await renamed.writeAsString('edited song');
    server.replaceBeforeConditionalDelete = utf8.encode(
      'concurrent cloud edit',
    );
    server.mutations.clear();

    await expectLater(
      _run(engine, settings),
      throwsA(
        isA<SyncFailure>()
            .having((error) => error.statusCode, 'status', 412)
            .having((error) => error.path?.value, 'path', 'song.mp3')
            .having((error) => error.message, 'method', contains('DELETE')),
      ),
    );

    expect(server.read('new-song.mp3'), utf8.encode('edited song'));
    expect(server.read('song.mp3'), utf8.encode('concurrent cloud edit'));
    expect(state.loadPending().single.needsRescan, isTrue);
    expect(
      server.mutations.where((item) => item.method == 'DELETE'),
      hasLength(1),
    );

    await _run(engine, settings);

    expect(server.read('song.mp3'), isNull);
    expect(server.read('new-song.mp3'), utf8.encode('edited song'));
    expect(await renamed.readAsString(), 'edited song');
    expect(state.loadPending(), isEmpty);
    expect(state.loadBaseline().keys.single.value, 'new-song.mp3');
  });

  for (final journalScenario in <String>[
    'current',
    'legacy',
    'legacy with later local edit',
  ]) {
    test(
      'a 412 during the backup GET resumes safely ($journalScenario)',
      () async {
        final local = File(
          '${settings.localRoot}${Platform.pathSeparator}song.mp3',
        );
        await local.writeAsString('old');
        final state = SqliteStateStore(
          '${directory.path}${Platform.pathSeparator}backup-get-race.sqlite',
        );
        await state.open();
        addTearDown(state.close);
        final engine = SyncEngine(
          localStore: FileLocalStore(settings.localRoot),
          webDav: WebDavClient(),
          stateStore: state,
        );

        await _run(engine, settings);
        server.replaceBeforeConditionalGet = utf8.encode(
          'remote concurrent edit',
        );
        await local.writeAsString('local edit');

        await expectLater(
          _run(engine, settings),
          throwsA(
            isA<SyncFailure>().having(
              (error) => error.statusCode,
              'status',
              412,
            ),
          ),
        );

        expect(server.read('song.mp3'), utf8.encode('remote concurrent edit'));
        expect(state.loadPending(), hasLength(1));
        expect(state.loadPending().single.needsRescan, isTrue);

        if (journalScenario != 'current') {
          // Emulate the journal left by an older client after the same GET 412.
          final database = sqlite3.open(state.databasePath);
          try {
            database.execute('UPDATE pending_operations SET needs_rescan=0');
          } finally {
            database.close();
          }
        }
        if (journalScenario == 'legacy with later local edit') {
          await local.writeAsString('later local edit');
          await expectLater(
            _run(engine, settings),
            throwsA(isA<SyncFailure>()),
          );
          expect(state.loadPending(), hasLength(1));
          expect(state.loadPending().single.needsRescan, isFalse);
          expect(await local.readAsString(), 'later local edit');
          expect(
            server.read('song.mp3'),
            utf8.encode('remote concurrent edit'),
          );
          return;
        }
        await _run(engine, settings);

        expect(state.loadPending(), isEmpty);
        expect(server.read('song.mp3'), utf8.encode('remote concurrent edit'));
        expect(
          server.mutations.where((item) => item.method == 'PUT'),
          hasLength(2),
        );
        final conflict = state.loadBaseline().keys.singleWhere(
          (path) => path.value.contains('SyncTune conflict'),
        );
        expect(server.read(conflict.value), utf8.encode('local edit'));
      },
    );
  }

  test('uploaded FLAC records its comparison hash and is not downloaded again for verification', () async {
    final state = SqliteStateStore('${directory.path}/flac-upload.sqlite');
    await state.open();
    addTearDown(state.close);
    final engine = SyncEngine(
      localStore: FileLocalStore(settings.localRoot),
      webDav: WebDavClient(),
      stateStore: state,
    );
    final local = testFlac(['TITLE=Song', 'ARTIST=Artist']);
    await File('${settings.localRoot}/song.flac').writeAsBytes(local);

    await _run(engine, settings);

    expect(server.read('song.flac'), local);
    expect(server.getCount('song.flac'), 0);
    final saved = state.loadBaseline()[SyncPath.parse('song.flac')]!;
    expect(saved.comparisonHash, isNotNull);
    expect(saved.remoteModifiedMs, isNotNull);

    await _run(engine, settings);
    expect(server.getCount('song.flac'), 0);
    expect(server.mutations, hasLength(1));
  });

  test('subsequent sync reuses baseline for scan and verification without rereading unchanged MP3 and FLAC files', () async {
    final state = SqliteStateStore('${directory.path}/reuse-local.sqlite');
    await state.open();
    addTearDown(state.close);
    final engine = SyncEngine(
      localStore: FileLocalStore(settings.localRoot),
      webDav: WebDavClient(),
      stateStore: state,
    );
    final mp3 = File('${settings.localRoot}/song.mp3');
    final flac = File('${settings.localRoot}/song.flac');
    await mp3.writeAsString('unchanged mp3');
    await flac.writeAsBytes(testFlac(['TITLE=Song', 'ARTIST=Artist']));

    await _run(engine, settings);
    expect(state.loadBaseline()[SyncPath.parse('song.mp3')]?.localSize, 13);
    expect(
      state.loadBaseline()[SyncPath.parse('song.flac')]?.comparisonHash,
      isNotNull,
    );
    final mp3Gets = server.getCount('song.mp3');
    final flacGets = server.getCount('song.flac');

    final lines = <String>[];
    SyncDiagnostics.writer = lines.add;
    addTearDown(() => SyncDiagnostics.writer = null);
    final progress = <SyncProgress>[];
    await engine.run(
      settings,
      secret: 'test-secret',
      cancellation: CancellationToken(),
      onProgress: progress.add,
    );

    expect(
      progress
          .where((p) => p.phase == SyncPhase.scanning)
          .every((p) => p.bytesDone == 0),
      isTrue,
    );
    expect(
      progress
          .where((p) => p.phase == SyncPhase.verifying)
          .every((p) => p.bytesDone == 0),
      isTrue,
    );
    expect(server.getCount('song.mp3'), mp3Gets);
    expect(server.getCount('song.flac'), flacGets);

    final events = lines
        .map((s) => jsonDecode(s) as Map<String, dynamic>)
        .toList();
    for (final phase in <String>['scanning', 'verifying']) {
      final localScanEvents = events
          .where((e) => e['event'] == 'local_scan' && e['phase'] == phase)
          .toList();
      expect(localScanEvents, hasLength(2));
      expect(localScanEvents.every((e) => e['reuse'] == 'baseline'), isTrue);

      final remoteScanEvents = events
          .where((e) => e['event'] == 'remote_scan' && e['phase'] == phase)
          .toList();
      expect(remoteScanEvents, hasLength(2));
      expect(remoteScanEvents.every((e) => e['reuse'] == 'baseline'), isTrue);
    }
  });
}

Future<void> _run(SyncEngine engine, SyncSettings settings) => engine.run(
  settings,
  secret: 'test-secret',
  cancellation: CancellationToken(),
);

final class _CrashAfterCommitOnce implements LocalStore {
  _CrashAfterCommitOnce(this.delegate, {this.crashAtStage = false});
  final FileLocalStore delegate;
  final bool crashAtStage;
  bool _shouldCrash = true;

  @override
  String stageKey(String id) => delegate.stageKey(id);
  @override
  String backupKey(String id) => delegate.backupKey(id);
  @override
  Future<int?> modifiedMs(SyncPath path) => delegate.modifiedMs(path);
  @override
  Future<String?> stageHash(String id, CancellationToken token) =>
      delegate.stageHash(id, token);
  @override
  Future<Stream<List<int>>> readStage(String id, CancellationToken token) =>
      delegate.readStage(id, token);
  @override
  Future<String?> backupHash(String id, CancellationToken token) =>
      delegate.backupHash(id, token);
  @override
  Future<SyncScanResult> scan(
    CancellationToken token, {
    SyncByteProgress? onBytes,
    SyncFileProgress? onFile,
    ScanCheckpoint? checkpoint,
    Map<SyncPath, BaselineEntry>? baseline,
  }) => delegate.scan(
    token,
    onBytes: onBytes,
    onFile: onFile,
    checkpoint: checkpoint,
    baseline: baseline,
  );
  @override
  Future<Stream<List<int>>> read(SyncPath path, CancellationToken token) =>
      delegate.read(path, token);
  @override
  Future<String?> hash(SyncPath path, CancellationToken token) =>
      delegate.hash(path, token);
  @override
  Future<String> stage(
    String id,
    Stream<List<int>> source,
    String expected,
    CancellationToken token, {
    SyncByteProgress? onBytes,
    SyncPath? path,
  }) async {
    if (crashAtStage && _shouldCrash) {
      _shouldCrash = false;
      throw const SyncFailure('Simulated interruption before staging.');
    }
    return delegate.stage(
      id,
      source,
      expected,
      token,
      onBytes: onBytes,
      path: path,
    );
  }

  @override
  Future<void> commit(
    SyncPath path,
    String stageKey,
    String backupKey,
    String expected,
    String? previous,
    CancellationToken token,
  ) async {
    await delegate.commit(path, stageKey, backupKey, expected, previous, token);
    if (_shouldCrash) {
      _shouldCrash = false;
      throw const SyncFailure(
        'Simulated interruption after local publication.',
      );
    }
  }

  @override
  Future<void> deleteVerified(
    SyncPath path,
    String backupKey,
    String expected,
    CancellationToken token,
  ) => delegate.deleteVerified(path, backupKey, expected, token);
  @override
  Future<void> restore(
    SyncPath path,
    String backupKey,
    String expected,
    CancellationToken token,
  ) => delegate.restore(path, backupKey, expected, token);
  @override
  Future<bool> canResumeCommit(
    SyncPath path,
    String operationId,
    String expected,
    String? previous,
    CancellationToken token,
  ) => delegate.canResumeCommit(path, operationId, expected, previous, token);
  @override
  Future<void> cleanup(PendingOperation operation, CancellationToken token) =>
      delegate.cleanup(operation, token);
}

final class MemoryWebDav {
  MemoryWebDav._(this._server);
  final HttpServer _server;
  final Map<String, List<int>> _files = <String, List<int>>{};
  final Map<String, int> _fileVersions = <String, int>{};
  final Set<String> _directories = <String>{'/dav'};
  final Map<String, int> _getRequests = <String, int>{};
  String? rejectListingPath;
  List<int>? replaceBeforeConditionalPut;
  List<int>? replaceBeforeConditionalGet;
  List<int>? replaceBeforeConditionalDelete;
  bool rejectHttpIfMatchOnWrites = false;
  final List<
    ({
      String method,
      String path,
      String? ifMatch,
      String? ifNoneMatch,
      String? davIf,
    })
  >
  mutations =
      <
        ({
          String method,
          String path,
          String? ifMatch,
          String? ifNoneMatch,
          String? davIf,
        })
      >[];
  int _revision = 0;

  String get url => 'http://127.0.0.1:${_server.port}/dav';

  static Future<MemoryWebDav> start() async {
    final server = MemoryWebDav._(
      await HttpServer.bind(InternetAddress.loopbackIPv4, 0),
    );
    server._server.listen(server._handle);
    return server;
  }

  void set(String relative, List<int> bytes) {
    _revision++;
    final path = '/dav/$relative';
    final segments = relative.split('/');
    for (var index = 1; index < segments.length; index++) {
      _directories.add('/dav/${segments.take(index).join('/')}');
    }
    _files[path] = List<int>.of(bytes);
    _fileVersions[path] = _revision;
  }

  List<int>? read(String relative) => _files['/dav/$relative'];
  int getCount(String relative) => _getRequests['/dav/$relative'] ?? 0;

  Future<void> close() => _server.close(force: true);

  Future<void> _handle(HttpRequest request) async {
    final path = _normalize('/${request.uri.pathSegments.join('/')}');
    final depth = request.headers.value('depth');
    if (request.method == 'PROPFIND' && path == rejectListingPath) {
      request.response.statusCode = HttpStatus.internalServerError;
    } else if (request.method == 'MKCOL') {
      if (_directories.contains(path)) {
        request.response.statusCode = HttpStatus.methodNotAllowed;
      } else if (!_directories.contains(_parent(path))) {
        request.response.statusCode = HttpStatus.conflict;
      } else {
        _directories.add(path);
        request.response.statusCode = HttpStatus.created;
      }
    } else if (request.method == 'PROPFIND') {
      if (_directories.contains(path) && depth == '1') {
        final children = <String>{
          ..._files.keys.where((item) => _parent(item) == path),
          ..._directories.where(
            (item) => item != path && _parent(item) == path,
          ),
        };
        _respondMultiStatus(request, <String>[path, ...children]);
      } else if (_files.containsKey(path) || _directories.contains(path)) {
        _respondMultiStatus(request, <String>[path]);
      } else {
        request.response.statusCode = HttpStatus.notFound;
      }
    } else if (request.method == 'GET') {
      _getRequests[path] = (_getRequests[path] ?? 0) + 1;
      final ifMatch = request.headers.value(HttpHeaders.ifMatchHeader);
      final body = _files[path];
      final raceReplacement = replaceBeforeConditionalGet;
      if (ifMatch != null && raceReplacement != null) {
        replaceBeforeConditionalGet = null;
        _files[path] = List<int>.of(raceReplacement);
        _revision++;
        _fileVersions[path] = _revision;
        request.response.statusCode = HttpStatus.preconditionFailed;
      } else if (body == null) {
        request.response.statusCode = HttpStatus.notFound;
      } else if (ifMatch != null && ifMatch != _etag(path)) {
        request.response.statusCode = HttpStatus.preconditionFailed;
      } else {
        request.response.headers.set(HttpHeaders.etagHeader, _etag(path));
        request.response.add(body);
      }
    } else if (request.method == 'PUT') {
      final current = _files[path];
      final ifMatch = request.headers.value(HttpHeaders.ifMatchHeader);
      final ifNoneMatch = request.headers.value(HttpHeaders.ifNoneMatchHeader);
      final davIf = request.headers.value('if');
      final raceReplacement = replaceBeforeConditionalPut;
      if ((ifMatch != null || davIf != null) && raceReplacement != null) {
        replaceBeforeConditionalPut = null;
        _files[path] = List<int>.of(raceReplacement);
        _revision++;
        _fileVersions[path] = _revision;
        await request.drain<void>();
        request.response.statusCode = HttpStatus.preconditionFailed;
      } else if ((ifMatch != null &&
              (rejectHttpIfMatchOnWrites ||
                  current == null ||
                  ifMatch != _etag(path))) ||
          !_matchesDavCondition(request, path) ||
          (ifNoneMatch == '*' && current != null)) {
        await request.drain<void>();
        request.response.statusCode = HttpStatus.preconditionFailed;
      } else {
        final bytes = await request.fold<List<int>>(
          <int>[],
          (all, chunk) => all..addAll(chunk),
        );
        _files[path] = bytes;
        _revision++;
        _fileVersions[path] = _revision;
        request.response.statusCode = HttpStatus.created;
        request.response.headers.set(HttpHeaders.etagHeader, _etag(path));
      }
    } else if (request.method == 'DELETE') {
      final ifMatch = request.headers.value(HttpHeaders.ifMatchHeader);
      final raceReplacement = replaceBeforeConditionalDelete;
      if (raceReplacement != null) {
        replaceBeforeConditionalDelete = null;
        _files[path] = List<int>.of(raceReplacement);
        _revision++;
        _fileVersions[path] = _revision;
      }
      if (!_files.containsKey(path) ||
          (ifMatch != null &&
              (rejectHttpIfMatchOnWrites || ifMatch != _etag(path))) ||
          !_matchesDavCondition(request, path)) {
        request.response.statusCode = HttpStatus.preconditionFailed;
      } else {
        _files.remove(path);
        _fileVersions.remove(path);
        _revision++;
        request.response.statusCode = HttpStatus.noContent;
      }
    } else {
      request.response.statusCode = HttpStatus.methodNotAllowed;
    }
    if (request.method == 'PUT' || request.method == 'DELETE') {
      mutations.add((
        method: request.method,
        path: path,
        ifMatch: request.headers.value(HttpHeaders.ifMatchHeader),
        ifNoneMatch: request.headers.value(HttpHeaders.ifNoneMatchHeader),
        davIf: request.headers.value('if'),
      ));
    }
    await request.response.close();
  }

  bool _matchesDavCondition(HttpRequest request, String path) {
    final condition = request.headers.value('if');
    if (condition == null) return true;
    final match = RegExp(r'^<([^>]+)> \(\[("[^"]*")\]\)$')
        .firstMatch(condition);
    return match != null &&
        Uri.parse(match.group(1)!).path == request.uri.path &&
        _files.containsKey(path) &&
        match.group(2) == _etag(path);
  }

  void _respondMultiStatus(HttpRequest request, List<String> paths) {
    request.response.statusCode = 207;
    final xml = StringBuffer('<d:multistatus xmlns:d="DAV:">');
    for (final path in paths) {
      final directory = _directories.contains(path);
      final bytes = _files[path];
      final href = Uri(path: directory && path == '/dav' ? '/dav/' : path);
      xml.write('<d:response><d:href>$href</d:href><d:propstat><d:prop>');
      xml.write(
        directory
            ? '<d:resourcetype><d:collection/></d:resourcetype>'
            : '<d:resourcetype/>',
      );
      if (!directory && bytes != null) {
        xml.write('<d:getcontentlength>${bytes.length}</d:getcontentlength>');
        xml.write('<d:getetag>${_etag(path)}</d:getetag>');
        xml.write(
          '<d:getlastmodified>${_lastModified(path)}</d:getlastmodified>',
        );
      }
      xml.write(
        '</d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>',
      );
    }
    xml.write('</d:multistatus>');
    request.response.write(xml);
  }

  String _etag(String path) => '"${_fileVersions[path]}_${path.hashCode}"';
  String _lastModified(String path) => HttpDate.format(
    DateTime.utc(2025).add(Duration(minutes: _fileVersions[path] ?? 0)),
  );
  String _normalize(String path) =>
      path.length > 1 ? path.replaceFirst(RegExp(r'/+$'), '') : path;
  String _parent(String path) => path.substring(0, path.lastIndexOf('/'));
}
