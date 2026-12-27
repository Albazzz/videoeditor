import 'dart:io';
import 'dart:async';

import 'package:google_mlkit_translation/google_mlkit_translation.dart';
import 'package:http/http.dart' as http;

import 'ai_work.dart';
import 'app_log.dart';
import 'app_settings.dart';
import 'crash_trail.dart';
import 'openrouter_translator.dart';
import 'video_pipeline.dart';

enum TranslationState {
  ready,
  gathering,
  sending,
  cooldown,
  downloading,
  unavailable,
  disabled,
}

class TranslatorStatus {
  const TranslatorStatus(
    this.state, {
    this.queued = 0,
    this.inFlight = 0,
    this.linesInFlight = 0,
    this.done = 0,
    this.failed = 0,
    this.blocked = 0,
    this.cooldownUntil,
    this.note = '',
  });
  final TranslationState state;
  final int queued, inFlight, linesInFlight, done, failed, blocked;
  final DateTime? cooldownUntil;
  final String note;

  String get description {
    final seconds =
        ((cooldownUntil?.difference(DateTime.now()).inMilliseconds ?? 0) / 1000)
            .ceil()
            .clamp(0, 86400);
    return switch (state) {
      TranslationState.gathering => 'Đang gom $queued câu',
      TranslationState.sending =>
        'Đang dịch $linesInFlight câu ($inFlight lượt gửi)',
      TranslationState.cooldown =>
        'Chờ $note $seconds giây do giới hạn tần suất',
      TranslationState.downloading => 'Đang tải gói dịch',
      TranslationState.unavailable => note,
      TranslationState.disabled => 'Tắt dịch, hiện câu gốc',
      TranslationState.ready => 'Bộ dịch sẵn sàng',
    };
  }
}

/// Turns recognised speech into Vietnamese. Kept behind an interface so the
/// offline engine can be swapped for a cloud one later.
abstract class Translator {
  TranslatorStatus get status;

  /// [lang] is the spoken language code ('ja', 'zh', 'yue', 'ko', 'en').
  Future<String> translate(String text, String lang);

  /// Downloads whatever [lang] needs before the first translation.
  Future<void> prepare(String lang);

  Future<void> dispose();

  /// How long one line may take before it is shown untranslated.
  Duration get timeout;

  /// Translates many lines, e.g. a whole subtitle file. A null entry is a
  /// line that could not be translated.
  Future<List<String?>> translateBatch(
    List<String> lines,
    String lang, {
    void Function(int done)? onProgress,
  });

  /// The translator chosen in Settings. [force] ignores the "translate"
  /// switch, for when the user asked for a translation there and then.
  static Translator create({
    bool force = false,
    String videoId = '',
    String additionalInstruction = '',
    String filmContext = '',
    List<(String, String)> contextBefore = const [],
    bool forPage = false,
    AiWork work = AiWork.subtitles,
    http.Client? client,
  }) {
    if (!force && !appSettings.translate) return PassthroughTranslator();
    final pageWork = forPage || work == AiWork.page;
    final selectedWork = pageWork ? AiWork.page : work;
    final profile =
        appSettings.aiWorkProfile(selectedWork) ??
        (pageWork && appSettings.pageTranslateEngine != 'same'
            ? null
            : appSettings.aiWorkProfile(AiWork.subtitles));
    OpenRouterTranslator? reviewAssistant() => !pageWork && appSettings.aiReview
        ? createWorkClient(AiWork.review, videoId: videoId, client: client)
        : null;
    if (profile != null) {
      return _fromProfile(
        profile,
        videoId: videoId,
        forPage: pageWork,
        filmContext: filmContext,
        additionalInstruction: additionalInstruction,
        contextBefore: contextBefore,
        reviewAssistant: reviewAssistant(),
        client: client,
        systemPrompt: appSettings.aiPrompt,
      );
    }
    final pageOverride = forPage && appSettings.pageTranslateEngine != 'same';
    final cloud = pageOverride
        ? appSettings.pageAiProvider
        : appSettings.translationPrimaryProvider;
    final slots = pageOverride
        ? cloud == null
              ? const <AiCredentialSlot>[]
              : appSettings.credentialSlotsFor(cloud)
        : appSettings.translationSlots();
    if (pageOverride && cloud != null && slots.isEmpty) {
      throw OpenRouterError('Chưa có key ${cloud.name} để dịch trang.');
    }
    if (cloud != null && slots.isNotEmpty) {
      if (!forPage) VideoPipeline.configureTranslationConcurrency(slots.length);
      final primary = slots.first;
      final other = cloud == kVercel ? kOpenRouter : kVercel;
      final otherKeys = appSettings.allKeysFor(other);
      final sumTarget = appSettings.resolveSummaryTarget();
      return OpenRouterTranslator(
        filmContext: filmContext,
        keyEnabled: appSettings.isAiKeyEnabled,
        slotPriority: pageOverride
            ? appSettings.aiKeyPriority
            : appSettings.aiTranslationPriority,
        client: client,
        review: !forPage && appSettings.aiReview,
        reviewAssistant: reviewAssistant(),
        summaryModel: sumTarget?.model,
        summaryProvider: sumTarget?.provider,
        summaryApiKey: sumTarget?.apiKey,
        summaryEndpoint: sumTarget?.isCustom == true ? sumTarget?.endpoint : null,
        summaryPrompt: appSettings.summaryPrompt,
        fallback:
            !appSettings.aiParallelProviders &&
                appSettings.aiFallback &&
                !forPage &&
                otherKeys.isNotEmpty
            ? OpenRouterTranslator(
                provider: other,
                keyEnabled: appSettings.isAiKeyEnabled,
                slotPriority: appSettings.aiKeyPriority,
                client: client,
                filmContext: filmContext,
                model: appSettings.modelFor(other),
                apiKey: otherKeys.first,
                slots: appSettings.credentialSlotsFor(
                  other,
                  includeDisabled: true,
                ),
                videoId: videoId,
                contextBefore: contextBefore,
                additionalInstruction: additionalInstruction,
                systemPrompt: appSettings.aiPrompt,
              )
            : null,
        provider: primary.provider,
        apiKey: primary.apiKey,
        model: primary.model,
        slots: pageOverride
            ? appSettings.credentialSlotsFor(cloud, includeDisabled: true)
            : appSettings.translationSlots(includeDisabled: true),
        videoId: videoId,
        additionalInstruction: additionalInstruction,
        contextBefore: contextBefore,
        forPage: forPage,
        systemPrompt: appSettings.aiPrompt,
      );
    }
    return TranslatorPacks.supported
        ? MlKitTranslator()
        : PassthroughTranslator();
  }

  /// Creates an [OpenRouterTranslator] specifically for film summarization
  /// using the active summary source/model/key/endpoint/prompt (works even when
  /// subtitle translation uses on-device ML Kit). Returns null if unconfigured.
  static OpenRouterTranslator? createSummarizer({
    String videoId = '',
    String filmContext = '',
    String? modelOverride,
    AiProvider? providerOverride,
    String? apiKeyOverride,
    String? endpointOverride,
    String? promptOverride,
    AiWork work = AiWork.summary,
    http.Client? client,
  }) {
    final profile =
        modelOverride == null &&
            providerOverride == null &&
            apiKeyOverride == null &&
            endpointOverride == null
        ? appSettings.aiWorkProfile(work) ??
              appSettings.aiWorkProfile(AiWork.summary)
        : null;
    final title =
        work == AiWork.summary &&
            appSettings.aiWorkProfile(AiWork.title) != null
        ? createWorkClient(AiWork.title, videoId: videoId, client: client)
        : null;
    final tags =
        work == AiWork.summary && appSettings.aiWorkProfile(AiWork.tags) != null
        ? createWorkClient(AiWork.tags, videoId: videoId, client: client)
        : null;
    if (profile != null) {
      return _fromProfile(
        profile,
        videoId: videoId,
        filmContext: filmContext,
        summaryPrompt: promptOverride ?? appSettings.summaryPrompt,
        customTagPrompt: work == AiWork.tags && appSettings.aiWorkProfile(work) != null,
        titleAssistant: title,
        tagAssistant: tags,
        client: client,
      );
    }
    final target = appSettings.resolveSummaryTarget(
      modelOverride: modelOverride,
      providerOverride: providerOverride,
      apiKeyOverride: apiKeyOverride,
      endpointOverride: endpointOverride,
      promptOverride: promptOverride,
    );
    if (target == null || !target.configured) {
      unawaited(title?.dispose());
      unawaited(tags?.dispose());
      return null;
    }
    final baseProv = target.provider ?? kOpenRouter;
    final customEndpoint =
        target.isCustom || (endpointOverride?.trim().isNotEmpty ?? false);
    final summarySlots = (!customEndpoint && target.provider != null)
        ? [
            AiCredentialSlot(
              provider: baseProv,
              model: target.model,
              apiKey: target.apiKey,
            ),
            for (final k in appSettings.allKeysFor(baseProv))
              if (k != target.apiKey && apiKeyOverride == null)
                AiCredentialSlot(
                  provider: baseProv,
                  model: target.model,
                  apiKey: k,
                ),
          ]
        : null;
    return OpenRouterTranslator(
      keyEnabled: appSettings.isAiKeyEnabled,
      slotPriority: appSettings.aiKeyPriority,
      provider: baseProv,
      apiKey: target.apiKey,
      model: target.model,
      slots: summarySlots,
      videoId: videoId,
      filmContext: filmContext,
      summaryModel: target.model,
      summaryProvider: target.provider,
      summaryApiKey: target.apiKey,
      summaryEndpoint: customEndpoint ? target.endpoint : null,
      summaryPrompt: target.prompt,
      titleAssistant: title,
      tagAssistant: tags,
      client: client,
      tagFallbackModel: !customEndpoint && baseProv == kOpenRouter
          ? appSettings.modelFor(kOpenRouter)
          : null,
    );
  }

  static OpenRouterTranslator? createWorkClient(
    AiWork work, {
    String videoId = '',
    AiWorkProfile? profile,
    http.Client? client,
  }) {
    final selected = profile ?? appSettings.aiWorkProfile(work);
    if (selected == null) return null;
    return _fromProfile(
      selected,
      videoId: videoId,
      client: client,
      forPage: work == AiWork.page,
      customTagPrompt: work == AiWork.tags,
    );
  }

  static OpenRouterTranslator _fromProfile(
    AiWorkProfile profile, {
    String videoId = '',
    bool forPage = false,
    String filmContext = '',
    String additionalInstruction = '',
    List<(String, String)> contextBefore = const [],
    String? systemPrompt,
    String? summaryPrompt,
    bool customTagPrompt = false,
    OpenRouterTranslator? reviewAssistant,
    OpenRouterTranslator? titleAssistant,
    OpenRouterTranslator? tagAssistant,
    http.Client? client,
  }) {
    List<AiCredentialSlot> slotsFor(String id, String model) {
      final provider = aiProviderById(id);
      if (provider == null || model.trim().isEmpty) return const [];
      return appSettings.credentialSlotsFor(
        provider,
        model: model,
        requestsPerMinute: profile.requestsPerMinute,
      );
    }

    final slots = slotsFor(profile.provider, profile.model);
    final backup = slotsFor(profile.fallbackProvider, profile.fallbackModel);
    final missingKeys = slots.isEmpty && backup.isEmpty;
    final prompt = profile.prompt.isEmpty ? null : profile.prompt;
    OpenRouterTranslator build(
      List<AiCredentialSlot> available, {
      bool main = false,
    }) {
      final first =
          available.firstOrNull ??
          AiCredentialSlot(
            provider: aiProviderById(profile.provider) ?? kOpenRouter,
            model: profile.model,
            apiKey: '',
          );
      return OpenRouterTranslator(
        apiKey: first.apiKey,
        configurationError: missingKeys
            ? 'Chưa có key đang bật cho ${first.provider.name} · ${first.model}'
            : null,
        model: first.model,
        provider: first.provider,
        slots: available,
        client: client,
        videoId: videoId,
        forPage: forPage,
        filmContext: filmContext,
        additionalInstruction: additionalInstruction,
        contextBefore: contextBefore,
        keyEnabled: appSettings.isAiKeyEnabled,
        slotPriority: appSettings.aiKeyPriority,
        systemPrompt: prompt ?? systemPrompt,
        summaryPrompt: prompt ?? summaryPrompt,
        tagInstructions: customTagPrompt ? prompt : null,
        titleAssistant: main ? titleAssistant : null,
        tagAssistant: main ? tagAssistant : null,
        reviewAssistant: main ? reviewAssistant : null,
        review:
            main && !forPage && systemPrompt != null && appSettings.aiReview,
        useConfiguredFallback: main && slots.isNotEmpty && backup.isNotEmpty,
        fallback: main && slots.isNotEmpty && backup.isNotEmpty
            ? build(backup)
            : null,
      );
    }

    return build(slots.isEmpty ? backup : slots, main: true);
  }

  /// Whether anything can translate on this device.
  static bool get available => availableFor(AiWork.subtitles);

  static bool availableFor(AiWork work) =>
      appSettings.hasAiWorkKeys(work) || TranslatorPacks.supported;

  /// Short description for screens.
  static String get label => labelFor(AiWork.subtitles);

  static String labelFor(AiWork work) {
    final profile = appSettings.aiWorkProfile(work) ??
        appSettings.aiWorkProfile(AiWork.subtitles);
    if (profile != null) {
      final provider = aiProviderById(profile.provider);
      if (provider != null && appSettings.allKeysFor(provider).isNotEmpty) {
        return '${provider.name} · ${profile.model}';
      }
      final backup = aiProviderById(profile.fallbackProvider);
      if (backup != null && appSettings.allKeysFor(backup).isNotEmpty) {
        return '${backup.name} · ${profile.fallbackModel}';
      }
      return '${provider?.name ?? profile.provider} · ${profile.model} · thiếu key';
    }
    final provider = appSettings.translationPrimaryProvider;
    return provider != null && appSettings.useCloud
        ? '${provider.name} · ${appSettings.modelFor(provider)}'
        : 'trên máy (Google ML Kit)';
  }
}

/// Translates [lines] one by one, a few at a time; a failed line is null.
Future<List<String?>> _oneByOne(
  Translator t,
  List<String> lines,
  String lang,
  void Function(int done)? onProgress,
) async {
  final out = List<String?>.filled(lines.length, null);
  var done = 0;
  const parallel = 4;
  for (var i = 0; i < lines.length; i += parallel) {
    final end = i + parallel < lines.length ? i + parallel : lines.length;
    await Future.wait([
      for (var j = i; j < end; j++)
        t
            .translate(lines[j], lang)
            .then((v) => out[j] = v, onError: (_) => null)
            .whenComplete(() => onProgress?.call(++done)),
    ]);
  }
  return out;
}

/// Used where no offline engine exists (desktop development builds).
class PassthroughTranslator implements Translator {
  @override
  TranslatorStatus get status =>
      const TranslatorStatus(TranslationState.disabled);
  @override
  Future<String> translate(String text, String lang) async => text;

  @override
  Future<void> prepare(String lang) async {}

  @override
  Future<void> dispose() async {}

  @override
  Duration get timeout => const Duration(seconds: 10);

  @override
  Future<List<String?>> translateBatch(
    List<String> lines,
    String lang, {
    void Function(int done)? onProgress,
  }) async {
    onProgress?.call(lines.length);
    return lines;
  }
}

/// Google ML Kit on-device translation (offline after a ~30 MB download per
/// language).
class MlKitTranslator implements Translator {
  final _queue =
      <
        ({
          String text,
          TranslateLanguage lang,
          double? start,
          Completer<String> result,
        })
      >[];
  final _running = <Future<void>>{};
  double position = 0;
  bool _closed = false;
  final _loading = <TranslateLanguage, Future<void>>{};
  int _active = 0, _done = 0, _failed = 0;
  @override
  TranslatorStatus get status => TranslatorStatus(
    _loading.isNotEmpty
        ? TranslationState.downloading
        : _active > 0
        ? TranslationState.sending
        : TranslationState.ready,
    queued: _queue.length,
    inFlight: _active,
    linesInFlight: _active,
    done: _done,
    failed: _failed,
  );
  final _manager = OnDeviceTranslatorModelManager();
  final _translators = <TranslateLanguage, OnDeviceTranslator>{};
  final _prepared = <TranslateLanguage>{};

  /// Any language ML Kit knows, by code; Vietnamese needs no translation.
  static TranslateLanguage? _language(String lang) {
    final code = lang == 'yue' ? 'zh' : lang;
    if (code == 'vi') return null;
    for (final l in TranslateLanguage.values) {
      if (l.bcpCode == code) return l;
    }
    return null;
  }

  Future<void> _ensure(TranslateLanguage language) =>
      _prepared.contains(language)
      ? Future.value()
      : _loading.putIfAbsent(
          language,
          () => _download(language).whenComplete(() {
            _loading.remove(language);
          }),
        );

  Future<void> _download(TranslateLanguage language) async {
    if (_prepared.contains(language)) return;
    for (final l in [language, TranslateLanguage.vietnamese]) {
      final have = await CrashTrail.guard(
        'Kiểm tra bộ dịch (Google ML Kit)',
        () => _manager.isModelDownloaded(l.bcpCode),
      );
      if (!have) {
        final ok = await CrashTrail.guard(
          'Tải gói dịch ${l.bcpCode} (Google ML Kit)',
          () => _manager.downloadModel(l.bcpCode, isWifiRequired: false),
        );
        if (!ok) throw StateError('Không tải được gói dịch ${l.bcpCode}');
        AppLog.i('dịch', 'Tải gói ${l.bcpCode}: ${ok ? 'xong' : 'thất bại'}');
      }
    }
    _prepared.add(language);
  }

  @override
  Future<void> prepare(String lang) async {
    final language = _language(lang);
    if (language != null) await _ensure(language);
  }

  @override
  Future<String> translate(String text, String lang, {double? start}) {
    if (_closed) return Future.error(const TranslationCancelled());
    final language = _language(lang);
    if (language == null) return Future.value(text);
    final result = Completer<String>();
    _queue.add((text: text, lang: language, start: start, result: result));
    _dispatch();
    return result.future;
  }

  void _dispatch() {
    while (!_closed && _running.length < 4 && _queue.isNotEmpty) {
      final near = _queue.indexWhere(
        (j) =>
            j.start != null &&
            j.start! >= position - 2 &&
            j.start! < position + 20,
      );
      final job = _queue.removeAt(near < 0 ? 0 : near);
      final work = _translateLine(job.text, job.lang).then<void>(
        job.result.complete,
        onError: (Object error) => job.result.completeError(error),
      );
      _running.add(work);
      work.whenComplete(() {
        _running.remove(work);
        _dispatch();
      });
    }
  }

  Future<String> _translateLine(String text, TranslateLanguage language) async {
    await _ensure(language);
    if (_closed) throw const TranslationCancelled();
    final translator = _translators.putIfAbsent(
      language,
      () => OnDeviceTranslator(
        sourceLanguage: language,
        targetLanguage: TranslateLanguage.vietnamese,
      ),
    );
    _active++;
    try {
      final result = await CrashTrail.guard(
        'Dịch câu (Google ML Kit)',
        () => translator.translateText(text).timeout(timeout),
      );
      _done++;
      return result;
    } catch (_) {
      _failed++;
      rethrow;
    } finally {
      _active--;
    }
  }

  @override
  Duration get timeout => const Duration(seconds: 10);

  @override
  Future<List<String?>> translateBatch(
    List<String> lines,
    String lang, {
    void Function(int done)? onProgress,
  }) async {
    final language = _language(lang);
    if (language != null) await _ensure(language);
    return _oneByOne(this, lines, lang, onProgress);
  }

  @override
  Future<void> dispose() async {
    _closed = true;
    for (final job in _queue) {
      job.result.completeError(const TranslationCancelled());
    }
    _queue.clear();
    await Future.wait(_running.toList());
    for (final t in _translators.values) {
      await t.close();
    }
    _translators.clear();
  }
}

/// The on-device translation packs, for the downloads screen.
class TranslatorPacks {
  /// Pack code -> name. Vietnamese is always needed as the target.
  static const languages = {
    'vi': 'Tiếng Việt (luôn cần)',
    'ja': 'Tiếng Nhật',
    'zh': 'Tiếng Trung',
    'ko': 'Tiếng Hàn',
    'en': 'Tiếng Anh',
  };

  static bool get supported => Platform.isIOS || Platform.isAndroid;

  /// Pack needed for a spoken language picked in Settings.
  static String codeFor(String lang) => lang == 'yue' ? 'zh' : lang;

  static final _manager = OnDeviceTranslatorModelManager();

  static Future<bool> isDownloaded(String code) => CrashTrail.guard(
    'Kiểm tra bộ dịch (Google ML Kit)',
    () => _manager.isModelDownloaded(code),
  );

  static Future<void> download(String code) async {
    final ok = await CrashTrail.guard(
      'Tải bộ dịch (Google ML Kit)',
      () => _manager.downloadModel(code, isWifiRequired: false),
    );
    if (!ok) throw StateError('Không tải được gói ${languages[code] ?? code}');
  }

  static Future<void> delete(String code) =>
      CrashTrail.guard('Xoá bộ dịch (Google ML Kit)', () async {
        await _manager.deleteModel(code);
      });
}
