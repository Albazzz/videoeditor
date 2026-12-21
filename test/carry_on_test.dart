import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video/services/active_work.dart';
import 'package:video/services/carry_on.dart';
import 'package:video/services/retained_audio.dart';
import 'package:video/services/subtitle_session.dart';
import 'package:video/services/subtitle_store.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    dir = await Directory.systemTemp.createTemp('carry_on');
    SubtitleStore.overrideDir = dir;
  });
  tearDown(() async {
    SubtitleStore.overrideDir = null;
    await dir.delete(recursive: true);
  });

  test(
    'a film still waiting (0 lines) when the app closes comes back as Đang chờ',
    () async {
      const page = 'https://phim.example/xem/10';
      const src = 'https://cdn.example/10.m3u8';
      final id = SubtitleStore.idForVideo(page, src);
      final session = SubtitleSession(input: src, videoId: id, language: 'ja')
        ..duration = 3600;
      final saver = SessionSaver(
        session: session,
        page: page,
        title: 'Phim 10',
        source: src,
        videoId: id,
        duration: () => session.duration,
      );
      ActiveWork.begin(id, 'Phim 10', session, saver: saver);
      final prefs = await SharedPreferences.getInstance();
      SavedSubs? kept;
      String? raw;
      final deadline = DateTime.now().add(const Duration(seconds: 3));
      while (DateTime.now().isBefore(deadline)) {
        kept = await SubtitleStore.load(id);
        raw = prefs.getString('unfinishedWork');
        if (kept != null && raw != null) break;
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      // Kept at once, before any line: the film is not forgotten.
      expect(kept?.cues, isEmpty);
      expect(kept?.page, page);

      // iOS closes the app: nothing more is called.
      expect(raw, isNotNull);
      // (Here the test ends the session; its own write must land first.)
      ActiveWork.end(session);
      session.dispose();
      final endDeadline = DateTime.now().add(const Duration(seconds: 3));
      while (DateTime.now().isBefore(endDeadline)) {
        final afterEnd = prefs.getString('unfinishedWork');
        if (afterEnd == null || afterEnd == '[]') break;
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      await prefs.setString('unfinishedWork', raw!);

      await carryOnUnfinished();
      final card = ActiveWork.stopped.value.singleWhere((w) => w.id == id);
      expect(card.waiting, isTrue);
      expect(card.page, page);
      expect(card.label, contains('0 câu'));
      ActiveWork.forgetStopped(id);
    },
  );

  test('a film left at 84% of its audio says so', () async {
    final audioDir = await Directory.systemTemp.createTemp('kept_audio');
    addTearDown(() => audioDir.delete(recursive: true));
    final store = RetainedAudioStore(baseDirectory: () async => audioDir);
    final archive = await store.create('film-84', title: 'Phim 84');
    final run = await archive.createRun(1, 0);
    // 84 s of 16 kHz mono 16-bit audio, of a 100 s film.
    await File(
      '${run.path}/c0001.wav',
    ).writeAsBytes(List.filled(32000 * 84, 0));
    await archive.close();
    final saved = SavedSubs(
      id: 'film-84',
      title: 'Phim 84',
      page: 'https://phim.example/84',
      language: 'ja',
      updated: DateTime(2026, 12, 10),
      cues: const [],
      covered: const [],
      duration: 100,
    );
    expect(
      await unfinishedLabel('film-84', saved, audioStore: store),
      'Đã tải âm thanh 84% · 0 câu',
    );
  });
}
