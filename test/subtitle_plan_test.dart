import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video/models/cue.dart';
import 'package:video/services/app_settings.dart';
import 'package:video/services/openrouter_translator.dart';
import 'package:video/services/retained_audio.dart';
import 'package:video/services/subtitle_session.dart';
import 'package:video/widgets/activity_icon.dart';
import 'package:video/widgets/context_approval_sheet.dart';

void main() {
  progressTests();
  group('what to work on next', () {
    const film = 6000.0;

    test('started mid-film: after reaching the end, the opening is done', () {
      // Watched from 30:00 to the end.
      const covered = [(1800.0, 6000.0)];
      expect(
        nextStart(
          covered: covered,
          duration: film,
          position: 2000,
          mode: SubtitleMode.whole,
        ),
        0,
      );
      // Following only cares about what is ahead of the viewer.
      expect(
        nextStart(
          covered: covered,
          duration: film,
          position: 2000,
          mode: SubtitleMode.follow,
        ),
        isNull,
      );
    });

    test('a gap ahead of the viewer comes before one behind', () {
      const covered = [(0.0, 600.0), (1200.0, 1500.0), (2000.0, 6000.0)];
      expect(
        nextStart(
          covered: covered,
          duration: film,
          position: 1300,
          mode: SubtitleMode.whole,
        ),
        1500,
      );
    });

    test('a viewer inside a gap is served from where they are', () {
      const covered = [(0.0, 600.0)];
      expect(
        nextStart(
          covered: covered,
          duration: film,
          position: 3000,
          mode: SubtitleMode.follow,
        ),
        3000,
      );
    });

    test('nothing to do when all is covered or the length is unknown', () {
      for (final mode in SubtitleMode.values) {
        expect(
          nextStart(
            covered: const [(0, 3000), (2990, 5999)],
            duration: film,
            position: 10,
            mode: mode,
          ),
          isNull,
        );
        expect(
          nextStart(covered: const [], duration: 0, position: 10, mode: mode),
          isNull,
        );
      }
    });

    test('a run stops where subtitles already exist', () {
      const covered = [(1800.0, 6000.0), (0.0, 300.0)];
      expect(runEnd(covered, 300), 1802);
      expect(runEnd(covered, 1900), isNull);
      expect(runEnd(const [], 0), isNull);
    });
  });

  test('sounds are not sent for translation, words are', () {
    for (final noise in [
      '嗯',
      '嗯嗯。',
      'あっ',
      'ああ…',
      'Hmm...',
      '🎼',
      '  ',
      '呃，啊',
    ]) {
      expect(isFiller(noise), isTrue, reason: noise);
    }
    for (final words in ['うん', 'はい', '好', '你好', 'Oh no', 'あの人']) {
      expect(isFiller(words), isFalse, reason: words);
    }
  });
}

void progressTests() {
  test(
    'a new session lists every step and waits before loading recognition',
    () {
      final s = SubtitleSession(
        input: 'https://cdn.example/v.m3u8',
        language: 'ja',
      );
      final steps = s.steps;
      expect(steps.length, 7);
      expect(steps.first.state, StageState.done);
      expect(steps.first.detail, 'cdn.example');
      expect(steps[1].state, StageState.waiting);
      expect(steps[1].detail, 'Chờ lượt nhận dạng');
      // No translator on this machine: translating is skipped, not stuck.
      expect(steps[2].state, StageState.skipped);
      expect(steps.last.state, StageState.skipped);
      expect(s.activity, SessionActivity.working);
      s.dispose();
    },
  );

  testWidgets('the progress sheet opens from the icon', (tester) async {
    final s = SubtitleSession(
      input: 'https://cdn.example/v.m3u8',
      language: 'ja',
    )..duration = 600;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Center(
            child: ActivityIcon(session: s, title: 'Phim'),
          ),
        ),
      ),
    );
    await tester.tap(find.byType(ActivityIcon));
    // The sheet slides up; the icons keep ticking, so no pumpAndSettle.
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('Phim'), findsOneWidget);
    expect(find.text('1. Tìm video trên trang'), findsOneWidget);
    expect(find.text('7. Dịch sang tiếng Việt'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    s.dispose();
  });

  test(
    'session waits for full audio, summarizes with summary model, pauses for approval, and translates only after approve',
    () async {
      SharedPreferences.setMockInitialValues({});
      await appSettings.load();
      final root = await Directory.systemTemp.createTemp('plan_approval_');
      final audio = RetainedAudioStore(
        baseDirectory: () async => Directory('${root.path}/audio'),
      );
      final archive = await audio.create('plan-1');
      final run = await archive.createRun(1, 0);
      await File('${run.path}/c_00000.wav').writeAsBytes([1, 2, 3, 4]);
      await archive.close();

      final requests = <Map<String, Object?>>[];
      final translator = OpenRouterTranslator(
        apiKey: 'k',
        model: 'mistral/mistral-small',
        summaryModel: kDefaultSummaryModel,
        gatherFor: Duration.zero,
        client: MockClient((req) async {
          final body = jsonDecode(req.body) as Map<String, Object?>;
          requests.add(body);
          final sys =
              ((body['messages'] as List).first as Map)['content'] as String;
          if (sys.contains('Viết bối cảnh phim')) {
            final model = '${body['model']}';
            return http.Response.bytes(
              utf8.encode(
                jsonEncode({
                  'choices': [
                    {
                      'message': {'content': 'Tóm tắt từ $model'},
                    },
                  ],
                }),
              ),
              200,
            );
          }
          return http.Response.bytes(
            utf8.encode(
              jsonEncode({
                'choices': [
                  {
                    'message': {
                      'content': jsonEncode({'1': 'Câu đã dịch'}),
                    },
                  },
                ],
              }),
            ),
            200,
          );
        }),
      );

      final s = SubtitleSession(
        input: 'film.mp4',
        videoId: 'plan-1',
        language: 'en',
        translator: translator,
        retainedAudio: audio,
        temporaryDirectory: () async => root,
        retainedOnly: true,
        requireApproval: true,
        initialCovered: const [(0, 100)],
        initialCues: const [
          Cue(start: 1, end: 2, text: 'Hello there', source: 'Hello there'),
        ],
      )..duration = 100;
      addTearDown(() async {
        s.dispose();
        await root.delete(recursive: true);
      });

      await s.start(0);
      for (var i = 0; i < 100 && !s.awaitingApproval; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }

      expect(s.awaitingApproval, isTrue);
      expect(s.activity, SessionActivity.awaitingApproval);
      expect(s.filmContext, 'Tóm tắt từ google/gemini-2.5-flash');
      expect(
        requests.length,
        1,
        reason: 'only summary was requested; zero lines translated yet',
      );
      expect(s.cues.single.text, 'Hello there');

      s.approveContext('An là chị, Bình là em');
      for (var i = 0; i < 100 && s.activity != SessionActivity.done; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }

      expect(s.awaitingApproval, isFalse);
      expect(s.activity, SessionActivity.done);
      expect(s.cues.single.text, 'Câu đã dịch');
      expect(requests.length, 2);
      expect(requests.last['model'], 'mistral/mistral-small');
      expect(
        ((requests.last['messages'] as List).first as Map)['content'],
        contains('An là chị, Bình là em'),
      );
    },
  );

  testWidgets('context approval sheet lets user edit and approve context', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final requests = <Map<String, Object?>>[];
    final translator = OpenRouterTranslator(
      apiKey: 'k',
      model: 'mistral/mistral-small',
      summaryModel: kDefaultSummaryModel,
      gatherFor: const Duration(hours: 1),
      client: MockClient((req) async {
        final body = jsonDecode(req.body) as Map<String, Object?>;
        requests.add(body);
        return http.Response.bytes(
          utf8.encode(
            jsonEncode({
              'choices': [
                {
                  'message': {
                    'content': jsonEncode({'1': 'OK'}),
                  },
                },
              ],
            }),
          ),
          200,
        );
      }),
    );
    final s = SubtitleSession(
      input: 'film.mp4',
      videoId: 'plan-ui',
      language: 'en',
      translator: translator,
      initialContext: 'Tóm tắt nháp',
      initialCues: const [
        Cue(start: 1, end: 2, text: 'Hello', source: 'Hello'),
      ],
    )..awaitingApproval = true;
    addTearDown(s.dispose);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (ctx) => TextButton(
              onPressed: () =>
                  showContextApproval(ctx, s, title: 'Phim Test'),
              child: const Text('Mở duyệt'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Mở duyệt'));
    await tester.pumpAndSettle();
    expect(find.text('Duyệt bối cảnh trước khi dịch'), findsOneWidget);

    await tester.enterText(
      find.byType(TextField).first,
      'An là chị, Bình là em',
    );
    final approveBtn = find.text('Duyệt & Bắt đầu dịch');
    await tester.ensureVisible(approveBtn);
    await tester.tap(approveBtn);
    await tester.pumpAndSettle();

    expect(s.awaitingApproval, isFalse);
    expect(s.filmContext, 'An là chị, Bình là em');
    await tester.pumpWidget(const SizedBox());
  });
}
