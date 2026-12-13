import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:video/models/cue.dart';
import 'package:video/services/pc_sync.dart';
import 'package:video/services/subtitle_store.dart';

class _Computer implements PcSyncHandler {
  final jobs = <String, PcJob>{};
  final forgotten = <String>[];
  @override
  String get name => 'Laptop';
  @override
  Future<int> addJobs(List<PcJob> list) async {
    for (final j in list) {
      jobs[j.id] = j;
    }
    return list.length;
  }

  @override
  Future<List<PcJobStatus>> status(List<String> ids) async => [
    for (final id in ids)
      if (jobs[id] case final job?)
        PcJobStatus(
          id: id,
          title: job.title,
          state: PcJobState.done,
          progress: 1,
          lines: 1,
        ),
  ];

  @override
  Future<SavedSubs?> result(String id) async {
    final job = jobs[id];
    if (job == null) return null;
    return SavedSubs(
      id: id,
      title: job.title,
      page: job.page,
      source: job.source,
      language: 'ja',
      updated: DateTime(2026, 12, 10),
      cues: const [Cue(start: 700, end: 702, text: 'Máy tính', source: 'PC')],
      covered: const [(600, 1200)],
      duration: 1200,
      complete: true,
    );
  }

  @override
  Future<void> forget(List<String> ids) async => forgotten.addAll(ids);
}

void main() {
  test('v1 subtitle data and context round trip', () {
    final old = SavedSubs.fromJson({'id': 'movie'});
    expect(old.filmContext, isEmpty);
    final edited = old.withContext('Mai là chị').withTitle('Phim');
    expect(
      decodeResultsFile(encodeResultsFile([edited])).single.filmContext,
      'Mai là chị',
    );
  });
  test('encrypted jobs hide headers and still accept v1', () async {
    const job = PcJob(
      id: 'x',
      page: 'page',
      source: 'media',
      headers: {'Cookie': 'private-cookie'},
    );
    final code = newPairingCode();
    final data = await sealJobsFile([job], code);
    expect(data, isNot(contains('private-cookie')));
    expect((await openJobsFile(data, code)).single.headers, job.headers);
    expect((await openJobsFile(encodeJobsFile([job]), code)).single.id, 'x');
  });
  test('pairing codes are typed loosely and written one way', () {
    final code = newPairingCode(Random(1));
    expect(code, matches(RegExp(r'^[A-Z2-9]{4}-[A-Z2-9]{4}-[A-Z2-9]{4}$')));
    expect(normalizeCode(code.toLowerCase().replaceAll('-', ' ')), code);
  });

  test(
    'a paired phone sends films and fetches subtitles; others are refused',
    () async {
      const code = 'K7Q2-M9XD-4PWA';
      final computer = _Computer();
      final server = await PcSyncServer.start(
        code,
        computer,
        port: 0,
        address: InternetAddress.loopbackIPv4,
      );
      addTearDown(server.close);
      final phone = PcSyncClient('127.0.0.1:${server.port}', 'k7q2 m9xd 4pwa');
      addTearDown(phone.close);
      expect(await phone.hello(), 'Laptop');
      const job = PcJob(
        id: 'film-1',
        page: 'https://phim.example/1',
        source: 'https://cdn.example/1.m3u8?sig=a',
        title: 'Phim 1',
        headers: {
          'Cookie': 'session=secret',
          'Referer': 'https://phim.example/1',
        },
        duration: 1200,
        language: 'ja',
        covered: [(0, 600)],
      );
      expect(await phone.send([job]), 1);
      final got = computer.jobs['film-1']!;
      expect(got.headers['Cookie'], 'session=secret');
      expect(got.covered, [(0.0, 600.0)]);
      final status = (await phone.status(['film-1'])).single;
      expect(status.state, PcJobState.done);
      expect(status.hasResult, isTrue);
      final subs = await phone.result('film-1');
      expect(subs?.cues.single.text, 'Máy tính');
      await phone.forget(['film-1']);
      expect(computer.forgotten, ['film-1']);

      // Someone else on the network, without the code.
      final stranger = PcSyncClient(
        '127.0.0.1:${server.port}',
        'AAAA-BBBB-CCCC',
      );
      addTearDown(stranger.close);
      await expectLater(
        stranger.hello(),
        throwsA(
          isA<PcSyncError>().having(
            (e) => e.message,
            'message',
            contains('Sai mã'),
          ),
        ),
      );
    },
  );

  test('the same work travels by JSON file, and a wrong file says so', () {
    const job = PcJob(
      id: 'film-2',
      page: 'https://phim.example/2',
      source: 'https://cdn.example/2.mp4',
      title: 'Phim 2',
      headers: {'Referer': 'https://phim.example/2'},
      duration: 600,
      covered: [(0, 120)],
    );
    final jobsText = encodeJobsFile([job]);
    final back = decodeJobsFile(jobsText).single;
    expect(back.id, 'film-2');
    expect(back.covered, [(0.0, 120.0)]);
    expect(back.headers['Referer'], 'https://phim.example/2');

    final subs = SavedSubs(
      id: 'film-2',
      title: 'Phim 2',
      page: job.page,
      source: job.source,
      language: 'ko',
      updated: DateTime(2026, 12, 10),
      cues: const [Cue(start: 1, end: 2, text: 'Xin chào', source: '안녕')],
      covered: const [(0, 600)],
      duration: 600,
      complete: true,
    );
    final resultsText = encodeResultsFile([subs]);
    expect(decodeResultsFile(resultsText).single.cues.single.text, 'Xin chào');

    expect(
      () => decodeResultsFile(jobsText),
      throwsA(
        isA<PcSyncError>().having(
          (e) => e.message,
          'message',
          contains('file việc'),
        ),
      ),
    );
    expect(() => decodeJobsFile('{"a":1}'), throwsA(isA<PcSyncError>()));
    expect(
      () => decodeJobsFile('không phải json'),
      throwsA(isA<PcSyncError>()),
    );
    expect(
      datedFileName('viec'),
      matches(RegExp(r'^vsub-viec-\d{8}-\d{4}\.json$')),
    );
  });

  test("the computer's lines fill gaps; the phone's own lines stay", () {
    final mine = SavedSubs(
      id: 'film-1',
      title: 'Tên tôi đặt',
      page: 'https://phim.example/1',
      source: 'https://cdn.example/1.m3u8?sig=b',
      language: 'ja',
      updated: DateTime(2026, 12, 9),
      cues: const [
        Cue(start: 10, end: 12, text: 'Câu tôi đã sửa', source: 'A'),
      ],
      covered: const [(0, 600)],
      duration: 1200,
    );
    final theirs = SavedSubs(
      id: 'film-1',
      title: 'Phim 1',
      page: 'https://phim.example/1',
      source: 'https://cdn.example/1.m3u8?sig=a',
      language: 'ja',
      updated: DateTime(2026, 12, 10),
      cues: const [
        Cue(start: 10.2, end: 12, text: 'Bản máy tính', source: 'A'),
        Cue(start: 700, end: 702, text: 'Câu mới', source: 'B'),
      ],
      covered: const [(0, 1200)],
      duration: 1200,
      complete: true,
    );
    final merged = mergeFromPc(mine, theirs);
    expect(merged.cues.map((c) => c.text), ['Câu tôi đã sửa', 'Câu mới']);
    expect(merged.covered, [(0.0, 1200.0)]);
    expect(merged.complete, isTrue);
    expect(merged.title, 'Tên tôi đặt');
    expect(merged.source, mine.source);
    expect(mergeFromPc(null, theirs), same(theirs));
  });
}
