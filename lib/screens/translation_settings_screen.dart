import 'package:flutter/material.dart';

import '../services/app_settings.dart';
import '../services/openrouter_translator.dart';
import '../widgets/common.dart';
import '../widgets/vercel_credits.dart';

/// Chooses between the offline translator and a language model on an AI
/// service (OpenRouter, Vercel AI Gateway), with the user's own key.
class TranslationSettingsScreen extends StatefulWidget {
  const TranslationSettingsScreen({super.key});

  @override
  State<TranslationSettingsScreen> createState() =>
      _TranslationSettingsScreenState();
}

class _TranslationSettingsScreenState extends State<TranslationSettingsScreen> {
  String? _testResult;
  bool _testing = false;

  @override
  void initState() {
    super.initState();
    appSettings.addListener(_refresh);
  }

  @override
  void dispose() {
    appSettings.removeListener(_refresh);
    super.dispose();
  }

  void _refresh() {
    if (mounted) setState(() {});
  }

  Future<void> _editKey(AiProvider provider) async {
    final controller = TextEditingController(
      text: appSettings.keyFor(provider),
    );
    final key = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Key ${provider.name}'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '${provider.keyHelp}, rồi dán vào đây. Key được cất trong '
              'Keychain của iPhone.',
            ),
            const SizedBox(height: 12),
            TextField(
              controller: controller,
              autocorrect: false,
              enableSuggestions: false,
              obscureText: true,
              decoration: InputDecoration(
                hintText: provider.keyHint,
                border: const OutlineInputBorder(),
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, ''),
            child: const Text('Xoá key'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Huỷ'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, controller.text),
            child: const Text('Lưu'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (key == null) return;
    await appSettings.setKey(provider, key);
    setState(() => _testResult = null);
  }

  Future<void> _editCustomModel(AiProvider provider) async {
    final controller = TextEditingController(
      text: appSettings.modelFor(provider),
    );
    final model = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Model khác'),
        content: TextField(
          controller: controller,
          autocorrect: false,
          decoration: const InputDecoration(
            hintText: 'vd. openai/gpt-5-mini',
            helperText: 'Tên model đúng như trang danh sách model',
            border: OutlineInputBorder(),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Huỷ'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, controller.text.trim()),
            child: const Text('Dùng'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (model != null && model.isNotEmpty) {
      appSettings.setModel(provider, model);
    }
  }

  Future<void> _editAiPrompt() async {
    final controller = TextEditingController(text: appSettings.aiPrompt);
    final prompt = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Prompt cho AI'),
        content: SizedBox(
          width: double.maxFinite,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'Prompt chỉ đạo cách AI dịch phụ đề. Bạn có thể sửa tiếp trên '
                  'nội dung hiện tại hoặc bấm Mặc định để khôi phục.',
                  style: TextStyle(fontSize: 13),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: controller,
                  autocorrect: false,
                  maxLines: 12,
                  minLines: 6,
                  keyboardType: TextInputType.multiline,
                  decoration: const InputDecoration(
                    hintText: 'Nhập prompt cho AI...',
                    border: OutlineInputBorder(),
                  ),
                ),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () {
              controller.text = kDefaultAiPrompt;
            },
            child: const Text('Mặc định'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Huỷ'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, controller.text.trim()),
            child: const Text('Lưu'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (prompt == null) return;
    if (prompt == kDefaultAiPrompt.trim() || prompt.isEmpty) {
      appSettings.resetAiPrompt();
    } else {
      appSettings.setAiPrompt(prompt);
    }
    if (mounted) {
      toast(context, 'Đã lưu prompt cho AI');
      setState(() => _testResult = null);
    }
  }

  String _summaryLabel(AiProvider translateProvider) {
    final sumProv = appSettings.summaryProviderFor(translateProvider);
    final id = appSettings.summaryModelFor(sumProv);
    final all = [...kSummaryModels, ...sumProv.models];
    final known = all.where((m) => m.id == id).firstOrNull?.name;
    final modelText = appSettings.summaryModel == AppSettings.kSameSummaryModel
        ? 'Giống model dịch (${known ?? id})'
        : (known != null ? '$known ($id)' : id);
    if (sumProv.id != translateProvider.id) {
      return '${sumProv.name} · $modelText';
    }
    return modelText;
  }

  Future<void> _chooseSummaryModel(AiProvider translateProvider) async {
    var engine = appSettings.summaryEngine;
    var selected = appSettings.summaryModel;
    final custom = TextEditingController(
      text: selected == AppSettings.kSameSummaryModel ? '' : selected,
    );
    final bothKeys =
        appSettings.openRouterKey.isNotEmpty && appSettings.vercelKey.isNotEmpty;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, update) {
          final activeProv =
              aiProviderById(engine) ?? translateProvider;
          final options = <OpenRouterModel>[
            ...kSummaryModels,
            for (final m in activeProv.models)
              if (!kSummaryModels.any((x) => x.id == m.id)) m,
          ];
          return AlertDialog(
            title: const Text('Model tóm tắt bối cảnh'),
            content: SizedBox(
              width: double.maxFinite,
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (bothKeys) ...[
                      DropdownButtonFormField<String>(
                        initialValue: engine,
                        decoration: const InputDecoration(
                          labelText: 'Nhà cung cấp tóm tắt',
                        ),
                        items: const [
                          DropdownMenuItem(
                            value: '',
                            child: Text('Theo nhà cung cấp đang dịch'),
                          ),
                          DropdownMenuItem(
                            value: 'openrouter',
                            child: Text('OpenRouter'),
                          ),
                          DropdownMenuItem(
                            value: 'vercel',
                            child: Text('Vercel AI Gateway'),
                          ),
                        ],
                        onChanged: (v) {
                          if (v != null) update(() => engine = v);
                        },
                      ),
                      const SizedBox(height: 8),
                    ],
                    RadioGroup<String>(
                      groupValue: selected,
                      onChanged: (v) {
                        if (v != null) {
                          update(() {
                            selected = v;
                            if (v != AppSettings.kSameSummaryModel) {
                              custom.text = v;
                            }
                          });
                        }
                      },
                      child: Column(
                        children: [
                          const RadioListTile<String>(
                            contentPadding: EdgeInsets.zero,
                            value: AppSettings.kSameSummaryModel,
                            title: Text('Giống model dịch'),
                            subtitle: Text('Dùng đúng model đang chọn để dịch'),
                          ),
                          for (final m in options)
                            RadioListTile<String>(
                              contentPadding: EdgeInsets.zero,
                              value: m.id,
                              title: Text(m.name),
                              subtitle: Text(m.note),
                            ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 8),
                    TextField(
                      controller: custom,
                      autocorrect: false,
                      decoration: const InputDecoration(
                        labelText: 'Hoặc gõ tên model khác',
                        hintText: 'vd. google/gemini-2.5-pro',
                        border: OutlineInputBorder(),
                      ),
                      onChanged: (v) => update(() {
                        selected = v.trim();
                      }),
                    ),
                  ],
                ),
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('Huỷ'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: const Text('Lưu'),
              ),
            ],
          );
        },
      ),
    );
    final typed = custom.text.trim();
    custom.dispose();
    if (ok != true || !mounted) return;
    appSettings.setSummaryEngine(engine);
    if (selected == AppSettings.kSameSummaryModel) {
      appSettings.setSummaryModel(AppSettings.kSameSummaryModel);
    } else {
      appSettings.setSummaryModel(typed.isNotEmpty ? typed : kDefaultSummaryModel);
    }
  }

  Future<void> _test(AiProvider provider) async {
    setState(() {
      _testing = true;
      _testResult = null;
    });
    final t = OpenRouterTranslator(
      provider: provider,
      apiKey: appSettings.keyFor(provider),
      model: appSettings.modelFor(provider),
      systemPrompt: appSettings.aiPrompt,
      retryDelay: const Duration(milliseconds: 500),
    );
    try {
      final out = await t.translateBatch([
        'お前、まだ起きてたのか？',
        '你别管我，我自己能行。',
      ], 'auto');
      _testResult =
          'Dịch thử:\n${out.map((l) => '• ${l ?? '(trống)'}').join('\n')}';
    } catch (e) {
      _testResult = 'Lỗi: $e';
    } finally {
      await t.dispose();
    }
    if (mounted) setState(() => _testing = false);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final provider = appSettings.aiProvider;
    final key = provider == null ? '' : appSettings.keyFor(provider);
    final model = provider == null ? '' : appSettings.modelFor(provider);
    final preset = provider?.models.where((m) => m.id == model).firstOrNull;
    return Scaffold(
      appBar: AppBar(title: const Text('Cách dịch')),
      body: ListView(
        children: [
          RadioGroup<String>(
            groupValue: appSettings.translateEngine,
            onChanged: (v) {
              if (v != null) appSettings.setTranslateEngine(v);
            },
            child: const Column(
              children: [
                RadioListTile(
                  value: 'device',
                  title: Text('Trên máy (Google ML Kit)'),
                  subtitle: Text('Miễn phí, không cần mạng, dịch khá cứng'),
                ),
                RadioListTile(
                  value: 'openrouter',
                  title: Text('OpenRouter (AI)'),
                  subtitle: Text(
                    'Dịch tự nhiên, hiểu ngữ cảnh. Cần key và mạng, '
                    'tốn rất ít tiền hoặc dùng model miễn phí',
                  ),
                ),
                RadioListTile(
                  value: 'vercel',
                  title: Text('Vercel AI Gateway (AI)'),
                  subtitle: Text(
                    'Cùng các model như OpenRouter, trả tiền qua Vercel. '
                    'Cần key AI Gateway và mạng',
                  ),
                ),
              ],
            ),
          ),
          if (provider != null) ...[
            SwitchListTile(
              title: const Text('Bối cảnh phim · Dịch kỹ'),
              subtitle: const Text(
                'Đợi tải hết âm thanh và nhận dạng xong toàn bộ lời thoại, '
                'tóm tắt bối cảnh (mặc định Gemini 2.5 Flash) rồi mới dịch bằng model dịch.',
              ),
              value: appSettings.filmPlanning,
              onChanged: (v) => appSettings.setAiOption('filmPlanning', v),
            ),
            if (appSettings.filmPlanning) ...[
              SwitchListTile(
                title: const Text('Duyệt tóm tắt trước khi dịch'),
                subtitle: const Text(
                  'Sau khi tóm tắt xong, tạm dừng cho bạn xem, sửa tên/xưng hô '
                  'rồi bấm Duyệt mới gửi câu đi dịch.',
                ),
                value: appSettings.contextApproval,
                onChanged: (v) => appSettings.setAiOption('contextApproval', v),
              ),
              ListTile(
                leading: const Icon(Icons.auto_awesome_outlined),
                title: const Text('Model tóm tắt bối cảnh'),
                subtitle: Text(_summaryLabel(provider)),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => _chooseSummaryModel(provider),
              ),
            ],
            SwitchListTile(
              title: const Text('Dùng nhà cung cấp dự phòng'),
              subtitle: const Text(
                'Khi gặp lỗi 429, gửi câu sang OpenRouter hoặc Vercel nếu bạn đã lưu cả hai key.',
              ),
              value: appSettings.aiFallback,
              onChanged: (v) => appSettings.setAiOption('aiFallback', v),
            ),
            SwitchListTile(
              title: const Text('Tự kiểm bản dịch'),
              subtitle: const Text(
                'Rà lại tên, xưng hô và nghĩa. Tốn thêm một lượt AI mỗi nhóm câu.',
              ),
              value: appSettings.aiReview,
              onChanged: (v) => appSettings.setAiOption('aiReview', v),
            ),
            const Divider(),
            ListTile(
              leading: const Icon(Icons.key),
              title: Text('Key ${provider.name}'),
              subtitle: Text(
                key.isEmpty
                    ? 'Chưa có key: chưa dịch bằng ${provider.name} được'
                    : '…${key.substring(key.length < 4 ? 0 : key.length - 4)}',
                style: key.isEmpty
                    ? const TextStyle(color: Colors.orange)
                    : null,
              ),
              trailing: const Icon(Icons.edit),
              onTap: () => _editKey(provider),
            ),
            if (provider == kVercel) VercelCreditsPanel(apiKey: key),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
              child: Text('Model', style: theme.textTheme.titleSmall),
            ),
            RadioGroup<String>(
              groupValue: preset?.id ?? '',
              onChanged: (v) {
                if (v != null) appSettings.setModel(provider, v);
              },
              child: Column(
                children: [
                  for (final m in provider.models)
                    RadioListTile(
                      value: m.id,
                      title: Text(m.name),
                      subtitle: Text(m.note),
                    ),
                ],
              ),
            ),
            ListTile(
              leading: Icon(
                preset == null
                    ? Icons.radio_button_checked
                    : Icons.radio_button_unchecked,
                color: preset == null ? theme.colorScheme.primary : null,
              ),
              title: const Text('Model khác…'),
              subtitle: Text(preset == null ? model : 'Gõ tên model bất kỳ'),
              onTap: () => _editCustomModel(provider),
            ),
            const Divider(),
            ListTile(
              leading: const Icon(Icons.edit_note),
              title: const Text('Prompt cho AI'),
              subtitle: Text(
                appSettings.customAiPrompt.isNotEmpty
                    ? 'Đã tùy chỉnh prompt (chạm để xem / sửa)'
                    : 'Mặc định (chạm để xem / sửa tiếp trên prompt cũ)',
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
              trailing: const Icon(Icons.edit),
              onTap: _editAiPrompt,
            ),
            Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  FilledButton.tonalIcon(
                    onPressed: key.isEmpty || _testing
                        ? null
                        : () => _test(provider),
                    icon: _testing
                        ? const SizedBox.square(
                            dimension: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.translate),
                    label: const Text('Dịch thử'),
                  ),
                  if (_testResult != null) ...[
                    const SizedBox(height: 8),
                    SelectableText(_testResult!),
                  ],
                  const SizedBox(height: 12),
                  Text(
                    'Câu được gom thành từng đoạn khoảng 1.500 chữ (không cắt '
                    'ngang câu), gửi 3 đoạn cùng lúc, kèm vài câu trước đó để '
                    'giữ mạch và cách xưng hô. Đoạn lỗi mạng tự thử lại; hết '
                    'tiền hoặc sai key thì tự chuyển sang dịch trên máy. Chi '
                    'tiết từng lần gửi có trong Nhật ký lỗi.',
                    style: theme.textTheme.bodySmall,
                  ),
                ],
              ),
            ),
          ] else ...[
            const Divider(),
            ListTile(
              leading: const Icon(Icons.edit_note),
              title: const Text('Prompt cho AI'),
              subtitle: Text(
                appSettings.customAiPrompt.isNotEmpty
                    ? 'Đã tùy chỉnh prompt (áp dụng khi dùng OpenRouter / Vercel)'
                    : 'Mặc định (áp dụng khi dùng OpenRouter / Vercel)',
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
              trailing: const Icon(Icons.edit),
              onTap: _editAiPrompt,
            ),
          ],
        ],
      ),
    );
  }
}

/// One-line summary for the Settings list.
String translationSummary() {
  final p = appSettings.aiProvider;
  if (p == null) return 'Trên máy (Google ML Kit)';
  if (appSettings.keyFor(p).isEmpty) {
    return '${p.name} · chưa có key, đang dùng dịch trên máy';
  }
  final id = appSettings.modelFor(p);
  final m = p.models.where((x) => x.id == id).firstOrNull;
  return '${p.name} · ${m?.name ?? id}';
}
