import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:video_player/video_player.dart';

import '../widgets/session_retry.dart';
import '../services/bookmarks.dart';
import '../models/cue.dart';
import '../services/active_work.dart';
import '../services/app_log.dart';
import '../services/app_settings.dart';
import '../services/cloud/media_probe.dart';
import '../services/cloud/storage_quota.dart';
import '../services/crash_trail.dart';
import '../services/keep_awake.dart';
import '../services/open_page.dart';
import '../services/openrouter_translator.dart';
import '../services/playback_trace.dart';
import '../services/subtitle_session.dart';
import '../services/subtitle_store.dart';
import '../services/transfer/playback_stats.dart';
import '../services/video_library.dart';
import '../services/watch_position.dart';
import '../widgets/activity_icon.dart';
import '../widgets/common.dart';
import '../widgets/subtitle_details.dart';
import '../widgets/subtitle_import.dart';
import '../widgets/subtitle_style.dart';
import '../widgets/subtitle_revision.dart';
import '../widgets/video_language.dart';
import 'export_sheet.dart';
import 'retained_audio_screen.dart';

/// Plays a library video or a stream found in the browser, with subtitles
/// drawn by the app (so they also show in full screen) and speed up to 2.5x.
class PlayerScreen extends StatefulWidget {
  const PlayerScreen({
    super.key,
    required this.title,
    this.item,
    this.url,
    this.headers = const {},
    this.startAt = 0,
    this.autoSubtitles = false,
    this.page,
    this.problem,
    this.onRetry,
    this.stats,
    this.resumePosition = true,
    this.inspectStream,
    this.switchStreamLabel,
    this.onSwitchStream,
  }) : assert(item != null || url != null);

  final String title;
  final VideoItem? item;
  final String? url;
  final Map<String, String> headers;
  final double startAt;
  final bool autoSubtitles;

  /// Web page the stream came from; its subtitles are kept in the store.
  final String? page;

  /// Why the source stopped answering (cloud, computer), shown with the
  /// error.
  final ValueListenable<String>? problem;

  /// Opens the video again from [at] seconds after an error.
  final void Function(double at)? onRetry;
  final PlaybackStats? stats;
  final bool resumePosition;
  final Future<void> Function()? inspectStream;
  final String? switchStreamLabel;
  final void Function(double at)? onSwitchStream;

  @override
  State<PlayerScreen> createState() => _PlayerScreenState();
}

class _PlayerScreenState extends State<PlayerScreen>
    with WidgetsBindingObserver {
  late final VideoPlayerController _player;
  SubtitleSession? _session;
  SessionSaver? _saver;

  /// Current lines came from a subtitle file.
  bool _fromFile = false;
  bool _canResume = false;
  List<Cue> _cues = [];
  bool _showSubs = true;
  bool _showControls = true;
  bool _saved = false;
  double _speed = 1;
  String? _error;
  Timer? _hide;
  final _cueNotifier = ValueNotifier<Cue?>(null);
  final _posNotifier = ValueNotifier<double>(0);
  double? _dragging;
  double? _seekTarget;
  Timer? _seekDebounce;
  bool _seeking = false;
  Stopwatch? _seekClock;
  double? _playbackStart;
  double? _seekLanded;
  bool _userPaused = false;
  bool? _lastObservedPlaying;
  late final _stats =
      widget.stats ?? PlaybackStats(widget.item == null ? 'Web' : 'Local');
  DateTime _lastPositionSave = DateTime(0);

  /// Where it was before an error (the player may reset to 0).
  double _lastGood = 0;

  /// Pinch zoom on the picture (subtitles and controls stay as they are).
  final _zoom = TransformationController();
  bool _zoomed = false;
  Size _viewSize = Size.zero;
  String _notifiedLanguage = '';

  /// Where the watch position of this video is kept.
  String? _storeId;
  String? get _positionKey => widget.item != null
      ? 'file:${widget.item!.file.absolute.path}'
      : widget.page == null
      ? null
      : _storeId ?? SubtitleStore.idForVideo(widget.page!, _input);

  /// Where the place in the film is kept: per page for web videos (with
  /// the length check WatchPosition does), like the browser, so a new
  /// signed video address does not lose it.
  String? get _watchKey => widget.item != null
      ? _positionKey
      : widget.page == null
      ? null
      : SubtitleStore.idFor(widget.page!);

  String get _input => widget.item?.file.path ?? widget.url!;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _zoom.addListener(_onZoom);
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    appSettings.addListener(_onSettings);
    ActiveWork.all.addListener(_onWorks);
    _player = widget.item != null
        ? VideoPlayerController.file(widget.item!.file)
        : VideoPlayerController.networkUrl(
            Uri.parse(widget.url!),
            httpHeaders: widget.headers,
          );
    _player.addListener(_onTick);
    _init();
  }

  Future<void> _init() async {
    try {
      await CrashTrail.guard(
        'Mở video bằng trình phát',
        () => _player.initialize(),
      );
      if (!mounted) return;
      _stats.initialized();
      final key = _watchKey;
      final resume = widget.startAt > 0 || key == null || !widget.resumePosition
          ? null
          : await WatchPosition.load(key, duration: _duration);
      final start = resume ?? widget.startAt;
      if (start > 0) {
        await _player.seekTo(Duration(milliseconds: (start * 1000).round()));
      }
      if (resume != null && mounted) {
        toast(context, 'Xem tiếp từ ${formatTime(resume)}');
      }
      if (!mounted) return;
      _playbackStart = _position;
      if (!_userPaused) {
        PlaybackTrace.instance.record(
          tabId: 'player',
          videoId: _input,
          state: 'play_cmd',
          source: PlaybackCommandSource.app,
          reason: 'player_init',
        );
        await _player.play();
      }
      final item = widget.item;
      final page = widget.page;
      if (item != null) {
        final saved = await VideoLibrary.loadCues(item);
        final state = await VideoLibrary.loadSubtitleState(item);
        if (saved.isNotEmpty && mounted) {
          setState(() {
            _cues = saved;
            _saved = state?.isWholeVideo ?? true;
            _canResume = state?.canResume ?? false;
            _fromFile = state?.imported ?? false;
          });
        }
      } else if (page != null) {
        final saved = await SubtitleStore.loadVideo(
          page,
          _input,
          duration: _duration,
          pageTitle: widget.title,
        );
        if (saved != null) _storeId = saved.id;
        if (saved != null && saved.cues.isNotEmpty && mounted) {
          setState(() {
            _cues = saved.cues;
            _saved = true;
            _fromFile = saved.imported;
            _canResume = saved.canResume;
          });
        }
      }
      final running = ActiveWork.find(_positionKey ?? _input);
      if (running != null && mounted) _attachWork(running);
      if (mounted) setState(() {});
      if (widget.autoSubtitles && (_cues.isEmpty || _canResume)) {
        _startSubtitles();
      }
      if (!mounted) return;
      _scheduleHide();
    } catch (e, st) {
      AppLog.e('trình phát', 'Không phát được: $e', st);
      _stats.failed('$e');
      if (mounted) {
        setState(
          () => _error = 'Không phát được video này.\n${AppLog.sanitize('$e')}',
        );
      }
    }
  }

  double get _position => _player.value.position.inMilliseconds / 1000;
  double get _duration => _player.value.duration.inMilliseconds / 1000;

  /// Stopped from the subtitle store: keep showing the lines made so far,
  /// let go of the disposed session.
  void _onWorks() {
    final session = _session;
    if (session == null ||
        (!ActiveWork.wasStopped(session) &&
            !ActiveWork.wasCompleted(session))) {
      return;
    }
    session.removeListener(_onSession);
    if (!mounted) return;
    setState(() {
      _cues = List.of(session.cues);
      _session = null;
      _saver = null;
      _canResume = !ActiveWork.wasCompleted(session);
      if (ActiveWork.wasCompleted(session)) _saved = true;
    });
  }

  void _onSettings() {
    _session?.parallel = appSettings.parallelSubtitles;
    _session?.mode = widget.item != null || appSettings.subWhole
        ? SubtitleMode.whole
        : SubtitleMode.follow;
    if (mounted) setState(() {});
  }

  void _savePosition({bool now = false}) {
    final key = _watchKey;
    if (key == null ||
        !_player.value.isInitialized ||
        _player.value.hasError ||
        _seeking) {
      return;
    }
    final time = DateTime.now();
    if (!now && time.difference(_lastPositionSave).inSeconds < 5) return;
    _lastPositionSave = time;
    WatchPosition.save(key, _position, _duration);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.inactive) {
      if (_player.value.isPlaying) {
        PlaybackTrace.instance.record(
          tabId: 'player',
          videoId: _input,
          state: 'pause_cmd',
          source: PlaybackCommandSource.app,
          reason: 'app_background',
        );
        unawaited(_player.pause());
      }
    }
  }

  void _onTick() {
    if (!mounted) return;
    final value = _player.value;
    _stats.buffering(value.isBuffering);
    if (_lastObservedPlaying != value.isPlaying && !value.isBuffering) {
      _lastObservedPlaying = value.isPlaying;
      PlaybackTrace.instance.record(
        tabId: 'player',
        videoId: _input,
        state: value.isPlaying ? 'playing' : 'paused',
        source: _userPaused
            ? PlaybackCommandSource.user
            : PlaybackCommandSource.app,
        reason: 'player_state',
      );
    }
    if (value.hasError && _error == null) {
      // The source went away while playing (Wi-Fi, computer closed).
      final why = AppLog.sanitize(_player.value.errorDescription ?? '');
      _stats.failed(why);
      setState(() => _error = 'Video dừng vì lỗi khi đọc dữ liệu.\n$why');
      return;
    }
    final t = _position;
    final start = _playbackStart;
    if (start != null && value.isPlaying && !value.isBuffering && t > start) {
      _stats.startedPlaying();
      _playbackStart = null;
      unawaited(widget.inspectStream?.call());
    }
    final seekInFlight =
        _seeking || _seekTarget != null || _seekDebounce != null;
    final landed = _seekLanded;
    if (landed != null &&
        !seekInFlight &&
        !value.isBuffering &&
        (!value.isPlaying || t > landed || t >= _duration)) {
      _finishSeekMeasure(playing: value.isPlaying);
    }
    if (t > 0) _lastGood = t;
    _savePosition();
    _session?.foreground = true;
    if (!seekInFlight) {
      _session?.updatePosition(t, duration: _duration);
    }
    final displayPos = _dragging ?? _seekTarget ?? t;
    final cue = _showSubs ? cueAt(_cues, displayPos) : null;
    if (!identical(cue, _cueNotifier.value)) _cueNotifier.value = cue;
    if (_showControls && (_posNotifier.value - t).abs() > 0.05) {
      _posNotifier.value = t;
    }
  }

  Future<void> _startSubtitles() async {
    if (_session != null) return;
    final running = ActiveWork.find(_positionKey ?? _input);
    if (running != null) {
      _attachWork(running);
      return;
    }
    final page = widget.item == null ? widget.page : null;
    final saved = page == null
        ? await VideoLibrary.loadSubtitleState(widget.item!)
        : await SubtitleStore.loadVideo(
            page,
            _input,
            duration: _duration,
            pageTitle: widget.title,
          );
    if (!mounted || _session != null) return;
    if (page != null) {
      if (!await confirmShortVideoIfNeeded(
        context,
        _duration,
        webSource: true,
      )) {
        return;
      }
      if (!mounted || _session != null) return;
      _storeId = saved?.id;
    }
    if (saved != null && saved.imported) {
      setState(() {
        _fromFile = true;
        _cues = saved.cues;
        _showSubs = true;
        _canResume = false;
      });
      return;
    }
    final storedLanguage = widget.item == null
        ? ''
        : await VideoLibrary.subtitleLanguage(widget.item!);
    if (!mounted || _session != null) return;
    final alreadyRunning = ActiveWork.find(_positionKey ?? _input);
    if (alreadyRunning != null) {
      _attachWork(alreadyRunning);
      return;
    }
    final session = SubtitleSession(
      input: _input,
      videoId: _positionKey ?? _input,
      language: storedLanguage.isEmpty ? appSettings.language : storedLanguage,
      headers: widget.headers,
      saved: saved?.forSource(_input),
      initialCues: page == null ? _cues : const [],
      // A library file is local: making all of it costs no data.
      mode: appSettings.subWhole || widget.item != null
          ? SubtitleMode.whole
          : SubtitleMode.follow,
    )..addListener(_onSession);
    session.duration = _duration;
    if (page != null) {
      _saver = SessionSaver(
        session: session,
        page: saved?.page ?? page,
        source: _input,
        videoId: _positionKey ?? _input,
        title: widget.title,
        pageTitle: widget.title,
        duration: () => session.duration,
      );
    }
    setState(() {
      _session = session;
      _canResume = false;
      _cues = session.cues;
      _saved = false;
      _showSubs = true;
    });
    final item = widget.item;
    ActiveWork.begin(
      _positionKey ?? _input,
      widget.title,
      session,
      saver: _saver,
      hidden: item?.hidden ?? false,
      onSave: item == null
          ? null
          : (s) => VideoLibrary.saveCues(
              item,
              List.of(s.cues),
              language: s.language,
              covered: s.covered,
              duration: s.duration,
              complete: s.hasWholeVideo,
              imported: false,
            ),
    );
    session.start(_position);
  }

  void _onSession() {
    final session = _session;
    if (mounted && session?.stopped == true) {
      session!.removeListener(_onSession);
      setState(() {
        _cues = List.of(session.cues);
        _session = null;
        _saver = null;
        _canResume = true;
      });
      KeepAwake.hold(this, false);
      return;
    }
    KeepAwake.hold(this, KeepAwake.needed(session));
    if (session == null || !mounted) return;
    if (session.languageLocked && _notifiedLanguage != session.language) {
      _notifiedLanguage = session.language;
      toast(context, 'Ngôn ngữ: ${session.languageNotice}');
    }
    final item = widget.item;
    if (session.activity == SessionActivity.done &&
        !_saved &&
        item != null &&
        session.cues.isNotEmpty) {
      _saved = true;
      VideoLibrary.saveCues(
        item,
        session.cues,
        language: session.language,
        covered: session.covered,
        duration: session.duration,
        complete: session.hasWholeVideo,
        imported: false,
      );
    }
    setState(() {});
  }

  void _toggleSubs() {
    if ((_cues.isEmpty || _canResume) && _session == null) {
      _startSubtitles();
    } else {
      setState(() => _showSubs = !_showSubs);
    }
  }

  void _attachWork(ActiveWork work) {
    if (work.session.input != _input) {
      if (!isMediaPage(widget.page ?? '')) return;
      work.session.updateSource(_input, headers: widget.headers);
    }
    _session?.removeListener(_onSession);
    setState(() {
      _session = work.session;
      _saver = work.saver;
      _cues = work.session.cues;
      _canResume = false;
      _showSubs = true;
    });
    work.session.addListener(_onSession);
    work.session.updatePosition(_position, duration: _duration);
  }

  Future<void> _stopMaking() async {
    final session = _session;
    if (session == null) return;
    session.removeListener(_onSession);
    setState(() {
      _cues = List.of(session.cues);
      _session = null;
      _saver = null;
      _canResume = true;
    });
    await ActiveWork.stop(session);
  }

  Future<void> _fetchMissingAudio(SubtitleSession session) async {
    await _stopMaking();
    await ActiveWork.waitForAudio(session.videoId);
    if (mounted) await _startSubtitles();
  }

  Future<void> _revise() async {
    final id = _positionKey ?? _input;
    final language =
        _session?.language ??
        (widget.item == null
            ? (await SubtitleStore.loadVideo(
                    widget.page ?? '',
                    _input,
                  ))?.language ??
                  'auto'
            : await VideoLibrary.subtitleLanguage(widget.item!));
    final filmContext =
        _session?.filmContext ??
        (await SubtitleStore.load(id))?.filmContext ??
        '';
    if (!mounted) return;
    await showSubtitleRevision(
      context,
      videoId: id,
      filmContext: filmContext,
      language: language,
      title: widget.title,
      currentCues: () => List.of(_session?.cues ?? _cues),
      onContextChanged: (nextContext) async {
        // Ngoại lệ E8: lưu thẳng bối cảnh đã sửa/tóm tắt vào SubtitleStore & phiên đang chạy.
        _session?.updateFilmContextOnly(nextContext);
        if (widget.item == null) {
          final latest = await SubtitleStore.load(id);
          if (latest != null) {
            await SubtitleStore.save(latest.withContext(nextContext));
          }
        }
      },
      onMetadataChanged: (meta) async {
        _session?.applySummaryMetadata(meta);
        if (widget.item == null) {
          final latest = await SubtitleStore.load(id);
          if (latest != null) {
            final nextTitle =
                !latest.userTitled && meta.suggestedTitle.isNotEmpty
                ? meta.suggestedTitle
                : latest.title;
            final nextTags = mergeFilmTags(latest.tags, meta.suggestedTags);
            await SubtitleStore.save(
              latest.withMetadata(
                filmContext: meta.filmContext,
                title: nextTitle,
                tags: nextTags,
                aiTitled: meta.suggestedTitle.isNotEmpty && !latest.userTitled
                    ? true
                    : latest.aiTitled,
              ),
            );
            if (latest.page.startsWith('http') &&
                ((!latest.userTitled && meta.suggestedTitle.isNotEmpty) ||
                    meta.suggestedTags.isNotEmpty)) {
              await Bookmarks.applyAiMetadata(
                latest.page,
                suggestedTitle: !latest.userTitled ? meta.suggestedTitle : '',
                suggestedTags: meta.suggestedTags,
              );
            }
          }
        }
      },
      onApply: (next) async {
        if (!mounted) return;
        if (_session case final SubtitleSession s) {
          s.applyCues(next);
          await ActiveWork.persist(id);
        } else {
          setState(() => _cues = next);
          await _keepCues(language: language);
        }
      },
    );
  }

  Future<void> _changeLanguage() async {
    final code = await chooseVideoLanguage(
      context,
      _session?.language ?? 'auto',
    );
    if (code == null || !mounted) return;
    if (_session case final SubtitleSession session) {
      await session.selectLanguage(code);
      await ActiveWork.persist(session.videoId);
    } else {
      final page = widget.page;
      if (page != null) {
        final saved = await SubtitleStore.loadVideo(
          page,
          _input,
          duration: _duration,
          pageTitle: widget.title,
        );
        if (saved != null) await SubtitleStore.save(saved.withLanguage(code));
      } else if (widget.item case final VideoItem item) {
        await VideoLibrary.saveCues(item, _cues, language: code);
      }
    }
  }

  void _scheduleHide() {
    _hide?.cancel();
    _hide = Timer(const Duration(seconds: 4), () {
      if (mounted && _player.value.isPlaying) {
        setState(() => _showControls = false);
      }
    });
  }

  void _tap() {
    setState(() => _showControls = !_showControls);
    if (_showControls) _scheduleHide();
  }

  void _seekBy(double delta) {
    _seekDebounce?.cancel();
    _seekClock = Stopwatch()..start();
    _seekLanded = null;
    final nextTarget = ((_seekTarget ?? _position) + delta).clamp(
      0.0,
      _duration,
    );
    _cueNotifier.value = _showSubs ? cueAt(_cues, nextTarget) : null;
    _posNotifier.value = nextTarget;
    setState(() => _seekTarget = nextTarget);
    _seekDebounce = Timer(const Duration(milliseconds: 300), () {
      _seekDebounce = null;
      unawaited(_applySeek());
    });
    _scheduleHide();
  }

  Future<void> _applySeek() async {
    final target = _seekTarget;
    if (_seeking ||
        target == null ||
        _dragging != null ||
        _seekDebounce != null) {
      return;
    }
    final measure = _seekClock;
    _seeking = true;
    PlaybackTrace.instance.record(
      tabId: 'player',
      videoId: _input,
      state: 'seek',
      source: PlaybackCommandSource.user,
      reason: 'player_seek',
    );
    try {
      await _player.seekTo(Duration(milliseconds: (target * 1000).round()));
      if (!mounted) return;
      if (identical(measure, _seekClock)) {
        final landed = _position;
        _cueNotifier.value = _showSubs ? cueAt(_cues, landed) : null;
        _posNotifier.value = landed;
        setState(() => _seekTarget = null);
        _session?.updatePosition(landed, duration: _duration, seek: true);
        if (_player.value.isPlaying) {
          _seekLanded = landed;
        } else {
          _finishSeekMeasure(playing: false);
        }
      }
    } catch (e) {
      if (!mounted) return;
      if (identical(measure, _seekClock)) {
        setState(() => _seekTarget = null);
        _seekClock = null;
      }
      _stats.failed('$e');
    } finally {
      _seeking = false;
    }
    if (mounted && !identical(measure, _seekClock)) await _applySeek();
  }

  void _finishSeekMeasure({required bool playing}) {
    final clock = _seekClock;
    _seekLanded = null;
    _seekClock = null;
    if (clock != null) _stats.seekFinished(clock, playing: playing);
  }

  Future<void> _importFile() async {
    await _player.pause();
    if (!mounted) return;
    if (_cues.isNotEmpty &&
        !await confirmMany(
          context,
          'Thay thế phụ đề hiện có?',
          'Thay ${_cues.length} dòng phụ đề hiện có bằng file phụ đề mới?',
          action: 'Chọn file',
        )) {
      return;
    }
    if (!mounted) return;
    final imported = await importSubtitleFile(context);
    if (imported == null || !mounted) return;
    _session?.removeListener(_onSession);
    await ActiveWork.stop(_session);
    if (!mounted) return;
    _saver = null;
    setState(() {
      _session = null;
      _cues = imported.cues;
      _canResume = false;
      _saved = true;
      _fromFile = true;
      _showSubs = true;
    });
    await _keepCues(language: imported.language, importedOverride: true);
    final id = widget.item == null
        ? _positionKey ?? SubtitleStore.idForVideo(widget.page!, _input)
        : 'file:${widget.item!.file.absolute.path}';
    if (imported.picture != null) {
      await Bookmarks.saveThumb(
        Bookmarks.subtitlePictureKey(id),
        imported.picture!,
      );
    }
    if (imported.translateInBackground) {
      final item = widget.item;
      enqueueImportedSubtitleTranslation(
        id,
        onDone: (err) async {
          if (!mounted || !_fromFile) return;
          if (err != null) {
            toast(context, 'Dịch phụ đề bị gián đoạn: $err');
            return;
          }
          final fresh = item != null
              ? await VideoLibrary.loadCues(item)
              : ((await SubtitleStore.load(id))?.cues ?? const <Cue>[]);
          if (!mounted || !_fromFile || fresh.isEmpty) return;
          setState(() => _cues = fresh);
          toast(context, 'Đã dịch xong phụ đề đã nhập');
        },
      );
    } else if (imported.summarizeContextInBackground) {
      enqueueImportedSubtitleContextOnly(
        id,
        onDone: (err) {
          if (mounted && err == null && _fromFile) {
            toast(context, 'Đã tạo xong bối cảnh cho phụ đề đã nhập');
          }
        },
      );
    }
    if (mounted) {
      toast(
        context,
        imported.translateInBackground
            ? 'Đã nhập ${imported.cues.length} dòng — đang dịch ngầm sang tiếng Việt'
            : 'Đã nhập ${imported.cues.length} dòng phụ đề',
      );
    }
    await _player.play();
  }

  /// Stores the current lines with the video or the web page, preserving
  /// existing metadata unless importing a brand-new subtitle file.
  Future<void> _keepCues({String? language, bool? importedOverride}) async {
    final item = widget.item;
    final page = widget.page;
    if (item != null) {
      await VideoLibrary.saveCues(
        item,
        _cues,
        language: language ?? _session?.language ?? '',
        complete: importedOverride == true || _fromFile ? true : null,
        imported: importedOverride ?? (_fromFile ? true : null),
      );
    } else if (page != null) {
      final id = _positionKey ?? SubtitleStore.idForVideo(page, _input);
      final old = await SubtitleStore.load(id);
      if (importedOverride == true) {
        await SubtitleStore.save(
          SavedSubs.forImport(
            id: id,
            title: widget.title,
            page: page,
            source: _input,
            language: language ?? old?.language ?? '',
            cues: _cues,
            duration: _duration,
            pageTitle: widget.title,
            previous: old,
            preserveContext: false,
          ),
        );
      } else {
        await SubtitleStore.save(
          SavedSubs(
            id: id,
            title: old != null && old.title.isNotEmpty ? old.title : widget.title,
            page: old != null && old.page.isNotEmpty ? old.page : page,
            source: old != null && old.source.isNotEmpty ? old.source : _input,
            language: language ?? old?.language ?? '',
            updated: DateTime.now(),
            cues: _cues,
            covered: old?.covered ?? const [],
            duration: _duration > 0 ? _duration : (old?.duration ?? 0),
            filmContext: old?.filmContext ?? '',
            complete: old?.complete ?? false,
            pageTitle: old?.pageTitle ?? widget.title,
            imported: old?.imported ?? false,
            tags: old?.tags ?? const [],
            userTitled: old?.userTitled ?? false,
            aiTitled: old?.aiTitled ?? false,
            replaceCues: old?.replaceCues ?? false,
            replaceTags: old?.replaceTags ?? false,
            speed: old?.speed ?? 1,
            rating: old?.rating ?? 0,
          ),
        );
      }
    }
  }

  Future<void> _shift(double seconds) async {
    setState(() => _cues = shiftCues(_cues, seconds));
    await _keepCues();
    if (mounted) {
      toast(
        context,
        seconds < 0
            ? 'Phụ đề sớm hơn ${-seconds} giây'
            : 'Phụ đề muộn hơn $seconds giây',
      );
    }
  }

  Future<void> _export() async {
    final item = widget.item;
    if (item == null) return;
    await _player.pause();
    if (!mounted) return;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (_) => ExportSheet(
        item: item,
        duration: _duration,
        cues: List.of(_cues),
        subtitlesComplete: _saved,
        initialSpeed: _speed,
      ),
    );
  }

  void _onZoom() {
    final zoomed = _zoom.value.getMaxScaleOnAxis() > 1.01;
    if (zoomed != _zoomed && mounted) setState(() => _zoomed = zoomed);
  }

  /// Zoomed: back to the whole picture. Not zoomed: fill the screen
  /// (crops the sides or top and bottom), from the middle.
  void _toggleZoom() {
    if (_zoomed) {
      _zoom.value = Matrix4.identity();
    } else {
      final w = _viewSize.width, h = _viewSize.height;
      final ratio = _player.value.aspectRatio;
      if (w <= 0 || h <= 0 || ratio <= 0) return;
      final fitW = w / h > ratio ? h * ratio : w;
      final fitH = w / h > ratio ? h : w / ratio;
      var scale = math.max(w / fitW, h / fitH);
      if (scale < 1.05) scale = 2;
      _zoom.value = Matrix4.diagonal3Values(scale, scale, 1)
        ..setTranslationRaw(w / 2 * (1 - scale), h / 2 * (1 - scale), 0);
    }
    _scheduleHide();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _zoom
      ..removeListener(_onZoom)
      ..dispose();
    _seekDebounce?.cancel();
    _stats.buffering(false);
    // Leaving the player: its work (if it goes on) becomes background.
    _session?.foreground = false;
    _hide?.cancel();
    KeepAwake.hold(this, false);
    appSettings.removeListener(_onSettings);
    ActiveWork.all.removeListener(_onWorks);
    _savePosition(now: true);
    _cueNotifier.dispose();
    _posNotifier.dispose();
    _player.removeListener(_onTick);
    _player.dispose();
    _session?.removeListener(_onSession);
    _session?.mode = SubtitleMode.whole;
    _saver?.save();
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    super.dispose();
  }

  void _showPlaybackStats() {
    final item = widget.item;
    if (item != null && _stats.info == null) {
      unawaited(() async {
        try {
          _stats.media(
            info: await MediaProbe.info(item.file.path, keyframes: false),
            bytes: await item.file.length(),
          );
        } catch (_) {}
      }());
    }
    String ms(int? time) => time == null ? '—' : '$time ms';
    showDialog<void>(
      context: context,
      builder: (dialog) => ListenableBuilder(
        listenable: Listenable.merge([_player, _stats]),
        builder: (context, _) {
          final value = _player.value;
          final position = value.position;
          final buffered = value.buffered
              .where(
                (range) => range.start <= position && range.end >= position,
              )
              .map((range) => (range.end - position).inMilliseconds)
              .fold<int>(0, math.max);
          final info = _stats.info;
          final faststart = _stats.remoteFaststart ?? info?.faststart;
          final size = _stats.fileBytes;
          final status = _stats.status;
          final entries = {
            'Nguồn': _stats.source,
            'Khởi tạo': ms(_stats.initializedMs),
            'Bắt đầu phát (ước tính)': ms(_stats.firstPlaybackMs),
            'Tốc độ tải relay': _stats.bytesPerSecond > 0
                ? '${formatBytes(_stats.bytesPerSecond.round())}/s'
                : '—',
            'Bitrate': _stats.averageBitrate > 0
                ? '${(_stats.averageBitrate / 1e6).toStringAsFixed(2)} Mbps'
                : '—',
            'Codec': info?.codec.isNotEmpty == true ? info!.codec : '—',
            'Độ phân giải': value.size.isEmpty
                ? (info?.resolution ?? '—')
                : '${value.size.width.round()}×${value.size.height.round()}',
            'Dung lượng': size == null ? '—' : formatBytes(size),
            'Chỉ mục ở đầu': faststart == null
                ? '—'
                : faststart
                ? 'Có'
                : 'Chưa',
            'Đệm trước vị trí xem':
                '${(buffered / 1000).toStringAsFixed(1)} giây',
            'Số lần / tổng thời gian đệm':
                '${_stats.bufferingCount} / ${ms(_stats.bufferingMs)}',
            'Tua gần nhất': ms(_stats.seekMs),
            'HTTP': status?.toString() ?? '—',
            'Byte đầu từ relay': ms(_stats.relayFirstByteMs),
            'Lỗi gần nhất': _stats.error.isEmpty ? '—' : _stats.error,
          };
          return AlertDialog(
            title: const Text('Thống kê phát video'),
            content: SingleChildScrollView(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (final entry in entries.entries)
                    Text('${entry.key} · ${entry.value}'),
                ],
              ),
            ),
            actions: [
              if (widget.onSwitchStream != null)
                TextButton(
                  onPressed: () {
                    Navigator.pop(dialog);
                    widget.onSwitchStream!(
                      _error == null ? _position : _lastGood,
                    );
                  },
                  child: Text(widget.switchStreamLabel ?? 'Đổi nguồn phát'),
                ),
              TextButton(
                onPressed: () => Navigator.pop(dialog),
                child: const Text('Đóng'),
              ),
            ],
          );
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final ready = _player.value.isInitialized;
    return Scaffold(
      backgroundColor: Colors.black,
      body: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: _tap,
        child: Stack(
          fit: StackFit.expand,
          children: [
            if (_error != null)
              Center(
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (widget.problem case final problem?)
                        ValueListenableBuilder(
                          valueListenable: problem,
                          builder: (context, why, _) => why.isEmpty
                              ? const SizedBox.shrink()
                              : Padding(
                                  padding: const EdgeInsets.only(bottom: 12),
                                  child: Text(
                                    why,
                                    textAlign: TextAlign.center,
                                    style: const TextStyle(
                                      color: Colors.white,
                                      fontSize: 16,
                                    ),
                                  ),
                                ),
                        ),
                      Text(
                        _error!,
                        textAlign: TextAlign.center,
                        style: const TextStyle(color: Colors.white70),
                      ),
                      if (widget.onRetry != null) ...[
                        const SizedBox(height: 16),
                        FilledButton.icon(
                          onPressed: () => widget.onRetry!(
                            _lastGood > 0 ? _lastGood : widget.startAt,
                          ),
                          icon: const Icon(Icons.refresh),
                          label: const Text('Thử lại'),
                        ),
                      ],
                    ],
                  ),
                ),
              )
            else if (ready)
              LayoutBuilder(
                builder: (context, box) {
                  _viewSize = box.biggest;
                  return InteractiveViewer(
                    transformationController: _zoom,
                    minScale: 1,
                    maxScale: 6,
                    child: SizedBox.expand(
                      child: Center(
                        child: AspectRatio(
                          aspectRatio: _player.value.aspectRatio,
                          child: VideoPlayer(_player),
                        ),
                      ),
                    ),
                  );
                },
              )
            else
              const Center(child: CircularProgressIndicator()),
            Positioned(
              left: 0,
              right: 0,
              bottom: math.max(
                _showControls ? 120.0 : 28.0,
                MediaQuery.sizeOf(context).height * appSettings.subLift,
              ),
              child: SafeArea(
                top: false,
                child: Center(
                  child: ValueListenableBuilder<Cue?>(
                    valueListenable: _cueNotifier,
                    builder: (_, cue, _) => SubtitleText(cue: cue),
                  ),
                ),
              ),
            ),
            if (_showControls) ...[
              Positioned(top: 0, left: 0, right: 0, child: _topBar()),
              if (ready)
                Positioned(bottom: 0, left: 0, right: 0, child: _bottomBar()),
            ],
          ],
        ),
      ),
    );
  }

  Widget _topBar() {
    final session = _session;
    return DecoratedBox(
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [Colors.black87, Colors.transparent],
        ),
      ),
      child: SafeArea(
        bottom: false,
        child: Row(
          children: [
            IconButton(
              icon: const Icon(Icons.arrow_back, color: Colors.white),
              onPressed: () => Navigator.pop(context),
            ),
            if (session != null) ...[
              ActivityIcon(session: session, title: widget.title),
              const SizedBox(width: 6),
            ],
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    widget.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(color: Colors.white),
                  ),
                  if (session != null)
                    Text(
                      '${session.stage}\n${session.languageNotice}',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Colors.white60,
                        fontSize: 12,
                      ),
                    ),
                  if (session != null && _duration > 0)
                    Padding(
                      padding: const EdgeInsets.only(top: 3, right: 8),
                      child: CoverageBar(
                        covered: session.covered,
                        duration: _duration,
                        position: _position,
                        done: session.hasWholeVideo,
                        height: 4,
                      ),
                    ),
                ],
              ),
            ),
            if (session != null) SessionRetryButton(session: session),
            if (_player.value.isInitialized)
              IconButton(
                tooltip: _zoomed
                    ? 'Về khung hình đầy đủ'
                    : 'Phóng to vừa màn hình',
                icon: Icon(
                  _zoomed ? Icons.zoom_in_map : Icons.zoom_out_map,
                  color: Colors.white,
                ),
                onPressed: _toggleZoom,
              ),
            IconButton(
              tooltip: 'Thống kê',
              icon: const Icon(Icons.insights, color: Colors.white),
              onPressed: _showPlaybackStats,
            ),
            PopupMenuButton<String>(
              tooltip: 'Phụ đề',
              icon: const Icon(Icons.subtitles_outlined, color: Colors.white),
              onSelected: (v) => switch (v) {
                'audio' => Navigator.push(
                  context,
                  MaterialPageRoute(
                    builder: (_) => RetainedAudioScreen(
                      videoId: _positionKey ?? _input,
                      includeHidden: widget.item?.hidden ?? false,
                    ),
                  ),
                ),
                'language' => _changeLanguage(),
                'revise' => _revise(),
                'stop' => _stopMaking(),
                'translateSaved' when session != null =>
                  session.translateSavedAudio(),
                'fetchMissing' when session != null => _fetchMissingAudio(
                  session,
                ),
                'resume' => _startSubtitles(),
                'import' => _importFile(),
                'style' => showSubtitleStyle(context),
                'earlier' => _shift(-0.5),
                'later' => _shift(0.5),
                'details' when session != null => showSessionDetails(
                  context,
                  session,
                ),
                _ => null,
              },
              itemBuilder: (_) => [
                const PopupMenuItem(
                  value: 'audio',
                  child: Text('Âm thanh lưu riêng…'),
                ),
                const PopupMenuItem(
                  value: 'language',
                  child: Text('Ngôn ngữ của video…'),
                ),
                if (_cues.isNotEmpty)
                  const PopupMenuItem(
                    value: 'revise',
                    child: Text('Yêu cầu dịch lại…'),
                  ),
                if (session != null)
                  const PopupMenuItem(value: 'stop', child: Text('Dừng dịch')),
                if (session?.canTranslateSavedAudio == true)
                  const PopupMenuItem(
                    value: 'translateSaved',
                    child: Text('Dừng tải và dịch phần đã lưu'),
                  ),
                if (session?.canFetchMissingAudio == true)
                  const PopupMenuItem(
                    value: 'fetchMissing',
                    child: Text('Tải phần còn thiếu'),
                  ),
                if (_canResume)
                  const PopupMenuItem(value: 'resume', child: Text('Làm tiếp')),
                const PopupMenuItem(
                  value: 'import',
                  child: Text('Nhập phụ đề từ file…'),
                ),
                const PopupMenuItem(
                  value: 'style',
                  child: Text('Kiểu phụ đề…'),
                ),
                if (_fromFile && _cues.isNotEmpty) ...[
                  const PopupMenuItem(
                    value: 'earlier',
                    child: Text('Phụ đề sớm hơn 0,5 giây'),
                  ),
                  const PopupMenuItem(
                    value: 'later',
                    child: Text('Phụ đề muộn hơn 0,5 giây'),
                  ),
                ],
                if (session != null)
                  const PopupMenuItem(
                    value: 'details',
                    child: Text('Chi tiết phụ đề'),
                  ),
              ],
            ),
            if (widget.item != null)
              IconButton(
                tooltip: 'Cắt / đổi tốc độ / gắn phụ đề',
                icon: const Icon(Icons.content_cut, color: Colors.white),
                onPressed: _export,
              ),
          ],
        ),
      ),
    );
  }

  Widget _bottomBar() {
    final duration = _duration <= 0 ? 1.0 : _duration;
    return DecoratedBox(
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.bottomCenter,
          end: Alignment.topCenter,
          colors: [Colors.black87, Colors.transparent],
        ),
      ),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(8, 12, 8, 4),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ValueListenableBuilder<double>(
                valueListenable: _posNotifier,
                builder: (_, livePos, _) {
                  final position = (_dragging ?? _seekTarget ?? livePos).clamp(
                    0.0,
                    duration,
                  );
                  return Row(
                    children: [
                      Text(
                        formatTime(position),
                        style: const TextStyle(color: Colors.white, fontSize: 12),
                      ),
                      Expanded(
                        child: Slider(
                          value: position,
                          max: duration,
                          onChangeStart: (v) {
                            _seekDebounce?.cancel();
                            _seekDebounce = null;
                            _seekClock = null;
                            _seekLanded = null;
                            _posNotifier.value = v;
                            setState(() {
                              _seekTarget = null;
                              _dragging = v;
                            });
                          },
                          onChanged: (v) {
                            _posNotifier.value = v;
                            _dragging = v;
                            final cue = _showSubs ? cueAt(_cues, v) : null;
                            if (!identical(cue, _cueNotifier.value)) {
                              _cueNotifier.value = cue;
                            }
                          },
                          onChangeEnd: (v) {
                            _cueNotifier.value =
                                _showSubs ? cueAt(_cues, v) : null;
                            _posNotifier.value = v;
                            setState(() {
                              _dragging = null;
                              _seekTarget = v;
                            });
                            _seekClock = Stopwatch()..start();
                            unawaited(_applySeek());
                            _scheduleHide();
                          },
                        ),
                      ),
                      Text(
                        formatTime(duration),
                        style: const TextStyle(color: Colors.white, fontSize: 12),
                      ),
                    ],
                  );
                },
              ),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                children: [
                  PopupMenuButton<double>(
                    tooltip: 'Tốc độ',
                    initialValue: _speed,
                    onSelected: (s) {
                      setState(() => _speed = s);
                      _player.setPlaybackSpeed(s);
                    },
                    itemBuilder: (_) => [
                      for (final s in kSpeeds)
                        PopupMenuItem(value: s, child: Text(speedLabel(s))),
                    ],
                    child: Padding(
                      padding: const EdgeInsets.all(8),
                      child: Text(
                        speedLabel(_speed),
                        style: const TextStyle(
                          color: Colors.white,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ),
                  IconButton(
                    icon: const Icon(Icons.replay_10, color: Colors.white),
                    onPressed: () => _seekBy(-10),
                  ),
                  IconButton(
                    iconSize: 44,
                    icon: Icon(
                      _player.value.isPlaying
                          ? Icons.pause_circle_filled
                          : Icons.play_circle_fill,
                      color: Colors.white,
                    ),
                    onPressed: () {
                      final playing = _player.value.isPlaying;
                      _userPaused = playing;
                      PlaybackTrace.instance.record(
                        tabId: 'player',
                        videoId: _input,
                        state: playing ? 'pause_cmd' : 'play_cmd',
                        source: PlaybackCommandSource.user,
                        reason: playing ? 'user_pause' : 'user_play',
                      );
                      playing ? _player.pause() : _player.play();
                      _scheduleHide();
                    },
                  ),
                  IconButton(
                    icon: const Icon(Icons.forward_10, color: Colors.white),
                    onPressed: () => _seekBy(10),
                  ),
                  IconButton(
                    tooltip: 'Phụ đề',
                    icon: Icon(
                      _showSubs && (_cues.isNotEmpty || _session != null)
                          ? Icons.closed_caption
                          : Icons.closed_caption_off_outlined,
                      color: Colors.white,
                    ),
                    onPressed: _toggleSubs,
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
