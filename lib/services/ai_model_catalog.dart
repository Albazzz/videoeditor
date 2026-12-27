import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import 'openrouter_translator.dart';

class AiCatalogModel {
  const AiCatalogModel(
    this.id,
    this.name, {
    this.contextTokens,
    this.inputPrice,
    this.outputPrice,
  });

  final String id, name;
  final int? contextTokens;
  final double? inputPrice, outputPrice;

  String get details => [
    if (contextTokens != null) '$contextTokens token context',
    if (inputPrice != null && outputPrice != null)
      '\$${(inputPrice! * 1000000).toStringAsFixed(4)} vào · '
          '\$${(outputPrice! * 1000000).toStringAsFixed(4)} ra / 1 triệu token',
  ].join(' · ');
}

/// The two public catalogs need no API key. The cache is independent for
/// each provider so a network error never discards the last successful list.
class AiModelCatalog extends ChangeNotifier {
  AiModelCatalog._();
  static final instance = AiModelCatalog._();

  final _models = <String, List<AiCatalogModel>>{};
  final _updated = <String, DateTime>{};
  final _inFlight = <String, Future<void>>{};
  final _errors = <String, String>{};
  Future<void>? _load;
  Timer? _refreshTimer;

  List<AiCatalogModel> modelsFor(AiProvider provider) =>
      _models[provider.id] ??
      [
        for (final model in provider.models)
          AiCatalogModel(model.id, model.name),
      ];
  bool isMissing(AiProvider provider, String id) =>
      _updated.containsKey(provider.id) &&
      !modelsFor(provider).any((m) => m.id == id);
  bool get refreshing => _inFlight.isNotEmpty;
  String? errorFor(AiProvider provider) => _errors[provider.id];

  void start() {
    unawaited(refresh());
    _refreshTimer ??= Timer.periodic(const Duration(hours: 1), (_) {
      unawaited(refresh());
    });
  }

  Future<void> refresh({bool force = false}) async {
    await (_load ??= _loadCache());
    await Future.wait([
      for (final provider in kAiProviders) _refresh(provider, force: force),
    ]);
  }

  Future<void> _loadCache() async {
    final prefs = await SharedPreferences.getInstance();
    for (final provider in kAiProviders) {
      try {
        final raw = prefs.getString('aiCatalog.${provider.id}');
        if (raw == null) continue;
        final cached = jsonDecode(raw) as Map;
        final models = _parse(cached['data']);
        if (models.isEmpty) continue;
        _models[provider.id] = models;
        _updated[provider.id] = DateTime.fromMillisecondsSinceEpoch(
          cached['at'] as int,
        );
      } catch (_) {
        // A corrupt cache is replaced on the next successful refresh.
      }
    }
    notifyListeners();
  }

  Future<void> _refresh(AiProvider provider, {required bool force}) async {
    final updated = _updated[provider.id];
    if (!force &&
        updated != null &&
        DateTime.now().difference(updated) < const Duration(hours: 24)) {
      return;
    }
    final existing = _inFlight[provider.id];
    if (existing != null) return existing;
    final request = _fetch(provider);
    _inFlight[provider.id] = request;
    notifyListeners();
    try {
      await request;
    } finally {
      _inFlight.remove(provider.id);
      notifyListeners();
    }
  }

  Future<void> _fetch(AiProvider provider) async {
    try {
      final endpoint = Uri.parse(
        provider.endpoint.replaceFirst('/chat/completions', '/models'),
      );
      final result = await http
          .get(endpoint)
          .timeout(const Duration(seconds: 10));
      if (result.statusCode != 200) {
        throw FormatException('HTTP ${result.statusCode}');
      }
      final list = (jsonDecode(utf8.decode(result.bodyBytes)) as Map)['data'];
      final models = _parse(list);
      if (models.isEmpty) throw const FormatException('Danh sách trống');
      final now = DateTime.now();
      _models[provider.id] = models;
      _updated[provider.id] = now;
      _errors.remove(provider.id);
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        'aiCatalog.${provider.id}',
        jsonEncode({
          'at': now.millisecondsSinceEpoch,
          'data': [
            for (final m in models)
              {
                'id': m.id,
                'name': m.name,
                'context_length': m.contextTokens,
                'pricing': {
                  'prompt': m.inputPrice,
                  'completion': m.outputPrice,
                },
              },
          ],
        }),
      );
    } catch (_) {
      _errors[provider.id] = 'Chưa cập nhật được danh sách ${provider.name}';
    }
  }

  static List<AiCatalogModel> _parse(Object? raw) {
    if (raw is! List) return const [];
    final result = <AiCatalogModel>[];
    for (final row in raw.whereType<Map>()) {
      final id = row['id'];
      if (id is! String ||
          id.isEmpty ||
          id.endsWith(':batch') ||
          id.endsWith('-batch')) {
        continue;
      }
      final architecture = row['architecture'];
      final modalities = row['modalities'];
      final input = architecture is Map
          ? architecture['input_modalities']
          : modalities is Map
          ? modalities['input']
          : null;
      final output = architecture is Map
          ? architecture['output_modalities']
          : modalities is Map
          ? modalities['output']
          : null;
      if (input is List && !input.contains('text') ||
          output is List && !output.contains('text')) {
        continue;
      }
      final price = row['pricing'];
      final context = row['context_length'] ?? row['context_window'];
      result.add(
        AiCatalogModel(
          id,
          row['name'] is String ? row['name'] as String : id,
          contextTokens: context is int ? context : null,
          inputPrice: price is Map
              ? double.tryParse('${price['prompt'] ?? price['input']}')
              : null,
          outputPrice: price is Map
              ? double.tryParse('${price['completion'] ?? price['output']}')
              : null,
        ),
      );
    }
    result.sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    return List.unmodifiable(result);
  }
}
