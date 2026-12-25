import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video/models/cue.dart';
import 'package:video/services/active_work.dart';
import 'package:video/services/app_settings.dart';
import 'package:video/services/audio_feed.dart';
import 'package:video/services/full_audio_download.dart';
import 'package:video/services/open_page.dart';
import 'package:video/services/openrouter_translator.dart';
import 'package:video/services/pc_queue.dart';
import 'package:video/services/pc_sync.dart';
import 'package:video/services/retained_audio.dart';
import 'package:video/services/subtitle_session.dart';
import 'package:video/services/subtitle_store.dart';
import 'package:video/services/translator.dart';
import 'package:video/widgets/subtitle_resume.dart';

import 'support/pcm_audio.dart';

List<Cue> _lines(int n, [String text = 'Câu']) => [
  for (var i = 0; i < n; i++)
    Cue(start: i * 2.0, end: i * 2.0 + 1.5, source: 'src $i', text: '$text $i'),
];

SavedSubs _film(String id, {int lines = 5, String page = ''}) => SavedSubs(
  id: id,
  title: 'Phim $id',
  page: page.isEmpty ? 'https://a.example/$id' : page,
  source: 'https://cdn.example/$id.mp4',
  language: 'ja',
  updated: DateTime(2026, 12, 1),
  cues: _lines(lines),
  covered: const [(0, 100)],
  duration: 100,
  complete: true,
  filmContext: 'Bối cảnh cũ',
  tags: const ['Hài'],
  rating: 4,
);

/// Breaks off after [each] seconds of new audio, until [total] is there.
class _BreakingFeed extends AudioFeed {
  _BreakingFeed(this.each, this.total, this.starts);
  final double each, total;
  final List<double> starts;
  @override
  Future<void> start({
    required String input,
    required String outDir,
    Map<String, String> headers = const {},
    double startSec = 0,
    double? lengthSec,
    bool hls = false,
  }) async {
    starts.add(startSec);
    final left = total - startSec;
    await writeAudioChunks(outDir, left < each ? left : each);
    if (left > each) error = 'Connection reset by peer';
    done = true;
  }

  @override
  Future<void> stop() async {}
}

http.Response _answer(String content) => http.Response.bytes(
  utf8.encode(
    jsonEncode({
      'choices': [
        {
          'message': {'content': content},
        },
      ],
    }),
  ),
  200,
);

OpenRouterTranslator _ai(List<String> asked) => OpenRouterTranslator(
  apiKey: 'k',
  model: 'mistral/mistral-small',
  summaryModel: kDefaultSummaryModel,
  gatherFor: Duration.zero,
  holdFor: Duration.zero,
  client: MockClient((req) async {
    final body = jsonDecode(req.body) as Map<String, Object?>;
    final sys = ((body['messages'] as List).first as Map)['content'] as String;
    final summary = sys.contains('Xưng hô lẫn nhau');
    asked.add(summary ? 'summary' : 'lines');
    return _answer(summary ? 'Tóm tắt' : jsonEncode({'1': 'Đã dịch'}));
  }),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  late Directory dir;
  late RetainedAudioStore audio;
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    OpenRouterTranslator.resetRateLimits();
    await appSettings.load();
    ActiveWork.stopped.value = const [];
    dir = await Directory.systemTemp.createTemp('vsub_safe_redo_');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (_) async => dir.path,
        );
    SubtitleStore.overrideDir = dir;
    audio = RetainedAudioStore(
      baseDirectory: () async => Directory('${dir.path}/audio'),
    );
  });
  tearDown(() async {
    SubtitleStore.overrideDir = null;
    for (var i = 0; i < 20; i++) {
      try {
        if (await dir.exists()) await dir.delete(recursive: true);
        break;
      } on FileSystemException {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
    }
  });

  group('the old lines are kept when a film is made again', () {
    test('put aside, then back with title, tags and rating', () async {
      await SubtitleStore.save(_film('a', lines: 500));
      final empty = await SubtitleStore.startOver('a');
      expect(empty!.cues, isEmpty);
      expect(empty.filmContext, 'Bối cảnh cũ');
      expect((await SubtitleStore.load('a'))!.cues, isEmpty);
      expect((await SubtitleStore.backupOf('a'))!.cues, hasLength(500));

      // Made again a second time before any new line: still there.
      await SubtitleStore.startOver('a', fromPage: true);
      expect((await SubtitleStore.load('a'))!.filmContext, isEmpty);
      final edited = (await SubtitleStore.load('a'))!.withRating(2);
      await SubtitleStore.save(edited);

      expect(await SubtitleStore.restoreBackup('a'), isTrue);
      final back = (await SubtitleStore.load('a'))!;
      expect(back.cues, hasLength(500));
      expect(back.rating, 2, reason: 'changed since: the newer one stays');
      expect(back.tags, ['Hài']);
      expect(await SubtitleStore.restoreBackup('a'), isFalse);
    });

    test('restoring over new lines can be undone the same way', () async {
      await SubtitleStore.save(_film('a', lines: 3));
      final empty = await SubtitleStore.startOver('a');
      await SubtitleStore.save(empty!.withCues(_lines(7, 'Mới')));
      await SubtitleStore.restoreBackup('a');
      expect((await SubtitleStore.load('a'))!.cues, hasLength(3));
      await SubtitleStore.restoreBackup('a');
      expect((await SubtitleStore.load('a'))!.cues, hasLength(7));
    });

    test('an autosave of the stopped work cannot write over them', () async {
      await SubtitleStore.save(_film('a'));
      final before = SubtitleStore.epochOf('a');
      await SubtitleStore.startOver('a');
      await SubtitleStore.save(_film('a', lines: 1), ifEpoch: before);
      expect((await SubtitleStore.load('a'))!.cues, isEmpty);
    });

    test('work that ends without a line gives them back', () async {
      await SubtitleStore.save(_film('a'));
      await SubtitleStore.startOver('a');
      await SubtitleStore.dropEmpty('a');
      expect((await SubtitleStore.load('a'))!.cues, hasLength(5));
      await SubtitleStore.save(_film('new', lines: 0));
      await SubtitleStore.dropEmpty('new');
      expect(await SubtitleStore.load('new'), isNull);
    });

    test('deleting the film deletes them too', () async {
      await SubtitleStore.save(_film('a'));
      await SubtitleStore.startOver('a');
      await SubtitleStore.delete('a');
      expect(await SubtitleStore.backupOf('a'), isNull);
    });
  });

  test('lists stay right without looking at every film again', () async {
    for (var i = 0; i < 5; i++) {
      await SubtitleStore.save(
        _film('f$i').copyWith(updated: DateTime(2026, 12, 1 + i)),
      );
    }
    expect((await SubtitleStore.summaries()).first.id, 'f4');
    // Removed behind the store's back: a cached list still has it.
    await File('${dir.path}/subs/f3.jsonz').delete();
    await SubtitleStore.save(_film('f0', lines: 9).withTags(const ['Mới']));
    final after = await SubtitleStore.summaries();
    expect(after.map((s) => s.id), ['f0', 'f4', 'f3', 'f2', 'f1']);
    expect(after.first.lines, 9);
    await SubtitleStore.delete('f4');
    expect((await SubtitleStore.summaries()).map((s) => s.id), [
      'f0',
      'f3',
      'f2',
      'f1',
    ]);
  });

  group('a file imported on a saved page', () {
    const page = 'https://phim.example/abc';
    Future<void> import({double duration = 0}) => SubtitleStore.save(
      SavedSubs.forImport(
        id: SubtitleStore.idForVideo(page, ''),
        title: 'Tên đã đổi',
        page: page,
        source: '',
        language: 'vi',
        cues: const [
          Cue(start: 1, end: 2, text: 'a', source: ''),
          Cue(start: 7000, end: 7080, text: 'b', source: ''),
        ],
        duration: duration,
        pageTitle: 'Tên đã đổi',
      ),
    );
    Future<SavedSubs?> play(double length, [String at = page]) =>
        SubtitleStore.loadVideo(
          at,
          'https://cdn.example/v.mp4',
          duration: length,
          pageTitle: 'Tên của trang',
        );

    test('shows when the film plays, not on an advert or other page', () async {
      await import();
      expect(await play(30), isNull);
      expect(await play(7200, 'https://phim.example/khac'), isNull);
      expect((await play(7200))?.cues, hasLength(2));
    });

    test('also those imported before, with a guessed length', () async {
      await import(duration: 7080);
      expect((await play(7200))?.cues, hasLength(2));
    });
  });

  test('"Làm tiếp" reaches only the episode it was asked for', () {
    requestResume('https://phim.example/#/tap-1');
    expect(takeResume('https://phim.example/#/tap-2'), isFalse);
    expect(takeResume('https://phim.example/#/tap-1'), isTrue);
    requestResume('https://phim.example/1');
    askedPageLasts = Duration.zero;
    addTearDown(() => askedPageLasts = const Duration(hours: 2));
    expect(takeResume('https://phim.example/1'), isFalse, reason: 'too late');
  });

  test('a source that breaks off but moves on is fetched to the end', () async {
    final starts = <double>[];
    final archive = await audio.create('b', duration: 320);
    final job = FullAudioDownload(
      videoId: 'b',
      store: audio,
      archive: archive,
      duration: () => 320,
      source: () async => 'v.mp4',
      retryDelay: Duration.zero,
      headers: () => const {},
      hls: () => false,
      createFeed: () => _BreakingFeed(40, 320, starts),
      nextGeneration: () => starts.length + 1,
      onProgress: (_) {},
      onStatus: (_) {},
    );
    final lease = await job.run();
    expect(starts.length, 8, reason: 'far more than three interruptions');
    expect(lease!.availability(duration: 320).complete, isTrue);
    await lease.close();
    await archive.close();
  });

  test('cloud and library films are remembered when stopped', () async {
    for (final (id, page) in [
      ('cloud', 'vsub-cloud:a.mp4'),
      ('file:C:/a.mp4', ''),
    ]) {
      final session = SubtitleSession(
        input: 'in-$id',
        videoId: id,
        language: 'ja',
        translator: PassthroughTranslator(),
        initialCues: _lines(2),
        initialCovered: const [(0, 4)],
        retainedAudio: audio,
      );
      ActiveWork.begin(
        id,
        'Phim',
        session,
        saver: page.isEmpty
            ? null
            : SessionSaver(
                session: session,
                page: page,
                title: 'Phim',
                source: 'in-$id',
                videoId: id,
              ),
        onSave: page.isEmpty ? (_) async {} : null,
      );
      await ActiveWork.stop(session);
      expect(ActiveWork.stopped.value.first.id, id);
    }
    final hidden = SubtitleSession(
      input: 'h',
      videoId: 'file:hidden',
      language: 'ja',
      translator: PassthroughTranslator(),
      initialCues: _lines(2),
      retainedAudio: audio,
    );
    ActiveWork.begin(
      'file:hidden',
      'Ẩn',
      hidden,
      onSave: (_) async {},
      hidden: true,
    );
    await ActiveWork.stop(hidden);
    expect(ActiveWork.stopped.value.any((w) => w.id == 'file:hidden'), isFalse);
  });

  testWidgets('"Làm tiếp tất cả" opens only pages that miss audio', (t) async {
    openPagesRequest.value = null;
    appSettings.setBottomNotifications(true);
    late BuildContext context;
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (c) {
              context = c;
              return const SizedBox();
            },
          ),
        ),
      ),
    );
    await t.runAsync(() async {
      await SubtitleStore.save(_film('xong'));
      await SubtitleStore.save(
        _film('thieu').copyWith(covered: const [(0, 10)], complete: false),
      );
      await resumeManySubtitles(context, [
        (id: 'xong', page: 'https://a.example/xong'),
        (id: 'thieu', page: 'https://a.example/thieu'),
      ], audioStore: audio);
    });
    await t.pump();
    expect(openPagesRequest.value, ['https://a.example/thieu']);
    expect(find.textContaining('mở 1 trang còn thiếu'), findsOneWidget);
    expect(takeResume('https://a.example/thieu'), isTrue);
  });

  test('the computer goes on while a film waits to be approved', () async {
    final queue = PcQueue(file: File('${dir.path}/q.json'))..audioStore = audio;
    final asked = <String>[];
    queue.makeSession = (job) => SubtitleSession(
      input: job.source,
      videoId: job.id,
      language: 'en',
      translator: _ai(asked),
      retainedAudio: audio,
      temporaryDirectory: () async => dir,
      retainedOnly: true,
      requireApproval: true,
      initialCovered: const [(0, 100)],
      initialCues: const [
        Cue(start: 1, end: 2, text: 'Hello there', source: 'Hello there'),
      ],
    );
    for (final id in ['f1', 'f2']) {
      final archive = await audio.create(id);
      final run = await archive.createRun(1, 0);
      await writeAudioChunks(run.path, 100);
      await archive.close();
    }
    await queue.addJobs([
      for (final id in ['f1', 'f2'])
        PcJob(
          id: id,
          page: 'vsub-pc:$id',
          source: '$id.mp4',
          title: id,
          duration: 100,
        ),
    ]);
    Future<void> until(bool Function() ok) async {
      for (var i = 0; i < 800 && !ok(); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(ok(), isTrue, reason: [for (final q in queue.items) '${q.state} ${q.detail} ${q.session?.activity} ${q.session?.status} ${q.session?.awaitingApproval}'].join('|'));
    }

    await until(
      () => queue.items.every((q) => q.session?.awaitingApproval ?? false),
    );
    expect(asked, ['summary', 'summary'], reason: 'nothing translated yet');
    final seen = <SessionActivity>[];
    final first = queue.items.first.session!;
    first.addListener(() => seen.add(first.activity));
    for (final q in queue.items) {
      q.session!.approveContext();
    }
    expect(seen.first, SessionActivity.working, reason: 'not done yet');
    await until(() => queue.items.every((q) => q.state == PcJobState.done));
    await until(() => ActiveWork.all.value.isEmpty);
    expect((await SubtitleStore.load('f2'))!.cues.single.text, 'Đã dịch');
    // The queue writes itself down once more after the last film.
    await Future<void>.delayed(const Duration(milliseconds: 500));
    queue.dispose();
  });

  test('a computer job made again keeps folder, picture and speed', () async {
    final file = File('${dir.path}/q.json');
    final queue = PcQueue(atOnce: 0, file: file)..audioStore = audio;
    await SubtitleStore.save(_film('p').copyWith(speed: 1.5));
    await queue.addJobs([
      PcJob(
        id: 'p',
        page: 'https://a.example/p',
        source: 'https://cdn.example/p.mp4',
        folder: 'Phim hay',
        cues: _lines(4),
      ),
    ]);
    expect((await SubtitleStore.load('p'))!.speed, 1.5);
    await queue.again('p', mode: PcRunMode.redo);
    expect(queue.items.single.job.folder, 'Phim hay');
    expect((await SubtitleStore.backupOf('p'))!.cues, hasLength(4));
    // Stopped before anything new: the lines are back.
    await queue.stopJob('p');
    expect((await SubtitleStore.load('p'))!.cues, hasLength(4));
    expect(File('${file.path}.tmp').existsSync(), isFalse);
    final again = PcQueue(atOnce: 0, file: file)..audioStore = audio;
    await again.load();
    expect(again.items.single.job.folder, 'Phim hay');
    queue.dispose();
    again.dispose();
  });

  test('asking for a summary early still waits for approval', () async {
    final asked = <String>[];
    final s = SubtitleSession(
      input: 'v.mp4',
      language: 'en',
      translator: _ai(asked),
      requireApproval: true,
      initialCues: const [
        Cue(start: 1, end: 2, text: 'Hello there', source: 'Hello there'),
      ],
    );
    await s.summarizeNow();
    expect(s.awaitingApproval, isTrue);
    expect(s.filmContext, 'Tóm tắt');
    expect(asked, ['summary']);
    s.approveContext();
    expect(s.awaitingApproval, isFalse);
    s.dispose();
  });
}
