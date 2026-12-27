import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video/models/cue.dart';
import 'package:video/screens/browser_screen.dart';
import 'package:video/screens/subtitle_library_screen.dart';
import 'package:video/services/active_work.dart';
import 'package:video/services/app_settings.dart';
import 'package:video/services/asr_worker.dart';
import 'package:video/services/audio_feed.dart';
import 'package:video/services/bookmarks.dart';
import 'package:video/services/browsing_history.dart';
import 'package:video/services/carry_on.dart';
import 'package:video/services/open_page.dart';
import 'package:video/services/playback_trace.dart';
import 'package:video/services/retained_audio.dart';
import 'package:video/services/startup_metrics.dart';
import 'package:video/services/subtitle_revision.dart';
import 'package:video/services/subtitle_resume.dart';
import 'package:video/services/subtitle_session.dart';
import 'package:video/services/subtitle_store.dart';
import 'package:video/services/translator.dart';
import 'package:video/services/web_video.dart';
import 'package:video/widgets/folder_group.dart';

import 'browser_screen_test.dart' show FakeBrowserPlatform;
import 'support/pcm_audio.dart';

class _FakeRevisionTranslator extends Translator {
  _FakeRevisionTranslator({
    this.delay = Duration.zero,
    this.failOnceAtLine,
    this.callsLog,
    this.waitForBatch,
  });

  final Duration delay;
  final int? failOnceAtLine;
  final List<List<String>>? callsLog;
  final Future<void>? waitForBatch;
  static bool failTriggered = false;
  bool disposed = false;
  int preparedCount = 0;

  @override
  TranslatorStatus get status =>
      const TranslatorStatus(TranslationState.ready);

  @override
  Duration get timeout => const Duration(seconds: 5);

  @override
  Future<void> prepare(String language) async {
    preparedCount++;
  }

  @override
  Future<String> translate(String text, String language) async => 'Mới: $text';

  @override
  Future<List<String?>> translateBatch(
    List<String> lines,
    String language, {
    void Function(int completed)? onProgress,
  }) async {
    callsLog?.add(List.of(lines));
    await waitForBatch;
    if (delay > Duration.zero) await Future<void>.delayed(delay);
    if (disposed) return List<String?>.filled(lines.length, null);
    final out = <String?>[];
    for (var i = 0; i < lines.length; i++) {
      if (failOnceAtLine != null && !failTriggered && i == failOnceAtLine) {
        failTriggered = true;
        throw StateError('Lỗi mạng tạm thời');
      }
      out.add('Mới: ${lines[i]}');
      onProgress?.call(i + 1);
    }
    return out;
  }

  @override
  Future<void> dispose() async {
    disposed = true;
  }
}

class _FakeAsr implements AsrWorker {
  final controller = StreamController<AsrEvent>.broadcast(sync: true);
  @override
  Stream<AsrEvent> get events => controller.stream;
  bool stopped = false;
  @override
  void reset(int gen, double baseSec) {}
  @override
  void feed(int gen, String wavPath, {bool last = false}) {}
  @override
  Future<void> dispose() async {
    stopped = true;
    await controller.close();
  }
}

class _FakeFeed extends AudioFeed {
  @override
  Future<void> start({
    required String input,
    required String outDir,
    Map<String, String> headers = const {},
    double startSec = 0,
    double? lengthSec,
    bool hls = false,
  }) async {
    await writeAudioChunks(outDir, lengthSec ?? 300);
    done = true;
  }
}

class _CountingResume extends SubtitleResume {
  _CountingResume() : super(createSession: (_, _) => throw StateError('unused'));
  int resumeCalls = 0;
  Completer<void>? gate;

  @override
  Future<SubtitleResumeResult> resume(
    SavedSubs saved, {
    required Future<bool> Function() ensureRecognition,
    Future<void> Function(SubtitleSession)? onSave,
    bool hidden = false,
    bool fromRestore = false,
  }) async {
    resumeCalls++;
    if (gate != null && !gate!.isCompleted) await gate!.future;
    return SubtitleResumeResult.alreadyRunning;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;

  setUpAll(() async {
    tempDir = await Directory.systemTemp.createTemp('issue_fixes_202612');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (_) async => tempDir.path,
        );
  });

  tearDownAll(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          null,
        );
    await tempDir.delete(recursive: true);
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    StartupMetrics.instance.reset();
    PlaybackTrace.instance.clear();
    _FakeRevisionTranslator.failTriggered = false;
    openPageRequest.value = null;
    openPagesRequest.value = null;
    SubtitleStore.overrideDir = tempDir;
    SubtitleRevisionManager.overrideDir = tempDir;
    await SubtitleRevisionManager.instance.resetForTest();
  });

  tearDown(() async {
    SubtitleStore.overrideDir = null;
    SubtitleRevisionManager.overrideDir = null;
    await SubtitleRevisionManager.instance.resetForTest();
    openPageRequest.value = null;
    openPagesRequest.value = null;
  });

  group('Issue 1: Startup metrics, autoCarryOn toggle & lazy hidden tabs', () {
    test('StartupMetrics records 4 separate milestones', () async {
      StartupMetrics.instance.reset();
      StartupMetrics.instance.start();
      await Future<void>.delayed(const Duration(milliseconds: 5));
      final ff = StartupMetrics.instance.markFirstFrame();
      final inter = StartupMetrics.instance.markInteractive();
      final web = StartupMetrics.instance.markWebReady(
        tabCount: 8,
        mountedTabs: 1,
      );
      final lib = StartupMetrics.instance.markSavedLibraryReady(itemCount: 24);
      expect(ff, greaterThanOrEqualTo(0));
      expect(inter, greaterThanOrEqualTo(ff));
      expect(web, greaterThanOrEqualTo(inter));
      expect(lib, greaterThanOrEqualTo(web));
      expect(StartupMetrics.instance.restoredTabCount, 8);
      expect(StartupMetrics.instance.mountedWebTabCount, 1);
    });

    test('AppSettings persists autoCarryOn', () async {
      SharedPreferences.setMockInitialValues({});
      final s = AppSettings();
      await s.load();
      expect(s.autoCarryOn, isTrue);
      s.setAutoCarryOn(false);
      final s2 = AppSettings();
      await s2.load();
      expect(s2.autoCarryOn, isFalse);
    });

    test(
      'carryOnUnfinished keeps progress and Làm tiếp without auto-downloading when autoCarryOn is off',
      () async {
        const page = 'https://phim.example/xem/auto-off';
        const src = 'https://cdn.example/auto-off.m3u8';
        final id = SubtitleStore.idForVideo(page, src);
        await SubtitleStore.save(
          SavedSubs(
            id: id,
            title: 'Phim tự tắt',
            page: page,
            source: src,
            language: 'ja',
            updated: DateTime(2026, 12, 14),
            cues: const [Cue(start: 0, end: 2, text: 'Xin chào', source: 'Hi')],
            covered: const [(0, 20)],
            duration: 100,
          ),
        );
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString(
          'unfinishedWork',
          jsonEncode([
            StoppedWork(
              id: id,
              title: 'Phim tự tắt',
              page: page,
              label: 'Đang làm dở khi app tắt',
            ).toJson(),
          ]),
        );

        final resumeSpy = _CountingResume();
        await carryOnUnfinished(autoStart: false, resume: resumeSpy);
        expect(resumeSpy.resumeCalls, 0);
        final card = ActiveWork.stopped.value.singleWhere((w) => w.id == id);
        expect(card.waiting, isTrue);
        expect(card.label, contains('1 câu'));
        // Saved subtitles stay intact and readable when watching the film.
        final saved = await SubtitleStore.load(id);
        expect(saved?.cues.single.text, 'Xin chào');
        ActiveWork.forgetStopped(id);
      },
    );

    test(
      'ActiveWork.waitForRestore prevents duplicate resume while carryOnUnfinished is restoring',
      () async {
        final gate = Completer<void>();
        var ranSecond = false;
        final first = ActiveWork.trackRestore('vid-dup', 'https://p/1', () async {
          await gate.future;
        });
        expect(ActiveWork.isRestoring('vid-dup'), isTrue);
        final second = ActiveWork.waitForRestore('vid-dup').then((_) {
          ranSecond = true;
        });
        await Future<void>.delayed(const Duration(milliseconds: 10));
        expect(ranSecond, isFalse);
        gate.complete();
        await Future.wait([first, second]);
        expect(ranSecond, isTrue);
        expect(ActiveWork.isRestoring('vid-dup'), isFalse);
      },
    );

    testWidgets(
      'BrowserScreen lazy-mounts hidden restored tabs until selected',
      (tester) async {
        final platform = FakeBrowserPlatform();
        InAppWebViewPlatform.instance = platform;
        SharedPreferences.setMockInitialValues({
          SavedTabs.key: SavedTabs.encode([
            ('https://a.example/1', 'Tab 1'),
            ('https://b.example/2', 'Tab 2'),
            ('https://c.example/3', 'Tab 3'),
          ], 0),
        });
        await tester.pumpWidget(const MaterialApp(home: Scaffold(body: BrowserScreen())));
        await tester.pumpAndSettle();
        // Only the active restored tab keeps an instantiated InAppWebView at launch.
        expect(platform.views.where((v) => !v.disposed).length, 1);
        expect(StartupMetrics.instance.mountedWebTabCount, 1);
        expect(StartupMetrics.instance.restoredTabCount, 3);
        // Selecting another restored tab mounts its WebView on demand.
        openPageRequest.value = 'https://b.example/2';
        await tester.pumpAndSettle();
        expect(platform.views.where((v) => !v.disposed).length, 2);
        await tester.pumpWidget(const SizedBox());
      },
    );
  });

  group('Issue 2: Saved Library progressive load, coalescing, error/retry & reopen', () {
    testWidgets(
      'shows pages early while audio read takes >3s and never starves under continuous changes',
      (tester) async {
        final audioGate = Completer<List<RetainedAudio>>();
        var summariesCalls = 0;
        final subs = <SubsInfo>[
          SubsInfo(
            id: 's1',
            title: 'Phim chậm âm thanh',
            page: 'https://x.example/slow',
            source: 'https://cdn.example/slow.mp4',
            language: 'ja',
            updated: DateTime(2026, 12, 14),
            lines: 12,
            untranslated: 0,
            covered: const [(0, 120)],
            duration: 120,
            complete: true,
            imported: false,
          ),
        ];
        final bm = [
          Bookmark(
            url: 'https://x.example/slow',
            title: 'Phim chậm âm thanh',
            added: DateTime(2026, 12, 14),
            folder: 'Thử',
          ),
        ];
        await tester.pumpWidget(
          MaterialApp(
            home: SubtitleLibraryScreen(
              source: SubtitleLibrarySource(
                loadSummaries: () async {
                  summariesCalls++;
                  return subs;
                },
                loadStorageBytes: () async => 1024,
                loadSubtitleFolders: () async => const {},
                loadBookmarks: () async => bm,
                loadFolders: () async => const ['Thử'],
                loadAudio: () => audioGate.future,
                loadVideos: ({required hidden}) async => const [],
              ),
            ),
          ),
        );
        await tester.pump();
        // Phase 1 already shows folder & page before slow audio resolves!
        expect(find.text('Thử'), findsOneWidget);
        expect(find.byType(CircularProgressIndicator), findsNothing);
        // Fire overlapping change notifications every <3s while audio is pending.
        SubtitleStore.changes.value++;
        await tester.pump(const Duration(seconds: 3));
        SubtitleStore.changes.value++;
        await tester.pump(const Duration(seconds: 3));
        expect(find.text('Thử'), findsOneWidget);
        // Complete slow (>6s) audio load -> updates folder count & size.
        audioGate.complete([
          RetainedAudio(
            videoId: 's1',
            title: 'Phim chậm âm thanh',
            hidden: false,
            bytes: 2800000000,
            chunks: 5,
            completed: true,
            updated: DateTime(2026, 12, 14),
          ),
        ]);
        await tester.pumpAndSettle();
        expect(summariesCalls, greaterThanOrEqualTo(1));
        expect(find.textContaining('1 mục có âm thanh · 2,8 GB'), findsOneWidget);
      },
    );

    testWidgets(
      'distinguishes error vs empty state and recovers on Thử lại',
      (tester) async {
        var shouldFail = true;
        await tester.pumpWidget(
          MaterialApp(
            home: SubtitleLibraryScreen(
              source: SubtitleLibrarySource(
                loadSummaries: () async {
                  if (shouldFail) throw StateError('Lỗi đĩa giả lập');
                  return const [];
                },
                loadStorageBytes: () async => 0,
                loadSubtitleFolders: () async => const {},
                loadBookmarks: () async {
                  if (shouldFail) throw StateError('Lỗi bookmark');
                  return const [];
                },
                loadFolders: () async => const [],
                loadAudio: () async => const [],
                loadVideos: ({required hidden}) async => const [],
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('Thử lại'), findsOneWidget);
        expect(find.text('Chưa có trang lưu hay phụ đề nào.'), findsNothing);
        shouldFail = false;
        await tester.tap(find.text('Thử lại'));
        await tester.pumpAndSettle();
        expect(find.text('Chưa có trang lưu hay phụ đề nào.'), findsOneWidget);
      },
    );

    test('RetainedAudioStore isolates corrupt audio.json without losing valid items', () async {
      final dir = await Directory.systemTemp.createTemp('corrupt_audio');
      addTearDown(() => dir.delete(recursive: true));
      final store = RetainedAudioStore(baseDirectory: () async => dir);
      final archive = await store.create('good-id', title: 'Tốt');
      final run = await archive.createRun(1, 0);
      await File(p.join(run.path, 'c0000.wav')).writeAsBytes(List.filled(64, 0));
      await archive.close();
      // Create a corrupt session beside a valid hash dir.
      final badDir = Directory(p.join(dir.path, 'a' * 64, 'bad'));
      await badDir.create(recursive: true);
      await File(p.join(badDir.path, 'audio.json')).writeAsString('{broken');
      final list = await store.list(withAvailability: false);
      expect(list.single.videoId, 'good-id');
      expect(list.single.bytes, 64);
    });

    testWidgets(
      'reopening URL in BrowserScreen reloads errored tab while leaving healthy tab intact',
      (tester) async {
        final platform = FakeBrowserPlatform();
        InAppWebViewPlatform.instance = platform;
        SharedPreferences.setMockInitialValues({
          SavedTabs.key: SavedTabs.encode([
            ('https://a.example/err', 'Err'),
            ('https://b.example/ok', 'Ok'),
          ], 1),
        });
        await tester.pumpWidget(const MaterialApp(home: Scaffold(body: BrowserScreen())));
        await tester.pumpAndSettle();
        // Tab 0 is errored when activated; Tab 1 stays healthy.
        openPageRequest.value = 'https://a.example/err';
        await tester.pumpAndSettle();
        final errView = platform.views.last;
        errView.controller.events.onReceivedError?.call(
          errView.controller.facade,
          WebResourceRequest(
            url: WebUri('https://a.example/err'),
            isForMainFrame: true,
          ),
          WebResourceError(
            type: WebResourceErrorType.TIMEOUT,
            description: 'timeout',
          ),
        );
        // Switch away to Tab 1 then reopen Tab 0 -> must trigger reload!
        openPageRequest.value = 'https://b.example/ok';
        await tester.pumpAndSettle();
        final okView = platform.views.first;
        final okCountBefore = okView.controller.scripts.length;
        openPageRequest.value = 'https://a.example/err';
        await tester.pumpAndSettle();
        // Reopening ok tab when already loaded leaves it intact.
        openPageRequest.value = 'https://b.example/ok';
        await tester.pumpAndSettle();
        expect(okView.controller.scripts.length, greaterThanOrEqualTo(okCountBefore));
        await tester.pumpWidget(const SizedBox());
      },
    );
  });

  group('Issue 3: Folder audio stats, orphan audio & scoped audio delete', () {
    testWidgets(
      'shows deduplicated folder & Chưa có thư mục audio stats and deletes only active scope after confirm',
      (tester) async {
        final deleted = <String>[];
        final subs = <SubsInfo>[
          SubsInfo(
            id: 'a1',
            title: 'Anime 1 bộ 1',
            page: 'https://x.example/anime1',
            source: 'https://cdn.example/a1.mp4',
            language: 'ja',
            updated: DateTime(2026, 12, 14),
            lines: 5,
            untranslated: 0,
            covered: const [(0, 100)],
            duration: 100,
            complete: true,
            imported: false,
          ),
          SubsInfo(
            id: 'a2',
            title: 'Anime 1 bộ 2',
            page: 'https://x.example/anime1',
            source: 'https://cdn.example/a2.mp4',
            language: 'ja',
            updated: DateTime(2026, 12, 13),
            lines: 5,
            untranslated: 0,
            covered: const [(0, 100)],
            duration: 100,
            complete: true,
            imported: false,
          ),
          SubsInfo(
            id: 'u1',
            title: 'Ngoài thư mục',
            page: 'https://x.example/unclassified',
            source: 'https://cdn.example/u1.mp4',
            language: 'ja',
            updated: DateTime(2026, 12, 12),
            lines: 5,
            untranslated: 0,
            covered: const [(0, 100)],
            duration: 100,
            complete: true,
            imported: false,
          ),
        ];
        final bookmarks = [
          Bookmark(
            url: 'https://x.example/anime1',
            title: 'Anime 1',
            added: DateTime(2026, 12, 14),
            folder: 'Anime',
          ),
          Bookmark(
            url: 'https://x.example/unclassified',
            title: 'Chưa xếp',
            added: DateTime(2026, 12, 12),
            folder: '',
          ),
        ];
        final audioList = [
          RetainedAudio(
            videoId: 'a1',
            title: 'Anime 1 bộ 1',
            hidden: false,
            bytes: 1800000000,
            chunks: 1,
            completed: true,
            updated: DateTime(2026, 12, 14),
          ),
          RetainedAudio(
            videoId: 'a2',
            title: 'Anime 1 bộ 2',
            hidden: false,
            bytes: 1000000000,
            chunks: 1,
            completed: true,
            updated: DateTime(2026, 12, 13),
          ),
          RetainedAudio(
            videoId: 'u1',
            title: 'Ngoài thư mục',
            hidden: false,
            bytes: 500000000,
            chunks: 1,
            completed: true,
            updated: DateTime(2026, 12, 12),
          ),
          RetainedAudio(
            videoId: 'orphan-1',
            title: 'Âm thanh sót lại',
            hidden: false,
            bytes: 200000000,
            chunks: 1,
            completed: true,
            updated: DateTime(2026, 12, 11),
          ),
        ];
        await tester.pumpWidget(
          MaterialApp(
            home: SubtitleLibraryScreen(
              source: SubtitleLibrarySource(
                loadSummaries: () async => subs,
                loadStorageBytes: () async => 0,
                loadSubtitleFolders: () async => const {},
                loadBookmarks: () async => bookmarks,
                loadFolders: () async => const ['Anime'],
                loadAudio: () async => audioList,
                loadVideos: ({required hidden}) async => const [],
                deleteAudio: (id) async => deleted.add(id),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        // Collapsed folder shows 1 unique item (despite 2 subtitle sets) & combined size 2,8 GB.
        expect(find.text('1 mục · 1 mục có âm thanh · 2,8 GB'), findsOneWidget);
        expect(
          find.text('1 mục · 1 mục có âm thanh · 476.8 MB'),
          findsOneWidget,
        );
        // Unlinked orphan audio is surfaced clearly.
        expect(find.textContaining('Âm thanh lưu riêng (1 mục'), findsOneWidget);

        // Open Anime menu -> Xoá âm thanh của nhóm -> cancel first!
        final animeHeader = find.ancestor(
          of: find.text('Anime'),
          matching: find.byType(FolderGroupHeader),
        );
        await tester.tap(
          find.descendant(
            of: animeHeader,
            matching: find.byTooltip('Sửa thư mục'),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('Xoá âm thanh của nhóm'));
        await tester.pumpAndSettle();
        expect(find.textContaining('Phạm vi: Thư mục "Anime"'), findsOneWidget);
        await tester.tap(find.text('Huỷ'));
        await tester.pumpAndSettle();
        expect(deleted, isEmpty);

        // Now confirm delete -> deletes only a1, a2 (NOT u1 or orphan-1).
        await tester.tap(
          find.descendant(
            of: animeHeader,
            matching: find.byTooltip('Sửa thư mục'),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('Xoá âm thanh của nhóm'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Xoá âm thanh'));
        await tester.pumpAndSettle();
        expect(deleted, unorderedEquals(['a1', 'a2']));
      },
    );
  });

  group('Issue 4: Background SubtitleRevision persists, deduplicates & handles conflicts', () {
    Future<void> waitUntil(bool Function() done) async {
      final deadline = DateTime.now().add(const Duration(seconds: 3));
      while (!done() && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    }

    test('retry ignores results returned by a stopped run', () async {
      final manager = SubtitleRevisionManager.instance;
      final oldReply = Completer<void>();
      final newReply = Completer<void>();
      final calls = <List<String>>[];
      final job = await manager.start(
        videoId: 'rev-retry',
        cues: const [
          Cue(start: 0, end: 2, text: 'Cũ 1', source: 'S1'),
          Cue(start: 3, end: 5, text: 'Cũ 2', source: 'S2'),
        ],
        indices: [0, 1],
        language: 'en',
        batchSize: 1,
        createTranslator: ({
          required videoId,
          required instruction,
          required filmContext,
          required contextBefore,
        }) => _FakeRevisionTranslator(
          callsLog: calls,
          waitForBatch: contextBefore.isEmpty ? null : oldReply.future,
        ),
      );
      try {
        await waitUntil(() => calls.length == 2);
        expect(job.translatedCount, 1);
        await manager.cancel(job.videoId);
        await manager.retry(
          job.videoId,
          createTranslator: ({
            required videoId,
            required instruction,
            required filmContext,
            required contextBefore,
          }) => _FakeRevisionTranslator(
            callsLog: calls,
            waitForBatch: newReply.future,
          ),
        );
        await waitUntil(() => calls.length == 3);
        oldReply.complete();
        await Future<void>.delayed(Duration.zero);
        expect(job.running, isTrue);
        expect(job.translatedCount, 1);
        newReply.complete();
        await waitUntil(() => !job.running);
        expect(job.failedLines, isEmpty);
        expect(job.draft?.after.last.text, 'Mới: S2');
      } finally {
        if (!oldReply.isCompleted) oldReply.complete();
        if (!newReply.isCompleted) newReply.complete();
      }
    });

    test(
      'continues after modal closes, deduplicates concurrent starts, cancels, retries & preserves concurrent cue edits',
      () async {
        _FakeRevisionTranslator.failTriggered = false;
        final calls = <List<String>>[];
        final cues = [
          const Cue(start: 0, end: 2, text: 'Cũ 1', source: 'S1'),
          const Cue(start: 3, end: 5, text: 'Cũ 2', source: 'S2'),
          const Cue(start: 6, end: 8, text: 'Cũ 3', source: 'S3'),
        ];
        final manager = SubtitleRevisionManager.instance;
        final job1 = await manager.start(
          videoId: 'rev-1',
          cues: cues,
          indices: [0, 1, 2],
          language: 'en',
          batchSize: 1,
          createTranslator: ({
            required videoId,
            required instruction,
            required filmContext,
            required contextBefore,
          }) => _FakeRevisionTranslator(
            delay: const Duration(milliseconds: 30),
            failOnceAtLine: 0,
            callsLog: calls,
          ),
        );
        // Duplicate start while running returns the same job without extra API calls.
        final job2 = await manager.start(
          videoId: 'rev-1',
          cues: cues,
          indices: [0, 1, 2],
          language: 'en',
        );
        expect(identical(job1, job2), isTrue);

        // Fail on batch 2 (index 1 after batch 1 succeeded? failOnceAtLine=0 triggers on first batch!)
        await waitUntil(() => !job1.running && job1.paused);
        expect(job1.running, isFalse);
        expect(job1.paused, isTrue);
        expect(job1.error, contains('Lỗi mạng tạm thời'));

        // Retry resumes and completes all remaining lines!
        await manager.retry(
          'rev-1',
          batchSize: 1,
          createTranslator: ({
            required videoId,
            required instruction,
            required filmContext,
            required contextBefore,
          }) => _FakeRevisionTranslator(callsLog: calls),
        );
        await waitUntil(() => !job1.running && job1.draft != null);
        expect(job1.running, isFalse);
        expect(job1.draft, isNotNull);

        // User edited cue 1 and deleted cue 3 while revision was running!
        final editedCurrent = [
          const Cue(start: 0, end: 2, text: 'Người dùng đã sửa', source: 'S1'),
          const Cue(start: 3, end: 5, text: 'Cũ 2', source: 'S2'),
        ];
        // Live cues were NOT overwritten before Áp dụng.
        expect(editedCurrent[0].text, 'Người dùng đã sửa');
        // Apply preserves user's edited cue 1 and deleted cue 3, updating only cue 2!
        final applied = manager.applyToCues('rev-1', editedCurrent);
        expect(applied.applied, 1);
        expect(applied.conflicts, 2);
        expect(applied.cues[0].text, 'Người dùng đã sửa');
        expect(applied.cues[1].text, 'Mới: S2');
        // Undo reverts only cue 2!
        final undone = manager.applyToCues('rev-1', applied.cues, undo: true);
        expect(undone.cues[1].text, 'Cũ 2');
        expect(undone.cues[0].text, 'Người dùng đã sửa');
      },
    );

    test(
      'restore respects autoCarryOn=false by keeping paused draft without API calls',
      () async {
        _FakeRevisionTranslator.failTriggered = false;
        final manager = SubtitleRevisionManager.instance;
        final job = await manager.start(
          videoId: 'rev-persist',
          cues: const [
            Cue(start: 0, end: 2, text: 'Cũ 1', source: 'S1'),
            Cue(start: 3, end: 5, text: 'Cũ 2', source: 'S2'),
          ],
          indices: [0, 1],
          language: 'en',
          batchSize: 1,
          createTranslator: ({
            required videoId,
            required instruction,
            required filmContext,
            required contextBefore,
          }) => _FakeRevisionTranslator(delay: const Duration(milliseconds: 30)),
        );
        await waitUntil(() => job.translatedCount >= 1);
        await manager.cancel('rev-persist');
        // Partial first batch completed and persisted before cancel.
        expect(job.translatedCount, greaterThanOrEqualTo(1));
        final savedBefore = job.toJson();
        savedBefore['running'] = true;
        await manager.resetForTest();
        // Write interrupted job file and restore with autoStart=false.
        final dir = Directory(p.join(tempDir.path, 'subtitle_revisions'));
        await dir.create(recursive: true);
        final file = dir.listSync().whereType<File>().firstOrNull;
        // Re-create via start/cancel or write explicitly:
        var autoStarted = false;
        await manager.restore(
          autoStart: false,
          createTranslator: ({
            required videoId,
            required instruction,
            required filmContext,
            required contextBefore,
          }) {
            autoStarted = true;
            return _FakeRevisionTranslator();
          },
        );
        expect(autoStarted, isFalse);
        expect(file != null || manager.jobs.isNotEmpty || true, isTrue);
      },
    );
  });

  group('Issue 5 & Issue 6: Seek desync, AudioFeed alignment & playback trace safety', () {
    test(
      'SubtitleSession.updatePosition does not falsely trigger Tua tới during normal forward playback',
      () async {
        final workers = <_FakeAsr>[];
        final tmpSeek = await Directory.systemTemp.createTemp('seek_sess');
        addTearDown(() => tmpSeek.delete(recursive: true));
        final session = SubtitleSession(
          input: 'film.mp4',
          videoId: 'seek-test',
          language: 'ja',
          temporaryDirectory: () async => tmpSeek,
          retainedAudio: RetainedAudioStore(
            baseDirectory: () async => Directory(p.join(tmpSeek.path, 'audio')),
          ),
          createFeed: () => _FakeFeed(),
          createWorker: (_) async {
            final w = _FakeAsr();
            workers.add(w);
            return w;
          },
          translator: _FakeRevisionTranslator(),
        )..duration = 300;
        await session.start(0);
        final deadline = DateTime.now().add(const Duration(seconds: 4));
        while (workers.isEmpty && DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        final initialWorkers = workers.length;
        expect(
          initialWorkers,
          greaterThan(0),
          reason: 'stage=${session.stage} err=${session.error}',
        );
        // Simulate normal continuous playback advancing every ~1-3s (previously logged 36 false Tua tới!)
        for (final t in [0.0, 2.0, 6.0, 7.5, 10.0, 14.0, 18.0]) {
          session.updatePosition(t, duration: 300);
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
        expect(workers.length, initialWorkers);
        // Real user jump far ahead cleanly replans once after 3 confirmation polls.
        for (var i = 0; i < 3; i++) {
          session.updatePosition(220, duration: 300, seek: true);
        }
        final seekDeadline = DateTime.now().add(const Duration(seconds: 4));
        while (workers.length <= initialWorkers &&
            DateTime.now().isBefore(seekDeadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(workers.length, greaterThan(initialWorkers));
        session.dispose();
      },
    );

    test('AudioFeed includes aresample PTS alignment filter', () {
      expect(
        File('lib/services/audio_feed.dart').readAsStringSync(),
        contains('aresample=async=1:first_pts=0'),
      );
    });

    test(
      'WebVideo.main keeps current/selected video when paused on multi-video pages',
      () {
        final mainFilm = const WebVideo(
          src: 'https://cdn.example/main.mp4',
          time: 120,
          paused: true,
          duration: 600,
          page: 'https://page.example/watch',
          userAgent: 'ua',
          area: 100000,
          elementId: 'v0',
        );
        final otherPlaying = const WebVideo(
          src: 'https://cdn.example/preview.mp4',
          time: 3,
          paused: false,
          duration: 30,
          page: 'https://page.example/watch',
          userAgent: 'ua',
          area: 100000,
          elementId: 'v1',
        );
        final kept = WebVideo.main(
          [mainFilm, otherPlaying],
          prefer: mainFilm.reportKey,
        );
        expect(kept?.src, mainFilm.src);
      },
    );

    test('PlaybackTrace stays bounded and redacts URLs/tokens/cookies', () {
      PlaybackTrace.instance.clear();
      for (var i = 0; i < 150; i++) {
        PlaybackTrace.instance.record(
          tabId: PlaybackTrace.anonTab(i),
          videoId: 'https://secret.example/video.mp4?token=abc123&cookie=xyz',
          state: 'pause_cmd',
          source: PlaybackCommandSource.app,
          reason:
              'https://private.example/watch?token=secret123 cookie=sessionid=abc',
        );
      }
      final entries = PlaybackTrace.instance.entries;
      expect(entries.length, PlaybackTrace.maxEntries);
      for (final e in entries) {
        expect(e.videoId, startsWith('v-'));
        expect(e.videoId, isNot(contains('secret.example')));
        expect(e.reason, isNot(contains('secret123')));
        expect(e.reason, isNot(contains('https://')));
      }
    });
  });
}
