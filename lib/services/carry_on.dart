import 'active_work.dart';
import 'app_log.dart';
import 'model_store.dart';
import 'retained_audio.dart';
import 'subtitle_resume.dart';
import 'subtitle_store.dart';

/// Kept audio is 16 kHz mono 16-bit: bytes per second.
const _audioBytesPerSecond = 32000;

/// "Đã tải âm thanh 84% · 0 câu" for a film left unfinished.
Future<String> unfinishedLabel(
  String id,
  SavedSubs? saved, {
  RetainedAudioStore? audioStore,
}) async {
  var audio = '';
  try {
    final kept = (await (audioStore ?? RetainedAudioStore.instance).list(
      videoId: id,
    )).firstOrNull;
    final length = saved?.duration ?? 0;
    if (kept != null && kept.bytes > 0 && length > 0) {
      final share = (kept.bytes / _audioBytesPerSecond / length * 100)
          .clamp(0, 100)
          .round();
      audio = 'Đã tải âm thanh $share%';
    }
  } catch (_) {}
  final lines = saved == null ? 0 : saved.cues.length;
  return [
    if (audio.isNotEmpty) audio else 'Đang chờ tải',
    '$lines câu',
  ].join(' · ');
}

/// At launch: films that were being made when the app was closed carry on
/// from the audio already fetched; the others (still waiting, or needing
/// their page for the rest of the audio) wait with "Làm tiếp". None is
/// dropped, even one that had no line yet.
Future<void> carryOnUnfinished() async {
  final left = await ActiveWork.restoreKept();
  for (final w in left) {
    final saved = await SubtitleStore.load(w.id);
    var result = SubtitleResumeResult.needsSource;
    if (saved != null) {
      try {
        result = await SubtitleResume.instance.resume(
          saved,
          ensureRecognition: ModelStore.isReady,
        );
      } catch (e) {
        AppLog.e('phụ đề', 'Chưa làm tiếp được ${w.title}: $e');
      }
    }
    switch (result) {
      case SubtitleResumeResult.started:
      case SubtitleResumeResult.alreadyRunning:
        AppLog.i('phụ đề', 'Làm tiếp ${w.title} sau khi mở lại app');
      case SubtitleResumeResult.complete:
        break;
      case SubtitleResumeResult.needsSource:
      case SubtitleResumeResult.cancelled:
        ActiveWork.remember(
          StoppedWork(
            id: w.id,
            title: w.title,
            page: w.page,
            label: await unfinishedLabel(w.id, saved),
            waiting: true,
          ),
        );
    }
  }
  if (left.isNotEmpty) {
    AppLog.i('phụ đề', '${left.length} phim làm dở từ lần trước');
  }
}
