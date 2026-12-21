import 'dart:async';

import 'package:flutter/foundation.dart';

import 'active_work.dart';
import 'app_log.dart';
import 'app_settings.dart';
import 'bookmarks.dart';
import 'openrouter_translator.dart';
import 'subtitle_revision.dart';
import 'subtitle_store.dart';
import 'translator.dart';

/// Makes a summarizer for one film, or null when none is set up.
typedef BatchSummarizerFactory = OpenRouterTranslator? Function(String videoId);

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
  static final _queued = <String>{};
  static Future<void> _chain = Future.value();

  /// Whether a summarizer is configured (needed for films with no summary).
  static bool get canSummarize =>
      appSettings.resolveSummaryTarget()?.configured ?? false;

  static OpenRouterTranslator? _defaultSummarizer(String videoId) =>
      Translator.createSummarizer(
        videoId: videoId,
        promptOverride: appSettings.summaryPrompt,
      );

  /// Queues [ids]. Films already queued, or with a re-translation still
  /// running, are left alone. Returns how many were added.
  static int enqueue(
    List<String> ids, {
    bool resummarize = false,
    bool metadataOnly = false,
    bool replaceTags = false,
    bool overwriteUserTitle = false,
    BatchSummarizerFactory? createSummarizer,
    RevisionTranslatorFactory? createTranslator,
    void Function(String videoId, String? error)? onFilmDone,
  }) {
    final fresh = [
      for (final id in ids)
        if (_queued.add(id)) id,
    ];
    if (fresh.isEmpty) return 0;
    pending.value = _queued.length;
    for (final id in fresh) {
      _chain = _chain.then((_) async {
        String? error;
        try {
          error = await _one(
            id,
            resummarize: resummarize || metadataOnly,
            metadataOnly: metadataOnly,
            replaceTags: replaceTags,
            overwriteUserTitle: overwriteUserTitle,
            createSummarizer: createSummarizer ?? _defaultSummarizer,
            createTranslator: createTranslator,
          );
        } catch (e) {
          error = '$e';
        } finally {
          _queued.remove(id);
          pending.value = _queued.length;
        }
        if (error != null) AppLog.e('dịch lại', 'Bỏ qua $id: $error');
        onFilmDone?.call(id, error);
      });
    }
    return fresh.length;
  }

  /// Queues [ids] to regenerate AI title, tags, and film context without
  /// re-translating every subtitle line.
  static int enqueueRetitle(
    List<String> ids, {
    bool replaceTags = true,
    bool overwriteUserTitle = false,
    BatchSummarizerFactory? createSummarizer,
    void Function(String videoId, String? error)? onFilmDone,
  }) => enqueue(
    ids,
    metadataOnly: true,
    replaceTags: replaceTags,
    overwriteUserTitle: overwriteUserTitle,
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
    required bool replaceTags,
    required bool overwriteUserTitle,
    required BatchSummarizerFactory createSummarizer,
    RevisionTranslatorFactory? createTranslator,
  }) async {
    final manager = SubtitleRevisionManager.instance;
    if (!metadataOnly && (manager.jobFor(id)?.running ?? false)) {
      return 'đang dịch lại';
    }
    final saved = await SubtitleStore.load(id);
    if (saved == null) return 'không còn phụ đề';
    final live = ActiveWork.find(id)?.session;
    final cues = List.of(live?.cues ?? saved.cues);
    final indices = [
      for (var i = 0; i < cues.length; i++)
        if (cues[i].source.trim().isNotEmpty) i,
    ];
    if (indices.isEmpty) return 'chưa có câu gốc';

    var context = saved.filmContext.trim();
    if (context.isEmpty || resummarize) {
      final summarizer = createSummarizer(id);
      if (summarizer == null) return 'chưa chọn nguồn tóm tắt';
      try {
        final text = (await summarizer.summarize(
          saved.title,
          '',
          [for (final i in indices) cues[i].source.trim()],
          promptOverride: appSettings.summaryPrompt,
          fresh: true,
        )).trim();
        if (text.isNotEmpty) {
          final meta = parseFilmSummaryMetadata(
            text,
            fallbackTitle: saved.title,
          );
          context = meta.filmContext;
          final latest = await SubtitleStore.load(id) ?? saved;
          final canSetTitle =
              meta.suggestedTitle.isNotEmpty &&
              (!latest.userTitled || overwriteUserTitle);
          final nextTitle = canSetTitle ? meta.suggestedTitle : latest.title;
          final nextTags =
              replaceTags && meta.suggestedTags.isNotEmpty
                  ? meta.suggestedTags
                  : mergeFilmTags(latest.tags, meta.suggestedTags);
          final nextUserTitled = canSetTitle && overwriteUserTitle
              ? false
              : latest.userTitled;
          await SubtitleStore.save(
            latest.withMetadata(
              filmContext: meta.filmContext,
              title: nextTitle,
              tags: nextTags,
              userTitled: nextUserTitled,
              aiTitled: canSetTitle ? true : latest.aiTitled,
            ),
          );
          live?.applySummaryMetadata(meta);
          if (latest.page.startsWith('http') &&
              (canSetTitle || nextTags.isNotEmpty)) {
            try {
              await Bookmarks.applyAiMetadata(
                latest.page,
                suggestedTitle: canSetTitle ? meta.suggestedTitle : '',
                suggestedTags: nextTags,
                replaceTags: replaceTags,
                overwriteUserTitle: overwriteUserTitle,
              );
            } catch (_) {
              // Unit tests without widget binding don't initialize SharedPreferences.
            }
          }
        }
      } finally {
        await summarizer.dispose();
      }
      if (context.isEmpty && !metadataOnly) return 'tóm tắt trống';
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
