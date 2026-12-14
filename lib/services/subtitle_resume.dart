import 'audio_source.dart';
import 'dart:async';

import 'active_work.dart';
import 'retained_audio.dart';
import 'subtitle_session.dart';
import 'subtitle_store.dart';

enum SubtitleResumeResult {
  started,
  alreadyRunning,
  needsSource,
  cancelled,
  complete,
}

/// Resume locally without resolving a page, cookies, or an expired video URL.
class SubtitleResume {
  SubtitleResume({RetainedAudioStore? audio, this._createSession})
    : _audio = audio ?? RetainedAudioStore.instance;
  static final instance = SubtitleResume();
  final RetainedAudioStore _audio;
  final SubtitleSession Function(SavedSubs, RetainedAudioLease?)?
  _createSession;
  final _starting = <String, Future<SubtitleResumeResult>>{};

  bool isStarting(String id) => _starting.containsKey(id);

  Future<SubtitleResumeResult> resume(
    SavedSubs saved, {
    required Future<bool> Function() ensureRecognition,
    Future<void> Function(SubtitleSession)? onSave,
    bool hidden = false,
    bool fromRestore = false,
  }) {
    final pending = _starting[saved.id];
    if (pending != null) return pending;
    final future = _resume(
      saved,
      ensureRecognition: ensureRecognition,
      onSave: onSave,
      hidden: hidden,
      fromRestore: fromRestore,
    );
    _starting[saved.id] = future;
    unawaited(
      future.then<void>(
        (_) {
          _starting.remove(saved.id);
        },
        onError: (Object _) {
          _starting.remove(saved.id);
        },
      ),
    );
    return future;
  }

  Future<SubtitleResumeResult> _resume(
    SavedSubs saved, {
    required Future<bool> Function() ensureRecognition,
    Future<void> Function(SubtitleSession)? onSave,
    required bool hidden,
    required bool fromRestore,
  }) async {
    if (!fromRestore) await ActiveWork.waitForRestore(saved.id);
    await ActiveWork.waitForAudio(saved.id);
    if (onSave == null) saved = await SubtitleStore.load(saved.id) ?? saved;
    final running = ActiveWork.find(saved.id);
    if (running != null) {
      if (running.session.canFetchMissingAudio) {
        await ActiveWork.stop(running.session);
      } else {
        return SubtitleResumeResult.alreadyRunning;
      }
    }
    final lease = await _audio.acquire(saved.id, includeHidden: hidden);
    var transferred = false;
    try {
      final hasChunks = planRetainedAudio(
        lease?.chunks ?? const [],
        mergeRanges(saved.covered, gapTolerance: .06),
        const [],
        1,
      ).isNotEmpty;
      final cached =
          hidden ||
              saved.isWholeVideo ||
              lease?.availability(duration: saved.duration).complete == true ||
              !saved.page.startsWith('http')
          ? null
          : await AudioSource.usable(
              saved.id,
              language: saved.language,
              duration: saved.duration,
            );
      if (running != null && cached == null) {
        return SubtitleResumeResult.needsSource;
      }
      if (cached == null && !hasChunks && saved.untranslated == 0) {
        return saved.isWholeVideo
            ? SubtitleResumeResult.complete
            : SubtitleResumeResult.needsSource;
      }
      if ((cached != null || hasChunks) && !await ensureRecognition()) {
        return SubtitleResumeResult.cancelled;
      }
      if (ActiveWork.find(saved.id) != null) {
        return SubtitleResumeResult.alreadyRunning;
      }
      final session =
          _createSession?.call(saved, lease) ??
          SubtitleSession(
            input:
                cached?.url ??
                (saved.source.isEmpty ? saved.page : saved.source),
            headers: cached?.outgoing ?? const {},
            videoId: saved.id,
            language: saved.language,
            saved: cached == null ? saved : saved.forSource(cached.url),
            retainedAudio: _audio,
            retainedOnly: cached == null,
            retainedInput: cached == null ? lease : null,
          );
      if (cached != null) {
        await lease?.close();
        session.linkNotice = cached.label;
      }
      session.duration = saved.duration;
      session.reachedEnd = saved.complete;
      session.audioHidden = hidden;
      final saver = onSave == null
          ? SessionSaver(
              session: session,
              page: saved.page,
              title: saved.title,
              source: cached?.url ?? saved.source,
              videoId: saved.id,
              pageTitle: saved.pageTitle,
              duration: () => session.duration,
            )
          : null;
      ActiveWork.begin(
        saved.id,
        saved.title,
        session,
        saver: saver,
        onSave: onSave,
        hidden: hidden,
      );
      transferred = true;
      await session.start(0);
      return SubtitleResumeResult.started;
    } finally {
      if (!transferred) await lease?.close();
    }
  }
}
