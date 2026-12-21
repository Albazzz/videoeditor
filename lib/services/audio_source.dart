import 'dart:async';
import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'net.dart';

enum LinkState { live, expired, unknown }

class AudioSource {
  AudioSource(
    this.src,
    this.headers, {
    this.audio = '',
    DateTime? taken,
    this.duration = 0,
    this.language = '',
  }) : taken = taken ?? DateTime.now();
  final String src, audio, language;
  final Map<String, String> headers;
  final double duration;
  final DateTime taken;
  String get url => audio.isEmpty ? src : audio;
  Map<String, String> get outgoing =>
      Net.headersFor(Uri.parse(src), Uri.parse(url), headers);
  String get label =>
      'Dùng link đã lưu (lấy lúc ${taken.hour.toString().padLeft(2, '0')}:${taken.minute.toString().padLeft(2, '0')})';

  static const _secure = FlutterSecureStorage();
  static String _key(String id) => 'audio.${sha256.convert(utf8.encode(id))}';
  Future<void> remember(String id) async {
    if (!src.startsWith('http') || id.isEmpty) return;
    try {
      await _secure.write(
        key: _key(id),
        value: jsonEncode({
          'src': src,
          'headers': headers,
          'audio': audio,
          'time': taken.millisecondsSinceEpoch,
          'duration': duration,
          'lang': language,
        }),
      );
    } catch (_) {
      /* A locked keychain never falls back to plaintext. */
    }
  }

  static Future<void> forget(String id) async {
    if (id.isEmpty) return;
    try {
      await _secure.delete(key: _key(id));
    } catch (_) {}
  }

  static Future<AudioSource?> read(String id) async {
    try {
      final raw = await _secure.read(key: _key(id));
      if (raw == null) return null;
      final j = jsonDecode(raw) as Map;
      return AudioSource(
        j['src'],
        Map<String, String>.from(j['headers']),
        audio: j['audio'] ?? '',
        taken: DateTime.fromMillisecondsSinceEpoch(j['time']),
        duration: (j['duration'] as num?)?.toDouble() ?? 0,
        language: j['lang'] ?? '',
      );
    } catch (_) {
      return null;
    }
  }

  Future<LinkState> probe() async {
    try {
      final r = await Net.fetch(
        Uri.parse(url),
        {...outgoing, 'Range': 'bytes=0-1023'},
        maxBytes: 256 * 1024,
        timeout: const Duration(seconds: 4),
      ).timeout(const Duration(seconds: 6));
      if ([401, 403, 404, 410].contains(r.status)) return LinkState.expired;
      if (r.status != 200 && r.status != 206) return LinkState.unknown;
      final head = latin1
          .decode(r.bytes.take(1024).toList())
          .trimLeft()
          .toLowerCase();
      final type = r.headers['content-type'] ?? '';
      if (head.startsWith('<') || type.contains('text/html') || head.isEmpty) {
        return LinkState.expired;
      }
      if (head.contains('#extm3u') ||
          head.contains('ftyp') ||
          head.startsWith('id3') ||
          head.startsWith('riff') ||
          type.startsWith('audio/') ||
          type.startsWith('video/') ||
          r.bytes.first == 0x47 ||
          r.bytes.first == 0xff) {
        return LinkState.live;
      }
      return LinkState.unknown;
    } catch (_) {
      return LinkState.unknown;
    }
  }

  static Future<AudioSource?> usable(
    String id, {
    String language = '',
    double duration = 0,
  }) async {
    final saved = await read(id);
    if (saved == null ||
        duration > 0 &&
            saved.duration > 0 &&
            (duration - saved.duration).abs() > 5) {
      return null;
    }
    if (saved.audio.isNotEmpty &&
        (language.isEmpty || saved.language == language) &&
        await saved.probe() == LinkState.live) {
      return saved;
    }
    final original = AudioSource(
      saved.src,
      saved.headers,
      taken: saved.taken,
      duration: saved.duration,
    );
    return await original.probe() == LinkState.live ? original : null;
  }
}
