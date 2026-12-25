import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import '../services/active_work.dart';
import '../services/audio_source.dart';
import '../services/background_subtitles.dart';
import '../services/open_page.dart';
import '../services/pc_link_refresh.dart';
import '../services/subtitle_resume.dart';
import '../services/subtitle_store.dart';
import '../services/retained_audio.dart';
import '../services/subtitle_session.dart';
import '../services/video_library.dart';
import 'common.dart';

/// Only a confirmed absence of usable local input sends the user to the source.
Future<SubtitleResumeResult?> resumeSavedSubtitles(
  BuildContext context,
  SavedSubs saved, {
  bool openSource = true,
  SubtitleResume? service,
  bool hidden = false,
  Future<void> Function(SubtitleSession)? onSave,
  bool quiet = false,
}) async {
  try {
    unawaited(BackgroundSubtitles.instance.requestNativeTask());
    final result = await (service ?? SubtitleResume.instance).resume(
      saved,
      ensureRecognition: () => ensureModels(context),
      hidden: hidden,
      onSave: onSave,
    );
    if (!context.mounted || quiet) return result;
    switch (result) {
      case SubtitleResumeResult.started:
        final notice = ActiveWork.find(saved.id)?.session.linkNotice ?? '';
        toast(context, notice.isEmpty ? 'Đang dịch phần đã lưu' : notice);
      case SubtitleResumeResult.alreadyRunning:
        toast(context, 'Phụ đề này đang được xử lý trong app');
      case SubtitleResumeResult.needsSource:
        if (openSource &&
            (saved.page.startsWith('http') || isMediaPage(saved.page))) {
          final isDesktop =
              Platform.isWindows || Platform.isLinux || Platform.isMacOS;
          if (isDesktop && saved.page.startsWith('http')) {
            final fresh = await openFilmWindow(
              context,
              saved.page,
              saved.duration,
            );
            if (!context.mounted) return result;
            if (fresh != null) {
              await AudioSource(
                fresh.src,
                fresh.headers,
                duration: fresh.duration > 0 ? fresh.duration : saved.duration,
                language: saved.language,
              ).remember(saved.id);
              final updated = saved.forSource(fresh.src);
              await SubtitleStore.save(updated);
              if (!context.mounted) return result;
              return resumeSavedSubtitles(
                context,
                updated,
                openSource: false,
                service: service,
                hidden: hidden,
                onSave: onSave,
              );
            }
            toast(context, 'Chưa lấy được link mới từ trang');
          } else {
            requestResume(saved.page);
            toast(context, 'Link hết hạn hoặc chưa lưu, cần mở trang');
          }
        } else if (openSource) {
          toast(
            context,
            'Còn thiếu âm thanh của một số đoạn; dữ liệu đã làm vẫn được giữ',
          );
        }
      case SubtitleResumeResult.complete:
        toast(context, 'Phụ đề này đã hoàn tất');
      case SubtitleResumeResult.cancelled:
        break;
    }
    return result;
  } catch (e) {
    if (context.mounted) toast(context, 'Chưa làm tiếp được: $e');
    return null;
  }
}

Future<SubtitleResumeResult?> resumeStoredSubtitles(
  BuildContext context,
  String id, {
  bool openSource = true,
  RetainedAudioStore? audioStore,
  bool includeHidden = false,
  bool quiet = false,
}) async {
  try {
    await ActiveWork.waitForAudio(id);
    VideoItem? item;
    if (id.startsWith('file:')) {
      final videos = [
        ...await VideoLibrary.list(hidden: false),
        if (includeHidden) ...await VideoLibrary.list(hidden: true),
      ];
      item = videos
          .where((v) => 'file:${v.file.absolute.path}' == id)
          .firstOrNull;
      if (item == null) {
        if (context.mounted) {
          toast(context, 'Không tìm thấy video trong thư viện');
        }
        return null;
      }
    }
    var saved = item == null
        ? await SubtitleStore.load(id)
        : await VideoLibrary.loadSubtitleState(item);
    var hidden = item?.hidden ?? false;
    if (saved == null) {
      final recordings = await (audioStore ?? RetainedAudioStore.instance).list(
        videoId: id,
        includeHidden: includeHidden,
      );
      final audio = recordings.firstOrNull;
      if (audio == null || audio.bytes == 0) {
        if (context.mounted) {
          toast(context, 'Không tìm thấy phụ đề hoặc âm thanh đã lưu');
        }
        return null;
      }
      hidden = hidden || audio.hidden;
      saved = SavedSubs(
        id: id,
        title: audio.title,
        page: audio.page.isEmpty ? 'audio:$id' : audio.page,
        source: audio.source,
        language: audio.language.isEmpty ? 'auto' : audio.language,
        duration: audio.duration,
        updated: DateTime.now(),
        cues: const [],
        covered: const [],
      );
    }
    if (!context.mounted) return null;
    return resumeSavedSubtitles(
      context,
      saved,
      openSource: openSource,
      quiet: quiet,
      service: audioStore == null ? null : SubtitleResume(audio: audioStore),
      hidden: hidden,
      onSave: item == null
          ? null
          : (s) => VideoLibrary.saveCues(
              item!,
              List.of(s.cues),
              language: s.language,
              covered: s.covered,
              duration: s.duration,
              complete: s.hasWholeVideo,
              imported: false,
            ),
    );
  } catch (e) {
    if (context.mounted) toast(context, 'Chưa đọc được dữ liệu đã lưu: $e');
    return null;
  }
}

/// "Làm tiếp" for several films: each carries on inside the app from what is
/// kept, and only those still missing audio open their page. Cards of
/// films that could not start stay where they are.
Future<void> resumeManySubtitles(
  BuildContext context,
  Iterable<({String id, String page})> films, {
  RetainedAudioStore? audioStore,
}) async {
  var started = 0, waiting = 0;
  final pages = <String>[];
  for (final film in films.toList()) {
    if (!context.mounted) return;
    final result = await resumeStoredSubtitles(
      context,
      film.id,
      openSource: false,
      quiet: true,
      audioStore: audioStore,
    );
    if (result == SubtitleResumeResult.started) started++;
    if (result != SubtitleResumeResult.needsSource) continue;
    final media = isMediaPage(film.page);
    // The player shows one cloud or computer video at a time.
    if (film.page.startsWith('http') || (media && !pages.any(isMediaPage))) {
      pages.add(film.page);
    } else {
      waiting++;
    }
  }
  if (pages.isNotEmpty) requestResumeAll(pages);
  if (!context.mounted) return;
  toast(
    context,
    [
      if (started > 0) '$started phim làm tiếp trong app',
      if (pages.isNotEmpty) 'mở ${pages.length} trang còn thiếu âm thanh',
      if (waiting > 0) '$waiting phim còn chờ',
      if (started + pages.length + waiting == 0) 'Không còn gì để làm tiếp',
    ].join(' · '),
  );
}
