import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video/services/ai_work.dart';
import 'package:video/services/app_settings.dart';
import 'package:video/services/openrouter_translator.dart';
import 'package:video/services/translator.dart';
import 'package:video/services/translation_reports.dart';
import 'package:video/models/cue.dart';

/// A fake OpenRouter that "translates" by tagging each numbered line.
MockClient fakeServer({
  List<int> failFirst = const [],
  bool dropLast = false,
  List<Map<String, Object?>>? seen,
  Duration delay = Duration.zero,
  void Function(int inFlight)? onLoad,
  void Function(Uri url)? onUrl,
}) {
  var call = 0;
  var inFlight = 0;
  return MockClient((req) async {
    final body = jsonDecode(req.body) as Map<String, Object?>;
    seen?.add(body);
    onUrl?.call(req.url);
    if (call < failFirst.length) {
      return http.Response('{"error":{"message":"busy"}}', failFirst[call++]);
    }
    call++;
    inFlight++;
    onLoad?.call(inFlight);
    await Future<void>.delayed(delay);
    inFlight--;
    final user = (body['messages'] as List).last['content'] as String;
    final data = jsonDecode(user.substring(user.lastIndexOf('{"lines"')));
    final lines = (data['lines'] as Map).cast<String, String>();
    final out = {for (final e in lines.entries) e.key: 'VI:${e.value}'};
    if (dropLast && lines.length > 1) out.remove('${lines.length}');
    return http.Response.bytes(
      utf8.encode(
        jsonEncode({
          'choices': [
            {
              'message': {'content': '```json\n${jsonEncode(out)}\n```'},
            },
          ],
          'usage': {'prompt_tokens': 10, 'completion_tokens': 5},
        }),
      ),
      200,
      headers: {'content-type': 'application/json; charset=utf-8'},
    );
  });
}

OpenRouterTranslator make(http.Client client, {int maxLines = 3}) =>
    OpenRouterTranslator(
      apiKey: 'k',
      model: 'm',
      client: client,
      maxLines: maxLines,
      gatherFor: const Duration(milliseconds: 20),
      retryDelay: const Duration(milliseconds: 1),
    );

void main() {
  test('retag retries once with a larger budget when no answer fits', () async {
    final budgets = <int>[];
    final t = OpenRouterTranslator(
      apiKey: 'test-length',
      model: 'mistral-5-flash',
      client: MockClient((request) async {
        budgets.add(jsonDecode(request.body)['max_tokens'] as int);
        return http.Response(
          budgets.length == 1
              ? '{"id":"gen-length","choices":[{"finish_reason":"length","message":{"content":null,"reasoning":"internal"}}]}'
              : '{"choices":[{"message":{"content":[{"type":"text","text":"Tags: ABC"}]}}]}',
          200,
        );
      }),
    );
    addTearDown(t.dispose);
    expect(
      await t.summarize('ABC-123', '', [], promptOverride: kTagPrompt),
      'Tags: ABC',
    );
    expect(budgets, [600, 2048]);
  });

  test('an API error inside HTTP 200 reaches the configured fallback', () async {
    final attempts = <String>[];
    final client = MockClient((request) async {
      final model = jsonDecode(request.body)['model'] as String;
      attempts.add(model);
      return http.Response(
        model == 'primary-review'
            ? '{"choices":[{"finish_reason":"error","error":{"code":404,"message":"model not available"}}]}'
            : '{"choices":[{"message":{"content":"{}"}}]}',
        200,
      );
    });
    final t = OpenRouterTranslator(
      apiKey: 'test-embedded',
      model: 'primary-review',
      client: client,
      useConfiguredFallback: true,
      fallback: OpenRouterTranslator(
        apiKey: 'test-backup',
        model: 'backup-review',
        client: client,
      ),
    );
    addTearDown(t.dispose);
    expect(await t.askModel('Review', []), '{}');
    expect(attempts, ['primary-review', 'backup-review']);
  });

  test(
    'empty responses report model and request ID without using reasoning as text',
    () async {
      var attempts = 0;
      final t = OpenRouterTranslator(
        apiKey: 'test-empty',
        model: 'empty-tags',
        retryDelay: Duration.zero,
        client: MockClient((_) async {
          attempts++;
          return http.Response(
            '{"id":"gen-empty","choices":[{"finish_reason":"stop","message":{"content":" ","reasoning":"private"}}]}',
            200,
          );
        }),
      );
      addTearDown(t.dispose);
      await expectLater(
        t.askModel('Review', []),
        throwsA(
          isA<OpenRouterError>()
              .having((e) => e.invalidResponse, 'invalidResponse', isTrue)
              .having(
                (e) => e.message,
                'message',
                allOf(
                  contains('empty-tags'),
                  contains('gen-empty'),
                  isNot(contains('private')),
                ),
              ),
        ),
      );
      expect(attempts, 2);
    },
  );

  test(
    'summary requests rotate keys and honor a Retry-After in the body',
    () async {
      OpenRouterTranslator.resetRateLimits();
      final attempts = <String?>[];
      final waits = <DateTime>[];
      final t =
          OpenRouterTranslator(
              apiKey: 'profile-a',
              model: 'model-tags',
              slots: const [
                AiCredentialSlot(
                  provider: kOpenRouter,
                  model: 'model-tags',
                  apiKey: 'profile-a',
                ),
                AiCredentialSlot(
                  provider: kOpenRouter,
                  model: 'model-tags',
                  apiKey: 'profile-b',
                ),
              ],
              summaryModel: 'model-tags',
              summaryProvider: kOpenRouter,
              summaryApiKey: 'profile-a',
              client: MockClient((request) async {
                attempts.add(request.headers['authorization']);
                if (attempts.length < 3) {
                  return http.Response(
                    '{"error":{"message":"Retry after 0.05s."}}',
                    429,
                  );
                }
                return http.Response(
                  '{"choices":[{"message":{"content":"Tags: ABC"}}]}',
                  200,
                );
              }),
            )
            ..onRequestState = (_, time) {
              if (time != null) waits.add(time);
            };
      addTearDown(t.dispose);
      expect(
        await t.summarize('ABC-123', '', [], promptOverride: kTagPrompt),
        'Tags: ABC',
      );
      expect(attempts.take(2), ['Bearer profile-a', 'Bearer profile-b']);
      expect(waits, isNotEmpty);
    },
  );

  test('a full film summary uses the selected title and tag models', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    await appSettings.load();
    addTearDown(() async {
      SharedPreferences.setMockInitialValues({});
      await appSettings.load();
    });
    appSettings.openRouterKey = 'test-or';
    appSettings.vercelKey = 'test-vc';
    for (final (work, provider, model) in [
      (AiWork.summary, 'openrouter', 'context-model'),
      (AiWork.title, 'vercel', 'title-model'),
      (AiWork.tags, 'openrouter', 'tags-model'),
    ]) {
      await appSettings.setAiWorkProfile(
        work,
        AiWorkProfile(provider: provider, model: model),
      );
    }
    final requests = <(String, String)>[];
    final client = MockClient((request) async {
      final data = jsonDecode(request.body);
      final model = data['model'] as String;
      requests.add((request.url.host, model));
      final text = switch (model) {
        'context-model' =>
          'Tiêu đề: Tiêu đề cũ\nThể loại: Hài\n2. Một chuyến đi.',
        'title-model' => 'Tiêu đề: Tiêu đề mới\nDiễn viên: Yuna',
        'tags-model' => 'Tags: ABC\nDiễn viên: \nThể loại: Hành động',
        _ => throw StateError('Unexpected model $model'),
      };
      return http.Response.bytes(
        utf8.encode(
          jsonEncode({
            'choices': [
              {
                'message': {'content': text},
              },
            ],
          }),
        ),
        200,
      );
    });
    final t = Translator.createSummarizer(client: client)!;
    addTearDown(t.dispose);
    final raw = await t.summarize('ABC-123', 'Thông tin phim có Yuna', [
      'Lời thoại',
    ], includeMetadata: true);
    final meta = parseFilmSummaryMetadata(
      raw,
      fallbackTitle: 'ABC-123',
      description: 'Thông tin phim có Yuna',
    );
    expect(meta.suggestedTitle, 'ABC-123 - Tiêu đề mới - Yuna');
    expect(meta.suggestedTags, ['ABC', 'Hành động', 'Yuna']);
    expect(meta.filmContext, contains('Một chuyến đi'));
    expect(requests, [
      ('openrouter.ai', 'context-model'),
      ('ai-gateway.vercel.sh', 'title-model'),
      ('openrouter.ai', 'tags-model'),
    ]);
  });
  setUp(OpenRouterTranslator.resetRateLimits);
  test('edited film context replaces the previous system reference', () {
    final t = OpenRouterTranslator(
      apiKey: '',
      model: 'test',
      filmContext: 'An là chị',
    );
    expect(t.messages(['An'], 'en').first['content'], contains('An là chị'));
    t.setFilmContext('An là em');
    final prompt = t.messages(['An'], 'en').first['content']!;
    expect(prompt, contains('An là em'));
    expect(prompt, isNot(contains('An là chị')));
  });
  test(
    'report contains three neighbours on each side and request provenance',
    () {
      final cues = [
        for (int i = 0; i < 10; i++)
          Cue(
            start: i.toDouble(),
            end: i + 1.0,
            text: 'vi $i',
            source: 'en $i',
            trace: const {'provider': 'test', 'model': 'm', 'request': 'req'},
          ),
      ];
      final report = TranslationReports.build(cues, 4, 'en');
      expect(report['before'], hasLength(3));
      expect(report['after'], hasLength(3));
      expect(report['request'], 'req');
      expect(report['source'], 'en 4');
    },
  );
  test('429 transfers one batch to backup', () async {
    final calls = <Map<String, Object?>>[];
    final backup = OpenRouterTranslator(
      apiKey: '',
      model: 'backup',
      provider: kVercel,
      client: fakeServer(seen: calls),
    );
    final t = OpenRouterTranslator(
      apiKey: '',
      model: 'primary',
      fallback: backup,
      client: fakeServer(failFirst: [429]),
      gatherFor: Duration.zero,
    );
    addTearDown(t.dispose);
    expect(await t.translate('I am here', 'en', start: 0), 'VI:I am here');
    expect(calls.single['model'], 'backup');
    expect(t.traceFor('I am here', 'VI:I am here')['provider'], kVercel.id);
  });
  test('duplicate long translations of different lines need review', () {
    expect(
      suspiciousTranslations(
        ['Where were you?', 'How are you?'],
        ['Bạn đang ở đâu?', 'Bạn đang ở đâu?'],
      ),
      {0, 1},
    );
  });
  test('Retry-After accepts seconds, dates and provider error text', () {
    final now = DateTime.utc(2026, 11, 17);
    expect(retryAfter('1.5', ''), const Duration(milliseconds: 1500));
    expect(
      retryAfter(
        HttpDate.format(now.add(const Duration(seconds: 35))),
        '',
        now: now,
      ),
      const Duration(seconds: 35),
    );
    expect(
      retryAfter(null, 'Rate limited. Retry after 35s.'),
      const Duration(seconds: 35),
    );
    expect(
      retryAfter('invalid', 'Retry after 2s.'),
      const Duration(seconds: 2),
    );
    expect(retryAfter('-1', ''), isNull);
  });

  test('rate limit cooldown also holds newly queued requests', () async {
    var calls = 0;
    final limited = Completer<void>();
    final good = fakeServer();
    final times = <DateTime>[];
    final t = OpenRouterTranslator(
      apiKey: 'k',
      model: 'm',
      parallel: 1,
      gatherFor: Duration.zero,
      maxLines: 1,
      retryDelay: const Duration(milliseconds: 1),
      client: MockClient((req) async {
        times.add(DateTime.now());
        if (calls++ == 0) {
          limited.complete();
          return http.Response(
            '{"error":{"message":"busy"}}',
            429,
            headers: {'retry-after': '0.1'},
          );
        }
        return good.post(req.url, headers: req.headers, body: req.body);
      }),
    );
    addTearDown(t.dispose);
    final first = t.translate('a', 'zh');
    await limited.future;
    await Future<void>.delayed(const Duration(milliseconds: 5));
    expect(t.status.state, TranslationState.cooldown);
    expect(t.status.cooldownUntil, isNotNull);
    final second = t.translate('b', 'zh');
    expect(await Future.wait([first, second]), ['VI:a', 'VI:b']);
    expect(
      times[1].difference(times[0]).inMilliseconds,
      greaterThanOrEqualTo(90),
    );
  });

  test(
    'no credit stops a queued file after the first failed request',
    () async {
      var calls = 0;
      final t = OpenRouterTranslator(
        apiKey: 'k',
        model: 'm',
        parallel: 1,
        maxLines: 1,
        client: MockClient((_) async {
          calls++;
          return http.Response('{}', 402);
        }),
      );
      addTearDown(t.dispose);
      await expectLater(
        t.translateBatch(List.filled(20, 'x'), 'zh'),
        throwsA(
          isA<OpenRouterError>().having((e) => e.account, 'account', true),
        ),
      );
      expect(calls, 1);
    },
  );

  test(
    'dispose settles active, queued and slot-waiting translations',
    () async {
      final started = Completer<void>();
      final response = Completer<http.Response>();
      var calls = 0;
      final t = OpenRouterTranslator(
        apiKey: 'k',
        model: 'm',
        parallel: 1,
        maxLines: 1,
        gatherFor: Duration.zero,
        client: MockClient((_) {
          calls++;
          if (!started.isCompleted) started.complete();
          return response.future;
        }),
      );
      final live = t.translate('one', 'zh');
      final queued = t.translate('two', 'zh');
      final file = t.translateBatch(['three', 'four'], 'zh');
      final checks = [
        expectLater(live, throwsA(isA<TranslationCancelled>())),
        expectLater(queued, throwsA(isA<TranslationCancelled>())),
        expectLater(file, throwsA(isA<TranslationCancelled>())),
      ];
      await started.future;
      await t.dispose();
      await Future.wait(checks).timeout(const Duration(seconds: 1));
      response.complete(http.Response('{}', 500));
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(calls, 1);
    },
  );

  test(
    'dispose interrupts server-requested cooldown without another call',
    () async {
      final started = Completer<void>();
      var calls = 0;
      final t = make(
        MockClient((_) async {
          calls++;
          started.complete();
          return http.Response('{}', 429, headers: {'retry-after': '60'});
        }),
      );
      final result = expectLater(
        t.translateBatch(['x'], 'zh'),
        throwsA(isA<TranslationCancelled>()),
      );
      await started.future;
      await Future<void>.delayed(const Duration(milliseconds: 10));
      await t.dispose();
      await result.timeout(const Duration(seconds: 1));
      expect(calls, 1);
    },
  );

  test('moderation is reported once without retrying that request', () async {
    var calls = 0;
    final t = make(
      MockClient((_) async {
        calls++;
        return http.Response(
          '{"error":{"message":"InternalError.Algo.DataInspectionFailed"}}',
          400,
        );
      }),
    );
    addTearDown(t.dispose);
    await expectLater(
      t.translateBatch(['a'], 'zh'),
      throwsA(isA<OpenRouterError>().having((e) => e.blocked, 'blocked', true)),
    );
    expect(calls, 1);
  });

  test(
    'unsupported structured outputs fall back to the ordinary prompt',
    () async {
      var calls = 0;
      final good = fakeServer();
      final t = make(
        MockClient((req) async {
          if (calls++ == 0) {
            return http.Response(
              '{"error":{"message":"response_format json_schema unsupported"}}',
              400,
            );
          }
          expect(jsonDecode(req.body).containsKey('response_format'), false);
          return good.post(req.url, headers: req.headers, body: req.body);
        }),
      );
      addTearDown(t.dispose);
      expect(await t.translateBatch(['a'], 'zh'), ['VI:a']);
      expect(calls, 2);
    },
  );

  test('keeps complete JSON strings in malformed or truncated output', () {
    expect(parseTranslations('{"1":"a","2":"b",","3":"unfinished', 3), [
      'a',
      'b',
      null,
    ]);
    expect(parseTranslations(r'{"1":"he said \"yes\"","2":"unfinished', 2), [
      'he said "yes"',
      null,
    ]);
    expect(parseTranslations('[null,42]', 2), [null, null]);
  });
  test('reads numbered answers, old-style lists, fences and chatter', () {
    expect(parseTranslations('Sure!\n```json\n{"1":"a","2":"b"}\n```', 2), [
      'a',
      'b',
    ]);
    // A skipped line is null, the others are kept.
    expect(parseTranslations('{"1":"a","3":"c"}', 3), ['a', null, 'c']);
    expect(parseTranslations('{"vi":["a","b"]}', 2), ['a', 'b']);
    expect(parseTranslations('["x"]', 1), ['x']);
    expect(parseTranslations('no json', 1), [null]);
    expect(parseTranslations('{"0":"a","1":"b"}', 2), [null, null]);
    expect(parseTranslations('{"1":"a","3":"c"}', 2), [null, null]);
    expect(parseTranslations('{"2":"b"}', 1), [null]);
  });

  test('requests are sized by text, never cutting a line', () {
    final lines = ['あ' * 600, 'い' * 600, 'う' * 600, 'え' * 2000, 'お'];
    expect(chunkByLength(lines, budget: 1500), [
      (0, 2),
      (2, 3),
      (3, 4),
      (4, 5),
    ]);
    final short = List.filled(200, '短句');
    expect(chunkByLength(short, budget: 1500, maxLines: 80), [
      (0, 80),
      (80, 160),
      (160, 200),
    ]);
    expect(chunkByLength(const []), isEmpty);
  });

  test('a long file goes in several requests at once, with context', () async {
    final seen = <Map<String, Object?>>[];
    var most = 0;
    final t = make(
      fakeServer(
        seen: seen,
        delay: const Duration(milliseconds: 30),
        onLoad: (n) => most = n > most ? n : most,
      ),
    );
    final progress = <int>[];
    final out = await t.translateBatch(
      ['一', '二', '三', '四', '五', '六', '七'],
      'zh',
      onProgress: progress.add,
    );
    expect(out, ['VI:一', 'VI:二', 'VI:三', 'VI:四', 'VI:五', 'VI:六', 'VI:七']);
    expect(seen.length, 3);
    expect(most, greaterThan(1), reason: 'requests should overlap');
    expect(progress.last, 7);
    final second = seen
        .map((b) => (b['messages'] as List).last['content'] as String)
        .firstWhere((c) => c.contains('"1":"四"'));
    expect(second, contains('for context only'));
    expect(second, contains('三'));
    expect(second, contains('Chinese'));
  });

  test('busy server is retried; a skipped line is asked for alone', () async {
    final t = make(fakeServer(failFirst: [429, 503]));
    expect(await t.translateBatch(['a', 'b'], 'ja'), ['VI:a', 'VI:b']);

    final seen = <Map<String, Object?>>[];
    final short = make(fakeServer(dropLast: true, seen: seen));
    expect(await short.translateBatch(['a', 'b', 'c'], 'ja'), [
      'VI:a',
      'VI:b',
      'VI:c',
    ]);
    expect(seen.length, 2);
    final again = (seen[1]['messages'] as List).last['content'] as String;
    expect(again, contains('"1":"c"'));
  });

  test('a wrong key fails at once with a clear message', () async {
    var calls = 0;
    final t = make(
      MockClient((_) async {
        calls++;
        return http.Response('{"error":{"message":"No auth"}}', 401);
      }),
    );
    await expectLater(
      t.translateBatch(['a'], 'ja'),
      throwsA(
        isA<OpenRouterError>()
            .having((e) => e.message, 'HTTP status', contains('HTTP 401'))
            .having((e) => e.message, 'provider reason', contains('No auth'))
            .having((e) => e.account, 'account', isTrue),
      ),
    );
    expect(calls, 1);
  });

  test(
    'Vercel 403 shows denied access and preserves the actual provider reason',
    () async {
      final t = OpenRouterTranslator(
        provider: kVercel,
        apiKey: 'private-gateway-key',
        model: 'test-model',
        gatherFor: Duration.zero,
        client: MockClient(
          (_) async => http.Response(
            '{"error":{"message":"Forbidden: team access denied","type":"access_denied"}}',
            403,
          ),
        ),
      );
      addTearDown(t.dispose);
      await expectLater(
        t.translateBatch(['Hello'], 'en'),
        throwsA(
          isA<OpenRouterError>()
              .having((e) => e.message, 'HTTP status', contains('HTTP 403'))
              .having(
                (e) => e.message,
                'provider reason',
                contains('team access denied'),
              )
              .having(
                (e) => e.message,
                'provider error type',
                contains('type=access_denied'),
              )
              .having(
                (e) => e.message,
                'no false revoked assertion',
                isNot(contains('không đúng hoặc đã bị thu hồi')),
              )
              .having(
                (e) => e.account,
                'does not retry an access denial',
                true,
              ),
        ),
      );
    },
  );

  test(
    'Vercel 401 diagnostics redact echoed keys before reaching the screen',
    () async {
      const key = 'private-gateway-key';
      final t = OpenRouterTranslator(
        provider: kVercel,
        apiKey: key,
        model: 'test-model',
        gatherFor: Duration.zero,
        client: MockClient(
          (_) async => http.Response(
            jsonEncode({
              'error': {
                'message': 'Authentication failed for $key Bearer secret-token',
              },
            }),
            401,
          ),
        ),
      );
      addTearDown(t.dispose);
      await expectLater(
        t.translateBatch(['Hello'], 'en'),
        throwsA(
          isA<OpenRouterError>()
              .having((e) => e.message, 'HTTP status', contains('HTTP 401'))
              .having(
                (e) => e.message,
                'provider reason',
                contains('Authentication failed'),
              )
              .having((e) => e.message, 'key is redacted', isNot(contains(key)))
              .having(
                (e) => e.message,
                'token is redacted',
                isNot(contains('secret-token')),
              ),
        ),
      );
    },
  );

  test('a per-minute limit makes each turn carry every waiting line', () async {
    final good = fakeServer();
    final sizes = <int>[];
    var calls = 0;
    final t = OpenRouterTranslator(
      apiKey: 'k',
      model: 'limited',
      gatherFor: Duration.zero,
      holdFor: Duration.zero,
      retryDelay: const Duration(milliseconds: 1),
      client: MockClient((req) async {
        if (calls++ == 0) {
          return http.Response(
            '{"error":{"message":"this team\'s limit of 200 requests per minute was reached"}}',
            429,
            headers: {'retry-after': '0'},
          );
        }
        final prompt =
            (jsonDecode(req.body)['messages'] as List).last['content']
                as String;
        final lines =
            jsonDecode(
                  prompt.substring(prompt.lastIndexOf('{"lines"')),
                )['lines']
                as Map;
        sizes.add(lines.length);
        return good.post(req.url, headers: req.headers, body: req.body);
      }),
    );
    addTearDown(t.dispose);
    expect(await t.translate('first', 'en'), 'VI:first');
    // Lines heard one by one while waiting for the next turn (300 ms).
    final rest = <Future<String>>[];
    for (var i = 0; i < 6; i++) {
      rest.add(t.translate('line $i', 'en', start: 600.0 + i));
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    await Future.wait(rest);
    expect(sizes, [1, 6]);
  });

  test('lines far from the viewer wait to fill a request', () async {
    final sizes = <int>[];
    final good = fakeServer(seen: null);
    final t = OpenRouterTranslator(
      apiKey: 'k',
      model: 'm',
      gatherFor: const Duration(milliseconds: 10),
      holdFor: const Duration(milliseconds: 400),
      client: MockClient((req) async {
        final prompt =
            (jsonDecode(req.body)['messages'] as List).last['content']
                as String;
        sizes.add(
          (jsonDecode(prompt.substring(prompt.lastIndexOf('{"lines"')))['lines']
                  as Map)
              .length,
        );
        return good.post(req.url, headers: req.headers, body: req.body);
      }),
    );
    addTearDown(t.dispose);
    t.position = 0;
    final all = <Future<String>>[];
    for (var i = 0; i < 5; i++) {
      all.add(t.translate('far $i', 'en', start: 900.0 + i * 3));
      await Future<void>.delayed(const Duration(milliseconds: 30));
    }
    await Future.wait(all);
    expect(sizes, [5]);
  });

  test(
    'an idle queue sends four immediately or one after the short gather window',
    () async {
      final t = OpenRouterTranslator(
        apiKey: '',
        model: 'test',
        gatherFor: const Duration(minutes: 1),
        client: fakeServer(),
      );
      addTearDown(t.dispose);
      final lines = [for (var i = 0; i < 3; i++) t.translate('line $i', 'en')];
      expect(t.status.queued, 3);
      lines.add(t.translate('fourth', 'en'));
      expect(t.status.linesInFlight, 4);
      await Future.wait(lines);
      expect(
        await t.translate('fifth', 'en').timeout(const Duration(seconds: 2)),
        'VI:fifth',
      );
      expect(t.status.done, 5);
    },
  );

  test(
    'a seek prioritises lines close to the viewer in the next request',
    () async {
      final good = fakeServer();
      final gate = Completer<void>();
      final batches = <List<String>>[];
      final t = OpenRouterTranslator(
        apiKey: '',
        model: 'test',
        parallel: 1,
        maxLines: 2,
        client: MockClient((req) async {
          final prompt =
              (jsonDecode(req.body)['messages'] as List).last['content']
                  as String;
          final lines =
              jsonDecode(
                    prompt.substring(prompt.lastIndexOf('{"lines"')),
                  )['lines']
                  as Map;
          batches.add(lines.values.cast<String>().toList());
          if (batches.length == 1) await gate.future;
          return good.post(req.url, headers: req.headers, body: req.body);
        }),
      );
      addTearDown(t.dispose);
      final pending = [
        t.translate('first', 'en'),
        t.translate('second', 'en'),
        t.translate('far', 'en', start: 250),
        t.translate('next', 'en', start: 105),
        t.translate('near', 'en', start: 110),
      ];
      t.position = 100;
      gate.complete();
      await Future.wait(pending);
      expect(batches, [
        ['first', 'second'],
        ['next', 'near'],
        ['far'],
      ]);
    },
  );

  test('a moderated line leaves its neighbours translatable', () async {
    final good = fakeServer();
    final t = OpenRouterTranslator(
      apiKey: '',
      model: 'test',
      client: MockClient((req) async {
        if (req.body.contains('REJECT_THIS')) {
          return http.Response('{"error":{"message":"content_filter"}}', 400);
        }
        return good.post(req.url, headers: req.headers, body: req.body);
      }),
    );
    addTearDown(t.dispose);
    final goodLine = t.translate('good', 'en');
    await expectLater(
      t.translate('REJECT_THIS', 'en'),
      throwsA(isA<OpenRouterError>()),
    );
    expect(await goodLine, 'VI:good');
    expect(t.status.blocked, 1);
    expect(t.status.done, 1);
  });

  test('live lines heard together go in one request', () async {
    final seen = <Map<String, Object?>>[];
    final t = make(fakeServer(seen: seen), maxLines: 80);
    final results = await Future.wait([
      t.translate('a', 'ja'),
      t.translate('b', 'ja'),
    ]);
    expect(results, ['VI:a', 'VI:b']);
    expect(seen.length, 1);
    // A line heard again is not sent again.
    expect(await t.translate('a', 'ja'), 'VI:a');
    expect(seen.length, 1);
    await t.dispose();
  });

  test('a backlog of live lines goes in a few big requests', () async {
    final seen = <Map<String, Object?>>[];
    final t = OpenRouterTranslator(
      apiKey: 'k',
      model: 'm',
      // Slow enough that timer jitter on a busy machine (a 5 ms wait can
      // take 15 ms or more) still leaves a backlog behind each request.
      client: fakeServer(seen: seen, delay: const Duration(milliseconds: 600)),
      gatherFor: const Duration(milliseconds: 20),
      parallel: 1,
      retryDelay: const Duration(milliseconds: 1),
    );
    // Heard far faster than one slow request at a time can carry singly.
    final futures = <Future<String>>[];
    for (var i = 0; i < 60; i++) {
      futures.add(t.translate('câu $i', 'ja'));
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    final out = await Future.wait(futures);
    expect(out.first, 'VI:câu 0');
    expect(out.last, 'VI:câu 59');
    expect(seen.length, lessThanOrEqualTo(4));
    await t.dispose();
  });

  test('no credit is an account problem (the app falls back)', () async {
    final t = make(
      MockClient(
        (_) async => http.Response('{"error":{"message":"credits"}}', 402),
      ),
    );
    await expectLater(
      t.translateBatch(['a'], 'ja'),
      throwsA(
        isA<OpenRouterError>()
            .having((e) => e.account, 'account', isTrue)
            .having((e) => e.message, 'message', contains('hết tiền')),
      ),
    );
  });

  test('Vercel AI Gateway: same requests, its own address and name', () async {
    Uri? sentTo;
    final t = OpenRouterTranslator(
      provider: kVercel,
      apiKey: 'k',
      model: kVercel.defaultModel,
      client: fakeServer(onUrl: (u) => sentTo = u),
      retryDelay: const Duration(milliseconds: 1),
    );
    expect(await t.translateBatch(['你好'], 'zh'), ['VI:你好']);
    expect(
      sentTo.toString(),
      'https://ai-gateway.vercel.sh/v1/chat/completions',
    );

    final broke = OpenRouterTranslator(
      provider: kVercel,
      apiKey: 'k',
      model: 'm',
      client: MockClient((_) async => http.Response('{}', 401)),
    );
    await expectLater(
      broke.translateBatch(['a'], 'ja'),
      throwsA(
        isA<OpenRouterError>().having(
          (e) => e.message,
          'message',
          contains('Vercel AI Gateway'),
        ),
      ),
    );
    expect(aiProviderById('vercel'), kVercel);
    expect(aiProviderById('device'), isNull);
  });

  test(
    'custom system prompt is used in messages and falls back to default',
    () {
      final def = OpenRouterTranslator(apiKey: 'k', model: 'm');
      final defMsgs = def.messages(['hello'], 'en');
      expect(defMsgs.first['role'], 'system');
      expect(defMsgs.first['content'], kDefaultAiPrompt);

      final custom = OpenRouterTranslator(
        apiKey: 'k',
        model: 'm',
        systemPrompt: 'Dịch theo văn phong hài hước',
      );
      final customMsgs = custom.messages(['hello'], 'en');
      expect(customMsgs.first['role'], 'system');
      expect(customMsgs.first['content'], 'Dịch theo văn phong hài hước');
    },
  );

  test(
    'summarize uses dedicated summary model and provider while translation keeps its model',
    () async {
      final calls = <(Uri, String)>[];
      final t = OpenRouterTranslator(
        provider: kVercel,
        apiKey: 'vercel-key',
        model: 'mistral/mistral-small',
        summaryModel: kDefaultSummaryModel,
        summaryProvider: kOpenRouter,
        summaryApiKey: 'or-key',
        gatherFor: Duration.zero,
        client: MockClient((req) async {
          final body = jsonDecode(req.body) as Map<String, Object?>;
          calls.add((req.url, '${body['model']}'));
          final content =
              ((body['messages'] as List).first as Map)['content'] as String;
          if (content.contains('Xưng hô lẫn nhau')) {
            return http.Response.bytes(
              utf8.encode(
                jsonEncode({
                  'choices': [
                    {
                      'message': {'content': 'Tóm tắt bởi Gemini 2.5'},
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
                      'content': jsonEncode({'1': 'Xin chào'}),
                    },
                  },
                ],
              }),
            ),
            200,
          );
        }),
      );
      addTearDown(t.dispose);

      final summary = await t.summarize('Phim X', '', ['Hello']);
      expect(summary, 'Tóm tắt bởi Gemini 2.5');
      expect(calls.first, (
        Uri.parse(kOpenRouter.endpoint),
        'google/gemini-2.5-flash',
      ));

      final overrideSummary = await t.summarize(
        'Phim X',
        '',
        ['Hello'],
        modelOverride: 'google/gemini-2.5-pro',
        fresh: true,
      );
      expect(overrideSummary, 'Tóm tắt bởi Gemini 2.5');
      expect(calls[1].$2, 'google/gemini-2.5-pro');

      t.setFilmContext(summary);
      expect(await t.translate('Hello', 'en', start: 0), 'Xin chào');
      expect(calls.last, (
        Uri.parse(kVercel.endpoint),
        'mistral/mistral-small',
      ));
    },
  );

  test(
    'summarize supports custom endpoint, custom prompt, and outputs above 2400 chars without Gemini fallback',
    () async {
      final captured =
          <({Uri url, String model, String sys, int maxTokens, String auth})>[];
      final longSummary = 'Nội dung phim dài. ' * 200; // > 3600 chars
      final t = OpenRouterTranslator(
        provider: kVercel,
        apiKey: 'vercel-key',
        model: 'mistral/mistral-small',
        summaryModel: 'deepseek-chat',
        summaryApiKey: 'custom-sum-key',
        summaryEndpoint: 'https://api.deepseek.com/v1',
        summaryPrompt: 'Tóm tắt ngắn gọn thể loại và nút thắt chính.',
        gatherFor: Duration.zero,
        client: MockClient((req) async {
          final body = jsonDecode(req.body) as Map<String, Object?>;
          final sys =
              ((body['messages'] as List).first as Map)['content'] as String;
          captured.add((
            url: req.url,
            model: '${body['model']}',
            sys: sys,
            maxTokens: (body['max_tokens'] as num).toInt(),
            auth: req.headers['Authorization'] ?? '',
          ));
          return http.Response.bytes(
            utf8.encode(
              jsonEncode({
                'choices': [
                  {
                    'message': {'content': longSummary},
                  },
                ],
              }),
            ),
            200,
          );
        }),
      );
      addTearDown(t.dispose);

      expect(kDefaultSummaryPrompt, contains('Thể loại, thế giới, giọng điệu'));
      expect(kDefaultSummaryPrompt, contains('Nội dung chính'));
      expect(kDefaultSummaryPrompt, contains('Xưng hô lẫn nhau'));

      final out = await t.summarize('Phim Y', '', ['Line 1']);
      expect(out.length, greaterThan(2400));
      expect(
        captured.single.url.toString(),
        'https://api.deepseek.com/v1/chat/completions',
      );
      expect(captured.single.model, 'deepseek-chat');
      expect(captured.single.auth, 'Bearer custom-sum-key');
      expect(captured.single.maxTokens, greaterThan(600));
      expect(
        captured.single.sys,
        contains('Tóm tắt ngắn gọn thể loại và nút thắt chính.'),
      );
    },
  );
}
