import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video/models/cue.dart';
import 'package:video/services/ai_metadata.dart';
import 'package:video/services/app_settings.dart';
import 'package:video/services/batch_retranslate.dart';
import 'package:video/services/bookmarks.dart';
import 'package:video/services/openrouter_translator.dart';
import 'package:video/services/saved_library.dart';
import 'package:video/services/subtitle_revision.dart';
import 'package:video/services/subtitle_store.dart';
import 'package:video/widgets/film_metadata_review.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    OpenRouterTranslator.resetRateLimits();
    root = await Directory.systemTemp.createTemp('vsub_meta_test_');
    SubtitleStore.overrideDir = root;
    SubtitleRevisionManager.overrideDir = root;
    await appSettings.load();
  });

  tearDown(() async {
    await SubtitleRevisionManager.instance.resetForTest();
    SubtitleStore.overrideDir = null;
    SubtitleRevisionManager.overrideDir = null;
    if (await root.exists()) {
      await root.delete(recursive: true);
    }
  });

  for (final review in [false, true]) {
    test(
      'automatically generates title and separate performer tags with review $review',
      () async {
        appSettings.setAiOption('filmMetadataApproval', review);
        await appSettings.setOpenRouterKey('test-key');
        appSettings.setSummaryEngine(kOpenRouter.id);
        final bookmark = await Bookmarks.add(
          'https://phim.example/saved-$review',
          'ABC-121 夏日',
          originalTitle: 'ABC-121 夏日',
          description: '出演者：山田 葵、佐藤 美香',
        );
        var requests = 0;
        await http.runWithClient(
          () async {
            expect(
              BatchRetranslate.enqueueAutomaticMetadata(
                bookmark.url,
                bookmark: bookmark,
              ),
              isTrue,
            );
            await BatchRetranslate.idle();
          },
          () => MockClient((request) async {
            requests++;
            final body = jsonDecode(request.body) as Map<String, dynamic>;
            final instruction =
                (body['messages'] as List).first['content'] as String;
            return http.Response.bytes(
              utf8.encode(
                jsonEncode({
                  'choices': [
                    {
                      'message': {
                        'content': instruction.contains('Tiêu đề:')
                            ? 'Tiêu đề: Mùa hè\nDiễn viên: 山田 葵, 佐藤 美香'
                            : 'Tags: ABC\nDiễn viên: 山田 葵, 佐藤 美香\nThể loại: Tình cảm',
                      },
                    },
                  ],
                }),
              ),
              200,
              headers: {'content-type': 'application/json; charset=utf-8'},
            );
          }),
        );
        expect(requests, 2);
        if (review) {
          final before = (await Bookmarks.load()).single;
          expect(before.title, bookmark.title);
          expect(before.tags, isEmpty);
          final draft = FilmMetadataDraft.pending.value[bookmark.url]!;
          expect(draft.title, 'ABC-121 - Mùa hè - 山田 葵, 佐藤 美香');
          await draft.approve('ABC-121 - Hè năm ấy - 山田 葵', ['ABC', '山田 葵']);
          expect(FilmMetadataDraft.pending.value[bookmark.url], isNull);
          final approved = (await Bookmarks.load()).single;
          expect(approved.title, 'ABC-121 - Hè năm ấy - 山田 葵');
          expect(approved.tags, ['ABC', '山田 葵']);
          expect(approved.userTitled, isTrue);
          return;
        }
        final saved = (await Bookmarks.load()).single;
        expect(saved.title, 'ABC-121 - Mùa hè - 山田 葵, 佐藤 美香');
        expect(saved.tags, containsAll(['ABC', '山田 葵', '佐藤 美香', 'Tình cảm']));
        expect(BatchRetranslate.metadataWork.value[bookmark.url], isNull);
      },
    );
  }

  test('discarding a metadata draft never applies it', () async {
    appSettings.setAiOption('filmMetadataApproval', true);
    await FilmMetadataDraft.reviewOrApply(
      id: 'discard',
      film: 'Phim',
      title: 'Đề xuất',
      tags: ['ABC'],
      apply: (_, _) async => fail('Discarded metadata was applied'),
    );
    final draft = FilmMetadataDraft.pending.value['discard']!;
    draft.discard();
    expect(FilmMetadataDraft.pending.value, isEmpty);
    await draft.approve(draft.title, draft.tags);
  });

  testWidgets('review dialog saves the edited title and selected tags', (tester) async {
    appSettings.setAiOption('filmMetadataApproval', true);
    (String, List<String>)? result;
    await FilmMetadataDraft.reviewOrApply(
      id: 'dialog',
      film: 'Phim gốc',
      title: 'Tên gợi ý',
      tags: ['ABC', 'Tên sai'],
      apply: (title, tags) async { result = (title, tags); },
    );
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: FilmMetadataReviewRow(draft: FilmMetadataDraft.pending.value['dialog']!),
      ),
    ));
    await tester.tap(find.text('Duyệt'));
    await tester.pumpAndSettle();
    expect(result, isNull);
    await tester.enterText(find.byType(TextField), 'Tên đã sửa');
    await tester.tap(find.byTooltip('Bỏ tag Tên sai'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Áp dụng'));
    await tester.pumpAndSettle();
    expect(result?.$1, 'Tên đã sửa');
    expect(result?.$2, ['ABC']);
  });

  test(
    'parseFilmSummaryMetadata splits Tiêu đề, Tags, and keeps 3-part context',
    () {
      const raw = '''
Tiêu đề: ABC-121 - Nữ nhân viên mới - Yuna
Tags: #ABC-121, Yuna, Công sở, #Lãng mạn, Công sở
1. Thể loại, thế giới, giọng điệu: Phim tâm lý công sở hiện đại, nhẹ nhàng.
2. Nội dung chính: Cô nhân viên mới làm quen với trưởng phòng.
3. Xưng hô lẫn nhau: A ↔ B: A gọi B là 'anh', xưng 'em'.
''';
    final meta = parseFilmSummaryMetadata(
      raw,
      fallbackTitle: 'Watch ABC121 Free HD Online',
      description: 'Diễn viên: Yuna',
    );
    expect(meta.suggestedTitle, 'ABC-121 - Nữ nhân viên mới - Yuna');
    expect(
      meta.suggestedTags,
      ['ABC', 'Công sở', 'Lãng mạn', 'Yuna', 'Tâm lý', 'Hiện đại'],
    );
    expect(meta.filmContext, isNot(contains('Tiêu đề:')));
    expect(meta.filmContext, isNot(contains('Tags:')));
    expect(meta.filmContext, contains('1. Thể loại, thế giới, giọng điệu:'));
    expect(meta.filmContext, contains('2. Nội dung chính:'));
    expect(meta.filmContext, contains('3. Xưng hô lẫn nhau:'));
  });

  test('parseFilmSummaryMetadata keeps legacy context and extracts code and genre', () {
    const raw = '''
1. Thể loại, thế giới, giọng điệu: Hành động.
2. Nội dung chính: Điệp viên giải cứu con tin.
3. Xưng hô lẫn nhau: Tôi - anh.
''';
    final meta = parseFilmSummaryMetadata(
      raw,
      fallbackTitle: '[HD] ssis001 Tên phim ví dụ',
    );
    expect(meta.suggestedTitle, isEmpty);
    expect(meta.suggestedTags, ['SSIS', 'Hành động']);
    expect(meta.filmContext, raw.trim());
    expect(
      extractMovieCodes('[Reducing Mosaic] adcm-231 Tiêu đề ví dụ'),
      ['ADCM'],
    );
    expect(
      extractMovieCodes('Phim 1080p h264 mp4 HD1080 không mã'),
      isEmpty,
    );
  });

  test('SavedSubs, SubsInfo, and Bookmark stay backward-compatible and preserve tags + userTitled', () async {
    final legacySub = SavedSubs.fromJson({
      'id': 'legacy-1',
      'title': 'Phim cũ',
      'page': 'https://example.com/1',
      'source': '',
      'language': 'ja',
      'updated': 1700000000000,
      'duration': 120,
      'covered': [
        [0, 120],
      ],
      'cues': [
        [0, 2, 'Xin chào'],
      ],
    });
    expect(legacySub.tags, isEmpty);
    expect(legacySub.userTitled, isFalse);
    expect(legacySub.rating, 0);

    final modern = legacySub.withMetadata(
      title: 'Tên đặt tay',
      userTitled: true,
      tags: ['ABC-121', 'Hành động'],
      rating: 4,
    );
    expect(modern.withRating(9).rating, 5);
    expect(modern.withTags(['Tag mới']).rating, 4);
    await SubtitleStore.save(modern);
    final loaded = await SubtitleStore.load('legacy-1');
    final summaries = await SubtitleStore.summaries();
    expect(loaded!.userTitled, isTrue);
    expect(loaded.tags, ['ABC-121', 'Hành động']);
    expect(loaded.rating, 4);
    expect(summaries.single.userTitled, isTrue);
    expect(summaries.single.tags, ['ABC-121', 'Hành động']);
    expect(summaries.single.rating, 4);

    final bm = Bookmark.fromJson({
      'url': 'https://example.com/1',
      'title': 'Raw title',
      'folder': '',
      'added': 1700000000000,
    })!;
    expect(bm.tags, isEmpty);
    expect(bm.userTitled, isFalse);
    expect(bm.rating, 0);
    final ratedBm = Bookmark.fromJson({
      ...bm.copyWith(rating: 5).toJson(),
    })!;
    expect(ratedBm.rating, 5);
  });

  test(
    'BatchRetranslate updates title when userTitled is false, protects userTitled true, and merges tags',
    () async {
      final client = MockClient((req) async {
        final body = jsonDecode(req.body) as Map<String, dynamic>;
        final sys =
            ((body['messages'] as List).first as Map)['content'] as String;
        if (sys.contains('Tiêu đề:')) {
          return http.Response.bytes(
            utf8.encode(
              jsonEncode({
                'model': body['model'],
                'choices': [
                  {
                    'message': {
                      'content':
                          'Tiêu đề: ABC-121 - Phim chuẩn - Ana\n'
                          'Tags: ABC-121, Ana, Tình cảm\n'
                          '1. Thể loại, thế giới, giọng điệu: Tình cảm.\n'
                          '2. Nội dung chính: Gặp lại.\n'
                          '3. Xưng hô lẫn nhau: Anh - em.',
                    },
                  },
                ],
              }),
            ),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }
        return http.Response.bytes(
          utf8.encode(
            jsonEncode({
              'model': body['model'],
              'choices': [
                {
                  'message': {'content': '{"1":"Chào em"}'},
                },
              ],
            }),
          ),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      });

    OpenRouterTranslator makeTranslator(String videoId) => OpenRouterTranslator(
          apiKey: 'test-key',
          model: kOpenRouter.defaultModel,
          provider: kOpenRouter,
          videoId: videoId,
          client: client,
          gatherFor: Duration.zero,
          holdFor: Duration.zero,
        );

    await Bookmarks.add('https://phim.example/auto', 'Watch ABC121 Free HD');
    await SubtitleStore.save(
      SavedSubs(
        id: 'auto-1',
        title: 'Watch ABC121 Free HD',
        pageDescription: 'Diễn viên: Ana',
        page: 'https://phim.example/auto',
        source: 'https://cdn.example/a.mp4',
        language: 'ja',
        updated: DateTime(2026, 12, 17),
        cues: const [Cue(start: 0, end: 2, source: 'やあ', text: 'Chào')],
        covered: const [(0, 2)],
        duration: 30,
        complete: true,
        tags: ['TagTay'],
        userTitled: false,
      ),
    );

    await Bookmarks.add('https://phim.example/manual', 'Watch Manual');
    await Bookmarks.rename('https://phim.example/manual', 'Tên tôi thích');
    await SubtitleStore.save(
      SavedSubs(
        id: 'manual-1',
        title: 'Tên tôi thích',
        pageDescription: 'Diễn viên: Ana',
        page: 'https://phim.example/manual',
        source: 'https://cdn.example/b.mp4',
        language: 'ja',
        updated: DateTime(2026, 12, 17),
        cues: const [Cue(start: 0, end: 2, source: 'やあ', text: 'Chào')],
        covered: const [(0, 2)],
        duration: 30,
        complete: true,
        tags: ['TagRieng'],
        userTitled: true,
      ),
    );

    BatchRetranslate.enqueue(
      ['auto-1', 'manual-1'],
      resummarize: true,
      createSummarizer: makeTranslator,
      createTranslator: ({
        required videoId,
        required instruction,
        required filmContext,
        required contextBefore,
      }) =>
          makeTranslator(videoId),
    );
    await BatchRetranslate.idle();

    final autoSub = (await SubtitleStore.load('auto-1'))!;
    expect(autoSub.title, 'ABC-121 - Phim chuẩn - Ana');
    expect(autoSub.tags, ['TagTay', 'ABC', 'Tình cảm', 'Ana']);
    expect(autoSub.filmContext, isNot(contains('Tiêu đề:')));

    final manualSub = (await SubtitleStore.load('manual-1'))!;
    expect(manualSub.title, 'Tên tôi thích');
    expect(manualSub.userTitled, isTrue);
    expect(manualSub.tags, ['TagRieng', 'Tình cảm', 'Ana']);

    final bms = await Bookmarks.load();
    final autoBm = bms.firstWhere((b) => b.url == 'https://phim.example/auto');
    final manualBm = bms.firstWhere((b) => b.url == 'https://phim.example/manual');
    expect(autoBm.title, 'ABC-121 - Phim chuẩn - Ana');
    expect(manualBm.title, 'Tên tôi thích');
    final entryAuto = SavedLibraryEntry(
      id: 'auto',
      bookmark: autoBm,
      subtitles: [SubsInfo.of(autoSub)],
      folder: '',
    );
    expect(entryAuto.matches('abc'), isTrue);
    expect(entryAuto.matches('abc121'), isTrue);
    expect(entryAuto.matches('ABC-121'), isTrue);
    expect(entryAuto.matches('tình cảm'), isTrue);
  });
}
