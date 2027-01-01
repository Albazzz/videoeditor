import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import '../widgets/common.dart';

import 'ad_block.dart';
import 'app_log.dart';
import 'app_settings.dart';
import 'web_navigation.dart';
import 'web_video.dart';

/// Matches Phone BrowserScreen User-Agent so sites serve the same mobile
/// player and layout on Windows PC instead of heavy desktop overlay wrappers.
const String kPhoneSafariUserAgent =
    'Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) '
    'AppleWebKit/605.1.15 (KHTML, like Gecko) '
    'Version/18.0 Mobile/15E148 Safari/604.1';

/// A film's address found again by opening its page.
class FreshVideo {
  const FreshVideo(this.src, this.headers, this.duration);
  final String src;
  final Map<String, String> headers;
  final double duration;
}

String _clockLabel(double seconds) {
  if (seconds <= 0 || !seconds.isFinite) return '';
  final t = seconds.round();
  String two(int v) => v.toString().padLeft(2, '0');
  return t >= 3600
      ? '${t ~/ 3600}:${two(t ~/ 60 % 60)}:${two(t % 60)}'
      : '${t ~/ 60}:${two(t % 60)}';
}

String _describeVideo(WebVideo v) {
  final uri = Uri.tryParse(v.src);
  final host = uri?.host ?? '';
  final lower = v.src.toLowerCase();
  final kind = lower.contains('.m3u8') || lower.contains('m3u8')
      ? 'HLS'
      : lower.contains('.mp4')
      ? 'MP4'
      : 'Stream';
  final dur = _clockLabel(v.duration);
  return [if (host.isNotEmpty) host, kind, if (dur.isNotEmpty) dur].join(' · ');
}

Future<FreshVideo?> openFilmWindow(
  BuildContext context,
  String page,
  double duration,
) {
  return Navigator.of(context, rootNavigator: true).push<FreshVideo>(
    MaterialPageRoute(
      fullscreenDialog: true,
      builder: (_) => _FilmWindowScreen(page: page, duration: duration),
    ),
  );
}

const String _kDesktopHlsHelperScript = r'''
(function () {
  if (window.__vsubDesktopHls) return;
  window.__vsubDesktopHls = true;
  var m3u8s = [];
  function record(u) {
    if (!u) return;
    try {
      var x = new URL(u, location.href).href;
      if (!/^https?:$/i.test(new URL(x).protocol)) return;
      if (!/\.m3u8(\?|#|$)/i.test(x)) return;
      if (m3u8s.indexOf(x) < 0) m3u8s.push(x);
    } catch (e) {}
  }
  function scanPerf() {
    try {
      var list = performance.getEntriesByType('resource');
      for (var i = 0; i < list.length; i++) record(list[i].name);
    } catch (e) {}
  }
  function bestM3u8() {
    scanPerf();
    if (!m3u8s.length) return '';
    for (var i = 0; i < m3u8s.length; i++) {
      if (/\/(?:master|playlist|index)[^\/]*\.m3u8/i.test(m3u8s[i])) {
        return m3u8s[i];
      }
    }
    return m3u8s[0];
  }
  var realOpen = XMLHttpRequest.prototype.open;
  XMLHttpRequest.prototype.open = function (m, u) {
    record(u);
    return realOpen.apply(this, arguments);
  };
  if (window.fetch) {
    var realFetch = window.fetch;
    window.fetch = function (r) {
      record(typeof r === 'string' ? r : r && r.url);
      return realFetch.apply(this, arguments);
    };
  }
  setInterval(function () {
    if (!window.flutter_inappwebview ||
        typeof window.flutter_inappwebview.callHandler !== 'function') {
      return;
    }
    var videos = document.querySelectorAll('video');
    if (!videos.length) return;
    var best = bestM3u8();
    if (!best) return;
    try {
      window.flutter_inappwebview.callHandler('vsubHls', {
        page: location.href,
        m3u8: best
      });
    } catch (e) {}
  }, 400);
})();
''';

class _FilmWindowScreen extends StatefulWidget {
  const _FilmWindowScreen({required this.page, required this.duration});

  final String page;
  final double duration;

  @override
  State<_FilmWindowScreen> createState() => _FilmWindowScreenState();
}

class _FilmWindowScreenState extends State<_FilmWindowScreen> {
  InAppWebViewController? _web;
  var _webViewKey = UniqueKey();
  late Widget _webView = KeyedSubtree(key: _webViewKey, child: _buildWebView());

  late String _pageUrl = widget.page;
  String _lastHttpUrl = '';
  double _loading = 0;
  bool _canGoBack = false;
  bool _canGoForward = false;
  bool _mobileUserAgent = true;
  bool _closing = false;
  final _seen = <String, (WebVideo, DateTime)>{};
  final _frameM3u8 = <String, String>{};
  final _networkStreams = <String>[];
  final _networkStreamHeaders = <String, Map<String, String>>{};
  final _loggedAdHosts = <String>{};
  final _loggedVideoUrls = <String>{};
  var _allowHistoryUntil = DateTime(0);
  WebVideo? _video;
  String _selectedVideoKey = '';
  String? _capturedSummary;

  String? _blockedNoticeUrl;
  bool _blockedSameTab = false;
  DateTime _lastBlockNotice = DateTime(0);
  Timer? _blockedNoticeTimer;

  final _allowedRedirectSites = <String>{};
  final _blockedPopups = <String, DateTime>{};
  var _blockedBlankUntil = DateTime(0);

  String? _trustedUrl;
  var _trustedUrlUntil = DateTime(0);
  bool _redirectChainActive = false;
  var _redirectChainUntil = DateTime(0);
  String _tapSite = '';
  var _tapAt = DateTime(0);

  @override
  void initState() {
    super.initState();
    if (widget.page.startsWith('http')) {
      _lastHttpUrl = widget.page;
      _armExactLoad(widget.page, followRedirects: true);
    }
  }

  @override
  void dispose() {
    _blockedNoticeTimer?.cancel();
    super.dispose();
  }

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

  void _markBlockedPopup(Uri? target) {
    final now = DateTime.now();
    final url = '${target ?? ''}';
    if (url.isEmpty || url == 'about:blank') {
      _blockedBlankUntil = now.add(const Duration(seconds: 3));
      return;
    }
    _blockedPopups[url] = now.add(const Duration(seconds: 3));
  }

  bool _isRecentlyBlockedPopup(String url) {
    final now = DateTime.now();
    _blockedPopups.removeWhere((_, until) => !now.isBefore(until));
    if ((url.isEmpty || url == 'about:blank') &&
        now.isBefore(_blockedBlankUntil)) {
      return true;
    }
    final until = _blockedPopups[url];
    return until != null && now.isBefore(until);
  }

  void _onBlocked(String url, {bool sameTab = false}) {
    if (!mounted) return;
    if (url.isNotEmpty) {
      AppLog.i(
        'pc-web',
        '${sameTab ? 'Chặn chuyển trang' : 'Chặn cửa sổ mới'} ${AppLog.url(url)}',
      );
    }
    final now = DateTime.now();
    if (now.difference(_lastBlockNotice) < const Duration(seconds: 1)) return;
    _lastBlockNotice = now;
    _blockedNoticeTimer?.cancel();
    setState(() {
      _blockedNoticeUrl = url;
      _blockedSameTab = sameTab;
    });
    _blockedNoticeTimer = Timer(const Duration(seconds: 4), () {
      if (!mounted) return;
      setState(() => _blockedNoticeUrl = null);
    });
  }

  void _openBlockedUrl() {
    final url = _blockedNoticeUrl;
    if (url == null) return;
    final target = Uri.tryParse(url);
    if (target == null || !{'https', 'http'}.contains(target.scheme)) return;
    _blockedNoticeTimer?.cancel();
    setState(() => _blockedNoticeUrl = null);
    _blockedPopups.remove(url);
    _allowedRedirectSites.add(siteOf(target.host));
    _armExactLoad(url, followRedirects: true);
    _web?.loadUrl(urlRequest: URLRequest(url: WebUri(url)));
  }

  Future<void> _updateNavState() async {
    final c = _web;
    if (c == null || !mounted) return;
    try {
      final back = await c.canGoBack();
      final forward = await c.canGoForward();
      if (!mounted) return;
      if (back != _canGoBack || forward != _canGoForward) {
        setState(() {
          _canGoBack = back;
          _canGoForward = forward;
        });
      }
    } catch (_) {
      /* WebView may be closing. */
    }
  }

  void _toggleUserAgent() {
    _mobileUserAgent = !_mobileUserAgent;
    final reloadUrl = _pageUrl.startsWith('http')
        ? _pageUrl
        : (_lastHttpUrl.isNotEmpty ? _lastHttpUrl : widget.page);
    _armExactLoad(reloadUrl, followRedirects: true);
    _seen.clear();
    _frameM3u8.clear();
    _networkStreams.clear();
    _networkStreamHeaders.clear();
    _selectedVideoKey = '';
    setState(() {
      _video = null;
      _web = null;
      _webViewKey = UniqueKey();
      _webView = KeyedSubtree(
        key: _webViewKey,
        child: _buildWebView(reloadUrl),
      );
      _blockedNoticeUrl = null;
    });
  }

  void _toggleProtection() {
    final enable = !(appSettings.adBlock && appSettings.blockRedirects);
    appSettings.setAdBlock(enable);
    appSettings.setBlockRedirects(enable);
    if (!mounted) return;
    final reloadUrl = _pageUrl.startsWith('http')
        ? _pageUrl
        : (_lastHttpUrl.isNotEmpty ? _lastHttpUrl : widget.page);
    _armExactLoad(reloadUrl, followRedirects: true);
    _seen.clear();
    _frameM3u8.clear();
    _networkStreams.clear();
    _networkStreamHeaders.clear();
    _selectedVideoKey = '';
    setState(() {
      _video = null;
      _web = null;
      _webViewKey = UniqueKey();
      _webView = KeyedSubtree(
        key: _webViewKey,
        child: _buildWebView(reloadUrl),
      );
      _blockedNoticeUrl = null;
    });
  }

  Future<void> _acceptVideo(WebVideo v) async {
    if (_closing || !v.playable) return;
    _closing = true;
    setState(() {
      _video = v;
      _capturedSummary = _describeVideo(v);
    });
    var cookies = '';
    try {
      final list = await CookieManager.instance().getCookies(
        url: WebUri(v.src),
      );
      cookies = list.map((c) => '${c.name}=${c.value}').join('; ');
    } catch (_) {
      /* Sites without cookies can still play. */
    }
    final headers = <String, String>{...v.headers(cookies)};
    final captured = _networkStreamHeaders[v.src];
    if (captured != null) {
      for (final entry in captured.entries) {
        final k = entry.key.toLowerCase();
        if (k == 'referer' && entry.value.isNotEmpty) {
          headers.putIfAbsent('Referer', () => entry.value);
          final refOrigin = Uri.tryParse(entry.value);
          if (refOrigin != null && refOrigin.scheme.startsWith('http')) {
            headers.putIfAbsent('Origin', () => refOrigin.origin);
          }
        } else if (k == 'origin' && entry.value.isNotEmpty) {
          headers.putIfAbsent('Origin', () => entry.value);
        } else if (k == 'user-agent' && entry.value.isNotEmpty) {
          headers.putIfAbsent('User-Agent', () => entry.value);
        }
      }
    }
    await Future<void>.delayed(const Duration(milliseconds: 550));
    if (mounted) {
      Navigator.pop(context, FreshVideo(v.src, headers, v.duration));
    }
  }

  static bool _isBlockedAdRequest(Uri target) {
    final host = target.host.toLowerCase();
    if (host.isEmpty) return false;
    if (isAdHost(host)) return true;
    final path = target.path.toLowerCase();
    if (path.startsWith('/api/v1/direct/') ||
        path.contains('/widgets/v4/universal') ||
        path.contains('/popunder') ||
        path.endsWith('/vast.xml') ||
        path.contains('/vast/')) {
      return true;
    }
    return false;
  }

  static bool _looksLikeVideoStream(Uri target) {
    final scheme = target.scheme.toLowerCase();
    if (scheme != 'http' && scheme != 'https') return false;
    final host = target.host.toLowerCase();
    if (host.isEmpty || _isBlockedAdRequest(target)) return false;
    final path = target.path.toLowerCase();
    final lower = target.toString().toLowerCase();
    const skipExt = <String>[
      '.ts',
      '.m4s',
      '.aac',
      '.mp3',
      '.key',
      '.vtt',
      '.srt',
      '.png',
      '.jpg',
      '.jpeg',
      '.webp',
      '.gif',
      '.svg',
      '.ico',
      '.css',
      '.js',
      '.woff',
      '.woff2',
    ];
    for (final ext in skipExt) {
      if (path.endsWith(ext)) return false;
    }
    if ((path.contains('/thumbs/') && path.contains('preview')) ||
        RegExp(r'/(?:images|static/media)/mobile-[^/]+\.mp4$').hasMatch(path) ||
        path.contains('/preview/') ||
        path.contains('/teaser/')) {
      return false;
    }
    if (path.endsWith('.m3u8') ||
        path.endsWith('/master.txt') ||
        path.endsWith('/playlist.txt') ||
        lower.contains('.m3u8?') ||
        lower.contains('.m3u8#')) {
      return true;
    }
    if (path.endsWith('.mp4') ||
        lower.contains('.mp4?') ||
        path.contains('/get_video') ||
        path.contains('/pass_md5/') ||
        path.contains('/videoplayback') ||
        lower.contains('mime=video')) {
      return true;
    }
    return false;
  }

  String? _bestNetworkStream() {
    if (_networkStreams.isEmpty) return null;
    final m3u8s = [
      for (final u in _networkStreams)
        if (!u.toLowerCase().contains('.mp4')) u,
    ];
    if (m3u8s.isNotEmpty) {
      for (final u in m3u8s) {
        final lower = u.toLowerCase();
        if (lower.contains('master') ||
            lower.contains('playlist') ||
            lower.contains('index')) {
          return u;
        }
      }
      return m3u8s.first;
    }
    return _networkStreams.last;
  }

  void _recordNetworkStream(Uri target, Map<String, String>? headers) {
    if (_closing || !_looksLikeVideoStream(target)) return;
    final url = target.toString();
    if (!_networkStreams.contains(url)) {
      _networkStreams.add(url);
      AppLog.i('pc-web', 'Bắt được luồng: ${AppLog.url(url)}');
      if (headers != null && headers.isNotEmpty) {
        _networkStreamHeaders[url] = Map<String, String>.from(headers);
      }
      unawaited(
        Future<void>.microtask(() {
          if (!mounted || _closing) return;
          _upgradeFromSniffedStreams();
        }),
      );
    } else if (headers != null &&
        headers.isNotEmpty &&
        !_networkStreamHeaders.containsKey(url)) {
      _networkStreamHeaders[url] = Map<String, String>.from(headers);
    }
  }

  WebVideo _withSrc(WebVideo raw, String src) => WebVideo(
    src: src,
    time: raw.time,
    paused: raw.paused,
    duration: raw.duration,
    page: raw.page,
    userAgent: raw.userAgent,
    cueCount: raw.cueCount,
    area: raw.area,
    muted: raw.muted,
    elementId: raw.elementId,
    description: raw.description,
    gen: raw.gen,
  );

  WebVideo _resolveReport(WebVideo raw) {
    if (raw.playable) return raw;
    final m3u8 =
        _frameM3u8[raw.page] ??
        (_frameM3u8.length == 1 ? _frameM3u8.values.first : null) ??
        _bestNetworkStream();
    if (m3u8 == null || m3u8.isEmpty) return raw;
    return _withSrc(raw, m3u8);
  }

  void _upgradeFromSniffedStreams() {
    if (_closing || !mounted) return;
    var updatedAny = false;
    final upgraded = <String, (WebVideo, DateTime)>{};
    for (final entry in _seen.entries) {
      final v = _resolveReport(entry.value.$1);
      if (v.src != entry.value.$1.src) updatedAny = true;
      upgraded[v.reportKey] = (v, entry.value.$2);
    }
    if (updatedAny) {
      _seen
        ..clear()
        ..addAll(upgraded);
      final next = WebVideo.main(
        _seen.values.map((e) => e.$1),
        keep: _selectedVideoKey,
        prefer: _video?.reportKey ?? '',
      );
      if (next != null) {
        setState(() => _video = next);
      }
      return;
    }
    if (_video == null) {
      final best = _bestNetworkStream();
      if (best != null) {
        final ref =
            _networkStreamHeaders[best]?['Referer'] ??
            _networkStreamHeaders[best]?['referer'] ??
            _pageUrl;
        final ua =
            _networkStreamHeaders[best]?['User-Agent'] ??
            _networkStreamHeaders[best]?['user-agent'] ??
            WebVideo.lastUserAgent;
        setState(
          () => _video = WebVideo(
            src: best,
            time: 0,
            paused: false,
            duration: widget.duration,
            page: ref,
            userAgent: ua,
          ),
        );
      }
    }
  }

  void _onHlsReport(Object? raw) {
    if (raw is! Map || _closing || !mounted) return;
    final page = '${raw['page'] ?? ''}';
    final m3u8 = '${raw['m3u8'] ?? ''}';
    if (page.isEmpty || !m3u8.startsWith('http')) return;
    if (_frameM3u8[page] == m3u8) return;
    _frameM3u8[page] = m3u8;
    _upgradeFromSniffedStreams();
  }

  Future<void> _onVideoReport(Object? raw) async {
    final parsed = WebVideo.fromMessage(raw);
    if (_closing || parsed == null || !mounted) return;
    final report = _resolveReport(parsed);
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
    final prev = _video;
    final uiChanged =
        prev == null ||
        prev.reportKey != video.reportKey ||
        prev.src != video.src ||
        prev.paused != video.paused ||
        (prev.duration - video.duration).abs() >= 2;
    _video = video;
    if (_loggedVideoUrls.add(video.src)) {
      AppLog.i(
        'pc-web',
        'Thấy video ${AppLog.url(video.src)} '
            '(${video.playable ? 'lấy được luồng' : 'luồng ẩn'}, '
            'dài ${_clockLabel(video.duration)})',
      );
    }
    if (uiChanged && mounted) setState(() {});
    if (!video.playable || video.paused) return;
    final matchesDuration = widget.duration > 0
        ? (widget.duration - video.duration).abs() <= 15
        : video.duration >= 60;
    if (!matchesDuration) return;
    await _acceptVideo(video);
  }

  Future<void> _pickVideo() async {
    final seenVideos =
        _seen.values.map((e) => e.$1).where((v) => !v.isAdvertisement).toList()
          ..sort((a, b) => b.score.compareTo(a.score));
    final knownUrls = {
      for (final v in seenVideos)
        if (v.playable) v.src,
    };
    final candidates = <WebVideo>[
      ...seenVideos,
      for (final url in _networkStreams.reversed)
        if (!knownUrls.contains(url))
          WebVideo(
            src: url,
            time: 0,
            paused: false,
            duration: widget.duration,
            page:
                _networkStreamHeaders[url]?['Referer'] ??
                _networkStreamHeaders[url]?['referer'] ??
                _pageUrl,
            userAgent:
                _networkStreamHeaders[url]?['User-Agent'] ??
                _networkStreamHeaders[url]?['user-agent'] ??
                WebVideo.lastUserAgent,
          ),
    ];
    if (candidates.isEmpty || !mounted) return;
    final choice = await showModalBottomSheet<WebVideo>(
      context: context,
      builder: (ctx) => ListView(
        shrinkWrap: true,
        children: [
          const ListTile(
            title: Text(
              'Chọn video để lấy link',
              style: TextStyle(fontWeight: FontWeight.w600),
            ),
          ),
          for (final v in candidates)
            ListTile(
              leading: Icon(
                v.playable
                    ? (v.paused
                          ? Icons.pause_circle_outline
                          : Icons.play_circle)
                    : Icons.lock_outline,
                color: v.reportKey == _video?.reportKey
                    ? Theme.of(ctx).colorScheme.primary
                    : null,
              ),
              title: Text(
                v.playable
                    ? _describeVideo(v)
                    : 'Luồng ẩn (${_clockLabel(v.duration)})',
              ),
              subtitle: Text(
                v.playable ? v.src : v.page,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              selected: v.reportKey == _video?.reportKey,
              onTap: () => Navigator.pop(ctx, v),
            ),
        ],
      ),
    );
    if (choice == null || !mounted) return;
    setState(() {
      _selectedVideoKey = choice.reportKey;
      _video = choice;
    });
    if (choice.playable) await _acceptVideo(choice);
  }

  void _onCcPressed() {
    final v = _video;
    if (v != null && v.playable) {
      unawaited(_acceptVideo(v));
      return;
    }
    final playable =
        _seen.values
            .map((e) => e.$1)
            .where((c) => c.playable && !c.isAdvertisement)
            .toList()
          ..sort((a, b) => b.score.compareTo(a.score));
    if (playable.isNotEmpty) {
      unawaited(_acceptVideo(playable.first));
      return;
    }
    final netBest = _bestNetworkStream();
    if (netBest != null) {
      unawaited(
        _acceptVideo(
          WebVideo(
            src: netBest,
            time: v?.time ?? 0,
            paused: v?.paused ?? false,
            duration: (v?.duration ?? 0) > 0 ? v!.duration : widget.duration,
            page:
                _networkStreamHeaders[netBest]?['Referer'] ??
                _networkStreamHeaders[netBest]?['referer'] ??
                (v?.page.isNotEmpty == true ? v!.page : _pageUrl),
            userAgent:
                _networkStreamHeaders[netBest]?['User-Agent'] ??
                _networkStreamHeaders[netBest]?['user-agent'] ??
                WebVideo.lastUserAgent,
          ),
        ),
      );
      return;
    }
    if (_seen.length > 1 || _networkStreams.length > 1) {
      unawaited(_pickVideo());
      return;
    }
    showAppSnackBar(
      context,
      const SnackBar(
        content: Text(
          'Chưa thấy link video — hãy bấm phát video trên trang rồi bấm CC lại.',
        ),
      ),
    );
  }

  static final String _kAdCssScript =
      '''
(function () {
  if (window.__vsubAdCss) return;
  window.__vsubAdCss = true;
  var css = ${jsonEncode('${kAdSelectors.join(', ')} { display: none !important; visibility: hidden !important; pointer-events: none !important; }')};
  function inject() {
    if (document.getElementById('__vsub_ad_css')) return;
    var s = document.createElement('style');
    s.id = '__vsub_ad_css';
    s.textContent = css;
    (document.head || document.documentElement).appendChild(s);
  }
  if (document.documentElement) inject();
  document.addEventListener('DOMContentLoaded', inject);
})();
''';

  List<UserScript> _userScripts() => [
    UserScript(
      source: _kDesktopHlsHelperScript,
      injectionTime: UserScriptInjectionTime.AT_DOCUMENT_START,
      forMainFrameOnly: false,
    ),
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
    if (appSettings.adBlock) ...[
      UserScript(
        source: _kAdCssScript,
        injectionTime: UserScriptInjectionTime.AT_DOCUMENT_START,
        forMainFrameOnly: false,
      ),
      UserScript(
        source: kAdBlockScript,
        injectionTime: UserScriptInjectionTime.AT_DOCUMENT_START,
        forMainFrameOnly: false,
      ),
    ],
    if (appSettings.blockRedirects)
      UserScript(
        source: kRedirectBlockScript,
        injectionTime: UserScriptInjectionTime.AT_DOCUMENT_START,
        forMainFrameOnly: false,
      ),
  ];

  Widget _buildWebView([String? initialUrl]) {
    final startUrl = initialUrl ?? widget.page;
    final useContentBlockers =
        appSettings.adBlock &&
        (defaultTargetPlatform == TargetPlatform.iOS ||
            defaultTargetPlatform == TargetPlatform.macOS);
    return InAppWebView(
      initialUrlRequest: URLRequest(url: WebUri(startUrl)),
      initialSettings: InAppWebViewSettings(
        mediaPlaybackRequiresUserGesture: false,
        allowsInlineMediaPlayback: true,
        javaScriptCanOpenWindowsAutomatically: false,
        supportMultipleWindows: true,
        useShouldOverrideUrlLoading: true,
        useShouldInterceptRequest: Platform.isWindows,
        regexToCancelSubFramesLoading: kExternalAppFramePattern,
        disableLongPressContextMenuOnLinks: true,
        allowsLinkPreview: false,
        userAgent: _mobileUserAgent ? kPhoneSafariUserAgent : '',
        contentBlockers: useContentBlockers ? adBlockRules() : [],
      ),
      initialUserScripts: UnmodifiableListView(_userScripts()),
      shouldInterceptRequest: Platform.isWindows
          ? (controller, request) async {
              final target = request.url;
              if (appSettings.adBlock && _isBlockedAdRequest(target)) {
                final h = target.host.toLowerCase();
                if (h.isNotEmpty && _loggedAdHosts.add(h)) {
                  AppLog.i('pc-web', 'Chặn tài nguyên QC: $h');
                }
                return WebResourceResponse(
                  statusCode: 204,
                  reasonPhrase: 'No Content',
                  contentType: 'text/plain',
                  data: Uint8List(0),
                );
              }
              _recordNetworkStream(target, request.headers);
              return null;
            }
          : null,
      shouldOverrideUrlLoading: (controller, action) async {
        final target = action.request.url;
        if (!isInAppNavigation(target)) return NavigationActionPolicy.CANCEL;
        final targetUrl = target?.toString() ?? '';
        if (target != null &&
            target.host.isNotEmpty &&
            appSettings.adBlock &&
            isAdHost(target.host)) {
          _onBlocked(targetUrl, sameTab: action.isForMainFrame);
          return NavigationActionPolicy.CANCEL;
        }
        if (action.isForMainFrame) {
          if (_isRecentlyBlockedPopup(targetUrl)) {
            return NavigationActionPolicy.CANCEL;
          }
          if ((targetUrl.isEmpty || targetUrl == 'about:blank') &&
              _lastHttpUrl.isNotEmpty) {
            return NavigationActionPolicy.CANCEL;
          }
        }
        final page = Uri.tryParse(_pageUrl);
        final fromMain = action.sourceFrame?.isMainFrame ?? true;
        final now = DateTime.now();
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
        final navType = now.isBefore(_allowHistoryUntil)
            ? NavigationType.BACK_FORWARD
            : action.navigationType;
        if (action.isForMainFrame && appSettings.blockRedirects) {
          final recentTap = _recentVisibleTapFor(target);
          final verdict = decideMainFrameNavigation(
            target: target,
            page: page,
            fromMainFrame: fromMain,
            type: navType,
            // Windows WebView2 WebResourceRequested leaves hasGesture null.
            hasGesture: action.hasGesture ?? (Platform.isWindows && recentTap),
            trusted: trusted,
            recentVisibleTap: recentTap,
            allowedSites: _allowedRedirectSites,
          );
          if (verdict == NavVerdict.block) {
            _clearPendingTrust();
            _onBlocked(targetUrl, sameTab: true);
            return NavigationActionPolicy.CANCEL;
          }
        }
        if (exactMatch) _trustedUrl = null;
        if (shouldArmRedirectChain(
          target: target,
          page: page,
          isForMainFrame: action.isForMainFrame,
          type: navType,
        )) {
          _redirectChainActive = true;
          _redirectChainUntil = now.add(const Duration(seconds: 5));
        }
        return NavigationActionPolicy.ALLOW;
      },
      onCreateWindow: (controller, action) async {
        final target = action.request.url;
        final page = Uri.tryParse(_pageUrl);
        final targetUrl = '${target ?? ''}';
        final blocked =
            target == null ||
            targetUrl.isEmpty ||
            targetUrl == 'about:blank' ||
            shouldBlockCreateWindow(
              target: target,
              page: page,
              adBlock: appSettings.adBlock,
              blockRedirects: appSettings.blockRedirects,
              allowedSites: _allowedRedirectSites,
            );
        if (blocked) {
          _markBlockedPopup(target);
          _onBlocked(targetUrl);
          // On Windows returning false triggers C++ defaultBehaviour loadUrl,
          // which shouldOverrideUrlLoading (and about:blank recovery) cancels.
          return false;
        }
        if (targetUrl.startsWith('http')) {
          _armExactLoad(targetUrl, followRedirects: true);
          unawaited(controller.loadUrl(urlRequest: action.request));
        }
        return false;
      },
      onCloseWindow: (_) {
        if (mounted && !_closing) Navigator.pop(context);
      },
      onWebViewCreated: (c) {
        _web = c;
        c.addJavaScriptHandler(
          handlerName: 'vsubPopup',
          callback: (args) {
            final url = args.isEmpty ? '' : '${args.first}';
            _onBlocked(url);
          },
        );
        c.addJavaScriptHandler(
          handlerName: 'vsubRedirect',
          callback: (args) {
            final url = args.isEmpty ? '' : '${args.first}';
            _onBlocked(url, sameTab: true);
          },
        );
        c.addJavaScriptHandler(
          handlerName: 'vsubTap',
          callback: (args) => _onVisibleTap(args.isEmpty ? null : args.first),
        );
        c.addJavaScriptHandler(
          handlerName: 'vsubHls',
          callback: (args) => _onHlsReport(args.isEmpty ? null : args.first),
        );
        c.addJavaScriptHandler(
          handlerName: 'vsub',
          callback: (args) => _onVideoReport(args.isEmpty ? null : args.first),
        );
      },
      onLoadStart: (controller, url) {
        final next = '${url ?? ''}';
        if ((next.isEmpty || next == 'about:blank') &&
            _lastHttpUrl.isNotEmpty) {
          AppLog.i('pc-web', 'Khôi phục trang sau popup trống');
          _armExactLoad(_lastHttpUrl, followRedirects: true);
          unawaited(
            controller.loadUrl(
              urlRequest: URLRequest(url: WebUri(_lastHttpUrl)),
            ),
          );
          return;
        }
        if (next.startsWith('http')) {
          _pageUrl = next;
          _lastHttpUrl = next;
          _seen.clear();
          _frameM3u8.clear();
          _networkStreams.clear();
          _networkStreamHeaders.clear();
          _selectedVideoKey = '';
          if (mounted) setState(() => _video = null);
        }
        unawaited(_updateNavState());
      },
      onPageCommitVisible: (_, _) => _clearPendingTrust(),
      onProgressChanged: (_, p) {
        if (!mounted) return;
        final next = p / 100.0;
        if ((_loading < 1) != (next < 1) || (next - _loading).abs() >= 0.1) {
          setState(() => _loading = next);
        }
      },
      onLoadStop: (_, url) {
        _clearPendingTrust();
        final loaded = '${url ?? ''}';
        if (loaded.startsWith('http')) {
          _pageUrl = loaded;
          _lastHttpUrl = loaded;
        }
        if (mounted) setState(() => _loading = 1);
        unawaited(_updateNavState());
      },
    );
  }

  Widget _buildBlockedBanner(BuildContext context) {
    final url = _blockedNoticeUrl;
    if (url == null) return const SizedBox.shrink();
    final target = Uri.tryParse(url);
    final canOpen =
        target != null &&
        {'https', 'http'}.contains(target.scheme) &&
        !isAdHost(target.host);
    final label = canOpen
        ? '${_blockedSameTab ? 'Đã chặn chuyển trang' : 'Đã chặn cửa sổ mới'}: ${target.host}'
        : 'Đã chặn một quảng cáo / popup';
    return Positioned(
      left: 16,
      right: 16,
      top: 12,
      child: Center(
        child: Material(
          elevation: 4,
          borderRadius: BorderRadius.circular(10),
          color: Theme.of(context).colorScheme.inverseSurface,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  Icons.shield_outlined,
                  size: 16,
                  color: Theme.of(context).colorScheme.onInverseSurface,
                ),
                const SizedBox(width: 8),
                Flexible(
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12,
                      color: Theme.of(context).colorScheme.onInverseSurface,
                    ),
                  ),
                ),
                if (canOpen) ...[
                  const SizedBox(width: 8),
                  TextButton(
                    style: TextButton.styleFrom(
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      minimumSize: const Size(0, 28),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      foregroundColor: Theme.of(
                        context,
                      ).colorScheme.inversePrimary,
                    ),
                    onPressed: _openBlockedUrl,
                    child: const Text('Vẫn mở'),
                  ),
                ],
                IconButton(
                  icon: Icon(
                    Icons.close,
                    size: 16,
                    color: Theme.of(context).colorScheme.onInverseSurface,
                  ),
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(
                    minWidth: 28,
                    minHeight: 28,
                  ),
                  onPressed: () {
                    _blockedNoticeTimer?.cancel();
                    setState(() => _blockedNoticeUrl = null);
                  },
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final isCaptured = _capturedSummary != null;
    final video = _video;
    final hasVideo = video != null;
    final hasPlayable = video?.playable ?? false;
    final seenVideos = _seen.values
        .map((e) => e.$1)
        .where((v) => !v.isAdvertisement)
        .toList();
    final seenUrls = {
      for (final v in seenVideos)
        if (v.playable) v.src,
    };
    final candidateCount =
        seenVideos.length +
        _networkStreams.where((u) => !seenUrls.contains(u)).length;
    final shieldOn = appSettings.adBlock && appSettings.blockRedirects;
    final statusText = isCaptured
        ? 'Đã lấy được link mới ($_capturedSummary) — đang chuyển về xử lý…'
        : hasPlayable
        ? 'Đã thấy video (${_describeVideo(video!)}) · bấm CC để lấy link'
        : hasVideo
        ? 'Đã thấy video${video.duration > 0 ? ' (${_clockLabel(video.duration)})' : ''} · luồng ẩn (blob)'
        : 'Đang chờ video… Bấm phát phim trên trang hoặc bấm CC';
    return Scaffold(
      appBar: AppBar(
        title: const Text('Mở trang lấy link'),
        actions: [
          IconButton(
            tooltip: 'Quay lại',
            icon: const Icon(Icons.arrow_back),
            onPressed: _canGoBack
                ? () {
                    _allowHistoryUntil = DateTime.now().add(
                      const Duration(seconds: 3),
                    );
                    _web?.goBack();
                  }
                : null,
          ),
          IconButton(
            tooltip: 'Đi tiếp',
            icon: const Icon(Icons.arrow_forward),
            onPressed: _canGoForward
                ? () {
                    _allowHistoryUntil = DateTime.now().add(
                      const Duration(seconds: 3),
                    );
                    _web?.goForward();
                  }
                : null,
          ),
          IconButton(
            tooltip: 'Tải lại trang',
            icon: const Icon(Icons.refresh),
            onPressed: () {
              final url = _pageUrl.startsWith('http')
                  ? _pageUrl
                  : (_lastHttpUrl.isNotEmpty ? _lastHttpUrl : widget.page);
              _armExactLoad(url, followRedirects: true);
              _web?.reload();
            },
          ),
          IconButton(
            tooltip: _mobileUserAgent
                ? 'Đang giả lập trình duyệt điện thoại (bấm để chuyển PC)'
                : 'Đang dùng trình duyệt máy tính (bấm để chuyển iPhone)',
            icon: Icon(
              _mobileUserAgent ? Icons.smartphone : Icons.desktop_windows,
            ),
            onPressed: _toggleUserAgent,
          ),
          IconButton(
            tooltip: shieldOn
                ? 'Đang bật chặn quảng cáo & chuyển trang'
                : 'Đang tắt chặn quảng cáo & chuyển trang',
            icon: Icon(shieldOn ? Icons.shield : Icons.shield_outlined),
            onPressed: _toggleProtection,
          ),
        ],
      ),
      body: Column(
        children: [
          Expanded(
            child: Stack(
              children: [
                _webView,
                if (_loading > 0 && _loading < 1)
                  Positioned(
                    top: 0,
                    left: 0,
                    right: 0,
                    child: LinearProgressIndicator(
                      value: _loading,
                      minHeight: 2,
                    ),
                  ),
                _buildBlockedBanner(context),
              ],
            ),
          ),
          Material(
            elevation: 4,
            color: isCaptured
                ? Colors.green.withValues(alpha: 0.16)
                : hasPlayable
                ? Theme.of(context).colorScheme.primaryContainer
                : hasVideo
                ? Colors.amber.withValues(alpha: 0.14)
                : Theme.of(context).colorScheme.surfaceContainerHigh,
            child: SafeArea(
              top: false,
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 8,
                ),
                child: Row(
                  children: [
                    Icon(
                      isCaptured
                          ? Icons.check_circle
                          : hasPlayable
                          ? Icons.closed_caption
                          : hasVideo
                          ? Icons.play_circle_outline
                          : Icons.hourglass_top,
                      size: 20,
                      color: isCaptured
                          ? Colors.green.shade700
                          : hasPlayable
                          ? Theme.of(context).colorScheme.primary
                          : hasVideo
                          ? Colors.amber.shade800
                          : null,
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        statusText,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontWeight: isCaptured || hasPlayable
                              ? FontWeight.w600
                              : FontWeight.normal,
                          color: isCaptured ? Colors.green.shade800 : null,
                        ),
                      ),
                    ),
                    if (candidateCount > 1 && !isCaptured) ...[
                      const SizedBox(width: 8),
                      TextButton(
                        onPressed: _pickVideo,
                        child: Text('Đổi video ($candidateCount)'),
                      ),
                    ],
                    if (!isCaptured) ...[
                      const SizedBox(width: 8),
                      FilledButton.icon(
                        icon: Icon(
                          hasPlayable
                              ? Icons.closed_caption
                              : Icons.closed_caption_outlined,
                          size: 18,
                        ),
                        label: Text(hasPlayable ? 'CC · Lấy link' : 'CC'),
                        onPressed: _onCcPressed,
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Opens [page] in a hidden browser, starts its video muted (players
/// often only reveal the stream then) and returns the film's address with
/// the cookies and user agent the page used. Null when no film showed up
/// within [within]. For the computer, whose links from the phone expired
/// or were tied to the phone.
Future<FreshVideo?> findFreshVideo(
  String page, {
  double expectedDuration = 0,
  Duration within = const Duration(seconds: 50),
}) async {
  final seen = <String, WebVideo>{};
  final frameM3u8 = <String, String>{};
  HeadlessInAppWebView? web;
  try {
    web = HeadlessInAppWebView(
      initialUrlRequest: URLRequest(url: WebUri(page)),
      initialSettings: InAppWebViewSettings(
        mediaPlaybackRequiresUserGesture: false,
        allowsInlineMediaPlayback: true,
        javaScriptCanOpenWindowsAutomatically: false,
        useShouldOverrideUrlLoading: true,
        userAgent: kPhoneSafariUserAgent,
      ),
      initialUserScripts: UnmodifiableListView([
        UserScript(
          source: _kDesktopHlsHelperScript,
          injectionTime: UserScriptInjectionTime.AT_DOCUMENT_START,
          forMainFrameOnly: false,
        ),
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
      ]),
      shouldOverrideUrlLoading: (_, action) async {
        final target = action.request.url;
        if (!isInAppNavigation(target)) return NavigationActionPolicy.CANCEL;
        if (target != null &&
            target.host.isNotEmpty &&
            appSettings.adBlock &&
            isAdHost(target.host)) {
          return NavigationActionPolicy.CANCEL;
        }
        return NavigationActionPolicy.ALLOW;
      },
      onCreateWindow: (_, _) async => false,
      onWebViewCreated: (c) {
        c.addJavaScriptHandler(
          handlerName: 'vsubHls',
          callback: (args) {
            final raw = args.isEmpty ? null : args.first;
            if (raw is! Map) return;
            final frameUrl = '${raw['page'] ?? ''}';
            final m3u8 = '${raw['m3u8'] ?? ''}';
            if (frameUrl.isNotEmpty && m3u8.startsWith('http')) {
              frameM3u8[frameUrl] = m3u8;
            }
          },
        );
        c.addJavaScriptHandler(
          handlerName: 'vsub',
          callback: (args) {
            final parsed = WebVideo.fromMessage(
              args.isEmpty ? null : args.first,
            );
            if (parsed == null) return;
            var v = parsed;
            if (!v.playable) {
              final m3u8 =
                  frameM3u8[v.page] ??
                  (frameM3u8.length == 1 ? frameM3u8.values.first : null);
              if (m3u8 != null && m3u8.isNotEmpty) {
                v = WebVideo(
                  src: m3u8,
                  time: v.time,
                  paused: v.paused,
                  duration: v.duration,
                  page: v.page,
                  userAgent: v.userAgent,
                  cueCount: v.cueCount,
                  area: v.area,
                  muted: v.muted,
                  elementId: v.elementId,
                  description: v.description,
                  gen: v.gen,
                );
              }
            }
            if (v.playable && v.src.startsWith('http')) {
              seen[v.reportKey] = v;
            }
          },
        );
        c.addJavaScriptHandler(handlerName: 'vsubPopup', callback: (_) {});
        c.addJavaScriptHandler(handlerName: 'vsubRedirect', callback: (_) {});
        c.addJavaScriptHandler(handlerName: 'vsubTap', callback: (_) {});
      },
      onLoadStop: (c, _) async {
        // Players often load the stream only once playing starts.
        try {
          await c.evaluateJavascript(
            source:
                "document.querySelectorAll('video').forEach(function(v){"
                "try{v.muted=true;var p=v.play();if(p&&p.catch)p.catch(function(){});}catch(e){}});",
          );
        } catch (_) {}
      },
    );
    await web.run();
    final until = DateTime.now().add(within);
    while (DateTime.now().isBefore(until)) {
      await Future<void>.delayed(const Duration(seconds: 1));
      final films = seen.values.where((v) => v.duration >= 60).toList();
      final best = WebVideo.main(films, keep: '');
      if (best == null) continue;
      // The phone knew the length: another video of that length is not it.
      if (expectedDuration > 0 &&
          (best.duration - expectedDuration).abs() > 5) {
        continue;
      }
      var cookies = '';
      try {
        final list = await CookieManager.instance().getCookies(
          url: WebUri(best.src),
        );
        cookies = list.map((c) => '${c.name}=${c.value}').join('; ');
      } catch (_) {}
      AppLog.i('máy tính', 'Lấy được link mới từ trang ${AppLog.url(page)}');
      return FreshVideo(best.src, best.headers(cookies), best.duration);
    }
    AppLog.e('máy tính', 'Mở trang nhưng không thấy phim: ${AppLog.url(page)}');
    return null;
  } catch (e) {
    AppLog.e('máy tính', 'Không mở được trang để lấy link mới: $e');
    return null;
  } finally {
    try {
      await web?.dispose();
    } catch (_) {}
  }
}

/// The film's length from its address (ffprobe), when the phone did not
/// know it: without it, a stream cut short looks finished.
Future<double> probeDuration(
  String url,
  Map<String, String> headers, {
  Duration timeout = const Duration(seconds: 30),
}) async {
  Future<double> run(List<String> extra) async {
    final ua = headers['User-Agent'];
    final other = headers.entries
        .where((e) => e.key != 'User-Agent')
        .map((e) => '${e.key}: ${e.value}\r\n')
        .join();
    final p = await Process.start('ffprobe', [
      '-v',
      'error',
      if (ua != null && ua.isNotEmpty) ...['-user_agent', ua],
      if (other.isNotEmpty) ...['-headers', other],
      ...extra,
      '-show_entries',
      'format=duration',
      '-of',
      'default=nw=1:nk=1',
      url,
    ]);
    final out = StringBuffer();
    final reading = p.stdout
        .transform(const SystemEncoding().decoder)
        .forEach(out.write);
    unawaited(p.stderr.drain<void>());
    final code = await p.exitCode.timeout(
      timeout,
      onTimeout: () {
        p.kill();
        return -1;
      },
    );
    await reading.timeout(const Duration(seconds: 2), onTimeout: () {});
    if (code != 0) return 0;
    final v = double.tryParse(out.toString().trim()) ?? 0;
    return v.isFinite && v > 0 ? v : 0;
  }

  try {
    final plain = await run(const []);
    if (plain > 0) return plain;
    // Playlists whose pieces pretend to be pictures or fonts.
    return await run(const [
      '-allowed_segment_extensions',
      'ALL',
      '-extension_picky',
      '0',
    ]);
  } catch (_) {
    return 0;
  }
}
