import 'package:flutter/material.dart';

import '../services/app_settings.dart';
import '../services/openrouter_translator.dart';
import 'common.dart';

/// Result returned when the user confirms a summary source/model in
/// [showSummaryConfigDialog].
class SummaryConfigResult {
  const SummaryConfigResult({
    required this.engineId,
    required this.model,
    required this.provider,
    required this.apiKey,
    required this.endpoint,
  });

  final String engineId;
  final String model;
  final AiProvider? provider;
  final String apiKey;
  final String endpoint;
}

/// Human-readable one-line summary of the currently configured summary model
/// and source (never returns an empty model string).
String summaryConfigLabel() {
  final target = appSettings.resolveSummaryTarget(useWorkProfile: false);
  if (target == null) return appSettings.summaryModelFor();
  final sameTranslate =
      appSettings.summaryModel == AppSettings.kSameSummaryModel &&
      !target.isCustom;
  final all = [
    ...kSummaryModels,
    if (target.provider != null) ...target.provider!.models,
  ];
  final known = all.where((m) => m.id == target.model).firstOrNull;
  final modelText = sameTranslate
      ? 'Giống model dịch (${target.model})'
      : (known?.name ?? target.model);
  if (target.isCustom) return 'Nguồn riêng · $modelText';
  final translateProv = appSettings.aiProvider;
  if (translateProv == null || target.provider?.id != translateProv.id) {
    return '${target.sourceLabel} · $modelText';
  }
  return modelText;
}

/// Lets the user edit the system prompt used for film context summarization and
/// persists it to [appSettings]. Returns true if saved.
Future<bool> showSummaryPromptDialog(BuildContext context) async {
  final prompt = await showDialog<String>(
    context: context,
    builder: (_) => const _SummaryPromptDialog(),
  );
  if (prompt == null) return false;
  if (prompt.isEmpty || prompt == kDefaultSummaryPrompt.trim()) {
    appSettings.resetSummaryPrompt();
  } else {
    appSettings.setSummaryPrompt(prompt);
  }
  if (context.mounted) {
    toast(context, 'Đã lưu prompt tóm tắt phim');
  }
  return true;
}

class _SummaryPromptDialog extends StatefulWidget {
  const _SummaryPromptDialog();

  @override
  State<_SummaryPromptDialog> createState() => _SummaryPromptDialogState();
}

class _SummaryPromptDialogState extends State<_SummaryPromptDialog> {
  late final TextEditingController _controller = TextEditingController(
    text: appSettings.summaryPrompt,
  );

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('Prompt tóm tắt phim'),
    content: SizedBox(
      width: double.maxFinite,
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'Prompt hướng dẫn AI tóm tắt bối cảnh phim và nội dung chính của phim. '
              'Bạn có thể chỉnh sửa tự do hoặc bấm Mặc định để khôi phục.',
              style: TextStyle(fontSize: 13),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _controller,
              autocorrect: false,
              maxLines: 12,
              minLines: 6,
              keyboardType: TextInputType.multiline,
              decoration: const InputDecoration(
                hintText: 'Nhập prompt tóm tắt phim...',
                border: OutlineInputBorder(),
              ),
            ),
          ],
        ),
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => _controller.text = kDefaultSummaryPrompt,
        child: const Text('Mặc định'),
      ),
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Huỷ'),
      ),
      FilledButton(
        onPressed: () => Navigator.pop(context, _controller.text.trim()),
        child: const Text('Lưu'),
      ),
    ],
  );
}

class _SummaryConfigSelection {
  const _SummaryConfigSelection({
    required this.engine,
    required this.sameAsTranslate,
    required this.model,
    required this.endpoint,
    required this.customKey,
    required this.orKey,
    required this.vcKey,
  });

  final String engine;
  final bool sameAsTranslate;
  final String model;
  final String endpoint;
  final String customKey;
  final String orKey;
  final String vcKey;
}

/// Dialog to choose the summary model and (optionally) a completely separate
/// API source/provider/endpoint and key from subtitle translation. Always
/// persists the confirmed choice to [appSettings].
Future<SummaryConfigResult?> showSummaryConfigDialog(
  BuildContext context, {
  String confirmLabel = 'Lưu',
}) async {
  final picked = await showDialog<_SummaryConfigSelection>(
    context: context,
    builder: (_) => _SummaryConfigDialog(confirmLabel: confirmLabel),
  );
  if (picked == null) return null;

  appSettings.setSummaryEngine(picked.engine);
  if (picked.engine == kCustomSummaryEngine) {
    appSettings.setSummaryEndpoint(picked.endpoint);
    appSettings.setSummaryModel(picked.model);
    await appSettings.setSummaryKey(picked.customKey);
  } else {
    if (picked.sameAsTranslate && appSettings.aiProvider != null) {
      appSettings.setSummaryModel(AppSettings.kSameSummaryModel);
    } else {
      appSettings.setSummaryModel(picked.model);
    }
    final prov = aiProviderById(picked.engine) ?? appSettings.aiProvider;
    if (prov == kOpenRouter &&
        picked.orKey.isNotEmpty &&
        picked.orKey != appSettings.openRouterKey) {
      await appSettings.setKey(kOpenRouter, picked.orKey);
    } else if (prov == kVercel &&
        picked.vcKey.isNotEmpty &&
        picked.vcKey != appSettings.vercelKey) {
      await appSettings.setKey(kVercel, picked.vcKey);
    }
  }

  final target = appSettings.resolveSummaryTarget(useWorkProfile: false);
  return SummaryConfigResult(
    engineId: picked.engine,
    model: target?.model ?? appSettings.summaryModelFor(),
    provider: target?.provider,
    apiKey: target?.apiKey ?? '',
    endpoint: target?.endpoint ?? '',
  );
}

class _SummaryConfigDialog extends StatefulWidget {
  const _SummaryConfigDialog({required this.confirmLabel});
  final String confirmLabel;

  @override
  State<_SummaryConfigDialog> createState() => _SummaryConfigDialogState();
}

class _SummaryConfigDialogState extends State<_SummaryConfigDialog> {
  late String _engine = appSettings.summaryEngine;
  late bool _sameAsTranslate =
      _engine != kCustomSummaryEngine &&
      appSettings.summaryModel == AppSettings.kSameSummaryModel &&
      appSettings.aiProvider != null;
  late final TextEditingController _modelCtrl = TextEditingController(
    text: _sameAsTranslate ? '' : appSettings.summaryModelFor(),
  );
  late final TextEditingController _endpointCtrl = TextEditingController(
    text: appSettings.summaryEndpoint,
  );
  late final TextEditingController _customKeyCtrl = TextEditingController(
    text: appSettings.summaryKey,
  );
  late final TextEditingController _orKeyCtrl = TextEditingController(
    text: appSettings.openRouterKey,
  );
  late final TextEditingController _vcKeyCtrl = TextEditingController(
    text: appSettings.vercelKey,
  );
  String? _errorText;

  @override
  void dispose() {
    _modelCtrl.dispose();
    _endpointCtrl.dispose();
    _customKeyCtrl.dispose();
    _orKeyCtrl.dispose();
    _vcKeyCtrl.dispose();
    super.dispose();
  }

  AiProvider? _activePresetProvider() {
    if (_engine == kCustomSummaryEngine) return null;
    return aiProviderById(_engine) ?? appSettings.aiProvider;
  }

  TextEditingController? _keyCtrlForPreset(AiProvider? p) {
    if (p == null) return null;
    return p.id == kVercel.id ? _vcKeyCtrl : _orKeyCtrl;
  }

  void _confirm() {
    final typedModel = _modelCtrl.text.trim();
    if (_engine == kCustomSummaryEngine) {
      if (_endpointCtrl.text.trim().isEmpty) {
        setState(() => _errorText = 'Vui lòng nhập Endpoint URL.');
        return;
      }
      if (_customKeyCtrl.text.trim().isEmpty) {
        setState(() => _errorText = 'Vui lòng nhập API Key cho nguồn riêng.');
        return;
      }
      if (typedModel.isEmpty) {
        setState(() => _errorText = 'Vui lòng nhập tên model tóm tắt.');
        return;
      }
    } else if (!_sameAsTranslate && typedModel.isEmpty) {
      setState(() => _errorText = 'Vui lòng chọn hoặc nhập tên model.');
      return;
    }
    Navigator.pop(
      context,
      _SummaryConfigSelection(
        engine: _engine,
        sameAsTranslate: _sameAsTranslate,
        model: typedModel,
        endpoint: _endpointCtrl.text.trim(),
        customKey: _customKeyCtrl.text.trim(),
        orKey: _orKeyCtrl.text.trim(),
        vcKey: _vcKeyCtrl.text.trim(),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final presetProv = _activePresetProvider();
    final presetModels = presetProv?.models ?? const <OpenRouterModel>[];
    final currentTyped = _modelCtrl.text.trim();
    final radioValue = _sameAsTranslate
        ? AppSettings.kSameSummaryModel
        : (presetModels.any((m) => m.id == currentTyped)
              ? currentTyped
              : '__custom_model__');
    final translateProv = appSettings.aiProvider;
    final needsProviderKey =
        _engine != kCustomSummaryEngine &&
        presetProv != null &&
        appSettings.keyFor(presetProv).isEmpty;
    final providerKeyCtrl = _keyCtrlForPreset(presetProv);

    return AlertDialog(
      title: const Text('Nguồn & model tóm tắt phim'),
      content: SizedBox(
        width: double.maxFinite,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'Nguồn tóm tắt (có thể dùng nguồn riêng, khác nguồn dịch):',
                style: TextStyle(fontSize: 13),
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  if (translateProv != null)
                    ChoiceChip(
                      label: Text('Theo nguồn dịch (${translateProv.name})'),
                      selected: _engine.isEmpty,
                      onSelected: (_) => setState(() {
                        _engine = '';
                        _errorText = null;
                      }),
                    ),
                  for (final p in kAiProviders)
                    ChoiceChip(
                      label: Text(p.name),
                      selected: _engine == p.id,
                      onSelected: (_) => setState(() {
                        _engine = p.id;
                        if (!_sameAsTranslate &&
                            !p.models.any(
                              (model) => model.id == _modelCtrl.text.trim(),
                            )) {
                          _modelCtrl.text = appSettings.modelFor(p);
                        }
                        _errorText = null;
                      }),
                    ),
                  ChoiceChip(
                    label: const Text('Nguồn riêng (OpenAI API)'),
                    selected: _engine == kCustomSummaryEngine,
                    onSelected: (_) => setState(() {
                      _engine = kCustomSummaryEngine;
                      _sameAsTranslate = false;
                      _errorText = null;
                    }),
                  ),
                ],
              ),
              if (_engine == kCustomSummaryEngine) ...[
                const SizedBox(height: 12),
                TextField(
                  controller: _endpointCtrl,
                  autocorrect: false,
                  keyboardType: TextInputType.url,
                  decoration: const InputDecoration(
                    labelText: 'Endpoint URL (OpenAI-compatible)',
                    hintText: 'https://api.openai.com/v1',
                    helperText:
                        'Tự thêm /chat/completions nếu chỉ nhập base URL',
                    border: OutlineInputBorder(),
                  ),
                  onChanged: (_) {
                    if (_errorText != null) setState(() => _errorText = null);
                  },
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: _customKeyCtrl,
                  autocorrect: false,
                  obscureText: true,
                  decoration: const InputDecoration(
                    labelText: 'API Key cho nguồn tóm tắt',
                    hintText: 'sk-...',
                    border: OutlineInputBorder(),
                  ),
                  onChanged: (_) {
                    if (_errorText != null) setState(() => _errorText = null);
                  },
                ),
              ] else if (needsProviderKey && providerKeyCtrl != null) ...[
                const SizedBox(height: 12),
                TextField(
                  controller: providerKeyCtrl,
                  autocorrect: false,
                  obscureText: true,
                  decoration: InputDecoration(
                    labelText: 'API Key ${presetProv.name}',
                    hintText: presetProv.keyHint,
                    helperText: presetProv.keyHelp,
                    border: const OutlineInputBorder(),
                  ),
                  onChanged: (_) {
                    if (_errorText != null) setState(() => _errorText = null);
                  },
                ),
              ],
              const SizedBox(height: 12),
              RadioGroup<String>(
                groupValue: radioValue,
                onChanged: (v) {
                  if (v == null) return;
                  setState(() {
                    _errorText = null;
                    if (v == AppSettings.kSameSummaryModel) {
                      _sameAsTranslate = true;
                    } else if (v == '__custom_model__') {
                      _sameAsTranslate = false;
                    } else {
                      _sameAsTranslate = false;
                      _modelCtrl.text = v;
                    }
                  });
                },
                child: Column(
                  children: [
                    if (_engine != kCustomSummaryEngine &&
                        translateProv != null)
                      RadioListTile<String>(
                        contentPadding: EdgeInsets.zero,
                        value: AppSettings.kSameSummaryModel,
                        title: const Text('Giống model dịch'),
                        subtitle: Text(
                          'Đang dịch bằng: ${appSettings.modelFor(translateProv)}',
                        ),
                      ),
                    for (final m in presetModels)
                      RadioListTile<String>(
                        contentPadding: EdgeInsets.zero,
                        value: m.id,
                        title: Text(m.name),
                        subtitle: Text('${m.id} · ${m.note}'),
                      ),
                  ],
                ),
              ),
              const SizedBox(height: 8),
              TextField(
                controller: _modelCtrl,
                autocorrect: false,
                decoration: const InputDecoration(
                  labelText: 'Tên model tóm tắt (nhập tự do)',
                  hintText:
                      'vd: gpt-4o-mini, deepseek-chat, anthropic/claude-3.5-sonnet',
                  border: OutlineInputBorder(),
                ),
                onChanged: (_) {
                  setState(() {
                    _sameAsTranslate = false;
                    _errorText = null;
                  });
                },
              ),
              if (_errorText != null) ...[
                const SizedBox(height: 8),
                Text(
                  _errorText!,
                  style: TextStyle(
                    fontSize: 12,
                    color: Theme.of(context).colorScheme.error,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Huỷ'),
        ),
        FilledButton(onPressed: _confirm, child: Text(widget.confirmLabel)),
      ],
    );
  }
}
