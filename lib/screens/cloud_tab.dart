import '../widgets/media_browser.dart';
import 'dart:async';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import '../services/cloud/cloud_library.dart';
import '../services/cloud/cloud_upload.dart';
import '../services/cloud/r2_client.dart';
import '../services/cloud/storage_quota.dart';
import '../services/subtitle_store.dart';
import '../services/transfer/downloads.dart';
import '../services/watch_position.dart';
import '../widgets/common.dart';
import '../widgets/video_tile.dart';
import 'cloud_settings_screen.dart';
import 'media_player.dart';

/// Videos in your Cloudflare R2 bucket: played straight from R2 (only
/// what is watched is fetched), kept on the phone only when you choose
/// "Tải về máy".
class CloudTab extends StatefulWidget {
  const CloudTab({super.key});

  @override
  State<CloudTab> createState() => _CloudTabState();
}

class _CloudTabState extends State<CloudTab> {
  final _cloud = CloudLibrary.instance;
  final _uploads = CloudUploads.instance;
  final _downloads = Downloads.instance;

  @override
  void initState() {
    super.initState();
    unawaited(_open());
  }

  Future<void> _open() async {
    await _cloud.load();
    await _uploads.load();
    await _downloads.load();
    // Only when the list is old: opening the tab costs nothing otherwise.
    try {
      await _cloud.refresh();
    } catch (_) {}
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

  Future<void> _settings() async {
    await Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => const CloudSettingsScreen()),
    );
    await _open();
  }

  Future<void> _rename(CloudVideo v) async {
    final name = await askText(
      context,
      'Đổi tên video trên Cloud',
      initial: v.name,
      label: 'Tên mới',
    );
    if (name == null || name.trim().isEmpty) return;
    try {
      await _cloud.rename(v, name);
    } catch (e) {
      if (mounted) toast(context, 'Không đổi được tên: $e');
    }
  }

  Future<void> _download(CloudVideo v) async {
    await _downloads.add(source: v.page, name: v.name, total: v.size);
    if (mounted) toast(context, 'Đang tải "${v.name}" về máy');
  }

  Future<void> _delete(CloudVideo v) async {
    if (!await confirmMany(
      context,
      'Xoá khỏi Cloud?',
      '"${v.name}" (${formatBytes(v.size)}) sẽ bị xoá khỏi R2. Bản đã tải '
          'về máy (nếu có) vẫn giữ.',
    )) {
      return;
    }
    try {
      await _cloud.delete(v);
      if (mounted) toast(context, 'Đã xoá khỏi Cloud');
    } catch (e) {
      if (mounted) toast(context, 'Không xoá được: $e');
    }
  }

  void _info(CloudVideo v) => showVideoInfo(context, v.name, {
    'Nơi lưu': 'Cloudflare R2',
    'Dung lượng': formatBytes(v.size),
    'Thời lượng': v.info.duration > 0 ? formatTime(v.info.duration) : '',
    'Độ phân giải': v.info.resolution,
    'Khoảng keyframe dài nhất': v.info.keyframeGap == null
        ? ''
        : '${v.info.keyframeGap!.toStringAsFixed(1)} giây',
    'Ngày tải lên': dateText(v.created),
    'Tên trên R2': v.key,
  });

  void _act(CloudVideo v, String action) {
    switch (action) {
      case 'play':
        openMediaPage(context, v.page, title: v.name);
      case 'rename':
        _rename(v);
      case 'download':
        _download(v);
      case 'info':
        _info(v);
      case 'delete':
        _delete(v);
    }
  }

  Widget _status(ThemeData theme) {
    final ok = _cloud.configured && _cloud.problem.isEmpty;
    return ListTile(
      dense: true,
      leading: Icon(
        !_cloud.configured
            ? Icons.cloud_off_outlined
            : ok
            ? Icons.cloud_done_outlined
            : Icons.error_outline,
        color: ok ? Colors.green : theme.colorScheme.error,
      ),
      title: Text(
        !_cloud.configured
            ? 'Chưa cấu hình Cloudflare R2'
            : ok
            ? 'Cloudflare R2 · ${_cloud.settings.config.bucket}'
            : 'R2 lỗi',
      ),
      subtitle: Text(
        !_cloud.configured
            ? 'Nhập Account ID, Access Key, Secret và tên bucket'
            : _cloud.problem.isNotEmpty
            ? _cloud.problem
            : _cloud.refreshedAt == null
            ? 'Kéo xuống để tải danh sách'
            : 'Cập nhật ${dateText(_cloud.refreshedAt)}',
      ),
      trailing: _cloud.busy
          ? const SizedBox(
              width: 18,
              height: 18,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : IconButton(
              tooltip: 'Cài đặt Cloud',
              icon: const Icon(Icons.settings_outlined),
              onPressed: _settings,
            ),
      onTap: _cloud.configured ? null : _settings,
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return ListenableBuilder(
      listenable: Listenable.merge([_cloud, _uploads, _downloads]),
      builder: (context, _) {
        final pending = [
          for (final j in _uploads.jobs)
            if (j.state != UploadState.done) j,
        ];
        final videos = _cloud.videos;
        return RefreshIndicator(
          onRefresh: _refresh,
          child: MediaBrowser(
            screen: 'cloud',
            bottom: 96,
            itemCount: _cloud.configured ? videos.length : 0,
            itemBuilder: (_, i) => _tile(videos[i]),
            headers: [
              _status(theme),
              if (_cloud.configured) CloudQuotaBar(quota: _cloud.quota),
              if (pending.isNotEmpty) ...[
                const _Header('Đang tải lên'),
                for (final j in pending)
                  ListTile(
                    leading: const Icon(Icons.cloud_upload_outlined),
                    title: Text(
                      j.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    subtitle: uploadStatus(j, _uploads),
                  ),
              ],
              if (_cloud.configured) ...[
                _Header(
                  videos.isEmpty
                      ? 'Chưa có video nào trên Cloud'
                      : 'Trên Cloud (${videos.length})',
                ),
                if (videos.isEmpty)
                  const Padding(
                    padding: EdgeInsets.all(24),
                    child: Text(
                      'Bấm "Tải lên" để chọn video, hoặc chọn "Tải lên Cloud" '
                      'ở một video trong tab Local.',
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

  Widget _tile(CloudVideo v) {
    final task = _downloads.taskFor(v.page);
    return VideoTile(
      title: v.name,
      thumbnail: _cloud.thumbnail(v),
      details: [
        if (v.info.duration > 0) formatTime(v.info.duration),
        formatBytes(v.size),
        v.info.resolution,
      ],
      place: (Icons.cloud_outlined, 'Cloud'),
      watched: WatchPosition.peek(SubtitleStore.idFor(v.page)),
      status: task == null ? null : downloadStatus(task, _downloads),
      onTap: () => openMediaPage(context, v.page, title: v.name),
      onAction: (a) => _act(v, a),
      actions: const [
        PopupMenuItem(value: 'play', child: Text('Phát')),
        PopupMenuItem(value: 'rename', child: Text('Đổi tên')),
        PopupMenuItem(value: 'download', child: Text('Tải về máy')),
        PopupMenuItem(value: 'info', child: Text('Thông tin')),
        PopupMenuItem(value: 'delete', child: Text('Xoá khỏi Cloud')),
      ],
    );
  }
}

/// Picks videos and queues them for R2 (the size is checked first).
class CloudUploadButton extends StatelessWidget {
  const CloudUploadButton({super.key});

  Future<void> _pick(BuildContext context) async {
    final cloud = CloudLibrary.instance;
    await cloud.load();
    if (!context.mounted) return;
    if (!cloud.configured) {
      toast(context, 'Chưa nhập key Cloudflare R2: Cài đặt → Cloudflare R2');
      return;
    }
    final picked = await FilePicker.pickFiles(type: FileType.video);
    final paths = [
      for (final f in picked)
        if (f.path != null) f.path!,
    ];
    if (paths.isEmpty || !context.mounted) return;
    final mode = await chooseUploadMode(context);
    if (mode == null) return;
    await CloudUploads.instance.add(paths, mode: mode);
    if (context.mounted) {
      toast(context, 'Đã xếp hàng ${paths.length} video tải lên Cloud');
    }
  }

  @override
  Widget build(BuildContext context) => FloatingActionButton.extended(
    heroTag: 'cloud',
    onPressed: () => _pick(context),
    icon: const Icon(Icons.cloud_upload_outlined),
    label: const Text('Tải lên'),
  );
}

class _Header extends StatelessWidget {
  const _Header(this.text);
  final String text;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
    child: Text(
      text,
      style: TextStyle(
        color: Theme.of(context).colorScheme.primary,
        fontWeight: FontWeight.w600,
      ),
    ),
  );
}
