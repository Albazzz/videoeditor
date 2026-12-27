import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video/services/ai_metadata.dart';
import 'package:video/services/ai_work.dart';
import 'package:video/models/cue.dart';
import 'package:video/services/app_settings.dart';
import 'package:video/services/batch_retranslate.dart';
import 'package:video/services/bookmarks.dart';
import 'package:video/services/film_genres.dart';
import 'package:video/services/openrouter_translator.dart';
import 'package:video/services/pc_queue.dart';
import 'package:video/services/pc_sync.dart';
import 'package:video/services/subtitle_store.dart';
import 'package:video/widgets/library_dialogs.dart';
import 'package:video/widgets/tag_dialogs.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late List<String> prompts;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    Bookmarks.resetForTest();
    OpenRouterTranslator.resetRateLimits();
    prompts = [];
    root = await Directory.systemTemp.createTemp('vsub_genre_');
    SubtitleStore.overrideDir = root;
    await appSettings.load();
  });

  tearDown(() async {
    SubtitleStore.overrideDir = null;
    await root.delete(recursive: true);
  });

  /// An AI that always answers [answer]; no network.
  OpenRouterTranslator ai(String id, String answer, {Future<void>? wait}) =>
      OpenRouterTranslator(
        apiKey: 'test',
        model: kOpenRouter.defaultModel,
        videoId: id,
        client: MockClient((req) async {
          final body = jsonDecode(req.body) as Map<String, dynamic>;
          prompts.add(
            '${((body['messages'] as List).first as Map)['content']}',
          );
          await wait;
          return http.Response.bytes(
            utf8.encode(
              jsonEncode({
                'model': body['model'],
                'choices': [
                  {
                    'message': {'content': answer},
                  },
                ],
              }),
            ),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }),
      );

  SavedSubs film(String id) => SavedSubs(
    id: id,
    title: 'ABC-121 - Tên cũ',
    page: 'https://phim.example/$id',
    source: 'https://cdn.example/$id.mp4',
    language: 'ja',
    updated: DateTime(2026),
    cues: const [Cue(start: 1, end: 2, text: 'Chào', source: 'こんにちは')],
    covered: const [(0, 10)],
    duration: 10,
    tags: const ['Tag cũ'],
    filmContext: 'Bối cảnh cũ',
  );

  test('the summary names several genres, in one spelling', () {
    final meta = parseFilmSummaryMetadata(
      'Tiêu đề: ABC-121 - Phim\n'
      'Tags: ABC, Yuna\n'
      'Thể loại: Hài hước, tình cảm, Romance, Công sở\n'
      '1. Thể loại, thế giới, giọng điệu: Công sở.\n'
      'Thể loại: dòng này thuộc phần tóm tắt',
      fallbackTitle: 'ABC-121',
      description: 'Diễn viên: Yuna',
    );
    expect(meta.suggestedTags, [
      'ABC',
      'Hài',
      'Tình cảm',
      'Lãng mạn',
      'Công sở',
      'Yuna',
    ]);
    expect(meta.filmContext, contains('dòng này thuộc phần tóm tắt'));
    expect(meta.tagged, isTrue);
  });

  test('new AI tags use the code prefix and credited performers', () async {
    final entry = film(
      'a',
    ).copyWith(pageDescription: 'Diễn viên: Yuna Hayashi, Aoki Mei\nMô tả');
    await SubtitleStore.save(entry);
    final saved = (await SubtitleStore.load('a'))!;
    final meta = parseFilmSummaryMetadata(
      'Tags: ABC-121, từ khóa khác, XYZ\nDiễn viên: Tên nhân vật\nThể loại: Hài',
      fallbackTitle: saved.title,
      description: saved.pageDescription,
    );
    expect(meta.suggestedTags, ['ABC', 'Hài', 'Yuna Hayashi', 'Aoki Mei']);
  });

  test(
    'catalog controls genres and the title restores missing source metadata',
    () {
      appSettings.addGenre('Bếp núc');
      appSettings.removeSharedTags(['hài hước']);
      final meta = parseFilmSummaryMetadata(
        'Tiêu đề: Chuyến đi mùa hè\nTags: ABC, Từ khóa mới\n'
        'Diễn viên: Yuna, Hana\nThể loại: Hài, Bếp núc, Nhãn tự tạo',
        fallbackTitle: 'ABC-121 夏の旅',
        description: 'Diễn viên: Yuna',
      );
      expect(meta.suggestedTitle, 'ABC-121 - Chuyến đi mùa hè - Yuna');
      expect(meta.suggestedTags, ['ABC', 'Bếp núc', 'Yuna']);
      final empty = parseFilmSummaryMetadata(
        'Tags:\nDiễn viên:\nThể loại:',
        fallbackTitle: 'ABC-121 夏の旅',
      );
      expect(empty.hasTagFields, isTrue);
      expect(empty.tagsFor(['Giữ lại'], replace: true), ['Giữ lại']);
    },
  );

  test(
    'a translated title and its tags do not inherit invented film codes',
    () {
      final meta = parseFilmSummaryMetadata(
        'Tiêu đề: XYZ-999 - Chuyến tàu cuối\n'
        'Tags: XYZ, Hài\n'
        '2. Câu chuyện ở sân ga.',
        fallbackTitle: '最後の列車',
      );
      expect(meta.suggestedTitle, 'Chuyến tàu cuối');
      expect(meta.suggestedTags, ['Hài']);
    },
  );

  test(
    'manually deleted tags stay deleted after AI updates a saved film',
    () async {
      final entry = film(
        'removed-tags',
      ).copyWith(tags: ['ABC-121', 'Hài', 'Khác']);
      await Bookmarks.add(entry.page, entry.title);
      await Bookmarks.update(entry.page, tags: entry.tags);
      await SubtitleStore.save(entry.withTags(['Khác', 'Tag mới']));
      await Bookmarks.update(entry.page, tags: ['Khác', 'Tag mới']);

      await saveAiMetadata(
        entry.id,
        const FilmSummaryMetadata(
          filmContext: 'Bối cảnh',
          suggestedTags: ['ABC', 'Hài hước', 'Bí ẩn'],
        ),
      );
      final updated = (await SubtitleStore.load(entry.id))!;
      expect(updated.tags, ['Khác', 'Tag mới', 'Bí ẩn']);
      final bookmark = (await Bookmarks.load()).single;
      expect(bookmark.tags, updated.tags);
      expect(updated.withTags([...updated.tags, 'ABC']).tags, contains('ABC'));
    },
  );

  test(
    'OpenRouter retag submits a compact request and reports model errors',
    () async {
      final models = <String>[];
      final translator = OpenRouterTranslator(
        apiKey: 'test',
        model: 'wrong-model',
        tagFallbackModel: 'translation-model',
        client: MockClient((request) async {
          final body = jsonDecode(request.body) as Map<String, dynamic>;
          models.add(body['model'] as String);
          expect(body.containsKey('temperature'), isFalse);
          expect(body['max_tokens'], 600);
          final data = jsonDecode(body['messages'][1]['content'] as String);
          expect(data['dialogue'], hasLength(40));
          expect(data['dialogue'].last, 'Dòng 699');
          if (models.length == 1) {
            return http.Response(
              '{"error":{"message":"Not a valid model"}}',
              400,
            );
          }
          return http.Response(
            jsonEncode({
              'error': {
                'message': 'Provider returned error',
                'metadata': {
                  'raw': '{"error":{"message":"Provider rejected the request"}}',
                },
              },
            }),
            400,
          );
        }),
      );
      addTearDown(translator.dispose);
      await expectLater(
        translator.summarize(
          'ABC-121',
          '',
          List.generate(700, (i) => 'Dòng $i'),
          promptOverride: kTagPrompt,
        ),
        throwsA(
          isA<OpenRouterError>().having(
            (error) => error.message,
            'message',
            contains('HTTP 400) · Provider rejected the request'),
          ),
        ),
      );
      expect(models, ['wrong-model', 'translation-model']);
    },
  );

  test('queued file translation and running tag work can be stopped', () async {
    await SubtitleStore.save(film('a'));
    await SubtitleStore.save(film('b'));
    final reply = Completer<void>();
    final started = Completer<void>();
    BatchRetranslate.enqueueRetitle(
      ['a'],
      tagsOnly: true,
      createSummarizer: (id) {
        started.complete();
        return ai(
          id,
          'Tags: ABC\nDiễn viên: Yuna\nThể loại: Hài',
          wait: reply.future,
        );
      },
    );
    BatchRetranslate.enqueue(
      ['b'],
      requireSummary: false,
      titles: {'b': 'Phim từ file'},
      createTranslator:
          ({
            required videoId,
            required instruction,
            required filmContext,
            required contextBefore,
          }) => throw StateError('Việc đã dừng không được dịch'),
    );
    expect(BatchRetranslate.metadataWork.value['b']?.metadataOnly, isFalse);
    expect(BatchRetranslate.metadataWork.value['b']?.title, 'Phim từ file');
    expect(BatchRetranslate.metadataWork.value['b']?.running, isFalse);
    try {
      await started.future;
      await BatchRetranslate.cancel('b');
      await BatchRetranslate.cancel('a');
      await BatchRetranslate.idle().timeout(const Duration(seconds: 3));
      expect(BatchRetranslate.metadataWork.value, isEmpty);
      expect((await SubtitleStore.load('a'))?.tags, ['Tag cũ']);
      expect((await SubtitleStore.load('b'))?.cues.single.text, 'Chào');
    } finally {
      reply.complete();
      await BatchRetranslate.idle();
    }
  });

  test(
    'AI metadata work shows progress and saves genres from a summary',
    () async {
      await SubtitleStore.save(film('a'));
      appSettings.setSummaryPrompt('Tóm tắt theo mẫu riêng.');
      final response = Completer<void>();
      BatchRetranslate.enqueueRetitle(
        ['a'],
        titles: {'a': 'Tên phim hiển thị'},
        createSummarizer: (id) => ai(
          id,
          'Tiêu đề: ABC-121 - Phim mới\nTags: Yuna\n'
          '1. Thể loại, thế giới, giọng điệu: Phim hài hước và tình cảm.\n'
          '2. Nội dung chính: Nội dung phim.',
          wait: response.future,
        ),
      );
      expect(BatchRetranslate.metadataWork.value['a']?.running, isFalse);
      expect(
        BatchRetranslate.metadataWork.value['a']?.title,
        'Tên phim hiển thị',
      );
      try {
        final deadline = DateTime.now().add(const Duration(seconds: 3));
        while (prompts.isEmpty && DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        final running = BatchRetranslate.metadataWork.value['a']!;
        expect(running.running, isTrue);
        expect((running.done, running.total), (0, 1));
        expect(prompts.single, contains('Tóm tắt theo mẫu riêng.'));
        expect(prompts.single, contains('Thể loại:'));
      } finally {
        response.complete();
        await BatchRetranslate.idle();
      }
      expect(BatchRetranslate.metadataWork.value['a'], isNull);
      expect((await SubtitleStore.load('a'))?.tags, ['ABC', 'Tình cảm', 'Hài']);
    },
  );

  test('tags are told apart: genre, film code, others', () {
    expect(filmTagKind('hài hước'), FilmTagKind.genre);
    expect(filmTagKind('SSIS'), FilmTagKind.code);
    expect(filmTagKind('Yuna'), FilmTagKind.other);
    expect(filmTagKind('Bếp núc', custom: ['bếp núc']), FilmTagKind.genre);
    expect(genresFirst(['Yuna', 'ABC', 'Hài']), ['Hài', 'Yuna', 'ABC']);
  });

  test('a genre of one\'s own is kept between runs', () async {
    appSettings
      ..addGenre('Bếp núc')
      ..addGenre('bếp núc')
      ..addGenre('Hài');
    expect(appSettings.customGenres, ['Bếp núc']);
    final again = AppSettings();
    await again.load();
    expect(again.customGenres, ['Bếp núc']);
    appSettings.removeGenre('Bếp núc');
  });

  test('hidden genre suggestions persist and can be restored', () async {
    appSettings.setGenreSuggested('hài hước', false);
    final reloaded = AppSettings();
    await reloaded.load();
    expect(reloaded.isGenreSuggested('Hài'), isFalse);
    expect(filmTagKind('Hài'), FilmTagKind.genre);
    reloaded.addGenre('Hài');
    expect(reloaded.isGenreSuggested('Hài'), isTrue);
    expect(reloaded.customGenres, isEmpty);
    await appSettings.load();
    expect(appSettings.isGenreSuggested('Hài'), isTrue);
  });

  test(
    'redoing all tags of the chosen films keeps title and context',
    () async {
      for (final id in ['a', 'b']) {
        await SubtitleStore.save(film(id));
        await Bookmarks.add('https://phim.example/$id', 'Tên cũ');
        await Bookmarks.update('https://phim.example/$id', tags: ['Tag cũ']);
      }
      final errors = <String?>[];
      final added = BatchRetranslate.enqueueRetitle(
        ['a', 'b'],
        tagsOnly: true,
        createSummarizer: (id) => ai(id, 'Tags: Yuna\nThể loại: Hài, Công sở'),
        onFilmDone: (_, e) => errors.add(e),
      );
      expect(added, 2);
      await BatchRetranslate.idle();
      expect(errors, [null, null]);
      for (final id in ['a', 'b']) {
        final now = (await SubtitleStore.load(id))!;
        expect(now.tags, ['ABC', 'Hài', 'Công sở']);
        expect(now.title, 'ABC-121 - Tên cũ');
        expect(now.filmContext, 'Bối cảnh cũ');
        expect(now.cues.single.text, 'Chào');
        final mark = (await Bookmarks.load()).firstWhere(
          (b) => b.url.endsWith('/$id'),
        );
        expect(mark.tags, now.tags);
        expect(mark.title, 'Tên cũ');
      }
      expect(prompts.toSet().single, contains('Return exactly three lines'));
    },
  );

  test('old tags stay when the AI names none', () async {
    await SubtitleStore.save(film('a'));
    String? error;
    BatchRetranslate.enqueueRetitle(
      ['a'],
      tagsOnly: true,
      createSummarizer: (id) => ai(id, 'Xin lỗi, tôi không giúp được.'),
      onFilmDone: (_, e) => error = e,
    );
    await BatchRetranslate.idle();
    expect(error, contains('không trả về tag'));
    expect(
      BatchRetranslate.metadataWork.value['a']?.error,
      contains('không trả về tag'),
    );
    BatchRetranslate.dismissMetadataError('a');
    expect((await SubtitleStore.load('a'))!.tags, ['Tag cũ']);
  });

  test('the computer redoes tags alone too', () async {
    await SubtitleStore.save(film('a'));
    final queue = PcQueue(file: File('${root.path}/q.json'))
      ..makeSummarizer = (id) => ai(id, 'Tags: Yuna\nThể loại: Hài');
    addTearDown(queue.dispose);
    await queue.addJobs([
      const PcJob(
        id: 'a',
        page: 'https://phim.example/a',
        source: 'https://cdn.example/a.mp4',
        title: 'ABC-121 - Tên cũ',
        duration: 10,
      ),
    ]);
    await queue.stopJob('a');
    await queue.again('a', mode: PcRunMode.retag, replaceTags: true);
    for (var i = 0; i < 400; i++) {
      if (queue.items.single.detail.startsWith('Đã làm lại tag')) break;
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    // The queue file is written after the words on screen change.
    await Future<void>.delayed(const Duration(milliseconds: 300));
    final now = (await SubtitleStore.load('a'))!;
    expect(now.tags, ['ABC', 'Hài']);
    expect(now.title, 'ABC-121 - Tên cũ');
    expect(now.filmContext, 'Bối cảnh cũ');
  });

  group('on screen', () {
    Future<Object?> run(
      WidgetTester tester,
      Future<Object?> Function(BuildContext) open,
      Future<void> Function() act,
    ) async {
      tester.view.physicalSize = const Size(428, 926);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      Object? result;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () async => result = await open(context),
                child: const Text('mở'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('mở'));
      await tester.pumpAndSettle();
      await act();
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      return result;
    }

    Future<void> tapText(WidgetTester tester, String text) async {
      await tester.ensureVisible(find.text(text));
      await tester.pumpAndSettle();
      await tester.tap(find.text(text));
      await tester.pumpAndSettle();
    }

    testWidgets('shared tags can be removed without editing saved films', (
      tester,
    ) async {
      const existing = ['Yuna', 'Hài', 'ABC-121'];
      await tester.runAsync(
        () => SubtitleStore.save(film('tag-kho').copyWith(tags: existing)),
      );
      await run(
        tester,
        (c) => showDialog<void>(
          context: c,
          builder: (_) => const SharedTagCatalogDialog(discovered: existing),
        ),
        () async {
          await tester.enterText(find.byType(TextField), 'Yuna');
          await tester.pumpAndSettle();
          await tester.tap(find.widgetWithText(CheckboxListTile, 'Yuna'));
          await tester.pumpAndSettle();
          await tapText(tester, 'Xoá 1 tag khỏi kho');
          expect(find.text('Không tìm thấy tag'), findsOneWidget);

          await tester.enterText(find.byType(TextField), '');
          await tester.pumpAndSettle();
          await tapText(tester, 'Chọn tất cả');
          await tester.tap(find.byType(FilledButton));
          await tester.pumpAndSettle();
          expect(find.text('Kho tag trống'), findsOneWidget);

          await tapText(tester, 'Thêm tag');
          await tester.enterText(
            find.byWidgetPredicate(
              (w) => w is TextField && w.decoration?.labelText == 'Tên tag',
            ),
            'Tag riêng',
          );
          await tapText(tester, 'Thêm');
          expect(find.text('Tag riêng'), findsOneWidget);
          await tapText(tester, 'Xong');
        },
      );
      await tester.runAsync(() async {
        final reloaded = AppSettings();
        await reloaded.load();
        expect(reloaded.sharedTags(existing), ['Tag riêng']);
        expect(reloaded.isGenreSuggested('hài hước'), isFalse);
        expect((await SubtitleStore.load('tag-kho'))?.tags, existing);
      });
    });

    testWidgets('one film takes several genres', (tester) async {
      final tags = await run(
        tester,
        (c) => showDialog<List<String>>(
          context: c,
          builder: (_) => const TagEditDialog(
            initialTags: ['Yuna', 'hài hước'],
            suggestions: ['SSIS'],
          ),
        ),
        () async {
          await tapText(tester, 'Công sở');
          await tapText(tester, 'Hài');
          await tapText(tester, 'Lãng mạn');
          await tapText(tester, 'Lưu');
        },
      );
      expect(tags, ['Yuna', 'Công sở', 'Lãng mạn']);
    });

    testWidgets(
      'hiding suggestions and deleting genres from a film are separate',
      (tester) async {
        final tags = await run(
          tester,
          (c) => showDialog<List<String>>(
            context: c,
            builder: (_) => const TagEditDialog(
              initialTags: ['Yuna', 'Hài', 'hài hước'],
              suggestions: [],
            ),
          ),
          () async {
            await tapText(tester, 'Quản lý gợi ý thể loại…');
            await tester.tap(find.widgetWithText(CheckboxListTile, 'Hài'));
            await tester.pumpAndSettle();
            await tapText(tester, 'Xong');
            expect(find.widgetWithText(FilterChip, 'Hài'), findsNothing);

            final remove = find.byTooltip('Xoá tag Hài');
            expect(remove, findsOneWidget);
            await tester.ensureVisible(remove);
            await tester.tap(remove);
            await tester.pumpAndSettle();
            expect(find.widgetWithText(InputChip, 'hài hước'), findsNothing);

            await tapText(tester, 'Quản lý gợi ý thể loại…');
            await tester.tap(find.widgetWithText(CheckboxListTile, 'Hài'));
            await tester.pumpAndSettle();
            await tapText(tester, 'Xong');
            final restored = find.widgetWithText(FilterChip, 'Hài');
            expect(tester.widget<FilterChip>(restored).selected, isFalse);
            await tapText(tester, 'Lưu');
          },
        );
        expect(tags, ['Yuna']);
      },
    );

    testWidgets('many films: every old tag can be replaced', (tester) async {
      final change =
          await run(
                tester,
                (c) => showDialog<TagChange>(
                  context: c,
                  builder: (_) =>
                      const BatchTagEditDialog(existingTags: ['Cũ', 'Yuna']),
                ),
                () async {
                  await tester.enterText(find.byType(TextField), 'Yuna');
                  await tapText(tester, 'Hài');
                  await tapText(
                    tester,
                    'Bỏ hết tag cũ, chỉ giữ tag chọn ở trên',
                  );
                  await tapText(tester, 'Áp dụng');
                },
              )
              as TagChange;
      expect(change.apply(['Cũ', 'Khác']), ['Yuna', 'Hài']);
    });

    testWidgets('redo can be narrowed to the tags', (tester) async {
      final choice =
          await run(
                tester,
                (c) => askRetitle(c, count: 3, hasUserTitle: true),
                () async {
                  expect(
                    find.text('AI làm lại tiêu đề & tag cho 3 phim?'),
                    findsOneWidget,
                  );
                  await tapText(tester, 'Chỉ tag');
                  expect(
                    find.text('AI làm lại toàn bộ tag cho 3 phim?'),
                    findsOneWidget,
                  );
                  await tapText(tester, 'Làm lại');
                },
              )
              as RetitleChoice;
      expect(choice.tagsOnly, isTrue);
      expect(choice.replaceTags, isTrue);
    });

    testWidgets(
      'tag creation can set its own model and keeps existing tags by default',
      (tester) async {
        final choice =
            await run(
                  tester,
                  (context) => askRetitle(context, createTags: true),
                  () async {
                    expect(find.text('Model tóm tắt'), findsNothing);
                    expect(find.text('Model làm tiêu đề'), findsNothing);
                    await tapText(tester, 'Model tạo tag');
                    await tapText(tester, 'Model chính');
                    await tester.enterText(
                      find.byType(TextField).last,
                      'mistralai/mistral-5-flash',
                    );
                    await tester.pumpAndSettle();
                    await tapText(tester, 'Dùng ID đã nhập');
                    await tapText(tester, 'Lưu');
                    expect(
                      find.textContaining('mistralai/mistral-5-flash'),
                      findsOneWidget,
                    );
                    await tapText(tester, 'Tạo tag');
                  },
                )
                as RetitleChoice;
        expect(choice.tagsOnly, isTrue);
        expect(choice.replaceTags, isFalse);
        expect(
          appSettings.aiWorkProfile(AiWork.tags)?.model,
          'mistralai/mistral-5-flash',
        );
        expect(appSettings.aiWorkProfile(AiWork.summary), isNull);
      },
    );

    testWidgets('the filter lists genres first', (tester) async {
      await run(
        tester,
        (c) => showModalBottomSheet<void>(
          context: c,
          builder: (_) => TagFilterSheet(
            stats: const [
              (key: 'yuna', label: 'Yuna', count: 9),
              (key: 'hài', label: 'Hài', count: 2),
            ],
            selectedTags: const {},
            onToggle: (_) {},
            onClear: () {},
          ),
        ),
        () async {
          expect(
            tester.getTopLeft(find.text('Hài')).dy,
            lessThan(tester.getTopLeft(find.text('Yuna')).dy),
          );
          expect(find.text('Thể loại'), findsOneWidget);
        },
      );
    });
  });

  testWidgets('the quick info box ticks genres beside the other tags', (
    tester,
  ) async {
    ({String folder, int rating, List<String> tags, String title})? saved;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (c) => TextButton(
            onPressed: () async => saved = await showDialog(
              context: c,
              builder: (_) => QuickInfoDialog(
                initialTitle: 'Phim',
                initialFolder: '',
                folders: const [],
                initialTags: const ['ABC-123'],
                initialRating: 0,
                suggestions: const [],
              ),
            ),
            child: const Text('mở'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('mở'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Thể loại'));
    await tester.pumpAndSettle();
    for (final g in kFilmGenres.values.first.take(2)) {
      await tester.ensureVisible(find.text(g));
      await tester.pumpAndSettle();
      await tester.tap(find.text(g));
      await tester.pumpAndSettle();
    }
    await tester.tap(find.text('Lưu'));
    await tester.pumpAndSettle();
    expect(saved!.tags, ['ABC-123', ...kFilmGenres.values.first.take(2)]);
  });
}
