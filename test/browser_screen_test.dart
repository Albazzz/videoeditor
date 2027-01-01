import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:video/models/cue.dart';
import 'package:video/services/subtitle_store.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video/screens/browser_screen.dart';
import 'package:video/services/app_settings.dart';
import 'package:video/services/active_work.dart';
import 'package:video/services/open_page.dart';
import 'package:video/services/subtitle_session.dart';
import 'package:video/services/retained_audio.dart';
import 'package:video/services/bookmarks.dart';
import 'support/pcm_audio.dart';

// Exercise the real browser widget and callbacks without launching a native
// browser or depending on external websites.
class FakeBrowserPlatform extends InAppWebViewPlatform {
  final views = <FakeWebView>[];

  @override
  PlatformInAppWebViewWidget createPlatformInAppWebViewWidget(
    PlatformInAppWebViewWidgetCreationParams params,
  ) {
    final view = FakeWebView(params, views.length);
    views.add(view);
    return view;
  }
}

class FakeWebView extends PlatformInAppWebViewWidget {
  FakeWebView(super.params, int id) : super.implementation() {
    controller = FakeWebController(
      PlatformInAppWebViewControllerCreationParams(id: id),
      params,
    );
  }

  late final FakeWebController controller;
  bool initialized = false;
  bool disposed = false;

  @override
  Widget build(BuildContext context) {
    if (!initialized) {
      initialized = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        params.onWebViewCreated?.call(controller.facade);
        controller.visit(
          params.initialUrlRequest?.url?.toString() ?? 'about:blank',
          'Tab ${controller.id}',
        );
      });
    }
    return const ColoredBox(color: Colors.black);
  }

  @override
  T controllerFromPlatform<T>(PlatformInAppWebViewController controller) =>
      params.controllerFromPlatform!(controller) as T;

  @override
  void dispose() {
    disposed = true;
  }
}

class FakeWebController extends PlatformInAppWebViewController {
  FakeWebController(super.params, this.events) : super.implementation();
  final PlatformInAppWebViewWidgetCreationParams events;
  late final facade = InAppWebViewController.fromPlatform(platform: this);
  final handlers = <String, JavaScriptHandlerCallback>{};
  final scripts = <String>[];
  final entries = <WebHistoryItem>[];
  int index = -1;
  WebHistoryItem? jumpedTo;

  void visit(String url, String title) {
    events.onLoadStart?.call(facade, WebUri(url));
    if (index + 1 < entries.length) {
      entries.removeRange(index + 1, entries.length);
    }
    entries.add(
      WebHistoryItem(url: WebUri(url), title: title, index: entries.length),
    );
    index = entries.length - 1;
    events.onUpdateVisitedHistory?.call(facade, WebUri(url), false);
    events.onTitleChanged?.call(facade, title);
    events.onLoadStop?.call(facade, WebUri(url));
  }

  void reportVideo({
    String source = 'https://cdn.example/video.mp4',
    String element = '',
    double duration = 30,
  }) => handlers['vsub']!([
    {
      'src': source,
      'element': element,
      't': 1,
      'dur': duration,
      'page': entries[index].url.toString(),
      'area': 100000,
      'paused': true,
    },
  ]);

  @override
  Future<void> loadUrl({
    required URLRequest urlRequest,
    Uri? iosAllowingReadAccessTo,
    WebUri? allowingReadAccessTo,
  }) async {
    visit(urlRequest.url.toString(), 'Liên kết');
  }

  @override
  Future<WebUri?> getUrl() async => entries[index].url;
  @override
  Future<String?> getTitle() async => entries[index].title;
  @override
  Future<WebHistory?> getCopyBackForwardList() async => WebHistory(
    currentIndex: index,
    list: [
      for (var i = 0; i < entries.length; i++)
        WebHistoryItem(
          url: entries[i].url,
          title: entries[i].title,
          index: i,
          offset: i - index,
        ),
    ],
  );
  @override
  Future<void> goTo({required WebHistoryItem historyItem}) async {
    jumpedTo = historyItem;
    index = historyItem.index!;
    events.onUpdateVisitedHistory?.call(facade, entries[index].url, false);
  }

  @override
  Future<void> goBack() async {
    if (index > 0) await goTo(historyItem: entries[index - 1]);
  }

  @override
  Future<void> goForward() async {
    if (index < entries.length - 1) await goTo(historyItem: entries[index + 1]);
  }

  @override
  void addJavaScriptHandler({
    required String handlerName,
    required JavaScriptHandlerCallback callback,
  }) {
    handlers[handlerName] = callback;
  }

  @override
  Future<dynamic> evaluateJavascript({
    required String source,
    ContentWorld? contentWorld,
  }) async {
    scripts.add(source);
    return null;
  }
}

void main() {
  late FakeBrowserPlatform platform;
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    appSettings.setBackgroundLinks(false);
    platform = FakeBrowserPlatform();
    InAppWebViewPlatform.instance = platform;
  });

  Future<void> open(WidgetTester tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      const MaterialApp(home: Scaffold(body: BrowserScreen())),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('app schemes are blocked in navigation and popups with ads off', (
    tester,
  ) async {
    final previous = appSettings.adBlock;
    final previousRedirects = appSettings.blockRedirects;
    appSettings.setAdBlock(false);
    appSettings.setBlockRedirects(false);
    addTearDown(() {
      appSettings.setAdBlock(previous);
      appSettings.setBlockRedirects(previousRedirects);
    });
    await open(tester);
    final view = platform.views.single;
    expect(view.params.initialSettings?.useShouldOverrideUrlLoading, isTrue);
    expect(
      view.params.initialSettings?.regexToCancelSubFramesLoading,
      isNotEmpty,
    );
    expect(
      view.params.initialUserScripts!.any(
        (s) => s.source.contains('__vsubInApp'),
      ),
      isTrue,
    );
    for (final url in [
      'intent://watch#Intent;scheme=test;end',
      'market://app',
      'youtube://watch',
    ]) {
      for (final mainFrame in [true, false]) {
        expect(
          await view.params.shouldOverrideUrlLoading!(
            view.controller.facade,
            NavigationAction(
              request: URLRequest(url: WebUri(url)),
              isForMainFrame: mainFrame,
            ),
          ),
          NavigationActionPolicy.CANCEL,
        );
      }
      expect(
        await view.params.onCreateWindow!(
          view.controller.facade,
          CreateWindowAction(
            windowId: 10,
            request: URLRequest(url: WebUri(url)),
            isForMainFrame: true,
            hasGesture: true,
          ),
        ),
        isFalse,
      );
    }
    expect(
      await view.params.shouldOverrideUrlLoading!(
        view.controller.facade,
        NavigationAction(
          request: URLRequest(url: WebUri('https://example.org/watch')),
          isForMainFrame: true,
        ),
      ),
      NavigationActionPolicy.ALLOW,
    );
    expect(platform.views, hasLength(1));
    expect(view.controller.entries, hasLength(1));
    requestOpenPage('intent://watch#Intent;scheme=test;end');
    await tester.pumpAndSettle();
    expect(platform.views, hasLength(1));
    openPageRequest.value = null;
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('iOS tapped web links load inside the existing view', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    await open(tester);
    final view = platform.views.single;
    final request = URLRequest(
      url: WebUri('https://example.org/universal-link'),
    );
    expect(
      await view.params.shouldOverrideUrlLoading!(
        view.controller.facade,
        NavigationAction(
          request: request,
          isForMainFrame: true,
          navigationType: NavigationType.LINK_ACTIVATED,
        ),
      ),
      NavigationActionPolicy.CANCEL,
    );
    await tester.pumpAndSettle();
    expect(view.controller.entries.last.url.toString(), request.url.toString());
    expect(
      await view.params.shouldOverrideUrlLoading!(
        view.controller.facade,
        NavigationAction(
          request: request,
          isForMainFrame: true,
          navigationType: NavigationType.OTHER,
        ),
      ),
      NavigationActionPolicy.ALLOW,
    );
    expect(platform.views, hasLength(1));
    await tester.pumpWidget(const SizedBox());
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets(
    'switching tabs preserves WebViews; closing one disposes only that tab',
    (tester) async {
      await open(tester);
      final first = platform.views.single;
      first.controller.visit('https://a.example/', 'Trang A');
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Các tab đang mở'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Tab mới'));
      await tester.pumpAndSettle();
      expect(platform.views.length, 2);
      final second = platform.views.last;
      expect(first.disposed, false);
      expect(
        first.controller.scripts.any((s) => s.contains('"value":true')),
        true,
      );
      await tester.tap(find.byTooltip('Các tab đang mở'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Trang A'));
      await tester.pumpAndSettle();
      expect(
        platform.views.length,
        2,
        reason: 'switching must not recreate either native view',
      );
      expect(
        first.controller.entries[first.controller.index].url.toString(),
        'https://a.example/',
      );
      expect(first.controller.scripts.last, contains('"value":false'));
      await tester.tap(find.byTooltip('Các tab đang mở'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Đóng tab Tab 1'));
      await tester.pumpAndSettle();
      expect(second.disposed, true);
      expect(first.disposed, false);
      await tester.pumpWidget(const SizedBox());
      debugDefaultTargetPlatformOverride = null;
    },
  );

  testWidgets('history jumps to native entries and retains the forward stack', (
    tester,
  ) async {
    await open(tester);
    final controller = platform.views.single.controller;
    for (final name in ['A', 'B', 'C']) {
      controller.visit('https://site.example/$name', 'Trang $name');
    }
    await controller.goBack();
    await tester.pumpAndSettle();
    await tester.longPress(find.byIcon(Icons.home_outlined));
    await tester.pumpAndSettle();
    expect(find.text('Hiện tại'), findsOneWidget);
    expect(find.text('Trang A'), findsOneWidget);
    expect(find.text('Trang C'), findsOneWidget);
    await tester.tap(find.text('Trang C'));
    await tester.pumpAndSettle();
    expect(controller.jumpedTo?.offset, 1);
    expect(controller.index, 3);
    expect(controller.entries.length, 4);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('page menu offers region capture before the page is bookmarked', (
    tester,
  ) async {
    await open(tester);
    platform.views.single.controller.visit('https://phim.example/1', 'Phim');
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Thêm').first);
    await tester.pumpAndSettle();
    expect(find.text('Ảnh đại diện của trang…'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('a picked region is translated alone and ends with the page', (
    tester,
  ) async {
    await open(tester);
    final c = platform.views.single.controller;
    c.visit('https://phim.example/1', 'Phim');
    await tester.pumpAndSettle();
    Future<void> menu(String item) async {
      await tester.tap(find.byTooltip('Thêm').first);
      await tester.pumpAndSettle();
      await tester.tap(find.text(item));
      await tester.pumpAndSettle();
    }

    await menu('Dịch một vùng…');
    expect(c.scripts.last, contains('__vsubTr.pick()'));
    expect(find.text('Kéo để khoanh, hoặc chạm một đoạn'), findsOneWidget);
    // The page finishing its load late does not end the choice.
    c.events.onLoadStop?.call(c.facade, WebUri('https://phim.example/1'));
    await tester.pumpAndSettle();
    await c.handlers['vsubTr']!([
      {'picked': 2},
    ]);
    await tester.pumpAndSettle();
    expect(find.text('Đã dịch vùng đã chọn'), findsOneWidget);
    expect(find.byTooltip('Dịch thêm vùng khác'), findsOneWidget);
    await tester.tap(find.byTooltip('Thêm').first);
    await tester.pumpAndSettle();
    expect(find.text('Dịch cả trang'), findsOneWidget);
    expect(find.text('Dịch thêm vùng khác…'), findsOneWidget);
    await tester.tapAt(const Offset(2, 2));
    await tester.pumpAndSettle();
    // The next page is not translated by itself.
    c.scripts.clear();
    c.visit('https://phim.example/2', 'Phim 2');
    await tester.pumpAndSettle();
    expect(find.text('Đã dịch vùng đã chọn'), findsNothing);
    expect(c.scripts.where((s) => s.contains('__vsubTr.start')), isEmpty);
    await menu('Dịch một vùng…');
    await tester.tap(find.text('Huỷ'));
    await tester.pumpAndSettle();
    expect(c.scripts.last, contains('cancelPick'));
    expect(find.text('Kéo để khoanh, hoặc chạm một đoạn'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'popup stays in the current tab by default, background links wait for Xem',
    (tester) async {
      await open(tester);
      appSettings.setBottomNotifications(true);
      addTearDown(() => appSettings.setBottomNotifications(false));
      final first = platform.views.single;
      first.controller.visit('https://phim.example/xem/1', 'Phim');
      await tester.pumpAndSettle();
      // Pop-unders fire on the tap that starts the film: another site's
      // window is stopped even with a gesture (the app offers "Vẫn mở").
      final otherSite = CreateWindowAction(
        windowId: 11,
        request: URLRequest(url: WebUri('https://article.example/')),
        isForMainFrame: true,
        hasGesture: true,
      );
      expect(
        await first.params.onCreateWindow!(first.controller.facade, otherSite),
        false,
      );
      await tester.pumpAndSettle();
      expect(platform.views.length, 1);
      expect(find.text('Vẫn mở'), findsOneWidget);
      final ad = CreateWindowAction(
        windowId: 9,
        request: URLRequest(url: WebUri('https://doubleclick.net/ad')),
        isForMainFrame: true,
        hasGesture: true,
      );
      expect(
        await first.params.onCreateWindow!(first.controller.facade, ad),
        false,
      );
      expect(platform.views.length, 1);
      final link = CreateWindowAction(
        windowId: 10,
        request: URLRequest(url: WebUri('https://phim.example/xem/2')),
        isForMainFrame: true,
        hasGesture: true,
      );
      expect(
        await first.params.onCreateWindow!(first.controller.facade, link),
        false,
      );
      await tester.pumpAndSettle();
      expect(platform.views.length, 1);
      expect(await first.controller.getUrl(), link.request.url);
      appSettings.setBackgroundLinks(true);
      expect(
        await first.params.onCreateWindow!(first.controller.facade, link),
        true,
      );
      await tester.pumpAndSettle();
      expect(platform.views.length, 2);
      expect(
        first.controller.scripts.where((s) => s.contains('"value":true')),
        isEmpty,
      );
      expect(find.text('Xem'), findsOneWidget);
      await tester.tap(find.text('Xem'));
      await tester.pumpAndSettle();
      expect(
        first.controller.scripts.any((s) => s.contains('"value":true')),
        true,
      );
      expect(platform.views.last.params.windowId, 10);
      expect(platform.views.last.params.initialUrlRequest, isNull);
      expect(first.disposed, false);
      await tester.pumpWidget(const SizedBox());
      debugDefaultTargetPlatformOverride = null;
    },
  );

  testWidgets('Vẫn mở honours the destination selected in the browser menu', (
    tester,
  ) async {
    await open(tester);
    appSettings.setBottomNotifications(true);
    addTearDown(() => appSettings.setBottomNotifications(false));
    final first = platform.views.single;
    first.controller.visit('https://a.example/x', 'A');
    await tester.pumpAndSettle();
    final popup = CreateWindowAction(
      windowId: 1,
      request: URLRequest(url: WebUri('https://b.example/y')),
      isForMainFrame: true,
    );
    expect(
      await first.params.onCreateWindow!(first.controller.facade, popup),
      false,
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Vẫn mở'));
    await tester.pumpAndSettle();
    expect(await first.controller.getUrl(), popup.request.url);
    expect(platform.views.length, 1);
    await tester.tap(find.byType(PopupMenuButton<String>).first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cài đặt duyệt web…'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Mở cửa sổ mới ở tab chạy nền'));
    await tester.pumpAndSettle();
    expect(appSettings.backgroundLinks, true);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('closing the final tab opens a fresh home tab', (tester) async {
    await open(tester);
    final first = platform.views.single;
    await tester.tap(find.byTooltip('Các tab đang mở'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Đóng tab Tab 0'));
    await tester.pumpAndSettle();
    expect(first.disposed, true);
    expect(platform.views.length, 2);
    expect(
      platform.views.last.params.initialUrlRequest?.url.toString(),
      kHomePage,
    );
    expect(find.text('1 tab đang mở'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'partial subtitles in a different language appear on a short film and on reload',
    (tester) async {
      const page = 'https://phim.example/ngan';
      await open(tester);
      final c = platform.views.single.controller;
      final dir = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('booked_sub_test'),
      ))!;
      SubtitleStore.overrideDir = dir;
      addTearDown(() async {
        SubtitleStore.overrideDir = null;
        await dir.delete(recursive: true);
      });
      await tester.runAsync(
        () => SubtitleStore.save(
          SavedSubs(
            id: SubtitleStore.idForVideo(page, 'https://cdn.example/video.mp4'),
            title: 'Phim',
            page: page,
            source: 'https://cdn.example/video.mp4',
            language: 'ko',
            updated: DateTime.now(),
            duration: 30,
            covered: [(0, 8)],
            cues: [const Cue(start: 1, end: 3, text: 'Xin chào', source: '안녕')],
          ),
        ),
      );
      for (var i = 0; i < 2; i++) {
        c.visit(page, 'Phim');
        await tester.pumpAndSettle();
        final before = c.scripts.length;
        await tester.runAsync(() async {
          c.reportVideo();
          final limit = DateTime.now().add(const Duration(seconds: 2));
          while (!c.scripts.skip(before).any((js) => js.contains('Xin chào'))) {
            if (DateTime.now().isAfter(limit)) {
              fail('Chưa hiện phụ đề trong WebView');
            }
            await Future<void>.delayed(const Duration(milliseconds: 5));
          }
        });
        await tester.pumpAndSettle();
        expect(find.byTooltip('Làm tiếp phần còn thiếu'), findsOneWidget);
        ScaffoldMessenger.of(
          tester.element(find.byType(BrowserScreen)),
        ).removeCurrentSnackBar();
        await tester.pumpAndSettle();
      }
      await tester.pumpWidget(const SizedBox());
      debugDefaultTargetPlatformOverride = null;
    },
  );

  testWidgets(
    'a reused video element loads only subtitles for its new source',
    (tester) async {
      const page = 'https://phim.example/two';
      final dir = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('two_video_test'),
      ))!;
      SubtitleStore.overrideDir = dir;
      addTearDown(() async {
        SubtitleStore.overrideDir = null;
        await dir.delete(recursive: true);
      });
      await tester.runAsync(() async {
        for (final label in ['A', 'B']) {
          final source = 'https://cdn.example/$label.mp4';
          await SubtitleStore.save(
            SavedSubs(
              id: SubtitleStore.idForVideo(page, source),
              page: page,
              source: source,
              title: label,
              language: 'en',
              updated: DateTime.now(),
              cues: [Cue(start: 1, end: 3, text: 'Only $label', source: label)],
              covered: [(0, 30)],
              duration: 30,
              complete: true,
              imported: true,
            ),
          );
        }
      });
      await open(tester);
      final controller = platform.views.single.controller;
      controller.visit(page, 'Two');
      await tester.pumpAndSettle();
      for (final label in ['A', 'B']) {
        final before = controller.scripts.length;
        await tester.runAsync(() async {
          controller.reportVideo(
            source: 'https://cdn.example/$label.mp4',
            element: 'same-player',
          );
          final until = DateTime.now().add(const Duration(seconds: 2));
          while (!controller.scripts
              .skip(before)
              .any((js) => js.contains('Only $label'))) {
            if (DateTime.now().isAfter(until)) fail('Missing $label');
            await Future<void>.delayed(const Duration(milliseconds: 5));
          }
        });
        await tester.pumpAndSettle();
        final other = label == 'A' ? 'B' : 'A';
        expect(
          controller.scripts
              .skip(before)
              .any((js) => js.contains('Only $other')),
          isFalse,
        );
        expect(
          controller.scripts
              .skip(before)
              .any((js) => js.contains('"element":"same-player"')),
          isTrue,
        );
      }
      ScaffoldMessenger.of(
        tester.element(find.byType(BrowserScreen)),
      ).removeCurrentSnackBar();
      await tester.pumpAndSettle();
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pumpWidget(const SizedBox());
      debugDefaultTargetPlatformOverride = null;
    },
  );

  testWidgets(
    'closing the browser keeps work and reopening attaches the same video session',
    (tester) async {
      const page = 'https://phim.example/keep';
      const source = 'https://cdn.example/video.mp4';
      final id = SubtitleStore.idForVideo(page, source);
      final session = SubtitleSession(
        input: source,
        videoId: id,
        language: 'ko',
        initialCues: [
          const Cue(start: 1, end: 3, text: 'Kept session', source: '안녕'),
        ],
      )..finished = true;
      ActiveWork.begin(id, 'Kept', session);
      addTearDown(() => ActiveWork.stop(session));
      for (var i = 0; i < 2; i++) {
        await open(tester);
        final controller = platform.views.last.controller;
        controller.visit(page, 'Kept');
        await tester.pumpAndSettle();
        await tester.runAsync(() async {
          controller.reportVideo();
          final until = DateTime.now().add(const Duration(seconds: 2));
          while (!controller.scripts.any((js) => js.contains('Kept session'))) {
            if (DateTime.now().isAfter(until)) fail('Session not attached');
            await Future<void>.delayed(const Duration(milliseconds: 5));
          }
        });
        await tester.pumpAndSettle();
        await tester.pumpWidget(const SizedBox());
        expect(ActiveWork.find(id)!.session, same(session));
        expect(session.stopped, isFalse);
      }
      await ActiveWork.stop(session);
      expect(ActiveWork.find(id), isNull);
    },
  );

  testWidgets('video controls can be hidden and restored without reloading', (
    tester,
  ) async {
    await open(tester);
    final controller = platform.views.single.controller;
    controller.reportVideo();
    await tester.pumpAndSettle();
    expect(find.textContaining('Đã thấy video'), findsOneWidget);
    await tester.tap(find.byIcon(Icons.expand_more));
    await tester.pumpAndSettle();
    expect(find.textContaining('Đã thấy video'), findsNothing);
    await tester.tap(find.byIcon(Icons.video_settings));
    await tester.pumpAndSettle();
    expect(find.textContaining('Đã thấy video'), findsOneWidget);
    expect(controller.entries.length, 1);
    expect(platform.views.length, 1);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'choosing saved subtitles to carry on reuses their entry, audio and running session',
    (tester) async {
      final root = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('reuse_browser_'),
      ))!;
      SubtitleStore.overrideDir = root;
      Bookmarks.overrideThumbDir = Directory('${root.path}/thumbs');
      final audio = RetainedAudioStore(
        baseDirectory: () async => Directory('${root.path}/audio'),
      );
      const oldPage = 'https://old.example/movie',
          oldSource = 'https://old-cdn.example/movie.mp4';
      const page = 'https://new.example/movie',
          source = 'https://new-cdn.example/movie.mp4';
      final saved = SavedSubs(
        id: 'chosen-original',
        title: 'Kept original',
        page: oldPage,
        source: oldSource,
        language: 'en',
        updated: DateTime(2026),
        cues: const [
          Cue(start: 1, end: 2, text: 'Original stored words', source: 'Hello'),
        ],
        covered: const [(0, 20)],
        duration: 120,
      );
      await tester.runAsync(() async {
        await SubtitleStore.save(saved);
        final archive = await audio.create(saved.id, duration: 120);
        final directory = await archive.createRun(1, 0);
        await writeAudioChunks(directory.path, 120);
        await archive.recordRunEnd(1, 0, videoDuration: 120);
        await archive.close();
      });
      final session = SubtitleSession(
        input: oldSource,
        videoId: saved.id,
        language: 'en',
        saved: saved,
        retainedAudio: audio,
      )..duration = 120;
      final saver = SessionSaver(
        session: session,
        videoId: saved.id,
        page: oldPage,
        source: oldSource,
        title: saved.title,
        duration: () => 120,
      );
      ActiveWork.begin(saved.id, saved.title, session, saver: saver);
      addTearDown(() async {
        await ActiveWork.stop(session);
        await session.closeAudio();
        SubtitleStore.overrideDir = null;
        Bookmarks.overrideThumbDir = null;
        await root.delete(recursive: true);
      });
      Future<void> files() async {
        for (var i = 0; i < 12; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 15)),
          );
          await tester.pump(const Duration(milliseconds: 40));
        }
      }

      await open(tester);
      final controller = platform.views.single.controller;
      controller.visit(page, 'Other site');
      controller.reportVideo(source: source, duration: 120);
      await files();
      await tester.tap(find.byTooltip('Thêm').last);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Dùng phụ đề từ kho…'));
      await files();
      await tester.tap(find.text(saved.title));
      await files();
      await tester.tap(find.widgetWithText(FilledButton, 'Làm tiếp'));
      final attached = find.byTooltip('Dừng làm phụ đề (giữ các dòng đã có)');
      for (
        var attempt = 0;
        attempt < 50 && attached.evaluate().isEmpty;
        attempt++
      ) {
        await files();
      }
      expect(attached, findsOneWidget);
      expect(ActiveWork.all.value.length, 1);
      expect(ActiveWork.find(saved.id)!.session, same(session));
      expect((await tester.runAsync(SubtitleStore.list))!.map((s) => s.id), [
        saved.id,
      ]);
      expect(
        await tester.runAsync(
          () => SubtitleStore.load(SubtitleStore.idForVideo(page, source)),
        ),
        isNull,
      );
      expect(
        (await tester.runAsync(
          () => audio.availability(saved.id, duration: 120),
        ))!.complete,
        true,
      );
      session.applyCues(const [
        Cue(start: 1, end: 2, text: 'Live original update', source: 'Hello'),
      ]);
      await tester.pump();
      expect(
        controller.scripts.any((js) => js.contains('Live original update')),
        true,
      );
      controller.reportVideo(source: source, duration: 120);
      await files();
      expect(ActiveWork.find(saved.id)!.session, same(session));
      expect(tester.takeException(), isNull);
      await tester.runAsync(() async {
        await ActiveWork.stop(session);
        await saver.close();
        await session.closeAudio();
      });
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    },
  );

  testWidgets('tapping CC multiple times while starting creates one session', (
    tester,
  ) async {
    final root = (await tester.runAsync(
      () => Directory.systemTemp.createTemp('cc_double_tap_'),
    ))!;
    SubtitleStore.overrideDir = root;
    Bookmarks.overrideThumbDir = Directory('${root.path}/thumbs');
    addTearDown(() async {
      for (final w in ActiveWork.all.value.toList()) {
        await ActiveWork.stop(w.session);
      }
      SubtitleStore.overrideDir = null;
      Bookmarks.overrideThumbDir = null;
      await root.delete(recursive: true);
    });
    await open(tester);
    final controller = platform.views.single.controller;
    controller.visit('https://phim.example/tap-cc', 'Tap CC');
    controller.reportVideo(
      source: 'https://cdn.example/tap.mp4',
      duration: 180,
    );
    await tester.pump();

    final cc = find.byTooltip('Làm phụ đề');
    expect(cc, findsOneWidget);
    await tester.tap(cc);
    await tester.tap(cc, warnIfMissed: false);
    await tester.tap(cc, warnIfMissed: false);
    for (var i = 0; i < 25 && ActiveWork.all.value.isEmpty; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump(const Duration(milliseconds: 20));
    }

    expect(ActiveWork.all.value.length, 1);
    expect(tester.takeException(), isNull);
    await tester.runAsync(() async {
      for (final w in ActiveWork.all.value.toList()) {
        await ActiveWork.stop(w.session);
      }
    });
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets(
    'home button replaces back/forward buttons and blockRedirects toggles separately',
    (tester) async {
      await open(tester);
      final prevAdBlock = appSettings.adBlock;
      final prevRedirects = appSettings.blockRedirects;
      appSettings.setAdBlock(true);
      appSettings.setBlockRedirects(true);
      addTearDown(() {
        appSettings.setAdBlock(prevAdBlock);
        appSettings.setBlockRedirects(prevRedirects);
      });

      expect(find.byIcon(Icons.arrow_back_ios_new), findsNothing);
      expect(find.byIcon(Icons.arrow_forward_ios), findsNothing);
      expect(find.byIcon(Icons.home_outlined), findsOneWidget);

      final controller = platform.views.single.controller;
      controller.visit('https://phim.example/1', 'Phim');
      await tester.pumpAndSettle();

      await tester.tap(find.byIcon(Icons.home_outlined));
      await tester.pumpAndSettle();
      expect(controller.entries.last.url.toString(), kHomePage);

      await tester.tap(find.byTooltip('Thêm').first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Cài đặt duyệt web…'));
      await tester.pumpAndSettle();
      expect(find.text('Chặn quảng cáo'), findsOneWidget);

      await tester.tap(find.text('Chặn tự chuyển trang'));
      await tester.pumpAndSettle();
      expect(appSettings.blockRedirects, false);
      expect(appSettings.adBlock, true);

      await tester.pumpWidget(const SizedBox());
      debugDefaultTargetPlatformOverride = null;
    },
  );

  testWidgets(
    'strict domain lock stops cross-site links, forms, and pre-commit redirects while allowing Google Search, SSO, and video iframes',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final prev = appSettings.blockRedirects;
      appSettings.setBlockRedirects(true);
      addTearDown(() => appSettings.setBlockRedirects(prev));
      await open(tester);
      final view = platform.views.single;

      // 1. Movie page loads; tapping a same-site link (/pop) must NOT allow
      //    either a pre-commit intermediary 302 or a post-load script jump to
      //    another domain, and cross-site fake links / forms stay blocked too.
      view.controller.visit('https://missav.ws/watch/1', 'Film');
      await tester.pumpAndSettle();
      expect(
        await view.params.shouldOverrideUrlLoading!(
          view.controller.facade,
          NavigationAction(
            request: URLRequest(url: WebUri('https://missav.ws/pop')),
            isForMainFrame: true,
            navigationType: NavigationType.LINK_ACTIVATED,
          ),
        ),
        NavigationActionPolicy.CANCEL,
      );
      expect(
        await view.params.shouldOverrideUrlLoading!(
          view.controller.facade,
          NavigationAction(
            request: URLRequest(url: WebUri('https://bcd.other/intermediary')),
            isForMainFrame: true,
            navigationType: NavigationType.OTHER,
          ),
        ),
        NavigationActionPolicy.CANCEL,
      );
      await tester.pumpAndSettle();
      expect(
        await view.params.shouldOverrideUrlLoading!(
          view.controller.facade,
          NavigationAction(
            request: URLRequest(url: WebUri('https://go.razenipitavipa.com/p')),
            isForMainFrame: true,
            navigationType: NavigationType.OTHER,
          ),
        ),
        NavigationActionPolicy.CANCEL,
      );
      expect(
        await view.params.shouldOverrideUrlLoading!(
          view.controller.facade,
          NavigationAction(
            request: URLRequest(url: WebUri('https://bcd.other/fake-link')),
            isForMainFrame: true,
            navigationType: NavigationType.LINK_ACTIVATED,
          ),
        ),
        NavigationActionPolicy.CANCEL,
      );
      expect(
        await view.params.shouldOverrideUrlLoading!(
          view.controller.facade,
          NavigationAction(
            request: URLRequest(url: WebUri('https://bcd.other/form-post')),
            isForMainFrame: true,
            navigationType: NavigationType.FORM_SUBMITTED,
          ),
        ),
        NavigationActionPolicy.CANCEL,
      );
      // External player iframes (subframes) must continue loading normally.
      expect(
        await view.params.shouldOverrideUrlLoading!(
          view.controller.facade,
          NavigationAction(
            request: URLRequest(url: WebUri('https://player.cdn.other/embed')),
            isForMainFrame: false,
            navigationType: NavigationType.OTHER,
          ),
        ),
        NavigationActionPolicy.ALLOW,
      );

      // 2. Google Search allows leaving via LINK_ACTIVATED and permits same-site
      //    upgrades pre-commit, while blocking cross-site 30x redirects.
      view.controller.visit('https://www.google.com/search?q=phim', 'Google');
      await tester.pumpAndSettle();
      expect(
        await view.params.shouldOverrideUrlLoading!(
          view.controller.facade,
          NavigationAction(
            request: URLRequest(url: WebUri('https://example.org/watch')),
            isForMainFrame: true,
            navigationType: NavigationType.LINK_ACTIVATED,
          ),
        ),
        NavigationActionPolicy.CANCEL,
      );
      // Before commit, example.org and a same-site upgrade (m.example.org) pass,
      // while switching to an unrelated cross-site domain (mirror.other) is blocked.
      expect(
        await view.params.shouldOverrideUrlLoading!(
          view.controller.facade,
          NavigationAction(
            request: URLRequest(url: WebUri('https://example.org/watch')),
            isForMainFrame: true,
            navigationType: NavigationType.OTHER,
          ),
        ),
        NavigationActionPolicy.ALLOW,
      );
      expect(
        await view.params.shouldOverrideUrlLoading!(
          view.controller.facade,
          NavigationAction(
            request: URLRequest(url: WebUri('https://m.example.org/watch')),
            isForMainFrame: true,
            navigationType: NavigationType.OTHER,
          ),
        ),
        NavigationActionPolicy.ALLOW,
      );
      expect(
        await view.params.shouldOverrideUrlLoading!(
          view.controller.facade,
          NavigationAction(
            request: URLRequest(url: WebUri('https://mirror.other/watch')),
            isForMainFrame: true,
            navigationType: NavigationType.OTHER,
          ),
        ),
        NavigationActionPolicy.CANCEL,
      );
      view.params.onPageCommitVisible!(
        view.controller.facade,
        WebUri('https://example.org/watch'),
      );
      expect(
        await view.params.shouldOverrideUrlLoading!(
          view.controller.facade,
          NavigationAction(
            request: URLRequest(url: WebUri('https://mid-load-ad.other/')),
            isForMainFrame: true,
            navigationType: NavigationType.OTHER,
          ),
        ),
        NavigationActionPolicy.CANCEL,
      );
      await tester.pumpAndSettle();

      // 3. SSO login to accounts.google.com and returning back to the site works.
      view.controller.visit('https://example.org/login', 'Login');
      await tester.pumpAndSettle();
      expect(
        await view.params.shouldOverrideUrlLoading!(
          view.controller.facade,
          NavigationAction(
            request: URLRequest(
              url: WebUri('https://accounts.google.com/o/oauth2/v2/auth'),
            ),
            isForMainFrame: true,
            navigationType: NavigationType.OTHER,
          ),
        ),
        NavigationActionPolicy.ALLOW,
      );
      view.controller.visit(
        'https://accounts.google.com/o/oauth2/v2/auth',
        'Sign in',
      );
      await tester.pumpAndSettle();
      expect(
        await view.params.shouldOverrideUrlLoading!(
          view.controller.facade,
          NavigationAction(
            request: URLRequest(url: WebUri('https://example.org/oauth/cb')),
            isForMainFrame: true,
            navigationType: NavigationType.OTHER,
          ),
        ),
        NavigationActionPolicy.ALLOW,
      );

      await tester.pumpWidget(const SizedBox());
      debugDefaultTargetPlatformOverride = null;
    },
  );

  testWidgets(
    'blockRedirects stops popups, Android cross-site taps, and 30x redirects when adBlock is off while allowing Vẫn mở and back',
    (tester) async {
      final prevAdBlock = appSettings.adBlock;
      final prevRedirects = appSettings.blockRedirects;
      appSettings.setAdBlock(false);
      appSettings.setBlockRedirects(true);
      addTearDown(() {
        appSettings.setAdBlock(prevAdBlock);
        appSettings.setBlockRedirects(prevRedirects);
      });
      await open(tester);
      appSettings.setBottomNotifications(true);
      addTearDown(() => appSettings.setBottomNotifications(false));
      final view = platform.views.single;

      // 1. User opens https://abc.example/watch (even with adBlock off).
      view.controller.visit('https://abc.example/watch', 'ABC');
      await tester.pumpAndSettle();

      // A cross-site popup / target=_blank to bcd.other must be stopped even
      // with adBlock off instead of replacing the current tab.
      expect(
        await view.params.onCreateWindow!(
          view.controller.facade,
          CreateWindowAction(
            windowId: 21,
            request: URLRequest(url: WebUri('https://bcd.other/landing')),
            isForMainFrame: true,
            hasGesture: true,
          ),
        ),
        false,
      );
      // Platform fallback loadUrl (iOS/Windows defaultBehaviour after returning
      // false) and about:blank popups must both be cancelled.
      expect(
        await view.params.shouldOverrideUrlLoading!(
          view.controller.facade,
          NavigationAction(
            request: URLRequest(url: WebUri('https://bcd.other/landing')),
            isForMainFrame: true,
            navigationType: NavigationType.OTHER,
          ),
        ),
        NavigationActionPolicy.CANCEL,
      );
      expect(
        await view.params.shouldOverrideUrlLoading!(
          view.controller.facade,
          NavigationAction(
            request: URLRequest(url: WebUri('about:blank')),
            isForMainFrame: true,
            navigationType: NavigationType.OTHER,
          ),
        ),
        NavigationActionPolicy.CANCEL,
      );
      await tester.pumpAndSettle();
      expect(
        (await view.controller.getUrl()).toString(),
        'https://abc.example/watch',
      );
      expect(find.text('Vẫn mở'), findsOneWidget);

      // 2. Tapping "Vẫn mở" opens the blocked popup once without permanently
      //    whitelisting bcd.other for future navigations in the tab.
      await tester.tap(find.text('Vẫn mở'));
      await tester.pumpAndSettle();
      expect(
        (await view.controller.getUrl()).toString(),
        'https://bcd.other/landing',
      );

      // 3. On Android, non-Google visible link taps (even to previously
      //    "Vẫn mở"-opened bcd.other or unapproved.other) are blocked, while
      //    Google Search taps pass and cross-site 30x redirects stay blocked.
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      view.controller.visit('https://abc.example/watch', 'ABC');
      await tester.pumpAndSettle();
      for (final targetUrl in [
        'https://bcd.other/second-try',
        'https://unapproved.other/scam',
      ]) {
        await view.controller.handlers['vsubTap']!([
          {'href': targetUrl, 't': 1},
        ]);
        expect(
          await view.params.shouldOverrideUrlLoading!(
            view.controller.facade,
            NavigationAction(
              request: URLRequest(url: WebUri(targetUrl)),
              isForMainFrame: true,
              hasGesture: true,
              isRedirect: false,
            ),
          ),
          NavigationActionPolicy.CANCEL,
        );
      }

      // Google Search -> result tap is allowed on Android, but an unapproved
      // pre-commit 30x redirect away from it is blocked.
      view.controller.visit('https://www.google.com/search?q=phim', 'Google');
      await tester.pumpAndSettle();
      await view.controller.handlers['vsubTap']!([
        {'href': 'https://abc.example/watch', 't': 1},
      ]);
      expect(
        await view.params.shouldOverrideUrlLoading!(
          view.controller.facade,
          NavigationAction(
            request: URLRequest(url: WebUri('https://abc.example/watch')),
            isForMainFrame: true,
            hasGesture: true,
            isRedirect: false,
          ),
        ),
        NavigationActionPolicy.ALLOW,
      );
      view.controller.visit('https://abc.example/watch', 'ABC');
      await tester.pumpAndSettle();
      for (final isRedirect in [false, true]) {
        expect(
          await view.params.shouldOverrideUrlLoading!(
            view.controller.facade,
            NavigationAction(
              request: URLRequest(url: WebUri('https://unapproved.other/scam')),
              isForMainFrame: true,
              hasGesture: false,
              isRedirect: isRedirect,
            ),
          ),
          NavigationActionPolicy.CANCEL,
        );
      }

      // 4. Android system Back arms trust ONLY for the actual previous history
      //    item (google.com), blocking unapproved domains even while armed.
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      // Simulate pre-commit state on abc.example before back navigation commits.
      view.controller.events.onLoadStart?.call(
        view.controller.facade,
        WebUri('https://abc.example/watch'),
      );
      expect(
        await view.params.shouldOverrideUrlLoading!(
          view.controller.facade,
          NavigationAction(
            request: URLRequest(
              url: WebUri('https://www.google.com/search?q=phim'),
            ),
            isForMainFrame: true,
          ),
        ),
        NavigationActionPolicy.ALLOW,
      );
      expect(
        await view.params.shouldOverrideUrlLoading!(
          view.controller.facade,
          NavigationAction(
            request: URLRequest(url: WebUri('https://unapproved.other/prev')),
            isForMainFrame: true,
          ),
        ),
        NavigationActionPolicy.CANCEL,
      );

      await tester.pumpWidget(const SizedBox());
      debugDefaultTargetPlatformOverride = null;
    },
  );
}
