import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data' show BytesBuilder;

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../app_log.dart';
import '../cloud/cloud_library.dart';
import '../cloud/r2_client.dart';
import '../cloud/r2_usage.dart';
import '../pc_link.dart';
import 'pc_media.dart';
import 'playback_stats.dart';

/// A relay on 127.0.0.1 the player reads cloud and computer videos
/// through. Playback history and subtitles use the page ID, and each read is signed
/// afresh, so a link never expires in the middle of a film. Range
/// requests fetch only what is played,
/// nothing is stored.
class MediaRelay {
  MediaRelay._({
    Future<HttpServer> Function(int port)? bind,
    Future<Uri> Function(String page, String method)? resolve,
  }) : _bind = bind ?? _bindLoopback,
       _resolve = resolve ?? _resolvePage,
       _customResolver = resolve != null {
    _http.connectionFactory = (uri, proxyHost, proxyPort) {
      final mark = Zone.current[_connectionMarker] as void Function()?;
      mark?.call();
      final host = proxyHost ?? uri.host;
      final port =
          proxyPort ??
          (uri.hasPort ? uri.port : (uri.isScheme('https') ? 443 : 80));
      if (uri.isScheme('https') && proxyHost == null) {
        return SecureSocket.startConnect(host, port);
      }
      return Socket.startConnect(host, port);
    };
  }
  static final instance = MediaRelay._();

  @visibleForTesting
  factory MediaRelay.withBinder(
    Future<HttpServer> Function(int port) bind, {
    Future<Uri> Function(String page, String method)? resolve,
  }) => MediaRelay._(bind: bind, resolve: resolve);

  /// Fixed so the address stays the same between launches.
  static const _preferredPort = 47621;
  static final _connectionMarker = Object();
  static final _byteRange = RegExp(
    r'^bytes=(\d*)-(\d*)$',
    caseSensitive: false,
  );
  static const _r2ErrorLimit = 4096;

  HttpServer? _server;
  String _secret = '';
  Future<HttpServer>? _starting;
  final Future<HttpServer> Function(int port) _bind;
  final Future<Uri> Function(String page, String method) _resolve;
  final bool _customResolver;
  final _playbacks = <int, PlaybackStats>{};
  int _nextPlayback = 0;
  final _http = HttpClient()
    ..connectionTimeout = const Duration(seconds: 12)
    ..idleTimeout = const Duration(minutes: 2)
    ..autoUncompress = false;

  /// What went wrong on the last read ('' when it worked).
  final problem = ValueNotifier<String>('');

  static Future<HttpServer> _bindLoopback(int port) =>
      HttpServer.bind(InternetAddress.loopbackIPv4, port);

  Future<HttpServer> _ensureServing() async {
    final pending = _starting;
    if (pending != null) return pending;
    final starting = _checkAndBind();
    _starting = starting;
    try {
      return await starting;
    } finally {
      if (identical(_starting, starting)) _starting = null;
    }
  }

  Future<void> checkAfterResume() async {
    if (_server == null && _secret.isEmpty && _starting == null) return;
    try {
      await _ensureServing();
    } catch (e) {
      AppLog.e('phát video', 'Không mở lại được relay (${e.runtimeType})');
    }
  }

  Future<HttpServer> _checkAndBind() async {
    final current = _server;
    if (current != null) {
      try {
        final socket = await Socket.connect(
          InternetAddress.loopbackIPv4,
          current.port,
          timeout: const Duration(seconds: 1),
        );
        socket.destroy();
        if (identical(_server, current)) return current;
      } catch (_) {}
      _server = null;
      AppLog.i('phát video', 'Relay không phản hồi, đang mở lại');
      await _closeServer(current);
    } else if (_secret.isNotEmpty) {
      AppLog.i('phát video', 'Đang mở lại relay');
    }
    final prefs = await SharedPreferences.getInstance();
    _secret = prefs.getString('relaySecret') ?? '';
    if (_secret.isEmpty) {
      final r = Random.secure();
      _secret = List.generate(
        16,
        (_) => r.nextInt(256).toRadixString(16).padLeft(2, '0'),
      ).join();
      await prefs.setString('relaySecret', _secret);
    }
    final HttpServer server;
    try {
      server = await _bind(_preferredPort);
    } on SocketException {
      return _listen(await _bind(0));
    }
    return _listen(server);
  }

  HttpServer _listen(HttpServer server) {
    _server = server;
    void stopped() {
      if (!identical(_server, server)) return;
      _server = null;
      AppLog.i('phát video', 'Relay đã ngừng lắng nghe');
      unawaited(_closeServer(server));
    }

    server.listen(
      _handle,
      onError: (Object error) => stopped(),
      onDone: stopped,
      cancelOnError: true,
    );
    AppLog.i('phát video', 'Relay đang nghe cổng ${server.port}');
    return server;
  }

  Future<void> _closeServer(HttpServer server) async {
    try {
      await server.close(force: true);
    } catch (_) {}
  }

  /// The address to play [page] (`vsub-cloud:KEY` or `vsub-pc:ID`) from.
  Future<String> urlFor(String page, {PlaybackStats? stats}) async {
    final String kind, id;
    if (page.startsWith(kCloudScheme)) {
      kind = 'c';
      id = page.substring(kCloudScheme.length);
    } else if (page.startsWith(kPcScheme)) {
      kind = 'p';
      id = page.substring(kPcScheme.length);
    } else {
      throw ArgumentError('Không phải video cloud hay máy tính: $page');
    }
    final path = id.split('/').map(Uri.encodeComponent).join('/');
    final server = await _ensureServing();
    final playback = stats == null ? null : ++_nextPlayback;
    if (playback != null) _playbacks[playback] = stats!;
    final query = playback == null ? '' : '?playback=$playback';
    return 'http://127.0.0.1:${server.port}/$_secret/$kind/$path$query';
  }

  void forgetPlayback(String url) {
    final id = int.tryParse(Uri.parse(url).queryParameters['playback'] ?? '');
    _playbacks.remove(id);
  }

  static Future<Uri> _resolvePage(String page, String method) async {
    if (isCloudPage(page)) {
      return CloudLibrary.instance.linkFor(
        cloudKeyOf(page),
        head: method == 'HEAD',
      );
    }
    return PcLink.instance.fileUri(page.substring(kPcScheme.length));
  }

  /// R2 accepts a single closed, open-ended, or suffix byte range.
  static String? _singleRange(String raw) {
    final match = _byteRange.firstMatch(raw.split(',').first.trim());
    if (match == null) return null;
    final first = match[1]!, last = match[2]!;
    final start = int.tryParse(first), end = int.tryParse(last);
    if (first.isEmpty) return end != null && end > 0 ? 'bytes=-$end' : null;
    if (start == null) return null;
    if (last.isEmpty) return 'bytes=$start-';
    return end != null && end >= start ? 'bytes=$start-$end' : null;
  }

  static String _diagnostic(String value, {int limit = 240}) {
    final clean = AppLog.sanitize(
      value,
    ).replaceAll(RegExp(r'[\s\x00-\x1f\x7f]+'), ' ').trim();
    return clean.length <= limit ? clean : '${clean.substring(0, limit)}…';
  }

  static String _sentHeaders(HttpHeaders headers) {
    const visible = {
      HttpHeaders.rangeHeader,
      HttpHeaders.ifRangeHeader,
      HttpHeaders.acceptEncodingHeader,
      HttpHeaders.userAgentHeader,
      HttpHeaders.contentLengthHeader,
      HttpHeaders.transferEncodingHeader,
    };
    final items = <String>[];
    headers.forEach((name, values) {
      // Dart omits a zero Content-Length when serializing GET and HEAD.
      if (name == HttpHeaders.contentLengthHeader &&
          headers.contentLength == 0) {
        return;
      }
      items.add(
        visible.contains(name)
            ? '$name=${_diagnostic(values.join(', '), limit: 100)}'
            : name,
      );
    });
    return items.join(', ');
  }

  static String _safeR2Detail(String text, Uri upstream, {required int limit}) {
    final query = upstream.queryParameters;
    final credential = query['X-Amz-Credential'];
    for (final secret in [
      credential,
      credential?.split('/').first,
      query['X-Amz-Signature'],
      query['X-Amz-Security-Token'],
    ]) {
      if (secret == null || secret.isEmpty) continue;
      text = text
          .replaceAll(Uri.encodeComponent(secret), '***')
          .replaceAll(secret, '***');
    }
    return _diagnostic(text, limit: limit);
  }

  static Future<R2Error> _readR2Error(
    HttpClientResponse response,
    StreamIterator<List<int>> body,
    Uri upstream,
  ) async {
    final bytes = BytesBuilder(copy: false);
    final clock = Stopwatch()..start();
    try {
      while (bytes.length < _r2ErrorLimit) {
        final remaining = const Duration(seconds: 2) - clock.elapsed;
        if (remaining <= Duration.zero ||
            !await body.moveNext().timeout(remaining)) {
          break;
        }
        final chunk = body.current;
        final available = _r2ErrorLimit - bytes.length;
        bytes.add(
          chunk.length > available ? chunk.sublist(0, available) : chunk,
        );
      }
    } on TimeoutException {
      // Keep a partial diagnostic when the error body stalls.
    } on HttpException {
      // HEAD and some upstream errors may have no readable body.
    } on SocketException {
      // Keep the original HTTP status if the connection ends early.
    } finally {
      await body.cancel();
    }
    final rawBody = utf8.decode(bytes.takeBytes(), allowMalformed: true);
    final detail = R2Error.fromXml(rawBody, status: response.statusCode);
    final rawMessage = detail.message.isNotEmpty
        ? detail.message
        : response.headers.value('x-amz-error-message') ??
              (rawBody.trim().isNotEmpty
                  ? rawBody.replaceAll(RegExp(r'<[^>]+>'), ' ')
                  : response.reasonPhrase);
    final rawCode = detail.code.isNotEmpty
        ? detail.code
        : response.headers.value('x-amz-error-code') ??
              response.headers.value('cf-ray') ??
              '';
    return R2Error(
      _safeR2Detail(rawMessage, upstream, limit: 240),
      status: detail.status,
      code: _safeR2Detail(rawCode, upstream, limit: 80),
    );
  }

  Future<void> _handle(HttpRequest req) async {
    final res = req.response;
    final seg = req.uri.pathSegments;
    if (seg.length < 3 ||
        seg[0] != _secret ||
        (req.method != 'GET' && req.method != 'HEAD')) {
      res.statusCode = HttpStatus.forbidden;
      await res.close();
      return;
    }
    final kind = seg[1];
    final id = seg.sublist(2).join('/');
    final cloud = kind == 'c';
    final stats =
        _playbacks[int.tryParse(req.uri.queryParameters['playback'] ?? '')];
    final range = req.headers[HttpHeaders.rangeHeader]?.join(', ');
    final ifRange = req.headers[HttpHeaders.ifRangeHeader]?.join(', ');
    final rangeLog = range == null ? '-' : _diagnostic(range, limit: 160);
    final ifRangeLog = ifRange == null ? '-' : _diagnostic(ifRange, limit: 100);
    final requestLog =
        'Relay $kind ${req.method} Range $rangeLog If-Range $ifRangeLog';
    final upstreamRange = cloud
        ? (req.method == 'GET' && range != null ? _singleRange(range) : null)
        : range;
    if (cloud &&
        req.method == 'GET' &&
        range != null &&
        upstreamRange == null) {
      const message = 'Range của trình phát không hợp lệ';
      res.statusCode = HttpStatus.requestedRangeNotSatisfiable;
      problem.value = message;
      stats?.relayStatus(res.statusCode, failure: message);
      AppLog.e('phát video', '$requestLog · HTTP ${res.statusCode} · $message');
      await res.close();
      return;
    }
    final clock = Stopwatch()..start();
    final page = switch (kind) {
      'c' => '$kCloudScheme$id',
      'p' => '$kPcScheme$id',
      _ => null,
    };
    if (page == null) {
      res.statusCode = HttpStatus.forbidden;
      await res.close();
      return;
    }
    Uri? upstream;
    HttpClientRequest? outgoing;
    StreamIterator<List<int>>? body;
    Socket? playerSocket;
    StreamSubscription<List<int>>? playerRead;
    var stopped = false;
    var bytes = 0;
    int? firstByteUs;
    int? status;
    String? contentRange;
    String? contentType;
    String? previousR2Error;
    var newConnection = false;
    void stop() {
      stopped = true;
      outgoing?.abort();
      unawaited(body?.cancel());
    }

    unawaited(res.done.then<void>((_) {}, onError: (Object _) => stop()));
    try {
      late HttpClientResponse up;
      for (var attempt = 1; attempt <= 2; attempt++) {
        newConnection = false;
        final Uri url;
        Map<String, String>? signedHeaders;
        try {
          if (cloud && !_customResolver && attempt == 1) {
            final lib = CloudLibrary.instance;
            await lib.load();
            if (!lib.configured) throw StateError('unconfigured');
            final signed = lib.client().signObjectRequest(
              cloudKeyOf(page),
              method: req.method,
              range: upstreamRange,
            );
            url = upstream = signed.url;
            signedHeaders = signed.headers;
          } else {
            url = upstream = await _resolve(page, req.method);
          }
        } catch (_) {
          final message =
              previousR2Error ??
              (cloud
                  ? 'Chưa cấu hình Cloudflare R2'
                  : 'Chưa ghép đôi với máy tính');
          problem.value = message;
          res.statusCode = HttpStatus.serviceUnavailable;
          stats?.relayStatus(res.statusCode, failure: message);
          AppLog.e(
            'phát video',
            '$requestLog · HTTP ${res.statusCode} · $message',
          );
          await res.close();
          return;
        }

        final out = outgoing = await runZoned(
          () => _http.openUrl(req.method, url),
          zoneValues: {
            _connectionMarker: () {
              newConnection = true;
            },
          },
        ).timeout(const Duration(seconds: 15));
        if (stopped) {
          unawaited(out.done.then<void>((_) {}, onError: (Object _) {}));
          out.abort();
          return;
        }
        if (cloud) {
          out.headers.removeAll(HttpHeaders.acceptEncodingHeader);
          if (signedHeaders != null) {
            out.contentLength = 0;
            for (final e in signedHeaders.entries) {
              out.headers.set(e.key, e.value);
            }
          } else {
            out.headers.removeAll(HttpHeaders.userAgentHeader);
          }
          // Send the byte range on its own rather than forwarding If-Range.
          R2Usage.instance.count(R2OpClass.b);
        } else if (ifRange != null) {
          out.headers.set(HttpHeaders.ifRangeHeader, ifRange);
        }
        if (signedHeaders == null && upstreamRange != null) {
          out.headers.set(HttpHeaders.rangeHeader, upstreamRange);
        }
        up = await out.close().timeout(
          const Duration(seconds: 30),
          onTimeout: () {
            out.abort();
            throw TimeoutException('upstream');
          },
        );
        body = StreamIterator(up);
        if (stopped) return;
        status = up.statusCode;
        final sent = _sentHeaders(out.headers);
        final responseLog =
            '$requestLog · lần $attempt · gửi [$sent] · HTTP $status';
        if (!cloud || up.statusCode < 400) {
          AppLog.i('phát video', responseLog);
          break;
        }
        final detail = await _readR2Error(up, body, url);
        body = null;
        AppLog.e(
          'phát video',
          '$responseLog · Code ${detail.code.isEmpty ? '-' : detail.code}'
              ' · Message ${detail.message.isEmpty ? '-' : detail.message}',
        );
        if (stopped) return;
        final why =
            'R2 ${detail.status}'
            '${detail.code.isEmpty ? '' : ' ${detail.code}'}'
            '${detail.message.isEmpty ? '' : ': ${detail.message}'}';
        if (attempt == 1 && up.statusCode < 500) {
          previousR2Error = why;
          AppLog.i('phát video', '$requestLog · ký lại và thử một lần');
          continue;
        }
        problem.value = why;
        stats?.relayStatus(up.statusCode, failure: why);
        res.statusCode = up.statusCode;
        if (up.statusCode == HttpStatus.requestedRangeNotSatisfiable) {
          final size = up.headers.value(HttpHeaders.contentRangeHeader);
          if (size != null) {
            res.headers.set(HttpHeaders.contentRangeHeader, size);
          }
        }
        res.contentLength = 0;
        await res.close();
        return;
      }

      res.statusCode = status = up.statusCode;
      for (final h in [
        HttpHeaders.contentTypeHeader,
        HttpHeaders.contentEncodingHeader,
        HttpHeaders.contentRangeHeader,
        HttpHeaders.acceptRangesHeader,
        HttpHeaders.etagHeader,
        HttpHeaders.lastModifiedHeader,
      ]) {
        final v = up.headers.value(h);
        if (v != null) res.headers.set(h, v);
      }
      contentRange = up.headers.value(HttpHeaders.contentRangeHeader);
      contentType = up.headers.value(HttpHeaders.contentTypeHeader);
      if (up.contentLength >= 0) res.contentLength = up.contentLength;
      final failure = switch (up.statusCode) {
        401 || 403 => 'Sai mã ghép đôi với máy tính',
        404 => 'Không còn video này',
        >= 400 => 'Nơi phát trả lỗi ${up.statusCode}',
        _ => null,
      };
      problem.value = failure ?? '';
      stats?.relayStatus(up.statusCode, failure: failure);
      final stream = body!;
      if (req.method == 'HEAD') {
        while (await stream.moveNext()) {}
        await res.close();
        return;
      }
      // HttpResponse can swallow writes after a disconnect. Own the player
      // socket so EOF cancels the upstream stream even between chunks.
      res.persistentConnection = false;
      res.headers.chunkedTransferEncoding = false;
      final socket = playerSocket = await res.detachSocket();
      playerRead = socket.listen(
        (_) {},
        onError: (Object _) => stop(),
        onDone: stop,
      );
      while (!stopped &&
          await stream.moveNext().timeout(const Duration(seconds: 30))) {
        firstByteUs ??= clock.elapsedMicroseconds;
        final chunk = stream.current;
        socket.add(chunk);
        await socket.flush();
        bytes += chunk.length;
      }
      if (!stopped) await socket.close();
    } on TimeoutException {
      if (!stopped) {
        _down(kind, playerSocket == null ? res : null, stats, previousR2Error);
      }
    } on SocketException {
      if (!stopped) {
        _down(kind, playerSocket == null ? res : null, stats, previousR2Error);
      }
    } on HttpException {
      if (!stopped && playerSocket == null) {
        _down(kind, res, stats, previousR2Error);
      }
    } catch (_) {
      // The player stopped reading (seek, pause, closed): normal.
      if (playerSocket == null) {
        try {
          await res.close();
        } catch (_) {}
      }
    } finally {
      await body?.cancel();
      playerSocket?.destroy();
      await playerRead?.cancel();
      final first = firstByteUs;
      final speed = first == null
          ? 0.0
          : bytes * 1000000 / max(1000, clock.elapsedMicroseconds - first);
      if (req.method == 'GET' && bytes > 0) {
        stats?.relayTransfer(
          bytesPerSecond: speed,
          bytes: bytes,
          firstByteMs: first == null ? null : first ~/ 1000,
        );
      }
      final transport = upstream?.scheme == 'https' ? 'TLS' : 'TCP';
      final connection = newConnection
          ? '$transport mới'
          : '$transport dùng lại';
      AppLog.i(
        'stream',
        'Relay $kind ${req.method} Range $rangeLog · HTTP ${status ?? '-'} '
            '· Content-Range ${contentRange ?? '-'} · Content-Type ${contentType ?? '-'} '
            '· TTFB ${first == null ? '-' : '${first ~/ 1000}ms'} '
            '· $bytes B · ${speed.round()} B/s · ${status == null && !newConnection ? '-' : connection}'
            '${stopped ? ' · đã huỷ' : ''}',
      );
    }
  }

  void _down(
    String kind,
    HttpResponse? res,
    PlaybackStats? stats,
    String? previousR2Error,
  ) {
    final message = kind == 'p'
        ? 'Máy tính không phản hồi: app máy tính còn mở và cùng Wi-Fi không?'
        : 'Không kết nối được Cloudflare R2: kiểm tra mạng';
    problem.value = previousR2Error == null
        ? message
        : '$previousR2Error · $message';
    AppLog.e('phát video', problem.value);
    stats?.relayStatus(HttpStatus.badGateway, failure: problem.value);
    if (res == null) return;
    try {
      res.statusCode = HttpStatus.badGateway;
    } catch (_) {}
    unawaited(res.close().then<void>((_) {}, onError: (Object _) {}));
  }
}
