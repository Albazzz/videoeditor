import 'package:flutter/foundation.dart';

import '../app_log.dart';

class PlaybackStats extends ChangeNotifier {
  PlaybackStats(this.source);

  String source;
  final clock = Stopwatch()..start();
  int? initializedMs, firstPlaybackMs, seekMs, status;
  String error = '';
  int bufferingCount = 0;
  int _bufferingMs = 0;
  int? _bufferStart;
  double bytesPerSecond = 0;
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

  void relayStatus(int code) {
    status = code;
    if (code >= 400) error = 'HTTP $code';
    notifyListeners();
  }

  void relaySpeed(double bytesPerSecond) {
    this.bytesPerSecond = bytesPerSecond;
    notifyListeners();
  }
}
