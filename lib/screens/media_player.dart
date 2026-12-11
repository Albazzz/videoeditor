import 'package:flutter/material.dart';

import '../services/cloud/cloud_library.dart';
import '../services/subtitle_store.dart';
import '../services/transfer/media_relay.dart';
import '../services/transfer/pc_media.dart';
import '../services/transfer/pc_wifi.dart';
import '../widgets/common.dart';
import 'player_screen.dart';

/// Plays a cloud video (`vsub-cloud:KEY`) or one on the computer
/// (`vsub-pc:ID`) in the usual player, through the relay. Subtitles and the
/// place you stopped are kept under that page, like a web video.
Future<void> openMediaPage(
  BuildContext context,
  String page, {
  String? title,
  bool resume = false,
  double startAt = 0,
  bool replace = false,
}) async {
  final String url;
  try {
    url = await MediaRelay.instance.urlFor(page);
  } catch (e) {
    if (context.mounted) toast(context, 'Không mở được video: $e');
    return;
  }
  var name = title;
  if (name == null) {
    if (isCloudPage(page)) {
      await CloudLibrary.instance.load();
      name = CloudLibrary.instance.byKey(cloudKeyOf(page))?.name;
    } else if (page.startsWith(kPcScheme)) {
      final id = page.substring(kPcScheme.length);
      name = PcWifi.instance.files.where((f) => f.id == id).firstOrNull?.name;
    }
    name ??= (await SubtitleStore.load(SubtitleStore.idFor(page)))?.title;
  }
  final shown = name ?? 'Video';
  if (!context.mounted) return;
  MediaRelay.instance.problem.value = '';
  final route = MaterialPageRoute<void>(
    builder: (ctx) => PlayerScreen(
      title: shown,
      url: url,
      page: page,
      startAt: startAt,
      autoSubtitles: resume,
      problem: MediaRelay.instance.problem,
      onRetry: (at) =>
          openMediaPage(ctx, page, title: shown, startAt: at, replace: true),
    ),
  );
  if (replace) {
    await Navigator.pushReplacement(context, route);
  } else {
    await Navigator.push(context, route);
  }
}
