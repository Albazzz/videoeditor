import '../widgets/media_browser.dart';
import 'dart:async';

import 'package:flutter/material.dart';

import '../services/cloud/storage_quota.dart';
import '../services/pc_link.dart';
import '../services/subtitle_store.dart';
import '../services/transfer/downloads.dart';
import '../services/transfer/pc_media.dart';
import '../services/transfer/pc_wifi.dart';
import '../services/watch_position.dart';
import '../widgets/common.dart';
import '../widgets/pc_link_ui.dart';
import '../widgets/video_tile.dart';
import 'media_player.dart';

/// Videos on the computer over the home Wi-Fi: watched straight from it
/// (nothing kept on the phone), or saved when you choose. Also where the
/// computer's "send to phone" requests show up.
class WifiTab extends StatefulWidget {
  const WifiTab({super.key, this.onSaved});

  /// A video was saved on the phone (the Local list reloads).
  final VoidCallback? onSaved;

  @override
  State<WifiTab> createState() => _WifiTabState();
}

class _WifiTabState extends State<WifiTab> {
  final _wifi = PcWifi.instance;
  final _downloads = Downloads.instance;
  Timer? _poll;
  int _doneSeen = 0;

  @override
  void initState() {
    super.initState();
    _downloads.addListener(_onDownloads);
    unawaited(_open());
    // Only while this tab is open: the computer cannot call the phone.
    _poll = Timer.periodic(const Duration(seconds: 5), (_) {
      if (_wifi.paired && !_wifi.loading) unawaited(_wifi.pollOffers());
    });
  }

  @override
  void dispose() {
    _poll?.cancel();
    _downloads.removeListener(_onDownloads);
    super.dispose();
  }

  void _onDownloads() {
    final done = _downloads.tasks
        .where((t) => t.state == DownloadState.done)
        .length;
    if (done > _doneSeen) widget.onSaved?.call();
    _doneSeen = done;
  }

  Future<void> _open() async {
    await PcLink.instance.load();
    await _downloads.load();
    _doneSeen = _downloads.tasks
        .where((t) => t.state == DownloadState.done)
        .length;
    if (_wifi.paired) {
      unawaited(PcLink.instance.syncPhoneQueue());
      await _wifi.refresh();
    }
    if (mounted) setState(() {});
  }

  Future<void> _pair() async {
    if (await pairWithPc(context)) {
      unawaited(PcLink.instance.syncPhoneQueue());
      await _wifi.refresh();
    }
    if (mounted) setState(() {});
  }

  Future<void> _refresh() async {
    unawaited(PcLink.instance.syncPhoneQueue());
    await _wifi.refresh();
  }

  Future<void> _accept(PcOffer o) async {
    try {
      await _wifi.accept(o);
      if (mounted) toast(context, 'Đang nhận "${o.name}"');
    } catch (e) {
      if (mounted) toast(context, '$e');
    }
  }

  String _page(PcMediaFile f) => '$kPcScheme${f.id}';

  void _act(PcMediaFile f, String action) {
    switch (action) {
      case 'play':
        openMediaPage(context, _page(f), title: f.name);
      case 'download':
        _wifi.download(f);
        toast(context, 'Đang tải "${f.name}" về máy');
      case 'info':
        showVideoInfo(context, f.name, {
          'Nơi lưu':
              'Máy tính${f.folder.isEmpty ? '' : ' · thư mục ${f.folder}'}',
          'Dung lượng': formatBytes(f.size),
          'Ngày': dateText(
            f.modified > 0
                ? DateTime.fromMillisecondsSinceEpoch(f.modified)
                : null,
          ),
        });
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return ListenableBuilder(
      listenable: Listenable.merge([_wifi, _downloads]),
      builder: (context, _) {
        final incoming = [
          for (final t in _downloads.tasks)
            if (t.source.startsWith(kPcScheme) &&
                t.offerId.isNotEmpty &&
                t.state != DownloadState.done)
              t,
        ];
        return RefreshIndicator(
          onRefresh: _refresh,
          child: MediaBrowser(
            screen: 'wifi',
            bottom: 96,
            itemCount: _wifi.paired ? _wifi.files.length : 0,
            itemBuilder: (_, i) => _tile(_wifi.files[i]),
            headers: [
              _status(theme),
              const PcWorkCard(),
              const PhoneQueueTransferCard(),
              for (final o in _wifi.offers)
                Card(
                  margin: const EdgeInsets.fromLTRB(12, 6, 12, 6),
                  color: theme.colorScheme.secondaryContainer,
                  child: ListTile(
                    leading: const Icon(Icons.download_for_offline_outlined),
                    title: Text('Máy tính muốn gửi: ${o.name}'),
                    subtitle: Text(formatBytes(o.size)),
                    trailing: Wrap(
                      spacing: 4,
                      children: [
                        TextButton(
                          onPressed: () => _wifi.decline(o),
                          child: const Text('Từ chối'),
                        ),
                        FilledButton(
                          onPressed: () => _accept(o),
                          child: const Text('Nhận'),
                        ),
                      ],
                    ),
                  ),
                ),
              for (final t in incoming)
                ListTile(
                  leading: const Icon(Icons.downloading),
                  title: Text(
                    t.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  subtitle: downloadStatus(t, _downloads),
                ),
              if (_wifi.paired) ...[
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
                  child: Text(
                    _wifi.files.isEmpty
                        ? 'Máy tính chưa chia sẻ video nào'
                        : 'Video trên máy tính (${_wifi.files.length})',
                    style: TextStyle(
                      color: theme.colorScheme.primary,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                if (_wifi.files.isEmpty && _wifi.problem.isEmpty)
                  const Padding(
                    padding: EdgeInsets.all(24),
                    child: Text(
                      'Trên app máy tính, thêm thư mục vào "Thư mục chia sẻ '
                      'cho điện thoại", rồi kéo xuống để tải lại.',
                      textAlign: TextAlign.center,
                    ),
                  ),
              ],
            ],
          ),
        );
      },
    );
  }

  Widget _status(ThemeData theme) {
    final link = PcLink.instance;
    final ok =
        _wifi.paired && _wifi.problem.isEmpty && _wifi.computer.isNotEmpty;
    return ListTile(
      leading: Icon(
        !_wifi.paired
            ? Icons.link_off
            : ok
            ? Icons.computer
            : Icons.wifi_off,
        color: ok ? Colors.green : theme.colorScheme.error,
      ),
      title: Text(
        !_wifi.paired
            ? 'Chưa ghép đôi với máy tính'
            : ok
            ? 'Đã kết nối: ${_wifi.computer}'
            : 'Không thấy máy tính',
      ),
      subtitle: Text(
        !_wifi.paired
            ? 'Mở app Video Sub trên máy tính rồi nhập địa chỉ và mã'
            : _wifi.problem.isNotEmpty
            ? _wifi.problem
            : link.address,
      ),
      trailing: _wifi.loading
          ? const SizedBox(
              width: 18,
              height: 18,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : _wifi.paired
          ? IconButton(
              tooltip: 'Tải lại',
              icon: const Icon(Icons.refresh),
              onPressed: _refresh,
            )
          : FilledButton(onPressed: _pair, child: const Text('Ghép đôi')),
      onLongPress: _pair,
    );
  }

  Widget _tile(PcMediaFile f) {
    final task = _downloads.taskFor(_page(f));
    return VideoTile(
      title: f.name,
      details: [formatBytes(f.size), if (f.folder.isNotEmpty) f.folder],
      place: (Icons.computer, 'Máy tính'),
      watched: WatchPosition.peek(SubtitleStore.idFor(_page(f))),
      status: task == null ? null : downloadStatus(task, _downloads),
      onTap: () => openMediaPage(context, _page(f), title: f.name),
      onAction: (a) => _act(f, a),
      actions: const [
        PopupMenuItem(value: 'play', child: Text('Phát trực tiếp')),
        PopupMenuItem(value: 'download', child: Text('Tải về máy')),
        PopupMenuItem(value: 'info', child: Text('Thông tin')),
      ],
    );
  }
}
