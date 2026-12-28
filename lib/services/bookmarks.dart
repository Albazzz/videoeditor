import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/painting.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'film_genres.dart';
import 'openrouter_translator.dart';
import 'subtitle_store.dart';

/// A page the user saved to come back to.
class Bookmark {
  const Bookmark({
    required this.url,
    required this.title,
    required this.added,
    this.folder = '',
    this.thumb = '',
    this.tags = const [],
    this.excludedTagKeys = const {},
    this.userTitled = false,
    this.originalTitle = '',
    this.description = '',
    this.rating = 0,
  });

  final String url;
  final String title;
  final DateTime added;
  final String folder;
  final List<String> tags;
  final Set<String> excludedTagKeys;
  final bool userTitled;
  final String originalTitle, description;
  final int rating;

  /// File name of a small picture of the page (in [Bookmarks.thumbDir]),
  /// or empty.
  final String thumb;

  Bookmark copyWith({
    String? url,
    String? title,
    String? folder,
    String? thumb,
    List<String>? tags,
    Set<String>? excludedTagKeys,
    bool? userTitled,
    int? rating,
  }) => Bookmark(
    url: url ?? this.url,
    title: title ?? this.title,
    folder: folder ?? this.folder,
    thumb: thumb ?? this.thumb,
    tags: tags ?? this.tags,
    excludedTagKeys: excludedTagKeys ?? this.excludedTagKeys,
    userTitled: userTitled ?? this.userTitled,
    originalTitle: originalTitle,
    description: description,
    rating: normalizeFilmRating(rating ?? this.rating),
    added: added,
  );

  bool matches(String query) {
    final haystack = '$title $url $folder ${tags.join(' ')}'.toLowerCase();
    final compact = haystack.replaceAll(RegExp(r'[-_\s]+'), '');
    return query.trim().toLowerCase().split(RegExp(r'\s+')).every(
      (w) =>
          w.isEmpty ||
          haystack.contains(w) ||
          compact.contains(w.replaceAll('-', '')),
    );
  }

  String get host => Uri.tryParse(url)?.host ?? url;

  Map<String, Object> toJson() => {
    'url': url,
    'folder': folder,
    'title': title,
    'added': added.millisecondsSinceEpoch,
    if (thumb.isNotEmpty) 'thumb': thumb,
    if (tags.isNotEmpty) 'tags': tags,
    if (excludedTagKeys.isNotEmpty) 'excludedTagKeys': excludedTagKeys.toList(),
    if (userTitled) 'userTitled': true,
    if (originalTitle.isNotEmpty) 'originalTitle': originalTitle,
    if (description.isNotEmpty) 'description': description,
    if (rating > 0) 'rating': rating,
  };

  static Bookmark? fromJson(Object? j) {
    if (j is! Map || j['url'] is! String) return null;
    return Bookmark(
      url: j['url'] as String,
      folder: j['folder'] as String? ?? '',
      title: (j['title'] as String?) ?? '',
      thumb: j['thumb'] as String? ?? '',
      tags: normalizeFilmTags([
        for (final t in (j['tags'] as List? ?? const [])) '$t',
      ]),
      excludedTagKeys: {
        for (final key in (j['excludedTagKeys'] as List? ?? const [])) '$key',
      },
      userTitled: j['userTitled'] == true,
      originalTitle: j['originalTitle'] as String? ?? '',
      description: j['description'] as String? ?? '',
      rating: normalizeFilmRating((j['rating'] as num?)?.toInt()),
      added: DateTime.fromMillisecondsSinceEpoch((j['added'] as int?) ?? 0),
    );
  }
}

/// Saved pages, newest first, kept with the other settings.
class Bookmarks {
  static const _key = 'bookmarks';
  static final changes = ValueNotifier<int>(0);
  static final pictureChanges = ValueNotifier<int>(0);
  static Directory? overrideThumbDir;
  static String subtitlePictureKey(String id) => 'subtitle:$id';

  /// The same page with or without "#…" is one bookmark, except SPA routes
  /// ("#/...", "#!/...") which identify distinct views/episodes.
  static String key(String url) {
    if (url.startsWith('vsub-cloud:')) return url;
    final uri = Uri.tryParse(url);
    if (uri == null) return url;
    final f = uri.fragment;
    if (f.startsWith('/') || f.startsWith('!')) return uri.toString();
    return uri.removeFragment().toString();
  }

  static String? _cachedBookmarksRaw;
  static List<Bookmark>? _cachedBookmarks;
  static String? _cachedSubFoldersRaw;
  static Map<String, String>? _cachedSubFolders;
  static List<String>? _cachedExtraFoldersRaw;
  static List<String>? _cachedFolders;

  static void invalidateCache() {
    _cachedBookmarksRaw = null;
    _cachedBookmarks = null;
    _cachedSubFoldersRaw = null;
    _cachedSubFolders = null;
    _cachedExtraFoldersRaw = null;
    _cachedFolders = null;
    changes.value++;
    pictureChanges.value++;
  }

  /// Clears cached bookmarks and pending chain when a test resets mock stores.
  @visibleForTesting
  static void resetForTest() {
    _pending = null;
    invalidateCache();
  }

  static Future<List<Bookmark>> load() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_key) ?? '[]';
    if (_cachedBookmarks != null && identical(_cachedBookmarksRaw, raw)) {
      return List.of(_cachedBookmarks!);
    }
    try {
      final list = jsonDecode(raw) as List;
      final out = [for (final j in list) ?Bookmark.fromJson(j)];
      _cachedBookmarksRaw = raw;
      _cachedBookmarks = List.unmodifiable(out);
      _cachedFolders = null;
      return out;
    } catch (_) {
      return [];
    }
  }

  static Future<void> _write(List<Bookmark> all) async {
    final prefs = await SharedPreferences.getInstance();
    final encoded = jsonEncode([for (final b in all) b.toJson()]);
    await prefs.setString(_key, encoded);
    _cachedBookmarksRaw = prefs.getString(_key) ?? encoded;
    _cachedBookmarks = List.unmodifiable(all);
    _cachedFolders = null;
    changes.value++;
  }

  static Future<void>? _pending;

  // Two tabs can save or edit bookmarks before the first write completes.
  static Future<T> _change<T>(Future<T> Function(SharedPreferences) action) {
    Future<T> run() async => action(await SharedPreferences.getInstance());
    final previous = _pending;
    final work = previous == null ? run() : previous.then((_) => run());
    late final Future<void> finished;
    finished = work.then<void>((_) {}, onError: (Object _) {}).whenComplete(() {
      if (identical(_pending, finished)) _pending = null;
    });
    _pending = finished;
    return work;
  }

  static Future<String> suggestedFolder(String page, String title) async {
    final host = Uri.tryParse(page)?.host.toLowerCase();
    final name = titleKey(title);
    final scores = <String, int>{};
    for (final b in await load()) {
      if (b.folder.isEmpty) continue;
      final common = titleKey(b.title).split(' ').take(3).join(' ');
      final same =
          host != null &&
          host.isNotEmpty &&
          Uri.tryParse(b.url)?.host.toLowerCase() == host;
      final series = common.length >= 5 && name.startsWith(common);
      if (same || series) {
        scores[b.folder] = (scores[b.folder] ?? 0) + (series ? 10 : 1);
      }
    }
    if (scores.isEmpty) return lastFolder();
    return scores.entries.reduce((a, b) => a.value >= b.value ? a : b).key;
  }

  static Future<List<String>> recentFolders() async {
    final list = await folders();
    final last = await lastFolder();
    if (list.remove(last)) list.insert(0, last);
    return list;
  }

  static Future<List<String>> folders() async {
    final prefs = await SharedPreferences.getInstance();
    final extra = prefs.getStringList('bookmarkFolders');
    final bRaw = prefs.getString(_key) ?? '[]';
    final sRaw = prefs.getString(_subtitleKey);
    if (_cachedFolders != null &&
        listEquals(_cachedExtraFoldersRaw, extra) &&
        identical(_cachedBookmarksRaw, bRaw) &&
        identical(_cachedSubFoldersRaw, sRaw)) {
      return List.of(_cachedFolders!);
    }
    final out = (<String>{
      ...?extra,
      for (final b in await load())
        if (b.folder.isNotEmpty) b.folder,
      ..._subtitleFolders(prefs).values,
    }).toList()..sort();
    _cachedExtraFoldersRaw = extra;
    _cachedFolders = List.unmodifiable(out);
    return out;
  }

  static const _subtitleKey = 'subtitleFolders';

  static Map<String, String> _subtitleFolders(SharedPreferences prefs) {
    final raw = prefs.getString(_subtitleKey);
    if (_cachedSubFolders != null && identical(_cachedSubFoldersRaw, raw)) {
      return Map.of(_cachedSubFolders!);
    }
    try {
      final data = raw == null ? null : jsonDecode(raw);
      if (data is Map) {
        final out = {
          for (final e in data.entries)
            if ('${e.value}'.isNotEmpty) '${e.key}': '${e.value}',
        };
        _cachedSubFoldersRaw = raw;
        _cachedSubFolders = Map.unmodifiable(out);
        _cachedFolders = null;
        return out;
      }
    } catch (_) {}
    return {};
  }

  /// The folders subtitles were put in (the same folders as saved
  /// pages), by subtitle id. Subtitles not listed are at the top level.
  static Future<Map<String, String>> subtitleFolders() async =>
      _subtitleFolders(await SharedPreferences.getInstance());

  /// Puts subtitles into [folder] ('' = top level).
  static Future<void> moveSubtitles(Iterable<String> ids, String folder) =>
      _change((prefs) async {
        final map = _subtitleFolders(prefs);
        for (final id in ids) {
          if (folder.isEmpty) {
            map.remove(id);
          } else {
            map[id] = folder;
          }
        }
        await prefs.setString(_subtitleKey, jsonEncode(map));
        await prefs.setString('lastBookmarkFolder', folder);
      });

  static Future<bool> createFolder(String name) => _change((prefs) async {
    final folder = name.trim();
    final names = await folders();
    if (folder.isEmpty || names.contains(folder)) return false;
    await prefs.setStringList('bookmarkFolders', [...names, folder]);
    return true;
  });

  static Future<bool> renameFolder(String from, String name) => _change(
    (prefs) => _changeFolder(prefs, from, name.trim(), delete: false),
  );
  static Future<bool> deleteFolder(String from) =>
      _change((prefs) => _changeFolder(prefs, from, '', delete: true));

  static Future<bool> _changeFolder(
    SharedPreferences prefs,
    String from,
    String to, {
    required bool delete,
  }) async {
    final names = await folders();
    if (!names.contains(from) ||
        (!delete && (to.isEmpty || names.contains(to)))) {
      return false;
    }
    await _write([
      for (final b in await load())
        b.folder == from ? b.copyWith(folder: to) : b,
    ]);
    final subs = _subtitleFolders(prefs)
      ..updateAll((_, f) => f == from ? to : f)
      ..removeWhere((_, f) => f.isEmpty);
    await prefs.setString(_subtitleKey, jsonEncode(subs));
    names.remove(from);
    if (!delete) names.add(to);
    await prefs.setStringList('bookmarkFolders', names);
    if (prefs.getString('lastBookmarkFolder') == from) {
      await prefs.setString('lastBookmarkFolder', to);
    }
    return true;
  }

  /// The folder chosen last, offered first when saving the next page.
  static Future<String> lastFolder() async {
    final prefs = await SharedPreferences.getInstance();
    final last = prefs.getString('lastBookmarkFolder') ?? '';
    return (await folders()).contains(last) ? last : '';
  }

  /// Saves [url] into [folder] (the user picks it; '' = top level).
  static Future<Bookmark> add(
    String url,
    String title, {
    String folder = '',
    String thumb = '',
    bool onlyIfMissing = false,
    bool userTitled = false,
    String originalTitle = '',
    String description = '',
  }) => _change((prefs) async {
    final all = await load();
    if (onlyIfMissing) {
      final existing = all.where((b) => key(b.url) == key(url)).firstOrNull;
      if (existing != null) return existing;
    }
    all.removeWhere((b) => key(b.url) == key(url));
    final known = folder.isEmpty || (await folders()).contains(folder);
    final bookmark = Bookmark(
      url: url,
      title: title.trim(),
      added: DateTime.now(),
      folder: known ? folder : '',
      thumb: thumb,
      userTitled: userTitled,
      originalTitle: originalTitle,
      description: description,
    );
    await _write([bookmark, ...all]);
    if (!onlyIfMissing) {
      await prefs.setString('lastBookmarkFolder', bookmark.folder);
    }
    return bookmark;
  });

  /// Where page pictures are kept. Null where there is no file system
  /// path (tests).
  static Future<Directory?> thumbDir() async {
    try {
      final base = overrideThumbDir ?? await getApplicationSupportDirectory();
      return Directory(p.join(base.path, 'bookmark_thumbs'))
        ..createSync(recursive: true);
    } catch (_) {
      return null;
    }
  }

  /// The file name of [url]'s picture (one per page, also used by the
  /// subtitle store).
  static String thumbName(String url) =>
      '${sha1.convert(utf8.encode(key(url)))}.jpg';

  /// Stores a small picture of [url]'s page; returns its file name.
  static Future<String> saveThumb(String url, Uint8List jpeg) async {
    final dir = await thumbDir();
    if (dir == null) return '';
    final name = thumbName(url);
    final file = File(p.join(dir.path, name));
    await file.writeAsBytes(jpeg, flush: true);
    await FileImage(file).evict();
    await ResizeImage.resizeIfNeeded(192, null, FileImage(file)).evict();
    await ResizeImage.resizeIfNeeded(640, null, FileImage(file)).evict();
    pictureChanges.value++;
    return name;
  }

  static Future<Uint8List?> loadThumb(String key, {String? fallbackKey}) async {
    final dir = await thumbDir();
    if (dir == null) return null;
    final file = File(p.join(dir.path, thumbName(key)));
    if (!await file.exists()) {
      return fallbackKey == null ? null : loadThumb(fallbackKey);
    }
    if (await file.length() == 0) return null;
    return file.readAsBytes();
  }

  static Future<void> rename(
    String url,
    String title, {
    bool userTitled = true,
  }) => update(url, title: title, userTitled: userTitled);

  static Future<void> move(String url, String folder) =>
      update(url, folder: folder);
  static Future<void> moveMany(Iterable<String> urls, String folder) =>
      _change((prefs) async {
        final target = urls.map(key).toSet();
        if (target.isEmpty) return;
        if (folder.isNotEmpty && !(await folders()).contains(folder)) return;
        final all = await load();
        var touched = false;
        for (var i = 0; i < all.length; i++) {
          if (target.contains(key(all[i].url)) && all[i].folder != folder) {
            all[i] = all[i].copyWith(folder: folder);
            touched = true;
          }
        }
        if (touched) await _write(all);
        await prefs.setString('lastBookmarkFolder', folder);
      });
  static Future<void> update(
    String url, {
    String? title,
    bool? userTitled,
    String? folder,
    String? thumb,
    List<String>? tags,
    Iterable<String> shownTags = const [],
    int? rating,
  }) => _change((prefs) async {
    final all = await load();
    final i = all.indexWhere((b) => key(b.url) == key(url));
    if (i < 0 ||
        (folder != null &&
            folder.isNotEmpty &&
            !(await folders()).contains(folder))) {
      return;
    }
    all[i] = all[i].copyWith(
      title: title?.trim(),
      userTitled: userTitled,
      folder: folder,
      thumb: thumb,
      tags: tags == null ? null : normalizeFilmTags(tags),
      excludedTagKeys: tags == null
          ? null
          : excludedFilmTags(
              [...all[i].tags, ...shownTags],
              tags,
              all[i].excludedTagKeys,
            ),
      rating: rating == null ? null : normalizeFilmRating(rating),
    );
    await _write(all);
    if (folder != null) await prefs.setString('lastBookmarkFolder', folder);
  });

  /// Updates tags and title for any bookmark matching [pageUrl].
  static Future<void> applyAiMetadata(
    String pageUrl, {
    String suggestedTitle = '',
    List<String> suggestedTags = const [],
    bool replaceTags = false,
    bool overwriteUserTitle = false,
    DateTime? ifAdded,
    bool Function()? isCancelled,
  }) => _change((_) async {
    final k = key(pageUrl);
    if (k.isEmpty) return;
    final all = await load();
    if (isCancelled?.call() ?? false) return;
    var touched = false;
    for (var i = 0; i < all.length; i++) {
      if (key(all[i].url) != k ||
          (ifAdded != null &&
              all[i].added.millisecondsSinceEpoch !=
                  ifAdded.millisecondsSinceEpoch)) {
        continue;
      }
      final cleanTitle = suggestedTitle.trim();
      final canSetTitle =
          cleanTitle.isNotEmpty && (!all[i].userTitled || overwriteUserTitle);
      final nextTitle = canSetTitle ? cleanTitle : all[i].title;
      final allowed = withoutExcludedFilmTags(
        suggestedTags,
        all[i].excludedTagKeys,
      );
      final nextTags = replaceTags && suggestedTags.isNotEmpty
          ? normalizeFilmTags(allowed)
          : mergeFilmTags(all[i].tags, allowed);
      final nextUserTitled = canSetTitle && overwriteUserTitle
          ? false
          : all[i].userTitled;
      if (nextTitle != all[i].title ||
          nextUserTitled != all[i].userTitled ||
          !listEquals(nextTags, all[i].tags)) {
        all[i] = all[i].copyWith(
          title: nextTitle,
          tags: nextTags,
          userTitled: nextUserTitled,
        );
        touched = true;
      }
    }
    if (touched) await _write(all);
  });

  /// Updates tags across [urls] using [transform].
  static Future<void> updateTagsMany(
    Iterable<String> urls,
    List<String> Function(List<String> current) transform,
  ) => _change((_) async {
    final target = urls.map(key).toSet();
    if (target.isEmpty) return;
    final all = await load();
    var touched = false;
    for (var i = 0; i < all.length; i++) {
      if (!target.contains(key(all[i].url))) continue;
      final next = normalizeFilmTags(transform(all[i].tags));
      if (!listEquals(next, all[i].tags)) {
        all[i] = all[i].copyWith(
          tags: next,
          excludedTagKeys: excludedFilmTags(
            all[i].tags,
            next,
            all[i].excludedTagKeys,
          ),
        );
        touched = true;
      }
    }
    if (touched) await _write(all);
  });

  /// Updates star [rating] (`0..5`) across bookmarks matching [urls].
  static Future<void> updateRatingMany(
    Iterable<String> urls,
    int rating,
  ) => _change((_) async {
    final target = urls.map(key).toSet();
    if (target.isEmpty) return;
    final clean = normalizeFilmRating(rating);
    final all = await load();
    var touched = false;
    for (var i = 0; i < all.length; i++) {
      if (!target.contains(key(all[i].url))) continue;
      if (all[i].rating != clean) {
        all[i] = all[i].copyWith(rating: clean);
        touched = true;
      }
    }
    if (touched) await _write(all);
  });

  static Future<String?> _migrateThumbFile(
    String oldUrl,
    String newUrl,
  ) async {
    final oldKey = key(oldUrl);
    final newKey = key(newUrl);
    if (oldKey.isEmpty || newKey.isEmpty || oldKey == newKey) return null;
    final dir = await thumbDir();
    if (dir == null) return null;
    final oldFile = File(p.join(dir.path, thumbName(oldUrl)));
    final newName = thumbName(newUrl);
    final newFile = File(p.join(dir.path, newName));
    if (!await oldFile.exists()) return null;
    final bytes = await oldFile.readAsBytes();
    await newFile.writeAsBytes(bytes, flush: true);
    await oldFile.delete();
    unawaited(FileImage(oldFile).evict().catchError((_) => false));
    unawaited(FileImage(newFile).evict().catchError((_) => false));
    pictureChanges.value++;
    return newName;
  }

  /// Copies any stored thumbnail from [oldUrl] to [newUrl] and removes the old
  /// file when the keys differ (safe even when no bookmark exists).
  static Future<void> migrateThumb(String oldUrl, String newUrl) =>
      _change((_) async {
        await _migrateThumbFile(oldUrl, newUrl);
      });

  /// Updates the saved bookmark URL from [oldUrl] to [newUrl], migrating its
  /// stored thumbnail picture key to match the new URL.
  static Future<void> replaceUrl(String oldUrl, String newUrl) =>
      _change((_) async {
        final oldKey = key(oldUrl);
        final newKey = key(newUrl);
        if (oldKey.isEmpty || newKey.isEmpty) return;
        final all = await load();
        final idx = all.indexWhere((b) => key(b.url) == oldKey);
        if (idx < 0) return;
        final migrated = await _migrateThumbFile(oldUrl, newUrl);
        final nextThumb = migrated ?? all[idx].thumb;
        all[idx] = all[idx].copyWith(url: newUrl, thumb: nextThumb);
        await _write(all);
      });

  static Future<void> remove(String url) => _change((prefs) async {
    final all = await load();
    final hadPicture = all.any(
      (b) => key(b.url) == key(url) && b.thumb.isNotEmpty,
    );
    all.removeWhere((b) => key(b.url) == key(url));
    await _write(all);
    if (!hadPicture) return;
    try {
      // A legacy screenshot can still be the fallback for saved subtitles.
      final subs = await SubtitleStore.summaries();
      if (subs.any((s) => key(s.page) == key(url))) return;
      final dir = await thumbDir();
      if (dir == null) return;
      final file = File(p.join(dir.path, thumbName(url)));
      if (await file.exists()) await file.delete();
      pictureChanges.value++;
    } catch (_) {
      // Preserve a shared picture if its remaining references cannot be read.
    }
  });

  static Future<bool> contains(String url) async =>
      (await load()).any((b) => key(b.url) == key(url));
}
