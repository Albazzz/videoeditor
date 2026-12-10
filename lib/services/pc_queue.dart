import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'active_work.dart';
import 'app_log.dart';
import 'pc_sync.dart';
import 'retained_audio.dart';
import 'subtitle_session.dart';
import 'subtitle_store.dart';

/// One film in the computer's queue.
class PcQueued {
  PcQueued(this.job, {this.state = PcJobState.queued, this.detail = ''});
  final PcJob job;
  PcJobState state;
  String detail;
  SubtitleSession? session;

  Map<String, Object?> toJson() => {
    'job': job.toJson(),
    // A film interrupted by closing the app starts again when it reopens.
    'state': state == PcJobState.working ? PcJobState.queued.name : state.name,
    'detail': detail,
  };

  static PcQueued fromJson(Map<String, Object?> j) => PcQueued(
    PcJob.fromJson(j['job'] as Map<String, Object?>),
    state: PcJobState.values.firstWhere(
      (s) => s.name == j['state'],
      orElse: () => PcJobState.queued,
    ),
    detail: '${j['detail'] ?? ''}',
  );
}

/// The computer's side of the work: films sent by the phone wait here and
/// are made one or two at a time with the same pipeline as on the phone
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

  /// Builds the session for a job; tests put a fake pipeline here.
  @visibleForTesting
  SubtitleSession Function(PcJob job)? makeSession;

  Future<File> _file() async {
    final f = _fileOverride;
    if (f != null) return f;
    final dir = await getApplicationSupportDirectory();
    return File(p.join(dir.path, 'pc_queue.json'));
  }

  Future<void> load() async {
    if (_loaded) return;
    _loaded = true;
    try {
      final f = await _file();
      if (await f.exists()) {
        for (final j in jsonDecode(await f.readAsString()) as List) {
          final q = PcQueued.fromJson(j as Map<String, Object?>);
          _items[q.job.id] = q;
        }
      }
    } catch (e) {
      AppLog.e('máy tính', 'Không đọc được hàng chờ: $e');
    }
    notifyListeners();
    _pump();
  }

  Future<void> _save() async {
    try {
      final f = await _file();
      await f.parent.create(recursive: true);
      await f.writeAsString(
        jsonEncode([for (final q in _items.values) q.toJson()]),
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
    final length = s != null && s.duration > 0 ? s.duration : q.job.duration;
    final covered = s?.covered ?? q.job.covered;
    return PcJobStatus(
      id: q.job.id,
      title: q.job.title,
      state: q.state,
      progress: length > 0
          ? (coveredSeconds(covered) / length).clamp(0.0, 1.0)
          : null,
      lines: s?.cues.length ?? _lines[q.job.id] ?? 0,
      detail: s != null ? s.stage : q.detail,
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
      if (q.session != null) await _stop(q);
      // The phone has its copy now: free the computer's disk.
      await SubtitleStore.delete(id);
      try {
        await RetainedAudioStore.instance.deleteConfirmed(id);
      } catch (_) {}
    }
    await _save();
    notifyListeners();
    _pump();
  }

  /// Puts a failed film back in line.
  Future<void> retry(String id) async {
    final q = _items[id];
    if (q == null || q.session != null) return;
    q
      ..state = PcJobState.queued
      ..detail = '';
    await _save();
    notifyListeners();
    _pump();
  }

  Future<void> _stop(PcQueued q) async {
    final s = q.session;
    q.session = null;
    if (s != null) await ActiveWork.stop(s);
  }

  void _pump() {
    final running = _items.values.where((q) => q.session != null).length;
    var free = atOnce - running;
    for (final q in _items.values) {
      if (free <= 0) break;
      if (q.state != PcJobState.queued || q.session != null) continue;
      free--;
      unawaited(_run(q));
    }
  }

  Future<void> _run(PcQueued q) async {
    final job = q.job;
    q.state = PcJobState.working;
    q.detail = '';
    final session =
        makeSession?.call(job) ??
        SubtitleSession(
          input: job.source,
          language: job.language.isEmpty ? 'auto' : job.language,
          videoId: job.id,
          headers: job.headers,
          initialCovered: job.covered,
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
    void changed() => notifyListeners();
    session.addListener(changed);
    notifyListeners();
    try {
      ActiveWork.begin(
        job.id,
        job.title.isEmpty ? job.page : job.title,
        session,
        saver: saver,
      );
      await session.start(0);
      // Done when everything is heard and translated, or it gave up.
      while (q.session == session) {
        final a = session.activity;
        if (a == SessionActivity.done || a == SessionActivity.failed) break;
        await Future<void>.delayed(const Duration(seconds: 2));
      }
      if (q.session != session) return; // forgotten or replaced meanwhile
      await saver.save();
      _lines[job.id] = session.cues.length;
      final failed = session.activity == SessionActivity.failed;
      q.state = failed && session.cues.isEmpty
          ? PcJobState.failed
          : PcJobState.done;
      q.detail = failed ? (session.error ?? session.stage) : 'Xong';
      AppLog.i(
        'máy tính',
        '${q.state == PcJobState.done ? 'Xong' : 'Lỗi'} '
            '${job.title.isEmpty ? job.id : job.title}: '
            '${session.cues.length} câu',
      );
    } catch (e) {
      q.state = PcJobState.failed;
      q.detail = '$e';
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
      await _save();
      notifyListeners();
      _pump();
    }
  }
}
