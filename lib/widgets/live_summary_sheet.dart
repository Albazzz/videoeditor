import 'dart:async';

import 'package:flutter/material.dart';

import '../services/active_work.dart';
import '../services/app_settings.dart';
import '../services/subtitle_revision.dart';
import '../services/subtitle_session.dart';

/// Opens a live summary & inline-context sheet bound strictly to [session]
/// (`session.videoId`), independent of whichever browser tab is currently open.
Future<void> showLiveFilmSummarySheet(
  BuildContext context,
  SubtitleSession session, {
  String title = '',
  RevisionTranslatorFactory? createRevisionTranslator,
}) => showModalBottomSheet<void>(
  context: context,
  isScrollControlled: true,
  showDragHandle: true,
  builder: (_) => _LiveFilmSummarySheet(
    session: session,
    title: title,
    createRevisionTranslator: createRevisionTranslator,
  ),
);

class _LiveFilmSummarySheet extends StatefulWidget {
  const _LiveFilmSummarySheet({
    required this.session,
    required this.title,
    this.createRevisionTranslator,
  });

  final SubtitleSession session;
  final String title;
  final RevisionTranslatorFactory? createRevisionTranslator;

  @override
  State<_LiveFilmSummarySheet> createState() => _LiveFilmSummarySheetState();
}

class _LiveFilmSummarySheetState extends State<_LiveFilmSummarySheet> {
  late final TextEditingController _contextCtrl = TextEditingController(
    text: widget.session.filmContext,
  );
  final _focusNode = FocusNode();
  bool _dirty = false;
  String _lastSyncedText = '';
  String _notice = '';

  @override
  void initState() {
    super.initState();
    _lastSyncedText = widget.session.filmContext;
    widget.session.addListener(_onSessionUpdate);
  }

  @override
  void dispose() {
    widget.session.removeListener(_onSessionUpdate);
    _contextCtrl.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  void _onSessionUpdate() {
    if (!mounted) return;
    final incoming = widget.session.filmContext;
    if (!_dirty && !_focusNode.hasFocus && incoming != _lastSyncedText) {
      _lastSyncedText = incoming;
      _contextCtrl.text = incoming;
    }
    setState(() {});
  }

  String _formatClock(DateTime dt) {
    final hh = dt.hour.toString().padLeft(2, '0');
    final mm = dt.minute.toString().padLeft(2, '0');
    return '$hh:$mm';
  }

  String _formatMinutes(double minutes) {
    if (minutes <= 0) return '0';
    return minutes >= 10
        ? minutes.toStringAsFixed(0)
        : minutes.toStringAsFixed(1);
  }

  Future<void> _saveContext() async {
    final next = _contextCtrl.text.trim();
    widget.session.updateFilmContextOnly(next);
    _lastSyncedText = widget.session.filmContext;
    _dirty = false;
    await ActiveWork.persist(widget.session.videoId);
    if (!mounted) return;
    setState(() {
      _notice = 'Đã lưu tóm tắt — các câu dịch sau của phim này sẽ dùng bản mới.';
    });
  }

  Future<void> _retranslateTranslated() async {
    if (!appSettings.useCloud) {
      setState(() {
        _notice =
            'Chọn OpenRouter hoặc Vercel và nhập key trong Cài đặt dịch trước.';
      });
      return;
    }
    final next = _contextCtrl.text.trim();
    widget.session.updateFilmContextOnly(next);
    _lastSyncedText = widget.session.filmContext;
    _dirty = false;
    await ActiveWork.persist(widget.session.videoId);
    final indices = widget.session.translatedLineIndices;
    if (indices.isEmpty) {
      if (!mounted) return;
      setState(() {
        _notice = 'Chưa có câu nào đã dịch ở phim này để dịch lại.';
      });
      return;
    }
    final manager = SubtitleRevisionManager.instance;
    final existing = manager.jobFor(widget.session.videoId);
    if (existing != null && !existing.running) {
      await manager.dismiss(widget.session.videoId);
    } else if (existing?.running == true) {
      if (!mounted) return;
      setState(() {
        _notice = 'Phim này đang có lượt dịch lại chạy nền.';
      });
      return;
    }
    final cues = List.of(widget.session.cues);
    await manager.start(
      videoId: widget.session.videoId,
      cues: cues,
      indices: indices,
      language: widget.session.language,
      title: widget.session.suggestedTitle.isNotEmpty
          ? widget.session.suggestedTitle
          : (widget.session.audioTitle.isNotEmpty
                ? widget.session.audioTitle
                : widget.title),
      scope: 'translated',
      filmContext: next,
      toLine: cues.length,
      autoApply: true,
      createTranslator: widget.createRevisionTranslator,
    );
    if (!mounted) return;
    setState(() {
      _notice = 'Đang dịch lại ${indices.length} câu đã dịch của phim này…';
    });
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.session;
    final theme = Theme.of(context);
    final bottomInset = MediaQuery.viewInsetsOf(context).bottom;
    final displayTitle = s.suggestedTitle.isNotEmpty
        ? s.suggestedTitle
        : (s.audioTitle.isNotEmpty
              ? s.audioTitle
              : (widget.title.isNotEmpty ? widget.title : s.videoId));
    final currentMins = s.recognizedSpeechMinutes;
    final basedMins = s.lastSummaryMinutes > 0
        ? s.lastSummaryMinutes
        : currentMins;
    final waitingLabel =
        'Đang chờ đủ lời thoại (${_formatMinutes(currentMins.clamp(0, 5))}/5 phút)';

    return SafeArea(
      child: Padding(
        padding: EdgeInsets.fromLTRB(16, 0, 16, 16 + bottomInset),
        child: ListenableBuilder(
          listenable: SubtitleRevisionManager.instance,
          builder: (context, _) {
            final job = SubtitleRevisionManager.instance.jobFor(s.videoId);
            return SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              displayTitle,
                              style: theme.textTheme.titleMedium,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                            ),
                            Text(
                              'Phiên: ${s.videoId}',
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: theme.colorScheme.onSurfaceVariant,
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 8),
                      FilledButton.tonalIcon(
                        onPressed: s.summarizing
                            ? null
                            : () => unawaited(s.summarizeNow(fresh: true)),
                        icon: s.summarizing
                            ? const SizedBox.square(
                                dimension: 14,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : const Icon(Icons.auto_awesome, size: 16),
                        label: Text(
                          s.filmContext.trim().isEmpty
                              ? 'Tóm tắt ngay'
                              : 'Tóm tắt lại',
                        ),
                      ),
                    ],
                  ),
                  if (s.tags.isNotEmpty) ...[
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 6,
                      runSpacing: 4,
                      children: [
                        for (final t in s.tags)
                          Chip(
                            label: Text(t),
                            visualDensity: VisualDensity.compact,
                            padding: EdgeInsets.zero,
                          ),
                      ],
                    ),
                  ],
                  const SizedBox(height: 10),
                  if (s.filmContext.trim().isEmpty)
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: theme.colorScheme.surfaceContainerHighest,
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: Text(
                        waitingLabel,
                        style: theme.textTheme.bodyMedium?.copyWith(
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    )
                  else
                    Text(
                      s.lastSummaryAt != null
                          ? 'Cập nhật lúc ${_formatClock(s.lastSummaryAt!)} · dựa trên ${_formatMinutes(basedMins)} phút lời thoại'
                          : 'Dựa trên ${_formatMinutes(basedMins)} phút lời thoại',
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
                    controller: _contextCtrl,
                    focusNode: _focusNode,
                    minLines: 5,
                    maxLines: 10,
                    onChanged: (_) => _dirty = true,
                    decoration: const InputDecoration(
                      labelText:
                          'Thể loại / Bối cảnh · Nội dung chính · Xưng hô',
                      hintText:
                          '1. Thể loại, thế giới, giọng điệu: ...\n'
                          '2. Nội dung chính: ...\n'
                          '3. Xưng hô lẫn nhau: ...',
                      border: OutlineInputBorder(),
                    ),
                  ),
                  if (_notice.isNotEmpty) ...[
                    const SizedBox(height: 8),
                    Text(
                      _notice,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.primary,
                      ),
                    ),
                  ],
                  if (job != null && job.running) ...[
                    const SizedBox(height: 8),
                    LinearProgressIndicator(value: job.fraction),
                    const SizedBox(height: 4),
                    Text(
                      'Đang dịch lại ${job.done}/${job.total} câu đã dịch…',
                      style: theme.textTheme.bodySmall,
                    ),
                  ],
                  const SizedBox(height: 12),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      FilledButton.tonal(
                        onPressed: _saveContext,
                        child: const Text('Lưu tóm tắt'),
                      ),
                      FilledButton(
                        onPressed: job?.running == true
                            ? null
                            : _retranslateTranslated,
                        child: const Text(
                          'Dịch lại các câu đã dịch theo tóm tắt này',
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            );
          },
        ),
      ),
    );
  }
}
