import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../app_log.dart';
import '../cloud/cloud_library.dart';
import '../pc_link.dart';
import 'pc_media.dart';

/// A relay on 127.0.0.1 the player reads cloud and computer videos
/// through. Its address for a video never changes (so the place you
/// stopped and the subtitles stay with it), and every read is signed
/// afresh, so a link never expires in the middle of a film. Range
/// requests go through as they are: only what is played is fetched,
/// nothing is stored.
class MediaRelay {
  MediaRelay._();
  static final instance = MediaRelay._();

  /// Fixed so the address stays the same between launches.
  static const _preferredPort = 47621;

  HttpServer? _server;
  String _secret = '';
  Future<void>? _starting;
  final _http = HttpClient()
    ..connectionTimeout = const Duration(seconds: 12)
    ..idleTimeout = const Duration(seconds: 30);

  /// What went wrong on the last read ('' when it worked).
  final problem = ValueNotifier<String>('');

  Future<void> _start() => _starting ??= () async {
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
    try {
      _server = await HttpServer.bind(
        InternetAddress.loopbackIPv4,
        _preferredPort,
      );
    } on SocketException {
      _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    }
    _server!.listen(_handle);
  }();

  /// The address to play [page] (`vsub-cloud:KEY` or `vsub-pc:ID`) from.
  Future<String> urlFor(String page) async {
    if (_server == null) {
      _starting = null;
      await _start();
    }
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
    return 'http://127.0.0.1:${_server!.port}/$_secret/$kind/$path';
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
    Uri upstream;
    try {
      upstream = switch (kind) {
        'c' => CloudLibrary.instance.linkFor(id),
        'p' => await PcLink.instance.fileUri(id),
        _ => throw ArgumentError(kind),
      };
    } catch (e) {
      problem.value = kind == 'c'
          ? 'Chưa cấu hình Cloudflare R2'
          : 'Chưa ghép đôi với máy tính';
      res.statusCode = HttpStatus.serviceUnavailable;
      await res.close();
      return;
    }
    try {
      final out = await _http
          .openUrl(req.method, upstream)
          .timeout(const Duration(seconds: 15));
      for (final h in [HttpHeaders.rangeHeader, HttpHeaders.ifRangeHeader]) {
        final v = req.headers.value(h);
        if (v != null) out.headers.set(h, v);
      }
      final up = await out.close().timeout(const Duration(seconds: 30));
      res.statusCode = up.statusCode;
      for (final h in [
        HttpHeaders.contentTypeHeader,
        HttpHeaders.contentRangeHeader,
        HttpHeaders.acceptRangesHeader,
        HttpHeaders.etagHeader,
        HttpHeaders.lastModifiedHeader,
      ]) {
        final v = up.headers.value(h);
        if (v != null) res.headers.set(h, v);
      }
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
      await up.pipe(res);
    } on TimeoutException {
      _down(kind, res);
    } on SocketException {
      _down(kind, res);
    } catch (_) {
      // The player stopped reading (seek, pause, closed): normal.
      try {
        await res.close();
      } catch (_) {}
    }
  }

  void _down(String kind, HttpResponse res) {
    problem.value = kind == 'p'
        ? 'Máy tính không phản hồi: app máy tính còn mở và cùng Wi-Fi không?'
        : 'Không kết nối được Cloudflare R2: kiểm tra mạng';
    AppLog.e('phát video', problem.value);
    try {
      res.statusCode = HttpStatus.badGateway;
      unawaited(res.close());
    } catch (_) {}
  }
}
