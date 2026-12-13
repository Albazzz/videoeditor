import 'dart:io';
import 'dart:math';
import 'package:flutter_test/flutter_test.dart';
import 'package:video/services/hls_proxy.dart';
import 'package:video/services/audio_feed.dart';

void main() {
  test(
    '2 h AAC · 80 ms per HTTP request',
    () async {
      final dir = await Directory.systemTemp.createTemp('vsub_perf');
      addTearDown(() => dir.delete(recursive: true));
      Future<void> generate(List<String> args) async {
        final r = await Process.run('ffmpeg', [
          '-nostdin',
          '-loglevel',
          'error',
          ...args,
        ], workingDirectory: dir.path);
        expect(r.exitCode, 0, reason: '${r.stderr}');
      }

      await generate([
        '-f',
        'lavfi',
        '-i',
        'sine=frequency=330:sample_rate=16000:duration=7200',
        '-c:a',
        'aac',
        '-b:a',
        '48k',
        '-movflags',
        '+faststart',
        'src.mp4',
      ]);
      await generate([
        '-i',
        'src.mp4',
        '-c',
        'copy',
        '-f',
        'hls',
        '-hls_time',
        '30',
        '-hls_list_size',
        '0',
        'src.m3u8',
      ]);
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      int count = 0, active = 0, peak = 0;
      server.listen((req) async {
        count++;
        peak = max(peak, ++active);
        try {
          await Future<void>.delayed(const Duration(milliseconds: 80));
          final f = File('${dir.path}/${req.uri.pathSegments.last}');
          final size = await f.length();
          final match = RegExp(
            r'bytes=(\d+)-(\d*)',
          ).firstMatch(req.headers.value('range') ?? '');
          final start = int.tryParse(match?[1] ?? '') ?? 0;
          final end = min(size - 1, int.tryParse(match?[2] ?? '') ?? size - 1);
          if (match != null) {
            req.response.statusCode = 206;
            req.response.headers.set(
              'content-range',
              'bytes $start-$end/$size',
            );
          }
          req.response.contentLength = end - start + 1;
          await req.response.addStream(f.openRead(start, end + 1));
          await req.response.close();
        } on IOException {
          // ffmpeg can seek before a response finishes.
        } finally {
          active--;
        }
      });
      for (final hls in [false, true]) {
        final relay = await HlsProxy.start({});
        final url =
            'http://127.0.0.1:${server.port}/src.${hls ? 'm3u8' : 'mp4'}';
        final out = await dir.createTemp();
        final feed = AudioFeed();
        count = active = peak = 0;
        final timer = Stopwatch()..start();
        await feed.start(
          input: hls ? relay.urlFor(url) : relay.urlForFile(url),
          outDir: out.path,
          hls: hls,
        );
        int? first;
        while (!feed.done) {
          if (first == null && await File('${out.path}/c_00001.wav').exists()) {
            first = timer.elapsedMilliseconds;
          }
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        timer.stop();
        await relay.close();
        expect(feed.error, isNull, reason: feed.error);
        expect(await out.list().length, greaterThanOrEqualTo(721));
        stdout.writeln(
          'hls=$hls firstWavMs=$first totalMs=${timer.elapsedMilliseconds} requests=$count maxParallel=$peak',
        );
      }
    },
    timeout: const Timeout(Duration(minutes: 5)),
    skip: !const bool.fromEnvironment('RUN_BENCH'),
  );
}
