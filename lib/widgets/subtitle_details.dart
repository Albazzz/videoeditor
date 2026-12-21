import 'package:flutter/material.dart';

import 'session_retry.dart';
import '../models/cue.dart';
import '../services/subtitle_session.dart';
import '../services/subtitle_store.dart';
import '../services/active_work.dart';
import '../services/app_settings.dart';
import '../services/bookmarks.dart';
import '../services/openrouter_translator.dart';
import 'common.dart';
import 'context_approval_sheet.dart';
import 'live_summary_sheet.dart';
import 'subtitle_revision.dart';
import '../screens/retained_audio_screen.dart';

/// Lists subtitle lines: time, Vietnamese text and the original speech.
class CueList extends StatelessWidget {
  const CueList({
    super.key,
    required this.cues,
    this.controller,
    this.shrinkWrap = false,
    this.onTap,
  });

  final List<Cue> cues;

  /// Called with the index of a tapped line (for editing).
  final void Function(int index)? onTap;
  final ScrollController? controller;
  final bool shrinkWrap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    if (cues.isEmpty) {
      return const Padding(
        padding: EdgeInsets.all(24),
        child: Center(child: Text('Chưa có dòng phụ đề nào')),
      );
    }
    return ListView.separated(
      controller: controller,
      shrinkWrap: shrinkWrap,
      itemCount: cues.length,
      separatorBuilder: (_, _) => const Divider(height: 1),
      itemBuilder: (context, i) {
        final c = cues[i];
        final showSource = c.source.isNotEmpty && c.source != c.text;
        final tap = onTap;
        final row = Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SizedBox(
                width: 52,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('#${i + 1}', style: theme.textTheme.labelSmall),
                    Text(
                      formatTime(c.start),
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.primary,
                      ),
                    ),
                  ],
                ),
              ),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    SelectableText(c.text),
                    if (showSource)
                      SelectableText(
                        c.source,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
        );
        if (tap == null) return row;
        return InkWell(onTap: () => tap(i), child: row);
      },
    );
  }
}

/// Bottom sheet for a running session: every stage of the pipeline and the
/// lines made so far. Shows why nothing appears when nothing does.
Future<void> showSessionDetails(BuildContext context, SubtitleSession session) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (context) => DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.7,
      maxChildSize: 0.95,
      builder: (context, scroll) => ListenableBuilder(
        listenable: session,
        builder: (context, _) {
          final theme = Theme.of(context);
          final snapshot = List.of(session.cues);
          return CustomScrollView(
            controller: scroll,
            slivers: [
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'Chi tiết phụ đề',
                        style: theme.textTheme.titleMedium,
                      ),
                      const SizedBox(height: 8),
                      Text(session.languageNotice),
                      if (session.awaitingApproval) ...[
                        const SizedBox(height: 8),
                        FilledButton.icon(
                          onPressed: () =>
                              showContextApproval(context, session),
                          icon: const Icon(Icons.rate_review_outlined),
                          label: const Text('Xem & Duyệt bối cảnh để dịch'),
                        ),
                      ],
                      SessionRetryButton(session: session),
                      TextButton.icon(
                        icon: const Icon(Icons.summarize_outlined),
                        label: const Text('Xem tóm tắt'),
                        onPressed: () =>
                            showLiveFilmSummarySheet(context, session),
                      ),
                      TextButton.icon(
                        icon: const Icon(Icons.lock_outline),
                        label: const Text(
                          'Âm thanh lưu riêng — quản lý / xác nhận…',
                        ),
                        onPressed: () => Navigator.push(
                          context,
                          MaterialPageRoute(
                            builder: (_) => RetainedAudioScreen(
                              videoId: session.videoId,
                              includeHidden: session.audioHidden,
                              store: session.audioStore,
                            ),
                          ),
                        ),
                      ),
                      DropdownButton<String>(
                        value: session.language,
                        items: [
                          for (final entry in kLanguages.entries)
                            DropdownMenuItem(
                              value: entry.key,
                              child: Text(entry.value),
                            ),
                        ],
                        onChanged: (value) async {
                          if (value == null) return;
                          await session.selectLanguage(value);
                          await ActiveWork.persist(session.videoId);
                        },
                      ),
                      TextButton.icon(
                        icon: const Icon(Icons.translate),
                        label: const Text('Yêu cầu dịch lại…'),
                        onPressed: session.cues.isEmpty
                            ? null
                            : () => showSubtitleRevision(
                                context,
                                videoId: session.videoId,
                                filmContext: session.filmContext,
                                language: session.language,
                                title: session.audioTitle,
                                currentCues: () => List.of(session.cues),
                                onContextChanged: (nextContext) async {
                                  // Ngoại lệ E8: lưu thẳng bối cảnh đã sửa/tóm tắt vào phiên & kho phụ đề.
                                  session.updateFilmContextOnly(nextContext);
                                  await ActiveWork.persist(session.videoId);
                                  final latest =
                                      await SubtitleStore.load(session.videoId);
                                  if (latest != null) {
                                    await SubtitleStore.save(
                                      latest.withContext(nextContext),
                                    );
                                  }
                                },
                                onMetadataChanged: (meta) async {
                                  session.applySummaryMetadata(meta);
                                  await ActiveWork.persist(session.videoId);
                                  final latest =
                                      await SubtitleStore.load(session.videoId);
                                  if (latest != null) {
                                    final nextTitle =
                                        !latest.userTitled &&
                                            meta.suggestedTitle.isNotEmpty
                                        ? meta.suggestedTitle
                                        : latest.title;
                                    final nextTags = mergeFilmTags(
                                      latest.tags,
                                      meta.suggestedTags,
                                    );
                                    await SubtitleStore.save(
                                      latest.withMetadata(
                                        filmContext: meta.filmContext,
                                        title: nextTitle,
                                        tags: nextTags,
                                        aiTitled:
                                            meta.suggestedTitle.isNotEmpty &&
                                                !latest.userTitled
                                            ? true
                                            : latest.aiTitled,
                                      ),
                                    );
                                    if (latest.page.startsWith('http') &&
                                        ((!latest.userTitled &&
                                                meta.suggestedTitle
                                                    .isNotEmpty) ||
                                            meta.suggestedTags.isNotEmpty)) {
                                      await Bookmarks.applyAiMetadata(
                                        latest.page,
                                        suggestedTitle: !latest.userTitled
                                            ? meta.suggestedTitle
                                            : '',
                                        suggestedTags: meta.suggestedTags,
                                      );
                                    }
                                  }
                                },
                                onApply: (next) async {
                                  session.applyCues(next);
                                  await ActiveWork.persist(session.videoId);
                                },
                              ),
                      ),
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: theme.colorScheme.surfaceContainerHighest,
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: SelectableText(
                          session.details,
                          style: theme.textTheme.bodySmall?.copyWith(
                            height: 1.5,
                          ),
                        ),
                      ),
                      const SizedBox(height: 16),
                      Text(
                        'Các dòng đã có (${session.cues.length})',
                        style: theme.textTheme.titleSmall,
                      ),
                    ],
                  ),
                ),
              ),
              SliverToBoxAdapter(
                child: CueList(
                  cues: snapshot,
                  shrinkWrap: true,
                  onTap: (index) => showSubtitleRevision(
                    context,
                    videoId: session.videoId,
                    filmContext: session.filmContext,
                    language: session.language,
                    initialIndex: index,
                    initialCue: snapshot[index],
                    currentCues: () => List.of(session.cues),
                    onApply: (next) async {
                      session.applyCues(next);
                      await ActiveWork.persist(session.videoId);
                    },
                  ),
                ),
              ),
              const SliverToBoxAdapter(child: SizedBox(height: 24)),
            ],
          );
        },
      ),
    ),
  );
}
