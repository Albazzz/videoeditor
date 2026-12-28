import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../models/cue.dart';
import 'active_work.dart';
import 'ai_work.dart';
import 'app_log.dart';
import 'app_settings.dart';
import 'ai_metadata.dart';
import 'bookmarks.dart';
import 'openrouter_translator.dart';
import 'subtitle_revision.dart';
import 'subtitle_store.dart';
import 'translator.dart';
import 'video_library.dart';

/// Makes a summarizer for one film, or null when none is set up.
typedef BatchSummarizerFactory = OpenRouterTranslator? Function(String videoId);

typedef MetadataWork = ({
  String title,
  bool metadataOnly,
  bool tagsOnly,
  bool running,
  int done,
  int total,
  String? error,
  String? model,
  DateTime? retryAt,
});

class _BatchTask {
  bool cancelled = false;
  bool translating = false;
  OpenRouterTranslator? summarizer;
}

typedef _MetadataProgress = void Function(String? title, int done, int total);

/// "Dịch lại" for several saved subtitles at once, one film after another:
/// keeps the recognized lines and the audio, summarizes first when a film
/// has no summary yet (or when asked to redo every summary), then
/// re-translates every line and puts the result straight into the saved
/// subtitles.
class BatchRetranslate {
  BatchRetranslate._();

  /// Films still waiting or being worked on, for screens.
  static final pending = ValueNotifier<int>(0);
  static bool get running => pending.value > 0;
  static final _queued = <String, _BatchTask>{};
  static Future<void> _chain = Future.value();
  static final metadataWork = ValueNotifier<Map<String, MetadataWork>>(
    const {},
  );
  static final _metadataRetries = <String, VoidCallback>{};
  static final _completedMetadata = <(String, String), FilmSummaryMetadata>{};

  static bool canRetryMetadata(String id) => _metadataRetries.containsKey(id);

  static void retryMetadata(String id) => _metadataRetries[id]?.call();

  static void dismissMetadataError(String id) {
    if (metadataWork.value[id]?.error == null) return;
    metadataWork.value = Map.unmodifiable({...metadataWork.value}..remove(id));
    _metadataRetries.remove(id);
  }

  static void _hideProgress(String id) {
    if (!metadataWork.value.containsKey(id)) return;
    metadataWork.value = Map.unmodifiable({...metadataWork.value}..remove(id));
  }

  static Future<void> cancel(String id) async {
    final task = _queued.remove(id);
    if (task == null) return;
    task.cancelled = true;
    _metadataRetries.remove(id);
    _hideProgress(id);
    pending.value = _queued.length;
    if (task.translating) {
      await SubtitleRevisionManager.instance.cancel(id);
    } else {
      await task.summarizer?.dispose();
    }
  }

  /// Whether a summarizer is configured (needed for films with no summary).
  static bool get canSummarize => canMakeMetadata();

  static bool canMakeMetadata({bool tagsOnly = false}) =>
      tagsOnly && appSettings.aiWorkProfile(AiWork.tags) != null
      ? appSettings.hasAiWorkKeys(AiWork.tags)
      : appSettings.resolveSummaryTarget()?.configured ?? false;

  /// Queues [ids]. Films already queued, or with a re-translation still
  /// running, are left alone unless [replaceExisting] is true (used when
  /// replacing an imported subtitle file). Returns how many were added.
  static int enqueue(
    List<String> ids, {
    bool resummarize = false,
    bool metadataOnly = false,
    bool requireSummary = true,
    bool replaceExisting = false,
    bool importedFile = false,
    bool replaceTags = false,
    bool tagsOnly = false,
    bool overwriteUserTitle = false,
    Map<String, String> titles = const {},
    BatchSummarizerFactory? createSummarizer,
    RevisionTranslatorFactory? createTranslator,
    void Function(String videoId, String? error)? onFilmDone,
  }) => _enqueue(
    ids,
    resummarize: resummarize,
    metadataOnly: metadataOnly,
    requireSummary: requireSummary,
    replaceExisting: replaceExisting,
    importedFile: importedFile,
    replaceTags: replaceTags,
    tagsOnly: tagsOnly,
    overwriteUserTitle: overwriteUserTitle,
    titles: titles,
    createSummarizer: createSummarizer,
    createTranslator: createTranslator,
    onFilmDone: onFilmDone,
  );

  static int _enqueue(
    List<String> ids, {
    bool resummarize = false,
    bool metadataOnly = false,
    bool requireSummary = true,
    bool replaceExisting = false,
    bool importedFile = false,
    bool replaceTags = false,
    bool tagsOnly = false,
    bool overwriteUserTitle = false,
    Map<String, String> titles = const {},
    BatchSummarizerFactory? createSummarizer,
    RevisionTranslatorFactory? createTranslator,
    void Function(String videoId, String? error)? onFilmDone,
    Future<String?> Function(_BatchTask, _MetadataProgress)? automaticMetadata,
  }) {
    final fresh = <String, _BatchTask>{};
    for (final id in ids.toSet()) {
      if (replaceExisting) {
        final inRevision = _queued[id]?.translating ?? false;
        unawaited(cancel(id));
        if (!inRevision &&
            (SubtitleRevisionManager.instance.jobFor(id)?.running ?? false)) {
          unawaited(SubtitleRevisionManager.instance.cancel(id));
        }
      }
      if (_queued.containsKey(id)) continue;
      fresh[id] = _queued[id] = _BatchTask();
    }
    if (fresh.isEmpty) return 0;
    metadataWork.value = Map.unmodifiable({
      ...metadataWork.value,
      for (final id in fresh.keys)
        id: (
          title: titles[id] ?? 'Phim đã chọn',
          metadataOnly: metadataOnly,
          tagsOnly: tagsOnly,
          running: false,
          done: 0,
          total: 0,
          error: null,
          model: null,
          retryAt: null,
        ),
    });
    pending.value = _queued.length;
    String? batchConfigurationError;
    for (final MapEntry(key: id, value: task) in fresh.entries) {
      _chain = _chain.then((_) async {
        String? error;
        void progress(String? name, int done, int total) {
          if (task.cancelled) return;
          final current = metadataWork.value[id];
          metadataWork.value = Map.unmodifiable({
            ...metadataWork.value,
            id: (
              title: name ?? titles[id] ?? 'Phim đã chọn',
              metadataOnly: metadataOnly,
              tagsOnly: tagsOnly,
              running: true,
              done: done,
              total: total,
              error: null,
              model: current?.model,
              retryAt: current?.retryAt,
            ),
          });
        }

        try {
          if (!task.cancelled) {
            progress(null, 0, 0);
            error = automaticMetadata != null
                ? await automaticMetadata(task, progress)
                : batchConfigurationError == null
                ? await _one(
                    id,
                    task: task,
                    resummarize: resummarize || metadataOnly,
                    metadataOnly: metadataOnly,
                    requireSummary: requireSummary,
                    replaceExisting: replaceExisting,
                    importedFile: importedFile,
                    replaceTags: replaceTags,
                    tagsOnly: tagsOnly,
                    overwriteUserTitle: overwriteUserTitle,
                    createSummarizer:
                        createSummarizer ??
                        (id) => Translator.createSummarizer(
                          videoId: id,
                          work: tagsOnly ? AiWork.tags : AiWork.summary,
                        ),
                    createTranslator: createTranslator,
                    onSummaryProgress: progress,
                  )
                : 'Đã dừng lô. $batchConfigurationError';
          }
        } on OpenRouterError catch (e) {
          error = e.message;
          if (e.incompatibleModel || e.statusCode == 400 && e.permanent) {
            batchConfigurationError = e.message;
          }
        } catch (e) {
          error = '$e';
        } finally {
          if (identical(_queued[id], task)) {
            _queued.remove(id);
            pending.value = _queued.length;
            final current = metadataWork.value[id];
            final next = {...metadataWork.value}..remove(id);
            if (error != null && current != null) {
              next[id] = (
                title: current.title,
                metadataOnly: metadataOnly,
                tagsOnly: tagsOnly,
                running: false,
                done: current.done,
                total: current.total,
                error: AppLog.sanitize(error),
                model: current.model,
                retryAt: null,
              );
            }
            metadataWork.value = Map.unmodifiable(next);
            if (error == null) _metadataRetries.remove(id);
          }
        }
        if (task.cancelled) error = 'đã dừng';
        if (error != null && !task.cancelled) {
          AppLog.e('dịch lại', 'Bỏ qua $id: $error');
        }
        if (!task.cancelled || !_queued.containsKey(id)) {
          try {
            onFilmDone?.call(id, error);
          } catch (e) {
            AppLog.e('dịch lại', 'Không thể thông báo kết quả $id: $e');
          }
        }
      });
    }
    return fresh.length;
  }

  /// Queues titles and tags independently of subtitle translation and context.
  /// [bookmark] is supplied only for an explicit save of a web page.
  static bool enqueueAutomaticMetadata(
    String id, {
    Bookmark? bookmark,
    String title = '',
    String description = '',
    bool refreshPerformers = false,
  }) {
    if (_queued.containsKey(id) ||
        FilmMetadataDraft.pending.value.containsKey(id)) {
      return false;
    }
    final epoch = SubtitleStore.epochOf(id);
    void retry() => enqueueAutomaticMetadata(
      id,
      bookmark: bookmark,
      title: title,
      description: description,
      refreshPerformers: refreshPerformers,
    );
    _metadataRetries[id] = retry;
    return _enqueue(
          [id],
          metadataOnly: true,
          titles: {if (title.isNotEmpty) id: title},
          automaticMetadata: (task, progress) async {
            bool obsolete() =>
                task.cancelled || SubtitleStore.epochOf(id) != epoch;
            final live = ActiveWork.find(id);
            final localVideo = bookmark == null && id.startsWith('file:')
                ? VideoItem(File(id.substring(5)), false)
                : null;
            final saved = bookmark != null
                ? null
                : localVideo == null
                ? await SubtitleStore.load(id)
                : await VideoLibrary.loadSubtitleState(localVideo);
            if (obsolete() ||
                (bookmark == null &&
                    saved == null &&
                    live == null &&
                    localVideo == null)) {
              return null;
            }
            final preferredTitle = bookmark?.originalTitle.isNotEmpty == true
                ? bookmark!.originalTitle
                : title;
            final input = preferredTitle.trim().isNotEmpty
                ? preferredTitle.trim()
                : (saved?.pageTitle.isNotEmpty == true
                      ? saved!.pageTitle
                      : saved?.title ?? live?.title ?? localVideo?.name ?? '');
            final page =
                bookmark?.url ?? saved?.page ?? live?.saver?.page ?? '';
            if (input.isEmpty ||
                input == page ||
                input == Uri.tryParse(page)?.host) {
              return null;
            }
            final preferredDescription =
                bookmark?.description.isNotEmpty == true
                ? bookmark!.description
                : description;
            final sourceDescription = preferredDescription.isNotEmpty
                ? preferredDescription
                : (saved?.pageDescription.isNotEmpty == true
                      ? saved!.pageDescription
                      : live?.session.filmDescription ?? '');
            if (bookmark != null &&
                !(await Bookmarks.load()).any(
                  (b) =>
                      Bookmarks.key(b.url) == Bookmarks.key(page) &&
                      b.added.millisecondsSinceEpoch ==
                          bookmark.added.millisecondsSinceEpoch,
                )) {
              return null;
            }
            if (obsolete()) return null;
            final cacheKey = (
              page.startsWith('http') && bookmark != null
                  ? Bookmarks.key(page)
                  : id,
              titleKey(input),
            );
            final fromBookmark = page.startsWith('http')
                ? _completedMetadata[(Bookmarks.key(page), cacheKey.$2)]
                : null;
            var meta = refreshPerformers
                ? null
                : _completedMetadata[cacheKey] ??
                      (fromBookmark?.creditedPerformers.isNotEmpty == true ||
                              sourceDescription.isEmpty
                          ? fromBookmark
                          : null);
            final errors = <String>[];
            if (meta == null) {
              final tagAi = Translator.createSummarizer(
                videoId: id,
                work: AiWork.tags,
              );
              final titleAi =
                  refreshPerformers ||
                      (saved?.userTitled ?? bookmark?.userTitled ?? false)
                  ? null
                  : Translator.createSummarizer(
                      videoId: id,
                      work: AiWork.title,
                    );
              try {
                var done = 0;
                final total =
                    (tagAi == null ? 0 : 1) + (titleAi == null ? 0 : 1);
                progress(input, done, total);
                Future<T?> request<T>(
                  String label,
                  OpenRouterTranslator ai,
                  Future<T> Function() run,
                ) async {
                  try {
                    return await _runMetadataRequest(id, task, ai, run);
                  } catch (e) {
                    errors.add(
                      '$label — ${e is OpenRouterError ? e.message : e}',
                    );
                    return null;
                  } finally {
                    progress(input, ++done, total);
                  }
                }

                final needsTitle =
                    !refreshPerformers &&
                    !(saved?.userTitled ?? bookmark?.userTitled ?? false);
                if (tagAi == null) errors.add('Chưa có key AI cho tag');
                if (titleAi == null && needsTitle) {
                  errors.add('Chưa có key AI cho tiêu đề');
                }
                final tagOutput = tagAi == null
                    ? ''
                    : await request(
                            'Tag',
                            tagAi,
                            () => tagAi.summarize(input, sourceDescription, [
                              for (final cue in saved?.cues ?? const <Cue>[])
                                cue.source.isNotEmpty ? cue.source : cue.text,
                            ], promptOverride: kTagPrompt),
                          ) ??
                          '';
                if (obsolete()) return null;
                final tagMeta = parseFilmSummaryMetadata(
                  tagOutput,
                  fallbackTitle: input,
                  description: sourceDescription,
                );
                final titleMeta = titleAi == null
                    ? null
                    : await request(
                        'Tiêu đề',
                        titleAi,
                        () => titleAi.translateFilmTitleMetadata(
                          input,
                          description: sourceDescription,
                        ),
                      );
                if (obsolete()) return null;
                final performers = {
                  ...tagMeta.creditedPerformers,
                  ...?titleMeta?.creditedPerformers,
                };
                meta = parseFilmSummaryMetadata(
                  [
                    if (titleMeta?.suggestedTitle.isNotEmpty == true)
                      'Tiêu đề: ${titleMeta!.suggestedTitle}',
                    if (performers.isNotEmpty)
                      'Diễn viên: ${performers.join(', ')}',
                    tagOutput,
                  ].join('\n'),
                  fallbackTitle: input,
                  description: sourceDescription,
                );
                if (tagOutput.isNotEmpty && !tagMeta.hasTagFields) {
                  errors.add('AI thiếu các trường tag');
                }
                if (titleMeta != null && titleMeta.suggestedTitle.isEmpty) {
                  errors.add('AI trả tiêu đề trống');
                }
              } finally {
                await tagAi?.dispose();
                await titleAi?.dispose();
              }
            }
            if (obsolete()) return null;
            final tags = refreshPerformers
                ? meta.creditedPerformers
                      .where(appSettings.isSharedTagVisible)
                      .toList()
                : meta.suggestedTags
                      .where(appSettings.isSharedTagVisible)
                      .toList();
            final titleOut = refreshPerformers ? '' : meta.suggestedTitle;
            await FilmMetadataDraft.reviewOrApply(
              id: id,
              film: saved?.title ?? bookmark?.title ?? input,
              title: titleOut,
              tags: tags,
              apply: (title, selectedTags) async {
                if (obsolete()) return;
                final editedTitle = title.isNotEmpty && title != titleOut;
                final running = ActiveWork.find(id);
                final visibleTags = selectedTags
                    .where(appSettings.isSharedTagVisible)
                    .toList();
                if (localVideo != null) {
                  await VideoLibrary.updateFilmMetadata(
                    localVideo,
                    title,
                    visibleTags,
                    userTitled: editedTitle,
                    isCancelled: obsolete,
                  );
                  if (!obsolete()) {
                    running?.session.mergeFilmMetadata(title, visibleTags);
                  }
                } else if (bookmark == null) {
                  final saver = running?.saver;
                  if (saver != null) {
                    await saver.updateFilmMetadata(
                      title,
                      visibleTags,
                      userTitled: editedTitle,
                      isCancelled: obsolete,
                    );
                  } else {
                    await SubtitleStore.updateFilmMetadata(
                      id,
                      title,
                      visibleTags,
                      userTitled: editedTitle,
                      ifEpoch: epoch,
                      isCancelled: obsolete,
                    );
                  }
                }
                if (!obsolete() && page.startsWith('http')) {
                  await Bookmarks.applyAiMetadata(
                    page,
                    suggestedTitle: title,
                    suggestedTags: visibleTags,
                    userTitled: editedTitle,
                    ifAdded: bookmark?.added,
                    isCancelled: obsolete,
                  );
                }
              },
            );
            if (!obsolete() && !refreshPerformers && errors.isEmpty) {
              _completedMetadata[cacheKey] = meta;
              if (_completedMetadata.length > 200) {
                _completedMetadata.remove(_completedMetadata.keys.first);
              }
            }
            return errors.isEmpty ? null : errors.join(' · ');
          },
        ) >
        0;
  }

  static Future<T> _runMetadataRequest<T>(
    String id,
    _BatchTask task,
    OpenRouterTranslator client,
    Future<T> Function() request,
  ) async {
    task.summarizer = client;
    client.onRequestState = (model, retryAt) {
      final current = metadataWork.value[id];
      if (task.cancelled || current == null) return;
      metadataWork.value = Map.unmodifiable({
        ...metadataWork.value,
        id: (
          title: current.title,
          metadataOnly: true,
          tagsOnly: current.tagsOnly,
          running: true,
          done: current.done,
          total: current.total,
          error: null,
          model: model,
          retryAt: retryAt,
        ),
      });
    };
    try {
      return await request();
    } finally {
      task.summarizer = null;
    }
  }

  /// Queues [ids] to regenerate AI title, tags, and film context without
  /// re-translating every subtitle line; with [tagsOnly] the title and the
  /// context stay as they are.
  static int enqueueRetitle(
    List<String> ids, {
    bool replaceTags = true,
    bool tagsOnly = false,
    bool overwriteUserTitle = false,
    Map<String, String> titles = const {},
    BatchSummarizerFactory? createSummarizer,
    void Function(String videoId, String? error)? onFilmDone,
  }) => enqueue(
    ids,
    metadataOnly: true,
    replaceTags: replaceTags,
    tagsOnly: tagsOnly,
    overwriteUserTitle: overwriteUserTitle,
    titles: titles,
    createSummarizer: createSummarizer,
    onFilmDone: onFilmDone,
  );

  /// Waits for everything queued so far (tests).
  @visibleForTesting
  static Future<void> idle() => _chain;

  static Future<String?> _one(
    String id, {
    required _BatchTask task,
    required bool resummarize,
    required bool metadataOnly,
    required bool requireSummary,
    bool replaceExisting = false,
    required bool importedFile,
    required bool replaceTags,
    required bool tagsOnly,
    required bool overwriteUserTitle,
    required BatchSummarizerFactory createSummarizer,
    RevisionTranslatorFactory? createTranslator,
    void Function(String title, int done, int total)? onSummaryProgress,
  }) async {
    final manager = SubtitleRevisionManager.instance;
    if (replaceExisting && manager.jobFor(id) != null) {
      await manager.dismiss(id);
    }
    if (!metadataOnly && (manager.jobFor(id)?.running ?? false)) {
      return 'đang dịch lại';
    }
    var saved = await SubtitleStore.load(id);
    var isStoreEntry = saved != null;
    if (saved == null && id.startsWith('file:')) {
      final item = VideoItem(File(id.substring(5)), false);
      saved = await VideoLibrary.loadSubtitleState(item);
      if (saved == null) {
        final fileCues = await VideoLibrary.loadCues(item);
        if (fileCues.isNotEmpty) {
          saved = SavedSubs(
            id: id,
            title: item.name,
            page: item.file.uri.toString(),
            source: item.file.path,
            language: 'auto',
            updated: DateTime.now(),
            cues: fileCues,
            covered: const [],
            duration: fileCues.last.end,
          );
        }
      }
    }
    if (saved == null) return 'không còn phụ đề';
    if (task.cancelled) return null;
    onSummaryProgress?.call(saved.title, 0, 0);
    final live = ActiveWork.find(id)?.session;
    final rawCues = List.of(live?.cues ?? saved.cues);
    // Ensure imported cues have source populated if loaded from plain .srt.
    final cues = [
      for (final c in rawCues)
        c.source.trim().isNotEmpty
            ? c
            : Cue(start: c.start, end: c.end, text: c.text, source: c.text),
    ];
    final indices = [
      for (var i = 0; i < cues.length; i++)
        if (cues[i].source.trim().isNotEmpty) i,
    ];
    if (indices.isEmpty && !tagsOnly) return 'chưa có câu gốc';

    var context = saved.filmContext.trim();
    if (context.isEmpty || resummarize) {
      final summarizer = createSummarizer(id);
      if (summarizer == null) {
        if (requireSummary || metadataOnly) return 'chưa chọn nguồn tóm tắt';
      } else {
        task.summarizer = summarizer;
        summarizer.onRequestState = (model, retryAt) {
          final current = metadataWork.value[id];
          if (task.cancelled || current == null) return;
          metadataWork.value = Map.unmodifiable({
            ...metadataWork.value,
            id: (
              title: current.title,
              metadataOnly: current.metadataOnly,
              tagsOnly: current.tagsOnly,
              running: current.running,
              done: current.done,
              total: current.total,
              error: current.error,
              model: model,
              retryAt: retryAt,
            ),
          });
        };
        try {
          final summaryTitle = saved.pageTitle.isNotEmpty
              ? saved.pageTitle
              : saved.title;
          final text = (await summarizer.summarize(
            summaryTitle,
            saved.metadataDescription,
            [for (final i in indices) cues[i].source.trim()],
            promptOverride: tagsOnly
                ? kTagPrompt
                : (summarizer.summaryPrompt ?? appSettings.summaryPrompt),
            fresh: true,
            includeMetadata: !tagsOnly,
            onProgress: onSummaryProgress == null
                ? null
                : (done, total) => onSummaryProgress(summaryTitle, done, total),
          )).trim();
          if (task.cancelled) return null;
          if (text.isEmpty && metadataOnly) return 'AI trả về kết quả trống';
          if (text.isNotEmpty) {
            var meta = parseFilmSummaryMetadata(
              text,
              fallbackTitle: '${saved.pageTitle}\n${saved.title}',
              description: saved.pageDescription,
            );
            if (tagsOnly && !meta.hasTagFields) {
              AppLog.i(
                'dịch lại',
                'Phản hồi AI thiếu các trường tag (${text.length} ký tự)',
              );
              return 'AI không trả về tag theo định dạng yêu cầu';
            }
            if (tagsOnly && !meta.tagged) return null;
            if (metadataOnly &&
                !meta.hasTagFields &&
                !meta.tagged &&
                meta.suggestedTitle.isEmpty) {
              AppLog.i(
                'dịch lại',
                'Phản hồi AI thiếu tiêu đề và trường tag (${text.length} ký tự)',
              );
              return 'AI không trả về tiêu đề hoặc tag theo định dạng yêu cầu';
            }
            context = meta.filmContext;
            if (appSettings.filmMetadataApproval) {
              final epoch = SubtitleStore.epochOf(id);
              final draftTitle =
                  !tagsOnly && (!saved.userTitled || overwriteUserTitle)
                  ? meta.suggestedTitle
                  : '';
              final page = saved.page;
              await FilmMetadataDraft.reviewOrApply(
                id: id,
                film: saved.title,
                title: draftTitle,
                tags: meta.suggestedTags,
                apply: (title, tags) async {
                  bool stale() =>
                      task.cancelled || SubtitleStore.epochOf(id) != epoch;
                  if (stale()) return;
                  final edited = title.isNotEmpty && title != draftTitle;
                  if (isStoreEntry) {
                    final approved = FilmSummaryMetadata(
                      filmContext: '',
                      suggestedTitle: title,
                      suggestedTags: tags,
                    );
                    await saveAiMetadata(
                      id,
                      approved,
                      replaceTags: replaceTags && tags.isNotEmpty,
                      overwriteUserTitle: overwriteUserTitle,
                      isCancelled: stale,
                    );
                    if (edited && !stale()) {
                      await SubtitleStore.updateFilmMetadata(
                        id,
                        title,
                        const [],
                        userTitled: true,
                        ifEpoch: epoch,
                        isCancelled: stale,
                      );
                      if (page.startsWith('http')) {
                        await Bookmarks.applyAiMetadata(
                          page,
                          suggestedTitle: title,
                          userTitled: true,
                          isCancelled: stale,
                        );
                      }
                    }
                  } else if (id.startsWith('file:')) {
                    await VideoLibrary.updateFilmMetadata(
                      VideoItem(File(id.substring(5)), false),
                      title,
                      tags,
                      userTitled: edited,
                      isCancelled: stale,
                    );
                  }
                },
              );
              if (tagsOnly) return null;
              meta = FilmSummaryMetadata(filmContext: context);
            }
            if (isStoreEntry) {
              await saveAiMetadata(
                id,
                meta,
                fallback: saved,
                replaceTags: replaceTags,
                tagsOnly: tagsOnly,
                overwriteUserTitle: overwriteUserTitle,
                isCancelled: () => task.cancelled,
              );
            } else if (id.startsWith('file:')) {
              final item = VideoItem(File(id.substring(5)), false);
              await VideoLibrary.saveCues(
                item,
                rawCues,
                language: saved.language,
                filmContext: tagsOnly || context.isEmpty
                    ? saved.filmContext
                    : context,
                tags: meta.tagsFor(saved.tags, replace: replaceTags),
              );
              if (!tagsOnly &&
                  !saved.userTitled &&
                  meta.suggestedTitle.isNotEmpty) {
                await VideoLibrary.updateFilmMetadata(
                  item,
                  meta.suggestedTitle,
                  const [],
                  isCancelled: () => task.cancelled,
                );
              }
              await saveAiMetadata(
                id,
                meta,
                replaceTags: replaceTags,
                tagsOnly: tagsOnly,
                isCancelled: () => task.cancelled,
              );
            }
          }
        } catch (e) {
          if (task.cancelled) return null;
          if (requireSummary || metadataOnly) rethrow;
          AppLog.e('dịch lại', 'Bỏ qua bước tóm tắt $id: $e');
        } finally {
          task.summarizer = null;
          await summarizer.dispose();
        }
      }
      if (context.isEmpty && requireSummary && !metadataOnly) {
        return 'tóm tắt trống';
      }
    }

    if (metadataOnly || task.cancelled) return null;

    // An old finished draft would block a new run: clear it first.
    if (manager.jobFor(id) != null) await manager.dismiss(id);
    if (task.cancelled) return null;
    task.translating = true;
    final job = await manager.start(
      videoId: id,
      cues: cues,
      indices: indices,
      language: saved.language,
      title: saved.title,
      scope: 'all',
      filmContext: context,
      toLine: cues.length,
      autoApply: true,
      importedFile: importedFile,
      createTranslator: createTranslator,
    );
    if (!task.cancelled) _hideProgress(id);
    await _finished(manager, job);
    if (job.cancelled) {
      task.cancelled = true;
      return null;
    }
    return job.applied ? null : (job.error ?? 'chưa dịch xong');
  }

  static Future<void> _finished(
    SubtitleRevisionManager manager,
    SubtitleRevisionJob job,
  ) {
    if (!job.running) return Future.value();
    final done = Completer<void>();
    void check() {
      if (!job.running && !done.isCompleted) {
        manager.removeListener(check);
        done.complete();
      }
    }

    manager.addListener(check);
    return done.future;
  }
}
