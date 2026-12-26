import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video/models/cue.dart';
import 'package:video/screens/subtitle_library_screen.dart';
import 'package:video/services/active_work.dart';
import 'package:video/services/retained_audio.dart';
import 'package:video/services/subtitle_cleanup.dart';
import 'package:video/services/subtitle_session.dart';
import 'package:video/services/subtitle_store.dart';
import 'package:video/services/translator.dart';

import 'browser_screen_test.dart' show FakeBrowserPlatform;

SavedSubs _sub({
  required String id,
  required String page,
  String title = 'Phim',
  String pageTitle = 'Phim',
  String source = '',
  int lines = 2,
  int untranslated = 0,
  bool complete = false,
  double duration = 100,
  DateTime? updated,
}) => SavedSubs(
  id: id,
  title: title,
  page: page,
  pageTitle: pageTitle,
  source: source,
  language: 'zh',
  updated: updated ?? DateTime(2026, 12, 1),
  cues: [
    for (var i = 0; i < lines; i++)
      Cue(
        start: i * 2.0,
        end: i * 2.0 + 1,
        source: 'src-$i',
        text: i < lines - untranslated ? 'vi-$i' : 'src-$i',
      ),
  ],
  covered: complete ? [(0, duration)] : const [(0, 20)],
  duration: duration,
  complete: complete,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    InAppWebViewPlatform.instance = FakeBrowserPlatform();
    dir = await Directory.systemTemp.createTemp('cleanup_test_');
    SubtitleStore.overrideDir = dir;
  });

  tearDown(() async {
    for (final w in List.of(ActiveWork.all.value)) {
      await ActiveWork.stop(w.session);
    }
    ActiveWork.stopped.value = const [];
    SubtitleStore.overrideDir = null;
    await dir.delete(recursive: true);
  });

  test(
    'cleanup keeps best duplicate, deletes 0-line, spares ActiveWork and distinct episodes',
    () async {
      const page = 'https://phim.example/xem';
      // Duplicate cluster for Episode 1 (signed URL variants).
      await SubtitleStore.save(
        _sub(
          id: 'ep1-old',
          page: page,
          pageTitle: 'Tập 1',
          source: 'https://cdn.example/v.m3u8?t=1',
          lines: 10,
          untranslated: 5,
          updated: DateTime(2026, 12, 1),
        ),
      );
      await SubtitleStore.save(
        _sub(
          id: 'ep1-best',
          page: page,
          pageTitle: 'Tập 1',
          source: 'https://cdn.example/v.m3u8?t=2',
          lines: 10,
          untranslated: 0,
          complete: true,
          updated: DateTime(2026, 12, 2),
        ),
      );
      // Episode 2 on same page has a different pageTitle: must stay separate.
      await SubtitleStore.save(
        _sub(
          id: 'ep2',
          page: page,
          pageTitle: 'Tập 2',
          source: 'https://cdn.example/v.m3u8?t=3',
          lines: 5,
          untranslated: 0,
        ),
      );
      // Empty 0-line entries: one idle, one running in ActiveWork.
      await SubtitleStore.save(
        _sub(id: 'empty-idle', page: 'https://other.example/a', lines: 0),
      );
      await SubtitleStore.save(
        _sub(id: 'empty-running', page: 'https://other.example/b', lines: 0),
      );

      final runningSession = SubtitleSession(
        input: 'https://other.example/b.mp4',
        videoId: 'empty-running',
        language: 'zh',
        translator: PassthroughTranslator(),
      );
      ActiveWork.begin('empty-running', 'Đang chạy', runningSession);
      addTearDown(() => ActiveWork.stop(runningSession));

      final summaries = await SubtitleStore.summaries();
      final deletedAudio = <String>[];
      final plan = SubtitleCleanupPlan.build(
        summaries,
        audioBytes: const {
          'ep1-old': 5000,
          'empty-idle': 3000,
          'ep1-best': 9000,
        },
      );

      expect(plan.emptySubs.map((s) => s.id), ['empty-idle']);
      expect(plan.duplicateGroups, hasLength(1));
      expect(plan.duplicateGroups.single.kept.id, 'ep1-best');
      expect(plan.duplicateGroups.single.extras.map((s) => s.id), ['ep1-old']);
      expect(plan.orphanAudioIds(), unorderedEquals(['ep1-old', 'empty-idle']));

      final res = await executeSubtitleCleanup(
        plan,
        deleteOrphanAudio: true,
        deleteAudio: (id) async => deletedAudio.add(id),
      );
      expect(res.deletedSubs, 2);
      expect(res.deletedAudio, 2);
      expect(deletedAudio, unorderedEquals(['ep1-old', 'empty-idle']));

      final remainingIds = (await SubtitleStore.summaries())
          .map((s) => s.id)
          .toSet();
      expect(remainingIds, {'ep1-best', 'ep2', 'empty-running'});
    },
  );

  test(
    'revisiting same page with 3 signed links and same pageTitle creates only 1 entry',
    () async {
      const page = 'https://phim.example/watch';
      const src1 = 'https://cdn.example/video.m3u8?sig=aaa';
      const src2 = 'https://cdn.example/video.m3u8?sig=bbb';
      const src3 = 'https://cdn.example/video.m3u8?sig=ccc';
      final id1 = SubtitleStore.idForVideo(page, src1);
      await SubtitleStore.save(
        _sub(
          id: id1,
          page: page,
          pageTitle: 'Phim Hay',
          source: src1,
          duration: 0,
          lines: 4,
        ),
      );

      for (final src in [src2, src3]) {
        final loaded = await SubtitleStore.loadVideo(
          page,
          src,
          duration: 0,
          pageTitle: 'Phim Hay',
        );
        expect(loaded?.id, id1);
      }
      expect(await SubtitleStore.summaries(), hasLength(1));
    },
  );

  test(
    'stopping a 0-line session with no retained audio removes its placeholder',
    () async {
      const page = 'https://phim.example/empty';
      const src = 'https://cdn.example/empty.mp4';
      final id = SubtitleStore.idForVideo(page, src);
      final audioDir = await Directory.systemTemp.createTemp('cleanup_audio_');
      addTearDown(() => audioDir.delete(recursive: true));
      final audio = RetainedAudioStore(baseDirectory: () async => audioDir);
      final session = SubtitleSession(
        input: src,
        videoId: id,
        language: 'zh',
        translator: PassthroughTranslator(),
        retainedAudio: audio,
      );
      final saver = SessionSaver(
        session: session,
        page: page,
        title: 'Empty Film',
        source: src,
        videoId: id,
      );
      ActiveWork.begin(id, 'Empty Film', session, saver: saver);
      await saver.keepPlace();
      expect(await SubtitleStore.load(id), isNotNull);

      await ActiveWork.stop(session);
      expect(await SubtitleStore.load(id), isNull);
      expect(ActiveWork.stopped.value.where((w) => w.id == id), isEmpty);
    },
  );

  testWidgets(
    'SubtitleLibraryScreen quick cleanup dialog cleans duplicates and empty subs',
    (tester) async {
      const page = 'https://phim.example/ui';
      await tester.runAsync(() async {
        await SubtitleStore.save(
          _sub(
            id: 'dup-1',
            page: page,
            pageTitle: 'Phim UI',
            source: 'https://cdn.example/v.m3u8?t=1',
            lines: 8,
            untranslated: 0,
          ),
        );
        await SubtitleStore.save(
          _sub(
            id: 'dup-2',
            page: page,
            pageTitle: 'Phim UI',
            source: 'https://cdn.example/v.m3u8?t=2',
            lines: 3,
            untranslated: 1,
          ),
        );
        await SubtitleStore.save(
          _sub(id: 'empty-1', page: 'https://phim.example/empty-ui', lines: 0),
        );
      });

      Future<void> settle() async {
        for (var i = 0; i < 6; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump(const Duration(milliseconds: 80));
        }
        await tester.pump(const Duration(milliseconds: 200));
      }

      Future<void> waitFor(Finder f) async {
        for (var i = 0; i < 20 && f.evaluate().isEmpty; i++) {
          await settle();
        }
        expect(f, findsWidgets);
      }

      await tester.pumpWidget(
        MaterialApp(
          home: SubtitleLibraryScreen(
            includeBookmarks: true,
            source: SubtitleLibrarySource(
              loadAudio: () async => const [],
              loadVideos: ({required bool hidden}) async => const [],
              loadThumbDir: () async => null,
            ),
          ),
        ),
      );
      await waitFor(find.text('Dọn nhanh'));
      await tester.tap(find.byTooltip('Tuỳ chọn kho'));
      await settle();
      await tester.tap(find.text('Dọn phụ đề trùng / 0 dòng'));
      await settle();

      expect(find.text('Dọn 2 bản'), findsOneWidget);
      await tester.tap(find.text('Dọn 2 bản'));
      List<SubsInfo> left = const [];
      for (var i = 0; i < 20; i++) {
        await settle();
        left = (await tester.runAsync(SubtitleStore.summaries))!;
        if (left.length == 1) break;
      }
      expect(left.map((s) => s.id), ['dup-1']);
    },
  );
}
