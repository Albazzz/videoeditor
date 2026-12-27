import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video/models/cue.dart';
import 'package:video/screens/subtitle_library_screen.dart';
import 'package:video/screens/subtitle_view_screen.dart';
import 'package:video/services/bookmarks.dart';
import 'package:video/services/subtitle_store.dart';
import 'package:video/widgets/media_browser.dart';
import 'package:video/widgets/saved_thumbnail_card.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    root = await Directory.systemTemp.createTemp('vsub_tags_link_test_');
    SubtitleStore.overrideDir = root;
    Bookmarks.overrideThumbDir = root;
  });

  tearDown(() async {
    SubtitleStore.overrideDir = null;
    Bookmarks.overrideThumbDir = null;
    if (await root.exists()) {
      try {
        await root.delete(recursive: true);
      } catch (_) {}
    }
  });

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 6; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  Future<void> waitFor(WidgetTester tester, Finder f) async {
    for (var i = 0; i < 20 && f.evaluate().isEmpty; i++) {
      await settle(tester);
    }
    expect(f, findsWidgets);
  }

  SavedSubs makeSub({
    required String id,
    required String title,
    required String page,
    List<String> tags = const [],
  }) =>
      SavedSubs(
        id: id,
        title: title,
        page: page,
        source: 'https://cdn.example.com/$id.m3u8',
        language: 'ja',
        updated: DateTime(2026, 12, 17, 10),
        cues: const [
          Cue(start: 0, end: 2, source: 'こんにちは', text: 'Xin chào'),
        ],
        covered: const [(0, 2)],
        duration: 60,
        complete: true,
        tags: tags,
      );
  testWidgets(
    'library grid cards use their content height with pictures hidden',
    (tester) async {
      tester.view.physicalSize = const Size(428, 926);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final old = showPictures.value;
      showPictures.value = false;
      addTearDown(() => showPictures.value = old);
      const cardKey = ValueKey('compact-film');
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: MediaBrowser(
              screen: 'saved',
              fitCardHeight: true,
              rows: MediaRows()
                ..card(
                  () => const SavedThumbnailCard(
                    key: cardKey,
                    picture: SizedBox(),
                    picking: false,
                    selected: false,
                    onTap: null,
                    onLongPress: null,
                    badge: 'Đủ cả phim',
                    duration: '16:37',
                    child: ListTile(
                      title: Text('Tên phim'),
                      subtitle: Text('Có phụ đề'),
                    ),
                  ),
                )
                ..card(
                  () => const SavedThumbnailCard(
                    key: ValueKey('long-title-film'),
                    picture: SizedBox(),
                    picking: false,
                    selected: false,
                    onTap: null,
                    onLongPress: null,
                    progress: 0.5,
                    child: ListTile(
                      title: Text(
                        'Tiêu đề phim dài đủ để xuống dòng',
                        maxLines: 2,
                      ),
                      subtitle: Text('Chưa có phụ đề'),
                    ),
                  ),
                ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.getSize(find.byKey(cardKey)).height, lessThan(130));
      expect(find.text('Có phụ đề'), findsOneWidget);
      final longCard = find.byKey(const ValueKey('long-title-film'));
      expect(
        tester.getSize(find.byKey(cardKey)).height,
        tester.getSize(longCard).height,
      );
      expect(
        tester.getTopLeft(find.text('Có phụ đề')).dy,
        closeTo(tester.getTopLeft(find.text('Chưa có phụ đề')).dy, 1),
      );
    },
  );

  testWidgets('tag filter bar & search filter entries by tag and compact code', (
    tester,
  ) async {
    await tester.runAsync(() async {
      await Bookmarks.add('https://phim.example/1', 'ABC-121 - Phim Một');
      await SubtitleStore.save(
        makeSub(
          id: 'sub-1',
          title: 'ABC-121 - Phim Một',
          page: 'https://phim.example/1',
          tags: ['ABC-121', 'Hành động', 'Yuna'],
        ),
      );
      await Bookmarks.add('https://phim.example/2', 'XYZ-999 - Phim Hai');
      await SubtitleStore.save(
        makeSub(
          id: 'sub-2',
          title: 'XYZ-999 - Phim Hai',
          page: 'https://phim.example/2',
          tags: ['XYZ-999', 'Cổ trang', 'Hành động'],
        ),
      );
      await SubtitleStore.save(
        makeSub(
          id: 'sub-3',
          title: 'ABC-122 - Phim Ba',
          page: 'https://phim.example/3',
          tags: ['ABC-122', 'abc_123'],
        ),
      );
    });

    await tester.pumpWidget(
      MaterialApp(
        home: SubtitleLibraryScreen(
          source: SubtitleLibrarySource(
            loadAudio: () async => const [],
            loadVideos: ({required bool hidden}) async => const [],
            loadThumbDir: () async => root,
          ),
        ),
      ),
    );
    await waitFor(tester, find.text('ABC-121 - Phim Một'));

    await tester.tap(find.byTooltip('Chọn nhiều'));
    await tester.pumpAndSettle();
    expect(find.text('Đã chọn 0'), findsOneWidget);
    expect(find.byTooltip('Làm lại nhanh'), findsNothing);
    await tester.tap(find.text('ABC-121 - Phim Một'));
    await tester.pumpAndSettle();
    expect(find.text('Đã chọn 1'), findsOneWidget);
    await tester.tap(find.byTooltip('Thôi chọn'));
    await tester.pumpAndSettle();

    // Open "Lọc" sheet -> all tags sorted with counts ("2 phim", "1 phim").
    expect(find.text('Lọc'), findsOneWidget);
    await tester.tap(find.text('Lọc'));
    await tester.pumpAndSettle();
    expect(find.text('2 phim'), findsOneWidget);
    expect(find.text('1 phim'), findsWidgets);

    await tester.tap(find.text('Cổ trang'));
    await tester.pumpAndSettle();
    Navigator.of(tester.element(find.text('Tìm tag…'))).pop();
    await settle(tester);

    expect(find.widgetWithText(FilterChip, 'Cổ trang'), findsOneWidget);
    expect(find.text('ABC-121 - Phim Một'), findsNothing);
    expect(find.text('XYZ-999 - Phim Hai'), findsOneWidget);

    await tester.tap(find.text('Xoá lọc'));
    await settle(tester);
    expect(find.text('ABC-121 - Phim Một'), findsOneWidget);

    await tester.tap(find.text('Lọc'));
    await tester.pumpAndSettle();
    expect(find.widgetWithText(FilterChip, 'ABC (2)'), findsOneWidget);
    expect(find.widgetWithText(FilterChip, 'XYZ (1)'), findsOneWidget);
    expect(find.widgetWithText(FilterChip, 'ABC-121 (1)'), findsNothing);
    expect(find.widgetWithText(FilterChip, 'ABC-122 (1)'), findsNothing);
    await tester.tap(find.widgetWithText(FilterChip, 'ABC (2)'));
    await tester.pumpAndSettle();
    Navigator.of(tester.element(find.text('Tìm tag…'))).pop();
    await settle(tester);
    expect(find.widgetWithText(FilterChip, 'ABC'), findsOneWidget);
    expect(find.text('ABC-121 - Phim Một'), findsOneWidget);
    expect(find.text('ABC-122 - Phim Ba'), findsOneWidget);
    expect(find.text('XYZ-999 - Phim Hai'), findsNothing);
    await tester.tap(find.text('Xoá lọc'));
    await settle(tester);

    // Search compact code "abc121" -> debounced filter + suggestions match "ABC-121".
    await tester.enterText(find.byType(TextField).first, 'abc121');
    await settle(tester);
    expect(
      find.descendant(
        of: find.byType(SavedThumbnailCard),
        matching: find.text('ABC-121 - Phim Một'),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.byType(SavedThumbnailCard),
        matching: find.text('XYZ-999 - Phim Hai'),
      ),
      findsNothing,
    );
    expect(find.text('ABC-122 - Phim Ba'), findsNothing);
  });

  testWidgets('select all matches the current search and removes chosen tags', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    const firstPage = 'https://phim.example/selected';
    const otherPage = 'https://phim.example/other';
    await tester.runAsync(() async {
      await Bookmarks.add(firstPage, 'Nhóm Alpha');
      await Bookmarks.update(firstPage, tags: ['Comedy', 'Yuna']);
      await Bookmarks.add(otherPage, 'Nhóm Beta');
      await Bookmarks.update(otherPage, tags: ['Hài']);
      await SubtitleStore.save(
        makeSub(
          id: 'selected-sub',
          title: 'Nhóm Alpha',
          page: firstPage,
          tags: ['Hài', 'Yuna'],
        ),
      );
      await SubtitleStore.save(
        makeSub(
          id: 'selected-file',
          title: 'Nhóm Alpha - file nhập',
          page: 'file:sample.srt',
          tags: ['Hài'],
        ),
      );
    });
    await tester.pumpWidget(
      MaterialApp(
        home: SubtitleLibraryScreen(
          source: SubtitleLibrarySource(
            loadAudio: () async => const [],
            loadVideos: ({required bool hidden}) async => const [],
            loadThumbDir: () async => root,
          ),
        ),
      ),
    );
    await waitFor(tester, find.text('Nhóm Alpha'));

    await tester.tap(find.byTooltip('Chọn nhiều'));
    await tester.pumpAndSettle();
    expect(find.text('Đã chọn 0'), findsOneWidget);
    await tester.tap(find.byTooltip('Chọn tất cả'));
    await tester.pumpAndSettle();
    expect(find.text('Đã chọn 3'), findsOneWidget);

    await tester.enterText(find.byType(TextField).first, 'Alpha');
    await settle(tester);
    await tester.tap(find.byTooltip('Chọn tất cả'));
    await tester.pumpAndSettle();
    expect(find.text('Đã chọn 2'), findsOneWidget);
    await tester.tap(find.byTooltip('Xoá tag'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Chọn tất cả tag'));
    await tester.pumpAndSettle();
    expect(find.text('Xoá 2 tag'), findsOneWidget);
    await tester.tap(find.widgetWithText(CheckboxListTile, 'Yuna'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Xoá 1 tag'));
    await waitFor(tester, find.byTooltip('Chọn nhiều'));

    final bookmarks = (await tester.runAsync(Bookmarks.load))!;
    expect(bookmarks.firstWhere((b) => b.url == firstPage).tags, ['Yuna']);
    expect(bookmarks.firstWhere((b) => b.url == otherPage).tags, ['Hài']);
    final sub = (await tester.runAsync(
      () => SubtitleStore.load('selected-sub'),
    ))!;
    expect(sub.tags, ['Yuna']);
    expect(sub.excludedTagKeys, contains('hài'));
    expect(sub.cues.single.text, 'Xin chào');
    final imported = (await tester.runAsync(
      () => SubtitleStore.load('selected-file'),
    ))!;
    expect(imported.tags, isEmpty);
    expect(imported.cues.single.text, 'Xin chào');
  });

  testWidgets('manual tag edit and edit video link update Bookmark + SavedSubs + thumb key', (
    tester,
  ) async {
    const oldUrl = 'https://old-domain.example/watch/12';
    const newUrl = 'https://new-domain.example/watch/12';

    await tester.runAsync(() async {
      await Bookmarks.createFolder('Yêu thích');
      await Bookmarks.add(oldUrl, 'ABC-121 - Bản Cũ', folder: 'Yêu thích');
      await Bookmarks.saveThumb(oldUrl, Uint8List.fromList([1, 2, 3, 4]));
      await SubtitleStore.save(
        makeSub(
          id: 'sub-edit',
          title: 'ABC-121 - Bản Cũ',
          page: oldUrl,
          tags: ['ABC-121', 'Tag bỏ'],
        ),
      );
      await Bookmarks.moveSubtitles(['sub-edit'], 'Yêu thích');
    });

    await tester.pumpWidget(
      MaterialApp(
        home: SubtitleLibraryScreen(
          source: SubtitleLibrarySource(
            loadAudio: () async => const [],
            loadVideos: ({required bool hidden}) async => const [],
            loadThumbDir: () async => root,
          ),
        ),
      ),
    );
    await waitFor(tester, find.text('Yêu thích'));
    await tester.tap(find.text('Yêu thích'));
    await waitFor(tester, find.text('ABC-121 - Bản Cũ'));

    // 1. Edit tags manually via grouped Thông tin sheet.
    await tester.tap(find.byTooltip('Thêm').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Sửa tag'));
    await tester.pumpAndSettle();

    await tester.tap(find.widgetWithText(InputChip, 'ABC-121'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byWidgetPredicate(
        (w) => w is TextField && w.decoration?.labelText == 'Tên tag',
      ),
      'ABC-122',
    );
    await tester.tap(find.widgetWithText(FilledButton, 'Đổi tên'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Xoá tag Tag bỏ'));
    await tester.pumpAndSettle();

    await tester.enterText(
      find.byWidgetPredicate(
        (w) =>
            w is TextField &&
            w.decoration?.hintText == 'Nhập tag (phân cách bằng dấu phẩy)',
      ),
      'Tâm lý, Hana',
    );
    await tester.tap(find.widgetWithText(FilledButton, 'Lưu'));
    await tester.pumpAndSettle();
    for (var i = 0; i < 20; i++) {
      await settle(tester);
      final check = await tester.runAsync(() => SubtitleStore.load('sub-edit'));
      final bms = await tester.runAsync(Bookmarks.load);
      if (check != null &&
          check.tags.contains('Hana') &&
          (bms?.single.tags.length ?? 0) > 1) {
        break;
      }
    }

    final taggedSub = (await tester.runAsync(() => SubtitleStore.load('sub-edit')))!;
    expect(taggedSub.tags, ['ABC-122', 'Tâm lý', 'Hana']);
    final taggedBm = (await tester.runAsync(Bookmarks.load))!.single;
    expect(taggedBm.tags, ['ABC-122', 'Tâm lý', 'Hana']);

    // The subtitle viewer opens the same editor. Cancelling preserves all tags.
    await tester.tap(find.byTooltip('Thêm').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Xem / sửa phụ đề'));
    await waitFor(tester, find.text('Xin chào'));
    await tester.pumpAndSettle();
    await tester.tap(
      find.descendant(
        of: find.byType(SubtitleViewScreen),
        matching: find.byTooltip('Thêm'),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Sửa tag'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Xoá tag Hana'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Huỷ'));
    await tester.pumpAndSettle();
    expect(
      (await tester.runAsync(() => SubtitleStore.load('sub-edit')))?.tags,
      taggedSub.tags,
    );
    await tester.pageBack();
    await tester.pumpAndSettle();

    // 2. Edit video link -> preserves cues, folder, tags & migrates thumbnail!
    await tester.tap(find.byTooltip('Thêm').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Link video'));
    await tester.pumpAndSettle();

    final fields = find.descendant(
      of: find.byType(AlertDialog),
      matching: find.byType(TextField),
    );
    await tester.enterText(fields.at(0), newUrl);
    await tester.enterText(fields.at(1), '');
    await tester.tap(find.widgetWithText(FilledButton, 'Lưu'));
    await tester.pumpAndSettle();
    for (var i = 0; i < 20; i++) {
      await settle(tester);
      final check = await tester.runAsync(() => SubtitleStore.load('sub-edit'));
      final bms = await tester.runAsync(Bookmarks.load);
      if (check != null &&
          check.page == newUrl &&
          bms?.single.url == newUrl) {
        break;
      }
    }

    final movedSub = (await tester.runAsync(() => SubtitleStore.load('sub-edit')))!;
    expect(movedSub.page, newUrl);
    expect(movedSub.source, isEmpty);
    expect(movedSub.cues.length, 1);
    expect(movedSub.tags, ['ABC-122', 'Tâm lý', 'Hana']);

    final movedBm = (await tester.runAsync(Bookmarks.load))!.single;
    expect(movedBm.url, newUrl);
    expect(movedBm.folder, 'Yêu thích');
    expect(movedBm.tags, ['ABC-122', 'Tâm lý', 'Hana']);

    final dir = (await tester.runAsync(Bookmarks.thumbDir))!;
    expect(
      File(p.join(dir.path, Bookmarks.thumbName(newUrl))).existsSync(),
      isTrue,
    );
  });
}
