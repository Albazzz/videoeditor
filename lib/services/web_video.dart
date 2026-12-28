import 'ad_block.dart';

/// What the page script reports about the video the user is watching.
class WebVideo {
  const WebVideo({
    required this.src,
    required this.time,
    required this.paused,
    required this.duration,
    required this.page,
    required this.userAgent,
    this.cueCount = 0,
    this.area = 0,
    this.muted = false,
    this.elementId = '',
    this.description = '',
    this.gen = 0,
  });

  /// Stream URL (mp4 / m3u8). Empty or `blob:` when the site hides it.
  final String src;
  final double time;
  final bool paused;
  final double duration;

  /// URL of the frame that holds the video (used as Referer).
  final String page;
  final String userAgent, description;

  /// Subtitle lines the frame currently holds. Fewer than the app has means
  /// the frame was reloaded and needs them again.
  final int cueCount;

  /// On-screen size in square pixels; adverts in hidden frames show 0.
  final int area;
  final bool muted;
  final String elementId;
  final int gen;
  String get reportKey => elementId.isEmpty
      ? (gen == 0 ? src : '$src#$gen')
      : (gen == 0 ? '$elementId|$src' : '$elementId|$src#$gen');

  /// How likely this is the film rather than an advert or a preview:
  /// big on screen, playing, with sound and longer than two minutes.
  double get score =>
      (area + 1) *
      (paused ? 1 : 3) *
      (duration >= 120 ? 5 : 1) *
      (muted ? 0.3 : 1);

  bool get playable => src.startsWith('http');

  bool get isAdvertisement {
    final uri = Uri.tryParse(src);
    final frame = Uri.tryParse(page);
    if (isAdHost(uri?.host ?? '') || isAdHost(frame?.host ?? '')) return true;
    final path = uri?.path.toLowerCase() ?? '';
    return (path.contains('/thumbs/') && path.contains('preview')) ||
        RegExp(r'/(?:images|static/media)/mobile-[^/]+\.mp4$').hasMatch(path);
  }

  /// The film among several videos reporting at once. [keep] (the one
  /// subtitles are being made for or chosen by the user) stays chosen while it
  /// is on the page. When [keep] is empty, [prefer] still avoids jumping away
  /// from the currently watched film merely because it paused or buffered.
  static WebVideo? main(
    Iterable<WebVideo> videos, {
    String keep = '',
    String prefer = '',
  }) {
    final list = videos.where((v) => !v.isAdvertisement).toList();
    if (list.isEmpty) return null;
    if (keep.isNotEmpty) {
      for (final v in list) {
        if (v.reportKey == keep || v.src == keep) return v;
      }
    }
    WebVideo? best;
    for (final v in list) {
      if (best == null || v.score > best.score) best = v;
    }
    if (prefer.isNotEmpty) {
      final current = list.where((v) => v.reportKey == prefer).firstOrNull;
      if (current != null && best != null && best.reportKey != current.reportKey) {
        // Allow switching away only when upgrading from a pre-roll/hidden clip
        // to an actively playing main film (>= 120s), not because current paused.
        final upgrade =
            (current.duration > 0 &&
                current.duration < 120 &&
                best.duration >= 120 &&
                !best.paused) ||
            (current.area == 0 && best.area > 0 && !best.paused);
        if (!upgrade) return current;
      }
    }
    return best;
  }

  /// The browser's user agent as pages last reported it: films sent to the
  /// computer are fetched with it, like the phone fetches them.
  static String lastUserAgent = '';

  static WebVideo? fromMessage(Object? message) {
    if (message is! Map) return null;
    double num0(Object? v) => v is num && v.isFinite ? v.toDouble() : 0;
    final ua = '${message['ua'] ?? ''}';
    if (ua.isNotEmpty) lastUserAgent = ua;
    return WebVideo(
      src: '${message['src'] ?? ''}',
      time: num0(message['t']),
      paused: message['paused'] == true,
      duration: num0(message['dur']),
      page: '${message['page'] ?? ''}',
      description: '${message['description'] ?? ''}',
      userAgent: '${message['ua'] ?? ''}',
      cueCount: num0(message['n']).toInt(),
      area: num0(message['area']).toInt(),
      muted: message['muted'] == true,
      elementId: '${message['element'] ?? ''}',
      gen: num0(message['gen']).toInt(),
    );
  }

  /// Headers a server expects when the stream is fetched outside the page.
  Map<String, String> headers(String cookies) {
    // Frames written by script report "about:blank": no referer then.
    final origin = Uri.tryParse(page);
    final web =
        origin != null && origin.isScheme('http') ||
        origin != null && origin.isScheme('https');
    return {
      if (userAgent.isNotEmpty) 'User-Agent': userAgent,
      if (web) 'Referer': page,
      if (web) 'Origin': origin.origin,
      if (cookies.isNotEmpty) 'Cookie': cookies,
    };
  }
}

/// Injected into every frame. Finds the main <video>, reports its stream URL
/// and position four times a second, and accepts commands (speed, cues,
/// pause). Commands are relayed down into iframes because players often
/// live there.
///
/// Subtitles are drawn by the page itself, in a box laid over the video and
/// timed from the video's own clock, so they follow the player when the
/// page scrolls or resizes. A text track carries the same lines for the
/// system's full-screen player, where the page cannot draw.
const String kPageScript = r'''
(function () {
  if (window.__vsub) return;
  window.__vsub = true;
  var background = false;
  var bgSeq = -1;
  document.addEventListener('play', function (ev) {
    var target = ev.target;
    if (background && target && target.pause) {
      if (target.__vsubBgPausing) return;
      target.__vsubBgPausing = true;
      try {
        if (target.__vsubPrevMuted === undefined) target.__vsubPrevMuted = !!target.muted;
        target.muted = true;
        target.pause();
      } catch (e) {}
      setTimeout(function () { target.__vsubBgPausing = false; }, 120);
    }
  }, true);
  // On pages that feed the player through a blob, remember the playlist.
  var playlist = '', playlists = [];
  var frameId = Date.now().toString(36) + Math.random().toString(36).slice(2);
  var nextElement = 0, cueElement = '', cueSource = '';
  function elementId(v) {
    if (!v.__vsubId) v.__vsubId = frameId + ':' + (++nextElement);
    return v.__vsubId;
  }
  function genOf(v) { return v.__vsubGen || 0; }
  function elementById(id) {
    var list = document.querySelectorAll('video');
    for (var i = 0; i < list.length; i++) if (elementId(list[i]) === id) return list[i];
    return null;
  }
  function note(u) {
    try {
      u = new URL(u, location.href).href;
      if (/\.m3u8(\?|#|$)/i.test(u)) {
        var now = Date.now();
        var hit = false;
        for (var i = 0; i < playlists.length; i++) {
          if (playlists[i].u === u) { playlists[i].t = now; hit = true; break; }
        }
        if (!hit) playlists.push({ u: u, t: now });
        playlist = playlists.length === 1 ? u : '';
      }
    } catch (e) {}
  }
  document.addEventListener('emptied', function (ev) {
    var v = ev && ev.target;
    if (!v || v.tagName !== 'VIDEO') return;
    v.__vsubGen = (v.__vsubGen || 0) + 1;
    if (v === trackVideo || elementId(v) === cueElement) {
      cues = [];
      cueSource = '';
      cueElement = '';
      clearTrack();
      if (track) { track.mode = 'disabled'; track = null; trackVideo = null; }
      fullscreen = false;
      followFrames(null);
      shown = '';
      hide();
    }
    var cut = Date.now() - 2000;
    playlists = playlists.filter(function (x) { return x.t >= cut; });
    playlist = playlists.length === 1 ? playlists[0].u : '';
  }, true);
  var open = XMLHttpRequest.prototype.open;
  XMLHttpRequest.prototype.open = function (m, u) {
    note(u);
    return open.apply(this, arguments);
  };
  if (window.fetch) {
    var realFetch = window.fetch;
    window.fetch = function (r) {
      note(typeof r === 'string' ? r : r && r.url);
      return realFetch.apply(this, arguments);
    };
  }

  function pick() {
    var list = document.querySelectorAll('video'), best = null;
    for (var i = 0; i < list.length; i++) {
      var v = list[i];
      if (!best || (!v.paused && best.paused) ||
          (v.paused === best.paused && (v.duration || 0) > (best.duration || 0))) {
        best = v;
      }
    }
    return best;
  }

  // ---- subtitle lines, kept sorted by start time ----
  var cues = [], showSource = false;
  // Look chosen in the app: text size, height above the bottom of the
  // video (share of its height) and how dark the box behind is.
  var scale = 1, lift = 0.07, bg = 0.72;
  function sameStart(a, b) { return Math.abs(a - b) < 0.05; }
  function upsert(c) {
    for (var i = 0; i < cues.length; i++) {
      if (sameStart(cues[i].s, c.s)) { cues[i] = c; return; }
    }
    cues.push(c);
    cues.sort(function (a, b) { return a.s - b.s; });
  }
  function cueAt(t) {
    var lo = 0, hi = cues.length - 1, f = -1;
    while (lo <= hi) {
      var m = (lo + hi) >> 1;
      if (cues[m].s <= t) { f = m; lo = m + 1; } else { hi = m - 1; }
    }
    for (var i = f; i >= 0 && cues[i].s > t - 600; i--) {
      if (t < cues[i].e) return cues[i];
    }
    return null;
  }

  // ---- text track for the system full-screen player ----
  var track = null, trackVideo = null, fullscreen = false;
  function ensureTrack(v) {
    if (trackVideo !== v) {
      clearTrack();
      if (track) track.mode = 'disabled';
      trackVideo = v;
      track = v.addTextTrack('subtitles', 'Tiếng Việt', 'vi');
      var ownedTrack = track;
      fullscreen = !!v.webkitDisplayingFullscreen;
      track.mode = fullscreen ? 'showing' : 'hidden';
      v.addEventListener('webkitbeginfullscreen', function () {
        if (track !== ownedTrack || srcOf(v) !== cueSource) return;
        fullscreen = true;
        if (track) track.mode = 'showing';
      });
      v.addEventListener('webkitendfullscreen', function () {
        if (track !== ownedTrack) return;
        fullscreen = false;
        if (track) track.mode = 'hidden';
      });
      for (var i = 0; i < cues.length; i++) addTrackCue(cues[i]);
    }
    return track;
  }
  function addTrackCue(c) {
    if (!track) return;
    try {
      var list = track.cues;
      for (var i = list ? list.length - 1 : -1; i >= 0; i--) {
        if (sameStart(list[i].startTime, c.s)) track.removeCue(list[i]);
      }
      var Cue = window.VTTCue || window.TextTrackCue;
      track.addCue(new Cue(c.s, c.e, c.text));
    } catch (e) {}
  }
  function clearTrack() {
    if (!track) return;
    try {
      while (track.cues && track.cues.length) track.removeCue(track.cues[0]);
    } catch (e) {}
  }

  // ---- box drawn over the video ----
  var box = null, inner = null, main = null, orig = null, shown = '';
  var frameVideo = null, frameTime = null, frameRequest = null, needFrame = false;
  function followFrames(v) {
    if (frameVideo === v) return;
    if (frameVideo && frameRequest !== null && frameVideo.cancelVideoFrameCallback) {
      frameVideo.cancelVideoFrameCallback(frameRequest);
    }
    frameVideo = v;
    frameTime = null;
    frameRequest = null;
    needFrame = false;
    if (!v || !v.requestVideoFrameCallback) return;
    function presented(_, metadata) {
      if (frameVideo !== v) return;
      if (isFinite(metadata.mediaTime) &&
          (!v.seeking || Math.abs(metadata.mediaTime - v.currentTime) < 0.3)) {
        frameTime = metadata.mediaTime;
        needFrame = false;
      }
      frameRequest = v.requestVideoFrameCallback(presented);
    }
    frameRequest = v.requestVideoFrameCallback(presented);
  }
  ['timeupdate', 'seeking', 'seeked', 'waiting', 'stalled', 'playing', 'pause',
    'ratechange'].forEach(function (name) {
    document.addEventListener(name, function (ev) {
      if (!ev.target || ev.target.tagName !== 'VIDEO') return;
      if (name === 'seeking' && ev.target === frameVideo) {
        needFrame = needFrame || frameTime !== null;
        frameTime = null;
      }
      try { draw(); } catch (e) {}
    }, true);
  });
  function ensureBox() {
    if (box) return box;
    box = document.createElement('div');
    // Page translation leaves the subtitles (and their original line) alone.
    box.setAttribute('translate', 'no');
    box.setAttribute('style',
      'position:fixed;left:0;bottom:0;display:none;pointer-events:none;' +
      'z-index:2147483647;text-align:center;box-sizing:border-box;' +
      'padding:0 4%;margin:0;transform:none;');
    inner = document.createElement('div');
    inner.setAttribute('style',
      'display:inline-block;max-width:100%;' +
      'color:#fff;border-radius:6px;padding:.18em .55em;line-height:1.3;' +
      'font-family:-apple-system,system-ui,sans-serif;font-weight:500;' +
      'white-space:pre-wrap;');
    style();
    orig = document.createElement('div');
    orig.setAttribute('style', 'font-size:.72em;opacity:.8;display:none;');
    main = document.createElement('div');
    inner.appendChild(orig);
    inner.appendChild(main);
    box.appendChild(inner);
    return box;
  }
  function style() {
    if (!inner) return;
    inner.style.background = 'rgba(0,0,0,' + bg + ')';
    // Without a box, an outline keeps the text readable on bright scenes.
    inner.style.textShadow = bg > 0.05 ? '0 1px 2px #000' :
        '-1px -1px 0 #000,1px -1px 0 #000,-1px 1px 0 #000,1px 1px 0 #000,0 0 4px #000';
  }
  function hide() { if (box) box.style.display = 'none'; }
  function draw() {
    if (!cues.length) { followFrames(null); return hide(); }
    var v = cueElement ? elementById(cueElement) : pick();
    if (v && cueSource && srcOf(v) !== cueSource) {
      clearTrack();
      followFrames(null);
      return hide();
    }
    followFrames(v);
    var c = v && !v.seeking && !needFrame
        ? cueAt(frameTime === null ? (v.currentTime || 0) : frameTime)
        : null;
    if (!v || !c || fullscreen) return hide();
    var r = v.getBoundingClientRect();
    if (r.width < 60 || r.height < 40 || r.bottom < 0 || r.top > innerHeight) {
      return hide();
    }
    var b = ensureBox();
    // Inside the page's own full-screen element, or it would be hidden.
    var host = document.fullscreenElement || document.webkitFullscreenElement ||
        document.body || document.documentElement;
    if (b.parentNode !== host) host.appendChild(b);
    var key = c.text + '\n' + (showSource ? c.src : '');
    if (key !== shown) {
      shown = key;
      main.textContent = c.text;
      var extra = showSource && c.src && c.src !== c.text ? c.src : '';
      orig.textContent = extra;
      orig.style.display = extra ? 'block' : 'none';
    }
    var bottom = innerHeight - Math.min(r.bottom, innerHeight) + r.height * lift;
    var size = Math.min(28, r.width * 0.042, r.height * 0.075) * scale;
    b.style.fontSize = Math.max(10, size) + 'px';
    b.style.left = r.left + 'px';
    b.style.width = r.width + 'px';
    b.style.bottom = Math.max(0, bottom) + 'px';
    b.style.display = 'block';
  }
  // Ten times a second is plenty for subtitles and spares busy pages the
  // layout work of every animation frame; without lines it barely runs.
  (function loop() {
    // The system's full screen only shows the text track. Follow it from
    // the video itself: the events are missed when the track is made
    // after the video went full screen.
    try {
      if (track && trackVideo) {
        var fs = !!trackVideo.webkitDisplayingFullscreen;
        if (fs !== fullscreen) {
          fullscreen = fs;
          track.mode = fs ? 'showing' : 'hidden';
        }
      }
    } catch (e) {}
    try { draw(); } catch (e) {}
    setTimeout(loop, cues.length ? 100 : 500);
  })();

  function toCue(a) { return { s: a[0], e: a[1], text: a[2], src: a[3] || '' }; }

  // The address the app knows this frame's video by.
  function srcOf(v) {
    var src = v.currentSrc || v.src || '';
    if (!src) {
      var s = v.querySelector('source');
      if (s) src = s.src;
    }
    if ((!src || /^blob:/.test(src)) && document.querySelectorAll('video').length === 1) src = playlist || src;
    return src;
  }

  function handle(d) {
    if (d.__vsub === 'background') {
      if (typeof d.seq === 'number' && d.seq < bgSeq) return;
      if (typeof d.seq === 'number') bgSeq = d.seq;
      background = !!d.value;
      document.querySelectorAll('video,audio').forEach(function (m) {
        if (background) {
          if (m.__vsubPrevMuted === undefined) m.__vsubPrevMuted = !!m.muted;
          m.muted = true;
          if (!m.paused) m.pause();
        } else {
          if (m.__vsubPrevMuted !== undefined) {
            m.muted = !!m.__vsubPrevMuted;
            delete m.__vsubPrevMuted;
          }
        }
      });
    }
    var v = d.element ? elementById(d.element) : pick();
    // Pages often hold adverts in other frames: commands are for the one
    // video the app chose ("target"), except clearing, which is for all.
    var mine = (!d.element || (v && elementId(v) === d.element)) &&
        (!d.target || (v && srcOf(v) === d.target));
    try {
      if (!mine && d.__vsub !== 'clear' && d.__vsub !== 'opts') {
        // not ours
      } else if (d.__vsub === 'rate') { if (v) v.playbackRate = d.v; }
      else if (d.__vsub === 'pause') { if (v) v.pause(); }
      else if (d.__vsub === 'seek') { if (v && isFinite(d.t)) { v.currentTime = d.t; draw(); } }
      else if (d.__vsub === 'skip') { if (v && isFinite(d.by)) { v.currentTime = Math.max(0, (v.currentTime || 0) + d.by); draw(); } }
      else if (d.__vsub === 'opts') {
        showSource = !!d.showSource;
        if (typeof d.scale === 'number') scale = d.scale;
        if (typeof d.lift === 'number') lift = d.lift;
        if (typeof d.bg === 'number') bg = d.bg;
        style();
        shown = '';
        draw();
      }
      else if (d.__vsub === 'cue') {
        if (cueSource && (cueSource !== d.target || cueElement !== (d.element || ''))) {
          cues = []; clearTrack();
        }
        cueSource = d.target || ''; cueElement = d.element || '';
        var c = toCue(d.c);
        upsert(c);
        if (v) { ensureTrack(v); addTrackCue(c); }
        draw();
      } else if (d.__vsub === 'cues') {
        cueSource = d.target || ''; cueElement = d.element || '';
        cues = (d.list || []).map(toCue);
        cues.sort(function (a, b) { return a.s - b.s; });
        clearTrack();
        if (v) {
          ensureTrack(v);
          for (var i = 0; i < cues.length; i++) addTrackCue(cues[i]);
        }
        shown = '';
        draw();
      } else if (d.__vsub === 'clear') {
        cues = [];
        cueSource = ''; cueElement = '';
        clearTrack();
        followFrames(null);
        shown = '';
        hide();
      } else if (d.__vsub === 'frame') {
        if (mine && v && (v.videoWidth || 0) > 0 && (v.videoHeight || 0) > 0) {
          try {
            var maxW = d.maxW || 960;
            var vw = v.videoWidth, vh = v.videoHeight;
            var sc = vw > maxW ? (maxW / vw) : 1;
            var cw = Math.max(1, Math.round(vw * sc));
            var ch = Math.max(1, Math.round(vh * sc));
            var cv = document.createElement('canvas');
            cv.width = cw;
            cv.height = ch;
            var ctx = cv.getContext('2d');
            if (ctx) {
              ctx.drawImage(v, 0, 0, cw, ch);
              var img = cv.toDataURL('image/jpeg', 0.86);
              var vr = v.getBoundingClientRect();
              if (vr.width > 0 && vr.height > 0 && img && img.indexOf('data:image/') === 0) {
                if (window === window.top) {
                  if (window.flutter_inappwebview) {
                    window.flutter_inappwebview.callHandler('vsubFrame', {
                      seq: d.seq,
                      img: img,
                      vw: vw,
                      vh: vh,
                      x: innerWidth > 0 ? vr.left / innerWidth : 0,
                      y: innerHeight > 0 ? vr.top / innerHeight : 0,
                      w: innerWidth > 0 ? vr.width / innerWidth : 1,
                      h: innerHeight > 0 ? vr.height / innerHeight : 1
                    });
                  }
                } else {
                  window.parent.postMessage({
                    __vsubFrameRes: 1,
                    seq: d.seq,
                    img: img,
                    vw: vw,
                    vh: vh,
                    l: vr.left,
                    t: vr.top,
                    r: vr.right,
                    b: vr.bottom,
                    winW: innerWidth,
                    winH: innerHeight
                  }, '*');
                }
              }
            }
          } catch (e) {}
        }
      }
    } catch (e) {}
    var frames = document.querySelectorAll('iframe');
    for (var j = 0; j < frames.length; j++) {
      try { frames[j].contentWindow.postMessage(d, '*'); } catch (e) {}
    }
  }
  window.__vsubSend = handle;

  // ---- long press: the app shows its own link menu (like Chrome) ----
  // The web view's own lookup misses links wrapped around a picture
  // inside other boxes (film thumbnails), so remember what was touched.
  var touched = null;
  document.addEventListener('touchstart', function (ev) {
    touched = ev.target;
  }, { capture: true, passive: true });
  window.__vsubPressed = function () {
    var a = null, img = null;
    for (var n = touched; n && n.nodeType === 1; n = n.parentElement) {
      if (!img && n.tagName === 'IMG') img = n;
      if (n.tagName === 'A' && n.href) { a = n; break; }
    }
    if (!img && a && a.querySelector) img = a.querySelector('img');
    var text = a ? (a.innerText || a.textContent || a.title || '') : '';
    return JSON.stringify({
      href: a ? String(a.href) : '',
      text: String(text).trim().slice(0, 200),
      img: img ? String(img.currentSrc || img.src || '') : ''
    });
  };
  window.addEventListener('message', function (ev) {
    if (ev.data && ev.data.__vsub) { handle(ev.data); return; }
    if (!ev.data || !ev.data.__vsubFrameRes) return;
    var fd = ev.data;
    var allFrames = document.querySelectorAll('iframe');
    for (var fi = 0; fi < allFrames.length; fi++) {
      try {
        if (allFrames[fi].contentWindow !== ev.source) continue;
        var fr = allFrames[fi].getBoundingClientRect();
        var sx = fd.winW > 0 ? fr.width / fd.winW : 1;
        var sy = fd.winH > 0 ? fr.height / fd.winH : 1;
        var l = fr.left + fd.l * sx;
        var t = fr.top + fd.t * sy;
        var r = fr.left + fd.r * sx;
        var b = fr.top + fd.b * sy;
        if (window === window.top) {
          if (window.flutter_inappwebview) {
            window.flutter_inappwebview.callHandler('vsubFrame', {
              seq: fd.seq,
              img: fd.img,
              vw: fd.vw,
              vh: fd.vh,
              x: innerWidth > 0 ? l / innerWidth : 0,
              y: innerHeight > 0 ? t / innerHeight : 0,
              w: innerWidth > 0 ? (r - l) / innerWidth : 1,
              h: innerHeight > 0 ? (b - t) / innerHeight : 1
            });
          }
        } else {
          window.parent.postMessage({
            __vsubFrameRes: 1,
            seq: fd.seq,
            img: fd.img,
            vw: fd.vw,
            vh: fd.vh,
            l: l,
            t: t,
            r: r,
            b: b,
            winW: innerWidth,
            winH: innerHeight
          }, '*');
        }
        break;
      } catch (e) {}
    }
  });

  // On iPhone a video without "playsinline" jumps to the system's full
  // screen when it starts, where the page cannot draw subtitles. Keep it in
  // the page; turning the phone gives the big picture instead.
  function inline() {
    var all = document.getElementsByTagName('video');
    for (var k = 0; k < all.length; k++) {
      if (!all[k].hasAttribute('playsinline')) {
        all[k].setAttribute('playsinline', '');
        all[k].setAttribute('webkit-playsinline', '');
        all[k].playsInline = true;
      }
    }
  }
  document.addEventListener('DOMContentLoaded', inline);

  var pageDescription = '', metadataAt = 0, metadataUrl = '';
  function describePage() {
    var now = Date.now();
    if (metadataUrl === location.href && now - metadataAt < 3000) {
      return pageDescription;
    }
    metadataAt = now;
    metadataUrl = location.href;
    var credits = [], notes = [];
    function addName(name) {
      if (typeof name !== 'string') return;
      name = name.trim();
      if (name && name.length <= 80 && !/[<>\/\n\r]/.test(name) && credits.indexOf(name) < 0) {
        credits.push(name);
      }
    }
    function actors(data) {
      if (!data) return;
      if (Array.isArray(data)) return data.slice(0, 40).forEach(actors);
      if (Array.isArray(data['@graph'])) data['@graph'].slice(0, 40).forEach(actors);
      if (data.actor) {
        [].concat(data.actor).slice(0, 20).forEach(function (credit) {
          addName(typeof credit === 'string' ? credit : (credit && credit.name));
        });
      }
    }
    try {
      document.querySelectorAll('meta[property="video:actor"]').forEach(function (m) {
        addName(m.content);
      });
      Array.from(document.querySelectorAll('script[type="application/ld+json"]')).slice(0, 12)
        .forEach(function (s) {
          try {
            if (s.textContent.length <= 150000) actors(JSON.parse(s.textContent));
          } catch (e) {}
        });
      document.querySelectorAll('meta[property="og:description"],meta[name="description"],meta[name="keywords"]').forEach(function (m) {
        if (m.content && notes.indexOf(m.content) < 0) notes.push(m.content);
      });
    } catch (e) {}
    pageDescription = (credits.length ? 'Diễn viên: ' + credits.slice(0, 12).join(', ') + '\n' : '') +
        notes.join(' ');
    return (pageDescription = pageDescription.slice(0, 1200));
  }
  window.__vsubDescribePage = describePage;

  setInterval(function () {
    inline();
    if (!window.flutter_inappwebview) return;
    var videos = document.querySelectorAll('video');
    for (var vi = 0; vi < videos.length; vi++) {
    var v = videos[vi];
    var src = srcOf(v);
    if (!src) continue;
    // How much of the video can be seen: a hidden or tiny frame (adverts)
    // shows little or nothing.
    var r = v.getBoundingClientRect();
    var w = Math.max(0, Math.min(r.right, innerWidth) - Math.max(r.left, 0));
    var h = Math.max(0, Math.min(r.bottom, innerHeight) - Math.max(r.top, 0));
    try {
      window.flutter_inappwebview.callHandler('vsub', {
        src: src,
        element: elementId(v),
        gen: genOf(v),
        t: v.currentTime || 0,
        paused: v.paused,
        dur: isFinite(v.duration) ? v.duration : 0,
        page: location.href,
        ua: navigator.userAgent,
        description: describePage(),
        n: (!cueSource || cueSource === src) && (!cueElement || cueElement === elementId(v)) ? cues.length : 0,
        area: Math.round(w * h),
        muted: !!v.muted
      });
    } catch (e) {}
    }
  }, 250);
})();
''';
