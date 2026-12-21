import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:ffmpeg_kit_flutter_new/ffmpeg_kit.dart';
import 'package:ffmpeg_kit_flutter_new/ffprobe_kit.dart';
import 'package:ffmpeg_kit_flutter_new/return_code.dart';

import 'app_log.dart';
import 'crash_trail.dart';

bool get _hasFfmpegKit => Platform.isIOS || Platform.isAndroid;

/// Seconds of audio per chunk file.
const int kChunkSeconds = 10;

/// Where the audio is cut, in seconds from where it starts. The first
/// chunks are short so the first line shows within a few seconds of
/// pressing CC; after that [kChunkSeconds] each, for up to [hours].
String segmentTimes({int hours = 8}) {
  final points = <int>[3, 8];
  for (var t = 8 + kChunkSeconds; t <= hours * 3600; t += kChunkSeconds) {
    points.add(t);
  }
  return points.join(',');
}

String chunkName(int index) => 'c_${index.toString().padLeft(5, '0')}.wav';

/// Decodes the audio of a video file or stream URL into small 16 kHz mono
/// WAV chunks, as fast as the source allows.
class AudioFeed {
  bool done = false;
  String? error;

  int? _sessionId;
  int? _probeSessionId;
  Process? _process;
  bool _stopped = false;
  final _closed = Completer<void>();

  /// Returns true when the audio stream has 3+ channels with a Front Center
  /// (`FC`) channel (e.g. 5.1, 7.1, 3.0), where dialogue sits cleanly in `FC`.
  static bool hasCenterChannel({int? channels, String? channelLayout}) {
    if (channels != null && channels < 3) return false;
    final layout = (channelLayout ?? '').trim().toLowerCase();
    if (layout.isEmpty) return false;
    return RegExp(r'^(?:[3-7]\.[01]|.*\bfc\b)').hasMatch(layout);
  }

  /// Audio filter chain for ASR extraction.
  ///
  /// For 5.1/surround streams with a dedicated Front Center (`FC`) channel,
  /// extracts `FC` directly instead of downmixing music/effects from all
  /// channels. Always aligns timestamps with `aresample=async=1:first_pts=0`.
  static String audioFilter({bool centerChannel = false}) => centerChannel
      ? 'pan=mono|c0=FC,aresample=async=1:first_pts=0'
      : 'aresample=async=1:first_pts=0';

  static List<String> _sourceInputArgs({
    required String input,
    Map<String, String> headers = const {},
    bool hls = false,
    bool probe = false,
  }) {
    final isUrl = input.startsWith('http');
    final other = headers.entries
        .where((e) => e.key != 'User-Agent')
        .map((e) => '${e.key}: ${e.value}\r\n')
        .join();
    return <String>[
      if (isUrl && headers['User-Agent'] != null) ...[
        '-user_agent',
        headers['User-Agent']!,
      ],
      if (isUrl && other.isNotEmpty) ...['-headers', other],
      if (isUrl && !probe) ...[
        // Ride out short network drops instead of ending early, and give
        // up on a dead connection after 20 s instead of hanging for ever.
        '-reconnect', '1',
        '-reconnect_streamed', '1',
        '-reconnect_on_network_error', '1',
        '-reconnect_delay_max', '8',
      ],
      if (isUrl) ...[
        // Through the relay a piece arrives whole, after the relay has
        // fetched it (and gives up itself on a dead server): wait longer.
        '-rw_timeout',
        probe
            ? '8000000'
            : (Uri.tryParse(input)?.host == '127.0.0.1'
                  ? '150000000'
                  : '20000000'),
      ],
      if (hls) ...[
        // Pieces hosted as pictures, without a video extension.
        '-allowed_segment_extensions', 'ALL',
        '-extension_picky', '0',
      ],
    ];
  }

  /// Builds `ffprobe` arguments to inspect the first audio stream's channel
  /// layout before decoding.
  static List<String> buildProbeArgs({
    required String input,
    Map<String, String> headers = const {},
    bool hls = false,
  }) => <String>[
    '-v',
    'error',
    ..._sourceInputArgs(input: input, headers: headers, hls: hls, probe: true),
    '-select_streams',
    'a:0',
    '-show_entries',
    'stream=channels,channel_layout',
    '-of',
    'json',
    '-i',
    input,
  ];

  /// Builds `ffmpeg` arguments to extract 16 kHz mono WAV chunks.
  static List<String> buildFfmpegArgs({
    required String input,
    required String outDir,
    Map<String, String> headers = const {},
    double startSec = 0,
    double? lengthSec,
    bool hls = false,
    bool centerChannel = false,
  }) => <String>[
    '-y',
    '-loglevel',
    'error',
    ..._sourceInputArgs(input: input, headers: headers, hls: hls),
    if (startSec > 0) ...['-ss', startSec.toStringAsFixed(3)],
    '-i',
    input,
    if (lengthSec != null) ...['-t', lengthSec.toStringAsFixed(3)],
    '-vn',
    '-sn',
    '-dn',
    '-map',
    '0:a:0',
    // Keep audio aligned with video timeline origin even when audio starts
    // later than video or HLS PTS jumps mid-stream.
    '-af',
    audioFilter(centerChannel: centerChannel),
    '-ac',
    '1',
    '-ar',
    '16000',
    '-c:a',
    'pcm_s16le',
    '-f',
    'segment',
    '-segment_times',
    segmentTimes(),
    '-segment_format',
    'wav',
    '-reset_timestamps',
    '1',
    '$outDir${Platform.pathSeparator}c_%05d.wav',
  ];

  static ({int? channels, String? layout}) _parseProbeOutput(String raw) {
    final decoded = jsonDecode(raw);
    if (decoded is! Map) return (channels: null, layout: null);
    final streams = decoded['streams'];
    if (streams is! List || streams.isEmpty || streams.first is! Map) {
      return (channels: null, layout: null);
    }
    final s = streams.first as Map;
    final ch = s['channels'];
    final channels = ch is num ? ch.toInt() : int.tryParse('${ch ?? ''}');
    final layout = s['channel_layout']?.toString();
    return (channels: channels, layout: layout);
  }

  Future<bool> _probeCenterChannel({
    required String input,
    Map<String, String> headers = const {},
    bool hls = false,
  }) async {
    final probeArgs = buildProbeArgs(input: input, headers: headers, hls: hls);
    try {
      String? output;
      if (_hasFfmpegKit) {
        final done = Completer<String?>();
        final session = await FFprobeKit.executeWithArgumentsAsync(
          probeArgs,
          (s) async {
            if (done.isCompleted) return;
            final rc = await s.getReturnCode();
            done.complete(
              ReturnCode.isSuccess(rc) ? await s.getOutput() : null,
            );
          },
        );
        _probeSessionId = session.getSessionId();
        if (_stopped) {
          await FFmpegKit.cancel(_probeSessionId!);
          return false;
        }
        output = await done.future.timeout(
          const Duration(seconds: 8),
          onTimeout: () {
            final sid = _probeSessionId;
            if (sid != null) unawaited(FFmpegKit.cancel(sid));
            return null;
          },
        );
        _probeSessionId = null;
      } else {
        final proc = await Process.start('ffprobe', probeArgs);
        try {
          final stdoutFuture = utf8.decodeStream(proc.stdout);
          final code = await proc.exitCode.timeout(
            const Duration(seconds: 8),
            onTimeout: () {
              proc.kill();
              return -1;
            },
          );
          if (code == 0) output = await stdoutFuture;
        } finally {
          proc.kill();
        }
      }
      if (_stopped || output == null || output.trim().isEmpty) return false;
      final parsed = _parseProbeOutput(output);
      final useCenter = hasCenterChannel(
        channels: parsed.channels,
        channelLayout: parsed.layout,
      );
      if (useCenter) {
        AppLog.i(
          'ffmpeg',
          'Âm thanh ${parsed.layout} (${parsed.channels} kênh): chỉ lấy kênh giữa (FC)',
        );
      }
      return useCenter;
    } catch (_) {
      return false;
    }
  }

  Future<void> start({
    required String input,
    required String outDir,
    Map<String, String> headers = const {},
    double startSec = 0,

    /// Seconds of audio to take; null for everything to the end.
    double? lengthSec,

    /// The input is an HLS playlist (options below exist only for HLS).
    bool hls = false,
  }) async {
    if (_stopped) return;
    final centerChannel = await _probeCenterChannel(
      input: input,
      headers: headers,
      hls: hls,
    );
    if (_stopped) return;
    final args = buildFfmpegArgs(
      input: input,
      outDir: outDir,
      headers: headers,
      startSec: startSec,
      lengthSec: lengthSec,
      hls: hls,
      centerChannel: centerChannel,
    );

    if (_hasFfmpegKit) {
      final session = await CrashTrail.guard(
        'Khởi động ffmpeg để lấy âm thanh',
        () => FFmpegKit.executeWithArgumentsAsync(args, (s) async {
          if (!_closed.isCompleted) _closed.complete();
          if (_stopped) return;
          final rc = await s.getReturnCode();
          AppLog.i('ffmpeg', 'Lấy âm thanh kết thúc, mã $rc');
          if (!ReturnCode.isSuccess(rc)) {
            final logs = await s.getAllLogsAsString();
            error = (logs ?? '').trim().isEmpty
                ? 'ffmpeg lỗi $rc'
                : logs!.trim();
          }
          done = true;
        }),
      );
      _sessionId = session.getSessionId();
      if (_stopped) await FFmpegKit.cancel(_sessionId!);
    } else {
      // Desktop (development only): use the ffmpeg on PATH.
      final p = await Process.start('ffmpeg', ['-nostdin', ...args]);
      _process = p;
      if (_stopped) p.kill();
      final err = StringBuffer();
      p.stdout.drain<void>();
      p.stderr.transform(const SystemEncoding().decoder).listen(err.write);
      unawaited(
        p.exitCode.then((code) {
          if (!_closed.isCompleted) _closed.complete();
          if (_stopped) return;
          if (code != 0) error = err.toString().trim();
          done = true;
        }),
      );
    }
  }

  Future<void> stop() async {
    _stopped = true;
    done = true;
    final probeId = _probeSessionId;
    if (probeId != null) await FFmpegKit.cancel(probeId);
    final id = _sessionId;
    if (id != null) await FFmpegKit.cancel(id);
    _process?.kill();
    if (id != null || _process != null) {
      // ffmpeg waiting on a slow server may take a while to notice; the
      // run is over either way.
      await _closed.future.timeout(
        const Duration(seconds: 10),
        onTimeout: () =>
            AppLog.i('ffmpeg', 'ffmpeg chưa thoát sau 10 giây (đang chờ mạng)'),
      );
    }
  }
}

/// Result of a one-shot ffmpeg run (used for exporting edited videos).
Future<String?> runFfmpeg(
  List<String> args, {
  void Function(double seconds)? onTime,
}) async {
  if (_hasFfmpegKit) {
    final completer = Completer<String?>();
    await FFmpegKit.executeWithArgumentsAsync(
      args,
      (s) async {
        final rc = await s.getReturnCode();
        if (ReturnCode.isSuccess(rc)) {
          completer.complete(null);
        } else {
          final logs = (await s.getAllLogsAsString() ?? '').trim();
          AppLog.e(
            'xuất video',
            logs.length > 1500 ? logs.substring(logs.length - 1500) : logs,
          );
          final tail = logs.length > 600
              ? logs.substring(logs.length - 600)
              : logs;
          completer.complete(tail.isEmpty ? 'ffmpeg lỗi $rc' : tail);
        }
      },
      null,
      (stats) => onTime?.call(stats.getTime() / 1000),
    );
    return completer.future;
  }
  final r = await Process.run('ffmpeg', ['-nostdin', ...args]);
  return r.exitCode == 0 ? null : '${r.stderr}'.trim();
}
