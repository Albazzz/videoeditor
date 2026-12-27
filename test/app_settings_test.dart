import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video/services/ai_work.dart';
import 'package:video/services/app_settings.dart';
import 'package:video/services/openrouter_translator.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'old Vercel Mistral model IDs are repaired for OpenRouter settings',
    () async {
      SharedPreferences.setMockInitialValues({
        'summaryEngine': 'openrouter',
        'summaryModel': 'mistral/mistral-small',
        'aiWorkProfiles':
            '{"tags":{"provider":"openrouter","model":"mistral/mistral-5-flash"}}',
      });
      final settings = AppSettings();
      await settings.load();
      expect(settings.summaryModelFor(kOpenRouter), kDefaultOpenRouterModel);
      expect(settings.summaryModelFor(kVercel), 'mistral/mistral-small');
      expect(
        settings.aiWorkProfile(AiWork.tags)?.model,
        'mistralai/mistral-5-flash',
      );
      expect(
        settings
            .resolveSummaryTarget(
              endpointOverride: 'https://custom.example/v1',
              modelOverride: 'mistral/mistral-small',
            )
            ?.model,
        'mistral/mistral-small',
      );
    },
  );

  test(
    'link destination and parallel subtitles persist independently',
    () async {
      SharedPreferences.setMockInitialValues({});
      final first = AppSettings();
      await first.load();
      expect(first.backgroundLinks, false);
      expect(first.parallelSubtitles, true);
      first.setBackgroundLinks(true);
      first.setParallelSubtitles(false);
      final second = AppSettings();
      await second.load();
      expect(second.backgroundLinks, true);
      expect(second.parallelSubtitles, false);
    },
  );

  test('Mistral Small is the default for both AI sources', () async {
    SharedPreferences.setMockInitialValues({});
    final s = AppSettings();
    await s.load();
    expect(s.modelFor(kOpenRouter), 'mistralai/mistral-small-3.2-24b-instruct');
    expect(s.modelFor(kVercel), 'mistral/mistral-small');
  });

  test('old defaults move to Mistral Small once; own choices stay', () async {
    SharedPreferences.setMockInitialValues({
      'openRouterModel': 'qwen/qwen3.7-flash',
      'vercelModel': 'mistral/mistral-nemo',
    });
    final s = AppSettings();
    await s.load();
    expect(s.modelFor(kOpenRouter), kDefaultOpenRouterModel);
    expect(s.modelFor(kVercel), kVercel.defaultModel);

    // Chosen again afterwards: kept, the move happens only once.
    s.setModel(kVercel, 'mistral/mistral-nemo');
    final again = AppSettings();
    await again.load();
    expect(again.modelFor(kVercel), 'mistral/mistral-nemo');

    SharedPreferences.setMockInitialValues({
      'openRouterModel': 'deepseek/deepseek-v4-flash',
    });
    final own = AppSettings();
    await own.load();
    expect(own.modelFor(kOpenRouter), 'deepseek/deepseek-v4-flash');
  });

  test(
    'custom AI prompt persists and falls back to kDefaultAiPrompt',
    () async {
      SharedPreferences.setMockInitialValues({});
      final s = AppSettings();
      await s.load();
      expect(s.customAiPrompt, '');
      expect(s.aiPrompt, kDefaultAiPrompt);

      s.setAiPrompt('Dịch tự nhiên theo phong cách kiếm hiệp');
      expect(s.customAiPrompt, 'Dịch tự nhiên theo phong cách kiếm hiệp');
      expect(s.aiPrompt, 'Dịch tự nhiên theo phong cách kiếm hiệp');

      final loaded = AppSettings();
      await loaded.load();
      expect(loaded.customAiPrompt, 'Dịch tự nhiên theo phong cách kiếm hiệp');
      expect(loaded.aiPrompt, 'Dịch tự nhiên theo phong cách kiếm hiệp');

      loaded.resetAiPrompt();
      expect(loaded.customAiPrompt, '');
      expect(loaded.aiPrompt, kDefaultAiPrompt);

      final resetLoaded = AppSettings();
      await resetLoaded.load();
      expect(resetLoaded.customAiPrompt, '');
      expect(resetLoaded.aiPrompt, kDefaultAiPrompt);
    },
  );

  test(
    'retired summary models inherit the OpenRouter translation model',
    () async {
      SharedPreferences.setMockInitialValues({});
      final s = AppSettings();
      await s.load();
      expect(s.filmPlanning, isTrue);
      expect(s.contextApproval, isTrue);
      expect(s.modelFor(kVercel), 'mistral/mistral-small');
      expect(s.summaryModelFor(kVercel), 'google/gemini-2.5-flash');
      expect(s.summaryModelFor(kOpenRouter), kDefaultOpenRouterModel);

    s.setSummaryModel('google/gemini-2.5-pro');
    s.setSummaryEngine('openrouter');
    s.setAiOption('contextApproval', false);

      final reloaded = AppSettings();
      await reloaded.load();
      expect(reloaded.summaryModel, 'google/gemini-2.5-pro');
      expect(reloaded.summaryEngine, 'openrouter');
      expect(reloaded.contextApproval, isFalse);
      expect(reloaded.summaryModelFor(kOpenRouter), kDefaultOpenRouterModel);

      reloaded.setSummaryModel(AppSettings.kSameSummaryModel);
      expect(reloaded.summaryModelFor(kVercel), 'mistral/mistral-small');
    },
  );

  test('AI work settings reload independently and can inherit again', () async {
    SharedPreferences.setMockInitialValues({});
    final settings = AppSettings();
    await settings.load();
    await settings.setAiWorkProfile(
      AiWork.tags,
      const AiWorkProfile(
        provider: 'openrouter',
        model: 'mistralai/mistral-5-flash',
        fallbackProvider: 'vercel',
        fallbackModel: 'mistral/mistral-5-nano',
        requestsPerMinute: 5,
        prompt: 'Giữ tên riêng.',
      ),
    );
    final reopened = AppSettings();
    await reopened.load();
    expect(
      reopened.aiWorkProfile(AiWork.tags)?.fallbackModel,
      'mistral/mistral-5-nano',
    );
    expect(reopened.aiWorkProfile(AiWork.tags)?.requestsPerMinute, 5);
    expect(reopened.aiWorkProfile(AiWork.tags)?.prompt, 'Giữ tên riêng.');
    expect(reopened.aiWorkProfile(AiWork.page), isNull);
    await reopened.setAiWorkProfile(AiWork.tags, null);
    await settings.load();
    expect(settings.aiWorkProfile(AiWork.tags), isNull);
  });

  test(
    'independent custom summary endpoint, key, model, and prompt work even on device translation',
    () async {
      SharedPreferences.setMockInitialValues({});
      final s = AppSettings();
      await s.load();
      expect(s.translateEngine, 'device');
      expect(s.summaryPrompt, kDefaultSummaryPrompt);

      s.setSummaryEngine(kCustomSummaryEngine);
      s.setSummaryEndpoint('https://api.deepseek.com/v1');
      await s.setSummaryKey('sk-custom-summary');
      s.setSummaryModel('deepseek-chat');
      s.setSummaryPrompt('Chỉ tóm tắt cốt truyện chính bằng 3 gạch đầu dòng.');

      final target = s.resolveSummaryTarget();
      expect(target, isNotNull);
      expect(target!.isCustom, isTrue);
      expect(target.endpoint, 'https://api.deepseek.com/v1/chat/completions');
      expect(target.apiKey, 'sk-custom-summary');
      expect(target.model, 'deepseek-chat');
      expect(
        target.prompt,
        'Chỉ tóm tắt cốt truyện chính bằng 3 gạch đầu dòng.',
      );
      expect(target.configured, isTrue);

      final reloaded = AppSettings();
      await reloaded.load();
      expect(reloaded.summaryEngine, kCustomSummaryEngine);
      expect(reloaded.summaryEndpoint, 'https://api.deepseek.com/v1');
      expect(reloaded.summaryModel, 'deepseek-chat');
      expect(
        reloaded.summaryPrompt,
        'Chỉ tóm tắt cốt truyện chính bằng 3 gạch đầu dòng.',
      );

      reloaded.resetSummaryPrompt();
      expect(reloaded.customSummaryPrompt, '');
      expect(reloaded.summaryPrompt, kDefaultSummaryPrompt);
    },
  );
}
