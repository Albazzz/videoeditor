import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video/models/cue.dart';
import 'package:video/screens/subtitle_library_screen.dart';
import 'package:video/services/retained_audio.dart';
import 'package:video/services/subtitle_store.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    root = await Directory.systemTemp.createTemp('vsub_redo_test_');
    SubtitleStore.overrideDir = root;
  });

  tearDown(() async {
    SubtitleStore.overrideDir = null;
    if (await root.exists()) {
      await root.delete(recursive: true);
    }
  });

  SavedSubs sampleSub(String id, String title) => SavedSubs(
        id: id,
        title: title,
        page: 'https://example.com/$id',
        source: 'https://cdn.example.com/$id.mp4',
        language: 'ja',
        updated: DateTime(2026, 12, 17, 10),
        cues: const [
          Cue(
            start: 0,
            end: 3,
            source: 'こんにちは',
            text: 'Xin chào',
          ),
        ],
        covered: const [(0, 3)],
        duration: 60,
        complete: true,
        imported: false,
      );

  Future<void> waitPump(WidgetTester tester, Finder finder) async {
    for (var i = 0; i < 20 && finder.evaluate().isEmpty; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  testWidgets('single card moves redo options into Xem / sửa phụ đề -> Làm lại', (
    tester,
  ) async {
    await tester.runAsync(() async {
      await SubtitleStore.save(sampleSub('sub-1', 'Phim 1'));
    });

    await tester.pumpWidget(
      MaterialApp(
        home: SubtitleLibraryScreen(
          includeBookmarks: false,
          source: SubtitleLibrarySource(
            loadSummaries: () => SubtitleStore.summaries(),
            loadBookmarks: () async => const [],
            loadSubtitleFolders: () async => const {},
            loadVideos: ({required bool hidden}) async => const [],
            loadThumbDir: () async => null,
            loadAudio: () async => [
              RetainedAudio(
                videoId: 'sub-1',
                title: 'Phim 1',
                hidden: false,
                bytes: 2048,
                chunks: 1,
                completed: true,
                updated: DateTime(2026, 12, 17, 10),
              ),
            ],
          ),
        ),
      ),
    );
    await waitPump(tester, find.byTooltip('Thêm'));

    await tester.tap(find.byTooltip('Thêm').first);
    await tester.pumpAndSettle();
    expect(find.text('Làm lại nhanh…'), findsNothing);
    expect(find.text('Xem / sửa phụ đề'), findsOneWidget);

    await tester.tap(find.text('Xem / sửa phụ đề'));
    await waitPump(tester, find.byTooltip('Làm lại'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Làm lại'));
    await tester.pumpAndSettle();

    expect(find.text('Dịch lại (giữ câu gốc & âm thanh)'), findsOneWidget);
    expect(find.text('Yêu cầu dịch lại (chọn đoạn)…'), findsOneWidget);
    expect(find.text('Nhận dạng lại từ âm thanh đã lưu'), findsOneWidget);
    expect(find.text('Làm lại phụ đề từ đầu'), findsOneWidget);
  });

  testWidgets('selection bar offers Làm lại nhanh button for multi-select', (tester) async {
    await tester.runAsync(() async {
      await SubtitleStore.save(sampleSub('sub-a', 'Phim A'));
      await SubtitleStore.save(sampleSub('sub-b', 'Phim B'));
    });

    await tester.pumpWidget(
      MaterialApp(
        home: SubtitleLibraryScreen(
          includeBookmarks: false,
          source: SubtitleLibrarySource(
            loadSummaries: () => SubtitleStore.summaries(),
            loadBookmarks: () async => const [],
            loadSubtitleFolders: () async => const {},
            loadVideos: ({required bool hidden}) async => const [],
            loadThumbDir: () async => null,
            loadAudio: () async => const [],
          ),
        ),
      ),
    );
    await waitPump(tester, find.byTooltip('Chọn nhiều'));

    await tester.tap(find.byTooltip('Chọn nhiều'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Chọn tất cả'));
    await tester.pumpAndSettle();

    expect(find.byTooltip('Làm lại nhanh'), findsOneWidget);
    await tester.tap(find.byTooltip('Làm lại nhanh'));
    await tester.pumpAndSettle();

    expect(find.text('Làm lại nhanh (2 phụ đề)'), findsOneWidget);
    expect(find.text('Dịch lại bằng AI (giữ câu gốc)'), findsOneWidget);
    expect(find.text('Nghe & dịch lại từ âm thanh đã giữ'), findsOneWidget);
    expect(find.text('Mở trang làm lại từ đầu'), findsOneWidget);
  });
}
