import 'dart:async';
import 'dart:collection';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

import 'app_log.dart';
import 'web_video.dart';

/// A film's address found again by opening its page.
class FreshVideo {
  const FreshVideo(this.src, this.headers, this.duration);
  final String src;
  final Map<String, String> headers;
  final double duration;
}

Future<FreshVideo?> openFilmWindow(
  BuildContext context,
  String page,
  double duration,
) {
  bool closing = false;
  return showDialog<FreshVideo>(
    context: context,
    builder: (ctx) => Dialog.fullscreen(
      child: Scaffold(
        appBar: AppBar(
          title: const Text('Bấm phát phim để lấy lại link âm thanh'),
        ),
        body: InAppWebView(
          initialUrlRequest: URLRequest(url: WebUri(page)),
          initialSettings: InAppWebViewSettings(
            javaScriptCanOpenWindowsAutomatically: false,
            supportMultipleWindows: false,
          ),
          onCreateWindow: (_, _) async => false,
          initialUserScripts: UnmodifiableListView([
            UserScript(
              source: kPageScript,
              injectionTime: UserScriptInjectionTime.AT_DOCUMENT_START,
              forMainFrameOnly: false,
            ),
          ]),
          onWebViewCreated: (c) {
            c.addJavaScriptHandler(handlerName: 'vsubPopup', callback: (_) {});
            c.addJavaScriptHandler(
              handlerName: 'vsub',
              callback: (args) async {
                final v = WebVideo.fromMessage(args.firstOrNull);
                if (closing ||
                    v == null ||
                    !v.playable ||
                    v.paused ||
                    !v.src.startsWith('http') ||
                    v.duration < 60 ||
                    duration > 0 && (duration - v.duration).abs() > 5) {
                  return;
                }
                closing = true;
                var cookies = '';
                try {
                  final list = await CookieManager.instance().getCookies(
                    url: WebUri(v.src),
                  );
                  cookies = list.map((c) => '${c.name}=${c.value}').join('; ');
                } catch (_) {
                  /* Sites without cookies can still play. */
                }
                if (ctx.mounted && ModalRoute.of(ctx)?.isCurrent == true) {
                  Navigator.pop(
                    ctx,
                    FreshVideo(v.src, v.headers(cookies), v.duration),
                  );
                }
              },
            );
          },
        ),
      ),
    ),
  );
}

/// Opens [page] in a hidden browser, starts its video muted (players
/// often only reveal the stream then) and returns the film's address with
/// the cookies and user agent the page used. Null when no film showed up
/// within [within]. For the computer, whose links from the phone expired
/// or were tied to the phone.
Future<FreshVideo?> findFreshVideo(
  String page, {
  double expectedDuration = 0,
  Duration within = const Duration(seconds: 50),
}) async {
  final seen = <String, WebVideo>{};
  HeadlessInAppWebView? web;
  try {
    web = HeadlessInAppWebView(
      initialUrlRequest: URLRequest(url: WebUri(page)),
      initialSettings: InAppWebViewSettings(
        mediaPlaybackRequiresUserGesture: false,
        allowsInlineMediaPlayback: true,
        javaScriptCanOpenWindowsAutomatically: false,
      ),
      initialUserScripts: UnmodifiableListView([
        UserScript(
          source: kPageScript,
          injectionTime: UserScriptInjectionTime.AT_DOCUMENT_START,
          forMainFrameOnly: false,
        ),
      ]),
      onWebViewCreated: (c) {
        c.addJavaScriptHandler(
          handlerName: 'vsub',
          callback: (args) {
            final v = WebVideo.fromMessage(args.isEmpty ? null : args.first);
            if (v != null && v.playable && v.src.startsWith('http')) {
              seen[v.reportKey] = v;
            }
          },
        );
        c.addJavaScriptHandler(handlerName: 'vsubPopup', callback: (_) {});
      },
      onLoadStop: (c, _) async {
        // Players often load the stream only once playing starts.
        try {
          await c.evaluateJavascript(
            source:
                "document.querySelectorAll('video').forEach(function(v){"
                "try{v.muted=true;var p=v.play();if(p&&p.catch)p.catch(function(){});}catch(e){}});",
          );
        } catch (_) {}
      },
    );
    await web.run();
    final until = DateTime.now().add(within);
    while (DateTime.now().isBefore(until)) {
      await Future<void>.delayed(const Duration(seconds: 1));
      final films = seen.values.where((v) => v.duration >= 60).toList();
      final best = WebVideo.main(films, keep: '');
      if (best == null) continue;
      // The phone knew the length: another video of that length is not it.
      if (expectedDuration > 0 &&
          (best.duration - expectedDuration).abs() > 5) {
        continue;
      }
      var cookies = '';
      try {
        final list = await CookieManager.instance().getCookies(
          url: WebUri(best.src),
        );
        cookies = list.map((c) => '${c.name}=${c.value}').join('; ');
      } catch (_) {}
      AppLog.i('máy tính', 'Lấy được link mới từ trang ${AppLog.url(page)}');
      return FreshVideo(best.src, best.headers(cookies), best.duration);
    }
    AppLog.e('máy tính', 'Mở trang nhưng không thấy phim: ${AppLog.url(page)}');
    return null;
  } catch (e) {
    AppLog.e('máy tính', 'Không mở được trang để lấy link mới: $e');
    return null;
  } finally {
    try {
      await web?.dispose();
    } catch (_) {}
  }
}

/// The film's length from its address (ffprobe), when the phone did not
/// know it: without it, a stream cut short looks finished.
Future<double> probeDuration(
  String url,
  Map<String, String> headers, {
  Duration timeout = const Duration(seconds: 30),
}) async {
  Future<double> run(List<String> extra) async {
    final ua = headers['User-Agent'];
    final other = headers.entries
        .where((e) => e.key != 'User-Agent')
        .map((e) => '${e.key}: ${e.value}\r\n')
        .join();
    final p = await Process.start('ffprobe', [
      '-v',
      'error',
      if (ua != null && ua.isNotEmpty) ...['-user_agent', ua],
      if (other.isNotEmpty) ...['-headers', other],
      ...extra,
      '-show_entries',
      'format=duration',
      '-of',
      'default=nw=1:nk=1',
      url,
    ]);
    final out = StringBuffer();
    final reading = p.stdout
        .transform(const SystemEncoding().decoder)
        .forEach(out.write);
    unawaited(p.stderr.drain<void>());
    final code = await p.exitCode.timeout(
      timeout,
      onTimeout: () {
        p.kill();
        return -1;
      },
    );
    await reading.timeout(const Duration(seconds: 2), onTimeout: () {});
    if (code != 0) return 0;
    final v = double.tryParse(out.toString().trim()) ?? 0;
    return v.isFinite && v > 0 ? v : 0;
  }

  try {
    final plain = await run(const []);
    if (plain > 0) return plain;
    // Playlists whose pieces pretend to be pictures or fonts.
    return await run(const [
      '-allowed_segment_extensions',
      'ALL',
      '-extension_picky',
      '0',
    ]);
  } catch (_) {
    return 0;
  }
}
