import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video/models/cue.dart';
import 'package:video/services/app_log.dart';
import 'package:video/services/audio_availability.dart';
import 'package:video/services/audio_feed.dart';
import 'package:video/services/background_subtitles.dart';
import 'package:video/services/full_audio_download.dart';
import 'package:video/services/hls_proxy.dart';
import 'package:video/services/openrouter_translator.dart';
import 'package:video/services/retained_audio.dart';
import 'package:video/services/subtitle_session.dart';
import 'package:video/services/transfer/media_relay.dart';

class _NoopFeed extends AudioFeed {
  @override
  Future<void> start({
    required String input,
    required String outDir,
    Map<String, String> headers = const {},
    double startSec = 0,
    double? lengthSec,
    bool hls = false,
  }) async {
    done = true;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  tearDown(() {
    HlsProxy.resetSequentialHosts();
    OpenRouterTranslator.resetRateLimits();
  });

  test(
    'HLS 404 tries a segment at most twice, reloads playlist once, then stops',
    () async {
      final segCalls = <String, int>{};
      var playlistCalls = 0;
      final origin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => origin.close(force: true));
      origin.listen((req) async {
        final path = req.uri.path;
        if (path == '/list.m3u8') {
          playlistCalls++;
          req.response.write(
            '#EXTM3U\n#EXTINF:4,\nseg1.ts\n#EXTINF:4,\nseg2.ts\n#EXTINF:4,\nseg3.ts\n#EXTINF:4,\nseg4.ts\n',
          );
        } else {
          segCalls[path] = (segCalls[path] ?? 0) + 1;
          req.response.statusCode = 404;
        }
        await req.response.close();
      });

      final proxy = await HlsProxy.start({}, notFoundDelay: Duration.zero);
      addTearDown(proxy.close);

      final client = HttpClient();
      addTearDown(() => client.close(force: true));
      Future<int> getStatus(String url) async {
        final req = await client.getUrl(Uri.parse(url));
        final res = await req.close();
        await res.drain<void>();
        return res.statusCode;
      }

      final listUrl = proxy.urlFor('http://127.0.0.1:${origin.port}/list.m3u8');
      final listBody = await (await (await client.getUrl(
        Uri.parse(listUrl),
      )).close()).transform(utf8.decoder).join();
      final segUrls = listBody
          .split('\n')
          .where((l) => l.startsWith('http'))
          .toList();
      expect(segUrls, hasLength(4));

      // Asking the same dead segments repeatedly only hits origin at most twice each.
      for (var round = 0; round < 3; round++) {
        for (final u in segUrls) {
          expect(await getStatus(u), 404);
        }
      }
      expect(proxy.expired, isTrue);
      expect(proxy.lastError, contains('Link phim đã hết hạn'));
      expect(playlistCalls, 2);
      for (final c in segCalls.values) {
        expect(c, lessThanOrEqualTo(2));
      }

      // FullAudioDownload stops immediately without retrying when proxy reports expired.
      final tmp = await Directory.systemTemp.createTemp('hls_exp_');
      addTearDown(() => tmp.delete(recursive: true));
      final store = RetainedAudioStore(
        baseDirectory: () async => Directory('${tmp.path}/audio'),
      );
      final archive = await store.create('exp', duration: 60);
      addTearDown(archive.close);
      var feedStarts = 0;
      final download = FullAudioDownload(
        videoId: 'exp',
        store: store,
        archive: archive,
        duration: () => 60,
        source: () async => listUrl,
        headers: () => const {},
        hls: () => true,
        createFeed: () {
          feedStarts++;
          return _NoopFeed();
        },
        nextGeneration: () => 1,
        onProgress: (_) {},
        onStatus: (_) {},
        isExpired: () => proxy.expired,
        proxyError: () => proxy.lastError,
        retryDelay: Duration.zero,
      );
      await expectLater(download.run(), throwsA(isA<ExpiredAudioException>()));
      expect(feedStarts, 1);
    },
  );

  test(
    'MP4 host with bad Range switches to 1 sequential connection and incomplete endOfAudio stays incomplete',
    () async {
      final incomplete = AudioAvailability(
        duration: 600,
        ranges: const [(0, 120)],
        endOfAudio: 120,
      );
      expect(incomplete.complete, isFalse);
      expect(incomplete.total, 600);

      final origin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => origin.close(force: true));
      var inFlight = 0, peakInFlight = 0;
      final data = Uint8List.fromList(List.generate(256, (i) => i));
      origin.listen((req) async {
        inFlight++;
        if (inFlight > peakInFlight) peakInFlight = inFlight;
        await Future<void>.delayed(const Duration(milliseconds: 20));
        inFlight--;
        // First connection on offset > 0 returns 200 without Content-Range (triggers sequential fallback).
        if (HlsProxy.sequentialHosts.isEmpty &&
            req.headers.value('range') != null) {
          req.response.statusCode = 200;
          req.response.add(data);
        } else {
          final m = RegExp(
            r'bytes=(\d+)-(\d+)',
          ).firstMatch(req.headers.value('range') ?? '');
          final s = int.parse(m?[1] ?? '0');
          final e = (int.parse(
            m?[2] ?? '${data.length - 1}',
          )).clamp(0, data.length - 1);
          req.response.statusCode = 206;
          req.response.headers.set(
            'content-range',
            'bytes $s-$e/${data.length}',
          );
          req.response.add(data.sublist(s, e + 1));
        }
        await req.response.close();
      });

      final proxy = await HlsProxy.start({});
      addTearDown(proxy.close);
      final url = Uri.parse(
        proxy.urlForFile('http://127.0.0.1:${origin.port}/v.mp4'),
      );
      final client = HttpClient();
      addTearDown(() => client.close(force: true));
      final req = await client.getUrl(url);
      req.headers.set('range', 'bytes=10-50');
      final res = await req.close();
      final body = await res.expand((c) => c).toList();
      expect(res.statusCode, 206);
      expect(body, data.sublist(10, 51));
      expect(HlsProxy.sequentialHosts, contains('127.0.0.1'));
      expect(peakInFlight, 1);
    },
  );

  test(
    'MediaRelay sends TLS ClientHello on https upstreams even on re-sign',
    () async {
      SharedPreferences.setMockInitialValues({});
      final srv = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(srv.close);
      final firstBytes = <int>[];
      srv.listen((socket) async {
        try {
          final chunk = await socket.first;
          if (chunk.isNotEmpty) firstBytes.add(chunk.first);
        } catch (_) {}
        socket.destroy();
      });
      final relay = MediaRelay.withBinder(
        (_) => HttpServer.bind(InternetAddress.loopbackIPv4, 0),
        resolve: (_, _) async =>
            Uri.parse('https://127.0.0.1:${srv.port}/v.mp4'),
      );
      final url = Uri.parse(await relay.urlFor('vsub-cloud:video.mp4'));
      final client = HttpClient();
      addTearDown(() => client.close(force: true));
      final req = await client.getUrl(url);
      final res = await req.close();
      await res.drain<void>();
      expect(firstBytes, isNotEmpty);
      // 0x16 = TLS Handshake record, never 0x47 ('G' from plain HTTP GET).
      expect(firstBytes, everyElement(0x16));
    },
  );

  test(
    'OpenRouterTranslator disables review after 3 failures and caps slow batches below 80',
    () async {
      var reviewCalls = 0;
      final batchSizes = <int>[];
      final t = OpenRouterTranslator(
        apiKey: 'k',
        model: 'm',
        review: true,
        gatherFor: Duration.zero,
        holdFor: Duration.zero,
        retryDelay: Duration.zero,
        client: MockClient((req) async {
          final body = jsonDecode(req.body) as Map<String, dynamic>;
          final msgs = body['messages'] as List;
          final sys = '${msgs.first['content']}';
          if (sys.contains('Review meaning')) {
            reviewCalls++;
            return http.Response('error', 400);
          }
          final user = jsonDecode('${msgs.last['content'].split('\n\n').last}');
          final linesMap = (user['lines'] as Map).cast<String, dynamic>();
          batchSizes.add(linesMap.length);
          return http.Response.bytes(
            utf8.encode(
              jsonEncode({
                'choices': [
                  {
                    'message': {
                      'content': jsonEncode({
                        for (final k in linesMap.keys) k: 'vi-$k',
                      }),
                    },
                  },
                ],
              }),
            ),
            200,
          );
        }),
      );
      addTearDown(t.dispose);

      // 4 consecutive single-line chunks: review fails 3 times and stops on the 4th.
      for (var i = 0; i < 4; i++) {
        await t.translateBatch(['Line $i'], 'en');
      }
      expect(reviewCalls, 3);

      // Even with 100 lines, batches never expand to 80 lines.
      final hundred = [for (var i = 0; i < 100; i++) 'Sentence $i'];
      await t.translateBatch(hundred, 'en');
      expect(batchSizes.where((n) => n >= 80), isEmpty);
      expect(batchSizes.every((n) => n <= 40), isTrue);
    },
  );

  test(
    'BackgroundSubtitles logs permission denial once and ignores resume retries',
    () async {
      const channel = MethodChannel('test/subtitle_once');
      var calls = 0;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            calls++;
            throw PlatformException(
              code: 'subtitle_progress',
              message: 'iOS chưa cho phép hiển thị tiến trình nền',
            );
          });
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null),
      );
      final progress = BackgroundSubtitles(channel: channel, enabled: true);
      final job = Object();
      progress.begin(job);
      await progress.flush();
      expect(calls, 1);
      expect(progress.permissionDenied, isTrue);

      // App resumes do not retry after denial.
      progress.refreshNative(fromResume: true);
      await progress.flush();
      expect(calls, 1);
    },
  );

  test(
    'Bad file descriptor logs as info instead of error on retries',
    () async {
      final dir = await Directory.systemTemp.createTemp('log_bfd_');
      addTearDown(() => dir.delete(recursive: true));
      await AppLog.init(directory: dir);
      final t = OpenRouterTranslator(
        apiKey: 'k',
        model: 'm',
        retryDelay: Duration.zero,
        client: MockClient((_) async {
          throw http.ClientException('Bad file descriptor');
        }),
      );
      addTearDown(t.dispose);

      await expectLater(
        t.translateBatch(['Hi'], 'en'),
        throwsA(isA<OpenRouterError>()),
      );
      final logs = await File(AppLog.path!).readAsString();
      expect(logs, contains('Bad file descriptor'));
      expect(logs, isNot(contains('LỖI: Bỏ sau')));
    },
  );

  test('SubtitleSession timing pauses during context approval', () async {
    final s = SubtitleSession(
      input: 'https://example.test/v.mp4',
      videoId: 'vid-timing',
      language: 'en',
      requireApproval: true,
      initialCues: const [Cue(start: 0, end: 1, text: 'Hi', source: 'Hi')],
    )..audioTitle = 'Phim Test';
    addTearDown(s.dispose);
    await s.start(0);
    s.approveContext('Tóm tắt');
    expect(s.awaitingApproval, isFalse);
  });
}
