import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video/models/cue.dart';
import 'package:video/services/app_settings.dart';
import 'package:video/services/openrouter_translator.dart';
import 'package:video/services/subtitle_revision.dart';
import 'package:video/services/subtitle_session.dart';
import 'package:video/services/subtitle_store.dart';
import 'package:video/services/translator.dart';
import 'package:video/widgets/work_sheet.dart';

class _FakeRevisionTranslator implements Translator {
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    OpenRouterTranslator.resetRateLimits();
    root = await Directory.systemTemp.createTemp('vsub_live_summary_test_');
    SubtitleStore.overrideDir = root;
    SubtitleRevisionManager.overrideDir = root;
    await appSettings.load();
  });

  tearDown(() async {
    await SubtitleRevisionManager.instance.resetForTest();
    await appSettings.setKey(kOpenRouter, '');
    appSettings.setTranslateEngine('device');
    SubtitleStore.overrideDir = null;
    SubtitleRevisionManager.overrideDir = null;
    if (await root.exists()) {
      try {
        await root.delete(recursive: true);
      } catch (_) {}
    }
  });

  testWidgets('live summary sheet shows waiting progress, summarizes in-place, saves inline edit, and retranslates translated lines only for that film', (tester) async {
    final client = MockClient((req) async {
      final body = jsonDecode(req.body) as Map<String, dynamic>;
      final sys = ((body['messages'] as List).first as Map)['content'] as String;
      if (sys.contains('Tiêu đề:')) {
        return http.Response.bytes(
          utf8.encode(
            jsonEncode({
              'model': body['model'],
              'choices': [
                {
                  'message': {
                    'content':
                        'Tiêu đề: ABC-121 - Phim Mới - Yuna\n'
                        'Tags: ABC-121, Yuna, Công sở\n'
                        '1. Thể loại, thế giới, giọng điệu: Công sở hiện đại.\n'
                        '2. Nội dung chính: Họp buổi sáng.\n'
                        '3. Xưng hô lẫn nhau: Sếp - Nhân viên.',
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
                'message': {'content': '{"1":"Chào sếp"}'},
              },
            ],
          }),
        ),
        200,
        headers: {'content-type': 'application/json; charset=utf-8'},
      );
    });

    final translator = OpenRouterTranslator(
      apiKey: 'k1',
      model: kOpenRouter.defaultModel,
      provider: kOpenRouter,
      videoId: 'session-film-1',
      client: client,
      gatherFor: Duration.zero,
      holdFor: Duration.zero,
    );
    final otherSession = SubtitleSession(
      input: 'https://cdn.example/other.m3u8',
      videoId: 'session-film-2',
      language: 'ja',
      translator: OpenRouterTranslator(
        apiKey: 'k1',
        model: kOpenRouter.defaultModel,
        client: client,
      ),
      initialContext: 'Bối cảnh phim khác không đổi',
    );
    final session = SubtitleSession(
      filmDescription: 'Diễn viên: Yuna',
      input: 'https://cdn.example/film1.m3u8',
      videoId: 'session-film-1',
      language: 'ja',
      translator: translator,
      initialCues: const [
        Cue(start: 0, end: 90, source: 'おはよう', text: 'Chào bạn'),
        Cue(start: 90, end: 150, source: 'ありがとう', text: 'ありがとう'),
      ],
      initialCovered: const [(0, 150)],
    )..audioTitle = 'ABC121 - Original Title';

    addTearDown(() {
      session.dispose();
      otherSession.dispose();
    });

    await appSettings.setKey(kOpenRouter, 'k1');
    appSettings.setTranslateEngine('openrouter');

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => Center(
              child: FilledButton(
                onPressed: () => showWorkSheet(
                  context,
                  session,
                  tab: WorkTab.summary,
                  title: 'ABC121 - Original Title',
                  createRevisionTranslator: ({
                    required videoId,
                    required instruction,
                    required filmContext,
                    required contextBefore,
                  }) =>
                      _FakeRevisionTranslator(),
                ),
                child: const Text('Xem tóm tắt'),
              ),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Xem tóm tắt'));
    // The icon of a film being made never stops turning.
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    // Initially waiting (< 5 min: 150s = 2.5 minutes).
    expect(find.text('Tóm tắt khi nghe hết phim · đã nghe 2.5 phút'), findsOneWidget);
    expect(find.text('Tóm tắt ngay'), findsOneWidget);

    // Tapping Tóm tắt ngay updates the sheet in-place without closing it.
    await tester.tap(find.text('Tóm tắt ngay'));
    for (var i = 0; i < 20 && find.text('ABC-121 - Phim Mới - Yuna').evaluate().isEmpty; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(find.text('ABC-121 - Phim Mới - Yuna'), findsOneWidget);
    expect(find.text('Yuna'), findsOneWidget);
    expect(find.text('Công sở'), findsOneWidget);

    // Edit context inline -> save updates session.filmContext for this film only.
    await tester.enterText(
      find.byType(TextField),
      '3. Xưng hô lẫn nhau: Sếp gọi em là Nhân viên, em gọi là Sếp.',
    );
    await tester.ensureVisible(find.text('Lưu tóm tắt'));
    await tester.pump();
    await tester.tap(find.text('Lưu tóm tắt'));
    await tester.pump();
    expect(
      session.filmContext,
      '3. Xưng hô lẫn nhau: Sếp gọi em là Nhân viên, em gọi là Sếp.',
    );
    expect(otherSession.filmContext, 'Bối cảnh phim khác không đổi');

    // Retranslate translated lines for THIS session only (index 0, NOT untranslated index 1).
    final again = find.text('Dịch lại các câu đã dịch theo tóm tắt này');
    await tester.ensureVisible(again);
    await tester.pump();
    await tester.tap(again);
    for (var i = 0; i < 40; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump(const Duration(milliseconds: 50));
      final job = SubtitleRevisionManager.instance.jobFor('session-film-1');
      if (job != null && !job.running) {
        break;
      }
    }
    final job = SubtitleRevisionManager.instance.jobFor('session-film-1');
    expect(job, isNotNull);
    expect(job!.videoId, 'session-film-1');
    expect(
      job.filmContext,
      '3. Xưng hô lẫn nhau: Sếp gọi em là Nhân viên, em gọi là Sếp.',
    );
    expect(job.total, 1);
    expect(SubtitleRevisionManager.instance.jobFor('session-film-2'), isNull);

    await tester.pumpWidget(const SizedBox());
    await tester.runAsync(() => SubtitleRevisionManager.instance.resetForTest());
  });
}
