import 'bookmarks.dart';
import 'film_genres.dart';
import 'openrouter_translator.dart';
import 'subtitle_store.dart';

/// A single page, with every subtitle set belonging to it kept separately.
class SavedLibraryEntry {
  SavedLibraryEntry({
    required this.id,
    this.bookmark,
    required this.subtitles,
    required this.folder,
  });

  final String id;
  final Bookmark? bookmark;
  final List<SubsInfo> subtitles;
  final String folder;

  String get page => bookmark?.url ?? subtitles.first.page;

  /// Merged, deduplicated tags across the saved page and all its subtitle sets.
  late final List<String> tags = normalizeFilmTags(
    withoutExcludedFilmTags([
      ...?bookmark?.tags,
      for (final s in subtitles) ...s.tags,
    ], bookmark?.excludedTagKeys ?? const {}),
  );

  /// User-selected star rating (`0..5`, where `0` is unrated).
  late final int rating = [
    bookmark?.rating ?? 0,
    for (final s in subtitles) s.rating,
  ].fold<int>(0, (best, value) => value > best ? value : best);

  String get title => bookmark?.title.isNotEmpty == true
      ? bookmark!.title
      : subtitles.isNotEmpty && subtitles.first.title.isNotEmpty
      ? subtitles.first.title
      : Uri.tryParse(page)?.host ?? page;

  DateTime get updated {
    final saved = bookmark?.added;
    final sub = subtitles.isEmpty ? null : subtitles.first.updated;
    return saved == null
        ? sub!
        : sub == null || saved.isAfter(sub)
        ? saved
        : sub;
  }

  bool matches(String query) {
    final text = [
      title,
      page,
      folder,
      ...subtitles.map((s) => '${s.title} ${s.page} ${s.source}'),
      ...tags,
    ].join(' ').toLowerCase();
    final compact = text.replaceAll(RegExp(r'[-_\s]+'), '');
    return query.trim().toLowerCase().split(RegExp(r'\s+')).every(
      (w) =>
          w.isEmpty ||
          text.contains(w) ||
          compact.contains(w.replaceAll('-', '')),
    );
  }

  static String subtitleId(SubsInfo s) =>
      s.page.startsWith('https://') ||
          s.page.startsWith('http://') ||
          s.page.startsWith('vsub-cloud:')
      ? pageId(s.page)
      : 'subtitle:${s.id}';
  static String pageId(String page) => 'page:${SubtitleStore.pageKey(page)}';
}

List<SavedLibraryEntry> mergeSavedLibrary(
  List<Bookmark> bookmarks,
  List<SubsInfo> subtitles,
  Map<String, String> subtitleFolders,
) {
  final pages = {for (final b in bookmarks) SavedLibraryEntry.pageId(b.url): b};
  final grouped = <String, List<SubsInfo>>{};
  for (final sub in subtitles) {
    grouped.putIfAbsent(SavedLibraryEntry.subtitleId(sub), () => []).add(sub);
  }
  final result = <SavedLibraryEntry>[];
  for (final id in {...pages.keys, ...grouped.keys}) {
    final sets = [...?grouped[id]]
      ..sort((a, b) => b.updated.compareTo(a.updated));
    final bookmark = pages[id];
    result.add(
      SavedLibraryEntry(
        id: id,
        bookmark: bookmark,
        subtitles: sets,
        folder: bookmark?.folder ?? subtitleFolders[sets.first.id] ?? '',
      ),
    );
  }
  result.sort((a, b) {
    final byDate = b.updated.compareTo(a.updated);
    return byDate == 0 ? a.id.compareTo(b.id) : byDate;
  });
  return result;
}
