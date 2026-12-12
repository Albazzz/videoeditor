import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:video/services/cloud/media_optimization.dart';
import 'package:video/services/cloud/media_probe.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('compression keeps original scale and bitrate as upper bounds', () {
    const input = MediaInfo(videoBitrate: 1000000, fps: 25);
    final balanced = MediaOptimization.encodeArguments(
      'input.mp4',
      'out.mp4',
      input,
      UploadMode.balanced,
      'libx264',
    );
    final small = MediaOptimization.encodeArguments(
      'input.mp4',
      'out.mp4',
      input,
      UploadMode.small,
      'h264_videotoolbox',
    );
    String argument(List<String> args, String name) =>
        args[args.indexOf(name) + 1];
    expect(argument(balanced, '-g'), '50');
    expect(argument(balanced, '-keyint_min'), '25');
    expect(argument(balanced, '-sc_threshold'), '0');
    expect(argument(balanced, '-b:v'), '680000');
    expect(argument(balanced, '-vf'), contains('min(iw\\,1920)'));
    expect(argument(small, '-b:v'), '420000');
    expect(argument(small, '-g'), '50');
    expect(small, isNot(contains('-sc_threshold')));
    expect(UploadMode.fromName(null), UploadMode.faststart);
  });

  test('prefix checks the order of MP4 atoms without reading the payload', () {
    Uint8List atom(String type) =>
        Uint8List.fromList([0, 0, 0, 8, ...type.codeUnits]);
    expect(
      moovInPrefix(Uint8List.fromList([...atom('ftyp'), ...atom('moov')])),
      isTrue,
    );
    expect(
      moovInPrefix(Uint8List.fromList([...atom('ftyp'), ...atom('mdat')])),
      isFalse,
    );
    expect(moovInPrefix(atom('ftyp')), isNull);
  });

  test(
    'FFmpeg faststart and H.264 modes produce verified copies',
    () async {
      try {
        if ((await Process.run('ffmpeg', ['-version'])).exitCode != 0 ||
            (await Process.run('ffprobe', ['-version'])).exitCode != 0) {
          markTestSkipped('FFmpeg and FFprobe are required');
          return;
        }
      } on ProcessException {
        markTestSkipped('FFmpeg and FFprobe are required');
        return;
      }
      final dir = await Directory.systemTemp.createTemp('vsub_ffmpeg_test');
      addTearDown(() => dir.delete(recursive: true));
      const channel = MethodChannel('vsub/storage');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (_) async => 1000000000);
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final input = File(p.join(dir.path, 'input.mp4'));
      final create = await Process.run('ffmpeg', [
        '-v',
        'error',
        '-f',
        'lavfi',
        '-i',
        'testsrc2=size=640x360:rate=30',
        '-f',
        'lavfi',
        '-i',
        'sine=frequency=440:sample_rate=48000',
        '-t',
        '12',
        '-c:v',
        'libx264',
        '-threads',
        '2',
        '-b:v',
        '1600k',
        '-g',
        '180',
        '-keyint_min',
        '180',
        '-sc_threshold',
        '0',
        '-c:a',
        'aac',
        input.path,
      ]);
      expect(create.exitCode, 0, reason: '${create.stderr}');
      final info = (await MediaProbe.info(input.path, keyframes: true))!;
      final sourceSize = await input.length();
      expect(info.faststart, isFalse);
      expect(info.keyframeGap, closeTo(6, .1));
      for (final mode in [
        UploadMode.faststart,
        UploadMode.balanced,
        UploadMode.small,
      ]) {
        final output = File(p.join(dir.path, '${mode.name}.mp4'));
        final timer = Stopwatch()..start();
        final prepared = await MediaOptimization.prepare(
          input,
          output,
          mode,
          info: info,
          checkKeyframes: true,
        );
        expect(prepared, isNotNull, reason: mode.name);
        expect(prepared!.faststart, isTrue);
        expect(prepared.duration, closeTo(info.duration, .5));
        expect(prepared.keyframeGap, closeTo(mode.compresses ? 2 : 6, .1));
        expect(prepared.width, info.width);
        final size = await output.length();
        if (mode.compresses) expect(size, lessThan(sourceSize));
        // Include real FFmpeg measurements in the test runner's output.
        // ignore: avoid_print
        print(
          '${mode.name}: $sourceSize -> $size bytes; keyframes ${info.keyframeGap} -> '
          '${prepared.keyframeGap}s; ${timer.elapsedMilliseconds}ms',
        );
      }
      expect(await moovFirst(input), isFalse);
      expect(await input.length(), sourceSize);
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
