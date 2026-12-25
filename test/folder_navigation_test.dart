import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video/main.dart';
import 'package:video/models/cue.dart';
import 'package:video/screens/saved_pages_screen.dart';
import 'package:video/screens/subtitle_library_screen.dart';
import 'package:video/services/bookmarks.dart';
import 'package:video/services/open_page.dart';
import 'package:video/services/page_translation.dart';
import 'package:video/services/retained_audio.dart';
import 'package:video/services/subtitle_store.dart';
import 'package:video/widgets/bookmarks_sheet.dart';
import 'package:video/widgets/folder_group.dart';
import 'package:video/widgets/media_browser.dart';
import 'package:video/widgets/saved_thumbnail_card.dart';

import 'browser_screen_test.dart' show FakeBrowserPlatform;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late Directory supportDir;

  setUpAll(() async {
    supportDir = await Directory.systemTemp.createTemp('folder_support');
  });
  tearDownAll(() async {
    for (var i = 0; ; i++) {
      try {
        if (await supportDir.exists()) await supportDir.delete(recursive: true);
        return;
      } on PathAccessException {
        if (i >= 5) rethrow;
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }
  });
  testWidgets('428 pt: lazy grid, list preference and independent screens', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(428, 926);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    int built = 0;
    Widget view(String key) => MaterialApp(
      home: Scaffold(
        body: MediaBrowser(
          key: ValueKey(key),
          screen: key,
          itemCount: 1000,
          itemBuilder: (_, i) {
            built++;
            return Text('Phim $i');
          },
        ),
      ),
    );
    await tester.pumpWidget(view('local'));
    await tester.pumpAndSettle();
    expect(
      tester.getTopLeft(find.text('Phim 0')).dy,
      tester.getTopLeft(find.text('Phim 1')).dy,
    );
    expect(
      tester.getTopLeft(find.text('Phim 2')).dy,
      greaterThan(tester.getTopLeft(find.text('Phim 1')).dy),
    );
    expect(built, lessThan(40));
    await tester.tap(find.text('Danh sách'));
    await tester.pumpAndSettle();
    expect(find.byType(SliverGrid), findsNothing);
    await tester.pumpWidget(view('cloud'));
    await tester.pumpAndSettle();
    expect(find.byType(SliverGrid), findsOneWidget);
    await tester.pumpWidget(view('local'));
    await tester.pumpAndSettle();
    expect(find.text('Lưới'), findsOneWidget);
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    InAppWebViewPlatform.instance = FakeBrowserPlatform();
    openPageRequest.value = null;
    openPagesRequest.value = null;
    openSubtitleLibrary.value = 0;
    dir = await Directory.systemTemp.createTemp('folder_navigation');
    SubtitleStore.overrideDir = dir;
    PageTranslations.overrideDir = dir;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (_) async => supportDir.path,
        );
    // The shared audio store caches its directory future across screens.
    await RetainedAudioStore.instance.list();
    await Bookmarks.createFolder('Phim');
    await Bookmarks.add(
      'https://example.org/1',
      'Tập trong thư mục',
      folder: 'Phim',
    );
    await Bookmarks.add('https://example.org/free', 'Trang chưa xếp');
  });

  tearDown(() async {
    SubtitleStore.overrideDir = null;
    PageTranslations.overrideDir = null;
    openPageRequest.value = null;
    openPagesRequest.value = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          null,
        );
    await dir.delete(recursive: true);
  });

  Future<void> settleFiles(WidgetTester tester) async {
    // Preferences and file reads alternate across the test's fake clock.
    for (var i = 0; i < 6; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 30)),
      );
      await tester.pump(const Duration(milliseconds: 100));
    }
    await tester.pump(const Duration(milliseconds: 300));
  }

  Future<void> waitFor(WidgetTester tester, Finder target) async {
    for (var i = 0; i < 20 && target.evaluate().isEmpty; i++) {
      await settleFiles(tester);
    }
    expect(target, findsWidgets);
  }

  Future<void> openHome(WidgetTester tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(const MaterialApp(home: HomeScreen()));
    await settleFiles(tester);
  }

  Future<void> reveal(
    WidgetTester tester,
    Finder target, {
    bool subtitles = false,
  }) async {
    final list = find.byKey(
      PageStorageKey(subtitles ? 'subtitle-library-list' : 'bookmark-list'),
    );
    await tester.scrollUntilVisible(
      target,
      200,
      scrollable: find
          .descendant(of: list, matching: find.byType(Scrollable))
          .first,
    );
    await tester.pumpAndSettle();
  }

  Future<void> seedSubtitles(WidgetTester tester, {int sets = 1}) async {
    await tester.runAsync(() async {
      for (var i = 1; i <= sets; i++) {
        await SubtitleStore.save(
          SavedSubs(
            id: 'merged-$i',
            title: 'Bộ phụ đề $i',
            page: 'https://example.org/1',
            language: 'ja',
            updated: DateTime(2026, 12, i),
            cues: [Cue(start: 0, end: 1, text: 'Nội dung bộ $i')],
            covered: const [(0, 1)],
            complete: true,
          ),
        );
      }
    });
  }

  Future<void> openMergedMenu(WidgetTester tester) async {
    final card = find
        .ancestor(
          of: find.text('Tập trong thư mục'),
          matching: find.byType(SavedThumbnailCard),
        )
        .first;
    final menu = find.descendant(of: card, matching: find.byTooltip('Thêm'));
    await tester.ensureVisible(menu);
    await tester.tap(menu);
    await settleFiles(tester);
  }

  Finder cardText(String label) => find.descendant(
    of: find.byType(SavedThumbnailCard),
    matching: find.text(label),
  );

  testWidgets('one shared tab joins a bookmark with all its subtitle sets', (
    tester,
  ) async {
    await seedSubtitles(tester, sets: 2);
    await openHome(tester);
    await tester.tap(find.text('Trang lưu'));
    await settleFiles(tester);
    expect(
      tester.widget<NavigationBar>(find.byType(NavigationBar)).destinations,
      hasLength(3),
    );
    expect(find.text('Phụ đề'), findsNothing);
    await tester.enterText(find.byType(TextField).first, 'Tập trong');
    await settleFiles(tester);
    expect(cardText('Tập trong thư mục'), findsOneWidget);
    expect(find.text('Có phụ đề · 2 bộ'), findsOneWidget);
    await openMergedMenu(tester);
    expect(find.text('Bỏ lưu trang'), findsNothing);
    expect(find.text('Xem / sửa phụ đề'), findsOneWidget);
    await tester.tap(find.text('Xem / sửa phụ đề'));
    await settleFiles(tester);
    expect(find.text('Chọn bộ phụ đề'), findsOneWidget);
    await tester.tap(find.text('Bộ phụ đề 1'));
    await settleFiles(tester);
    expect(find.text('Nội dung bộ 1'), findsOneWidget);
    expect(find.text('Nội dung bộ 2'), findsNothing);
    expect(
      (await tester.runAsync(
        () => SubtitleStore.load('merged-2'),
      ))!.cues.single.text,
      'Nội dung bộ 2',
    );
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'moving a shared page moves all subtitles and deleting subs keeps the bookmark',
    (tester) async {
      await seedSubtitles(tester);
      await Bookmarks.createFolder('Khác');
      await openHome(tester);
      await tester.tap(find.text('Trang lưu'));
      await settleFiles(tester);
      await tester.enterText(find.byType(TextField).first, 'Tập trong');
      await settleFiles(tester);
      await openMergedMenu(tester);
      await tester.tap(find.text('Thư mục'));
      await settleFiles(tester);
      await tester.tap(find.widgetWithText(RadioListTile<String>, 'Khác'));
      await tester.tap(find.widgetWithText(FilledButton, 'Chuyển'));
      await settleFiles(tester);
      expect(
        (await Bookmarks.load())
            .singleWhere((b) => b.url.endsWith('/1'))
            .folder,
        'Khác',
      );
      expect((await Bookmarks.subtitleFolders())['merged-1'], 'Khác');
      await openMergedMenu(tester);
      await tester.tap(find.text('Xoá phụ đề'));
      await settleFiles(tester);
      await tester.tap(find.widgetWithText(FilledButton, 'Xoá'));
      await settleFiles(tester);
      expect(await Bookmarks.contains('https://example.org/1'), isTrue);
      expect(
        await tester.runAsync(() => SubtitleStore.load('merged-1')),
        isNull,
      );
      await settleFiles(tester);
      final list = find.byKey(const PageStorageKey('bookmark-list'));
      tester
          .state<ScrollableState>(
            find.descendant(of: list, matching: find.byType(Scrollable)).first,
          )
          .position
          .jumpTo(0);
      await waitFor(tester, find.text('Đã lưu trang · Chưa có phụ đề'));
      expect(find.text('Đã lưu trang · Chưa có phụ đề'), findsOneWidget);
      await openMergedMenu(tester);
      expect(find.text('Xem / sửa phụ đề'), findsNothing);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'bulk moving shared entries moves bookmarks and each subtitle set',
    (tester) async {
      await seedSubtitles(tester, sets: 2);
      await Bookmarks.add(
        'https://example.org/2',
        'Tập thứ hai',
        folder: 'Phim',
      );
      await Bookmarks.createFolder('Khác');
      await openHome(tester);
      openSubtitleLibrary.value++;
      await settleFiles(tester);
      expect(
        tester.widget<NavigationBar>(find.byType(NavigationBar)).selectedIndex,
        1,
      );
      await tester.enterText(find.byType(TextField).first, 'Tập');
      await settleFiles(tester);
      await reveal(tester, cardText('Tập trong thư mục'));
      await tester.longPress(cardText('Tập trong thư mục'));
      await settleFiles(tester);
      await reveal(tester, cardText('Tập thứ hai'));
      await tester.tap(cardText('Tập thứ hai'));
      await settleFiles(tester);
      expect(find.text('Đã chọn 2'), findsOneWidget);
      final menu = find.descendant(
        of: find.byType(AppBar),
        matching: find.byTooltip('Thêm'),
      );
      await tester.tap(menu);
      await settleFiles(tester);
      await tester.tap(find.text('Chuyển vào thư mục…'));
      await settleFiles(tester);
      await tester.tap(find.widgetWithText(RadioListTile<String>, 'Khác'));
      await tester.tap(find.widgetWithText(FilledButton, 'Chuyển'));
      await settleFiles(tester);
      final saved = await Bookmarks.load();
      expect(
        saved
            .where((b) => b.title.startsWith('Tập'))
            .every((b) => b.folder == 'Khác'),
        isTrue,
      );
      expect(
        await Bookmarks.subtitleFolders(),
        containsPair('merged-1', 'Khác'),
      );
      expect(
        await Bookmarks.subtitleFolders(),
        containsPair('merged-2', 'Khác'),
      );
      expect(openPageRequest.value, isNull);
      expect(find.text('Đã chọn 2'), findsNothing);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'removing a bookmark keeps its subtitles in the displayed folder',
    (tester) async {
      await seedSubtitles(tester, sets: 2);
      await tester.runAsync(() async {
        await Bookmarks.moveSubtitles(const ['merged-1', 'merged-2'], 'Phim');
        await Bookmarks.remove('https://example.org/1');
      });
      await openHome(tester);
      await tester.tap(find.text('Trang lưu'));
      await settleFiles(tester);
      expect(await Bookmarks.contains('https://example.org/1'), isFalse);
      expect(
        await Bookmarks.subtitleFolders(),
        containsPair('merged-1', 'Phim'),
      );
      expect(
        await Bookmarks.subtitleFolders(),
        containsPair('merged-2', 'Phim'),
      );
      expect(
        await tester.runAsync(() => SubtitleStore.load('merged-1')),
        isNotNull,
      );
      expect(
        await tester.runAsync(() => SubtitleStore.load('merged-2')),
        isNotNull,
      );
      await tester.enterText(find.byType(TextField).first, 'Bộ phụ đề');
      await settleFiles(tester);
      expect(find.text('Có phụ đề · 2 bộ'), findsOneWidget);
      expect(cardText('Bộ phụ đề 2'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('saved page round trip keeps folder, search and refreshes data', (
    tester,
  ) async {
    await openHome(tester);
    await tester.tap(find.text('Trang lưu'));
    await settleFiles(tester);
    await tester.tap(find.text('Phim'));
    await settleFiles(tester);
    await reveal(tester, find.text('Chưa có thư mục'));
    expect(find.text('Chưa có thư mục'), findsOneWidget);
    final entry = find.ancestor(
      of: find.text('Tập trong thư mục'),
      matching: find.byType(FolderGroupEntry),
    );
    expect(entry, findsOneWidget);
    await tester.enterText(find.byType(TextField).first, 'Tập');
    await settleFiles(tester);
    await reveal(tester, cardText('Tập trong thư mục'));
    await tester.tap(cardText('Tập trong thư mục'));
    await settleFiles(tester);
    expect(openPageRequest.value, 'https://example.org/1');
    expect(find.byType(SavedPagesScreen), findsNothing);
    // A page saved elsewhere must appear without rebuilding this tab's state.
    await Bookmarks.add('https://example.org/2', 'Tập mới', folder: 'Phim');
    await tester.tap(find.text('Trang lưu'));
    for (var i = 0; i < 20 && cardText('Tập mới').evaluate().isEmpty; i++) {
      await settleFiles(tester);
    }
    expect(cardText('Tập trong thư mục'), findsOneWidget);
    expect(cardText('Tập mới'), findsOneWidget);
    expect(
      tester.widget<TextField>(find.byType(TextField).first).controller!.text,
      'Tập',
    );
    await tester.enterText(find.byType(TextField).first, '');
    await settleFiles(tester);
    expect(find.text('Tập trong thư mục'), findsOneWidget);
    await reveal(tester, find.text('Chưa có thư mục'));
    expect(find.text('Chưa có thư mục'), findsOneWidget);
    expect((await Bookmarks.load()).first.folder, 'Phim');
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('opening a saved page keeps the list scroll position on return', (
    tester,
  ) async {
    for (var i = 0; i < 16; i++) {
      await Bookmarks.add(
        'https://example.org/scroll/$i',
        'Cuộn $i',
        folder: 'Phim',
      );
    }
    await openHome(tester);
    await tester.tap(find.text('Trang lưu'));
    await settleFiles(tester);
    await tester.tap(find.text('Phim'));
    await settleFiles(tester);
    final list = find.byKey(const PageStorageKey('bookmark-list'));
    await tester.drag(list, const Offset(0, -400));
    await settleFiles(tester);
    ScrollPosition position() => tester
        .state<ScrollableState>(
          find.descendant(of: list, matching: find.byType(Scrollable)).first,
        )
        .position;
    final before = position().pixels;
    expect(before, greaterThan(0));
    await tester.tap(
      find
          .byWidgetPredicate(
            (w) =>
                w is ListTile &&
                w.title is Text &&
                ((w.title as Text).data?.startsWith('Cuộn ') ?? false),
          )
          .hitTestable()
          .first,
    );
    await settleFiles(tester);
    await tester.tap(find.text('Trang lưu'));
    await settleFiles(tester);
    expect(position().pixels, closeTo(before, 1));
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('subtitle round trip keeps the folder open', (tester) async {
    await tester.runAsync(() async {
      for (final id in ['inside', 'outside']) {
        await SubtitleStore.save(
          SavedSubs(
            id: id,
            title: id == 'inside' ? 'Phụ đề trong thư mục' : 'Phụ đề chưa xếp',
            page: 'https://example.org/$id',
            language: 'ja',
            updated: DateTime(2026),
            cues: const [Cue(start: 0, end: 1, text: 'Xin chào')],
            covered: const [(0, 1)],
            complete: true,
          ),
        );
      }
      await Bookmarks.moveSubtitles(['inside'], 'Phim');
    });
    await openHome(tester);
    await tester.tap(find.text('Trang lưu'));
    await settleFiles(tester);
    await tester.tap(find.text('Phim'));
    await settleFiles(tester);
    expect(
      find.ancestor(
        of: find.text('Phụ đề trong thư mục'),
        matching: find.byType(FolderGroupEntry),
      ),
      findsOneWidget,
    );
    await reveal(tester, find.text('Phụ đề trong thư mục'));
    await tester.tap(find.text('Phụ đề trong thư mục'));
    await settleFiles(tester);
    expect(openPageRequest.value, 'https://example.org/inside');
    expect(find.byType(SubtitleLibraryScreen), findsNothing);
    await tester.tap(find.text('Trang lưu'));
    await settleFiles(tester);
    expect(find.text('Phụ đề trong thư mục'), findsOneWidget);
    await reveal(tester, find.text('Phụ đề chưa xếp'));
    expect(find.text('Phụ đề chưa xếp'), findsOneWidget);
    expect((await Bookmarks.subtitleFolders())['inside'], 'Phim');
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('drop a page into a folder and suggest the same site', (
    tester,
  ) async {
    await Bookmarks.add('https://sample.example/a', 'Movie');
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: BookmarksView(onOpen: (_) {})),
      ),
    );
    await settleFiles(tester);
    final photo = find
        .descendant(
          of: find.ancestor(
            of: find.text('Movie'),
            matching: find.byType(SavedThumbnailCard),
          ),
          matching: find.byType(AspectRatio),
        )
        .first;
    final gesture = await tester.startGesture(tester.getCenter(photo));
    await tester.pump(const Duration(milliseconds: 650));
    await gesture.moveTo(tester.getCenter(find.text('Phim')));
    await tester.pump();
    await gesture.up();
    await settleFiles(tester);
    expect(
      (await Bookmarks.load()).firstWhere((e) => e.title == 'Movie').folder,
      'Phim',
    );
    expect(
      await Bookmarks.suggestedFolder('https://sample.example/b', 'Other'),
      'Phim',
    );
  });

  for (final subtitles in [false, true]) {
    testWidgets(
      '${subtitles ? 'subtitles' : 'saved pages'} selection keeps scroll and folders until explicitly opened',
      (tester) async {
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        await tester.runAsync(() async {
          await Bookmarks.createFolder('A đang đóng');
          final inFolder = <String>[];
          for (var i = 0; i < 18; i++) {
            final closed = i == 17;
            final id = 'selection-$i';
            final title = closed
                ? 'Nội dung chỉ hiện khi tự mở'
                : 'Danh sách $i với tên video dài để kiểm tra bố cục khi chọn nhiều';
            if (subtitles) {
              await SubtitleStore.save(
                SavedSubs(
                  id: id,
                  title: title,
                  page: 'https://example.org/$id',
                  language: 'ja',
                  updated: DateTime(2026, 11, 24, 0, i),
                  cues: const [Cue(start: 0, end: 1, text: 'Xin chào')],
                  covered: const [(0, 400)],
                  duration: 1000,
                ),
              );
              if (closed) {
                await Bookmarks.moveSubtitles([id], 'A đang đóng');
              } else {
                inFolder.add(id);
              }
            } else {
              await Bookmarks.add(
                'https://example.org/$id',
                title,
                folder: closed ? 'A đang đóng' : 'Phim',
              );
            }
          }
          if (subtitles) await Bookmarks.moveSubtitles(inFolder, 'Phim');
        });
        await tester.pumpWidget(
          MaterialApp(
            home: subtitles
                ? const SubtitleLibraryScreen()
                : Scaffold(
                    body: BookmarksView(
                      onOpen: (_) => fail('Selection must not open a page'),
                    ),
                  ),
          ),
        );
        await settleFiles(tester);
        for (var i = 0; i < 10 && find.text('Phim').evaluate().isEmpty; i++) {
          await settleFiles(tester);
        }
        await tester.tap(find.text('Phim'));
        await settleFiles(tester);
        final list = find.byKey(
          PageStorageKey(subtitles ? 'subtitle-library-list' : 'bookmark-list'),
        );
        await tester.drag(list, const Offset(0, -600));
        await tester.pumpAndSettle();
        ScrollPosition position() => tester
            .state<ScrollableState>(
              find
                  .descendant(of: list, matching: find.byType(Scrollable))
                  .first,
            )
            .position;
        final visible = find
            .byWidgetPredicate(
              (w) =>
                  w is ListTile &&
                  w.title is Text &&
                  ((w.title as Text).data?.startsWith('Danh sách ') ?? false),
            )
            .hitTestable()
            .first;
        final title = (tester.widget<ListTile>(visible).title as Text).data!;
        final target = find
            .ancestor(of: find.text(title), matching: find.byType(ListTile))
            .first;
        final before = position().pixels;
        final top = tester.getTopLeft(target).dy;
        final card = find
            .ancestor(of: target, matching: find.byType(SavedThumbnailCard))
            .first;
        final photo = find
            .descendant(of: card, matching: find.byType(AspectRatio))
            .first;
        final photoSize = tester.getSize(photo);
        expect(photoSize.width, inInclusiveRange(160, 195));
        expect(photoSize.height, closeTo(photoSize.width * 9 / 16, 1));
        expect(tester.getBottomLeft(photo).dy, lessThanOrEqualTo(top));
        expect(before, greaterThan(0));
        await tester.longPress(target);
        await tester.pumpAndSettle();
        expect(find.text('Đã chọn 1'), findsOneWidget);
        expect(position().pixels, closeTo(before, 1));
        expect(tester.getTopLeft(target).dy, closeTo(top, 1));
        await tester.tap(find.byTooltip('Thôi chọn'));
        await tester.pumpAndSettle();
        expect(position().pixels, closeTo(before, 1));
        expect(tester.getTopLeft(target).dy, closeTo(top, 1));

        await tester.longPress(target);
        await tester.pumpAndSettle();
        await tester.drag(list, const Offset(0, 2000));
        await tester.pumpAndSettle();
        Finder folder(String title) => find.byWidgetPredicate(
          (w) => w is FolderGroupHeader && w.title == title,
        );
        expect(
          tester.widget<FolderGroupHeader>(folder('A đang đóng')).expanded,
          false,
        );
        await tester.tap(find.text('A đang đóng'));
        await tester.pumpAndSettle();
        expect(
          tester.widget<FolderGroupHeader>(folder('A đang đóng')).expanded,
          true,
        );
        await tester.tap(find.text('Nội dung chỉ hiện khi tự mở'));
        await tester.pumpAndSettle();
        expect(find.text('Đã chọn 2'), findsOneWidget);
        await tester.tap(find.byTooltip('Thôi chọn'));
        await tester.pumpAndSettle();
        expect(
          tester.widget<FolderGroupHeader>(folder('A đang đóng')).expanded,
          true,
        );
        await tester.scrollUntilVisible(
          folder('Phim'),
          100,
          scrollable: find
              .descendant(of: list, matching: find.byType(Scrollable))
              .first,
        );
        expect(tester.widget<FolderGroupHeader>(folder('Phim')).expanded, true);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox());
      },
    );
  }

  testWidgets('reopening bookmarks sheet restores expanded folders', (
    tester,
  ) async {
    String? opened;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () async => opened = await showBookmarks(context),
              child: const Text('Mở danh sách'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Mở danh sách'));
    await settleFiles(tester);
    await tester.tap(find.text('Phim'));
    await settleFiles(tester);
    await reveal(tester, find.text('Tập trong thư mục'));
    await tester.tap(find.text('Tập trong thư mục'));
    await settleFiles(tester);
    expect(opened, 'https://example.org/1');
    await tester.tap(find.text('Mở danh sách'));
    await settleFiles(tester);
    expect(find.text('Tập trong thư mục'), findsOneWidget);
    await reveal(tester, find.text('Chưa có thư mục'));
    expect(find.text('Chưa có thư mục'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'viewer redo menu offers retranslate without redownloading when recognized lines exist',
    (tester) async {
      await seedSubtitles(tester, sets: 1);
      await openHome(tester);
      await tester.tap(find.text('Trang lưu'));
      await settleFiles(tester);
      await tester.enterText(find.byType(TextField).first, 'Tập trong');
      await settleFiles(tester);
      await openMergedMenu(tester);
      expect(find.text('Dịch lại (giữ câu gốc & âm thanh)'), findsNothing);
      await tester.tap(find.text('Xem / sửa phụ đề'));
      await settleFiles(tester);
      await tester.tap(find.byTooltip('Làm lại'));
      await settleFiles(tester);
      expect(find.text('Dịch lại (giữ câu gốc & âm thanh)'), findsOneWidget);
      await tester.tap(find.text('Dịch lại (giữ câu gốc & âm thanh)'));
      await settleFiles(tester);
      expect(find.text('Dịch lại phụ đề'), findsOneWidget);
      expect(find.text('Đổi model/nguồn…'), findsOneWidget);
      expect(find.text('Sửa prompt…'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    },
  );
}
