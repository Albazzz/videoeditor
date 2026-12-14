import 'package:flutter/material.dart';

import '../services/active_work.dart';
import '../services/app_settings.dart';
import '../services/openrouter_translator.dart';
import '../services/subtitle_session.dart';
import 'common.dart';
import 'summary_config_dialog.dart';

/// Opens a sheet showing the generated film context so the user can review,
/// edit names/pronouns, optionally re-summarize with another model, and press
/// Approve before lines are sent for translation.
Future<void> showContextApproval(
  BuildContext context,
  SubtitleSession session, {
  String title = '',
}) => showModalBottomSheet<void>(
  context: context,
  isScrollControlled: true,
  showDragHandle: true,
  builder: (_) => _ContextApprovalSheet(session: session, title: title),
);

class _ContextApprovalSheet extends StatefulWidget {
  const _ContextApprovalSheet({required this.session, required this.title});
  final SubtitleSession session;
  final String title;

  @override
  State<_ContextApprovalSheet> createState() => _ContextApprovalSheetState();
}

class _ContextApprovalSheetState extends State<_ContextApprovalSheet> {
  late final TextEditingController _controller = TextEditingController(
    text: widget.session.filmContext,
  );
  late String _summaryModel = widget.session.configuredSummaryModel.isNotEmpty
      ? widget.session.configuredSummaryModel
      : kDefaultSummaryModel;
  String _lastSeenContext = '';
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _lastSeenContext = widget.session.filmContext;
    widget.session.addListener(_onSession);
  }

  @override
  void dispose() {
    widget.session.removeListener(_onSession);
    _controller.dispose();
    super.dispose();
  }

  void _onSession() {
    if (!mounted) return;
    if (widget.session.filmContext != _lastSeenContext && !_busy) {
      _lastSeenContext = widget.session.filmContext;
      _controller.text = _lastSeenContext;
    }
    setState(() {});
  }

  Future<void> _resummarize({SummaryConfigResult? picked}) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final target = appSettings.resolveSummaryTarget();
      final useModel = picked?.model ?? target?.model ?? _summaryModel;
      final useEndpoint = picked != null
          ? (picked.engineId == kCustomSummaryEngine ? picked.endpoint : '')
          : (target?.isCustom == true ? target!.endpoint : '');
      await widget.session.resummarize(
        modelOverride: useModel,
        providerOverride: picked?.provider ?? target?.provider,
        apiKeyOverride: picked?.apiKey ?? target?.apiKey,
        endpointOverride: useEndpoint,
        promptOverride: appSettings.summaryPrompt,
      );
      if (!mounted) return;
      _summaryModel = widget.session.summaryModelUsed.isNotEmpty
          ? widget.session.summaryModelUsed
          : useModel;
      _lastSeenContext = widget.session.filmContext;
      _controller.text = _lastSeenContext;
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _pickSummaryModel() async {
    final chosen = await showSummaryConfigDialog(
      context,
      confirmLabel: 'Tóm tắt bằng model này',
    );
    if (chosen == null || !mounted) return;
    setState(() => _summaryModel = chosen.model);
    await _resummarize(picked: chosen);
  }

  Future<void> _editSummaryPrompt() async {
    await showSummaryPromptDialog(context);
  }

  Future<void> _approve({bool skip = false}) async {
    final value = skip ? '' : _controller.text.trim();
    widget.session.approveContext(value);
    await ActiveWork.persist(widget.session.videoId);
    if (!mounted) return;
    toast(context, 'Đã duyệt bối cảnh, bắt đầu gửi dịch');
    Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.session;
    final theme = Theme.of(context);
    final used = s.summaryModelUsed.isNotEmpty
        ? s.summaryModelUsed
        : _summaryModel;
    final translateModel = s.translatorModelName;
    final linesCount = s.cues.where((c) => c.source.isNotEmpty).length;
    return SafeArea(
      child: Padding(
        padding: EdgeInsets.fromLTRB(
          16,
          0,
          16,
          MediaQuery.viewInsetsOf(context).bottom + 16,
        ),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                'Duyệt bối cảnh trước khi dịch',
                style: theme.textTheme.titleLarge,
              ),
              if (widget.title.isNotEmpty) ...[
                const SizedBox(height: 2),
                Text(
                  widget.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodySmall,
                ),
              ],
              const SizedBox(height: 8),
              Text(
                'Đã nhận dạng xong $linesCount câu · Tóm tắt: $used'
                '${translateModel.isEmpty ? '' : ' · Dịch bằng: $translateModel'}',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.primary,
                ),
              ),
              if (s.summaryNote.isNotEmpty) ...[
                const SizedBox(height: 6),
                Text(
                  s.summaryNote,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.error,
                  ),
                ),
              ],
              const SizedBox(height: 10),
              TextField(
                controller: _controller,
                enabled: !_busy,
                minLines: 6,
                maxLines: 14,
                decoration: const InputDecoration(
                  labelText: 'Bối cảnh & nội dung phim (có thể sửa trước khi dịch)',
                  hintText:
                      'Tóm tắt bối cảnh phim và nội dung chính của phim…',
                  border: OutlineInputBorder(),
                ),
              ),
              if (_busy) ...[
                const SizedBox(height: 6),
                const LinearProgressIndicator(),
              ],
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  OutlinedButton.icon(
                    onPressed: _busy ? null : _resummarize,
                    icon: const Icon(Icons.refresh),
                    label: const Text('Tóm tắt lại'),
                  ),
                  OutlinedButton.icon(
                    onPressed: _busy ? null : _pickSummaryModel,
                    icon: const Icon(Icons.auto_awesome_outlined),
                    label: const Text('Đổi model/nguồn tóm tắt…'),
                  ),
                  OutlinedButton.icon(
                    onPressed: _busy ? null : _editSummaryPrompt,
                    icon: const Icon(Icons.edit_note_outlined),
                    label: const Text('Prompt tóm tắt…'),
                  ),
                  TextButton(
                    onPressed: _busy ? null : () => _approve(skip: true),
                    child: const Text('Dịch không cần bối cảnh'),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              FilledButton.icon(
                onPressed: _busy ? null : () => _approve(),
                icon: const Icon(Icons.check_circle_outline),
                label: const Text('Duyệt & Bắt đầu dịch'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
