import 'dart:async';

import 'audio_availability.dart';

import 'audio_feed.dart';
import 'retained_audio.dart';
import 'video_pipeline.dart';

enum DownloadIssue { network, expired, slow, other }

class ExpiredAudioException extends StateError {
  ExpiredAudioException([
    super.message = 'Link phim đã hết hạn: mở lại trang để làm tiếp',
  ]);
}

DownloadIssue downloadIssue(String raw) {
  final s = raw.toLowerCase();
  if (RegExp(
    r'401|403|404|410|invalid data|text/html|<html|hết hạn',
  ).hasMatch(s)) {
    return DownloadIssue.expired;
  }
  if (RegExp(r'429|503|chậm|chưa tải đủ').hasMatch(s)) {
    return DownloadIssue.slow;
  }
  if (RegExp(
    r'timeout|60 giây|socket|connection|network|resolve host|failed host|timed out|502|504|i/o error|content size below|broken pipe|end of file|reset by peer|kết thúc sớm',
  ).hasMatch(s)) {
    return DownloadIssue.network;
  }
  return DownloadIssue.other;
}

/// Owns the single download slot until one video's entire audio is verified.
/// Recognition, seeks and recognizer preemption never own this writer.
class FullAudioDownload {
  FullAudioDownload({
    required this.videoId,
    required this.store,
    required this.archive,
    required this.duration,
    required this.source,
    required this.headers,
    required this.hls,
    required this.createFeed,
    required this.nextGeneration,
    required this.onProgress,
    required this.onStatus,
    this.onRetry,
    this.hidden = false,
    this.retryDelay,
    this.onChunks,
    this.isExpired,
    this.proxyError,
  });

  final String videoId;
  final RetainedAudioStore store;
  final AudioArchive archive;
  final double Function() duration;
  final Future<String> Function() source;
  final Map<String, String> Function() headers;
  final bool Function() hls;
  final AudioFeed Function() createFeed;
  final int Function() nextGeneration;
  final void Function(AudioAvailability) onProgress;
  final void Function(String) onStatus;
  final void Function(String)? onRetry;
  final bool hidden;
  final Duration? retryDelay;
  final void Function(List<RetainedAudioChunk>)? onChunks;
  final bool Function()? isExpired;
  final String Function()? proxyError;
  final _cancelled = Completer<void>();
  AudioFeed? _feed;
  Future<RetainedAudioLease?>? _task;
  bool get cancelled => _cancelled.isCompleted;
  bool get downloading => _feed != null && !_feed!.done;
  bool connecting = false;

  Future<RetainedAudioLease?> run() => _task ??= _run();

  void cancel() {
    if (cancelled) return;
    _cancelled.complete();
  }

  Future<void> close() async {
    cancel();
    try {
      await _task;
    } catch (_) {
      // The session reports failures; closing only waits for the writer.
    }
  }

  final _finalized = <String, double>{};
  Future<AudioAvailability> _inspect() async {
    final lease = await store.acquire(
      videoId,
      includeHidden: hidden,
      finalized: downloading ? _finalized : null,
    );
    try {
      final available =
          lease?.availability(duration: duration()) ??
          AudioAvailability(duration: duration());
      onProgress(available);
      // The archive keeps these finalized files alive through writer shutdown.
      if (downloading &&
          !cancelled &&
          !available.complete &&
          available.seconds >= 8 &&
          lease != null) {
        onChunks?.call(lease.chunks);
      }
      return available;
    } finally {
      await lease?.close();
    }
  }

  Future<void> _wait(Duration delay) =>
      Future.any([Future<void>.delayed(delay), _cancelled.future]);

  static double _missingInRange(AudioAvailability audio, double start, double end) {
    if (end <= start) return 0;
    var covered = 0.0;
    for (final r in audio.ranges) {
      final a = r.$1 > start ? r.$1 : start;
      final b = r.$2 < end ? r.$2 : end;
      if (b > a) covered += b - a;
    }
    return (end - start) - covered;
  }

  static (double, double?)? _nextGap(AudioAvailability audio) {
    if (audio.complete) return null;
    var at = 0.0;
    for (final range in audio.ranges) {
      if (audio.total > 0 && at >= audio.total - .001) return null;
      if (range.$1 > at + .001) {
        return (
          at,
          audio.total > 0 && audio.total < range.$1 ? audio.total : range.$1,
        );
      }
      if (range.$2 > at) at = range.$2;
    }
    return (at, audio.total > 0 ? audio.total : null);
  }

  Future<RetainedAudioLease?> _run() async {
    var audio = await _inspect();
    if (cancelled) return null;
    if (audio.complete) return store.acquire(videoId, includeHidden: hidden);
    onStatus('Đang chờ lượt tải trọn âm thanh của video');
    var release = await VideoPipeline.extraction.acquire(
      videoId,
      cancelled: _cancelled.future,
    );
    try {
      var failures = 0;
      Duration delay = Duration.zero;
      while (!cancelled) {
        audio = await _inspect();
        if (audio.complete) {
          return store.acquire(videoId, includeHidden: hidden);
        }
        final gap = _nextGap(audio);
        if (gap == null) {
          throw StateError('Chưa xác nhận đủ âm thanh của video');
        }
        final before = audio.seconds;
        AudioFeed? feed;
        try {
          onStatus('Đang kết nối để tải đủ âm thanh');
          connecting = true;
          final input = await Future.any([
            source(),
            _cancelled.future.then<String>(
              (_) => throw StateError('Đã dừng tải âm thanh'),
            ),
          ]);
          connecting = false;
          if (cancelled) return null;
          final gen = nextGeneration();
          final directory = await archive.createRun(gen, gap.$1);
          if (cancelled) return null;
          feed = _feed = createFeed();
          onStatus('Đang tải âm thanh · nhận dạng khi có đoạn đầu');
          await feed.start(
            input: input,
            outDir: directory.path,
            headers: headers(),
            hls: hls(),
            startSec: gap.$1,
            lengthSec: gap.$2 == null ? null : gap.$2! - gap.$1,
          );
          var lastProgress = DateTime.now(), lastScan = DateTime(0);
          var seconds = before;
          while (!cancelled && !feed.done) {
            final now = DateTime.now();
            if (now.difference(lastScan) >= const Duration(seconds: 1)) {
              final current = await _inspect();
              lastScan = now;
              if (current.seconds > seconds + .01) {
                seconds = current.seconds;
                lastProgress = now;
              }
              if (now.difference(lastProgress) >= const Duration(seconds: 60)) {
                throw TimeoutException(
                  'Không tải thêm được âm thanh trong 60 giây',
                );
              }
            }
            await _wait(const Duration(milliseconds: 250));
          }
          if (cancelled) return null;
          if (isExpired?.call() == true) {
            throw ExpiredAudioException();
          }
          if (feed.error?.isNotEmpty == true) throw StateError(feed.error!);
          final pErr = proxyError?.call() ?? '';
          if (pErr.isNotEmpty) throw StateError(pErr);
          // Only a successful extraction aimed at the true tail proves EOF.
          if (audio.endOfAudio == null &&
              (gap.$2 == null ||
                  duration() > 0 && gap.$2! >= duration() - .001)) {
            await archive.recordRunEnd(gen, gap.$1, videoDuration: duration());
          }
          final after = await _inspect();
          final boundedGapDone =
              gap.$2 != null &&
              (duration() <= 0 || gap.$2! < duration() - 15) &&
              _missingInRange(after, gap.$1, gap.$2!) < 1.0;
          if (after.complete || boundedGapDone) {
            failures = 0;
          } else if (after.seconds <= before + .001) {
            throw StateError('Nguồn kết thúc nhưng chưa tải đủ âm thanh');
          } else {
            // Partial progress still leaves missing tail: back off instead of
            // restarting ffmpeg immediately in a loop.
            throw StateError('Nguồn kết thúc sớm khi chưa tải đủ âm thanh');
          }
        } on ExpiredAudioException {
          rethrow;
        } catch (e) {
          if (cancelled) return null;
          onRetry?.call('$e');
          // A source that keeps breaking off but does move on is working:
          // only failures in a row without anything new count.
          var gained = 0.0;
          try {
            gained = (await _inspect()).seconds - before;
          } catch (_) {}
          if (cancelled) return null;
          if (gained >= 30) failures = 0;
          final issue = downloadIssue('$e');
          final transient =
              issue == DownloadIssue.network || issue == DownloadIssue.slow;
          if (++failures > (transient ? 3 : 2)) rethrow;
          delay =
              retryDelay ??
              (transient
                  ? gained >= 30
                        ? const Duration(seconds: 5)
                        : Duration(minutes: const [1, 3, 10][failures - 1])
                  : Duration(seconds: failures * 2));
          final reason = switch (issue) {
            DownloadIssue.slow => 'Máy chủ chậm',
            DownloadIssue.network => 'Mạng bị gián đoạn',
            DownloadIssue.expired => 'Link hết hạn hoặc bị khoá theo IP',
            _ => 'Tải bị gián đoạn',
          };
          onStatus('$reason · thử lại sau ${delay.inSeconds} giây');
        } finally {
          // Do not give the next video a slot before this writer has stopped.
          await feed?.stop();
          _feed = null;
          connecting = false;
        }
        if (failures > 0) {
          // Do not block another film while backing off for several minutes.
          release();
          await _wait(delay);
          if (cancelled) return null;
          release = await VideoPipeline.extraction.acquire(
            videoId,
            cancelled: _cancelled.future,
          );
        }
      }
      return null;
    } finally {
      release();
    }
  }
}
