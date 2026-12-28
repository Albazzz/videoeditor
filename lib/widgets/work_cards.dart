import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import '../services/active_work.dart';
import '../services/ai_metadata.dart';
import '../services/audio_source.dart';
import '../services/batch_retranslate.dart';
import '../services/cloud/cloud_library.dart';
import '../services/open_page.dart';
import '../services/pc_link.dart';
import '../services/pc_link_refresh.dart';
import '../services/pc_sync.dart';
import '../services/subtitle_revision.dart';
import '../services/subtitle_store.dart';
import '../services/video_library.dart';
import 'activity_icon.dart';
import 'common.dart';
import 'context_approval_sheet.dart';
import 'film_metadata_review.dart';
import 'pc_link_ui.dart';
import 'subtitle_resume.dart';
import 'subtitle_revision.dart';
import 'work_sheet.dart';

/// Every film being worked on, in one card that folds: made on this phone,
/// on the computer, translated again, or stopped halfway. Films waiting for
/// the user's approval stay in sight when folded.
class WorkCard extends StatefulWidget {
  const WorkCard({super.key});

  /// Up to this many films the card starts unfolded.
  static const openUpTo = 3;

  @override
  State<WorkCard> createState() => _WorkCardState();
}

class _WorkCardState extends State<WorkCard> {
  /// The user's own choice, kept while the app runs.
  static bool? _open;

  static final _watched = Listenable.merge([
    ActiveWork.all,
    ActiveWork.stopped,
    SubtitleRevisionManager.instance,
    BatchRetranslate.metadataWork,
    FilmMetadataDraft.pending,
    PcLink.instance.sent,
    PcLink.instance.status,
    PcLink.instance.problem,
  ]);

  bool _canSendStopped(StoppedWork w) =>
      w.page.startsWith('http') || isCloudPage(w.page);

  Future<void> _refreshPc() async {
    final link = PcLink.instance;
    final queueOnly = link.sent.value.isEmpty;
    final n = queueOnly ? await link.syncPhoneQueue() : await link.refresh();
    if (!mounted) return;
    toast(
      context,
      link.problem.value.isNotEmpty
          ? link.problem.value
          : queueOnly
          ? 'Đã cập nhật hàng chờ trên máy tính'
          : n > 0
          ? 'Đã nhận $n phụ đề từ máy tính'
          : 'Chưa có phim nào xong',
    );
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: _watched,
    builder: (context, _) {
      final works = [
        for (final w in ActiveWork.all.value)
          if (!w.hidden) w,
      ];
      final jobs = SubtitleRevisionManager.instance.jobs;
      final metadata = BatchRetranslate.metadataWork.value;
      final metadataDrafts = FilmMetadataDraft.pending.value.values;
      final metadataErrors = metadata.values
          .where((j) => j.error != null)
          .length;
      final metadataPending = metadata.values
          .where((j) => j.metadataOnly && j.error == null)
          .length;
      final translationPending = metadata.values
          .where((j) => !j.metadataOnly && j.error == null)
          .length;
      final sent = PcLink.instance.sent.value.values.toList()
        ..sort((a, b) => a.sentAt.compareTo(b.sentAt));
      final stopped = ActiveWork.stopped.value;
      final count =
          works.length +
          jobs.length +
          metadata.length +
          metadataDrafts.length +
          sent.length +
          stopped.length;
      if (count == 0) return const SizedBox.shrink();
      // Approval can begin or end without the list of works changing.
      return ListenableBuilder(
        listenable: Listenable.merge([for (final w in works) w.session]),
        builder: (context, _) {
          final waiting = [
            for (final w in works)
              if (w.session.awaitingApproval) w,
          ];
          final open = _open ?? count <= WorkCard.openUpTo;
          final theme = Theme.of(context);
          final problem = PcLink.instance.problem.value;
          return Card(
            margin: const EdgeInsets.fromLTRB(12, 8, 12, 4),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                ListTile(
                  dense: true,
                  contentPadding: const EdgeInsets.only(left: 16, right: 4),
                  title: Text(
                    'Đang xử lý ($count)',
                    style: theme.textTheme.titleSmall,
                  ),
                  subtitle: Text(
                    [
                      if (works.length > waiting.length)
                        '${works.length - waiting.length} đang làm',
                      if (waiting.isNotEmpty) '${waiting.length} chờ duyệt',
                      if (metadataDrafts.isNotEmpty)
                        '${metadataDrafts.length} chờ duyệt tag',
                      if (sent.isNotEmpty) '${sent.length} trên máy tính',
                      if (jobs.isNotEmpty) '${jobs.length} dịch lại',
                      if (metadataPending > 0) '$metadataPending làm tag',
                      if (translationPending > 0)
                        '$translationPending chuẩn bị dịch',
                      if (metadataErrors > 0) '$metadataErrors lỗi',
                      if (stopped.isNotEmpty) '${stopped.length} chờ làm tiếp',
                    ].join(' · '),
                  ),
                  onTap: () => setState(() => _open = !open),
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (stopped.isNotEmpty || sent.isNotEmpty)
                        PopupMenuButton<VoidCallback>(
                          tooltip: 'Tất cả phim đang xử lý',
                          onSelected: (act) => act(),
                          itemBuilder: (_) => [
                            if (stopped.isNotEmpty)
                              PopupMenuItem(
                                value: () => unawaited(
                                  resumeManySubtitles(context, [
                                    for (final w in stopped)
                                      (id: w.id, page: w.page),
                                  ]),
                                ),
                                child: const Text('Làm tiếp tất cả'),
                              ),
                            if (stopped.any(_canSendStopped))
                              PopupMenuItem(
                                value: () => unawaited(
                                  sendStoppedWorksToPc(
                                    context,
                                    stopped.where(_canSendStopped).toList(),
                                  ),
                                ),
                                child: const Text(
                                  'Chuyển phim đã dừng sang máy tính',
                                ),
                              ),
                            if (sent.isNotEmpty ||
                                (PcLink.instance.paired &&
                                    stopped.any(_canSendStopped)))
                              PopupMenuItem(
                                value: () => unawaited(_refreshPc()),
                                child: const Text('Cập nhật từ máy tính'),
                              ),
                          ],
                        ),
                      Icon(open ? Icons.expand_less : Icons.expand_more),
                      const SizedBox(width: 8),
                    ],
                  ),
                ),
                if (problem.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                    child: Text(
                      problem,
                      style: TextStyle(color: theme.colorScheme.error),
                    ),
                  ),
                for (final w in open ? works : waiting) _WorkRow(work: w),
                for (final draft in metadataDrafts)
                  FilmMetadataReviewRow(draft: draft),
                for (final MapEntry(:key, :value) in metadata.entries)
                  if (open ||
                      value.running ||
                      (!value.metadataOnly && value.error == null))
                    _MetadataRow(id: key, job: value),
                for (final job in jobs)
                  if (open || (job.running && job.autoApply))
                    _RevisionRow(job: job),
                if (open) ...[
                  for (final job in sent) PcJobRow(job: job),
                  for (final w in stopped)
                    _StoppedRow(work: w, canSend: _canSendStopped(w)),
                ],
              ],
            ),
          );
        },
      );
    },
  );
}

class _MetadataRow extends StatelessWidget {
  const _MetadataRow({required this.id, required this.job});

  final String id;
  final MetadataWork job;

  @override
  Widget build(BuildContext context) {
    final task = job.tagsOnly ? 'tag và thể loại' : 'tiêu đề, tag và thể loại';
    final error = job.error;
    final detail = error != null
        ? '${job.metadataOnly ? 'Lỗi làm $task' : 'Lỗi chuẩn bị dịch'}. $error'
        : !job.metadataOnly
        ? job.running
              ? 'Đang chuẩn bị bản dịch'
              : 'Đang chờ dịch phụ đề'
        : job.running
        ? 'AI đang làm $task'
        : 'Chờ AI làm $task';
    final style = Theme.of(context).textTheme.bodySmall;
    return _Row(
      leading: const Icon(Icons.auto_awesome_outlined),
      title: job.title,
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            detail,
            style: error == null
                ? style
                : style?.copyWith(color: Theme.of(context).colorScheme.error),
          ),
          if (job.model case final model?) Text(model, style: style),
          if (job.retryAt case final retryAt?)
            StreamBuilder<int>(
              stream: Stream.periodic(
                const Duration(seconds: 1),
                (tick) => tick,
              ),
              builder: (context, _) => Text(
                'Thử lại sau ${retryAt.difference(DateTime.now()).inSeconds.clamp(0, 86400)} giây',
                style: style,
              ),
            ),
          if (job.running) ...[
            if (job.total > 1)
              Text('${job.done}/${job.total} lượt AI', style: style),
            const SizedBox(height: 4),
            LinearProgressIndicator(
              value: job.total > 1 ? job.done / job.total : null,
            ),
          ],
        ],
      ),
      button: error == null
          ? TextButton(
              onPressed: () => unawaited(BatchRetranslate.cancel(id)),
              child: const Text('Dừng'),
            )
          : BatchRetranslate.canRetryMetadata(id)
          ? Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                IconButton(
                  tooltip: 'Thử lại',
                  onPressed: () => BatchRetranslate.retryMetadata(id),
                  icon: const Icon(Icons.refresh),
                ),
                _removeProgress(
                  () => BatchRetranslate.dismissMetadataError(id),
                ),
              ],
            )
          : _removeProgress(() => BatchRetranslate.dismissMetadataError(id)),
    );
  }
}

/// Shows the background work for the file currently open in a player.
class SubtitleTaskProgress extends StatelessWidget {
  const SubtitleTaskProgress({super.key, required this.videoId, this.empty});

  final String videoId;
  final Widget? empty;

  static final _work = Listenable.merge([
    BatchRetranslate.metadataWork,
    FilmMetadataDraft.pending,
    SubtitleRevisionManager.instance,
  ]);

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: _work,
    builder: (context, _) {
      final draft = FilmMetadataDraft.pending.value[videoId];
      if (draft != null) return FilmMetadataReviewRow(draft: draft);
      final pending = BatchRetranslate.metadataWork.value[videoId];
      if (pending != null) return _MetadataRow(id: videoId, job: pending);
      final revision = SubtitleRevisionManager.instance.jobFor(videoId);
      return revision == null
          ? (empty ?? const SizedBox.shrink())
          : _RevisionRow(job: revision);
    },
  );
}

Future<void> showSubtitleTaskProgress(BuildContext context, String id) =>
    showModalBottomSheet<void>(
      context: context,
      builder: (_) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                'Tiến trình phụ đề',
                style: Theme.of(context).textTheme.titleMedium,
              ),
              SubtitleTaskProgress(
                videoId: id,
                empty: const Padding(
                  padding: EdgeInsets.all(12),
                  child: Text('Phim này hiện không có việc đang xử lý.'),
                ),
              ),
            ],
          ),
        ),
      ),
    );

/// The shape every row shares: an icon, words, one button and a menu.
class _Row extends StatelessWidget {
  const _Row({
    required this.leading,
    required this.title,
    required this.body,
    this.button,
    this.quickAction,
    this.menu = const {},
  });

  final Widget leading;
  final String title;
  final Widget body;
  final Widget? button;
  final Widget? quickAction;
  final Map<String, VoidCallback> menu;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(12, 0, 4, 8),
    child: Column(
      children: [
        const Divider(height: 9),
        Row(
          children: [
            SizedBox(width: 32, child: Center(child: leading)),
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(title, maxLines: 1, overflow: TextOverflow.ellipsis),
                  body,
                ],
              ),
            ),
            ?button,
            ?quickAction,
            if (menu.isNotEmpty)
              PopupMenuButton<VoidCallback>(
                tooltip: 'Việc khác với phim này',
                onSelected: (act) => act(),
                itemBuilder: (_) => [
                  for (final MapEntry(:key, :value) in menu.entries)
                    PopupMenuItem(value: value, child: Text(key)),
                ],
              ),
          ],
        ),
      ],
    ),
  );
}

Widget _removeProgress(VoidCallback onPressed) => IconButton(
  tooltip: 'Xoá khỏi tiến trình',
  icon: const Icon(Icons.close, size: 19),
  onPressed: onPressed,
);

class _WorkRow extends StatelessWidget {
  const _WorkRow({required this.work});
  final ActiveWork work;

  /// The kept audio stops short: the page gives a fresh address for the rest.
  Future<void> _fetchRest(BuildContext context) async {
    final session = work.session;
    final page = work.saver!.page;
    final duration = session.duration, language = session.language;
    await ActiveWork.stop(session);
    if (!context.mounted) return;
    if (!Platform.isWindows && !Platform.isLinux && !Platform.isMacOS) {
      requestResume(page);
      return;
    }
    final fresh = await openFilmWindow(context, page, duration);
    if (fresh == null || !context.mounted) return;
    await AudioSource(
      fresh.src,
      fresh.headers,
      duration: fresh.duration > 0 ? fresh.duration : duration,
      language: language,
    ).remember(work.id);
    final saved = await SubtitleStore.load(work.id);
    if (saved != null) await SubtitleStore.save(saved.forSource(fresh.src));
    if (context.mounted) await resumeStoredSubtitles(context, work.id);
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: work.session,
    builder: (context, _) {
      final s = work.session;
      Future<void> stopAndRemove() async {
        await ActiveWork.stop(s);
        ActiveWork.forgetStopped(work.id);
      }

      return _Row(
        leading: ActivityIcon(session: s, title: work.title),
        title: work.title,
        body: WorkLine(session: s, title: work.title),
        button: s.awaitingApproval
            ? FilledButton.tonal(
                onPressed: () =>
                    showContextApproval(context, s, title: work.title),
                child: const Text('Duyệt'),
              )
            : s.canRetry || s.retrying
            ? TextButton(
                onPressed: s.retrying ? null : s.retry,
                child: Text(s.retrying ? 'Đang thử…' : 'Thử lại'),
              )
            : null,
        quickAction: IconButton(
          tooltip: 'Dừng và xoá khỏi tiến trình',
          icon: const Icon(Icons.close, size: 19),
          onPressed: () => unawaited(stopAndRemove()),
        ),
        menu: {
          'Dừng (giữ phần đã có)': () => unawaited(ActiveWork.stop(s)),
          'Dừng và xoá khỏi tiến trình': () => unawaited(stopAndRemove()),
          s.preferred ? 'Bỏ ưu tiên' : 'Ưu tiên phim này': () =>
              s.preferred = !s.preferred,
          'Xem tóm tắt': () => unawaited(
            showWorkSheet(
              context,
              s,
              title: work.title,
              tab: WorkTab.summary,
            ),
          ),
          if (canSendWorkToPc(work))
            'Chuyển sang máy tính': () =>
                unawaited(sendActiveWorkToPc(context, work)),
          if (s.canFetchMissingAudio &&
              (work.saver?.page.startsWith('http') ?? false))
            'Lấy âm thanh còn thiếu từ web': () =>
                unawaited(_fetchRest(context)),
        },
      );
    },
  );
}

/// Work stopped, or cut short when the app closed: it can carry on.
class _StoppedRow extends StatelessWidget {
  const _StoppedRow({required this.work, required this.canSend});
  final StoppedWork work;
  final bool canSend;

  @override
  Widget build(BuildContext context) => _Row(
    leading: Icon(
      work.waiting ? Icons.hourglass_top : Icons.pause_circle_outline,
    ),
    title: work.title,
    body: Text(
      '${work.waiting ? 'Đang chờ' : 'Đã dừng'}'
      '${work.label.isEmpty ? '' : ' · ${work.label}'}',
      style: Theme.of(context).textTheme.bodySmall,
    ),
    button: TextButton(
      onPressed: () => resumeStoredSubtitles(context, work.id),
      child: const Text('Làm tiếp'),
    ),
    quickAction: _removeProgress(() => ActiveWork.forgetStopped(work.id)),
    menu: {
      if (canSend)
        'Chuyển sang máy tính làm từ đầu': () =>
            unawaited(sendStoppedWorksToPc(context, [work])),
      'Xoá khỏi tiến trình': () => ActiveWork.forgetStopped(work.id),
    },
  );
}

/// A film the computer is making for this phone.
class PcJobRow extends StatelessWidget {
  const PcJobRow({super.key, required this.job});
  final PcSent job;

  static String _state(PcJobStatus? s) => switch (s?.state) {
    null => 'Máy tính: đã gửi, chờ trả lời',
    PcJobState.queued => 'Máy tính: đang chờ đến lượt',
    PcJobState.working =>
      'Máy tính: đang làm'
          '${s!.progress == null ? '' : ' ${(s.progress! * 100).round()}%'}'
          '${s.lines > 0 ? ' · ${s.lines} câu' : ''}'
          '${s.detail.isEmpty ? '' : ' · ${s.detail}'}',
    PcJobState.done => 'Máy tính: xong, đang mang về',
    PcJobState.failed => 'Máy tính: lỗi, ${s!.detail}',
  };

  Future<void> _freshLink(BuildContext context) async {
    var page = job.page;
    var duration = job.duration;
    if (!page.startsWith('http')) {
      final saved = await SubtitleStore.load(job.id);
      if (saved != null) {
        page = saved.page;
        if (duration <= 0) duration = saved.duration;
      }
    }
    if (!context.mounted) return;
    if (!page.startsWith('http')) {
      toast(context, 'Không có địa chỉ trang web để mở');
      return;
    }
    final fresh = await openFilmWindow(context, page, duration);
    if (fresh == null || !context.mounted) return;
    try {
      final ok = await PcLink.instance.sendFreshLink(job.id, fresh);
      if (!context.mounted) return;
      toast(
        context,
        ok
            ? 'Đã gửi link mới sang máy tính'
            : 'Máy tính không còn giữ phim này',
      );
    } catch (e) {
      if (context.mounted) toast(context, '$e');
    }
  }

  Future<void> _takeBack(BuildContext context) async {
    try {
      await PcLink.instance.cancel([job.id]);
    } catch (e) {
      if (context.mounted) toast(context, '$e');
    }
  }

  Future<void> _removeTracking(BuildContext context) async {
    final remove = await confirmMany(
      context,
      'Xoá tiến trình trên điện thoại?',
      'Máy tính vẫn có thể tiếp tục làm phim này. Điện thoại sẽ ngừng '
          'theo dõi và tự nhận kết quả của phim.',
      action: 'Xoá tiến trình',
    );
    if (remove) await PcLink.instance.removeTracking([job.id]);
  }

  @override
  Widget build(BuildContext context) {
    final status = PcLink.instance.status.value[job.id];
    return _Row(
      leading: const Icon(Icons.computer),
      title: job.title.isEmpty ? 'Phim' : job.title,
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(_state(status), style: Theme.of(context).textTheme.bodySmall),
          if (status?.progress != null || status?.state == PcJobState.working) ...[
            const SizedBox(height: 4),
            LinearProgressIndicator(value: status?.progress),
          ],
        ],
      ),
      quickAction: _removeProgress(() => unawaited(_removeTracking(context))),
      menu: {
        'Mở trang lấy lại link cho máy tính': () =>
            unawaited(_freshLink(context)),
        'Lấy về làm trên điện thoại': () => unawaited(_takeBack(context)),
        'Xoá tiến trình trên điện thoại': () =>
            unawaited(_removeTracking(context)),
      },
    );
  }
}

/// Lines being translated again in the background, or the draft they left.
class _RevisionRow extends StatelessWidget {
  const _RevisionRow({required this.job});
  final SubtitleRevisionJob job;

  Future<void> _open(BuildContext context) async {
    final id = job.videoId;
    final saved = await SubtitleStore.load(id);
    final item = id.startsWith('file:')
        ? VideoItem(File(id.substring(5)), false)
        : null;
    final local = item == null
        ? null
        : await VideoLibrary.loadSubtitleState(item);
    if (!context.mounted) return;
    await showSubtitleRevision(
      context,
      videoId: id,
      language: job.language,
      title: job.title,
      filmContext: saved?.filmContext ?? local?.filmContext ?? job.filmContext,
      all: job.scope == 'all',
      onlyMissing: job.scope == 'missing',
      currentCues: () => List.of(
        ActiveWork.find(id)?.session.cues ??
            saved?.cues ??
            local?.cues ??
            job.before,
      ),
      onContextChanged: (text) async {
        final latest = await SubtitleStore.load(id) ?? saved;
        if (latest != null) {
          await SubtitleStore.save(latest.withContext(text));
        }
        ActiveWork.find(id)?.session.editContext(text);
      },
      onMetadataChanged: (meta) async {
        await saveAiMetadata(id, meta, fallback: saved);
      },
      onApply: (next) async {
        final latest = await SubtitleStore.load(id) ?? saved;
        if (latest != null) await SubtitleStore.save(latest.withCues(next));
        if (latest == null && item != null) {
          await VideoLibrary.saveCues(item, next, language: job.language);
        }
        ActiveWork.find(id)?.session.applyCues(next);
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final manager = SubtitleRevisionManager.instance;
    final style = Theme.of(context).textTheme.bodySmall;
    final lines = job.draft?.before.length ?? 0;
    return _Row(
      leading: Icon(
        job.running
            ? Icons.translate
            : job.applied
            ? Icons.check_circle_outline
            : Icons.edit_note_outlined,
      ),
      title: 'Dịch lại: ${job.title.isEmpty ? job.videoId : job.title}',
      body: job.running
          ? Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Đang dịch lại ${job.done}/${job.total} câu…',
                  style: style,
                ),
                const SizedBox(height: 4),
                LinearProgressIndicator(
                  value: job.total > 0 ? job.fraction : null,
                ),
              ],
            )
          : Text(
              job.error ??
                  (job.paused && job.hasIncomplete
                      ? 'Tạm dừng ở ${job.translatedCount}/${job.total} câu'
                      : job.applied
                      ? 'Đã áp dụng bản dịch mới ($lines câu)'
                      : 'Bản nháp sẵn sàng ($lines câu · Chờ áp dụng)'),
              style: job.error == null
                  ? style
                  : style?.copyWith(color: Theme.of(context).colorScheme.error),
            ),
      button: TextButton(
        onPressed: () => unawaited(_open(context)),
        child: Text(
          job.running
              ? 'Xem'
              : job.failedLines.isNotEmpty
              ? 'Xem câu lỗi'
              : 'Mở nháp',
        ),
      ),
      quickAction: job.running
          ? IconButton(
              tooltip: 'Dừng dịch lại',
              icon: const Icon(Icons.stop_circle_outlined),
              onPressed: () => unawaited(manager.cancel(job.videoId)),
            )
          : _removeProgress(() => unawaited(manager.dismiss(job.videoId))),
      menu: {
        if (job.running)
          'Huỷ dịch lại': () => unawaited(manager.cancel(job.videoId))
        else ...{
          if (job.hasIncomplete)
            'Thử lại phần còn thiếu': () =>
                unawaited(manager.retry(job.videoId)),
          'Bỏ nháp': () => unawaited(manager.dismiss(job.videoId)),
        },
      },
    );
  }
}
