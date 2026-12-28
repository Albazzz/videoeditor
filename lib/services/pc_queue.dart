import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'audio_feed.dart';
import 'audio_source.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../models/cue.dart';
import 'active_work.dart';
import 'ai_metadata.dart';
import 'app_log.dart';
import 'app_settings.dart';
import 'ai_work.dart';
import 'bookmarks.dart';
import 'pc_link_refresh.dart';
import 'full_audio_download.dart';
import 'pc_sync.dart';
import 'retained_audio.dart';
import 'subtitle_session.dart';
import 'subtitle_store.dart';
import 'translator.dart';
import 'openrouter_translator.dart';

/// What the computer does with a film.
enum PcRunMode {
  /// Fetch what is missing, hear it, translate it.
  make,

  /// Throw the lines away and hear the film again (from the audio kept,
  /// fetching only what is missing).
  redo,

  /// Keep the lines heard; translate them all again.
  retranslate,

  /// Keep all lines; regenerate AI title, tags, and film context.
  retitle,

  /// Regenerate the tags and genres alone.
  retag,
}

/// One film in the computer's queue.
class PcQueued {
  PcQueued(
    this.job, {
    this.state = PcJobState.queued,
    this.detail = '',
    this.mode = PcRunMode.make,
    this.resummarize = false,
    this.replaceTags = false,
  });
  PcJob job;
  PcJobState state;
  String detail;
  PcRunMode mode;
  bool resummarize;
  bool replaceTags;
  SubtitleSession? session;
  Translator? _translator;
  Timer? retryTimer;
  Completer<void>? finished;

  /// Incremented on stop/restart/forget so stale async runs bail out cleanly.
  int runEpoch = 0;

  void _invalidateRun() {
    runEpoch++;
    final translator = _translator;
    _translator = null;
    if (translator != null) unawaited(translator.dispose());
  }

  /// While translating again: lines done of all.
  int translated = 0, toTranslate = 0;

  /// A fresh address was already tried for this run.
  bool refreshed = false;

  Map<String, Object?> toJson() => {
    'job': job.toJson(),
    // A film interrupted by closing the app starts again when it reopens.
    'state': state == PcJobState.working ? PcJobState.queued.name : state.name,
    'detail': detail,
    'mode': mode.name,
    if (resummarize) 'resummarize': true,
    if (replaceTags) 'replaceTags': true,
  };

  static PcQueued fromJson(Map<String, Object?> j) => PcQueued(
    PcJob.fromJson(j['job'] as Map<String, Object?>),
    state: PcJobState.values.firstWhere(
      (s) => s.name == j['state'],
      orElse: () => PcJobState.queued,
    ),
    detail: '${j['detail'] ?? ''}',
    mode: PcRunMode.values.firstWhere(
      (m) => m.name == j['mode'],
      orElse: () => PcRunMode.make,
    ),
    resummarize: j['resummarize'] == true,
    replaceTags: j['replaceTags'] == true,
  );
}

/// A failure in words the user can act on.
String friendlyFailure(String raw) {
  final r = raw.toLowerCase();
  const again =
      'Mở phim đó trên điện thoại cho chạy vài giây rồi gửi lại để có link mới.';
  if (downloadIssue(raw) == DownloadIssue.network) {
    return 'Mạng gián đoạn. Sẽ tải tiếp phần còn thiếu.';
  }
  if (downloadIssue(raw) == DownloadIssue.slow) {
    return 'Máy chủ chậm hoặc quá tải.';
  }
  if (r.contains('không tải thêm được âm thanh') ||
      r.contains('invalid data found') ||
      r.contains('timeoutexception')) {
    return 'Không tải được âm thanh từ link: link đã hết hạn hoặc trang chặn '
        'máy tính. $again';
  }
  if (r.contains('403') || r.contains('401')) {
    return 'Trang từ chối máy tính (403). $again';
  }
  if (r.contains('404') || r.contains('410')) {
    return 'Link không còn (404). $again';
  }
  if (r.contains('chưa đủ âm thanh') || r.contains('thiếu âm thanh')) {
    return raw;
  }
  return raw.length > 300 ? '${raw.substring(0, 300)}…' : raw;
}

/// The computer's side of the work: films sent by the phone wait here and
/// are made one or a few at a time with the same pipeline as on the phone
/// (fetch the audio, hear it, translate). Results stay until the phone
/// has taken them.
class PcQueue extends ChangeNotifier
    implements PcSyncHandler, PcPhoneQueueHandler, PcRelinkHandler {
  PcQueue({this.name = 'Máy tính', this.atOnce = 1, File? file})
    : _fileOverride = file;

  @override
  final String name;

  /// Films made at the same time (each already uses two recognisers).
  int atOnce;
  final File? _fileOverride;
  final _items = <String, PcQueued>{};
  List<PcQueued> get items => List.unmodifiable(_items.values);
  List<PcPhoneQueueItem> _phoneQueue = const [];
  List<PcPhoneQueueItem> get phoneQueue => List.unmodifiable(_phoneQueue);
  final _claimedPhoneIds = <String>{};
  Future<void>? _loading;

  /// Films whose audio is still kept on the computer.
  Set<String> _withAudio = {};
  bool hasAudio(String id) => _withAudio.contains(id);

  // Yêu cầu F7 (chốt phương án B): chỉ tải trước tất cả âm thanh khi bấm nút trên Desktop.
  final _preloadDownloads = <String, FullAudioDownload>{};
  bool _preloadingAudio = false;
  bool _preloadCancelRequested = false;
  int _preloadDone = 0;
  int _preloadTotal = 0;
  bool get preloadingAudio => _preloadingAudio;
  int get preloadDoneCount => _preloadDone;
  int get preloadTotalCount => _preloadTotal;
  bool isPreloadingAudio(String id) => _preloadDownloads.containsKey(id);

  /// Delay before retrying a job that failed due to network interruption.
  @visibleForTesting
  Duration networkRetryDelay = const Duration(minutes: 20);

  /// Builds the pre-download task for one queued job; tests may override.
  @visibleForTesting
  FullAudioDownload Function(PcQueued q)? makePreloadDownload;

  /// Overrides the audio store used by background checks and preload; for tests.
  @visibleForTesting
  RetainedAudioStore? audioStore;

  /// Builds the session for a job; tests put a fake pipeline here.
  @visibleForTesting
  SubtitleSession Function(PcJob job)? makeSession;

  /// Builds the AI summarizer for title/tags/context; tests put a fake here.
  @visibleForTesting
  OpenRouterTranslator? Function(String videoId)? makeSummarizer;

  /// Finds a film's address again by opening its page; tests replace it.
  @visibleForTesting
  Future<FreshVideo?> Function(PcJob job) refreshLink = (job) =>
      findFreshVideo(job.page, expectedDuration: job.duration);

  /// The film's length from its address; tests replace it.
  @visibleForTesting
  Future<double> Function(PcJob job) measure = (job) =>
      probeDuration(job.source, job.headers);

  Future<File> _file() async {
    final f = _fileOverride;
    if (f != null) return f;
    final dir = await getApplicationSupportDirectory();
    return File(p.join(dir.path, 'pc_queue.json'));
  }

  static const _secure = FlutterSecureStorage();
  Future<SyncCipher> _cipher() async {
    var code = await _secure.read(key: 'queueCipher');
    if (code == null) {
      code = newPairingCode() + newPairingCode() + newPairingCode();
      await _secure.write(key: 'queueCipher', value: code);
    }
    return SyncCipher.forCode(code);
  }

  Future<void> load() => _loading ??= _load();

  Future<void> _load() async {
    try {
      final f = await _file();
      if (await f.exists()) {
        final data = jsonDecode(await f.readAsString());
        final rows = data is List
            ? data
            : (await (await _cipher()).open(
                    base64Decode(data['encrypted']),
                  ))?['queue']
                  as List;
        for (final j in rows) {
          final row = j as Map<String, Object?>;
          final q = PcQueued.fromJson(row);
          _items[q.job.id] = q;
          final n = (row['lines'] as num?)?.toInt();
          if (n != null) _lines[q.job.id] = n;
        }
        final missingLines = _items.keys.where((id) => !_lines.containsKey(id));
        if (missingLines.isNotEmpty) {
          final sums = await SubtitleStore.summaries();
          final byId = {for (final s in sums) s.id: s.lines};
          for (final id in missingLines.toList()) {
            if (byId.containsKey(id)) _lines[id] = byId[id]!;
          }
        }
        if (data is List) await _save();
      }
    } catch (e) {
      _loading = null;
      AppLog.e('máy tính', 'Không đọc được hàng chờ đã lưu');
      throw const PcSyncError(
        'Không thể mở hàng chờ. Dữ liệu cũ vẫn được giữ.',
      );
    }
    await _checkAudio();
    notifyListeners();
    _pump();
  }

  Future<void> _checkAudio() async {
    try {
      final all = await (audioStore ?? RetainedAudioStore.instance)
          .list(withAvailability: false);
      _withAudio = {
        for (final a in all)
          if (a.bytes > 0) a.videoId,
      };
    } catch (_) {}
  }

  Future<void> _saving = Future.value();

  /// One write at a time: they share the temporary file.
  Future<void> _save() => _saving = _saving.then((_) => _writeQueue());

  Future<void> _writeQueue() async {
    try {
      final f = await _file();
      await f.parent.create(recursive: true);
      // The old list stays whole until the new one is: a computer switched
      // off while writing must not lose the queue.
      final tmp = File('${f.path}.tmp');
      await tmp.writeAsString(
        flush: true,
        jsonEncode({
          'encrypted': base64Encode(
            await (await _cipher()).seal({
              'queue': [
                for (final q in _items.values)
                  {
                    ...q.toJson(),
                    if (_lines[q.job.id] != null) 'lines': _lines[q.job.id],
                  },
              ],
            }),
          ),
        }),
      );
      for (var attempt = 0; ; attempt++) {
        try {
          await tmp.rename(f.path);
          break;
        } on FileSystemException {
          if (attempt >= 5) rethrow;
          await Future<void>.delayed(Duration(milliseconds: 20 << attempt));
        }
      }
    } catch (e) {
      AppLog.e('máy tính', 'Không lưu được hàng chờ: $e');
    }
  }

  static PcRunMode _modeOf(String name) => PcRunMode.values.firstWhere(
    (m) => m.name == name,
    orElse: () => PcRunMode.make,
  );

  @override
  Future<List<String>> syncPhoneQueue(List<PcPhoneQueueItem> items) async {
    await load();
    final incomingIds = {for (final i in items) i.job.id};
    _claimedPhoneIds.removeWhere((id) => !incomingIds.contains(id));
    final claimed = [
      for (final i in items)
        if (_claimedPhoneIds.contains(i.job.id)) i.job.id,
    ];
    final next = [
      for (final i in items)
        if (!_items.containsKey(i.job.id) &&
            !_claimedPhoneIds.contains(i.job.id))
          i,
    ];
    final changed =
        next.length != _phoneQueue.length ||
        Iterable<int>.generate(next.length).any(
          (idx) =>
              next[idx].job.id != _phoneQueue[idx].job.id ||
              next[idx].stage != _phoneQueue[idx].stage ||
              next[idx].lines != _phoneQueue[idx].lines ||
              next[idx].progress != _phoneQueue[idx].progress,
        );
    if (changed) {
      _phoneQueue = next;
      notifyListeners();
    }
    return claimed;
  }

  /// Claims [ids] from the phone's queue so the computer takes them over
  /// immediately (preserving existing progress by default).
  // Ngoại lệ E3: mặc định giữ tiến độ ('make') khi PC kéo phim từ điện thoại.
  Future<int> claimFromPhone(
    List<String> ids, {
    String mode = 'make',
  }) async {
    if (ids.isEmpty) return 0;
    final idSet = ids.toSet();
    final picked = [
      for (final item in _phoneQueue)
        if (idSet.contains(item.job.id)) item,
    ];
    if (picked.isEmpty) return 0;
    final jobs = [
      for (final item in picked)
        mode == 'redo'
            ? item.job.copyWith(
                mode: mode,
                filmContext: '',
                covered: const [],
                resummarize: true,
                replaceTags: true,
              )
            : item.job.copyWith(
                mode: mode,
                resummarize: false,
                replaceTags: false,
              ),
    ];
    _claimedPhoneIds.addAll(picked.map((e) => e.job.id));
    _phoneQueue = _phoneQueue
        .where((item) => !idSet.contains(item.job.id))
        .toList();
    return addJobs(jobs);
  }

  @override
  Future<int> addJobs(List<PcJob> jobs) async {
    await load();
    for (final rawJob in jobs) {
      final mode = _modeOf(rawJob.mode);
      final job = mode == PcRunMode.redo
          ? rawJob.copyWith(
              filmContext: '',
              covered: const [],
              cues: const [],
            )
          : rawJob;
      final old = _items[job.id];
      old?.retryTimer?.cancel();
      if (old?.session != null) await _stop(old!);
      if (mode == PcRunMode.redo) {
        await SubtitleStore.startOver(job.id, fromPage: true);
        _lines.remove(job.id);
      } else if (job.cues.isNotEmpty) {
        final existing = await SubtitleStore.load(job.id);
        await SubtitleStore.save(
          SavedSubs(
            id: job.id,
            title: job.title.isNotEmpty
                ? job.title
                : (existing?.title ?? ''),
            page: job.page.isNotEmpty ? job.page : (existing?.page ?? ''),
            source: job.source.isNotEmpty
                ? job.source
                : (existing?.source ?? ''),
            language: job.language.isNotEmpty && job.language != 'auto'
                ? job.language
                : (existing?.language ?? 'auto'),
            updated: DateTime.now(),
            cues: job.cues,
            covered: job.covered.isNotEmpty
                ? job.covered
                : (existing?.covered ?? const []),
            duration: job.duration > 0
                ? job.duration
                : (existing?.duration ?? 0),
            complete: existing?.complete ?? false,
            pageTitle: job.pageTitle.isNotEmpty
                ? job.pageTitle
                : (existing?.pageTitle ?? ''),
            pageDescription: job.pageDescription.isNotEmpty
                ? job.pageDescription
                : (existing?.pageDescription ?? ''),
            filmContext: job.filmContext.isNotEmpty
                ? job.filmContext
                : (existing?.filmContext ?? ''),
            tags: job.tags.isNotEmpty ? job.tags : (existing?.tags ?? const []),
            userTitled: job.userTitled || (existing?.userTitled ?? false),
            aiTitled: existing?.aiTitled ?? false,
            rating: existing?.rating ?? 0,
            speed: existing?.speed ?? 1,
          ),
        );
        _lines[job.id] = job.cues.length;
      }
      _items[job.id] = PcQueued(
        job,
        mode: mode,
        resummarize: job.resummarize,
        replaceTags: job.replaceTags,
      );
      if (job.folder.isNotEmpty) {
        try {
          await Bookmarks.moveSubtitles([job.id], job.folder);
        } catch (_) {}
      }
      if (job.thumbnailBase64.isNotEmpty) {
        try {
          await Bookmarks.saveThumb(
            Bookmarks.subtitlePictureKey(job.id),
            base64Decode(job.thumbnailBase64),
          );
        } catch (_) {}
      }
      AppLog.i(
        'máy tính',
        'Nhận phim ${job.title.isEmpty ? job.id : job.title}',
      );
    }
    await _save();
    notifyListeners();
    _pump();
    return jobs.length;
  }

  @override
  Future<List<PcJobStatus>> status(List<String> ids) async {
    await load();
    return [
      for (final id in ids)
        if (_items[id] case final q?) _statusOf(q),
    ];
  }

  PcJobStatus _statusOf(PcQueued q) {
    final s = q.session;
    if (q.mode == PcRunMode.retranslate && q.state == PcJobState.working) {
      return PcJobStatus(
        id: q.job.id,
        title: q.job.title,
        state: q.state,
        progress: q.toTranslate > 0 ? q.translated / q.toTranslate : null,
        lines: q.toTranslate,
        detail: q.detail.isNotEmpty
            ? q.detail
            : 'Đang dịch lại ${q.translated}/${q.toTranslate} câu',
      );
    }
    if ((q.mode == PcRunMode.retitle || q.mode == PcRunMode.retag) &&
        q.state == PcJobState.working) {
      return PcJobStatus(
        id: q.job.id,
        title: q.job.title,
        state: q.state,
        lines: _lines[q.job.id] ?? q.job.cues.length,
        detail: q.detail.isNotEmpty
            ? q.detail
            : 'AI đang làm lại tiêu đề và tag…',
      );
    }
    if (s == null) {
      final length = q.job.duration;
      return PcJobStatus(
        id: q.job.id,
        title: q.job.title,
        state: q.state,
        progress: q.state == PcJobState.done
            ? 1
            : length > 0
            ? (coveredSeconds(q.job.covered) / length).clamp(0.0, 1.0)
            : null,
        lines: _lines[q.job.id] ?? 0,
        detail: q.detail,
      );
    }
    // The fetching counts too: it is the longest part.
    final audio = s.audioAvailability;
    final String detail;
    if (s.awaitingApproval) {
      detail = 'Đã tóm tắt xong — chờ duyệt bối cảnh trên máy tính';
    } else if (s.downloadingAudio) {
      final share = audio.fraction;
      final minutes = (audio.seconds / 60).floor();
      detail =
          'Đang tải âm thanh'
          '${share == null ? '' : ' ${(share * 100).round()}%'}'
          ' (đã có $minutes phút)';
    } else {
      detail = s.stage;
    }
    return PcJobStatus(
      id: q.job.id,
      title: q.job.title,
      state: q.state,
      progress: s.duration > 0 || audio.fraction != null
          ? s.progressFraction
          : null,
      lines: s.cues.length,
      detail: q.detail == 'Dùng link đã lưu' ? '${q.detail} · $detail' : detail,
    );
  }

  /// Lines of finished films (their sessions are gone).
  final _lines = <String, int>{};

  /// What lists show for a film now.
  PcJobStatus statusOf(PcQueued q) => _statusOf(q);

  @override
  Future<SavedSubs?> result(String id) => SubtitleStore.load(id);

  @override
  Future<void> forget(List<String> ids) async {
    await load();
    for (final id in ids) {
      final q = _items.remove(id);
      if (q == null) continue;
      q._invalidateRun();
      await _preloadDownloads.remove(id)?.close();
      q.retryTimer?.cancel();
      if (q.session != null) await _stop(q);
      // The phone has its copy now: free the computer's disk.
      await SubtitleStore.delete(id);
      try {
        await RetainedAudioStore.instance.deleteConfirmed(id);
      } catch (_) {}
    }
    await _checkAudio();
    await _save();
    notifyListeners();
    _pump();
  }

  bool _isStale(PcQueued q, int epoch) =>
      _items[q.job.id] != q || q.runEpoch != epoch;

  /// Stops a working or queued film cleanly while keeping any lines made so far.
  Future<void> stopJob(String id) async {
    final q = _items[id];
    if (q == null) return;
    if (q.state != PcJobState.working && q.state != PcJobState.queued) return;
    q._invalidateRun();
    await _preloadDownloads.remove(id)?.close();
    q.retryTimer?.cancel();
    q.resummarize = false;
    q.replaceTags = false;
    if (q.mode == PcRunMode.redo) q.mode = PcRunMode.make;
    if (q.session != null) await _stop(q);
    if (_items[id] != q) return;
    final saved = await SubtitleStore.load(id);
    if (_items[id] != q) return;
    if (saved != null && saved.cues.isEmpty) {
      if (await SubtitleStore.restoreBackup(id)) {
        _lines[id] = (await SubtitleStore.load(id))?.cues.length ?? 0;
      }
      if (_items[id] != q) return;
    } else if (saved != null) {
      _lines[id] = saved.cues.length;
    }
    q
      ..state = PcJobState.failed
      ..detail = 'Đã dừng (bấm Làm tiếp hoặc Làm lại từ đầu)';
    await _finishRun(q);
  }

  /// Puts a film back in line: as before, from the start (lines thrown
  /// away, audio kept), to translate again, or to regenerate title & tags.
  /// Stops the film first if it is currently running.
  Future<void> again(
    String id, {
    PcRunMode mode = PcRunMode.make,
    bool resummarize = false,
    bool replaceTags = false,
  }) async {
    final q = _items[id];
    if (q == null) return;
    q._invalidateRun();
    q.retryTimer?.cancel();
    await _preloadDownloads.remove(id)?.close();
    if (q.session != null) await _stop(q);
    if (_items[id] != q) return;
    if (mode == PcRunMode.redo) {
      await SubtitleStore.startOver(id, fromPage: true);
      _lines.remove(id);
      q.job = q.job.copyWith(
        filmContext: '',
        covered: const [],
        cues: const [],
        mode: 'make',
        resummarize: false,
        replaceTags: false,
      );
    }
    q
      ..state = PcJobState.queued
      ..detail = ''
      ..mode = mode
      ..resummarize = resummarize
      ..replaceTags = replaceTags
      ..refreshed = false;
    await _save();
    notifyListeners();
    _pump();
  }

  /// Updates [q] with a fresh link (stopping an active session if needed)
  /// and puts it back in line.
  Future<void> useFreshLink(PcQueued q, FreshVideo link) async {
    if (_items[q.job.id] != q) return;
    q.retryTimer?.cancel();
    await _preloadDownloads.remove(q.job.id)?.close();
    if (q.session != null) await _stop(q);
    if (_items[q.job.id] != q) return;
    q.job = q.job.copyWith(
source: link.src,
      headers: link.headers,
      duration: link.duration > 0 ? link.duration : q.job.duration,
    );
    await again(q.job.id);
  }

  @override
  Future<bool> relink(
    String id, {
    required String source,
    Map<String, String> headers = const {},
    double duration = 0,
  }) async {
    await load();
    final q = _items[id];
    if (q == null || !source.startsWith('http')) return false;
    await useFreshLink(q, FreshVideo(source, headers, duration));
    return true;
  }

  Future<void> retry(String id) => again(id);

  /// Explicit button action (F7-B): pre-downloads full audio into
  /// [RetainedAudioStore] for all queued HTTP jobs so links do not expire while
  /// waiting for their ASR turn.
  Future<int> preloadAllAudio({int concurrency = 2}) async {
    await load();
    if (_preloadingAudio) return 0;
    final candidates = [
      for (final q in _items.values)
        if (q.state == PcJobState.queued &&
            (q.mode == PcRunMode.make || q.mode == PcRunMode.redo) &&
            q.job.source.startsWith('http') &&
            !hasAudio(q.job.id))
          q,
    ];
    if (candidates.isEmpty) return 0;
    _preloadingAudio = true;
    _preloadCancelRequested = false;
    _preloadDone = 0;
    _preloadTotal = candidates.length;
    notifyListeners();
    var cursor = 0;
    var ok = 0;
    Future<void> worker() async {
      while (!_preloadCancelRequested) {
        if (cursor >= candidates.length) return;
        final q = candidates[cursor++];
        if (_preloadCancelRequested ||
            _items[q.job.id] != q ||
            q.state != PcJobState.queued ||
            hasAudio(q.job.id)) {
          _preloadDone++;
          notifyListeners();
          continue;
        }
        final epoch = q.runEpoch;
        AudioArchive? archive;
        final store = audioStore ?? RetainedAudioStore.instance;
        try {
          archive = await store.create(
            q.job.id,
            title: q.job.title,
            source: q.job.source,
            page: q.job.page,
            language: q.job.language,
            duration: q.job.duration,
          );
          if (_preloadCancelRequested ||
              _items[q.job.id] != q ||
              q.state != PcJobState.queued) {
            _preloadDone++;
            notifyListeners();
            continue;
          }
          final dl = makePreloadDownload?.call(q) ??
              FullAudioDownload(
                store: store,
                archive: archive,
                videoId: q.job.id,
                createFeed: AudioFeed.new,
                source: () async {
                  final cur = _items[q.job.id] ?? q;
                  if (makeSession == null &&
                      cur.job.page.startsWith('http') &&
                      cur.job.source.startsWith('http') &&
                      !cur.refreshed) {
                    final linkState = await AudioSource(
                      cur.job.source,
                      cur.job.headers,
                    ).probe();
                    if (linkState == LinkState.expired) {
                      cur.refreshed = true;
                      final fresh = await refreshLink(cur.job);
                      if (fresh != null && _items[q.job.id] == cur) {
                        cur.job = cur.job.copyWith(
source: fresh.src,
                          headers: fresh.headers,
                          duration: fresh.duration > 0
                              ? fresh.duration
                              : cur.job.duration,
                        );
                      }
                    }
                  }
                  return cur.job.source;
                },
                headers: () => (_items[q.job.id] ?? q).job.headers,
                duration: () => (_items[q.job.id] ?? q).job.duration,
                hls: () => (_items[q.job.id] ?? q).job.source.contains('.m3u8'),
                nextGeneration: () =>
                    DateTime.now().microsecondsSinceEpoch & 0x3fffffff,
                onStatus: (_) {},
                onProgress: (_) {},
              );
          _preloadDownloads[q.job.id] = dl;
          notifyListeners();
          final lease = await dl.run();
          if (lease != null) {
            await lease.close();
            if (!_preloadCancelRequested && !_isStale(q, epoch)) ok++;
          }
          await _checkAudio();
        } catch (e) {
          AppLog.e('máy tính', 'Tải trước âm thanh ${q.job.id} lỗi: $e');
        } finally {
          _preloadDownloads.remove(q.job.id);
          await archive?.close();
          _preloadDone++;
          notifyListeners();
        }
      }
    }

    try {
      final n = concurrency.clamp(1, 3);
      await Future.wait([for (var i = 0; i < n && i < candidates.length; i++) worker()]);
    } finally {
      _preloadingAudio = false;
      _preloadCancelRequested = false;
      await _checkAudio();
      await _save();
      notifyListeners();
    }
    return ok;
  }

  void cancelPreloadAudio() {
    if (!_preloadingAudio && _preloadDownloads.isEmpty) return;
    _preloadCancelRequested = true;
    for (final dl in _preloadDownloads.values) {
      dl.cancel();
    }
    notifyListeners();
  }

  Future<void> _stop(PcQueued q) async {
    final s = q.session;
    q.session = null;
    if (q.finished?.isCompleted == false) q.finished!.complete();
    if (s != null) await ActiveWork.stop(s);
  }

  void _pump() {
    // A film whose summary waits to be approved uses nothing: the next one
    // goes on meanwhile, so a night's queue is not held up by one question.
    final running = _items.values
        .where(
          (q) =>
              q.state == PcJobState.working &&
              !(q.session?.waitingOnlyForUser ?? false),
        )
        .length;
    var free = atOnce - running;
    for (final q in _items.values) {
      if (free <= 0) break;
      if (q.state != PcJobState.queued) continue;
      free--;
      q.state = PcJobState.working;
      unawaited(switch (q.mode) {
        PcRunMode.retranslate => _retranslate(q),
        PcRunMode.retitle || PcRunMode.retag => _retitle(q),
        PcRunMode.make || PcRunMode.redo => _run(q),
      });
    }
  }

  Future<void> _finishRun(PcQueued q) async {
    await _checkAudio();
    await _save();
    notifyListeners();
    _pump();
  }

  Future<SavedSubs> _summarizeMetadata(
    PcQueued q,
    SavedSubs saved,
    List<String> lines, {
    bool replaceTags = false,
    bool tagsOnly = false,
  }) async {
    final epoch = q.runEpoch;
    final summarizer =
        makeSummarizer?.call(q.job.id) ??
        Translator.createSummarizer(
          videoId: q.job.id,
          promptOverride: appSettings.summaryPrompt,
          work: tagsOnly ? AiWork.tags : AiWork.summary,
        );
    if (summarizer == null) {
      throw StateError('Chưa chọn nguồn hoặc API key tóm tắt');
    }
    q._translator = summarizer;
    summarizer.onRequestState = (model, retryAt) {
      if (_isStale(q, epoch)) return;
      q.detail = retryAt == null
          ? model
          : '$model · Thử lại lúc ${retryAt.toLocal().toString().substring(11, 19)}';
      notifyListeners();
    };
    try {
      final title = saved.title.isNotEmpty ? saved.title : q.job.title;
      final text = (await summarizer.summarize(
        saved.pageTitle.isNotEmpty ? saved.pageTitle : title,
        saved.metadataDescription,
        lines,
        promptOverride: tagsOnly
            ? kTagPrompt
            : (summarizer.summaryPrompt ?? appSettings.summaryPrompt),
        fresh: true,
        includeMetadata: !tagsOnly,
        onProgress: (done, total) {
          if (_isStale(q, epoch)) return;
          final task = tagsOnly ? 'làm lại tag' : 'tóm tắt';
          q.detail = 'AI đang $task · $done/$total lượt';
          notifyListeners();
        },
      )).trim();
      if (_isStale(q, epoch)) throw const TranslationCancelled();
      if (text.isEmpty) throw StateError('AI trả về tóm tắt trống');
      final meta = parseFilmSummaryMetadata(
        text,
        fallbackTitle: '${saved.pageTitle}\n$title',
        description: saved.pageDescription,
      );
      if (tagsOnly && !meta.hasTagFields) {
        throw StateError('AI không trả về tag theo định dạng yêu cầu');
      }
      var updated = await saveAiMetadata(
        q.job.id,
        meta,
        fallback: saved,
        replaceTags: replaceTags,
        tagsOnly: tagsOnly,
        isCancelled: () => _isStale(q, epoch),
      );
      if (updated == null || _isStale(q, epoch)) {
        throw const TranslationCancelled();
      }
      final shouldReplace = replaceTags && meta.tagged;
      if (updated.replaceTags != shouldReplace) {
        // The phone replaces its tags too when it fetches this film.
        updated = updated.copyWith(replaceTags: shouldReplace);
        await SubtitleStore.save(updated);
      }
      if (_isStale(q, epoch)) throw const TranslationCancelled();
      q.job = q.job.copyWith(
        title: updated.title,
        filmContext: updated.filmContext,
        tags: updated.tags,
      );
      return updated;
    } finally {
      if (identical(q._translator, summarizer)) {
        q._translator = null;
        await summarizer.dispose();
      }
    }
  }

  /// Regenerates AI title, tags, and film context while keeping all cues.
  Future<void> _retitle(PcQueued q) async {
    final epoch = q.runEpoch;
    final tagsOnly = q.mode == PcRunMode.retag;
    q.detail = tagsOnly
        ? 'AI đang làm lại tag…'
        : 'AI đang làm lại tiêu đề và tag…';
    notifyListeners();
    final saved = await SubtitleStore.load(q.job.id);
    if (_isStale(q, epoch)) return;
    final lines = [
      for (final c in saved?.cues ?? const <Cue>[])
        if ((c.source.isEmpty ? c.text : c.source).trim().isNotEmpty)
          (c.source.isEmpty ? c.text : c.source).trim(),
    ];
    if (saved == null || (lines.isEmpty && !tagsOnly)) {
      q
        ..state = PcJobState.failed
        ..detail = 'Chưa có câu thoại để làm tiêu đề & tag';
      q.mode = PcRunMode.make;
      q.resummarize = false;
      q.replaceTags = false;
      await _finishRun(q);
      return;
    }
    try {
      final updated = await _summarizeMetadata(
        q,
        saved,
        lines,
        replaceTags: q.replaceTags,
        tagsOnly: tagsOnly,
      );
      if (_isStale(q, epoch)) return;
      _lines[q.job.id] = updated.cues.length;
      q
        ..state = PcJobState.done
        ..detail = tagsOnly
            ? 'Đã làm lại tag: ${updated.tags.join(', ')}'
            : updated.title.isNotEmpty
            ? 'Đã làm lại tiêu đề & tag: ${updated.title}'
            : 'Đã làm lại tiêu đề & tag';
      AppLog.i('máy tính', 'AI làm lại tiêu đề & tag ${updated.title}');
    } catch (e) {
      if (_isStale(q, epoch)) return;
      q
        ..state = PcJobState.failed
        ..detail = 'Làm lại tiêu đề & tag lỗi: $e';
    } finally {
      if (!_isStale(q, epoch)) {
        q.mode = PcRunMode.make;
        q.resummarize = false;
        q.replaceTags = false;
        await _finishRun(q);
      }
    }
  }

  /// Translates every heard line again; the lines themselves stay.
  Future<void> _retranslate(PcQueued q) async {
    final epoch = q.runEpoch;
    q.detail = '';
    notifyListeners();
    final initial = await SubtitleStore.load(q.job.id);
    if (_isStale(q, epoch)) return;
    if (initial == null || initial.cues.isEmpty) {
      q
        ..state = PcJobState.failed
        ..detail = 'Chưa có câu nào để dịch lại';
      q.mode = PcRunMode.make;
      q.resummarize = false;
      q.replaceTags = false;
      await _finishRun(q);
      return;
    }
    var saved = initial;
    final sources = [
      for (final c in saved.cues) c.source.isEmpty ? c.text : c.source,
    ];
    final canSummarize =
        makeSummarizer != null ||
        (appSettings.resolveSummaryTarget()?.configured ?? false);
    var summaryWarning = '';
    if (q.resummarize || (saved.filmContext.trim().isEmpty && canSummarize)) {
      q.detail = 'Đang tóm tắt lại tiêu đề, tag và bối cảnh…';
      notifyListeners();
      try {
        saved = await _summarizeMetadata(
          q,
          saved,
          [for (final s in sources) if (s.trim().isNotEmpty) s.trim()],
          replaceTags: q.replaceTags,
        );
        if (_isStale(q, epoch)) return;
      } catch (e) {
        if (_isStale(q, epoch)) return;
        // Ngoại lệ E7: cho phép dịch tiếp kèm cảnh báo nhẹ nếu AI tóm tắt lỗi.
        summaryWarning = 'Chưa tóm tắt được ($e)';
        AppLog.e('máy tính', 'Tóm tắt lại ${q.job.id} lỗi (vẫn dịch tiếp): $e');
      }
    }
    final translator = Translator.create(
      force: true,
      work: saved.imported ? AiWork.imported : AiWork.revision,
      videoId: q.job.id,
      filmContext: saved.filmContext,
    );
    q._translator = translator;
    try {
      final lang = saved.language.isEmpty ? 'auto' : saved.language;
      await translator.prepare(lang);
      if (_isStale(q, epoch)) return;
      q
        ..detail = summaryWarning
        ..toTranslate = sources.length
        ..translated = 0;
      notifyListeners();
      final out = await translator.translateBatch(
        sources,
        lang,
        onProgress: (done) {
          if (_isStale(q, epoch)) return;
          q.translated = done;
          notifyListeners();
        },
      );
      if (_isStale(q, epoch)) return;
      final cues = [
        for (var i = 0; i < saved.cues.length; i++)
          Cue(
            start: saved.cues[i].start,
            end: saved.cues[i].end,
            text: (i < out.length ? out[i] : null) ?? saved.cues[i].text,
            source: sources[i],
            trace:
                translator is OpenRouterTranslator &&
                    i < out.length &&
                    out[i] != null
                ? translator.traceFor(sources[i], out[i]!)
                : saved.cues[i].trace,
          ),
      ];
      await SubtitleStore.save(
        saved.withCues(cues).withMetadata(
          replaceCues: true,
          replaceTags: q.replaceTags,
        ),
      );
      if (_isStale(q, epoch)) return;
      final missing = out.where((t) => t == null).length;
      _lines[q.job.id] = cues.length;
      q
        ..state = PcJobState.done
        ..detail = [
          if (summaryWarning.isNotEmpty) summaryWarning,
          missing == 0
              ? 'Đã dịch lại ${cues.length} câu'
              : 'Đã dịch lại, $missing câu chưa dịch được',
        ].join(' · ');
      AppLog.i('máy tính', 'Dịch lại ${q.job.title}: ${cues.length} câu');
    } catch (e) {
      if (_isStale(q, epoch)) return;
      q
        ..state = PcJobState.failed
        ..detail = 'Dịch lại lỗi: $e';
    } finally {
      if (identical(q._translator, translator)) {
        q._translator = null;
        await translator.dispose();
      }
      if (!_isStale(q, epoch)) {
        q.mode = PcRunMode.make;
        q.resummarize = false;
        q.replaceTags = false;
        await _finishRun(q);
      }
    }
  }

  Future<void> _run(PcQueued q) async {
    await _preloadDownloads.remove(q.job.id)?.close();
    final epoch = q.runEpoch;
    var job = q.job;
    q.detail = '';
    notifyListeners();
    if (makeSession == null &&
        job.page.startsWith('http') &&
        job.source.startsWith('http') &&
        !q.refreshed &&
        !hasAudio(job.id)) {
      final state = await AudioSource(job.source, job.headers).probe();
      if (_isStale(q, epoch)) return;
      if (state == LinkState.expired) {
        q.detail = 'Link hết hạn, cần mở trang';
        q.refreshed = true;
        notifyListeners();
        final fresh = await refreshLink(job);
        if (_isStale(q, epoch)) return;
        if (fresh == null) {
          q.state = PcJobState.failed;
          q.detail =
              'Link hết hạn hoặc trang cần xác thực. Bấm "Mở trang lấy link" trên máy tính hoặc làm trên điện thoại.';
          await _finishRun(q);
          return;
        }
        job = q.job = job.copyWith(
source: fresh.src,
          headers: fresh.headers,
        );
      } else if (state == LinkState.live) {
        q.detail = 'Dùng link đã lưu';
      }
    }
    // Without the length a stream cut short looks finished.
    if (job.duration <= 0 &&
        (job.source.startsWith('http') || job.page.startsWith('file:'))) {
      q.detail = 'Đang đọc độ dài phim…';
      notifyListeners();
      final length = await measure(job);
      if (_isStale(q, epoch)) return;
      if (length > 0) job = q.job = job.copyWith(duration: length);
    }
    // Carrying on: what the computer already made is kept (the audio is
    // reused by the session itself; only gaps are fetched).
    final before = q.mode == PcRunMode.redo
        ? null
        : await SubtitleStore.load(job.id);
    if (_isStale(q, epoch)) return;
    final session =
        makeSession?.call(job) ??
        SubtitleSession(
          input: job.source,
          language: (before?.language.isNotEmpty ?? false)
              ? before!.language
              : job.language.isEmpty
              ? 'auto'
              : job.language,
          videoId: job.id,
          headers: job.headers,
          filmDescription: job.pageDescription.isNotEmpty
              ? job.pageDescription
              : (before?.pageDescription ?? ''),
          initialContext: q.mode == PcRunMode.redo
              ? ''
              : (job.filmContext.isNotEmpty
                    ? job.filmContext
                    : before?.filmContext ?? ''),
          initialCues: before?.cues ?? const [],
          initialCovered: q.mode == PcRunMode.redo
              ? const []
              : mergeRanges([...job.covered, ...?before?.covered]),
          parallel: true,
        );
    q.session = session;
    if (job.tags.isNotEmpty) {
      session.tags = mergeFilmTags(session.tags, job.tags);
    }
    if (job.duration > 0) session.duration = job.duration;
    final saver = SessionSaver(
      session: session,
      page: job.page,
      title: job.title,
      pageTitle: job.pageTitle,
      source: job.source,
      videoId: job.id,
      duration: () => session.duration,
    );
    final finished = q.finished = Completer<void>();
    var waiting = false;
    void changed() {
      final a = session.activity;
      if (!finished.isCompleted &&
          (a == SessionActivity.done || a == SessionActivity.failed)) {
        finished.complete();
      }
      if (session.waitingOnlyForUser != waiting) {
        waiting = !waiting;
        if (waiting) scheduleMicrotask(_pump);
      }
      notifyListeners();
    }

    session.addListener(changed);
    notifyListeners();
    var retryWithFreshLink = false, networkRetry = false;
    try {
      ActiveWork.begin(
        job.id,
        job.title.isEmpty ? job.page : job.title,
        session,
        saver: saver,
        autoFinish: false,
      );
      await session.start(0);
      // Done when everything is heard and translated, or it gave up.
      changed();
      await finished.future;
      if (_isStale(q, epoch) || q.session != session) return;
      await saver.save();
      if (q.mode == PcRunMode.redo) {
        final saved = await SubtitleStore.load(job.id);
        if (saved != null) {
          await SubtitleStore.save(
            saved.withMetadata(
              replaceCues: true,
              replaceTags: q.replaceTags,
            ),
          );
        }
      }
      if (!job.userTitled && session.suggestedTitle.isNotEmpty) {
        q.job = q.job.copyWith(
title: session.suggestedTitle,
          filmContext: session.filmContext,
          tags: mergeFilmTags(q.job.tags, session.tags),
        );
      }
      if (job.page.startsWith('http') &&
          ((!job.userTitled && session.suggestedTitle.isNotEmpty) ||
              session.tags.isNotEmpty)) {
        try {
          await Bookmarks.applyAiMetadata(
            job.page,
            suggestedTitle: !job.userTitled ? session.suggestedTitle : '',
            suggestedTags: session.tags,
            replaceTags: q.replaceTags,
          );
        } catch (_) {}
      }
      _lines[job.id] = session.cues.length;
      final failed = session.activity == SessionActivity.failed;
      final audio = session.audioAvailability;
      // A stream that ended early is not a finished film.
      final short =
          !failed &&
          session.duration > 0 &&
          audio.fraction != null &&
          !audio.complete &&
          audio.seconds < session.duration - 30;
      final issue = downloadIssue(session.error ?? '');
      networkRetry =
          failed &&
          (issue == DownloadIssue.network || issue == DownloadIssue.slow);
      if (failed &&
          !networkRetry &&
          (session.cues.isEmpty || issue == DownloadIssue.expired) &&
          !q.refreshed) {
        retryWithFreshLink = true;
      }
      if (failed &&
          (session.cues.isEmpty ||
              networkRetry ||
              issue == DownloadIssue.expired)) {
        q.state = PcJobState.failed;
        q.detail = friendlyFailure(session.error ?? session.stage);
      } else if (short) {
        q.state = PcJobState.failed;
        q.detail =
            'Chưa đủ âm thanh: tải được ${(audio.seconds / 60).floor()} / '
            '${(session.duration / 60).floor()} phút, ${session.cues.length} câu. '
            'Bấm Làm tiếp để tải phần còn thiếu.';
        retryWithFreshLink = !q.refreshed;
      } else {
        q.state = PcJobState.done;
        q.detail = failed
            ? friendlyFailure(session.error ?? session.stage)
            : 'Xong';
      }
      AppLog.i(
        'máy tính',
        '${q.state == PcJobState.done ? 'Xong' : 'Lỗi'} '
            '${job.title.isEmpty ? job.id : job.title}: '
            '${session.cues.length} câu',
      );
    } catch (e) {
      if (_isStale(q, epoch)) return;
      q.state = PcJobState.failed;
      q.detail = friendlyFailure('$e');
      AppLog.e('máy tính', 'Lỗi khi làm ${job.id}: $e');
    } finally {
      session.removeListener(changed);
      if (q.session == session) q.session = null;
      await saver.close();
      if (q.state == PcJobState.done) {
        await session.markAudioCompleted();
        ActiveWork.forgetStopped(job.id);
      }
      ActiveWork.end(session);
      session.dispose();
      unawaited(session.closeAudio().catchError((Object _) {}));
    }
    if (_isStale(q, epoch)) return;
    String? retryDetail;
    if (networkRetry && _items[job.id] == q) {
      q.detail += ' Thử lại sau 20 phút.';
      retryDetail = q.detail;
    }
    if (retryWithFreshLink &&
        _items[job.id] == q &&
        job.page.startsWith('http')) {
      q
        ..refreshed = true
        ..state = PcJobState.working
        ..detail = 'Link hỏng, đang mở trang để lấy link mới…';
      notifyListeners();
      final fresh = await refreshLink(job);
      if (_isStale(q, epoch)) return;
      if (fresh != null && _items[job.id] == q) {
        q.job = job.copyWith(
source: fresh.src,
          headers: fresh.headers,
          duration: job.duration > 0 ? job.duration : fresh.duration,
        );
        q
          ..state = PcJobState.queued
          ..detail = '';
        await _finishRun(q);
        return;
      }
      q
        ..state = PcJobState.failed
        ..detail =
            'Link hết hạn hoặc trang cần xác thực. Bấm "Mở trang lấy link" trên máy tính (tự mở không thấy phim).';
    }
    if (q.mode == PcRunMode.redo) {
      q.mode = PcRunMode.make;
      // Made again without a single line: the old ones come back.
      if (q.state == PcJobState.failed && (_lines[job.id] ?? 0) == 0) {
        if (await SubtitleStore.restoreBackup(job.id)) {
          _lines[job.id] =
              (await SubtitleStore.load(job.id))?.cues.length ?? 0;
        }
      }
    }
    q.resummarize = false;
    q.replaceTags = false;
    await _finishRun(q);
    if (retryDetail != null &&
        _items[job.id] == q &&
        q.state == PcJobState.failed &&
        q.detail == retryDetail) {
      q.retryTimer = Timer(networkRetryDelay, () {
        if (_items[job.id] == q &&
            q.state == PcJobState.failed &&
            q.detail == retryDetail) {
          unawaited(retry(job.id));
        }
      });
    }
  }

  @override
  void dispose() {
    for (final q in _items.values) {
      q.retryTimer?.cancel();
      q._invalidateRun();
    }
    super.dispose();
  }
}
