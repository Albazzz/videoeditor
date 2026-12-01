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

// Android does not let Dart cancel subframe navigation individually.
const kExternalAppFramePattern =
    r'(?i)^(?!(?:https?|about|blob|data|javascript):).*';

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
