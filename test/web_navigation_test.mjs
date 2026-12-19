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

function redirectEnv({ innerWidth = 400, innerHeight = 800, players = [] } = {}) {
  const calls = [], listeners = [];
  const window = {
    innerWidth,
    innerHeight,
    flutter_inappwebview: { callHandler: (name, arg) => calls.push({ name, arg }) },
  };
  const document = {
    body: { nodeType: 1 },
    documentElement: { nodeType: 1 },
    addEventListener: (type, handler) => listeners.push(handler),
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
  return { calls, handler: listeners[0] };
}

function fakeLink({ href, text = '', rect = { left: 10, top: 10, right: 110, bottom: 40, width: 100, height: 30 }, cs = {}, parent = null, images = [] }) {
  return {
    nodeType: 1,
    href,
    innerText: text,
    parentElement: parent,
    _cs: { opacity: '1', visibility: 'visible', display: 'block', position: 'static', backgroundImage: 'none', ...cs },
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
