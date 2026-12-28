import '../widgets/media_browser.dart';
import 'dart:async';
import 'dart:io';

import '../services/app_log.dart';
import '../services/bookmarks.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import '../services/app_settings.dart';
import '../services/cloud/cloud_library.dart';
import '../services/cloud/cloud_upload.dart';
import '../services/cloud/media_probe.dart';
import '../services/cloud/storage_quota.dart';
import '../services/pc_link.dart';
import '../services/transfer/pc_wifi.dart';
import '../services/video_library.dart';
import '../services/watch_position.dart';
import '../widgets/common.dart';
import '../widgets/pc_link_ui.dart';
import '../widgets/subtitle_import.dart';
import '../widgets/work_cards.dart';
import '../widgets/video_tile.dart';
import 'cloud_tab.dart';
import 'player_screen.dart';
import 'wifi_tab.dart';

/// Asks for the vault key and checks it. Returns true when it is correct.
Future<bool> unlockVault(BuildContext context) async {
  final key = await askKey(context, 'Nhập key kho ẩn');
  if (key == null) return false;
  final ok = await keyStore.verifyVault(key);
  if (!ok && context.mounted) toast(context, 'Sai key');
  return ok;
}

/// Videos in three places: on the phone (Local), in Cloudflare R2
/// (Cloud) and on the computer over Wi-Fi. With [hidden] it shows the
/// vault instead; the caller must have checked the vault key first.
class LibraryScreen extends StatefulWidget {
  const LibraryScreen({super.key, this.hidden = false});
  final bool hidden;

  @override
  State<LibraryScreen> createState() => _LibraryScreenState();
}

class _LibraryScreenState extends State<LibraryScreen>
    with SingleTickerProviderStateMixin {
  late final TabController _tabs = TabController(length: 3, vsync: this);
  final _local = GlobalKey<_LocalListState>();

  @override
  void initState() {
    super.initState();
    _tabs.addListener(() {
      if (!_tabs.indexIsChanging && mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _tabs.dispose();
    super.dispose();
  }

  Future<void> _openVault() async {
    if (!await unlockVault(context) || !mounted) return;
    await Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => const LibraryScreen(hidden: true)),
    );
    await _local.currentState?.reload();
  }

  @override
  Widget build(BuildContext context) {
    if (widget.hidden) {
      return Scaffold(
        appBar: AppBar(title: const Text('Kho ẩn')),
        body: const _LocalList(hidden: true),
      );
    }
    return Scaffold(
      appBar: AppBar(
        title: const Text('Thư viện'),
        actions: [
          IconButton(
            tooltip: 'Kho ẩn',
            icon: const Icon(Icons.lock_outline),
            onPressed: _openVault,
          ),
        ],
        bottom: TabBar(
          controller: _tabs,
          tabs: const [
            Tab(icon: Icon(Icons.phone_iphone), text: 'Local'),
            Tab(icon: Icon(Icons.cloud_outlined), text: 'Cloud'),
            Tab(icon: Icon(Icons.wifi), text: 'Wi-Fi'),
          ],
        ),
      ),
      floatingActionButton: _tabs.index == 0
          ? _LocalAddButton(onAdded: () => _local.currentState?.reload())
          : _tabs.index == 1
          ? CloudUploadButton(onQueued: () => scrollCloudToUploads.value++)
          : null,
      body: TabBarView(
        controller: _tabs,
        children: [
          _LocalList(
            key: _local,
            hidden: false,
            onUploadedToCloud: () {
              _tabs.animateTo(1);
              scrollCloudToUploads.value++;
            },
          ),
          const CloudTab(),
          WifiTab(onSaved: () => _local.currentState?.reload()),
        ],
      ),
    );
  }
}

class _LocalAddButton extends StatefulWidget {
  const _LocalAddButton({required this.onAdded});
  final VoidCallback onAdded;

  @override
  State<_LocalAddButton> createState() => _LocalAddButtonState();
}

class _LocalAddButtonState extends State<_LocalAddButton> {
  bool _importing = false;

  Future<void> _import() async {
    final picked = await FilePicker.pickFiles(type: FileType.video);
    final path = picked.isEmpty ? null : picked.first.path;
    if (path == null) return;
    setState(() => _importing = true);
    try {
      await VideoLibrary.import(path);
    } catch (e) {
      if (mounted) toast(context, 'Không thêm được video: $e');
    }
    if (mounted) setState(() => _importing = false);
    widget.onAdded();
  }

  @override
  Widget build(BuildContext context) => FloatingActionButton.extended(
    heroTag: 'local',
    onPressed: _importing ? null : _import,
    icon: _importing
        ? const SizedBox(
            width: 18,
            height: 18,
            child: CircularProgressIndicator(strokeWidth: 2),
          )
        : const Icon(Icons.add),
    label: Text(_importing ? 'Đang thêm…' : 'Thêm video'),
  );
}

class _LocalList extends StatefulWidget {
  const _LocalList({
    super.key,
    required this.hidden,
    this.onUploadedToCloud,
  });
  final bool hidden;
  final VoidCallback? onUploadedToCloud;

  @override
  State<_LocalList> createState() => _LocalListState();
}

class _LocalListState extends State<_LocalList> {
  List<VideoItem>? _items;
  final _itemMetaCache =
      <String, Future<(MediaInfo?, FileStat, bool, String)>>{};

  Future<(MediaInfo?, FileStat, bool, String)> _metaFor(VideoItem item) =>
      _itemMetaCache[item.file.path] ??= (
        LocalMediaCache.info(item.file),
        item.file.stat(),
        item.srtFile.exists(),
        VideoLibrary.filmMetadata(item).then((meta) => meta.title),
      ).wait;

  @override
  void initState() {
    super.initState();
    VideoLibrary.metadataChanges.addListener(reload);
    reload();
    CloudUploads.instance.load();
  }

  @override
  void dispose() {
    VideoLibrary.metadataChanges.removeListener(reload);
    super.dispose();
  }

  Future<void> reload() async {
    final items = await VideoLibrary.list(hidden: widget.hidden);
    if (mounted) {
      _itemMetaCache.clear();
      setState(() => _items = items);
    }
  }

  String _key(VideoItem item) => 'file:${item.file.absolute.path}';

  Future<void> _play(VideoItem item) async {
    final meta = await VideoLibrary.filmMetadata(item);
    if (!mounted) return;
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => PlayerScreen(title: meta.title, item: item),
      ),
    );
    // Exporting may have added a file.
    await reload();
  }

  Future<void> _setHidden(VideoItem item, bool hidden) async {
    // Hiding also needs the key, so nobody can bury a video by accident.
    if (hidden && !await unlockVault(context)) return;
    await VideoLibrary.setHidden(item, hidden);
    if (mounted) toast(context, hidden ? 'Đã chuyển vào kho ẩn' : 'Đã bỏ ẩn');
    await reload();
  }

  Future<void> _importSubs(VideoItem item) async {
    final imported = await importSubtitleFile(context);
    if (imported == null) return;
    await VideoLibrary.saveCues(
      item,
      imported.cues,
      language: imported.language,
      complete: true,
      imported: true,
    );
    if (imported.picture != null) {
      await Bookmarks.saveThumb(
        Bookmarks.subtitlePictureKey(_key(item)),
        imported.picture!,
      );
    }
    if (imported.translateInBackground) {
      enqueueImportedSubtitleTranslation(
        _key(item),
        onDone: (err) {
          if (!mounted) return;
          unawaited(reload());
          toast(
            context,
            err == null
                ? 'Đã dịch xong phụ đề ${item.name}'
                : 'Dịch phụ đề bị gián đoạn: $err',
          );
        },
      );
    } else if (imported.summarizeContextInBackground) {
      enqueueImportedSubtitleContextOnly(
        _key(item),
        onDone: (err) {
          if (!mounted || err != null) return;
          unawaited(reload());
          toast(context, 'Đã tạo xong bối cảnh cho ${item.name}');
        },
      );
    } else {
      enqueueImportedFilmMetadata(_key(item));
    }
    if (mounted) {
      toast(
        context,
        imported.translateInBackground
            ? 'Đã gắn ${imported.cues.length} dòng — đang dịch ngầm sang tiếng Việt'
            : 'Đã gắn ${imported.cues.length} dòng phụ đề vào video',
      );
    }
    await reload();
  }

  Future<void> _rename(VideoItem item) async {
    final name = await askText(
      context,
      'Đổi tên video',
      initial: item.name,
      label: 'Tên mới',
    );
    if (name == null || name.trim().isEmpty) return;
    try {
      await VideoLibrary.rename(item, name);
    } catch (e) {
      if (mounted) toast(context, 'Không đổi được tên: $e');
    }
    await reload();
  }

  Future<void> _upload(VideoItem item) async {
    try {
      final cloud = CloudLibrary.instance;
      await cloud.load();
      if (!mounted) return;
      if (!cloud.configured) {
        await showUploadFeedback(
          context,
          'Chưa nhập key Cloudflare R2: Cài đặt → Cloudflare R2',
        );
        return;
      }
      if (item.hidden &&
          !await confirmMany(
            context,
            'Tải video trong kho ẩn lên Cloud?',
            'Video sẽ nằm trong bucket R2 của bạn và hiện ở tab Cloud, ngoài '
                'kho ẩn.',
            action: 'Vẫn tải lên',
          )) {
        return;
      }
      final size = await item.file.length();
      final subs = await CloudUploads.findCompleteSubtitles(item.file.path);
      if (!mounted) return;
      final choice = await chooseUploadOptions(
        context,
        allowSpeedUp: subs != null,
      );
      if (choice == null || !mounted) return;
      if (!choice.mode.compresses &&
          choice.speed == 1 &&
          cloud.quota.measured &&
          !cloud.quota.fits(size)) {
        if (mounted) {
          await showUploadFeedback(
            context,
            QuotaExceeded(size, cloud.quota.free).toString(),
          );
        }
        return;
      }
      AppLog.i(
        'cloud',
        'Xếp hàng từ máy: ${choice.mode.label}, ${formatUploadSpeedLabel(choice.speed)}',
      );
      final res = await CloudUploads.instance.add(
        [item.file.path],
        names: [item.name],
        mode: choice.mode,
        videoSpeed: choice.speed,
        subsIds: [subs?.id ?? ''],
      );
      if (!mounted) return;
      final msg = uploadQueueMessage(res);
      if (res.added > 0) {
        widget.onUploadedToCloud?.call();
        toast(context, msg);
      } else {
        await showUploadFeedback(context, msg);
      }
    } catch (e, st) {
      AppLog.e('cloud', 'Tải lên từ máy lỗi: $e', st);
      if (mounted) await showUploadFeedback(context, 'Không tải lên được: $e');
    }
  }

  Future<void> _sendToPc(VideoItem item) async {
    await PcLink.instance.load();
    if (!PcLink.instance.paired) {
      if (!mounted || !await pairWithPc(context)) return;
    }
    await PcWifi.instance.send(item);
    final s = PcWifi.instance.sends[item.file.path];
    if (!mounted || s == null) return;
    toast(
      context,
      s.done
          ? 'Đã gửi sang máy tính (thư mục Tải về/Video Sub)'
          : s.error.isEmpty
          ? 'Đã dừng gửi'
          : s.error,
    );
  }

  Future<void> _info(VideoItem item) async {
    final info = await LocalMediaCache.info(item.file);
    final gap = Platform.isWindows
        ? await MediaProbe.longestKeyframeGap(item.file.path)
        : info?.keyframeGap;
    final stat = await item.file.stat();
    if (!mounted) return;
    await showVideoInfo(context, item.name, {
      'Nơi lưu': widget.hidden ? 'Trên máy (kho ẩn)' : 'Trên máy',
      'Dung lượng': formatBytes(stat.size),
      'Thời lượng': info == null || info.duration <= 0
          ? ''
          : formatTime(info.duration),
      'Độ phân giải': info?.resolution ?? '',
      'Khoảng keyframe dài nhất': gap == null
          ? ''
          : '${gap.toStringAsFixed(1)} giây',
      'Ngày': dateText(stat.modified),
      'Phụ đề': item.srtFile.existsSync() ? 'Có' : 'Chưa có',
    });
  }

  Future<void> _delete(VideoItem item) async {
    final ok = await confirmMany(
      context,
      'Xoá video?',
      '"${item.name}" sẽ bị xoá khỏi máy.',
    );
    if (!ok) return;
    await VideoLibrary.delete(item);
    await reload();
  }

  void _act(VideoItem item, String action) {
    switch (action) {
      case 'play':
        _play(item);
      case 'rename':
        _rename(item);
      case 'cloud':
        _upload(item);
      case 'pc':
        _sendToPc(item);
      case 'subs':
        _importSubs(item);
      case 'hide':
        _setHidden(item, !widget.hidden);
      case 'info':
        _info(item);
      case 'delete':
        _delete(item);
    }
  }

  @override
  Widget build(BuildContext context) {
    final items = _items;
    if (items == null) return const Center(child: CircularProgressIndicator());
    if (items.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Text(
            widget.hidden
                ? 'Kho ẩn đang trống.\nChọn "Ẩn" ở một video trong Thư viện để đưa vào đây.'
                : 'Chưa có video nào trên máy.\nBấm "Thêm video" để lấy từ máy, '
                      'hoặc tải về từ tab Cloud / Wi-Fi.',
            textAlign: TextAlign.center,
          ),
        ),
      );
    }
    return RefreshIndicator(
      onRefresh: reload,
      child: ListenableBuilder(
        listenable: Listenable.merge([CloudUploads.instance, PcWifi.instance]),
        builder: (context, _) => MediaBrowser(
          screen: 'local',
          bottom: 96,
          headers: const [WorkCard()],
          itemCount: items.length,

          itemBuilder: (context, i) {
            final item = items[i];

            final job = CloudUploads.instance.jobFor(item.file.path);
            final send = PcWifi.instance.sends[item.file.path];
            return FutureBuilder(
              future: _metaFor(item),
              builder: (context, snap) {
                final info = snap.data?.$1;
                final size = snap.data?.$2.size ?? 0;
                return VideoTile(
                  title: snap.data?.$4 ?? item.name,
                  thumbnail: LocalMediaCache.thumbnail(item.file),
                  details: [
                    if (info != null && info.duration > 0)
                      formatTime(info.duration),
                    formatBytes(size),
                    info?.resolution ?? '',
                    if (snap.data?.$3 == true) 'có phụ đề',
                  ],
                  place: (
                    Icons.phone_iphone,
                    widget.hidden ? 'Kho ẩn' : 'Trên máy',
                  ),
                  watched: WatchPosition.peek(_key(item)),
                  status: job != null
                      ? uploadStatus(job, CloudUploads.instance)
                      : send != null
                      ? TransferLine(
                          label: send.done
                              ? 'Đã gửi sang máy tính'
                              : 'Đang gửi sang máy tính · '
                                    '${transferText(send.sent, send.total, send.speed)}',
                          progress: send.done ? 1 : send.progress,
                          error: send.error,
                          trailing: [
                            if (!send.done)
                              IconButton(
                                icon: const Icon(Icons.close, size: 20),
                                tooltip: 'Huỷ gửi',
                                onPressed: () =>
                                    PcWifi.instance.cancelSend(item.file.path),
                              ),
                          ],
                        )
                      : null,
                  onTap: () => _play(item),
                  onAction: (a) => _act(item, a),
                  actions: [
                    const PopupMenuItem(value: 'play', child: Text('Phát')),
                    const PopupMenuItem(
                      value: 'rename',
                      child: Text('Đổi tên'),
                    ),
                    const PopupMenuItem(
                      value: 'cloud',
                      child: Text('Tải lên Cloud'),
                    ),
                    const PopupMenuItem(
                      value: 'pc',
                      child: Text('Gửi sang máy tính qua Wi-Fi'),
                    ),
                    const PopupMenuItem(
                      value: 'subs',
                      child: Text('Nhập phụ đề từ file…'),
                    ),
                    PopupMenuItem(
                      value: 'hide',
                      child: Text(widget.hidden ? 'Bỏ ẩn' : 'Ẩn'),
                    ),
                    const PopupMenuItem(
                      value: 'info',
                      child: Text('Thông tin'),
                    ),
                    const PopupMenuItem(value: 'delete', child: Text('Xoá')),
                  ],
                );
              },
            );
          },
        ),
      ),
    );
  }
}
