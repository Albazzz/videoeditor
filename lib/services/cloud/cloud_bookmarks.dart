import 'dart:async';

import '../app_log.dart';
import '../bookmarks.dart';
import 'cloud_library.dart';

/// Mirrors the cloud library into saved pages while preserving user folders.
class CloudBookmarks {
  CloudBookmarks(this.library);

  final CloudLibrary library;
  static final instance = CloudBookmarks(CloudLibrary.instance);
  Future<void> _pending = Future.value();
  bool _started = false;
  int _lastPruned = 0;

  void start() {
    if (_started) return;
    _started = true;
    library.addListener(_changed);
    unawaited(_initialRefresh());
  }

  Future<void> _initialRefresh() async {
    try {
      await library.load();
      if (library.configured) await library.refresh();
    } catch (_) {
      AppLog.i('cloud', 'Chưa cập nhật được Trang lưu từ R2');
    }
  }

  void _changed() => unawaited(sync());

  Future<void> sync() =>
      _pending = _pending.then((_) => _sync()).catchError((Object error) {
        AppLog.e('cloud', 'Đồng bộ Trang lưu lỗi (${error.runtimeType})');
      });

  Future<void> _sync() async {
    if (library.busy || !library.configured) return;
    final revision = library.successfulLists;
    final config = library.settings.config;
    final videos = library.videos;
    final byPage = {for (final video in videos) video.page: video};
    final saved = {for (final item in await Bookmarks.load()) item.url: item};
    if (videos.any((v) => !saved.containsKey(v.page))) {
      await Bookmarks.createFolder('Cloud');
    }
    for (final video in videos) {
      if (!identical(config, library.settings.config)) return;
      final existing = saved[video.page];
      final bookmark =
          existing ??
          await Bookmarks.add(
            video.page,
            video.name,
            folder: 'Cloud',
            onlyIfMissing: true,
          );
      // Ngoại lệ E9: không ghi đè tiêu đề Cloud khi người dùng đã tự đặt tên.
      if (!bookmark.userTitled && bookmark.title != video.name) {
        await Bookmarks.update(video.page, title: video.name);
      }
    }
    if (library.problem.isEmpty &&
        revision > _lastPruned &&
        revision == library.successfulLists &&
        identical(config, library.settings.config) &&
        identical(videos, library.videos)) {
      for (final page in saved.keys.where(isCloudPage)) {
        if (!identical(videos, library.videos)) return;
        if (!byPage.containsKey(page)) await Bookmarks.remove(page);
      }
      _lastPruned = revision;
    }
    for (final video in videos) {
      if (!identical(videos, library.videos) ||
          !identical(config, library.settings.config)) {
        return;
      }
      if (saved[video.page]?.thumb.isNotEmpty == true || !video.hasThumb) {
        continue;
      }
      final file = await library.thumbnail(video);
      if (file == null) continue;
      final thumb = await Bookmarks.saveThumb(
        video.page,
        await file.readAsBytes(),
      );
      if (thumb.isNotEmpty) await Bookmarks.update(video.page, thumb: thumb);
    }
  }
}
