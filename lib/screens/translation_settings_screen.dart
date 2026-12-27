import 'package:flutter/material.dart';

import '../services/ai_work.dart';
import '../services/app_settings.dart';
import '../services/openrouter_translator.dart';
import '../services/translator.dart';
import '../widgets/common.dart';
import '../widgets/summary_config_dialog.dart';
import '../widgets/vercel_credits.dart';
import 'ai_work_settings_screen.dart';

/// Chooses between the offline translator and a language model on an AI
/// service (OpenRouter, Vercel AI Gateway), with the user's own key.
class TranslationSettingsScreen extends StatefulWidget {
  const TranslationSettingsScreen({super.key, this.pageOnly = false});

  final bool pageOnly;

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

  Future<void> _choosePageSource() async {
    final source = await showDialog<String>(
      context: context,
      builder: (ctx) => SimpleDialog(
        title: const Text('Nguồn dịch trang web'),
        children: [
          for (final (id, label) in [
            ('same', 'Theo nguồn dịch phụ đề'),
            ('device', 'Google ML Kit'),
            for (final p in kAiProviders) (p.id, p.name),
          ])
            SimpleDialogOption(
              onPressed: () => Navigator.pop(ctx, id),
              child: Text(label),
            ),
        ],
      ),
    );
    if (source != null) appSettings.setPageTranslateEngine(source);
  }

  List<Widget> _pageOptions(AiProvider? subtitleProvider) {
    final target = appSettings.pageAiProvider;
    return [
      if (widget.pageOnly) _workSettingsTile(only: AiWork.page),
      ListTile(
        leading: const Icon(Icons.language),
        title: const Text('Nguồn dịch trang web'),
        subtitle: Text(
          target?.name ??
              (appSettings.pageTranslateEngine == 'device'
                  ? 'Google ML Kit'
                  : 'Theo nguồn dịch phụ đề'),
        ),
        trailing: const Icon(Icons.chevron_right),
        onTap: _choosePageSource,
      ),
      if (target != null &&
          (widget.pageOnly || target != subtitleProvider)) ...[
        ..._buildKeyTiles(target, showCredits: false),
        ListTile(
          title: const Text('Model dịch trang'),
          subtitle: Text(appSettings.modelFor(target)),
          trailing: const Icon(Icons.edit),
          onTap: () => _editCustomModel(target),
        ),
      ],
    ];
  }

  Widget _workSettingsTile({AiWork? only}) => ListTile(
    leading: const Icon(Icons.tune),
    title: Text(only == null ? 'Phân công AI' : 'Model riêng cho dịch trang'),
    subtitle: only == null
        ? const Text('Chọn nguồn và model theo công việc')
        : null,
    trailing: const Icon(Icons.chevron_right),
    onTap: () => Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => AiWorkSettingsScreen(only: only)),
    ),
  );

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

  Future<void> _editExtraKeys(AiProvider provider) async {
    final controller = TextEditingController(
      text: appSettings.extraKeysFor(provider).join('\n'),
    );
    final raw = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Key phụ ${provider.name}'),
        content: SizedBox(
          width: double.maxFinite,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'Dán thêm nhiều key (mỗi dòng 1 key) để chia tải song song và '
                'tự động chuyển khi gặp giới hạn 429 hoặc hết tín dụng.',
              ),
              const SizedBox(height: 12),
              TextField(
                controller: controller,
                autocorrect: false,
                enableSuggestions: false,
                minLines: 3,
                maxLines: 7,
                keyboardType: TextInputType.multiline,
                decoration: InputDecoration(
                  hintText: '${provider.keyHint}\n${provider.keyHint}',
                  border: const OutlineInputBorder(),
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, ''),
            child: const Text('Xoá hết'),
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
    if (raw == null) return;
    await appSettings.setExtraKeys(
      provider,
      AppSettings.parseKeyList(raw),
    );
    if (mounted) setState(() => _testResult = null);
  }

  String _maskKey(String key) =>
      '…${key.substring(key.length < 4 ? 0 : key.length - 4)}';

  Future<String?> _pickPriority(
    String title,
    String selected,
    List<(String, String)> choices,
  ) => showDialog<String>(
    context: context,
    builder: (ctx) => SimpleDialog(
      title: Text(title),
      children: [
        for (final (id, label) in choices)
          SimpleDialogOption(
            onPressed: () => Navigator.pop(ctx, id),
            child: Row(
              children: [
                Icon(
                  id == selected
                      ? Icons.radio_button_checked
                      : Icons.radio_button_unchecked,
                  size: 20,
                ),
                const SizedBox(width: 12),
                Expanded(child: Text(label)),
              ],
            ),
          ),
      ],
    ),
  );

  Widget _providerPriority() {
    final preferred = appSettings.preferredAiProvider;
    return ListTile(
      leading: const Icon(Icons.swap_vert),
      title: const Text('Nhà cung cấp ưu tiên'),
      subtitle: Text(preferred?.name ?? 'Tự động'),
      trailing: const Icon(Icons.chevron_right),
      onTap: () async {
        final picked = await _pickPriority(
          'Nhà cung cấp ưu tiên',
          preferred?.id ?? '',
          [('', 'Tự động'), for (final p in kAiProviders) (p.id, p.name)],
        );
        if (picked != null) {
          appSettings.setPreferredAiProvider(aiProviderById(picked));
        }
      },
    );
  }

  String _keyLabel(AiProvider provider, String key) {
    final type = key == appSettings.keyFor(provider)
        ? 'Key chính'
        : 'Key phụ ${appSettings.extraKeysFor(provider).indexOf(key) + 1}';
    final state = appSettings.isAiKeyEnabled(key) ? '' : ' (đang tắt)';
    return '$type ${_maskKey(key)}$state';
  }

  Widget _keyPriority(AiProvider provider, List<String> keys) {
    final preferred = appSettings.preferredAiKeyFor(provider, includeDisabled: true);
    return ListTile(
      leading: const Icon(Icons.swap_vert),
      title: Text('Key ưu tiên ${provider.name}'),
      subtitle: Text(preferred == null ? 'Tự động' : _keyLabel(provider, preferred)),
      trailing: const Icon(Icons.chevron_right),
      onTap: () async {
        final picked = await _pickPriority(
          'Key ưu tiên ${provider.name}',
          preferred ?? '',
          [('', 'Tự động'), for (final key in keys) (key, _keyLabel(provider, key))],
        );
        if (picked != null) appSettings.setPreferredAiKey(provider, picked);
      },
    );
  }

  List<Widget> _buildKeyTiles(AiProvider target, {bool showCredits = true}) {
    final primary = appSettings.keyFor(target);
    final extras = appSettings.extraKeysFor(target);
    final total = appSettings.allKeysFor(target).length;
    final keys = appSettings.allKeysFor(target, includeDisabled: true);
    return [
      ListTile(
        leading: const Icon(Icons.key),
        title: Text('Key ${target.name}'),
        subtitle: Text(
          total == 0
              ? primary.isEmpty && extras.isEmpty
                    ? 'Chưa có key để dịch bằng ${target.name}'
                    : 'Tất cả key ${target.name} đang tắt'
              : primary.isEmpty
              ? '$total key phụ đang bật'
              : '${_maskKey(primary)}${extras.isEmpty ? '' : ' · +${extras.length} key phụ'}',
          style: total == 0 ? const TextStyle(color: Colors.orange) : null,
        ),
        trailing: const Icon(Icons.edit),
        onTap: () => _editKey(target),
      ),
      if (primary.isNotEmpty)
        SwitchListTile(
          value: appSettings.isAiKeyEnabled(primary),
          onChanged: (on) => appSettings.setAiKeyEnabled(primary, on),
          title: Text('Bật key chính ${target.name}'),
          subtitle: Text(_maskKey(primary)),
        ),
      ListTile(
        leading: const Icon(Icons.vpn_key_outlined),
        title: Text('Key phụ ${target.name} (song song)'),
        subtitle: Text(
          extras.isEmpty
              ? 'Thêm 1 hoặc nhiều key để tăng tốc & giảm lỗi 429'
              : '${extras.length} key phụ · nhấn để dán/sửa (1 dòng/key)',
        ),
        trailing: const Icon(Icons.playlist_add),
        onTap: () => _editExtraKeys(target),
      ),
      for (var i = 0; i < extras.length; i++)
        ListTile(
          title: Text('Key phụ ${i + 1} ${target.name}'),
          subtitle: Text(_maskKey(extras[i])),
          trailing: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Switch(
                value: appSettings.isAiKeyEnabled(extras[i]),
                onChanged: (on) => appSettings.setAiKeyEnabled(extras[i], on),
              ),
              IconButton(
                tooltip: 'Xoá key phụ ${i + 1}',
                icon: const Icon(Icons.delete_outline),
                onPressed: () async {
                  final next = List<String>.of(extras)..removeAt(i);
                  await appSettings.setExtraKeys(target, next);
                  if (mounted) setState(() => _testResult = null);
                },
              ),
            ],
          ),
        ),
      if (keys.isNotEmpty) _keyPriority(target, keys),
      if (showCredits && target == kVercel)
        VercelCreditsPanel(apiKey: appSettings.allKeysFor(kVercel).firstOrNull ?? ''),
    ];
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

  Future<void> _chooseSummaryModel() async {
    final chosen = await showSummaryConfigDialog(context);
    if (chosen != null && mounted) {
      toast(context, 'Đã lưu cài đặt tóm tắt: ${summaryConfigLabel()}');
      setState(() => _testResult = null);
    }
  }

  Future<void> _editSummaryPrompt() async {
    final saved = await showSummaryPromptDialog(context);
    if (saved && mounted) {
      setState(() => _testResult = null);
    }
  }

  Future<void> _test() async {
    final slots = appSettings.translationSlots();
    final configured = appSettings.aiWorkProfile(AiWork.subtitles) != null;
    if (!configured && slots.isEmpty) return;
    setState(() {
      _testing = true;
      _testResult = null;
    });
    final first = slots.firstOrNull;
    final t = configured
        ? Translator.create(force: true)
        : OpenRouterTranslator(
            keyEnabled: appSettings.isAiKeyEnabled,
            slotPriority: appSettings.aiTranslationPriority,
            provider: first!.provider,
            apiKey: first.apiKey,
            model: first.model,
            slots: slots,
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
    final model = provider == null ? '' : appSettings.modelFor(provider);
    final preset = provider?.models.where((m) => m.id == model).firstOrNull;
    if (widget.pageOnly) {
      return Scaffold(
        appBar: AppBar(title: const Text('Dịch trang web')),
        body: ListView(children: _pageOptions(provider)),
      );
    }
    return Scaffold(
      appBar: AppBar(title: const Text('Cách dịch')),
      body: ListView(
        children: [
          _workSettingsTile(),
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
          const Divider(),
          ..._pageOptions(provider),
          const Divider(),
          if (appSettings.summaryKey.isNotEmpty)
            SwitchListTile(
              title: const Text('Bật key tóm tắt nguồn riêng'),
              subtitle: Text(_maskKey(appSettings.summaryKey)),
              value: appSettings.isAiKeyEnabled(appSettings.summaryKey),
              onChanged: (on) =>
                  appSettings.setAiKeyEnabled(appSettings.summaryKey, on),
            ),
          SwitchListTile(
            title: const Text('Tóm tắt phim trước khi dịch'),
            subtitle: const Text(
              'Tóm tắt bối cảnh, nội dung và xưng hô của phim từ lời thoại '
              'rồi mới dịch.',
            ),
            value: appSettings.filmPlanning,
            onChanged: (v) => appSettings.setAiOption('filmPlanning', v),
          ),
          if (appSettings.filmPlanning) ...[
            SwitchListTile(
              title: const Text('Duyệt tóm tắt trước khi dịch'),
              subtitle: const Text(
                'Sau khi tóm tắt xong, tạm dừng cho bạn xem, chỉnh sửa '
                'rồi bấm Duyệt mới gửi câu đi dịch.',
              ),
              value: appSettings.contextApproval,
              onChanged: (v) => appSettings.setAiOption('contextApproval', v),
            ),
            SwitchListTile(
              title: const Text('Tóm tắt sớm sau 5 phút lời thoại'),
              subtitle: const Text(
                'Có câu dịch sớm hơn vì không đợi nghe hết phim, nhưng tóm '
                'tắt chỉ biết đoạn đầu. Nghe xong mà bạn chưa duyệt thì tóm '
                'tắt lại theo cả phim.',
              ),
              value: appSettings.earlySummary,
              onChanged: (v) => appSettings.setAiOption('earlySummary', v),
            ),
            ListTile(
              leading: const Icon(Icons.auto_awesome_outlined),
              title: const Text('Nguồn & model tóm tắt phim'),
              subtitle: Text(summaryConfigLabel()),
              trailing: const Icon(Icons.chevron_right),
              onTap: _chooseSummaryModel,
            ),
            ListTile(
              leading: const Icon(Icons.edit_note_outlined),
              title: const Text('Prompt tóm tắt phim'),
              subtitle: Text(
                appSettings.customSummaryPrompt.trim().isEmpty
                    ? 'Đang dùng mặc định (bối cảnh & nội dung phim)'
                    : 'Đang dùng prompt tuỳ chỉnh',
              ),
              trailing: const Icon(Icons.chevron_right),
              onTap: _editSummaryPrompt,
            ),
          ],
          if (provider != null) ...[
            SwitchListTile(
              title: const Text('Dùng song song cả OpenRouter & Vercel'),
              subtitle: const Text(
                'Chia tải qua các key đang bật. Nguồn và key ưu tiên được dùng trước khi rảnh.',
              ),
              value: appSettings.aiParallelProviders,
              onChanged: (v) => appSettings.setAiOption('aiParallelProviders', v),
            ),
            if (!appSettings.aiParallelProviders)
              SwitchListTile(
                title: const Text('Dùng nhà cung cấp dự phòng'),
                subtitle: const Text(
                  'Khi gặp lỗi 429, gửi câu sang OpenRouter hoặc Vercel nếu bạn đã lưu cả hai key.',
                ),
                value: appSettings.aiFallback,
                onChanged: (v) => appSettings.setAiOption('aiFallback', v),
              ),
            if (appSettings.aiParallelProviders || appSettings.aiFallback)
              _providerPriority(),
            SwitchListTile(
              title: const Text('Tự kiểm bản dịch'),
              subtitle: const Text(
                'Rà lại tên, xưng hô và nghĩa. Tốn thêm một lượt AI mỗi nhóm câu.',
              ),
              value: appSettings.aiReview,
              onChanged: (v) => appSettings.setAiOption('aiReview', v),
            ),
            const Divider(),
            ..._buildKeyTiles(provider),
            const Divider(),
            ..._buildKeyTiles(provider == kVercel ? kOpenRouter : kVercel),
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
                    onPressed:
                        !appSettings.hasAiWorkKeys(AiWork.subtitles) || _testing
                        ? null
                        : _test,
                    icon: _testing
                        ? const SizedBox.square(
                            dimension: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.translate),
                    label: const Text('Dịch thử'),
                  ),
                  TextButton(
                    onPressed: () => Navigator.push(
                      context,
                      MaterialPageRoute(
                        builder: (_) =>
                            const AiWorkSettingsScreen(only: AiWork.tags),
                      ),
                    ),
                    child: const Text('Cấu hình và thử làm tag'),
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
            for (final p in kAiProviders)
              ..._buildKeyTiles(p, showCredits: false),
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
  if (appSettings.aiWorkProfile(AiWork.subtitles) case final profile?) {
    final source = aiProviderById(profile.provider)?.name ?? profile.provider;
    return '$source · ${profile.model}';
  }
  final p = appSettings.translationPrimaryProvider;
  if (p == null) return 'Trên máy (Google ML Kit)';
  final slots = appSettings.translationSlots();
  if (slots.isEmpty) {
    return '${p.name} · chưa có key, đang dùng dịch trên máy';
  }
  final id = appSettings.modelFor(p);
  final m = p.models.where((x) => x.id == id).firstOrNull;
  final name = m?.name ?? id;
  if (appSettings.aiParallelProviders &&
      appSettings.allKeysFor(kOpenRouter).isNotEmpty &&
      appSettings.allKeysFor(kVercel).isNotEmpty) {
    final preferred = appSettings.preferredAiProvider;
    return 'OpenRouter + Vercel (${slots.length} key) · '
        '${preferred == null ? name : 'ưu tiên ${preferred.name}'}';
  }
  final countSuffix = slots.length > 1 ? ' (${slots.length} key)' : '';
  return '${p.name}$countSuffix · $name';
}
