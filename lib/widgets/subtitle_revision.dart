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
  final _manager = SubtitleRevisionManager.instance;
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
  String? _localError;
  bool _summarizing = false, _applying = false, _starting = false;

  SubtitleRevisionJob? get _job => _manager.jobFor(widget.videoId);
  bool get _busy => _starting || (_job?.running ?? false) || _applying;

  void _onManagerChanged() {
    if (mounted) setState(() {});
  }

  @override
  void initState() {
    super.initState();
    _basis = List.of(widget.currentCues());
    final existing = _job;
    if (existing != null) {
      _scope = existing.scope;
      _from.text = '${existing.fromLine}';
      _to.text = '${existing.toLine}';
      if (existing.instruction.isNotEmpty) {
        _instruction.text = existing.instruction;
      }
      if (existing.filmContext.isNotEmpty) {
        _filmContext.text = existing.filmContext;
      }
    }
    _manager.addListener(_onManagerChanged);
  }

  @override
  void dispose() {
    // Only detach this modal sheet: background revision keeps running!
    _manager.removeListener(_onManagerChanged);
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
        () => _localError =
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
      setState(() => _localError = 'Chưa có lời gốc để tóm tắt.');
      return;
    }
    final t = Translator.create(force: true, videoId: widget.videoId);
    if (t is! OpenRouterTranslator) {
      await t.dispose();
      return;
    }
    setState(() {
      _summarizing = true;
      _localError = null;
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
      if (mounted) setState(() => _localError = 'Chưa tóm tắt được: $e');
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
        () => _localError =
            'Chọn OpenRouter hoặc Vercel và nhập key trong Cài đặt dịch để yêu cầu AI dịch lại.',
      );
      return;
    }
    final whole = _scope == 'all' || _scope == 'missing';
    final cues = List.of(whole ? widget.currentCues() : _basis);
    final List<int> indices;
    var fromLine = 1;
    var toLine = cues.length;
    if (_scope == 'missing') {
      indices = _missingIn(cues);
      if (indices.isEmpty) {
        setState(() => _localError = 'Không còn câu nào chưa dịch.');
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
        setState(() => _localError = 'Số câu không hợp lệ (1–${cues.length}).');
        return;
      }
      fromLine = from + 1;
      toLine = to + 1;
      indices = [for (var i = from; i <= to; i++) i];
    }
    setState(() {
      _starting = true;
      _localError = null;
    });
    try {
      final editedContext = _filmContext.text.trim();
      if (editedContext != widget.filmContext.trim()) {
        await widget.onContextChanged?.call(editedContext);
      }
      await _manager.start(
        videoId: widget.videoId,
        cues: cues,
        indices: indices,
        language: widget.language,
        title: widget.title,
        scope: _scope,
        filmContext: editedContext,
        instruction: _instruction.text.trim(),
        fromLine: fromLine,
        toLine: toLine,
      );
    } catch (e) {
      if (mounted) setState(() => _localError = '$e');
    } finally {
      if (mounted) setState(() => _starting = false);
    }
  }

  Future<void> _retry() async {
    if (_busy) return;
    if (!appSettings.useCloud) {
      setState(
        () => _localError =
            'Chọn OpenRouter hoặc Vercel và nhập key trong Cài đặt dịch để tiếp tục.',
      );
      return;
    }
    setState(() => _localError = null);
    await _manager.retry(widget.videoId);
  }

  Future<void> _apply({bool undo = false}) async {
    if (_job?.draft == null || _busy) return;
    setState(() {
      _applying = true;
      _localError = null;
    });
    try {
      final result = _manager.applyToCues(
        widget.videoId,
        widget.currentCues(),
        undo: undo,
      );
      await widget.onApply(result.cues);
      if (mounted && result.conflicts > 0) {
        setState(() {
          _localError = undo
              ? 'Đã hoàn tác ${result.applied} câu (bỏ qua ${result.conflicts} câu đã đổi trước đó).'
              : 'Đã áp dụng ${result.applied} câu (bỏ qua ${result.conflicts} câu đã sửa hoặc bị xoá trong lúc dịch).';
        });
      }
    } catch (e) {
      if (mounted) setState(() => _localError = '$e');
    } finally {
      if (mounted) setState(() => _applying = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final job = _job;
    final draft = job?.draft;
    final applied = job?.applied ?? false;
    final error = _localError ?? job?.error;
    final running = job?.running ?? false;
    final done = job?.done ?? 0;
    final total = job?.total ?? 0;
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
                      : (v) {
                          if (_job != null && !(_job!.running)) {
                            unawaited(_manager.dismiss(widget.videoId));
                          }
                          setState(() {
                            _scope = v!;
                            _localError = null;
                          });
                        },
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
                if (running) ...[
                  LinearProgressIndicator(value: total > 0 ? job?.fraction : null),
                  Text('Đang xử lý $done/$total câu… (đóng bảng vẫn tiếp tục chạy)'),
                ],
                if (error != null)
                  Text(
                    error,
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
                    if (running)
                      TextButton(
                        onPressed: () => unawaited(_manager.cancel(widget.videoId)),
                        child: const Text('Huỷ dịch'),
                      )
                    else if (job != null && job.hasIncomplete)
                      OutlinedButton(
                        onPressed: _busy ? null : _retry,
                        child: Text(
                          job.translatedCount > 0
                              ? 'Tiếp tục dịch lại (${job.translatedCount}/$total)'
                              : 'Thử lại',
                        ),
                      ),
                    if (!running && draft != null)
                      TextButton(
                        onPressed: () => unawaited(_manager.dismiss(widget.videoId)),
                        child: const Text('Xoá nháp'),
                      ),
                    OutlinedButton(
                      onPressed: _busy ? null : _generate,
                      child: const Text('Tạo bản dịch mới'),
                    ),
                    if (draft != null)
                      FilledButton(
                        onPressed: _busy ? null : () => _apply(undo: applied),
                        child: Text(applied ? 'Hoàn tác' : 'Áp dụng'),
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
