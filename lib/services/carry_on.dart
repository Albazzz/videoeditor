import 'active_work.dart';
import 'app_log.dart';
import 'model_store.dart';
import 'subtitle_resume.dart';
import 'subtitle_store.dart';

/// At launch: films that were being made when the app was closed carry on
/// from the audio already fetched; those still needing their page wait
/// with "Làm tiếp" instead of being forgotten.
Future<void> carryOnUnfinished() async {
  final left = await ActiveWork.restoreKept();
  for (final w in left) {
    final saved = await SubtitleStore.load(w.id);
    if (saved == null) continue;
    var result = SubtitleResumeResult.needsSource;
    try {
      result = await SubtitleResume.instance.resume(
        saved,
        ensureRecognition: ModelStore.isReady,
      );
    } catch (e) {
      AppLog.e('phụ đề', 'Chưa làm tiếp được ${w.title}: $e');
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
            label: 'Chưa tải xong âm thanh: Làm tiếp để mở lại trang',
          ),
        );
    }
  }
  if (left.isNotEmpty) {
    AppLog.i('phụ đề', '${left.length} phim làm dở từ lần trước');
  }
}
