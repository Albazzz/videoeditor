import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:video/services/asr_worker.dart';
import 'package:video/services/audio_feed.dart';

void main() {
  group('AudioFeed 5.1 center channel extraction', () {
    test('hasCenterChannel detects surround layouts with FC', () {
      expect(
        AudioFeed.hasCenterChannel(channels: 6, channelLayout: '5.1'),
        isTrue,
      );
      expect(
        AudioFeed.hasCenterChannel(channels: 6, channelLayout: '5.1(side)'),
        isTrue,
      );
      expect(
        AudioFeed.hasCenterChannel(channels: 8, channelLayout: '7.1'),
        isTrue,
      );
      expect(
        AudioFeed.hasCenterChannel(channels: 3, channelLayout: '3.0'),
        isTrue,
      );
      expect(
        AudioFeed.hasCenterChannel(channels: 2, channelLayout: 'stereo'),
        isFalse,
      );
      expect(
        AudioFeed.hasCenterChannel(channels: 1, channelLayout: 'mono'),
        isFalse,
      );
      expect(
        AudioFeed.hasCenterChannel(channels: 4, channelLayout: 'quad'),
        isFalse,
      );
      expect(
        AudioFeed.hasCenterChannel(channels: 3, channelLayout: '2.1'),
        isFalse,
      );
      expect(
        AudioFeed.hasCenterChannel(channels: 6, channelLayout: null),
        isFalse,
      );
    });

    test('buildFfmpegArgs uses pan=mono|c0=FC only when centerChannel=true', () {
      final stereoArgs = AudioFeed.buildFfmpegArgs(
        input: 'in.mp4',
        outDir: 'out',
        centerChannel: false,
      );
      expect(stereoArgs, contains('aresample=async=1:first_pts=0'));
      expect(stereoArgs.join(' '), isNot(contains('pan=mono|c0=FC')));

      final surroundArgs = AudioFeed.buildFfmpegArgs(
        input: 'in.mp4',
        outDir: 'out',
        centerChannel: true,
      );
      expect(
        surroundArgs,
        contains('pan=mono|c0=FC,aresample=async=1:first_pts=0'),
      );
    });

    test('buildProbeArgs includes headers and HLS flags for HTTP inputs', () {
      final args = AudioFeed.buildProbeArgs(
        input: 'https://cdn.example/master.m3u8',
        headers: {'User-Agent': 'MyUA', 'Referer': 'https://site.example/'},
        hls: true,
      );
      expect(args, containsAllInOrder(['-user_agent', 'MyUA']));
      expect(args, contains('-headers'));
      expect(args, contains('-allowed_segment_extensions'));
      expect(args, contains('-show_entries'));
      expect(args, contains('stream=channels,channel_layout'));
    });

    test('extracts only FC from 5.1 audio and normal mono from stereo', () async {
      final hasTools =
          (await Process.run('ffmpeg', ['-version'])).exitCode == 0 &&
          (await Process.run('ffprobe', ['-version'])).exitCode == 0;
      if (!hasTools) return;

      final tmp = await Directory.systemTemp.createTemp('audio_feed_fc_');
      addTearDown(() => tmp.delete(recursive: true));

      // Create a 5.1 MKA where FL/FR are loud (440 Hz) and FC is pure silence.
      // If AudioFeed extracts only FC, the output WAV must be silent.
      final surroundSilentFc = p.join(tmp.path, 'silent_fc.mka');
      final mkRes = await Process.run('ffmpeg', [
        '-y',
        '-f',
        'lavfi',
        '-i',
        'sine=frequency=440:duration=1',
        '-f',
        'lavfi',
        '-i',
        'anullsrc=r=48000:cl=mono:d=1',
        '-filter_complex',
        '[0:a][0:a][1:a][1:a][1:a][1:a]amerge=inputs=6,channelmap=0|1|2|3|4|5:5.1[a]',
        '-map',
        '[a]',
        '-c:a',
        'aac',
        surroundSilentFc,
      ]);
      expect(mkRes.exitCode, 0, reason: '${mkRes.stderr}');

      final outFc = await Directory(p.join(tmp.path, 'out_fc')).create();
      final feedFc = AudioFeed();
      await feedFc.start(input: surroundSilentFc, outDir: outFc.path);
      final deadline = DateTime.now().add(const Duration(seconds: 10));
      while (!feedFc.done && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(feedFc.done, isTrue);
      expect(feedFc.error, isNull);

      final pcmFc = readPcm16Wav(
        await File(p.join(outFc.path, 'c_00000.wav')).readAsBytes(),
      );
      expect(pcmFc, isNotEmpty);
      final peakSilentFc = _peakAbs(pcmFc);
      expect(peakSilentFc, lessThan(0.01));

      // Create a stereo MKA with loud 440 Hz and ensure normal downmix works.
      final stereoFile = p.join(tmp.path, 'stereo.mka');
      final stRes = await Process.run('ffmpeg', [
        '-y',
        '-f',
        'lavfi',
        '-i',
        'sine=frequency=440:duration=1,aformat=channel_layouts=stereo',
        '-c:a',
        'aac',
        stereoFile,
      ]);
      expect(stRes.exitCode, 0, reason: '${stRes.stderr}');

      final outSt = await Directory(p.join(tmp.path, 'out_st')).create();
      final feedSt = AudioFeed();
      await feedSt.start(input: stereoFile, outDir: outSt.path);
      while (!feedSt.done && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(feedSt.done, isTrue);
      expect(feedSt.error, isNull);

      final pcmSt = readPcm16Wav(
        await File(p.join(outSt.path, 'c_00000.wav')).readAsBytes(),
      );
      expect(_peakAbs(pcmSt), greaterThan(0.05));
    });
  });
}

double _peakAbs(Float32List samples) {
  var peak = 0.0;
  for (final s in samples) {
    final a = s.abs();
    if (a > peak) peak = a;
  }
  return peak;
}
