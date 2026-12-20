import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import '../app_log.dart';
import '../audio_feed.dart' show runFfmpeg;
import 'media_probe.dart';

enum UploadMode {
  original('Gốc', 'Giữ nguyên file'),
  faststart('Phát nhanh', 'Đưa chỉ mục lên đầu để mở nhanh hơn'),
  balanced('Cân bằng', 'Nén H.264, tối đa 1080p'),
  small('Tiết kiệm', 'Nén H.264 mạnh hơn, tối đa 720p');

  const UploadMode(this.label, this.description);
  final String label, description;
  bool get compresses => this == balanced || this == small;

  static UploadMode fromName(Object? name) =>
      values.where((m) => m.name == name).firstOrNull ?? faststart;
}

Future<bool> hasTemporarySpace(Directory dir, int bytes) async {
  try {
    final free = await const MethodChannel(
      'vsub/storage',
    ).invokeMethod<int>('available', dir.path);
    return free != null && free >= bytes;
  } catch (_) {
    return false;
  }
}

class MediaOptimization {
  static String _formatFactor(double speed) =>
      speed == speed.roundToDouble() ? '${speed.round()}' : '$speed';

  static String atempoFilter(double speed) {
    final safe = speed <= 0 ? 1.0 : speed;
    String fmt(double v) => v == v.roundToDouble() ? v.toStringAsFixed(1) : '$v';
    if (safe <= 2.0) return 'atempo=${fmt(safe)}';
    final filters = <String>[];
    var rem = safe;
    while (rem > 2.0) {
      filters.add('atempo=2.0');
      rem /= 2.0;
    }
    filters.add('atempo=${fmt(rem)}');
    return filters.join(',');
  }

  static List<String> encodeArguments(
    String input,
    String output,
    MediaInfo info,
    UploadMode mode,
    String encoder, {
    double speed = 1.0,
  }) {
    final effectiveSpeed = speed > 1.0 ? speed : 1.0;
    final small = mode == UploadMode.small;
    final fps = info.fps > 0 ? info.fps : 30.0;
    final target =
        ((info.videoBitrate > 0 ? info.videoBitrate : info.bitrate) *
                (small ? .42 : .68))
            .round();
    final bitrate = target.clamp(1, small ? 1600000 : 4200000);
    final width = small ? 1280 : 1920;
    final height = small ? 720 : 1080;
    final scale =
        'scale=w=min(iw\\,$width):h=min(ih\\,$height):'
        'force_original_aspect_ratio=decrease:force_divisible_by=2';
    final vf = effectiveSpeed > 1.0
        ? 'setpts=PTS/${_formatFactor(effectiveSpeed)},$scale'
        : scale;
    return [
      '-y',
      '-i',
      input,
      '-map',
      '0:v:0',
      '-map',
      '0:a:0?',
      '-vf',
      vf,
      '-pix_fmt',
      'yuv420p',
      '-c:v',
      encoder,
      '-b:v',
      '$bitrate',
      '-maxrate',
      '$bitrate',
      '-bufsize',
      '${bitrate * 2}',
      '-g',
      '${(fps * 2).round().clamp(1, 2147483647)}',
      '-force_key_frames',
      'expr:gte(t,n_forced*2)',
      if (encoder == 'libx264') ...[
        '-preset',
        'fast',
        '-keyint_min',
        '${fps.round().clamp(1, 2147483647)}',
        '-sc_threshold',
        '0',
      ],
      if (effectiveSpeed > 1.0) ...['-af', atempoFilter(effectiveSpeed)],
      '-c:a',
      'aac',
      '-b:a',
      small ? '64k' : '96k',
      '-movflags',
      '+faststart',
      output,
    ];
  }

  static bool matchesDuration(
    MediaInfo before,
    MediaInfo after, {
    double speed = 1.0,
  }) {
    final factor = speed > 0 ? speed : 1.0;
    return before.duration > 0 &&
        after.duration > 0 &&
        (before.duration / factor - after.duration).abs() <= .5;
  }

  /// Returns a verified optimized copy. The caller owns [output].
  static Future<MediaInfo?> prepare(
    File input,
    File output,
    UploadMode mode, {
    required MediaInfo info,
    double speed = 1.0,
    bool Function()? cancelled,
    bool checkKeyframes = false,
  }) async {
    final effectiveSpeed = speed > 1.0 ? speed : 1.0;
    final effectiveMode = effectiveSpeed > 1.0 && !mode.compresses
        ? UploadMode.balanced
        : mode;
    if (effectiveMode == UploadMode.original && effectiveSpeed == 1.0) {
      return null;
    }
    if (!effectiveMode.compresses) {
      if (!{
            '.mp4',
            '.m4v',
            '.mov',
          }.contains(p.extension(input.path).toLowerCase()) ||
          await moovFirst(input) != false) {
        return null;
      }
    } else if (info.bitrate <= 0 &&
        info.videoBitrate <= 0 &&
        effectiveSpeed == 1.0) {
      return null;
    }
    final inputSize = await input.length();
    if (cancelled?.call() == true ||
        !await hasTemporarySpace(output.parent, inputSize + 16 * 1024 * 1024)) {
      AppLog.i('cloud', 'Bỏ qua tối ưu vì không đủ chỗ tạm hoặc đã dừng');
      return null;
    }
    var keep = false;
    try {
      if (effectiveMode.compresses) {
        final encoders = [
          if (Platform.isIOS) 'h264_videotoolbox',
          if (Platform.isWindows) ...['h264_nvenc', 'h264_qsv', 'h264_amf'],
          'libx264',
        ];
        for (final encoder in encoders) {
          if (cancelled?.call() == true) return null;
          try {
            final error = await runFfmpeg(
              encodeArguments(
                input.path,
                output.path,
                info,
                effectiveMode,
                encoder,
                speed: effectiveSpeed,
              ),
            );
            final after = error == null && await output.exists()
                ? await _verified(
                    output,
                    info,
                    checkKeyframes,
                    cancelled,
                    speed: effectiveSpeed,
                  )
                : null;
            if (after != null &&
                (effectiveSpeed > 1.0 ||
                    (await output.length() < inputSize &&
                        (info.videoBitrate <= 0 ||
                            after.videoBitrate <= info.videoBitrate) &&
                        (info.bitrate <= 0 ||
                            after.bitrate <= info.bitrate)))) {
              AppLog.i(
                'cloud',
                'Nén H.264 bằng $encoder${effectiveSpeed > 1.0 ? ' (x${_formatFactor(effectiveSpeed)})' : ''}',
              );
              keep = true;
              return after;
            }
          } catch (_) {}
          if (await output.exists()) await output.delete();
        }
        return null;
      }
      if (!await MediaProbe.faststart(input.path, output.path)) {
        return null;
      }
      final after = await _verified(
        output,
        info,
        checkKeyframes,
        cancelled,
        speed: effectiveSpeed,
      );
      keep = after != null;
      return after;
    } finally {
      if (!keep && await output.exists()) await output.delete();
    }
  }

  static Future<MediaInfo?> _verified(
    File output,
    MediaInfo before,
    bool checkKeyframes,
    bool Function()? cancelled, {
    double speed = 1.0,
  }) async {
    if (cancelled?.call() == true || await moovFirst(output) != true) {
      return null;
    }
    final after = await MediaProbe.info(output.path, keyframes: checkKeyframes);
    if (after == null ||
        !matchesDuration(before, after, speed: speed) ||
        after.width <= 0 ||
        after.height <= 0 ||
        cancelled?.call() == true) {
      return null;
    }
    return after;
  }
}
