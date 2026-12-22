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

/// Hosts always allowed when redirecting in the main frame (SSO logins).
const kBuiltinAllowedRedirectHosts = <String>[
  'accounts.google.com',
  'appleid.apple.com',
  'facebook.com',
];

bool _isBuiltinAllowedHost(String host) {
  final h = host.toLowerCase();
  for (final d in kBuiltinAllowedRedirectHosts) {
    if (h == d || h.endsWith('.$d')) return true;
  }
  return false;
}

/// Decides whether a main-frame navigation inside the active tab should stay
/// allowed or be blocked as an unwanted cross-site redirect.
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
  if (page != null && page.host.isNotEmpty && targetSite == siteOf(page.host)) {
    return NavVerdict.allow;
  }

  // 2. Known advert hosts are always blocked.
  if (isAdHost(targetHost)) return NavVerdict.block;

  // 3. History navigation, reload, trusted login flows, or session whitelist.
  if (type == NavigationType.BACK_FORWARD ||
      type == NavigationType.RELOAD ||
      _isBuiltinAllowedHost(targetHost) ||
      allowedSites.contains(targetSite)) {
    return NavVerdict.allow;
  }

  // 4. Child frames must not hijack the top page to another site.
  if (!fromMainFrame) return NavVerdict.block;

  // 5. Explicit user action: iOS LINK_ACTIVATED (invisible links were already
  // stopped by JS before reaching navigation), form submit, or Android gesture
  // paired with a recent visible link tap.
  if (type == NavigationType.LINK_ACTIVATED ||
      type == NavigationType.FORM_SUBMITTED ||
      type == NavigationType.FORM_RESUBMITTED) {
    return NavVerdict.allow;
  }
  if (type == null && hasGesture == true && recentVisibleTap) {
    return NavVerdict.allow;
  }

  // 6. Redirect chain shortly after an app-initiated load or allowed step.
  if (trusted) return NavVerdict.allow;

  // 7. Everything else (scripted location switches, meta refresh, etc.).
  return NavVerdict.block;
}

// Android does not let Dart cancel subframe navigation individually.
const kExternalAppFramePattern =
    r'(?i)^(?!(?:https?|about|blob|data|javascript):).*';

/// Stops invisible overlay links to other sites and reports real visible link
/// taps (`vsubTap`) so native navigation filtering can distinguish user intent.
const String kRedirectBlockScript = r'''
(function () {
  if (window.__vsubRedirect) return;
  window.__vsubRedirect = true;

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
  function isHiddenOrTransparent(el) {
    var opacity = 1;
    for (var cur = el; cur && cur.nodeType === 1; cur = cur.parentElement) {
      var cs = styleOf(cur);
      if (cs.display === 'none' || cs.visibility === 'hidden' || cs.visibility === 'collapse') {
        return true;
      }
      if (cs.opacity !== undefined && cs.opacity !== '') {
        var o = parseFloat(cs.opacity);
        if (!isNaN(o)) opacity *= o;
      }
      if (opacity < 0.1) return true;
    }
    return false;
  }
  function hasVisibleContent(a) {
    if ((a.innerText || a.textContent || '').trim().length > 0) return true;
    var cs = styleOf(a);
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
    if (w * h <= 0.4 * vw * vh) return false;
    return !hasVisibleContent(a);
  }
  function isHighZOverlayOnVideo(a, r) {
    var highZ = false;
    var docBody = typeof document !== 'undefined' ? document.body : null;
    var docRoot = typeof document !== 'undefined' ? document.documentElement : null;
    for (var cur = a; cur && cur.nodeType === 1 && cur !== docBody && cur !== docRoot; cur = cur.parentElement) {
      var cs = styleOf(cur);
      if (cs.position === 'fixed' || cs.position === 'absolute') {
        var z = parseInt(cs.zIndex, 10);
        if (!isNaN(z) && z >= 100) {
          highZ = true;
          break;
        }
      }
    }
    if (!highZ || !document.querySelectorAll) return false;
    var players = document.querySelectorAll('video, iframe');
    for (var i = 0; i < players.length; i++) {
      var pr = rectOf(players[i]);
      if (pr.width >= 100 && pr.height >= 80 && rectsOverlap(r, pr)) {
        return true;
      }
    }
    return false;
  }
  function suspicious(a) {
    if (isHiddenOrTransparent(a)) return true;
    var r = rectOf(a);
    if (coversLargeBlankArea(a, r)) return true;
    if (isHighZOverlayOnVideo(a, r)) return true;
    return false;
  }

  document.addEventListener('click', function (ev) {
    var a = ev.target && ev.target.closest ? ev.target.closest('a[href], area[href]') : null;
    if (!a || !a.href || !otherSite(a.href)) return;
    if (suspicious(a)) {
      ev.preventDefault();
      if (ev.stopPropagation) ev.stopPropagation();
      if (ev.stopImmediatePropagation) ev.stopImmediatePropagation();
      if (a.style) a.style.pointerEvents = 'none';
      call('vsubRedirect', String(a.href));
      return;
    }
    if (ev.isTrusted !== false) {
      try {
        call('vsubTap', { href: new URL(a.href, location.href).href, t: Date.now() });
      } catch (e) {}
    }
  }, true);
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
