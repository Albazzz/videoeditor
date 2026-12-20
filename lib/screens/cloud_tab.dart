import '../widgets/media_browser.dart';
import 'dart:async';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import '../services/app_log.dart';
import '../services/app_settings.dart';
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

/// Bumped whenever new uploads are queued so [CloudTab] scrolls back to the
/// "Đang tải lên" section at the top.
final scrollCloudToUploads = ValueNotifier<int>(0);

Future<void> showUploadFeedback(
  BuildContext context,
  String message, {
  String title = 'Tải lên Cloud',
}) async {
  if (!context.mounted) return;
  if (appSettings.bottomNotifications) {
    toast(context, message);
    return;
  }
  await showDialog<void>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text(title),
      content: Text(message),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Đóng'),
        ),
      ],
    ),
  );
}

String uploadQueueMessage(QueueUploadResult res) {
  if (res.added > 0 && res.skipped == 0) {
    return 'Đã xếp hàng ${res.added} video tải lên Cloud';
  }
  if (res.added > 0) {
    final reasons = [
      if (res.alreadyQueued > 0) '${res.alreadyQueued} đã có trong hàng đợi',
      if (res.missing > 0) '${res.missing} không còn file',
    ].join(', ');
    return 'Đã xếp hàng ${res.added} video, bỏ qua ${res.skipped} ($reasons)';
  }
  if (res.alreadyQueued > 0 && res.missing == 0) {
    return res.alreadyQueued == 1
        ? 'Video đã có trong hàng đợi tải lên'
        : '${res.alreadyQueued} video đã có trong hàng đợi tải lên';
  }
  if (res.missing > 0 && res.alreadyQueued == 0) {
    return 'Không tìm thấy ${res.missing} file video để tải lên';
  }
  return 'Không có video mới nào được xếp hàng (${res.alreadyQueued} trùng, ${res.missing} thiếu file)';
}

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
  final _scroll = ScrollController();

  @override
  void initState() {
    super.initState();
    scrollCloudToUploads.addListener(_scrollToUploads);
    unawaited(_open());
  }

  @override
  void dispose() {
    scrollCloudToUploads.removeListener(_scrollToUploads);
    _scroll.dispose();
    super.dispose();
  }

  void _scrollToUploads() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scroll.hasClients) return;
      _scroll.animateTo(
        0,
        duration: const Duration(milliseconds: 260),
        curve: Curves.easeOut,
      );
    });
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
    if (v.speed > 1) 'Tốc độ': formatUploadSpeedLabel(v.speed),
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
            controller: _scroll,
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

typedef VideoFilePicker =
    Future<List<PlatformFile>> Function({
      required FileType type,
      dynamic Function(FilePickerStatus)? onFileLoading,
    });

/// Picks videos and queues them for R2 (the size is checked first).
class CloudUploadButton extends StatelessWidget {
  const CloudUploadButton({
    super.key,
    this.onQueued,
    this.pickFiles,
    this.uploads,
    this.cloud,
  });

  final VoidCallback? onQueued;
  @visibleForTesting
  final VideoFilePicker? pickFiles;
  @visibleForTesting
  final CloudUploads? uploads;
  @visibleForTesting
  final CloudLibrary? cloud;

  Future<void> _pick(BuildContext context) async {
    DialogRoute<void>? loadingRoute;
    void openLoadingDialog() {
      if (loadingRoute != null || !context.mounted) return;
      final route = DialogRoute<void>(
        context: context,
        barrierDismissible: false,
        builder: (_) => const PopScope(
          canPop: false,
          child: AlertDialog(
            content: Row(
              children: [
                SizedBox(
                  width: 24,
                  height: 24,
                  child: CircularProgressIndicator(strokeWidth: 2.5),
                ),
                SizedBox(width: 16),
                Expanded(
                  child: Text('Đang lấy video từ Thư viện ảnh…'),
                ),
              ],
            ),
          ),
        ),
      );
      loadingRoute = route;
      unawaited(
        Navigator.of(context, rootNavigator: true).push(route).whenComplete(() {
          if (identical(loadingRoute, route)) loadingRoute = null;
        }),
      );
    }

    void closeLoadingDialog() {
      final route = loadingRoute;
      loadingRoute = null;
      if (route == null || !context.mounted) return;
      if (route.isActive) {
        Navigator.of(context, rootNavigator: true).removeRoute(route);
      }
    }

    try {
      final lib = cloud ?? CloudLibrary.instance;
      await lib.load();
      if (!context.mounted) return;
      if (!lib.configured) {
        await showUploadFeedback(
          context,
          'Chưa nhập key Cloudflare R2: Cài đặt → Cloudflare R2',
        );
        return;
      }
      final picker =
          pickFiles ??
          ({required FileType type, dynamic Function(FilePickerStatus)? onFileLoading}) =>
              FilePicker.pickFiles(type: type, onFileLoading: onFileLoading);
      final picked = await picker(
        type: FileType.video,
        onFileLoading: (status) {
          if (status == FilePickerStatus.picking) {
            openLoadingDialog();
          } else {
            closeLoadingDialog();
          }
        },
      );
      closeLoadingDialog();
      if (!context.mounted) return;
      AppLog.i('cloud', 'Chọn video tải lên: ${picked.length} mục');
      if (picked.isEmpty) {
        await showUploadFeedback(context, 'Chưa chọn video nào');
        return;
      }
      final paths = <String>[];
      var missingPath = 0;
      for (final f in picked) {
        final path = f.path;
        if (path == null || path.isEmpty) {
          missingPath++;
        } else {
          paths.add(path);
        }
      }
      if (missingPath > 0) {
        final msg =
            'Không lấy được $missingPath video (có thể còn trên iCloud, mở Ảnh để tải về máy trước)';
        AppLog.i('cloud', msg);
        await showUploadFeedback(context, msg);
        if (!context.mounted || paths.isEmpty) return;
      }

      final foundSubs = <SavedSubs?>[
        for (final p in paths) await CloudUploads.findCompleteSubtitles(p),
      ];
      if (!context.mounted) return;
      final allowSpeedUp =
          foundSubs.isNotEmpty && foundSubs.every((s) => s != null);
      final choice = await chooseUploadOptions(
        context,
        allowSpeedUp: allowSpeedUp,
      );
      if (choice == null || !context.mounted) return;
      AppLog.i(
        'cloud',
        'Chọn chế độ ${choice.mode.label}, tốc độ ${formatUploadSpeedLabel(choice.speed)}',
      );
      final queue = uploads ?? CloudUploads.instance;
      final res = await queue.add(
        paths,
        mode: choice.mode,
        videoSpeed: choice.speed,
        subsIds: [for (final s in foundSubs) s?.id ?? ''],
      );
      if (!context.mounted) return;
      final msg = uploadQueueMessage(res);
      if (res.added > 0) {
        scrollCloudToUploads.value++;
        onQueued?.call();
        if (res.skipped > 0) {
          await showUploadFeedback(context, msg);
        } else {
          toast(context, msg);
        }
      } else {
        await showUploadFeedback(context, msg);
      }
    } catch (e, st) {
      closeLoadingDialog();
      AppLog.e('cloud', 'Lỗi chọn/tải video lên Cloud: $e', st);
      if (context.mounted) {
        await showUploadFeedback(context, 'Không tải lên được: $e');
      }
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
