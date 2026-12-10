import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:video/services/pc_queue.dart';
import 'package:video/services/pc_sync.dart';
import 'package:video/services/subtitle_store.dart';

void main() {
  late Directory dir;
  setUp(() async {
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
}
