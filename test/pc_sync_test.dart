import 'dart:io';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video/models/cue.dart';
import 'package:video/services/active_work.dart';
import 'package:video/services/pc_link.dart';
import 'package:video/services/pc_sync.dart';
import 'package:video/services/subtitle_session.dart';
import 'package:video/services/subtitle_store.dart';
import 'package:video/services/translator.dart';
import 'package:video/widgets/pc_link_ui.dart';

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
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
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

  test(
    'pcNeedsPhone remembers IP-locked failures and clears when done',
    () async {
      FlutterSecureStorage.setMockInitialValues({});
      SharedPreferences.setMockInitialValues({});
      final dir = await Directory.systemTemp.createTemp('pc_link_needs_phone');
      SubtitleStore.overrideDir = dir;
      final link = PcLink.instance..resetForTest();
      addTearDown(() async {
        link.resetForTest();
        SubtitleStore.overrideDir = null;
        await dir.delete(recursive: true);
      });

      const code = 'K7Q2-M9XD-4PWA';
      final computer = _Computer();
      var failIp = true;
      final server = await PcSyncServer.start(
        code,
        _StatusOverrideHandler(
          computer,
          statusFor: (id, job) => failIp
              ? PcJobStatus(
                  id: id,
                  title: job.title,
                  state: PcJobState.failed,
                  detail:
                      'Link hết hạn hoặc khoá theo IP. Nên làm trên điện thoại.',
                )
              : PcJobStatus(
                  id: id,
                  title: job.title,
                  state: PcJobState.done,
                  progress: 1,
                  lines: 1,
                ),
        ),
        port: 0,
        address: InternetAddress.loopbackIPv4,
      );
      addTearDown(server.close);

      await link.pair('127.0.0.1:${server.port}', code);
      final film = SubsInfo(
        id: 'film-ip',
        title: 'Phim khoá IP',
        page: 'https://phim.example/ip',
        source: 'https://cdn.example/ip.mp4',
        language: 'ja',
        updated: DateTime(2026, 12, 13),
        lines: 0,
        untranslated: 0,
        covered: const [],
      );
      await link.send([film]);
      await link.refresh();
      expect(link.needsPhone('film-ip'), isTrue);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getStringList('pcNeedsPhone'), ['film-ip']);

      failIp = false;
      await link.refresh();
      expect(link.needsPhone('film-ip'), isFalse);
      expect(prefs.getStringList('pcNeedsPhone'), isEmpty);
    },
  );

  testWidgets('sendToPc warns when film previously failed with IP lock', (
    tester,
  ) async {
    FlutterSecureStorage.setMockInitialValues({'pcCode': 'K7Q2-M9XD-4PWA'});
    SharedPreferences.setMockInitialValues({
      'pcNeedsPhone': ['film-ip'],
      'pcAddress': '127.0.0.1:1',
    });
    final link = PcLink.instance..resetForTest();
    addTearDown(link.resetForTest);
    final film = SubsInfo(
      id: 'film-ip',
      title: 'Phim khoá IP',
      page: 'https://phim.example/ip',
      source: 'https://cdn.example/ip.mp4',
      language: 'ja',
      updated: DateTime(2026, 12, 13),
      lines: 0,
      untranslated: 0,
      covered: const [],
    );

    late BuildContext ctx;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (c) {
            ctx = c;
            return const Scaffold(body: SizedBox.shrink());
          },
        ),
      ),
    );

    final sendFuture = sendToPc(ctx, [film]);
    await tester.pumpAndSettle();
    expect(find.text('Nên làm trên điện thoại'), findsOneWidget);
    await tester.tap(find.text('Huỷ'));
    await tester.pumpAndSettle();
    expect(await sendFuture, isFalse);
  });

  test('a finished PC job is tracked until its result is available', () async {
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({});
    final dir = await Directory.systemTemp.createTemp('pc_delayed_result');
    SubtitleStore.overrideDir = dir;
    final link = PcLink.instance..resetForTest();
    addTearDown(() async {
      link.resetForTest();
      SubtitleStore.overrideDir = null;
      await dir.delete(recursive: true);
    });

    const code = 'K7Q2-M9XD-4PWA';
    final computer = _ResultPendingComputer();
    final server = await PcSyncServer.start(
      code,
      computer,
      port: 0,
      address: InternetAddress.loopbackIPv4,
    );
    addTearDown(server.close);
    expect(await link.pair('http://127.0.0.1:${server.port}/', code), 'Laptop');
    final film = SubsInfo(
      id: 'pending-result',
      title: 'Phim đang nhận',
      page: 'https://phim.example/pending',
      source: 'https://cdn.example/pending.mp4',
      language: 'ja',
      updated: DateTime(2026, 12, 13),
      lines: 0,
      untranslated: 0,
      covered: const [],
    );
    final session = SubtitleSession(
      input: film.source,
      videoId: film.id,
      language: 'ja',
      translator: PassthroughTranslator(),
    );
    ActiveWork.begin(film.id, film.title, session);
    addTearDown(() => ActiveWork.stop(session));
    computer.acceptJobs = false;
    await expectLater(link.send([film]), throwsA(isA<PcSyncError>()));
    expect(ActiveWork.find(film.id)?.session, same(session));
    expect(link.sent.value, isEmpty);

    computer.acceptJobs = true;
    expect(await link.send([film]), 1);
    expect(ActiveWork.find(film.id), isNull);
    expect(await link.refresh(), 0);
    expect(link.sent.value.keys, [film.id]);
    expect(computer.forgotten, isEmpty);

    computer.resultReady = true;
    expect(await link.refresh(), 1);
    expect(link.sent.value, isEmpty);
    expect(computer.forgotten, [film.id]);
    expect((await SubtitleStore.load(film.id))?.cues.single.text, 'Máy tính');
  });
}

class _ResultPendingComputer extends _Computer {
  bool acceptJobs = true;
  bool resultReady = false;

  @override
  Future<int> addJobs(List<PcJob> list) async =>
      acceptJobs ? super.addJobs(list) : 0;

  @override
  Future<SavedSubs?> result(String id) async =>
      resultReady ? super.result(id) : null;
}

class _StatusOverrideHandler implements PcSyncHandler {
  _StatusOverrideHandler(this.inner, {required this.statusFor});
  final _Computer inner;
  final PcJobStatus Function(String id, PcJob job) statusFor;

  @override
  String get name => inner.name;
  @override
  Future<int> addJobs(List<PcJob> list) => inner.addJobs(list);
  @override
  Future<List<PcJobStatus>> status(List<String> ids) async => [
    for (final id in ids)
      if (inner.jobs[id] case final job?) statusFor(id, job),
  ];
  @override
  Future<SavedSubs?> result(String id) => inner.result(id);
  @override
  Future<void> forget(List<String> ids) => inner.forget(ids);
}
