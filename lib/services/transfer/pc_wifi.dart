import 'dart:async';
import 'package:flutter/foundation.dart';

import '../app_log.dart';
import '../cloud/cloud_bookmarks.dart';
import '../cloud/cloud_library.dart';
import '../cloud/media_probe.dart';
import '../cloud/r2_config.dart';
import '../pc_link.dart';
import '../pc_sync.dart';
import '../video_library.dart';
import 'downloads.dart';
import 'pc_media.dart';

/// A file going from the phone to the computer.
class PcSend {
  PcSend(this.path, this.total);
  final String path;
  final int total;
  int sent = 0;
  double speed = 0;
  String error = '';
  bool done = false, cancelled = false;
  double get progress => total <= 0 ? 0 : (sent / total).clamp(0, 1);
}

/// The phone's side of Wi-Fi videos: what the computer shares, what it
/// offers to send, and files sent to it. Asked only while the Wi-Fi tab
/// is open.
class PcWifi extends ChangeNotifier {
  PcWifi._();
  static final instance = PcWifi._();

  String computer = '';
  String problem = '';
  bool loading = false;
  List<PcMediaFile> files = const [];
  List<PcOffer> offers = const [];
  final sends = <String, PcSend>{};
  final _declined = <String>{};

  bool get paired => PcLink.instance.paired;

  Future<T> _with<T>(Future<T> Function(PcSyncClient c) f) async {
    await PcLink.instance.load();
    final c = PcLink.instance.client();
    try {
      return await f(c);
    } finally {
      c.close();
    }
  }

  /// Lists the computer's shared videos (and checks it answers).
  Future<void> refresh() async {
    await PcLink.instance.load();
    if (!paired) {
      problem = 'Chưa ghép đôi với máy tính';
      notifyListeners();
      return;
    }
    loading = true;
    notifyListeners();
    try {
      computer = await _with((c) => c.hello());
      files = await _with((c) => c.mediaList());
      problem = '';
      await pollOffers();
    } on PcSyncError catch (e) {
      problem = e.message;
    } catch (e) {
      problem = '$e';
    } finally {
      loading = false;
      notifyListeners();
    }
  }

  Future<void> pollOffers() async {
    if (!paired) return;
    try {
      final list = await _with((c) => c.offers());
      offers = [
        for (final o in list)
          if (!_declined.contains(o.id) &&
              Downloads.instance.taskFor('$kPcScheme${o.id}') == null)
            o,
      ];
      if (problem.isNotEmpty) problem = '';
    } on PcSyncError catch (e) {
      problem = e.message;
    } catch (e) {
      problem = '$e';
    }
    notifyListeners();
  }

  Future<void> accept(PcOffer o) async {
    await _with((c) => c.answerOffer(o.id, 'accept'));
    offers = offers.where((x) => x.id != o.id).toList();
    notifyListeners();
    await Downloads.instance.add(
      source: '$kPcScheme${o.id}',
      name: o.name,
      total: o.size,
      sha256: o.sha256,
      offerId: o.id,
    );
  }

  Future<void> decline(PcOffer o) async {
    _declined.add(o.id);
    offers = offers.where((x) => x.id != o.id).toList();
    notifyListeners();
    try {
      await _with((c) => c.answerOffer(o.id, 'decline'));
    } catch (_) {}
  }

  /// Keeps a shared video on the phone (only when you choose to).
  Future<void> download(PcMediaFile f) => Downloads.instance.add(
    source: '$kPcScheme${f.id}',
    name: f.name,
    total: f.size,
  );

  /// Sends a video from the phone to the computer's "Video Sub" folder.
  Future<void> send(VideoItem item) async {
    final path = item.file.path;
    if (sends[path] case final s? when !s.done && s.error.isEmpty) return;
    final s = sends[path] = PcSend(path, await item.file.length());
    notifyListeners();
    final clock = Stopwatch()..start();
    try {
      await _with(
        (c) => c.upload(
          item.file,
          item.name,
          cancelled: () => s.cancelled,
          onSent: (sent, _) {
            s.sent = sent;
            final secs = clock.elapsedMilliseconds / 1000;
            if (secs > 1) s.speed = sent / secs;
            notifyListeners();
          },
        ),
      );
      s.done = true;
      AppLog.i('máy tính', 'Đã gửi ${item.name} sang máy tính');
    } on PcSyncError catch (e) {
      s.error = e.message;
    } catch (e) {
      s.error = '$e';
    } finally {
      s.speed = 0;
      notifyListeners();
    }
  }

  void cancelSend(String path) {
    sends[path]?.cancelled = true;
    sends.remove(path);
    notifyListeners();
  }
}

/// Wires downloads to the cloud and the computer; the phone calls it once.
void setupTransfers() {
  CloudBookmarks.instance.start();
  final d = Downloads.instance;
  d.register(kCloudScheme, (source) async {
    await CloudLibrary.instance.load();
    return CloudLibrary.instance.linkFor(
      source.substring(kCloudScheme.length),
      expires: const Duration(hours: 6),
    );
  });
  d.register(
    kPcScheme,
    (source) => PcLink.instance.fileUri(source.substring(kPcScheme.length)),
  );
  d.keeper = (part, name) => VideoLibrary.adopt(part, name);
  d.beforeStart = (t) async {
    if (!t.source.startsWith(kCloudScheme)) return null;
    await R2Settings.instance.load();
    if (R2Settings.instance.wifiOnly && !await onWifi()) {
      return 'Chờ Wi-Fi: đang dùng dữ liệu di động (tắt "Chỉ khi có Wi-Fi" '
          'trong Cài đặt Cloud để tải bằng 4G)';
    }
    return null;
  };
  d.onDone = (t) {
    if (t.offerId.isEmpty) return;
    unawaited(() async {
      try {
        await PcWifi.instance._with((c) => c.answerOffer(t.offerId, 'done'));
      } catch (_) {}
    }());
  };
  unawaited(d.load());
}
