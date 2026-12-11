import 'dart:async';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import '../screens/cloud_settings_screen.dart';
import '../services/cloud/cloud_library.dart';
import '../services/cloud/cloud_upload.dart';
import '../services/cloud/r2_client.dart';
import '../services/cloud/storage_quota.dart';
import '../services/transfer/downloads.dart';
import '../services/transfer/pc_media.dart';
import 'common.dart';
import 'video_tile.dart';

Widget _title(
  ThemeData theme,
  String text, [
  List<Widget> actions = const [],
]) => Padding(
  padding: const EdgeInsets.fromLTRB(16, 8, 8, 4),
  child: Row(
    children: [
      Expanded(child: Text(text, style: theme.textTheme.titleMedium)),
      ...actions,
    ],
  ),
);

/// Folders the phone may watch from. Nothing else on the computer is
/// reachable.
class SharedFoldersCard extends StatelessWidget {
  const SharedFoldersCard({super.key, required this.share});
  final PcMediaShare share;

  Future<void> _add(BuildContext context) async {
    final dir = await FilePicker.getDirectoryPath(
      dialogTitle: 'Chọn thư mục video cho điện thoại xem',
    );
    if (dir != null) await share.addFolder(dir);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return ListenableBuilder(
      listenable: share,
      builder: (context, _) => Card(
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _title(theme, 'Thư mục chia sẻ cho điện thoại', [
                TextButton.icon(
                  onPressed: () => _add(context),
                  icon: const Icon(Icons.create_new_folder_outlined),
                  label: const Text('Thêm thư mục'),
                ),
              ]),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Text(
                  'Điện thoại (tab Wi-Fi) xem trực tiếp video trong các thư '
                  'mục này mà không chép sang máy. Chỉ thư mục ở đây được mở.',
                  style: theme.textTheme.bodySmall,
                ),
              ),
              if (share.folders.isEmpty)
                const ListTile(title: Text('Chưa chia sẻ thư mục nào')),
              for (final f in share.folders)
                ListTile(
                  leading: const Icon(Icons.folder_outlined),
                  title: Text(f),
                  trailing: IconButton(
                    tooltip: 'Thôi chia sẻ',
                    icon: const Icon(Icons.close),
                    onPressed: () => share.removeFolder(f),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Videos offered to the phone, and files the phone sent here.
class SendToPhoneCard extends StatelessWidget {
  const SendToPhoneCard({super.key, required this.share});
  final PcMediaShare share;

  Future<void> _pick() async {
    final picked = await FilePicker.pickFiles(type: FileType.video);
    final paths = [
      for (final f in picked)
        if (f.path != null) f.path!,
    ];
    if (paths.isNotEmpty) await share.offer(paths);
  }

  String _state(PcOffer o) => switch (o.state) {
    OfferState.preparing => 'Đang tính mã kiểm tra…',
    OfferState.ready => 'Chờ điện thoại nhận (mở tab Wi-Fi trên điện thoại)',
    OfferState.accepted =>
      'Điện thoại đang nhận · ${transferText(o.served, o.size, 0)}',
    OfferState.done => 'Điện thoại đã nhận xong',
    OfferState.declined => 'Điện thoại đã từ chối',
    OfferState.failed => 'Không đọc được file',
  };

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return ListenableBuilder(
      listenable: share,
      builder: (context, _) {
        final offers = share.allOffers;
        return Card(
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _title(theme, 'Gửi video sang điện thoại', [
                  TextButton.icon(
                    onPressed: _pick,
                    icon: const Icon(Icons.send_to_mobile),
                    label: const Text('Chọn video'),
                  ),
                ]),
                if (offers.isEmpty)
                  const ListTile(
                    title: Text('Chưa gửi gì'),
                    subtitle: Text(
                      'Điện thoại sẽ hỏi nhận hay không; file được kiểm tra '
                      'SHA-256 sau khi truyền.',
                    ),
                  ),
                for (final o in offers)
                  ListTile(
                    leading: Icon(switch (o.state) {
                      OfferState.done => Icons.check_circle,
                      OfferState.declined || OfferState.failed => Icons.block,
                      _ => Icons.send_to_mobile,
                    }),
                    title: Text(
                      o.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    subtitle: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('${formatBytes(o.size)} · ${_state(o)}'),
                        if (o.state == OfferState.accepted)
                          LinearProgressIndicator(
                            value: o.size <= 0 ? null : o.served / o.size,
                          ),
                      ],
                    ),
                    trailing: IconButton(
                      tooltip: 'Bỏ',
                      icon: const Icon(Icons.close),
                      onPressed: () => share.removeOffer(o.id),
                    ),
                  ),
                if (share.fromPhone.isNotEmpty) ...[
                  _title(theme, 'Nhận từ điện thoại'),
                  for (final r in share.fromPhone)
                    ListTile(
                      leading: Icon(
                        r.ok ? Icons.check_circle : Icons.hourglass_bottom,
                      ),
                      title: Text(r.name),
                      subtitle: Text('${formatBytes(r.size)} · ${r.path}'),
                    ),
                ],
              ],
            ),
          ),
        );
      },
    );
  }
}

/// Cloud downloads on the computer land in Tải về/Video Sub.
void setupDesktopTransfers(PcMediaShare share) {
  final d = Downloads.instance;
  d.register(kCloudScheme, (source) async {
    await CloudLibrary.instance.load();
    return CloudLibrary.instance.linkFor(
      source.substring(kCloudScheme.length),
      expires: const Duration(hours: 6),
    );
  });
  d.keeper = share.keep;
  unawaited(d.load());
}

/// Upload from the computer straight to R2, download back, and what is
/// there.
class CloudCard extends StatefulWidget {
  const CloudCard({super.key});

  @override
  State<CloudCard> createState() => _CloudCardState();
}

class _CloudCardState extends State<CloudCard> {
  final _cloud = CloudLibrary.instance;
  final _uploads = CloudUploads.instance;
  bool _showList = false;

  @override
  void initState() {
    super.initState();
    unawaited(_open());
  }

  Future<void> _open() async {
    await _cloud.load();
    await _uploads.load();
    try {
      await _cloud.refresh();
    } catch (_) {}
  }

  Future<void> _settings() async {
    await Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => const CloudSettingsScreen()),
    );
    await _open();
  }

  Future<void> _pick() async {
    if (!_cloud.configured) {
      toast(context, 'Nhập key Cloudflare R2 trước (nút Cài đặt R2)');
      return;
    }
    final picked = await FilePicker.pickFiles(type: FileType.video);
    final paths = [
      for (final f in picked)
        if (f.path != null) f.path!,
    ];
    if (paths.isEmpty) return;
    await _uploads.add(paths);
  }

  Future<void> _refresh() async {
    try {
      await _cloud.refresh(force: true);
    } on R2Error catch (e) {
      if (mounted) toast(context, e.message);
    } catch (e) {
      if (mounted) toast(context, '$e');
    }
  }

  Future<void> _download(CloudVideo v) async {
    await Downloads.instance.add(source: v.page, name: v.name, total: v.size);
    if (mounted) toast(context, 'Đang tải "${v.name}" về máy tính');
  }

  Future<void> _delete(CloudVideo v) async {
    if (!await confirmMany(
      context,
      'Xoá khỏi Cloud?',
      '"${v.name}" (${formatBytes(v.size)}) sẽ bị xoá khỏi R2.',
    )) {
      return;
    }
    try {
      await _cloud.delete(v);
    } catch (e) {
      if (mounted) toast(context, 'Không xoá được: $e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return ListenableBuilder(
      listenable: Listenable.merge([_cloud, _uploads, Downloads.instance]),
      builder: (context, _) {
        final jobs = _uploads.jobs;
        return Card(
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _title(theme, 'Tải lên Cloudflare R2', [
                  if (_cloud.busy)
                    const Padding(
                      padding: EdgeInsets.all(8),
                      child: SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      ),
                    )
                  else if (_cloud.configured)
                    IconButton(
                      tooltip: 'Cập nhật dung lượng',
                      icon: const Icon(Icons.refresh),
                      onPressed: _refresh,
                    ),
                  TextButton.icon(
                    onPressed: _settings,
                    icon: const Icon(Icons.key),
                    label: const Text('Cài đặt R2'),
                  ),
                  FilledButton.icon(
                    onPressed: _pick,
                    icon: const Icon(Icons.cloud_upload_outlined),
                    label: const Text('Chọn video'),
                  ),
                ]),
                if (!_cloud.configured)
                  const ListTile(
                    leading: Icon(Icons.cloud_off_outlined),
                    title: Text('Chưa nhập key Cloudflare R2'),
                    subtitle: Text(
                      'Video tải lên từ đây xem được trên điện thoại cả khi '
                      'máy tính đã tắt.',
                    ),
                  )
                else ...[
                  CloudQuotaBar(quota: _cloud.quota),
                  if (_cloud.problem.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 16),
                      child: Text(
                        _cloud.problem,
                        style: TextStyle(color: theme.colorScheme.error),
                      ),
                    ),
                ],
                for (final j in jobs)
                  ListTile(
                    leading: Icon(
                      j.state == UploadState.done
                          ? Icons.cloud_done
                          : Icons.cloud_upload_outlined,
                    ),
                    title: Text(
                      j.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    subtitle: uploadStatus(j, _uploads),
                  ),
                if (jobs.any((j) => j.state == UploadState.done))
                  Align(
                    alignment: Alignment.centerRight,
                    child: TextButton(
                      onPressed: _uploads.clearDone,
                      child: const Text('Ẩn mục đã xong'),
                    ),
                  ),
                if (_cloud.configured)
                  ListTile(
                    title: Text('Trên Cloud: ${_cloud.videos.length} video'),
                    trailing: Icon(
                      _showList ? Icons.expand_less : Icons.expand_more,
                    ),
                    onTap: () => setState(() => _showList = !_showList),
                  ),
                if (_showList)
                  for (final v in _cloud.videos)
                    Builder(
                      builder: (context) {
                        final task = Downloads.instance.lastFor(v.page);
                        return ListTile(
                          dense: true,
                          title: Text(v.name),
                          subtitle: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                [
                                  formatBytes(v.size),
                                  if (v.info.duration > 0)
                                    formatTime(v.info.duration),
                                  v.info.resolution,
                                  dateText(v.created),
                                ].where((s) => s.isNotEmpty).join(' · '),
                              ),
                              if (task != null &&
                                  task.state == DownloadState.done)
                                Text('Đã tải về: ${task.savedPath}')
                              else if (task != null)
                                downloadStatus(task, Downloads.instance),
                            ],
                          ),
                          trailing: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              IconButton(
                                tooltip: 'Tải về máy tính (Tải về/Video Sub)',
                                icon: const Icon(Icons.download),
                                onPressed: () => _download(v),
                              ),
                              IconButton(
                                tooltip: 'Xoá khỏi Cloud',
                                icon: const Icon(Icons.delete_outline),
                                onPressed: () => _delete(v),
                              ),
                            ],
                          ),
                        );
                      },
                    ),
              ],
            ),
          ),
        );
      },
    );
  }
}
