import 'app_log.dart';

/// Measures separate startup milestones without touching user data or URLs.
class StartupMetrics {
  StartupMetrics._();
  static final instance = StartupMetrics._();

  final _watch = Stopwatch();
  int? firstFrameMs;
  int? interactiveMs;
  int? webReadyMs;
  int? savedLibraryReadyMs;
  int restoredTabCount = 0;
  int mountedWebTabCount = 0;

  void reset() {
    _watch
      ..stop()
      ..reset();
    firstFrameMs = null;
    interactiveMs = null;
    webReadyMs = null;
    savedLibraryReadyMs = null;
    restoredTabCount = 0;
    mountedWebTabCount = 0;
  }

  void start() {
    if (!_watch.isRunning) _watch.start();
  }

  int _elapsed() {
    if (!_watch.isRunning) _watch.start();
    return _watch.elapsedMilliseconds;
  }

  int markFirstFrame() {
    if (firstFrameMs != null) return firstFrameMs!;
    final ms = firstFrameMs = _elapsed();
    AppLog.i('khởi động', 'Khung hình đầu tiên: $ms ms');
    return ms;
  }

  int markInteractive() {
    if (interactiveMs != null) return interactiveMs!;
    final ms = interactiveMs = _elapsed();
    AppLog.i('khởi động', 'Có thể thao tác: $ms ms');
    return ms;
  }

  int markWebReady({required int tabCount, required int mountedTabs}) {
    restoredTabCount = tabCount;
    mountedWebTabCount = mountedTabs;
    if (webReadyMs != null) return webReadyMs!;
    final ms = webReadyMs = _elapsed();
    AppLog.i(
      'khởi động',
      'Trang web sẵn sàng: $ms ms ($mountedTabs/$tabCount tab đã dựng)',
    );
    return ms;
  }

  int markSavedLibraryReady({required int itemCount, int? audioCount}) {
    if (savedLibraryReadyMs != null) return savedLibraryReadyMs!;
    final ms = savedLibraryReadyMs = _elapsed();
    final audioPart = audioCount == null ? '' : ', $audioCount có âm thanh';
    AppLog.i(
      'khởi động',
      'Trang lưu hiện danh sách: $ms ms ($itemCount mục$audioPart)',
    );
    return ms;
  }

  Map<String, int?> get snapshot => {
    'firstFrameMs': firstFrameMs,
    'interactiveMs': interactiveMs,
    'webReadyMs': webReadyMs,
    'savedLibraryReadyMs': savedLibraryReadyMs,
  };
}
