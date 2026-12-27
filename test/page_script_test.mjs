// Run with: node --test test/page_script_test.mjs
import { readFileSync } from 'node:fs';
import { runInNewContext } from 'node:vm';
import { test } from 'node:test';
import assert from 'node:assert/strict';

const dart = readFileSync(new URL('../lib/services/web_video.dart', import.meta.url), 'utf8');
const script = dart.split("const String kPageScript = r'''")[1].split("''';")[0];

function page() {
  const videos = [video('https://cdn.test/a.mp4'), video('https://cdn.test/b.mp4')];
  const reports = [], intervals = [], timeouts = [];
  const window = {
    flutter_inappwebview: { callHandler: (_, report) => reports.push(report) },
    addEventListener() {},
    VTTCue: class {
      constructor(s, e, text) { this.startTime = s; this.endTime = e; this.text = text; }
    },
  };
  const listeners = {};
  function element() {
    return {
      style: {}, children: [], setAttribute() {},
      appendChild(child) { child.parentNode = this; this.children.push(child); },
    };
  }
  const document = {
    body: element(),
    createElement: element,
    querySelectorAll: (selector) =>
      selector === 'video' || selector === 'video,audio' ? videos : [],
    getElementsByTagName: () => videos,
    addEventListener(type, fn) { listeners[type] = fn; },
  };
  class XHR { open() {} }
  runInNewContext(script, {
    window, document, XMLHttpRequest: XHR, URL,
    location: { href: 'https://page.test/watch' },
    navigator: { userAgent: 'test' }, innerHeight: 800, innerWidth: 1200,
    setInterval: (fn) => intervals.push(fn), setTimeout: (fn) => timeouts.push(fn),
  });
  const report = () => { reports.length = 0; intervals[0](); return reports; };
  return { videos, window, listeners, report, document, draw: () => timeouts.shift()() };
}

function video(src) {
  const tracks = [];
  return {
    currentSrc: src, src, currentTime: 2, paused: false, duration: 100,
    tagName: 'VIDEO',
    muted: false, webkitDisplayingFullscreen: true, tracks,
    getBoundingClientRect: () => ({ left: 0, right: 640, top: 0, bottom: 360, width: 640, height: 360 }),
    hasAttribute: () => true, setAttribute() {}, addEventListener() {},
    addTextTrack() {
      const track = { cues: [], mode: '', addCue(c) { this.cues.push(c); },
        removeCue(c) { this.cues.splice(this.cues.indexOf(c), 1); } };
      tracks.push(track); return track;
    },
  };
}

test('every video is reported; subtitles target one exact element and source', () => {
  const p = page();
  const [a, b] = p.report();
  assert.notEqual(a.element, b.element);
  p.window.__vsubSend({ __vsub: 'cues', target: a.src, element: a.element,
    list: [[1, 3, 'Subtitle A', 'Original A']] });
  assert.equal(p.videos[0].tracks[0].cues[0].text, 'Subtitle A');
  assert.equal(p.videos[1].tracks.length, 0);
  assert.deepEqual(p.report().map(r => r.n), [1, 0]);
  p.window.__vsubSend({ __vsub: 'cues', target: b.src, element: b.element,
    list: [[1, 3, 'Subtitle B', 'Original B']] });
  assert.equal(p.videos[0].tracks[0].cues.length, 0);
  assert.equal(p.videos[0].tracks[0].mode, 'disabled');
  assert.equal(p.videos[1].tracks[0].cues[0].text, 'Subtitle B');
  assert.deepEqual(p.report().map(r => r.n), [0, 1]);
});

test('changing the source of an existing video hides and clears its old track', () => {
  const p = page();
  const [a] = p.report();
  p.window.__vsubSend({ __vsub: 'cues', target: a.src, element: a.element,
    list: [[1, 3, 'Subtitle A', 'Original A']] });
  p.videos[0].currentSrc = 'https://cdn.test/episode2.mp4';
  p.draw();
  assert.equal(p.videos[0].tracks[0].cues.length, 0);
  assert.equal(p.report()[0].n, 0);
  p.window.__vsubSend({ __vsub: 'cue', target: a.src, element: a.element,
    c: [3, 4, 'Late subtitle A', 'Original'] });
  assert.equal(p.videos[0].tracks[0].cues.length, 0);
});

test('emptied event on a reused blob video clears old cues and bumps gen', () => {
  const p = page();
  p.videos.pop();
  p.videos[0].src = 'blob:https://page.test/1';
  p.videos[0].currentSrc = 'blob:https://page.test/1';
  p.videos[0].tagName = 'VIDEO';
  const [a] = p.report();
  p.window.__vsubSend({ __vsub: 'cues', target: a.src, element: a.element,
    list: [[1, 3, 'Old film', 'Old']] });
  assert.equal(p.videos[0].tracks[0].cues.length, 1);
  p.listeners.emptied({ target: p.videos[0] });
  assert.equal(p.videos[0].tracks[0].cues.length, 0);
  const [after] = p.report();
  assert.equal(after.n, 0);
  assert.equal(after.gen, 1);
});

test('a long press finds the link around a thumbnail inside other boxes', () => {
  const p = page();
  const a = { nodeType: 1, tagName: 'A', href: 'https://page.test/film/7',
    innerText: '  Film   seven ', querySelector: () => null };
  const box = { nodeType: 1, tagName: 'DIV', parentElement: a };
  const img = { nodeType: 1, tagName: 'IMG', src: 'https://img.test/7.jpg', parentElement: box };
  p.listeners.touchstart({ target: img });
  const got = JSON.parse(p.window.__vsubPressed());
  assert.equal(got.href, 'https://page.test/film/7');
  assert.equal(got.img, 'https://img.test/7.jpg');
  assert.equal(got.text, 'Film   seven');
  p.listeners.touchstart({ target: { nodeType: 1, tagName: 'P', parentElement: null } });
  assert.equal(JSON.parse(p.window.__vsubPressed()).href, '');
});

const dartTr = readFileSync(new URL('../lib/services/page_translation.dart', import.meta.url), 'utf8');
const trScript = dartTr.split("const String kTranslateScript = r'''")[1].split("''';")[0];

function translatedPage(texts) {
  const el = (tag, parent = null) => ({
    nodeType: 1, tagName: tag, parentElement: parent, isContentEditable: false,
    getAttribute: () => null, classList: { contains: () => false },
    getBoundingClientRect: () => ({ top: 10, bottom: 30, width: 100, height: 20 }),
  });
  const body = el('BODY');
  const nodes = texts.map(([tag, value]) => ({ nodeType: 3, nodeValue: value, parentElement: el(tag, body) }));
  const calls = [];
  const window = {
    addEventListener() {},
    flutter_inappwebview: {
      callHandler: (name, data) => new Promise((resolve) => calls.push({ name, data, resolve })),
    },
  };
  const document = {
    body, title: 'Trang', documentElement: { lang: 'ja' },
    createTreeWalker: () => { let i = 0; return { nextNode: () => nodes[i++] || null }; },
  };
  runInNewContext(trScript, {
    window, document, WeakMap, location: { href: 'https://page.test/a' },
    innerHeight: 800, setTimeout: () => 1,
  });
  return { tr: window.__vsubTr, nodes, calls };
}

test('page translation: known text at once, the rest asked for, originals kept', async () => {
  const p = translatedPage([
    ['P', ' Hello world '], ['P', 'Xin chào bạn'], ['P', '123 456'],
    ['CODE', 'function x'], ['SPAN', '日本語'],
  ]);
  p.tr.start({ 'Hello world': 'Chào thế giới' });
  assert.equal(p.nodes[0].nodeValue, ' Chào thế giới ');
  assert.equal(p.calls.length, 1);
  assert.deepEqual([...p.calls[0].data.texts], ['日本語']);
  assert.equal(p.calls[0].data.lang, 'ja');
  p.calls[0].resolve({ '日本語': 'tiếng Nhật' });
  await new Promise((r) => setImmediate(r));
  assert.equal(p.nodes[4].nodeValue, 'tiếng Nhật');
  // Vietnamese, numbers and code are left alone.
  assert.equal(p.nodes[1].nodeValue, 'Xin chào bạn');
  assert.equal(p.nodes[3].nodeValue, 'function x');
  p.tr.show(false);
  assert.equal(p.nodes[0].nodeValue, ' Hello world ');
  p.tr.show(true);
  assert.equal(p.nodes[4].nodeValue, 'tiếng Nhật');
  p.tr.stop();
  assert.equal(p.nodes[4].nodeValue, '日本語');
  assert.equal(p.nodes[0].nodeValue, ' Hello world ');
});


test('page translation retry keeps successful text and retries exhausted failures', async () => {
  const p = translatedPage([['P', 'Hello'], ['P', 'World']]);
  p.tr.start({ Hello: 'Chào' });
  assert.equal(p.calls.length, 1);
  p.calls[0].resolve({});
  await new Promise((r) => setImmediate(r));
  assert.equal(p.calls.length, 2);
  p.calls[1].resolve({});
  await new Promise((r) => setImmediate(r));
  assert.equal(p.calls.length, 2);
  p.tr.retry();
  assert.equal(p.calls.length, 3);
  assert.deepEqual([...p.calls[2].data.texts], ['World']);
  p.calls[2].resolve({ World: 'Thế giới' });
  await new Promise((r) => setImmediate(r));
  assert.equal(p.nodes[0].nodeValue, 'Chào');
  assert.equal(p.nodes[1].nodeValue, 'Thế giới');
  p.tr.stop();
  p.tr.start({});
  assert.deepEqual([...p.calls[3].data.texts], ['Hello', 'World']);
});

test('restarting page translation ignores responses from the old source', async () => {
  const p = translatedPage([['P', 'Hello']]);
  p.tr.start({});
  p.tr.stop();
  p.tr.start({});
  assert.equal(p.calls.length, 2);
  p.calls[0].resolve({ Hello: 'Bản dịch cũ' });
  await new Promise((r) => setImmediate(r));
  assert.equal(p.nodes[0].nodeValue, 'Hello');
  p.calls[1].resolve({ Hello: 'Bản dịch mới' });
  await new Promise((r) => setImmediate(r));
  assert.equal(p.nodes[0].nodeValue, 'Bản dịch mới');
});

// A page of three blocks, 100 px apart, that can be drawn on.
function pickPage() {
  const listeners = {};
  const box = (i) => ({ top: i * 100, bottom: i * 100 + 20, left: 0, right: 200, width: 200, height: 20 });
  const make = (tag, parent) => ({
    nodeType: 1, tagName: tag, parentElement: parent, style: {}, isContentEditable: false,
    getAttribute: () => null, setAttribute() {}, classList: { contains: () => false },
    appendChild() {}, remove() { document.sheet = null; }, setPointerCapture() {},
    addEventListener(name, f) { listeners[name] = f; },
  });
  const body = make('BODY', null);
  const nodes = ['First line', 'Second line', 'Dòng thứ ba'].map((value, i) => {
    const el = Object.assign(make('P', body), { textContent: value, getBoundingClientRect: () => box(i) });
    return { nodeType: 3, nodeValue: value, parentElement: el, at: i };
  });
  const calls = [];
  const window = {
    addEventListener() {},
    flutter_inappwebview: { callHandler: (name, data) => new Promise((resolve) => calls.push({ data, resolve })) },
  };
  const document = {
    body, title: 'Trang', sheet: null,
    documentElement: { lang: 'en', appendChild(el) { document.sheet = el; } },
    createElement: (tag) => make(tag.toUpperCase(), null),
    createRange: () => { let n; return { selectNodeContents(x) { n = x; }, getClientRects: () => [box(n.at)] }; },
    elementFromPoint: (x, y) => (nodes[Math.floor(y / 100)] || { parentElement: body }).parentElement,
    createTreeWalker: (root) => {
      const list = nodes.filter((n) => root === body || n.parentElement === root);
      let i = 0; return { nextNode: () => list[i++] || null };
    },
  };
  runInNewContext(trScript, {
    window, document, WeakMap, location: { href: 'https://page.test/a' },
    getComputedStyle: () => ({ display: 'block' }), innerHeight: 800, setTimeout: () => 1,
  });
  const drag = (x1, y1, x2, y2) => {
    const e = (x, y) => ({ clientX: x, clientY: y, pointerId: 1, preventDefault() {} });
    window.__vsubTr.pick();
    listeners.pointerdown(e(x1, y1)); listeners.pointermove(e(x2, y2)); listeners.pointerup(e(x2, y2));
  };
  return { tr: window.__vsubTr, nodes, calls, drag, document };
}
const settle = () => new Promise((r) => setImmediate(r));

test('region translation: only the text in the box is asked for and changed', async () => {
  const p = pickPage();
  p.drag(5, 95, 150, 130);
  assert.equal(p.document.sheet, null);
  assert.equal(p.calls.length, 1);
  assert.equal(p.calls[0].data.picked, 1);
  p.calls[0].resolve({});
  await settle();
  assert.deepEqual([...p.calls[1].data.texts], ['Second line']);
  p.calls[1].resolve({ 'Second line': 'Dòng hai' });
  await settle();
  assert.deepEqual(p.nodes.map((n) => n.nodeValue), ['First line', 'Dòng hai', 'Dòng thứ ba']);
  // Another part, by a tap, while the original is shown: both turn Vietnamese.
  p.tr.show(false);
  assert.equal(p.nodes[1].nodeValue, 'Second line');
  p.drag(20, 10, 22, 11);
  p.calls[2].resolve({});
  await settle();
  assert.deepEqual([...p.calls[3].data.texts], ['First line']);
  p.calls[3].resolve({ 'First line': 'Dòng một' });
  await settle();
  assert.deepEqual(p.nodes.map((n) => n.nodeValue), ['Dòng một', 'Dòng hai', 'Dòng thứ ba']);
  p.tr.stop();
  assert.deepEqual(p.nodes.map((n) => n.nodeValue), ['First line', 'Second line', 'Dòng thứ ba']);
});

test('region translation: nothing to translate, or cancelled, leaves the page alone', async () => {
  const p = pickPage();
  p.drag(5, 195, 150, 230);
  assert.equal(p.calls[0].data.picked, 0);
  p.calls[0].resolve({});
  await settle();
  assert.equal(p.calls.length, 1);
  p.tr.pick();
  assert.ok(p.document.sheet);
  p.tr.cancelPick();
  assert.equal(p.document.sheet, null);
  // The whole page can still be translated afterwards.
  p.tr.start({});
  assert.deepEqual([...p.calls[1].data.texts], ['First line', 'Second line']);
});

test('background seq ignores stale foreground flips and restores mute without auto-play', () => {
  const p = page();
  p.videos[0].pause = function () { this.paused = true; };
  p.videos[1].muted = true;
  p.videos[1].pause = function () { this.paused = true; };
  // Tab goes background (seq 2), stale foreground (seq 1) must be ignored.
  p.window.__vsubSend({ __vsub: 'background', value: true, seq: 2 });
  assert.equal(p.videos[0].paused, true);
  assert.equal(p.videos[0].muted, true);
  assert.equal(p.videos[1].paused, true);
  p.window.__vsubSend({ __vsub: 'background', value: false, seq: 1 });
  // Stale seq=1 did not restore mute or unpause.
  assert.equal(p.videos[0].muted, true);
  assert.equal(p.videos[0].paused, true);
  // Site autoplay attempt while backgrounded is blocked cleanly.
  p.videos[0].paused = false;
  p.listeners.play({ target: p.videos[0] });
  assert.equal(p.videos[0].paused, true);
  // Current foreground (seq 3) restores original muted state without auto-playing!
  p.window.__vsubSend({ __vsub: 'background', value: false, seq: 3 });
  assert.equal(p.videos[0].muted, false);
  assert.equal(p.videos[1].muted, true);
  assert.equal(p.videos[0].paused, true);
});

test('seek and seeked immediately refresh or clear displayed cue in silence gap', () => {
  const p = page();
  const [a] = p.report();
  p.videos[0].paused = true;
  p.videos[0].webkitDisplayingFullscreen = false;
  p.window.__vsubSend({
    __vsub: 'cues',
    target: a.src,
    element: a.element,
    list: [
      [1, 3, 'First', 'Src1'],
      [10, 12, 'Second', 'Src2'],
    ],
  });
  // Seek to active cue at 11s -> drawn immediately without waiting for timer.
  p.window.__vsubSend({ __vsub: 'seek', target: a.src, element: a.element, t: 11 });
  assert.equal(p.videos[0].currentTime, 11);
  const box = p.document.body.children[0];
  assert.equal(box.children[0].children[1].textContent, 'Second');
  // Seek into silence gap (5s) -> clears immediately on seek & seeked.
  p.window.__vsubSend({ __vsub: 'seek', target: a.src, element: a.element, t: 5 });
  p.listeners.seeked({ target: p.videos[0] });
  assert.equal(p.videos[0].currentTime, 5);
  assert.equal(box.style.display, 'none');
});

test('subtitles wait for the presented frame during buffering and after seeking', () => {
  const p = page();
  const [a] = p.report();
  const [v] = p.videos;
  v.webkitDisplayingFullscreen = false;
  let frame;
  v.requestVideoFrameCallback = (callback) => { frame = callback; return 1; };
  p.window.__vsubSend({
    __vsub: 'cues', target: a.src, element: a.element,
    list: [[1, 3, 'Before', ''], [10, 12, 'After', '']],
  });
  frame(0, { mediaTime: 2 });
  const box = p.document.body.children[0];
  const text = box.children[0].children[1];
  v.currentTime = 11;
  p.listeners.waiting({ target: v });
  assert.equal(text.textContent, 'Before');
  v.seeking = true;
  p.listeners.seeking({ target: v });
  assert.equal(box.style.display, 'none');
  v.seeking = false;
  p.listeners.seeked({ target: v });
  assert.equal(box.style.display, 'none');
  frame(0, { mediaTime: 11 });
  p.draw();
  assert.equal(box.style.display, 'block');
  assert.equal(text.textContent, 'After');
});
