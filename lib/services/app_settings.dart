import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'key_store.dart';
import 'openrouter_translator.dart';

export 'key_store.dart' show KeySlot;

const kLanguages = {
  'ja': 'Tiếng Nhật',
  'zh': 'Tiếng Trung',
  'yue': 'Tiếng Quảng Đông',
  'ko': 'Tiếng Hàn',
  'en': 'Tiếng Anh',
  'auto': 'Tự nhận diện',
};

const kDefaultSubLift = 0.07;

/// Resolved target service, model, key, endpoint, and prompt for film
/// summarization, independent of the active translation engine.
class AiSummaryTarget {
  const AiSummaryTarget({
    required this.engineId,
    required this.sourceLabel,
    required this.model,
    required this.apiKey,
    required this.endpoint,
    required this.prompt,
    this.provider,
  });

  final String engineId;
  final String sourceLabel;
  final String model;
  final String apiKey;
  final String endpoint;
  final String prompt;
  final AiProvider? provider;

  bool get isCustom => engineId == kCustomSummaryEngine;
  bool get configured =>
      model.trim().isNotEmpty &&
      apiKey.trim().isNotEmpty &&
      (provider != null || endpoint.trim().isNotEmpty);
}

/// How readily speech is picked out of a film's sound.
enum ListenSensitivity {
  normal(0.5, 'Thường', 'Ít câu rác, có thể sót lời lẫn trong nhạc'),
  high(0.4, 'Cao', 'Nghe được lời lẫn nhạc nền; nên dùng'),
  max(0.3, 'Rất cao', 'Sót ít nhất, đôi khi có câu rác');

  const ListenSensitivity(this.threshold, this.label, this.note);
  final double threshold;
  final String label, note;
}

/// User preferences that are not secret.
class AppSettings extends ChangeNotifier {
  SharedPreferences? _prefs;

  /// Language spoken in the videos.
  String language = 'auto';

  /// Show the original line above the Vietnamese one.
  bool showSource = false;

  /// Block adverts and pop-ups in the in-app browser.
  bool adBlock = true;
  bool backgroundLinks = false;

  /// Automatically resume unfinished subtitles when the app launches.
  bool autoCarryOn = true;
  bool parallelSubtitles = true;
  bool nativeProgress = true;
  bool bottomNotifications = false;

  /// Applies to subtitles started after the change.
  ListenSensitivity listenSensitivity = ListenSensitivity.high;

  /// Translate recognised speech into Vietnamese. Off shows the
  /// original language.
  bool translate = true;

  /// 'device' (Google ML Kit, offline) or 'openrouter' (a language model,
  /// with the user's own key).
  String translateEngine = 'device';
  String openRouterModel = kDefaultOpenRouterModel;

  /// Kept in the Keychain, not with the other settings.
  String openRouterKey = '';
  List<String> openRouterExtraKeys = const [];

  String vercelModel = kVercel.defaultModel;
  String vercelKey = '';
  List<String> vercelExtraKeys = const [];

  /// Custom prompt for AI translation. Empty uses [kDefaultAiPrompt].
  String customAiPrompt = '';
  bool aiFallback = false,
      aiParallelProviders = false,
      aiReview = false,
      filmPlanning = true,
      contextApproval = true;
  static const kSameSummaryModel = '__same__';
  String summaryEngine = '';
  String summaryModel = kDefaultSummaryModel;
  String summaryEndpoint = '';
  String summaryKey = '';
  String customSummaryPrompt = '';

  void setAiOption(String key, bool value) {
    switch (key) {
      case 'aiFallback':
        aiFallback = value;
      case 'aiParallelProviders':
        aiParallelProviders = value;
      case 'aiReview':
        aiReview = value;
      case 'filmPlanning':
        filmPlanning = value;
      case 'contextApproval':
        contextApproval = value;
      default:
        throw ArgumentError(key);
    }
    _prefs?.setBool(key, value);
    notifyListeners();
  }

  /// Active system prompt for film context summarization.
  String get summaryPrompt => customSummaryPrompt.trim().isNotEmpty
      ? customSummaryPrompt
      : kDefaultSummaryPrompt;

  AiProvider? summaryProviderFor([AiProvider? translateProvider]) {
    if (summaryEngine == kCustomSummaryEngine) return null;
    final p = aiProviderById(summaryEngine);
    if (p != null) return p;
    if (translateProvider != null) return translateProvider;
    if (allKeysFor(kOpenRouter).isNotEmpty) return kOpenRouter;
    if (allKeysFor(kVercel).isNotEmpty) return kVercel;
    return null;
  }

  String summaryModelFor([AiProvider? translateProvider]) {
    if (summaryModel == kSameSummaryModel || summaryModel.trim().isEmpty) {
      final p = translateProvider ?? summaryProviderFor(aiProvider);
      return p == null ? kDefaultSummaryModel : modelFor(p);
    }
    return summaryModel.trim();
  }

  /// Resolves the model, provider/endpoint, key, and prompt to use for film
  /// summarization, honoring independent source/model choices even when
  /// subtitle translation runs on-device or uses another provider.
  AiSummaryTarget? resolveSummaryTarget({
    String? modelOverride,
    AiProvider? providerOverride,
    String? apiKeyOverride,
    String? endpointOverride,
    String? promptOverride,
  }) {
    final chosenModel = (modelOverride ?? '').trim();
    final prompt = (promptOverride != null && promptOverride.trim().isNotEmpty)
        ? promptOverride.trim()
        : summaryPrompt;
    final cleanEndpoint = (endpointOverride ?? '').trim();

    if (cleanEndpoint.isNotEmpty ||
        (providerOverride == null && summaryEngine == kCustomSummaryEngine)) {
      final endpoint = normalizeChatCompletionsEndpoint(
        cleanEndpoint.isNotEmpty ? cleanEndpoint : summaryEndpoint,
      );
      final key = (apiKeyOverride ?? summaryKey).trim();
      final model = chosenModel.isNotEmpty
          ? chosenModel
          : summaryModelFor(aiProvider);
      return AiSummaryTarget(
        engineId: kCustomSummaryEngine,
        sourceLabel: 'Nguồn riêng',
        model: model,
        apiKey: key,
        endpoint: endpoint,
        prompt: prompt,
      );
    }

    final prov = providerOverride ?? summaryProviderFor(aiProvider);
    if (prov == null) return null;
    final key = (apiKeyOverride != null && apiKeyOverride.trim().isNotEmpty)
        ? apiKeyOverride.trim()
        : (allKeysFor(prov).firstOrNull ?? '');
    final model = chosenModel.isNotEmpty ? chosenModel : summaryModelFor(prov);
    return AiSummaryTarget(
      engineId: prov.id,
      sourceLabel: prov.name,
      model: model,
      apiKey: key,
      endpoint: prov.endpoint,
      prompt: prompt,
      provider: prov,
    );
  }

  void setSummaryEngine(String value) {
    summaryEngine = value;
    _prefs?.setString('summaryEngine', value);
    notifyListeners();
  }

  void setSummaryModel(String value) {
    final trimmed = value.trim();
    summaryModel = trimmed.isEmpty ? kDefaultSummaryModel : trimmed;
    _prefs?.setString('summaryModel', summaryModel);
    notifyListeners();
  }

  void setSummaryEndpoint(String value) {
    summaryEndpoint = value.trim();
    _prefs?.setString('summaryEndpoint', summaryEndpoint);
    notifyListeners();
  }

  Future<void> setSummaryKey(String value) async {
    summaryKey = value.trim();
    try {
      await _secure.write(key: 'summary_key', value: summaryKey);
    } catch (_) {}
    notifyListeners();
  }

  void setSummaryPrompt(String value) {
    final trimmed = value.trim();
    customSummaryPrompt = trimmed == kDefaultSummaryPrompt.trim()
        ? ''
        : value.trimRight();
    if (customSummaryPrompt.isEmpty) {
      _prefs?.remove('customSummaryPrompt');
    } else {
      _prefs?.setString('customSummaryPrompt', customSummaryPrompt);
    }
    notifyListeners();
  }

  void resetSummaryPrompt() {
    customSummaryPrompt = '';
    _prefs?.remove('customSummaryPrompt');
    notifyListeners();
  }

  /// The active AI system prompt, falling back to [kDefaultAiPrompt].
  String get aiPrompt =>
      customAiPrompt.trim().isNotEmpty ? customAiPrompt : kDefaultAiPrompt;

  /// The AI service chosen for translation, or null for the phone's own.
  AiProvider? get aiProvider => aiProviderById(translateEngine);

  String keyFor(AiProvider p) => p == kVercel ? vercelKey : openRouterKey;
  List<String> extraKeysFor(AiProvider p) =>
      p == kVercel ? vercelExtraKeys : openRouterExtraKeys;
  String modelFor(AiProvider p) => p == kVercel ? vercelModel : openRouterModel;

  /// Parses newline- or comma-separated keys, removing blanks and duplicates.
  static List<String> parseKeyList(String raw) {
    final seen = <String>{};
    final out = <String>[];
    for (final part in raw.split(RegExp(r'[\r\n,]+'))) {
      final k = part.trim();
      if (k.isNotEmpty && seen.add(k)) out.add(k);
    }
    return List.unmodifiable(out);
  }

  /// Primary key followed by deduplicated extra keys for [p].
  List<String> allKeysFor(AiProvider p) {
    final seen = <String>{};
    final out = <String>[];
    final primary = keyFor(p).trim();
    if (primary.isNotEmpty && seen.add(primary)) out.add(primary);
    for (final extra in extraKeysFor(p)) {
      final k = extra.trim();
      if (k.isNotEmpty && seen.add(k)) out.add(k);
    }
    return out;
  }

  /// Active credential slots for parallel translation.
  ///
  /// When [aiParallelProviders] is on, interleaves keys from the selected
  /// [aiProvider] and the other AI provider so both run concurrently.
  List<AiCredentialSlot> translationSlots() {
    final primary = aiProvider;
    if (primary == null) return const [];
    List<AiCredentialSlot> slotsOf(AiProvider p) {
      final model = modelFor(p);
      return [
        for (final k in allKeysFor(p))
          AiCredentialSlot(provider: p, model: model, apiKey: k),
      ];
    }

    if (!aiParallelProviders) return slotsOf(primary);
    final other = primary == kVercel ? kOpenRouter : kVercel;
    final a = slotsOf(primary);
    final b = slotsOf(other);
    if (b.isEmpty) return a;
    if (a.isEmpty) return b;
    final out = <AiCredentialSlot>[];
    final len = a.length > b.length ? a.length : b.length;
    for (var i = 0; i < len; i++) {
      if (i < a.length) out.add(a[i]);
      if (i < b.length) out.add(b[i]);
    }
    return out;
  }

  /// Translation goes to an AI service (one is chosen and has at least one key).
  bool get useCloud => translationSlots().isNotEmpty;

  static const _secure = FlutterSecureStorage();

  /// Make subtitles for the whole film, or only just ahead of the viewer.
  bool subWhole = true;

  /// Subtitle text size, 1 = normal.
  double subScale = 1;

  /// Gap between the subtitle and the bottom of the video, as a share of
  /// the video's height.
  double subLift = kDefaultSubLift;

  /// Opacity of the box behind subtitles; 0 draws an outline instead.
  double subBg = 0.72;

  Future<void> load() async {
    final prefs = _prefs = await SharedPreferences.getInstance();
    language = prefs.getString('language') ?? 'auto';
    showSource = prefs.getBool('showSource') ?? false;
    backgroundLinks = prefs.getBool('backgroundLinks') ?? false;
    autoCarryOn = prefs.getBool('autoCarryOn') ?? true;
    parallelSubtitles = prefs.getBool('parallelSubtitles') ?? true;
    nativeProgress = prefs.getBool('nativeProgress') ?? true;
    bottomNotifications = prefs.getBool('bottomNotifications') ?? false;
    listenSensitivity = ListenSensitivity.values.firstWhere(
      (s) => s.name == prefs.getString('listenSensitivity'),
      orElse: () => ListenSensitivity.high,
    );
    adBlock = prefs.getBool('adBlock') ?? true;
    translate = prefs.getBool('translate') ?? true;
    subScale = prefs.getDouble('subScale') ?? 1;
    subLift = prefs.getDouble('subLift') ?? kDefaultSubLift;
    subBg = prefs.getDouble('subBg') ?? 0.72;
    subWhole = prefs.getBool('subWhole') ?? true;
    translateEngine = prefs.getString('translateEngine') ?? 'device';
    aiFallback = prefs.getBool('aiFallback') ?? false;
    aiParallelProviders = prefs.getBool('aiParallelProviders') ?? false;
    aiReview = prefs.getBool('aiReview') ?? false;
    filmPlanning = prefs.getBool('filmPlanning') ?? true;
    contextApproval = prefs.getBool('contextApproval') ?? true;
    summaryEngine = prefs.getString('summaryEngine') ?? '';
    summaryModel = prefs.getString('summaryModel') ?? kDefaultSummaryModel;
    summaryEndpoint = prefs.getString('summaryEndpoint') ?? '';
    customSummaryPrompt = prefs.getString('customSummaryPrompt') ?? '';
    customAiPrompt = prefs.getString('customAiPrompt') ?? '';
    openRouterModel =
        prefs.getString('openRouterModel') ?? kDefaultOpenRouterModel;
    vercelModel = prefs.getString('vercelModel') ?? kVercel.defaultModel;
    // The default became Mistral Small (Qwen on Alibaba's servers refuses
    // adult content). Move whoever was still on an old default, once.
    if (prefs.getBool('defaultModels2') != true) {
      if (openRouterModel == 'qwen/qwen3.7-flash') {
        openRouterModel = kDefaultOpenRouterModel;
        await prefs.setString('openRouterModel', openRouterModel);
      }
      if (vercelModel == 'mistral/mistral-nemo' ||
          vercelModel == 'alibaba/qwen3.7-flash') {
        vercelModel = kVercel.defaultModel;
        await prefs.setString('vercelModel', vercelModel);
      }
      await prefs.setBool('defaultModels2', true);
    }
    try {
      openRouterKey = await _secure.read(key: 'openrouter_key') ?? '';
      openRouterExtraKeys = parseKeyList(
        await _secure.read(key: 'openrouter_extra_keys') ?? '',
      );
      vercelKey = await _secure.read(key: 'vercel_key') ?? '';
      vercelExtraKeys = parseKeyList(
        await _secure.read(key: 'vercel_extra_keys') ?? '',
      );
      summaryKey = await _secure.read(key: 'summary_key') ?? '';
    } catch (_) {}
    notifyListeners();
  }

  void setLanguage(String value) {
    language = value;
    _prefs?.setString('language', value);
    notifyListeners();
  }

  void setTranslate(bool value) {
    translate = value;
    _prefs?.setBool('translate', value);
    notifyListeners();
  }

  void setBackgroundLinks(bool value) {
    backgroundLinks = value;
    _prefs?.setBool('backgroundLinks', value);
    notifyListeners();
  }

  void setParallelSubtitles(bool value) {
    parallelSubtitles = value;
    _prefs?.setBool('parallelSubtitles', value);
    notifyListeners();
  }

  void setNativeProgress(bool value) {
    nativeProgress = value;
    _prefs?.setBool('nativeProgress', value);
    notifyListeners();
  }

  void setBottomNotifications(bool value) {
    bottomNotifications = value;
    _prefs?.setBool('bottomNotifications', value);
    notifyListeners();
  }

  void setAutoCarryOn(bool value) {
    autoCarryOn = value;
    _prefs?.setBool('autoCarryOn', value);
    notifyListeners();
  }

  void setListenSensitivity(ListenSensitivity value) {
    listenSensitivity = value;
    _prefs?.setString('listenSensitivity', value.name);
    notifyListeners();
  }

  void setAdBlock(bool value) {
    adBlock = value;
    _prefs?.setBool('adBlock', value);
    notifyListeners();
  }

  void setTranslateEngine(String value) {
    translateEngine = value;
    _prefs?.setString('translateEngine', value);
    notifyListeners();
  }

  void setModel(AiProvider p, String value) {
    if (p == kVercel) {
      vercelModel = value;
      _prefs?.setString('vercelModel', value);
      notifyListeners();
    } else {
      setOpenRouterModel(value);
    }
  }

  Future<void> setExtraKeys(AiProvider p, List<String> keys) async {
    final primary = keyFor(p).trim();
    final seen = <String>{if (primary.isNotEmpty) primary};
    final cleaned = <String>[];
    for (final raw in keys) {
      for (final part in raw.split(RegExp(r'[\r\n,]+'))) {
        final k = part.trim();
        if (k.isNotEmpty && seen.add(k)) cleaned.add(k);
      }
    }
    final storageKey = p == kVercel
        ? 'vercel_extra_keys'
        : 'openrouter_extra_keys';
    if (p == kVercel) {
      vercelExtraKeys = List.unmodifiable(cleaned);
    } else {
      openRouterExtraKeys = List.unmodifiable(cleaned);
    }
    try {
      if (cleaned.isEmpty) {
        await _secure.delete(key: storageKey);
      } else {
        await _secure.write(key: storageKey, value: cleaned.join('\n'));
      }
    } catch (_) {}
    notifyListeners();
  }

  Future<void> setKey(AiProvider p, String value) async {
    if (p != kVercel) return setOpenRouterKey(value);
    vercelKey = value.trim();
    try {
      if (vercelKey.isEmpty) {
        await _secure.delete(key: 'vercel_key');
      } else {
        await _secure.write(key: 'vercel_key', value: vercelKey);
      }
    } catch (_) {}
    notifyListeners();
  }

  void setOpenRouterModel(String value) {
    openRouterModel = value;
    _prefs?.setString('openRouterModel', value);
    notifyListeners();
  }

  Future<void> setOpenRouterKey(String value) async {
    openRouterKey = value.trim();
    try {
      if (openRouterKey.isEmpty) {
        await _secure.delete(key: 'openrouter_key');
      } else {
        await _secure.write(key: 'openrouter_key', value: openRouterKey);
      }
    } catch (_) {}
    notifyListeners();
  }

  void setAiPrompt(String value) {
    customAiPrompt = value.trim();
    _prefs?.setString('customAiPrompt', customAiPrompt);
    notifyListeners();
  }

  void resetAiPrompt() {
    customAiPrompt = '';
    _prefs?.remove('customAiPrompt');
    notifyListeners();
  }

  void setSubWhole(bool value) {
    subWhole = value;
    _prefs?.setBool('subWhole', value);
    notifyListeners();
  }

  void setSubStyle({double? scale, double? lift, double? bg}) {
    if (scale != null) {
      subScale = scale;
      _prefs?.setDouble('subScale', scale);
    }
    if (lift != null) {
      subLift = lift;
      _prefs?.setDouble('subLift', lift);
    }
    if (bg != null) {
      subBg = bg;
      _prefs?.setDouble('subBg', bg);
    }
    notifyListeners();
  }

  /// What the page script needs to draw subtitles the user's way.
  Map<String, Object> get subtitleOpts => {
    '__vsub': 'opts',
    'showSource': showSource,
    'scale': subScale,
    'lift': subLift,
    'bg': subBg,
  };

  void setShowSource(bool value) {
    showSource = value;
    _prefs?.setBool('showSource', value);
    notifyListeners();
  }
}

final appSettings = AppSettings();
final keyStore = KeyStore();
