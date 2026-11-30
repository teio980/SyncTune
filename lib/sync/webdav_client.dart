import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:xml/xml.dart';

import 'flac_comparison.dart';
import 'sync_model.dart';
import 'sync_diagnostics.dart';

final class WebDavClient {
  WebDavClient({Dio? dio, this.scanCacheBudgetBytes = 2 * 1024 * 1024 * 1024})
    : _dio =
          dio ??
          Dio(
            BaseOptions(
              connectTimeout: const Duration(seconds: 20),
              sendTimeout: const Duration(minutes: 5),
              receiveTimeout: const Duration(minutes: 5),
              followRedirects: false,
              responseType: ResponseType.bytes,
            ),
          );

  final Dio _dio;

  /// Upper bound for remote content kept on disk after a scan read it. A kept
  /// copy is reused as the transfer source, so a changed WebDAV file is
  /// downloaded once instead of once to hash and again to copy. Files beyond
  /// the budget are only hashed, which bounds temporary disk use on phones.
  final int scanCacheBudgetBytes;

  Uri _endpoint(SyncSettings settings) {
    final uri = Uri.tryParse(settings.serverUrl.trim());
    if (uri == null ||
        !uri.hasAuthority ||
        (uri.scheme != 'https' && uri.scheme != 'http') ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment) {
      throw const SyncFailure(
        'Enter a valid WebDAV URL without embedded credentials, query, or fragment.',
      );
    }
    return uri;
  }

  List<String> _rootSegments(SyncSettings settings) {
    final raw = settings.remoteRoot.trim();
    if (raw.isEmpty || raw == '/') return const <String>[];
    if (raw.startsWith('/') || raw.contains('\\') || raw.contains('\u0000')) {
      throw const SyncFailure('The WebDAV folder must be a relative path.');
    }
    final pieces = raw.split('/').where((part) => part.isNotEmpty).toList();
    for (final piece in pieces) {
      if (piece == '.' ||
          piece == '..' ||
          piece.contains('/') ||
          piece.contains('?') ||
          piece.contains('#')) {
        throw const SyncFailure(
          'The WebDAV folder contains an unsupported path segment.',
        );
      }
    }
    return pieces;
  }

  Uri _rootUri(SyncSettings settings) {
    final endpoint = _endpoint(settings);
    final uri = endpoint.replace(
      pathSegments: <String>[
        ...endpoint.pathSegments.where((s) => s.isNotEmpty),
        ..._rootSegments(settings),
      ],
      query: null,
      fragment: null,
    );
    return uri.path.endsWith('/') ? uri : uri.replace(path: '${uri.path}/');
  }

  Uri _uri(SyncSettings settings, SyncPath path) {
    final root = _rootUri(settings);
    return root.replace(
      pathSegments: <String>[
        ...root.pathSegments.where((s) => s.isNotEmpty),
        ...path.value.split('/'),
      ],
      query: null,
      fragment: null,
    );
  }

  Map<String, String> _headers(
    SyncSettings settings, {
    Map<String, String> extra = const <String, String>{},
  }) {
    final values = <String, String>{
      ...extra,
      HttpHeaders.acceptEncodingHeader: 'identity',
    };
    if (settings.username.isNotEmpty) {
      values[HttpHeaders.authorizationHeader] =
          'Basic ${base64Encode(utf8.encode('${settings.username}:${_secret(settings)}'))}';
    }
    return values;
  }

  String _activeSecret = '';
  void setSecret(String value) => _activeSecret = value;
  void clearSecret() => _activeSecret = '';
  String _secret(SyncSettings _) => _activeSecret;

  Future<void> testConnection(
    SyncSettings settings, {
    required String secret,
    required CancellationToken token,
  }) async {
    setSecret(secret);
    try {
      final root = _rootUri(settings);
      if (!await _metadataDirectory(settings, root, token)) {
        throw const SyncFailure(
          'The WebDAV URL does not identify an existing folder.',
        );
      }
    } finally {
      clearSecret();
    }
  }

  static const _readOnlyMethods = <String>{
    'GET',
    'HEAD',
    'PROPFIND',
    'OPTIONS',
  };
  static const _retryDelays = <Duration>[
    Duration(seconds: 1),
    Duration(seconds: 3),
    Duration(seconds: 8),
  ];

  /// Waits before a retry, returning early (and throwing) on cancellation.
  static Future<void> _retryPause(int attempt, CancellationToken token) async {
    final delay = _retryDelays[min(attempt, _retryDelays.length - 1)];
    await Future.any<void>(<Future<void>>[
      Future<void>.delayed(delay),
      token.whenCancelled,
    ]);
    token.throwIfCancelled();
  }

  static Future<void> _forEachChunk(
    Stream<List<int>> stream,
    CancellationToken token,
    Future<void> Function(List<int> chunk) onChunk,
  ) async {
    token.throwIfCancelled();
    final iterator = StreamIterator<List<int>>(stream);
    Future<void>? streamCancellation;
    final removeCancellationListener = token.listen(() {
      streamCancellation ??= iterator.cancel();
    });
    try {
      while (await iterator.moveNext()) {
        token.throwIfCancelled();
        await onChunk(iterator.current);
      }
      token.throwIfCancelled();
    } finally {
      removeCancellationListener();
      await (streamCancellation ?? iterator.cancel());
    }
  }

  static bool _isTransportFailure(DioException error) {
    switch (error.type) {
      case DioExceptionType.connectionError:
      case DioExceptionType.connectionTimeout:
      case DioExceptionType.receiveTimeout:
      case DioExceptionType.sendTimeout:
        return true;
      case DioExceptionType.unknown:
        final cause = error.error;
        return cause is SocketException ||
            cause is HttpException ||
            cause is TlsException ||
            cause is TimeoutException;
      default:
        return false;
    }
  }

  Future<Response<T>> _request<T>(
    SyncSettings settings,
    String method,
    Uri uri,
    CancellationToken token, {
    Object? data,
    Map<String, String> headers = const <String, String>{},
    ResponseType responseType = ResponseType.bytes,
    int? contentLength,
    bool conditionalMutation = false,
    bool retryTransport = true,
  }) async {
    final retries = retryTransport && _readOnlyMethods.contains(method)
        ? _retryDelays.length
        : 0;
    for (var attempt = 0; ; attempt++) {
      try {
        return await _requestOnce<T>(
          settings,
          method,
          uri,
          token,
          data: data,
          headers: headers,
          responseType: responseType,
          contentLength: contentLength,
          conditionalMutation: conditionalMutation,
        );
      } on SyncFailure catch (error) {
        if (!error.retryable || attempt >= retries) rethrow;
        await _retryPause(attempt, token);
      }
    }
  }

  Future<Response<T>> _requestOnce<T>(
    SyncSettings settings,
    String method,
    Uri uri,
    CancellationToken token, {
    Object? data,
    Map<String, String> headers = const <String, String>{},
    ResponseType responseType = ResponseType.bytes,
    int? contentLength,
    bool conditionalMutation = false,
  }) async {
    token.throwIfCancelled();
    final cancel = CancelToken();
    final removeCancellationListener = token.listen(
      () => cancel.cancel('Sync cancelled.'),
    );
    final allHeaders = _headers(settings, extra: headers);
    SyncDiagnostics.record('http_request', {
      'method': method,
      'contentLength': contentLength,
      'conditionalMutation': conditionalMutation,
    });
    if (contentLength != null) {
      allHeaders[HttpHeaders.contentLengthHeader] = '$contentLength';
    }
    try {
      final response = await _dio.requestUri<T>(
        uri,
        data: data,
        cancelToken: cancel,
        options: Options(
          method: method,
          headers: allHeaders,
          responseType: responseType,
          followRedirects: false,
          receiveDataWhenStatusError: true,
          validateStatus: (_) => true,
        ),
      );
      token.throwIfCancelled();
      final code = response.statusCode ?? 0;
      SyncDiagnostics.record('http_response', {
        'method': method,
        'statusCode': code,
      });
      if (code == 412) {
        final relative = _relativeSegments(_rootUri(settings), uri);
        throw SyncFailure(
          'The WebDAV server rejected the $method precondition (HTTP 412). Start a new scan.',
          path: relative == null || relative.isEmpty
              ? null
              : SyncPath.parse(relative.join('/')),
          statusCode: 412,
          conditionalWriteRejected: conditionalMutation,
        );
      }
      if (code == 401) {
        throw const SyncFailure(
          'The WebDAV server rejected the account (HTTP 401).',
          statusCode: 401,
        );
      }
      if (code == 403) {
        throw const SyncFailure(
          'The WebDAV account does not have permission (HTTP 403).',
          statusCode: 403,
        );
      }
      if (code == 507) {
        throw const SyncFailure(
          'The WebDAV server has insufficient storage (HTTP 507).',
          statusCode: 507,
        );
      }
      if (code >= 300 && code < 400) {
        throw SyncFailure(
          'WebDAV redirects are not followed; server returned HTTP $code.',
          statusCode: code,
        );
      }
      return response;
    } on DioException catch (error) {
      if (token.isCancelled || error.type == DioExceptionType.cancel) {
        throw const SyncCancelled();
      }
      final type =
          error.type == DioExceptionType.connectionTimeout ||
              error.type == DioExceptionType.receiveTimeout ||
              error.type == DioExceptionType.sendTimeout
          ? 'The WebDAV request timed out.'
          : 'The WebDAV request failed.';
      throw SyncFailure(
        '$type ${error.message ?? ''}'.trim(),
        statusCode: error.response?.statusCode,
        retryable:
            _readOnlyMethods.contains(method) && _isTransportFailure(error),
      );
    } finally {
      removeCancellationListener();
    }
  }

  Future<SyncScanResult> scan(
    SyncSettings settings,
    Map<SyncPath, BaselineEntry> baseline,
    Directory cacheDirectory,
    CancellationToken token, {
    void Function(String path)? onFile,
    SyncByteProgress? onBytes,
    SyncFileProgress? onMusicFile,
    ScanCheckpoint? checkpoint,
  }) async {
    await cacheDirectory.create(recursive: true);
    final root = _rootUri(settings);
    final queue = <({Uri uri, String relative})>[(uri: root, relative: '')];
    final output = <SyncFile>[];
    final occupiedPaths = <SyncOccupiedPath>[];
    final seen = <String>{};
    var cachedBytes = 0;
    while (queue.isNotEmpty) {
      token.throwIfCancelled();
      final current = queue.removeLast();
      final response = await _request<List<int>>(
        settings,
        'PROPFIND',
        current.uri,
        token,
        headers: const <String, String>{
          'Depth': '1',
          HttpHeaders.contentTypeHeader: 'application/xml; charset=utf-8',
        },
        data: utf8.encode(
          '<?xml version="1.0" encoding="utf-8"?><d:propfind xmlns:d="DAV:"><d:prop><d:resourcetype/><d:getcontentlength/><d:getetag/><d:getlastmodified/></d:prop></d:propfind>',
        ),
      );
      if (response.statusCode != 207) {
        _requireSuccess(response.statusCode, 'List WebDAV folder');
        throw const SyncFailure(
          'The WebDAV server did not return a multistatus directory listing.',
        );
      }
      final bytes = response.data ?? const <int>[];
      final document = XmlDocument.parse(utf8.decode(bytes));
      if (document.rootElement.name.local != 'multistatus' ||
          document.rootElement.name.namespaceUri != 'DAV:') {
        throw const SyncFailure(
          'The WebDAV server returned an invalid directory listing.',
        );
      }
      final currentSegments = current.relative.isEmpty
          ? const <String>[]
          : current.relative.split('/');
      var foundCurrent = false;
      for (final element in document.descendants.whereType<XmlElement>().where(
        (item) => item.name.local == 'response',
      )) {
        token.throwIfCancelled();
        final href = _childText(element, 'href');
        if (href == null || href.isEmpty) {
          throw const SyncFailure(
            'The WebDAV server returned a listing entry without a path.',
          );
        }
        final targetUri = current.uri.resolve(href);
        _assertSameOrigin(_endpoint(settings), targetUri);
        if (targetUri.userInfo.isNotEmpty ||
            targetUri.hasQuery ||
            targetUri.hasFragment) {
          throw SyncFailure(
            'The WebDAV server returned an invalid file URL: "$href".',
          );
        }
        final relativeSegments = _relativeSegments(root, targetUri);
        if (relativeSegments == null) {
          throw SyncFailure(
            'The WebDAV server returned a path outside the selected folder: "$href".',
          );
        }
        final samePrefix =
            relativeSegments.length >= currentSegments.length &&
            List.generate(
              currentSegments.length,
              (index) => relativeSegments[index] == currentSegments[index],
            ).every((same) => same);
        if (!samePrefix ||
            relativeSegments.length > currentSegments.length + 1) {
          throw SyncFailure(
            'The WebDAV server returned an entry outside the current folder: "$href".',
          );
        }
        if (relativeSegments.length == currentSegments.length) {
          final self = _parseResponse(element, pathForError: current.relative);
          if (!self.isCollection) {
            throw SyncFailure(
              'The WebDAV path is not a folder: "${current.relative}".',
            );
          }
          foundCurrent = true;
          continue;
        }
        final name = relativeSegments.last;
        if (name.toLowerCase() == '.synctune' ||
            name.toLowerCase() == '.synctune-local') {
          continue;
        }
        final rel = relativeSegments.join('/');
        if (!seen.add(rel)) {
          throw SyncFailure(
            'The WebDAV listing contains a duplicate path "$rel".',
          );
        }
        final entry = _parseResponse(element, pathForError: rel);
        final occupiedPath = SyncPath.parse(rel);
        occupiedPaths.add(
          SyncOccupiedPath(path: rel, isDirectory: entry.isCollection),
        );
        if (entry.isCollection) {
          final collectionUri = targetUri.path.endsWith('/')
              ? targetUri
              : targetUri.replace(path: '${targetUri.path}/');
          queue.add((uri: collectionUri, relative: rel));
          continue;
        }
        if (!musicExtensions.contains(name.split('.').last.toLowerCase())) {
          continue;
        }
        final path = occupiedPath;
        if (entry.length != null && entry.length! < 0) {
          throw SyncFailure(
            'The WebDAV server returned an invalid file length.',
            path: path,
          );
        }
        final etag = entry.etag;
        final saved = baseline[path];
        onFile?.call(path.value);
        await onMusicFile?.call(path);
        final isFlac = path.name.toLowerCase().endsWith('.flac');
        final canReuseBaseline =
            saved != null &&
            (!isFlac || saved.comparisonHash != null) &&
            _matchesRemoteValidator(
              saved,
              etag: etag,
              length: entry.length,
              modifiedMs: entry.modifiedMs,
            );
        if (canReuseBaseline) {
          SyncDiagnostics.record('remote_scan', {
            'path': path.value,
            'reuse': 'baseline',
            'etag': etag,
            'sha256': saved.remoteSha256,
            'size': entry.length,
            'modifiedMs': entry.modifiedMs,
            'validator': _isStrongEtag(etag)
                ? 'strong_etag'
                : _hasEtag(etag)
                ? 'weak_etag'
                : 'last_modified',
          });
          output.add(
            SyncFile(
              path: path,
              sha256: saved.remoteSha256,
              size: entry.length ?? saved.remoteSize,
              etag: etag,
              modifiedMs: saved.remoteModifiedMs ?? entry.modifiedMs ?? 0,
              comparisonHash: saved.comparisonHash,
            ),
          );
          continue;
        }
        final listedLength = entry.length;
        final checkpointed = !isFlac && _hasEtag(etag)
            ? checkpoint?.remoteFile(path, etag: etag!, size: listedLength)
            : null;
        if (checkpointed != null) {
          SyncDiagnostics.record('remote_scan', {
            'path': path.value,
            'reuse': 'checkpoint',
            'etag': etag,
            'sha256': checkpointed.sha256,
            'size': checkpointed.size,
            'modifiedMs': entry.modifiedMs,
          });
          output.add(
            SyncFile(
              path: path,
              sha256: checkpointed.sha256,
              size: checkpointed.size,
              etag: etag,
              modifiedMs: entry.modifiedMs ?? 0,
            ),
          );
          continue;
        }
        SyncDiagnostics.record('remote_scan', {
          'path': path.value,
          'reuse': 'none',
          'etag': etag,
          'strongEtag': _isStrongEtag(etag),
          'size': entry.length,
          'modifiedMs': entry.modifiedMs,
          'baselinePresent': saved != null,
          'baselineEtag': saved?.remoteEtag,
          'baselineModifiedMs': saved?.remoteModifiedMs,
          'baselineHash': saved?.sha256,
          'reason': saved == null
              ? 'no_baseline'
              : isFlac && saved.comparisonHash == null
              ? 'missing_comparison'
              : !_hasEtag(etag) &&
                    (entry.modifiedMs == null || entry.modifiedMs! <= 0)
              ? 'no_validator'
              : 'validator_changed',
        });
        final keep =
            listedLength != null &&
                listedLength >= 0 &&
                cachedBytes + listedLength <= scanCacheBudgetBytes
            ? File(
                '${cacheDirectory.path}${Platform.pathSeparator}scan-${_temporaryId()}.part',
              )
            : null;
        final hashed = await _hashRemote(
          settings,
          path,
          token,
          purpose: 'scan_hash',
          etag: etag,
          expectedLength: entry.length,
          keepAs: keep,
          onBytes: onBytes == null
              ? null
              : (bytes) async {
                  await onBytes(path, bytes);
                },
        );
        if (keep != null) cachedBytes += hashed.length;
        if (_hasEtag(etag) && (hashed.etag == null || hashed.etag == etag)) {
          checkpoint?.recordRemote(
            path,
            sha256: hashed.sha256,
            size: hashed.length,
            etag: etag!,
          );
        }
        output.add(
          SyncFile(
            path: path,
            sha256: hashed.sha256,
            size: hashed.length,
            etag: hashed.etag ?? etag,
            modifiedMs: entry.modifiedMs ?? 0,
            cachedFile: keep,
            comparisonHash: hashed.comparisonHash,
          ),
        );
      }
      if (!foundCurrent) {
        throw SyncFailure(
          'The WebDAV server did not confirm the current folder "${current.relative}".',
        );
      }
    }
    output.sort((a, b) => a.path.compareTo(b.path));
    validateWindowsPathSet(output.map((file) => file.path));
    return SyncScanResult(files: output, occupiedPaths: occupiedPaths);
  }

  static String? _childText(XmlElement parent, String localName) {
    for (final child in parent.children.whereType<XmlElement>()) {
      if (child.name.namespaceUri == 'DAV:' && child.name.local == localName) {
        return child.innerText.trim();
      }
    }
    return null;
  }

  static int? _statusCode(String? value) {
    if (value == null) return null;
    final match = RegExp(r'^\s*HTTP/\d(?:\.\d)?\s+(\d{3})(?:\s|$)')
        .firstMatch(value);
    return match == null ? null : int.parse(match.group(1)!);
  }

  static _DavEntry _parseResponse(
    XmlElement response, {
    required String pathForError,
  }) {
    final responseStatus = _statusCode(_childText(response, 'status'));
    if (responseStatus != null &&
        (responseStatus < 200 || responseStatus >= 300)) {
      throw SyncFailure(
        'The WebDAV server could not list this path (HTTP $responseStatus).',
        path: pathForError.isEmpty ? null : SyncPath.parse(pathForError),
        statusCode: responseStatus,
      );
    }
    var hasResourceType = false;
    var isCollection = false;
    String? etag;
    int? length;
    int? modifiedMs;
    final propstats = response.children.whereType<XmlElement>().where(
      (element) =>
          element.name.namespaceUri == 'DAV:' &&
          element.name.local == 'propstat',
    );
    for (final propstat in propstats) {
      final code = _statusCode(_childText(propstat, 'status'));
      XmlElement? prop;
      for (final child in propstat.children.whereType<XmlElement>()) {
        if (child.name.namespaceUri == 'DAV:' && child.name.local == 'prop') {
          prop = child;
          break;
        }
      }
      if (prop == null || code == null) {
        throw SyncFailure(
          'The WebDAV server returned invalid properties for "$pathForError".',
        );
      }
      for (final property in prop.children.whereType<XmlElement>().where(
        (element) => element.name.namespaceUri == 'DAV:',
      )) {
        if (code < 200 || code >= 300) {
          if (code == 404 &&
              (property.name.local == 'getetag' ||
                  property.name.local == 'getcontentlength')) {
            continue;
          }
          throw SyncFailure(
            'The WebDAV server could not read ${property.name.local} for "$pathForError" (HTTP $code).',
            path: pathForError.isEmpty ? null : SyncPath.parse(pathForError),
            statusCode: code,
          );
        }
        switch (property.name.local) {
          case 'resourcetype':
            hasResourceType = true;
            isCollection = property.children.whereType<XmlElement>().any(
              (child) =>
                  child.name.namespaceUri == 'DAV:' &&
                  child.name.local == 'collection',
            );
            break;
          case 'getetag':
            etag = property.innerText.trim();
            break;
          case 'getcontentlength':
            final raw = property.innerText.trim();
            if (raw.isNotEmpty) {
              length = int.tryParse(raw);
              if (length == null) {
                throw SyncFailure(
                  'The WebDAV server returned an invalid content length for "$pathForError".',
                );
              }
            }
            break;
          case 'getlastmodified':
            // Used only as a fallback cache validator when the server does
            // not provide an ETag. Non-HTTP dates are ignored rather than
            // failing the whole scan.
            final raw = property.innerText.trim();
            if (raw.isNotEmpty) {
              try {
                modifiedMs = HttpDate.parse(raw).millisecondsSinceEpoch;
              } on FormatException {
                // A few WebDAV servers return ISO 8601 instead of HTTP-date.
                modifiedMs = DateTime.tryParse(raw)?.millisecondsSinceEpoch;
              }
            }
            break;
        }
      }
    }
    if (!hasResourceType) {
      throw SyncFailure(
        'The WebDAV server did not confirm the resource type for "$pathForError".',
      );
    }
    if (length != null && length < 0) {
      throw SyncFailure(
        'The WebDAV server returned an invalid content length for "$pathForError".',
      );
    }
    return _DavEntry(
      isCollection: isCollection,
      etag: etag,
      length: length,
      modifiedMs: modifiedMs,
    );
  }

  static List<String>? _relativeSegments(Uri root, Uri target) {
    final rootParts = root.pathSegments
        .where((part) => part.isNotEmpty)
        .toList();
    final targetParts = target.pathSegments
        .where((part) => part.isNotEmpty)
        .toList();
    if (targetParts.length < rootParts.length) return null;
    for (var index = 0; index < rootParts.length; index++) {
      if (targetParts[index] != rootParts[index]) return null;
    }
    final result = targetParts.skip(rootParts.length).toList();
    if (result.any(
      (part) =>
          part.contains('/') ||
          part.contains('\\') ||
          part == '.' ||
          part == '..',
    )) {
      return null;
    }
    return result;
  }

  static void _assertSameOrigin(Uri endpoint, Uri target) {
    if (endpoint.scheme != target.scheme ||
        endpoint.host.toLowerCase() != target.host.toLowerCase() ||
        endpoint.port != target.port) {
      throw const SyncFailure(
        'The WebDAV server returned a path on a different origin.',
      );
    }
  }

  Future<({File file, String sha256, int length, String? etag})>
  _downloadToFile(
    SyncSettings settings,
    SyncPath path,
    Directory directory,
    CancellationToken token, {
    required String purpose,
    String? etag,
    int? expectedLength,
    Future<void> Function(int bytes)? onBytes,
  }) async {
    SyncDiagnostics.record('download_start', {
      'path': path.value,
      'purpose': purpose,
      'etag': etag,
      'expectedBytes': expectedLength,
    });
    final headers = <String, String>{};
    if (etag != null &&
        RegExp(r'^"[\x21\x23-\x7e\x80-\xff]*"$').hasMatch(etag)) {
      headers[HttpHeaders.ifMatchHeader] = etag;
    }
    final response = await _request<ResponseBody>(
      settings,
      'GET',
      _uri(settings, path),
      token,
      headers: headers,
      responseType: ResponseType.stream,
    );
    _requireSuccess(response.statusCode, 'Read WebDAV file');
    final returnedEtag = response.headers.value(HttpHeaders.etagHeader);
    if (etag != null &&
        RegExp(r'^"[\x21\x23-\x7e\x80-\xff]*"$').hasMatch(etag) &&
        returnedEtag != null &&
        returnedEtag != etag) {
      throw SyncFailure(
        'WebDAV content changed while it was being read.',
        path: path,
      );
    }
    final file = File(
      '${directory.path}${Platform.pathSeparator}remote-${_temporaryId()}.part',
    );
    final sink = file.openWrite();
    final digests = _DigestSink();
    final converter = sha256.startChunkedConversion(digests);
    var length = 0;
    try {
      final body = response.data;
      if (body == null) {
        throw SyncFailure(
          'The WebDAV server returned no file body.',
          path: path,
        );
      }
      await _forEachChunk(body.stream, token, (chunk) async {
        converter.add(chunk);
        sink.add(chunk);
        length += chunk.length;
        await onBytes?.call(chunk.length);
        await sink.flush();
      });
      converter.close();
      await sink.flush();
      await sink.close();
      if (expectedLength != null && expectedLength != length) {
        throw SyncFailure(
          'WebDAV content length changed while it was being read.',
          path: path,
        );
      }
      SyncDiagnostics.record('download_complete', {
        'path': path.value,
        'purpose': purpose,
        'bytes': length,
        'sha256': digests.value.toString(),
        'etag': returnedEtag,
      });
      return (
        file: file,
        sha256: digests.value.toString(),
        length: length,
        etag: returnedEtag,
      );
    } catch (error) {
      SyncDiagnostics.record('download_failed', {
        'path': path.value,
        'purpose': purpose,
        'bytes': length,
        'errorType': error.runtimeType.toString(),
      });
      await sink.close();
      if (await file.exists()) await file.delete();
      rethrow;
    }
  }

  Future<_HashResultWithEtag> _hashRemote(
    SyncSettings settings,
    SyncPath path,
    CancellationToken token, {
    required String purpose,
    String? etag,
    int? expectedLength,
    File? keepAs,
    Future<void> Function(int bytes)? onBytes,
  }) async {
    for (var attempt = 0; ; attempt++) {
      try {
        return await _hashRemoteOnce(
          settings,
          path,
          token,
          purpose: purpose,
          etag: etag,
          expectedLength: expectedLength,
          keepAs: keepAs,
          onBytes: onBytes,
        );
      } on SyncFailure catch (error) {
        SyncDiagnostics.record('download_attempt_failed', {
          'path': path.value,
          'purpose': purpose,
          'attempt': attempt,
          'statusCode': error.statusCode,
          'retryable': error.retryable,
        });
        if (!error.retryable || attempt >= _retryDelays.length) rethrow;
        await _retryPause(attempt, token);
      }
    }
  }

  Future<_HashResultWithEtag> _hashRemoteOnce(
    SyncSettings settings,
    SyncPath path,
    CancellationToken token, {
    required String purpose,
    String? etag,
    int? expectedLength,
    File? keepAs,
    Future<void> Function(int bytes)? onBytes,
  }) async {
    SyncDiagnostics.record('download_start', {
      'path': path.value,
      'purpose': purpose,
      'etag': etag,
      'expectedBytes': expectedLength,
      'keep': keepAs != null,
    });
    final headers = <String, String>{};
    if (_isStrongEtag(etag)) headers[HttpHeaders.ifMatchHeader] = etag!;
    final response = await _request<ResponseBody>(
      settings,
      'GET',
      _uri(settings, path),
      token,
      headers: headers,
      responseType: ResponseType.stream,
      retryTransport: false,
    );
    _requireSuccess(response.statusCode, 'Read WebDAV file');
    final returnedEtag = response.headers.value(HttpHeaders.etagHeader);
    if (_isStrongEtag(etag) && returnedEtag != null && returnedEtag != etag) {
      throw SyncFailure(
        'WebDAV content changed while it was being read.',
        path: path,
      );
    }
    final body = response.data;
    if (body == null) {
      throw SyncFailure('The WebDAV server returned no file body.', path: path);
    }
    final digests = _DigestSink();
    final converter = sha256.startChunkedConversion(digests);
    final comparison = path.name.toLowerCase().endsWith('.flac')
        ? FlacComparisonHasher()
        : null;
    var length = 0;
    final sink = keepAs?.openWrite();
    var kept = false;
    try {
      await _forEachChunk(body.stream, token, (chunk) async {
        converter.add(chunk);
        comparison?.add(chunk);
        sink?.add(chunk);
        length += chunk.length;
        await onBytes?.call(chunk.length);
      });
      if (sink != null) {
        await sink.flush();
        await sink.close();
      }
      kept = true;
    } on SyncCancelled {
      SyncDiagnostics.record('download_failed', {
        'path': path.value,
        'purpose': purpose,
        'bytes': length,
        'errorType': 'SyncCancelled',
      });
      rethrow;
    } on SyncFailure {
      SyncDiagnostics.record('download_failed', {
        'path': path.value,
        'purpose': purpose,
        'bytes': length,
        'errorType': 'SyncFailure',
      });
      rethrow;
    } catch (error) {
      SyncDiagnostics.record('download_failed', {
        'path': path.value,
        'purpose': purpose,
        'bytes': length,
        'errorType': error.runtimeType.toString(),
      });
      if (token.isCancelled ||
          (error is DioException && error.type == DioExceptionType.cancel)) {
        throw const SyncCancelled();
      }
      final transport =
          error is SocketException ||
          error is HttpException ||
          error is TlsException ||
          error is TimeoutException ||
          (error is DioException && _isTransportFailure(error));
      if (!transport) rethrow;
      throw SyncFailure(
        'The WebDAV connection dropped while reading the file: $error',
        path: path,
        retryable: true,
      );
    } finally {
      if (!kept && keepAs != null) {
        try {
          await sink?.close();
        } catch (_) {}
        if (await keepAs.exists()) await keepAs.delete();
      }
    }
    converter.close();
    if (expectedLength != null && expectedLength != length) {
      if (keepAs != null && await keepAs.exists()) await keepAs.delete();
      throw SyncFailure(
        'WebDAV content length changed while it was being read.',
        path: path,
      );
    }
    SyncDiagnostics.record('download_complete', {
      'path': path.value,
      'purpose': purpose,
      'bytes': length,
      'sha256': digests.value.toString(),
      'etag': returnedEtag,
    });
    return _HashResultWithEtag(
      digests.value.toString(),
      length,
      returnedEtag,
      comparison?.close(),
    );
  }

  Future<File> prepareSource(
    SyncSettings settings,
    SyncFile source,
    Directory cacheDirectory,
    CancellationToken token, {
    SyncByteProgress? onBytes,
  }) async {
    final cached = source.cachedFile;
    if (cached != null && await cached.exists()) return cached;
    final read = await _downloadToFile(
      settings,
      source.path,
      cacheDirectory,
      token,
      purpose: 'transfer_source',
      etag: source.etag,
      onBytes: onBytes == null
          ? null
          : (bytes) async {
              await onBytes(source.path, bytes);
            },
    );
    if (read.sha256 != source.sha256) {
      await read.file.delete();
      throw SyncFailure(
        'WebDAV content changed since scanning; start a new scan.',
        path: source.path,
      );
    }
    return read.file;
  }

  Future<SyncFile?> inspect(
    SyncSettings settings,
    SyncPath path,
    Map<SyncPath, BaselineEntry> baseline,
    Directory cacheDirectory,
    CancellationToken token, {
    String purpose = 'inspect',
  }) async {
    final metadata = await _metadata(settings, path, token);
    if (metadata == null) return null;
    final saved = baseline[path];
    final isFlac = path.name.toLowerCase().endsWith('.flac');
    if (saved != null &&
        (!isFlac || saved.comparisonHash != null) &&
        _matchesRemoteValidator(
          saved,
          etag: metadata.etag,
          length: metadata.length,
          modifiedMs: metadata.modifiedMs,
        )) {
      SyncDiagnostics.record('remote_inspect', {
        'path': path.value,
        'purpose': purpose,
        'reuse': 'baseline',
        'etag': metadata.etag,
        'sha256': saved.sha256,
      });
      return SyncFile(
        path: path,
        sha256: saved.remoteSha256,
        size: metadata.length ?? saved.remoteSize,
        etag: metadata.etag,
        modifiedMs: saved.remoteModifiedMs ?? metadata.modifiedMs ?? 0,
        comparisonHash: saved.comparisonHash,
      );
    }
    final read = await _hashRemote(
      settings,
      path,
      token,
      purpose: purpose,
      etag: metadata.etag,
      expectedLength: metadata.length,
    );
    return SyncFile(
      path: path,
      sha256: read.sha256,
      size: read.length,
      etag: read.etag ?? metadata.etag,
      modifiedMs: metadata.modifiedMs ?? 0,
      comparisonHash: read.comparisonHash,
    );
  }

  /// Confirms an upload this client just sent.
  ///
  /// The PUT body was the staged file, whose SHA-256 was verified before it
  /// was sent, and the server accepted exactly [expectedLength] bytes. A
  /// metadata check therefore confirms the stored file without downloading it
  /// again. A server that does not report the size, or reports a different
  /// one, falls back to reading the content back.
  Future<SyncFile?> confirmUpload(
    SyncSettings settings,
    SyncPath path,
    String expectedHash,
    int expectedLength,
    Directory cacheDirectory,
    CancellationToken token,
  ) async {
    final metadata = await _metadata(settings, path, token);
    if (metadata == null) return null;
    if (metadata.length == expectedLength) {
      SyncDiagnostics.record('remote_inspect', {
        'path': path.value,
        'purpose': 'upload_verification',
        'reuse': 'uploaded_length',
        'etag': metadata.etag,
        'size': metadata.length,
      });
      return SyncFile(
        path: path,
        sha256: expectedHash,
        size: expectedLength,
        etag: metadata.etag,
        modifiedMs: metadata.modifiedMs ?? 0,
      );
    }
    return inspect(
      settings,
      path,
      const <SyncPath, BaselineEntry>{},
      cacheDirectory,
      token,
      purpose: 'upload_verification',
    );
  }

  Future<({String? etag, int length})> put(
    SyncSettings settings,
    SyncPath path,
    Stream<List<int>> staged,
    int expectedLength,
    String? previousHash,
    String? previousEtag,
    String backupPath,
    CancellationToken token, {
    SyncByteProgress? onBytes,
  }) async {
    final metadata = await _metadata(settings, path, token);
    if ((previousHash == null) != (metadata == null)) {
      throw SyncFailure(
        'The WebDAV target changed after scanning; start a new scan.',
        path: path,
      );
    }
    String? conditionEtag;
    if (metadata != null && previousHash != null) {
      conditionEtag = metadata.etag;
      final backup = await _preserveRemote(
        settings,
        path,
        metadata,
        previousHash,
        previousEtag,
        backupPath,
        token,
        purpose: 'backup_before_upload',
      );
      if (!backup) {
        throw SyncFailure(
          'Could not preserve the previous WebDAV file.',
          path: path,
        );
      }
      // Without a strong ETag, _preserveRemote has just downloaded the
      // target and confirmed its SHA-256, so it is not downloaded again.
    }
    final currentMetadata = metadata;
    if (currentMetadata != null &&
        currentMetadata.etag != null &&
        currentMetadata.etag!.isNotEmpty &&
        previousEtag != null &&
        currentMetadata.etag != previousEtag) {
      throw SyncFailure(
        'The WebDAV target changed after scanning; start a new scan.',
        path: path,
      );
    }
    final headers = _mutationCondition(settings, path, conditionEtag);
    if (metadata == null) {
      headers[HttpHeaders.ifNoneMatchHeader] = '*';
    }
    final tracked = onBytes == null
        ? staged
        : staged.asyncMap((chunk) async {
            token.throwIfCancelled();
            await onBytes(path, chunk.length);
            return chunk;
          });
    final response = await _request<List<int>>(
      settings,
      'PUT',
      _uri(settings, path),
      token,
      data: tracked,
      headers: headers,
      contentLength: expectedLength,
      conditionalMutation: true,
    );
    _requireSuccess(response.statusCode, 'Upload WebDAV file');
    return (
      etag: response.headers.value(HttpHeaders.etagHeader),
      length: expectedLength,
    );
  }

  Future<void> delete(
    SyncSettings settings,
    SyncPath path,
    String expectedHash,
    String? expectedEtag,
    String backupPath,
    CancellationToken token,
  ) async {
    final metadata = await _metadata(settings, path, token);
    if (metadata == null) {
      throw SyncFailure(
        'The WebDAV delete target disappeared after scanning.',
        path: path,
      );
    }
    await _preserveRemote(
      settings,
      path,
      metadata,
      expectedHash,
      expectedEtag,
      backupPath,
      token,
      purpose: 'backup_before_delete',
    );
    // Without a strong ETag, _preserveRemote has just downloaded the target
    // and confirmed its SHA-256, so it is not downloaded again.
    final etag = metadata.etag;
    Response<List<int>> response;
    try {
      response = await _request<List<int>>(
        settings,
        'DELETE',
        _uri(settings, path),
        token,
        headers: _mutationCondition(settings, path, etag),
        conditionalMutation: true,
      );
    } on SyncFailure catch (error) {
      if (error.statusCode != HttpStatus.preconditionFailed) rethrow;
      final recheck = await _metadata(settings, path, token);
      if (recheck == null) {
        return;
      }
      if (recheck.etag != etag) {
        rethrow;
      }
      try {
        response = await _request<List<int>>(
          settings,
          'DELETE',
          _uri(settings, path),
          token,
          headers: <String, String>{
            if (_isStrongEtag(etag)) HttpHeaders.ifMatchHeader: etag!,
            HttpHeaders.cacheControlHeader: 'no-cache',
            HttpHeaders.pragmaHeader: 'no-cache',
          },
          conditionalMutation: false,
        );
      } on SyncFailure catch (retryError) {
        if (retryError.statusCode != HttpStatus.preconditionFailed) rethrow;
        response = await _request<List<int>>(
          settings,
          'DELETE',
          _uri(settings, path),
          token,
          headers: const <String, String>{
            HttpHeaders.cacheControlHeader: 'no-cache',
            HttpHeaders.pragmaHeader: 'no-cache',
          },
          conditionalMutation: false,
        );
      }
    }
    _requireSuccess(response.statusCode, 'Delete WebDAV file');
    if (await _metadata(settings, path, token) != null) {
      throw SyncFailure(
        'The WebDAV server did not confirm deletion.',
        path: path,
      );
    }
  }

  Map<String, String> _mutationCondition(
    SyncSettings settings,
    SyncPath path,
    String? etag,
  ) {
    if (!_isStrongEtag(etag)) return <String, String>{};
    // RFC 4918 section 10.4: use the DAV resource's own ETag condition for
    // mutations. Some DAV servers reject HTTP If-Match on PUT/DELETE even
    // though the tag still matches. Tag the URI to scope this to the file,
    // rather than its parent, and keep intermediaries from caching it.
    return <String, String>{
      'If': '<${_uri(settings, path)}> ([$etag])',
      HttpHeaders.cacheControlHeader: 'no-cache',
      HttpHeaders.pragmaHeader: 'no-cache',
    };
  }

  Future<bool> _preserveRemote(
    SyncSettings settings,
    SyncPath path,
    _RemoteMetadata metadata,
    String expectedHash,
    String? expectedEtag,
    String backupPath,
    CancellationToken token, {
    required String purpose,
  }) async {
    final backup = File(backupPath);
    await backup.parent.create(recursive: true);
    final storedExists = await backup.exists();
    if (storedExists &&
        (await _hashFile(backup, token)).sha256 != expectedHash) {
      throw SyncFailure(
        'A saved WebDAV recovery copy has unexpected content.',
        path: path,
      );
    }
    final strongNow = _isStrongEtag(metadata.etag);
    final strongBefore = _isStrongEtag(expectedEtag);
    if (strongNow && strongBefore && metadata.etag != expectedEtag) {
      throw SyncFailure(
        'The WebDAV target changed after scanning; start a new scan.',
        path: path,
      );
    }
    if (storedExists &&
        strongNow &&
        strongBefore &&
        metadata.etag == expectedEtag) {
      return true;
    }
    final copied = await _downloadToFile(
      settings,
      path,
      backup.parent,
      token,
      purpose: purpose,
      etag: metadata.etag,
      expectedLength: metadata.length,
    );
    if (copied.sha256 != expectedHash) {
      await copied.file.delete();
      throw SyncFailure(
        'The WebDAV target changed after scanning; start a new scan.',
        path: path,
      );
    }
    if (storedExists) {
      await copied.file.delete();
    } else {
      await copied.file.rename(backup.path);
    }
    return true;
  }

  Future<_RemoteMetadata?> _metadata(
    SyncSettings settings,
    SyncPath path,
    CancellationToken token,
  ) async {
    final response = await _request<List<int>>(
      settings,
      'PROPFIND',
      _uri(settings, path),
      token,
      headers: const <String, String>{
        'Depth': '0',
        HttpHeaders.contentTypeHeader: 'application/xml; charset=utf-8',
      },
      data: utf8.encode(
        '<?xml version="1.0" encoding="utf-8"?><d:propfind xmlns:d="DAV:"><d:prop><d:resourcetype/><d:getcontentlength/><d:getetag/><d:getlastmodified/></d:prop></d:propfind>',
      ),
    );
    final code = response.statusCode ?? 0;
    if (code == HttpStatus.notFound) return null;
    if (code != 207) {
      _requireSuccess(code, 'Read WebDAV metadata');
      throw const SyncFailure(
        'The WebDAV server did not return metadata as a multistatus response.',
      );
    }
    final document = XmlDocument.parse(
      utf8.decode(response.data ?? const <int>[]),
    );
    if (document.rootElement.name.local != 'multistatus' ||
        document.rootElement.name.namespaceUri != 'DAV:') {
      throw const SyncFailure('The WebDAV server returned invalid metadata.');
    }
    final elements = document.descendants
        .whereType<XmlElement>()
        .where(
          (item) =>
              item.name.namespaceUri == 'DAV:' && item.name.local == 'response',
        )
        .toList();
    if (elements.length != 1) {
      throw const SyncFailure(
        'The WebDAV server returned ambiguous file metadata.',
      );
    }
    final element = elements.single;
    if (_statusCode(_childText(element, 'status')) == HttpStatus.notFound) {
      return null;
    }
    final href = _childText(element, 'href');
    if (href == null) {
      throw const SyncFailure(
        'The WebDAV server returned metadata without a path.',
      );
    }
    final requestUri = _uri(settings, path);
    final target = requestUri.resolve(href);
    _assertSameOrigin(_endpoint(settings), target);
    if (target.userInfo.isNotEmpty || target.hasQuery || target.hasFragment) {
      throw SyncFailure(
        'The WebDAV server returned an invalid metadata URL for "${path.value}".',
        path: path,
      );
    }
    if (target.pathSegments.where((part) => part.isNotEmpty).join('/') !=
        _uri(
          settings,
          path,
        ).pathSegments.where((part) => part.isNotEmpty).join('/')) {
      throw SyncFailure(
        'The WebDAV server returned metadata for a different path than "${path.value}".',
        path: path,
      );
    }
    final parsed = _parseResponse(element, pathForError: path.value);
    if (parsed.isCollection) {
      throw SyncFailure(
        'A folder occupies the expected music-file path.',
        path: path,
      );
    }
    return _RemoteMetadata(parsed.etag, parsed.length, parsed.modifiedMs);
  }

  Future<void> ensureParents(
    SyncSettings settings,
    SyncPath path,
    CancellationToken token,
  ) async {
    final parents = <List<String>>[];
    final pieces = path.value.split('/');
    for (var index = 1; index < pieces.length; index++) {
      parents.add(pieces.take(index).toList());
    }
    for (final parent in parents) {
      token.throwIfCancelled();
      final uri = _rootUri(settings).replace(
        pathSegments: <String>[
          ..._rootUri(settings).pathSegments.where((s) => s.isNotEmpty),
          ...parent,
        ],
      );
      final response = await _request<List<int>>(settings, 'MKCOL', uri, token);
      final code = response.statusCode ?? 0;
      if (code == HttpStatus.methodNotAllowed || code == HttpStatus.conflict) {
        final exists = await _metadataDirectory(settings, uri, token);
        if (!exists) {
          throw SyncFailure(
            'Could not create a WebDAV parent folder for "${path.value}" (HTTP $code).',
            path: path,
            statusCode: code,
          );
        }
      } else {
        _requireSuccess(code, 'Create WebDAV folder');
      }
    }
  }

  Future<void> ensureRoot(
    SyncSettings settings,
    CancellationToken token,
  ) async {
    final endpoint = _endpoint(settings);
    final root = _rootUri(settings);
    final base = endpoint.pathSegments
        .where((part) => part.isNotEmpty)
        .toList();
    final remote = _rootSegments(settings);
    for (var index = 1; index <= remote.length; index++) {
      token.throwIfCancelled();
      final uri = endpoint.replace(
        pathSegments: <String>[...base, ...remote.take(index)],
        query: null,
        fragment: null,
      );
      final response = await _request<List<int>>(settings, 'MKCOL', uri, token);
      final code = response.statusCode ?? 0;
      if (code == HttpStatus.methodNotAllowed || code == HttpStatus.conflict) {
        if (!await _metadataDirectory(settings, uri, token)) {
          throw SyncFailure(
            'Could not create the selected WebDAV folder (HTTP $code).',
            statusCode: code,
          );
        }
      } else {
        _requireSuccess(code, 'Create selected WebDAV folder');
      }
    }
    if (remote.isEmpty && !await _metadataDirectory(settings, root, token)) {
      throw const SyncFailure(
        'The configured WebDAV endpoint is not a directory.',
      );
    }
  }

  Future<bool> _metadataDirectory(
    SyncSettings settings,
    Uri uri,
    CancellationToken token,
  ) async {
    final response = await _request<List<int>>(
      settings,
      'PROPFIND',
      uri,
      token,
      headers: const <String, String>{
        'Depth': '0',
        HttpHeaders.contentTypeHeader: 'application/xml; charset=utf-8',
      },
      data: utf8.encode(
        '<?xml version="1.0" encoding="utf-8"?><d:propfind xmlns:d="DAV:"><d:prop><d:resourcetype/></d:prop></d:propfind>',
      ),
    );
    if (response.statusCode == HttpStatus.notFound) return false;
    if (response.statusCode != 207) {
      _requireSuccess(response.statusCode, 'Check WebDAV folder');
      throw const SyncFailure(
        'The WebDAV server did not return folder metadata as a multistatus response.',
      );
    }
    final document = XmlDocument.parse(
      utf8.decode(response.data ?? const <int>[]),
    );
    if (document.rootElement.name.local != 'multistatus' ||
        document.rootElement.name.namespaceUri != 'DAV:') {
      throw const SyncFailure(
        'The WebDAV server returned invalid folder metadata.',
      );
    }
    final elements = document.descendants
        .whereType<XmlElement>()
        .where(
          (item) =>
              item.name.namespaceUri == 'DAV:' && item.name.local == 'response',
        )
        .toList();
    if (elements.length != 1) {
      throw const SyncFailure(
        'The WebDAV server returned invalid folder metadata.',
      );
    }
    final element = elements.single;
    if (_statusCode(_childText(element, 'status')) == HttpStatus.notFound) {
      return false;
    }
    final href = _childText(element, 'href');
    if (href == null) {
      throw const SyncFailure(
        'The WebDAV server returned folder metadata without a path.',
      );
    }
    final target = uri.resolve(href);
    _assertSameOrigin(_endpoint(settings), target);
    if (target.pathSegments.where((part) => part.isNotEmpty).join('/') !=
        uri.pathSegments.where((part) => part.isNotEmpty).join('/')) {
      throw const SyncFailure(
        'The WebDAV server returned metadata for a different folder.',
      );
    }
    return _parseResponse(element, pathForError: '').isCollection;
  }

  Future<void> cleanupBackup(
    String exactPath,
    String operationId,
    String? expectedHash,
    CancellationToken token,
  ) async {
    if (expectedHash == null) {
      if (await File(exactPath).exists()) {
        throw const SyncFailure('An unexpected WebDAV recovery file was kept.');
      }
      return;
    }
    final expectedId = RegExp.escape(operationId);
    if (!RegExp('[/\\\\]remote[/\\\\]$expectedId\\.backup\$')
        .hasMatch(exactPath)) {
      throw const SyncFailure(
        'Refusing to clean a WebDAV recovery file not owned by this operation.',
      );
    }
    final file = File(exactPath);
    if (!await file.exists()) return;
    if ((await _hashFile(file, token)).sha256 != expectedHash) {
      throw const SyncFailure(
        'Unknown content remains in a WebDAV recovery file; it was kept.',
      );
    }
    await file.delete();
  }

  static void _requireSuccess(int? status, String action) {
    final code = status ?? 0;
    if (code >= 200 && code < 300) return;
    if (code == 412) {
      throw const SyncFailure(
        'The WebDAV file changed during synchronization (HTTP 412). Start a new scan.',
        statusCode: 412,
      );
    }
    throw SyncFailure('$action failed (HTTP $code).', statusCode: code);
  }

  static String _temporaryId() =>
      '${DateTime.now().microsecondsSinceEpoch}-${Random.secure().nextInt(1 << 32).toRadixString(16)}';
}

final class _RemoteMetadata {
  const _RemoteMetadata(this.etag, this.length, this.modifiedMs);
  final String? etag;
  final int? length;
  final int? modifiedMs;
}

final class _HashResultWithEtag {
  const _HashResultWithEtag(
    this.sha256,
    this.length,
    this.etag, [
    this.comparisonHash,
  ]);
  final String sha256;
  final int length;
  final String? etag;
  final String? comparisonHash;
}

final class _DavEntry {
  const _DavEntry({
    required this.isCollection,
    required this.etag,
    required this.length,
    required this.modifiedMs,
  });
  final bool isCollection;
  final String? etag;
  final int? length;
  final int? modifiedMs;
}

bool _isStrongEtag(String? value) =>
    value != null && RegExp(r'^"[\x21\x23-\x7e\x80-\xff]*"$').hasMatch(value);

bool _hasEtag(String? value) => value != null && value.isNotEmpty;

/// Whether a listing or metadata response still identifies the content stored
/// in [saved]. Strong ETags are authoritative. Weak ETags are accepted only
/// together with the size and any Last-Modified value the server reports.
/// Servers that send neither fall back to Last-Modified plus size, which is
/// the same metadata-based cache validation used by desktop sync clients.
bool _matchesRemoteValidator(
  BaselineEntry saved, {
  required String? etag,
  required int? length,
  required int? modifiedMs,
}) {
  if (_isStrongEtag(etag)) {
    return saved.remoteEtag == etag;
  }
  if (_hasEtag(etag)) {
    if (saved.remoteEtag != etag) return false;
    if (length != null && length >= 0 && saved.remoteSize != length) {
      return false;
    }
    if (modifiedMs != null &&
        modifiedMs > 0 &&
        saved.remoteModifiedMs != null &&
        saved.remoteModifiedMs != modifiedMs) {
      return false;
    }
    return true;
  }
  return modifiedMs != null &&
      modifiedMs > 0 &&
      saved.remoteModifiedMs == modifiedMs &&
      length != null &&
      length >= 0 &&
      saved.remoteSize == length;
}

final class _HashResult {
  const _HashResult(this.sha256, this.length);
  final String sha256;
  final int length;
}

Future<_HashResult> _hashFile(File file, CancellationToken token) async {
  final sink = _DigestSink();
  final converter = sha256.startChunkedConversion(sink);
  var length = 0;
  await for (final chunk in file.openRead()) {
    token.throwIfCancelled();
    converter.add(chunk);
    length += chunk.length;
  }
  converter.close();
  return _HashResult(sink.value.toString(), length);
}

final class _DigestSink implements Sink<Digest> {
  Digest? _value;
  Digest get value =>
      _value ?? (throw StateError('Hash conversion produced no digest.'));
  @override
  void add(Digest value) => _value = value;
  @override
  void close() {}
}
