import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'subtitle_session.dart';
import 'subtitle_store.dart';
import 'keep_awake.dart';
import 'open_page.dart';
import 'app_log.dart';
import 'background_subtitles.dart';
import 'bookmarks.dart';
import 'batch_retranslate.dart';

/// The subtitles being made right now, if any, so other screens (the
/// subtitle store) can show their progress.
class ActiveWork {
  ActiveWork({
    required this.id,
    required this.title,
    required this.session,
    this.saver,
    this.onSave,
    this.hidden = false,
    this.autoFinish = true,
  });

  /// Store id of the page or library file (see SubtitleStore.idFor).
  final String id;
  final String title;
  final SubtitleSession session;
  final SessionSaver? saver;
  final Future<void> Function(SubtitleSession)? onSave;
  final bool hidden;
  final bool autoFinish;
  bool _finishing = false;
  Future<void> _saving = Future.value();
  Timer? _saveTimer;
  int _savedRevision = -1;
  bool _savedWaitingForAudio = false;
  late final VoidCallback _listener = _changed;

  void _changed() {
    KeepAwake.hold(this, KeepAwake.needed(session));
    BackgroundSubtitles.instance.update(
      session,
      active:
          session.activity != SessionActivity.failed &&
          !session.stopped &&
          !session.canFetchMissingAudio,
      fraction: session.progressFraction,
    );
    if (session.canFetchMissingAudio && !_savedWaitingForAudio) {
      _savedWaitingForAudio = true;
      unawaited(_persist(force: true));
    }
    if (autoFinish &&
        session.readyToFinish &&
        !_finishing &&
        !_stopping.containsKey(session)) {
      _finishing = true;
      unawaited(_finish());
    }
  }

  Future<void> _persist({bool force = false}) => _saving = _saving.then((
    _,
  ) async {
    if (_finishing || (!force && _savedRevision == session.cueRevision)) return;
    final revision = session.cueRevision;
    try {
      await saver?.save();
      await onSave?.call(session);
      _savedRevision = revision;
    } catch (e) {
      AppLog.e('phụ đề', 'Chưa lưu được phiên $id: $e');
    }
  });

  Future<void> _finish() async {
    _saveTimer?.cancel();
    try {
      // Yield before detaching or disposing: this can start inside notifyListeners.
      await _saving;
      if (!session.readyToFinish || _stopping.containsKey(session)) return;
      await saver?.close();
      await onSave?.call(session);
      if (!session.readyToFinish || _stopping.containsKey(session)) return;
      await session.markAudioCompleted();
      final emptyNoAudio =
          saver != null &&
          session.cues.isEmpty &&
          session.audioAvailability.seconds <= 0;
      await session.closeAudio();
      if (!session.readyToFinish || _stopping.containsKey(session)) return;
      if (emptyNoAudio) {
        final onDisk = await SubtitleStore.load(id);
        if (onDisk == null || onDisk.cues.isEmpty) {
          await SubtitleStore.dropEmpty(id);
        }
      }
      // Ngoại lệ E4: giữ nguyên thư mục đã xếp khi hoàn tất thay vì tự xoá về gốc.
      if (session.stopped || !_running.containsKey(session)) return;
      _completedSessions[session] = true;
      BackgroundSubtitles.instance.finish(session);
      forgetStopped(id);
      end(session);
      session.dispose();
    } catch (e) {
      AppLog.e('phụ đề', 'Chưa hoàn tất lưu phiên: $e');
      if (_running.containsKey(session) && !session.stopped) {
        session.reportSaveFailure(e);
      }
    } finally {
      _finishing = false;
    }
  }

  static final current = ValueNotifier<ActiveWork?>(null);
  static final _running = <SubtitleSession, ActiveWork>{};
  static final _stopping = <SubtitleSession, Future<void>>{};
  static final _closingAudio = <String, Future<void>>{};
  static final _restoring = <String, Future<void>>{};
  static final _restoringPages = <String, Future<void>>{};

  static bool isRestoring(String id) => _restoring.containsKey(id);

  static Future<void> waitForRestore(String id) async {
    final pending = _restoring[id];
    if (pending != null) await pending;
  }

  static Future<void> waitForRestorePage(String page) async {
    if (page.isEmpty) return;
    final key = _pageKey(page);
    final pending = _restoringPages[key];
    if (pending != null) await pending;
  }

  static Future<T> trackRestore<T>(
    String id,
    String page,
    Future<T> Function() action,
  ) {
    final future = action();
    final marker = future.then<void>((_) {}, onError: (Object _) {});
    _restoring[id] = marker;
    final pageKey = page.isEmpty ? '' : _pageKey(page);
    if (pageKey.isNotEmpty) _restoringPages[pageKey] = marker;
    return future.whenComplete(() {
      if (identical(_restoring[id], marker)) _restoring.remove(id);
      if (pageKey.isNotEmpty && identical(_restoringPages[pageKey], marker)) {
        _restoringPages.remove(pageKey);
      }
    });
  }

  static Future<void> waitForAudio(String id) async {
    for (final entry in _stopping.entries.toList()) {
      if (entry.key.videoId == id) {
        await entry.value;
        await entry.key.closeAudio();
      }
    }
    await _closingAudio[id];
  }

  static final all = ValueNotifier<List<ActiveWork>>(const []);
  static ActiveWork? find(String id) =>
      _running.values.where((work) => work.id == id).firstOrNull;

  static String _pageKey(String page) => SubtitleStore.pageKey(page);

  /// The work for this video: by its store id, or (pages give a video a new
  /// signed address on every visit) the same film by [sameFilm]: same page,
  /// same length and, when known, same page title. Never another episode
  /// of the page: its audio would be heard into this film's subtitles.
  static ActiveWork? findVideo(
    String id,
    String page,
    double duration, {
    String pageTitle = '',
    String source = '',
  }) {
    final exact = find(id);
    if (exact != null) return exact;
    return _running.values.where((work) {
      final saver = work.saver;
      if (saver == null) return false;
      if (duration <= 0) {
        return _pageKey(saver.page) == _pageKey(page) &&
            !differentMediaSource(source, saver.source) &&
            (source.isEmpty || saver.source.isEmpty || source == saver.source);
      }
      return sameFilm(
        page: page,
        duration: duration,
        title: pageTitle,
        source: source,
        otherPage: saver.page,
        otherDuration: work.session.duration,
        otherTitle: saver.pageTitle,
        otherSource: saver.source,
      );
    }).firstOrNull;
  }

  /// Running work for a page (any of its videos), for the browser's
  /// "subtitles are being made here" bar.
  static ActiveWork? onPage(String page) {
    final key = _pageKey(page);
    return _running.values
        .where((w) => w.saver != null && _pageKey(w.saver!.page) == key)
        .firstOrNull;
  }

  static bool isRunning(SubtitleSession session) =>
      _running.containsKey(session);

  static void begin(
    String id,
    String title,
    SubtitleSession session, {
    SessionSaver? saver,
    Future<void> Function(SubtitleSession)? onSave,
    bool hidden = false,
    bool autoFinish = true,
  }) {
    if (_running.containsKey(session)) return;
    if (find(id) != null) throw StateError('Video đã có phiên dịch: $id');
    session.audioTitle = title;
    session.audioPage = saver?.page ?? '';
    session.audioHidden = hidden;
    session.seedTitleTags(title);
    SubtitleSession.onAiMetadataApplied ??=
        (pageUrl, {suggestedTitle = '', suggestedTags = const []}) =>
            Bookmarks.applyAiMetadata(
              pageUrl,
              suggestedTitle: suggestedTitle,
              suggestedTags: suggestedTags,
            );
    final work = ActiveWork(
      id: id,
      title: title,
      session: session,
      saver: saver,
      onSave: onSave,
      hidden: hidden,
      autoFinish: autoFinish,
    );
    _running[session] = work;
    BackgroundSubtitles.instance.begin(session);
    forgetStopped(id);
    _noteUnfinished(work);
    if (!hidden) unawaited(saver?.keepPlace());
    if (!hidden && (saver != null || id.startsWith('file:'))) {
      session.managesFilmMetadata = BatchRetranslate.enqueueAutomaticMetadata(
        id,
        title: saver?.pageTitle.isNotEmpty == true ? saver!.pageTitle : title,
        description: session.filmDescription,
      );
    }
    session.addListener(work._listener);
    if (onSave != null || saver == null) {
      work._saveTimer = Timer.periodic(
        const Duration(seconds: 5),
        (_) => unawaited(work._persist()),
      );
    }
    work._changed();
    all.value = List.unmodifiable(_running.values);
    current.value = work;
  }

  /// Work the user stopped, kept as cards with "Làm tiếp" until hidden.
  static final stopped = ValueNotifier<List<StoppedWork>>(const []);
  static final _stoppedSessions = Expando<bool>();
  static final _completedSessions = Expando<bool>();
  static bool wasCompleted(SubtitleSession session) =>
      _completedSessions[session] == true;

  /// The user stopped this session (screens showing it should let go).
  static bool wasStopped(SubtitleSession session) =>
      _stoppedSessions[session] == true;

  static void forgetStopped(String id) {
    final removedUnfinished =
        find(id) == null && _unfinished.remove(id) != null;
    _pausedForResume.remove(id);
    final kept = stopped.value.where((w) => w.id != id).toList();
    if (kept.length != stopped.value.length) {
      stopped.value = List.unmodifiable(kept);
      unawaited(_writeKept());
    } else if (removedUnfinished) {
      unawaited(_writeKept());
    }
  }

  /// Shows [w] with "Làm tiếp" (also after the app was closed).
  static void remember(StoppedWork w) {
    stopped.value = List.unmodifiable([
      w,
      ...stopped.value.where((s) => s.id != w.id),
    ]);
    unawaited(_writeKept());
  }

  // ---- kept across closing the app ----
  //
  // iOS ends the app without warning. Work that was running then, and the
  // "stopped" cards, are written down so nothing waits in vain: next time
  // the films carry on (from the audio already fetched) or wait with
  // "Làm tiếp".

  static final _unfinished = <String, StoppedWork>{};

  /// Films that can be found again after the app was closed: on the web, in
  /// the cloud, on the computer, or a file of the library. Hidden videos
  /// are never written down.
  bool get _canRemember =>
      !hidden &&
      (_page.startsWith('http') || isMediaPage(_page) || id.startsWith('file:'));
  String get _page => saver?.page ?? '';

  static void _noteUnfinished(ActiveWork work) {
    final page = work._page;
    if (!work._canRemember) return;
    _unfinished[work.id] = StoppedWork(
      id: work.id,
      title: work.title,
      page: page,
      label: 'Đang làm dở khi app tắt',
    );
    unawaited(_writeKept());
  }

  static Future<void> _kept = Future.value();
  static Future<void> _writeKept() => _kept = _kept.then((_) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        'unfinishedWork',
        jsonEncode([for (final w in _unfinished.values) w.toJson()]),
      );
      await prefs.setString(
        'stoppedWork',
        jsonEncode([for (final w in stopped.value) w.toJson()]),
      );
    } catch (_) {}
  });

  /// At launch: puts back the "stopped" cards and returns the work that
  /// was still running when the app was closed (to carry on).
  static Future<List<StoppedWork>> restoreKept() async {
    List<StoppedWork> read(SharedPreferences prefs, String key) {
      try {
        return [
          for (final j in jsonDecode(prefs.getString(key) ?? '[]') as List)
            if (j is Map<String, Object?>) StoppedWork.fromJson(j),
        ];
      } catch (_) {
        return const [];
      }
    }

    await _kept;
    final prefs = await SharedPreferences.getInstance();
    final kept = read(prefs, 'stoppedWork');
    final left = read(
      prefs,
      'unfinishedWork',
    ).where((w) => find(w.id) == null).toList();
    stopped.value = List.unmodifiable([
      ...stopped.value,
      for (final w in kept)
        if (!stopped.value.any((s) => s.id == w.id) && find(w.id) == null) w,
    ]);
    // Written again as each one starts.
    _unfinished.removeWhere((id, _) => left.any((w) => w.id == id));
    await _writeKept();
    return left;
  }

  static final _previousModes = <SubtitleSession, SubtitleMode>{};
  static final _pausedForResume = <String>{};

  /// When leaving the app cleanly into the background, switch follow-mode
  /// sessions to whole-film mode so recognition keeps going past 240 s.
  static void enterBackground() {
    for (final work in _running.values) {
      final session = work.session;
      if (session.stopped || session.mode == SubtitleMode.whole) continue;
      _previousModes[session] = session.mode;
      session.mode = SubtitleMode.whole;
    }
  }

  /// Restores modes changed by [enterBackground] when the user returns.
  static void leaveBackground() {
    for (final entry in _previousModes.entries.toList()) {
      if (_running.containsKey(entry.key) && !entry.key.stopped) {
        entry.key.mode = entry.value;
      }
    }
    _previousModes.clear();
  }

  static List<String> takePausedForResumeIds() {
    final ids = _pausedForResume.toList();
    _pausedForResume.clear();
    return ids;
  }

  /// Called when iOS ends/expires the background task: saves progress and
  /// leaves the job in `unfinishedWork` + `waiting: true` so `autoCarryOn`
  /// resumes automatically instead of marking it permanently stopped.
  static Future<void> pauseForBackgroundExpiration() async {
    final works = List.of(_running.values);
    if (works.isEmpty) return;
    AppLog.i(
      'sub nền',
      'Hệ thống hết thời gian chạy nền (${works.length} việc), lưu để làm tiếp',
    );
    for (final work in works) {
      final session = work.session;
      _noteUnfinished(work);
      session.requestStop();
      try {
        await (() async {
          await work.saver?.close();
          await work.onSave?.call(session);
        })().timeout(const Duration(seconds: 3), onTimeout: () {});
      } catch (e) {
        AppLog.e('phụ đề', 'Lưu khi tạm dừng nền: $e');
      }
      _running.remove(session);
      _previousModes.remove(session);
      work._saveTimer?.cancel();
      work.session.removeListener(work._listener);
      KeepAwake.hold(work, false);
      BackgroundSubtitles.instance.cancel(session);
      final page = work.saver?.page ?? '';
      if (work._canRemember) {
        _pausedForResume.add(work.id);
        stopped.value = List.unmodifiable([
          StoppedWork(
            id: work.id,
            title: work.title,
            page: page,
            label: 'Chờ làm tiếp (tạm dừng khi chạy nền)',
            waiting: true,
          ),
          ...stopped.value.where((w) => w.id != work.id),
        ]);
      }
      session.dispose();
      final closing = session.closeAudio().catchError((Object _) {});
      _closingAudio[session.videoId] = closing;
      unawaited(
        closing.whenComplete(() {
          if (identical(_closingAudio[session.videoId], closing)) {
            _closingAudio.remove(session.videoId);
          }
        }),
      );
    }
    await _writeKept();
    all.value = List.unmodifiable(_running.values);
    current.value = _running.values.lastOrNull;
  }

  /// Screens detach without stopping. Only this explicit action disposes work.
  ///
  /// Stops at once: ffmpeg, recognisers and translation requests are
  /// cancelled first, then the lines made so far are saved (at most 3 s, so
  /// a stuck write or network never keeps the button from working).
  static Future<void> stop(SubtitleSession? session) {
    if (session == null) return Future.value();
    if (wasCompleted(session)) return Future.value();
    if (_stopping[session] case final Future<void> pending) return pending;
    final work = _running[session];
    // Already stopped elsewhere but still listed: finish the job anyway.
    if (session.stopped && work == null) return Future.value();
    final done = Completer<void>();
    _stopping[session] = done.future;
    _stoppedSessions[session] = true;
    session.requestStop();
    AppLog.i('phụ đề', 'Dừng dịch ${work?.title ?? ''}');
    unawaited(() async {
      try {
        try {
          await (() async {
            await work?.saver?.close();
            await work?.onSave?.call(session);
          })().timeout(
            const Duration(seconds: 3),
            onTimeout: () {
              AppLog.e('phụ đề', 'Lưu khi dừng quá 3 giây, dừng luôn');
            },
          );
        } catch (e) {
          AppLog.e('phụ đề', 'Lưu khi dừng: $e');
        } finally {
          var removePlaceholder = false;
          if (work != null &&
              work.saver != null &&
              session.cues.isEmpty &&
              session.audioAvailability.seconds <= 0) {
            try {
              final audio = await session.audioStore.availability(
                session.videoId,
                duration: session.duration,
                includeHidden: work.hidden,
              );
              removePlaceholder = audio.seconds <= 0;
            } catch (_) {
              removePlaceholder = false;
            }
          }
          if (work != null && !removePlaceholder) _remember(work);
          end(session);
          session.dispose();
          // Audio writers close in the background; the stop is done.
          final closing = session.closeAudio().catchError((Object e) {
            AppLog.e('âm thanh', 'Đóng âm thanh sau khi dừng: $e');
          });
          _closingAudio[session.videoId] = closing;
          unawaited(
            closing.whenComplete(() {
              if (identical(_closingAudio[session.videoId], closing)) {
                _closingAudio.remove(session.videoId);
              }
            }),
          );
          if (removePlaceholder && work != null) {
            try {
              final onDisk = await SubtitleStore.load(work.id);
              if (onDisk == null || onDisk.cues.isEmpty) {
                await SubtitleStore.dropEmpty(work.id);
              }
            } catch (_) {
              // Headless unit tests without SubtitleStore path override may lack
              // a platform path_provider implementation during tearDown.
            }
          }
        }
        done.complete();
      } catch (e, st) {
        done.completeError(e, st);
      } finally {
        _stopping.remove(session);
      }
    }());
    return done.future;
  }

  static Future<void> persist(String id) async {
    final work = find(id);
    if (work == null) return;
    await work.saver?.save();
    await work.onSave?.call(work.session);
  }

  /// Removes this session and shows another tab's work if any remains.
  static void _remember(ActiveWork work) {
    final page = work.saver?.page ?? '';
    if (!work._canRemember) return;
    final s = work.session;
    final percent = s.duration > 0
        ? ' · ${(coveredSeconds(s.covered) / s.duration * 100).clamp(0, 100).round()}%'
        : '';
    stopped.value = List.unmodifiable([
      StoppedWork(
        id: work.id,
        title: work.title,
        page: page,
        label: '${s.cues.length} dòng$percent',
      ),
      ...stopped.value.where((w) => w.id != work.id),
    ]);
    unawaited(_writeKept());
  }

  static void end(SubtitleSession? session) {
    final work = _running.remove(session);
    if (work != null) {
      if (_unfinished.remove(work.id) != null) unawaited(_writeKept());
      work._saveTimer?.cancel();
      work.session.removeListener(work._listener);
      KeepAwake.hold(work, false);
      if (!wasCompleted(session!)) BackgroundSubtitles.instance.cancel(session);
      all.value = List.unmodifiable(_running.values);
    }
    if (session != null && current.value?.session == session) {
      current.value = _running.values.lastOrNull;
    }
  }
}

/// A stopped piece of work, shown in the subtitle store with "Làm tiếp".
class StoppedWork {
  const StoppedWork({
    required this.id,
    required this.title,
    required this.page,
    required this.label,
    this.waiting = false,
  });
  final String id, title, page, label;

  /// Left unfinished when the app was closed (not stopped by the user).
  final bool waiting;

  Map<String, Object?> toJson() => {
    'id': id,
    'title': title,
    'page': page,
    'label': label,
    if (waiting) 'waiting': true,
  };

  static StoppedWork fromJson(Map<String, Object?> j) => StoppedWork(
    id: '${j['id']}',
    title: '${j['title'] ?? ''}',
    page: '${j['page'] ?? ''}',
    label: '${j['label'] ?? ''}',
    waiting: j['waiting'] == true,
  );
}
