import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'audio_source.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../models/cue.dart';
import 'active_work.dart';
import 'app_log.dart';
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
}

/// One film in the computer's queue.
class PcQueued {
  PcQueued(
    this.job, {
    this.state = PcJobState.queued,
    this.detail = '',
    this.mode = PcRunMode.make,
  });
  PcJob job;
  PcJobState state;
  String detail;
  PcRunMode mode;
  SubtitleSession? session;
  Timer? retryTimer;
  Completer<void>? finished;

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
class PcQueue extends ChangeNotifier implements PcSyncHandler {
  PcQueue({this.name = 'Máy tính', this.atOnce = 1, File? file})
    : _fileOverride = file;

  @override
  final String name;

  /// Films made at the same time (each already uses two recognisers).
  int atOnce;
  final File? _fileOverride;
  final _items = <String, PcQueued>{};
  List<PcQueued> get items => List.unmodifiable(_items.values);
  bool _loaded = false;

  /// Films whose audio is still kept on the computer.
  Set<String> _withAudio = {};
  bool hasAudio(String id) => _withAudio.contains(id);

  /// Delay before retrying a job that failed due to network interruption.
  @visibleForTesting
  Duration networkRetryDelay = const Duration(minutes: 20);

  /// Builds the session for a job; tests put a fake pipeline here.
  @visibleForTesting
  SubtitleSession Function(PcJob job)? makeSession;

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

  Future<void> load() async {
    if (_loaded) return;
    _loaded = true;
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
          final q = PcQueued.fromJson(j as Map<String, Object?>);
          _items[q.job.id] = q;
        }
        if (data is List) await _save();
      }
    } catch (e) {
      _loaded = false;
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
      final all = await RetainedAudioStore.instance.list();
      _withAudio = {
        for (final a in all)
          if (a.bytes > 0) a.videoId,
      };
    } catch (_) {}
  }

  Future<void> _save() async {
    try {
      final f = await _file();
      await f.parent.create(recursive: true);
      await f.writeAsString(
        jsonEncode({
          'encrypted': base64Encode(
            await (await _cipher()).seal({
              'queue': [for (final q in _items.values) q.toJson()],
            }),
          ),
        }),
      );
    } catch (e) {
      AppLog.e('máy tính', 'Không lưu được hàng chờ: $e');
    }
  }

  @override
  Future<int> addJobs(List<PcJob> jobs) async {
    await load();
    for (final job in jobs) {
      final old = _items[job.id];
      old?.retryTimer?.cancel();
      if (old?.session != null) await _stop(old!);
      _items[job.id] = PcQueued(job);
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
        detail: 'Đang dịch lại ${q.translated}/${q.toTranslate} câu',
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

  /// Puts a film back in line: as before, from the start (lines thrown
  /// away, audio kept), or only to translate again.
  Future<void> again(String id, {PcRunMode mode = PcRunMode.make}) async {
    final q = _items[id];
    if (q == null || q.session != null) return;
    q.retryTimer?.cancel();
    if (mode == PcRunMode.redo) {
      await SubtitleStore.delete(id);
      _lines.remove(id);
      q.job = PcJob(
        id: q.job.id,
        page: q.job.page,
        source: q.job.source,
        title: q.job.title,
        pageTitle: q.job.pageTitle,
        filmContext: q.job.filmContext,
        headers: q.job.headers,
        duration: q.job.duration,
        language: q.job.language,
      );
    }
    q
      ..state = PcJobState.queued
      ..detail = ''
      ..mode = mode
      ..refreshed = false;
    await _save();
    notifyListeners();
    _pump();
  }

  /// Puts a failed film back in line.
  Future<void> useFreshLink(PcQueued q, FreshVideo link) async {
    if (_items[q.job.id] != q || q.session != null) return;
    q.job = _withSource(
      q.job,
      source: link.src,
      headers: link.headers,
      duration: link.duration,
    );
    await again(q.job.id);
  }

  Future<void> retry(String id) => again(id);

  Future<void> _stop(PcQueued q) async {
    final s = q.session;
    q.session = null;
    if (q.finished?.isCompleted == false) q.finished!.complete();
    if (s != null) await ActiveWork.stop(s);
  }

  void _pump() {
    final running = _items.values
        .where((q) => q.state == PcJobState.working)
        .length;
    var free = atOnce - running;
    for (final q in _items.values) {
      if (free <= 0) break;
      if (q.state != PcJobState.queued) continue;
      free--;
      q.state = PcJobState.working;
      unawaited(q.mode == PcRunMode.retranslate ? _retranslate(q) : _run(q));
    }
  }

  Future<void> _finishRun(PcQueued q) async {
    await _checkAudio();
    await _save();
    notifyListeners();
    _pump();
  }

  /// Translates every heard line again; the lines themselves stay.
  Future<void> _retranslate(PcQueued q) async {
    q.detail = '';
    notifyListeners();
    final saved = await SubtitleStore.load(q.job.id);
    if (saved == null || saved.cues.isEmpty) {
      q
        ..state = PcJobState.failed
        ..detail = 'Chưa có câu nào để dịch lại';
      await _finishRun(q);
      return;
    }
    final translator = Translator.create(
      force: true,
      videoId: q.job.id,
      filmContext: saved.filmContext,
    );
    try {
      final sources = [
        for (final c in saved.cues) c.source.isEmpty ? c.text : c.source,
      ];
      q
        ..toTranslate = sources.length
        ..translated = 0;
      notifyListeners();
      final out = await translator.translateBatch(
        sources,
        saved.language.isEmpty ? 'auto' : saved.language,
        onProgress: (done) {
          q.translated = done;
          notifyListeners();
        },
      );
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
      await SubtitleStore.save(saved.withCues(cues));
      final missing = out.where((t) => t == null).length;
      _lines[q.job.id] = cues.length;
      q
        ..state = PcJobState.done
        ..detail = missing == 0
            ? 'Đã dịch lại ${cues.length} câu'
            : 'Đã dịch lại, $missing câu chưa dịch được';
      AppLog.i('máy tính', 'Dịch lại ${q.job.title}: ${cues.length} câu');
    } catch (e) {
      q
        ..state = PcJobState.failed
        ..detail = 'Dịch lại lỗi: $e';
    } finally {
      await translator.dispose();
      q.mode = PcRunMode.make;
      await _finishRun(q);
    }
  }

  Future<void> _run(PcQueued q) async {
    var job = q.job;
    q.detail = '';
    notifyListeners();
    if (makeSession == null &&
        job.page.startsWith('http') &&
        job.source.startsWith('http') &&
        !q.refreshed &&
        !hasAudio(job.id)) {
      final state = await AudioSource(job.source, job.headers).probe();
      if (_items[job.id] != q) return;
      if (state == LinkState.expired) {
        q.detail = 'Link hết hạn, cần mở trang';
        q.refreshed = true;
        notifyListeners();
        final fresh = await refreshLink(job);
        if (_items[job.id] != q) return;
        if (fresh == null) {
          q.state = PcJobState.failed;
          q.detail =
              'Link hết hạn hoặc khoá theo IP. Mở trang hoặc làm trên điện thoại.';
          await _finishRun(q);
          return;
        }
        job = q.job = _withSource(
          job,
          source: fresh.src,
          headers: fresh.headers,
        );
      } else if (state == LinkState.live) {
        q.detail = 'Dùng link đã lưu';
      }
    }
    // Without the length a stream cut short looks finished.
    if (job.duration <= 0 && job.source.startsWith('http')) {
      q.detail = 'Đang đọc độ dài phim…';
      notifyListeners();
      final length = await measure(job);
      if (length > 0) job = q.job = _withSource(job, duration: length);
    }
    // Carrying on: what the computer already made is kept (the audio is
    // reused by the session itself; only gaps are fetched).
    final before = q.mode == PcRunMode.redo
        ? null
        : await SubtitleStore.load(job.id);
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
          initialContext: job.filmContext.isNotEmpty
              ? job.filmContext
              : before?.filmContext ?? '',
          initialCues: before?.cues ?? const [],
          initialCovered: q.mode == PcRunMode.redo
              ? const []
              : mergeRanges([...job.covered, ...?before?.covered]),
          parallel: true,
        );
    q.session = session;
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
    void changed() {
      final a = session.activity;
      if (!finished.isCompleted &&
          (a == SessionActivity.done || a == SessionActivity.failed)) {
        finished.complete();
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
      );
      await session.start(0);
      // Done when everything is heard and translated, or it gave up.
      changed();
      await finished.future;
      if (q.session != session) return; // forgotten or replaced meanwhile
      await saver.save();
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
      q.state = PcJobState.failed;
      q.detail = friendlyFailure('$e');
      AppLog.e('máy tính', 'Lỗi khi làm ${job.id}: $e');
    } finally {
      session.removeListener(changed);
      if (q.session == session) {
        q.session = null;
        ActiveWork.end(session);
        await saver.close();
        session.dispose();
        unawaited(session.closeAudio().catchError((Object _) {}));
      }
    }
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
      if (fresh != null && _items[job.id] == q) {
        q.job = _withSource(
          job,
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
            'Link hết hạn hoặc khoá theo IP. Nên làm trên điện thoại. '
            '(Máy tính đã thử mở trang để lấy link mới nhưng không thấy phim.)';
    }
    if (q.mode == PcRunMode.redo) q.mode = PcRunMode.make;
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
    }
    super.dispose();
  }

  static PcJob _withSource(
    PcJob job, {
    String? source,
    Map<String, String>? headers,
    double? duration,
  }) => PcJob(
    id: job.id,
    page: job.page,
    source: source ?? job.source,
    title: job.title,
    pageTitle: job.pageTitle,
    filmContext: job.filmContext,
    headers: headers ?? job.headers,
    duration: duration ?? job.duration,
    language: job.language,
    covered: job.covered,
  );
}
