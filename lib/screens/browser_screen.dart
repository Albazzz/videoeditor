import '../services/audio_source.dart';
import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import '../widgets/work_sheet.dart';
import '../widgets/work_cards.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import '../widgets/session_retry.dart';
import '../models/cue.dart';
import '../models/subtitle_file.dart';
import '../services/ad_block.dart';
import '../services/active_work.dart';
import '../services/ai_metadata.dart';
import '../services/batch_retranslate.dart';
import '../services/background_subtitles.dart';
import '../services/app_log.dart';
import '../services/app_settings.dart';
import '../services/bookmarks.dart';
import '../services/browser_tabs.dart';
import '../services/browsing_history.dart';
import '../services/open_page.dart';
import '../services/playback_trace.dart';
import '../services/startup_metrics.dart';
import '../services/page_translation.dart';
import '../services/openrouter_translator.dart' show AiCredentialSlot;
import 'translation_settings_screen.dart';
import '../services/subtitle_resume.dart';
import '../services/retained_audio.dart';
import '../services/subtitle_session.dart';
import '../services/keep_awake.dart';
import '../services/subtitle_store.dart';
import '../services/watch_position.dart';
import '../services/web_video.dart';
import '../services/web_navigation.dart';
import '../widgets/activity_icon.dart';
import '../widgets/bookmarks_sheet.dart';
import '../widgets/browser_history_sheet.dart';
import '../widgets/context_approval_sheet.dart';
import '../widgets/browser_tabs_sheet.dart';
import '../widgets/common.dart';
import '../widgets/link_menu.dart';
import '../widgets/subtitle_import.dart';
import '../widgets/picture_picker.dart';
import '../widgets/crop_picture.dart';
import '../widgets/subtitle_picker.dart';
import '../widgets/subtitle_resume.dart';
import '../widgets/subtitle_style.dart';
import '../widgets/subtitle_revision.dart';
import '../widgets/video_language.dart';
import 'retained_audio_screen.dart';
import 'player_screen.dart';

const kHomePage = 'https://www.google.com/';

/// A browser that adds live Vietnamese subtitles to whatever video the page
/// is playing.
class BrowserScreen extends StatefulWidget {
  const BrowserScreen({super.key});

  @override
  State<BrowserScreen> createState() => _BrowserScreenState();
}

class _BrowserScreenState extends State<BrowserScreen> {
  final _tabs = BrowserTabs(homeUrl: kHomePage);
  final _live = LiveTabs();
  final _pages = <int, GlobalKey<_BrowserTabViewState>>{};
  bool _disposing = false;
  bool _restored = false;
  Timer? _keepTabs;

  /// The tabs open last time come back (the app may have been closed by
  /// iOS at any moment); until then nothing is written over them.
  Future<void> _restoreTabs() async {
    final prefs = await SharedPreferences.getInstance();
    final saved = SavedTabs.decode(prefs.getString(SavedTabs.key));
    final untouched =
        _tabs.tabs.length == 1 && _tabs.tabs.first.url == kHomePage;
    if (saved != null && mounted && !_disposing && untouched) {
      _tabs.restore(saved.$1, saved.$2);
    }
    _restored = true;
  }

  void _saveTabsSoon() {
    if (!_restored || _disposing) return;
    _keepTabs?.cancel();
    _keepTabs = Timer(const Duration(seconds: 1), () async {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        SavedTabs.key,
        SavedTabs.encode([
          for (final t in _tabs.tabs) (t.url, t.title),
        ], _tabs.selectedIndex),
      );
    });
  }

  @override
  void initState() {
    super.initState();
    _tabs.addListener(_changed);
    _tabs.addListener(_saveTabsSoon);
    unawaited(_restoreTabs());
    openPageRequest.addListener(_openRequested);
    openPagesRequest.addListener(_openManyRequested);
    ActiveWork.all.addListener(_watchWorks);
    _watchWorks();
  }

  void _openManyRequested() {
    final urls = openPagesRequest.value;
    if (urls == null || urls.isEmpty) return;
    for (var i = 0; i < urls.length; i++) {
      final existing = _tabs.tabs.where((t) => t.url == urls[i]).firstOrNull;
      if (existing != null) {
        if (i == 0) _tabs.select(existing.id);
        final state = _pages[existing.id]?.currentState;
        if (state != null) unawaited(state.ensureLoaded(urls[i]));
      } else {
        _newTab(url: urls[i], select: i == 0);
      }
    }
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  void _openRequested() {
    final url = openPageRequest.value;
    if (url == null || url.isEmpty) return;
    final existing = _tabs.tabs.where((t) => t.url == url).firstOrNull;
    if (existing != null) {
      _tabs.select(existing.id);
      final state = _pages[existing.id]?.currentState;
      if (state != null) unawaited(state.ensureLoaded(url));
    } else {
      _newTab(url: url);
    }
  }

  void _newTab({String? url, int? windowId, bool select = true}) {
    if (_disposing) return;
    if (url != null && !isInAppNavigation(Uri.tryParse(url))) return;
    final tab = _tabs.add(url: url, windowId: windowId, select: select);
    if (!select) {
      showAppSnackBar(
        context,
        SnackBar(
          content: const Text('Đã mở trong tab mới'),
          action: SnackBarAction(
            label: 'Xem',
            onPressed: () {
              if (mounted && !_disposing) _tabs.select(tab.id);
            },
          ),
        ),
      );
    }
  }

  void _closeTab(int id) {
    if (_disposing) return;
    _tabs.close(id);
    _pages.remove(id);
  }

  void _showTabs() {
    showBrowserTabs(
      context,
      _tabs,
      onNewTab: () => _newTab(),
      onClose: _closeTab,
    );
  }

  bool _hasWork(int id) => _pages[id]?.currentState?._session != null;

  final _watched = <SubtitleSession>{};

  void _watchWorks() {
    final now = {for (final w in ActiveWork.all.value) w.session};
    for (final s in _watched.difference(now)) {
      s.removeListener(_updateWork);
    }
    for (final s in now.difference(_watched)) {
      s.addListener(_updateWork);
    }
    _watched
      ..clear()
      ..addAll(now);
    _updateWork();
  }

  void _updateWork() {
    if (_disposing) return;
    KeepAwake.hold(
      this,
      // Also the films whose tab sleeps or was closed.
      _watched.any(KeepAwake.needed) ||
          _pages.values.any(
            (key) => KeepAwake.needed(key.currentState?._session),
          ),
    );
    // A film that has begun no longer needs its page: the next one waiting
    // in the background may load.
    if (_tabs.tabs.any((t) => !t.restored && !_live.isLive(t.id)) &&
        _tabs.tabs.any(
          (t) =>
              t.id != _tabs.selected.id && _live.isLive(t.id) && _hasWork(t.id),
        )) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _changed());
    }
  }

  @override
  void dispose() {
    _disposing = true;
    _keepTabs?.cancel();
    openPageRequest.removeListener(_openRequested);
    openPagesRequest.removeListener(_openManyRequested);
    ActiveWork.all.removeListener(_watchWorks);
    for (final s in _watched) {
      s.removeListener(_updateWork);
    }
    _tabs.dispose();
    KeepAwake.hold(this, false);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final selectedId = _tabs.selected.id;
    final wasLive = {
      for (final t in _tabs.tabs)
        if (_live.isLive(t.id)) t.id,
    };
    _live.plan(
      _tabs.tabs,
      selectedId,
      busyElsewhere: _hasWork,
      waiting: (t) => resumeWaits(t.url) || resumeWaits(t.initialUrl),
    );
    // A tab that slept gets a new page when it is opened again.
    for (final id in wasLive) {
      if (!_live.isLive(id)) _pages.remove(id);
    }
    bool shouldMount(BrowserTab tab) => _live.isLive(tab.id);
    final mountedCount = _tabs.tabs.where(shouldMount).length;
    return PopScope(
      canPop: !_tabs.selected.canGoBack && _tabs.tabs.length == 1,
      onPopInvokedWithResult: (didPop, _) async {
        if (didPop) return;
        final tab = _tabs.selected;
        if (tab.canGoBack) {
          await _pages[tab.id]?.currentState?._web?.goBack();
        } else if (_tabs.tabs.length > 1) {
          _closeTab(tab.id);
        }
      },
      child: IndexedStack(
        index: _tabs.selectedIndex,
        children: [
          for (final tab in _tabs.tabs)
            if (shouldMount(tab))
              _BrowserTabView(
                key: _pages.putIfAbsent(
                  tab.id,
                  () => GlobalKey<_BrowserTabViewState>(),
                ),
                tab: tab,
                active: tab.id == selectedId,
                tabCount: _tabs.tabs.length,
                mountedTabCount: mountedCount,
                onTabs: _showTabs,
                onNewTab: _newTab,
                onClose: () => _closeTab(tab.id),
                onPage: ({url, title, canGoBack}) {
                  if (_disposing) return;
                  _tabs.update(
                    tab.id,
                    url: url,
                    title: title,
                    canGoBack: canGoBack,
                  );
                },
                onWork: _updateWork,
              )
            else
              const SizedBox.shrink(),
        ],
      ),
    );
  }
}

class _BrowserTabView extends StatefulWidget {
  const _BrowserTabView({
    super.key,
    required this.tab,
    required this.active,
    required this.tabCount,
    required this.mountedTabCount,
    required this.onTabs,
    required this.onNewTab,
    required this.onClose,
    required this.onPage,
    required this.onWork,
  });

  final BrowserTab tab;
  final bool active;
  final int tabCount;
  final int mountedTabCount;
  final VoidCallback onTabs;
  final void Function({String? url, int? windowId, bool select}) onNewTab;
  final VoidCallback onClose;
  final void Function({String? url, String? title, bool? canGoBack}) onPage;
  final VoidCallback onWork;

  @override
  State<_BrowserTabView> createState() => _BrowserTabViewState();
}

class _BrowserTabViewState extends State<_BrowserTabView>
    with WidgetsBindingObserver {
  final _address = TextEditingController();
  final _addressFocus = FocusNode();
  InAppWebViewController? _web;
  double _loading = 0;
  bool _canBack = false;
  bool _panelHidden = false;
  bool _appliedAdBlock = appSettings.adBlock;
  bool _appliedBlockRedirects = appSettings.blockRedirects;
  bool _loadFailed = false;
  String? _pageLoadError;
  bool _processTerminated = false;
  int _bgSeq = 0;
  bool _appPaused = false;
  bool? _lastObservedVideoPaused;
  DateTime _seekGuardUntil = DateTime(0);
  double? _seekGuardOrigin;
  int _historyRequest = 0;

  static const _screenChannel = MethodChannel('vsub/screen');
  final GlobalKey _webViewKey = GlobalKey();
  final _allowedRedirectSites = <String>{};
  final _popupTracker = BlockedPopupTracker();
  String? _trustedUrl;
  DateTime _trustedUrlUntil = DateTime(0);
  bool _redirectChainActive = false;
  DateTime _redirectChainUntil = DateTime(0);
  DateTime _tapAt = DateTime(0);
  String _tapSite = '';
  int _frameSeq = 0;
  final _frameWaiters = <int, Completer<_CapturedVideoFrame?>>{};
  bool _capturingRegion = false;

  void _armExactLoad(String url, {bool followRedirects = false}) {
    final until = DateTime.now().add(const Duration(seconds: 5));
    _trustedUrl = url;
    _trustedUrlUntil = until;
    if (followRedirects) {
      _redirectChainActive = true;
      _redirectChainUntil = until;
    }
  }

  void _clearPendingTrust() {
    _trustedUrl = null;
    _redirectChainActive = false;
  }

  bool _recentVisibleTapFor(Uri? target) {
    if (target == null || target.host.isEmpty) return false;
    return DateTime.now().difference(_tapAt) <= const Duration(seconds: 2) &&
        _tapSite == siteOf(target.host);
  }

  void _onVisibleTap(Object? raw) {
    if (raw is! Map) return;
    final href = '${raw['href'] ?? ''}';
    final uri = Uri.tryParse(href);
    if (uri == null || uri.host.isEmpty) return;
    _tapSite = siteOf(uri.host);
    _tapAt = DateTime.now();
  }

  void _onFrameCaptured(Object? raw) {
    if (raw is! Map) return;
    final seq = (raw['seq'] as num?)?.toInt();
    if (seq == null) return;
    final waiter = _frameWaiters.remove(seq);
    if (waiter == null || waiter.isCompleted) return;
    final dataUrl = '${raw['img'] ?? ''}';
    final comma = dataUrl.indexOf(',');
    if (comma < 0) {
      waiter.complete(null);
      return;
    }
    try {
      final bytes = base64Decode(dataUrl.substring(comma + 1));
      final vw = (raw['vw'] as num?)?.toDouble() ?? 0;
      final vh = (raw['vh'] as num?)?.toDouble() ?? 0;
      final x = ((raw['x'] as num?)?.toDouble() ?? 0).clamp(0.0, 1.0);
      final y = ((raw['y'] as num?)?.toDouble() ?? 0).clamp(0.0, 1.0);
      final w = ((raw['w'] as num?)?.toDouble() ?? 1).clamp(0.0, 1.0);
      final h = ((raw['h'] as num?)?.toDouble() ?? 1).clamp(0.0, 1.0);
      waiter.complete(
        _CapturedVideoFrame(
          bytes: bytes,
          vw: vw,
          vh: vh,
          normRect: Rect.fromLTWH(x, y, w, h),
        ),
      );
    } catch (_) {
      waiter.complete(null);
    }
  }

  /// Reloads an existing tab only when it is blank, killed, or failed to load,
  /// leaving healthy playing tabs untouched.
  Future<void> ensureLoaded(String targetUrl) async {
    final web = _web;
    if (web == null) return;
    var needsLoad = _loadFailed || _processTerminated;
    if (!needsLoad) {
      final current = (await web.getUrl())?.toString() ?? '';
      needsLoad = current.isEmpty || current == 'about:blank';
    }
    if (!needsLoad) return;
    _loadFailed = false;
    _processTerminated = false;
    if (mounted) _address.text = targetUrl;
    _armExactLoad(targetUrl, followRedirects: true);
    await web.loadUrl(urlRequest: URLRequest(url: WebUri(targetUrl)));
  }

  DateTime _lastBackgroundPause = DateTime(0);

  WebVideo? _video;
  DateTime _lastReport = DateTime(0);
  SubtitleSession? _session;
  SessionSaver? _saver;
  String _sessionSrc = '';
  String _selectedVideoKey = '';
  String _fileSource = '';
  String? _fileStoreId;
  final _sentCues = <(double, String), (double, String)>{};

  /// The session and revision whose lines the page already has.
  (SubtitleSession, int)? _sentRevision;
  String _notifiedLanguage = '';

  /// The page is playing a different video (an advert, the next
  /// episode) from the one subtitles are being made for.
  bool _otherVideo = false;

  /// The page's title as the web view last reported it.
  String _titleNow = '';
  bool _restoreLoadSeen = false;
  DateTime _lastResend = DateTime(0);

  /// Lines read from a subtitle file for this page, shown instead of a
  /// recognition session.
  List<Cue>? _fileCues;
  String _filePage = '';
  String _fileLanguage = '';
  double _fileOffset = 0;

  /// The lines on show came from a file (not made earlier by the app).
  bool _fileImported = false;

  /// Lines on show were made earlier but do not cover the whole film.
  bool _canCarryOn = false;

  /// Subtitles are kept but not drawn (CC switched off).
  bool _hidden = false;

  /// The page has confirmed it holds the lines sent (logged once).
  bool _ackLogged = false;

  /// Top-level page address, kept in step with navigation.
  String _pageUrl = '';

  /// Page already checked for saved subtitles and a resume point.
  String _autoPage = '';
  (String, String)? _shortVideoChecked;
  bool _autoBusy = false;
  bool _startingSubtitles = false;
  DateTime _lastPositionSave = DateTime(0);

  /// Latest report of every video on the page (adverts included).
  final _seen = <String, (WebVideo, DateTime)>{};

  /// Videos already written to the log for this page.
  final _logged = <String>{};

  /// The page on show is among the saved pages.
  bool _bookmarked = false;

  Future<void> _checkBookmark() async {
    final url = _pageUrl;
    final saved = url.isNotEmpty && await Bookmarks.contains(url);
    if (mounted && url == _pageUrl && saved != _bookmarked) {
      setState(() => _bookmarked = saved);
    }
  }

  /// A small picture of a page with subtitles, for the subtitle store
  /// (shared with saved pages; taken once per page).
  Future<void> _keepPagePicture(String page) async {
    if (!page.startsWith('http')) return;
    try {
      final dir = await Bookmarks.thumbDir();
      if (dir == null) return;
      final file = File(p.join(dir.path, Bookmarks.thumbName(page)));
      if (await file.exists() ||
          !mounted ||
          !widget.active ||
          _capturingRegion ||
          _pageUrl != page) {
        return;
      }
      var shot = await _captureWebScreen(
        snapshotWidth: 320,
        quality: 60,
        waitForMenuClose: false,
      );
      final frame = appSettings.avatarFrameSpec;
      if (shot != null && frame != null) {
        shot = await centerCropToAvatarFrame(shot, frame) ?? shot;
      }
      if (shot != null && !await file.exists()) {
        await Bookmarks.saveThumb(page, shot);
      }
    } catch (e) {
      AppLog.e('web', 'Không chụp được ảnh trang: $e');
    }
  }

  Future<_CapturedVideoFrame?> _captureVideoFrame({
    required InAppWebViewController web,
    required WebVideo video,
    required int maxWidth,
  }) async {
    final seq = ++_frameSeq;
    final waiter = Completer<_CapturedVideoFrame?>();
    _frameWaiters[seq] = waiter;
    final msg = <String, Object?>{
      '__vsub': 'frame',
      'seq': seq,
      'maxW': maxWidth,
      'target': video.src,
      if (video.elementId.isNotEmpty) 'element': video.elementId,
    };
    unawaited(() async {
      try {
        await web.evaluateJavascript(
          source: 'window.__vsubSend && window.__vsubSend(${jsonEncode(msg)});',
        );
      } catch (_) {
        if (!waiter.isCompleted) waiter.complete(null);
      }
    }());
    try {
      return await waiter.future.timeout(
        const Duration(milliseconds: 280),
        onTimeout: () => null,
      );
    } finally {
      _frameWaiters.remove(seq);
    }
  }

  Future<Uint8List?> _captureNativeWebRect({
    required int snapshotWidth,
    required int quality,
  }) async {
    if (!mounted ||
        !widget.active ||
        defaultTargetPlatform != TargetPlatform.iOS) {
      return null;
    }
    final box = _webViewKey.currentContext?.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize || box.size.isEmpty) return null;
    final topLeft = box.localToGlobal(Offset.zero);
    try {
      return await _screenChannel
          .invokeMethod<Uint8List>('captureRect', {
            'x': topLeft.dx,
            'y': topLeft.dy,
            'w': box.size.width,
            'h': box.size.height,
            'maxWidth': snapshotWidth.toDouble(),
            'quality': quality / 100.0,
          })
          .timeout(const Duration(seconds: 2), onTimeout: () => null);
    } on MissingPluginException {
      return null;
    } catch (_) {
      return null;
    }
  }

  Future<Uint8List?> _compositeVideoFrame(
    Uint8List shotBytes,
    _CapturedVideoFrame frame,
  ) async {
    Future<ui.Image> decode(Uint8List bytes) async {
      final codec = await ui.instantiateImageCodec(bytes);
      try {
        return (await codec.getNextFrame()).image;
      } finally {
        codec.dispose();
      }
    }

    ui.Image? baseImg, frameImg, composed;
    ui.Picture? picture;
    try {
      baseImg = await decode(shotBytes);
      frameImg = await decode(frame.bytes);

      final w = baseImg.width.toDouble();
      final h = baseImg.height.toDouble();
      final box = Rect.fromLTWH(
        frame.normRect.left * w,
        frame.normRect.top * h,
        frame.normRect.width * w,
        frame.normRect.height * h,
      );
      if (box.width < 4 || box.height < 4) {
        return shotBytes;
      }

      final srcSize = Size(
        frame.vw > 0 ? frame.vw : frameImg.width.toDouble(),
        frame.vh > 0 ? frame.vh : frameImg.height.toDouble(),
      );
      final fitted = applyBoxFit(BoxFit.contain, srcSize, box.size);
      final dst = Alignment.center.inscribe(fitted.destination, box);
      final src = Rect.fromLTWH(
        0,
        0,
        frameImg.width.toDouble(),
        frameImg.height.toDouble(),
      );

      final recorder = ui.PictureRecorder();
      final canvas = ui.Canvas(recorder, Rect.fromLTWH(0, 0, w, h));
      canvas.drawImage(baseImg, Offset.zero, Paint());
      canvas.drawImageRect(
        frameImg,
        src,
        dst,
        Paint()..filterQuality = FilterQuality.medium,
      );
      picture = recorder.endRecording();
      composed = await picture.toImage(baseImg.width, baseImg.height);
      final data = await composed.toByteData(format: ui.ImageByteFormat.png);
      return data == null
          ? shotBytes
          : data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
    } catch (_) {
      return shotBytes;
    } finally {
      picture?.dispose();
      composed?.dispose();
      frameImg?.dispose();
      baseImg?.dispose();
    }
  }

  Future<Uint8List?> _captureWebScreen({
    required int snapshotWidth,
    required int quality,
    bool waitForMenuClose = true,
  }) async {
    final web = _web;
    final page = _pageUrl;
    if (web == null) return null;
    bool currentPage() => mounted && identical(_web, web) && _pageUrl == page;
    if (waitForMenuClose) {
      await Future<void>.delayed(const Duration(milliseconds: 80));
      if (!currentPage()) return null;
    }
    final video = _video;
    final frameFuture = video == null
        ? null
        : _captureVideoFrame(web: web, video: video, maxWidth: snapshotWidth);
    Uint8List? shot;
    try {
      shot = await web
          .takeScreenshot(
            screenshotConfiguration: ScreenshotConfiguration(
              compressFormat: CompressFormat.JPEG,
              quality: quality,
              snapshotWidth: snapshotWidth.toDouble(),
              afterScreenUpdates: false,
            ),
          )
          .timeout(const Duration(seconds: 2), onTimeout: () => null);
    } catch (_) {}

    final videoFrame = await frameFuture;
    if (!currentPage()) return null;
    if (videoFrame != null) {
      if (shot != null) return _compositeVideoFrame(shot, videoFrame);
      final nativeShot = await _captureNativeWebRect(
        snapshotWidth: snapshotWidth,
        quality: quality,
      );
      if (!currentPage()) return null;
      return nativeShot != null
          ? _compositeVideoFrame(nativeShot, videoFrame)
          : videoFrame.bytes;
    }

    // When canvas capture is blocked (e.g. cross-origin MP4 without CORS), a
    // playing video often renders black in takeSnapshot on iOS: try native view
    // hierarchy capture of the WebView rect when this tab is on screen.
    if (shot == null || (video != null && waitForMenuClose)) {
      final nativeShot = await _captureNativeWebRect(
        snapshotWidth: snapshotWidth,
        quality: quality,
      );
      if (!currentPage()) return null;
      if (nativeShot != null) return nativeShot;
    }
    return shot;
  }

  Future<Uint8List?> _capturePage() =>
      _captureWebScreen(snapshotWidth: 1080, quality: 80);

  Future<Uint8List?> _captureRegion() async {
    if (_capturingRegion) return null;
    _capturingRegion = true;
    try {
      final bytes = await _capturePage();
      if (!mounted) return null;
      if (bytes == null) throw StateError('Không chụp được trang này');
      return await cropPicture(context, bytes);
    } finally {
      _capturingRegion = false;
    }
  }

  Future<void> _captureThumbnail() async {
    final page = _pageUrl;
    final video = _video;
    final id = video == null
        ? null
        : _saver?.page == page && _sessionSrc == video.src
        ? _saver!.id
        : SubtitleStore.idForVideo(page, video.src);
    try {
      final bytes = await _captureRegion();
      if (bytes == null) return;
      final name = await Bookmarks.saveThumb(page, bytes);
      if (name.isEmpty) throw StateError('Không lưu được ảnh');
      if (id != null) {
        await Bookmarks.saveThumb(Bookmarks.subtitlePictureKey(id), bytes);
      }
      if (mounted) {
        toast(
          context,
          'Đã lưu ảnh đại diện trong app để dùng cho trang và phụ đề',
        );
      }
    } catch (e) {
      if (mounted) toast(context, 'Không chụp được ảnh đại diện: $e');
    }
  }

  Future<void> _toggleBookmark() async {
    final (page, title) = await _pageInfo();
    if (!mounted || !page.startsWith('http')) return;
    if (_bookmarked) {
      await Bookmarks.remove(page);
      if (mounted) toast(context, 'Đã bỏ lưu trang');
    } else {
      final description = await _pageDescription(page);
      if (!mounted) return;
      Uint8List? picture;
      try {
        picture = await Bookmarks.loadThumb(page);
      } catch (_) {}
      if (!mounted) return;
      final place = await askBookmarkPlace(
        context,
        title,
        page: page,
        initialPicture: picture,
        capture: _captureRegion,
        onPicture: (v) => picture = v,
      );
      if (place == null || !mounted) return;
      final (name, folder) = place;
      final thumb = await Bookmarks.saveThumb(page, picture ?? Uint8List(0));
      final bookmark = await Bookmarks.add(
        page,
        name.isEmpty ? title : name,
        folder: folder,
        thumb: thumb,
        userTitled: name.isNotEmpty && name != title.trim(),
        originalTitle: title,
        description: description,
      );
      BatchRetranslate.enqueueAutomaticMetadata(
        bookmark.url,
        bookmark: bookmark,
        title: title,
        description: description,
      );
      if (mounted) {
        toast(
          context,
          'Đã lưu vào ${bookmark.folder.isEmpty ? 'Ngoài cùng' : bookmark.folder}',
        );
      }
    }
    await _checkBookmark();
  }

  double _speed = 1;
  DateTime _lastBlockNotice = DateTime(0);

  /// Built once: the web view only reads them when it is created.
  late final _settings = InAppWebViewSettings(
    allowsInlineMediaPlayback: true,
    mediaPlaybackRequiresUserGesture: false,
    allowsBackForwardNavigationGestures: true,
    javaScriptCanOpenWindowsAutomatically: false,
    supportMultipleWindows: true,
    useShouldOverrideUrlLoading: true,
    regexToCancelSubFramesLoading: kExternalAppFramePattern,
    // A long press on a link opens the app's own menu (new tab, copy…)
    // instead of the system preview.
    disableLongPressContextMenuOnLinks: true,
    allowsLinkPreview: false,
    // Pass as Safari: some sites stall or loop on a "checking your
    // browser" page for an unknown web view.
    applicationNameForUserAgent: _safariName(),
    // Ad resources stay in native content blockers; navigation only checks
    // whether the destination can remain inside this WebView.
    contentBlockers: appSettings.adBlock ? adBlockRules() : [],
  );
  late final _scripts = UnmodifiableListView(_userScripts());

  /// The tail Mobile Safari adds to its user agent, for this iOS version.
  static String _safariName() {
    final m = RegExp(
      r'(\d+)\.(\d+)',
    ).firstMatch(Platform.operatingSystemVersion);
    final version = m == null ? '18.0' : '${m[1]}.${m[2]}';
    return 'Version/$version Mobile/15E148 Safari/604.1';
  }

  DateTime _loadStarted = DateTime(0);
  Timer? _slowLoad;

  void _onLoadStart(String url) {
    _selectedVideoKey = '';
    _autoPage = '';
    _shortVideoChecked = null;
    _seen.clear();
    _logged.clear();
    _loadStarted = DateTime.now();
    // The box was drawn on the page that is gone.
    if (_regionOnly) _translating = _showOriginal = false;
    _pickingRegion = _regionOnly = false;
    if (url.isNotEmpty && url != 'about:blank') _pageUrl = url;
    AppLog.i('web', 'Mở ${AppLog.url(url)}');
    _slowLoad?.cancel();
    _slowLoad = Timer(const Duration(seconds: 15), () {
      if (!mounted || !widget.active || _loading >= 1) return;
      AppLog.i(
        'web',
        'Trang tải quá 15 giây (${(_loading * 100).round()}%), '
            'chặn quảng cáo: ${appSettings.adBlock ? 'bật' : 'tắt'}',
      );
      if (!appSettings.adBlock) return;
      showAppSnackBar(
        context,
        SnackBar(
          duration: const Duration(seconds: 6),
          content: const Text('Trang tải lâu. Thử tắt chặn quảng cáo?'),
          action: SnackBarAction(label: 'Tắt', onPressed: _toggleAdBlock),
        ),
        replace: false,
      );
    });
  }

  void _onLoadStop(String url) {
    _slowLoad?.cancel();
    final ms = DateTime.now().difference(_loadStarted).inMilliseconds;
    AppLog.i('web', 'Tải xong sau ${(ms / 1000).toStringAsFixed(1)} giây');
  }

  List<UserScript> _userScripts() => [
    UserScript(
      source: kKeepNavigationInAppScript,
      injectionTime: UserScriptInjectionTime.AT_DOCUMENT_START,
      forMainFrameOnly: false,
    ),
    UserScript(
      source: kPageScript,
      injectionTime: UserScriptInjectionTime.AT_DOCUMENT_START,
      forMainFrameOnly: false,
    ),
    if (appSettings.adBlock)
      UserScript(
        source: kAdBlockScript,
        injectionTime: UserScriptInjectionTime.AT_DOCUMENT_START,
        forMainFrameOnly: false,
      ),
    if (appSettings.blockRedirects)
      UserScript(
        source: kRedirectBlockScript,
        injectionTime: UserScriptInjectionTime.AT_DOCUMENT_START,
        forMainFrameOnly: false,
      ),
  ];

  Future<void> _toggleAdBlock() async {
    final on = !appSettings.adBlock;
    _appliedAdBlock = on;
    appSettings.setAdBlock(on);
    setState(() {});
    await _syncAdBlock(reload: true);
    if (mounted) {
      toast(context, on ? 'Đã bật chặn quảng cáo' : 'Đã tắt chặn quảng cáo');
    }
  }

  Future<void> _toggleBlockRedirects() async {
    final on = !appSettings.blockRedirects;
    _appliedBlockRedirects = on;
    appSettings.setBlockRedirects(on);
    setState(() {});
    await _syncAdBlock(reload: true);
    if (mounted) {
      toast(
        context,
        on ? 'Đã bật chặn tự chuyển trang' : 'Đã tắt chặn tự chuyển trang',
      );
    }
  }

  DateTime _lastLongPress = DateTime(0);

  /// A long press on a link or picture: Chrome's choices.
  Future<void> _onLongPress(
    InAppWebViewController c,
    InAppWebViewHitTestResult hit,
  ) async {
    // The web view may report one press twice.
    final now = DateTime.now();
    if (now.difference(_lastLongPress) < const Duration(milliseconds: 800)) {
      return;
    }
    _lastLongPress = now;
    Object? raw;
    try {
      raw = await c.evaluateJavascript(
        source: 'window.__vsubPressed ? window.__vsubPressed() : ""',
      );
    } catch (_) {}
    final type = hit.type;
    final link = PressedLink.parse(
      raw,
      fallback: hit.extra,
      isImage:
          type == InAppWebViewHitTestResultType.IMAGE_TYPE ||
          type == InAppWebViewHitTestResultType.SRC_IMAGE_ANCHOR_TYPE,
    );
    if (link.isEmpty || !mounted || !widget.active) return;
    final action = await showLinkMenu(context, link);
    if (action == null || !mounted) return;
    switch (action) {
      case LinkAction.newTab:
        widget.onNewTab(url: link.href);
      case LinkAction.backgroundTab:
        widget.onNewTab(url: link.href, select: false);
      case LinkAction.here:
        _go(link.href);
      case LinkAction.copyLink:
        await Clipboard.setData(ClipboardData(text: link.href));
        if (mounted) toast(context, 'Đã sao chép liên kết');
      case LinkAction.copyText:
        await Clipboard.setData(ClipboardData(text: link.text));
        if (mounted) toast(context, 'Đã sao chép chữ');
      case LinkAction.save:
        Uint8List? picture;
        final original = link.text.isEmpty
            ? (Uri.tryParse(link.href)?.host ?? '')
            : link.text;
        final place = await askBookmarkPlace(
          context,
          original,
          page: link.href,
          onPicture: (v) => picture = v,
        );
        if (place == null) return;
        final saved = await Bookmarks.add(
          link.href,
          place.$1.isEmpty ? link.href : place.$1,
          folder: place.$2,
          thumb: await Bookmarks.saveThumb(link.href, picture ?? Uint8List(0)),
          userTitled: place.$1.isNotEmpty && place.$1 != original.trim(),
          originalTitle: original,
        );
        BatchRetranslate.enqueueAutomaticMetadata(
          saved.url,
          bookmark: saved,
          title: original,
        );
        if (mounted) {
          toast(
            context,
            'Đã lưu vào ${saved.folder.isEmpty ? 'Ngoài cùng' : saved.folder}',
          );
        }
      case LinkAction.openImage:
        widget.onNewTab(url: link.image);
      case LinkAction.copyImage:
        await Clipboard.setData(ClipboardData(text: link.image));
        if (mounted) toast(context, 'Đã sao chép địa chỉ ảnh');
    }
  }

  bool _openWindow(URLRequest request, {int? windowId}) {
    final target = request.url;
    if (target == null || !{'https', 'http'}.contains(target.scheme)) {
      return false;
    }
    final url = target.toString();
    if (!mounted || !widget.active) return false;
    if (appSettings.backgroundLinks) {
      widget.onNewTab(url: url, windowId: windowId, select: false);
      return windowId != null;
    }
    _armExactLoad(url, followRedirects: true);
    _web?.loadUrl(urlRequest: request);
    return false;
  }

  void _onBlocked(String url, {bool sameTab = false}) {
    if (!mounted || !widget.active) return;
    if (url.isNotEmpty) {
      AppLog.i(
        'web',
        '${sameTab ? 'Chặn chuyển trang' : 'Chặn cửa sổ mới'} ${AppLog.url(url)}',
      );
    }
    final now = DateTime.now();
    if (now.difference(_lastBlockNotice) < const Duration(seconds: 2)) return;
    _lastBlockNotice = now;
    final target = Uri.tryParse(url);
    final canOpen =
        target != null &&
        {'https', 'http'}.contains(target.scheme) &&
        !isAdHost(target.host);
    showAppSnackBar(
      context,
      SnackBar(
        duration: const Duration(seconds: 3),
        content: Text(
          canOpen
              ? '${sameTab ? 'Đã chặn chuyển trang' : 'Đã chặn cửa sổ mới'}: ${target.host}'
              : 'Đã chặn một quảng cáo',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        action: canOpen
            ? SnackBarAction(
                label: 'Vẫn mở',
                onPressed: () {
                  if (!mounted) return;
                  _popupTracker.clear(url);
                  if (sameTab) {
                    _allowedRedirectSites.add(siteOf(target.host));
                    _armExactLoad(url, followRedirects: true);
                    _web?.loadUrl(urlRequest: URLRequest(url: WebUri(url)));
                  } else {
                    _openWindow(URLRequest(url: WebUri(url)));
                  }
                },
              )
            : null,
      ),
    );
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _pageUrl = widget.tab.initialUrl;
    _address.text = _pageUrl;
    appSettings.addListener(_onSettings);
    ActiveWork.all.addListener(_onWorks);
  }

  /// Work started, stopped or finished somewhere (the subtitle store, the
  /// player): let go of a stopped session and refresh the "being made" bar.
  void _onWorks() {
    final session = _session;
    if (session != null &&
        (ActiveWork.wasStopped(session) || ActiveWork.wasCompleted(session))) {
      _onWorkStopped();
    }
    if (mounted) setState(() {});
  }

  /// The session shown here was stopped elsewhere: keep its lines on the
  /// page with ▶ to carry on, without touching the disposed session.
  void _onWorkStopped() {
    final session = _session;
    if (session == null) return;
    final cues = List.of(session.cues);
    final language = session.language;
    session.removeListener(_onSession);
    _session = null;
    _saver = null;
    _sessionSrc = '';
    _send({'__vsub': 'clear'});
    if (!mounted) return;
    if (cues.isNotEmpty) {
      _showFileCues(
        cues,
        _pageUrl,
        language,
        imported: false,
        storeId: session.videoId,
      );
      // Ngoại lệ E5: cho phép nút Làm tiếp khi máy còn âm thanh giữ sẵn kể cả khi nguồn web tạm không phát được.
      final completed = ActiveWork.wasCompleted(session);
      final quickAudio = session.audioAvailability.seconds > 0;
      setState(
        () => _canCarryOn =
            !completed && ((_video?.playable ?? false) || quickAudio),
      );
      if (!completed && !quickAudio && !(_video?.playable ?? false)) {
        unawaited(() async {
          final hasAudio = (await RetainedAudioStore.instance.list(
            videoId: session.videoId,
          )).any((a) => a.bytes > 0);
          if (hasAudio && mounted && _fileStoreId == session.videoId) {
            setState(() => _canCarryOn = true);
          }
        }());
      }
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.inactive) {
      if (!_appPaused && widget.active) {
        _appPaused = true;
        _pauseBackground(
          reason: 'app_background',
          source: PlaybackCommandSource.app,
        );
      }
    } else if (state == AppLifecycleState.resumed && _appPaused) {
      _appPaused = false;
      if (widget.active) _resumeForeground();
    }
  }

  @override
  void didUpdateWidget(covariant _BrowserTabView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.active && !widget.active) {
      _addressFocus.unfocus();
      _pauseBackground(
        reason: 'tab_background',
        source: PlaybackCommandSource.app,
      );
      // Off screen: its work becomes background and gives way.
      _session?.foreground = false;
    } else if (!oldWidget.active && widget.active) {
      _checkBookmark();
      _resumeForeground();
      _refreshHistory();
    }
  }

  void _resumeForeground() {
    final seq = ++_bgSeq;
    _web?.evaluateJavascript(
      source:
          'window.__vsubSend && window.__vsubSend({"__vsub":"background","value":false,"seq":$seq});',
    );
  }

  void _pauseBackground({
    String reason = 'tab_background',
    PlaybackCommandSource source = PlaybackCommandSource.app,
  }) {
    _lastBackgroundPause = DateTime.now();
    final seq = ++_bgSeq;
    PlaybackTrace.instance.record(
      tabId: PlaybackTrace.anonTab(widget.tab.id),
      videoId: _video?.src ?? '',
      state: 'bg_pause',
      source: source,
      reason: reason,
    );
    // Pause all frames, including players the app has not selected yet.
    _web?.evaluateJavascript(
      source:
          'window.__vsubSend && window.__vsubSend({"__vsub":"background","value":true,"seq":$seq});',
    );
  }

  Future<void> _refreshHistory() async {
    final request = ++_historyRequest;
    WebHistory? history;
    try {
      history = await _web?.getCopyBackForwardList();
    } catch (e) {
      if (mounted) AppLog.i('web', 'Chưa đọc được lịch sử tab: $e');
      return;
    }
    if (!mounted || request != _historyRequest || history == null) return;
    final index = history.currentIndex ?? 0;
    setState(() {
      _canBack = index > 0;
    });
    widget.onPage(canGoBack: _canBack);
  }

  Future<void> _showHistory() async {
    final web = _web;
    final history = await web?.getCopyBackForwardList();
    if (!mounted || !widget.active || web == null) return;
    final choice = await showBrowserHistory(context, history ?? WebHistory());
    if (choice == null || !mounted || !widget.active) return;
    if (choice.item case final WebHistoryItem item) {
      await web.goTo(historyItem: item);
    } else if (choice.url case final String url) {
      if (choice.newTab) {
        widget.onNewTab(url: url);
      } else {
        _go(url);
      }
    }
    await _refreshHistory();
  }

  SubtitleMode get _mode =>
      appSettings.subWhole ? SubtitleMode.whole : SubtitleMode.follow;

  /// Style changes show at once on the page.
  void _onSettings() {
    var sync = false;
    if (_appliedAdBlock != appSettings.adBlock) {
      _appliedAdBlock = appSettings.adBlock;
      sync = true;
    }
    if (_appliedBlockRedirects != appSettings.blockRedirects) {
      _appliedBlockRedirects = appSettings.blockRedirects;
      sync = true;
    }
    if (sync) unawaited(_syncAdBlock());
    _session?.mode = _mode;
    _session?.parallel = appSettings.parallelSubtitles;
    if (_session != null || _fileCues != null) {
      _send(appSettings.subtitleOpts);
    }
    if (mounted) setState(() {});
  }

  Future<void> _syncAdBlock({bool reload = false}) async {
    final web = _web;
    if (web == null) return;
    try {
      await web.removeAllUserScripts();
      if (!mounted) return;
      await web.addUserScripts(userScripts: _userScripts());
      // The full settings: a fresh object would reset the others to their
      // defaults (inline playback off, for one).
      _settings.contentBlockers = appSettings.adBlock ? adBlockRules() : [];
      await web.setSettings(settings: _settings);
      if (reload) await web.reload();
    } catch (e) {
      if (mounted) {
        AppLog.e('web', 'Không cập nhật được chặn quảng cáo cho tab: $e');
      }
    }
  }

  @override
  void dispose() {
    for (final c in _frameWaiters.values) {
      if (!c.isCompleted) c.complete(null);
    }
    _frameWaiters.clear();
    WidgetsBinding.instance.removeObserver(this);
    unawaited(_pageTr?.dispose());
    appSettings.removeListener(_onSettings);
    ActiveWork.all.removeListener(_onWorks);
    _slowLoad?.cancel();
    _session?.removeListener(_onSession);
    _session?.mode = SubtitleMode.whole;
    _saver?.save();
    _session = null;
    widget.onWork();
    _address.dispose();
    _addressFocus.dispose();
    super.dispose();
  }

  void _go(String input) {
    var text = input.trim();
    if (text.isEmpty) return;
    if (!text.contains('://')) {
      text = text.contains('.') && !text.contains(' ')
          ? 'https://$text'
          : 'https://www.google.com/search?q=${Uri.encodeQueryComponent(text)}';
    }
    if (!isInAppNavigation(Uri.tryParse(text))) return;
    FocusScope.of(context).unfocus();
    _armExactLoad(text, followRedirects: true);
    _web?.loadUrl(urlRequest: URLRequest(url: WebUri(text)));
  }

  /// Sends a command to the page. Only the frame holding the chosen video
  /// acts on it (clearing goes to all), so adverts get no subtitles.
  void _send(Map<String, Object?> message) {
    final kind = message['__vsub'];
    if (kind == 'seek' || kind == 'skip') {
      _seekGuardOrigin = _video?.time;
      _seekGuardUntil = DateTime.now().add(const Duration(milliseconds: 450));
      PlaybackTrace.instance.record(
        tabId: PlaybackTrace.anonTab(widget.tab.id),
        videoId: _video?.src ?? '',
        state: 'seek',
        source: PlaybackCommandSource.user,
        reason: 'browser_${kind == 'skip' ? 'skip' : 'seek'}',
      );
    } else if (kind == 'pause') {
      PlaybackTrace.instance.record(
        tabId: PlaybackTrace.anonTab(widget.tab.id),
        videoId: _video?.src ?? '',
        state: 'pause_cmd',
        source: PlaybackCommandSource.app,
        reason: 'app_pause',
      );
    }
    final target = _session != null ? _sessionSrc : _video?.src;
    final full = message['__vsub'] == 'clear' || target == null
        ? message
        : {
            ...message,
            'target': target,
            if (_video?.elementId.isNotEmpty == true)
              'element': _video!.elementId,
          };
    _web?.evaluateJavascript(
      source: 'window.__vsubSend && window.__vsubSend(${jsonEncode(full)});',
    );
  }

  void _onReport(Object? message) {
    final rawReport = WebVideo.fromMessage(message);
    if (!widget.active) {
      if ((rawReport == null || !rawReport.paused) &&
          DateTime.now().difference(_lastBackgroundPause) >
              const Duration(seconds: 1)) {
        _pauseBackground(
          reason: 'bg_report_playing',
          source: PlaybackCommandSource.page,
        );
      }
      return;
    }
    final wasVisible = _videoVisible;
    final report = rawReport;
    if (report == null || !mounted) return;
    // Every frame with a video reports; adverts too. Keep the latest of
    // each and follow only the one that looks like the film.
    final now = DateTime.now();
    _seen.removeWhere(
      (_, entry) =>
          report.elementId.isNotEmpty &&
          entry.$1.elementId == report.elementId &&
          entry.$1.src != report.src,
    );
    _seen[report.reportKey] = (report, now);
    _seen.removeWhere(
      (_, e) => now.difference(e.$2) > const Duration(milliseconds: 2500),
    );
    final video = WebVideo.main(
      _seen.values.map((e) => e.$1),
      keep: _selectedVideoKey,
      prefer: _video?.reportKey ?? '',
    );
    if (video == null || video.reportKey != report.reportKey) return;
    _lastReport = now;
    final changed = _video?.reportKey != video.reportKey;
    if (changed || _lastObservedVideoPaused != video.paused) {
      _lastObservedVideoPaused = video.paused;
      PlaybackTrace.instance.record(
        tabId: PlaybackTrace.anonTab(widget.tab.id),
        videoId: video.src,
        state: video.paused ? 'paused' : 'playing',
        source: PlaybackCommandSource.page,
        reason: changed ? 'video_selected' : 'page_report',
      );
    }
    if (changed &&
        (_session != null || _fileCues != null) &&
        ((_session != null ? _sessionSrc : _fileSource) != video.src ||
            video.gen != (_video?.gen ?? 0))) {
      _detachSubtitles();
      _autoPage = '';
    }
    if (changed && _logged.add(video.src)) {
      AppLog.i(
        'web',
        'Chọn video ${AppLog.url(video.src)} '
            '(${video.playable ? 'lấy được luồng' : 'luồng bị giấu'}, '
            'dài ${formatTime(video.duration)}, ${_seen.length} video trên '
            'trang) trên ${AppLog.url(video.page)}',
      );
    }
    if (video.playable &&
        video.duration >= 60 &&
        (changed || _video?.src != video.src || (_video?.duration ?? 0) < 60)) {
      final page = _pageUrl;
      unawaited(() async {
        try {
          final cookies = await CookieManager.instance().getCookies(
            url: WebUri(video.src),
          );
          if (!mounted || _video?.src != video.src || _pageUrl != page) return;
          await AudioSource(
            video.src,
            video.headers(
              cookies.map((c) => '${c.name}=${c.value}').join('; '),
            ),
            duration: video.duration,
          ).remember(SubtitleStore.idForVideo(page, video.src));
        } catch (_) {
          /* Private browsing may disable cookie access. */
        }
      }());
    }
    _video = video;
    final fileCues = _fileCues;
    final want = _session?.cues.length ?? fileCues?.length ?? 0;
    if (!_ackLogged && want > 0 && !_hidden && video.cueCount >= want) {
      _ackLogged = true;
      AppLog.i('web', 'Trang đã nhận ${video.cueCount} dòng phụ đề');
    }
    if (fileCues != null &&
        !_hidden &&
        video.cueCount < fileCues.length &&
        DateTime.now().difference(_lastResend) > const Duration(seconds: 1)) {
      _lastResend = DateTime.now();
      _sendAllCues(fileCues);
    }
    final session = _session;
    if (session != null) {
      // Adverts often play in their own <video> first; keep the session
      // and simply wait until the main video is back.
      // Another address is only another video if the length differs too:
      // the same film often gets a new signed link (or another quality).
      // Never another episode of the page: its audio would be heard into
      // this film's subtitles (see [sameFilm]).
      final same =
          video.src == _sessionSrc ||
          sameFilm(
            page: _pageUrl,
            duration: video.duration,
            title: _titleNow,
            source: video.src,
            otherPage: _saver?.page ?? _pageUrl,
            otherDuration: session.duration,
            otherTitle: _saver?.pageTitle ?? '',
            otherSource: _sessionSrc,
          );
      final other = !same;
      if (other != _otherVideo) setState(() => _otherVideo = other);
      if (!other && video.src != _sessionSrc) {
        _sessionSrc = video.src;
        session.updateSource(video.src);
      }
      // On screen in the active tab: this film's stretch ahead comes first.
      session.foreground = widget.active && !other;
      final staleSeekReport =
          _seekGuardOrigin != null &&
          now.isBefore(_seekGuardUntil) &&
          (video.time - _seekGuardOrigin!).abs() < 1.5;
      if (!other && !staleSeekReport) {
        if (!now.isBefore(_seekGuardUntil)) _seekGuardOrigin = null;
        session.updatePosition(video.time, duration: video.duration);
        // The player frame was reloaded and lost its lines: send them again.
        if (!_hidden &&
            video.cueCount < session.cues.length &&
            now.difference(_lastResend) > const Duration(seconds: 1)) {
          _lastResend = now;
          _sendAllCues(session.cues);
        }
      }
    }
    if (_seekGuardOrigin == null ||
        !now.isBefore(_seekGuardUntil) ||
        (video.time - _seekGuardOrigin!).abs() >= 1.5) {
      _rememberPosition(video);
    }
    // "Làm tiếp" from the subtitle store: carry on once the film plays.
    if (_session == null &&
        video.playable &&
        video.duration >= WatchPosition.minDuration &&
        takeResume(_pageUrl)) {
      final fresh = takeRestart(_pageUrl);
      // The old lines were deleted: stop showing them before starting.
      if (fresh) {
        _detachSubtitles();
        setState(() {});
      }
      toast(
        context,
        fresh ? 'Làm lại phụ đề từ đầu' : 'Làm tiếp phụ đề cho phim này',
      );
      unawaited(_startSubtitles());
    }
    final short = video.duration < WatchPosition.minDuration;
    if (_autoPage != _pageUrl &&
        !_autoBusy &&
        video.duration > 0 &&
        (!short || _shortVideoChecked != (_pageUrl, video.src))) {
      if (short) _shortVideoChecked = (_pageUrl, video.src);
      _autoForPage(video);
    }
    if (changed || !wasVisible) setState(() {});
  }

  /// The film itself, not an advert, is playing on this page: bring
  /// back its subtitles and offer to carry on where the user stopped.
  Future<void> _autoForPage(WebVideo video) async {
    final page = _pageUrl;
    if (page.isEmpty) return;
    _autoBusy = true;
    try {
      final id = SubtitleStore.idForVideo(page, video.src);
      final running = ActiveWork.findVideo(
        id,
        page,
        video.duration,
        pageTitle: _titleNow,
        source: video.src,
      );
      if (running != null &&
          mounted &&
          page == _pageUrl &&
          _video?.reportKey == video.reportKey) {
        _attachWork(running, video);
        return;
      }
      final saved = await SubtitleStore.loadVideo(
        page,
        video.src,
        duration: video.duration,
        pageTitle: _titleNow,
      );
      final resume = await WatchPosition.load(
        SubtitleStore.idFor(page),
        duration: video.duration,
      );
      if (!mounted ||
          !widget.active ||
          page != _pageUrl ||
          _video?.reportKey != video.reportKey ||
          (video.duration > 0 &&
              (_video?.duration ?? 0) > 0 &&
              (video.duration - _video!.duration).abs() > 2)) {
        return;
      }
      // A short film may have its own subtitles; a pre-roll must not use
      // the longer film's subtitles or consume its resume prompt.
      if (video.duration < WatchPosition.minDuration &&
          (saved == null ||
              saved.duration > 0 &&
                  (saved.duration - video.duration).abs() > 5)) {
        return;
      }
      if (saved != null &&
          saved.id != id &&
          video.playable &&
          video.duration >= 60) {
        unawaited(() async {
          try {
            final cookies = await CookieManager.instance().getCookies(
              url: WebUri(video.src),
            );
            if (!mounted || _pageUrl != page || _video?.src != video.src) {
              return;
            }
            await AudioSource(
              video.src,
              video.headers(
                cookies.map((c) => '${c.name}=${c.value}').join('; '),
              ),
              duration: video.duration,
            ).remember(saved.id);
          } catch (_) {
            /* Keep the old source if the web view is unavailable. */
          }
        }());
      }
      _autoPage = page;
      if (resume != null && video.time < 10) _offerResume(resume);
      if (saved == null || saved.cues.isEmpty) return;
      if (_session != null || _fileCues != null) return;
      if (saved.imported) {
        AppLog.i('web', 'Tự hiện ${saved.cues.length} dòng đã nhập');
        _showFileCues(saved.cues, page, saved.language, storeId: saved.id);
        toast(context, 'Đã bật phụ đề đã nhập cho phim này');
      } else {
        // Shown as they are; making more waits for the user ("Làm tiếp").
        if (!mounted) return;
        AppLog.i('web', 'Tự hiện ${saved.cues.length} dòng đã làm');
        _showFileCues(
          saved.cues,
          page,
          saved.language,
          imported: false,
          storeId: saved.id,
        );
        _canCarryOn = saved.canResume;
        toast(
          context,
          _canCarryOn
              ? 'Đã hiện phụ đề làm dở (${subtitleProgressLabel(covered: saved.covered, duration: saved.duration, whole: false).toLowerCase()}). Bấm "Làm tiếp" để làm nốt'
              : 'Đã bật phụ đề đã làm trước cho phim này',
        );
      }
    } catch (e) {
      AppLog.e('web', 'Tự bật phụ đề lỗi: $e');
    } finally {
      _autoBusy = false;
    }
  }

  void _offerResume(double t) {
    showAppSnackBar(
      context,
      SnackBar(
        duration: const Duration(seconds: 8),
        content: Text('Lần trước bạn xem tới ${formatTime(t)}'),
        action: SnackBarAction(
          label: 'Xem tiếp',
          onPressed: () => _send({'__vsub': 'seek', 't': t}),
        ),
      ),
    );
  }

  void _rememberPosition(WebVideo video) {
    if (_pageUrl.isEmpty || _otherVideo) return;
    final now = DateTime.now();
    if (now.difference(_lastPositionSave) < const Duration(seconds: 5)) {
      return;
    }
    _lastPositionSave = now;
    WatchPosition.save(
      SubtitleStore.idFor(_pageUrl),
      video.time,
      video.duration,
    );
  }

  static List<Object> _cueData(Cue c) => [c.start, c.end, c.text, c.source];

  /// Replaces every line the page holds; the page draws them itself.
  void _sendAllCues(List<Cue> cues) {
    _sentCues.clear();
    _sentRevision = null;
    for (final cue in cues) {
      _sentCues[(cue.start, cue.source)] = (cue.end, cue.text);
    }
    _send(appSettings.subtitleOpts);
    _send({
      '__vsub': 'cues',
      'list': [for (final c in cues) _cueData(c)],
    });
  }

  Future<(String, String)> _pageInfo() async {
    final page = (await _web?.getUrl())?.toString() ?? _video?.page ?? '';
    final title = (await _web?.getTitle()) ?? '';
    return (page, title);
  }

  Future<String> _pageDescription(String page) async {
    try {
      final info = await _web?.evaluateJavascript(
        source: 'window.__vsubDescribePage?.() || ""',
      );
      if (info is String && info.isNotEmpty && _pageUrl == page) return info;
    } catch (_) {}
    return _video?.page == page ? _video!.description : '';
  }

  /// Link the current playback to the chosen entry, including its audio.
  Future<void> _useFromLibrary() async {
    final video = _video;
    final (page, title) = await _pageInfo();
    if (!mounted || page.isEmpty || video == null) return;
    final choice = await pickSavedSubtitles(
      context,
      currentId:
          _session?.videoId ??
          _fileStoreId ??
          SubtitleStore.idForVideo(page, video.src),
      pageTitle: title,
      duration: video.duration,
      canCarryOn: true,
    );
    if (choice == null ||
        !mounted ||
        _video?.src != video.src ||
        _pageUrl != page) {
      return;
    }
    final (src, use) = choice;
    await SubtitleStore.linkVideo(
      page,
      video.src,
      src.id,
      duration: video.duration,
      pageTitle: title,
    );
    if (!mounted || _video?.src != video.src || _pageUrl != page) return;
    if (_session?.videoId != src.id) _detachSubtitles();
    final running = ActiveWork.find(src.id);
    if (running != null) {
      _attachWork(running, video);
      return;
    }
    _autoPage = page;
    _showFileCues(
      src.cues,
      page,
      src.language,
      imported: src.imported,
      storeId: src.id,
    );
    if (use == PickedUse.carryOn) {
      await _startSubtitles();
    } else {
      setState(() => _canCarryOn = src.canResume);
      toast(context, 'Đang dùng phụ đề đã chọn trong kho');
    }
  }

  /// Reads a subtitle file for the page being watched.
  Future<void> _importForPage() async {
    final video = _video;
    if (video == null) return;
    final (page, title) = await _pageInfo();
    if (!mounted || page.isEmpty) return;
    final storeId = SubtitleStore.idForVideo(page, video.src);
    final existing = await SubtitleStore.loadVideo(
      page,
      video.src,
      duration: video.duration,
      pageTitle: title,
    );
    if (!mounted) return;
    if (existing != null &&
        existing.cues.isNotEmpty &&
        !await confirmMany(
          context,
          'Thay thế phụ đề hiện có?',
          'Thay ${existing.cues.length} dòng phụ đề hiện có bằng file phụ đề mới?',
          action: 'Chọn file',
        )) {
      return;
    }
    if (!mounted) return;
    final imported = await importSubtitleFile(context, capture: _captureRegion);
    if (imported == null ||
        !mounted ||
        _video?.src != video.src ||
        _pageUrl != page) {
      return;
    }
    if (_session != null) await _stopSubtitles();
    if (!mounted || _video?.src != video.src || _pageUrl != page) return;
    final targetId = existing?.id ?? storeId;
    await SubtitleStore.save(
      SavedSubs.forImport(
        id: targetId,
        title: title.isEmpty ? imported.fileName : title,
        page: page,
        source: video.src,
        language: imported.language,
        cues: imported.cues,
        duration: _video?.duration ?? 0,
        pageTitle: title,
        pageDescription: video.description,
        previous: existing,
        preserveContext: false,
      ),
    );
    if (imported.picture != null) {
      await Bookmarks.saveThumb(
        Bookmarks.subtitlePictureKey(targetId),
        imported.picture!,
      );
    }
    if (!mounted || _pageUrl != page || _video?.src != video.src) return;
    AppLog.i(
      'web',
      'Nhập ${imported.fileName}: ${imported.cues.length} dòng, '
          'tiếng ${imported.language}'
          '${imported.translateInBackground ? ' (dịch ngầm)' : ''}',
    );
    _showFileCues(imported.cues, page, imported.language, storeId: targetId);
    if (imported.translateInBackground) {
      enqueueImportedSubtitleTranslation(
        targetId,
        onDone: (err) async {
          if (!mounted) return;
          if (err != null) {
            if (_fileImported && _fileStoreId == targetId) {
              toast(context, 'Dịch phụ đề bị gián đoạn: $err');
            }
            return;
          }
          final fresh = await SubtitleStore.load(targetId);
          if (!mounted ||
              fresh == null ||
              !_fileImported ||
              _fileStoreId != targetId) {
            return;
          }
          final adjusted = _fileOffset == 0
              ? fresh.cues
              : shiftCues(fresh.cues, _fileOffset);
          setState(() {
            _fileCues = adjusted;
            _fileLanguage = fresh.language;
          });
          _sendAllCues(adjusted);
          toast(context, 'Đã dịch xong phụ đề đã nhập');
        },
      );
    } else if (imported.summarizeContextInBackground) {
      enqueueImportedSubtitleContextOnly(
        targetId,
        onDone: (err) {
          if (mounted && err == null && _fileStoreId == targetId) {
            toast(context, 'Đã tạo xong bối cảnh cho phụ đề đã nhập');
          }
        },
      );
    } else {
      enqueueImportedFilmMetadata(targetId);
    }
    toast(
      context,
      imported.translateInBackground
          ? 'Đã nhập ${imported.cues.length} dòng — đang dịch ngầm sang tiếng Việt'
          : 'Đã nhập ${imported.cues.length} dòng phụ đề',
    );
  }

  void _showFileCues(
    List<Cue> cues,
    String page,
    String language, {
    bool imported = true,
    String? storeId,
  }) {
    if (_session != null) _stopSubtitles();
    _ackLogged = false;
    setState(() {
      _canCarryOn = false;
      _hidden = false;
      _fileImported = imported;
      _fileCues = cues;
      _filePage = page;
      _fileSource = _video?.src ?? '';
      _fileStoreId = storeId ?? SubtitleStore.idForVideo(page, _fileSource);
      _fileLanguage = language;
      _fileOffset = 0;
    });
    _sendAllCues(cues);
  }

  /// Moves file subtitles earlier (negative) or later, and keeps the change.
  Future<void> _shiftFileCues(double seconds) async {
    final cues = _fileCues;
    if (cues == null) return;
    final shifted = shiftCues(cues, seconds);
    setState(() {
      _fileCues = shifted;
      _fileOffset += seconds;
    });
    _sendAllCues(shifted);
    final id = _fileStoreId ?? SubtitleStore.idForVideo(_filePage, _fileSource);
    final saved = await SubtitleStore.load(id);
    if (saved != null) await SubtitleStore.save(saved.withCues(shifted));
  }

  Future<void> _startSubtitles() async {
    final video = _video;
    AppLog.i('web', 'Bấm CC${video == null ? ' (chưa thấy video)' : ''}');
    if (video == null || _startingSubtitles || _session != null) return;
    unawaited(BackgroundSubtitles.instance.requestNativeTask());
    setState(() => _startingSubtitles = true);
    try {
      final (page, title) = await _pageInfo();
      await ActiveWork.waitForRestorePage(page);
      if (!mounted || _session != null || page != _pageUrl) return;
      final lookupId = SubtitleStore.idForVideo(page, video.src);
      await ActiveWork.waitForRestore(lookupId);
      if (!mounted || _session != null || page != _pageUrl) return;
      final running = ActiveWork.findVideo(
        lookupId,
        page,
        video.duration,
        pageTitle: title,
        source: video.src,
      );
      if (running != null) {
        _attachWork(running, video);
        return;
      }
      final saved = await SubtitleStore.loadVideo(
        page,
        video.src,
        duration: video.duration,
        pageTitle: title,
      );
      if (!mounted ||
          _session != null ||
          _video?.src != video.src ||
          page != _pageUrl) {
        return;
      }
      final id = saved?.id ?? lookupId;
      if (id != lookupId) {
        await ActiveWork.waitForRestore(id);
        if (!mounted || _session != null || page != _pageUrl) return;
      }
      final selectedWork = ActiveWork.find(id);
      if (selectedWork != null) {
        _attachWork(selectedWork, video);
        return;
      }

      if (saved != null &&
          saved.cues.isNotEmpty &&
          _session == null &&
          _fileCues == null) {
        _showFileCues(
          saved.cues,
          page,
          saved.language,
          imported: saved.imported,
          storeId: saved.id,
        );
        _canCarryOn = saved.canResume;
      }
      if (saved != null && saved.imported) {
        toast(context, 'Dùng phụ đề đã nhập từ file');
        return;
      }
      if (!video.playable) {
        final result = await resumeStoredSubtitles(
          context,
          id,
          openSource: false,
        );
        if (!mounted || _video?.src != video.src || page != _pageUrl) return;
        final work = ActiveWork.find(id);
        if (work != null) {
          _attachWork(work, video);
        } else if (result == SubtitleResumeResult.needsSource) {
          toast(
            context,
            'Chưa có thêm âm thanh để dịch và trang đang giấu luồng video',
          );
        }
        return;
      }
      if (!await confirmShortVideoIfNeeded(context, video.duration) ||
          !mounted) {
        return;
      }
      var cookies = '';
      try {
        final list = await CookieManager.instance().getCookies(
          url: WebUri(video.src),
        );
        cookies = list.map((c) => '${c.name}=${c.value}').join('; ');
      } catch (_) {}
      if (!mounted || _session != null) return;
      if (_video?.src != video.src || _pageUrl != page) return;
      final alreadyRunning = ActiveWork.findVideo(
        id,
        page,
        video.duration,
        pageTitle: title,
        source: video.src,
      );
      if (alreadyRunning != null) {
        _attachWork(alreadyRunning, video);
        return;
      }
      _send({'__vsub': 'clear'});
      _send(appSettings.subtitleOpts);
      final session = SubtitleSession(
        input: video.src,
        videoId: id,
        language: appSettings.language,
        headers: video.headers(cookies),
        filmDescription: video.description,
        saved: saved?.forSource(video.src),
        mode: _mode,
      )..addListener(_onSession);
      session.duration = video.duration;
      if (saved != null) _sendAllCues(saved.cues);
      _saver = SessionSaver(
        session: session,
        page: saved?.page ?? page,
        source: video.src,
        videoId: id,
        title: saved?.title.isNotEmpty == true ? saved!.title : title,
        pageTitle: saved?.pageTitle.isNotEmpty == true
            ? saved!.pageTitle
            : title,
        duration: () => session.duration,
      );
      setState(() {
        _session = session;
        _sessionSrc = video.src;
        _otherVideo = false;
        // The session shows these lines (and more) from now on.
        _fileCues = null;
        _canCarryOn = false;
      });
      ActiveWork.begin(
        id,
        saved?.title.isNotEmpty == true
            ? saved!.title
            : title.isEmpty
            ? (Uri.tryParse(page)?.host ?? page)
            : title,
        session,
        saver: _saver,
      );
      if (saved != null) {
        toast(context, 'Dùng lại ${saved.cues.length} dòng phụ đề đã lưu');
      }
      unawaited(session.start(_video?.time ?? video.time));
      unawaited(_keepPagePicture(page));
    } finally {
      if (mounted) setState(() => _startingSubtitles = false);
    }
  }

  /// CC with lines on the page: show or hide them; work goes on.
  void _toggleVisible() {
    setState(() => _hidden = !_hidden);
    if (_hidden) {
      _send({'__vsub': 'clear'});
    } else {
      _ackLogged = false;
      _sendAllCues(_session?.cues ?? _fileCues ?? const []);
    }
  }

  void _attachWork(ActiveWork work, WebVideo video) {
    if (!mounted) return;
    // Same film under a new signed address: keep the work, fetch through
    // the new link from now on (the old one may have expired).
    work.session.updateSource(video.src);
    if (_session != work.session) {
      _session?.removeListener(_onSession);
      setState(() {
        _session = work.session;
        _sessionSrc = video.src;
        _saver = work.saver;
        _fileCues = null;
        _canCarryOn = false;
        _hidden = false;
        _otherVideo = false;
      });
      work.session.addListener(_onSession);
    }
    _autoPage = _pageUrl;
    work.session.mode = _mode;
    work.session.foreground = widget.active;
    _sendAllCues(work.session.cues);
    _onSession();
  }

  /// Detach the view; the manager keeps its pipeline and autosave alive.
  void _detachSubtitles() {
    _session?.foreground = false;
    _session?.removeListener(_onSession);
    _session?.mode = SubtitleMode.whole;
    _saver?.save();
    _send({'__vsub': 'clear'});
    _session = null;
    _saver = null;
    _sessionSrc = '';
    _fileCues = null;
    _fileSource = '';
    _fileStoreId = null;
    _otherVideo = false;
    _canCarryOn = false;
    _sentCues.clear();
    _sentRevision = null;
    _notifiedLanguage = '';
    widget.onWork();
  }

  Future<void> _chooseVideo() async {
    final candidates = _seen.values
        .map((e) => e.$1)
        .where((v) => !v.isAdvertisement)
        .toList();
    final choice = await showModalBottomSheet<WebVideo>(
      context: context,
      showDragHandle: true,
      builder: (context) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            const ListTile(title: Text('Chọn video để gắn phụ đề')),
            for (var i = 0; i < candidates.length; i++)
              ListTile(
                leading: Icon(
                  candidates[i].paused
                      ? Icons.pause_circle_outline
                      : Icons.play_circle_outline,
                ),
                title: Text(
                  'Video ${i + 1} · ${formatTime(candidates[i].duration)}',
                ),
                subtitle: Text(
                  candidates[i].src,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
                selected: candidates[i].reportKey == _video?.reportKey,
                onTap: () => Navigator.pop(context, candidates[i]),
              ),
          ],
        ),
      ),
    );
    if (choice == null || !mounted) return;
    _detachSubtitles();
    setState(() {
      _selectedVideoKey = choice.reportKey;
      _video = choice;
      _autoPage = '';
    });
    await _autoForPage(choice);
  }

  Future<void> _revise() async {
    final video = _video;
    final page = _pageUrl;
    if (video == null) return;
    final id =
        _session?.videoId ??
        _fileStoreId ??
        SubtitleStore.idForVideo(page, video.src);
    final filmContext =
        _session?.filmContext ??
        (await SubtitleStore.load(id))?.filmContext ??
        '';
    if (!mounted || _video?.src != video.src || _pageUrl != page) return;
    await showSubtitleRevision(
      context,
      videoId: id,
      filmContext: filmContext,
      language: _session?.language ?? _fileLanguage,
      title: _titleNow,
      currentCues: () => _video?.src == video.src && _pageUrl == page
          ? List.of(_session?.cues ?? _fileCues ?? [])
          : [],
      onContextChanged: (nextContext) async {
        // Ngoại lệ E8: lưu thẳng bối cảnh đã sửa/tóm tắt vào SubtitleStore & phiên đang chạy.
        _session?.updateFilmContextOnly(nextContext);
        final latest = await SubtitleStore.load(id);
        if (latest != null) {
          await SubtitleStore.save(latest.withContext(nextContext));
        }
      },
      onMetadataChanged: (meta) async {
        await saveAiMetadata(id, meta);
      },
      onApply: (next) async {
        if (!mounted || _video?.src != video.src || _pageUrl != page) {
          throw StateError('Bạn đã chuyển sang video khác');
        }
        if (_session case final SubtitleSession s) {
          s.applyCues(next);
          await ActiveWork.persist(id);
        } else {
          final saved = await SubtitleStore.loadVideo(
            page,
            video.src,
            duration: video.duration,
            pageTitle: _titleNow,
          );
          if (saved == null) throw StateError('Không còn phụ đề của video này');
          await SubtitleStore.save(saved.withCues(next));
          if (mounted && _video?.src == video.src && _pageUrl == page) {
            setState(() => _fileCues = next);
          }
        }
        if (mounted && _pageUrl == page && _video?.src == video.src) {
          _sendAllCues(next);
        }
      },
    );
  }

  Future<void> _changeLanguage() async {
    final video = _video;
    final page = _pageUrl;
    if (video == null) return;
    final language = await chooseVideoLanguage(
      context,
      _session?.language ?? _fileLanguage,
    );
    if (language == null ||
        !mounted ||
        _video?.src != video.src ||
        page != _pageUrl) {
      return;
    }
    if (_session case final SubtitleSession session) {
      await session.selectLanguage(language);
      await ActiveWork.persist(session.videoId);
    } else {
      final saved = await SubtitleStore.loadVideo(
        page,
        video.src,
        duration: video.duration,
        pageTitle: _titleNow,
      );
      final linkedWork = saved == null ? null : ActiveWork.find(saved.id);
      if (linkedWork != null &&
          mounted &&
          page == _pageUrl &&
          _video?.src == video.src) {
        _attachWork(linkedWork, video);
        return;
      }
      if (saved != null) await SubtitleStore.save(saved.withLanguage(language));
      if (mounted && _video?.src == video.src && _pageUrl == page) {
        setState(() => _fileLanguage = language);
      }
    }
  }

  /// Stops making subtitles but keeps the lines made so far on screen;
  /// "Làm tiếp" carries on later.
  Future<void> _stopMaking() async {
    final session = _session;
    if (session == null) return;
    final cues = List.of(session.cues);
    final whole = session.hasWholeVideo;
    final language = session.language;
    final hasAudio =
        session.audioAvailability.seconds > 0 ||
        (await RetainedAudioStore.instance.list(
          videoId: session.videoId,
        )).any((a) => a.bytes > 0);
    final (page, _) = await _pageInfo();
    if (!mounted || _session != session) return;
    AppLog.i('web', 'Dừng làm phụ đề (${cues.length} dòng)');
    await _stopSubtitles();
    _showFileCues(
      cues,
      page,
      language,
      imported: false,
      storeId: session.videoId,
    );
    // Ngoại lệ E5: cho phép nút Làm tiếp khi máy còn âm thanh giữ sẵn kể cả khi nguồn web tạm không phát được.
    _canCarryOn = !whole && ((_video?.playable ?? false) || hasAudio);
  }

  Future<void> _fetchMissingAudio(SubtitleSession session) async {
    final page = _pageUrl;
    final source = _video?.src;
    await ActiveWork.stop(session);
    await ActiveWork.waitForAudio(session.videoId);
    if (mounted && _pageUrl == page && _video?.src == source) {
      await _startSubtitles();
    }
  }

  String? _suggestedFor;
  Future<void> _offerFolder(SubtitleSession session) async {
    final page = _pageUrl;
    final folder = await Bookmarks.suggestedFolder(page, _saver?.title ?? '');
    if (folder.isEmpty ||
        (await Bookmarks.subtitleFolders()).containsKey(session.videoId) ||
        await Bookmarks.contains(page) ||
        !mounted ||
        session != _session) {
      return;
    }
    showAppSnackBar(
      context,
      SnackBar(
        content: Text('Đã làm xong phụ đề · Đưa vào $folder?'),
        action: SnackBarAction(
          label: 'Chuyển',
          onPressed: () => Bookmarks.moveSubtitles([session.videoId], folder),
        ),
      ),
      replace: false,
    );
  }

  void _onSession() {
    final session = _session;
    if (mounted && session?.stopped == true) {
      session!.removeListener(_onSession);
      setState(() {
        _fileCues = List.of(session.cues);
        _fileSource = _video?.src ?? session.input;
        _fileStoreId = session.videoId;
        _filePage = _pageUrl;
        _fileLanguage = session.language;
        _fileImported = false;
        _session = null;
        _saver = null;
        _canCarryOn = true;
      });
      return;
    }
    if (!mounted || session == null || _video?.src != _sessionSrc) return;
    if (!_hidden && _sentRevision != (session, session.cueRevision)) {
      _sentRevision = (session, session.cueRevision);
      for (final cue in session.cues) {
        final key = (cue.start, cue.source);
        if (_sentCues[key] != (cue.end, cue.text)) {
          _send({'__vsub': 'cue', 'c': _cueData(cue)});
          _sentCues[key] = (cue.end, cue.text);
        }
      }
    }
    if (session.readyToFinish && _suggestedFor != session.videoId) {
      _suggestedFor = session.videoId;
      unawaited(_offerFolder(session));
    }
    if (session.languageLocked && _notifiedLanguage != session.language) {
      _notifiedLanguage = session.language;
      toast(context, 'Đã nhận diện ${session.languageNotice}');
    }
    widget.onWork();
    // A tab behind another is drawn when it is opened.
    if (mounted && widget.active) setState(() {});
  }

  Future<void> _stopSubtitles() async {
    final stopping = ActiveWork.stop(_session);
    _hidden = false;
    _ackLogged = false;
    _canCarryOn = false;
    _session?.removeListener(_onSession);
    // Takes its copy of the lines before the session is disposed.
    _saver = null;
    _send({'__vsub': 'clear'});
    setState(() {
      _session = null;
      _sessionSrc = '';
      _otherVideo = false;
      _fileCues = null;
      _fileOffset = 0;
    });
    widget.onWork();
    await stopping;
  }

  void _setSpeed(double speed) {
    setState(() => _speed = speed);
    _send({'__vsub': 'rate', 'v': speed});
  }

  Future<void> _openInPlayer() async {
    final video = _video;
    final originalPage = _pageUrl;
    if (video == null || !video.playable) return;
    var cookies = '';
    try {
      final list = await CookieManager.instance().getCookies(
        url: WebUri(video.src),
      );
      cookies = list.map((c) => '${c.name}=${c.value}').join('; ');
    } catch (_) {}
    final page = (await _web?.getUrl())?.toString() ?? video.page;
    final title = (await _web?.getTitle()) ?? '';
    if (!mounted || _pageUrl != originalPage || _video?.src != video.src) {
      return;
    }
    _send({'__vsub': 'pause'});
    // The player carries on making subtitles only if they were being made
    // here; it never starts on its own.
    final making = _session != null;
    _detachSubtitles();
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => PlayerScreen(
          title: title.isEmpty ? 'Video từ web' : title,
          page: page,
          url: video.src,
          headers: video.headers(cookies),
          startAt: video.time,
          autoSubtitles: making,
        ),
      ),
    );
  }

  bool get _videoVisible =>
      _video != null &&
      DateTime.now().difference(_lastReport) < const Duration(seconds: 3);

  @override
  Widget build(BuildContext context) {
    // Turned sideways: the page gets the whole screen to show the film
    // big, with only a small subtitle control in the corner.
    final landscape =
        MediaQuery.orientationOf(context) == Orientation.landscape;
    if (widget.active && landscape != _landscape) {
      _landscape = landscape;
      SystemChrome.setEnabledSystemUIMode(
        landscape ? SystemUiMode.immersiveSticky : SystemUiMode.edgeToEdge,
      );
    }
    return SafeArea(
      bottom: false,
      top: !landscape,
      child: Column(
        children: [
          if (!landscape) _addressBar(),
          if (!landscape && _loading > 0 && _loading < 1)
            LinearProgressIndicator(value: _loading, minHeight: 2),
          if (_pageLoadError case final String error when !landscape)
            ListTile(
              dense: true,
              title: Text(error),
              trailing: TextButton(
                onPressed: () => _web?.reload(),
                child: const Text('Tải lại'),
              ),
            ),
          Expanded(
            child: Stack(
              fit: StackFit.expand,
              children: [
                _webView,
                // Subtitles being made for this page but not shown here
                // yet (video still loading, an advert first): say so.
                Positioned(
                  top: 8,
                  left: 8,
                  right: 8,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (_pickingRegion)
                        _pickRegionBar()
                      else if (_translating)
                        _translateBar(),
                      if (_session == null) ...[
                        if (_translating || _pickingRegion)
                          const SizedBox(height: 6),
                        _pageWorkBar(),
                      ],
                    ],
                  ),
                ),
                if (_videoVisible && !_panelHidden && !landscape)
                  Positioned(
                    left: 8,
                    right: 8,
                    bottom: 8,
                    child: _videoPanel(),
                  ),
                if (_videoVisible && !_panelHidden && landscape)
                  Positioned(top: 8, right: 8, child: _compactPanel()),
                if (_videoVisible && _panelHidden)
                  Positioned(
                    right: 8,
                    bottom: 8,
                    child: IconButton.filledTonal(
                      tooltip: 'Hiện thanh video',
                      icon: const Icon(Icons.video_settings),
                      onPressed: () => setState(() => _panelHidden = false),
                    ),
                  ),
                if (landscape)
                  Positioned(
                    top: 8,
                    left: 8,
                    child: IconButton.filledTonal(
                      tooltip: 'Các tab đang mở',
                      icon: const Icon(Icons.tab),
                      onPressed: widget.onTabs,
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  // Keep the platform view instance stable while tab labels and controls rebuild.
  late final Widget _webView = KeyedSubtree(
    key: _webViewKey,
    child: _buildWebView(),
  );

  Widget _buildWebView() => InAppWebView(
    // Google as the home page, so searching works at once.
    windowId: widget.tab.windowId,
    initialUrlRequest: widget.tab.windowId == null
        ? URLRequest(url: WebUri(widget.tab.initialUrl))
        : null,
    initialSettings: _settings,
    initialUserScripts: _scripts,
    shouldOverrideUrlLoading: (controller, action) async {
      final target = action.request.url;
      if (!isInAppNavigation(target)) return NavigationActionPolicy.CANCEL;
      final page = Uri.tryParse(_pageUrl);
      final fromMain = action.sourceFrame?.isMainFrame ?? true;
      final now = DateTime.now();
      final targetUrl = target?.toString() ?? '';
      if (action.isForMainFrame) {
        if (_popupTracker.isBlocked(targetUrl)) {
          _clearPendingTrust();
          return NavigationActionPolicy.CANCEL;
        }
        if (appSettings.blockRedirects &&
            (targetUrl.isEmpty || targetUrl == 'about:blank') &&
            _pageUrl.startsWith('http')) {
          return NavigationActionPolicy.CANCEL;
        }
      }
      final exactMatch =
          _trustedUrl != null &&
          targetUrl.isNotEmpty &&
          targetUrl == _trustedUrl &&
          now.isBefore(_trustedUrlUntil);
      final chainActive =
          _redirectChainActive && now.isBefore(_redirectChainUntil);
      final trusted =
          exactMatch ||
          isRedirectChainTrusted(
            chainActive: chainActive,
            fromMainFrame: fromMain,
            isRedirect: action.isRedirect,
            page: page,
          );
      if (action.isForMainFrame && appSettings.blockRedirects) {
        final verdict = decideMainFrameNavigation(
          target: target,
          page: page,
          fromMainFrame: fromMain,
          type: action.navigationType,
          hasGesture: action.hasGesture,
          trusted: trusted,
          recentVisibleTap: _recentVisibleTapFor(target),
          allowedSites: _allowedRedirectSites,
        );
        if (verdict == NavVerdict.block) {
          _clearPendingTrust();
          _onBlocked(targetUrl, sameTab: true);
          return NavigationActionPolicy.CANCEL;
        }
      }
      if (exactMatch) _trustedUrl = null;
      // Trust 30x redirects only for an already-allowed cross-site transition
      // (or Google /url hop), never for arbitrary same-site or history hops.
      if (shouldArmRedirectChain(
        target: target,
        page: page,
        isForMainFrame: action.isForMainFrame,
        type: action.navigationType,
      )) {
        _redirectChainActive = true;
        _redirectChainUntil = now.add(const Duration(seconds: 5));
      }
      // Loading a tapped HTTP link ourselves keeps iOS universal links in
      // the WebView. Programmatic loads have a different navigation type.
      if (defaultTargetPlatform == TargetPlatform.iOS &&
          action.isForMainFrame &&
          action.navigationType == NavigationType.LINK_ACTIVATED &&
          (target?.scheme == 'https' || target?.scheme == 'http')) {
        final pageHost = page?.host ?? '';
        final crossSite =
            target != null &&
            target.host.isNotEmpty &&
            pageHost.isNotEmpty &&
            siteOf(target.host) != siteOf(pageHost);
        final googleRedirect =
            target != null &&
            pageHost.isNotEmpty &&
            siteOf(pageHost) == 'google.com' &&
            target.path == '/url';
        _armExactLoad(targetUrl, followRedirects: crossSite || googleRedirect);
        unawaited(
          Future<void>(() async {
            if (mounted) await controller.loadUrl(urlRequest: action.request);
          }),
        );
        return NavigationActionPolicy.CANCEL;
      }
      return NavigationActionPolicy.ALLOW;
    },
    // Without this the web view loads every pop-up over the
    // page being watched.
    onCreateWindow: (_, action) async {
      final target = action.request.url;
      if (!widget.active) return false;
      final current = await _web?.getUrl();
      if (!mounted || !widget.active) return false;
      final page = (current != null && current.host.isNotEmpty)
          ? current
          : Uri.tryParse(_pageUrl);
      if (shouldBlockCreateWindow(
        target: target,
        page: page,
        adBlock: appSettings.adBlock,
        blockRedirects: appSettings.blockRedirects,
        allowedSites: _allowedRedirectSites,
      )) {
        _popupTracker.mark(target);
        _onBlocked('${target ?? ''}');
        return false;
      }
      return _openWindow(action.request, windowId: action.windowId);
    },
    onCloseWindow: (_) => widget.onClose(),
    onLongPressHitTestResult: (c, hit) => _onLongPress(c, hit),
    onWebViewCreated: (c) {
      _web = c;
      c.addJavaScriptHandler(
        handlerName: 'vsub',
        callback: (args) => _onReport(args.isEmpty ? null : args.first),
      );
      c.addJavaScriptHandler(
        handlerName: 'vsubTr',
        callback: (args) =>
            _onTranslateRequest(args.isEmpty ? null : args.first),
      );
      c.addJavaScriptHandler(
        handlerName: 'vsubPopup',
        callback: (args) {
          final url = args.isEmpty ? '' : '${args.first}';
          _popupTracker.mark(Uri.tryParse(url));
          _onBlocked(url);
        },
      );
      c.addJavaScriptHandler(
        handlerName: 'vsubRedirect',
        callback: (args) =>
            _onBlocked(args.isEmpty ? '' : '${args.first}', sameTab: true),
      );
      c.addJavaScriptHandler(
        handlerName: 'vsubTap',
        callback: (args) => _onVisibleTap(args.isEmpty ? null : args.first),
      );
      c.addJavaScriptHandler(
        handlerName: 'vsubFrame',
        callback: (args) => _onFrameCaptured(args.isEmpty ? null : args.first),
      );
    },
    onLoadStart: (_, url) {
      // A new page: whatever video we knew about is gone.
      if (_session != null || _fileCues != null) {
        _detachSubtitles();
      }
      setState(() {
        _video = null;
        _pageLoadError = null;
      });
      _titleNow = '';
      _onLoadStart('${url ?? ''}');
      widget.onPage(url: url?.toString(), title: '');
    },
    onPageCommitVisible: (_, _) => _clearPendingTrust(),
    onLoadStop: (_, url) {
      _clearPendingTrust();
      if (_pageLoadError != null) return;
      if (widget.active) {
        StartupMetrics.instance.markWebReady(
          tabCount: widget.tabCount,
          mountedTabs: widget.mountedTabCount,
        );
      }
      final loadedUrl = '${url ?? ''}';
      if (loadedUrl.isNotEmpty && loadedUrl != 'about:blank') {
        _loadFailed = false;
        _processTerminated = false;
      }
      if (_speed != 1) _send({'__vsub': 'rate', 'v': _speed});
      _onLoadStop('${url ?? ''}');
      // A tab opened again from last time reloads its page: not a visit.
      if (widget.tab.restored && !_restoreLoadSeen) {
        _restoreLoadSeen = true;
      } else {
        unawaited(
          BrowsingHistory.instance.add('${url ?? ''}', title: _titleNow),
        );
      }
      unawaited(_translateIfWanted('${url ?? ''}'));
      _refreshHistory();
      if (!widget.active) _pauseBackground();
    },
    onTitleChanged: (_, title) {
      _titleNow = title ?? '';
      unawaited(BrowsingHistory.instance.setTitle(_pageUrl, _titleNow));
      widget.onPage(title: title ?? '');
    },
    onReceivedError: (_, request, error) {
      if (request.isForMainFrame != true) return;
      final cancelled =
          error.type == WebResourceErrorType.CANCELLED ||
          error.description.contains('error -999') ||
          error.description.contains('code=102');
      if (cancelled) {
        AppLog.i(
          'web',
          'Yêu cầu trang bị hủy/chuyển hướng: ${AppLog.url('${request.url}')}',
        );
        return;
      }
      _clearPendingTrust();
      _slowLoad?.cancel();
      _loadFailed = true;
      AppLog.e(
        'web',
        'Không tải được ${AppLog.url('${request.url}')}: '
            '${error.type} ${error.description}',
      );
      if (mounted) {
        setState(() => _pageLoadError = 'Không kết nối được với trang web');
      }
    },
    onReceivedHttpError: (_, request, response) {
      if (request.isForMainFrame != true) return;
      if ((response.statusCode ?? 0) < 400) return;
      _loadFailed = true;
      _slowLoad?.cancel();
      AppLog.e(
        'web',
        'Máy chủ trả lỗi ${response.statusCode} cho '
            '${AppLog.url('${request.url}')}',
      );
      if (mounted) {
        setState(
          () => _pageLoadError = 'Trang web trả lỗi ${response.statusCode}',
        );
      }
    },
    // iOS kills a page that uses too much memory and leaves it
    // blank; load it again.
    onWebContentProcessDidTerminate: (c) {
      _processTerminated = true;
      AppLog.e('web', 'iOS đã tắt trang (thiếu bộ nhớ), tải lại');
      c.reload();
    },
    onProgressChanged: (_, p) => setState(() => _loading = p / 100),
    onUpdateVisitedHistory: (_, url, _) {
      if (url != null && url.toString() != 'about:blank') {
        _address.text = url.toString();
        _pageUrl = url.toString();
        // Sites that change page without loading (one-page apps).
        if (!widget.tab.restored || _restoreLoadSeen) {
          unawaited(BrowsingHistory.instance.add(_pageUrl, title: _titleNow));
        }
        _checkBookmark();
        widget.onPage(url: url.toString());
      }
      _refreshHistory();
    },
  );

  bool _landscape = false;

  // ---- translating the page itself (like a browser's translation) ----
  PageTranslator? _pageTr;
  bool _translating = false, _showOriginal = false;

  /// Only the parts the user drew a box around are translated; while
  /// [_pickingRegion] the page waits for that box.
  bool _regionOnly = false, _pickingRegion = false;

  /// Pages on which the user turned translation off in this tab.
  final _untranslated = <String>{};

  Future<Map<String, String>> _onTranslateRequest(Object? raw) async {
    if (raw is Map && raw['picked'] is num) {
      _onRegionPicked((raw['picked'] as num).toInt());
      return const {};
    }
    if (raw is! Map || !_translating) return const {};
    final texts = [
      for (final t in (raw['texts'] as List? ?? const [])) '$t',
    ].where((t) => t.isNotEmpty).toList();
    if (texts.isEmpty) return const {};
    final tr = _pageTr ??= PageTranslator();
    final out = await tr.translate(
      texts,
      page: '${raw['page'] ?? _pageUrl}',
      title: '${raw['title'] ?? ''}',
      htmlLang: '${raw['lang'] ?? ''}',
    );
    if (mounted) setState(() {});
    return out;
  }

  /// "Dịch một vùng…": the page dims and waits for a box or a tap.
  Future<void> _pickRegion() async {
    final web = _web;
    if (web == null || !_pageUrl.startsWith('http')) return;
    setState(() => _pickingRegion = true);
    try {
      await web.evaluateJavascript(
        source: '$kTranslateScript\nwindow.__vsubTr.pick();',
      );
    } catch (e) {
      AppLog.e('dịch trang', 'Không khoanh được vùng: $e');
      if (!mounted) return;
      setState(() => _pickingRegion = false);
      toast(context, 'Trang này không cho dịch');
    }
  }

  Future<void> _cancelPickRegion() async {
    setState(() => _pickingRegion = false);
    try {
      await _web?.evaluateJavascript(
        source: 'window.__vsubTr && window.__vsubTr.cancelPick();',
      );
    } catch (_) {}
  }

  void _onRegionPicked(int found) {
    if (!mounted || !_pickingRegion) return;
    setState(() {
      _pickingRegion = false;
      if (found == 0) return;
      if (!_translating) _regionOnly = true;
      _translating = true;
      _showOriginal = false;
      _pageTr ??= PageTranslator();
    });
    if (found == 0) toast(context, 'Vùng này không có chữ cần dịch');
  }

  Future<void> _startTranslating({bool quiet = false}) async {
    final web = _web;
    if (web == null || !_pageUrl.startsWith('http')) return;
    _untranslated.remove(PageTranslations.key(_pageUrl));
    _pageTr ??= PageTranslator();
    setState(() {
      _translating = true;
      _regionOnly = false;
      _pickingRegion = false;
      _showOriginal = false;
    });
    const known = <String, String>{};
    try {
      await web.evaluateJavascript(
        source:
            '$kTranslateScript\n'
            'window.__vsubTr.start(${jsonEncode(known)});',
      );
      AppLog.i(
        'dịch trang',
        'Dịch ${AppLog.url(_pageUrl)} (${known.length} câu đã có)',
      );
    } catch (e) {
      AppLog.e('dịch trang', 'Không chạy được trên trang: $e');
      if (mounted) {
        setState(() => _translating = false);
        toast(context, 'Trang này không cho dịch');
      }
      return;
    }
    if (!quiet && mounted) toast(context, 'Đang dịch trang sang tiếng Việt');
  }

  Future<void> _stopTranslating() async {
    final translator = _pageTr;
    setState(() {
      _pageTr = null;
      _translating = false;
      _pickingRegion = false;
      _showOriginal = false;
    });
    // One part of a page says nothing about the rest of it.
    if (!_regionOnly) _untranslated.add(PageTranslations.key(_pageUrl));
    _regionOnly = false;
    try {
      await _web?.evaluateJavascript(
        source: 'window.__vsubTr && window.__vsubTr.stop();',
      );
    } catch (_) {}
    await translator?.dispose();
  }

  Future<void> _toggleOriginal() async {
    setState(() => _showOriginal = !_showOriginal);
    try {
      await _web?.evaluateJavascript(
        source: 'window.__vsubTr && window.__vsubTr.show(${!_showOriginal});',
      );
    } catch (_) {}
  }

  Future<void> _choosePageTranslationSource() async {
    final before = appSettings.pageTranslateEngine;
    List<AiCredentialSlot> slots() {
      final chosen = appSettings.pageAiProvider;
      return chosen == null
          ? appSettings.translationSlots()
          : appSettings.credentialSlotsFor(chosen);
    }

    final beforeSlots = slots();
    await Navigator.push(
      context,
      MaterialPageRoute<void>(
        builder: (_) => const TranslationSettingsScreen(pageOnly: true),
      ),
    );
    if (!mounted || !_translating) return;
    if (before == appSettings.pageTranslateEngine &&
        listEquals(beforeSlots, slots())) {
      return;
    }
    final wholePage = !_regionOnly;
    await _stopTranslating();
    if (mounted && wholePage) await _startTranslating(quiet: true);
  }

  /// Continue translating while it is enabled in this open tab.
  Future<void> _translateIfWanted(String url) async {
    // Picked while the page was still loading: the rest stays as it is.
    if (_pickingRegion || _regionOnly) return;
    if (!url.startsWith('http')) return;
    if (_untranslated.contains(PageTranslations.key(url))) {
      if (_translating) setState(() => _translating = false);
      return;
    }
    final again = _translating;
    if (!again || !mounted || url != _pageUrl) return;
    await _startTranslating(quiet: true);
  }

  Widget _pickRegionBar() => Material(
    color: Theme.of(context).colorScheme.primaryContainer,
    borderRadius: BorderRadius.circular(20),
    child: Padding(
      padding: const EdgeInsets.fromLTRB(12, 0, 4, 0),
      child: Row(
        children: [
          const Icon(Icons.highlight_alt, size: 18),
          const SizedBox(width: 8),
          const Expanded(child: Text('Kéo để khoanh, hoặc chạm một đoạn')),
          TextButton(onPressed: _cancelPickRegion, child: const Text('Huỷ')),
        ],
      ),
    ),
  );

  Widget _translateBar() {
    final tr = _pageTr;
    final failed = tr?.failedTextsFor(_pageUrl) ?? const <String>[];
    final theme = Theme.of(context);
    return Material(
      color: theme.colorScheme.surfaceContainerHigh,
      borderRadius: BorderRadius.circular(20),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 0, 2, 0),
        child: Row(
          children: [
            const Icon(Icons.translate, size: 18),
            const SizedBox(width: 8),
            Expanded(
              child: tr == null
                  ? const SizedBox.shrink()
                  : ValueListenableBuilder(
                      valueListenable: tr.busy,
                      builder: (context, busy, _) => Text(
                        _showOriginal
                            ? 'Đang xem bản gốc'
                            : busy > 0
                            ? 'Đang dịch trang… $busy câu'
                            : tr.lastError.isNotEmpty
                            ? 'Dịch trang lỗi: ${tr.lastError}'
                            : _regionOnly
                            ? 'Đã dịch vùng đã chọn'
                            : 'Đã dịch trang sang tiếng Việt',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall,
                      ),
                    ),
            ),
            if (_regionOnly)
              IconButton(
                tooltip: 'Dịch thêm vùng khác',
                icon: const Icon(Icons.highlight_alt, size: 18),
                onPressed: _pickRegion,
              ),
            TextButton(
              onPressed: _toggleOriginal,
              child: Text(_showOriginal ? 'Bản dịch' : 'Bản gốc'),
            ),
            if (tr?.lastError.isNotEmpty ?? false)
              TextButton(
                onPressed: () async {
                  await tr!.retry();
                  await _web?.evaluateJavascript(
                    source: 'window.__vsubTr && window.__vsubTr.retry();',
                  );
                  if (mounted) setState(() {});
                },
                child: const Text('Thử lại'),
              ),
            if (failed.isNotEmpty)
              IconButton(
                tooltip: 'Xem ${failed.length} đoạn chưa dịch',
                icon: const Icon(Icons.error_outline, size: 18),
                onPressed: () => showDialog<void>(
                  context: context,
                  builder: (ctx) => AlertDialog(
                    title: Text('${failed.length} đoạn chưa dịch'),
                    content: SizedBox(
                      width: 500,
                      height: MediaQuery.sizeOf(ctx).height * 0.44,
                      child: ListView.separated(
                        itemCount: failed.length,
                        itemBuilder: (_, i) => Padding(
                          padding: const EdgeInsets.symmetric(vertical: 8),
                          child: SelectableText(failed[i]),
                        ),
                        separatorBuilder: (_, _) => const Divider(height: 1),
                      ),
                    ),
                    actions: [
                      TextButton(
                        onPressed: () => Navigator.pop(ctx),
                        child: const Text('Đóng'),
                      ),
                    ],
                  ),
                ),
              ),
            IconButton(
              tooltip: 'Tắt dịch trang',
              icon: const Icon(Icons.close, size: 18),
              onPressed: _stopTranslating,
            ),
          ],
        ),
      ),
    );
  }

  Widget _pageWorkBar() {
    final work = ActiveWork.onPage(_pageUrl);
    if (work == null || work.hidden) return const SizedBox.shrink();
    final s = work.session;
    return Material(
      color: Theme.of(context).colorScheme.surfaceContainerHigh,
      borderRadius: BorderRadius.circular(20),
      child: InkWell(
        borderRadius: BorderRadius.circular(20),
        onTap: () => showWorkSheet(context, s, title: work.title),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(6, 2, 12, 2),
          child: Row(
            children: [
              ActivityIcon(session: s, title: work.title),
              const SizedBox(width: 6),
              Expanded(
                child: ListenableBuilder(
                  listenable: s,
                  builder: (context, _) => Text(
                    'Đang làm phụ đề · ${s.stage}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// The CC control alone, for watching sideways.
  Widget _compactPanel() {
    final session = _session;
    final active = session != null || _fileCues != null;
    return Material(
      color: Colors.black.withValues(alpha: 0.45),
      borderRadius: BorderRadius.circular(24),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            IconButton(
              tooltip: 'Ẩn thanh video',
              color: Colors.white,
              icon: const Icon(Icons.expand_less),
              onPressed: () => setState(() => _panelHidden = true),
            ),
            if (session != null)
              ActivityIcon(session: session, title: widget.tab.label),
            IconButton(
              tooltip: 'Lùi 10 giây',
              color: Colors.white,
              icon: const Icon(Icons.replay_10, size: 20),
              onPressed: () => _send({'__vsub': 'skip', 'by': -10}),
            ),
            IconButton(
              tooltip: 'Tới 10 giây',
              color: Colors.white,
              icon: const Icon(Icons.forward_10, size: 20),
              onPressed: () => _send({'__vsub': 'skip', 'by': 10}),
            ),
            if (active)
              IconButton(
                tooltip: 'Kiểu phụ đề',
                color: Colors.white,
                icon: const Icon(Icons.text_fields, size: 20),
                onPressed: () => showSubtitleStyle(
                  context,
                  onShift: _fileCues == null ? null : _shiftFileCues,
                ),
              ),
            IconButton(
              tooltip: 'Phụ đề',
              color: active && !_hidden ? Colors.lightBlueAccent : Colors.white,
              icon: _startingSubtitles
                  ? const SizedBox.square(
                      dimension: 18,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: Colors.white,
                      ),
                    )
                  : Icon(
                      active && !_hidden
                          ? Icons.closed_caption
                          : Icons.closed_caption_outlined,
                    ),
              onPressed: _startingSubtitles
                  ? null
                  : active
                  ? _toggleVisible
                  : _startSubtitles,
            ),
          ],
        ),
      ),
    );
  }

  /// Opens what is on the clipboard. Shared text often wraps the link in
  /// other words ("Xem phim này https://…"), so the link is picked out.
  Future<void> _pasteAndGo() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text?.trim() ?? '';
    if (!mounted) return;
    if (text.isEmpty) {
      toast(context, 'Bộ nhớ tạm đang trống, hãy sao chép link trước');
      return;
    }
    final found = RegExp(r'https?://\S+').firstMatch(text)?.group(0);
    // A link at the end of a sentence carries its full stop or bracket.
    final link =
        found?.replaceFirst(RegExp(r'''[.,;:!?)\]'"]+$'''), '') ?? text;
    _address.text = link;
    _go(link);
  }

  /// Clears cache, cookies and site storage: the cure for pages stuck on
  /// a broken copy or an endless "checking your browser".
  /// What is set once, out of the everyday menu.
  Future<void> _showWebSettings() => showModalBottomSheet<void>(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    builder: (sheet) => ListenableBuilder(
      listenable: appSettings,
      builder: (context, _) => SafeArea(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              SwitchListTile(
                value: appSettings.adBlock,
                onChanged: (_) => _toggleAdBlock(),
                title: const Text('Chặn quảng cáo'),
              ),
              SwitchListTile(
                value: appSettings.blockRedirects,
                onChanged: (_) => _toggleBlockRedirects(),
                title: const Text('Chặn tự chuyển trang'),
              ),
              SwitchListTile(
                value: appSettings.backgroundLinks,
                onChanged: appSettings.setBackgroundLinks,
                title: const Text('Mở cửa sổ mới ở tab chạy nền'),
                subtitle: const Text('Tắt: mở ngay trong tab hiện tại'),
              ),
              SwitchListTile(
                value: appSettings.bottomNotifications,
                onChanged: (_) => toggleBottomNotifications(this.context),
                title: const Text('Thông báo nổi ở dưới'),
              ),
              ListTile(
                leading: const Icon(Icons.cleaning_services_outlined),
                title: const Text('Xoá dữ liệu web…'),
                onTap: () {
                  Navigator.pop(sheet);
                  _clearWebData();
                },
              ),
            ],
          ),
        ),
      ),
    ),
  );

  Future<void> _clearWebData() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Xoá dữ liệu web?'),
        content: const Text(
          'Xoá bộ nhớ đệm (cache), cookie và dữ liệu các trang. Dùng khi '
          'trang bị lỗi hoặc cứ đòi kiểm tra trình duyệt mãi. Các trang đang '
          'đăng nhập sẽ phải đăng nhập lại.\n\n'
          'Phụ đề, thư viện video và chỗ xem dở không bị xoá.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Huỷ'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Xoá'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    final failed = <String>[];
    Future<void> step(String name, Future<void> Function() body) async {
      try {
        await body();
      } catch (e) {
        failed.add(name);
        AppLog.e('web', 'Xoá $name lỗi: $e');
      }
    }

    await step('cache', () => InAppWebViewController.clearAllCache());
    await step('cookie', () => CookieManager.instance().deleteAllCookies());
    await step(
      'dữ liệu trang',
      () => Platform.isIOS
          ? WebStorageManager.instance().removeDataModifiedSince(
              dataTypes: WebsiteDataType.ALL.toSet(),
              date: DateTime.fromMillisecondsSinceEpoch(0),
            )
          : WebStorageManager.instance().deleteAllData(),
    );
    AppLog.i('web', 'Đã xoá dữ liệu web');
    if (!mounted) return;
    toast(
      context,
      failed.isEmpty
          ? 'Đã xoá dữ liệu web'
          : 'Đã xoá, trừ: ${failed.join(', ')}',
    );
    await _web?.reload();
  }

  Widget _homeButton() {
    return Tooltip(
      message: 'Trang chủ (giữ để xem lịch sử)',
      triggerMode: TooltipTriggerMode.manual,
      child: InkWell(
        borderRadius: BorderRadius.circular(24),
        onLongPress: _showHistory,
        onTap: () => _go(kHomePage),
        child: const SizedBox(
          width: 40,
          height: 48,
          child: Icon(Icons.home_outlined, size: 22),
        ),
      ),
    );
  }

  Widget _addressBar() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 4, 4, 4),
      child: Row(
        children: [
          _homeButton(),
          Expanded(
            child: TextField(
              controller: _address,
              focusNode: _addressFocus,
              keyboardType: TextInputType.url,
              autocorrect: false,
              textInputAction: TextInputAction.go,
              decoration: InputDecoration(
                hintText: 'Nhập địa chỉ web hoặc từ khoá',
                isDense: true,
                filled: true,
                contentPadding: const EdgeInsets.fromLTRB(14, 10, 0, 10),
                suffixIcon: ListenableBuilder(
                  listenable: _address,
                  builder: (context, _) => Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (_address.text.isNotEmpty)
                        IconButton(
                          tooltip: 'Xoá',
                          visualDensity: VisualDensity.compact,
                          icon: const Icon(Icons.cancel, size: 18),
                          onPressed: () {
                            _address.clear();
                            _addressFocus.requestFocus();
                          },
                        ),
                      IconButton(
                        tooltip: 'Dán link và mở',
                        visualDensity: VisualDensity.compact,
                        icon: const Icon(Icons.content_paste_go, size: 20),
                        onPressed: _pasteAndGo,
                      ),
                    ],
                  ),
                ),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(22),
                  borderSide: BorderSide.none,
                ),
              ),
              onSubmitted: _go,
            ),
          ),
          IconButton(
            tooltip: _bookmarked ? 'Bỏ lưu trang' : 'Lưu trang',
            visualDensity: VisualDensity.compact,
            icon: Icon(
              _bookmarked ? Icons.star : Icons.star_border,
              size: 22,
              color: _bookmarked ? Colors.amber : null,
            ),
            onPressed: _toggleBookmark,
          ),
          IconButton(
            tooltip: 'Các tab đang mở',
            visualDensity: VisualDensity.compact,
            icon: Container(
              width: 25,
              height: 25,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                border: Border.all(
                  color: Theme.of(context).colorScheme.onSurface,
                  width: 1.5,
                ),
                borderRadius: BorderRadius.circular(5),
              ),
              child: Text(
                '${widget.tabCount}',
                style: const TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            onPressed: widget.onTabs,
          ),
          PopupMenuButton<String>(
            requestFocus: false,
            tooltip: 'Thêm',
            icon: Icon(
              Icons.more_vert,
              size: 20,
              // A reminder when ad blocking or redirect blocking is off.
              color: (appSettings.adBlock && appSettings.blockRedirects)
                  ? null
                  : Colors.orange,
            ),
            onSelected: (v) => switch (v) {
              'capturePicture' =>
                _bookmarked
                    ? editStoredPicture(
                        context,
                        _pageUrl,
                        capture: _captureRegion,
                      )
                    : _captureThumbnail(),
              'settings' => _showWebSettings(),
              'newtab' => widget.onNewTab(),
              'duplicate' => widget.onNewTab(url: _pageUrl),
              'history' => _showHistory(),
              'reload' => _web?.reload(),
              'panel' => setState(() => _panelHidden = !_panelHidden),
              'translatePage' =>
                _translating && !_regionOnly
                    ? _stopTranslating()
                    : _startTranslating(),
              'translateRegion' => _pickRegion(),
              'translateSource' => _choosePageTranslationSource(),
              _ => null,
            },
            itemBuilder: (_) => [
              const PopupMenuItem(
                value: 'newtab',
                child: ListTile(
                  leading: Icon(Icons.add),
                  title: Text('Tab mới'),
                ),
              ),
              const PopupMenuItem(
                value: 'duplicate',
                child: ListTile(
                  leading: Icon(Icons.open_in_new),
                  title: Text('Mở trang này trong tab mới'),
                ),
              ),
              if (_pageUrl.startsWith('http'))
                const PopupMenuItem(
                  value: 'capturePicture',
                  child: ListTile(
                    leading: Icon(Icons.crop),
                    title: Text('Ảnh đại diện của trang…'),
                  ),
                ),
              const PopupMenuItem(
                value: 'history',
                child: ListTile(
                  leading: Icon(Icons.history),
                  title: Text('Lịch sử tab…'),
                ),
              ),
              const PopupMenuItem(
                value: 'reload',
                child: ListTile(
                  leading: Icon(Icons.refresh),
                  title: Text('Tải lại'),
                ),
              ),
              PopupMenuItem(
                value: 'panel',
                child: ListTile(
                  leading: Icon(
                    _panelHidden ? Icons.visibility : Icons.visibility_off,
                  ),
                  title: Text(
                    _panelHidden ? 'Hiện thanh video' : 'Ẩn thanh video',
                  ),
                ),
              ),
              PopupMenuItem(
                value: 'translatePage',
                child: ListTile(
                  leading: Icon(
                    _translating && !_regionOnly
                        ? Icons.translate
                        : Icons.g_translate,
                  ),
                  title: Text(
                    _translating && !_regionOnly
                        ? 'Tắt dịch trang'
                        : 'Dịch cả trang',
                  ),
                ),
              ),
              if (_pageUrl.startsWith('http') && (!_translating || _regionOnly))
                PopupMenuItem(
                  value: 'translateRegion',
                  child: ListTile(
                    leading: const Icon(Icons.highlight_alt),
                    title: Text(
                      _regionOnly ? 'Dịch thêm vùng khác…' : 'Dịch một vùng…',
                    ),
                  ),
                ),
              const PopupMenuItem(
                value: 'translateSource',
                child: ListTile(
                  leading: Icon(Icons.language),
                  title: Text('Nguồn dịch trang…'),
                ),
              ),
              const PopupMenuItem(
                value: 'settings',
                child: ListTile(
                  leading: Icon(Icons.tune),
                  title: Text('Cài đặt duyệt web…'),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  /// How much of the video has subtitles, and what the translator does.
  List<Widget> _progress(SubtitleSession session, WebVideo video) {
    final theme = Theme.of(context);
    final whole = session.hasWholeVideo;
    final style = theme.textTheme.labelSmall;
    return [
      const SizedBox(height: 4),
      Text(
        '${subtitleProgressLabel(covered: session.covered, duration: video.duration, whole: whole)}'
        ' · ${session.cues.length} dòng',
        style: style?.copyWith(
          color: whole ? Colors.green : theme.colorScheme.primary,
          fontWeight: FontWeight.w600,
        ),
      ),
      if (video.duration > 0) ...[
        const SizedBox(height: 2),
        CoverageBar(
          covered: session.covered,
          duration: video.duration,
          position: video.time,
          done: whole,
          height: 5,
        ),
      ],
    ];
  }

  Widget _videoPanel() {
    final video = _video!;
    final session = _session;
    final theme = Theme.of(context);
    final fileCues = _fileCues;
    final active = session != null || fileCues != null;
    String status;
    if (fileCues != null) {
      final offset = _fileOffset == 0
          ? ''
          : ' · lệch ${_fileOffset > 0 ? '+' : ''}'
                '${_fileOffset.toStringAsFixed(1)} giây';
      status = _fileImported
          ? 'Phụ đề từ file · '
                '${kSubtitleLanguages[_fileLanguage] ?? _fileLanguage}'
                ' · ${fileCues.length} dòng$offset'
          : 'Phụ đề đã làm trước · ${fileCues.length} dòng$offset';
    } else if (!video.playable && session == null) {
      status =
          'Trang này giấu luồng video. Bấm CC để dùng âm thanh đã lưu '
          'hoặc nhập phụ đề ở nút ⋮';
    } else if (session == null) {
      status = 'Đã thấy video · ${kLanguages[appSettings.language]} → Việt';
    } else if (_otherVideo) {
      status = 'Trang đang phát video khác (quảng cáo?), phụ đề tạm dừng';
    } else if (session.error != null || session.finished || session.paused) {
      status = session.status;
    } else {
      final lead = session.leadOver(video.time);
      status = lead < 2
          ? '${session.status} (đang đuổi theo video)'
          : 'Phụ đề sẵn trước ${lead.round()} giây';
    }
    // Compact buttons, so the row fits narrower iPhones too.
    return Theme(
      data: theme.copyWith(visualDensity: VisualDensity.compact),
      child: Material(
        color: theme.colorScheme.surfaceContainerHigh.withValues(alpha: 0.96),
        borderRadius: BorderRadius.circular(14),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 6, 4, 6),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  if (session != null) ...[
                    ActivityIcon(session: session, title: widget.tab.label),
                    const SizedBox(width: 8),
                  ],
                  Expanded(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          status,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodySmall,
                        ),
                        if (session != null)
                          InkWell(
                            onTap: () => showWorkSheet(
                              context,
                              session,
                              title: widget.tab.label,
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: _progress(session, video),
                            ),
                          ),
                      ],
                    ),
                  ),
                  IconButton(
                    tooltip: 'Ẩn thanh video',
                    icon: const Icon(Icons.expand_more),
                    onPressed: () => setState(() => _panelHidden = true),
                  ),
                ],
              ),
              if (_fileImported && _fileStoreId != null)
                SubtitleTaskProgress(videoId: _fileStoreId!),
              Wrap(
                alignment: WrapAlignment.end,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  if (session?.awaitingApproval == true)
                    Padding(
                      padding: const EdgeInsets.only(right: 6),
                      child: FilledButton.tonalIcon(
                        onPressed: () => showContextApproval(
                          context,
                          session!,
                          title: widget.tab.label,
                        ),
                        icon: const Icon(Icons.rate_review_outlined, size: 18),
                        label: const Text('Duyệt để dịch'),
                      ),
                    ),
                  if (session != null) SessionRetryButton(session: session),
                  if (session?.canFetchMissingAudio == true && video.playable)
                    TextButton(
                      onPressed: () => _fetchMissingAudio(session!),
                      child: const Text('Tải phần còn thiếu'),
                    ),
                  IconButton(
                    tooltip: 'Lùi 10 giây',
                    icon: const Icon(Icons.replay_10, size: 22),
                    onPressed: () => _send({'__vsub': 'skip', 'by': -10}),
                  ),
                  IconButton(
                    tooltip: 'Tới 10 giây',
                    icon: const Icon(Icons.forward_10, size: 22),
                    onPressed: () => _send({'__vsub': 'skip', 'by': 10}),
                  ),
                  PopupMenuButton<double>(
                    tooltip: 'Tốc độ',
                    initialValue: _speed,
                    onSelected: _setSpeed,
                    itemBuilder: (_) => [
                      for (final s in kSpeeds)
                        PopupMenuItem(value: s, child: Text(speedLabel(s))),
                    ],
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      child: Text(
                        speedLabel(_speed),
                        style: const TextStyle(fontWeight: FontWeight.w600),
                      ),
                    ),
                  ),
                  PopupMenuButton<String>(
                    requestFocus: false,
                    tooltip: 'Thêm',
                    icon: const Icon(Icons.more_vert, size: 20),
                    onSelected: (v) => switch (v) {
                      'audio' => Navigator.push(
                        context,
                        MaterialPageRoute(
                          builder: (_) => RetainedAudioScreen(
                            videoId:
                                _session?.videoId ??
                                _fileStoreId ??
                                SubtitleStore.idForVideo(_pageUrl, video.src),
                          ),
                        ),
                      ),
                      'picture' => editStoredPicture(
                        context,
                        Bookmarks.subtitlePictureKey(
                          _session?.videoId ??
                              _fileStoreId ??
                              SubtitleStore.idForVideo(_pageUrl, video.src),
                        ),
                        fallbackKey: _pageUrl,
                        capture: _captureRegion,
                      ),
                      'language' => _changeLanguage(),
                      'revise' => _revise(),
                      'chooseVideo' => _chooseVideo(),
                      'import' => _importForPage(),
                      'library' => _useFromLibrary(),
                      'player' => _openInPlayer(),
                      'remove' => _stopSubtitles(),
                      'details' when session != null => showWorkSheet(
                        context,
                        session,
                      ),
                      'whole' => appSettings.setSubWhole(!appSettings.subWhole),
                      _ => null,
                    },
                    itemBuilder: (_) => [
                      if (active)
                        const PopupMenuItem(
                          value: 'picture',
                          child: Text('Đổi ảnh phụ đề…'),
                        ),
                      // While being made, all of these are in one sheet.
                      if (session != null)
                        const PopupMenuItem(
                          value: 'details',
                          child: Text('Tiến trình, tóm tắt, câu thoại…'),
                        )
                      else
                        const PopupMenuItem(
                          value: 'audio',
                          child: Text('Âm thanh lưu riêng…'),
                        ),
                      if (fileCues != null)
                        const PopupMenuItem(
                          value: 'language',
                          child: Text('Ngôn ngữ của video…'),
                        ),
                      if (fileCues != null)
                        const PopupMenuItem(
                          value: 'revise',
                          child: Text('Yêu cầu dịch lại…'),
                        ),
                      const PopupMenuItem(
                        value: 'chooseVideo',
                        child: Text('Chọn video để gắn phụ đề…'),
                      ),
                      const PopupMenuItem(
                        value: 'import',
                        child: Text('Nhập phụ đề từ file…'),
                      ),
                      const PopupMenuItem(
                        value: 'library',
                        child: Text('Dùng phụ đề từ kho…'),
                      ),
                      if (video.playable && fileCues == null)
                        CheckedPopupMenuItem(
                          value: 'whole',
                          checked: appSettings.subWhole,
                          child: const Text(
                            'Làm hết cả phim (tắt: chỉ trước chỗ xem)',
                          ),
                        ),
                      if (video.playable)
                        const PopupMenuItem(
                          value: 'player',
                          child: Text('Phát trong app (toàn màn hình)'),
                        ),
                      if (active)
                        PopupMenuItem(
                          value: 'remove',
                          child: Text(
                            session == null
                                ? 'Bỏ phụ đề khỏi trang'
                                : 'Dừng dịch và bỏ phụ đề khỏi trang',
                          ),
                        ),
                    ],
                  ),
                  if (active)
                    IconButton(
                      tooltip: 'Kiểu phụ đề',
                      icon: const Icon(Icons.text_fields, size: 20),
                      onPressed: () => showSubtitleStyle(
                        context,
                        onShift: _fileCues == null ? null : _shiftFileCues,
                      ),
                    ),
                  // Making subtitles: stop (keeping the lines) or carry on.
                  if (session != null)
                    IconButton(
                      tooltip: 'Dừng làm phụ đề (giữ các dòng đã có)',
                      icon: const Icon(Icons.pause_circle_outline, size: 24),
                      onPressed: _stopMaking,
                    )
                  else if (_canCarryOn && fileCues != null)
                    IconButton(
                      tooltip: 'Làm tiếp phần còn thiếu',
                      color: Colors.green,
                      icon: const Icon(Icons.play_circle, size: 26),
                      onPressed: _startingSubtitles ? null : _startSubtitles,
                    ),
                  IconButton.filledTonal(
                    tooltip: active
                        ? (_hidden ? 'Hiện phụ đề' : 'Ẩn phụ đề')
                        : 'Làm phụ đề',
                    isSelected: active && !_hidden,
                    icon: _startingSubtitles
                        ? const SizedBox.square(
                            dimension: 18,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.closed_caption_outlined),
                    selectedIcon: const Icon(Icons.closed_caption),
                    onPressed: _startingSubtitles
                        ? null
                        : active
                        ? _toggleVisible
                        : _startSubtitles,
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

class _CapturedVideoFrame {
  const _CapturedVideoFrame({
    required this.bytes,
    required this.vw,
    required this.vh,
    required this.normRect,
  });

  final Uint8List bytes;
  final double vw;
  final double vh;
  final Rect normRect;
}
