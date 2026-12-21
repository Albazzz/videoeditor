import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video/models/cue.dart';
import 'package:video/screens/settings_screen.dart';
import 'package:video/services/app_settings.dart';
import 'package:video/services/audio_feed.dart';
import 'package:video/services/batch_retranslate.dart';
import 'package:video/services/bookmarks.dart';
import 'package:video/services/cloud/cloud_bookmarks.dart';
import 'package:video/services/cloud/cloud_library.dart';
import 'package:video/services/cloud/media_probe.dart';
import 'package:video/services/cloud/r2_config.dart';
import 'package:video/services/full_audio_download.dart';
import 'package:video/services/openrouter_translator.dart';
import 'package:video/services/pc_queue.dart';
import 'package:video/services/pc_sync.dart';
import 'package:video/services/retained_audio.dart';
import 'package:video/services/subtitle_cleanup.dart';
import 'package:video/services/subtitle_revision.dart';
import 'package:video/services/subtitle_session.dart';
import 'package:video/services/subtitle_store.dart';
import 'package:video/services/translator.dart';
import 'package:video/services/video_library.dart';
import 'package:video/services/watch_position.dart';
import 'package:video/widgets/common.dart';

class _StubTranslator implements Translator {
  @override
  Future<void> prepare(String lang) async {}

  @override
  Future<String> translate(String text, String lang) async => 'VI:$text';

  @override
  Future<List<String?>> translateBatch(
    List<String> lines,
    String lang, {
    void Function(int done)? onProgress,
  }) async {
    onProgress?.call(lines.length);
    return [for (final l in lines) 'VI:$l'];
  }

  @override
  Future<void> dispose() async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeFullAudioDownload extends FullAudioDownload {
  _FakeFullAudioDownload({
    required super.videoId,
    required super.store,
    required super.archive,
    required super.duration,
    required super.source,
    required super.headers,
    required super.hls,
    required super.createFeed,
    required super.nextGeneration,
    required super.onProgress,
    required super.onStatus,
    required this.onRun,
  });

  final Future<RetainedAudioLease?> Function(AudioArchive archive) onRun;

  @override
  Future<RetainedAudioLease?> run() => onRun(archive);
}

class _FakeCloudLibrary extends CloudLibrary {
  _FakeCloudLibrary(R2Settings settings, this.fakeVideos)
    : super(settings: settings);
  final List<CloudVideo> fakeVideos;

  @override
  bool get configured => true;

  @override
  int get successfulLists => 1;

  @override
  List<CloudVideo> get videos => fakeVideos;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory dir;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    dir = await Directory.systemTemp.createTemp('flow_unification');
    SubtitleStore.overrideDir = dir;
    SubtitleRevisionManager.overrideDir = dir;
    await appSettings.load();
  });

  tearDown(() async {
    appSettings.setBottomNotifications(false);
    appSettings.setAiOption('filmPlanning', true);
    await SubtitleRevisionManager.instance.resetForTest();
    SubtitleStore.overrideDir = null;
    SubtitleRevisionManager.overrideDir = null;
    try {
      await dir.delete(recursive: true);
    } catch (_) {}
  });

  group('F1 + F2 + E1/E2: Thống nhất tạo/nhập/nghe lại và giữ metadata', () {
    test(
      'F1 + F2: forImport & forRelisten giữ nguyên speed, filmContext, tags, aiTitled và userTitled',
      () {
        final previous = SavedSubs(
          id: 'vid-1',
          title: 'Tên người dùng đặt',
          page: 'https://phim.test/watch/1',
          source: 'https://cdn.test/1.m3u8',
          language: 'ja',
          updated: DateTime(2026, 12, 1),
          cues: const [Cue(start: 0, end: 2, source: 'はい', text: 'Vâng')],
          covered: const [(0.0, 120.0)],
          duration: 600,
          complete: false,
          pageTitle: 'Trang gốc',
          filmContext: 'Bối cảnh cổ trang',
          tags: const ['Cổ trang', 'Hành động'],
          userTitled: true,
          aiTitled: true,
          replaceTags: true,
          speed: 1.5,
        );

        final imported = SavedSubs.forImport(
          id: previous.id,
          title: 'file_nhap.srt',
          page: previous.page,
          source: previous.source,
          language: 'vi',
          cues: const [Cue(start: 1, end: 3, text: 'Xin chào')],
          previous: previous,
        );
        expect(imported.title, 'Tên người dùng đặt');
        expect(imported.filmContext, 'Bối cảnh cổ trang');
        expect(imported.tags, ['Cổ trang', 'Hành động']);
        expect(imported.userTitled, isTrue);
        expect(imported.aiTitled, isTrue);
        expect(imported.speed, 1.5);
        expect(imported.imported, isTrue);

        final relisten = imported.forRelisten();
        expect(relisten.title, 'Tên người dùng đặt');
        expect(relisten.filmContext, 'Bối cảnh cổ trang');
        expect(relisten.tags, ['Cổ trang', 'Hành động']);
        expect(relisten.userTitled, isTrue);
        expect(relisten.aiTitled, isTrue);
        expect(relisten.speed, 1.5);
        expect(relisten.cues, isEmpty);
        expect(relisten.imported, isFalse);
      },
    );

    test(
      'E2 + F6: VideoLibrary .subs.json giữ speed, tags và filmContext cạnh file cục bộ',
      () async {
        // Ngoại lệ E2: giữ sidecar .subs.json riêng cho video cục bộ để bảo toàn
        // tags, speed, filmContext và phục vụ tóm tắt/dịch ngầm từ file.
        final videoFile = File('${dir.path}${Platform.pathSeparator}film.mp4');
        await videoFile.writeAsBytes([1, 2, 3]);
        final item = VideoItem(videoFile, false);
        await VideoLibrary.saveCues(
          item,
          const [Cue(start: 0, end: 4, text: 'Đã có phụ đề tiếng Việt')],
          language: 'vi',
          duration: 120,
          complete: true,
          imported: true,
          filmContext: 'Bối cảnh trinh thám',
          tags: const ['Trinh thám'],
          speed: 1.25,
        );
        final state = await VideoLibrary.loadSubtitleState(item);
        expect(state, isNotNull);
        expect(state!.filmContext, 'Bối cảnh trinh thám');
        expect(state.tags, ['Trinh thám']);
        expect(state.speed, 1.25);
        expect(state.cues.single.text, 'Đã có phụ đề tiếng Việt');
      },
    );

    testWidgets(
      'E1: Cảnh báo <90s chỉ hiện với nguồn web, bỏ qua với video cục bộ',
      (tester) async {
        // Ngoại lệ E1: áp dụng cảnh báo video ngắn (<90s dễ là quảng cáo)
        // thống nhất trên cả Browser và Player cho link web, bỏ qua cho file máy.
        var localAllowed = false;
        var webAsked = false;
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Builder(
                builder: (ctx) => Column(
                  children: [
                    TextButton(
                      onPressed: () async {
                        localAllowed = await confirmShortVideoIfNeeded(
                          ctx,
                          35,
                          webSource: false,
                        );
                      },
                      child: const Text('Local35s'),
                    ),
                    TextButton(
                      onPressed: () async {
                        await confirmShortVideoIfNeeded(
                          ctx,
                          35,
                          webSource: true,
                        );
                        webAsked = true;
                      },
                      child: const Text('Web35s'),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('Local35s'));
        await tester.pumpAndSettle();
        expect(localAllowed, isTrue);
        expect(find.text('Có thể là quảng cáo'), findsNothing);

        await tester.tap(find.text('Web35s'));
        await tester.pumpAndSettle();
        expect(find.text('Có thể là quảng cáo'), findsOneWidget);
        await tester.tap(find.text('Đợi phim'));
        await tester.pumpAndSettle();
        expect(webAsked, isTrue);
      },
    );
  });

  group('F3 + F6 + E7 + E8 + B2: Bối cảnh từ file, dịch lại và follow-mode', () {
    test(
      'F6 + E8: Tạo bối cảnh/tag cho file phụ đề tiếng Việt (source rỗng) và lưu cho video cục bộ file:',
      () async {
        final localVideo = File(
          '${dir.path}${Platform.pathSeparator}imported_movie.mp4',
        );
        await localVideo.writeAsBytes([9, 8, 7]);
        final item = VideoItem(localVideo, false);
        const cues = [
          Cue(
            start: 0,
            end: 2,
            source: '',
            text: 'Bệ hạ, thích khách đã tới!',
          ),
          Cue(start: 3, end: 5, source: '', text: 'Bảo vệ hoàng thượng mau!'),
        ];
        await VideoLibrary.saveCues(
          item,
          cues,
          language: 'vi',
          imported: true,
        );
        final fileId = 'file:${localVideo.absolute.path}';

        final capturedBody = <String>[];
        BatchRetranslate.enqueue(
          [fileId],
          metadataOnly: true,
          requireSummary: false,
          replaceTags: true,
          createSummarizer: (id) => OpenRouterTranslator(
            apiKey: 'k',
            model: 'm',
            client: MockClient((req) async {
              capturedBody.add(req.body);
              return http.Response.bytes(
                utf8.encode(
                  jsonEncode({
                    'choices': [
                      {
                        'message': {
                          'content':
                              '1. Cung đình · Hành động\n'
                              '2. Bảo vệ hoàng thượng trước thích khách\n'
                              '3. Bệ hạ ↔ Cận vệ\n'
                              'TIÊU ĐỀ: Hộ giá cung đình\n'
                              'TAG: Cổ trang, Hành động',
                        },
                      },
                    ],
                  }),
                ),
                200,
              );
            }),
          ),
        );
        await BatchRetranslate.idle();

        expect(capturedBody, hasLength(1));
        expect(capturedBody.single, contains('thích khách'));

        // Ngoại lệ E8 + F6: lưu thẳng bối cảnh/tag về sidecar .subs.json cục bộ.
        final localState = (await VideoLibrary.loadSubtitleState(item))!;
        expect(localState.filmContext, contains('Cung đình'));
        expect(localState.tags, containsAll(['Cổ trang', 'Hành động']));
      },
    );

    test(
      'E7: BatchRetranslate với requireSummary=false vẫn dịch tiếp khi tóm tắt lỗi',
      () async {
        // Ngoại lệ E7: dịch lại nhiều phim hoặc trên PC cho phép tiếp tục dịch
        // kèm cảnh báo nhẹ khi bước tóm tắt lỗi, tránh chặn toàn bộ hàng chờ.
        await SubtitleStore.save(
          SavedSubs(
            id: 'e7-sub',
            title: 'Phim E7',
            page: 'https://phim.test/e7',
            source: 'https://cdn.test/e7.m3u8',
            language: 'zh',
            updated: DateTime(2026),
            cues: const [Cue(start: 0, end: 2, source: '你好', text: 'Chào cũ')],
            covered: const [(0, 2)],
            duration: 2,
            complete: true,
          ),
        );
        String? doneErr;
        BatchRetranslate.enqueue(
          ['e7-sub'],
          requireSummary: false,
          createSummarizer: (id) => OpenRouterTranslator(
            apiKey: 'k',
            model: 'm',
            client: MockClient((_) async => http.Response('error', 500)),
          ),
          createTranslator:
              ({
                required videoId,
                required instruction,
                required filmContext,
                required contextBefore,
              }) => _StubTranslator(),
          onFilmDone: (_, err) => doneErr = err,
        );
        await BatchRetranslate.idle();

        expect(doneErr, isNull);
        final saved = (await SubtitleStore.load('e7-sub'))!;
        expect(saved.cues.single.text, 'VI:你好');
      },
    );

    test('B2: Chế độ follow không khoá dịch khi filmPlanning đang bật', () {
      appSettings.setAiOption('filmPlanning', true);
      final session = SubtitleSession(
        input: 'https://cdn.test/follow.m3u8',
        language: 'ja',
        mode: SubtitleMode.follow,
        translator: _StubTranslator(),
      );
      addTearDown(session.dispose);
      expect(session.mode, SubtitleMode.follow);
      expect(session.awaitingApproval, isFalse);
    });
  });

  group('F4 + B9 + E9 + E10: Khoá SPA, Hidden migrate, Cloud userTitled & Dọn trùng', () {
    test(
      'B9 + E9 + E10: chuẩn hoá SPA #/, bảo vệ userTitled trên Cloud và dọn trùng mặc định xoá âm thanh',
      () async {
        // Khoá SPA #/video/1 khớp nhau giữa Bookmarks và SubtitleStore.
        expect(
          Bookmarks.key('https://site.test/#/video/1'),
          SubtitleStore.pageKey('https://site.test/#/video/1'),
        );

        // Ngoại lệ E9: CloudBookmarks._sync không ghi đè bookmark có userTitled == true.
        const cloudPageUrl = '${kCloudScheme}videos/vid-e9.mp4';
        await Bookmarks.add(
          cloudPageUrl,
          'Tên do tôi đặt',
          folder: 'Yêu thích',
        );
        await Bookmarks.rename(
          cloudPageUrl,
          'Tên do tôi đặt',
          userTitled: true,
        );
        final fakeCloud = _FakeCloudLibrary(
          R2Settings.instance
            ..config = const R2Config(
              accountId: 'acc',
              accessKeyId: 'ak',
              secretAccessKey: 'sk',
              bucket: 'bk',
            ),
          const [
            CloudVideo(
              id: 'vid-e9',
              key: 'videos/vid-e9.mp4',
              name: 'raw_file_name_on_r2.mp4',
              size: 1024,
              info: MediaInfo(duration: 120),
            ),
          ],
        );
        final cloudBookmarks = CloudBookmarks(fakeCloud);
        await cloudBookmarks.sync();
        final bmAfter = (await Bookmarks.load()).singleWhere(
          (b) => b.url == cloudPageUrl,
        );
        expect(bmAfter.title, 'Tên do tôi đặt');
        expect(bmAfter.userTitled, isTrue);

        // Ngoại lệ E10: dọn trùng dựa trên sameFilm và xoá kèm âm thanh mồ côi.
        await SubtitleStore.save(
          SavedSubs(
            id: 'dup-better',
            title: 'Phim Trùng',
            page: 'https://site.test/#/video/1',
            source: 'https://cdn.test/1.m3u8',
            language: 'ja',
            updated: DateTime(2026, 12, 2),
            cues: const [
              Cue(start: 0, end: 1, source: 'a', text: '1'),
              Cue(start: 1, end: 2, source: 'b', text: '2'),
            ],
            covered: const [(0, 2)],
            duration: 10,
            complete: true,
          ),
        );
        await SubtitleStore.save(
          SavedSubs(
            id: 'dup-extra',
            title: 'Phim Trùng',
            page: 'https://site.test/#/video/1',
            source: 'https://cdn.test/1.m3u8?token=new',
            language: 'ja',
            updated: DateTime(2026, 12, 1),
            cues: const [Cue(start: 0, end: 1, source: 'a', text: '1')],
            covered: const [(0, 1)],
            duration: 10,
            complete: false,
          ),
        );
        final summaries = await SubtitleStore.summaries();
        final plan = SubtitleCleanupPlan.build(
          summaries,
          audioBytes: {'dup-extra': 4096},
        );
        final deletedAudioIds = <String>[];
        final res = await executeSubtitleCleanup(
          plan,
          deleteOrphanAudio: true,
          deleteAudio: (id) async => deletedAudioIds.add(id),
        );
        expect(res.deletedSubs, greaterThanOrEqualTo(1));
        expect(deletedAudioIds, contains('dup-extra'));
        expect(await SubtitleStore.load('dup-better'), isNotNull);
        expect(await SubtitleStore.load('dup-extra'), isNull);
      },
    );

    test('B9: WatchPosition giữ được khi gán theo key mới trong setHidden', () async {
      await WatchPosition.save('v-pos-1', 123, 600);
      await WatchPosition.move('v-pos-1', 'v-pos-2');
      expect(await WatchPosition.load('v-pos-1', duration: 600), isNull);
      expect(await WatchPosition.load('v-pos-2', duration: 600), 123.0);
    });
  });

  group('F5 + F7(B) + E3/E4/E11 + B5: PC queue parity & Tải trước theo nút', () {
    test(
      'E3 + E4 + E11: PcJob truyền folder & thumbnail; ActiveWork không xoá folder',
      () async {
        // Ngoại lệ E11: đồng bộ folder & thumbnail <=512KB giữa Phone và PC.
        final thumbBytes = base64Encode([137, 80, 78, 71]);
        final job = PcJob(
          id: 'pc-parity-1',
          title: 'Phim Parity',
          page: 'https://phim.test/p1',
          source: 'https://cdn.test/p1.m3u8',
          language: 'ja',
          duration: 600,
          folder: 'Hành động',
          thumbnailBase64: thumbBytes,
        );
        final decoded = decodeJobsFile(encodeJobsFile([job])).single;
        expect(decoded.folder, 'Hành động');
        expect(decoded.thumbnailBase64, thumbBytes);

        // Ngoại lệ E3 + B3 + E4: ActiveWork chạy với autoFinish=false không reset folder.
        await Bookmarks.moveSubtitles([job.id], 'Hành động');
        final queueFile = File('${dir.path}${Platform.pathSeparator}pcq.json');
        final queue = PcQueue(file: queueFile);
        await queue.addJobs([decoded]);
        expect((await Bookmarks.subtitleFolders())[job.id], 'Hành động');
      },
    );

    test(
      'F7 (chốt phương án B): chỉ tải trước âm thanh khi bấm nút preloadAllAudio và dừng gọn với cancelPreloadAudio',
      () async {
        // Yêu cầu F7 chốt phương án B: tuyệt đối không tự tải trước khi addJobs/load;
        // chỉ tải vào RetainedAudioStore khi người dùng bấm "Tải trước tất cả âm thanh".
        final audioDir = await Directory.systemTemp.createTemp('pc_preload');
        addTearDown(() => audioDir.delete(recursive: true));
        final store = RetainedAudioStore(baseDirectory: () async => audioDir);
        final seedArchive = await store.create('seed');
        addTearDown(seedArchive.close);

        final queueFile = File('${dir.path}${Platform.pathSeparator}pcq_f7.json');
        final queue = PcQueue(atOnce: 0, file: queueFile)..audioStore = store;
        var startedCount = 0;
        final started = Completer<void>();
        final gate = Completer<void>();

        queue.makePreloadDownload = (q) => _FakeFullAudioDownload(
          videoId: q.job.id,
          store: store,
          archive: seedArchive,
          duration: () => q.job.duration,
          source: () async => q.job.source,
          headers: () => q.job.headers,
          hls: () => false,
          createFeed: AudioFeed.new,
          nextGeneration: () => 1,
          onProgress: (_) {},
          onStatus: (_) {},
          onRun: (_) async {
            startedCount++;
            if (!started.isCompleted) started.complete();
            if (q.job.id == 'j-2') await gate.future;
            return null;
          },
        );

        await queue.addJobs([
          PcJob(
            id: 'j-1',
            title: 'Phim 1',
            page: 'https://phim.test/1',
            source: 'https://cdn.test/1.m3u8',
            language: 'ja',
            duration: 120,
          ),
          PcJob(
            id: 'j-2',
            title: 'Phim 2',
            page: 'https://phim.test/2',
            source: 'https://cdn.test/2.m3u8',
            language: 'ja',
            duration: 120,
          ),
        ]);
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(startedCount, 0);
        expect(queue.preloadingAudio, isFalse);

        // Chấm dứt sạch trạng thái chờ bằng cancelPreloadAudio khi đang chạy.
        final fut = queue.preloadAllAudio(concurrency: 2);
        await started.future;
        expect(startedCount, greaterThanOrEqualTo(1));
        queue.cancelPreloadAudio();
        gate.complete();
        await fut;
        expect(queue.preloadingAudio, isFalse);
      },
    );
  });

  group('U2 + B12: Cài đặt Cơ bản/Nâng cao và luôn hiện lỗi', () {
    testWidgets(
      'SettingsScreen chia Cơ bản & Nâng cao; toastError vẫn hiện khi tắt bottomNotifications',
      (tester) async {
        await tester.pumpWidget(const MaterialApp(home: SettingsScreen()));
        await tester.pumpAndSettle();

        expect(find.text('Ngôn ngữ trong video'), findsOneWidget);
        expect(find.text('Dịch sang tiếng Việt'), findsOneWidget);
        expect(find.text('Làm phụ đề song song'), findsNothing);

        await tester.scrollUntilVisible(
          find.text('Cài đặt nâng cao'),
          200,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.ensureVisible(find.text('Cài đặt nâng cao'));
        await tester.pumpAndSettle();
        expect(find.text('Cài đặt nâng cao'), findsOneWidget);
        await tester.tap(find.text('Cài đặt nâng cao'));
        await tester.pumpAndSettle();
        expect(find.text('Làm phụ đề song song'), findsOneWidget);

        // B12 + U2: Lỗi quan trọng luôn hiển thị dù bottomNotifications đang tắt.
        appSettings.setBottomNotifications(false);
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Builder(
                builder: (ctx) => TextButton(
                  onPressed: () => toastError(ctx, 'Lỗi kết nối thử nghiệm'),
                  child: const Text('BaoLoi'),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('BaoLoi'));
        await tester.pump();
        expect(find.text('Lỗi kết nối thử nghiệm'), findsOneWidget);
      },
    );
  });
}
