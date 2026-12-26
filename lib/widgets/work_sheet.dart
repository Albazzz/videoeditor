import 'dart:async';

import 'package:flutter/material.dart';

import '../models/cue.dart';
import '../screens/retained_audio_screen.dart';
import '../services/active_work.dart';
import '../services/ai_metadata.dart';
import '../services/app_settings.dart';
import '../services/subtitle_revision.dart';
import '../services/subtitle_session.dart';
import '../services/subtitle_store.dart';
import 'activity_icon.dart';
import 'context_approval_sheet.dart';
import 'cue_list.dart';
import 'pc_link_ui.dart';
import 'session_retry.dart';
import 'subtitle_pipeline_progress.dart';
import 'subtitle_revision.dart';
import 'work_summary_tab.dart';

enum WorkTab { progress, summary, lines }

/// Everything about a film being made, in one place: how far it is, what the
/// AI understood of it, and the lines so far. Bound to [session], whichever
/// browser tab is open.
Future<void> showWorkSheet(
  BuildContext context,
  SubtitleSession session, {
  String title = '',
  WorkTab tab = WorkTab.progress,
  RevisionTranslatorFactory? createRevisionTranslator,
}) => showModalBottomSheet<void>(
  context: context,
  isScrollControlled: true,
  showDragHandle: true,
  builder: (context) => SizedBox(
    height: MediaQuery.sizeOf(context).height * 0.85,
    child: _WorkSheet(
      session: session,
      title: title,
      tab: tab,
      createRevisionTranslator: createRevisionTranslator,
    ),
  ),
);

/// Asks for other words for the lines of a film being made.
Future<void> reviseSession(
  BuildContext context,
  SubtitleSession session, {
  int? index,
  Cue? cue,
  bool onlyMissing = false,
}) => showSubtitleRevision(
  context,
  videoId: session.videoId,
  filmContext: session.filmContext,
  language: session.language,
  title: session.audioTitle,
  initialIndex: index,
  initialCue: cue,
  onlyMissing: onlyMissing,
  currentCues: () => List.of(session.cues),
  onContextChanged: (text) async {
    session.updateFilmContextOnly(text);
    await ActiveWork.persist(session.videoId);
    final latest = await SubtitleStore.load(session.videoId);
    if (latest != null) await SubtitleStore.save(latest.withContext(text));
  },
  onMetadataChanged: (meta) async {
    await saveAiMetadata(session.videoId, meta);
    await ActiveWork.persist(session.videoId);
  },
  onApply: (next) async {
    session.applyCues(next);
    await ActiveWork.persist(session.videoId);
  },
);

class _WorkSheet extends StatelessWidget {
  const _WorkSheet({
    required this.session,
    required this.title,
    required this.tab,
    this.createRevisionTranslator,
  });

  final SubtitleSession session;
  final String title;
  final WorkTab tab;
  final RevisionTranslatorFactory? createRevisionTranslator;

  String get _name => session.suggestedTitle.isNotEmpty
      ? session.suggestedTitle
      : session.audioTitle.isNotEmpty
      ? session.audioTitle
      : title.isNotEmpty
      ? title
      : 'Tiến trình phụ đề';

  @override
  Widget build(BuildContext context) => DefaultTabController(
    length: WorkTab.values.length,
    initialIndex: tab.index,
    child: Column(
      children: [
        ListenableBuilder(
          listenable: session,
          builder: (context, _) => Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
            child: Row(
              children: [
                ActivityIcon(session: session, size: 22, tappable: false),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        _name,
                        style: Theme.of(context).textTheme.titleMedium,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                      Text(
                        session.stage,
                        style: Theme.of(context).textTheme.bodySmall,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ],
                  ),
                ),
                if (session.awaitingApproval)
                  FilledButton(
                    onPressed: () =>
                        showContextApproval(context, session, title: title),
                    child: const Text('Duyệt'),
                  ),
              ],
            ),
          ),
        ),
        ListenableBuilder(
          listenable: session,
          builder: (context, _) => TabBar(
            tabs: [
              const Tab(text: 'Tiến trình'),
              const Tab(text: 'Tóm tắt'),
              Tab(text: 'Câu thoại (${session.cues.length})'),
            ],
          ),
        ),
        Expanded(
          child: TabBarView(
            children: [
              _ProgressTab(session: session),
              WorkSummaryTab(
                session: session,
                title: title,
                createRevisionTranslator: createRevisionTranslator,
              ),
              _LinesTab(session: session),
            ],
          ),
        ),
      ],
    ),
  );
}

class _ProgressTab extends StatefulWidget {
  const _ProgressTab({required this.session});
  final SubtitleSession session;

  @override
  State<_ProgressTab> createState() => _ProgressTabState();
}

class _ProgressTabState extends State<_ProgressTab> {
  // Times such as "no news for 40 seconds" move without any event.
  late final _tick = Timer.periodic(const Duration(seconds: 1), (_) {
    if (mounted) setState(() {});
  });

  @override
  void initState() {
    super.initState();
    _tick;
  }

  @override
  void dispose() {
    _tick.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.session,
    builder: (context, _) {
      final s = widget.session;
      final work = ActiveWork.all.value
          .where((w) => w.session == s && canSendWorkToPc(w))
          .firstOrNull;
      return ListView(
        padding: const EdgeInsets.fromLTRB(20, 12, 20, 24),
        children: [
          SubtitlePipelineProgress(session: s),
          Wrap(
            spacing: 8,
            children: [
              SessionRetryButton(session: s),
              if (work != null)
                TextButton.icon(
                  icon: const Icon(Icons.devices, size: 18),
                  label: const Text('Chuyển sang máy tính'),
                  onPressed: () async {
                    final sent = await sendActiveWorkToPc(context, work);
                    if (sent && context.mounted) Navigator.pop(context);
                  },
                ),
            ],
          ),
          const SizedBox(height: 4),
          for (final (i, step) in s.steps.indexed)
            _StepRow(number: i + 1, step: step),
          const Divider(height: 24),
          Row(
            children: [
              const Expanded(child: Text('Tiếng gốc của phim')),
              DropdownButton<String>(
                value: s.language,
                items: [
                  for (final entry in kLanguages.entries)
                    DropdownMenuItem(value: entry.key, child: Text(entry.value)),
                ],
                onChanged: (value) async {
                  if (value == null) return;
                  await s.selectLanguage(value);
                  await ActiveWork.persist(s.videoId);
                },
              ),
            ],
          ),
          Text(
            s.languageNotice,
            style: Theme.of(context).textTheme.bodySmall,
          ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            value: s.preferred,
            onChanged: (v) => s.preferred = v,
            title: const Text('Ưu tiên phim này'),
          ),
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.lock_outline),
            title: const Text('Âm thanh lưu riêng…'),
            onTap: () => Navigator.push(
              context,
              MaterialPageRoute<void>(
                builder: (_) => RetainedAudioScreen(
                  videoId: s.videoId,
                  includeHidden: s.audioHidden,
                  store: s.audioStore,
                ),
              ),
            ),
          ),
          ExpansionTile(
            tilePadding: EdgeInsets.zero,
            title: const Text('Chi tiết kỹ thuật'),
            children: [
              SelectableText(
                s.details,
                style: Theme.of(
                  context,
                ).textTheme.bodySmall?.copyWith(height: 1.5),
              ),
            ],
          ),
        ],
      );
    },
  );
}

class _LinesTab extends StatefulWidget {
  const _LinesTab({required this.session});
  final SubtitleSession session;

  @override
  State<_LinesTab> createState() => _LinesTabState();
}

class _LinesTabState extends State<_LinesTab> {
  bool _onlyMissing = false;
  SubtitleSession get session => widget.session;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: session,
    builder: (context, _) {
      final cues = List.of(session.cues);
      final missing = [
        for (var i = 0; i < cues.length; i++)
          if (cues[i].needsTranslation) i,
      ];
      final failed = missing
          .where((i) => session.translationFailedFor(cues[i]))
          .length;
      return Column(
        children: [
          if (missing.isNotEmpty || _onlyMissing)
            Wrap(
              spacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                FilterChip(
                  label: Text('Chưa dịch (${missing.length})'),
                  selected: _onlyMissing,
                  onSelected: (value) => setState(() => _onlyMissing = value),
                ),
                if (failed > 0) Text('$failed câu lỗi dịch'),
              ],
            ),
          Expanded(
            child: CueList(
              cues: cues,
              indices: _onlyMissing ? missing : null,
              emptyMessage: _onlyMissing
                  ? 'Không còn câu chưa dịch'
                  : 'Chưa có dòng phụ đề nào',
              statusFor: (cue) => session.translationFailedFor(cue)
                  ? 'Lỗi dịch'
                  : cue.needsTranslation
                  ? 'Chưa dịch'
                  : null,
              onTap: (i) =>
                  reviseSession(context, session, index: i, cue: cues[i]),
            ),
          ),
          if (cues.isNotEmpty)
            SafeArea(
              top: false,
              child: TextButton.icon(
                icon: const Icon(Icons.translate),
                label: Text(
                  _onlyMissing
                      ? 'Dịch lại câu chưa dịch…'
                      : 'Yêu cầu dịch lại…',
                ),
                onPressed: _onlyMissing && missing.isEmpty
                    ? null
                    : () => reviseSession(
                        context,
                        session,
                        onlyMissing: _onlyMissing,
                      ),
              ),
            ),
        ],
      );
    },
  );
}

/// How far one film is, in a line and a bar; a tap opens [showWorkSheet].
class WorkLine extends StatelessWidget {
  const WorkLine({super.key, required this.session, this.title = ''});
  final SubtitleSession session;
  final String title;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: session,
    builder: (context, _) {
      final style = Theme.of(context).textTheme.bodySmall;
      final heard = session.duration > 0
          ? (coveredSeconds(session.covered) / session.duration).clamp(0.0, 1.0)
          : null;
      final lines = session.cues.length;
      final translated = lines == 0 ? 0.0 : session.translatedCount / lines;
      final audio = session.audioAvailability.fraction;
      String percent(double v) => '${(v * 100).floor()}%';
      return InkWell(
        borderRadius: BorderRadius.circular(8),
        onTap: () => showWorkSheet(context, session, title: title),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                [
                  if (audio != null) 'Tải ${percent(audio)}',
                  if (heard != null) 'Nghe ${percent(heard)}',
                  'Dịch ${session.translatedCount}/$lines câu',
                ].join(' · '),
                style: style,
              ),
              const SizedBox(height: 4),
              LinearProgressIndicator(
                // The part heard and translated: what can be watched.
                value: heard == null ? null : heard * translated,
                semanticsLabel: 'Đã có phụ đề',
              ),
              const SizedBox(height: 4),
              Text(
                session.activity == SessionActivity.stuck
                    ? 'Chưa có tiến triển trong '
                          '${DateTime.now().difference(session.lastActivity).inSeconds} giây'
                    : session.stage,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: session.activity == SessionActivity.stuck ||
                        session.activity == SessionActivity.failed
                    ? style?.copyWith(color: Theme.of(context).colorScheme.error)
                    : style,
              ),
            ],
          ),
        ),
      );
    },
  );
}

class _StepRow extends StatelessWidget {
  const _StepRow({required this.number, required this.step});
  final int number;
  final SessionStep step;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final Widget mark = switch (step.state) {
      StageState.done => const Icon(
        Icons.check_circle,
        color: Colors.green,
        size: 20,
      ),
      StageState.active => const SizedBox.square(
        dimension: 18,
        child: CircularProgressIndicator(strokeWidth: 2.5),
      ),
      StageState.failed => const Icon(
        Icons.error,
        color: Colors.redAccent,
        size: 20,
      ),
      StageState.skipped => Icon(
        Icons.remove_circle_outline,
        color: theme.disabledColor,
        size: 20,
      ),
      StageState.waiting => Icon(
        Icons.radio_button_unchecked,
        color: theme.disabledColor,
        size: 20,
      ),
    };
    final dim =
        step.state == StageState.waiting || step.state == StageState.skipped;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(width: 24, child: Center(child: mark)),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '$number. ${step.title}',
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: dim ? theme.disabledColor : null,
                    fontWeight: step.state == StageState.active
                        ? FontWeight.w600
                        : null,
                  ),
                ),
                if (step.detail.isNotEmpty)
                  Text(
                    step.detail,
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: step.state == StageState.failed
                          ? Colors.redAccent
                          : null,
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
