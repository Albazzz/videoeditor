import 'dart:async';
import 'package:flutter/material.dart';
import '../models/cue.dart';
import '../services/app_settings.dart';
import '../services/openrouter_translator.dart';
import '../services/subtitle_revision.dart';
import '../services/translator.dart';
import 'common.dart';

Future<void> showSubtitleRevision(
  BuildContext context, {
  required String videoId,
  required String language,
  required List<Cue> Function() currentCues,
  required Future<void> Function(List<Cue>) onApply,
  Future<void> Function(String contextText)? onContextChanged,
  int? initialIndex,
  Cue? initialCue,
  bool onlyMissing = false,
  String filmContext = '',
  String title = '',
  bool all = false,
}) => showModalBottomSheet<void>(
  context: context,
  isScrollControlled: true,
  showDragHandle: true,
  builder: (_) => _RevisionSheet(
    videoId: videoId,
    language: language,
    currentCues: currentCues,
    onApply: onApply,
    onContextChanged: onContextChanged,
    initialIndex: initialIndex,
    initialCue: initialCue,
    onlyMissing: onlyMissing,
    filmContext: filmContext,
    title: title,
    all: all,
  ),
);

class _RevisionSheet extends StatefulWidget {
  const _RevisionSheet({
    required this.videoId,
    required this.language,
    required this.currentCues,
    required this.onApply,
    this.onContextChanged,
    this.initialIndex,
    this.initialCue,
    this.onlyMissing = false,
    required this.filmContext,
    this.title = '',
    required this.all,
  });
  final String videoId, language, filmContext, title;
  final bool all;

  /// Opened from "N câu chưa dịch": only those lines, never the rest.
  final bool onlyMissing;
  final List<Cue> Function() currentCues;
  final Future<void> Function(List<Cue>) onApply;
  final Future<void> Function(String)? onContextChanged;
  final int? initialIndex;
  final Cue? initialCue;
  @override
  State<_RevisionSheet> createState() => _RevisionSheetState();
}

class _RevisionSheetState extends State<_RevisionSheet> {
  late final List<Cue> _basis;
  int? get _initialIndex => widget.initialCue == null
      ? widget.initialIndex
      : _basis.indexWhere(
          (c) =>
              c.start == widget.initialCue!.start &&
              c.end == widget.initialCue!.end &&
              c.source == widget.initialCue!.source,
        );
  final _instruction = TextEditingController();
  late final _filmContext = TextEditingController(text: widget.filmContext);
  late final _from = TextEditingController(text: '${(_initialIndex ?? 0) + 1}');
  late final _to = TextEditingController(text: '${(_initialIndex ?? 0) + 1}');
  // Lines still in the original language (translation failed or timed
  // out). Re-translating the whole film by mistake costs money and replaces
  // good lines, so these come first when there are any.
  static List<int> _missingIn(List<Cue> cues) => [
    for (var i = 0; i < cues.length; i++)
      if (cues[i].source.isNotEmpty && cues[i].text == cues[i].source) i,
  ];
  late final int _missingCount = _missingIn(_basis).length;
  late String _scope = widget.all
      ? 'all'
      : widget.onlyMissing
      ? 'missing'
      : _initialIndex != null
      ? 'one'
      : _missingCount > 0
      ? 'missing'
      : 'all';
  late String _summaryModel = () {
    final p = appSettings.aiProvider;
    return p == null ? kDefaultSummaryModel : appSettings.summaryModelFor(p);
  }();
  Translator? _translator;
  CueRevision? _draft;
  String? _error;
  bool _busy = false, _summarizing = false, _applied = false;
  int _done = 0;

  @override
  void initState() {
    super.initState();
    _basis = List.of(widget.currentCues());
  }

  @override
  void dispose() {
    unawaited(_translator?.dispose());
    _instruction.dispose();
    _filmContext.dispose();
    _from.dispose();
    _to.dispose();
    super.dispose();
  }

  Future<void> _summarizeContext({String? modelOverride}) async {
    if (_busy || _summarizing) return;
    if (!appSettings.useCloud) {
      setState(
        () => _error =
            'Chọn OpenRouter hoặc Vercel và nhập key trong Cài đặt dịch để tóm tắt bối cảnh.',
      );
      return;
    }
    final cues = widget.currentCues();
    final lines = [
      for (final c in cues)
        if (c.source.trim().isNotEmpty) c.source.trim(),
    ];
    if (lines.isEmpty) {
      setState(() => _error = 'Chưa có lời gốc để tóm tắt.');
      return;
    }
    final t = Translator.create(force: true, videoId: widget.videoId);
    if (t is! OpenRouterTranslator) {
      await t.dispose();
      return;
    }
    setState(() {
      _summarizing = true;
      _error = null;
    });
    try {
      final text = await t.summarize(
        widget.title,
        '',
        lines,
        modelOverride: modelOverride ?? _summaryModel,
        fresh: true,
      );
      if (mounted && text.isNotEmpty) {
        _filmContext.text = text;
        if (modelOverride != null) _summaryModel = modelOverride;
        await widget.onContextChanged?.call(text);
      }
    } catch (e) {
      if (mounted) setState(() => _error = 'Chưa tóm tắt được: $e');
    } finally {
      await t.dispose();
      if (mounted) setState(() => _summarizing = false);
    }
  }

  Future<void> _pickSummaryModel() async {
    final provider = appSettings.aiProvider;
    final options = <OpenRouterModel>[
      ...kSummaryModels,
      if (provider != null)
        for (final m in provider.models)
          if (!kSummaryModels.any((x) => x.id == m.id)) m,
    ];
    final custom = TextEditingController(text: _summaryModel);
    var selected = _summaryModel;
    final chosen = await showDialog<String>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, update) => AlertDialog(
          title: const Text('Chọn model tóm tắt'),
          content: SizedBox(
            width: double.maxFinite,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  RadioGroup<String>(
                    groupValue: selected,
                    onChanged: (v) {
                      if (v != null) {
                        update(() {
                          selected = v;
                          custom.text = v;
                        });
                      }
                    },
                    child: Column(
                      children: [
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
                      labelText: 'Hoặc nhập model khác',
                      border: OutlineInputBorder(),
                    ),
                    onChanged: (v) => selected = v.trim(),
                  ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Huỷ'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, custom.text.trim()),
              child: const Text('Tóm tắt bằng model này'),
            ),
          ],
        ),
      ),
    );
    custom.dispose();
    if (chosen == null || chosen.isEmpty || !mounted) return;
    await _summarizeContext(modelOverride: chosen);
  }

  Future<void> _generate() async {
    if (_busy) return;
    if (!appSettings.useCloud) {
      setState(
        () => _error =
            'Chọn OpenRouter hoặc Vercel và nhập key trong Cài đặt dịch để yêu cầu AI dịch lại.',
      );
      return;
    }
    final whole = _scope == 'all' || _scope == 'missing';
    final cues = List.of(whole ? widget.currentCues() : _basis);
    final List<int> indices;
    if (_scope == 'missing') {
      indices = _missingIn(cues);
      if (indices.isEmpty) {
        setState(() => _error = 'Không còn câu nào chưa dịch.');
        return;
      }
    } else {
      final from = _scope == 'all' ? 0 : (int.tryParse(_from.text) ?? 0) - 1;
      final to = _scope == 'all'
          ? cues.length - 1
          : _scope == 'one'
          ? from
          : (int.tryParse(_to.text) ?? 0) - 1;
      if (from < 0 || to < from || to >= cues.length) {
        setState(() => _error = 'Số câu không hợp lệ (1–${cues.length}).');
        return;
      }
      indices = [for (var i = from; i <= to; i++) i];
    }
    final first = indices.first;
    final nearby = [
      for (var i = (first - 4).clamp(0, cues.length); i < first; i++)
        (cues[i].source, cues[i].text),
    ];
    final editedContext = _filmContext.text.trim();
    if (editedContext != widget.filmContext.trim()) {
      await widget.onContextChanged?.call(editedContext);
    }
    final translator = Translator.create(
      force: true,
      videoId: widget.videoId,
      additionalInstruction: _instruction.text.trim(),
      filmContext: editedContext,
      contextBefore: nearby,
    );
    _translator = translator;
    setState(() {
      _busy = true;
      _done = 0;
      _error = null;
      _draft = null;
      _applied = false;
    });
    try {
      final draft = await CueRevision.generate(
        videoId: widget.videoId,
        cues: cues,
        indices: indices,
        language: widget.language,
        translator: translator,
        onProgress: (n) {
          if (mounted) setState(() => _done = n);
        },
      );
      if (mounted) {
        setState(() {
          _draft = draft;
          _error = draft.skipped > 0
              ? '${draft.skipped} câu không dịch được (bị từ chối hoặc thiếu), '
                    'giữ nguyên bản cũ; các câu còn lại xem bên dưới.'
              : null;
        });
      }
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      await translator.dispose();
      if (mounted) {
        setState(() {
          _busy = false;
          _translator = null;
        });
      }
    }
  }

  Future<void> _apply({bool undo = false}) async {
    final draft = _draft;
    if (draft == null || _busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final next = draft.apply(
        widget.videoId,
        widget.currentCues(),
        undo: undo,
      );
      await widget.onApply(next);
      if (mounted) setState(() => _applied = !undo);
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final draft = _draft;
    return SafeArea(
      child: Padding(
        padding: EdgeInsets.fromLTRB(
          16,
          0,
          16,
          MediaQuery.viewInsetsOf(context).bottom + 16,
        ),
        child: SizedBox(
          height:
              (MediaQuery.sizeOf(context).height * .85 -
                      MediaQuery.viewInsetsOf(context).bottom -
                      16)
                  .clamp(80.0, MediaQuery.sizeOf(context).height),
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  'Dịch lại phụ đề',
                  style: Theme.of(context).textTheme.titleLarge,
                ),
                const SizedBox(height: 8),
                DropdownButtonFormField<String>(
                  initialValue: _scope,
                  decoration: const InputDecoration(labelText: 'Phạm vi'),
                  items: [
                    if (_missingCount > 0 || _scope == 'missing')
                      DropdownMenuItem(
                        value: 'missing',
                        child: Text('Câu chưa dịch ($_missingCount)'),
                      ),
                    const DropdownMenuItem(
                      value: 'one',
                      child: Text('Một câu'),
                    ),
                    const DropdownMenuItem(
                      value: 'range',
                      child: Text('Một đoạn'),
                    ),
                    const DropdownMenuItem(
                      value: 'all',
                      child: Text('Toàn bộ phụ đề'),
                    ),
                  ],
                  onChanged: _busy
                      ? null
                      : (v) => setState(() {
                          _scope = v!;
                          _draft = null;
                        }),
                ),
                if (_scope == 'one' || _scope == 'range')
                  Row(
                    children: [
                      Expanded(
                        child: TextField(
                          controller: _from,
                          enabled: !_busy,
                          keyboardType: TextInputType.number,
                          decoration: InputDecoration(
                            labelText: _scope == 'one' ? 'Câu số' : 'Từ câu',
                          ),
                        ),
                      ),
                      if (_scope == 'range') ...[
                        const SizedBox(width: 12),
                        Expanded(
                          child: TextField(
                            controller: _to,
                            enabled: !_busy,
                            keyboardType: TextInputType.number,
                            decoration: const InputDecoration(
                              labelText: 'Đến câu',
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                if (_scope == 'all' || _scope == 'missing') ...[
                  const SizedBox(height: 8),
                  TextField(
                    controller: _filmContext,
                    enabled: !_busy && !_summarizing,
                    minLines: 3,
                    maxLines: 6,
                    maxLength: 2400,
                    decoration: const InputDecoration(
                      labelText: 'Bối cảnh phim (có thể sửa hoặc tóm tắt lại)',
                      hintText:
                          'Nhân vật, xưng hô, thuật ngữ…',
                      border: OutlineInputBorder(),
                    ),
                  ),
                  if (_summarizing) const LinearProgressIndicator(),
                  Wrap(
                    spacing: 8,
                    children: [
                      TextButton.icon(
                        onPressed: _busy || _summarizing
                            ? null
                            : () => _summarizeContext(),
                        icon: const Icon(Icons.auto_awesome_outlined, size: 18),
                        label: Text('Tóm tắt ($_summaryModel)'),
                      ),
                      TextButton(
                        onPressed: _busy || _summarizing
                            ? null
                            : _pickSummaryModel,
                        child: const Text('Đổi model tóm tắt…'),
                      ),
                    ],
                  ),
                ],
                TextField(
                  controller: _instruction,
                  enabled: !_busy,
                  maxLines: 2,
                  decoration: const InputDecoration(
                    labelText: 'Yêu cầu dịch lại',
                    hintText: 'Ví dụ: sát nghĩa hơn, đổi xưng hô thành anh–em',
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  'Giữ lời gốc, thời gian và mức độ diễn đạt; không nói giảm hay che lời tục.',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
                if (_busy) ...[
                  const LinearProgressIndicator(),
                  Text('Đã xử lý $_done câu…'),
                ],
                if (_error != null)
                  Text(
                    _error!,
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
                SizedBox(
                  height: draft == null ? 64 : 220,
                  child: draft == null
                      ? const Center(
                          child: Text(
                            'Tạo bản dịch mới để xem trước khi áp dụng.',
                          ),
                        )
                      : ListView.builder(
                          itemCount: draft.before.length,
                          itemBuilder: (_, i) => Padding(
                            padding: const EdgeInsets.symmetric(vertical: 10),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(formatTime(draft.before[i].start)),
                                SelectableText(
                                  'Gốc: ${draft.before[i].source}',
                                ),
                                SelectableText('Cũ: ${draft.before[i].text}'),
                                SelectableText(
                                  'Mới: ${draft.after[i].text}',
                                  style: TextStyle(
                                    color: Theme.of(
                                      context,
                                    ).colorScheme.primary,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                ),
                Wrap(
                  alignment: WrapAlignment.end,
                  spacing: 8,
                  children: [
                    if (_busy && _translator != null)
                      TextButton(
                        onPressed: () => _translator?.dispose(),
                        child: const Text('Huỷ dịch'),
                      ),
                    OutlinedButton(
                      onPressed: _busy ? null : _generate,
                      child: const Text('Tạo bản dịch mới'),
                    ),
                    if (draft != null)
                      FilledButton(
                        onPressed: _busy ? null : () => _apply(undo: _applied),
                        child: Text(_applied ? 'Hoàn tác' : 'Áp dụng'),
                      ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
