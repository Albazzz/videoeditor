import 'active_work.dart';
import 'bookmarks.dart';
import 'openrouter_translator.dart';
import 'subtitle_store.dart';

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
