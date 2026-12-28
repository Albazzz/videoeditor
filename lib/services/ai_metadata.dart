import 'package:flutter/foundation.dart';

import 'active_work.dart';
import 'app_settings.dart';
import 'bookmarks.dart';
import 'openrouter_translator.dart';
import 'subtitle_store.dart';

class FilmMetadataDraft {
  FilmMetadataDraft._(
    this._apply, {
    required this.id,
    required this.film,
    required this.title,
    required this.tags,
  });

  final String id, film, title;
  final List<String> tags;
  final Future<void> Function(String, List<String>) _apply;

  static final _pending = ValueNotifier<Map<String, FilmMetadataDraft>>(
    const {},
  );
  static final _applying = <String>{};
  static ValueListenable<Map<String, FilmMetadataDraft>> get pending =>
      _pending;

  static Future<void> reviewOrApply({
    required String id,
    required String film,
    required String title,
    required List<String> tags,
    required Future<void> Function(String, List<String>) apply,
  }) async {
    if (title.isEmpty && tags.isEmpty) return;
    if (!appSettings.filmMetadataApproval) {
      await apply(title, tags);
      return;
    }
    if (_pending.value.containsKey(id)) return;
    _pending.value = Map.unmodifiable({
      ..._pending.value,
      id: FilmMetadataDraft._(
        apply,
        id: id,
        film: film,
        title: title,
        tags: List.unmodifiable(tags),
      ),
    });
  }

  Future<void> approve(String title, List<String> tags) async {
    if (!identical(_pending.value[id], this) || !_applying.add(id)) return;
    try {
      await _apply(title.trim(), normalizeFilmTags(tags));
      _remove();
    } finally {
      _applying.remove(id);
    }
  }

  void discard() {
    if (!_applying.contains(id)) _remove();
  }

  void _remove() {
    if (identical(_pending.value[id], this)) {
      _pending.value = Map.unmodifiable({..._pending.value}..remove(id));
    }
  }
}

/// Keeps what an AI summary said about film [id] everywhere it is shown: the
/// subtitles being made, the saved entry and its bookmark. A title the user
/// typed stays unless [overwriteUserTitle]. Returns the entry as saved, or
/// null when there is none ([fallback] is used for one not stored yet).
Future<SavedSubs?> saveAiMetadata(
  String id,
  FilmSummaryMetadata meta, {
  SavedSubs? fallback,
  bool replaceTags = false,
  bool tagsOnly = false,
  bool overwriteUserTitle = false,
  bool Function()? isCancelled,
}) async {
  final latest = await SubtitleStore.load(id) ?? fallback;
  if (isCancelled?.call() ?? false) return null;
  final live = ActiveWork.find(id)?.session;
  if (tagsOnly) {
    meta = meta.onlyTags(
      keptContext: latest?.filmContext ?? live?.filmContext ?? '',
    );
  } else if (meta.filmContext.isEmpty) {
    meta = FilmSummaryMetadata(
      filmContext: latest?.filmContext ?? live?.filmContext ?? '',
      suggestedTitle: meta.suggestedTitle,
      suggestedTags: meta.suggestedTags,
      tagged: meta.tagged,
      hasTagFields: meta.hasTagFields,
      creditedPerformers: meta.creditedPerformers,
    );
  }
  live?.applySummaryMetadata(meta, replaceTags: replaceTags);
  if (latest == null) return null;
  final next = latest.withSummary(
    meta,
    replaceTags: replaceTags,
    overwriteUserTitle: overwriteUserTitle,
  );
  await SubtitleStore.save(next);
  final titled =
      meta.suggestedTitle.isNotEmpty &&
      (!latest.userTitled || overwriteUserTitle);
  if (next.page.startsWith('http') && (titled || next.tags.isNotEmpty)) {
    try {
      await Bookmarks.applyAiMetadata(
        next.page,
        suggestedTitle: titled ? meta.suggestedTitle : '',
        suggestedTags: next.tags,
        replaceTags: replaceTags && meta.tagged,
        overwriteUserTitle: overwriteUserTitle,
      );
    } catch (_) {
      // Bookmarks cannot be read: the subtitles keep the new words.
    }
  }
  return next;
}
