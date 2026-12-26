import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../models/cue.dart';
import 'active_work.dart';
import 'app_log.dart';
import 'app_settings.dart';
import 'ai_metadata.dart';
import 'openrouter_translator.dart';
import 'subtitle_revision.dart';
import 'subtitle_store.dart';
import 'translator.dart';
import 'video_library.dart';

/// Makes a summarizer for one film, or null when none is set up.
typedef BatchSummarizerFactory = OpenRouterTranslator? Function(String videoId);

typedef MetadataWork = ({
  String title,
  bool tagsOnly,
  bool running,
  int done,
  int total,
  String? error,
});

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
  static final _queued = <String, int>{};
  static Future<void> _chain = Future.value();
  static final metadataWork = ValueNotifier<Map<String, MetadataWork>>(
    const {},
  );

  static void dismissMetadataError(String id) {
    if (metadataWork.value[id]?.error == null) return;
    metadataWork.value = Map.unmodifiable({...metadataWork.value}..remove(id));
  }

  /// Whether a summarizer is configured (needed for films with no summary).
  static bool get canSummarize =>
      appSettings.resolveSummaryTarget()?.configured ?? false;

  static OpenRouterTranslator? _defaultSummarizer(String videoId) =>
      Translator.createSummarizer(
        videoId: videoId,
        promptOverride: appSettings.summaryPrompt,
      );

  /// Queues [ids]. Films already queued, or with a re-translation still
  /// running, are left alone unless [replaceExisting] is true (used when
  /// replacing an imported subtitle file). Returns how many were added.
  static int enqueue(
    List<String> ids, {
    bool resummarize = false,
    bool metadataOnly = false,
    bool requireSummary = true,
    bool replaceExisting = false,
    bool replaceTags = false,
    bool tagsOnly = false,
    bool overwriteUserTitle = false,
    Map<String, String> titles = const {},
    BatchSummarizerFactory? createSummarizer,
    RevisionTranslatorFactory? createTranslator,
    void Function(String videoId, String? error)? onFilmDone,
  }) {
    final fresh = <String>[];
    for (final id in ids) {
      if (replaceExisting) {
        unawaited(SubtitleRevisionManager.instance.cancel(id));
        _queued[id] = (_queued[id] ?? 0) + 1;
        fresh.add(id);
      } else if (!_queued.containsKey(id)) {
        _queued[id] = 1;
        fresh.add(id);
      }
    }
    if (fresh.isEmpty) return 0;
    if (metadataOnly) {
      metadataWork.value = Map.unmodifiable({
        ...metadataWork.value,
        for (final id in fresh)
          id: (
            title: titles[id] ?? 'Phim đã chọn',
            tagsOnly: tagsOnly,
            running: false,
            done: 0,
            total: 0,
            error: null,
          ),
      });
    }
    pending.value = _queued.length;
    for (final id in fresh) {
      _chain = _chain.then((_) async {
        String? error;
        void progress(String? name, int done, int total) {
          if (!metadataOnly) return;
          metadataWork.value = Map.unmodifiable({
            ...metadataWork.value,
            id: (
              title: name ?? titles[id] ?? 'Phim đã chọn',
              tagsOnly: tagsOnly,
              running: true,
              done: done,
              total: total,
              error: null,
            ),
          });
        }

        try {
          progress(null, 0, 0);
          error = await _one(
            id,
            resummarize: resummarize || metadataOnly,
            metadataOnly: metadataOnly,
            requireSummary: requireSummary,
            replaceExisting: replaceExisting,
            replaceTags: replaceTags,
            tagsOnly: tagsOnly,
            overwriteUserTitle: overwriteUserTitle,
            createSummarizer: createSummarizer ?? _defaultSummarizer,
            createTranslator: createTranslator,
            onSummaryProgress: metadataOnly ? progress : null,
          );
        } catch (e) {
          error = '$e';
        } finally {
          final left = (_queued[id] ?? 1) - 1;
          if (left <= 0) {
            _queued.remove(id);
          } else {
            _queued[id] = left;
          }
          pending.value = _queued.length;
          if (metadataOnly) {
            final current = metadataWork.value[id]!;
            final next = {...metadataWork.value}..remove(id);
            if (error != null) {
              next[id] = (
                title: current.title,
                tagsOnly: tagsOnly,
                running: false,
                done: current.done,
                total: current.total,
                error: AppLog.sanitize(error),
              );
            }
            metadataWork.value = Map.unmodifiable(next);
          }
        }
        if (error != null) AppLog.e('dịch lại', 'Bỏ qua $id: $error');
        onFilmDone?.call(id, error);
      });
    }
    return fresh.length;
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
    required bool resummarize,
    required bool metadataOnly,
    required bool requireSummary,
    bool replaceExisting = false,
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
    if (indices.isEmpty) return 'chưa có câu gốc';

    var context = saved.filmContext.trim();
    if (context.isEmpty || resummarize) {
      final summarizer = createSummarizer(id);
      if (summarizer == null) {
        if (requireSummary || metadataOnly) return 'chưa chọn nguồn tóm tắt';
      } else {
        try {
          final summaryTitle = saved.title;
          final text = (await summarizer.summarize(
            summaryTitle,
            saved.pageTitle == saved.title ? '' : saved.pageTitle,
            [for (final i in indices) cues[i].source.trim()],
            promptOverride: tagsOnly ? kTagPrompt : appSettings.summaryPrompt,
            fresh: true,
            includeMetadata: !tagsOnly,
            onProgress: onSummaryProgress == null
                ? null
                : (done, total) => onSummaryProgress(summaryTitle, done, total),
          )).trim();
          if (text.isEmpty && metadataOnly) return 'AI trả về kết quả trống';
          if (text.isNotEmpty) {
            final meta = parseFilmSummaryMetadata(
              text,
              fallbackTitle: saved.title,
            );
            if (tagsOnly && !meta.tagged) return 'AI không trả về tag nào';
            context = meta.filmContext;
            if (isStoreEntry) {
              await saveAiMetadata(
                id,
                meta,
                fallback: saved,
                replaceTags: replaceTags,
                tagsOnly: tagsOnly,
                overwriteUserTitle: overwriteUserTitle,
              );
            } else if (id.startsWith('file:')) {
              final item = VideoItem(File(id.substring(5)), false);
              await VideoLibrary.saveCues(
                item,
                rawCues,
                language: saved.language,
                filmContext: tagsOnly ? saved.filmContext : meta.filmContext,
                tags: meta.tagsFor(saved.tags, replace: replaceTags),
              );
              await saveAiMetadata(
                id,
                meta,
                replaceTags: replaceTags,
                tagsOnly: tagsOnly,
              );
            }
            if (metadataOnly && !meta.tagged) {
              return 'AI không trả về tag hoặc thể loại';
            }
          }
        } catch (e) {
          if (requireSummary || metadataOnly) rethrow;
          AppLog.e('dịch lại', 'Bỏ qua bước tóm tắt $id: $e');
        } finally {
          await summarizer.dispose();
        }
      }
      if (context.isEmpty && (requireSummary || metadataOnly)) {
        return 'tóm tắt trống';
      }
    }

    if (metadataOnly) return null;

    // An old finished draft would block a new run: clear it first.
    if (manager.jobFor(id) != null) await manager.dismiss(id);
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
      createTranslator: createTranslator,
    );
    await _finished(manager, job);
    if (job.cancelled) return 'đã dừng';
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
