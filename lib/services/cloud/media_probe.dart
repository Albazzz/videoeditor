import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:ffmpeg_kit_flutter_new/ffprobe_kit.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../app_log.dart';
import '../audio_feed.dart' show runFfmpeg;

bool get _hasFfmpegKit => Platform.isIOS || Platform.isAndroid;

/// Length and picture size of a video.
class MediaInfo {
  const MediaInfo({this.duration = 0, this.width = 0, this.height = 0});
  final double duration;
  final int width, height;

  String get resolution => width > 0 && height > 0 ? '$width×$height' : '';

  Map<String, Object?> toJson() => {
    'duration': duration,
    'width': width,
    'height': height,
  };

  static MediaInfo fromJson(Map<String, Object?> j) => MediaInfo(
    duration: (j['duration'] as num?)?.toDouble() ?? 0,
    width: (j['width'] as num?)?.toInt() ?? 0,
    height: (j['height'] as num?)?.toInt() ?? 0,
  );
}

/// Whether the MP4's index (moov) comes before its data (mdat), so a
/// player can start after reading only the beginning. Null when it cannot
/// tell (not an MP4/MOV).
Future<bool?> moovFirst(File file) async {
  RandomAccessFile? raf;
  try {
    raf = await file.open();
    final length = await raf.length();
    var pos = 0;
    for (var i = 0; i < 64 && pos + 8 <= length; i++) {
      await raf.setPosition(pos);
      final head = await raf.read(16);
      if (head.length < 8) return null;
      final view = ByteData.sublistView(Uint8List.fromList(head));
      var size = view.getUint32(0);
      final type = String.fromCharCodes(head.sublist(4, 8));
      if (type == 'moov') return true;
      if (type == 'mdat') return false;
      if (size == 1) {
        if (head.length < 16) return null;
        size = view.getUint64(8);
      } else if (size == 0) {
        return null;
      }
      if (size < 8) return null;
      pos += size;
    }
    return null;
  } catch (_) {
    return null;
  } finally {
    await raf?.close();
  }
}

/// Reads video details and makes thumbnails: ffmpeg-kit on the phone,
/// ffprobe/ffmpeg on the computer's PATH (skipped when missing).
class MediaProbe {
  static Future<MediaInfo?> info(String path) async {
    try {
      if (_hasFfmpegKit) {
        final session = await FFprobeKit.getMediaInformation(path);
        final info = session.getMediaInformation();
        if (info == null) return null;
        var w = 0, h = 0;
        for (final s in info.getStreams()) {
          if (s.getType() == 'video' && (s.getWidth() ?? 0) > 0) {
            w = s.getWidth()!;
            h = s.getHeight() ?? 0;
            break;
          }
        }
        return MediaInfo(
          duration: double.tryParse(info.getDuration() ?? '') ?? 0,
          width: w,
          height: h,
        );
      }
      final r = await Process.run('ffprobe', [
        '-v',
        'error',
        '-print_format',
        'json',
        '-show_format',
        '-show_streams',
        path,
      ]);
      if (r.exitCode != 0) return null;
      final j = jsonDecode('${r.stdout}') as Map<String, Object?>;
      var w = 0, h = 0;
      for (final s in (j['streams'] as List? ?? const [])) {
        if (s is Map && s['codec_type'] == 'video') {
          w = (s['width'] as num?)?.toInt() ?? 0;
          h = (s['height'] as num?)?.toInt() ?? 0;
          if (w > 0) break;
        }
      }
      final format = j['format'] as Map? ?? const {};
      return MediaInfo(
        duration: double.tryParse('${format['duration'] ?? ''}') ?? 0,
        width: w,
        height: h,
      );
    } catch (e) {
      AppLog.i('video', 'Không đọc được thông tin video: $e');
      return null;
    }
  }

  /// A small JPEG from a few seconds in. False when it could not be made.
  static Future<bool> thumbnail(
    String path,
    String out, {
    double duration = 0,
  }) async {
    final at = duration > 20 ? 8.0 : (duration > 2 ? duration / 3 : 0.0);
    try {
      final error = await runFfmpeg([
        '-y',
        '-ss',
        at.toStringAsFixed(1),
        '-i',
        path,
        '-frames:v',
        '1',
        '-vf',
        'scale=320:-2',
        '-q:v',
        '6',
        out,
      ]);
      return error == null && await File(out).exists();
    } catch (_) {
      return false;
    }
  }

  /// A copy with the index moved to the front (no re-encoding).
  static Future<bool> faststart(String path, String out) async {
    try {
      final error = await runFfmpeg([
        '-y',
        '-i',
        path,
        '-map',
        '0',
        '-c',
        'copy',
        '-movflags',
        '+faststart',
        out,
      ]);
      return error == null && await File(out).exists();
    } catch (_) {
      return false;
    }
  }
}

/// Details and thumbnails of the videos on this device, kept so the list
/// does not probe every file each time. Keyed by size and date, so it
/// follows a file into and out of the vault and through a rename.
class LocalMediaCache {
  static Directory? _dir;
  static final _info = <String, Future<MediaInfo?>>{};
  static final _thumbs = <String, Future<File?>>{};

  static Future<Directory> dir() async {
    if (_dir != null) return _dir!;
    final base = await getApplicationSupportDirectory();
    final d = Directory(p.join(base.path, 'media_info'));
    await d.create(recursive: true);
    return _dir = d;
  }

  static String _key(File f) {
    final s = f.statSync();
    return sha1
        .convert(utf8.encode('${s.size}|${s.modified.millisecondsSinceEpoch}'))
        .toString()
        .substring(0, 20);
  }

  static Future<MediaInfo?> info(File file) {
    final key = _key(file);
    return _info[key] ??= () async {
      final d = await dir();
      final cached = File(p.join(d.path, '$key.json'));
      try {
        if (await cached.exists()) {
          return MediaInfo.fromJson(
            jsonDecode(await cached.readAsString()) as Map<String, Object?>,
          );
        }
      } catch (_) {}
      final info = await MediaProbe.info(file.path);
      if (info != null) {
        await cached.writeAsString(jsonEncode(info.toJson()));
      }
      return info;
    }();
  }

  static Future<File?> thumbnail(File file) {
    final key = _key(file);
    return _thumbs[key] ??= () async {
      final d = await dir();
      final out = File(p.join(d.path, '$key.jpg'));
      if (await out.exists()) return out;
      final info = await LocalMediaCache.info(file);
      final ok = await MediaProbe.thumbnail(
        file.path,
        out.path,
        duration: info?.duration ?? 0,
      );
      return ok ? out : null;
    }();
  }

  static Future<int> size() async {
    var total = 0;
    try {
      await for (final e in (await dir()).list()) {
        if (e is File) total += await e.length();
      }
    } catch (_) {}
    return total;
  }

  static Future<void> clear() async {
    _info.clear();
    _thumbs.clear();
    try {
      final d = await dir();
      if (await d.exists()) await d.delete(recursive: true);
      _dir = null;
    } catch (_) {}
  }
}

/// True when the phone is on Wi-Fi (or wired), not mobile data. On
/// computers always true.
Future<bool> onWifi() async {
  if (!Platform.isIOS && !Platform.isAndroid) return true;
  try {
    for (final ni in await NetworkInterface.list(
      type: InternetAddressType.IPv4,
    )) {
      final n = ni.name.toLowerCase();
      final wifi = Platform.isIOS ? n == 'en0' : n.startsWith('wlan');
      if (wifi && ni.addresses.any((a) => !a.isLinkLocal && !a.isLoopback)) {
        return true;
      }
    }
  } catch (_) {}
  return false;
}

String contentTypeFor(String path) => switch (p.extension(path).toLowerCase()) {
  '.mp4' || '.m4v' => 'video/mp4',
  '.mov' => 'video/quicktime',
  '.mkv' => 'video/x-matroska',
  '.webm' => 'video/webm',
  '.avi' => 'video/x-msvideo',
  '.ts' => 'video/mp2t',
  '.jpg' || '.jpeg' => 'image/jpeg',
  '.json' => 'application/json',
  _ => 'application/octet-stream',
};
