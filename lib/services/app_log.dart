import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// The app's diary: what it did and what went wrong, kept in a file the
/// user can copy from Settings and send when something breaks.
///
/// Lines are written synchronously and flushed, so whatever happened just
/// before a native crash is still there at the next launch.
class AppLog {
  static String? _path;

  /// Kept below this; trimmed at launch.
  static const _maxBytes = 600 * 1024;

  /// What the native crash handler (AppDelegate.swift) recorded last run.
  static String? previousNativeCrash;

  static String? get path => _path;

  static Future<void> init({@visibleForTesting Directory? directory}) async {
    try {
      final dir = directory ?? await getApplicationSupportDirectory();
      await dir.create(recursive: true);
      final file = File(p.join(dir.path, 'app_log.txt'));
      _path = file.path;
      if (await file.exists() && await file.length() > _maxBytes) {
        final text = await file.readAsString();
        await file.writeAsString(text.substring(text.length - _maxBytes ~/ 2));
      }
      final native = File(p.join(dir.path, 'native_crash.log'));
      if (await native.exists()) {
        final text = (await native.readAsString()).trim();
        await native.writeAsString('');
        if (text.isNotEmpty) previousNativeCrash = text;
      }
    } catch (_) {}

    _line('');
    _line(
      '===== Mở app ${DateTime.now().toIso8601String()} · '
      '${Platform.operatingSystem} ${Platform.operatingSystemVersion} =====',
    );
    final native = previousNativeCrash;
    if (native != null) {
      e('văng', 'Lần trước app văng vì lỗi native:\n$native');
    }

    final flutterError = FlutterError.onError;
    FlutterError.onError = (details) {
      e('flutter', details.exceptionAsString(), details.stack);
      flutterError?.call(details);
    };
    PlatformDispatcher.instance.onError = (error, stack) {
      e('dart', error, stack);
      return true;
    };
    final print = debugPrint;
    debugPrint = (message, {wrapWidth}) {
      if (message != null) i('print', message);
      print(message, wrapWidth: wrapWidth);
    };
  }

  /// Something worth knowing happened.
  static void i(String tag, String message) =>
      _line('${_now()} [$tag] $message');

  /// Something went wrong.
  static void e(String tag, Object error, [StackTrace? stack]) {
    final trace = stack == null
        ? ''
        : '\n${stack.toString().split('\n').take(12).join('\n')}';
    _line('${_now()} [$tag] LỖI: $error$trace');
  }

  /// A URL without its query string, which often holds access tokens.
  static String url(String u) {
    final q = u.indexOf('?');
    final short = q < 0 ? u : '${u.substring(0, q)}?…';
    return short.length > 200 ? '${short.substring(0, 200)}…' : short;
  }

  static Future<String> read() async {
    final path = _path;
    if (path == null) return '';
    try {
      return await File(path).readAsString();
    } catch (_) {
      return '';
    }
  }

  static Future<void> clear() async {
    final path = _path;
    if (path == null) return;
    try {
      await File(path).writeAsString('');
    } catch (_) {}
  }

  static String _now() {
    final t = DateTime.now();
    String two(int v) => v.toString().padLeft(2, '0');
    return '${two(t.hour)}:${two(t.minute)}:${two(t.second)}.'
        '${t.millisecond.toString().padLeft(3, '0')}';
  }

  static void _line(String line) {
    final path = _path;
    if (path == null) return;
    try {
      File(path).writeAsStringSync(
        '${sanitize(line)}\n',
        mode: FileMode.append,
      );
    } catch (_) {}
  }

  static final _urlQuery = RegExp(
    r'''(https?://[^\s"'<>?#]+)[?#][^\s"'<>]*''',
    caseSensitive: false,
  );
  static final _relaySecret = RegExp(
    r'(http://127\.0\.0\.1:\d+/)[0-9a-f]{32}(/(?:c|p)/)',
  );
  static final _bearer = RegExp(
    r'Bearer\s+[A-Za-z0-9._~+/=-]+',
    caseSensitive: false,
  );
  static final _apiKey = RegExp(
    r'\b(?:sk-or-v1-|vck_|sk-|AIza|xai-|gsk_|nvapi-|r8_)[A-Za-z0-9_-]{8,}',
  );
  static final _header = RegExp(
    r'''\b(cookie|set-cookie|authorization|proxy-authorization|referer|user-agent|origin)["']?\s*[:=]\s*[^\n}]*''',
    caseSensitive: false,
  );
  static final _secretParam = RegExp(
    r'\b(auth_key|hash|token|access_token|signature|x-signature|sig|key|'
    r'api_key|apikey|summary_key|summarykey|secret_access_key|access_key_id|'
    r'expires|x-expires|lk3s|password)=[^&\s"\x27]+',
    caseSensitive: false,
  );
  static final _jsonSecret = RegExp(
    r'''["'](apiKey|summaryKey|secretAccessKey|accessKeyId|pcCode|token|password)["']\s*:\s*["'][^"']+["']''',
    caseSensitive: false,
  );

  /// Removes what must never reach the log, its copy or the screen:
  /// query strings (links carry access tokens), API keys, Bearer tokens,
  /// cookie/authorization headers and secret-looking parameters. Applied
  /// to every line written, so callers cannot forget it.
  static String sanitize(String text) => text
      .replaceAllMapped(_urlQuery, (m) => '${m[1]}?…')
      .replaceAllMapped(_relaySecret, (m) => '${m[1]}***${m[2]}')
      .replaceAll(_bearer, 'Bearer ***')
      .replaceAll(_apiKey, '***')
      .replaceAllMapped(_jsonSecret, (m) => '"${m[1]}":"***"')
      .replaceAllMapped(_header, (m) => '${m[1]}: ***')
      .replaceAllMapped(_secretParam, (m) => '${m[1]}=***');
}
