import 'dart:convert';
import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video/models/cue.dart';
import 'package:video/screens/subtitle_library_screen.dart';
import 'package:video/services/active_work.dart';
import 'package:video/services/bookmarks.dart';
import 'package:video/services/open_page.dart';
import 'package:video/services/retained_audio.dart';
import 'package:video/services/subtitle_session.dart';
import 'package:video/services/subtitle_store.dart';
import 'package:video/services/translator.dart';
import 'package:video/widgets/saved_thumbnail_card.dart';

SavedSubs _makeSub({
  required String id,
  required String title,
  required String page,
  List<String> tags = const [],
  bool complete = true,
  bool imported = false,
  int lines = 4,
  double duration = 120,
  DateTime? updated,
}) => SavedSubs(
  id: id,
  title: title,
  page: page,
  language: 'ja',
  updated: updated ?? DateTime(2026, 12, 18, 12),
  cues: [
    for (var i = 0; i < lines; i++)
      Cue(
        start: i * 5.0,
        end: i * 5.0 + 3.0,
        source: 'orig-$i',
        text: 'vi-$i',
      ),
  ],
  covered: complete ? [(0, duration)] : const [(0, 30)],
  duration: duration,
  complete: complete,
  imported: imported,
  tags: tags,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  late Directory supportDir;

  setUpAll(() async {
    supportDir = await Directory.systemTemp.createTemp('vsub_cleanup_support_');
  });

  tearDownAll(() async {
    if (await supportDir.exists()) {
      await supportDir.delete(recursive: true);
    }
  });

  setUp(() async {
    Bookmarks.resetForTest();
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    openPageRequest.value = null;
    openPagesRequest.value = null;
    root = await Directory.systemTemp.createTemp('vsub_cleanup_ui_');
    SubtitleStore.overrideDir = root;
    Bookmarks.overrideThumbDir = root;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (_) async => supportDir.path,
        );
    await RetainedAudioStore.instance.list();
  });

  tearDown(() async {
    for (final w in List.of(ActiveWork.all.value)) {
      await ActiveWork.stop(w.session);
    }
    ActiveWork.stopped.value = const [];
    Bookmarks.resetForTest();
    SubtitleStore.overrideDir = null;
    Bookmarks.overrideThumbDir = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          null,
        );
    PaintingBinding.instance.imageCache.clear();
    PaintingBinding.instance.imageCache.clearLiveImages();
    if (await root.exists()) {
      try {
        await root.delete(recursive: true);
      } catch (_) {}
    }
  });

  Future<void> settle(WidgetTester tester, {int ticks = 6}) async {
    for (var i = 0; i < ticks; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump(const Duration(milliseconds: 80));
    }
    await tester.pump(const Duration(milliseconds: 220));
  }

  Future<void> waitFor(WidgetTester tester, Finder finder) async {
    for (var i = 0; i < 25 && finder.evaluate().isEmpty; i++) {
      await settle(tester, ticks: 2);
    }
    expect(finder, findsWidgets);
  }

  void setPhoneSize(WidgetTester tester) {
    tester.view.physicalSize = const Size(428, 926);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
  }

  testWidgets(
    'card ⋯ opens grouped sheet at 428pt for resumable/running/saved-only states and hides removed actions',
    (tester) async {
      setPhoneSize(tester);

      await tester.runAsync(() async {
        await Bookmarks.add('https://phim.example/saved-only', 'Trang Chỉ Lưu');
        await SubtitleStore.save(
          _makeSub(
            id: 'sub-resume',
            title: 'Phim Làm Tiếp',
            page: 'https://phim.example/resume',
            complete: false,
            lines: 10,
            tags: ['Hành động', '2024'],
            updated: DateTime(2026, 12, 18, 12),
          ),
        );
        await SubtitleStore.save(
          _makeSub(
            id: 'sub-running',
            title: 'Phim Đang Chạy',
            page: 'https://phim.example/running',
            imported: true,
            complete: true,
            updated: DateTime(2026, 12, 18, 11),
          ),
        );
      });

      final runningSession = SubtitleSession(
        input: 'https://cdn.example/run.m3u8',
        videoId: 'sub-running',
        language: 'ja',
        translator: PassthroughTranslator(),
      );
      ActiveWork.begin('sub-running', 'Phim Đang Chạy', runningSession);

      final audio = [
        RetainedAudio(
          videoId: 'sub-resume',
          title: 'Phim Làm Tiếp',
          hidden: false,
          bytes: 4096,
          chunks: 1,
          completed: false,
          updated: DateTime(2026, 12, 18),
        ),
      ];

      await tester.pumpWidget(
        MaterialApp(
          home: SubtitleLibraryScreen(
            source: SubtitleLibrarySource(
              loadAudio: () async => audio,
              loadVideos: ({required bool hidden}) async => const [],
              loadThumbDir: () async => root,
            ),
          ),
        ),
      );
      await waitFor(tester, find.text('Phim Làm Tiếp'));
      await settle(tester);

      // Entry with subtitles hides " · Đã lưu trang" cleanly.
      expect(find.textContaining('Đã lưu trang'), findsOneWidget); // only Trang Chỉ Lưu

      // 1) Resumable entry with audio -> bottom sheet with primary + 3 groups.
      final resumeCard = find
          .ancestor(
            of: find.text('Phim Làm Tiếp'),
            matching: find.byType(SavedThumbnailCard),
          )
          .first;
      await tester.tap(
        find.descendant(of: resumeCard, matching: find.byTooltip('Thêm')),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));

      expect(find.text('Xem / sửa phụ đề'), findsOneWidget);
      expect(find.text('Làm tiếp'), findsWidgets);
      expect(find.text('Mở tab mới'), findsOneWidget);
      expect(find.text('Thông tin'), findsOneWidget);
      expect(find.text('Gửi / xuất'), findsOneWidget);
      expect(find.text('Dọn dẹp'), findsOneWidget);
      expect(find.text('Hành động, 2024'), findsOneWidget);
      expect(find.text('Chưa phân loại'), findsOneWidget);
      expect(find.text('Xoá âm thanh đã giữ (4 KB)'), findsOneWidget);
      expect(find.text('Xoá phụ đề'), findsOneWidget);

      // Removed actions from single film card:
      expect(find.text('Mở trang'), findsNothing);
      expect(find.text('Dịch lại (giữ câu gốc & âm thanh)'), findsNothing);
      expect(find.text('Nhận dạng lại từ âm thanh đã lưu'), findsNothing);
      expect(find.text('Làm lại phụ đề từ đầu'), findsNothing);
      expect(find.text('Làm lại nhanh…'), findsNothing);
      expect(find.text('Lưu trang'), findsNothing);
      expect(find.text('Bỏ lưu trang'), findsNothing);
      expect(tester.takeException(), isNull);

      Navigator.of(tester.element(find.text('Thông tin'))).pop();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));

      // 2) Running + imported entry -> Ưu tiên & Dừng, empty Gửi/xuất hidden.
      final runningCard = find
          .ancestor(
            of: find.text('Phim Đang Chạy'),
            matching: find.byType(SavedThumbnailCard),
          )
          .first;
      await tester.tap(
        find.descendant(of: runningCard, matching: find.byTooltip('Thêm')),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));

      expect(find.text('Ưu tiên'), findsOneWidget);
      expect(find.text('Dừng'), findsOneWidget);
      // Four buttons and more: none of them is dropped.
      expect(find.text('Làm lại…'), findsOneWidget);
      expect(find.text('Gửi / xuất'), findsNothing);

      Navigator.of(tester.element(find.text('Thông tin'))).pop();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));

      // 3) Saved page WITHOUT subtitles -> Bỏ lưu trang shown, Xoá phụ đề hidden.
      final savedCard = find
          .ancestor(
            of: find.text('Trang Chỉ Lưu'),
            matching: find.byType(SavedThumbnailCard),
          )
          .first;
      await tester.tap(
        find.descendant(of: savedCard, matching: find.byTooltip('Thêm')),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));

      expect(find.text('Mở tab mới'), findsOneWidget);
      expect(find.text('Bỏ lưu trang'), findsOneWidget);
      expect(find.text('Xoá phụ đề'), findsNothing);
      expect(find.text('Gửi / xuất'), findsNothing);
      expect(tester.takeException(), isNull);

      Navigator.of(tester.element(find.text('Thông tin'))).pop();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      await tester.runAsync(() => ActiveWork.stop(runningSession));
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'Windows desktop opens grouped dialog (<=480) on menu & right-click, and Thông tin edits work without bookmark',
    (tester) async {
      await tester.runAsync(() async {
        await Bookmarks.createFolder('Yêu thích');
        await SubtitleStore.save(
          _makeSub(
            id: 'no-bm-sub',
            title: 'Phim Không Bookmark',
            page: 'https://old.example/film/9',
            tags: ['Cũ'],
          ),
        );
        await Bookmarks.saveThumb(
          'https://old.example/film/9',
          Uint8List.fromList([1, 2, 3, 4]),
        );
      });

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(platform: TargetPlatform.windows),
          home: SubtitleLibraryScreen(
            desktop: true,
            source: SubtitleLibrarySource(
              loadAudio: () async => const [],
              loadVideos: ({required bool hidden}) async => const [],
              loadThumbDir: () async => root,
            ),
          ),
        ),
      );
      await waitFor(tester, find.text('Phim Không Bookmark'));

      // Right-click on card opens desktop Dialog (width <= 480).
      final cardFinder = find.byType(SavedThumbnailCard).first;
      await tester.tap(cardFinder, buttons: kSecondaryMouseButton);
      await tester.pumpAndSettle();
      expect(find.byType(Dialog), findsOneWidget);
      final dialogSize = tester.getSize(
        find.descendant(
          of: find.byType(Dialog),
          matching: find.byType(Material),
        ).first,
      );
      expect(dialogSize.width, lessThanOrEqualTo(480));
      expect(find.text('Lưu trang'), findsNothing);
      expect(find.text('Bỏ lưu trang'), findsNothing);

      // Edit Tag without bookmark -> persists cleanly.
      await tester.tap(find.text('Sửa tag'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byWidgetPredicate(
          (w) =>
              w is TextField &&
              w.decoration?.hintText == 'Nhập tag (phân cách bằng dấu phẩy)',
        ),
        'Mới, Hành động',
      );
      await tester.tap(find.widgetWithText(FilledButton, 'Lưu'));
      await tester.pumpAndSettle();
      SavedSubs? afterTag;
      for (var i = 0; i < 20; i++) {
        await settle(tester, ticks: 2);
        afterTag = await tester.runAsync<SavedSubs?>(
          () => SubtitleStore.load('no-bm-sub'),
        );
        if (afterTag != null && afterTag.tags.length > 1) break;
      }
      expect(afterTag!.tags, ['Cũ', 'Mới', 'Hành động']);

      // Edit Folder without bookmark -> persists cleanly.
      await tester.tap(find.byTooltip('Thêm').first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Thư mục'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(RadioListTile<String>, 'Yêu thích'));
      await tester.tap(find.widgetWithText(FilledButton, 'Chuyển'));
      await tester.pumpAndSettle();
      for (var i = 0; i < 20; i++) {
        await settle(tester, ticks: 2);
        final folders = await Bookmarks.subtitleFolders();
        if (folders['no-bm-sub'] == 'Yêu thích') break;
      }
      expect(
        await Bookmarks.subtitleFolders(),
        containsPair('no-bm-sub', 'Yêu thích'),
      );
      await settle(tester, ticks: 4);

      // Edit Link video without bookmark -> keeps subs/folder/tags & migrates fallback thumb!
      await tester.tap(find.byTooltip('Thêm').first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Link video'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.byType(TextField),
        ).first,
        'https://new.example/film/9',
      );
      await tester.tap(find.widgetWithText(FilledButton, 'Lưu'));
      await tester.pumpAndSettle();
      SavedSubs? moved;
      final thumbDir = (await tester.runAsync(Bookmarks.thumbDir))!;
      final newThumbFile = File(
        p.join(thumbDir.path, Bookmarks.thumbName('https://new.example/film/9')),
      );
      for (var i = 0; i < 20; i++) {
        await settle(tester, ticks: 2);
        moved = await tester.runAsync<SavedSubs?>(
          () => SubtitleStore.load('no-bm-sub'),
        );
        if (moved != null &&
            moved.page == 'https://new.example/film/9' &&
            newThumbFile.existsSync()) {
          break;
        }
      }
      expect(moved!.page, 'https://new.example/film/9');
      expect(moved.tags, ['Cũ', 'Mới', 'Hành động']);
      expect(newThumbFile.existsSync(), isTrue);
      expect(await Bookmarks.load(), isEmpty);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'SubtitleView AppBar has Bối cảnh phim & conditional Làm lại, removes reports export & language, and uses grouped Thêm sheet',
    (tester) async {
      await tester.runAsync(() async {
        await SubtitleStore.save(
          _makeSub(
            id: 'view-full',
            title: 'Phim Có Đủ',
            page: 'https://phim.example/view',
            imported: false,
          ),
        );
        await SubtitleStore.save(
          _makeSub(
            id: 'view-imported',
            title: 'Phim Nhập File',
            page: 'local://srt',
            imported: true,
          ),
        );
      });

      final audio = [
        RetainedAudio(
          videoId: 'view-full',
          title: 'Phim Có Đủ',
          hidden: false,
          bytes: 8192,
          chunks: 1,
          completed: true,
          updated: DateTime(2026, 12, 18),
        ),
      ];

      await tester.pumpWidget(
        MaterialApp(
          home: SubtitleLibraryScreen(
            source: SubtitleLibrarySource(
              loadAudio: () async => audio,
              loadVideos: ({required bool hidden}) async => const [],
              loadThumbDir: () async => null,
            ),
          ),
        ),
      );
      await waitFor(tester, find.text('Phim Có Đủ'));

      // 1) Open full web subtitle in _SubtitleView via card ⋯ -> Xem / sửa phụ đề.
      final fullCard = find
          .ancestor(
            of: find.text('Phim Có Đủ'),
            matching: find.byType(SavedThumbnailCard),
          )
          .first;
      await tester.tap(
        find.descendant(of: fullCard, matching: find.byTooltip('Thêm')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Xem / sửa phụ đề'));
      await waitFor(tester, find.byTooltip('Bối cảnh phim'));
      await tester.pumpAndSettle();

      expect(find.byTooltip('Bối cảnh phim'), findsOneWidget);
      expect(find.byTooltip('Làm lại'), findsOneWidget);
      expect(find.byTooltip('Mở trang này để xem'), findsOneWidget);
      expect(find.byTooltip('Yêu cầu dịch lại'), findsNothing);

      // Tap Làm lại -> shows all 4 conditional actions.
      await tester.tap(find.byTooltip('Làm lại'));
      await tester.pumpAndSettle();
      expect(find.text('Dịch lại (giữ câu gốc & âm thanh)'), findsOneWidget);
      expect(find.text('Yêu cầu dịch lại (chọn đoạn)…'), findsOneWidget);
      expect(find.text('Nhận dạng lại từ âm thanh đã lưu'), findsOneWidget);
      expect(find.text('Làm lại phụ đề từ đầu'), findsOneWidget);
      Navigator.of(tester.element(find.text('Làm lại phụ đề từ đầu'))).pop();
      await tester.pumpAndSettle();

      // Tap Thêm -> grouped sheet with Đổi tên, Lưu file .srt, Xoá; NO export reports/language/context.
      await tester.tap(find.byTooltip('Thêm'));
      await tester.pumpAndSettle();
      expect(find.text('Đổi tên'), findsOneWidget);
      expect(find.text('Lưu file .srt'), findsOneWidget);
      expect(find.text('Xoá'), findsOneWidget);
      expect(find.text('Xuất báo cáo dịch sai'), findsNothing);
      expect(find.text('Ngôn ngữ của video'), findsNothing);
      expect(find.text('Bối cảnh phim'), findsNothing);
      Navigator.of(tester.element(find.text('Đổi tên'))).pop();
      await tester.pumpAndSettle();

      // Line tap still keeps Báo dịch sai (tap line header outside SelectableText).
      await tester.tap(find.text('#1'));
      await tester.pumpAndSettle();
      expect(find.text('Báo dịch sai'), findsOneWidget);
      Navigator.of(tester.element(find.text('Báo dịch sai'))).pop();
      await tester.pumpAndSettle();

      // Back to library, open imported local file subtitle.
      await tester.pageBack();
      await settle(tester);
      await tester.tap(find.text('Phim Nhập File'));
      await waitFor(tester, find.byTooltip('Làm lại'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Làm lại'));
      await tester.pumpAndSettle();

      expect(find.text('Yêu cầu dịch lại (chọn đoạn)…'), findsOneWidget);
      expect(find.text('Dịch lại (giữ câu gốc & âm thanh)'), findsOneWidget);
      expect(find.text('Nhận dạng lại từ âm thanh đã lưu'), findsNothing);
      expect(find.text('Làm lại phụ đề từ đầu'), findsNothing);
    },
  );

  testWidgets(
    'deleting subtitles also deletes only its retained audio; deleting audio keeps subtitles',
    (tester) async {
      final deletedAudio = <String>[];
      var mockAudio = [
        RetainedAudio(
          videoId: 'set-a',
          title: 'Bộ A',
          hidden: false,
          bytes: 5000,
          chunks: 1,
          completed: true,
          updated: DateTime(2026, 12, 18, 12),
        ),
        RetainedAudio(
          videoId: 'set-b',
          title: 'Bộ B',
          hidden: false,
          bytes: 7000,
          chunks: 1,
          completed: true,
          updated: DateTime(2026, 12, 18, 11),
        ),
      ];

      await tester.runAsync(() async {
        await SubtitleStore.save(
          _makeSub(
            id: 'set-a',
            title: 'Bộ A',
            page: 'https://phim.example/shared',
            updated: DateTime(2026, 12, 18, 12),
          ),
        );
        await SubtitleStore.save(
          _makeSub(
            id: 'set-b',
            title: 'Bộ B',
            page: 'https://phim.example/shared',
            updated: DateTime(2026, 12, 18, 11),
          ),
        );
      });

      await tester.pumpWidget(
        MaterialApp(
          home: SubtitleLibraryScreen(
            source: SubtitleLibrarySource(
              loadAudio: () async => mockAudio,
              deleteAudio: (id) async {
                deletedAudio.add(id);
                mockAudio = mockAudio.where((a) => a.videoId != id).toList();
              },
              loadVideos: ({required bool hidden}) async => const [],
              loadThumbDir: () async => null,
            ),
          ),
        ),
      );
      await waitFor(tester, find.text('Bộ A'));

      // 1) Delete Bộ A via card menu -> confirmation mentions sub + audio & deletes ONLY set-a audio.
      final cardA = find
          .ancestor(
            of: find.text('Bộ A'),
            matching: find.byType(SavedThumbnailCard),
          )
          .first;
      await tester.tap(find.descendant(of: cardA, matching: find.byTooltip('Thêm')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('Xoá phụ đề'));
      await tester.tap(find.text('Xoá phụ đề'));
      await tester.pumpAndSettle();
      // Both sets belong to one page, so to one card: it asks which.
      expect(find.text('Chọn bộ phụ đề'), findsOneWidget);
      await tester.tap(find.text('Bộ A').last);
      await tester.pumpAndSettle();
      expect(
        find.textContaining('Xoá phụ đề và âm thanh đã giữ của "Bộ A"'),
        findsOneWidget,
      );
      await tester.tap(find.widgetWithText(FilledButton, 'Xoá'));
      await tester.pumpAndSettle();
      for (var i = 0; i < 20 && deletedAudio.isEmpty; i++) {
        await settle(tester, ticks: 2);
      }

      expect(deletedAudio, ['set-a']);
      expect(await tester.runAsync(() => SubtitleStore.load('set-a')), isNull);
      expect(await tester.runAsync(() => SubtitleStore.load('set-b')), isNotNull);

      // 2) On Bộ B: "Xoá âm thanh đã giữ" deletes audio only, subtitle remains!
      final cardB = find
          .ancestor(
            of: find.text('Bộ B'),
            matching: find.byType(SavedThumbnailCard),
          )
          .first;
      await tester.tap(find.descendant(of: cardB, matching: find.byTooltip('Thêm')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('Xoá âm thanh đã giữ (7 KB)'));
      await tester.tap(find.text('Xoá âm thanh đã giữ (7 KB)'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Xoá âm thanh'));
      await tester.pumpAndSettle();
      for (var i = 0; i < 20 && deletedAudio.length < 2; i++) {
        await settle(tester, ticks: 2);
      }

      expect(deletedAudio, ['set-a', 'set-b']);
      expect(await tester.runAsync(() => SubtitleStore.load('set-b')), isNotNull);
    },
  );

  testWidgets(
    'selection bar grouped Thêm sheet and legacy JSON without new fields work cleanly',
    (tester) async {
      await tester.runAsync(() async {
        // Legacy Bookmark JSON & legacy SavedSubs JSON (no tags / userTitled / filmContext).
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString(
          'bookmarks',
          jsonEncode([
            {
              'url': 'https://legacy.example/saved',
              'title': 'Trang JSON Cũ',
              'folder': '',
              'added': 1700000000000,
            },
          ]),
        );
        final subDir = Directory(p.join(root.path, 'subs'));
        await subDir.create(recursive: true);
        final legacySubFile = File(p.join(subDir.path, 'legacy-1.json'));
        await legacySubFile.writeAsString(
          jsonEncode({
            'id': 'legacy-1',
            'title': 'Phim JSON Cũ',
            'page': 'https://legacy.example/watch',
            'language': 'ja',
            'updated': 1700000100000,
            'cues': [
              [0, 2, 'Chào buổi sáng', 'おはよう'],
            ],
            'covered': [
              [0, 2],
            ],
          }),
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
      await waitFor(tester, find.text('Phim JSON Cũ'));
      expect(find.text('Trang JSON Cũ'), findsOneWidget);

      await tester.tap(find.byTooltip('Chọn nhiều'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Chọn tất cả'));
      await tester.pumpAndSettle();

      await tester.tap(find.byTooltip('Thêm'));
      await tester.pumpAndSettle();

      // Redoing has its own button beside this one.
      expect(find.byTooltip('Làm lại nhanh'), findsOneWidget);
      expect(find.text('Làm lại toàn bộ tag'), findsOneWidget);
      expect(find.text('Thông tin'), findsOneWidget);
      expect(find.text('Gắn / sửa tag hàng loạt…'), findsOneWidget);
      expect(find.text('Chuyển vào thư mục…'), findsOneWidget);
      expect(find.text('Gửi / xuất'), findsOneWidget);
      expect(find.text('Bỏ lưu các trang'), findsOneWidget);
      expect(find.text('Xoá phụ đề'), findsOneWidget);
    },
  );

  testWidgets(
    'search finds genre aliases and shows three code suggestions per row',
    (tester) async {
      setPhoneSize(tester);
      final films = [
        for (final (title, code, genre) in [
          ('Phim thứ nhất', 'ABC', 'Horror'),
          ('Phim thứ hai', 'ABD', 'Hài'),
          ('Phim thứ ba', 'ABE', 'Tình cảm'),
        ])
          SubsInfo(
            id: code,
            title: title,
            page: 'https://film.example/$code',
            source: 'https://cdn.example/$code.mp4',
            language: 'ja',
            updated: DateTime(2026),
            lines: 3,
            untranslated: 0,
            covered: const [],
            tags: [code, genre],
          ),
      ];
      await tester.pumpWidget(
        MaterialApp(
          home: SubtitleLibraryScreen(
            source: SubtitleLibrarySource(
              loadSummaries: () async => films,
              loadStorageBytes: () async => 0,
              loadSubtitleFolders: () async => const {},
              loadBookmarks: () async => const [],
              loadFolders: () async => const [],
              loadAudio: () async => const [],
              loadVideos: ({required hidden}) async => const [],
              loadThumbDir: () async => null,
            ),
          ),
        ),
      );
      await waitFor(tester, find.text('Phim thứ nhất'));
      final search = find.byType(TextField).first;
      await tester.enterText(search, 'kinh di');
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.text('Kinh dị (1)'), findsOneWidget);
      expect(find.text('Phim thứ nhất'), findsOneWidget);
      expect(find.text('Phim thứ hai'), findsNothing);
      await tester.enterText(search, 'AB');
      await tester.pump(const Duration(milliseconds: 250));
      final codeRow = [
        for (final code in ['ABC', 'ABD', 'ABE'])
          tester.getTopLeft(find.widgetWithText(ActionChip, '$code (1)')),
      ];
      expect(codeRow.map((p) => p.dy).toSet(), hasLength(1));
      expect(codeRow.map((p) => p.dx).toSet(), hasLength(3));
      await tester.tap(find.text('Lọc'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Chỉ thể loại'));
      await tester.pumpAndSettle();
      expect(find.text('Tìm thể loại…'), findsOneWidget);
      expect(find.widgetWithText(CheckboxListTile, 'Kinh dị'), findsOneWidget);
      expect(find.widgetWithText(FilterChip, 'ABC (1)'), findsNothing);
    },
  );

  testWidgets(
    'Part 4 dropdown status filter, Lọc tag sheet, multi-tag filter, search suggestions, and 1000-entry/300-tag scale',
    (tester) async {
      setPhoneSize(tester);

      // Build 1000 entries and 300 distinct tags in memory via SubtitleLibrarySource.
      final bigSummaries = <SubsInfo>[
        for (var i = 0; i < 1000; i++)
          SubsInfo(
            id: 'big-$i',
            title: i == 0
                ? 'VIP-001 Đặc Biệt'
                : i == 1
                ? 'VIP-002 Cổ Trang'
                : 'Phim Lớn $i',
            page: 'https://big.example/$i',
            source: 'https://big.example/$i.m3u8',
            language: 'ja',
            updated: DateTime(2026, 12, 18).subtract(Duration(minutes: i)),
            lines: 5,
            untranslated: 0,
            covered: const [(0, 100)],
            duration: 100,
            complete: true,
            tags: i == 0
                ? const ['Tag0', 'Tag1']
                : i == 1
                ? const ['Tag0']
                : ['Tag${i % 300}'],
          ),
      ];
      final bigAudio = [
        RetainedAudio(
          videoId: 'big-0',
          title: 'VIP-001 Đặc Biệt',
          hidden: false,
          bytes: 2048,
          chunks: 1,
          completed: true,
          updated: DateTime(2026, 12, 18),
        ),
      ];

      await tester.pumpWidget(
        MaterialApp(
          home: SubtitleLibraryScreen(
            source: SubtitleLibrarySource(
              loadSummaries: () async => bigSummaries,
              loadStorageBytes: () async => 0,
              loadSubtitleFolders: () async => const {},
              loadBookmarks: () async => const [],
              loadFolders: () async => const [],
              loadAudio: () async => bigAudio,
              loadVideos: ({required bool hidden}) async => const [],
              loadThumbDir: () async => null,
            ),
          ),
        ),
      );
      await waitFor(tester, find.text('VIP-001 Đặc Biệt'));

      // Dropdown shows status with total count & filters to "Chưa xoá âm thanh (1)".
      expect(find.text('Tất cả (1000)'), findsOneWidget);
      await tester.tap(find.text('Tất cả (1000)'));
      await tester.pumpAndSettle();
      expect(find.text('Có phụ đề (1000)'), findsOneWidget);
      expect(find.text('Chưa xoá âm thanh (1)'), findsOneWidget);
      await tester.tap(find.text('Chưa xoá âm thanh (1)'), warnIfMissed: false);
      await tester.pumpAndSettle();
      expect(find.text('VIP-001 Đặc Biệt'), findsOneWidget);
      expect(find.text('VIP-002 Cổ Trang'), findsNothing);

      // Reset dropdown back to Tất cả (1000).
      await tester.tap(find.text('Chưa xoá âm thanh (1)'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Tất cả (1000)').last, warnIfMissed: false);
      await tester.pumpAndSettle();

      // Open "Lọc" sheet -> 300 tags rendered lazily via ListView.builder.
      await tester.tap(find.text('Lọc'));
      await tester.pumpAndSettle();
      expect(find.text('Lọc theo tag (300)'), findsOneWidget);

      tester.view.viewInsets = const FakeViewPadding(bottom: 310);
      addTearDown(tester.view.resetViewInsets);
      await tester.enterText(
        find.byWidgetPredicate(
          (w) => w is TextField && w.decoration?.hintText == 'Tìm tag…',
        ),
        'Tag0',
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      await tester.tap(find.widgetWithText(CheckboxListTile, 'Tag0').first);
      await tester.pumpAndSettle();

      await tester.enterText(
        find.byWidgetPredicate(
          (w) => w is TextField && w.decoration?.hintText == 'Tìm tag…',
        ),
        'Tag1',
      );
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(CheckboxListTile, 'Tag1').first);
      await tester.pumpAndSettle();

      tester.view.resetViewInsets();
      Navigator.of(tester.element(find.text('Tìm tag…'))).pop();
      await settle(tester);

      // Badge shows 2, selected-only chip row shows Tag0 + Tag1, and entry intersection matches VIP-001!
      expect(find.text('2'), findsOneWidget);
      expect(find.widgetWithText(FilterChip, 'Tag0'), findsOneWidget);
      expect(find.widgetWithText(FilterChip, 'Tag1'), findsOneWidget);
      expect(find.text('VIP-001 Đặc Biệt'), findsOneWidget);
      expect(find.text('VIP-002 Cổ Trang'), findsNothing);

      await tester.tap(find.text('Xoá lọc'));
      await settle(tester);

      // Search suggestions when typing: picks title suggestion AND tag suggestion.
      await tester.enterText(find.byType(TextField).first, 'VIP-002');
      await settle(tester);
      expect(find.byIcon(Icons.search), findsWidgets);
      await tester.tap(find.text('VIP-002 Cổ Trang').first);
      await settle(tester);
      expect(
        tester.widget<TextField>(find.byType(TextField).first).controller!.text,
        'VIP-002 Cổ Trang',
      );

      // Typing tag text -> suggestion ActionChip adds tag to selected tag filter.
      await tester.enterText(find.byType(TextField).first, 'Tag1');
      await settle(tester);
      expect(find.widgetWithText(ActionChip, 'Tag1 (4)'), findsOneWidget);
      await tester.tap(find.widgetWithText(ActionChip, 'Tag1 (4)'));
      await settle(tester);
      expect(find.widgetWithText(FilterChip, 'Tag1'), findsOneWidget);
      expect(find.text('VIP-001 Đặc Biệt'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'outer Trang lưu allows deleting Cloud videos from single card ⋯ and multi-select',
    (tester) async {
      setPhoneSize(tester);
      const cloudOne = 'vsub-cloud:videos/cloud-1.mp4';
      const cloudTwo = 'vsub-cloud:videos/cloud-2.mp4';
      const cloudThree = 'vsub-cloud:videos/cloud-3.mp4';
      final deletedCalls = <List<String>>[];

      await tester.runAsync(() async {
        await Bookmarks.add(cloudOne, 'Cloud Một', folder: 'Cloud');
        await Bookmarks.add(cloudTwo, 'Cloud Có Sub', folder: 'Cloud');
        await Bookmarks.add(cloudThree, 'Cloud Ba', folder: 'Cloud');
        await SubtitleStore.save(
          _makeSub(
            id: 'cloud-sub-2',
            title: 'Cloud Có Sub',
            page: cloudTwo,
            tags: const ['ADCM'],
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
              deleteCloudVideos: (pages) async {
                deletedCalls.add(pages);
              },
            ),
          ),
        ),
      );
      await waitFor(tester, find.text('Cloud Một'));

      // Single Cloud card without subs -> grouped sheet has "Xoá khỏi Cloud" & no "Bỏ lưu trang".
      final cardOne = find
          .ancestor(
            of: find.text('Cloud Một'),
            matching: find.byType(SavedThumbnailCard),
          )
          .first;
      await tester.tap(
        find.descendant(of: cardOne, matching: find.byTooltip('Thêm')),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));

      expect(find.text('Bỏ lưu trang'), findsNothing);
      expect(find.text('Xoá khỏi Cloud'), findsOneWidget);
      await tester.tap(find.text('Xoá khỏi Cloud'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));

      expect(find.text('Xoá khỏi Cloud?'), findsOneWidget);
      await tester.tap(find.widgetWithText(FilledButton, 'Xoá'));
      await settle(tester);

      expect(deletedCalls.single, [cloudOne]);
      expect(find.text('Cloud Một'), findsNothing);
      final afterFirst = await tester.runAsync(Bookmarks.load);
      expect(afterFirst!.any((b) => b.url == cloudOne), isFalse);

      // Cloud card merged with local subs -> offers optional local subtitle deletion (kept unchecked by default).
      final cardTwo = find
          .ancestor(
            of: find.text('Cloud Có Sub'),
            matching: find.byType(SavedThumbnailCard),
          )
          .first;
      await tester.tap(
        find.descendant(of: cardTwo, matching: find.byTooltip('Thêm')),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));

      await tester.tap(find.text('Xoá khỏi Cloud'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(
        find.text('Xoá luôn phụ đề và âm thanh trên máy'),
        findsOneWidget,
      );
      await tester.tap(find.text('Xoá luôn phụ đề và âm thanh trên máy'));
      await tester.pump(const Duration(milliseconds: 200));
      await tester.tap(find.widgetWithText(FilledButton, 'Xoá khỏi Cloud'));
      await settle(tester);

      expect(deletedCalls[1], [cloudTwo]);
      expect(
        await tester.runAsync(() => SubtitleStore.load('cloud-sub-2')),
        isNull,
      );
      for (
        var i = 0;
        i < 25 && find.text('Cloud Có Sub').evaluate().isNotEmpty;
        i++
      ) {
        await settle(tester, ticks: 2);
      }
      expect(find.text('Cloud Có Sub'), findsNothing);

      // Multi-select Cloud card -> selection action sheet has "Xoá khỏi Cloud".
      final cardThree = find
          .ancestor(
            of: find.text('Cloud Ba'),
            matching: find.byType(SavedThumbnailCard),
          )
          .first;
      await tester.longPress(cardThree);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      await tester.tap(
        find.descendant(
          of: find.byType(AppBar),
          matching: find.byTooltip('Thêm'),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));

      expect(find.text('Xoá khỏi Cloud'), findsOneWidget);
      await tester.tap(find.text('Xoá khỏi Cloud'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      await tester.tap(find.widgetWithText(FilledButton, 'Xoá'));
      for (
        var i = 0;
        i < 25 && find.text('Cloud Ba').evaluate().isNotEmpty;
        i++
      ) {
        await settle(tester, ticks: 2);
      }

      expect(deletedCalls[2], [cloudThree]);
      expect(find.text('Cloud Ba'), findsNothing);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    '1-5 star rating works in card ⋯, quick edit, batch selection, filter & sort at 428pt',
    (tester) async {
      setPhoneSize(tester);

      await tester.runAsync(() async {
        await Bookmarks.add('https://phim.example/one', 'Phim Một');
        await SubtitleStore.save(
          _makeSub(
            id: 'rate-1',
            title: 'Phim Một',
            page: 'https://phim.example/one',
            updated: DateTime(2026, 12, 20),
          ),
        );
        await Bookmarks.add('https://phim.example/two', 'Phim Hai');
        await SubtitleStore.save(
          _makeSub(
            id: 'rate-2',
            title: 'Phim Hai',
            page: 'https://phim.example/two',
            updated: DateTime(2026, 12, 21),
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
      await waitFor(tester, find.text('Phim Một'));

      // 1) Vote 4 stars via card ⋯ -> Chấm điểm.
      final cardOne = find
          .ancestor(
            of: find.text('Phim Một'),
            matching: find.byType(SavedThumbnailCard),
          )
          .first;
      await tester.tap(
        find.descendant(of: cardOne, matching: find.byTooltip('Thêm')),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));

      expect(find.text('Chấm điểm'), findsOneWidget);
      await tester.tap(find.text('Chấm điểm'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));

      await tester.tap(find.byTooltip('4 sao'));
      await tester.pump();
      expect(find.text('4/5 sao'), findsOneWidget);
      await tester.tap(find.widgetWithText(FilledButton, 'Lưu'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      final cardFourFinder = find.descendant(
        of: find.byType(SavedThumbnailCard),
        matching: find.textContaining('4/5'),
      );
      for (var i = 0; i < 80 && cardFourFinder.evaluate().isEmpty; i++) {
        await settle(tester, ticks: 2);
      }
      expect(cardFourFinder, findsOneWidget);
      final savedOne = await tester.runAsync(() => SubtitleStore.load('rate-1'));
      expect(savedOne!.rating, 4);
      final bms1 = await tester.runAsync(Bookmarks.load);
      expect(
        bms1!.firstWhere((b) => b.url == 'https://phim.example/one').rating,
        4,
      );

      // 2) Filter 4 ★ shows Phim Một and hides unrated Phim Hai.
      await tester.tap(find.byTooltip('Lọc & sắp xếp theo điểm sao'));
      await tester.pumpAndSettle();
      await tester.tap(
        find.widgetWithText(CheckedPopupMenuItem<String>, '4 ★'),
        warnIfMissed: false,
      );
      await settle(tester);

      expect(find.text('Phim Một'), findsOneWidget);
      expect(find.text('Phim Hai'), findsNothing);

      // Reset rating filter & sort high-to-low puts 4/5 Phim Một first (column 0 in 2-col grid).
      await tester.tap(find.byTooltip('Lọc & sắp xếp theo điểm sao'));
      await tester.pumpAndSettle();
      await tester.tap(
        find.widgetWithText(CheckedPopupMenuItem<String>, 'Tất cả điểm'),
        warnIfMissed: false,
      );
      await settle(tester);

      await tester.tap(find.byTooltip('Lọc & sắp xếp theo điểm sao'));
      await tester.pumpAndSettle();
      await tester.tap(
        find.widgetWithText(
          CheckedPopupMenuItem<String>,
          'Sắp xếp: Điểm cao → thấp',
        ),
        warnIfMissed: false,
      );
      await settle(tester);

      final dxOne = tester.getTopLeft(find.text('Phim Một')).dx;
      final dxTwo = tester.getTopLeft(find.text('Phim Hai')).dx;
      expect(dxOne, lessThan(dxTwo));

      // 3) Batch rate all entries 5 stars via selection bar.
      await tester.tap(find.byTooltip('Chọn nhiều'));
      await tester.pump();
      await tester.tap(find.byTooltip('Chọn tất cả'));
      await tester.pump();
      await tester.tap(
        find.descendant(
          of: find.byType(AppBar),
          matching: find.byTooltip('Thêm'),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));

      await tester.tap(find.text('Chấm điểm hàng loạt…'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      await tester.tap(find.byTooltip('5 sao'));
      await tester.pump();
      await tester.tap(find.widgetWithText(FilledButton, 'Lưu'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      final cardFiveFinder = find.descendant(
        of: find.byType(SavedThumbnailCard),
        matching: find.textContaining('5/5'),
      );
      for (var i = 0; i < 80 && cardFiveFinder.evaluate().length < 2; i++) {
        await settle(tester, ticks: 2);
      }
      expect(cardFiveFinder, findsNWidgets(2));
      expect(
        (await tester.runAsync(() => SubtitleStore.load('rate-2')))!.rating,
        5,
      );
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    },
  );
}
