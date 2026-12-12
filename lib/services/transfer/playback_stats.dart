import 'package:flutter/foundation.dart';

import '../app_log.dart';
import '../cloud/media_probe.dart';

class PlaybackStats extends ChangeNotifier {
  PlaybackStats(this.source);

  String source;
  final clock = Stopwatch()..start();
  int? initializedMs, firstPlaybackMs, seekMs, status;
  String error = '';
  final relayProblem = ValueNotifier<String>('');
  MediaInfo? info;
  int? fileBytes;
  bool? remoteFaststart;
  String contentType = '';
  int get averageBitrate {
    final details = info;
    if (details == null) return 0;
    if (details.bitrate > 0) return details.bitrate;
    return details.duration > 0
        ? (((fileBytes ?? 0) * 8) / details.duration).round()
        : 0;
  }

  int bufferingCount = 0;
  int _bufferingMs = 0;
  int? _bufferStart;
  double bytesPerSecond = 0;
  int? relayFirstByteMs;
  int transferredBytes = 0;
  int get bufferingMs =>
      _bufferingMs +
      (_bufferStart == null ? 0 : clock.elapsedMilliseconds - _bufferStart!);

  void initialized() {
    initializedMs = clock.elapsedMilliseconds;
    AppLog.i('stream', '$source initialized ${initializedMs}ms');
  }

  void startedPlaying() {
    if (firstPlaybackMs != null) return;
    firstPlaybackMs = clock.elapsedMilliseconds;
    AppLog.i('stream', '$source vị trí bắt đầu tiến ${firstPlaybackMs}ms');
  }

  void buffering(bool buffering) {
    final now = clock.elapsedMilliseconds;
    if (buffering && _bufferStart == null) {
      _bufferStart = now;
      bufferingCount++;
      AppLog.i('stream', '$source bắt đầu đệm #$bufferingCount');
    } else if (!buffering && _bufferStart != null) {
      _bufferingMs += now - _bufferStart!;
      _bufferStart = null;
      AppLog.i('stream', '$source tổng đệm ${_bufferingMs}ms');
    }
  }

  void seekFinished(Stopwatch seek, {required bool playing}) {
    seekMs = seek.elapsedMilliseconds;
    AppLog.i(
      'stream',
      '$source tua ${seekMs}ms · ${playing ? 'phát tiếp' : 'đã tới vị trí'}',
    );
  }

  void failed(String message) {
    error = AppLog.sanitize(message);
    AppLog.e('stream', '$source $error');
  }

  void relayStatus(int code, {String? failure}) {
    status = code;
    if (code >= 400) error = failure ?? 'HTTP $code';
    if (failure != null) relayProblem.value = failure;
    notifyListeners();
  }

  void relayTransfer({
    required double bytesPerSecond,
    required int bytes,
    required int? firstByteMs,
  }) {
    this.bytesPerSecond = bytesPerSecond;
    transferredBytes = bytes;
    relayFirstByteMs = firstByteMs;
    notifyListeners();
  }

  void media({MediaInfo? info, int? bytes, bool? faststart, String? type}) {
    this.info = info ?? this.info;
    fileBytes = bytes ?? fileBytes;
    remoteFaststart = faststart ?? remoteFaststart;
    contentType = type ?? contentType;
    final details = this.info;
    AppLog.i(
      'stream',
      '$source · ${fileBytes ?? '-'} B · '
          'moov đầu ${remoteFaststart ?? details?.faststart ?? '-'} '
          '· ${contentType.isEmpty ? '-' : contentType} '
          '· codec ${details?.codec ?? '-'} · bitrate $averageBitrate bps',
    );
    notifyListeners();
  }
}
