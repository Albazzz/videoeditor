import 'dart:async';
import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video/services/app_settings.dart';
import 'package:video/services/openrouter_translator.dart';
import 'package:video/services/translator.dart';
import 'package:video/services/video_pipeline.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    OpenRouterTranslator.resetRateLimits();
    VideoPipeline.configureTranslationConcurrency(1);
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
  });

  tearDown(() async {
    await appSettings.setKey(kOpenRouter, '');
    await appSettings.setExtraKeys(kOpenRouter, const []);
    await appSettings.setKey(kVercel, '');
    await appSettings.setExtraKeys(kVercel, const []);
    appSettings.setTranslateEngine('device');
    appSettings.setAiOption('aiParallelProviders', false);
    appSettings.setAiOption('aiFallback', false);
    appSettings.setPreferredAiProvider(null);
    appSettings.setPreferredAiKey(kOpenRouter, null);
    appSettings.setPreferredAiKey(kVercel, null);
    VideoPipeline.configureTranslationConcurrency(1);
  });

  test('AppSettings deduplicates extra keys and interleaves parallel providers', () async {
    await appSettings.load();
    await appSettings.setKey(kVercel, 'vc-main');
    await appSettings.setExtraKeys(
      kVercel,
      AppSettings.parseKeyList('vc-main\nvc-extra-1, vc-extra-2\nvc-extra-1'),
    );
    await appSettings.setKey(kOpenRouter, 'or-main');
    await appSettings.setExtraKeys(kOpenRouter, ['or-extra-1']);
    appSettings.setTranslateEngine('vercel');

    expect(appSettings.allKeysFor(kVercel), ['vc-main', 'vc-extra-1', 'vc-extra-2']);
    expect(appSettings.translationSlots().map((s) => s.apiKey).toList(), [
      'vc-main',
      'vc-extra-1',
      'vc-extra-2',
    ]);

    appSettings.setAiOption('aiParallelProviders', true);
    expect(appSettings.translationSlots().map((s) => '${s.provider.id}:${s.apiKey}').toList(), [
      'vercel:vc-main',
      'openrouter:or-main',
      'vercel:vc-extra-1',
      'openrouter:or-extra-1',
      'vercel:vc-extra-2',
    ]);
    expect(appSettings.useCloud, isTrue);

    final created = Translator.create(force: true) as OpenRouterTranslator;
    await created.dispose();
    expect(VideoPipeline.extraction.capacity, 1);
    expect(VideoPipeline.recognizers.capacity, 2);
    expect(VideoPipeline.translation.capacity, 8);
  });

  test('priority settings persist and set the first provider in fallback mode', () async {
    await appSettings.load();
    await appSettings.setKey(kVercel, 'vc-main');
    await appSettings.setKey(kOpenRouter, 'or-main');
    await appSettings.setExtraKeys(kOpenRouter, ['or-priority']);
    appSettings.setTranslateEngine(kVercel.id);
    appSettings.setAiOption('aiFallback', true);
    appSettings.setPreferredAiProvider(kOpenRouter);
    appSettings.setPreferredAiKey(kOpenRouter, 'or-priority');

    final reloaded = AppSettings();
    await reloaded.load();
    expect(reloaded.aiProvider, kVercel);
    expect(reloaded.translationPrimaryProvider, kOpenRouter);
    expect(reloaded.preferredAiKeyFor(kOpenRouter), 'or-priority');
    expect(reloaded.resolveSummaryTarget(providerOverride: kOpenRouter)?.apiKey, 'or-priority');
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('preferredAiKey.openrouter'), isNot('or-priority'));

    reloaded.setAiOption('aiFallback', false);
    expect(reloaded.translationPrimaryProvider, kVercel);
    reloaded.setAiOption('aiFallback', true);
    reloaded.setAiKeyEnabled('or-main', false);
    reloaded.setAiKeyEnabled('or-priority', false);
    expect(reloaded.translationPrimaryProvider, kVercel);
    expect(reloaded.preferredAiKeyFor(kOpenRouter), isNull);
    expect(
      reloaded.preferredAiKeyFor(kOpenRouter, includeDisabled: true),
      'or-priority',
    );
  });

  test('parallel requests prefer the chosen provider and key and use available alternatives', () async {
    await appSettings.load();
    await appSettings.setKey(kVercel, 'vc-main');
    await appSettings.setKey(kOpenRouter, 'or-main');
    await appSettings.setExtraKeys(kOpenRouter, ['or-priority']);
    appSettings.setTranslateEngine(kVercel.id);
    appSettings.setAiOption('aiParallelProviders', true);
    appSettings.setPreferredAiProvider(kOpenRouter);
    appSettings.setPreferredAiKey(kOpenRouter, 'or-priority');

    final calls = <String>[];
    final firstStarted = Completer<void>();
    final finishFirst = Completer<void>();
    var rejectPreferred = false;
    final client = MockClient((req) async {
      final key = req.headers['Authorization']!;
      calls.add(key);
      if (calls.length == 1) {
        firstStarted.complete();
        await finishFirst.future;
      } else if (rejectPreferred && key == 'Bearer or-priority') {
        return http.Response(
          jsonEncode({'error': {'message': 'Rate limit exceeded'}}),
          429,
          headers: {'retry-after': '60'},
        );
      }
      return http.Response(
        jsonEncode({
          'choices': [
            {'message': {'content': '{"1":"Da dich"}'}},
          ],
        }),
        200,
      );
    });
    addTearDown(client.close);
    final translator = Translator.create(force: true, client: client);
    addTearDown(translator.dispose);
    final first = translator.translateBatch(['First'], 'en');
    try {
      await firstStarted.future.timeout(const Duration(seconds: 2));
      expect(calls, ['Bearer or-priority']);
      expect(await translator.translateBatch(['While busy'], 'en'), ['Da dich']);
      expect(calls.last, 'Bearer or-main');
    } finally {
      finishFirst.complete();
      await first;
    }

    rejectPreferred = true;
    expect(await translator.translateBatch(['Rate limited'], 'en'), ['Da dich']);
    expect(calls.skip(2), ['Bearer or-priority', 'Bearer or-main']);
    appSettings.setAiKeyEnabled('or-main', false);
    expect(await translator.translateBatch(['Use other provider'], 'en'), ['Da dich']);
    expect(calls.last, 'Bearer vc-main');
  });

  test('OpenRouterTranslator distributes batches across multi-key parallel providers', () async {
    final seenAuths = <String>[];
    final seenHosts = <String>[];
    final client = MockClient((req) async {
      seenAuths.add(req.headers['Authorization'] ?? '');
      seenHosts.add(req.url.host);
      final body = jsonDecode(req.body) as Map<String, dynamic>;
      final messages = body['messages'] as List;
      final userText = (messages.last as Map)['content'] as String;
      final decodedUser =
          jsonDecode(userText.substring(userText.lastIndexOf('{"lines"')))
              as Map<String, dynamic>;
      final linesMap = decodedUser['lines'] as Map<String, dynamic>;
      final out = {
        for (final k in linesMap.keys) k: 'Dich $k',
      };
      return http.Response(
        jsonEncode({
          'model': body['model'],
          'choices': [
            {
              'message': {'content': jsonEncode(out)},
            },
          ],
        }),
        200,
      );
    });

    final translator = OpenRouterTranslator(
      apiKey: 'vc-1',
      model: kVercel.defaultModel,
      provider: kVercel,
      slots: [
        AiCredentialSlot(
          provider: kVercel,
          model: kVercel.defaultModel,
          apiKey: 'vc-1',
        ),
        AiCredentialSlot(
          provider: kOpenRouter,
          model: kOpenRouter.defaultModel,
          apiKey: 'or-1',
        ),
        AiCredentialSlot(
          provider: kVercel,
          model: kVercel.defaultModel,
          apiKey: 'vc-2',
        ),
      ],
      client: client,
      gatherFor: Duration.zero,
      holdFor: Duration.zero,
      retryDelay: const Duration(milliseconds: 5),
    );
    addTearDown(translator.dispose);

    final f1 = translator.translate('First sentence here', 'en');
    final f2 = translator.translate('Second sentence here', 'en');
    final f3 = translator.translate('Third sentence here', 'en');
    // Wait briefly between calls so separate requests pick round-robin keys.
    expect(await f1, 'Dich 1');
    expect(await f2, 'Dich 1');
    expect(await f3, 'Dich 1');

    // Run 3 separate batch calls to assert round-robin hits all 3 slots across both hosts.
    await translator.translateBatch(['One', 'Two'], 'en');
    await translator.translateBatch(['Three', 'Four'], 'en');
    await translator.translateBatch(['Five', 'Six'], 'en');

    expect(seenAuths.contains('Bearer vc-1'), isTrue);
    expect(seenAuths.contains('Bearer or-1'), isTrue);
    expect(seenAuths.contains('Bearer vc-2'), isTrue);
    expect(seenHosts.toSet(), containsAll(['ai-gateway.vercel.sh', 'openrouter.ai']));
  });

  test('429 and 401 on one key fail over immediately to healthy key without waiting cooldown', () async {
    final calls = <String>[];
    final client = MockClient((req) async {
      final auth = req.headers['Authorization'] ?? '';
      calls.add(auth);
      if (auth == 'Bearer key-429') {
        return http.Response(
          jsonEncode({'error': {'message': 'Rate limit exceeded'}}),
          429,
          headers: {'retry-after': '60'},
        );
      }
      if (auth == 'Bearer key-401') {
        return http.Response(
          jsonEncode({'error': {'message': 'Invalid key'}}),
          401,
        );
      }
      return http.Response(
        jsonEncode({
          'model': 'm',
          'choices': [
            {
              'message': {'content': '{"1":"OK ngay"}'},
            },
          ],
        }),
        200,
      );
    });

    final translator = OpenRouterTranslator(
      apiKey: 'key-429',
      model: kVercel.defaultModel,
      provider: kVercel,
      slots: [
        AiCredentialSlot(provider: kVercel, model: kVercel.defaultModel, apiKey: 'key-429'),
        AiCredentialSlot(provider: kVercel, model: kVercel.defaultModel, apiKey: 'key-401'),
        AiCredentialSlot(provider: kOpenRouter, model: kOpenRouter.defaultModel, apiKey: 'key-ok'),
      ],
      client: client,
      retryDelay: const Duration(milliseconds: 5),
    );
    addTearDown(translator.dispose);

    final sw = Stopwatch()..start();
    final out = await translator.translateBatch(['Hello world'], 'en');
    sw.stop();

    expect(out, ['OK ngay']);
    expect(calls, ['Bearer key-429', 'Bearer key-401', 'Bearer key-ok']);
    expect(sw.elapsedMilliseconds, lessThan(2000));
  });

  test('throws fatal OpenRouterError only when all keys fail authentication', () async {
    final client = MockClient((req) async {
      return http.Response(
        jsonEncode({'error': {'message': 'Unauthorized'}}),
        401,
      );
    });

    final translator = OpenRouterTranslator(
      apiKey: 'bad-1',
      model: kVercel.defaultModel,
      provider: kVercel,
      slots: [
        AiCredentialSlot(provider: kVercel, model: kVercel.defaultModel, apiKey: 'bad-1'),
        AiCredentialSlot(provider: kVercel, model: kVercel.defaultModel, apiKey: 'bad-2'),
      ],
      client: client,
    );
    addTearDown(translator.dispose);

    await expectLater(
      translator.translateBatch(['Test'], 'en'),
      throwsA(
        isA<OpenRouterError>().having((e) => e.account, 'account', isTrue),
      ),
    );
  });

  test('two concurrent video sessions sharing a pool stay completely isolated', () async {
    final client = MockClient((req) async {
      final body = jsonDecode(req.body) as Map<String, dynamic>;
      final userText = ((body['messages'] as List).last as Map)['content'] as String;
      final marker = userText.contains('VIDEO_A') ? 'A' : 'B';
      return http.Response(
        jsonEncode({
          'model': body['model'],
          'choices': [
            {
              'message': {'content': '{"1":"Phim $marker"}'},
            },
          ],
        }),
        200,
      );
    });

    final slots = [
      AiCredentialSlot(provider: kVercel, model: kVercel.defaultModel, apiKey: 'k1'),
      AiCredentialSlot(provider: kVercel, model: kVercel.defaultModel, apiKey: 'k2'),
    ];
    final sessionA = OpenRouterTranslator(
      apiKey: 'k1',
      model: kVercel.defaultModel,
      provider: kVercel,
      slots: slots,
      videoId: 'vid-a',
      client: client,
      gatherFor: Duration.zero,
      holdFor: Duration.zero,
    );
    final sessionB = OpenRouterTranslator(
      apiKey: 'k1',
      model: kVercel.defaultModel,
      provider: kVercel,
      slots: slots,
      videoId: 'vid-b',
      client: client,
      gatherFor: Duration.zero,
      holdFor: Duration.zero,
    );
    addTearDown(() async {
      await sessionA.dispose();
      await sessionB.dispose();
    });

    final results = await Future.wait([
      sessionA.translate('VIDEO_A dialogue', 'en'),
      sessionB.translate('VIDEO_B dialogue', 'en'),
    ]);
    expect(results, ['Phim A', 'Phim B']);
  });
}
