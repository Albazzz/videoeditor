import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:video/services/pc_queue.dart';
import 'package:video/services/pc_sync.dart';
import 'package:video/models/cue.dart';
import 'package:video/services/hls.dart';
import 'package:video/services/subtitle_store.dart';

void main() {
  late Directory dir;
  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    dir = await Directory.systemTemp.createTemp('pc_queue');
    SubtitleStore.overrideDir = dir;
  });
  tearDown(() async {
    SubtitleStore.overrideDir = null;
    await dir.delete(recursive: true);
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
    expect(await SubtitleStore.load('film-9'), isNull);
    expect(q.mode, PcRunMode.redo);
    expect(q.state, PcJobState.queued);
  });
}
