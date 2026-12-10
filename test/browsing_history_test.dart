import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:video/services/browser_tabs.dart';
import 'package:video/services/browsing_history.dart';

void main() {
  test('every page is kept across launches, newest first', () async {
    final dir = await Directory.systemTemp.createTemp('history');
    addTearDown(() => dir.delete(recursive: true));
    final file = File('${dir.path}/h.json');
    final history = BrowsingHistory(file: file);
    await history.add('https://www.google.com/');
    await history.add('https://phim.example/1', title: 'Phim 1');
    await history.add('https://phim.example/1'); // a reload: same visit
    await history.add('about:blank');
    await history.add('https://phim.example/2');
    await history.setTitle('https://phim.example/2', 'Phim 2');
    expect(history.entries.value.map((e) => e.title), ['Phim 2', 'Phim 1', '']);
    await history.flush();

    // The app was closed and opened again.
    final again = BrowsingHistory(file: file);
    await again.load();
    expect(again.entries.value.map((e) => e.url), [
      'https://phim.example/2',
      'https://phim.example/1',
      'https://www.google.com/',
    ]);
    expect(again.entries.value.where((e) => e.matches('phim 1')), hasLength(1));
    await again.remove(again.entries.value.last);
    expect(again.entries.value, hasLength(2));
    await again.clear();
    expect(BrowsingHistory(file: file).entries.value, isEmpty);
  });

  test(
    'going back to a page or a search moves it up, never twice a day',
    () async {
      final dir = await Directory.systemTemp.createTemp('history2');
      addTearDown(() => dir.delete(recursive: true));
      final history = BrowsingHistory(file: File('${dir.path}/h.json'));
      await history.add('https://www.google.com/', title: 'Google');
      await history.add(
        'https://www.google.com/search?q=ab&ei=111&ved=x',
        title: 'ab - Google',
      );
      await history.add('https://phim.example/1', title: 'Phim 1');
      // Reopened later: Google again and the same search with new numbers.
      await history.add('https://www.google.com/');
      await history.add('https://www.google.com/search?q=AB&ei=222&sa=y');
      expect(history.entries.value.map((e) => e.title), [
        'ab - Google',
        'Google',
        'Phim 1',
      ]);
    },
  );

  test('the tabs open last time come back', () {
    final raw = SavedTabs.encode([
      ('https://www.google.com/', 'Google'),
      ('https://phim.example/7', 'Phim 7'),
      ('about:blank', ''),
    ], 1);
    final (tabs, selected) = SavedTabs.decode(raw)!;
    expect(tabs.map((t) => t.$1), [
      'https://www.google.com/',
      'https://phim.example/7',
    ]);
    final browser = BrowserTabs(homeUrl: 'https://www.google.com/')
      ..restore(tabs, selected);
    expect(browser.tabs, hasLength(2));
    expect(browser.selected.url, 'https://phim.example/7');
    expect(browser.selected.label, 'Phim 7');
    expect(SavedTabs.decode('rác'), isNull);
  });
}
