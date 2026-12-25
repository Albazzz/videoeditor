import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video/screens/saved_pages_screen.dart';
import 'package:video/screens/subtitle_library_screen.dart';
import 'package:video/services/bookmarks.dart';
import 'package:video/services/browser_tabs.dart';
import 'package:video/services/retained_audio.dart';
import 'package:video/services/subtitle_store.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    Bookmarks.resetForTest();
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
  });

  group('live web views', () {
    void plan(LiveTabs live, BrowserTabs tabs, [Set<int> busy = const {}]) =>
        live.plan(tabs.tabs, tabs.selected.id, busyElsewhere: busy.contains);
    List<int> liveIds(LiveTabs live, BrowserTabs tabs) => [
      for (final t in tabs.tabs)
        if (live.isLive(t.id)) t.id,
    ];

    test('many pages opened at once do not all load', () {
      final tabs = BrowserTabs(homeUrl: 'https://home');
      final live = LiveTabs();
      for (var i = 0; i < 9; i++) {
        tabs.add(url: 'https://p/$i', select: false);
      }
      plan(live, tabs);
      expect(liveIds(live, tabs), [0, 1, 2, 3]);
      // The film of tab 2 is being made: its page gives way to a waiting one.
      plan(live, tabs, {2});
      expect(liveIds(live, tabs), [0, 1, 3, 4]);
      expect(tabs.tabs[2].restored, isTrue);
    });

    test('the tab not looked at for longest sleeps and wakes where it was', () {
      final tabs = BrowserTabs(homeUrl: 'https://home');
      final live = LiveTabs(limit: 2);
      plan(live, tabs);
      tabs.update(0, url: 'https://home/xem');
      tabs.add(url: 'https://a');
      plan(live, tabs);
      tabs.add(url: 'https://b');
      plan(live, tabs);
      expect(liveIds(live, tabs), [1, 2]);
      tabs.select(0);
      plan(live, tabs);
      expect(liveIds(live, tabs), [0, 2]);
      expect(tabs.selected.initialUrl, 'https://home/xem');
    });

    test('a page opened to begin a film still loads by itself later', () {
      final tabs = BrowserTabs(homeUrl: 'https://home');
      final live = LiveTabs(limit: 2);
      bool waiting(BrowserTab t) => t.id == 1 || t.id == 2;
      void go(Set<int> busy) => live.plan(
        tabs.tabs,
        tabs.selected.id,
        busyElsewhere: busy.contains,
        waiting: waiting,
      );
      tabs.add(url: 'https://1', select: false);
      go({});
      tabs.add(url: 'https://2');
      go({});
      // The home page gave way, not the page still to begin.
      expect(liveIds(live, tabs), [1, 2]);
      tabs.add(url: 'https://3');
      go({});
      expect(liveIds(live, tabs), [2, 3]);
      expect(tabs.tabs[1].restored, isFalse);
      go({2});
      expect(liveIds(live, tabs), [1, 3]);
    });

    test('a window opened by a page is never kept waiting', () {
      final tabs = BrowserTabs(homeUrl: 'https://home');
      final live = LiveTabs(limit: 2);
      tabs.add(url: 'https://a');
      plan(live, tabs);
      tabs.add(url: 'https://pop', windowId: 5, select: false);
      plan(live, tabs, {0});
      expect(liveIds(live, tabs), [1, 2]);
    });
  });

  test('audio sizes are not counted file by file again', () async {
    final dir = await Directory.systemTemp.createTemp('vsub_sizes_');
    addTearDown(() => dir.delete(recursive: true));
    final key = sha256.convert(utf8.encode('film')).toString();
    final run = Directory('${dir.path}/$key/session_a/g1')
      ..createSync(recursive: true);
    File('${dir.path}/$key/session_a/audio.json').writeAsStringSync(
      jsonEncode({'videoId': 'film', 'title': 'Phim', 'updated': 1}),
    );
    for (var i = 0; i < 700; i++) {
      File(
        '${run.path}/c_${'$i'.padLeft(4, '0')}.wav',
      ).writeAsBytesSync(List.filled(100, 0));
    }
    // An hour ago: nobody writes there any more.
    final old = DateTime.now().subtract(const Duration(hours: 1));
    await Process.run('powershell', [
      '-NoProfile',
      '-Command',
      "(Get-Item '${run.path}').LastWriteTime = '${old.toIso8601String()}'",
    ]);
    final store = RetainedAudioStore(baseDirectory: () async => dir);
    Future<(int, int)> timed() async {
      final watch = Stopwatch()..start();
      final film = (await store.list(withAvailability: false)).single;
      expect(film.chunks, 700);
      return (film.bytes, watch.elapsedMicroseconds);
    }

    final first = await timed();
    final second = await timed();
    expect(second.$1, first.$1);
    expect(second.$2, lessThan(first.$2 / 3));
    // A new file is seen.
    File('${run.path}/c_9999.wav').writeAsBytesSync(List.filled(100, 0));
    expect(
      (await store.list(withAvailability: false)).single.bytes,
      first.$1 + 100,
    );
    expect(RetainedAudioStore.holds('${run.path}/c_0001.wav'), isTrue);
    expect(RetainedAudioStore.holds('/tmp/vsub/g1/c_0001.wav'), isFalse);
  }, skip: !Platform.isWindows);

  testWidgets('the Saved tab does nothing while another tab is open', (
    tester,
  ) async {
    var reads = 0;
    final source = SubtitleLibrarySource(
      loadSummaries: () async {
        reads++;
        return const [];
      },
      loadBookmarks: () async => const [],
      loadVideos: ({required bool hidden}) async => const [],
      loadAudio: () async => const [],
      loadThumbDir: () async => null,
    );
    Widget screen({required bool active}) => MaterialApp(
      home: SavedPagesScreen(active: active, source: source),
    );
    await tester.pumpWidget(screen(active: false));
    await tester.pump(const Duration(seconds: 1));
    final before = reads;
    for (var i = 0; i < 5; i++) {
      SubtitleStore.changes.value++;
      await tester.pump(const Duration(seconds: 5));
    }
    expect(reads, before);
    await tester.pumpWidget(screen(active: true));
    await tester.pump(const Duration(seconds: 1));
    expect(reads, greaterThan(before), reason: 'read again when opened');
    final open = reads;
    SubtitleStore.changes.value++;
    await tester.pump(const Duration(seconds: 5));
    expect(reads, open + 1);
    await tester.pumpWidget(const SizedBox());
  });
}
