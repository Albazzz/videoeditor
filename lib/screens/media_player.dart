import 'package:flutter/material.dart';

import '../services/app_log.dart';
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
  final relay = MediaRelay.instance;
  final cloud = isCloudPage(page);
  String url;
  var viaRelay = true;
  try {
    if (cloud) await CloudLibrary.instance.load();
    url = await relay.urlFor(page);
  } catch (e) {
    AppLog.e('phát video', 'Không mở được relay (${e.runtimeType})');
    if (!cloud) {
      if (context.mounted) toast(context, 'Không mở được relay video máy tính');
      return;
    }
    try {
      url = CloudLibrary.instance
          .linkFor(cloudKeyOf(page), expires: const Duration(hours: 6))
          .toString();
      viaRelay = false;
      AppLog.i('phát video', 'Dùng kết nối HTTPS trực tiếp tới R2');
    } catch (_) {
      if (context.mounted) toast(context, 'Không mở được video Cloud');
      return;
    }
  }
  var name = title;
  if (name == null) {
    if (isCloudPage(page)) {
      name = CloudLibrary.instance.byKey(cloudKeyOf(page))?.name;
    } else if (page.startsWith(kPcScheme)) {
      final id = page.substring(kPcScheme.length);
      name = PcWifi.instance.files.where((f) => f.id == id).firstOrNull?.name;
    }
    name ??= (await SubtitleStore.load(SubtitleStore.idFor(page)))?.title;
  }
  final shown = name ?? 'Video';
  if (!context.mounted) return;
  if (viaRelay) relay.problem.value = '';
  final route = MaterialPageRoute<void>(
    builder: (ctx) => PlayerScreen(
      title: shown,
      url: url,
      page: page,
      startAt: startAt,
      autoSubtitles: resume,
      problem: viaRelay ? relay.problem : null,
      onRetry: (at) => openMediaPage(
        ctx,
        page,
        title: shown,
        resume: resume,
        startAt: at,
        replace: true,
      ),
    ),
  );
  if (replace) {
    await Navigator.pushReplacement(context, route);
  } else {
    await Navigator.push(context, route);
  }
}
