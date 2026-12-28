import 'dart:math' as math;
import 'dart:convert';
import 'dart:ui' as ui;

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'ai_work.dart';
import 'film_genres.dart';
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

/// Output frame shape for avatar thumbnails across browser captures and library cards.
enum AvatarFrameMode {
  free('Tự do'),
  ratio16x9('16:9'),
  ratio4x3('4:3'),
  ratio1x1('1:1'),
  ratio2x3('2:3'),
  custom('Theo ảnh mẫu…');

  const AvatarFrameMode(this.label);
  final String label;
}

/// Resolved output dimensions and aspect ratio for fixed avatar framing.
class AvatarFrameSpec {
  const AvatarFrameSpec({
    required this.mode,
    required this.width,
    required this.height,
  });

  final AvatarFrameMode mode;
  final int width;
  final int height;

  double get aspectRatio => width / height;
  String get dimensionLabel => '$width × $height';
}

/// User preferences that are not secret.
class AppSettings extends ChangeNotifier {
  SharedPreferences? _prefs;
  final _aiWork = <AiWork, AiWorkProfile>{};

  AiWorkProfile? aiWorkProfile(AiWork work) => _aiWork[work];

  Future<void> setAiWorkProfile(AiWork work, AiWorkProfile? profile) async {
    if (profile == null) {
      _aiWork.remove(work);
    } else {
      _aiWork[work] = _normalizeAiWorkProfile(profile);
    }
    notifyListeners();
    await _prefs?.setString(
      'aiWorkProfiles',
      jsonEncode({
        for (final entry in _aiWork.entries)
          entry.key.name: entry.value.toJson(),
      }),
    );
  }

  AiWorkProfile _normalizeAiWorkProfile(AiWorkProfile profile) => AiWorkProfile(
    provider: profile.provider,
    model: modelIdForProvider(aiProviderById(profile.provider), profile.model),
    fallbackProvider: profile.fallbackProvider,
    fallbackModel: modelIdForProvider(
      aiProviderById(profile.fallbackProvider),
      profile.fallbackModel,
    ),
    requestsPerMinute: profile.requestsPerMinute,
    prompt: profile.prompt,
  );

  /// Language spoken in the videos.
  String language = 'auto';

  /// Show the original line above the Vietnamese one.
  bool showSource = false;

  /// Block adverts and pop-ups in the in-app browser.
  bool adBlock = true;

  /// Block automatic redirects to other sites inside the active tab.
  bool blockRedirects = true;
  bool backgroundLinks = false;

  /// Automatically resume unfinished subtitles when the app launches.
  bool autoCarryOn = true;
  bool parallelSubtitles = true;
  bool nativeProgress = true;
  bool bottomNotifications = false;
  AvatarFrameMode avatarFrameMode = AvatarFrameMode.free;
  int avatarFrameWidth = 0;
  int avatarFrameHeight = 0;

  /// Applies to subtitles started after the change.
  ListenSensitivity listenSensitivity = ListenSensitivity.high;

  /// Translate recognised speech into Vietnamese. Off shows the
  /// original language.
  bool translate = true;

  /// 'device' (Google ML Kit, offline) or 'openrouter' (a language model,
  /// with the user's own key).
  String translateEngine = 'device';
  String pageTranslateEngine = 'same';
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
      contextApproval = true,
      filmMetadataApproval = false;
  AiProvider? preferredAiProvider;
  final _preferredAiKeys = <String, String>{};

  /// Sum up after the first minutes heard instead of the whole film: the
  /// first Vietnamese line comes sooner, the summary knows less.
  bool earlySummary = false;
  static const kSameSummaryModel = '__same__';
  String summaryEngine = '';
  String summaryModel = kDefaultSummaryModel;
  String summaryEndpoint = '';
  String summaryKey = '';
  Set<String> _disabledAiKeys = {};
  String customSummaryPrompt = '';

  /// Genres the user added to the suggested ones.
  List<String> customGenres = const [];
  List<String> _customSharedTags = const [];
  Set<String> _hiddenSharedTagKeys = {};

  bool isSharedTagVisible(String name) =>
      !_hiddenSharedTagKeys.contains(filmTagKey(name));

  bool isGenreSuggested(String name) => isSharedTagVisible(name);

  /// Reusable labels, including tags discovered in the saved library.
  List<String> sharedTags(
    Iterable<String> discovered, {
    bool includeGenreCatalog = true,
  }) {
    final labels = <String, String>{};
    for (final tag in [
      ..._customSharedTags,
      ...discovered,
      if (includeGenreCatalog) ...customGenres,
      if (includeGenreCatalog) ...kFilmGenres.values.expand((group) => group),
    ]) {
      if (!isSharedTagVisible(tag)) continue;
      final genre = canonicalGenre(tag);
      final kind = filmTagKind(genre, custom: customGenres);
      final label = kind == FilmTagKind.code
          ? normalizeMovieCodeTag(genre)
          : genre;
      if (label.isNotEmpty) labels.putIfAbsent(filmTagKey(tag), () => label);
    }
    return List.unmodifiable(labels.values);
  }

  void _saveHiddenSharedTags() {
    // Retain the key used by earlier versions for hidden built-in genres.
    _prefs?.setStringList(
      'hiddenSuggestedGenres',
      _hiddenSharedTagKeys.toList(),
    );
  }

  void setGenreSuggested(String name, bool shown) {
    final key = filmTagKey(name);
    if (key.isEmpty) return;
    final changed = shown
        ? _hiddenSharedTagKeys.remove(key)
        : _hiddenSharedTagKeys.add(key);
    if (!changed) return;
    _saveHiddenSharedTags();
    notifyListeners();
  }

  void removeSharedTags(Iterable<String> names) {
    final keys = names.map(filmTagKey).where((key) => key.isNotEmpty).toSet();
    if (keys.isEmpty) return;
    _hiddenSharedTagKeys.addAll(keys);
    _customSharedTags = List.unmodifiable(
      _customSharedTags.where((tag) => !keys.contains(filmTagKey(tag))),
    );
    _prefs?.setStringList('customSharedTags', _customSharedTags);
    _saveHiddenSharedTags();
    notifyListeners();
  }

  void addSharedTag(String name) {
    final tag = normalizeFilmTags([name]).singleOrNull;
    if (tag == null) return;
    final key = filmTagKey(tag);
    if (key.isEmpty) return;
    _hiddenSharedTagKeys.remove(key);
    if (filmTagKind(tag, custom: customGenres) != FilmTagKind.genre &&
        !_customSharedTags.any((existing) => filmTagKey(existing) == key)) {
      _customSharedTags = List.unmodifiable([..._customSharedTags, tag]);
      _prefs?.setStringList('customSharedTags', _customSharedTags);
    }
    _saveHiddenSharedTags();
    notifyListeners();
  }

  void addGenre(String name) {
    final clean = name.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (clean.isEmpty) return;
    if (filmTagKind(clean, custom: customGenres) == FilmTagKind.genre) {
      setGenreSuggested(clean, true);
      return;
    }
    customGenres = List.unmodifiable([...customGenres, clean]);
    _prefs?.setStringList('customGenres', customGenres);
    if (_hiddenSharedTagKeys.remove(filmTagKey(clean))) _saveHiddenSharedTags();
    notifyListeners();
  }

  void removeGenre(String name) {
    customGenres = List.unmodifiable(
      customGenres.where((g) => g.toLowerCase() != name.toLowerCase()),
    );
    _prefs?.setStringList('customGenres', customGenres);
    notifyListeners();
  }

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
      case 'filmMetadataApproval':
        filmMetadataApproval = value;
      case 'earlySummary':
        earlySummary = value;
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
    final p = translateProvider ?? summaryProviderFor(aiProvider);
    if (summaryModel == kSameSummaryModel ||
        summaryModel.trim().isEmpty ||
        (p == kOpenRouter &&
            retiredOpenRouterSummaryModels.contains(summaryModel))) {
      return p == null ? kDefaultSummaryModel : modelFor(p);
    }
    return modelIdForProvider(p, summaryModel);
  }

  /// Resolves the model, provider/endpoint, key, and prompt to use for film
  /// summarization, honoring independent source/model choices even when
  /// subtitle translation runs on-device or uses another provider.
  AiSummaryTarget? resolveSummaryTarget({
    bool useWorkProfile = true,
    String? modelOverride,
    AiProvider? providerOverride,
    String? apiKeyOverride,
    String? endpointOverride,
    String? promptOverride,
  }) {
    final profile =
        useWorkProfile &&
            modelOverride == null &&
            providerOverride == null &&
            apiKeyOverride == null &&
            endpointOverride == null
        ? aiWorkProfile(AiWork.summary)
        : null;
    if (profile != null) {
      final main = aiProviderById(profile.provider);
      final backup = aiProviderById(profile.fallbackProvider);
      final useBackup =
          main != null &&
          allKeysFor(main).isEmpty &&
          backup != null &&
          allKeysFor(backup).isNotEmpty;
      return resolveSummaryTarget(
        useWorkProfile: false,
        modelOverride: useBackup ? profile.fallbackModel : profile.model,
        providerOverride: useBackup ? backup : main,
        promptOverride: profile.prompt.isEmpty
            ? promptOverride
            : profile.prompt,
      );
    }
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
      final candidate = (apiKeyOverride ?? summaryKey).trim();
      final key = isAiKeyEnabled(candidate) ? candidate : '';
      final storedModel = summaryModel.trim();
      final model = chosenModel.isNotEmpty
          ? chosenModel
          : storedModel.isEmpty || storedModel == kSameSummaryModel
          ? summaryModelFor(aiProvider)
          : storedModel;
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
    final key =
        (apiKeyOverride != null &&
            apiKeyOverride.trim().isNotEmpty &&
            isAiKeyEnabled(apiKeyOverride))
        ? apiKeyOverride.trim()
        : (preferredAiKeyFor(prov) ?? allKeysFor(prov).firstOrNull ?? '');
    final model = chosenModel.isNotEmpty
        ? modelIdForProvider(prov, chosenModel)
        : summaryModelFor(prov);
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
  AiProvider? get pageAiProvider => aiProviderById(pageTranslateEngine);

  /// In fallback mode the preferred provider becomes the first provider.
  /// In parallel mode both providers are available to the request scheduler.
  AiProvider? get translationPrimaryProvider {
    final selected = aiProvider;
    final preferred = preferredAiProvider;
    if (selected != null &&
        aiFallback &&
        !aiParallelProviders &&
        preferred != null &&
        allKeysFor(preferred).isNotEmpty) {
      return preferred;
    }
    return selected;
  }

  void setPreferredAiProvider(AiProvider? provider) {
    if (preferredAiProvider == provider) return;
    preferredAiProvider = provider;
    if (provider == null) {
      _prefs?.remove('preferredAiProvider');
    } else {
      _prefs?.setString('preferredAiProvider', provider.id);
    }
    notifyListeners();
  }

  String keyFor(AiProvider p) => p == kVercel ? vercelKey : openRouterKey;
  List<String> extraKeysFor(AiProvider p) =>
      p == kVercel ? vercelExtraKeys : openRouterExtraKeys;
  String modelFor(AiProvider p) =>
      modelIdForProvider(p, p == kVercel ? vercelModel : openRouterModel);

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
  List<String> allKeysFor(AiProvider p, {bool includeDisabled = false}) {
    final seen = <String>{};
    final out = <String>[];
    final primary = keyFor(p).trim();
    if (primary.isNotEmpty && seen.add(primary)) out.add(primary);
    for (final extra in extraKeysFor(p)) {
      final k = extra.trim();
      if (k.isNotEmpty && seen.add(k)) out.add(k);
    }
    return includeDisabled ? out : out.where(isAiKeyEnabled).toList();
  }

  static String _keyFingerprint(String key) =>
      sha256.convert(utf8.encode(key.trim())).toString();

  bool _isPreferredAiKey(AiProvider provider, String key) {
    final preferred = _preferredAiKeys[provider.id];
    return preferred != null && _keyFingerprint(key) == preferred;
  }

  String? preferredAiKeyFor(
    AiProvider provider, {
    bool includeDisabled = false,
  }) => allKeysFor(provider, includeDisabled: includeDisabled)
      .where((key) => _isPreferredAiKey(provider, key))
      .firstOrNull;

  void setPreferredAiKey(AiProvider provider, String? key) {
    final setting = 'preferredAiKey.${provider.id}';
    if (key == null || key.trim().isEmpty) {
      _preferredAiKeys.remove(provider.id);
      _prefs?.remove(setting);
    } else {
      final fingerprint = _keyFingerprint(key);
      _preferredAiKeys[provider.id] = fingerprint;
      _prefs?.setString(setting, fingerprint);
    }
    notifyListeners();
  }

  int aiKeyPriority(AiCredentialSlot slot) =>
      _isPreferredAiKey(slot.provider, slot.apiKey) ? 1 : 0;

  int aiTranslationPriority(AiCredentialSlot slot) =>
      (aiParallelProviders && slot.provider == preferredAiProvider ? 2 : 0) +
      aiKeyPriority(slot);

  bool isAiKeyEnabled(String key) =>
      _disabledAiKeys.isEmpty ||
      !_disabledAiKeys.contains(_keyFingerprint(key));

  void setAiKeyEnabled(String key, bool enabled) {
    if (key.trim().isEmpty) return;
    final fingerprint = _keyFingerprint(key);
    final changed = enabled
        ? _disabledAiKeys.remove(fingerprint)
        : _disabledAiKeys.add(fingerprint);
    if (!changed) return;
    _prefs?.setStringList('disabledAiKeys', _disabledAiKeys.toList());
    notifyListeners();
  }

  /// Active credential slots for parallel translation.
  ///
  /// When [aiParallelProviders] is on, interleaves keys from the selected
  /// [aiProvider] and the other AI provider so both run concurrently.
  List<AiCredentialSlot> translationSlots({bool includeDisabled = false}) {
    final primary = translationPrimaryProvider;
    if (primary == null) return const [];
    final a = credentialSlotsFor(primary, includeDisabled: includeDisabled);
    if (!aiParallelProviders) return a;
    final other = primary == kVercel ? kOpenRouter : kVercel;
    final b = credentialSlotsFor(other, includeDisabled: includeDisabled);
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

  List<AiCredentialSlot> credentialSlotsFor(
    AiProvider provider, {
    bool includeDisabled = false,
    String? model,
    int requestsPerMinute = 0,
  }) => [
    for (final key in allKeysFor(provider, includeDisabled: includeDisabled))
      AiCredentialSlot(
        provider: provider,
        model: model == null
            ? modelFor(provider)
            : modelIdForProvider(provider, model),
        apiKey: key,
        requestsPerMinute: requestsPerMinute,
      ),
  ];

  /// Translation goes to an AI service (one is chosen and has at least one key).
  bool get useCloud => translationSlots().isNotEmpty;

  bool hasAiWorkKeys(AiWork work) {
    final profile =
        aiWorkProfile(work) ??
        (work == AiWork.revision || work == AiWork.imported
            ? aiWorkProfile(AiWork.subtitles)
            : null);
    if (profile == null) return useCloud;
    for (final id in [profile.provider, profile.fallbackProvider]) {
      final provider = aiProviderById(id);
      if (provider != null && allKeysFor(provider).isNotEmpty) return true;
    }
    return false;
  }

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
    _aiWork.clear();
    try {
      final profiles =
          jsonDecode(prefs.getString('aiWorkProfiles') ?? '{}') as Map;
      for (final work in AiWork.values) {
        final profile = AiWorkProfile.fromJson(profiles[work.name]);
        if (profile != null && aiProviderById(profile.provider) != null) {
          _aiWork[work] = _normalizeAiWorkProfile(profile);
        }
      }
    } catch (_) {
      // Older installs and damaged preferences inherit the existing settings.
    }
    language = prefs.getString('language') ?? 'auto';
    showSource = prefs.getBool('showSource') ?? false;
    backgroundLinks = prefs.getBool('backgroundLinks') ?? false;
    autoCarryOn = prefs.getBool('autoCarryOn') ?? true;
    parallelSubtitles = prefs.getBool('parallelSubtitles') ?? true;
    nativeProgress = prefs.getBool('nativeProgress') ?? true;
    bottomNotifications = prefs.getBool('bottomNotifications') ?? false;
    avatarFrameMode = AvatarFrameMode.values.firstWhere(
      (m) => m.name == prefs.getString('avatarFrameMode'),
      orElse: () => AvatarFrameMode.free,
    );
    avatarFrameWidth = prefs.getInt('avatarFrameWidth') ?? 0;
    avatarFrameHeight = prefs.getInt('avatarFrameHeight') ?? 0;
    listenSensitivity = ListenSensitivity.values.firstWhere(
      (s) => s.name == prefs.getString('listenSensitivity'),
      orElse: () => ListenSensitivity.high,
    );
    adBlock = prefs.getBool('adBlock') ?? true;
    blockRedirects = prefs.getBool('blockRedirects') ?? true;
    translate = prefs.getBool('translate') ?? true;
    subScale = prefs.getDouble('subScale') ?? 1;
    subLift = prefs.getDouble('subLift') ?? kDefaultSubLift;
    subBg = prefs.getDouble('subBg') ?? 0.72;
    subWhole = prefs.getBool('subWhole') ?? true;
    translateEngine = prefs.getString('translateEngine') ?? 'device';
    pageTranslateEngine = prefs.getString('pageTranslateEngine') ?? 'same';
    _disabledAiKeys = (prefs.getStringList('disabledAiKeys') ?? const [])
        .toSet();
    if (pageTranslateEngine != 'device' && pageAiProvider == null) {
      pageTranslateEngine = 'same';
    }
    aiFallback = prefs.getBool('aiFallback') ?? false;
    aiParallelProviders = prefs.getBool('aiParallelProviders') ?? false;
    preferredAiProvider = aiProviderById(prefs.getString('preferredAiProvider') ?? '');
    _preferredAiKeys.clear();
    for (final provider in kAiProviders) {
      final saved = prefs.getString('preferredAiKey.${provider.id}');
      if (saved != null) _preferredAiKeys[provider.id] = saved;
    }
    aiReview = prefs.getBool('aiReview') ?? false;
    filmPlanning = prefs.getBool('filmPlanning') ?? true;
    contextApproval = prefs.getBool('contextApproval') ?? true;
    filmMetadataApproval = prefs.getBool('filmMetadataApproval') ?? false;
    earlySummary = prefs.getBool('earlySummary') ?? false;
    customGenres = List.unmodifiable(
      prefs.getStringList('customGenres') ?? const <String>[],
    );
    _customSharedTags = List.unmodifiable(
      prefs.getStringList('customSharedTags') ?? const <String>[],
    );
    _hiddenSharedTagKeys =
        (prefs.getStringList('hiddenSuggestedGenres') ?? const []).toSet();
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
      final reads = await Future.wait([
        _secure.read(key: 'openrouter_key'),
        _secure.read(key: 'openrouter_extra_keys'),
        _secure.read(key: 'vercel_key'),
        _secure.read(key: 'vercel_extra_keys'),
        _secure.read(key: 'summary_key'),
      ]);
      openRouterKey = reads[0] ?? '';
      openRouterExtraKeys = parseKeyList(reads[1] ?? '');
      vercelKey = reads[2] ?? '';
      vercelExtraKeys = parseKeyList(reads[3] ?? '');
      summaryKey = reads[4] ?? '';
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

  /// Bounds [rawWidth]×[rawHeight] proportionally so its longest side is at most
  /// [maxSide] pixels (default 1600 px).
  static (int width, int height) capAvatarDimensions(
    int rawWidth,
    int rawHeight, {
    int maxSide = 1600,
  }) {
    final w = rawWidth < 1 ? 1 : rawWidth;
    final h = rawHeight < 1 ? 1 : rawHeight;
    final longest = math.max(w, h);
    if (longest <= maxSide) return (w, h);
    final scale = maxSide / longest;
    return (
      (w * scale).round().clamp(1, maxSide),
      (h * scale).round().clamp(1, maxSide),
    );
  }

  /// Decodes the EXIF-oriented dimensions of [bytes] without saving the image,
  /// returning dimensions capped to 1600 px on the longest side.
  static Future<(int width, int height)?> readSampleImageDimensions(
    Uint8List bytes,
  ) async {
    final codec = await ui.instantiateImageCodec(bytes);
    try {
      final frame = await codec.getNextFrame();
      final image = frame.image;
      try {
        return capAvatarDimensions(image.width, image.height);
      } finally {
        image.dispose();
      }
    } finally {
      codec.dispose();
    }
  }

  AvatarFrameSpec? get avatarFrameSpec => switch (avatarFrameMode) {
    AvatarFrameMode.free => null,
    AvatarFrameMode.ratio16x9 => const AvatarFrameSpec(
      mode: AvatarFrameMode.ratio16x9,
      width: 1280,
      height: 720,
    ),
    AvatarFrameMode.ratio4x3 => const AvatarFrameSpec(
      mode: AvatarFrameMode.ratio4x3,
      width: 1200,
      height: 900,
    ),
    AvatarFrameMode.ratio1x1 => const AvatarFrameSpec(
      mode: AvatarFrameMode.ratio1x1,
      width: 1000,
      height: 1000,
    ),
    AvatarFrameMode.ratio2x3 => const AvatarFrameSpec(
      mode: AvatarFrameMode.ratio2x3,
      width: 800,
      height: 1200,
    ),
    AvatarFrameMode.custom =>
      avatarFrameWidth > 0 && avatarFrameHeight > 0
          ? AvatarFrameSpec(
              mode: AvatarFrameMode.custom,
              width: avatarFrameWidth,
              height: avatarFrameHeight,
            )
          : null,
  };

  bool get hasFixedAvatarFrame => avatarFrameSpec != null;

  double get cardAspectRatio => avatarFrameSpec?.aspectRatio ?? (16 / 9);

  String get avatarFrameSummary {
    final spec = avatarFrameSpec;
    if (spec == null) {
      return avatarFrameMode == AvatarFrameMode.custom
          ? 'Theo ảnh mẫu (chưa chọn ảnh)'
          : 'Tự do';
    }
    if (spec.mode == AvatarFrameMode.custom) {
      return 'Theo ảnh mẫu (${spec.dimensionLabel})';
    }
    return '${spec.mode.label} (${spec.dimensionLabel})';
  }

  void setAvatarFrameMode(AvatarFrameMode mode) {
    avatarFrameMode = mode;
    _prefs?.setString('avatarFrameMode', mode.name);
    notifyListeners();
  }

  void setCustomAvatarFrame(int width, int height) {
    final capped = capAvatarDimensions(width, height);
    avatarFrameWidth = capped.$1;
    avatarFrameHeight = capped.$2;
    avatarFrameMode = AvatarFrameMode.custom;
    _prefs?.setString('avatarFrameMode', AvatarFrameMode.custom.name);
    _prefs?.setInt('avatarFrameWidth', avatarFrameWidth);
    _prefs?.setInt('avatarFrameHeight', avatarFrameHeight);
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

  void setBlockRedirects(bool value) {
    blockRedirects = value;
    _prefs?.setBool('blockRedirects', value);
    notifyListeners();
  }

  void setTranslateEngine(String value) {
    translateEngine = value;
    _prefs?.setString('translateEngine', value);
    notifyListeners();
  }

  void setPageTranslateEngine(String value) {
    pageTranslateEngine = value;
    _prefs?.setString('pageTranslateEngine', value);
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
