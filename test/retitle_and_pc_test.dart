import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video/models/cue.dart';
import 'package:video/services/active_work.dart';
import 'package:video/services/app_settings.dart';
import 'package:video/services/batch_retranslate.dart';
import 'package:video/services/bookmarks.dart';
import 'package:video/services/openrouter_translator.dart';
import 'package:video/services/pc_link.dart';
import 'package:video/services/pc_queue.dart';
import 'package:video/services/pc_sync.dart';
import 'package:video/services/retained_audio.dart';
import 'package:video/services/subtitle_revision.dart';
import 'package:video/services/subtitle_session.dart';
import 'package:video/services/subtitle_store.dart';
import 'package:video/services/translator.dart';
import 'package:video/widgets/pc_link_ui.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  late Directory root;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    OpenRouterTranslator.resetRateLimits();
    root = await Directory.systemTemp.createTemp('vsub_retitle_pc_');
    SubtitleStore.overrideDir = root;
    SubtitleRevisionManager.overrideDir = root;
    await appSettings.load();
  });

  tearDown(() async {
    PcLink.instance.resetForTest();
    await SubtitleRevisionManager.instance.resetForTest();
    SubtitleStore.overrideDir = null;
    SubtitleRevisionManager.overrideDir = null;
    for (var i = 0; i < 10; i++) {
      try {
        if (await root.exists()) await root.delete(recursive: true);
        break;
      } on FileSystemException {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
    }
  });

  OpenRouterTranslator mockSummarizer(String id, String content) =>
      OpenRouterTranslator(
        apiKey: 'test-key',
        model: kOpenRouter.defaultModel,
        provider: kOpenRouter,
        videoId: id,
        gatherFor: Duration.zero,
        holdFor: Duration.zero,
        client: MockClient((req) async {
          final body = jsonDecode(req.body) as Map<String, dynamic>;
          return http.Response.bytes(
            utf8.encode(
              jsonEncode({
                'model': body['model'],
                'choices': [
                  {
                    'message': {'content': content},
                  },
                ],
              }),
            ),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }),
      );

  test(
    'BatchRetranslate.enqueueRetitle updates title, tags, context and bookmark without retranslating cues',
    () async {
      await Bookmarks.add('https://phim.example/1', 'Watch ABC121 Free');
      await SubtitleStore.save(
        SavedSubs(
          id: 'sub-retitle',
          title: 'Watch ABC121 Free',
          page: 'https://phim.example/1',
          source: 'https://cdn.example/1.mp4',
          language: 'ja',
          updated: DateTime(2026, 12, 20),
          cues: const [
            Cue(start: 0, end: 3, source: 'おはよう', text: 'Bản dịch giữ nguyên'),
          ],
          covered: const [(0, 3)],
          duration: 60,
          complete: true,
          tags: const ['TagCu1', 'TagCu2'],
        ),
      );

      final done = <String, String?>{};
      BatchRetranslate.enqueueRetitle(
        ['sub-retitle'],
        replaceTags: true,
        createSummarizer: (id) => mockSummarizer(
          id,
          'Tiêu đề: ABC-121 - Buổi sáng - Rei\n'
          'Tags: ABC-121, Rei, Đời thường\n'
          '1. Thể loại, thế giới, giọng điệu: Nhẹ nhàng.\n'
          '2. Nội dung chính: Chào buổi sáng.\n'
          '3. Xưng hô lẫn nhau: Anh - em.',
        ),
        onFilmDone: (id, err) => done[id] = err,
      );
      await BatchRetranslate.idle();

      expect(done, {'sub-retitle': null});
      final updated = (await SubtitleStore.load('sub-retitle'))!;
      expect(updated.title, 'ABC-121 - Buổi sáng - Rei');
      expect(updated.aiTitled, isTrue);
      expect(updated.tags, ['ABC-121', 'Rei', 'Đời thường']);
      expect(updated.cues.single.text, 'Bản dịch giữ nguyên');
      expect(updated.filmContext, contains('Nhẹ nhàng'));

      final bms = await Bookmarks.load();
      final bm = bms.firstWhere((b) => b.url == 'https://phim.example/1');
      expect(bm.title, 'ABC-121 - Buổi sáng - Rei');
      expect(bm.tags, ['ABC-121', 'Rei', 'Đời thường']);
    },
  );

  test(
    'PcJob round-trip keeps mode, cues, tags, resummarize and replaceTags',
    () {
      const job = PcJob(
        id: 'film-rt',
        page: 'https://phim.example/rt',
        source: '',
        title: 'Old Title',
        language: 'ja',
        mode: 'retitle',
        tags: ['OldTag'],
        userTitled: false,
        resummarize: true,
        replaceTags: true,
        cues: [Cue(start: 1, end: 3.5, source: 'こんにちは', text: 'Xin chào')],
      );
      final back = decodeJobsFile(encodeJobsFile([job])).single;
      expect(back.mode, 'retitle');
      expect(back.tags, ['OldTag']);
      expect(back.resummarize, isTrue);
      expect(back.replaceTags, isTrue);
      expect(back.cues.single.source, 'こんにちは');
      expect(back.cues.single.text, 'Xin chào');
    },
  );

  test(
    'PcQueue handles PcRunMode.retitle from phone cues and PcLink.importResult updates phone title, tags and bookmark',
    () async {
      await Bookmarks.add('https://phim.example/pc1', 'Raw Site Title');
      await SubtitleStore.save(
        SavedSubs(
          id: 'pc-film-1',
          title: 'Raw Site Title',
          page: 'https://phim.example/pc1',
          source: 'https://cdn.example/pc1.mp4',
          language: 'ja',
          updated: DateTime(2026, 12, 20),
          cues: const [Cue(start: 0, end: 2, source: 'やあ', text: 'Chào')],
          covered: const [(0, 2)],
          duration: 60,
          complete: true,
          tags: const ['Rác'],
        ),
      );

      final pcDir = await Directory.systemTemp.createTemp('vsub_pc_side_');
      addTearDown(() => pcDir.delete(recursive: true));

      // Switch store to PC side temporarily to run PcQueue.
      SubtitleStore.overrideDir = pcDir;
      final queue = PcQueue(atOnce: 1, file: File('${pcDir.path}/q.json'))
        ..makeSummarizer = (id) => mockSummarizer(
          id,
          'Tiêu đề: XYZ-999 - Tiêu đề PC mới - Hana\n'
          'Tags: XYZ-999, Hana, Tâm lý\n'
          '1. Thể loại, thế giới, giọng điệu: Tâm lý.\n'
          '2. Nội dung chính: Gặp gỡ.\n'
          '3. Xưng hô lẫn nhau: Tôi - cô.',
        );

      await queue.addJobs([
        const PcJob(
          id: 'pc-film-1',
          page: 'https://phim.example/pc1',
          source: 'https://cdn.example/pc1.mp4',
          title: 'Raw Site Title',
          language: 'ja',
          mode: 'retitle',
          tags: ['Rác'],
          resummarize: true,
          replaceTags: true,
          cues: [Cue(start: 0, end: 2, source: 'やあ', text: 'Chào')],
          covered: [(0, 2)],
          duration: 60,
        ),
      ]);

      final item = queue.items.single;
      for (var i = 0; i < 60 && item.state != PcJobState.done; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(item.state, PcJobState.done, reason: item.detail);
      final pcResult = (await queue.result('pc-film-1'))!;
      expect(pcResult.title, 'XYZ-999 - Tiêu đề PC mới - Hana');
      expect(pcResult.aiTitled, isTrue);
      expect(pcResult.replaceTags, isTrue);
      expect(pcResult.tags, ['XYZ-999', 'Hana', 'Tâm lý']);

      // Switch back to phone store and import PC result.
      SubtitleStore.overrideDir = root;
      final imported = await PcLink.importResult(pcResult);
      expect(imported.title, 'XYZ-999 - Tiêu đề PC mới - Hana');
      expect(imported.tags, ['XYZ-999', 'Hana', 'Tâm lý']);
      expect(imported.cues.single.text, 'Chào');

      final bms = await Bookmarks.load();
      final bm = bms.firstWhere((b) => b.url == 'https://phim.example/pc1');
      expect(bm.title, 'XYZ-999 - Tiêu đề PC mới - Hana');
      expect(bm.tags, ['XYZ-999', 'Hana', 'Tâm lý']);
    },
  );

  test(
    'mergeFromPc replaces cues when replaceCues is true and preserves userTitled title',
    () {
      final mine = SavedSubs(
        id: 'f1',
        title: 'Tên người dùng đặt',
        page: 'https://phim.example/f1',
        source: 'https://cdn.example/f1.mp4',
        language: 'ja',
        updated: DateTime(2026, 12, 20),
        cues: const [Cue(start: 1, end: 3, source: 'やあ', text: 'Bản dịch cũ')],
        covered: const [(0, 10)],
        userTitled: true,
        tags: const ['Cu'],
      );
      final theirs = SavedSubs(
        id: 'f1',
        title: 'ABC-001 - Tiêu đề AI',
        page: 'https://phim.example/f1',
        source: 'https://cdn.example/f1.mp4',
        language: 'ja',
        updated: DateTime(2026, 12, 21),
        cues: const [Cue(start: 1, end: 3, source: 'やあ', text: 'Bản dịch mới')],
        covered: const [(0, 10)],
        aiTitled: true,
        replaceCues: true,
        replaceTags: true,
        tags: const ['ABC-001', 'Mới'],
      );
      final merged = mergeFromPc(mine, theirs);
      expect(merged.title, 'Tên người dùng đặt');
      expect(merged.userTitled, isTrue);
      expect(merged.cues.single.text, 'Bản dịch mới');
      expect(merged.tags, ['ABC-001', 'Mới']);
    },
  );

  testWidgets('sendToPc with chooseMode shows PC work choices when film has lines', (
    tester,
  ) async {
    FlutterSecureStorage.setMockInitialValues({'pcCode': 'K7Q2-M9XD-4PWA'});
    SharedPreferences.setMockInitialValues({'pcAddress': '127.0.0.1:1'});
    final film = SubsInfo(
      id: 'film-with-lines',
      title: 'Phim đã có câu',
      page: 'https://phim.example/1',
      source: 'https://cdn.example/1.mp4',
      language: 'ja',
      updated: DateTime(2026, 12, 20),
      lines: 20,
      untranslated: 0,
      covered: const [(0, 120)],
      duration: 120,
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

    final fut = sendToPc(ctx, [film], chooseMode: true);
    await tester.pumpAndSettle();

    expect(find.text('Máy tính sẽ làm gì? (1 phim)'), findsOneWidget);
    expect(find.text('AI làm lại tiêu đề & tag'), findsOneWidget);
    expect(find.text('Dịch lại & làm lại tiêu đề, tag'), findsOneWidget);
    expect(find.text('Làm lại phụ đề & tiêu đề từ đầu'), findsOneWidget);

    // Dismiss sheet so future completes cleanly.
    Navigator.of(ctx).pop();
    await tester.pumpAndSettle();
    expect(await fut, isFalse);
  });

  testWidgets(
    'sendActiveWorkToPc stops queued work and sends it to PC from scratch with session headers',
    (tester) async {
      const code = 'K7Q2-M9XD-4PWA';
      final received = <PcJob>[];
      final server = await tester.runAsync(
        () => PcSyncServer.start(
          code,
          _RecordingHandler(received),
          port: 0,
          address: InternetAddress.loopbackIPv4,
        ),
      );
      addTearDown(server!.close);
      await tester.runAsync(
        () => PcLink.instance.pair('127.0.0.1:${server.port}', code),
      );

      final session = SubtitleSession(
        input: 'https://cdn.example/queued.m3u8',
        language: 'ja',
        videoId: 'queued-1',
        headers: const {'Cookie': 'sid=abc', 'Referer': 'https://phim.example/q'},
        retainedAudio: RetainedAudioStore(
          baseDirectory: () async => Directory(p.join(root.path, 'audio')),
        ),
        translator: PassthroughTranslator(),
      );
      final saver = SessionSaver(
        session: session,
        page: 'https://phim.example/q',
        title: 'Phim đang chờ',
        source: 'https://cdn.example/queued.m3u8',
        videoId: 'queued-1',
      );
      ActiveWork.begin('queued-1', 'Phim đang chờ', session, saver: saver);
      addTearDown(() async {
        await tester.runAsync(() => ActiveWork.stop(session));
        ActiveWork.forgetStopped('queued-1');
      });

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

      final fut = sendActiveWorkToPc(ctx, ActiveWork.find('queued-1')!);
      var done = false;
      var sent = false;
      fut.then((v) {
        sent = v;
        done = true;
      });
      for (var i = 0;
          i < 50 && find.text('Chuyển sang máy tính?').evaluate().isEmpty;
          i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 20));
      }
      expect(find.text('Chuyển sang máy tính?'), findsOneWidget);

      await tester.tap(find.text('Chuyển sang máy tính'));
      for (var i = 0; i < 100 && !done; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 20));
      }
      expect(done, isTrue);
      expect(sent, isTrue);
      expect(ActiveWork.find('queued-1'), isNull);
      expect(received, hasLength(1));
      expect(received.single.id, 'queued-1');
      expect(received.single.mode, 'redo');
      expect(received.single.headers['Cookie'], 'sid=abc');
      expect(received.single.headers['Referer'], 'https://phim.example/q');
    },
  );

  testWidgets(
    'sendStoppedWorksToPc transfers waiting queue items to PC and clears stopped cards',
    (tester) async {
      const code = 'K7Q2-M9XD-4PWA';
      final received = <PcJob>[];
      final server = await tester.runAsync(
        () => PcSyncServer.start(
          code,
          _RecordingHandler(received),
          port: 0,
          address: InternetAddress.loopbackIPv4,
        ),
      );
      addTearDown(server!.close);
      await tester.runAsync(
        () => PcLink.instance.pair('127.0.0.1:${server.port}', code),
      );

      await tester.runAsync(
        () => SubtitleStore.save(
          SavedSubs(
            id: 'wait-1',
            title: 'Phim chờ 1',
            page: 'https://phim.example/w1',
            source: 'https://cdn.example/w1.mp4',
            language: 'auto',
            updated: DateTime(2026, 12, 21),
            cues: const [],
            covered: const [],
            duration: 300,
          ),
        ),
      );
      const stopped = StoppedWork(
        id: 'wait-1',
        title: 'Phim chờ 1',
        page: 'https://phim.example/w1',
        label: 'Đang chờ tải · 0 câu',
        waiting: true,
      );
      ActiveWork.remember(stopped);
      addTearDown(() => ActiveWork.forgetStopped('wait-1'));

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

      final fut = sendStoppedWorksToPc(ctx, [stopped]);
      var done = false;
      var sent = false;
      fut.then((v) {
        sent = v;
        done = true;
      });
      for (var i = 0;
          i < 50 && find.text('Chuyển sang máy tính?').evaluate().isEmpty;
          i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 20));
      }
      expect(find.text('Chuyển sang máy tính?'), findsOneWidget);

      await tester.tap(find.text('Chuyển sang máy tính'));
      for (var i = 0; i < 100 && !done; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 20));
      }
      expect(done, isTrue);
      expect(sent, isTrue);
      expect(received, hasLength(1));
      expect(received.single.id, 'wait-1');
      expect(received.single.mode, 'redo');
      expect(ActiveWork.stopped.value.any((w) => w.id == 'wait-1'), isFalse);
    },
  );

  test(
    'PcLink syncs phone queue to PC and stops claimed item when PC takes over',
    () async {
      const code = 'K7Q2-M9XD-4PWA';
      final pcQueue = PcQueue(atOnce: 0, file: File('${root.path}/pc_q.json'));
      final server = await PcSyncServer.start(
        code,
        pcQueue,
        port: 0,
        address: InternetAddress.loopbackIPv4,
      );
      addTearDown(server.close);
      await PcLink.instance.pair('127.0.0.1:${server.port}', code);

      final session = SubtitleSession(
        input: 'https://cdn.example/q2.m3u8',
        language: 'ja',
        videoId: 'q2',
        headers: const {'Cookie': 'c=1'},
        retainedAudio: RetainedAudioStore(
          baseDirectory: () async => Directory(p.join(root.path, 'audio_q2')),
        ),
        translator: PassthroughTranslator(),
      );
      final saver = SessionSaver(
        session: session,
        page: 'https://phim.example/q2',
        title: 'Phim hàng chờ 2',
        source: 'https://cdn.example/q2.m3u8',
        videoId: 'q2',
      );
      ActiveWork.begin('q2', 'Phim hàng chờ 2', session, saver: saver);
      addTearDown(() async {
        await ActiveWork.stop(session);
        ActiveWork.forgetStopped('q2');
      });

      final synced = await PcLink.instance.syncPhoneQueue();
      expect(synced, 0);
      expect(pcQueue.phoneQueue, hasLength(1));
      expect(pcQueue.phoneQueue.single.job.id, 'q2');
      expect(pcQueue.phoneQueue.single.job.headers['Cookie'], 'c=1');

      // User on PC selects the queued video to take over from scratch.
      expect(await pcQueue.claimFromPhone(['q2']), 1);
      expect(pcQueue.phoneQueue, isEmpty);
      expect(pcQueue.items.single.job.id, 'q2');
      expect(pcQueue.items.single.mode, PcRunMode.redo);

      // Next sync stops local phone job and tracks it in PcLink.sent.
      final claimed = await PcLink.instance.syncPhoneQueue();
      expect(claimed, 1);
      expect(ActiveWork.find('q2'), isNull);
      expect(PcLink.instance.sent.value.containsKey('q2'), isTrue);
    },
  );

  testWidgets('PhoneQueueTransferCard lists queued videos when paired', (
    tester,
  ) async {
    FlutterSecureStorage.setMockInitialValues({'pcCode': 'K7Q2-M9XD-4PWA'});
    SharedPreferences.setMockInitialValues({'pcAddress': '127.0.0.1:8765'});
    await tester.runAsync(() => PcLink.instance.load());

    const w = StoppedWork(
      id: 'wait-card-1',
      title: 'Video đang chờ trên điện thoại',
      page: 'https://phim.example/wc1',
      label: 'Đang chờ tải · 0 câu',
      waiting: true,
    );
    ActiveWork.remember(w);
    addTearDown(() => ActiveWork.forgetStopped('wait-card-1'));

    await tester.pumpWidget(
      const MaterialApp(home: Scaffold(body: PhoneQueueTransferCard())),
    );
    await tester.pump();

    expect(find.text('Hàng chờ trên điện thoại (1)'), findsOneWidget);
    expect(find.text('Video đang chờ trên điện thoại'), findsOneWidget);
    expect(find.text('Máy tính làm thay (1)'), findsOneWidget);
  });
}

class _RecordingHandler implements PcSyncHandler {
  _RecordingHandler(this.jobs);
  final List<PcJob> jobs;

  @override
  String get name => 'Test PC';

  @override
  Future<int> addJobs(List<PcJob> list) async {
    jobs.addAll(list);
    return list.length;
  }

  @override
  Future<void> forget(List<String> ids) async {}

  @override
  Future<SavedSubs?> result(String id) async => null;

  @override
  Future<List<PcJobStatus>> status(List<String> ids) async => const [];
}
