import 'package:flutter/material.dart';

import '../services/app_log.dart';
import '../services/cloud/cloud_library.dart';
import '../services/cloud/media_probe.dart';
import '../services/open_page.dart';
import '../services/subtitle_store.dart';
import '../services/transfer/media_relay.dart';
import '../services/transfer/pc_media.dart';
import '../services/transfer/pc_wifi.dart';
import '../services/transfer/playback_stats.dart';
import '../widgets/common.dart';
import 'player_screen.dart';

/// Plays a cloud video (`vsub-cloud:KEY`) or one on the computer
/// (`vsub-pc:ID`) in the usual player. Subtitles and the
/// place you stopped are kept under that page, like a web video.
Future<void> openMediaPage(
  BuildContext context,
  String page, {
  String? title,
  bool resume = false,
  double startAt = 0,
  bool replace = false,
  bool direct = false,
}) async {
  final relay = MediaRelay.instance;
  final library = CloudLibrary.instance;
  final cloud = isCloudPage(page);
  final stats = PlaybackStats(cloud ? 'Cloud relay' : 'Wi-Fi relay');
  final restart = takeRestart(page);
  String? url;
  var viaRelay = !cloud || !direct;
  try {
    if (cloud) await library.load();
    if (viaRelay) url = await relay.urlFor(page, stats: stats);
  } catch (e) {
    AppLog.e('phát video', 'Không mở được relay (${e.runtimeType})');
    if (!cloud) {
      if (context.mounted) toast(context, 'Không mở được relay video máy tính');
      return;
    }
    viaRelay = false;
  }
  if (!viaRelay) {
    try {
      url = library
          .linkFor(cloudKeyOf(page), expires: const Duration(hours: 6))
          .toString();
      stats.source = 'Cloud trực tiếp';
      AppLog.i('phát video', 'Dùng kết nối HTTPS trực tiếp tới R2');
    } catch (_) {
      if (context.mounted) toast(context, 'Không mở được video Cloud');
      return;
    }
  }
  var name = title;
  if (name == null) {
    if (isCloudPage(page)) {
      name = library.byKey(cloudKeyOf(page))?.name;
    } else if (page.startsWith(kPcScheme)) {
      final id = page.substring(kPcScheme.length);
      name = PcWifi.instance.files.where((f) => f.id == id).firstOrNull?.name;
    }
    name ??= (await SubtitleStore.load(SubtitleStore.idFor(page)))?.title;
  }
  final shown = name ?? 'Video';
  if (url == null) return;
  final playbackUrl = url;
  if (!context.mounted) {
    if (viaRelay) relay.forgetPlayback(playbackUrl);
    return;
  }
  if (viaRelay) relay.problem.value = '';
  if (cloud) {
    final known = library.byKey(cloudKeyOf(page));
    stats.media(info: known?.info, bytes: known?.size);
  } else {
    final id = page.substring(kPcScheme.length);
    final known = PcWifi.instance.files.where((f) => f.id == id).firstOrNull;
    stats.media(bytes: known?.size);
  }
  final route = MaterialPageRoute<void>(
    builder: (ctx) => PlayerScreen(
      title: shown,
      url: playbackUrl,
      page: page,
      startAt: startAt,
      autoSubtitles: resume,
      stats: stats,
      inspectStream: cloud
          ? () async {
              try {
                final sample = await library.client().readPrefix(
                  cloudKeyOf(page),
                );
                stats.media(
                  faststart: moovInPrefix(sample.bytes),
                  type: sample.contentType,
                );
              } catch (e) {
                AppLog.i(
                  'stream',
                  'Cloud chưa đọc được moov/Content-Type (${e.runtimeType})',
                );
              }
            }
          : null,
      resumePosition: !replace && !restart,
      problem: viaRelay ? stats.relayProblem : null,
      onRetry: (at) => openMediaPage(
        ctx,
        page,
        title: shown,
        resume: resume,
        startAt: at,
        replace: true,
        direct: !viaRelay,
      ),
      switchStreamLabel: cloud
          ? (viaRelay ? 'Thử phát trực tiếp' : 'Thử phát qua relay')
          : null,
      onSwitchStream: cloud
          ? (at) => openMediaPage(
              ctx,
              page,
              title: shown,
              startAt: at,
              replace: true,
              direct: viaRelay,
            )
          : null,
    ),
  );
  try {
    if (replace) {
      await Navigator.pushReplacement(context, route);
    } else {
      await Navigator.push(context, route);
    }
  } finally {
    if (viaRelay) relay.forgetPlayback(playbackUrl);
  }
}
