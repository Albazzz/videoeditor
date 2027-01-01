import { readFileSync } from 'node:fs';
import { runInNewContext } from 'node:vm';
import { test } from 'node:test';
import assert from 'node:assert/strict';

const dart = readFileSync(new URL('../lib/services/web_navigation.dart', import.meta.url), 'utf8');
const script = dart.split("const kKeepNavigationInAppScript = r'''")[1].split("''';")[0];
const redirectScript = dart.split("const String kRedirectBlockScript = r'''")[1].split("''';")[0];

function page() {
  const opened = [], listeners = [];
  const window = { open: (...args) => { opened.push(args); return 'window'; } };
  const context = {
    window, URL, location: { href: 'https://page.test/watch' },
    document: { addEventListener: (type, handler) => listeners.push(handler) },
  };
  runInNewContext(script, context);
  return { window, opened, listeners, context };
}

test('app links cannot propagate clicks or reach window.open', () => {
  const p = page();
  for (const href of ['intent://watch#Intent;scheme=test;end', 'market://app', 'youtube://watch']) {
    let prevented = false, stopped = false;
    p.listeners[0]({
      target: { closest: () => ({ href }) },
      preventDefault: () => { prevented = true; },
      stopImmediatePropagation: () => { stopped = true; },
    });
    assert.equal(prevented, true);
    assert.equal(stopped, true);
    assert.equal(p.window.open(href), null);
  }
  assert.equal(p.opened.length, 0);
});

test('ordinary links work and reinjection does not duplicate handlers', () => {
  const p = page();
  for (const href of ['https://page.test/next', '/episode/2', '#player', 'javascript:void(0)']) {
    p.listeners[0]({
      target: { closest: () => ({ href }) },
      preventDefault: () => assert.fail('Web links must remain usable'),
      stopImmediatePropagation: () => assert.fail('Web links must propagate'),
    });
  }
  assert.equal(p.window.open('https://page.test/next', '_blank'), 'window');
  assert.deepEqual(p.opened, [['https://page.test/next', '_blank']]);
  runInNewContext(script, p.context);
  assert.equal(p.listeners.length, 1);
});

function redirectEnv({ innerWidth = 400, innerHeight = 800, players = [], openImpl } = {}) {
  const calls = [], listeners = [], opened = [];
  const window = {
    innerWidth,
    innerHeight,
    open: openImpl || ((...args) => { opened.push(args); return 'win'; }),
    flutter_inappwebview: { callHandler: (name, arg) => calls.push({ name, arg }) },
  };
  const document = {
    body: { nodeType: 1 },
    documentElement: { nodeType: 1 },
    addEventListener: (type, handler, capture) => listeners.push({ handler, capture: Boolean(capture) }),
    querySelectorAll: (sel) => (sel.includes('video') ? players : []),
  };
  runInNewContext(redirectScript, {
    window,
    document,
    URL,
    location: { href: 'https://phim.test/watch/1', hostname: 'phim.test' },
    innerWidth,
    innerHeight,
    getComputedStyle: (el) => el._cs || { opacity: '1', visibility: 'visible', display: 'block', position: 'static', backgroundImage: 'none' },
  });
  return {
    calls,
    opened,
    window,
    handler: listeners[0].handler,
    bubbleHandler: listeners[1].handler,
  };
}

function fakeLink({ href, text = '', target = '', rect = { left: 10, top: 10, right: 110, bottom: 40, width: 100, height: 30 }, cs = {}, parent = null, images = [] }) {
  return {
    nodeType: 1,
    href,
    target,
    innerText: text,
    parentElement: parent,
    _cs: { opacity: '1', visibility: 'visible', display: 'block', position: 'static', backgroundImage: 'none', ...cs },
    getAttribute: (name) => (name === 'target' ? target : null),
    getBoundingClientRect: () => rect,
    querySelectorAll: () => images,
    closest: function () { return this; },
  };
}

test('kRedirectBlockScript stops transparent, blank overlay, and high-z video overlay links', () => {
  const videoRect = { left: 0, top: 50, right: 400, bottom: 300, width: 400, height: 250 };
  const env = redirectEnv({ players: [{ getBoundingClientRect: () => videoRect }] });

  const cases = [
    fakeLink({ href: 'https://ads.other/a', text: 'Watch', cs: { opacity: '0.02' } }),
    fakeLink({ href: 'https://ads.other/b', text: '', rect: { left: 0, top: 0, right: 400, bottom: 400, width: 400, height: 400 } }),
    fakeLink({
      href: 'https://ads.other/c',
      text: 'Play',
      rect: { left: 20, top: 80, right: 320, bottom: 260, width: 300, height: 180 },
      cs: { position: 'fixed', zIndex: '999999' },
    }),
  ];

  for (const link of cases) {
    let prevented = false, stopped = false;
    env.handler({
      isTrusted: true,
      target: link,
      preventDefault: () => { prevented = true; },
      stopPropagation: () => { stopped = true; },
      stopImmediatePropagation: () => {},
    });
    assert.equal(prevented, true);
    assert.equal(stopped, true);
  }
  assert.equal(env.calls.filter((c) => c.name === 'vsubRedirect').length, 3);
  assert.equal(env.calls.filter((c) => c.name === 'vsubTap').length, 0);
});

test('kRedirectBlockScript reports visible cross-site clicks and ignores same-site links', () => {
  const env = redirectEnv();
  const visible = fakeLink({ href: 'https://other.site/result', text: 'Open result' });
  let prevented = false;
  env.handler({
    isTrusted: true,
    target: visible,
    preventDefault: () => { prevented = true; },
    stopPropagation: () => {},
    stopImmediatePropagation: () => {},
  });
  assert.equal(prevented, false);
  assert.equal(env.calls.length, 1);
  assert.equal(env.calls[0].name, 'vsubTap');
  assert.equal(env.calls[0].arg.href, 'https://other.site/result');

  const sameSite = fakeLink({ href: 'https://phim.test/tap-2', text: '', cs: { opacity: '0' } });
  env.handler({
    isTrusted: true,
    target: sameSite,
    preventDefault: () => assert.fail('Same-site link must not be touched'),
    stopPropagation: () => {},
    stopImmediatePropagation: () => {},
  });
  assert.equal(env.calls.length, 1);
});

test('kRedirectBlockScript stops window.open popups, same-tab redirects, low-z video overlays, synthetic clicks, and href swaps', () => {
  const videoRect = { left: 0, top: 50, right: 400, bottom: 300, width: 400, height: 250 };
  const env = redirectEnv({ players: [{ getBoundingClientRect: () => videoRect }] });

  // 1. window.open to another site, about:blank, or _self is stopped; same-site & Google SSO pass.
  assert.equal(env.window.open('https://bcd.other/ad'), null);
  assert.equal(env.window.open('https://bcd.other/self', '_self'), null);
  assert.equal(env.window.open('about:blank'), null);
  assert.equal(env.window.open('https://phim.test/ep2', '_blank'), 'win');
  assert.equal(env.window.open('https://accounts.google.com/o/oauth2/auth', '_blank'), 'win');
  assert.equal(env.opened.length, 2);
  assert.deepEqual(
    env.calls.filter((c) => c.name === 'vsubPopup').map((c) => c.arg),
    ['https://bcd.other/ad', ''],
  );
  assert.deepEqual(
    env.calls.filter((c) => c.name === 'vsubRedirect').map((c) => c.arg),
    ['https://bcd.other/self'],
  );

  // 2. Low-z positioned overlay covering video, opacity 0.1, transparent text, and synthetic clicks are stopped.
  const traps = [
    fakeLink({
      href: 'https://bcd.other/lowz',
      text: 'Play',
      rect: { left: 0, top: 50, right: 400, bottom: 300, width: 400, height: 250 },
      cs: { position: 'absolute', zIndex: '1' },
    }),
    fakeLink({ href: 'https://bcd.other/op01', text: 'Click', cs: { opacity: '0.1' } }),
    fakeLink({
      href: 'https://bcd.other/trans',
      text: 'Hidden',
      rect: { left: 0, top: 0, right: 400, bottom: 400, width: 400, height: 400 },
      cs: { color: 'transparent' },
    }),
  ];
  for (const link of traps) {
    let prevented = false;
    env.handler({
      isTrusted: true,
      target: link,
      preventDefault: () => { prevented = true; },
      stopPropagation: () => {},
      stopImmediatePropagation: () => {},
    });
    assert.equal(prevented, true);
  }

  // Synthetic a.click() (isTrusted: false) to another site is stopped even if visible.
  let syntheticPrevented = false;
  env.handler({
    isTrusted: false,
    target: fakeLink({ href: 'https://bcd.other/synth', text: 'Open' }),
    preventDefault: () => { syntheticPrevented = true; },
    stopPropagation: () => {},
    stopImmediatePropagation: () => {},
  });
  assert.equal(syntheticPrevented, true);

  // Mid-click href swap from same-site to cross-site is caught in the bubble listener.
  const swapped = fakeLink({ href: 'https://phim.test/watch/2', text: 'Next' });
  let swapPrevented = false;
  const swapEv = {
    isTrusted: true,
    defaultPrevented: false,
    target: swapped,
    preventDefault: () => { swapPrevented = true; },
    stopPropagation: () => {},
    stopImmediatePropagation: () => {},
  };
  env.handler(swapEv);
  swapped.href = 'https://bcd.other/hijack';
  env.bubbleHandler(swapEv);
  assert.equal(swapPrevented, true);

  // 3. Cross-site <a target="_blank"> is stopped as vsubPopup even when visible; SSO login stays allowed.
  let blankPrevented = false;
  env.handler({
    isTrusted: true,
    target: fakeLink({ href: 'https://dadgah.org/4/abc', text: 'Play', target: '_blank' }),
    preventDefault: () => { blankPrevented = true; },
    stopPropagation: () => {},
    stopImmediatePropagation: () => {},
  });
  assert.equal(blankPrevented, true);
  assert.equal(
    env.calls.some((c) => c.name === 'vsubPopup' && c.arg === 'https://dadgah.org/4/abc'),
    true,
  );

  let ssoPrevented = false;
  env.handler({
    isTrusted: true,
    target: fakeLink({ href: 'https://accounts.google.com/o/oauth2/auth', text: 'Sign in', target: '_blank' }),
    preventDefault: () => { ssoPrevented = true; },
    stopPropagation: () => {},
    stopImmediatePropagation: () => {},
  });
  assert.equal(ssoPrevented, false);

  let fbSsoPrevented = false;
  env.handler({
    isTrusted: true,
    target: fakeLink({ href: 'https://www.facebook.com/v18.0/dialog/oauth?client_id=1', text: 'FB Login', target: '_blank' }),
    preventDefault: () => { fbSsoPrevented = true; },
    stopPropagation: () => {},
    stopImmediatePropagation: () => {},
  });
  assert.equal(fbSsoPrevented, false);
  assert.equal(env.window.open('https://m.facebook.com/login.php', '_blank'), 'win');

  for (const fbBad of [
    'https://l.facebook.com/l.php?u=https://bcd.other',
    'https://www.facebook.com/fanpage',
    'https://pixel.facebook.com/tr',
  ]) {
    assert.equal(env.window.open(fbBad), null);
    let fbBadPrevented = false;
    env.handler({
      isTrusted: true,
      target: fakeLink({ href: fbBad, text: 'Share', target: '_blank' }),
      preventDefault: () => { fbBadPrevented = true; },
      stopPropagation: () => {},
      stopImmediatePropagation: () => {},
    });
    assert.equal(fbBadPrevented, true);
  }

  // 4. CSS transform/clip hiding, 0.2 opacity, and 25%+ blank overlays are stopped.
  for (const hiddenTrap of [
    fakeLink({ href: 'https://bcd.other/t', text: 'Watch', cs: { transform: 'scale(0)' } }),
    fakeLink({ href: 'https://bcd.other/c', text: 'Watch', cs: { clipPath: 'inset(100%)' } }),
    fakeLink({ href: 'https://bcd.other/o', text: 'Watch', cs: { opacity: '0.2' } }),
  ]) {
    let blocked = false;
    env.handler({
      isTrusted: true,
      target: hiddenTrap,
      preventDefault: () => { blocked = true; },
      stopPropagation: () => {},
      stopImmediatePropagation: () => {},
    });
    assert.equal(blocked, true);
  }
});
