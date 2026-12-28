import 'dart:async';

import 'package:flutter/material.dart';
import '../widgets/cue_list.dart';

import '../services/active_work.dart';
import '../services/ai_metadata.dart';
import '../services/open_page.dart';
import '../models/cue.dart';
import '../services/app_settings.dart';
import '../services/batch_retranslate.dart';
import '../services/openrouter_translator.dart';
import '../services/bookmarks.dart';
import '../services/subtitle_store.dart';
import '../services/subtitle_resume.dart';
import '../widgets/subtitle_resume.dart';
import '../services/translator.dart';
import '../services/translation_reports.dart';
import '../services/video_library.dart';
import '../widgets/common.dart';
import '../widgets/grouped_actions_sheet.dart';
import '../services/subtitle_revision.dart';
import '../widgets/subtitle_import.dart';
import '../widgets/tag_dialogs.dart';
import '../widgets/subtitle_revision.dart';

import '../widgets/library_dialogs.dart';

bool canOpenPage(String page) => page.startsWith('http') || isMediaPage(page);

/// "Làm lại từ đầu": after asking, stops any work on [s], deletes its
/// lines and opens the page to make them again from the start of the
/// film. True when it went ahead.
Future<bool> restartSubtitles(
  BuildContext context,
  SubsHeader s, {
  required int lines,
}) async {
  final name = s.title.isEmpty ? (Uri.tryParse(s.page)?.host ?? '') : s.title;
  final ok = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: const Text('Làm lại từ đầu?'),
      content: Text(
        'Nghe và dịch lại "$name" từ đầu khi phim chạy trên trang. '
        '$lines dòng cũ được cất riêng, có thể khôi phục.\n\n'
        'Chỉ muốn dịch lại câu sai thì dùng "Dịch lại"; còn thiếu đoạn thì '
        'dùng "Làm tiếp".',
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx, false),
          child: const Text('Huỷ'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(ctx, true),
          child: const Text('Làm lại'),
        ),
      ],
    ),
  );
  if (ok != true) return false;
  await ActiveWork.stop(ActiveWork.find(s.id)?.session);
  await SubtitleStore.startOver(s.id, fromPage: true);
  ActiveWork.forgetStopped(s.id);
  requestRestart(s.page);
  if (context.mounted) {
    toast(context, 'Mở trang, sẽ làm lại từ đầu khi phim chạy');
  }
  return true;
}

/// The lines of one film: read, corrected, translated again, exported.
class SubtitleViewScreen extends StatefulWidget {
  const SubtitleViewScreen({
    super.key,
    required this.title,
    required this.subtitle,
    required this.cues,
    required this.onDelete,
    this.saved,
    this.item,
    this.hasSavedAudio = false,
    this.onEditTags,
    this.onRelisten,
  });

  final String title;
  final String subtitle;
  final List<Cue> cues;
  final Future<void> Function() onDelete;

  /// Web entries can be renamed, translated again and edited.
  final SavedSubs? saved;
  final VideoItem? item;
  final bool hasSavedAudio;
  final Future<void> Function()? onEditTags;
  final Future<bool> Function(BuildContext dialogContext)? onRelisten;

  @override
  State<SubtitleViewScreen> createState() => _SubtitleViewState();
}

class _SubtitleViewState extends State<SubtitleViewScreen> {
  late String title = widget.title;
  late List<Cue> cues = widget.cues;
  bool _onlyMissing = false;
  late SavedSubs? saved = widget.saved;
  String get subtitle => widget.subtitle;
  Future<void> Function() get onDelete => widget.onDelete;

  @override
  void initState() {
    super.initState();
    SubtitleStore.changes.addListener(_onStoreChanged);
  }

  @override
  void dispose() {
    SubtitleStore.changes.removeListener(_onStoreChanged);
    super.dispose();
  }

  late int _seenVersion = SubtitleStore.versionOf(widget.saved?.id ?? '');

  void _onStoreChanged() {
    final id = saved?.id;
    if (id == null) return;
    final version = SubtitleStore.versionOf(id);
    if (version == _seenVersion) return;
    _seenVersion = version;
    unawaited(_refreshFromStore(id));
  }

  Future<void> _refreshFromStore(String id) async {
    final fresh = await SubtitleStore.load(id);
    if (!mounted || fresh == null || saved?.id != id) return;
    setState(() {
      saved = fresh;
      title = fresh.title.isEmpty ? title : fresh.title;
      cues = fresh.cues;
    });
  }

  Future<void> _store(SavedSubs next) async {
    await SubtitleStore.save(next);
    if (!mounted) return;
    setState(() {
      saved = next;
      title = next.title.isEmpty ? title : next.title;
      cues = next.cues;
    });
  }

  Future<String?> _ask(String heading, String initial, {int lines = 1}) =>
      askText(context, heading, initial: initial, lines: lines);

  Future<void> _rename() async {
    final s = saved;
    if (s == null) return;
    final name = await _ask('Đổi tên', title);
    if (name == null || name.isEmpty) return;
    final latest = await SubtitleStore.load(s.id) ?? s;
    await _store(latest.withTitle(name, userTitled: true));
    // Ngoại lệ E9: đồng bộ tên hai chiều sang Bookmark của trang tương ứng.
    if (latest.page.isNotEmpty && await Bookmarks.contains(latest.page)) {
      await Bookmarks.rename(latest.page, name, userTitled: true);
    }
  }

  Future<void> _rate() async {
    final s = saved;
    if (s == null) return;
    final picked = await pickFilmRating(
      context,
      title: title,
      initialRating: s.rating,
    );
    if (picked == null || !mounted) return;
    final latest = await SubtitleStore.load(s.id) ?? s;
    await _store(latest.withRating(picked));
    if (latest.page.isNotEmpty && await Bookmarks.contains(latest.page)) {
      await Bookmarks.update(latest.page, rating: picked);
    }
  }

  Future<void> _editLine(int i) async {
    if (saved == null && widget.item == null) return;
    final c = cues[i];
    final text = await _ask(
      'Sửa dòng ${formatTime(c.start)}'
      '${c.source.isNotEmpty && c.source != c.text ? '\n${c.source}' : ''}',
      c.text,
      lines: 2,
    );
    if (text == null || text.isEmpty || text == c.text) return;
    // The film may still be made: lines arrived while the box was open.
    final at = i < cues.length && _sameLine(cues[i], c)
        ? i
        : cues.indexWhere((x) => _sameLine(x, c));
    if (at < 0) {
      if (mounted) toast(context, 'Dòng này vừa thay đổi, hãy mở lại để sửa');
      return;
    }
    final next = List.of(cues)
      ..[at] = Cue(start: c.start, end: c.end, text: text, source: c.source);
    await _storeCues(next);
  }

  static bool _sameLine(Cue a, Cue b) =>
      a.start == b.start && a.end == b.end && a.source == b.source;

  Future<void> _storeCues(List<Cue> next) async {
    if (saved case final SavedSubs s) {
      ActiveWork.find(s.id)?.session.applyCues(next);
      await _store(s.withCues(next));
    } else if (widget.item case final VideoItem item) {
      ActiveWork.find(
        'file:${item.file.absolute.path}',
      )?.session.applyCues(next);
      await VideoLibrary.saveCues(item, next);
      if (mounted) setState(() => cues = next);
    }
  }

  Future<void> _editContext() async {
    final s = saved;
    final item = widget.item;
    if (s == null && item == null) return;
    final id = s?.id ?? 'file:${item!.file.absolute.path}';
    final initialContext =
        s?.filmContext ??
        (item != null ? (await VideoLibrary.loadSubtitleState(item))?.filmContext : null) ??
        '';
    if (!mounted) return;
    final controller = TextEditingController(text: initialContext);
    var summarizing = false;
    String? aiError;
    final bool? choice;
    try {
      choice = await showDialog<bool>(
        context: context,
        builder: (ctx) => StatefulBuilder(
          builder: (ctx, setDialog) => AlertDialog(
            title: const Text('Bối cảnh phim'),
            content: SizedBox(
              width: 460,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  TextField(
                    controller: controller,
                    minLines: 4,
                    maxLines: 10,
                    decoration: const InputDecoration(
                      hintText:
                          'Tóm tắt bối cảnh phim và nội dung chính của phim…',
                    ),
                  ),
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      // Yêu cầu F6: hỗ trợ AI làm lại bối cảnh cả cho phụ đề nhập từ file.
                      TextButton.icon(
                        onPressed: summarizing
                            ? null
                            : () async {
                                final t = Translator.createSummarizer(
                                  videoId: id,
                                  promptOverride: appSettings.summaryPrompt,
                                );
                                if (t == null) {
                                  setDialog(
                                    () => aiError =
                                        'Chưa có nguồn/API key tóm tắt trong Cài đặt dịch.',
                                  );
                                  return;
                                }
                                final lines = [
                                  for (final c in cues)
                                    if ((c.source.trim().isNotEmpty
                                            ? c.source
                                            : c.text)
                                        .trim()
                                        .isNotEmpty)
                                      (c.source.trim().isNotEmpty
                                              ? c.source
                                              : c.text)
                                          .trim(),
                                ];
                                if (lines.isEmpty) {
                                  await t.dispose();
                                  setDialog(
                                    () => aiError =
                                        'Chưa có câu thoại để tóm tắt.',
                                  );
                                  return;
                                }
                                setDialog(() {
                                  summarizing = true;
                                  aiError = null;
                                });
                                try {
                                  final text = (await t.summarize(
                                    title,
                                    '',
                                    lines,
                                    promptOverride: appSettings.summaryPrompt,
                                    fresh: true,
                                  )).trim();
                                  if (text.isNotEmpty) {
                                    final meta = parseFilmSummaryMetadata(
                                      text,
                                      fallbackTitle: title,
                                    );
                                    controller.text = meta.filmContext;
                                  }
                                } catch (e) {
                                  if (ctx.mounted) {
                                    setDialog(
                                      () => aiError = 'Chưa tóm tắt được: $e',
                                    );
                                  }
                                } finally {
                                  await t.dispose();
                                  if (ctx.mounted) {
                                    setDialog(() => summarizing = false);
                                  }
                                }
                              },
                        icon: summarizing
                            ? const SizedBox(
                                width: 14,
                                height: 14,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : const Icon(Icons.auto_awesome, size: 18),
                        label: Text(
                          summarizing
                              ? 'Đang tạo lại bối cảnh…'
                              : 'AI làm lại bối cảnh',
                        ),
                      ),
                    ],
                  ),
                  if (aiError != null)
                    Text(
                      aiError!,
                      style: TextStyle(
                        color: Theme.of(ctx).colorScheme.error,
                        fontSize: 12,
                      ),
                    ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('Huỷ'),
              ),
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('Lưu'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: const Text('Dịch lại với bối cảnh này'),
              ),
            ],
          ),
        ),
      );
      final value = controller.text.trim();
      if (choice == null || !mounted) return;
      ActiveWork.find(id)?.session.editContext(value);
      if (s != null) {
        final latest = await SubtitleStore.load(s.id) ?? s;
        await _store(latest.withContext(value));
      } else if (item != null) {
        await VideoLibrary.saveCues(item, cues, filmContext: value);
      }
      if (choice && mounted) await _revise(all: true);
    } finally {
      controller.dispose();
    }
  }

  Future<void> _retitleWithAi({bool createTags = false}) async {
    final s = saved;
    if (s == null) return;
    final choice = await askRetitle(
      context,
      hasUserTitle: s.userTitled,
      createTags: createTags,
    );
    if (choice == null || !mounted) return;
    if (!BatchRetranslate.canMakeMetadata(tagsOnly: choice.tagsOnly)) {
      toast(
        context,
        'Chưa có nguồn hoặc key AI cho tác vụ này. Mở Phân công AI trong Cách dịch.',
      );
      return;
    }
    final taskLabel = choice.tagsOnly ? 'tag' : 'tiêu đề & tag';
    final added = BatchRetranslate.enqueueRetitle(
      [s.id],
      replaceTags: choice.replaceTags,
      tagsOnly: choice.tagsOnly,
      overwriteUserTitle: choice.overwriteUserTitle,
      titles: {s.id: title},
      onFilmDone: (_, error) async {
        if (!mounted) return;
        if (error != null) {
          toast(context, 'Chưa cập nhật $taskLabel. $error');
          return;
        }
        final updated = await SubtitleStore.load(s.id);
        if (!mounted || updated == null) return;
        setState(() {
          saved = updated;
          if (updated.title.isNotEmpty) title = updated.title;
        });
        toast(context, 'Đã cập nhật $taskLabel');
      },
    );
    if (added == 0 && mounted) {
      toast(context, 'Phim này đang trong hàng chờ xử lý');
    } else if (mounted) {
      toast(context, 'Đã xếp việc. Xem tiến trình ở Trang lưu → Đang xử lý.');
    }
  }

  Future<void> _revise({
    int? index,
    bool onlyMissing = false,
    bool all = false,
  }) async {
    final selected = index == null ? null : cues[index];
    final id = saved?.id ?? 'file:${widget.item!.file.absolute.path}';
    final language =
        saved?.language ?? await VideoLibrary.subtitleLanguage(widget.item!);
    if (!mounted) return;
    await showSubtitleRevision(
      context,
      videoId: id,
      language: language,
      initialIndex: index,
      initialCue: selected,
      onlyMissing: onlyMissing,
      filmContext: saved?.filmContext ?? '',
      title: title,
      all: all,
      currentCues: () => List.of(ActiveWork.find(id)?.session.cues ?? cues),
      onContextChanged: (value) async {
        ActiveWork.find(id)?.session.editContext(value);
        if (saved != null) {
          final latest = await SubtitleStore.load(saved!.id) ?? saved!;
          await _store(latest.withContext(value));
        } else if (widget.item != null) {
          await VideoLibrary.saveCues(widget.item!, cues, filmContext: value);
        }
      },
      onMetadataChanged: (meta) async {
        final next = await saveAiMetadata(id, meta, fallback: saved);
        if (saved != null && next != null) {
          if (mounted) {
            setState(() {
              saved = next;
              if (next.title.isNotEmpty) title = next.title;
            });
          }
        } else if (widget.item != null) {
          final state = await VideoLibrary.loadSubtitleState(widget.item!);
          final nextTags = meta.tagsFor(state?.tags ?? const []);
          await VideoLibrary.saveCues(
            widget.item!,
            cues,
            filmContext: meta.filmContext,
            tags: nextTags,
          );
        }
      },
      onApply: _storeCues,
    );
  }

  Future<void> _lineActions(int index) async {
    final action = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              title: Text(
                'Câu ${index + 1} · ${formatTime(cues[index].start)}',
              ),
            ),
            ListTile(
              leading: const Icon(Icons.translate),
              title: const Text('Yêu cầu dịch lại câu này…'),
              onTap: () => Navigator.pop(context, 'revise'),
            ),
            ListTile(
              leading: const Icon(Icons.edit_outlined),
              title: const Text('Báo dịch sai'),
              onTap: () => Navigator.pop(context, 'report'),
            ),
            ListTile(
              leading: const Icon(Icons.edit_outlined),
              title: const Text('Sửa bằng tay'),
              onTap: () => Navigator.pop(context, 'edit'),
            ),
          ],
        ),
      ),
    );
    if (!mounted) return;
    if (action == 'report') {
      try {
        await TranslationReports.add(
          cues,
          index,
          saved?.language ?? await VideoLibrary.subtitleLanguage(widget.item!),
        );
        if (mounted) toast(context, 'Đã lưu báo cáo dịch sai trên máy.');
      } catch (_) {
        if (mounted) toast(context, 'Không lưu được báo cáo');
      }
    }
    if (action == 'revise') await _revise(index: index);
    if (action == 'edit') await _editLine(index);
  }

  Future<void> _export(BuildContext context) async {
    try {
      final name = await SubtitleStore.exportSrt(title, cues);
      if (context.mounted) {
        toast(context, 'Đã lưu $name, xem trong app Tệp > Video Sub');
      }
    } catch (e) {
      if (context.mounted) toast(context, 'Không lưu được: $e');
    }
  }

  Future<void> _delete(BuildContext context) async {
    final ok =
        await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            title: const Text('Xoá phụ đề?'),
            content: Text(
              'Xoá phụ đề và âm thanh đã giữ của "$title". Trang đã lưu không bị ảnh hưởng.',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: const Text('Huỷ'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(context, true),
                child: const Text('Xoá'),
              ),
            ],
          ),
        ) ==
        true;
    if (!ok) return;
    await onDelete();
    if (context.mounted) Navigator.pop(context);
  }

  Future<void> _importSrtReplace() async {
    final s = saved;
    if (s == null) return;
    if (s.cues.isNotEmpty &&
        !await confirmMany(
          context,
          'Thay thế phụ đề hiện có?',
          'Thay ${s.cues.length} dòng phụ đề hiện có của "${s.title}" bằng file phụ đề mới?',
          action: 'Chọn file',
        )) {
      return;
    }
    if (!mounted) return;
    final imported = await importSubtitleFile(context);
    if (imported == null || !mounted) return;
    final latest = await SubtitleStore.load(s.id) ?? s;
    final next = SavedSubs.forImport(
      id: latest.id,
      title: latest.title.isEmpty
          ? imported.fileName.replaceFirst(RegExp(r'\.[^.]+$'), '')
          : latest.title,
      page: latest.page,
      source: latest.source,
      language: imported.language,
      cues: imported.cues,
      duration: latest.duration,
      pageTitle: latest.pageTitle,
      previous: latest,
      preserveContext: false,
    );
    await _store(next);
    if (imported.picture != null) {
      await Bookmarks.saveThumb(
        Bookmarks.subtitlePictureKey(latest.id),
        imported.picture!,
      );
    }
    if (imported.translateInBackground) {
      enqueueImportedSubtitleTranslation(
        latest.id,
        onDone: (err) async {
          if (!mounted) return;
          if (err != null) {
            toast(context, 'Dịch phụ đề bị gián đoạn: $err');
            return;
          }
          final updated = await SubtitleStore.load(latest.id);
          if (updated != null && mounted) {
            setState(() {
              saved = updated;
              cues = updated.cues;
            });
          }
        },
      );
    } else if (imported.summarizeContextInBackground) {
      enqueueImportedSubtitleContextOnly(
        latest.id,
        onDone: (err) async {
          if (!mounted || err != null) return;
          final updated = await SubtitleStore.load(latest.id);
          if (updated != null && mounted) {
            setState(() => saved = updated);
            toast(context, 'Đã tạo xong bối cảnh cho "${updated.title}"');
          }
        },
      );
    } else {
      enqueueImportedFilmMetadata(latest.id);
    }
    if (mounted) {
      toast(
        context,
        imported.translateInBackground
            ? 'Đã nhập ${imported.cues.length} dòng từ ${imported.fileName} — đang dịch ngầm sang tiếng Việt'
            : 'Đã nhập ${imported.cues.length} dòng từ ${imported.fileName}',
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = saved;
    final canRetranslate = s != null && cues.isNotEmpty;
    final canReviseLines = (s != null || widget.item != null) && cues.isNotEmpty;
    final canRelisten =
        s != null &&
        !s.imported &&
        widget.hasSavedAudio &&
        widget.onRelisten != null;
    final canRestart = s != null && canOpenPage(s.page);
    final hasRedo =
        canRetranslate ||
        canReviseLines ||
        canRelisten ||
        canRestart ||
        s != null;

    return Scaffold(
      appBar: AppBar(
        title: GestureDetector(
          onTap: s == null ? null : _rename,
          child: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis),
        ),
        actions: [
          if (s != null || widget.item != null)
            IconButton(
              tooltip: 'Bối cảnh phim',
              icon: const Icon(Icons.menu_book),
              onPressed: _editContext,
            ),
          if (hasRedo)
            PopupMenuButton<String>(
              tooltip: 'Làm lại',
              icon: const Icon(Icons.replay),
              onSelected: (v) async {
                switch (v) {
                  case 'retitle':
                    await _retitleWithAi();
                  case 'createTags':
                    await _retitleWithAi(createTags: true);
                  case 'retranslate':
                    await _revise(all: true);
                  case 'revise':
                    await _revise();
                  case 'import':
                    await _importSrtReplace();
                  case 'relisten':
                    if (await widget.onRelisten!(context) && context.mounted) {
                      Navigator.pop(context);
                    }
                  case 'restart':
                    if (await restartSubtitles(
                          context,
                          s!,
                          lines: cues.length,
                        ) &&
                        context.mounted) {
                      Navigator.popUntil(context, (r) => r.isFirst);
                    }
                }
              },
              itemBuilder: (_) => [
                if (s != null)
                  const PopupMenuItem(
                    value: 'createTags',
                    child: ListTile(
                      leading: Icon(Icons.auto_awesome_outlined),
                      title: Text('Tạo tag bằng AI'),
                    ),
                  ),
                if (canRetranslate)
                  const PopupMenuItem(
                    value: 'retitle',
                    child: ListTile(
                      leading: Icon(Icons.auto_awesome),
                      title: Text('AI làm lại tiêu đề & tag'),
                    ),
                  ),
                if (canRetranslate)
                  const PopupMenuItem(
                    value: 'retranslate',
                    child: ListTile(
                      leading: Icon(Icons.translate),
                      title: Text('Dịch lại (giữ câu gốc & âm thanh)'),
                    ),
                  ),
                if (canReviseLines)
                  const PopupMenuItem(
                    value: 'revise',
                    child: ListTile(
                      leading: Icon(Icons.tune),
                      title: Text('Yêu cầu dịch lại (chọn đoạn)…'),
                    ),
                  ),
                if (s != null)
                  const PopupMenuItem(
                    value: 'import',
                    child: ListTile(
                      leading: Icon(Icons.subtitles_outlined),
                      title: Text('Nhập file .srt thay thế…'),
                    ),
                  ),
                if (canRelisten)
                  const PopupMenuItem(
                    value: 'relisten',
                    child: ListTile(
                      leading: Icon(Icons.graphic_eq),
                      title: Text('Nhận dạng lại từ âm thanh đã lưu'),
                    ),
                  ),
                if (canRestart)
                  const PopupMenuItem(
                    value: 'restart',
                    child: ListTile(
                      leading: Icon(Icons.restart_alt),
                      title: Text('Làm lại phụ đề từ đầu'),
                    ),
                  ),
              ],
            ),
          if (s != null && s.canResume && ActiveWork.find(s.id) == null)
            IconButton(
              tooltip: 'Làm tiếp',
              icon: const Icon(Icons.play_circle_outline),
              onPressed: () async {
                final result = await resumeStoredSubtitles(context, s.id);
                if (!context.mounted) return;
                if (result == SubtitleResumeResult.needsSource &&
                    canOpenPage(s.page)) {
                  Navigator.popUntil(context, (r) => r.isFirst);
                } else if (result == SubtitleResumeResult.started ||
                    result == SubtitleResumeResult.alreadyRunning) {
                  Navigator.pop(context);
                }
              },
            ),
          if (canOpenPage(s?.page ?? ''))
            IconButton(
              tooltip: 'Mở trang này để xem',
              icon: const Icon(Icons.open_in_browser),
              onPressed: () {
                requestOpenPage(s!.page);
                Navigator.popUntil(context, (r) => r.isFirst);
              },
            ),
          IconButton(
            tooltip: 'Thêm',
            icon: const Icon(Icons.more_vert),
            onPressed: () => showGroupedActions(
              context,
              header: GroupedSheetHeader(
                title: title,
                subtitle: '${cues.length} dòng',
              ),
              groups: [
                GroupedActionSection(
                  title: 'Thông tin',
                  items: [
                    if (widget.onEditTags case final edit?)
                      GroupedActionItem(
                        label: 'Sửa tag',
                        icon: Icons.label_outline,
                        onTap: edit,
                      ),
                    if (s != null) ...[
                      GroupedActionItem(
                        label: 'Đổi tên',
                        icon: Icons.drive_file_rename_outline,
                        value: title,
                        onTap: _rename,
                      ),
                      GroupedActionItem(
                        label: 'Chấm điểm',
                        icon: s.rating > 0
                            ? Icons.star_rounded
                            : Icons.star_outline_rounded,
                        value: s.rating > 0 ? '${s.rating}/5 sao' : 'Chưa chấm',
                        onTap: _rate,
                      ),
                    ],
                  ],
                ),
                GroupedActionSection(
                  title: 'Gửi / xuất',
                  items: [
                    GroupedActionItem(
                      label: 'Lưu file .srt',
                      icon: Icons.download_outlined,
                      enabled: cues.isNotEmpty,
                      onTap: () => _export(context),
                    ),
                  ],
                ),
                GroupedActionSection(
                  title: 'Dọn dẹp',
                  items: [
                    GroupedActionItem(
                      label: 'Xoá',
                      icon: Icons.delete_outline,
                      destructive: true,
                      onTap: () => _delete(context),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
            child: Text(
              '$subtitle\n${cues.length} dòng',
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ),
          if (saved?.id ?? (widget.item == null ? null : 'file:${widget.item!.file.absolute.path}') case final String jobId)
            ListenableBuilder(
              listenable: SubtitleRevisionManager.instance,
              builder: (context, _) {
                final job = SubtitleRevisionManager.instance.jobFor(jobId);
                if (job == null || !job.running) return const SizedBox.shrink();
                return Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 12, 8),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      LinearProgressIndicator(
                        value: job.total > 0 ? job.fraction : null,
                      ),
                      const SizedBox(height: 4),
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              'Đang dịch ngầm ${job.done}/${job.total} câu…',
                              style: Theme.of(context).textTheme.bodySmall,
                            ),
                          ),
                          TextButton(
                            onPressed: () => unawaited(
                              SubtitleRevisionManager.instance.cancel(job.videoId),
                            ),
                            child: const Text('Dừng'),
                          ),
                        ],
                      ),
                    ],
                  ),
                );
              },
            ),
          _missingFilter(),
          if (saved != null || widget.item != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 6),
              child: Text(
                'Chạm vào một dòng để sửa hoặc yêu cầu dịch lại',
                style: Theme.of(context).textTheme.labelSmall,
              ),
            ),
          const Divider(height: 1),
          Expanded(
            child: CueList(
              cues: cues,
              indices: _onlyMissing ? _missingIndices : null,
              emptyMessage: _onlyMissing
                  ? 'Không còn câu chưa dịch'
                  : 'Chưa có dòng phụ đề nào',
              statusFor: (cue) => cue.needsTranslation ? 'Chưa dịch' : null,
              onTap: saved == null && widget.item == null ? null : _lineActions,
            ),
          ),
        ],
      ),
    );
  }

  List<int> get _missingIndices => [
    for (var i = 0; i < cues.length; i++)
      if (cues[i].needsTranslation) i,
  ];

  Widget _missingFilter() {
    final missing = _missingIndices.length;
    if (missing == 0 && !_onlyMissing) return const SizedBox.shrink();
    return Wrap(
      spacing: 8,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        FilterChip(
          label: Text('Chưa dịch ($missing)'),
          selected: _onlyMissing,
          onSelected: (value) => setState(() => _onlyMissing = value),
        ),
        if (missing > 0 && (saved != null || widget.item != null))
          TextButton(
            onPressed: () => _revise(onlyMissing: true),
            child: const Text('Dịch lại câu chưa dịch'),
          ),
      ],
    );
  }
}
