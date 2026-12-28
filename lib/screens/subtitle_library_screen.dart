import '../widgets/media_browser.dart';
import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import '../widgets/work_cards.dart';
import 'package:flutter/services.dart';

import '../services/active_work.dart';
import '../services/ai_metadata.dart';
import '../services/ai_work.dart';
import '../services/audio_source.dart';
import '../services/open_page.dart';
import '../models/cue.dart';
import '../models/subtitle_file.dart';
import '../services/app_settings.dart';
import '../services/batch_retranslate.dart';
import '../services/film_genres.dart';
import '../services/openrouter_translator.dart';
import '../services/subtitle_cleanup.dart';
import '../services/bookmarks.dart';
import '../services/cloud/cloud_library.dart';
import '../services/saved_library.dart';
import '../services/retained_audio.dart';
import '../services/startup_metrics.dart';
import '../services/subtitle_store.dart';
import '../services/subtitle_resume.dart';
import '../widgets/subtitle_resume.dart';
import '../services/translator.dart';
import '../services/video_library.dart';
import '../widgets/bookmarks_sheet.dart';
import '../widgets/common.dart';
import '../widgets/pc_link_ui.dart';
import '../widgets/picture_picker.dart';
import '../widgets/saved_thumbnail_card.dart';
import '../widgets/asset_marks.dart';
import '../widgets/folder_group.dart';
import '../widgets/grouped_actions_sheet.dart';
import 'downloads_screen.dart';
import 'retained_audio_screen.dart';
import '../widgets/context_approval_sheet.dart';
import '../widgets/subtitle_import.dart';
import '../widgets/tag_dialogs.dart';
import '../widgets/subtitle_revision.dart';

import '../widgets/library_dialogs.dart';
import 'subtitle_view_screen.dart';

bool _canSend(SubsInfo s) =>
    !s.imported &&
    (s.page.startsWith('http') || isCloudPage(s.page) || s.lines > 0);

/// Data loaders used by [SubtitleLibraryScreen] (overrideable in tests).
class SubtitleLibrarySource {
  const SubtitleLibrarySource({
    this.loadSummaries = SubtitleStore.summaries,
    this.loadStorageBytes = SubtitleStore.storageBytes,
    this.loadSubtitleFolders = Bookmarks.subtitleFolders,
    this.loadBookmarks = Bookmarks.load,
    this.loadFolders = Bookmarks.folders,
    this.loadAudio,
    this.loadVideos = VideoLibrary.list,
    this.loadVideoCues = VideoLibrary.loadCues,
    this.loadThumbDir = Bookmarks.thumbDir,
    this.deleteAudio,
    this.deleteCloudVideos,
  });

  final Future<List<SubsInfo>> Function() loadSummaries;
  final Future<int> Function() loadStorageBytes;
  final Future<Map<String, String>> Function() loadSubtitleFolders;
  final Future<List<Bookmark>> Function() loadBookmarks;
  final Future<List<String>> Function() loadFolders;
  final Future<List<RetainedAudio>> Function()? loadAudio;
  final Future<List<VideoItem>> Function({required bool hidden}) loadVideos;
  final Future<List<Cue>> Function(VideoItem) loadVideoCues;
  final Future<Directory?> Function()? loadThumbDir;
  final Future<void> Function(String id)? deleteAudio;
  final Future<void> Function(List<String> pages)? deleteCloudVideos;
}

/// Every subtitle the app has made: for web videos and for library videos.
/// Hidden videos are left out on purpose.
class SubtitleLibraryScreen extends StatefulWidget {
  const SubtitleLibraryScreen({
    super.key,
    this.visit = 0,
    this.desktop = false,
    this.deferHeavy = false,
    this.source = const SubtitleLibrarySource(),
  });

  final int visit;
  final bool desktop, deferHeavy;
  final SubtitleLibrarySource source;

  @override
  State<SubtitleLibraryScreen> createState() => _SubtitleLibraryScreenState();
}

class _SubtitleLibraryScreenState extends State<SubtitleLibraryScreen> {
  List<SubsInfo>? _web;
  List<Bookmark> _bookmarks = [];
  List<String> _folders = [];
  List<SavedLibraryEntry> _entries = [];
  final _search = TextEditingController();
  String _query = '';
  Future<void>? _reloading;
  Completer<void>? _queuedReloadCompleter;
  bool _reloadQueued = false;
  Future<void>? _heavyLoading;
  bool _heavyQueued = false;
  bool _queuedIncludeVideos = false;
  String? _loadError;
  String? _audioError;
  List<(VideoItem, int)> _videos = [];
  final _localFilmMetadata = <String, ({String title, List<String> tags})>{};
  final _videoTranslated = <String, bool>{};
  Map<String, String> _folderOf = {};
  Map<String, int> _audio = {};
  Map<String, RetainedAudio> _audioInfo = {};
  List<RetainedAudio> _orphanAudio = const [];
  Map<String, List<RetainedAudio>> _entryOrphanAudio = const {};
  int _bytes = 0;
  String? _thumbs;

  /// Folders opened to show their subtitles.
  final _expanded = <String>{};
  final _collapsed = <String>{};
  final _scroll = ScrollController();
  Completer<void>? _cardMenuClosed;

  /// Subtitles picked for an action on several at once.
  final _picked = <String>{};
  bool _selectionMode = false;
  bool get _picking => _selectionMode || _picked.isNotEmpty;

  void _clearSelection() {
    _picked.clear();
    _selectionMode = false;
  }

  Timer? _soon;
  Timer? _searchDebounce;
  final _searchFocus = FocusNode();
  bool _showSuggestions = false;
  String _filter = 'all';
  String _ratingFilter = 'all';
  String _sort = 'recent';
  final _selectedTags = <String>{};
  List<TagStat> _cachedTagStats = const [];
  List<String> _tagSuggestions = const [];
  Map<String, String> _tagLabelByKey = const {};
  Map<String, ({String text, String compact, Set<String> tagKeys})>
  _entryIndex = const {};
  List<({String title, String lower, String compact})> _titleSuggestionsPool =
      const [];
  ({int all, int subtitles, int unclassified, int audio}) _statusCounts = (
    all: 0,
    subtitles: 0,
    unclassified: 0,
    audio: 0,
  );
  List<SavedLibraryEntry> _cachedVisibleEntries = const [];

  @override
  void didUpdateWidget(covariant SubtitleLibraryScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.visit != widget.visit ||
        (oldWidget.deferHeavy && !widget.deferHeavy)) {
      unawaited(_reload());
    }
  }

  @override
  void initState() {
    super.initState();
    _reload();
    (widget.source.loadThumbDir ?? Bookmarks.thumbDir)().then((dir) {
      if (mounted && dir != null) setState(() => _thumbs = dir.path);
    });
    SubtitleStore.changes.addListener(_changedSoon);
    ActiveWork.stopped.addListener(_restate);
    RetainedAudioStore.changes.addListener(_changedSoon);
    Bookmarks.pictureChanges.addListener(_changedSoon);
    Bookmarks.changes.addListener(_changedSoon);
    ActiveWork.all.addListener(_changedSoon);
    VideoLibrary.metadataChanges.addListener(_localMetadataChanged);
  }

  @override
  void dispose() {
    _cardMenuClosed?.complete();
    _cardMenuClosed = null;
    SubtitleStore.changes.removeListener(_changedSoon);
    ActiveWork.stopped.removeListener(_restate);
    RetainedAudioStore.changes.removeListener(_changedSoon);
    Bookmarks.pictureChanges.removeListener(_changedSoon);
    Bookmarks.changes.removeListener(_changedSoon);
    ActiveWork.all.removeListener(_changedSoon);
    VideoLibrary.metadataChanges.removeListener(_localMetadataChanged);
    _soon?.cancel();
    _searchDebounce?.cancel();
    _searchFocus.dispose();
    _scroll.dispose();
    _search.dispose();
    super.dispose();
  }

  String _tagFilterLabel(String tag) {
    final label = canonicalGenre(tag);
    return tagKind(label) == FilmTagKind.code
        ? normalizeMovieCodeTag(label)
        : label;
  }

  void _rebuildLibraryCaches() {
    final filterStats = <String, TagStat>{};
    final suggestionStats = <String, TagStat>{};
    void countTag(Map<String, TagStat> stats, String key, String label) {
      final previous = stats[key];
      stats[key] = (
        key: key,
        label: previous?.label ?? label,
        count: (previous?.count ?? 0) + 1,
      );
    }

    List<TagStat> sortedStats(Map<String, TagStat> stats) =>
        stats.values.toList()..sort((a, b) {
          final count = b.count.compareTo(a.count);
          return count == 0 ? a.label.compareTo(b.label) : count;
        });

    final index =
        <String, ({String text, String compact, Set<String> tagKeys})>{};
    final titleSeen = <String>{};
    final titlePool = <({String title, String lower, String compact})>[];
    var subCount = 0;
    var unclassifiedCount = 0;
    var audioCount = 0;
    for (final e in _entries) {
      if (e.subtitles.isNotEmpty) subCount++;
      if (e.folder.isEmpty) unclassifiedCount++;
      if (_entryAudioIds(e).isNotEmpty) audioCount++;
      final tagKeys = <String>{};
      final suggestionKeys = <String>{};
      for (final tag in e.tags) {
        final label = canonicalGenre(tag);
        if (label.isEmpty) continue;
        final suggestionKey = label.toLowerCase();
        if (suggestionKeys.add(suggestionKey)) {
          countTag(suggestionStats, suggestionKey, label);
        }
        final filterLabel = _tagFilterLabel(label);
        final filterKey = filterLabel.toLowerCase();
        if (tagKeys.add(filterKey)) {
          countTag(filterStats, filterKey, filterLabel);
        }
      }
      final rawText = foldFilmSearch(
        [
          e.title,
          e.page,
          e.folder,
          ...e.subtitles.map((s) => '${s.title} ${s.page} ${s.source}'),
          for (final tag in e.tags) ...genreSearchTerms(tag),
        ].join(' '),
      );
      index[e.id] = (
        text: rawText,
        compact: rawText.replaceAll(RegExp(r'[-_\s]+'), ''),
        tagKeys: tagKeys,
      );
      final cleanTitle = e.title.trim();
      if (cleanTitle.isNotEmpty && titleSeen.add(cleanTitle.toLowerCase())) {
        final lowerTitle = foldFilmSearch(cleanTitle);
        titlePool.add((
          title: cleanTitle,
          lower: lowerTitle,
          compact: lowerTitle.replaceAll(RegExp(r'[-_\s]+'), ''),
        ));
      }
    }
    for (final meta in _localFilmMetadata.values) {
      final labels = {for (final tag in meta.tags) _tagFilterLabel(tag)};
      for (final label in labels) {
        countTag(filterStats, label.toLowerCase(), label);
        countTag(suggestionStats, label.toLowerCase(), label);
      }
    }
    _entryIndex = index;
    _titleSuggestionsPool = titlePool;
    _statusCounts = (
      all: _entries.length + _videos.length,
      subtitles: subCount,
      unclassified: unclassifiedCount + _videos.length,
      audio:
          audioCount +
          _videos
              .where(
                (v) => _audio.containsKey('file:${v.$1.file.absolute.path}'),
              )
              .length +
          _orphanAudio.length,
    );

    _tagLabelByKey = {for (final t in filterStats.values) t.key: t.label};
    _cachedTagStats = sortedStats(filterStats);
    _tagSuggestions = [for (final t in sortedStats(suggestionStats)) t.label];
    _recomputeVisibleEntries();
  }

  bool _matchesRating(int rating) => switch (_ratingFilter) {
    '5' || '4' || '3' || '2' || '1' => rating == int.parse(_ratingFilter),
    'unrated' => rating == 0,
    _ => true,
  };

  void _recomputeVisibleEntries() {
    final words = foldFilmSearch(
      _query.trim(),
    ).split(RegExp(r'\s+')).where((w) => w.isNotEmpty).toList();
    final compactWords = [
      for (final w in words) w.replaceAll(RegExp(r'[-_]+'), ''),
    ];
    final out = <SavedLibraryEntry>[];
    for (final e in _entries) {
      final statusOk = switch (_filter) {
        'subtitles' => e.subtitles.isNotEmpty,
        'unclassified' => e.folder.isEmpty,
        'audio' => _entryAudioIds(e).isNotEmpty,
        _ => true,
      };
      if (!statusOk) continue;
      if (!_matchesRating(e.rating)) continue;
      final indexed = _entryIndex[e.id];
      if (_selectedTags.isNotEmpty) {
        final keys = indexed?.tagKeys ?? const <String>{};
        if (!_selectedTags.every(keys.contains)) continue;
      }
      if (words.isNotEmpty) {
        if (indexed != null) {
          var matched = true;
          for (var i = 0; i < words.length; i++) {
            if (!indexed.text.contains(words[i]) &&
                !indexed.compact.contains(compactWords[i])) {
              matched = false;
              break;
            }
          }
          if (!matched) continue;
        } else if (!e.matches(_query)) {
          continue;
        }
      }
      out.add(e);
    }
    if (_sort == 'rating_desc') {
      out.sort((a, b) {
        final byRating = b.rating.compareTo(a.rating);
        return byRating != 0 ? byRating : b.updated.compareTo(a.updated);
      });
    }
    _cachedVisibleEntries = out;
  }

  void _applyFolderLocal(
    Iterable<String> subIds,
    Iterable<String> urls,
    String folder,
  ) {
    final movedIds = subIds.toSet();
    final movedUrls = urls.map(Bookmarks.key).toSet();
    setState(() {
      if (folder.isNotEmpty && !_folders.contains(folder)) {
        _folders = [..._folders, folder]..sort();
      }
      if (folder.isNotEmpty) _expanded.add(folder);
      final nextFolderOf = Map<String, String>.from(_folderOf);
      for (final id in movedIds) {
        if (folder.isEmpty) {
          nextFolderOf.remove(id);
        } else {
          nextFolderOf[id] = folder;
        }
      }
      _folderOf = nextFolderOf;
      _bookmarks = [
        for (final b in _bookmarks)
          movedUrls.contains(Bookmarks.key(b.url))
              ? b.copyWith(folder: folder)
              : b,
      ];
      _entries = mergeSavedLibrary(_bookmarks, _web ?? const [], _folderOf);
      _rebuildLibraryCaches();
    });
  }

  /// Work running elsewhere saves every few seconds: refresh a little
  /// later, not on every save.
  void _changedSoon() {
    // Behind another tab: everything is read again when it is opened.
    if (widget.deferHeavy) return;
    _soon ??= Timer(const Duration(seconds: 3), () {
      _soon = null;
      if (mounted) unawaited(_reload(includeVideos: false));
    });
  }

  void _localMetadataChanged() {
    if (!widget.deferHeavy) _scheduleHeavyReload(includeVideos: true);
  }

  void _recomputeOrphanAudio() {
    final linked = <String>{
      for (final s in _web ?? const <SubsInfo>[]) s.id,
      for (final v in _videos) 'file:${v.$1.file.absolute.path}',
    };
    final entryById = {for (final e in _entries) e.id: e};
    final byEntry = <String, List<RetainedAudio>>{};
    final orphans = <RetainedAudio>[];
    for (final a in _audioInfo.values) {
      if (linked.contains(a.videoId)) continue;
      if (a.page.startsWith('http')) {
        final pageId = SavedLibraryEntry.pageId(a.page);
        if (entryById.containsKey(pageId)) {
          byEntry.putIfAbsent(pageId, () => []).add(a);
          continue;
        }
      }
      orphans.add(a);
    }
    orphans.sort((a, b) => b.updated.compareTo(a.updated));
    _entryOrphanAudio = byEntry;
    _orphanAudio = orphans;
  }

  Future<void> _reload({bool includeVideos = true}) {
    if (_reloading != null) {
      _reloadQueued = true;
      _queuedIncludeVideos = _queuedIncludeVideos || includeVideos;
      final completer = _queuedReloadCompleter ??= Completer<void>();
      return completer.future;
    }
    return _startReload(includeVideos: includeVideos);
  }

  Future<void> _startReload({
    required bool includeVideos,
    Completer<void>? completer,
  }) {
    final future = _runCoreReload(includeVideos: includeVideos);
    _reloading = future;
    unawaited(
      future.whenComplete(() {
        if (identical(_reloading, future)) _reloading = null;
        if (completer != null && !completer.isCompleted) {
          completer.complete();
        }
        if (_reloadQueued && mounted) {
          final nextVideos = _queuedIncludeVideos;
          final nextCompleter = _queuedReloadCompleter;
          _reloadQueued = false;
          _queuedIncludeVideos = false;
          _queuedReloadCompleter = null;
          unawaited(
            _startReload(includeVideos: nextVideos, completer: nextCompleter),
          );
        } else if (_queuedReloadCompleter case final c?) {
          _reloadQueued = false;
          _queuedIncludeVideos = false;
          _queuedReloadCompleter = null;
          if (!c.isCompleted) c.complete();
        }
      }),
    );
    return completer == null ? future : completer.future;
  }

  Future<void> _runCoreReload({required bool includeVideos}) async {
    final src = widget.source;
    final coreErrors = <String>[];
    var gotSubs = false;
    var gotBookmarks = false;

    Future<List<SubsInfo>> loadSubs() async {
      try {
        final v = await src.loadSummaries();
        gotSubs = true;
        return v;
      } catch (e) {
        coreErrors.add('Không đọc được danh sách phụ đề: $e');
        return _web ?? const <SubsInfo>[];
      }
    }

    Future<Map<String, String>> loadSubFolders() async {
      try {
        return await src.loadSubtitleFolders();
      } catch (e) {
        coreErrors.add('Không đọc được thư mục phụ đề: $e');
        return _folderOf;
      }
    }

    Future<List<Bookmark>> loadBm() async {
      try {
        final v = await src.loadBookmarks();
        gotBookmarks = true;
        return v;
      } catch (e) {
        coreErrors.add('Không đọc được trang đã lưu: $e');
        return _bookmarks;
      }
    }

    Future<List<String>> loadBmFolders() async {
      try {
        return await src.loadFolders();
      } catch (e) {
        coreErrors.add('Không đọc được danh sách thư mục: $e');
        return _folders;
      }
    }

    // Phase 1: pages, folders, bookmarks & subtitle summaries render at once.
    final core = await Future.wait<Object>([
      loadSubs(),
      loadSubFolders(),
      loadBm(),
      loadBmFolders(),
    ]);
    await _cardMenuClosed?.future;
    if (!mounted) return;

    final web = core[0] as List<SubsInfo>;
    final folderMap = core[1] as Map<String, String>;
    final bookmarks = core[2] as List<Bookmark>;
    final folders = core[3] as List<String>;
    final fatalInitial = _web == null && !gotSubs && !gotBookmarks;

    if (fatalInitial) {
      setState(() {
        _loadError = coreErrors.join('\n');
      });
      return;
    }

    setState(() {
      _loadError = coreErrors.isEmpty ? null : coreErrors.join('\n');
      _web = web;
      _folderOf = folderMap;
      _bookmarks = bookmarks;
      _folders = folders;
      _entries = mergeSavedLibrary(_bookmarks, web, _folderOf);
      _picked.removeWhere((id) => !_entries.any((e) => e.id == id));
      _recomputeOrphanAudio();
      _rebuildLibraryCaches();
    });
    StartupMetrics.instance.markSavedLibraryReady(
      itemCount: _entries.length,
    );

    if (widget.deferHeavy) return;
    _scheduleHeavyReload(includeVideos: includeVideos);
  }

  void _scheduleHeavyReload({required bool includeVideos}) {
    if (_heavyLoading != null) {
      _heavyQueued = true;
      _queuedIncludeVideos = _queuedIncludeVideos || includeVideos;
      return;
    }
    final future = _runHeavyReload(includeVideos: includeVideos);
    _heavyLoading = future;
    unawaited(
      future.whenComplete(() {
        if (identical(_heavyLoading, future)) _heavyLoading = null;
        if (_heavyQueued && mounted) {
          final nextVideos = _queuedIncludeVideos;
          _heavyQueued = false;
          _queuedIncludeVideos = false;
          _scheduleHeavyReload(includeVideos: nextVideos);
        }
      }),
    );
  }

  Future<void> _runHeavyReload({required bool includeVideos}) async {
    final src = widget.source;
    // Phase 2: incremental audio sizes & subtitle storage bytes without
    // holding back initial list rendering or blocking future Phase 1 updates.
    String? audioErr;
    var loadedBytes = _bytes;
    Map<String, RetainedAudio>? loadedAudioInfo;
    await Future.wait<void>([
      (() async {
        try {
          loadedBytes = await src.loadStorageBytes();
        } catch (_) {}
      })(),
      (() async {
        try {
          final list =
              await (src.loadAudio?.call() ??
                  RetainedAudioStore.instance.list(withAvailability: false));
          loadedAudioInfo = {
            for (final a in list)
              if (a.bytes > 0) a.videoId: a,
          };
        } catch (e) {
          audioErr = 'Không đọc được dữ liệu âm thanh: $e';
        }
      })(),
    ]);
    await _cardMenuClosed?.future;
    if (!mounted) return;
    setState(() {
      _bytes = loadedBytes;
      _audioError = audioErr;
      if (loadedAudioInfo != null) {
        _audioInfo = loadedAudioInfo!;
        _audio = {for (final a in _audioInfo.values) a.videoId: a.bytes};
        _recomputeOrphanAudio();
      }
      _rebuildLibraryCaches();
    });

    if (!includeVideos) return;
    // Phase 3: Library videos after pages & audio sizes.
    try {
      final allVideos = await src.loadVideos(hidden: false);
      final hasSrt = await Future.wait([
        for (final item in allVideos) item.srtFile.exists(),
      ]);
      final items = [
        for (var i = 0; i < allVideos.length; i++)
          if (hasSrt[i]) allVideos[i],
      ];
      final metadata = await Future.wait(items.map(VideoLibrary.filmMetadata));
      final counts = await Future.wait([
        for (final item in items)
          src.loadVideoCues(item).then((c) {
            _videoTranslated[item.file.absolute.path] = c.any(
              (line) => line.source.isEmpty || line.source != line.text,
            );
            return c.length;
          }),
      ]);
      await _cardMenuClosed?.future;
      if (!mounted) return;
      setState(() {
        _videos = [
          for (var i = 0; i < items.length; i++) (items[i], counts[i]),
        ];
        _localFilmMetadata
          ..clear()
          ..addEntries([
            for (var i = 0; i < items.length; i++)
              MapEntry(items[i].file.absolute.path, metadata[i]),
          ]);
        _recomputeOrphanAudio();
        _rebuildLibraryCaches();
      });
    } catch (_) {
      /* Video library failure must not blank out web items. */
    }
  }

  String _date(DateTime d) =>
      '${d.day}/${d.month}/${d.year} '
      '${d.hour.toString().padLeft(2, '0')}:'
      '${d.minute.toString().padLeft(2, '0')}';

  void _restate() {
    if (mounted) setState(() {});
  }

  String _label(SubsInfo s) {
    // Left unfinished (the app was closed, or stopped): say so first.
    final waiting = ActiveWork.stopped.value
        .where((w) => w.id == s.id)
        .firstOrNull;
    final base = _baseLabel(s);
    if (waiting == null) return base;
    return '${waiting.waiting ? 'Đang chờ làm tiếp' : 'Đã dừng'} · '
        '${waiting.label}';
  }

  String _baseLabel(SubsInfo s) => s.imported
      ? 'Từ file · ${kSubtitleLanguages[s.language] ?? s.language} → Việt'
      : subtitleProgressLabel(
          covered: s.covered,
          duration: s.duration,
          whole: s.isWholeVideo,
        );

  static String _size(int bytes) {
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(0)} KB';
    if (bytes >= 1000 * 1000 * 1000) {
      return '${(bytes / 1e9).toStringAsFixed(1).replaceAll('.', ',')} GB';
    }
    return '${(bytes / 1024 / 1024).toStringAsFixed(1)} MB';
  }

  String _host(String page) => Uri.tryParse(page)?.host ?? page;
  String _name(SubsInfo s) => s.title.isEmpty ? _host(s.page) : s.title;

  Future<void> _open({
    required String title,
    required String subtitle,
    required List<Cue> cues,
    required Future<void> Function() onDelete,
    SavedSubs? saved,
    VideoItem? item,
    bool hasSavedAudio = false,
    Future<void> Function()? onEditTags,
    Future<bool> Function(BuildContext dialogContext)? onRelisten,
  }) async {
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => SubtitleViewScreen(
          title: title,
          subtitle: subtitle,
          cues: cues,
          saved: saved,
          item: item,
          hasSavedAudio: hasSavedAudio,
          onEditTags: onEditTags,
          onRelisten: onRelisten,
          onDelete: onDelete,
        ),
      ),
    );
    await _reload();
  }

  /// The page's picture (taken when it was saved or its subtitles began).
  Widget _picture(SubsInfo s) => StoredPicture(
    pictureKey: Bookmarks.subtitlePictureKey(s.id),
    fallbackKey: s.page,
    width: double.infinity,
    height: double.infinity,
    cacheWidth: 640,
    directory: _thumbs,
    placeholder: const ColoredBox(
      color: Color(0x223D7DFF),
      child: Icon(Icons.subtitles_outlined),
    ),
  );

  Future<void> _resume(SubsInfo s) async {
    await resumeStoredSubtitles(context, s.id);
  }

  Future<void> _view(SubsInfo info) async {
    final s = await SubtitleStore.load(info.id);
    if (s == null || !mounted) return;
    await _open(
      title: _name(info),
      subtitle: '${_label(info)}\n${s.page}',
      cues: s.cues,
      saved: s,
      hasSavedAudio: _audio.containsKey(info.id),
      onEditTags: () => _editTagsFor(
        entry: _entries
            .where((e) => e.id == SavedLibraryEntry.subtitleId(info))
            .firstOrNull,
        sub: info,
      ),
      onRelisten: (dialogCtx) => _relistenSaved(info, dialogContext: dialogCtx),
      onDelete: () => _deleteSubtitlesAndAudio([s.id]),
    );
  }

  Future<void> _deleteAudio(Iterable<String> ids) async {
    final del =
        widget.source.deleteAudio ??
        RetainedAudioStore.instance.deleteConfirmed;
    for (final id in ids.toSet()) {
      await ActiveWork.stop(ActiveWork.find(id)?.session);
      try {
        await ActiveWork.waitForAudio(id);
        await del(id);
      } on MissingPluginException {
        // Headless unit tests without path_provider cannot resolve audio dirs.
      } on StateError catch (error) {
        if (mounted) toastError(context, error.message);
      }
    }
  }

  Future<void> _deleteSubtitlesAndAudio(Iterable<String> ids) async {
    final targetIds = ids.toSet().toList();
    for (final id in targetIds) {
      await ActiveWork.stop(ActiveWork.find(id)?.session);
      await SubtitleStore.delete(id);
      try {
        await AudioSource.forget(id);
      } catch (_) {}
    }
    await _deleteAudio(targetIds);
  }

  Future<void> _defaultDeleteCloudVideos(List<String> pages) async {
    final lib = CloudLibrary.instance;
    await lib.load();
    if (!lib.configured) {
      throw StateError('Chưa cấu hình Cloudflare R2');
    }
    var refreshed = false;
    for (final page in pages) {
      var video = lib.videos.where((v) => v.page == page).firstOrNull;
      if (video == null && !refreshed) {
        refreshed = true;
        await lib.refresh(force: true);
        video = lib.videos.where((v) => v.page == page).firstOrNull;
      }
      if (video != null) {
        await lib.delete(video);
      }
      await Bookmarks.remove(page);
    }
  }

  Future<void> _deleteCloudPages(
    Iterable<String> rawPages, {
    String? label,
    List<String> subIds = const [],
    List<String> audioIds = const [],
    bool clearPickedOnSuccess = false,
  }) async {
    final pages = rawPages.where(isCloudPage).toSet().toList();
    if (pages.isEmpty) return;
    final cleanSubIds = subIds.toSet().toList();
    final cleanAudioIds = audioIds.toSet().toList();
    final hasLocalExtras = cleanSubIds.isNotEmpty || cleanAudioIds.isNotEmpty;
    final heading = pages.length == 1
        ? 'Xoá khỏi Cloud?'
        : 'Xoá ${pages.length} video khỏi Cloud?';
    final detail = pages.length == 1 && (label ?? '').trim().isNotEmpty
        ? '"${label!.trim()}" sẽ bị xoá khỏi Cloudflare R2 và khỏi thư mục Cloud.'
        : '${pages.length} video đã chọn sẽ bị xoá khỏi Cloudflare R2 và khỏi thư mục Cloud.';

    bool? alsoDeleteLocal;
    if (hasLocalExtras) {
      var checked = false;
      alsoDeleteLocal = await showDialog<bool>(
        context: context,
        builder: (ctx) => StatefulBuilder(
          builder: (ctx, setDialog) => AlertDialog(
            title: Text(heading),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(detail),
                const SizedBox(height: 12),
                CheckboxListTile(
                  value: checked,
                  contentPadding: EdgeInsets.zero,
                  controlAffinity: ListTileControlAffinity.leading,
                  onChanged: (v) => setDialog(() => checked = v ?? false),
                  title: const Text('Xoá luôn phụ đề và âm thanh trên máy'),
                  subtitle: const Text(
                    'Nếu bỏ chọn, phụ đề trên máy (nếu có) vẫn được giữ.',
                  ),
                ),
              ],
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('Huỷ'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(ctx, checked),
                child: const Text('Xoá khỏi Cloud'),
              ),
            ],
          ),
        ),
      );
      if (alsoDeleteLocal == null || !mounted) return;
    } else {
      final ok = await confirmMany(
        context,
        heading,
        '$detail Bản đã tải về máy (nếu có) vẫn giữ.',
      );
      if (!ok || !mounted) return;
      alsoDeleteLocal = false;
    }

    try {
      final del = widget.source.deleteCloudVideos ?? _defaultDeleteCloudVideos;
      await del(pages);
      for (final page in pages) {
        await Bookmarks.remove(page);
      }
    } catch (e) {
      if (mounted) toast(context, 'Không xoá được khỏi Cloud: $e');
      return;
    }
    if (alsoDeleteLocal) {
      await _deleteSubtitlesAndAudio(cleanSubIds);
      await _deleteAudio(cleanAudioIds);
    }
    if (!mounted) return;
    if (clearPickedOnSuccess) setState(_clearSelection);
    toast(context, 'Đã xoá khỏi Cloud');
    await _reload(includeVideos: false);
  }

  Set<String> _entryAudioIds(SavedLibraryEntry e) => {
    for (final s in e.subtitles)
      if ((_audio[s.id] ?? 0) > 0) s.id,
    for (final a in _entryOrphanAudio[e.id] ?? const <RetainedAudio>[])
      if ((_audio[a.videoId] ?? 0) > 0) a.videoId,
  };

  ({int count, int withAudio, int bytes, List<String> audioIds})
  _statsForEntries(List<SavedLibraryEntry> items) {
    final ids = <String>{};
    var withAudio = 0;
    for (final e in items) {
      final entryIds = _entryAudioIds(e);
      if (entryIds.isNotEmpty) {
        withAudio++;
        ids.addAll(entryIds);
      }
    }
    final bytes = ids.fold<int>(0, (sum, id) => sum + (_audio[id] ?? 0));
    return (
      count: items.length,
      withAudio: withAudio,
      bytes: bytes,
      audioIds: ids.toList(),
    );
  }

  String _groupSubtitle(int count, int withAudio, int bytes, String unit) {
    if (withAudio <= 0) return '$count $unit';
    return '$count $unit · $withAudio $unit có âm thanh · ${_size(bytes)}';
  }

  String _scopeLabel(String groupTitle) {
    final parts = <String>[
      groupTitle.isEmpty ? 'Chưa có thư mục' : 'Thư mục "$groupTitle"',
      if (_filter != 'all')
        switch (_filter) {
          'audio' => 'lọc: Chưa xoá âm thanh',
          'subtitles' => 'lọc: Có phụ đề',
          'unclassified' => 'lọc: Chưa phân loại',
          _ => _filter,
        },
      if (_query.trim().isNotEmpty) 'tìm: "${_query.trim()}"',
    ];
    return parts.join(' · ');
  }

  Future<bool> _confirmAndDeleteAudioScope({
    required String scopeTitle,
    required List<String> audioIds,
    required int itemCount,
    int? bytesOverride,
  }) async {
    final uniqueIds = audioIds.toSet().toList();
    if (uniqueIds.isEmpty) {
      if (mounted) {
        toast(context, 'Không có âm thanh đã giữ trong phạm vi này');
      }
      return false;
    }
    final bytes =
        bytesOverride ??
        uniqueIds.fold<int>(0, (sum, id) => sum + (_audio[id] ?? 0));
    final activeCount = uniqueIds
        .where((id) => ActiveWork.find(id) != null)
        .length;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Xoá âm thanh đã giữ?'),
        content: Text(
          'Phạm vi: $scopeTitle\n'
          'Xoá ${_size(bytes)} âm thanh của $itemCount mục '
          '(${uniqueIds.length} bản âm thanh).'
          '${activeCount > 0 ? '\n\nCảnh báo: sẽ dừng $activeCount tác vụ làm phụ đề đang dùng âm thanh này.' : ''}'
          '\n\nKhông xoá thư mục, trang đã lưu, phụ đề hay video gốc.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Huỷ'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Xoá âm thanh'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return false;
    await _deleteAudio(uniqueIds);
    if (mounted) await _reload(includeVideos: false);
    return true;
  }

  Future<void> _inspectGroupAudio(
    String folderKey,
    List<SavedLibraryEntry> scopeEntries,
  ) async {
    final audioEntries = scopeEntries
        .where((e) => _entryAudioIds(e).isNotEmpty)
        .toList();
    if (audioEntries.isEmpty) {
      toast(context, 'Nhóm này không có mục nào còn âm thanh');
      return;
    }
    final picked = <String>{for (final e in audioEntries) e.id};
    final title = folderKey.isEmpty ? 'Chưa có thư mục' : folderKey;
    final deleted = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheet) {
          final selectedEntries = audioEntries
              .where((e) => picked.contains(e.id))
              .toList();
          final stats = _statsForEntries(selectedEntries);
          final allPicked = picked.length == audioEntries.length;
          return SafeArea(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          'Âm thanh trong "$title"',
                          style: Theme.of(ctx).textTheme.titleMedium,
                        ),
                      ),
                      TextButton(
                        onPressed: () => setSheet(() {
                          if (allPicked) {
                            picked.clear();
                          } else {
                            picked.addAll(audioEntries.map((e) => e.id));
                          }
                        }),
                        child: Text(allPicked ? 'Bỏ chọn' : 'Chọn tất cả'),
                      ),
                    ],
                  ),
                  Flexible(
                    child: ConstrainedBox(
                      constraints: BoxConstraints(
                        maxHeight: MediaQuery.of(ctx).size.height * 0.55,
                      ),
                      child: ListView.builder(
                        shrinkWrap: true,
                        itemCount: audioEntries.length,
                        itemBuilder: (_, i) {
                          final e = audioEntries[i];
                          final ids = _entryAudioIds(e);
                          final bytes = ids.fold<int>(
                            0,
                            (s, id) => s + (_audio[id] ?? 0),
                          );
                          final active = ids.any(
                            (id) => ActiveWork.find(id) != null,
                          );
                          return CheckboxListTile(
                            value: picked.contains(e.id),
                            onChanged: (v) => setSheet(() {
                              if (v == true) {
                                picked.add(e.id);
                              } else {
                                picked.remove(e.id);
                              }
                            }),
                            title: Text(
                              e.title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            subtitle: Text(
                              '${_size(bytes)}'
                              '${ids.length > 1 ? ' (${ids.length} bản)' : ''}'
                              '${active ? ' · Đang làm phụ đề' : ''}',
                            ),
                          );
                        },
                      ),
                    ),
                  ),
                  const SizedBox(height: 8),
                  FilledButton.icon(
                    onPressed: stats.audioIds.isEmpty
                        ? null
                        : () => Navigator.pop(ctx, true),
                    icon: const Icon(Icons.delete_outline),
                    label: Text(
                      stats.audioIds.isEmpty
                          ? 'Chọn mục để xoá âm thanh'
                          : 'Xoá âm thanh đã chọn (${stats.withAudio} mục · ${_size(stats.bytes)})',
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
    if (deleted != true || !mounted) return;
    final selectedEntries = audioEntries
        .where((e) => picked.contains(e.id))
        .toList();
    final stats = _statsForEntries(selectedEntries);
    await _confirmAndDeleteAudioScope(
      scopeTitle: '${_scopeLabel(folderKey)} (đã chọn ${stats.withAudio} mục)',
      audioIds: stats.audioIds,
      itemCount: stats.withAudio,
      bytesOverride: stats.bytes,
    );
  }

  Future<void> _retranslateSaved(SubsInfo info) async {
    final loaded = await SubtitleStore.load(info.id);
    if (loaded == null || !mounted) return;
    if (loaded.cues.isEmpty) {
      toast(context, 'Chưa có câu gốc để dịch lại');
      return;
    }
    var current = loaded;
    await showSubtitleRevision(
      context,
      videoId: current.id,
      language: current.language,
      all: true,
      title: _name(info),
      filmContext: current.filmContext,
      currentCues: () =>
          List.of(ActiveWork.find(current.id)?.session.cues ?? current.cues),
      onContextChanged: (text) async {
        final latest = await SubtitleStore.load(current.id) ?? current;
        current = latest.withContext(text);
        await SubtitleStore.save(current);
        ActiveWork.find(current.id)?.session.editContext(text);
      },
      onMetadataChanged: (meta) async {
        current =
            await saveAiMetadata(current.id, meta, fallback: current) ??
            current;
      },
      onApply: (next) async {
        final latest = await SubtitleStore.load(current.id) ?? current;
        current = latest.withCues(next);
        await SubtitleStore.save(current);
        ActiveWork.find(current.id)?.session.applyCues(next);
      },
    );
    if (mounted) await _reload(includeVideos: false);
  }

  Future<void> _relistenMany(List<SubsInfo> targets) async {
    final eligible = [
      for (final s in targets)
        if (_audio.containsKey(s.id) && !s.imported) s,
    ];
    if (eligible.isEmpty) {
      toast(context, 'Chưa có âm thanh lưu sẵn để nghe lại');
      return;
    }
    if (eligible.length == 1) {
      await _relistenSaved(eligible.single);
      if (mounted) setState(() => _picked.remove(eligible.single.id));
      return;
    }
    final totalBytes = eligible.fold<int>(
      0,
      (sum, s) => sum + (_audio[s.id] ?? 0),
    );
    if (!await confirmMany(
      context,
      'Nghe & dịch lại ${eligible.length} phim từ âm thanh đã lưu?',
      'Giữ nguyên ${_size(totalBytes)} âm thanh đã lưu trên máy, nhận dạng lại '
          'từ đầu và dịch mới trong nền (không tải lại âm thanh từ web).',
    )) {
      return;
    }
    var kept = 0;
    for (final info in eligible) {
      await ActiveWork.stop(ActiveWork.find(info.id)?.session);
      if (!mounted) return;
      if (!await _relistenOne(info)) kept++;
    }
    if (mounted) {
      setState(_clearSelection);
      if (kept > 0) {
        toast(context, '$kept phim chưa nghe lại được, giữ nguyên phụ đề cũ');
      }
      await _reload(includeVideos: false);
    }
  }

  /// Hears one film again from its kept audio. When the work cannot begin
  /// the old lines come back at once. True when it began.
  Future<bool> _relistenOne(SubsInfo info) async {
    if (await SubtitleStore.startOver(info.id) == null) return false;
    SubtitleResumeResult? result;
    if (mounted) {
      result = await resumeStoredSubtitles(
        context,
        info.id,
        openSource: false,
      );
    }
    if (result == SubtitleResumeResult.started ||
        result == SubtitleResumeResult.alreadyRunning) {
      return true;
    }
    await SubtitleStore.restoreBackup(info.id);
    return false;
  }

  Future<void> _restoreOldLines(String id) async {
    await ActiveWork.stop(ActiveWork.find(id)?.session);
    final done = await SubtitleStore.restoreBackup(id);
    if (!mounted) return;
    toast(
      context,
      done ? 'Đã khôi phục phụ đề cũ' : 'Không còn bản cũ để khôi phục',
    );
    await _reload(includeVideos: false);
  }

  Future<void> _openQuickRedoSheet(
    List<SubsInfo> targets, {
    List<Bookmark> saved = const [],
  }) async {
    final retranslateTargets = [
      for (final s in targets)
        if (s.lines > 0) s,
    ];
    final relistenTargets = [
      for (final s in targets)
        if (_audio.containsKey(s.id) && !s.imported) s,
    ];
    final openUrls = <String>{
      for (final b in saved)
        if (canOpenPage(b.url)) b.url,
      for (final s in targets)
        if (canOpenPage(s.page)) s.page,
    }.toList();
    if (retranslateTargets.isEmpty &&
        relistenTargets.isEmpty &&
        openUrls.isEmpty &&
        !(targets.length == 1 &&
            await SubtitleStore.backupOf(targets.single.id) != null)) {
      if (mounted) toast(context, 'Không có mục nào phù hợp để làm lại');
      return;
    }
    final relistenBytes = relistenTargets.fold<int>(
      0,
      (sum, s) => sum + (_audio[s.id] ?? 0),
    );
    final backup = targets.length == 1
        ? await SubtitleStore.backupOf(targets.single.id)
        : null;
    if (!mounted) return;
    final countLabel = targets.isNotEmpty
        ? '${targets.length} phụ đề'
        : '${saved.length} trang';
    final choice = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (ctx) => SafeArea(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
                title: Text(
                  'Làm lại nhanh ($countLabel)',
                  style: Theme.of(ctx).textTheme.titleMedium,
                ),
                subtitle: const Text(
                  'Chọn cách làm lại cho các mục đã chọn',
                ),
              ),
              ListTile(
                leading: const Icon(Icons.auto_awesome),
                enabled: retranslateTargets.isNotEmpty,
                title: const Text('AI làm lại tiêu đề & tag'),
                subtitle: Text(
                  retranslateTargets.isEmpty
                      ? 'Chưa có câu gốc để phân tích tiêu đề & tag'
                      : '${retranslateTargets.length} bộ · giữ nguyên phụ đề, AI tạo lại tiêu đề, tag & tóm tắt',
                ),
                onTap: retranslateTargets.isEmpty
                    ? null
                    : () => Navigator.pop(ctx, 'retitle'),
              ),
              ListTile(
                leading: const Icon(Icons.translate),
                enabled: retranslateTargets.isNotEmpty,
                title: const Text('Dịch lại bằng AI (giữ câu gốc)'),
                subtitle: Text(
                  retranslateTargets.isEmpty
                      ? 'Chưa có câu gốc để dịch lại'
                      : '${retranslateTargets.length} bộ · giữ lời thoại & âm thanh, tự tóm tắt nếu thiếu',
                ),
                onTap: retranslateTargets.isEmpty
                    ? null
                    : () => Navigator.pop(ctx, 'retranslate'),
              ),
              ListTile(
                leading: const Icon(Icons.graphic_eq),
                enabled: relistenTargets.isNotEmpty,
                title: const Text('Nghe & dịch lại từ âm thanh đã giữ'),
                subtitle: Text(
                  relistenTargets.isEmpty
                      ? 'Chưa có âm thanh giữ sẵn trên máy'
                      : '${relistenTargets.length} bộ · ${_size(relistenBytes)} · chạy nền',
                ),
                onTap: relistenTargets.isEmpty
                    ? null
                    : () => Navigator.pop(ctx, 'relisten'),
              ),
              ListTile(
                leading: const Icon(Icons.refresh),
                enabled: openUrls.isNotEmpty,
                title: const Text('Mở trang làm lại từ đầu'),
                subtitle: Text(
                  openUrls.isEmpty
                      ? 'Không có liên kết trang web nguồn'
                      : 'Mở lại ${openUrls.length} trang web nguồn để làm mới',
                ),
                onTap: openUrls.isEmpty
                    ? null
                    : () => Navigator.pop(ctx, 'fresh'),
              ),
              if (backup != null)
                ListTile(
                  leading: const Icon(Icons.restore),
                  title: const Text('Khôi phục phụ đề cũ'),
                  subtitle: Text(
                    '${backup.cues.length} câu trước lần làm lại gần nhất',
                  ),
                  onTap: () => Navigator.pop(ctx, 'restore'),
                ),
              const SizedBox(height: 8),
            ],
          ),
        ),
      ),
    );
    if (choice == null || !mounted) return;
    switch (choice) {
      case 'retitle':
        await _retitleWithAi(retranslateTargets);
        if (mounted && targets.length > 1) setState(_clearSelection);
      case 'retranslate':
        if (retranslateTargets.length == 1) {
          await _retranslateSaved(retranslateTargets.single);
        } else {
          await _retranslateMany(retranslateTargets);
          if (mounted) setState(_clearSelection);
        }
      case 'relisten':
        await _relistenMany(relistenTargets);
      case 'restore':
        await _restoreOldLines(targets.single.id);
      case 'fresh':
        if (targets.length == 1 && canOpenPage(targets.single.page)) {
          if (await restartSubtitles(
            context,
            targets.single,
            lines: targets.single.lines,
          )) {
            await _reload();
          }
        } else if (openUrls.isNotEmpty) {
          final resetTargets = [
            for (final s in targets)
              if (canOpenPage(s.page)) s,
          ];
          if (resetTargets.isNotEmpty) {
            final ok = await confirmMany(
              context,
              'Làm lại từ đầu ${resetTargets.length} phim?',
              'Mở trang của các phim đã chọn để làm lại từ đầu. Phụ đề cũ được cất riêng, có thể khôi phục.',
              action: 'Làm lại',
            );
            if (ok != true || !mounted) return;
            for (final s in resetTargets) {
              await ActiveWork.stop(ActiveWork.find(s.id)?.session);
              await SubtitleStore.startOver(s.id, fromPage: true);
              ActiveWork.forgetStopped(s.id);
            }
          }
          requestOpenPages(openUrls);
          setState(_clearSelection);
          await _reload(includeVideos: false);
        }
    }
  }

  Future<bool> _relistenSaved(
    SubsInfo info, {
    BuildContext? dialogContext,
  }) async {
    final uiContext = dialogContext ?? context;
    if (!await confirmMany(
      uiContext,
      'Nhận dạng lại từ âm thanh đã lưu?',
      'Giữ nguyên ${_size(_audio[info.id] ?? 0)} âm thanh đã lưu của "${_name(info)}" '
          'và nghe nhận dạng lại từ đầu, không tải lại âm thanh từ web. '
          'Phụ đề cũ được cất riêng, có thể khôi phục.',
    )) {
      return false;
    }
    await ActiveWork.stop(ActiveWork.find(info.id)?.session);
    final started = await _relistenOne(info);
    if (!mounted) return started;
    if (!started) toast(context, 'Chưa nghe lại được, giữ nguyên phụ đề cũ');
    await _reload(includeVideos: false);
    return started;
  }

  Future<void> _webAction(SubsInfo s, String action) async {
    switch (action) {
      case 'view':
        await _view(s);
      case 'pc':
        await sendToPc(context, [s], chooseMode: true);
      case 'pcfile':
        await exportJobsFile(context, [s], chooseMode: true);
      case 'resume':
        _resume(s);
      case 'delete':
        if (!await confirmMany(
          context,
          'Xoá phụ đề?',
          'Xoá phụ đề và âm thanh đã giữ của "${_name(s)}". Trang đã lưu không bị ảnh hưởng.',
        )) {
          return;
        }
        await _deleteSubtitlesAndAudio([s.id]);
        await _reload();
    }
  }

  Future<void> _retitleWithAi(
    List<SubsInfo> chosen, {
    bool tagsOnly = false,
    bool createTags = false,
  }) async {
    final candidates = [
      for (final s in chosen)
        if (createTags || tagsOnly || s.lines > 0) s,
    ];
    if (candidates.isEmpty) {
      toast(
        context,
        'Các mục đã chọn chưa có câu gốc để làm lại tiêu đề & tag',
      );
      return;
    }
    final choice = await askRetitle(
      context,
      count: candidates.length,
      tagsOnly: tagsOnly,
      createTags: createTags,
      hasUserTitle: candidates.any((s) => s.userTitled),
    );
    if (choice == null || !mounted) return;
    final films = [
      for (final s in candidates)
        if (choice.tagsOnly || s.lines > 0) s,
    ];
    if (films.isEmpty) {
      toast(context, 'Chưa có câu gốc để làm lại tiêu đề và tóm tắt');
      return;
    }
    if (!BatchRetranslate.canMakeMetadata(tagsOnly: choice.tagsOnly)) {
      toast(
        context,
        'Chưa có nguồn hoặc key AI cho tác vụ này. Mở Phân công AI trong Cách dịch.',
      );
      return;
    }
    final added = BatchRetranslate.enqueueRetitle(
      [for (final s in films) s.id],
      replaceTags: choice.replaceTags,
      tagsOnly: choice.tagsOnly,
      overwriteUserTitle: choice.overwriteUserTitle,
      titles: {for (final s in films) s.id: _name(s)},
      onFilmDone: (id, error) {
        if (!mounted) return;
        if (error != null) {
          final name = films.where((s) => s.id == id).map(_name).firstOrNull;
          toast(context, 'Chưa làm lại "${name ?? id}": $error');
        } else {
          unawaited(_reload(includeVideos: false));
        }
      },
    );
    toast(
      context,
      added == 0
          ? 'Các phim này đã đang trong hàng chờ xử lý'
          : 'Đã xếp $added phim để AI làm lại '
                '${choice.tagsOnly ? 'tag và thể loại' : 'tiêu đề, tag và thể loại'}. '
                'Xem ở Đang xử lý.',
    );
  }

  Future<void> _retranslateMany(List<SubsInfo> chosen) async {
    final films = [
      for (final s in chosen)
        if (s.lines > 0) s,
    ];
    if (films.isEmpty) {
      toast(context, 'Các mục đã chọn chưa có câu gốc để dịch lại');
      return;
    }
    if (!appSettings.hasAiWorkKeys(AiWork.revision)) {
      toast(
        context,
        'Chọn OpenRouter hoặc Vercel và nhập key trong Cài đặt dịch để dịch lại',
      );
      return;
    }
    var noSummary = 0;
    for (final s in films) {
      final saved = await SubtitleStore.load(s.id);
      if (saved != null && saved.filmContext.trim().isEmpty) noSummary++;
    }
    if (!mounted) return;
    var resummarize = false;
    var requireSummary = false;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialog) => AlertDialog(
          title: Text('Dịch lại ${films.length} phim?'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Giữ câu gốc đã nhận dạng và âm thanh, dịch lại toàn bộ bằng '
                '${Translator.label}. Làm lần lượt từng phim, chạy nền; xong '
                'phim nào thì tự thay phụ đề phim đó (vẫn hoàn tác được trong '
                '"Dịch lại" của từng phim).'
                '${noSummary > 0 ? '\n\n$noSummary phim chưa có tóm tắt: sẽ tóm tắt trước (thể loại · nội dung · xưng hô) từ câu gốc rồi mới dịch.' : ''}',
              ),
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                value: resummarize,
                onChanged: (v) => setDialog(() => resummarize = v ?? false),
                title: const Text('Tóm tắt lại cả phim đã có tóm tắt'),
              ),
              if (noSummary > 0 || resummarize)
                CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  value: requireSummary,
                  onChanged: (v) =>
                      setDialog(() => requireSummary = v ?? false),
                  title: const Text('Bắt buộc phải tóm tắt xong mới dịch'),
                ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Huỷ'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Dịch lại'),
            ),
          ],
        ),
      ),
    );
    if (ok != true || !mounted) return;
    if ((noSummary > 0 || resummarize) && !BatchRetranslate.canSummarize) {
      if (requireSummary) {
        toast(
          context,
          'Chưa có nguồn/API key tóm tắt. Chọn nguồn tóm tắt trong Cài đặt dịch',
        );
        return;
      }
      // Ngoại lệ E7: cho phép dịch tiếp kèm cảnh báo nhẹ nếu chưa cấu hình AI tóm tắt.
      toast(
        context,
        'Chưa chọn nguồn tóm tắt: tiếp tục dịch lại không kèm tóm tắt AI',
        important: true,
      );
    }
    final added = BatchRetranslate.enqueue(
      [for (final s in films) s.id],
      resummarize: resummarize,
      requireSummary: requireSummary,
      titles: {for (final s in films) s.id: _name(s)},
      onFilmDone: (id, error) {
        if (error == null || !mounted) return;
        final name = films.where((s) => s.id == id).map(_name).firstOrNull;
        toast(context, 'Chưa dịch lại "${name ?? id}": $error');
      },
    );
    setState(_clearSelection);
    toast(
      context,
      added == 0
          ? 'Các phim này đã đang chờ dịch lại'
          : 'Đã xếp $added phim để dịch lại, chạy nền lần lượt',
    );
  }

  Future<void> _runQuickCleanup(
    List<SubsInfo> scope, {
    String scopeTitle = 'Kho phụ đề',
  }) async {
    final plan = SubtitleCleanupPlan.build(scope, audioBytes: _audio);
    if (!plan.hasWork) {
      toast(context, 'Không có phụ đề trùng hay 0 dòng trong $scopeTitle');
      return;
    }
    var deleteEmpty = plan.emptyCount > 0;
    var deleteDuplicates = plan.duplicateCount > 0;
    // Ngoại lệ E10: mặc định bật xoá âm thanh đi kèm bản trùng/rỗng để giải phóng dung lượng.
    var deleteAudio = true;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialog) {
          final audioIds = plan.orphanAudioIds(
            includeEmpty: deleteEmpty,
            includeDuplicates: deleteDuplicates,
          );
          final audioBytes = plan.orphanAudioBytes(
            includeEmpty: deleteEmpty,
            includeDuplicates: deleteDuplicates,
          );
          final totalDelete =
              (deleteEmpty ? plan.emptyCount : 0) +
              (deleteDuplicates ? plan.duplicateCount : 0);
          return AlertDialog(
            title: Text('Dọn nhanh · $scopeTitle'),
            content: SizedBox(
              width: 380,
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Mục đang làm phụ đề trong hàng chờ sẽ được giữ nguyên.',
                      style: Theme.of(ctx).textTheme.bodySmall,
                    ),
                    const SizedBox(height: 8),
                    if (plan.emptyCount > 0)
                      CheckboxListTile(
                        contentPadding: EdgeInsets.zero,
                        value: deleteEmpty,
                        onChanged: (v) =>
                            setDialog(() => deleteEmpty = v ?? false),
                        title: Text(
                          'Xoá phụ đề rỗng 0 dòng (${plan.emptyCount} bản)',
                        ),
                      ),
                    if (plan.duplicateCount > 0)
                      CheckboxListTile(
                        contentPadding: EdgeInsets.zero,
                        value: deleteDuplicates,
                        onChanged: (v) =>
                            setDialog(() => deleteDuplicates = v ?? false),
                        title: Text(
                          'Xoá phụ đề trùng (${plan.duplicateCount} bản thừa)',
                        ),
                        subtitle: Text(
                          'Giữ lại ${plan.keptCount} bản tốt nhất (nhiều câu dịch · đủ phim · nhiều dòng · mới nhất)',
                        ),
                      ),
                    if (audioIds.isNotEmpty)
                      CheckboxListTile(
                        contentPadding: EdgeInsets.zero,
                        value: deleteAudio,
                        onChanged: (v) =>
                            setDialog(() => deleteAudio = v ?? false),
                        title: Text(
                          'Xoá kèm âm thanh mồ côi (${audioIds.length} mục · ${_size(audioBytes)})',
                        ),
                      ),
                    if (plan.duplicateGroups.isNotEmpty &&
                        deleteDuplicates) ...[
                      const Divider(),
                      Text(
                        'Bản giữ lại:',
                        style: Theme.of(ctx).textTheme.labelMedium,
                      ),
                      const SizedBox(height: 4),
                      for (final g in plan.duplicateGroups.take(5))
                        Text(
                          '• ${_name(g.kept)}: giữ ${g.kept.lines} dòng '
                          '(${g.kept.lines - g.kept.untranslated} đã dịch), '
                          'xoá ${g.extras.length} bản',
                          style: Theme.of(ctx).textTheme.bodySmall,
                        ),
                      if (plan.duplicateGroups.length > 5)
                        Text(
                          '…và ${plan.duplicateGroups.length - 5} nhóm khác',
                          style: Theme.of(ctx).textTheme.bodySmall,
                        ),
                    ],
                  ],
                ),
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('Huỷ'),
              ),
              FilledButton(
                onPressed: totalDelete == 0
                    ? null
                    : () => Navigator.pop(ctx, true),
                child: Text('Dọn $totalDelete bản'),
              ),
            ],
          );
        },
      ),
    );
    if (ok != true || !mounted) return;
    final res = await executeSubtitleCleanup(
      plan,
      deleteEmpty: deleteEmpty,
      deleteDuplicates: deleteDuplicates,
      deleteOrphanAudio: deleteAudio,
      deleteAudio:
          widget.source.deleteAudio ??
          RetainedAudioStore.instance.deleteConfirmed,
    );
    if (!mounted) return;
    await _reload(includeVideos: false);
    if (!mounted) return;
    toast(
      context,
      'Đã dọn ${res.deletedSubs} bản phụ đề'
      '${res.deletedAudio > 0 ? ' và ${res.deletedAudio} âm thanh (${_size(res.deletedBytes)})' : ''}',
    );
  }

  Future<void> _pickDeleteEntrySubs(SavedLibraryEntry e) async {
    final plan = SubtitleCleanupPlan.build(e.subtitles, audioBytes: _audio);
    final autoTargets = {
      for (final s in plan.emptySubs) s.id,
      for (final s in plan.duplicateExtras) s.id,
    };
    final picked = Set<String>.from(autoTargets);
    final go = await showModalBottomSheet<bool>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheet) => SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        'Chọn bộ phụ đề để xoá (${e.subtitles.length})',
                        style: Theme.of(ctx).textTheme.titleMedium,
                      ),
                    ),
                    TextButton(
                      onPressed: () => setSheet(() {
                        picked
                          ..clear()
                          ..addAll([
                            for (final s in e.subtitles)
                              if (ActiveWork.find(s.id) == null) s.id,
                          ]);
                      }),
                      child: const Text('Chọn tất cả'),
                    ),
                    if (autoTargets.isNotEmpty)
                      TextButton(
                        onPressed: () => setSheet(() {
                          picked
                            ..clear()
                            ..addAll(autoTargets);
                        }),
                        child: const Text('Chọn bản thừa'),
                      ),
                  ],
                ),
                Padding(
                  padding: const EdgeInsets.only(bottom: 4),
                  child: Text(
                    'Xoá phụ đề và âm thanh đã giữ của các bộ đã chọn. Trang đã lưu không bị ảnh hưởng.',
                    style: Theme.of(ctx).textTheme.bodySmall,
                  ),
                ),
                Flexible(
                  child: ConstrainedBox(
                    constraints: BoxConstraints(
                      maxHeight: MediaQuery.sizeOf(ctx).height * 0.55,
                    ),
                    child: ListView.builder(
                      shrinkWrap: true,
                      itemCount: e.subtitles.length,
                      itemBuilder: (_, i) {
                        final s = e.subtitles[i];
                        final running = ActiveWork.find(s.id) != null;
                        final translated = s.lines - s.untranslated;
                        return CheckboxListTile(
                          value: !running && picked.contains(s.id),
                          enabled: !running,
                          onChanged: running
                              ? null
                              : (v) => setSheet(() {
                                  if (v == true) {
                                    picked.add(s.id);
                                  } else {
                                    picked.remove(s.id);
                                  }
                                }),
                          title: Text(
                            _name(s),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          subtitle: Text(
                            '${s.lines} dòng · $translated đã dịch · '
                            '${_date(s.updated)}'
                            '${running ? ' · Đang làm' : ''}',
                          ),
                        );
                      },
                    ),
                  ),
                ),
                const SizedBox(height: 8),
                FilledButton.icon(
                  onPressed: picked.isEmpty
                      ? null
                      : () => Navigator.pop(ctx, true),
                  icon: const Icon(Icons.delete_outline),
                  label: Text(
                    picked.isEmpty
                        ? 'Chọn ít nhất 1 bộ'
                        : 'Xoá ${picked.length} bộ đã chọn',
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    if (go != true || picked.isEmpty || !mounted) return;
    await _deleteSubtitlesAndAudio(
      picked.where((id) => ActiveWork.find(id) == null),
    );
    if (mounted) await _reload(includeVideos: false);
  }

  // ---- several at once ----

  List<SubsInfo> get _pickedEntries => _entries
      .where((e) => _picked.contains(e.id))
      .expand((e) => e.subtitles)
      .toList();

  List<Bookmark> get _pickedBookmarks => [
    for (final e in _entries)
      if (_picked.contains(e.id)) ?e.bookmark,
  ];

  void _toggle(String id) => setState(() {
    if (!_picked.remove(id)) _picked.add(id);
  });

  void _selectAllVisible() => setState(() {
    if (_searchDebounce?.isActive ?? false) {
      _searchDebounce?.cancel();
      _query = _search.text;
      _recomputeVisibleEntries();
    }
    _showSuggestions = false;
    _picked
      ..clear()
      ..addAll(_visibleEntries.map((e) => e.id));
  });

  Future<void> _manyAction(String action) async {
    final chosen = _pickedEntries;
    final saved = _pickedBookmarks;
    if (chosen.isEmpty && saved.isEmpty) return;
    switch (action) {
      case 'pc':
        final films = [
          for (final s in chosen)
            if (_canSend(s)) s,
        ];
        if (films.isEmpty) {
          toast(context, 'Chỉ gửi được phim trên web hoặc Cloud');
          return;
        }
        if (!await sendToPc(context, films, chooseMode: true)) return;
      case 'pcfile':
        final films = [
          for (final s in chosen)
            if (_canSend(s)) s,
        ];
        if (films.isEmpty) {
          toast(context, 'Chỉ gửi được phim trên web hoặc Cloud');
          return;
        }
        if (!await exportJobsFile(context, films, chooseMode: true)) return;
      case 'retitle':
        await _retitleWithAi(chosen);
        if (mounted) setState(_clearSelection);
        return;
      case 'retranslate':
        await _retranslateMany(chosen);
        return;
      case 'cleanup':
        await _runQuickCleanup(chosen, scopeTitle: 'Các mục đã chọn');
        setState(_clearSelection);
        return;
      case 'retag':
        await _retitleWithAi(chosen, tagsOnly: true);
      case 'createTags':
        await _retitleWithAi(chosen, createTags: true);
      case 'tags':
        await _editBatchTags(chosen, saved);
        return;
      case 'rating':
        await _editBatchRating(chosen, saved);
        return;
      case 'resume':
        final eligible = chosen
            .where((s) => s.canResume && ActiveWork.find(s.id) == null)
            .toList();
        if (eligible.isEmpty) {
          toast(context, 'Các phụ đề đã chọn không còn gì để làm tiếp');
          return;
        }
        await resumeManySubtitles(context, [
          for (final s in eligible) (id: s.id, page: s.page),
        ]);
      case 'stop':
        final running = [
          for (final s in chosen) ?ActiveWork.find(s.id)?.session,
        ];
        if (running.isEmpty) {
          toast(context, 'Không có phụ đề nào đang làm trong số đã chọn');
          return;
        }
        await Future.wait([for (final s in running) ActiveWork.stop(s)]);
        if (mounted) toast(context, 'Đã dừng ${running.length} phụ đề');
      case 'prefer':
        final running = [
          for (final s in chosen) ?ActiveWork.find(s.id)?.session,
        ];
        if (running.isEmpty) {
          toast(context, 'Ưu tiên dành cho phim đang làm');
          return;
        }
        // Picked together: these go first, the others give way.
        final on = !running.every((s) => s.preferred);
        for (final s in running) {
          s.preferred = on;
        }
        if (mounted) {
          toast(
            context,
            on
                ? 'Ưu tiên ${running.length} phim đã chọn'
                : 'Bỏ ưu tiên ${running.length} phim',
          );
        }
      case 'open':
        requestOpenPages(
          _entries
              .where((e) => _picked.contains(e.id) && canOpenPage(e.page))
              .map((e) => e.page)
              .toList(),
        );
      case 'folder':
        final folder = await pickFolder(context);
        if (folder == null) return;
        final subIds = [for (final s in chosen) s.id];
        final urls = [for (final b in saved) b.url];
        await Bookmarks.moveSubtitles(subIds, folder);
        await Bookmarks.moveMany(urls, folder);
        if (!mounted) return;
        _clearSelection();
        _applyFolderLocal(subIds, urls, folder);
        return;
      case 'audio':
        final withAudio = _entries
            .where((e) => _picked.contains(e.id))
            .expand(_entryAudioIds)
            .toSet()
            .toList();
        final itemCount = _entries
            .where(
              (e) => _picked.contains(e.id) && _entryAudioIds(e).isNotEmpty,
            )
            .length;
        if (!await _confirmAndDeleteAudioScope(
          scopeTitle: 'Các mục đã chọn',
          audioIds: withAudio,
          itemCount: itemCount,
        )) {
          return;
        }
      case 'delete':
        if (!await confirmMany(
          context,
          'Xoá ${chosen.length} phụ đề?',
          'Xoá phụ đề và âm thanh đã giữ của ${chosen.length} phim đã chọn. '
              'Phim đang làm sẽ dừng trước. Trang đã lưu không bị ảnh hưởng.',
        )) {
          return;
        }
        await _deleteSubtitlesAndAudio([for (final s in chosen) s.id]);
      case 'delete_cloud':
        final pages = {
          for (final b in saved)
            if (isCloudPage(b.url)) b.url,
          for (final s in chosen)
            if (isCloudPage(s.page)) s.page,
        }.toList();
        if (pages.isEmpty) return;
        final cloudSubIds = [
          for (final s in chosen)
            if (isCloudPage(s.page)) s.id,
        ];
        final cloudAudioIds = [
          for (final e in _entries)
            if (_picked.contains(e.id) && isCloudPage(e.page))
              ..._entryAudioIds(e),
        ];
        await _deleteCloudPages(
          pages,
          subIds: cloudSubIds,
          audioIds: cloudAudioIds,
          clearPickedOnSuccess: true,
        );
        return;
      case 'remove':
        final removable = [
          for (final b in saved)
            if (!isCloudPage(b.url) &&
                _entries
                    .where((e) => e.bookmark?.url == b.url)
                    .every((e) => e.subtitles.isEmpty))
              b,
        ];
        if (removable.isEmpty) return;
        if (!await confirmMany(
          context,
          'Bỏ lưu ${removable.length} trang?',
          'Các bộ phụ đề của trang vẫn được giữ trong danh sách.',
        )) {
          return;
        }
        for (final b in removable) {
          final entry = _entries.firstWhere((e) => e.bookmark?.url == b.url);
          await Bookmarks.moveSubtitles(
            entry.subtitles.map((s) => s.id),
            entry.folder,
          );
          await Bookmarks.remove(b.url);
        }
    }
    if (!mounted) return;
    setState(_clearSelection);
    await _reload();
  }

  Future<void> _folderAction(
    String folder,
    String action, {
    List<SavedLibraryEntry>? scopeEntries,
  }) async {
    if (action == 'rename') {
      final name = await askText(context, 'Đổi tên thư mục', initial: folder);
      if (name == null || name.isEmpty || name == folder) return;
      final renamed = await Bookmarks.renameFolder(folder, name);
      if (renamed && _expanded.remove(folder)) _expanded.add(name.trim());
      if (!renamed && mounted) {
        toast(context, 'Tên thư mục trống hoặc đã có');
      }
    } else if (action == 'delete') {
      if (!await confirmMany(
        context,
        'Xoá thư mục "$folder"?',
        'Phụ đề và trang trong thư mục được đưa ra ngoài, không bị xoá.',
      )) {
        return;
      }
      await Bookmarks.deleteFolder(folder);
      _expanded.remove(folder);
    } else if (action == 'pick') {
      setState(() {
        final targets =
            scopeEntries ?? _visibleEntries.where((e) => e.folder == folder);
        _picked.addAll(targets.map((e) => e.id));
      });
      return;
    } else if (action == 'inspect_audio') {
      final targets =
          scopeEntries ??
          _visibleEntries.where((e) => e.folder == folder).toList();
      await _inspectGroupAudio(folder, targets);
      return;
    } else if (action == 'delete_audio') {
      final targets =
          scopeEntries ??
          _visibleEntries.where((e) => e.folder == folder).toList();
      final stats = _statsForEntries(targets);
      await _confirmAndDeleteAudioScope(
        scopeTitle: _scopeLabel(folder),
        audioIds: stats.audioIds,
        itemCount: stats.withAudio,
        bytesOverride: stats.bytes,
      );
      return;
    }
    await _reload();
  }

  Widget _bookmarkPicture(Bookmark b, {String? fallbackKey}) => StoredPicture(
    pictureKey: b.url,
    fallbackKey: fallbackKey,
    directory: _thumbs,
    width: double.infinity,
    height: double.infinity,
    cacheWidth: 640,
    placeholder: const ColoredBox(
      color: Color(0x22FFC107),
      child: Icon(Icons.star_outline),
    ),
  );

  String _shortLink(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null || uri.host.isEmpty) return url;
    final path = uri.path.isEmpty || uri.path == '/' ? '' : uri.path;
    return '${uri.host}$path';
  }

  Future<void> _applyCardMetadata({
    SavedLibraryEntry? entry,
    SubsInfo? sub,
    String? title,
    String? folder,
    List<String>? tags,
    int? rating,
  }) async {
    final b = entry?.bookmark;
    final subs = entry?.subtitles ?? [?sub];
    final cleanTitle = title?.trim();
    if (cleanTitle != null && cleanTitle.isNotEmpty) {
      if (b != null) {
        await Bookmarks.rename(b.url, cleanTitle, userTitled: true);
      }
      for (final s in subs) {
        final latest = await SubtitleStore.load(s.id);
        if (latest != null) {
          await SubtitleStore.save(
            latest.withTitle(cleanTitle, userTitled: true),
          );
        }
      }
    }
    if (folder != null) {
      final subIds = subs.map((s) => s.id).toList();
      if (b != null) await Bookmarks.move(b.url, folder);
      await Bookmarks.moveSubtitles(subIds, folder);
    }
    if (tags != null) {
      final normalized = normalizeFilmTags(tags);
      final shownTags = entry?.tags ?? sub?.tags ?? const <String>[];
      for (final s in subs) {
        final latest = await SubtitleStore.load(s.id);
        if (latest != null) {
          await SubtitleStore.save(
            latest.withTags(normalized, shownTags: shownTags),
          );
        }
        ActiveWork.find(
          s.id,
        )?.session.editTags(normalized, shownTags: shownTags);
      }
      if (b != null) {
        await Bookmarks.update(b.url, tags: normalized, shownTags: shownTags);
      }
    }
    if (rating != null) {
      final normalizedRating = normalizeFilmRating(rating);
      for (final s in subs) {
        final latest = await SubtitleStore.load(s.id);
        if (latest != null) {
          await SubtitleStore.save(latest.withRating(normalizedRating));
        }
      }
      if (b != null) {
        await Bookmarks.update(b.url, rating: normalizedRating);
      }
    }
    if (mounted) await _reload(includeVideos: false);
  }

  Future<void> _editRatingFor({
    SavedLibraryEntry? entry,
    SubsInfo? sub,
    required int currentRating,
  }) async {
    final title = entry?.title ?? (sub != null ? _name(sub) : '');
    final picked = await pickFilmRating(
      context,
      title: title,
      initialRating: currentRating,
    );
    if (picked == null || !mounted) return;
    await _applyCardMetadata(entry: entry, sub: sub, rating: picked);
  }

  Future<void> _editBatchRating(
    List<SubsInfo> chosen,
    List<Bookmark> saved,
  ) async {
    final picked = await pickFilmRating(
      context,
      title: 'Chấm điểm ${_picked.length} mục đã chọn',
      initialRating: 0,
    );
    if (picked == null || !mounted) return;
    final clean = normalizeFilmRating(picked);
    for (final s in chosen) {
      final latest = await SubtitleStore.load(s.id);
      if (latest == null) continue;
      await SubtitleStore.save(latest.withRating(clean));
    }
    if (saved.isNotEmpty) {
      await Bookmarks.updateRatingMany(saved.map((b) => b.url), clean);
    }
    if (mounted) {
      setState(_clearSelection);
      await _reload(includeVideos: false);
    }
  }

  Future<void> _quickEditInfo({
    SavedLibraryEntry? entry,
    SubsInfo? sub,
    required String currentTitle,
    required String currentFolder,
    required List<String> currentTags,
    required int currentRating,
  }) async {
    final folders = await Bookmarks.folders();
    if (!mounted) return;
    final res =
        await showDialog<
          ({String title, String folder, List<String> tags, int rating})
        >(
          context: context,
          builder: (_) => QuickInfoDialog(
            initialTitle: currentTitle,
            initialFolder: folders.contains(currentFolder) ? currentFolder : '',
            folders: folders,
            initialTags: currentTags,
            initialRating: currentRating,
            suggestions: appSettings.sharedTags(
              _tagSuggestions,
              includeGenreCatalog: false,
            ),
          ),
        );
    if (res == null || !mounted) return;
    await _applyCardMetadata(
      entry: entry,
      sub: sub,
      title: res.title.isEmpty ? null : res.title,
      folder: res.folder,
      tags: res.tags,
      rating: res.rating,
    );
  }

  Future<void> _importSrtEntry({
    SavedLibraryEntry? entry,
    SubsInfo? sub,
    String? path,
  }) async {
    if (sub != null &&
        sub.lines > 0 &&
        !await confirmMany(
          context,
          'Thay thế phụ đề hiện có?',
          'Thay ${sub.lines} dòng phụ đề hiện có của "${_name(sub)}" bằng file phụ đề mới?',
          action: 'Chọn file',
        )) {
      return;
    }
    if (!mounted) return;
    final imported = await importSubtitleFile(context, path: path);
    if (imported == null || !mounted) return;
    final rawName = imported.fileName.replaceFirst(RegExp(r'\.[^.]+$'), '');
    final existing = sub != null ? await SubtitleStore.load(sub.id) : null;
    if (!mounted) return;
    final targetId =
        sub?.id ??
        (entry != null && entry.page.isNotEmpty
            ? SubtitleStore.idForVideo(entry.page, '')
            : SubtitleStore.idForVideo(
                'srt:${DateTime.now().millisecondsSinceEpoch}',
                imported.fileName,
              ));
    final title = existing != null && existing.title.isNotEmpty
        ? existing.title
        : (entry != null && entry.title.isNotEmpty
              ? entry.title
              : (rawName.isNotEmpty ? rawName : imported.fileName));
    final next = SavedSubs.forImport(
      id: targetId,
      title: title,
      page: entry?.page ?? '',
      source: '',
      language: imported.language,
      cues: imported.cues,
      pageTitle: entry?.title ?? '',
      previous: existing,
      preserveContext: false,
    );
    await SubtitleStore.save(next);
    if (sub == null && entry != null && entry.folder.isNotEmpty) {
      await Bookmarks.moveSubtitles([targetId], entry.folder);
    }
    if (imported.picture != null) {
      await Bookmarks.saveThumb(
        Bookmarks.subtitlePictureKey(targetId),
        imported.picture!,
      );
    }
    if (imported.translateInBackground) {
      enqueueImportedSubtitleTranslation(
        targetId,
        onDone: (err) {
          if (!mounted) return;
          unawaited(_reload(includeVideos: false));
          if (err != null) toast(context, 'Dịch phụ đề bị gián đoạn: $err');
        },
      );
    } else if (imported.summarizeContextInBackground) {
      enqueueImportedSubtitleContextOnly(
        targetId,
        onDone: (err) {
          if (!mounted || err != null) return;
          unawaited(_reload(includeVideos: false));
          toast(context, 'Đã tạo xong bối cảnh cho "${next.title}"');
        },
      );
    } else {
      enqueueImportedFilmMetadata(targetId);
    }
    if (!mounted) return;
    await _reload(includeVideos: false);
    if (mounted) {
      toast(
        context,
        imported.translateInBackground
            ? 'Đã nhập ${imported.cues.length} dòng từ ${imported.fileName} — đang dịch ngầm sang tiếng Việt'
            : 'Đã nhập ${imported.cues.length} dòng từ ${imported.fileName}',
      );
    }
  }

  Future<void> _openCardActions({
    SavedLibraryEntry? entry,
    SubsInfo? sub,
  }) async {
    final subs = entry?.subtitles ?? [?sub];
    final primarySub = sub ?? (subs.isNotEmpty ? subs.first : null);
    final title = entry?.title ?? (primarySub != null ? _name(primarySub) : '');
    final page = entry?.page ?? primarySub?.page ?? '';
    final folder =
        entry?.folder ??
        (primarySub != null ? (_folderOf[primarySub.id] ?? '') : '');
    final tags = entry?.tags ?? primarySub?.tags ?? const <String>[];
    final rating = entry?.rating ?? primarySub?.rating ?? 0;
    final runningWorks = [
      for (final s in subs) ?ActiveWork.find(s.id),
    ];
    final running = runningWorks.isNotEmpty;
    final canResume =
        !running && subs.any((s) => s.canResume && ActiveWork.find(s.id) == null);
    final audioIds = entry != null
        ? _entryAudioIds(entry).toList()
        : [
            if (primarySub != null && (_audio[primarySub.id] ?? 0) > 0)
              primarySub.id,
          ];
    final audioBytes = audioIds.fold<int>(
      0,
      (sum, id) => sum + (_audio[id] ?? 0),
    );
    final b = entry?.bookmark;
    final picKey =
        b?.url ??
        (primarySub != null ? Bookmarks.subtitlePictureKey(primarySub.id) : page);
    final fallbackPicKey = b != null
        ? (primarySub != null ? Bookmarks.subtitlePictureKey(primarySub.id) : null)
        : (page.isNotEmpty ? page : null);
    var hasCustomPic = false;
    if (_thumbs != null && picKey.isNotEmpty) {
      hasCustomPic =
          File(
            '$_thumbs${Platform.pathSeparator}${Bookmarks.thumbName(picKey)}',
          ).existsSync() ||
          (fallbackPicKey != null &&
              File(
                '$_thumbs${Platform.pathSeparator}${Bookmarks.thumbName(fallbackPicKey)}',
              ).existsSync());
    }

    final statusParts = <String>[
      if (primarySub != null)
        '${primarySub.lines} câu${subs.length > 1 ? ' (${subs.length} bộ)' : ''}'
      else
        'Chưa có phụ đề',
      if (running)
        'đang làm ${(runningWorks.first.session.progressFraction.clamp(0.0, 1.0) * 100).round()}%',
      if (audioBytes > 0) 'âm thanh ${_size(audioBytes)}',
    ];

    final allPreferred =
        running && runningWorks.every((w) => w.session.preferred);
    final primaryActions = <GroupedPrimaryAction>[
      if (subs.isNotEmpty)
        GroupedPrimaryAction(
          label: 'Xem / sửa phụ đề',
          icon: Icons.subtitles_outlined,
          onTap: () => subs.length == 1
              ? _view(subs.single)
              : _chooseSubtitle(entry!, 'view'),
        ),
      if (running) ...[
        GroupedPrimaryAction(
          label: allPreferred ? 'Bỏ ưu tiên' : 'Ưu tiên',
          icon: Icons.keyboard_double_arrow_up,
          active: allPreferred,
          onTap: () {
            for (final w in runningWorks) {
              w.session.preferred = !allPreferred;
            }
            if (mounted) setState(() {});
          },
        ),
        GroupedPrimaryAction(
          label: 'Dừng',
          icon: Icons.stop_circle_outlined,
          onTap: () async {
            for (final w in runningWorks) {
              await ActiveWork.stop(w.session);
            }
            if (mounted) await _reload();
          },
        ),
      ] else if (canResume)
        GroupedPrimaryAction(
          label: 'Làm tiếp',
          icon: Icons.play_arrow,
          onTap: () {
            final resumable = subs
                .where((s) => s.canResume && ActiveWork.find(s.id) == null)
                .toList();
            if (resumable.length == 1) {
              return _resume(resumable.single);
            }
            return _chooseSubtitle(entry!, 'resume');
          },
        ),
      if (subs.isNotEmpty)
        GroupedPrimaryAction(
          label: 'Làm lại…',
          icon: Icons.replay,
          onTap: () => _openQuickRedoSheet(subs, saved: [?b]),
        ),
      if (!widget.desktop && page.startsWith('http'))
        GroupedPrimaryAction(
          label: 'Mở tab mới',
          icon: Icons.open_in_new,
          onTap: () => requestOpenPages([page]),
        ),
    ];

    final sendItems = <GroupedActionItem>[
      if (subs.any(_canSend)) ...[
        GroupedActionItem(
          label: 'Gửi sang máy tính (Wi-Fi)',
          icon: Icons.devices,
          onTap: () => subs.length == 1
              ? _webAction(subs.single, 'pc')
              : _chooseSubtitle(entry!, 'pc'),
        ),
        GroupedActionItem(
          label: 'Xuất file cho máy tính',
          icon: Icons.file_upload_outlined,
          onTap: () => subs.length == 1
              ? _webAction(subs.single, 'pcfile')
              : _chooseSubtitle(entry!, 'pcfile'),
        ),
      ],
    ];

    final cleanupItems = <GroupedActionItem>[
      if (subs.length > 1 || subs.any((s) => s.lines == 0))
        GroupedActionItem(
          label: 'Dọn bản trùng / 0 dòng',
          icon: Icons.cleaning_services_outlined,
          onTap: () => _runQuickCleanup(subs, scopeTitle: title),
        ),
      if (subs.length > 1 && entry != null)
        GroupedActionItem(
          label: 'Chọn nhiều bộ để xoá…',
          icon: Icons.checklist_rtl,
          onTap: () => _pickDeleteEntrySubs(entry),
        ),
      if (audioIds.isNotEmpty)
        GroupedActionItem(
          label: 'Xoá âm thanh đã giữ (${_size(audioBytes)})',
          icon: Icons.audiotrack_outlined,
          onTap: () => _confirmAndDeleteAudioScope(
            scopeTitle: '"$title"',
            audioIds: audioIds,
            itemCount: 1,
            bytesOverride: audioBytes,
          ),
        ),
      if (subs.isEmpty && entry != null) ...[
        if (b == null && page.startsWith('http'))
          GroupedActionItem(
            label: 'Lưu trang',
            icon: Icons.bookmark_add_outlined,
            onTap: () => _entryAction(entry, 'page:save'),
          ),
        if (b != null && !isCloudPage(page))
          GroupedActionItem(
            label: 'Bỏ lưu trang',
            icon: Icons.bookmark_remove_outlined,
            onTap: () => _entryAction(entry, 'page:remove'),
          ),
      ],
      if (isCloudPage(page))
        GroupedActionItem(
          label: 'Xoá khỏi Cloud',
          icon: Icons.cloud_off_outlined,
          destructive: true,
          onTap: () => _deleteCloudPages(
            [page],
            label: title,
            subIds: [for (final s in subs) s.id],
            audioIds: audioIds,
          ),
        ),
      if (subs.isNotEmpty)
        GroupedActionItem(
          label: 'Xoá phụ đề',
          icon: Icons.delete_outline,
          destructive: true,
          onTap: () => subs.length == 1
              ? _webAction(subs.single, 'delete')
              : _chooseSubtitle(entry!, 'delete'),
        ),
    ];

    if (_cardMenuClosed != null) return;
    final menuClosed = _cardMenuClosed = Completer<void>();
    final offset = _scroll.hasClients ? _scroll.offset : 0.0;
    void releaseMenu() {
      if (!identical(_cardMenuClosed, menuClosed)) return;
      _cardMenuClosed = null;
      if (mounted && _scroll.hasClients && offset > 0 && _scroll.offset == 0) {
        _scroll.jumpTo(offset.clamp(0.0, _scroll.position.maxScrollExtent));
      }
      menuClosed.complete();
    }

    try {
      await showGroupedActions(
        context,
        onDismissed: releaseMenu,
        header: GroupedSheetHeader(
          leading: b != null
              ? _bookmarkPicture(
                  b,
                  fallbackKey: primarySub != null
                      ? Bookmarks.subtitlePictureKey(primarySub.id)
                      : null,
                )
              : (primarySub != null
                    ? _picture(primarySub)
                    : const ColoredBox(
                        color: Color(0x22FFC107),
                        child: Icon(Icons.star_outline),
                      )),
          title: title,
          subtitle: statusParts.join(' · '),
        ),
        primary: primaryActions,
        groups: [
          GroupedActionSection(
            title: 'Thông tin',
            actionLabel: 'Sửa tên, tag…',
            onAction: () => _quickEditInfo(
              entry: entry,
              sub: primarySub,
              currentTitle: title,
              currentFolder: folder,
              currentTags: tags,
              currentRating: rating,
            ),
            secondaryAction: GroupedPrimaryAction(
              label: rating > 0 ? '$rating/5' : 'Chấm điểm',
              icon: rating > 0
                  ? Icons.star_rounded
                  : Icons.star_outline_rounded,
              active: rating > 0,
              onTap: () => _editRatingFor(
                entry: entry,
                sub: primarySub,
                currentRating: rating,
              ),
            ),
            items: [
              GroupedActionItem(
                label: 'Sửa tag',
                icon: Icons.label_outline,
                value: tags.isEmpty ? 'Chưa có' : tags.join(', '),
                onTap: () => _editTagsFor(entry: entry, sub: primarySub),
              ),
              GroupedActionItem(
                label: 'Dịch tiêu đề sang tiếng Việt',
                icon: Icons.translate,
                onTap: () => _translateCardTitle(
                  entry: entry,
                  sub: primarySub,
                  title: title,
                ),
              ),
              if (primarySub != null || b != null)
                GroupedActionItem(
                  label: primarySub == null
                      ? 'Bổ sung tag diễn viên'
                      : 'Tag AI…',
                  icon: Icons.auto_awesome_outlined,
                  onTap: () => _openTagActions(primarySub, b, title),
                ),
              GroupedActionItem(
                label: 'Nhập file .srt / dịch sang Việt',
                icon: Icons.subtitles_outlined,
                onTap: () => _importSrtEntry(entry: entry, sub: primarySub),
              ),
              GroupedActionItem(
                label: 'Link video',
                icon: Icons.link,
                value: page.isEmpty ? 'Chưa có' : _shortLink(page),
                onTap: () => _editVideoLinkFor(entry: entry, sub: primarySub),
              ),
              GroupedActionItem(
                label: 'Ảnh đại diện',
                icon: Icons.image_outlined,
                value: hasCustomPic ? 'Tuỳ chỉnh' : 'Mặc định',
                onTap: () async {
                  await editStoredPicture(
                    context,
                    picKey,
                    fallbackKey: fallbackPicKey,
                  );
                  if (mounted) setState(() {});
                },
              ),
              GroupedActionItem(
                label: 'Thư mục',
                icon: Icons.folder_outlined,
                value: folder.isEmpty ? 'Chưa phân loại' : folder,
                onTap: () async {
                  final picked = await pickFolder(context, current: folder);
                  if (picked == null || !mounted) return;
                  final subIds = subs.map((s) => s.id).toList();
                  if (b != null) await Bookmarks.move(b.url, picked);
                  await Bookmarks.moveSubtitles(subIds, picked);
                  if (mounted) {
                    _applyFolderLocal(subIds, [if (b != null) b.url], picked);
                  }
                },
              ),
            ],
          ),
          GroupedActionSection(title: 'Gửi / xuất', items: sendItems),
          GroupedActionSection(title: 'Dọn dẹp', items: cleanupItems),
        ],
      );
    } finally {
      releaseMenu();
    }
  }

  Future<void> _openTagActions(
    SubsInfo? sub,
    Bookmark? bookmark,
    String title,
  ) async {
    void addPerformers() {
      final added = BatchRetranslate.enqueueAutomaticMetadata(
        sub?.id ?? bookmark!.url,
        bookmark: sub == null ? bookmark : null,
        title: sub == null ? title : '',
        refreshPerformers: true,
      );
      if (mounted && added) toast(context, 'Đã thêm vào Tiến trình');
    }

    if (sub == null) {
      addPerformers();
      return;
    }
    await showGroupedActions(
      context,
      groups: [
        GroupedActionSection(
          title: 'Tag AI',
          items: [
            GroupedActionItem(
              label: 'Tạo tag bằng AI',
              icon: Icons.auto_awesome_outlined,
              onTap: () => _retitleWithAi([sub], createTags: true),
            ),
            GroupedActionItem(
              label: 'Bổ sung tag diễn viên',
              icon: Icons.people_outline,
              onTap: addPerformers,
            ),
          ],
        ),
      ],
    );
  }

  Future<void> _chooseSubtitle(SavedLibraryEntry e, String action) async {
    final choices = e.subtitles
        .where(
          (s) => switch (action) {
            'resume' => s.canResume && ActiveWork.find(s.id) == null,
            'pc' || 'pcfile' => _canSend(s),
            _ => true,
          },
        )
        .toList();
    if (choices.isEmpty) return;
    final selected = choices.length == 1
        ? choices.single
        : await showModalBottomSheet<SubsInfo>(
            context: context,
            showDragHandle: true,
            isScrollControlled: true,
            builder: (ctx) => SafeArea(
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxHeight: MediaQuery.sizeOf(ctx).height * .7,
                ),
                child: ListView(
                  shrinkWrap: true,
                  children: [
                    const ListTile(title: Text('Chọn bộ phụ đề')),
                    for (final s in choices)
                      ListTile(
                        title: Text(_name(s)),
                        subtitle: Text(
                          '${kLanguages[s.language] ?? s.language} · '
                          '${s.lines} dòng · ${_date(s.updated)}',
                        ),
                        onTap: () => Navigator.pop(ctx, s),
                      ),
                  ],
                ),
              ),
            ),
          );
    if (selected != null && mounted) await _webAction(selected, action);
  }

  Future<void> _entryAction(SavedLibraryEntry e, String action) async {
    final b = e.bookmark;
    switch (action) {
      case 'page:save':
        final place = await askBookmarkPlace(context, e.title, page: e.page);
        if (place == null) return;
        final subId = e.subtitles.firstOrNull?.id;
        final saved = subId == null ? null : await SubtitleStore.load(subId);
        final bookmark = await Bookmarks.add(
          e.page,
          place.$1,
          folder: place.$2,
          userTitled: place.$1.isNotEmpty && place.$1 != e.title.trim(),
          originalTitle: saved?.pageTitle.isNotEmpty == true
              ? saved!.pageTitle
              : e.title,
          description: saved?.pageDescription ?? '',
        );
        BatchRetranslate.enqueueAutomaticMetadata(
          bookmark.url,
          bookmark: bookmark,
        );
        await Bookmarks.moveSubtitles(e.subtitles.map((s) => s.id), place.$2);
        if (place.$2.isNotEmpty) _expanded.add(place.$2);
      case 'page:remove':
        if (b != null) {
          await Bookmarks.moveSubtitles(e.subtitles.map((s) => s.id), e.folder);
          await Bookmarks.remove(b.url);
        }
    }
    if (mounted) await _reload(includeVideos: false);
  }

  Future<void> _drop(
    String folder,
    SavedLibraryEntry? entry,
    SubsInfo? sub,
  ) async {
    final selected = _picked.contains(entry?.id ?? sub?.id);
    final pages = selected
        ? _pickedBookmarks
        : [if (entry?.bookmark != null) entry!.bookmark!];
    final subs = selected ? _pickedEntries : entry?.subtitles ?? [?sub];
    final subIds = subs.map((s) => s.id).toList();
    final urls = [for (final page in pages) page.url];
    await Bookmarks.moveSubtitles(subIds, folder);
    await Bookmarks.moveMany(urls, folder);
    if (!mounted) return;
    _clearSelection();
    _applyFolderLocal(subIds, urls, folder);
  }

  Widget _savedRow(SavedLibraryEntry e) {
    final b = e.bookmark!;
    final picked = _picked.contains(e.id);
    void tap() => _picking ? _toggle(e.id) : requestOpenPage(b.url);
    return SavedThumbnailCard(
      key: ValueKey(e.id),
      move: (f) => _drop(f, e, null),
      picture: _bookmarkPicture(b),
      sourceLabel: b.host,
      picking: _picking,
      selected: picked,
      onSecondaryTap: () => _openCardActions(entry: e),
      actions: _picking
          ? null
          : IconButton(
              tooltip: 'Thêm',
              icon: const Icon(Icons.more_vert),
              onPressed: () => _openCardActions(entry: e),
            ),
      onTap: tap,
      onLongPress: () => _toggle(e.id),
      child: ListTile(
        selected: picked,
        title: Text(e.title, maxLines: 2, overflow: TextOverflow.ellipsis),
        subtitle: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              (_entryOrphanAudio[e.id]?.isNotEmpty ?? false)
                  ? 'Đã lưu trang · chưa xoá âm thanh ${_size(_statsForEntries([e]).bytes)}'
                  : 'Đã lưu trang · Chưa có phụ đề',
            ),
            if (_entryOrphanAudio[e.id]?.isNotEmpty ?? false)
              const AssetMarks(translated: false, audio: true),
            if (e.rating > 0)
              _cardRatingRow(
                e.rating,
                onTap: () => _editRatingFor(entry: e, currentRating: e.rating),
              ),
            _tagChips(e.tags),
          ],
        ),
        onTap: tap,
        onLongPress: () => _toggle(e.id),
      ),
    );
  }

  /// One web page's subtitles, like a saved page: a tap opens the page;
  /// "Làm tiếp" when part of the film is still missing. A long press starts
  /// picking several.
  Widget _webRow(SubsInfo s, {SavedLibraryEntry? entry}) {
    final web = !widget.desktop && canOpenPage(s.page);
    final id = entry?.id ?? s.id;
    final picked = _picked.contains(id);
    final audio = _audio[s.id];
    final rating = entry?.rating ?? s.rating;
    return SavedThumbnailCard(
      key: entry == null ? null : ValueKey(entry.id),
      move: (f) => _drop(f, entry, s),
      picture: entry?.bookmark != null
          ? _bookmarkPicture(
              entry!.bookmark!,
              fallbackKey: Bookmarks.subtitlePictureKey(s.id),
            )
          : _picture(s),
      sourceLabel: Uri.tryParse(s.page)?.host,
      duration: s.duration > 0 ? formatTime(s.duration) : null,
      badge: _label(s),
      progress: s.progress,
      onSecondaryTap: () => _openCardActions(entry: entry, sub: s),
      compact: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (entry != null)
            Text(
              '${entry.subtitles.any((sub) => sub.lines > 0) ? 'Có phụ đề' : 'Chưa có dòng phụ đề'}'
              '${entry.subtitles.length > 1 ? ' · ${entry.subtitles.length} bộ' : ''}'
              '${rating > 0 ? ' · ★ $rating/5' : ''}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            )
          else
            Text(
              '${s.lines} dòng · ${kLanguages[s.language] ?? s.language}'
              '${rating > 0 ? ' · ★ $rating/5' : ''}',
              maxLines: 1,
            ),
          ValueListenableBuilder(
            valueListenable: ActiveWork.all,
            builder: (context, _, _) {
              if (ActiveWork.find(s.id) != null) return const Text('Đang làm');
              if (!(entry?.subtitles.any((sub) => sub.canResume) ??
                  s.canResume)) {
                return const SizedBox.shrink();
              }
              return SizedBox(
                height: 36,
                child: _picking
                    ? null
                    : TextButton(
                        style: TextButton.styleFrom(padding: EdgeInsets.zero),
                        onPressed: () =>
                            entry != null && entry.subtitles.length > 1
                            ? _chooseSubtitle(entry, 'resume')
                            : _resume(s),
                        child: const Text('Làm tiếp'),
                      ),
              );
            },
          ),
        ],
      ),
      picking: _picking,
      selected: picked,
      actions: Visibility(
        visible: !_picking,
        maintainSize: true,
        maintainAnimation: true,
        maintainState: true,
        child: IconButton(
          tooltip: 'Thêm',
          icon: const Icon(Icons.more_vert),
          onPressed: () => _openCardActions(entry: entry, sub: s),
        ),
      ),
      onTap: _picking
          ? () => _toggle(id)
          : web
          ? () => requestOpenPage(entry?.page ?? s.page)
          : () => _view(s),
      onLongPress: () => _toggle(id),
      child: ListTile(
        selected: picked,
        title: Text(
          entry?.title ?? _name(s),
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
        ),
        subtitle: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (entry != null)
              Text(
                '${entry.subtitles.any((sub) => sub.lines > 0) ? 'Có phụ đề' : 'Chưa có dòng phụ đề'}'
                '${entry.subtitles.length > 1 ? ' · ${entry.subtitles.length} bộ' : ''}',
                style: const TextStyle(fontWeight: FontWeight.w600),
              ),
            Text(
              '${entry != null && entry.subtitles.length > 1 ? 'Bộ gần nhất · ' : ''}${_label(s)}',
              style: TextStyle(
                color: s.isWholeVideo
                    ? Colors.green
                    : Theme.of(context).colorScheme.primary,
                fontWeight: FontWeight.w600,
              ),
            ),
            if (s.progress != null) ...[
              const SizedBox(height: 4),
              LinearProgressIndicator(
                value: s.progress,
                minHeight: 3,
                color: s.isWholeVideo ? Colors.green : null,
              ),
              const SizedBox(height: 4),
            ],
            AssetMarks(
              translated:
                  entry?.subtitles.any((sub) => sub.lines > sub.untranslated) ??
                  s.lines > s.untranslated,
              audio: (entry != null
                  ? _entryAudioIds(entry).isNotEmpty
                  : (audio ?? 0) > 0),
            ),
            if (_audioInfo[s.id] case final RetainedAudio stored)
              Text(stored.availability.withDuration(s.duration).label),
            Text(
              '${s.lines} dòng · '
              '${kLanguages[s.language] ?? s.language} · '
              '${_date(s.updated)}'
              '${s.untranslated > 0 ? ' · ${s.untranslated} câu chưa dịch' : ''}'
              '${audio != null ? ' · chưa xoá âm thanh ${_size(audio)}' : ''}',
            ),
            if (rating > 0)
              _cardRatingRow(
                rating,
                onTap: () => _editRatingFor(
                  entry: entry,
                  sub: s,
                  currentRating: rating,
                ),
              ),
            _tagChips(entry?.tags ?? s.tags),
            ValueListenableBuilder(
              valueListenable: ActiveWork.all,
              builder: (context, _, _) {
                final waitingApproval =
                    entry?.subtitles
                        .map((sub) => ActiveWork.find(sub.id))
                        .whereType<ActiveWork>()
                        .where((w) => w.session.awaitingApproval)
                        .firstOrNull ??
                    (ActiveWork.find(s.id)?.session.awaitingApproval == true
                        ? ActiveWork.find(s.id)
                        : null);
                final running =
                    entry?.subtitles.any(
                      (sub) => ActiveWork.find(sub.id) != null,
                    ) ??
                    (ActiveWork.find(s.id) != null);
                final canResume =
                    entry?.subtitles.any((sub) => sub.canResume) ?? s.canResume;
                if (!running && !canResume) return const SizedBox.shrink();
                return Visibility(
                  visible: !_picking,
                  maintainSize: true,
                  maintainAnimation: true,
                  maintainState: true,
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: waitingApproval != null
                        ? TextButton.icon(
                            onPressed: () => showContextApproval(
                              context,
                              waitingApproval.session,
                              title: waitingApproval.title,
                            ),
                            icon: const Icon(
                              Icons.rate_review_outlined,
                              size: 16,
                            ),
                            label: const Text('Duyệt để dịch'),
                          )
                        : running
                        ? const Text('Đang làm')
                        : TextButton(
                            onPressed: () =>
                                entry != null && entry.subtitles.length > 1
                                ? _chooseSubtitle(entry, 'resume')
                                : _resume(s),
                            child: const Text('Làm tiếp'),
                          ),
                  ),
                );
              },
            ),
          ],
        ),
        isThreeLine: true,
        onTap: _picking
            ? () => _toggle(id)
            : web
            ? () => requestOpenPage(entry?.page ?? s.page)
            : () => _view(s),
        onLongPress: () => _toggle(id),
      ),
    );
  }

  Widget _groupMenu(
    String folderKey,
    List<SavedLibraryEntry> scopeEntries,
    int withAudio,
  ) => PopupMenuButton<String>(
    tooltip: folderKey.isEmpty ? 'Thao tác nhóm' : 'Sửa thư mục',
    onSelected: (v) => _folderAction(folderKey, v, scopeEntries: scopeEntries),
    itemBuilder: (_) => [
      PopupMenuItem(
        value: 'pick',
        child: Text(folderKey.isEmpty ? 'Chọn cả nhóm' : 'Chọn cả thư mục'),
      ),
      if (withAudio > 0) ...[
        const PopupMenuItem(
          value: 'inspect_audio',
          child: Text('Xem mục có âm thanh'),
        ),
        const PopupMenuItem(
          value: 'delete_audio',
          child: Text('Xoá âm thanh của nhóm'),
        ),
      ],
      if (folderKey.isNotEmpty) ...[
        const PopupMenuItem(value: 'rename', child: Text('Đổi tên')),
        const PopupMenuItem(value: 'delete', child: Text('Xoá thư mục')),
      ],
    ],
  );

  Widget _folderRow(
    String folder,
    int count, {
    int withAudio = 0,
    int audioBytes = 0,
    List<SavedLibraryEntry>? scopeEntries,
  }) {
    final open =
        _expanded.contains(folder) || _query.trim().isNotEmpty;
    return FolderGroupHeader(
      expanded: open,
      title: folder,
      subtitle: _groupSubtitle(count, withAudio, audioBytes, 'mục'),
      onTap: () => setState(() {
        if (!_expanded.remove(folder)) _expanded.add(folder);
      }),
      actions: _groupMenu(folder, scopeEntries ?? const [], withAudio),
    );
  }

  Widget _videoRow(VideoItem item, int count) {
    final title =
        _localFilmMetadata[item.file.absolute.path]?.title ?? item.name;
    Future<void> openVideo() async {
      final cues = await VideoLibrary.loadCues(item);
      if (!mounted) return;
      await _open(
        title: title,
        subtitle: 'Video trong Thư viện',
        item: item,
        cues: cues,
        onDelete: () async {
          final videoId = 'file:${item.file.absolute.path}';
          await ActiveWork.stop(ActiveWork.find(videoId)?.session);
          if (await item.srtFile.exists()) await item.srtFile.delete();
          if (await item.subtitleDataFile.exists()) {
            await item.subtitleDataFile.delete();
          }
          await _deleteAudio([videoId]);
        },
      );
    }

    return SavedThumbnailCard(
      picture: StoredPicture(
        pictureKey: Bookmarks.subtitlePictureKey(
          'file:${item.file.absolute.path}',
        ),
        directory: _thumbs,
        width: double.infinity,
        height: double.infinity,
        cacheWidth: 640,
        placeholder: const Icon(Icons.movie_outlined),
      ),
      picking: false,
      selected: false,
      actions: IconButton(
        tooltip: 'Đổi ảnh đại diện',
        icon: const Icon(Icons.image_outlined),
        onPressed: () async {
          await editStoredPicture(
            context,
            Bookmarks.subtitlePictureKey('file:${item.file.absolute.path}'),
          );
          if (mounted) setState(() {});
        },
      ),
      onTap: openVideo,
      onLongPress: null,
      child: ListTile(
        title: Text(title, maxLines: 2, overflow: TextOverflow.ellipsis),
        subtitle: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('$count dòng phụ đề'),
            AssetMarks(
              translated: _videoTranslated[item.file.absolute.path] ?? false,
              audio: (_audio['file:${item.file.absolute.path}'] ?? 0) > 0,
            ),
          ],
        ),
        onTap: openVideo,
      ),
    );
  }

  String _statusLabel(String filter) => switch (filter) {
    'subtitles' => 'Có phụ đề (${_statusCounts.subtitles})',
    'unclassified' => 'Chưa phân loại (${_statusCounts.unclassified})',
    'audio' => 'Chưa xoá âm thanh (${_statusCounts.audio})',
    _ => 'Tất cả (${_statusCounts.all})',
  };

  Widget _statusDropdown() {
    final choices = <(String key, String label)>[
      ('all', _statusLabel('all')),
      ('subtitles', _statusLabel('subtitles')),
      ('unclassified', _statusLabel('unclassified')),
      ('audio', _statusLabel('audio')),
    ];
    final colors = Theme.of(context).colorScheme;
    return PopupMenuButton<String>(
      tooltip: 'Lọc trạng thái',
      enabled: !_picking,
      initialValue: _filter,
      onSelected: (value) => setState(() {
        _filter = value;
        _recomputeVisibleEntries();
      }),
      itemBuilder: (_) => [
        for (final c in choices)
          CheckedPopupMenuItem<String>(
            value: c.$1,
            checked: _filter == c.$1,
            child: Text(c.$2),
          ),
      ],
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(20),
          border: Border.all(
            color: _filter == 'all'
                ? colors.outlineVariant
                : colors.primary,
          ),
          color: _filter == 'all'
              ? null
              : colors.primaryContainer.withValues(alpha: 0.45),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Flexible(
              child: Text(
                _statusLabel(_filter),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.labelLarge,
              ),
            ),
            const SizedBox(width: 2),
            const Icon(Icons.arrow_drop_down, size: 18),
          ],
        ),
      ),
    );
  }

  Widget _cardRatingRow(int rating, {required VoidCallback onTap}) => Padding(
    padding: const EdgeInsets.only(top: 3),
    child: InkWell(
      borderRadius: BorderRadius.circular(6),
      onTap: _picking ? null : onTap,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (var i = 1; i <= 5; i++)
            Icon(
              i <= rating ? Icons.star_rounded : Icons.star_outline_rounded,
              size: 16,
              color: i <= rating
                  ? Colors.amber
                  : Theme.of(context).colorScheme.outlineVariant,
            ),
          const SizedBox(width: 4),
          Text(
            '$rating/5',
            style: Theme.of(context).textTheme.labelSmall?.copyWith(
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      ),
    ),
  );

  String _ratingSortLabel() {
    if (_ratingFilter == 'unrated') return 'Chưa chấm';
    if (_ratingFilter != 'all') return '$_ratingFilter ★';
    if (_sort == 'rating_desc') return 'Điểm ↓';
    return 'Sao';
  }

  Widget _ratingSortButton() {
    final active = _ratingFilter != 'all' || _sort != 'recent';
    final colors = Theme.of(context).colorScheme;
    return PopupMenuButton<String>(
      tooltip: 'Lọc & sắp xếp theo điểm sao',
      enabled: !_picking,
      onSelected: (value) => setState(() {
        if (value == 'reset') {
          _ratingFilter = 'all';
          _sort = 'recent';
        } else if (value == 'sort:recent') {
          _sort = 'recent';
        } else if (value == 'sort:rating_desc') {
          _sort = 'rating_desc';
        } else if (value.startsWith('filter:')) {
          _ratingFilter = value.substring('filter:'.length);
        }
        _recomputeVisibleEntries();
      }),
      itemBuilder: (_) => [
        CheckedPopupMenuItem<String>(
          value: 'sort:recent',
          checked: _sort == 'recent',
          child: const Text('Sắp xếp: Mới nhất'),
        ),
        CheckedPopupMenuItem<String>(
          value: 'sort:rating_desc',
          checked: _sort == 'rating_desc',
          child: const Text('Sắp xếp: Điểm cao → thấp'),
        ),
        const PopupMenuDivider(),
        CheckedPopupMenuItem<String>(
          value: 'filter:all',
          checked: _ratingFilter == 'all',
          child: const Text('Tất cả điểm'),
        ),
        for (var stars = 5; stars >= 1; stars--)
          CheckedPopupMenuItem<String>(
            value: 'filter:$stars',
            checked: _ratingFilter == '$stars',
            child: Text('$stars ★'),
          ),
        CheckedPopupMenuItem<String>(
          value: 'filter:unrated',
          checked: _ratingFilter == 'unrated',
          child: const Text('Chưa chấm điểm'),
        ),
        if (active) ...[
          const PopupMenuDivider(),
          const PopupMenuItem<String>(
            value: 'reset',
            child: Text('Đặt lại mặc định'),
          ),
        ],
      ],
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(20),
          border: Border.all(
            color: active ? colors.primary : colors.outlineVariant,
          ),
          color: active
              ? colors.primaryContainer.withValues(alpha: 0.45)
              : null,
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.star_rounded,
              size: 16,
              color: active ? Colors.amber : colors.onSurfaceVariant,
            ),
            const SizedBox(width: 4),
            Text(
              _ratingSortLabel(),
              style: Theme.of(context).textTheme.labelLarge,
            ),
            const SizedBox(width: 2),
            const Icon(Icons.arrow_drop_down, size: 18),
          ],
        ),
      ),
    );
  }

  Widget _tagFilterButton() {
    final count = _selectedTags.length;
    final button = OutlinedButton.icon(
      onPressed: _picking ? null : _openTagFilterSheet,
      style: OutlinedButton.styleFrom(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        minimumSize: const Size(0, 36),
        backgroundColor: count > 0
            ? Theme.of(context).colorScheme.primaryContainer.withValues(alpha: 0.45)
            : null,
      ),
      icon: Badge.count(
        count: count,
        isLabelVisible: count > 0,
        child: const Icon(Icons.filter_list, size: 19),
      ),
      label: const Text('Lọc'),
    );
    return button;
  }

  Future<void> _openTagFilterSheet() => showModalBottomSheet<void>(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    builder: (ctx) => ListenableBuilder(
      listenable: appSettings,
      builder: (context, _) => TagFilterSheet(
        stats: [
          for (final tag in _cachedTagStats)
            if (appSettings.isSharedTagVisible(tag.label)) tag,
        ],
        selectedTags: _selectedTags,
        onToggle: (key) => setState(() {
          if (!_selectedTags.remove(key)) {
            _selectedTags.add(key);
          }
          _recomputeVisibleEntries();
        }),
        onClear: () => setState(() {
          _selectedTags.clear();
          _recomputeVisibleEntries();
        }),
        onManage: _openSharedTagCatalog,
      ),
    ),
  );

  Future<void> _openSharedTagCatalog() async {
    await showDialog<void>(
      context: context,
      builder: (_) => SharedTagCatalogDialog(discovered: _tagSuggestions),
    );
    if (mounted) setState(() {});
  }

  Widget _tagChips(List<String> tags) {
    if (tags.isEmpty) return const SizedBox.shrink();
    final shown = genresFirst(
      tags,
      custom: appSettings.customGenres,
    ).take(5).toList();
    final extra = tags.length - shown.length;
    return Padding(
      padding: const EdgeInsets.only(top: 4),
      child: Wrap(
        spacing: 4,
        runSpacing: 4,
        children: [
          for (final t in shown)
            InkWell(
              borderRadius: BorderRadius.circular(8),
              onTap: _picking
                  ? null
                  : () => setState(() {
                      final key = _tagFilterLabel(t).toLowerCase();
                      if (!_selectedTags.remove(key)) {
                        _selectedTags.add(key);
                      }
                      _recomputeVisibleEntries();
                    }),
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                decoration: BoxDecoration(
                  color:
                      _selectedTags.contains(_tagFilterLabel(t).toLowerCase())
                      ? Theme.of(context).colorScheme.primaryContainer
                      : Theme.of(context).colorScheme.surfaceContainerHighest,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Text(
                  t,
                  style: Theme.of(context).textTheme.labelSmall,
                ),
              ),
            ),
          if (extra > 0)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
              decoration: BoxDecoration(
                color: Theme.of(context).colorScheme.surfaceContainerHighest,
                borderRadius: BorderRadius.circular(8),
              ),
              child: Text(
                '+$extra',
                style: Theme.of(context).textTheme.labelSmall,
              ),
            ),
        ],
      ),
    );
  }

  Widget _selectedTagsBar() {
    if (_selectedTags.isEmpty) return const SizedBox.shrink();
    final selectedKeys = _selectedTags.toList();
    return SizedBox(
      height: 44,
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 6),
        children: [
          ActionChip(
            avatar: const Icon(Icons.clear, size: 16),
            label: const Text('Xoá lọc'),
            onPressed: () => setState(() {
              _selectedTags.clear();
              _recomputeVisibleEntries();
            }),
          ),
          const SizedBox(width: 6),
          for (final key in selectedKeys) ...[
            FilterChip(
              label: Text(_tagLabelByKey[key] ?? key),
              selected: true,
              onSelected: _picking
                  ? null
                  : (_) => setState(() {
                      _selectedTags.remove(key);
                      _recomputeVisibleEntries();
                    }),
            ),
            const SizedBox(width: 6),
          ],
        ],
      ),
    );
  }

  Future<void> _editTagsFor({
    SavedLibraryEntry? entry,
    SubsInfo? sub,
  }) async {
    final initial = entry?.tags ?? sub?.tags ?? const <String>[];
    final savedTags = await showDialog<List<String>>(
      context: context,
      builder: (_) => TagEditDialog(
        initialTags: initial,
        suggestions: appSettings.sharedTags(
          _tagSuggestions,
          includeGenreCatalog: false,
        ),
      ),
    );
    if (savedTags == null || !mounted) return;
    await _applyCardMetadata(entry: entry, sub: sub, tags: savedTags);
  }

  Future<void> _translateCardTitle({
    SavedLibraryEntry? entry,
    SubsInfo? sub,
    required String title,
  }) async {
    final ai = Translator.createSummarizer(work: AiWork.title);
    final translator = ai ?? Translator.create(force: true);
    try {
      if (translator is PassthroughTranslator) {
        toast(context, 'Chưa có bộ dịch tiêu đề khả dụng');
        return;
      }
      toast(context, 'Đang dịch tiêu đề…');
      final savedId = sub?.id ?? entry?.subtitles.firstOrNull?.id;
      final saved = savedId == null ? null : await SubtitleStore.load(savedId);
      final original = saved?.pageTitle.isNotEmpty == true
          ? saved!.pageTitle
          : title;
      final description = saved?.pageDescription ?? '';
      final language = guessLanguage([original]);
      final String translated;
      if (ai != null) {
        final meta = await ai.translateFilmTitleMetadata(
          original,
          description: description,
        );
        translated = meta.suggestedTitle;
        final actors = meta.creditedPerformers
            .where(appSettings.isSharedTagVisible)
            .toList();
        if (actors.isNotEmpty) {
          if (savedId != null) {
            await SubtitleStore.updateFilmMetadata(savedId, '', actors);
          }
          if (entry?.page.startsWith('http') == true) {
            await Bookmarks.applyAiMetadata(entry!.page, suggestedTags: actors);
          }
        }
      } else {
        await translator.prepare(language);
        final answer = await translator.translate(original, language);
        translated = parseFilmSummaryMetadata(
          'Tiêu đề: $answer',
          fallbackTitle: original,
          description: description,
        ).suggestedTitle;
      }
      if (!mounted) return;
      if (translated.trim().isEmpty) {
        toast(context, 'Bộ dịch chưa trả về tiêu đề');
        return;
      }
      await _applyCardMetadata(entry: entry, sub: sub, title: translated);
    } catch (e) {
      if (mounted) toast(context, 'Chưa dịch được tiêu đề. $e');
    } finally {
      await translator.dispose();
    }
  }

  Future<void> _editBatchTags(
    List<SubsInfo> chosen,
    List<Bookmark> saved,
  ) async {
    final existingTags = normalizeFilmTags([
      for (final b in saved) ...b.tags,
      for (final s in chosen) ...s.tags,
    ]);
    final delta = await showDialog<TagChange>(
      context: context,
      builder: (_) => BatchTagEditDialog(existingTags: existingTags),
    );
    if (delta == null || delta.isEmpty || !mounted) return;
    await _applyBatchTags(chosen, saved, delta.apply);
  }

  Future<void> _removeBatchTags(
    List<SubsInfo> chosen,
    List<Bookmark> saved,
  ) async {
    final tags = {
      for (final t in [
        ...saved.expand((b) => b.tags),
        ...chosen.expand((s) => s.tags),
      ])
        filmTagKey(t): _tagFilterLabel(t),
    }..remove('');
    if (tags.isEmpty) return;
    final removed = await showDialog<Set<String>>(
      context: context,
      builder: (_) => BatchTagRemoveDialog(tags: tags),
    );
    if (removed == null || !mounted) return;
    await _applyBatchTags(
      chosen,
      saved,
      (current) => [
        for (final t in current)
          if (!removed.contains(filmTagKey(t))) t,
      ],
    );
  }

  Future<void> _applyBatchTags(
    List<SubsInfo> chosen,
    List<Bookmark> saved,
    List<String> Function(List<String>) transform,
  ) async {
    try {
      for (final s in chosen) {
        final active = ActiveWork.find(s.id);
        final saver = active?.saver;
        if (saver != null) {
          await saver.updateTags(transform);
        } else {
          await SubtitleStore.updateTags(s.id, transform);
          final session = active?.session;
          if (session != null) session.editTags(transform(session.tags));
        }
      }
      await Bookmarks.updateTagsMany(saved.map((b) => b.url), transform);
      if (mounted) setState(_clearSelection);
    } catch (e) {
      if (mounted) toast(context, 'Chưa cập nhật được hết tag. $e');
    }
    if (mounted) await _reload(includeVideos: false);
  }

  Future<void> _editVideoLinkFor({
    SavedLibraryEntry? entry,
    SubsInfo? sub,
  }) async {
    final subs = entry?.subtitles ?? [?sub];
    final oldPage = entry?.page ?? sub!.page;
    final oldSource = subs.isEmpty
        ? ''
        : subs
              .firstWhere((s) => s.source.isNotEmpty, orElse: () => subs.first)
              .source;
    final result = await showDialog<(String page, String source)>(
      context: context,
      builder: (_) => VideoLinkDialog(
        initialPage: oldPage,
        initialSource: subs.isEmpty ? '' : oldSource,
        showSourceField: subs.isNotEmpty,
      ),
    );
    if (result == null || !mounted) return;
    final (newPage, newSource) = result;
    for (final s in subs) {
      await ActiveWork.stop(ActiveWork.find(s.id)?.session);
      final latest = await SubtitleStore.load(s.id);
      if (latest != null) {
        await SubtitleStore.save(
          latest.withLink(page: newPage, source: newSource),
        );
      }
    }
    if (entry?.bookmark != null) {
      await Bookmarks.replaceUrl(oldPage, newPage);
    } else if (oldPage.isNotEmpty &&
        newPage.isNotEmpty &&
        Bookmarks.key(oldPage) != Bookmarks.key(newPage)) {
      await Bookmarks.migrateThumb(oldPage, newPage);
    }
    if (mounted) await _reload(includeVideos: false);
  }

  List<SavedLibraryEntry> get _visibleEntries => _cachedVisibleEntries;

  void _onSearchChanged(String value) {
    _searchDebounce?.cancel();
    final trimmed = value.trim();
    if (trimmed.isEmpty) {
      setState(() {
        _showSuggestions = false;
        _query = '';
        _recomputeVisibleEntries();
      });
      return;
    }
    setState(() => _showSuggestions = true);
    _searchDebounce = Timer(const Duration(milliseconds: 200), () {
      if (!mounted) return;
      setState(() {
        _query = value;
        _recomputeVisibleEntries();
      });
    });
  }

  Widget _searchSuggestions() {
    if (!_showSuggestions) return const SizedBox.shrink();
    final raw = foldFilmSearch(_search.text.trim());
    if (raw.isEmpty) return const SizedBox.shrink();
    final compactRaw = raw.replaceAll(RegExp(r'[-_\s]+'), '');

    final tagMatches = <TagStat>[];
    final codeMatches = <TagStat>[];
    for (final t in _cachedTagStats) {
      if (_selectedTags.contains(t.key) ||
          !appSettings.isSharedTagVisible(t.label)) {
        continue;
      }
      final lower = foldFilmSearch(t.label);
      if (matchesTagSearch(t.label, raw) ||
          lower.replaceAll(RegExp(r'[-_\s]+'), '').contains(compactRaw)) {
        if (filmTagKind(t.label, custom: appSettings.customGenres) ==
            FilmTagKind.code) {
          if (codeMatches.length < 6) codeMatches.add(t);
        } else if (tagMatches.length < 4) {
          tagMatches.add(t);
        }
        if (tagMatches.length == 4 && codeMatches.length == 6) break;
      }
    }

    final titleMatches = <String>[];
    for (final item in _titleSuggestionsPool) {
      if (item.lower == raw) continue;
      if (item.lower.contains(raw) || item.compact.contains(compactRaw)) {
        titleMatches.add(item.title);
        if (titleMatches.length >= 4) break;
      }
    }

    if (codeMatches.isEmpty && tagMatches.isEmpty && titleMatches.isEmpty) {
      return const SizedBox.shrink();
    }

    final colors = Theme.of(context).colorScheme;
    void selectTag(TagStat tag) {
      _searchDebounce?.cancel();
      _search.clear();
      setState(() {
        _selectedTags.add(tag.key);
        _query = '';
        _showSuggestions = false;
        _recomputeVisibleEntries();
      });
    }

    return Container(
      margin: const EdgeInsets.only(top: 6),
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
        color: colors.surfaceContainerLow,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: colors.outlineVariant),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (var start = 0; start < codeMatches.length; start += 3)
            Row(
              children: [
                for (var i = start; i < start + 3; i++)
                  Expanded(
                    child: i >= codeMatches.length
                        ? const SizedBox.shrink()
                        : Align(
                            alignment: Alignment.centerLeft,
                            child: ActionChip(
                              label: Text(
                                '${codeMatches[i].label} (${codeMatches[i].count})',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                              onPressed: () => selectTag(codeMatches[i]),
                            ),
                          ),
                  ),
              ],
            ),
          if (tagMatches.isNotEmpty) ...[
            Wrap(
              spacing: 6,
              runSpacing: 4,
              children: [
                for (final t in tagMatches)
                  ActionChip(
                    avatar: const Icon(Icons.label_outline, size: 15),
                    label: Text('${t.label} (${t.count})'),
                    onPressed: () => selectTag(t),
                  ),
              ],
            ),
            if (titleMatches.isNotEmpty) const SizedBox(height: 4),
          ],
          for (final title in titleMatches)
            InkWell(
              borderRadius: BorderRadius.circular(8),
              onTap: () {
                _searchDebounce?.cancel();
                _search.value = TextEditingValue(
                  text: title,
                  selection: TextSelection.collapsed(offset: title.length),
                );
                setState(() {
                  _query = title;
                  _showSuggestions = false;
                  _recomputeVisibleEntries();
                });
                _searchFocus.unfocus();
              },
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 6,
                  vertical: 7,
                ),
                child: Row(
                  children: [
                    Icon(
                      Icons.search,
                      size: 16,
                      color: colors.onSurfaceVariant,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _searchHeader() {
    final searchField = ClearableField(
      controller: _search,
      focusNode: _searchFocus,
      hint: 'Tìm tên, mã, thể loại, tag hoặc link',
      prefixIcon: const Icon(Icons.search),
      onChanged: _onSearchChanged,
      onSubmitted: (v) {
        _searchDebounce?.cancel();
        setState(() {
          _query = v;
          _showSuggestions = false;
          _recomputeVisibleEntries();
        });
      },
    );
    final newFolderBtn = IconButton(
      tooltip: 'Thư mục mới',
      icon: const Icon(Icons.create_new_folder_outlined),
      onPressed: () async {
        final name = await askText(context, 'Thư mục mới');
        if (name == null || !mounted) return;
        if (await Bookmarks.createFolder(name)) {
          _expanded.add(name.trim());
          await _reload();
        } else if (mounted) {
          toast(context, 'Tên thư mục trống hoặc đã có');
        }
      },
    );
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 6),
      child: LayoutBuilder(
        builder: (context, box) {
          final wide = box.maxWidth >= 680;
          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (wide)
                Row(
                  children: [
                    Expanded(child: searchField),
                    const SizedBox(width: 8),
                    _statusDropdown(),
                    const SizedBox(width: 8),
                    _tagFilterButton(),
                    const SizedBox(width: 8),
                    _ratingSortButton(),
                    newFolderBtn,
                  ],
                )
              else ...[
                Row(
                  children: [
                    Expanded(child: searchField),
                    newFolderBtn,
                  ],
                ),
                const SizedBox(height: 6),
                Row(
                  children: [
                    Flexible(child: _statusDropdown()),
                    const SizedBox(width: 8),
                    _tagFilterButton(),
                    const SizedBox(width: 8),
                    _ratingSortButton(),
                  ],
                ),
              ],
              _searchSuggestions(),
            ],
          );
        },
      ),
    );
  }

  Widget _errorNotice(String text) => Card(
    margin: const EdgeInsets.fromLTRB(16, 8, 16, 4),
    color: Theme.of(context).colorScheme.errorContainer,
    child: ListTile(
      leading: Icon(
        Icons.error_outline,
        color: Theme.of(context).colorScheme.onErrorContainer,
      ),
      title: Text(
        text,
        style: TextStyle(color: Theme.of(context).colorScheme.onErrorContainer),
      ),
      trailing: TextButton(onPressed: _reload, child: const Text('Thử lại')),
    ),
  );

  Widget _orphanAudioNotice() {
    final bytes = _orphanAudio.fold<int>(0, (s, a) => s + a.bytes);
    return Card(
      margin: const EdgeInsets.fromLTRB(16, 8, 16, 4),
      child: ListTile(
        leading: const Icon(Icons.audio_file_outlined),
        title: Text(
          'Âm thanh lưu riêng (${_orphanAudio.length} mục · ${_size(bytes)})',
        ),
        subtitle: const Text(
          'Âm thanh còn lại chưa gắn trang hay phụ đề nào — bấm để xem hoặc xoá',
        ),
        trailing: const Icon(Icons.chevron_right),
        onTap: () => Navigator.push(
          context,
          MaterialPageRoute(builder: (_) => const RetainedAudioScreen()),
        ).then((_) => _reload(includeVideos: false)),
      ),
    );
  }

  Widget _cleanupNotice(SubtitleCleanupPlan plan) {
    final parts = [
      if (plan.emptyCount > 0) '${plan.emptyCount} bản 0 dòng',
      if (plan.duplicateCount > 0) '${plan.duplicateCount} bản trùng',
    ].join(' · ');
    return Card(
      margin: const EdgeInsets.fromLTRB(16, 4, 16, 4),
      child: ListTile(
        leading: const Icon(Icons.cleaning_services_outlined),
        title: Text('Có $parts'),
        subtitle: const Text('Giữ bản tốt nhất, xoá nhanh bản thừa'),
        trailing: FilledButton.tonal(
          onPressed: () => _runQuickCleanup(_web ?? const []),
          child: const Text('Dọn nhanh'),
        ),
      ),
    );
  }

  List<SubsInfo>? _cleanupWebRef;
  int _cleanupAudioCount = -1;
  SubtitleCleanupPlan? _cachedCleanupPlan;

  SubtitleCleanupPlan _cleanupPlanFor(List<SubsInfo> web) {
    if (!identical(_cleanupWebRef, web) ||
        _cleanupAudioCount != _audio.length ||
        _cachedCleanupPlan == null) {
      _cleanupWebRef = web;
      _cleanupAudioCount = _audio.length;
      _cachedCleanupPlan = SubtitleCleanupPlan.build(web, audioBytes: _audio);
    }
    return _cachedCleanupPlan!;
  }

  /// Rows of the list, built only as they scroll into view.
  MediaRows _rows() {
    final shown = _visibleEntries;
    final err = [?_loadError, ?_audioError].join('\n');
    final cleanup = _cleanupPlanFor(_web ?? const []);
    final rows = MediaRows([
      if (err.isNotEmpty) () => _errorNotice(err),
      if (cleanup.hasWork &&
          _filter == 'all' &&
          _query.isEmpty &&
          _selectedTags.isEmpty)
        () => _cleanupNotice(cleanup),
      if (_orphanAudio.isNotEmpty && (_filter == 'all' || _filter == 'audio'))
        _orphanAudioNotice,
      () => const WorkCard(),
    ]);
    Widget entryRow(SavedLibraryEntry e) => e.subtitles.isEmpty
        ? _savedRow(e)
        : _webRow(e.subtitles.first, entry: e);
    final byFolder = <String, List<SavedLibraryEntry>>{};
    final top = <SavedLibraryEntry>[];
    for (final e in shown) {
      if (e.folder.isEmpty) {
        top.add(e);
      } else {
        byFolder.putIfAbsent(e.folder, () => []).add(e);
      }
    }
    final qLower = _query.trim().toLowerCase();
    final folders = {..._folders, ...byFolder.keys}..remove('');
    for (final folder in folders.toList()..sort()) {
      final inside = byFolder[folder] ?? const <SavedLibraryEntry>[];
      if (inside.isEmpty &&
          (_filter != 'all' ||
              _selectedTags.isNotEmpty ||
              _ratingFilter != 'all' ||
              !folder.toLowerCase().contains(qLower))) {
        continue;
      }
      final stats = _statsForEntries(inside);
      rows.add(
        () => _folderRow(
          folder,
          stats.count,
          withAudio: stats.withAudio,
          audioBytes: stats.bytes,
          scopeEntries: inside,
        ),
      );
      if (_expanded.contains(folder) ||
          qLower.isNotEmpty ||
          _selectedTags.isNotEmpty) {
        if (inside.isEmpty) {
          rows.add(
            () => const FolderGroupEntry(
              last: true,
              child: ListTile(title: Text('Thư mục trống')),
            ),
          );
        }
        for (final e in inside) {
          rows.card(
            () => FolderGroupEntry(
              key: ValueKey(e.id),
              last: e == inside.last,
              child: entryRow(e),
            ),
          );
        }
      }
    }
    if (top.isNotEmpty) {
      final stats = _statsForEntries(top);
      final topOpen = !_collapsed.contains('') || qLower.isNotEmpty;
      rows.add(
        () => FolderGroupHeader(
          title: 'Chưa có thư mục',
          subtitle: _groupSubtitle(
            stats.count,
            stats.withAudio,
            stats.bytes,
            'mục',
          ),
          expanded: topOpen,
          isUnclassified: true,
          onTap: () => setState(() {
            if (!_collapsed.remove('')) _collapsed.add('');
          }),
          actions: _groupMenu('', top, stats.withAudio),
        ),
      );
      if (topOpen) {
        for (final e in top) {
          rows.card(
            () => FolderGroupEntry(
              key: ValueKey(e.id),
              last: e == top.last,
              child: entryRow(e),
            ),
          );
        }
      }
    }
    final videos = _videos.where((v) {
      final path = v.$1.file.absolute.path;
      final meta = _localFilmMetadata[path];
      final tags = meta?.tags ?? const [];
      final text = foldFilmSearch(
        [v.$1.name, meta?.title ?? '', ...tags].join(' '),
      );
      final keys = {for (final tag in tags) _tagFilterLabel(tag).toLowerCase()};
      return text.contains(foldFilmSearch(qLower)) &&
          _selectedTags.every(keys.contains) &&
          _matchesRating(0) &&
          (_filter != 'audio' || _audio.containsKey('file:$path'));
    }).toList();
    if (videos.isNotEmpty) {
      rows.add(() => const _Section('Video trong Thư viện'));
      for (final (item, count) in videos) {
        rows.card(
          () =>
              IgnorePointer(ignoring: _picking, child: _videoRow(item, count)),
        );
      }
    }
    if (shown.isEmpty && videos.isEmpty) {
      rows.add(
        () => ListTile(
          title: Text(
            qLower.isNotEmpty ||
                    _selectedTags.isNotEmpty ||
                    _filter != 'all' ||
                    _ratingFilter != 'all'
                ? 'Không tìm thấy mục phù hợp'
                : 'Chưa có trang hoặc phụ đề trong mục này',
          ),
        ),
      );
    }
    return rows;
  }

  Widget _subtitleFilterRow() => Padding(
    padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
    child: Row(
      children: [
        Flexible(child: _statusDropdown()),
        const SizedBox(width: 8),
        _tagFilterButton(),
        const SizedBox(width: 8),
        _ratingSortButton(),
      ],
    ),
  );

  Future<void> _openSelectionActions() async {
    final chosen = _pickedEntries;
    final saved = _pickedBookmarks;
    if (chosen.isEmpty && saved.isEmpty) return;
    final hasAudio =
        chosen.any((s) => _audio.containsKey(s.id)) ||
        _entries.any(
          (e) => _picked.contains(e.id) && _entryAudioIds(e).isNotEmpty,
        );
    final openUrls = _entries
        .where((e) => _picked.contains(e.id) && canOpenPage(e.page))
        .map((e) => e.page)
        .toList();
    final removableBookmarks = [
      for (final e in _entries)
        if (_picked.contains(e.id) &&
            e.bookmark != null &&
            e.subtitles.isEmpty &&
            !isCloudPage(e.bookmark!.url))
          e.bookmark!,
    ];
    final cloudPages = {
      for (final b in saved)
        if (isCloudPage(b.url)) b.url,
      for (final s in chosen)
        if (isCloudPage(s.page)) s.page,
    };

    await showGroupedActions(
      context,
      header: GroupedSheetHeader(
        title: 'Đã chọn ${_picked.length} mục',
        subtitle: chosen.isNotEmpty
            ? '${chosen.length} bộ phụ đề'
            : '${saved.length} trang đã lưu',
      ),
      groups: [
        GroupedActionSection(
          title: 'Thông tin',
          items: [
            GroupedActionItem(
              label: 'Gắn / sửa tag hàng loạt…',
              icon: Icons.label_outline,
              onTap: () => _manyAction('tags'),
            ),
            if (chosen.any((s) => s.tags.isNotEmpty) ||
                saved.any((b) => b.tags.isNotEmpty))
              GroupedActionItem(
                label: 'Xoá tag…',
                icon: Icons.label_off_outlined,
                onTap: () => _removeBatchTags(chosen, saved),
              ),
            if (chosen.any((s) => s.lines > 0))
              GroupedActionItem(
                label: 'Làm lại toàn bộ tag',
                icon: Icons.auto_awesome_outlined,
                onTap: () => _manyAction('retag'),
              ),
            if (chosen.isNotEmpty)
              GroupedActionItem(
                label: 'Tạo tag bằng AI',
                icon: Icons.label_outline,
                onTap: () => _manyAction('createTags'),
              ),
            GroupedActionItem(
              label: 'Chấm điểm hàng loạt…',
              icon: Icons.star_outline_rounded,
              onTap: () => _manyAction('rating'),
            ),
            GroupedActionItem(
              label: 'Chuyển vào thư mục…',
              icon: Icons.folder_outlined,
              onTap: () => _manyAction('folder'),
            ),
          ],
        ),
        GroupedActionSection(
          title: 'Gửi / xuất',
          items: [
            if (chosen.any(_canSend)) ...[
              GroupedActionItem(
                label: 'Gửi sang máy tính',
                icon: Icons.devices,
                onTap: () => _manyAction('pc'),
              ),
              GroupedActionItem(
                label: 'Xuất file cho máy tính',
                icon: Icons.file_upload_outlined,
                onTap: () => _manyAction('pcfile'),
              ),
            ],
            if (!widget.desktop && openUrls.isNotEmpty)
              GroupedActionItem(
                label: 'Mở các trang',
                icon: Icons.open_in_new,
                onTap: () => _manyAction('open'),
              ),
          ],
        ),
        GroupedActionSection(
          title: 'Dọn dẹp',
          items: [
            if (chosen.isNotEmpty &&
                SubtitleCleanupPlan.build(chosen, audioBytes: _audio).hasWork)
              GroupedActionItem(
                label: 'Dọn bản trùng / 0 dòng',
                icon: Icons.cleaning_services_outlined,
                onTap: () => _manyAction('cleanup'),
              ),
            if (hasAudio)
              GroupedActionItem(
                label: 'Xoá âm thanh đã giữ',
                icon: Icons.audiotrack_outlined,
                onTap: () => _manyAction('audio'),
              ),
            if (removableBookmarks.isNotEmpty)
              GroupedActionItem(
                label: 'Bỏ lưu các trang',
                icon: Icons.bookmark_remove_outlined,
                onTap: () => _manyAction('remove'),
              ),
            if (cloudPages.isNotEmpty)
              GroupedActionItem(
                label: cloudPages.length == 1
                    ? 'Xoá khỏi Cloud'
                    : 'Xoá khỏi Cloud (${cloudPages.length})',
                icon: Icons.cloud_off_outlined,
                destructive: true,
                onTap: () => _manyAction('delete_cloud'),
              ),
            if (chosen.isNotEmpty)
              GroupedActionItem(
                label: 'Xoá phụ đề',
                icon: Icons.delete_outline,
                destructive: true,
                onTap: () => _manyAction('delete'),
              ),
          ],
        ),
      ],
    );
  }

  /// A subtitle file, or the result file of the computer: told apart by
  /// what is in it.
  Future<void> _importAny() async {
    final picked = await FilePicker.pickFiles(type: FileType.any);
    final path = picked.isEmpty ? null : picked.first.path;
    if (path == null || !mounted) return;
    if (path.toLowerCase().endsWith('.json')) {
      if (await importResultsFile(context, path: path) > 0) await _reload();
    } else {
      await _importSrtEntry(path: path);
    }
  }

  Future<void> _openLibraryMenu() => showGroupedActions(
    context,
    header: GroupedSheetHeader(
      title: 'Kho phụ đề',
      subtitle: '${_web?.length ?? 0} bộ · ${_size(_bytes)}',
    ),
    groups: [
      GroupedActionSection(
        title: 'Thêm',
        items: [
          GroupedActionItem(
            label: 'Nhập phụ đề từ file…',
            icon: Icons.file_open_outlined,
            subtitle: '.srt, .vtt, .ass hoặc file .json từ máy tính',
            onTap: _importAny,
          ),
        ],
      ),
      GroupedActionSection(
        title: 'Dung lượng & dọn dẹp',
        items: [
          if (_web?.isNotEmpty ?? false)
            GroupedActionItem(
              label: 'Dọn phụ đề trùng / 0 dòng',
              icon: Icons.cleaning_services_outlined,
              onTap: () => _runQuickCleanup(_web ?? const []),
            ),
          GroupedActionItem(
            label: 'Âm thanh lưu riêng',
            icon: Icons.audio_file_outlined,
            value: _size(_audio.values.fold<int>(0, (sum, n) => sum + n)),
            onTap: () => Navigator.push(
              context,
              MaterialPageRoute<void>(
                builder: (_) => const RetainedAudioScreen(),
              ),
            ).then((_) => _reload()),
          ),
          GroupedActionItem(
            label: 'Tình trạng tải về',
            icon: Icons.download_done,
            onTap: () => Navigator.push(
              context,
              MaterialPageRoute<void>(builder: (_) => const DownloadsScreen()),
            ),
          ),
        ],
      ),
      GroupedActionSection(
        title: 'Hiển thị',
        items: [
          GroupedActionItem(
            label: 'Kho tag',
            icon: Icons.label_outline,
            onTap: _openSharedTagCatalog,
          ),
          GroupedActionItem(
            label: 'Thông báo nổi ở dưới',
            icon: appSettings.bottomNotifications
                ? Icons.notifications_active_outlined
                : Icons.notifications_off_outlined,
            value: appSettings.bottomNotifications ? 'Đang bật' : 'Đang tắt',
            onTap: () => toggleBottomNotifications(context),
          ),
        ],
      ),
    ],
  );

  PreferredSizeWidget _appBar(List<SubsInfo>? web) {
    if (_picking) {
      final chosen = _pickedEntries;
      final saved = _pickedBookmarks;
      final hasTags =
          chosen.any((s) => s.tags.isNotEmpty) ||
          saved.any((b) => b.tags.isNotEmpty);
      final canResume = chosen.any(
        (s) =>
            s.page.startsWith('http') &&
            s.canResume &&
            ActiveWork.find(s.id) == null,
      );
      final running = chosen.any((s) => ActiveWork.find(s.id) != null);
      return selectionBar(
        context,
        count: _picked.length,
        onDone: () => setState(_clearSelection),
        onAll: _picked.isEmpty ? null : _selectAllVisible,
        actions: [
          if (_picked.isEmpty)
            Tooltip(
              message: 'Chọn tất cả',
              child: TextButton.icon(
                onPressed: _selectAllVisible,
                icon: const Icon(Icons.select_all),
                label: const Text('Chọn tất cả'),
              ),
            ),
          if (!running && hasTags)
            IconButton(
              tooltip: 'Xoá tag',
              icon: const Icon(Icons.label_off_outlined),
              onPressed: () => _removeBatchTags(chosen, saved),
            ),
          if (chosen.isNotEmpty || saved.isNotEmpty)
            IconButton(
              tooltip: 'Làm lại nhanh',
              icon: const Icon(Icons.replay),
              onPressed: () => _openQuickRedoSheet(chosen, saved: saved),
            ),
          if (canResume)
            IconButton(
              tooltip: 'Làm tiếp',
              icon: const Icon(Icons.play_arrow),
              onPressed: () => _manyAction('resume'),
            ),
          if (running)
            IconButton(
              tooltip: 'Ưu tiên',
              icon: const Icon(Icons.keyboard_double_arrow_up),
              onPressed: () => _manyAction('prefer'),
            ),
          if (running)
            IconButton(
              tooltip: 'Dừng',
              icon: const Icon(Icons.stop),
              onPressed: () => _manyAction('stop'),
            ),
          IconButton(
            tooltip: 'Thêm',
            icon: const Icon(Icons.more_vert),
            onPressed: _picked.isEmpty ? null : _openSelectionActions,
          ),
        ],
      );
    }
    return AppBar(
      title: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            widget.desktop ? 'Kho phụ đề' : 'Trang đã lưu',
          ),
          if (_entries.isNotEmpty)
            Text(
              '${_entries.length} mục · ${web?.length ?? 0} bộ phụ đề',
              style: Theme.of(context).textTheme.labelSmall,
            ),
        ],
      ),
      actions: [
        if (_entries.isNotEmpty) ...[
          IconButton(
            tooltip: 'Chọn nhiều',
            icon: const Icon(Icons.checklist),
            onPressed: () => setState(() => _selectionMode = true),
          ),
        ],
        IconButton(
          tooltip: 'Tuỳ chọn kho',
          icon: const Icon(Icons.more_vert),
          onPressed: _openLibraryMenu,
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final web = _web;
    return PopScope(
      canPop: !_picking,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) setState(_clearSelection);
      },
      child: Scaffold(
        appBar: _appBar(web),
        body: web == null && _loadError != null
            ? ListView(children: [const WorkCard(), _errorNotice(_loadError!)])
            : web == null
            ? ListView(
                children: const [
                  WorkCard(),
                  Padding(
                    padding: EdgeInsets.all(24),
                    child: Center(child: CircularProgressIndicator()),
                  ),
                ],
              )
            : _entries.isEmpty &&
                  _videos.isEmpty &&
                  _orphanAudio.isEmpty &&
                  ActiveWork.current.value == null &&
                  _loadError == null &&
                  _audioError == null
            ? RefreshIndicator(
                onRefresh: _reload,
                child: ListView(
                  children: [
                    _subtitleFilterRow(),
                    const WorkCard(),
                    const Padding(
                      padding: EdgeInsets.all(32),
                      child: Text(
                        'Chưa có trang lưu hay phụ đề nào.',
                        textAlign: TextAlign.center,
                      ),
                    ),
                  ],
                ),
              )
            : RefreshIndicator(
                onRefresh: _reload,
                child: Builder(
                  builder: (context) {
                    final rows = _rows();
                    return Column(
                      children: [
                        _searchHeader(),
                        _selectedTagsBar(),
                        Expanded(
                          child: MediaBrowser(
                            rows: rows,
                            fitCardHeight: true,
                            screen: 'saved',
                            key: const PageStorageKey('bookmark-list'),
                            controller: _scroll,
                          ),
                        ),
                      ],
                    );
                  },
                ),
              ),
      ),
    );
  }
}

class _Section extends StatelessWidget {
  const _Section(this.text);
  final String text;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
    child: Text(
      text,
      style: TextStyle(
        color: Theme.of(context).colorScheme.primary,
        fontWeight: FontWeight.w600,
      ),
    ),
  );
}
