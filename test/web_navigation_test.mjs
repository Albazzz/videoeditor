import { readFileSync } from 'node:fs';
import { runInNewContext } from 'node:vm';
import { test } from 'node:test';
import assert from 'node:assert/strict';

const dart = readFileSync(new URL('../lib/services/web_navigation.dart', import.meta.url), 'utf8');
const script = dart.split("const kKeepNavigationInAppScript = r'''")[1].split("''';")[0];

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
