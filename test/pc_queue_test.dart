import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:video/models/cue.dart';
import 'package:video/services/audio_feed.dart';
import 'package:video/services/hls.dart';
import 'package:video/services/pc_queue.dart';
import 'package:video/services/pc_sync.dart';
import 'package:video/services/retained_audio.dart';
import 'package:video/services/subtitle_session.dart';
import 'package:video/services/subtitle_store.dart';
import 'package:video/services/translator.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  late Directory dir;
  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    dir = await Directory.systemTemp.createTemp('pc_queue');
    SubtitleStore.overrideDir = dir;
  });
  tearDown(() async {
    SubtitleStore.overrideDir = null;
    for (var i = 0; i < 10; i++) {
      try {
        if (await dir.exists()) await dir.delete(recursive: true);
        break;
      } on FileSystemException {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
    }
  });

  test('films wait in line, survive a restart and can be dropped', () async {
    final file = File('${dir.path}/queue.json');
    // Nothing runs (0 at once): only the bookkeeping is checked here.
    final queue = PcQueue(atOnce: 0, file: file);
    const job = PcJob(
      id: 'film-1',
      page: 'https://phim.example/1',
      source: 'https://cdn.example/1.m3u8',
      title: 'Phim 1',
      duration: 1000,
      covered: [(0, 250)],
    );
    expect(await queue.addJobs([job]), 1);
    final s = (await queue.status(['film-1', 'unknown'])).single;
    expect(s.state, PcJobState.queued);
    expect(s.progress, 0.25, reason: 'what the phone did counts');
    expect(await queue.result('film-1'), isNull);

    // The computer app was closed and opened again.
    final again = PcQueue(atOnce: 0, file: file);
    await again.load();
    expect(again.items.single.job.covered, [(0.0, 250.0)]);
    expect(again.items.single.job.title, 'Phim 1');

    await again.forget(['film-1']);
    expect(again.items, isEmpty);
    expect(await again.status(['film-1']), isEmpty);
  });

  test(
    'a playlist named master.txt is HLS; a film file is not probed',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((r) async {
        if (r.uri.path.endsWith('master.txt')) {
          r.response.write(
            '#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1\nindex.txt\n',
          );
        } else {
          r.response.add(List.filled(5000, 7));
        }
        await r.response.close();
      });
      final base = 'http://127.0.0.1:${server.port}';
      final (url, hls) = await resolveAudioStream('$base/a/master.txt', {});
      expect(hls, isTrue);
      // The master playlist leads to its stream (also named .txt).
      expect(url, '$base/a/index.txt');
      expect(
        (await resolveAudioStream('$base/get_video?id=1', {})).$2,
        isFalse,
      );
      expect(mayBePlaylist('$base/film.mp4'), isFalse);
      expect(mayBePlaylist('$base/x/master.txt'), isTrue);
    },
  );

  test('failures are told in words the user can act on', () {
    expect(
      friendlyFailure(
        'Chưa tải đủ âm thanh: Bad state: Error opening input: Invalid data found',
      ),
      contains('link đã hết hạn'),
    );
    expect(friendlyFailure('HTTP 403 Forbidden'), contains('403'));
  });

  test('translate again keeps the lines; start over drops them', () async {
    final file = File('${dir.path}/q2.json');
    // Nothing runs while the film is set up as made already.
    final queue = PcQueue(atOnce: 0, file: file);
    const job = PcJob(
      id: 'film-9',
      page: 'https://phim.example/9',
      source: 'https://cdn.example/9.mp4',
      title: 'Phim 9',
      duration: 100,
    );
    await queue.addJobs([job]);
    await SubtitleStore.save(
      SavedSubs(
        id: 'film-9',
        title: 'Phim 9',
        page: job.page,
        source: job.source,
        language: 'ja',
        updated: DateTime(2026, 12, 10),
        cues: const [Cue(start: 1, end: 2, text: 'Cũ', source: 'こんにちは')],
        covered: const [(0, 100)],
        duration: 100,
      ),
    );
    final q = queue.items.single..state = PcJobState.done;
    queue.atOnce = 1;
    await queue.again('film-9', mode: PcRunMode.retranslate);
    for (var i = 0; i < 50 && q.state != PcJobState.done; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(q.state, PcJobState.done);
    final after = await SubtitleStore.load('film-9');
    expect(after?.cues.single.source, 'こんにちは');
    expect(after?.cues.single.start, 1);

    queue.atOnce = 0; // only the bookkeeping of starting over
    await queue.again('film-9', mode: PcRunMode.redo);
    expect((await SubtitleStore.load('film-9'))!.cues, isEmpty);
    expect(q.mode, PcRunMode.redo);
    expect(q.state, PcJobState.queued);
  });

  test('network failure schedules 20-minute retry and runs again', () async {
    final file = File('${dir.path}/q_retry.json');
    final audioDir = Directory('${dir.path}/audio');
    final store = RetainedAudioStore(baseDirectory: () async => audioDir);
    var attempts = 0;
    final queue = PcQueue(atOnce: 1, file: file)
      ..networkRetryDelay = const Duration(milliseconds: 300)
      ..makeSession = (job) {
        attempts++;
        return SubtitleSession(
          input: job.source,
          videoId: job.id,
          language: 'ja',
          parallel: false,
          retainedAudio: store,
          temporaryDirectory: () async => dir,
          translator: PassthroughTranslator(),
          createFeed: () => _FailingFeed(),
          audioRetryDelay: Duration.zero,
        );
      };
    addTearDown(queue.dispose);

    const job = PcJob(
      id: 'film-net',
      page: 'https://phim.example/net',
      source: 'https://cdn.example/net.mp4',
      title: 'Phim lỗi mạng',
      duration: 60,
    );
    await queue.addJobs([job]);
    final q = queue.items.single;
    for (var i = 0; i < 2000 && q.retryTimer == null; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(attempts, 1);
    expect(q.state, PcJobState.failed);
    expect(q.detail, contains('Thử lại sau 20 phút.'));
    expect(q.retryTimer?.isActive, isTrue);

    for (var i = 0; i < 500 && attempts < 2; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(attempts, greaterThanOrEqualTo(2));
    await queue.forget(['film-net']);
    expect(q.retryTimer?.isActive, isFalse);
    await Future<void>.delayed(const Duration(milliseconds: 50));
  });

  test('stopJob and redo work even while a film is actively running', () async {
    final file = File('${dir.path}/q_stop.json');
    final audioDir = Directory('${dir.path}/audio_stop');
    final store = RetainedAudioStore(baseDirectory: () async => audioDir);
    await SubtitleStore.save(
      SavedSubs(
        id: 'film-stop',
        page: 'https://phim.example/stop',
        title: 'Phim đang chạy',
        source: 'https://cdn.example/stop.mp4',
        language: 'ja',
        cues: const [Cue(start: 1, end: 2, text: 'Câu cũ', source: '古い')],
        covered: const [(0, 10)],
        updated: DateTime(2026),
      ),
    );
    var attempts = 0;
    final initialCounts = <int>[];
    final queue = PcQueue(atOnce: 1, file: file)
      ..makeSession = (job) {
        attempts++;
        final existing = attempts == 1
            ? const [Cue(start: 1, end: 2, text: 'Câu cũ', source: '古い')]
            : const <Cue>[];
        return SubtitleSession(
          input: job.source,
          videoId: job.id,
          language: 'ja',
          parallel: false,
          retainedAudio: store,
          temporaryDirectory: () async => dir,
          translator: PassthroughTranslator(),
          createFeed: () => _HangingFeed(),
          initialCues: existing,
        );
      };
    addTearDown(queue.dispose);

    const job = PcJob(
      id: 'film-stop',
      page: 'https://phim.example/stop',
      source: 'https://cdn.example/stop.mp4',
      title: 'Phim đang chạy',
      duration: 60,
    );
    await queue.addJobs([job]);
    final q = queue.items.single;
    for (var i = 0; i < 600 && q.session == null; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(q.state, PcJobState.working);
    expect(q.session, isNotNull);
    initialCounts.add(attempts);

    await queue.stopJob('film-stop');
    expect(q.state, PcJobState.failed);
    expect(q.detail, contains('Đã dừng'));
    expect(q.session, isNull);
    expect((await SubtitleStore.load('film-stop'))?.cues.length, 1);

    // Restart from running state via make -> then redo mid-run.
    await queue.again('film-stop');
    for (var i = 0; i < 600 && q.session == null; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(q.state, PcJobState.working);
    expect(attempts, 2);

    await queue.again('film-stop', mode: PcRunMode.redo);
    for (var i = 0; i < 600 && q.session == null; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(q.state, PcJobState.working);
    expect(attempts, 3);
    expect(q.session?.cues, isEmpty);
    // Redo deletes the old saved cues before starting; ActiveWork may already
    // recreate an empty 0-cue placeholder via unawaited(keepPlace()).
    expect((await SubtitleStore.load('film-stop'))?.cues ?? const [], isEmpty);

    await queue.stopJob('film-stop');
    await queue.forget(['film-stop']);
    expect(initialCounts, [1]);
  });
}

class _HangingFeed extends AudioFeed {
  @override
  Future<void> start({
    required String input,
    required String outDir,
    Map<String, String> headers = const {},
    double startSec = 0,
    double? lengthSec,
    bool hls = false,
  }) async {}

  @override
  Future<void> stop() async {
    done = true;
  }
}

class _FailingFeed extends AudioFeed {
  @override
  Future<void> start({
    required String input,
    required String outDir,
    Map<String, String> headers = const {},
    double startSec = 0,
    double? lengthSec,
    bool hls = false,
  }) async {
    error = 'SocketException: Connection reset by peer';
    done = true;
  }

  @override
  Future<void> stop() async {
    done = true;
  }
}
