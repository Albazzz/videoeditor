import '../widgets/media_browser.dart';
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../widgets/session_retry.dart';
import '../services/active_work.dart';
import '../services/audio_source.dart';
import '../services/open_page.dart';
import '../services/pc_link_refresh.dart';
import '../widgets/activity_icon.dart';
import '../models/cue.dart';
import '../models/subtitle_file.dart';
import '../services/app_settings.dart';
import '../services/batch_retranslate.dart';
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
import '../widgets/subtitle_pipeline_progress.dart';
import '../widgets/session_progress.dart';
import '../services/translator.dart';
import '../services/translation_reports.dart';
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
import '../widgets/subtitle_details.dart';
import '../widgets/context_approval_sheet.dart';
import '../widgets/live_summary_sheet.dart';
import '../services/subtitle_revision.dart';
import '../widgets/subtitle_import.dart';
import '../widgets/subtitle_revision.dart';

bool _canOpen(String page) => page.startsWith('http') || isMediaPage(page);
bool _canSend(SubsInfo s) =>
    !s.imported &&
    (s.page.startsWith('http') || isCloudPage(s.page) || s.lines > 0);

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
    this.includeBookmarks = false,
    this.desktop = false,
    this.deferHeavy = false,
    this.source = const SubtitleLibrarySource(),
  });

  final int visit;
  final bool includeBookmarks, desktop, deferHeavy;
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

  /// Subtitles picked for an action on several at once.
  final _picked = <String>{};
  bool get _picking => _picked.isNotEmpty;
  Timer? _soon;
  Timer? _searchDebounce;
  final _searchFocus = FocusNode();
  bool _showSuggestions = false;
  String _filter = 'all';
  String _ratingFilter = 'all';
  String _sort = 'recent';
  final _selectedTags = <String>{};
  List<({String key, String label, int count})> _cachedTagStats = const [];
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
  }

  @override
  void dispose() {
    SubtitleStore.changes.removeListener(_changedSoon);
    ActiveWork.stopped.removeListener(_restate);
    RetainedAudioStore.changes.removeListener(_changedSoon);
    Bookmarks.pictureChanges.removeListener(_changedSoon);
    Bookmarks.changes.removeListener(_changedSoon);
    ActiveWork.all.removeListener(_changedSoon);
    _soon?.cancel();
    _searchDebounce?.cancel();
    _searchFocus.dispose();
    _scroll.dispose();
    _search.dispose();
    super.dispose();
  }

  void _rebuildLibraryCaches() {
    final counts = <String, int>{};
    final labels = <String, String>{};
    void addTagsFrom(Iterable<String> tags, Set<String>? outKeys) {
      final seenInEntry = <String>{};
      for (final raw in tags) {
        final clean = raw.trim();
        if (clean.isEmpty) continue;
        final key = clean.toLowerCase();
        labels.putIfAbsent(key, () => clean);
        outKeys?.add(key);
        if (seenInEntry.add(key)) {
          counts[key] = (counts[key] ?? 0) + 1;
        }
      }
    }

    if (widget.includeBookmarks) {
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
        addTagsFrom(e.tags, tagKeys);
        final rawText = [
          e.title,
          e.page,
          e.folder,
          ...e.subtitles.map((s) => '${s.title} ${s.page} ${s.source}'),
          ...e.tags,
        ].join(' ').toLowerCase();
        index[e.id] = (
          text: rawText,
          compact: rawText.replaceAll(RegExp(r'[-_\s]+'), ''),
          tagKeys: tagKeys,
        );
        final cleanTitle = e.title.trim();
        if (cleanTitle.isNotEmpty &&
            titleSeen.add(cleanTitle.toLowerCase())) {
          final lowerTitle = cleanTitle.toLowerCase();
          titlePool.add((
            title: cleanTitle,
            lower: lowerTitle,
            compact: lowerTitle.replaceAll(RegExp(r'[-_\s]+'), ''),
          ));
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
    } else {
      final web = _web ?? const <SubsInfo>[];
      for (final s in web) {
        addTagsFrom(s.tags, null);
      }
      _entryIndex = const {};
      _titleSuggestionsPool = const [];
      _statusCounts = (
        all: web.length + _videos.length,
        subtitles: web.length,
        unclassified:
            web.where((s) => (_folderOf[s.id] ?? '').isEmpty).length +
            _videos.length,
        audio:
            web.where((s) => _audio.containsKey(s.id)).length +
            _videos
                .where(
                  (v) => _audio.containsKey('file:${v.$1.file.absolute.path}'),
                )
                .length +
            _orphanAudio.length,
      );
    }

    final keys = counts.keys.toList()
      ..sort((a, b) {
        final c = (counts[b] ?? 0).compareTo(counts[a] ?? 0);
        if (c != 0) return c;
        return labels[a]!.compareTo(labels[b]!);
      });
    _tagLabelByKey = labels;
    _cachedTagStats = [
      for (final k in keys) (key: k, label: labels[k]!, count: counts[k]!),
    ];
    _recomputeVisibleEntries();
  }

  bool _matchesRating(int rating) => switch (_ratingFilter) {
    '5' || '4' || '3' || '2' || '1' => rating == int.parse(_ratingFilter),
    'unrated' => rating == 0,
    _ => true,
  };

  void _recomputeVisibleEntries() {
    if (!widget.includeBookmarks) {
      _cachedVisibleEntries = const [];
      return;
    }
    final words = _query
        .trim()
        .toLowerCase()
        .split(RegExp(r'\s+'))
        .where((w) => w.isNotEmpty)
        .toList();
    final compactWords = [for (final w in words) w.replaceAll('-', '')];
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
      if (widget.includeBookmarks) {
        _bookmarks = [
          for (final b in _bookmarks)
            movedUrls.contains(Bookmarks.key(b.url))
                ? b.copyWith(folder: folder)
                : b,
        ];
        _entries = mergeSavedLibrary(_bookmarks, _web ?? const [], _folderOf);
      }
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
      if (widget.includeBookmarks && a.page.startsWith('http')) {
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
    var gotBookmarks = !widget.includeBookmarks;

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
      if (!widget.includeBookmarks) return const <Bookmark>[];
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
      if (!widget.includeBookmarks) return const <String>[];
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
      if (widget.includeBookmarks) {
        _bookmarks = bookmarks;
        _folders = folders;
        _entries = mergeSavedLibrary(_bookmarks, web, _folderOf);
        _picked.removeWhere((id) => !_entries.any((e) => e.id == id));
      } else {
        _picked.removeWhere((id) => !web.any((s) => s.id == id));
      }
      _recomputeOrphanAudio();
      _rebuildLibraryCaches();
    });
    StartupMetrics.instance.markSavedLibraryReady(
      itemCount: widget.includeBookmarks ? _entries.length : web.length,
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
      final counts = await Future.wait([
        for (final item in items)
          src.loadVideoCues(item).then((c) {
            _videoTranslated[item.file.absolute.path] = c.any(
              (line) => line.source.isEmpty || line.source != line.text,
            );
            return c.length;
          }),
      ]);
      if (!mounted) return;
      setState(() {
        _videos = [
          for (var i = 0; i < items.length; i++) (items[i], counts[i]),
        ];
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
    Future<bool> Function(BuildContext dialogContext)? onRelisten,
  }) async {
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => _SubtitleView(
          title: title,
          subtitle: subtitle,
          cues: cues,
          saved: saved,
          item: item,
          hasSavedAudio: hasSavedAudio,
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
        await del(id);
      } on MissingPluginException {
        // Headless unit tests without path_provider cannot resolve audio dirs.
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
    if (clearPickedOnSuccess) setState(_picked.clear);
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
        final latest = await SubtitleStore.load(current.id) ?? current;
        final nextTitle = !latest.userTitled && meta.suggestedTitle.isNotEmpty
            ? meta.suggestedTitle
            : latest.title;
        final nextTags = mergeFilmTags(latest.tags, meta.suggestedTags);
        current = latest.withMetadata(
          filmContext: meta.filmContext,
          title: nextTitle,
          tags: nextTags,
        );
        await SubtitleStore.save(current);
        ActiveWork.find(current.id)?.session.applySummaryMetadata(meta);
        if (current.page.startsWith('http')) {
          await Bookmarks.applyAiMetadata(
            current.page,
            suggestedTitle: !latest.userTitled ? meta.suggestedTitle : '',
            suggestedTags: nextTags,
          );
        }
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
      setState(_picked.clear);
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
        if (_canOpen(b.url)) b.url,
      for (final s in targets)
        if (_canOpen(s.page)) s.page,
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
        if (mounted && targets.length > 1) setState(_picked.clear);
      case 'retranslate':
        if (retranslateTargets.length == 1) {
          await _retranslateSaved(retranslateTargets.single);
        } else {
          await _retranslateMany(retranslateTargets);
          if (mounted) setState(_picked.clear);
        }
      case 'relisten':
        await _relistenMany(relistenTargets);
      case 'restore':
        await _restoreOldLines(targets.single.id);
      case 'fresh':
        if (targets.length == 1 && _canOpen(targets.single.page)) {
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
              if (_canOpen(s.page)) s,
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
          setState(_picked.clear);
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
      case 'picture':
        await editStoredPicture(
          context,
          Bookmarks.subtitlePictureKey(s.id),
          fallbackKey: s.page,
        );
        if (mounted) setState(() {});
      case 'view':
        await _view(s);
      case 'pc':
        await sendToPc(context, [s], chooseMode: true);
      case 'pcfile':
        await exportJobsFile(context, [s], chooseMode: true);
      case 'open':
        requestOpenPage(s.page);
      case 'resume':
        _resume(s);
      case 'retitle':
        await _retitleWithAi([s]);
      case 'retranslate':
        await _retranslateSaved(s);
      case 'relisten':
        await _relistenSaved(s);
      case 'quick_redo':
        await _openQuickRedoSheet([s]);
      case 'tags':
        await _editTagsFor(sub: s);
        return;
      case 'edit_link':
        await _editVideoLinkFor(sub: s);
        return;
      case 'prefer':
        final session = ActiveWork.find(s.id)?.session;
        if (session != null) session.preferred = !session.preferred;
      case 'stop':
        await ActiveWork.stop(ActiveWork.find(s.id)?.session);
        await _reload();
      case 'restart':
        if (await restartSubtitles(context, s, lines: s.lines)) await _reload();
      case 'folder':
        final folder = await pickFolder(
          context,
          current: _folderOf[s.id] ?? '',
        );
        if (folder == null) return;
        await Bookmarks.moveSubtitles([s.id], folder);
        _applyFolderLocal([s.id], const [], folder);
        return;
      case 'rename':
        final name = await askText(context, 'Đổi tên', initial: s.title);
        if (name == null || name.isEmpty) return;
        final latest = await SubtitleStore.load(s.id);
        if (latest == null) return;
        await SubtitleStore.save(latest.withTitle(name, userTitled: true));
        await _reload();
      case 'audio':
        if (!mounted) return;
        final deleted = await _confirmAndDeleteAudioScope(
          scopeTitle: '"${_name(s)}"',
          audioIds: [s.id],
          itemCount: 1,
        );
        if (!deleted) return;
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

  Future<void> _retitleWithAi(List<SubsInfo> chosen) async {
    final films = [
      for (final s in chosen)
        if (s.lines > 0) s,
    ];
    if (films.isEmpty) {
      toast(context, 'Các mục đã chọn chưa có câu gốc để làm lại tiêu đề & tag');
      return;
    }
    if (!BatchRetranslate.canSummarize) {
      toast(
        context,
        'Chưa có nguồn/API key tóm tắt. Chọn nguồn tóm tắt trong Cài đặt dịch',
      );
      return;
    }
    final hasUserTitle = films.any((s) => s.userTitled);
    var replaceTags = true;
    var overwriteUserTitle = false;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialog) => AlertDialog(
          title: Text(
            films.length == 1
                ? 'AI làm lại tiêu đề & tag?'
                : 'AI làm lại tiêu đề & tag cho ${films.length} phim?',
          ),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'Giữ nguyên phụ đề đã có; AI sẽ đọc lời thoại để tạo lại '
                'tiêu đề chuẩn, tag và tóm tắt bối cảnh phim.',
              ),
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                value: replaceTags,
                onChanged: (v) => setDialog(() => replaceTags = v ?? true),
                title: const Text('Thay tag cũ bằng tag AI mới'),
              ),
              if (hasUserTitle)
                CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  value: overwriteUserTitle,
                  onChanged: (v) =>
                      setDialog(() => overwriteUserTitle = v ?? false),
                  title: const Text('Ghi đè cả tiêu đề đã đặt tay'),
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
              child: const Text('Làm lại'),
            ),
          ],
        ),
      ),
    );
    if (ok != true || !mounted) return;
    final added = BatchRetranslate.enqueueRetitle(
      [for (final s in films) s.id],
      replaceTags: replaceTags,
      overwriteUserTitle: overwriteUserTitle,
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
          : 'Đã xếp $added phim để AI làm lại tiêu đề & tag (chạy nền)',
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
    if (!appSettings.useCloud) {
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
      onFilmDone: (id, error) {
        if (error == null || !mounted) return;
        final name = films.where((s) => s.id == id).map(_name).firstOrNull;
        toast(context, 'Chưa dịch lại "${name ?? id}": $error');
      },
    );
    setState(_picked.clear);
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

  List<SubsInfo> get _pickedEntries => widget.includeBookmarks
      ? _entries
            .where((e) => _picked.contains(e.id))
            .expand((e) => e.subtitles)
            .toList()
      : (_web ?? const <SubsInfo>[])
            .where((s) => _picked.contains(s.id))
            .toList();

  List<Bookmark> get _pickedBookmarks => [
    for (final e in _entries)
      if (_picked.contains(e.id)) ?e.bookmark,
  ];

  void _toggle(String id) => setState(() {
    if (!_picked.remove(id)) _picked.add(id);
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
        if (mounted) setState(_picked.clear);
        return;
      case 'retranslate':
        await _retranslateMany(chosen);
        return;
      case 'cleanup':
        await _runQuickCleanup(chosen, scopeTitle: 'Các mục đã chọn');
        setState(_picked.clear);
        return;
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
          widget.includeBookmarks
              ? _entries
                    .where((e) => _picked.contains(e.id) && _canOpen(e.page))
                    .map((e) => e.page)
                    .toList()
              : {
                  ...saved.map((b) => b.url),
                  for (final s in chosen)
                    if (_canOpen(s.page)) s.page,
                }.toList(),
        );
      case 'folder':
        final folder = await pickFolder(context);
        if (folder == null) return;
        final subIds = [for (final s in chosen) s.id];
        final urls = [for (final b in saved) b.url];
        await Bookmarks.moveSubtitles(subIds, folder);
        await Bookmarks.moveMany(urls, folder);
        if (!mounted) return;
        _picked.clear();
        _applyFolderLocal(subIds, urls, folder);
        return;
      case 'audio':
        final withAudio = widget.includeBookmarks
            ? _entries
                  .where((e) => _picked.contains(e.id))
                  .expand(_entryAudioIds)
                  .toSet()
                  .toList()
            : [
                for (final s in chosen)
                  if (_audio.containsKey(s.id)) s.id,
              ];
        final itemCount = widget.includeBookmarks
            ? _entries
                  .where(
                    (e) =>
                        _picked.contains(e.id) && _entryAudioIds(e).isNotEmpty,
                  )
                  .length
            : withAudio.length;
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
        final cloudAudioIds = widget.includeBookmarks
            ? [
                for (final e in _entries)
                  if (_picked.contains(e.id) && isCloudPage(e.page))
                    ..._entryAudioIds(e),
              ]
            : [
                for (final s in chosen)
                  if (isCloudPage(s.page) && _audio.containsKey(s.id)) s.id,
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
                (!widget.includeBookmarks ||
                    _entries
                        .where((e) => e.bookmark?.url == b.url)
                        .every((e) => e.subtitles.isEmpty)))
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
    setState(_picked.clear);
    await _reload();
  }

  Future<void> _folderAction(
    String folder,
    String action, {
    List<SavedLibraryEntry>? scopeEntries,
    List<SubsInfo>? scopeSubs,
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
        if (widget.includeBookmarks) {
          final targets =
              scopeEntries ??
              _visibleEntries.where((e) => e.folder == folder).toList();
          for (final e in targets) {
            _picked.add(e.id);
          }
        } else {
          final targets =
              scopeSubs ??
              (_web ?? const <SubsInfo>[])
                  .where((s) => (_folderOf[s.id] ?? '') == folder)
                  .toList();
          for (final s in targets) {
            _picked.add(s.id);
          }
        }
      });
      return;
    } else if (action == 'inspect_audio') {
      final targets =
          scopeEntries ??
          _visibleEntries.where((e) => e.folder == folder).toList();
      await _inspectGroupAudio(folder, targets);
      return;
    } else if (action == 'delete_audio') {
      if (widget.includeBookmarks) {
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
      } else {
        final targets =
            scopeSubs ??
            (_web ?? const <SubsInfo>[])
                .where((s) => (_folderOf[s.id] ?? '') == folder)
                .toList();
        final audioIds = {
          for (final s in targets)
            if ((_audio[s.id] ?? 0) > 0) s.id,
        }.toList();
        await _confirmAndDeleteAudioScope(
          scopeTitle: _scopeLabel(folder),
          audioIds: audioIds,
          itemCount: audioIds.length,
        );
      }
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
      for (final s in subs) {
        final latest = await SubtitleStore.load(s.id);
        if (latest != null) {
          await SubtitleStore.save(latest.withTags(normalized));
        }
        ActiveWork.find(s.id)?.session.tags = normalized;
      }
      if (b != null) {
        await Bookmarks.update(b.url, tags: normalized);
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
    final picked = await _pickRatingDialog(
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
    final picked = await _pickRatingDialog(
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
      setState(_picked.clear);
      await _reload(includeVideos: false);
    }
  }

  Future<void> _renameCard({
    SavedLibraryEntry? entry,
    SubsInfo? sub,
    required String currentTitle,
  }) async {
    final name = await askText(context, 'Đổi tên', initial: currentTitle);
    if (name == null || name.trim().isEmpty || !mounted) return;
    await _applyCardMetadata(entry: entry, sub: sub, title: name);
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
    final res = await showDialog<
      ({String title, String folder, List<String> tags, int rating})
    >(
      context: context,
      builder: (_) => _QuickInfoDialog(
        initialTitle: currentTitle,
        initialFolder: folders.contains(currentFolder) ? currentFolder : '',
        folders: folders,
        initialTags: currentTags,
        initialRating: currentRating,
        suggestions: [for (final t in _cachedTagStats) t.label],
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
    final imported = await importSubtitleFile(context);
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

    await showGroupedActions(
      context,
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
          actionLabel: 'Sửa nhanh',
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
            icon: rating > 0 ? Icons.star_rounded : Icons.star_outline_rounded,
            active: rating > 0,
            onTap: () => _editRatingFor(
              entry: entry,
              sub: primarySub,
              currentRating: rating,
            ),
          ),
          items: [
            GroupedActionItem(
              label: 'Tên',
              icon: Icons.drive_file_rename_outline,
              value: title,
              onTap: () =>
                  _renameCard(entry: entry, sub: primarySub, currentTitle: title),
            ),
            GroupedActionItem(
              label: 'Tag',
              icon: Icons.label_outline,
              value: tags.isEmpty ? 'Chưa có' : tags.join(', '),
              onTap: () => _editTagsFor(entry: entry, sub: primarySub),
            ),
            if (subs.any((s) => s.lines > 0)) ...[
              GroupedActionItem(
                label: 'AI làm lại tiêu đề & tag',
                icon: Icons.auto_awesome,
                onTap: () => subs.length == 1
                    ? _retitleWithAi(subs)
                    : _chooseSubtitle(entry!, 'retitle'),
              ),
              GroupedActionItem(
                label: 'Dịch lại sang tiếng Việt',
                icon: Icons.translate,
                onTap: () => subs.length == 1
                    // Ngoại lệ E6: 1 phim mở bảng xem trước & hoàn tác giống trong Chi tiết phụ đề.
                    ? _retranslateSaved(subs.single)
                    : _retranslateMany(subs),
              ),
            ],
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
  }

  Future<void> _chooseSubtitle(SavedLibraryEntry e, String action) async {
    final choices = e.subtitles
        .where(
          (s) => switch (action) {
            'resume' => s.canResume && ActiveWork.find(s.id) == null,
            'retitle' || 'retranslate' => s.lines > 0,
            'relisten' => _audio.containsKey(s.id) && !s.imported,
            'stop' || 'prefer' => ActiveWork.find(s.id) != null,
            'audio' => _audio.containsKey(s.id),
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
    if (action == 'cleanup_entry') {
      await _runQuickCleanup(e.subtitles, scopeTitle: e.title);
      return;
    }
    if (action == 'pick_delete_subs') {
      await _pickDeleteEntrySubs(e);
      return;
    }
    if (action == 'quick_redo') {
      await _openQuickRedoSheet(
        e.subtitles,
        saved: e.bookmark == null ? const [] : [e.bookmark!],
      );
      return;
    }
    if (action == 'page:tags') {
      await _editTagsFor(entry: e);
      return;
    }
    if (action == 'page:edit_link') {
      await _editVideoLinkFor(entry: e);
      return;
    }
    if (!action.startsWith('page:')) {
      await _chooseSubtitle(e, action);
      return;
    }
    final b = e.bookmark;
    switch (action) {
      case 'page:newtab':
        requestOpenPages([e.page]);
      case 'page:picture':
        await editStoredPicture(
          context,
          b?.url ?? Bookmarks.subtitlePictureKey(e.subtitles.first.id),
          fallbackKey: e.page,
        );
      case 'page:rename':
        if (b == null) {
          await _chooseSubtitle(e, 'rename');
          return;
        }
        final name = await askText(context, 'Đổi tên', initial: e.title);
        if (name == null || name.trim().isEmpty) return;
        await Bookmarks.rename(b.url, name, userTitled: true);
      case 'page:folder':
        final folder = await pickFolder(context, current: e.folder);
        if (folder == null) return;
        final subIds = e.subtitles.map((s) => s.id).toList();
        if (b != null) await Bookmarks.move(b.url, folder);
        await Bookmarks.moveSubtitles(subIds, folder);
        if (mounted) _applyFolderLocal(subIds, [if (b != null) b.url], folder);
        return;
      case 'page:save':
        final place = await askBookmarkPlace(context, e.title, page: e.page);
        if (place == null) return;
        await Bookmarks.add(e.page, place.$1, folder: place.$2);
        await Bookmarks.moveSubtitles(e.subtitles.map((s) => s.id), place.$2);
        if (place.$2.isNotEmpty) _expanded.add(place.$2);
      case 'page:remove':
        if (b != null) {
          await Bookmarks.moveSubtitles(e.subtitles.map((s) => s.id), e.folder);
          await Bookmarks.remove(b.url);
        }
      case 'page:audio':
        final orphans = _entryOrphanAudio[e.id] ?? const <RetainedAudio>[];
        if (!await _confirmAndDeleteAudioScope(
          scopeTitle: '"${e.title}"',
          audioIds: [for (final a in orphans) a.videoId],
          itemCount: orphans.isEmpty ? 0 : 1,
        )) {
          return;
        }
        return;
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
    _picked.clear();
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
    final web = !widget.desktop && _canOpen(s.page);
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
              if (_picking ||
                  !(entry?.subtitles.any((sub) => sub.canResume) ??
                      s.canResume)) {
                return const SizedBox.shrink();
              }
              return SizedBox(
                height: 36,
                child: TextButton(
                  style: TextButton.styleFrom(padding: EdgeInsets.zero),
                  onPressed: () => entry != null && entry.subtitles.length > 1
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
    List<SubsInfo>? scopeSubs,
  }) {
    final open =
        _expanded.contains(folder) ||
        widget.includeBookmarks && _query.trim().isNotEmpty;
    final unit = widget.includeBookmarks ? 'mục' : 'phụ đề';
    return FolderGroupHeader(
      expanded: open,
      title: folder,
      subtitle: _groupSubtitle(count, withAudio, audioBytes, unit),
      onTap: () => setState(() {
        if (!_expanded.remove(folder)) _expanded.add(folder);
      }),
      actions: widget.includeBookmarks
          ? _groupMenu(folder, scopeEntries ?? const [], withAudio)
          : PopupMenuButton<String>(
              tooltip: 'Sửa thư mục',
              onSelected: (v) => _folderAction(folder, v, scopeSubs: scopeSubs),
              itemBuilder: (_) => [
                const PopupMenuItem(
                  value: 'pick',
                  child: Text('Chọn cả thư mục'),
                ),
                if (withAudio > 0)
                  const PopupMenuItem(
                    value: 'delete_audio',
                    child: Text('Xoá âm thanh của nhóm'),
                  ),
                const PopupMenuItem(value: 'rename', child: Text('Đổi tên')),
                const PopupMenuItem(
                  value: 'delete',
                  child: Text('Xoá thư mục'),
                ),
              ],
            ),
    );
  }

  Widget _videoRow(VideoItem item, int count) {
    Future<void> openVideo() async {
      final cues = await VideoLibrary.loadCues(item);
      if (!mounted) return;
      await _open(
        title: item.name,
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
        title: Text(item.name, maxLines: 2, overflow: TextOverflow.ellipsis),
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
      if (widget.includeBookmarks) ('subtitles', _statusLabel('subtitles')),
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
    builder: (ctx) => _TagFilterSheet(
      stats: _cachedTagStats,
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
    ),
  );

  Widget _tagChips(List<String> tags) {
    if (tags.isEmpty) return const SizedBox.shrink();
    final shown = tags.take(5).toList();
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
                      final key = t.toLowerCase();
                      if (!_selectedTags.remove(key)) {
                        _selectedTags.add(key);
                      }
                      _recomputeVisibleEntries();
                    }),
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                decoration: BoxDecoration(
                  color: _selectedTags.contains(t.toLowerCase())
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
    final existingPool = [for (final t in _cachedTagStats) t.label];
    final savedTags = await showDialog<List<String>>(
      context: context,
      builder: (_) => _TagEditDialog(
        initialTags: initial,
        suggestions: existingPool,
      ),
    );
    if (savedTags == null || !mounted) return;
    await _applyCardMetadata(entry: entry, sub: sub, tags: savedTags);
  }

  Future<void> _editBatchTags(
    List<SubsInfo> chosen,
    List<Bookmark> saved,
  ) async {
    final existingTags = normalizeFilmTags([
      for (final b in saved) ...b.tags,
      for (final s in chosen) ...s.tags,
    ]);
    final delta = await showDialog<(List<String> add, Set<String> remove)>(
      context: context,
      builder: (_) => _BatchTagEditDialog(existingTags: existingTags),
    );
    if (delta == null) return;
    final (toAdd, removeSelection) = delta;
    if (toAdd.isEmpty && removeSelection.isEmpty) return;

    List<String> applyDelta(List<String> current) => mergeFilmTags([
      for (final t in current)
        if (!removeSelection.contains(t.toLowerCase())) t,
    ], toAdd);

    for (final s in chosen) {
      final latest = await SubtitleStore.load(s.id);
      if (latest == null) continue;
      final next = applyDelta(latest.tags);
      await SubtitleStore.save(latest.withTags(next));
      ActiveWork.find(s.id)?.session.tags = next;
    }
    if (saved.isNotEmpty) {
      await Bookmarks.updateTagsMany(
        saved.map((b) => b.url),
        applyDelta,
      );
    }
    if (mounted) {
      setState(_picked.clear);
      await _reload(includeVideos: false);
    }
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
      builder: (_) => _VideoLinkDialog(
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

  List<SavedLibraryEntry> get _visibleEntries =>
      widget.includeBookmarks ? _cachedVisibleEntries : const [];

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
    final raw = _search.text.trim().toLowerCase();
    if (raw.isEmpty) return const SizedBox.shrink();
    final compactRaw = raw.replaceAll('-', '');

    final tagMatches = <({String key, String label, int count})>[];
    for (final t in _cachedTagStats) {
      if (_selectedTags.contains(t.key)) continue;
      final lower = t.label.toLowerCase();
      if (lower.contains(raw) ||
          lower.replaceAll(RegExp(r'[-_\s]+'), '').contains(compactRaw)) {
        tagMatches.add(t);
        if (tagMatches.length >= 4) break;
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

    if (tagMatches.isEmpty && titleMatches.isEmpty) {
      return const SizedBox.shrink();
    }

    final colors = Theme.of(context).colorScheme;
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
          if (tagMatches.isNotEmpty) ...[
            Wrap(
              spacing: 6,
              runSpacing: 4,
              children: [
                for (final t in tagMatches)
                  ActionChip(
                    avatar: const Icon(Icons.label_outline, size: 15),
                    label: Text('${t.label} (${t.count})'),
                    onPressed: () {
                      _searchDebounce?.cancel();
                      _search.clear();
                      setState(() {
                        _selectedTags.add(t.key);
                        _query = '';
                        _showSuggestions = false;
                        _recomputeVisibleEntries();
                      });
                    },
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
      hint: 'Tìm tên, mã, tag, link hoặc thư mục',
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

  MediaRows _mergedRows() {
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
      () => const PcWorkCard(),
      () => const _ActiveCard(),
      () => const _RevisionJobsCards(),
      () => const _StoppedCards(),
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
    final videos = _videos
        .where(
          (v) =>
              v.$1.name.toLowerCase().contains(qLower) &&
              (_filter != 'audio' ||
                  _audio.containsKey('file:${v.$1.file.absolute.path}')),
        )
        .toList();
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

  /// Rows of the list, built only as they scroll into view.
  MediaRows _rows(List<SubsInfo> web) {
    if (widget.includeBookmarks) return _mergedRows();
    web = web
        .where(
          (s) =>
              _matchesRating(s.rating) &&
              (_selectedTags.isEmpty ||
                  _selectedTags.every(
                    s.tags.map((t) => t.trim().toLowerCase()).contains,
                  )) &&
              switch (_filter) {
                'unclassified' => (_folderOf[s.id] ?? '').isEmpty,
                'audio' => _audio.containsKey(s.id),
                _ => true,
              },
        )
        .toList();
    if (_sort == 'rating_desc') {
      web.sort((a, b) {
        final byRating = b.rating.compareTo(a.rating);
        return byRating != 0 ? byRating : b.updated.compareTo(a.updated);
      });
    }
    final videos = _videos
        .where(
          (v) =>
              _filter != 'audio' ||
              _audio.containsKey('file:${v.$1.file.absolute.path}'),
        )
        .toList();
    final rows = MediaRows([
      _subtitleFilterRow,
      () => const PcWorkCard(),
      () => const _ActiveCard(),
      () => const _RevisionJobsCards(),
      () => const _StoppedCards(),
    ]);
    if (web.isNotEmpty) {
      rows
        ..add(() => const _Section('Từ web'))
        ..add(
          () => const Padding(
            padding: EdgeInsets.fromLTRB(16, 0, 16, 4),
            child: Text(
              'Bấm để mở trang · giữ lâu để chọn nhiều · ⋯ để xem, sửa',
              style: TextStyle(fontSize: 12),
            ),
          ),
        );
      final byFolder = <String, List<SubsInfo>>{};
      final top = <SubsInfo>[];
      for (final s in web) {
        final f = _folderOf[s.id];
        if (f == null || f.isEmpty) {
          top.add(s);
        } else {
          byFolder.putIfAbsent(f, () => []).add(s);
        }
      }
      for (final folder in byFolder.keys.toList()..sort()) {
        final list = byFolder[folder]!;
        final ids = {
          for (final s in list)
            if ((_audio[s.id] ?? 0) > 0) s.id,
        };
        final bytes = ids.fold<int>(0, (sum, id) => sum + (_audio[id] ?? 0));
        rows.add(
          () => _folderRow(
            folder,
            list.length,
            withAudio: ids.length,
            audioBytes: bytes,
            scopeSubs: list,
          ),
        );
        if (_expanded.contains(folder)) {
          for (final s in list) {
            rows.card(
              () => FolderGroupEntry(last: s == list.last, child: _webRow(s)),
            );
          }
        }
      }
      if (top.isNotEmpty) {
        final ids = {
          for (final s in top)
            if ((_audio[s.id] ?? 0) > 0) s.id,
        };
        final bytes = ids.fold<int>(0, (sum, id) => sum + (_audio[id] ?? 0));
        final topOpen = !_collapsed.contains('');
        rows.add(
          () => FolderGroupHeader(
            title: 'Chưa phân loại',
            subtitle: _groupSubtitle(top.length, ids.length, bytes, 'phụ đề'),
            expanded: topOpen,
            isUnclassified: true,
            onTap: () => setState(() {
              if (!_collapsed.remove('')) _collapsed.add('');
            }),
            actions: PopupMenuButton<String>(
              tooltip: 'Thao tác nhóm',
              onSelected: (v) => _folderAction('', v, scopeSubs: top),
              itemBuilder: (_) => [
                const PopupMenuItem(value: 'pick', child: Text('Chọn cả nhóm')),
                if (ids.isNotEmpty)
                  const PopupMenuItem(
                    value: 'delete_audio',
                    child: Text('Xoá âm thanh của nhóm'),
                  ),
              ],
            ),
          ),
        );
        if (topOpen) {
          for (final s in top) {
            rows.card(
              () => FolderGroupEntry(last: s == top.last, child: _webRow(s)),
            );
          }
        }
      }
    }
    if (videos.isNotEmpty) {
      rows.add(() => const _Section('Video trong Thư viện'));
      for (final (item, count) in videos) {
        rows.card(
          () =>
              IgnorePointer(ignoring: _picking, child: _videoRow(item, count)),
        );
      }
    }
    if (web.isEmpty && videos.isEmpty) {
      rows.add(
        () => const ListTile(title: Text('Chưa có phụ đề trong mục này')),
      );
    }
    return rows;
  }

  Future<void> _openSelectionActions() async {
    final chosen = _pickedEntries;
    final saved = _pickedBookmarks;
    if (chosen.isEmpty && saved.isEmpty) return;
    final hasAudio =
        chosen.any((s) => _audio.containsKey(s.id)) ||
        (widget.includeBookmarks &&
            _entries.any(
              (e) => _picked.contains(e.id) && _entryAudioIds(e).isNotEmpty,
            ));
    final openUrls = widget.includeBookmarks
        ? _entries
              .where((e) => _picked.contains(e.id) && _canOpen(e.page))
              .map((e) => e.page)
              .toList()
        : {
            ...saved.map((b) => b.url),
            for (final s in chosen)
              if (_canOpen(s.page)) s.page,
          }.toList();
    final removableBookmarks = widget.includeBookmarks
        ? [
            for (final e in _entries)
              if (_picked.contains(e.id) &&
                  e.bookmark != null &&
                  e.subtitles.isEmpty &&
                  !isCloudPage(e.bookmark!.url))
                e.bookmark!,
          ]
        : const <Bookmark>[];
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
          title: 'Làm lại',
          items: [
            if (chosen.any((s) => s.lines > 0)) ...[
              GroupedActionItem(
                label: 'AI làm lại tiêu đề & tag',
                icon: Icons.auto_awesome,
                onTap: () => _manyAction('retitle'),
              ),
              GroupedActionItem(
                label: 'Dịch lại',
                icon: Icons.translate,
                onTap: () => _manyAction('retranslate'),
              ),
            ],
          ],
        ),
        GroupedActionSection(
          title: 'Thông tin',
          items: [
            GroupedActionItem(
              label: 'Gắn / sửa tag hàng loạt…',
              icon: Icons.label_outline,
              onTap: () => _manyAction('tags'),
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

  PreferredSizeWidget _appBar(List<SubsInfo>? web) {
    if (_picking) {
      final chosen = _pickedEntries;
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
        onDone: () => setState(_picked.clear),
        onAll: () => setState(
          () => _picked.addAll(
            widget.includeBookmarks
                ? _visibleEntries.map((e) => e.id)
                : [for (final s in web ?? const <SubsInfo>[]) s.id],
          ),
        ),
        actions: [
          if (chosen.isNotEmpty || _pickedBookmarks.isNotEmpty)
            IconButton(
              tooltip: 'Làm lại nhanh',
              icon: const Icon(Icons.replay),
              onPressed: () =>
                  _openQuickRedoSheet(chosen, saved: _pickedBookmarks),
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
            onPressed: _openSelectionActions,
          ),
        ],
      );
    }
    return AppBar(
      title: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            widget.includeBookmarks && !widget.desktop
                ? 'Trang đã lưu'
                : 'Kho phụ đề',
          ),
          if (widget.includeBookmarks
              ? _entries.isNotEmpty
              : web != null && web.isNotEmpty)
            Text(
              widget.includeBookmarks
                  ? '${_entries.length} mục · ${web?.length ?? 0} bộ phụ đề'
                  : '${web!.length} phim · ${_size(_bytes)}',
              style: Theme.of(context).textTheme.labelSmall,
            ),
        ],
      ),
      actions: [
        if (widget.includeBookmarks
            ? _entries.isNotEmpty
            : web != null && web.isNotEmpty) ...[
          if (web != null && web.isNotEmpty)
            IconButton(
              tooltip: 'Dọn nhanh phụ đề',
              icon: const Icon(Icons.cleaning_services_outlined),
              onPressed: () => _runQuickCleanup(web),
            ),
          IconButton(
            tooltip: 'Chọn nhiều',
            icon: const Icon(Icons.checklist),
            onPressed: () => setState(
              () => _picked.add(
                widget.includeBookmarks ? _entries.first.id : web!.first.id,
              ),
            ),
          ),
        ],
        ListenableBuilder(
          listenable: appSettings,
          builder: (context, _) => IconButton(
            tooltip: appSettings.bottomNotifications
                ? 'Đang bật thông báo nổi ở dưới (chạm để tắt)'
                : 'Đang tắt thông báo nổi ở dưới (chạm để bật)',
            icon: Icon(
              appSettings.bottomNotifications
                  ? Icons.notifications_active_outlined
                  : Icons.notifications_off_outlined,
            ),
            onPressed: () => toggleBottomNotifications(context),
          ),
        ),
        IconButton(
          tooltip: 'Nhập file phụ đề (.srt, .vtt, .ass)',
          icon: const Icon(Icons.subtitles_outlined),
          onPressed: () => _importSrtEntry(),
        ),
        IconButton(
          tooltip: 'Nhập phụ đề từ máy tính (file .json)',
          icon: const Icon(Icons.download_for_offline_outlined),
          onPressed: () async {
            if (await importResultsFile(context) > 0) await _reload();
          },
        ),
        IconButton(
          tooltip: 'Tình trạng tải về',
          icon: const Icon(Icons.download_done),
          onPressed: () => Navigator.push(
            context,
            MaterialPageRoute(builder: (_) => const DownloadsScreen()),
          ),
        ),
        IconButton(
          tooltip: 'Âm thanh lưu riêng',
          icon: const Icon(Icons.audio_file_outlined),
          onPressed: () => Navigator.push(
            context,
            MaterialPageRoute(builder: (_) => const RetainedAudioScreen()),
          ).then((_) => _reload()),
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
        if (!didPop) setState(_picked.clear);
      },
      child: Scaffold(
        appBar: _appBar(web),
        body: web == null && _loadError != null
            ? Center(
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(Icons.error_outline, size: 42),
                      const SizedBox(height: 12),
                      Text(_loadError!, textAlign: TextAlign.center),
                      const SizedBox(height: 16),
                      FilledButton.icon(
                        onPressed: _reload,
                        icon: const Icon(Icons.refresh),
                        label: const Text('Thử lại'),
                      ),
                    ],
                  ),
                ),
              )
            : web == null
            ? const Center(child: CircularProgressIndicator())
            : widget.includeBookmarks &&
                  _entries.isEmpty &&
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
            : !widget.includeBookmarks &&
                  web.isEmpty &&
                  _videos.isEmpty &&
                  ActiveWork.current.value == null
            ? const Center(
                child: Padding(
                  padding: EdgeInsets.all(32),
                  child: Text(
                    'Chưa có phụ đề nào.\n'
                    'Phụ đề tạo khi xem web hoặc xem video trong Thư viện '
                    'sẽ được lưu ở đây.',
                    textAlign: TextAlign.center,
                  ),
                ),
              )
            : RefreshIndicator(
                onRefresh: _reload,
                child: Builder(
                  builder: (context) {
                    final rows = _rows(web);
                    return Column(
                      children: [
                        if (widget.includeBookmarks) ...[
                          _searchHeader(),
                          _selectedTagsBar(),
                        ] else
                          _selectedTagsBar(),
                        Expanded(
                          child: MediaBrowser(
                            rows: rows,
                            screen: widget.includeBookmarks
                                ? 'saved'
                                : 'subtitles',
                            key: PageStorageKey(
                              widget.includeBookmarks
                                  ? 'bookmark-list'
                                  : 'subtitle-library-list',
                            ),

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

class _SubtitleView extends StatefulWidget {
  const _SubtitleView({
    required this.title,
    required this.subtitle,
    required this.cues,
    required this.onDelete,
    this.saved,
    this.item,
    this.hasSavedAudio = false,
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
  final Future<bool> Function(BuildContext dialogContext)? onRelisten;

  @override
  State<_SubtitleView> createState() => _SubtitleViewState();
}

class _SubtitleViewState extends State<_SubtitleView> {
  late String title = widget.title;
  late List<Cue> cues = widget.cues;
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
    final picked = await _pickRatingDialog(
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

  Future<void> _retitleWithAi() async {
    final s = saved;
    if (s == null) return;
    if (!BatchRetranslate.canSummarize) {
      toast(
        context,
        'Chưa có nguồn/API key tóm tắt. Chọn nguồn tóm tắt trong Cài đặt dịch',
      );
      return;
    }
    var replaceTags = true;
    var overwriteUserTitle = false;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialog) => AlertDialog(
          title: const Text('AI làm lại tiêu đề & tag?'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'Giữ nguyên các câu phụ đề; AI sẽ đọc lời thoại để tạo lại '
                'tiêu đề chuẩn, tag và tóm tắt bối cảnh phim.',
              ),
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                value: replaceTags,
                onChanged: (v) => setDialog(() => replaceTags = v ?? true),
                title: const Text('Thay tag cũ bằng tag AI mới'),
              ),
              if (s.userTitled)
                CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  value: overwriteUserTitle,
                  onChanged: (v) =>
                      setDialog(() => overwriteUserTitle = v ?? false),
                  title: const Text('Ghi đè cả tiêu đề đã đặt tay'),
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
              child: const Text('Làm lại'),
            ),
          ],
        ),
      ),
    );
    if (ok != true || !mounted) return;
    final added = BatchRetranslate.enqueueRetitle(
      [s.id],
      replaceTags: replaceTags,
      overwriteUserTitle: overwriteUserTitle,
      onFilmDone: (_, error) async {
        if (!mounted) return;
        if (error != null) {
          toast(context, 'Chưa làm lại tiêu đề & tag: $error');
          return;
        }
        final updated = await SubtitleStore.load(s.id);
        if (!mounted || updated == null) return;
        setState(() {
          saved = updated;
          if (updated.title.isNotEmpty) title = updated.title;
        });
        toast(context, 'Đã cập nhật tiêu đề & tag');
      },
    );
    if (added == 0 && mounted) {
      toast(context, 'Phim này đang trong hàng chờ xử lý');
    } else if (mounted) {
      toast(context, 'AI đang làm lại tiêu đề & tag…');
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
        ActiveWork.find(id)?.session.applySummaryMetadata(meta);
        if (saved != null) {
          final latest = await SubtitleStore.load(saved!.id) ?? saved!;
          final nextTitle =
              !latest.userTitled && meta.suggestedTitle.isNotEmpty
              ? meta.suggestedTitle
              : latest.title;
          final nextTags = mergeFilmTags(latest.tags, meta.suggestedTags);
          final updated = latest.withMetadata(
            filmContext: meta.filmContext,
            title: nextTitle,
            tags: nextTags,
          );
          await _store(updated);
          if (updated.page.startsWith('http')) {
            await Bookmarks.applyAiMetadata(
              updated.page,
              suggestedTitle: !latest.userTitled ? meta.suggestedTitle : '',
              suggestedTags: nextTags,
            );
          }
        } else if (widget.item != null) {
          final state = await VideoLibrary.loadSubtitleState(widget.item!);
          final nextTags = mergeFilmTags(
            state?.tags ?? const [],
            meta.suggestedTags,
          );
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
    final canRestart = s != null && _canOpen(s.page);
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
                    _canOpen(s.page)) {
                  Navigator.popUntil(context, (r) => r.isFirst);
                } else if (result == SubtitleResumeResult.started ||
                    result == SubtitleResumeResult.alreadyRunning) {
                  Navigator.pop(context);
                }
              },
            ),
          if (_canOpen(s?.page ?? ''))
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
          if ((saved?.untranslated ?? 0) > 0)
            MaterialBanner(
              content: Text(
                '${saved!.untranslated} câu chưa dịch (lỗi hoặc quá lâu lúc '
                'làm). Dịch lại bằng ${Translator.label}?',
              ),
              actions: [
                TextButton(
                  // Only the lines that failed, never the whole film.
                  onPressed: () => _revise(onlyMissing: true),
                  child: const Text('Dịch lại'),
                ),
              ],
            ),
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
              onTap: saved == null && widget.item == null ? null : _lineActions,
            ),
          ),
        ],
      ),
    );
  }
}

/// All independent video pipelines, including those whose pages were closed.
class _ActiveCard extends StatelessWidget {
  const _ActiveCard();
  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
    valueListenable: ActiveWork.all,
    builder: (context, works, _) => Column(
      children: [
        for (final work in works.where((work) => !work.hidden))
          _WorkCard(work: work),
      ],
    ),
  );
}

class _WorkCard extends StatelessWidget {
  const _WorkCard({required this.work});
  final ActiveWork work;
  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: work.session,
    builder: (context, _) {
      final session = work.session;
      return Card(
        margin: const EdgeInsets.fromLTRB(12, 12, 12, 4),
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  ActivityIcon(session: session, title: work.title),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      work.title,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  IconButton(
                    tooltip: session.preferred
                        ? 'Bỏ ưu tiên phim này'
                        : 'Ưu tiên phim này',
                    isSelected: session.preferred,
                    icon: const Icon(Icons.keyboard_double_arrow_up),
                    selectedIcon: const Icon(
                      Icons.keyboard_double_arrow_up,
                      color: Colors.orange,
                    ),
                    onPressed: () => session.preferred = !session.preferred,
                  ),
                  IconButton(
                    tooltip: 'Xem tóm tắt',
                    icon: const Icon(Icons.summarize_outlined),
                    onPressed: () => showLiveFilmSummarySheet(
                      context,
                      session,
                      title: work.title,
                    ),
                  ),
                  IconButton(
                    tooltip: 'Xem tiến trình',
                    icon: const Icon(Icons.info_outline),
                    onPressed: () => showSessionProgress(
                      context,
                      session,
                      title: work.title,
                    ),
                  ),
                  TextButton(
                    onPressed: () => ActiveWork.stop(session),
                    child: const Text('Dừng dịch'),
                  ),
                ],
              ),
              if (canSendWorkToPc(work))
                TextButton.icon(
                  icon: const Icon(Icons.devices, size: 18),
                  label: const Text('Chuyển sang máy tính'),
                  onPressed: () => unawaited(sendActiveWorkToPc(context, work)),
                ),
              if (session.canFetchMissingAudio &&
                  (work.saver?.page.startsWith('http') ?? false))
                TextButton.icon(
                  icon: const Icon(Icons.open_in_browser),
                  label: const Text('Lấy âm thanh còn thiếu từ web'),
                  onPressed: () async {
                    final page = work.saver!.page;
                    final dur = session.duration;
                    final lang = session.language;
                    await ActiveWork.stop(session);
                    if (!context.mounted) return;
                    if (Platform.isWindows ||
                        Platform.isLinux ||
                        Platform.isMacOS) {
                      final fresh = await openFilmWindow(context, page, dur);
                      if (fresh != null && context.mounted) {
                        await AudioSource(
                          fresh.src,
                          fresh.headers,
                          duration: fresh.duration > 0 ? fresh.duration : dur,
                          language: lang,
                        ).remember(work.id);
                        final saved = await SubtitleStore.load(work.id);
                        if (saved != null) {
                          await SubtitleStore.save(saved.forSource(fresh.src));
                        }
                        if (context.mounted) {
                          await resumeStoredSubtitles(context, work.id);
                        }
                      }
                    } else {
                      requestResume(page);
                    }
                  },
                ),
              SessionRetryButton(session: session),
              Text(session.languageNotice),
              SubtitlePipelineProgress(session: session),
              Text(
                '${session.stage} · ${session.cues.length} dòng',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ],
          ),
        ),
      );
    },
  );
}

/// Work the user stopped: what was made is kept, and it can carry on.
class _StoppedCards extends StatelessWidget {
  const _StoppedCards();

  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
    valueListenable: ActiveWork.stopped,
    builder: (context, works, _) => Column(
      children: [
        if (works.length > 1)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 8, 0),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '${works.length} phim chờ làm tiếp',
                  style: Theme.of(context).textTheme.titleSmall,
                ),
                Wrap(
                  spacing: 4,
                  children: [
                    if (works.any(
                      (w) => w.page.startsWith('http') || isCloudPage(w.page),
                    ))
                      TextButton.icon(
                        icon: const Icon(Icons.devices, size: 18),
                        label: const Text('Chuyển tất cả sang máy tính'),
                        onPressed: () => unawaited(
                          sendStoppedWorksToPc(
                            context,
                            works
                                .where(
                                  (w) =>
                                      w.page.startsWith('http') ||
                                      isCloudPage(w.page),
                                )
                                .toList(),
                          ),
                        ),
                      ),
                    TextButton.icon(
                      icon: const Icon(Icons.play_arrow),
                      label: const Text('Làm tiếp tất cả'),
                      onPressed: () => unawaited(
                        resumeManySubtitles(context, [
                          for (final w in works) (id: w.id, page: w.page),
                        ]),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        for (final w in works)
          Card(
            margin: const EdgeInsets.fromLTRB(12, 8, 12, 0),
            child: ListTile(
              leading: Icon(
                w.waiting ? Icons.hourglass_top : Icons.pause_circle_outline,
              ),
              title: Text(
                '${w.waiting ? 'Đang chờ' : 'Đã dừng'}: ${w.title}',
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
              subtitle: Text(w.label),
              trailing: Wrap(
                spacing: 4,
                children: [
                  if (w.page.startsWith('http') || isCloudPage(w.page))
                    IconButton(
                      tooltip: 'Chuyển sang máy tính làm từ đầu',
                      icon: const Icon(Icons.devices),
                      onPressed: () =>
                          unawaited(sendStoppedWorksToPc(context, [w])),
                    ),
                  TextButton(
                    onPressed: () => resumeStoredSubtitles(context, w.id),
                    child: const Text('Làm tiếp'),
                  ),
                  IconButton(
                    tooltip: 'Ẩn khỏi danh sách',
                    icon: const Icon(Icons.close),
                    onPressed: () => ActiveWork.forgetStopped(w.id),
                  ),
                ],
              ),
            ),
          ),
      ],
    ),
  );
}

/// Persistent background "Dịch lại" jobs so users can track progress,
/// reopen drafts, cancel, or retry even after leaving the modal or switching tabs.
class _RevisionJobsCards extends StatelessWidget {
  const _RevisionJobsCards();

  @override
  Widget build(BuildContext context) {
    final manager = SubtitleRevisionManager.instance;
    return ListenableBuilder(
      listenable: manager,
      builder: (context, _) {
        final jobs = manager.jobs;
        if (jobs.isEmpty) return const SizedBox.shrink();
        return Column(
          children: [
            for (final job in jobs)
              Card(
                margin: const EdgeInsets.fromLTRB(12, 8, 12, 0),
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 12, 12, 12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Icon(
                            job.running
                                ? Icons.translate
                                : job.applied
                                ? Icons.check_circle_outline
                                : Icons.edit_note_outlined,
                            size: 20,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              'Dịch lại: ${job.title.isEmpty ? job.videoId : job.title}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: Theme.of(context).textTheme.titleSmall,
                            ),
                          ),
                          if (!job.running)
                            IconButton(
                              tooltip: 'Bỏ nháp',
                              icon: const Icon(Icons.close, size: 18),
                              onPressed: () =>
                                  unawaited(manager.dismiss(job.videoId)),
                            ),
                        ],
                      ),
                      const SizedBox(height: 6),
                      if (job.running) ...[
                        LinearProgressIndicator(
                          value: job.total > 0 ? job.fraction : null,
                        ),
                        const SizedBox(height: 4),
                        Text('Đang dịch lại ${job.done}/${job.total} câu…'),
                      ] else if (job.error != null)
                        Text(
                          job.error!,
                          style: TextStyle(
                            color: Theme.of(context).colorScheme.error,
                          ),
                        )
                      else if (job.paused && job.hasIncomplete)
                        Text(
                          'Tạm dừng ở ${job.translatedCount}/${job.total} câu',
                        )
                      else
                        Text(
                          job.applied
                              ? 'Đã áp dụng bản dịch mới (${job.draft?.before.length ?? 0} câu)'
                              : 'Bản nháp sẵn sàng (${job.draft?.before.length ?? 0} câu · Chờ áp dụng)',
                        ),
                      const SizedBox(height: 6),
                      Wrap(
                        spacing: 8,
                        children: [
                          TextButton(
                            onPressed: () async {
                              final saved = await SubtitleStore.load(
                                job.videoId,
                              );
                              if (!context.mounted) return;
                              await showSubtitleRevision(
                                context,
                                videoId: job.videoId,
                                language: job.language,
                                title: job.title,
                                filmContext:
                                    saved?.filmContext ?? job.filmContext,
                                all: job.scope == 'all',
                                onlyMissing: job.scope == 'missing',
                                currentCues: () => List.of(
                                  ActiveWork.find(job.videoId)?.session.cues ??
                                      saved?.cues ??
                                      job.before,
                                ),
                                onContextChanged: (text) async {
                                  final latest =
                                      await SubtitleStore.load(job.videoId) ??
                                      saved;
                                  if (latest != null) {
                                    await SubtitleStore.save(
                                      latest.withContext(text),
                                    );
                                  }
                                  ActiveWork.find(
                                    job.videoId,
                                  )?.session.editContext(text);
                                },
                                onApply: (next) async {
                                  final latest =
                                      await SubtitleStore.load(job.videoId) ??
                                      saved;
                                  if (latest != null) {
                                    await SubtitleStore.save(
                                      latest.withCues(next),
                                    );
                                  }
                                  ActiveWork.find(
                                    job.videoId,
                                  )?.session.applyCues(next);
                                },
                              );
                            },
                            child: Text(
                              job.running ? 'Xem tiến trình' : 'Mở bản nháp',
                            ),
                          ),
                          if (job.running)
                            TextButton(
                              onPressed: () =>
                                  unawaited(manager.cancel(job.videoId)),
                              child: const Text('Huỷ'),
                            )
                          else if (job.hasIncomplete)
                            TextButton(
                              onPressed: () =>
                                  unawaited(manager.retry(job.videoId)),
                              child: const Text('Thử lại'),
                            ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
          ],
        );
      },
    );
  }
}

class _TagEditDialog extends StatefulWidget {
  const _TagEditDialog({
    required this.initialTags,
    required this.suggestions,
  });

  final List<String> initialTags;
  final List<String> suggestions;

  @override
  State<_TagEditDialog> createState() => _TagEditDialogState();
}

class _TagEditDialogState extends State<_TagEditDialog> {
  late final _tags = List<String>.of(widget.initialTags);
  final _controller = TextEditingController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _addInput() {
    final parsed = _controller.text
        .split(RegExp(r'[,;|]+'))
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty);
    setState(() {
      final merged = mergeFilmTags(_tags, parsed);
      _tags
        ..clear()
        ..addAll(merged);
      _controller.clear();
    });
  }

  @override
  Widget build(BuildContext context) {
    final currentLower = {for (final t in _tags) t.toLowerCase()};
    final suggestions = [
      for (final candidate in widget.suggestions)
        if (!currentLower.contains(candidate.toLowerCase())) candidate,
    ];
    return AlertDialog(
      title: const Text('Gắn / sửa tag'),
      content: SizedBox(
        width: double.maxFinite,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (_tags.isEmpty)
                const Text('Chưa có tag nào.')
              else
                Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  children: [
                    for (var i = 0; i < _tags.length; i++)
                      InputChip(
                        label: Text(_tags[i]),
                        onDeleted: () => setState(() => _tags.removeAt(i)),
                      ),
                  ],
                ),
              const SizedBox(height: 12),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _controller,
                      decoration: const InputDecoration(
                        hintText: 'Nhập tag (phân cách bằng dấu phẩy)',
                        border: OutlineInputBorder(),
                      ),
                      onSubmitted: (_) => _addInput(),
                    ),
                  ),
                  const SizedBox(width: 8),
                  IconButton.filledTonal(
                    tooltip: 'Thêm tag',
                    icon: const Icon(Icons.add),
                    onPressed: _addInput,
                  ),
                ],
              ),
              if (suggestions.isNotEmpty) ...[
                const SizedBox(height: 12),
                Text(
                  'Chọn nhanh tag có sẵn:',
                  style: Theme.of(context).textTheme.labelMedium,
                ),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  children: [
                    for (final s in suggestions.take(24))
                      ActionChip(
                        label: Text(s),
                        onPressed: () => setState(() {
                          final merged = mergeFilmTags(_tags, [s]);
                          _tags
                            ..clear()
                            ..addAll(merged);
                        }),
                      ),
                  ],
                ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Huỷ'),
        ),
        FilledButton(
          onPressed: () {
            if (_controller.text.trim().isNotEmpty) _addInput();
            Navigator.pop(context, List<String>.of(_tags));
          },
          child: const Text('Lưu'),
        ),
      ],
    );
  }
}

class _BatchTagEditDialog extends StatefulWidget {
  const _BatchTagEditDialog({required this.existingTags});

  final List<String> existingTags;

  @override
  State<_BatchTagEditDialog> createState() => _BatchTagEditDialogState();
}

class _BatchTagEditDialogState extends State<_BatchTagEditDialog> {
  final _addCtrl = TextEditingController();
  final _removeSelection = <String>{};

  @override
  void dispose() {
    _addCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Gắn / sửa tag hàng loạt'),
      content: SizedBox(
        width: double.maxFinite,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              TextField(
                controller: _addCtrl,
                decoration: const InputDecoration(
                  labelText: 'Thêm tag mới (cách nhau dấu phẩy)',
                  border: OutlineInputBorder(),
                ),
              ),
              if (widget.existingTags.isNotEmpty) ...[
                const SizedBox(height: 12),
                Text(
                  'Chạm tag để gỡ khỏi các mục đã chọn:',
                  style: Theme.of(context).textTheme.labelMedium,
                ),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  children: [
                    for (final t in widget.existingTags)
                      FilterChip(
                        label: Text(t),
                        selected: _removeSelection.contains(t.toLowerCase()),
                        onSelected: (sel) => setState(() {
                          final k = t.toLowerCase();
                          if (sel) {
                            _removeSelection.add(k);
                          } else {
                            _removeSelection.remove(k);
                          }
                        }),
                      ),
                  ],
                ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Huỷ'),
        ),
        FilledButton(
          onPressed: () {
            final toAdd = normalizeFilmTags(
              _addCtrl.text.split(RegExp(r'[,;|]+')).map((e) => e.trim()),
            );
            Navigator.pop(context, (toAdd, Set<String>.of(_removeSelection)));
          },
          child: const Text('Áp dụng'),
        ),
      ],
    );
  }
}

class _VideoLinkDialog extends StatefulWidget {
  const _VideoLinkDialog({
    required this.initialPage,
    required this.initialSource,
    required this.showSourceField,
  });

  final String initialPage;
  final String initialSource;
  final bool showSourceField;

  @override
  State<_VideoLinkDialog> createState() => _VideoLinkDialogState();
}

class _VideoLinkDialogState extends State<_VideoLinkDialog> {
  late final _pageCtrl = TextEditingController(text: widget.initialPage);
  late final _sourceCtrl = TextEditingController(text: widget.initialSource);
  String? _errorText;

  @override
  void dispose() {
    _pageCtrl.dispose();
    _sourceCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Sửa link video'),
      content: SizedBox(
        width: double.maxFinite,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              controller: _pageCtrl,
              autocorrect: false,
              keyboardType: TextInputType.url,
              decoration: InputDecoration(
                labelText: 'Địa chỉ trang web',
                hintText: 'https://…',
                errorText: _errorText,
                border: const OutlineInputBorder(),
              ),
            ),
            if (widget.showSourceField) ...[
              const SizedBox(height: 12),
              TextField(
                controller: _sourceCtrl,
                autocorrect: false,
                keyboardType: TextInputType.url,
                decoration: const InputDecoration(
                  labelText: 'Link luồng video (tuỳ chọn)',
                  hintText: 'Để trống để xoá link luồng cũ',
                  border: OutlineInputBorder(),
                ),
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Huỷ'),
        ),
        FilledButton(
          onPressed: () {
            final nextPage = _pageCtrl.text.trim();
            final uri = Uri.tryParse(nextPage);
            final validHttp =
                uri != null &&
                {'http', 'https'}.contains(uri.scheme.toLowerCase()) &&
                uri.host.isNotEmpty;
            if (!validHttp && !isMediaPage(nextPage)) {
              setState(
                () => _errorText = 'Nhập link hợp lệ (http:// hoặc https://)',
              );
              return;
            }
            Navigator.pop(context, (nextPage, _sourceCtrl.text.trim()));
          },
          child: const Text('Lưu'),
        ),
      ],
    );
  }
}

class _TagFilterSheet extends StatefulWidget {
  const _TagFilterSheet({
    required this.stats,
    required this.selectedTags,
    required this.onToggle,
    required this.onClear,
  });

  final List<({String key, String label, int count})> stats;
  final Set<String> selectedTags;
  final ValueChanged<String> onToggle;
  final VoidCallback onClear;

  @override
  State<_TagFilterSheet> createState() => _TagFilterSheetState();
}

class _TagFilterSheetState extends State<_TagFilterSheet> {
  final _filterCtrl = TextEditingController();

  @override
  void dispose() {
    _filterCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final q = _filterCtrl.text.trim().toLowerCase();
    final tags = q.isEmpty
        ? widget.stats
        : [
            for (final t in widget.stats)
              if (t.label.toLowerCase().contains(q)) t,
          ];
    final size = MediaQuery.sizeOf(context);
    final bottomInset = MediaQuery.viewInsetsOf(context).bottom;
    final available = (size.height * 0.78 - bottomInset).clamp(220.0, 620.0);

    return SafeArea(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 560),
        child: SizedBox(
          height: widget.stats.length > 5 ? available : null,
          child: Padding(
            padding: EdgeInsets.fromLTRB(16, 4, 16, 16 + bottomInset),
            child: Column(
              mainAxisSize: widget.stats.length > 5
                  ? MainAxisSize.max
                  : MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        'Lọc theo tag (${widget.stats.length})',
                        style: Theme.of(context).textTheme.titleMedium,
                      ),
                    ),
                    TextButton(
                      onPressed: widget.selectedTags.isEmpty
                          ? null
                          : () {
                              widget.onClear();
                              setState(() {});
                            },
                      child: const Text('Xoá lọc'),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                ClearableField(
                  controller: _filterCtrl,
                  hint: 'Tìm tag…',
                  prefixIcon: const Icon(Icons.search),
                  onChanged: (_) => setState(() {}),
                ),
                const SizedBox(height: 8),
                if (widget.stats.isEmpty)
                  const Padding(
                    padding: EdgeInsets.symmetric(vertical: 24),
                    child: Text(
                      'Chưa có tag nào trong thư viện.',
                      textAlign: TextAlign.center,
                    ),
                  )
                else if (tags.isEmpty)
                  const Padding(
                    padding: EdgeInsets.symmetric(vertical: 24),
                    child: Text(
                      'Không tìm thấy tag phù hợp.',
                      textAlign: TextAlign.center,
                    ),
                  )
                else if (widget.stats.length > 5)
                  Expanded(
                    child: ListView.builder(
                      itemCount: tags.length,
                      itemBuilder: (_, i) {
                        final tag = tags[i];
                        final selected = widget.selectedTags.contains(tag.key);
                        return CheckboxListTile(
                          value: selected,
                          onChanged: (_) {
                            widget.onToggle(tag.key);
                            setState(() {});
                          },
                          title: Text(
                            tag.label,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          subtitle: Text('${tag.count} phim'),
                          controlAffinity: ListTileControlAffinity.leading,
                          dense: true,
                        );
                      },
                    ),
                  )
                else
                  Flexible(
                    child: ListView.builder(
                      shrinkWrap: true,
                      itemCount: tags.length,
                      itemBuilder: (_, i) {
                        final tag = tags[i];
                        final selected = widget.selectedTags.contains(tag.key);
                        return CheckboxListTile(
                          value: selected,
                          onChanged: (_) {
                            widget.onToggle(tag.key);
                            setState(() {});
                          },
                          title: Text(
                            tag.label,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          subtitle: Text('${tag.count} phim'),
                          controlAffinity: ListTileControlAffinity.leading,
                          dense: true,
                        );
                      },
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}


class _StarRatingRow extends StatelessWidget {
  const _StarRatingRow({
    required this.rating,
    required this.onChanged,
  });

  final int rating;
  final ValueChanged<int> onChanged;

  @override
  Widget build(BuildContext context) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      for (var star = 1; star <= 5; star++)
        IconButton(
          tooltip: '$star sao',
          padding: const EdgeInsets.symmetric(horizontal: 2),
          constraints: const BoxConstraints(minWidth: 36, minHeight: 36),
          onPressed: () => onChanged(rating == star ? 0 : star),
          icon: Icon(
            star <= rating ? Icons.star_rounded : Icons.star_outline_rounded,
            size: 30,
            color: star <= rating
                ? Colors.amber
                : Theme.of(context).colorScheme.outline,
          ),
        ),
    ],
  );
}

Future<int?> _pickRatingDialog(
  BuildContext context, {
  required String title,
  required int initialRating,
}) {
  var value = normalizeFilmRating(initialRating);
  return showDialog<int>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setDialog) => AlertDialog(
        title: const Text('Chấm điểm phim'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (title.trim().isNotEmpty) ...[
              Text(
                title.trim(),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(ctx).textTheme.bodyMedium,
              ),
              const SizedBox(height: 12),
            ],
            Center(
              child: _StarRatingRow(
                rating: value,
                onChanged: (next) => setDialog(() => value = next),
              ),
            ),
            const SizedBox(height: 6),
            Center(
              child: Text(
                value > 0 ? '$value/5 sao' : 'Chưa chấm điểm',
                style: Theme.of(ctx).textTheme.labelLarge,
              ),
            ),
          ],
        ),
        actions: [
          if (value > 0)
            TextButton(
              onPressed: () => setDialog(() => value = 0),
              child: const Text('Bỏ chấm'),
            ),
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Huỷ'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, value),
            child: const Text('Lưu'),
          ),
        ],
      ),
    ),
  );
}

class _QuickInfoDialog extends StatefulWidget {
  const _QuickInfoDialog({
    required this.initialTitle,
    required this.initialFolder,
    required this.folders,
    required this.initialTags,
    required this.initialRating,
    required this.suggestions,
  });

  final String initialTitle;
  final String initialFolder;
  final List<String> folders;
  final List<String> initialTags;
  final int initialRating;
  final List<String> suggestions;

  @override
  State<_QuickInfoDialog> createState() => _QuickInfoDialogState();
}

class _QuickInfoDialogState extends State<_QuickInfoDialog> {
  late final TextEditingController _titleCtrl;
  late final TextEditingController _tagsCtrl;
  late String _folder;
  late int _rating;

  @override
  void initState() {
    super.initState();
    _titleCtrl = TextEditingController(text: widget.initialTitle);
    _tagsCtrl = TextEditingController(text: widget.initialTags.join(', '));
    _folder = widget.initialFolder;
    _rating = normalizeFilmRating(widget.initialRating);
  }

  @override
  void dispose() {
    _titleCtrl.dispose();
    _tagsCtrl.dispose();
    super.dispose();
  }

  List<String> _parseTags(String text) =>
      normalizeFilmTags(text.split(RegExp(r'[,;\n]')));

  void _toggleSuggestion(String label) {
    final current = _parseTags(_tagsCtrl.text);
    final key = label.toLowerCase();
    final idx = current.indexWhere((t) => t.toLowerCase() == key);
    if (idx >= 0) {
      current.removeAt(idx);
    } else {
      current.add(label);
    }
    setState(() => _tagsCtrl.text = current.join(', '));
  }

  @override
  Widget build(BuildContext context) {
    final activeKeys = {
      for (final t in _parseTags(_tagsCtrl.text)) t.toLowerCase(),
    };
    return AlertDialog(
      title: const Text('Sửa nhanh thông tin'),
      content: SizedBox(
        width: double.maxFinite,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              TextField(
                controller: _titleCtrl,
                decoration: const InputDecoration(
                  labelText: 'Tên phim',
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 12),
              DropdownButtonFormField<String>(
                initialValue: _folder,
                isExpanded: true,
                decoration: const InputDecoration(
                  labelText: 'Thư mục',
                  border: OutlineInputBorder(),
                ),
                items: [
                  const DropdownMenuItem(
                    value: '',
                    child: Text('Chưa phân loại'),
                  ),
                  for (final f in widget.folders)
                    DropdownMenuItem(
                      value: f,
                      child: Text(f, overflow: TextOverflow.ellipsis),
                    ),
                ],
                onChanged: (v) => setState(() => _folder = v ?? ''),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _tagsCtrl,
                onChanged: (_) => setState(() {}),
                decoration: const InputDecoration(
                  labelText: 'Tag (cách nhau dấu phẩy)',
                  border: OutlineInputBorder(),
                ),
              ),
              if (widget.suggestions.isNotEmpty) ...[
                const SizedBox(height: 8),
                Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  children: [
                    for (final tag in widget.suggestions.take(12))
                      FilterChip(
                        label: Text(tag),
                        selected: activeKeys.contains(tag.toLowerCase()),
                        onSelected: (_) => _toggleSuggestion(tag),
                      ),
                  ],
                ),
              ],
              const SizedBox(height: 12),
              Row(
                children: [
                  const Text('Điểm đánh giá:'),
                  const Spacer(),
                  Text(
                    _rating > 0 ? '$_rating/5 sao' : 'Chưa chấm',
                    style: Theme.of(context).textTheme.labelMedium,
                  ),
                ],
              ),
              _StarRatingRow(
                rating: _rating,
                onChanged: (next) => setState(() => _rating = next),
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Huỷ'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(context, (
            title: _titleCtrl.text.trim(),
            folder: _folder,
            tags: _parseTags(_tagsCtrl.text),
            rating: _rating,
          )),
          child: const Text('Lưu'),
        ),
      ],
    );
  }
}
