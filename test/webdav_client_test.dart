import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:synctune/sync/state_store.dart';
import 'package:synctune/sync/sync_model.dart';
import 'package:synctune/sync/webdav_client.dart';

void main() {
  late HttpServer server;
  late Directory cache;
  late SyncSettings settings;

  setUp(() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    cache = await Directory.systemTemp.createTemp('synctune-webdav-');
    settings = SyncSettings(
      localRoot: cache.path,
      localRootId: 'local',
      localGeneration: 'generation',
      serverUrl: 'http://127.0.0.1:${server.port}/dav',
      remoteRoot: '',
      username: 'user',
      language: 'en',
    );
  });

  tearDown(() async {
    await server.close(force: true);
    await cache.delete(recursive: true);
  });

  test(
    'unchanged strong ETag reuses the confirmed hash without downloading',
    () async {
      var getCount = 0;
      server.listen((request) async {
        if (request.method == 'PROPFIND') {
          request.response.statusCode = 207;
          request.response.write(_listing(etag: '"v1"', length: 4));
        } else {
          getCount++;
          request.response.statusCode = HttpStatus.internalServerError;
        }
        await request.response.close();
      });
      final path = SyncPath.parse('song.mp3');
      final baseline = <SyncPath, BaselineEntry>{
        path: BaselineEntry(
          path: path,
          sha256: _hash('song'),
          localModifiedMs: 0,
          remoteEtag: '"v1"',
          remoteSize: 4,
        ),
      };

      final files = await WebDavClient().scan(
        settings,
        baseline,
        cache,
        CancellationToken(),
      );

      expect(getCount, 0);
      expect(files.files.single.sha256, _hash('song'));
      expect(files.files.single.etag, '"v1"');
    },
  );

  test(
    'weak ETag with matching size and Last-Modified reuses the baseline',
    () async {
      var getCount = 0;
      final modified = DateTime.utc(2025, 1, 2, 3, 4, 5);
      server.listen((request) async {
        if (request.method == 'PROPFIND') {
          request.response.statusCode = 207;
          request.response.write(
            _listing(
              etag: 'W/"v1"',
              length: 4,
              lastModified: HttpDate.format(modified),
            ),
          );
        } else {
          getCount++;
          request.response.statusCode = HttpStatus.internalServerError;
        }
        await request.response.close();
      });
      final path = SyncPath.parse('song.mp3');
      final baseline = <SyncPath, BaselineEntry>{
        path: BaselineEntry(
          path: path,
          sha256: _hash('song'),
          localModifiedMs: 0,
          remoteEtag: 'W/"v1"',
          remoteModifiedMs: modified.millisecondsSinceEpoch,
          remoteSize: 4,
        ),
      };

      final files = await WebDavClient().scan(
        settings,
        baseline,
        cache,
        CancellationToken(),
      );

      expect(getCount, 0);
      expect(files.files.single.sha256, _hash('song'));
      expect(files.files.single.etag, 'W/"v1"');
      expect(files.files.single.modifiedMs, modified.millisecondsSinceEpoch);
    },
  );

  test(
    'missing ETag falls back to size and Last-Modified and detects changes',
    () async {
      var getCount = 0;
      var content = 'song';
      var modified = DateTime.utc(2025, 1, 2, 3, 4, 5);
      server.listen((request) async {
        if (request.method == 'PROPFIND') {
          request.response.statusCode = 207;
          request.response.write(
            _listing(
              length: content.length,
              lastModified: HttpDate.format(modified),
            ),
          );
        } else if (request.method == 'GET') {
          getCount++;
          request.response.write(content);
        }
        await request.response.close();
      });
      final path = SyncPath.parse('song.mp3');
      final client = WebDavClient();

      final first = await client.scan(
        settings,
        const <SyncPath, BaselineEntry>{},
        cache,
        CancellationToken(),
      );
      expect(getCount, 1);
      expect(first.files.single.sha256, _hash('song'));

      final baseline = <SyncPath, BaselineEntry>{
        path: BaselineEntry(
          path: path,
          sha256: _hash('song'),
          localModifiedMs: 0,
          remoteEtag: null,
          remoteModifiedMs: modified.millisecondsSinceEpoch,
          remoteSize: 4,
        ),
      };
      final unchanged = await client.scan(
        settings,
        baseline,
        cache,
        CancellationToken(),
      );
      expect(getCount, 1);
      expect(unchanged.files.single.sha256, _hash('song'));

      content = 'edited';
      modified = modified.add(const Duration(seconds: 1));
      final changed = await client.scan(
        settings,
        baseline,
        cache,
        CancellationToken(),
      );
      expect(getCount, 2);
      expect(changed.files.single.sha256, _hash('edited'));
      expect(changed.files.single.size, 6);
    },
  );

  test(
    'weak ETag is hashed from file content and listing failures stop the scan',
    () async {
      var forbidden = false;
      var getCount = 0;
      server.listen((request) async {
        if (request.method == 'PROPFIND') {
          if (forbidden) {
            request.response.statusCode = HttpStatus.forbidden;
          } else {
            request.response.statusCode = 207;
            request.response.write(_listing(etag: 'W/"v1"', length: 4));
          }
        } else if (request.method == 'GET') {
          getCount++;
          request.response.headers.set(HttpHeaders.etagHeader, 'W/"v1"');
          request.response.write('song');
        }
        await request.response.close();
      });

      final client = WebDavClient();
      final files = await client.scan(
        settings,
        const <SyncPath, BaselineEntry>{},
        cache,
        CancellationToken(),
      );
      expect(getCount, 1);
      expect(files.files.single.sha256, _hash('song'));

      forbidden = true;
      await expectLater(
        client.scan(
          settings,
          const <SyncPath, BaselineEntry>{},
          cache,
          CancellationToken(),
        ),
        throwsA(
          isA<SyncFailure>().having(
            (error) => error.statusCode,
            'statusCode',
            403,
          ),
        ),
      );
    },
  );

  test('missing content length is measured from the downloaded body', () async {
    var getCount = 0;
    server.listen((request) async {
      if (request.method == 'PROPFIND') {
        request.response.statusCode = 207;
        request.response.write(_listing(etag: 'W/"v1"', length: null));
      } else {
        getCount++;
        request.response.write('song');
      }
      await request.response.close();
    });

    final files = await WebDavClient().scan(
      settings,
      const <SyncPath, BaselineEntry>{},
      cache,
      CancellationToken(),
    );

    expect(getCount, 1);
    expect(files.files.single.size, 4);
    expect(files.files.single.sha256, _hash('song'));
  });

  test(
    'a dropped GET socket retries and hashes only the complete response',
    () async {
      var getCount = 0;
      server.listen((request) async {
        if (request.method == 'PROPFIND') {
          request.response.statusCode = 207;
          request.response.write(_listing(etag: '"v1"', length: 4));
          await request.response.close();
          return;
        }
        getCount++;
        if (getCount == 1) {
          final socket = await request.response.detachSocket();
          socket.destroy();
          return;
        }
        request.response.headers.set(HttpHeaders.etagHeader, '"v1"');
        request.response.write('song');
        await request.response.close();
      });

      final files = await WebDavClient().scan(
        settings,
        const <SyncPath, BaselineEntry>{},
        cache,
        CancellationToken(),
      );

      expect(getCount, 2);
      expect(files.files.single.size, 4);
      expect(files.files.single.sha256, _hash('song'));
    },
  );

  test('cancelling a stalled GET body interrupts the scan promptly', () async {
    final getStarted = Completer<void>();
    server.listen((request) async {
      if (request.method == 'PROPFIND') {
        request.response.statusCode = 207;
        request.response.write(_listing(etag: 'W/"v1"', length: 4));
        await request.response.close();
        return;
      }
      request.response.headers.set(HttpHeaders.etagHeader, 'W/"v1"');
      await request.response.flush();
      getStarted.complete();
    });
    final cancellation = CancellationToken();
    final scan = WebDavClient().scan(
      settings,
      const <SyncPath, BaselineEntry>{},
      cache,
      cancellation,
    );

    await getStarted.future.timeout(const Duration(seconds: 3));
    cancellation.cancel();
    await expectLater(
      scan.timeout(const Duration(seconds: 3)),
      throwsA(isA<SyncCancelled>()),
    );
  });

  test(
    'strong ETag checkpoint reuses its size when the listing omits length',
    () async {
      var getCount = 0;
      server.listen((request) async {
        if (request.method == 'PROPFIND') {
          request.response.statusCode = 207;
          request.response.write(_listing(etag: '"v1"', length: null));
        } else {
          getCount++;
          request.response.statusCode = HttpStatus.internalServerError;
        }
        await request.response.close();
      });
      final path = SyncPath.parse('song.mp3');
      final state = SqliteStateStore(
        '${cache.path}${Platform.pathSeparator}state.sqlite',
      );
      await state.open();
      try {
        state
            .scanCheckpoint(reuse: false)
            .recordRemote(path, sha256: _hash('song'), size: 4, etag: '"v1"');
        final files = await WebDavClient().scan(
          settings,
          const <SyncPath, BaselineEntry>{},
          cache,
          CancellationToken(),
          checkpoint: state.scanCheckpoint(reuse: true),
        );

        expect(getCount, 0);
        expect(files.files.single.sha256, _hash('song'));
        expect(files.files.single.size, 4);
      } finally {
        state.close();
      }
    },
  );

  test(
    'HTTP 412 on conditional replacement stops without an unconditional retry',
    () async {
      var putCount = 0;
      String? condition;
      server.listen((request) async {
        if (request.method == 'PROPFIND') {
          request.response.statusCode = 207;
          request.response.write(_fileMetadata(etag: '"v1"', length: 3));
        } else if (request.method == 'GET') {
          request.response.headers.set(HttpHeaders.etagHeader, '"v1"');
          request.response.write('old');
        } else if (request.method == 'PUT') {
          putCount++;
          condition = request.headers.value('if');
          expect(request.headers.value('if-match'), isNull);
          expect(request.headers.value('cache-control'), 'no-cache');
          expect(request.headers.value('pragma'), 'no-cache');
          await request.drain<void>();
          request.response.statusCode = 412;
        }
        await request.response.close();
      });
      final oldHash = _hash('old');
      final replacement = utf8.encode('new');

      await expectLater(
        WebDavClient().put(
          settings,
          SyncPath.parse('song.mp3'),
          Stream<List<int>>.value(replacement),
          replacement.length,
          oldHash,
          '"v1"',
          '${cache.path}${Platform.pathSeparator}song.backup',
          CancellationToken(),
        ),
        throwsA(
          isA<SyncFailure>().having(
            (error) => error.statusCode,
            'statusCode',
            412,
          ),
        ),
      );
      expect(putCount, 1);
      expect(condition, '<${settings.serverUrl}/song.mp3> (["v1"])');
    },
  );

  test('connection test is a read-only PROPFIND of the complete URL', () async {
    final existing = settings;
    settings = SyncSettings(
      localRoot: existing.localRoot,
      localRootId: existing.localRootId,
      localGeneration: existing.localGeneration,
      serverUrl: existing.serverUrl,
      remoteRoot: 'Music/synctune',
      username: existing.username,
      language: existing.language,
    );
    final methods = <String>[];
    final paths = <String>[];
    var depth = '';
    server.listen((request) async {
      methods.add(request.method);
      paths.add(request.uri.path);
      depth = request.headers.value('depth') ?? '';
      request.response.statusCode = 207;
      request.response.write(_folderMetadata(request.uri.path));
      await request.response.close();
    });

    await WebDavClient().testConnection(
      settings,
      secret: 'saved-secret',
      token: CancellationToken(),
    );

    expect(methods, <String>['PROPFIND']);
    expect(paths, <String>['/dav/Music/synctune/']);
    expect(depth, '0');
  });

  test('connection test reports redirects without following them', () async {
    var requests = 0;
    server.listen((request) async {
      requests++;
      request.response.statusCode = HttpStatus.found;
      request.response.headers.set(HttpHeaders.locationHeader, '/other');
      await request.response.close();
    });

    await expectLater(
      WebDavClient().testConnection(
        settings,
        secret: 'secret',
        token: CancellationToken(),
      ),
      throwsA(
        isA<SyncFailure>().having(
          (error) => error.statusCode,
          'statusCode',
          302,
        ),
      ),
    );
    expect(requests, 1);
  });

  test('DELETE retries with If-Match when tagged If header receives 412 on unchanged target', () async {
    var deleteCount = 0;
    var propfindCount = 0;
    final ifHeaders = <String?>[];
    final ifMatchHeaders = <String?>[];
    server.listen((request) async {
      if (request.method == 'PROPFIND') {
        propfindCount++;
        if (deleteCount > 0 && propfindCount > 2) {
          // Confirmation PROPFIND after deletion returns 404
          request.response.statusCode = 404;
        } else {
          request.response.statusCode = 207;
          request.response.write(_fileMetadata(etag: '"v1"', length: 4));
        }
      } else if (request.method == 'GET') {
        request.response.headers.set(HttpHeaders.etagHeader, '"v1"');
        request.response.write('song');
      } else if (request.method == 'DELETE') {
        deleteCount++;
        ifHeaders.add(request.headers.value('if'));
        ifMatchHeaders.add(request.headers.value('if-match'));
        if (deleteCount == 1) {
          // First DELETE with tagged If header is rejected by server with 412 (like Koofr)
          request.response.statusCode = 412;
        } else {
          // Second DELETE with If-Match succeeds
          request.response.statusCode = 204;
        }
      }
      await request.response.close();
    });

    final backupPath = '${cache.path}${Platform.pathSeparator}song.backup';
    await WebDavClient().delete(
      settings,
      SyncPath.parse('song.mp3'),
      _hash('song'),
      '"v1"',
      backupPath,
      CancellationToken(),
    );

    expect(deleteCount, 2);
    expect(ifHeaders.first, '<${settings.serverUrl}/song.mp3> (["v1"])');
    expect(ifMatchHeaders.last, '"v1"');
  });
}

String _folderMetadata(String href) =>
    '''
<?xml version="1.0" encoding="utf-8"?>
<d:multistatus xmlns:d="DAV:">
  <d:response><d:href>$href</d:href><d:propstat>
    <d:prop><d:resourcetype><d:collection/></d:resourcetype></d:prop>
    <d:status>HTTP/1.1 200 OK</d:status>
  </d:propstat></d:response>
</d:multistatus>
''';

String _listing({String? etag, required int? length, String? lastModified}) =>
    '''
<?xml version="1.0" encoding="utf-8"?>
<d:multistatus xmlns:d="DAV:">
  <d:response><d:href>/dav/</d:href><d:propstat>
    <d:prop><d:resourcetype><d:collection/></d:resourcetype></d:prop>
    <d:status>HTTP/1.1 200 OK</d:status>
  </d:propstat></d:response>
  <d:response><d:href>/dav/song.mp3</d:href><d:propstat>
    <d:prop><d:resourcetype/>${length == null ? '' : '<d:getcontentlength>$length</d:getcontentlength>'}${etag == null ? '' : '<d:getetag>$etag</d:getetag>'}${lastModified == null ? '' : '<d:getlastmodified>$lastModified</d:getlastmodified>'}</d:prop>
    <d:status>HTTP/1.1 200 OK</d:status>
  </d:propstat></d:response>
</d:multistatus>
''';

String _fileMetadata({required String etag, required int length}) =>
    '''
<?xml version="1.0" encoding="utf-8"?>
<d:multistatus xmlns:d="DAV:">
  <d:response><d:href>/dav/song.mp3</d:href><d:propstat>
    <d:prop><d:resourcetype/><d:getcontentlength>$length</d:getcontentlength><d:getetag>$etag</d:getetag></d:prop>
    <d:status>HTTP/1.1 200 OK</d:status>
  </d:propstat></d:response>
</d:multistatus>
''';

String _hash(String value) => hashBytes(utf8.encode(value));
