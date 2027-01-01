import 'package:flutter_inappwebview/flutter_inappwebview.dart';

import 'ad_block.dart';

/// Navigation stays inside the WebView; app intents and custom schemes stop.
bool isInAppNavigation(Uri? target) {
  if (target == null) return false;
  return switch (target.scheme.toLowerCase()) {
    'http' || 'https' => target.host.isNotEmpty,
    'about' => target.path == 'blank' || target.path == 'srcdoc',
    'blob' || 'data' || 'javascript' => true,
    _ => false,
  };
}

enum NavVerdict { allow, block }

/// Dedicated SSO login hosts allowed across tabs/frames.
const kBuiltinAllowedRedirectHosts = <String>[
  'accounts.google.com',
  'appleid.apple.com',
];

const _facebookLoginHosts = <String>{
  'facebook.com',
  'www.facebook.com',
  'm.facebook.com',
  'mbasic.facebook.com',
  'touch.facebook.com',
};

final _facebookLoginPathPattern = RegExp(
  r'^(?:/v\d+(?:\.\d+)?)?/dialog/oauth(?:/|$)|^/login(?:\.php|/|$)|^/oauth(?:/|$)|^/checkpoint(?:/|$)|^/device(?:/|$)',
  caseSensitive: false,
);

bool _matchesDomain(String host, String domain) {
  final h = host.toLowerCase();
  return h == domain || h.endsWith('.$domain');
}

bool _isSsoSessionHost(String host) {
  final h = host.toLowerCase();
  for (final d in kBuiltinAllowedRedirectHosts) {
    if (_matchesDomain(h, d)) return true;
  }
  return _facebookLoginHosts.contains(h);
}

/// True when [target] is an allowed SSO login endpoint (`accounts.google.com`,
/// `appleid.apple.com`, or Facebook OAuth/login dialogs — never general
/// `facebook.com` pages, plugins, pixels, or `l.facebook.com` outbound shims).
bool isBuiltinAllowedRedirectTarget(Uri? target) {
  if (target == null) return false;
  final h = target.host.toLowerCase();
  if (h.isEmpty) return false;
  for (final d in kBuiltinAllowedRedirectHosts) {
    if (_matchesDomain(h, d)) return true;
  }
  return _facebookLoginHosts.contains(h) &&
      _facebookLoginPathPattern.hasMatch(target.path);
}

/// True when opening a new window (`onCreateWindow`) to [target] from [page]
/// should be blocked by the current [adBlock] and [blockRedirects] settings.
bool shouldBlockCreateWindow({
  required Uri? target,
  required Uri? page,
  required bool adBlock,
  required bool blockRedirects,
  Set<String> allowedSites = const {},
}) {
  if (!adBlock && !blockRedirects) return false;
  if (adBlock && shouldBlockPopup(target, page)) return true;
  if (!blockRedirects) return false;
  if (target == null || !target.hasScheme) return true;
  final targetUrl = target.toString();
  if (targetUrl.isEmpty || targetUrl == 'about:blank') return true;
  final scheme = target.scheme.toLowerCase();
  if (scheme != 'http' && scheme != 'https') return false;
  final host = target.host.toLowerCase();
  if (host.isEmpty) return true;
  if (isAdHost(host)) return true;
  if (isBuiltinAllowedRedirectTarget(target)) return false;
  if (allowedSites.contains(siteOf(host))) return false;
  return page != null &&
      page.host.isNotEmpty &&
      siteOf(host) != siteOf(page.host);
}

final _googleSitePattern = RegExp(
  r'^(?:google\.com|google\.(?:com?\.)?[a-z]{2})$',
);

/// True for Google domains (e.g. `www.google.com`, `google.com.vn`, `google.co.jp`).
bool isGoogleHost(String host) {
  final h = host.toLowerCase();
  return h.isNotEmpty && _googleSitePattern.hasMatch(siteOf(h));
}

/// True for Google Search / general Google pages, excluding SSO endpoints.
bool isGoogleSearchHost(String host) =>
    isGoogleHost(host) && !_isSsoSessionHost(host);

/// True for Google's `/url` search result redirector page.
bool isGoogleRedirectPage(Uri? uri) =>
    uri != null &&
    uri.host.isNotEmpty &&
    isGoogleHost(uri.host) &&
    uri.path == '/url';

/// Extracts the HTTP(S) destination URL from a Google `/url` interstitial.
Uri? googleRedirectTarget(Uri? uri) {
  if (!isGoogleRedirectPage(uri)) return null;
  final params = uri!.queryParameters;
  final raw = (params['url']?.isNotEmpty ?? false)
      ? params['url']!
      : (params['q'] ?? '');
  if (raw.isEmpty) return null;
  final dest = Uri.tryParse(raw);
  if (dest == null || dest.host.isEmpty) return null;
  final scheme = dest.scheme.toLowerCase();
  if (scheme != 'http' && scheme != 'https') return null;
  return dest;
}

/// Tracks an app-approved main-frame destination (`_go`, bookmark, "Vẫn mở",
/// iOS universal-link reload wrapper, or active SSO flow) so exact loads and
/// same-site upgrades (e.g. `http` -> `https` or `www.`) succeed before commit
/// while cross-site hops stay blocked.
class PendingNavigationTrust {
  Uri? _target;
  Uri? _googleDest;
  var _until = DateTime(0);
  String? _ssoReturnSite;

  /// Arms exact/same-site trust for [url] until commit/load stop or [ttl].
  void arm(String url, {Duration ttl = const Duration(seconds: 5)}) {
    final uri = Uri.tryParse(url);
    if (uri == null || uri.host.isEmpty) {
      clear();
      return;
    }
    _target = uri;
    _googleDest = googleRedirectTarget(uri);
    _until = DateTime.now().add(ttl);
  }

  /// Clears short-lived navigation trust once a page commits, stops, or blocks.
  void clear() {
    _target = null;
    _googleDest = null;
    _until = DateTime(0);
  }

  /// Clears any remembered SSO callback site (e.g. on manual address entry).
  void clearSso() {
    _ssoReturnSite = null;
  }

  /// Remembers the originating site when stepping out to an SSO login host so
  /// the login callback returning to that site stays allowed.
  void noteNavigation({required Uri? page, required Uri? target}) {
    if (page == null ||
        page.host.isEmpty ||
        target == null ||
        target.host.isEmpty) {
      return;
    }
    if (!_isSsoSessionHost(page.host) &&
        isBuiltinAllowedRedirectTarget(target)) {
      _ssoReturnSite = siteOf(page.host.toLowerCase());
    }
  }

  /// True when [target] belongs to the pending app-approved navigation or
  /// returns from an active SSO host to its originating site.
  bool isTrusted(Uri? target, {required bool fromMainFrame, Uri? page}) {
    if (!fromMainFrame || target == null) return false;
    final targetHost = target.host.toLowerCase();
    if (targetHost.isEmpty) return false;
    final targetSite = siteOf(targetHost);
    if (page != null &&
        page.host.isNotEmpty &&
        _isSsoSessionHost(page.host) &&
        _ssoReturnSite == targetSite) {
      return true;
    }
    final armed = _target;
    if (armed == null) return false;
    if (!DateTime.now().isBefore(_until)) {
      clear();
      return false;
    }
    if (target.toString() == armed.toString()) return true;
    if (targetSite == siteOf(armed.host)) return true;
    final dest = _googleDest;
    return dest != null &&
        dest.host.isNotEmpty &&
        targetSite == siteOf(dest.host);
  }
}

/// Arms [pendingTrust] for the exact history item target of an explicit Back,
/// Forward, or history-jump action so Android/Windows transitions without
/// [NavigationType.BACK_FORWARD] trust only that destination instead of any site.
Future<void> armHistoryNavigation(
  InAppWebViewController web,
  PendingNavigationTrust pendingTrust, {
  int delta = -1,
  WebHistoryItem? targetItem,
}) async {
  final direct = targetItem?.url?.toString() ?? '';
  if (direct.isNotEmpty) {
    pendingTrust.arm(direct, ttl: const Duration(seconds: 3));
    return;
  }
  try {
    final history = await web.getCopyBackForwardList();
    final items = history?.list;
    final index = history?.currentIndex;
    if (items == null || index == null) return;
    final nextIndex = index + delta;
    if (nextIndex < 0 || nextIndex >= items.length) return;
    final url = items[nextIndex].url?.toString() ?? '';
    if (url.isNotEmpty) {
      pendingTrust.arm(url, ttl: const Duration(seconds: 3));
    }
  } catch (_) {}
}

/// Evaluates a navigation action against [pendingTrust] and
/// [decideMainFrameNavigation], updating SSO return state and Google `/url`
/// trust when allowed.
bool evaluateMainFrameAction({
  required Uri? target,
  required Uri? page,
  required bool isForMainFrame,
  required bool fromMainFrame,
  required bool blockRedirects,
  required NavigationType? type,
  required bool? hasGesture,
  required bool recentVisibleTap,
  required PendingNavigationTrust pendingTrust,
  required Set<String> allowedSites,
}) {
  if (!isForMainFrame) return true;
  if (blockRedirects) {
    final trusted = pendingTrust.isTrusted(
      target,
      fromMainFrame: fromMainFrame,
      page: page,
    );
    final verdict = decideMainFrameNavigation(
      target: target,
      page: page,
      fromMainFrame: fromMainFrame,
      type: type,
      hasGesture: hasGesture,
      trusted: trusted,
      recentVisibleTap: recentVisibleTap,
      allowedSites: allowedSites,
    );
    if (verdict == NavVerdict.block) return false;
  }
  pendingTrust.noteNavigation(page: page, target: target);
  if (type != NavigationType.OTHER && isGoogleRedirectPage(target)) {
    pendingTrust.arm(target.toString());
  }
  return true;
}

/// Tracks recently blocked pop-ups so platform `onCreateWindow` fallback
/// `loadUrl` calls (on iOS and Windows) are cancelled in `shouldOverrideUrlLoading`.
class BlockedPopupTracker {
  final _urls = <String, DateTime>{};
  var _blankUntil = DateTime(0);

  void mark(Uri? target, {Duration ttl = const Duration(seconds: 3)}) {
    final until = DateTime.now().add(ttl);
    final url = '${target ?? ''}';
    if (url.isEmpty || url == 'about:blank') {
      _blankUntil = until;
      return;
    }
    _urls[url] = until;
  }

  void clear(String url) {
    if (url.isEmpty || url == 'about:blank') {
      _blankUntil = DateTime(0);
      return;
    }
    _urls.remove(url);
  }

  bool isBlocked(String url) {
    final now = DateTime.now();
    _urls.removeWhere((_, until) => !now.isBefore(until));
    if ((url.isEmpty || url == 'about:blank') && now.isBefore(_blankUntil)) {
      return true;
    }
    final until = _urls[url];
    return until != null && now.isBefore(until);
  }
}

/// Decides whether a main-frame navigation inside the active tab should stay
/// allowed or be blocked under strict tab-level domain locking.
NavVerdict decideMainFrameNavigation({
  required Uri? target,
  required Uri? page,
  required bool fromMainFrame,
  required NavigationType? type,
  required bool? hasGesture,
  required bool trusted,
  required bool recentVisibleTap,
  required Set<String> allowedSites,
}) {
  // 1. Non-http(s) schemes or staying on the same site.
  if (target == null) return NavVerdict.allow;
  final scheme = target.scheme.toLowerCase();
  if (scheme != 'http' && scheme != 'https') return NavVerdict.allow;
  final targetHost = target.host.toLowerCase();
  if (targetHost.isEmpty) return NavVerdict.allow;
  final targetSite = siteOf(targetHost);
  final pageHost = page?.host.toLowerCase() ?? '';
  if (pageHost.isNotEmpty && targetSite == siteOf(pageHost)) {
    return NavVerdict.allow;
  }

  // 2. Known advert hosts are always blocked.
  if (isAdHost(targetHost)) return NavVerdict.block;

  // 3. History navigation, reload, trusted login flows, or session whitelist.
  if (type == NavigationType.BACK_FORWARD ||
      type == NavigationType.RELOAD ||
      isBuiltinAllowedRedirectTarget(target) ||
      allowedSites.contains(targetSite)) {
    return NavVerdict.allow;
  }

  // 4. Switching between regional Google domains (e.g. google.com -> google.com.vn).
  if (isGoogleHost(pageHost) && isGoogleHost(targetHost)) {
    return NavVerdict.allow;
  }

  // 5. Child frames must not hijack the top page to another site.
  if (!fromMainFrame) return NavVerdict.block;

  // 6. Leaving Google Search: allow tapped search results or Google's /url
  //    interstitial destination, while blocking unsolicited script redirects.
  if (isGoogleRedirectPage(page)) {
    final dest = googleRedirectTarget(page);
    if (dest != null && targetSite == siteOf(dest.host)) {
      return NavVerdict.allow;
    }
  }
  if (isGoogleSearchHost(pageHost)) {
    if (type == NavigationType.LINK_ACTIVATED) return NavVerdict.allow;
    if (type == null && hasGesture == true && recentVisibleTap) {
      return NavVerdict.allow;
    }
  }

  // 7. Explicit app-initiated load or active SSO return step.
  if (trusted) return NavVerdict.allow;

  // 8. Stay locked to the current tab's site until approved via address bar,
  //    bookmark, history, or "Vẫn mở".
  return NavVerdict.block;
}

// Android does not let Dart cancel subframe navigation individually.
const kExternalAppFramePattern =
    r'(?i)^(?!(?:https?|about|blob|data|javascript):).*';

/// Stops invisible overlay links, scripted `window.open` pop-ups/redirects,
/// synthetic `a.click()` jumps, and mid-click `href` swaps to other sites,
/// while reporting real visible link taps (`vsubTap`).
const String kRedirectBlockScript = r'''
(function () {
  if (window.__vsubRedirect) return;
  window.__vsubRedirect = true;

  var ALLOWED_HOSTS = ['accounts.google.com', 'appleid.apple.com'];
  var FACEBOOK_LOGIN_HOSTS = ['facebook.com', 'www.facebook.com', 'm.facebook.com', 'mbasic.facebook.com', 'touch.facebook.com'];
  var FACEBOOK_LOGIN_PATH = /^(?:\/v\d+(?:\.\d+)?)?\/dialog\/oauth(?:\/|$)|^\/login(?:\.php|\/|$)|^\/oauth(?:\/|$)|^\/checkpoint(?:\/|$)|^\/device(?:\/|$)/i;
  var lastTapEv = null;
  var lastTapHref = '';

  function site(h) {
    h = (h || '').toLowerCase().split('.');
    if (h.length <= 2) return h.join('.');
    var three = h[h.length - 1].length === 2 &&
        /^(com|co|net|org|gov|edu|ac)$/.test(h[h.length - 2]);
    return h.slice(three ? -3 : -2).join('.');
  }
  function otherSite(u) {
    try {
      var x = new URL(u, location.href);
      if (!/^https?:$/.test(x.protocol)) return false;
      return site(x.hostname) !== site(location.hostname);
    } catch (e) { return false; }
  }
  function allowedRedirectHost(u) {
    try {
      var x = new URL(u, location.href);
      var h = x.hostname.toLowerCase();
      for (var i = 0; i < ALLOWED_HOSTS.length; i++) {
        var d = ALLOWED_HOSTS[i];
        if (h === d || h.slice(-(d.length + 1)) === '.' + d) return true;
      }
      if (FACEBOOK_LOGIN_HOSTS.indexOf(h) !== -1 && FACEBOOK_LOGIN_PATH.test(x.pathname || '')) {
        return true;
      }
    } catch (e) {}
    return false;
  }
  function call(name, arg) {
    try {
      if (window.flutter_inappwebview) {
        window.flutter_inappwebview.callHandler(name, arg);
      }
    } catch (e) {}
  }
  function styleOf(el) {
    try {
      return typeof getComputedStyle === 'function' ? getComputedStyle(el) : (el.style || {});
    } catch (e) { return {}; }
  }
  function rectOf(el) {
    try {
      return typeof el.getBoundingClientRect === 'function'
        ? el.getBoundingClientRect()
        : { left: 0, top: 0, right: 0, bottom: 0, width: 0, height: 0 };
    } catch (e) { return { left: 0, top: 0, right: 0, bottom: 0, width: 0, height: 0 }; }
  }
  function rectsOverlap(a, b) {
    return Math.min(a.right, b.right) > Math.max(a.left, b.left) &&
        Math.min(a.bottom, b.bottom) > Math.max(a.top, b.top);
  }
  function overlapArea(a, b) {
    var x = Math.max(0, Math.min(a.right, b.right) - Math.max(a.left, b.left));
    var y = Math.max(0, Math.min(a.bottom, b.bottom) - Math.max(a.top, b.top));
    return x * y;
  }
  function isTransparentColor(c) {
    if (!c) return false;
    c = String(c).toLowerCase().replace(/\s+/g, '');
    if (c === 'transparent') return true;
    var m = /^rgba\([^,]+,[^,]+,[^,]+,([0-9.]+)\)$/.exec(c);
    return m ? parseFloat(m[1]) <= 0.15 : false;
  }
  function isHiddenOrTransparent(el) {
    var opacity = 1;
    for (var cur = el; cur && cur.nodeType === 1; cur = cur.parentElement) {
      var cs = styleOf(cur);
      if (cs.display === 'none' || cs.visibility === 'hidden' || cs.visibility === 'collapse') {
        return true;
      }
      if (cs.clipPath && /^(inset\((?:5\d|[6-9]\d|100)%|circle\(0(?:px|%)?\))/i.test(String(cs.clipPath).trim())) {
        return true;
      }
      if (cs.transform && /(?:scale(?:3d|x|y)?\s*\(\s*0(?:\.0+)?(?:\s*,|\s*\))|matrix\s*\(\s*0(?:\.0+)?\s*,)/i.test(String(cs.transform))) {
        return true;
      }
      if (cs.opacity !== undefined && cs.opacity !== '') {
        var o = parseFloat(cs.opacity);
        if (!isNaN(o)) opacity *= o;
      }
      if (opacity <= 0.2) return true;
    }
    return false;
  }
  function hasVisibleContent(a) {
    var cs = styleOf(a);
    var txt = (a.innerText || a.textContent || '').trim();
    if (txt.length > 0) {
      var fs = cs.fontSize !== undefined && cs.fontSize !== '' ? parseFloat(cs.fontSize) : NaN;
      var ti = cs.textIndent !== undefined && cs.textIndent !== '' ? parseFloat(cs.textIndent) : NaN;
      if ((isNaN(fs) || fs >= 1) && (isNaN(ti) || ti > -200) && !isTransparentColor(cs.color)) return true;
    }
    if (cs.backgroundImage && cs.backgroundImage !== 'none') return true;
    if (a.querySelectorAll) {
      var media = a.querySelectorAll('img, svg, picture, canvas');
      for (var i = 0; i < media.length; i++) {
        var m = media[i];
        var mcs = styleOf(m);
        if (mcs.display === 'none' || mcs.visibility === 'hidden') continue;
        var mo = parseFloat(mcs.opacity);
        if (!isNaN(mo) && mo < 0.05) continue;
        var mr = rectOf(m);
        if (mr.width > 4 && mr.height > 4) return true;
      }
    }
    return false;
  }
  function coversLargeBlankArea(a, r) {
    var vw = typeof innerWidth === 'number' ? innerWidth : 0;
    var vh = typeof innerHeight === 'number' ? innerHeight : 0;
    if (vw <= 0 || vh <= 0) return false;
    var w = Math.max(0, Math.min(r.right, vw) - Math.max(r.left, 0));
    var h = Math.max(0, Math.min(r.bottom, vh) - Math.max(r.top, 0));
    if (w * h <= 0.25 * vw * vh) return false;
    return !hasVisibleContent(a);
  }
  function isOverlayOnVideo(a, r) {
    var positioned = false;
    var highZ = false;
    var docBody = typeof document !== 'undefined' ? document.body : null;
    var docRoot = typeof document !== 'undefined' ? document.documentElement : null;
    for (var cur = a; cur && cur.nodeType === 1 && cur !== docBody && cur !== docRoot; cur = cur.parentElement) {
      var cs = styleOf(cur);
      if (cs.position === 'fixed' || cs.position === 'absolute') {
        positioned = true;
        var z = parseInt(cs.zIndex, 10);
        if (!isNaN(z) && z >= 10) {
          highZ = true;
          break;
        }
      }
    }
    if (!positioned || !document.querySelectorAll) return false;
    var players = document.querySelectorAll('video, iframe, [id*="player"], [id*="Player"], [class*="player"], [class*="Player"], [id*="video"], [class*="video"]');
    for (var i = 0; i < players.length; i++) {
      var el = players[i];
      if (el === a || (a.contains && a.contains(el))) continue;
      var pr = rectOf(el);
      var tag = (el.tagName || '').toUpperCase();
      var minW = (tag === 'VIDEO' || tag === 'IFRAME' || !tag) ? 100 : 160;
      var minH = (tag === 'VIDEO' || tag === 'IFRAME' || !tag) ? 80 : 90;
      if (pr.width >= minW && pr.height >= minH && rectsOverlap(r, pr)) {
        if (highZ || !hasVisibleContent(a) || overlapArea(r, pr) >= 0.25 * pr.width * pr.height) {
          return true;
        }
      }
    }
    return false;
  }
  function isPopupLink(a) {
    var t = a.getAttribute ? (a.getAttribute('target') || '') : (a.target || '');
    t = String(t).trim().toLowerCase();
    return t !== '' && t !== '_self' && t !== '_top' && t !== '_parent';
  }
  function suspicious(a) {
    if (isHiddenOrTransparent(a)) return true;
    var r = rectOf(a);
    if (coversLargeBlankArea(a, r)) return true;
    if (isOverlayOnVideo(a, r)) return true;
    return false;
  }
  function stop(ev, a, handlerName) {
    ev.preventDefault();
    if (ev.stopPropagation) ev.stopPropagation();
    if (ev.stopImmediatePropagation) ev.stopImmediatePropagation();
    if (a.style) a.style.pointerEvents = 'none';
    var resolved = String(a.href);
    try { resolved = new URL(a.href, location.href).href; } catch (e) {}
    call(handlerName || 'vsubRedirect', resolved);
  }

  var realOpen = window.open;
  window.open = function (u, target) {
    var s = u == null ? '' : String(u).trim();
    if (!s || s === 'about:blank' || (otherSite(s) && !allowedRedirectHost(s))) {
      var t = target == null ? '' : String(target).toLowerCase();
      var same = t === '_self' || t === '_top' || t === '_parent';
      var resolved = '';
      try {
        if (s && s !== 'about:blank') resolved = new URL(s, location.href).href;
      } catch (e) {}
      call(same ? 'vsubRedirect' : 'vsubPopup', resolved);
      return null;
    }
    return typeof realOpen === 'function' ? realOpen.apply(window, arguments) : null;
  };

  document.addEventListener('click', function (ev) {
    var a = ev.target && ev.target.closest ? ev.target.closest('a[href], area[href]') : null;
    if (!a || !a.href || !otherSite(a.href)) return;
    if (isPopupLink(a) && !allowedRedirectHost(a.href)) {
      stop(ev, a, 'vsubPopup');
      return;
    }
    if ((ev.isTrusted === false && !allowedRedirectHost(a.href)) || suspicious(a)) {
      stop(ev, a);
      return;
    }
    if (ev.isTrusted !== false) {
      try {
        var href = new URL(a.href, location.href).href;
        lastTapEv = ev;
        lastTapHref = href;
        call('vsubTap', { href: href, t: Date.now() });
      } catch (e) {}
    }
  }, true);

  document.addEventListener('click', function (ev) {
    if (ev.defaultPrevented) return;
    var a = ev.target && ev.target.closest ? ev.target.closest('a[href], area[href]') : null;
    if (!a || !a.href || !otherSite(a.href) || allowedRedirectHost(a.href)) return;
    try {
      var href = new URL(a.href, location.href).href;
      if (ev !== lastTapEv || href !== lastTapHref) {
        stop(ev, a);
      }
    } catch (e) {}
  }, false);
})();
''';

/// Stops app-scheme anchors in every frame even when ad blocking is disabled.
const kKeepNavigationInAppScript = r'''
(function () {
  if (window.__vsubInApp) return;
  window.__vsubInApp = true;
  function allowed(value) {
    try {
      return /^(https?|about|blob|data|javascript):$/.test(
        new URL(value, location.href).protocol);
    } catch (_) { return false; }
  }
  document.addEventListener('click', function (event) {
    var link = event.target && event.target.closest
      ? event.target.closest('a[href], area[href]') : null;
    if (link && !allowed(link.href)) {
      event.preventDefault();
      event.stopImmediatePropagation();
    }
  }, true);
  var open = window.open;
  window.open = function (url) {
    if (url && !allowed(url)) return null;
    return open.apply(window, arguments);
  };
})();
''';
