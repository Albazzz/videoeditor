import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'dart:io';

import 'app_log.dart';
import 'net.dart';

/// A small relay on 127.0.0.1 that ffmpeg reads HLS through.
///
/// Film sites often host the pieces of a stream on image servers, so each
/// piece starts with a fake picture (PNG, JPEG, GIF) and has no video
/// extension. ffmpeg refuses those. The relay rewrites the playlist so
/// every piece is fetched through it, cuts the picture off the front, and
/// adds the page's headers (cookies, referer) to every request.
class HlsProxy {
  HlsProxy._(
    this._server,
    this._headers,
    this._credentialOrigin, {
    this.refreshPlaylist,
    this.notFoundDelay = const Duration(milliseconds: 300),
  });
  Uri? _credentialOrigin;
  final Future<String?> Function()? refreshPlaylist;
  final Duration notFoundDelay;

  /// Hosts whose MP4 servers drop parallel Range connections or return
  /// inconsistent ranges; future reads use a single sequential connection.
  static final sequentialHosts = <String>{};

  @visibleForTesting
  static void resetSequentialHosts() => sequentialHosts.clear();

  final _signer = Hmac(
    sha256,
    List<int>.generate(32, (_) => Random.secure().nextInt(256)),
  );
  String _signature(String kind, String target) =>
      _signer.convert(utf8.encode('$kind\n$target')).toString();

  final HttpServer _server;
  final Map<String, String> _headers;
  int stripped = 0;
  bool _closed = false;
  bool expired = false;

  /// What went wrong last, for the details panel.
  String lastError = '';

  static Future<HlsProxy> start(
    Map<String, String> headers, {
    Uri? credentialOrigin,
    Future<String?> Function()? refreshPlaylist,
    Duration notFoundDelay = const Duration(milliseconds: 300),
  }) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final proxy = HlsProxy._(
      server,
      Map.of(headers),
      credentialOrigin,
      refreshPlaylist: refreshPlaylist,
      notFoundDelay: notFoundDelay,
    );
    server.listen(proxy._handle);
    return proxy;
  }

  /// The address ffmpeg should open instead of [playlist].
  String urlFor(String playlist) => _local('p', playlist);

  /// MP4 reads go through URLSession on iOS too. Fetch bounded ranges to
  /// avoid buffering an entire movie and preserve ffmpeg's seeking.
  String urlForFile(String video) => _local('f', video);

  String _local(String kind, String target) {
    _credentialOrigin ??= Uri.parse(target);
    return Uri(
      scheme: 'http',
      host: '127.0.0.1',
      port: _server.port,
      path: '/$kind',
      queryParameters: {'u': target, 't': _signature(kind, target)},
    ).toString();
  }

  Future<void> _handle(HttpRequest req) async {
    final target = req.uri.queryParameters['u'];
    final kind = req.uri.path.substring(1);
    try {
      if (_closed) return;
      if (target == null ||
          !{'f', 'p', 'r', 's'}.contains(kind) ||
          req.uri.queryParameters['t'] != _signature(kind, target)) {
        req.response.statusCode = HttpStatus.forbidden;
        await req.response.close();
        return;
      }
      final uri = Uri.parse(target);
      final headers = Net.headersFor(_credentialOrigin!, uri, _headers);
      if (kind == 'f') {
        await _file(req, uri, headers);
        return;
      }
      // Fetched the way Safari fetches (see Net), so servers that turn
      // away other clients still answer.
      // ffmpeg asks for "bytes=0-" on every piece: that is the whole
      // piece (which may need its fake picture cut off). Only a real
      // sub-range (#EXT-X-BYTERANGE) is passed on as it is.
      final asked = kind == 'p' ? null : req.headers.value('range');
      final range =
          asked == null || RegExp(r'^bytes=0-\s*$').hasMatch(asked.trim())
          ? null
          : asked;
      final res = kind == 's' && range == null
          ? await _segment(uri, headers)
          : await Net.fetch(uri, {...headers, 'Range': ?range});
      final status = res.status, bytes = res.bytes;
      if (_closed) return;
      req.response.statusCode = status;
      if (range != null && (status == 206 || status == 416)) {
        for (final name in ['content-range', 'accept-ranges', 'content-type']) {
          final v = res.headers[name];
          if (v != null) req.response.headers.set(name, v);
        }
        req.response.contentLength = bytes.length;
        req.response.add(bytes);
        await req.response.close();
        return;
      }
      if (status != 200) {
        if (kind == 's' && (status == 404 || status == 410)) {
          lastError = expired
              ? 'Link phim đã hết hạn: mở lại trang để làm tiếp'
              : 'máy chủ trả $status';
        } else {
          lastError = 'máy chủ trả $status';
          AppLog.e('relay', 'Máy chủ trả $status cho ${AppLog.url(target)}');
        }
        await req.response.close();
        return;
      }
      if (kind == 'p') {
        lastError = '';
        _lastPlaylist = res.url ?? uri;
        _lastSegments.clear();
        req.response.headers.contentType = ContentType(
          'application',
          'vnd.apple.mpegurl',
        );
        String? previous;
        req.response.write(
          rewritePlaylist(
            utf8.decode(bytes, allowMalformed: true),
            res.url ?? uri,
            playlistUrl: (u) => _local('p', u),
            segmentUrl: (u) {
              _lastSegments.add(u);
              if (previous != null) _following[previous!] = u;
              previous = u;
              return _local('s', u);
            },
            resourceUrl: (u) => _local('r', u),
          ),
        );
      } else {
        final body = bytes;
        final start = kind == 'r' || range != null ? 0 : mediaStart(body);
        if (start > 0) stripped++;
        req.response.add(start > 0 ? Uint8List.sublistView(body, start) : body);
      }
      await req.response.close();
    } catch (e) {
      if (_closed) return;
      lastError = AppLog.sanitize('$e');
      AppLog.e('relay', 'Lỗi khi lấy ${AppLog.url(target ?? '')}: $e');
      try {
        req.response.statusCode = 502;
      } catch (_) {}
      try {
        await req.response.close();
      } catch (_) {}
    }
  }

  /// Pieces being fetched or fetched ahead, by address. ffmpeg asking
  /// again for a slow piece shares the fetch already running instead of
  /// starting another one that competes with it.
  final _pieces = <String, Future<NetResponse>>{};

  /// The piece after each piece, from the playlists seen.
  final _following = <String, String>{};
  final _deadSegments = <String, int>{};
  final _remappedSegments = <String, String>{};
  final _lastSegments = <String>[];
  final _missCounts = <(int, String), int>{};
  final _missSample = <(int, String), String>{};
  Uri? _lastPlaylist;
  int _consecutive404 = 0;
  DateTime? _lastPlaylistRefreshAt;
  Future<bool>? _refreshingPlaylist;
  DateTime _slowNoted = DateTime(0);

  void _recordMiss(int status, Uri uri) {
    final key = (status, uri.host);
    _missCounts[key] = (_missCounts[key] ?? 0) + 1;
    _missSample.putIfAbsent(key, () => AppLog.url(uri.toString()));
  }

  void _flushMissLogs() {
    if (_missCounts.isEmpty) return;
    for (final entry in _missCounts.entries) {
      final sample = _missSample[entry.key] ?? entry.key.$2;
      AppLog.e('relay', 'Đoạn $sample ${entry.key.$1} ×${entry.value}');
    }
    _missCounts.clear();
    _missSample.clear();
  }

  Future<bool> _tryReloadPlaylist() => _refreshingPlaylist ??=
      _doReloadPlaylist().whenComplete(() => _refreshingPlaylist = null);

  Future<bool> _doReloadPlaylist() async {
    final now = DateTime.now();
    if (_closed ||
        (_lastPlaylistRefreshAt != null &&
            now.difference(_lastPlaylistRefreshAt!) <
                const Duration(seconds: 10))) {
      return false;
    }
    _lastPlaylistRefreshAt = now;
    final candidates = <Uri>[];
    if (_lastPlaylist != null) candidates.add(_lastPlaylist!);
    if (refreshPlaylist != null) {
      try {
        final fresh = await refreshPlaylist!();
        if (fresh != null && fresh.isNotEmpty) {
          final parsed = Uri.tryParse(fresh);
          if (parsed != null && parsed != _lastPlaylist) {
            candidates.add(parsed);
          }
        }
      } catch (_) {}
    }
    for (final playlistUri in candidates) {
      if (_closed) return false;
      try {
        final origin = _credentialOrigin ?? playlistUri;
        final res = await Net.fetch(
          playlistUri,
          Net.headersFor(origin, playlistUri, _headers),
          timeout: const Duration(seconds: 30),
        );
        if (res.status != 200) continue;
        final nextSegments = <String>[];
        String? previous;
        rewritePlaylist(
          utf8.decode(res.bytes, allowMalformed: true),
          res.url ?? playlistUri,
          playlistUrl: (u) => u,
          segmentUrl: (u) {
            nextSegments.add(u);
            if (previous != null) _following[previous!] = u;
            previous = u;
            return u;
          },
        );
        if (nextSegments.isEmpty) continue;
        final oldSnapshot = List.of(_lastSegments);
        var changed = false;
        final count = min(oldSnapshot.length, nextSegments.length);
        for (var i = 0; i < count; i++) {
          if (oldSnapshot[i] != nextSegments[i]) {
            _remappedSegments[oldSnapshot[i]] = nextSegments[i];
            _deadSegments.remove(nextSegments[i]);
            changed = true;
          }
        }
        // Only treat the refresh as valid when the playlist actually gave
        // new segment URLs (not the same expired ones).
        if (changed) {
          _lastPlaylist = res.url ?? playlistUri;
          _lastSegments
            ..clear()
            ..addAll(nextSegments);
          _consecutive404 = 0;
          AppLog.i(
            'relay',
            'Đã tải lại danh sách phát HLS vì đoạn trả 404 (${AppLog.url(playlistUri.toString())})',
          );
          return true;
        }
      } catch (_) {}
    }
    return false;
  }

  Future<NetResponse> _segment(Uri uri, Map<String, String> headers) async {
    final originalKey = uri.toString();
    final effectiveKey = _remappedSegments[originalKey] ?? originalKey;
    final deadStatus = _deadSegments[effectiveKey];
    if (deadStatus != null) {
      return NetResponse(deadStatus, Uint8List(0), const {});
    }
    if (expired) {
      return NetResponse(404, Uint8List(0), const {});
    }
    final effectiveUri = effectiveKey == originalKey
        ? uri
        : Uri.parse(effectiveKey);
    final effectiveHeaders = effectiveKey == originalKey
        ? headers
        : Net.headersFor(
            _credentialOrigin ?? effectiveUri,
            effectiveUri,
            _headers,
          );

    final piece = _pieces[effectiveKey] ??= _fetchSegmentWithRetry(
      originalKey,
      effectiveUri,
      effectiveHeaders,
    );
    var next = _following[effectiveKey] ?? _following[originalKey];
    for (var i = 0; i < _window && next != null && !expired; i++) {
      if (next == originalKey || next == effectiveKey) break;
      final mappedNext = _remappedSegments[next] ?? next;
      if (!_pieces.containsKey(mappedNext) &&
          !_deadSegments.containsKey(mappedNext)) {
        if (_pieces.length >= 9) break;
        final u = Uri.parse(mappedNext);
        _pieces[mappedNext] = _fetchSegmentWithRetry(
          next,
          u,
          Net.headersFor(_credentialOrigin!, u, _headers),
        )..ignore();
      }
      next = _following[mappedNext] ?? _following[next];
    }
    // A seek can leave old speculative reads unconsumed.
    if (_pieces.length > 9) _pieces.remove(_pieces.keys.first);
    try {
      return await piece;
    } finally {
      if (identical(_pieces[effectiveKey], piece)) _pieces.remove(effectiveKey);
    }
  }

  Future<NetResponse> _fetchSegmentWithRetry(
    String originalKey,
    Uri uri,
    Map<String, String> headers,
  ) async {
    final key = uri.toString();
    if (_deadSegments.containsKey(key)) {
      return NetResponse(_deadSegments[key]!, Uint8List(0), const {});
    }
    var res = await _fetchPiece(uri, headers);
    if ((res.status == 404 || res.status == 410) && !_closed && !expired) {
      _backOff();
      await Future<void>.delayed(notFoundDelay);
      if (!_closed && !expired) {
        res = await _fetchPiece(uri, headers);
      }
    }
    if (res.status == 404 || res.status == 410) {
      _deadSegments[key] = res.status;
      _recordMiss(res.status, uri);
      _consecutive404++;
      if (_consecutive404 >= 3 && !expired) {
        final reloaded = await _tryReloadPlaylist();
        if (reloaded) {
          final remapped = _remappedSegments[originalKey];
          if (remapped != null && remapped != key) {
            final nextUri = Uri.parse(remapped);
            final nextHeaders = Net.headersFor(
              _credentialOrigin ?? nextUri,
              nextUri,
              _headers,
            );
            final retried = await _fetchPiece(nextUri, nextHeaders);
            if (retried.status == 200 || retried.status == 206) {
              _consecutive404 = 0;
              _lastPlaylistRefreshAt = null;
              lastError = '';
              expired = false;
              return retried;
            }
          }
        }
        expired = true;
        lastError = 'Link phim đã hết hạn: mở lại trang để làm tiếp';
        _flushMissLogs();
      }
    } else if (res.status == 200 || res.status == 206) {
      _consecutive404 = 0;
      _lastPlaylistRefreshAt = null;
      lastError = '';
      expired = false;
    }
    return res;
  }

  int _window = 4, _successes = 0;
  double _rate = 0;
  void _backOff() {
    _window = max(1, _window ~/ 2);
    _successes = 0;
  }

  Future<NetResponse> _fetchPiece(
    Uri uri,
    Map<String, String> headers, {
    int? limit,
  }) async {
    final watch = Stopwatch()..start();
    final res = await Net.fetch(
      uri,
      headers,
      maxBytes: limit ?? 8 * 1024 * 1024,
      timeout: const Duration(seconds: 60),
      onBusy: _backOff,
    );
    final speed = res.bytes.length / max(1, watch.elapsedMilliseconds);
    if (res.status == 200 || res.status == 206) {
      if (speed < _rate * .45 || watch.elapsed.inSeconds >= 45) {
        _backOff();
      } else if (++_successes >= _window) {
        _window = min(8, _window + 1);
        _successes = 0;
      }
      _rate = _rate == 0 ? speed : _rate * .8 + speed * .2;
    }
    final seconds = watch.elapsed.inSeconds;
    if (seconds >= 15 &&
        DateTime.now().difference(_slowNoted) > const Duration(minutes: 1)) {
      _slowNoted = DateTime.now();
      AppLog.i(
        'relay',
        'Máy chủ phim chậm: một đoạn ${(res.bytes.length / 1048576).toStringAsFixed(1)} MB '
            'mất $seconds giây (${uri.host})',
      );
    }
    return res;
  }

  Future<void> _file(
    HttpRequest req,
    Uri target,
    Map<String, String> headers,
  ) async {
    final requested = req.headers.value(HttpHeaders.rangeHeader);
    final range = requested == null
        ? null
        : RegExp(r'^bytes=(\d+)-(\d*)$').firstMatch(requested);
    if (requested != null && range == null) {
      req.response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
      await req.response.close();
      return;
    }
    var offset = int.tryParse(range?[1] ?? '') ?? 0;
    final requestedEnd = int.tryParse(range?[2] ?? '');
    // Big enough that a film is not thousands of round trips.
    const block = 4 * 1024 * 1024;
    final hostKey = target.host.toLowerCase();
    var sequential = sequentialHosts.contains(hostKey);
    int? end;
    final pending = <int, Future<NetResponse>>{};
    Future<NetResponse> load(int start, int stop) => _fetchPiece(target, {
      ...headers,
      'Range': 'bytes=$start-$stop',
    }, limit: block);
    var clientClosed = false;
    unawaited(
      req.response.done.then<void>(
        (_) => clientClosed = true,
        onError: (Object _) => clientClosed = true,
      ),
    );
    var first = true;
    var retriedSequential = false;
    while (!_closed && !clientClosed) {
      var to = offset + block - 1;
      if (requestedEnd != null && to > requestedEnd) to = requestedEnd;
      if (end != null && to > end) to = end;
      final response = await (pending.remove(offset) ?? load(offset, to));
      if (_closed || clientClosed) return;
      if (response.status != 200 && response.status != 206) {
        throw HttpException(
          'Máy chủ video trả ${response.status}',
          uri: target,
        );
      }
      final contentRange = RegExp(
        r'^bytes (\d+)-(\d+)/(\d+)$',
      ).firstMatch(response.headers['content-range'] ?? '');
      final badRange =
          response.status == 206 &&
          (contentRange == null ||
              int.parse(contentRange[1]!) != offset ||
              int.parse(contentRange[2]!) > to ||
              int.parse(contentRange[2]!) - offset + 1 !=
                  response.bytes.length);
      final noSeekRange = first && offset > 0 && contentRange == null;
      if (badRange || noSeekRange) {
        sequentialHosts.add(hostKey);
        pending.clear();
        if (first && !sequential && !retriedSequential) {
          sequential = true;
          retriedSequential = true;
          continue;
        }
        throw HttpException(
          badRange
              ? 'Máy chủ trả sai khoảng dữ liệu video'
              : 'Máy chủ không hỗ trợ tua video',
          uri: target,
        );
      }
      if (first) {
        first = false;
        req.response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
        req.response.headers.set(
          HttpHeaders.contentTypeHeader,
          response.headers['content-type'] ?? 'application/octet-stream',
        );
        if (contentRange != null) {
          final total = int.parse(contentRange[3]!);
          end = requestedEnd != null && requestedEnd < total
              ? requestedEnd
              : total - 1;
          req.response.statusCode = requested == null ? 200 : 206;
          req.response.contentLength = end - offset + 1;
          if (requested != null) {
            req.response.headers.set(
              HttpHeaders.contentRangeHeader,
              'bytes $offset-$end/$total',
            );
          }
        } else {
          req.response.contentLength = response.bytes.length;
        }
      }
      if (!sequential && end != null && response.status == 206) {
        if (response.bytes.length != to - offset + 1) pending.clear();
        for (int i = 0; i < _window; i++) {
          final start = offset + response.bytes.length + i * block;
          if (start > end) break;
          final stop = min(start + block - 1, end);
          pending.putIfAbsent(start, () => load(start, stop)..ignore());
        }
      }
      try {
        req.response.add(response.bytes);
        await req.response.flush();
      } on SocketException {
        return;
      } on HttpException {
        return;
      }
      offset += response.bytes.length;
      if (response.status == 200 ||
          response.bytes.isEmpty ||
          (end != null && offset > end)) {
        break;
      }
    }
    if (clientClosed) return;
    if (end != null && offset <= end) {
      sequentialHosts.add(hostKey);
      pending.clear();
      try {
        final s = await req.response.detachSocket(writeHeaders: false);
        s.destroy();
      } catch (_) {}
      throw const HttpException('Nguồn video kết thúc sớm');
    }
    try {
      await req.response.close();
    } on SocketException {
      // Client disconnected after reading what it needed (e.g., seek).
    } on HttpException {
      // Client disconnected before the full declared Content-Length.
    }
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _flushMissLogs();
    await _server.close(force: true);
  }
}

/// Rewrites every address in an HLS playlist: nested playlists (in a
/// master playlist) through [playlistUrl], pieces through [segmentUrl].
/// Keys and init sections become absolute and are fetched directly.
String rewritePlaylist(
  String text,
  Uri base, {
  required String Function(String) playlistUrl,
  required String Function(String) segmentUrl,
  String Function(String)? resourceUrl,
}) {
  final master = text.contains('#EXT-X-STREAM-INF');
  final out = StringBuffer();
  for (final raw in text.split('\n')) {
    final line = raw.trimRight();
    if (line.isEmpty) {
      out.writeln();
    } else if (line.startsWith('#')) {
      // URI="…" inside tags (keys, audio renditions, init sections).
      out.writeln(
        line.replaceAllMapped(RegExp(r'URI="([^"]+)"'), (m) {
          final abs = base.resolve(m[1]!).toString();
          final isPlaylist =
              line.startsWith('#EXT-X-MEDIA') ||
              line.startsWith('#EXT-X-I-FRAME-STREAM-INF');
          return 'URI="${isPlaylist ? playlistUrl(abs) : resourceUrl?.call(abs) ?? abs}"';
        }),
      );
    } else {
      final abs = base.resolve(line).toString();
      out.writeln(master ? playlistUrl(abs) : segmentUrl(abs));
    }
  }
  return out.toString();
}

const _boxTypes = ['ftyp', 'styp', 'moof', 'sidx'];

bool _isBox(Uint8List b, int i) {
  for (final t in _boxTypes) {
    if (b[i] == t.codeUnitAt(0) &&
        b[i + 1] == t.codeUnitAt(1) &&
        b[i + 2] == t.codeUnitAt(2) &&
        b[i + 3] == t.codeUnitAt(3)) {
      return true;
    }
  }
  return false;
}

/// Where the real media starts in a downloaded piece: after a fake
/// picture put in front of an MPEG-TS or MP4 piece. 0 when nothing needs
/// cutting (or nothing is recognised: the piece is passed on unchanged).
int mediaStart(Uint8List b) {
  bool ts(int i) =>
      i + 376 < b.length &&
      b[i] == 0x47 &&
      b[i + 188] == 0x47 &&
      b[i + 376] == 0x47;
  if (b.isEmpty || ts(0)) return 0;
  // Only cut when the piece pretends to be a picture; anything else
  // (encrypted, AAC, fMP4) is left alone.
  final picture =
      (b.length > 8 &&
          b[0] == 0x89 &&
          b[1] == 0x50 &&
          b[2] == 0x4E &&
          b[3] == 0x47) ||
      (b.length > 3 && b[0] == 0xFF && b[1] == 0xD8 && b[2] == 0xFF) ||
      (b.length > 6 &&
          b[0] == 0x47 &&
          b[1] == 0x49 &&
          b[2] == 0x46 &&
          b[3] == 0x38) ||
      (b.length > 2 && b[0] == 0x42 && b[1] == 0x4D);
  if (!picture) return 0;
  final limit = b.length < 65536 ? b.length : 65536;
  for (var i = 1; i < limit; i++) {
    if (b[i] == 0x47 && ts(i)) return i;
    // An MP4 box: 4-byte size, then a known type.
    if (i >= 4 && i + 4 <= b.length && _isBox(b, i)) return i - 4;
  }
  return 0;
}
