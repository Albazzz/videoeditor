import 'dart:io';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../models/cue.dart';
import 'subtitle_store.dart';
import 'active_work.dart';
import 'bookmarks.dart';
import 'openrouter_translator.dart' show mergeFilmTags;
import 'watch_position.dart';

const _videoExt = {'.mp4', '.mov', '.m4v', '.mkv', '.webm', '.avi', '.ts'};

class VideoItem {
  VideoItem(this.file, this.hidden);
  final File file;
  final bool hidden;

  String get name => p.basename(file.path);
  File get srtFile => File('${p.withoutExtension(file.path)}.srt');
  File get subtitleDataFile => File('${file.path}.subs.json');
}

/// Videos live inside the app's private storage. Hidden ones sit in a
/// folder that is not exposed to the Files app.
class VideoLibrary {
  static final metadataChanges = ValueNotifier<int>(0);

  static Future<Directory> _dir(bool hidden) async {
    final base = hidden
        ? await getApplicationSupportDirectory()
        : await getApplicationDocumentsDirectory();
    final dir = Directory(p.join(base.path, hidden ? 'vault' : 'videos'));
    await dir.create(recursive: true);
    return dir;
  }

  static Future<List<VideoItem>> list({required bool hidden}) async {
    final dir = await _dir(hidden);
    final items = <VideoItem>[];
    await for (final e in dir.list()) {
      if (e is File && _videoExt.contains(p.extension(e.path).toLowerCase())) {
        items.add(VideoItem(e, hidden));
      }
    }
    items.sort(
      (a, b) =>
          b.file.statSync().modified.compareTo(a.file.statSync().modified),
    );
    return items;
  }

  static Future<String> _freePath(Directory dir, String name) async {
    var candidate = p.join(dir.path, name);
    var n = 1;
    while (await File(candidate).exists()) {
      candidate = p.join(
        dir.path,
        '${p.basenameWithoutExtension(name)} (${n++})${p.extension(name)}',
      );
    }
    return candidate;
  }

  /// Copies a picked video into the library.
  static Future<VideoItem> import(String sourcePath) async {
    final dir = await _dir(false);
    final target = await _freePath(dir, p.basename(sourcePath));
    return VideoItem(await File(sourcePath).copy(target), false);
  }

  /// Path for a new exported file next to the visible videos.
  static Future<String> newOutputPath(String baseName) async =>
      _freePath(await _dir(false), baseName);

  static Future<void> _move(File from, String to) async {
    try {
      await from.rename(to);
    } on FileSystemException {
      await from.copy(to);
      await from.delete();
    }
  }

  /// Moves a video (and its subtitles, watch position, folder & thumb) into
  /// or out of the vault.
  static Future<void> setHidden(VideoItem item, bool hidden) async {
    final oldKey = 'file:${item.file.absolute.path}';
    await ActiveWork.stop(ActiveWork.find(oldKey)?.session);
    final dir = await _dir(hidden);
    final target = await _freePath(dir, item.name);
    final srt = item.srtFile;
    await _move(item.file, target);
    if (await srt.exists()) {
      await _move(srt, '${p.withoutExtension(target)}.srt');
    }
    if (await item.subtitleDataFile.exists()) {
      await _move(item.subtitleDataFile, '$target.subs.json');
    }
    final newKey = 'file:${File(target).absolute.path}';
    await WatchPosition.move(oldKey, newKey);
    try {
      final folders = await Bookmarks.subtitleFolders();
      final folder = folders[oldKey];
      if (folder != null && folder.isNotEmpty) {
        await Bookmarks.moveSubtitles([newKey], folder);
        await Bookmarks.moveSubtitles([oldKey], '');
      }
      await Bookmarks.migrateThumb(
        Bookmarks.subtitlePictureKey(oldKey),
        Bookmarks.subtitlePictureKey(newKey),
      );
    } catch (_) {
      // Unit tests without widget binding may not init SharedPreferences.
    }
  }

  /// A file downloaded elsewhere (cloud, computer) joins the visible
  /// videos under [name]. Returns its path.
  static Future<String> adopt(File part, String name) async {
    var clean = p.basename(name.replaceAll('\\', '/')).trim();
    if (clean.isEmpty) clean = 'video.mp4';
    if (!_videoExt.contains(p.extension(clean).toLowerCase())) {
      clean = '$clean.mp4';
    }
    final target = await _freePath(await _dir(false), clean);
    await _move(part, target);
    return target;
  }

  /// Renames a video and its subtitles; the place you stopped follows.
  static Future<VideoItem> rename(VideoItem item, String newName) async {
    var clean = p.basename(newName.replaceAll('\\', '/')).trim();
    if (clean.isEmpty) return item;
    if (p.extension(clean).isEmpty) clean = '$clean${p.extension(item.name)}';
    if (clean == item.name) return item;
    await ActiveWork.stop(
      ActiveWork.find('file:${item.file.absolute.path}')?.session,
    );
    final target = await _freePath(item.file.parent, clean);
    final srt = item.srtFile;
    final data = item.subtitleDataFile;
    final oldKey = 'file:${item.file.absolute.path}';
    await _move(item.file, target);
    if (await srt.exists()) {
      await _move(srt, '${p.withoutExtension(target)}.srt');
    }
    if (await data.exists()) await _move(data, '$target.subs.json');
    final moved = VideoItem(File(target), item.hidden);
    await WatchPosition.move(oldKey, 'file:${moved.file.absolute.path}');
    return moved;
  }

  static Future<void> delete(VideoItem item) async {
    await ActiveWork.stop(
      ActiveWork.find('file:${item.file.absolute.path}')?.session,
    );
    if (await item.srtFile.exists()) await item.srtFile.delete();
    if (await item.subtitleDataFile.exists()) {
      await item.subtitleDataFile.delete();
    }
    if (await item.file.exists()) await item.file.delete();
  }

  static Future<Map<String, dynamic>?> _subtitleData(VideoItem item) async {
    try {
      return jsonDecode(await item.subtitleDataFile.readAsString())
          as Map<String, dynamic>;
    } catch (_) {
      return null;
    }
  }

  static Future<String> subtitleLanguage(VideoItem item) async =>
      (await _subtitleData(item))?['language'] as String? ?? '';

  static Future<({String title, List<String> tags})> filmMetadata(
    VideoItem item,
  ) async {
    final data = await _subtitleData(item);
    return (
      title: data?['filmTitle'] as String? ?? item.name,
      tags: [for (final tag in data?['tags'] as List? ?? const []) '$tag'],
    );
  }

  static Future<SavedSubs?> loadSubtitleState(VideoItem item) async {
    final data = await _subtitleData(item);
    if (data == null) return null;
    return SavedSubs(
      id: 'file:${item.file.absolute.path}',
      title: data['filmTitle'] as String? ?? item.name,
      pageTitle: item.name,
      userTitled: data['filmTitleEdited'] == true,
      aiTitled: data['filmTitle'] is String && data['filmTitleEdited'] != true,
      page: item.file.uri.toString(),
      source: item.file.path,
      language: data['language'] as String? ?? 'auto',
      updated: DateTime.now(),
      cues: await loadCues(item),
      covered: [
        for (final pair in data['covered'] as List? ?? const [])
          ((pair[0] as num).toDouble(), (pair[1] as num).toDouble()),
      ],
      duration: (data['duration'] as num?)?.toDouble() ?? 0,
      complete: data['complete'] as bool? ?? true,
      imported: data['imported'] == true,
      filmContext: data['filmContext'] as String? ?? '',
      tags: [
        for (final t in data['tags'] as List? ?? const []) '$t',
      ],
      speed: (data['speed'] as num?)?.toDouble() ?? 1,
    );
  }

  static Future<List<Cue>> loadCues(VideoItem item) async {
    final data = await _subtitleData(item);
    if (data?['cues'] case final List lines) {
      return [
        for (final c in lines)
          Cue(
            start: (c[0] as num).toDouble(),
            end: (c[1] as num).toDouble(),
            text: c[2] as String,
            source: c[3] as String,
          ),
      ];
    }
    return await item.srtFile.exists()
        ? parseSrt(await item.srtFile.readAsString())
        : <Cue>[];
  }

  static final _writes = <String, Future<void>>{};
  static Future<void> updateFilmMetadata(
    VideoItem item,
    String title,
    List<String> tags, {
    required bool Function() isCancelled,
    bool userTitled = false,
  }) => _writeSerially(item, () async {
    final data = await _subtitleData(item) ?? <String, dynamic>{};
    if (!await item.file.exists() || isCancelled()) return;
    if (title.isNotEmpty && data['filmTitleEdited'] != true) {
      data['filmTitle'] = title;
      if (userTitled) data['filmTitleEdited'] = true;
    }
    data['tags'] = mergeFilmTags([
      for (final tag in data['tags'] as List? ?? const []) '$tag',
    ], tags);
    await _writeSubtitleData(item, data);
    metadataChanges.value++;
  });

  static Future<void> _writeSubtitleData(
    VideoItem item,
    Map<String, dynamic> data,
  ) async {
    final tmp = File('${item.subtitleDataFile.path}.tmp');
    await tmp.writeAsString(jsonEncode(data), flush: true);
    await tmp.rename(item.subtitleDataFile.path);
  }

  static Future<void> saveCues(
    VideoItem item,
    List<Cue> cues, {
    String language = '',
    List<(double, double)>? covered,
    double? duration,
    bool? complete,
    bool? imported,
    String? filmContext,
    List<String>? tags,
    double? speed,
  }) {
    final copy = List.of(cues);
    final ranges = covered == null
        ? null
        : [
            for (final pair in covered) [pair.$1, pair.$2],
          ];
    return _writeSerially(item, () async {
      if (!await item.file.exists()) return;
      final old = await _subtitleData(item);
      final nextContext = filmContext ?? (old?['filmContext'] as String? ?? '');
      final nextTags = tags ??
          [
            for (final t in old?['tags'] as List? ?? const []) '$t',
          ];
      final nextSpeed = speed ?? ((old?['speed'] as num?)?.toDouble() ?? 1);
      await _writeSubtitleData(item, {
        if (old?['filmTitle'] case final String title) 'filmTitle': title,
        if (old?['filmTitleEdited'] == true) 'filmTitleEdited': true,
        'language': language.isEmpty ? (old?['language'] ?? '') : language,
        'covered': ranges ?? old?['covered'] ?? [],
        'duration': duration ?? old?['duration'] ?? 0,
        'complete': complete ?? old?['complete'] ?? true,
        'imported': imported ?? old?['imported'] ?? false,
        if (nextContext.isNotEmpty) 'filmContext': nextContext,
        if (nextTags.isNotEmpty) 'tags': nextTags,
        if (nextSpeed != 1) 'speed': nextSpeed,
        'cues': [
          for (final c in copy) [c.start, c.end, c.text, c.source],
        ],
      });
      await item.srtFile.writeAsString(toSrt(copy));
    });
  }

  static Future<void> _writeSerially(
    VideoItem item,
    Future<void> Function() write,
  ) {
    final task = (_writes[item.file.path] ?? Future<void>.value()).then(
      (_) => write(),
    );
    final tail = task.then<void>((_) {}, onError: (_) {});
    _writes[item.file.path] = tail;
    tail.then((_) {
      if (identical(_writes[item.file.path], tail)) {
        _writes.remove(item.file.path);
      }
    });
    return task;
  }
}
