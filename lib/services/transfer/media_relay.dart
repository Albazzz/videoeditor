import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../app_log.dart';
import '../cloud/cloud_library.dart';
import '../cloud/r2_usage.dart';
import '../pc_link.dart';
import 'pc_media.dart';
import 'playback_stats.dart';

/// A relay on 127.0.0.1 the player reads cloud and computer videos
/// through. Playback history and subtitles use the page ID, and each read is signed
/// afresh, so a link never expires in the middle of a film. Range
/// requests go through as they are: only what is played is fetched,
/// nothing is stored.
class MediaRelay {
  MediaRelay._({
    Future<HttpServer> Function(int port)? bind,
    Future<Uri> Function(String page, String method)? resolve,
  }) : _bind = bind ?? _bindLoopback,
       _resolve = resolve ?? _resolvePage {
    _http.connectionFactory = (uri, proxyHost, proxyPort) {
      final mark = Zone.current[_connectionMarker] as void Function()?;
      mark?.call();
      return Socket.startConnect(proxyHost ?? uri.host, proxyPort ?? uri.port);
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

  HttpServer? _server;
  String _secret = '';
  Future<HttpServer>? _starting;
  final Future<HttpServer> Function(int port) _bind;
  final Future<Uri> Function(String page, String method) _resolve;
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
    final stats =
        _playbacks[int.tryParse(req.uri.queryParameters['playback'] ?? '')];
    final range = req.headers.value(HttpHeaders.rangeHeader) ?? '-';
    AppLog.i('phát video', 'Relay $kind ${req.method} Range $range');
    final clock = Stopwatch()..start();
    final page = switch (kind) {
      'c' => '$kCloudScheme$id',
      'p' => '$kPcScheme$id',
      _ => null,
    };
    Uri upstream;
    try {
      if (page == null) throw ArgumentError(kind);
      upstream = await _resolve(page, req.method);
    } catch (_) {
      problem.value = kind == 'c'
          ? 'Chưa cấu hình Cloudflare R2'
          : 'Chưa ghép đôi với máy tính';
      res.statusCode = HttpStatus.serviceUnavailable;
      stats?.relayStatus(res.statusCode);
      AppLog.i('phát video', 'Relay $kind HTTP ${res.statusCode}');
      await res.close();
      return;
    }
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
    var newConnection = false;
    void stop() {
      stopped = true;
      outgoing?.abort();
      unawaited(body?.cancel());
    }

    unawaited(res.done.then<void>((_) {}, onError: (Object _) => stop()));
    try {
      final out = outgoing = await runZoned(
        () => _http.openUrl(req.method, upstream),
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
      for (final h in [HttpHeaders.rangeHeader, HttpHeaders.ifRangeHeader]) {
        final v = req.headers.value(h);
        if (v != null) out.headers.set(h, v);
      }
      if (kind == 'c') R2Usage.instance.count(R2OpClass.b);
      final up = await out.close().timeout(
        const Duration(seconds: 30),
        onTimeout: () {
          out.abort();
          throw TimeoutException('upstream');
        },
      );
      body = StreamIterator(up);
      if (stopped) return;
      res.statusCode = status = up.statusCode;
      stats?.relayStatus(up.statusCode);
      AppLog.i(
        'phát video',
        'Relay $kind ${req.method} Range $range HTTP ${up.statusCode}',
      );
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
      if (up.statusCode >= 400) {
        problem.value = switch (up.statusCode) {
          401 || 403 when kind == 'p' => 'Sai mã ghép đôi với máy tính',
          401 || 403 => 'R2 từ chối: kiểm tra key Cloudflare',
          404 => 'Không còn video này',
          _ => 'Nơi phát trả lỗi ${up.statusCode}',
        };
      } else {
        problem.value = '';
      }
      if (req.method == 'HEAD') {
        while (await body.moveNext()) {}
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
          await body.moveNext().timeout(const Duration(seconds: 30))) {
        firstByteUs ??= clock.elapsedMicroseconds;
        final chunk = body.current;
        socket.add(chunk);
        await socket.flush();
        bytes += chunk.length;
      }
      if (!stopped) await socket.close();
    } on TimeoutException {
      if (!stopped) _down(kind, playerSocket == null ? res : null, stats);
    } on SocketException {
      if (!stopped) _down(kind, playerSocket == null ? res : null, stats);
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
      final transport = upstream.scheme == 'https' ? 'TLS' : 'TCP';
      final connection = newConnection
          ? '$transport mới'
          : '$transport dùng lại';
      AppLog.i(
        'stream',
        'Relay $kind ${req.method} Range $range · HTTP ${status ?? '-'} '
            '· Content-Range ${contentRange ?? '-'} · Content-Type ${contentType ?? '-'} '
            '· TTFB ${first == null ? '-' : '${first ~/ 1000}ms'} '
            '· $bytes B · ${speed.round()} B/s · ${status == null && !newConnection ? '-' : connection}'
            '${stopped ? ' · đã huỷ' : ''}',
      );
    }
  }

  void _down(String kind, HttpResponse? res, PlaybackStats? stats) {
    problem.value = kind == 'p'
        ? 'Máy tính không phản hồi: app máy tính còn mở và cùng Wi-Fi không?'
        : 'Không kết nối được Cloudflare R2: kiểm tra mạng';
    AppLog.e('phát video', problem.value);
    stats?.failed(problem.value);
    if (res == null) return;
    try {
      res.statusCode = HttpStatus.badGateway;
      stats?.relayStatus(res.statusCode);
    } catch (_) {}
    unawaited(res.close().then<void>((_) {}, onError: (Object _) {}));
  }
}
