import '../widgets/media_browser.dart';
import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../services/bookmarks.dart';
import '../services/cloud/cloud_library.dart';
import '../services/open_page.dart';
import '../services/retained_audio.dart';
import 'picture_picker.dart';
import 'saved_thumbnail_card.dart';
import 'asset_marks.dart';
import '../services/subtitle_store.dart';
import 'common.dart';
import 'folder_group.dart';

/// The saved pages; returns the address to open, or null.
Future<String?> showBookmarks(BuildContext context) {
  final bucket = PageStorage.maybeOf(context) ?? PageStorageBucket();
  return showModalBottomSheet<String>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (context) => PageStorage(
      bucket: bucket,
      child: SafeArea(
        child: SizedBox(
          height: MediaQuery.sizeOf(context).height * 0.75,
          child: BookmarksView(
            key: const PageStorageKey('bookmarks-sheet'),
            onOpen: (url) => Navigator.pop(context, url),
          ),
        ),
      ),
    ),
  );
}

/// Asks where to save a page before saving it: its name and a folder
/// (with a way to make a new one). Returns (title, folder) or null.
Future<(String, String)?> askBookmarkPlace(
  BuildContext context,
  String title, {
  String page = '',
  Uint8List? initialPicture,
  CapturePicture? capture,
  ValueChanged<Uint8List?>? onPicture,
}) async {
  final folders = await Bookmarks.recentFolders();
  var folder = await Bookmarks.suggestedFolder(page, title);
  if (!context.mounted) return null;
  var picture = initialPicture;
  final result = await showDialog<(String, String)>(
    context: context,
    builder: (ctx) => _AskBookmarkPlaceDialog(
      title: title,
      initialFolder: folder,
      folders: folders,
      initialPicture: initialPicture,
      capture: capture,
      onPictureChanged: (v) => picture = v,
    ),
  );
  if (result != null) onPicture?.call(picture);
  return result;
}

class _AskBookmarkPlaceDialog extends StatefulWidget {
  const _AskBookmarkPlaceDialog({
    required this.title,
    required this.initialFolder,
    required this.folders,
    required this.initialPicture,
    required this.capture,
    required this.onPictureChanged,
  });

  final String title;
  final String initialFolder;
  final List<String> folders;
  final Uint8List? initialPicture;
  final CapturePicture? capture;
  final ValueChanged<Uint8List?> onPictureChanged;

  @override
  State<_AskBookmarkPlaceDialog> createState() =>
      _AskBookmarkPlaceDialogState();
}

class _AskBookmarkPlaceDialogState extends State<_AskBookmarkPlaceDialog> {
  late final TextEditingController _name;
  late final List<String> _folders;
  late String _folder;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _name = TextEditingController(text: widget.title);
    _folders = List.of(widget.folders);
    _folder = widget.initialFolder;
  }

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('Lưu trang vào đâu?'),
    content: SizedBox(
      width: double.maxFinite,
      child: ListView(
        shrinkWrap: true,
        children: [
          PicturePicker(
            initial: widget.initialPicture,
            capture: widget.capture,
            onChanged: widget.onPictureChanged,
            onBusy: (v) => setState(() => _busy = v),
          ),
          const SizedBox(height: 12),
          ClearableField(controller: _name, label: 'Tên trang'),
          const SizedBox(height: 8),
          RadioGroup<String>(
            groupValue: _folder,
            onChanged: (v) => setState(() => _folder = v ?? ''),
            child: Column(
              children: [
                for (final f in ['', ..._folders])
                  RadioListTile<String>(
                    contentPadding: EdgeInsets.zero,
                    value: f,
                    secondary: Icon(
                      f.isEmpty ? Icons.star_outline : Icons.folder,
                    ),
                    title: Text(
                      _folderName(f),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
              ],
            ),
          ),
          TextButton.icon(
            icon: const Icon(Icons.create_new_folder_outlined),
            label: const Text('Thư mục mới…'),
            onPressed: () async {
              final made = await _askName(context, 'Thư mục mới');
              if (made == null || made.isEmpty || !mounted) return;
              await Bookmarks.createFolder(made);
              if (!_folders.contains(made)) _folders.add(made);
              setState(() => _folder = made);
            },
          ),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Huỷ'),
      ),
      FilledButton(
        onPressed: _busy
            ? null
            : () => Navigator.pop(context, (_name.text.trim(), _folder)),
        child: const Text('Lưu'),
      ),
    ],
  );
}

String _folderName(String folder) => folder.isEmpty ? 'Ra ngoài cùng' : folder;

Future<String?> _askName(
  BuildContext context,
  String label, [
  String name = '',
]) => askText(context, label, initial: name);

/// Also used by the action immediately after a page is saved.
Future<void> editBookmark(
  BuildContext context,
  Bookmark bookmark, {
  bool editName = true,
}) async {
  final folders = await Bookmarks.folders();
  if (!context.mounted) return;
  final initialFolder = folders.contains(bookmark.folder) ? bookmark.folder : '';
  final edited = await showDialog<(String, String)>(
    context: context,
    builder: (_) => _EditBookmarkDialog(
      bookmark: bookmark,
      folders: folders,
      initialFolder: initialFolder,
      editName: editName,
    ),
  );
  if (edited != null) {
    await Bookmarks.update(
      bookmark.url,
      title: editName ? edited.$1 : null,
      folder: edited.$2,
    );
  }
}

class _EditBookmarkDialog extends StatefulWidget {
  const _EditBookmarkDialog({
    required this.bookmark,
    required this.folders,
    required this.initialFolder,
    required this.editName,
  });

  final Bookmark bookmark;
  final List<String> folders;
  final String initialFolder;
  final bool editName;

  @override
  State<_EditBookmarkDialog> createState() => _EditBookmarkDialogState();
}

class _EditBookmarkDialogState extends State<_EditBookmarkDialog> {
  late final TextEditingController _title;
  late String _folder;

  @override
  void initState() {
    super.initState();
    _title = TextEditingController(text: widget.bookmark.title);
    _folder = widget.initialFolder;
  }

  @override
  void dispose() {
    _title.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(widget.editName ? 'Sửa trang đã lưu' : 'Chuyển vào thư mục'),
    content: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (widget.editName)
          ClearableField(controller: _title, label: 'Tên trang'),
        DropdownButtonFormField<String>(
          initialValue: _folder,
          isExpanded: true,
          decoration: const InputDecoration(labelText: 'Thư mục'),
          items: [
            for (final f in ['', ...widget.folders])
              DropdownMenuItem(
                value: f,
                child: Text(_folderName(f), overflow: TextOverflow.ellipsis),
              ),
          ],
          onChanged: (v) => _folder = v ?? '',
        ),
      ],
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Huỷ'),
      ),
      FilledButton(
        onPressed: () => Navigator.pop(context, (_title.text.trim(), _folder)),
        child: const Text('Lưu'),
      ),
    ],
  );
}

/// Saved pages grouped by folder, with search and editing. Used in the
/// browser's sheet and as the "Trang lưu" tab.
class BookmarksView extends StatefulWidget {
  const BookmarksView({super.key, required this.onOpen, this.visit = 0});

  /// Refresh data on a visit while keeping folders, search and scroll position.
  final int visit;

  /// A page was tapped.
  final void Function(String url) onOpen;

  @override
  State<BookmarksView> createState() => _BookmarksViewState();
}

class _BookmarksViewState extends State<BookmarksView> {
  List<Bookmark>? _all;
  String? _thumbs;
  List<String> _folders = [];
  final _expanded = <String>{};
  bool _restoredFolders = false;
  String _filter = '';
  final _search = TextEditingController();

  /// Pages picked for an action on several at once (by address).
  final _picked = <String>{};
  bool get _picking => _picked.isNotEmpty;

  /// Pages with subtitles in the store, by address.
  Map<String, PageSubs> _subs = const {};

  Set<String> _audioPages = const {};
  Timer? _subsSoon;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_restoredFolders) return;
    _restoredFolders = true;
    final saved = PageStorage.maybeOf(context)?.readState(
      context,
      identifier: widget.key ?? const ValueKey('bookmark-folders'),
    );
    if (saved is Set<String>) _expanded.addAll(saved);
  }

  void _rememberFolders() => PageStorage.maybeOf(context)?.writeState(
    context,
    Set<String>.of(_expanded),
    identifier: widget.key ?? const ValueKey('bookmark-folders'),
  );

  @override
  void didUpdateWidget(covariant BookmarksView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.visit != widget.visit) unawaited(_load());
  }

  @override
  void initState() {
    super.initState();
    _load();
    SubtitleStore.changes.addListener(_onSubsChanged);
    RetainedAudioStore.changes.addListener(_onSubsChanged);
    Bookmarks.pictureChanges.addListener(_onPictureChanged);
  }

  @override
  void dispose() {
    SubtitleStore.changes.removeListener(_onSubsChanged);
    RetainedAudioStore.changes.removeListener(_onSubsChanged);
    Bookmarks.pictureChanges.removeListener(_onPictureChanged);
    _subsSoon?.cancel();
    _search.dispose();
    super.dispose();
  }

  /// Subtitles being made save every few seconds: refresh the marks a
  /// little later, not on every save.
  void _onSubsChanged() {
    _subsSoon ??= Timer(const Duration(seconds: 5), () {
      _subsSoon = null;
      unawaited(_loadSubs());
    });
  }

  void _onPictureChanged() {
    if (mounted) setState(() {});
  }

  Future<void> _loadSubs() async {
    try {
      final marks = await SubtitleStore.pageMarks();
      if (mounted) setState(() => _subs = marks);
      final audio = await RetainedAudioStore.instance.list().catchError(
        (Object _) => <RetainedAudio>[],
      );
      final ids = {
        for (final a in audio)
          if (a.bytes > 0) a.videoId,
      };
      final summaries = ids.isEmpty
          ? <SubsInfo>[]
          : await SubtitleStore.summaries();
      final pages = {
        for (final sub in summaries)
          if (ids.contains(sub.id)) SubtitleStore.pageKey(sub.page),
      };
      if (mounted) {
        setState(() {
          _subs = marks;
          _audioPages = pages;
        });
      }
    } catch (_) {
      // No mark is better than no list.
    }
  }

  Future<void> _load() async {
    final all = await Bookmarks.load();
    final folders = await Bookmarks.folders();
    if (!mounted) return;
    setState(() {
      _all = all;
      _folders = folders;
      _picked.removeWhere((u) => !all.any((b) => b.url == u));
    });
    unawaited(_loadSubs());
    // The list shows at once; pictures follow when their folder is known.
    if (_thumbs == null) {
      unawaited(
        Bookmarks.thumbDir().then((dir) {
          if (mounted && dir != null) setState(() => _thumbs = dir.path);
        }),
      );
    }
  }

  Future<void> _folderAction(String? from, String action) async {
    switch (action) {
      case 'delete':
        await Bookmarks.deleteFolder(from!);
        _expanded.remove(from);
      case 'pick':
        setState(() {
          for (final b in _all ?? const <Bookmark>[]) {
            if (b.folder == from) _picked.add(b.url);
          }
        });
        return;
      default:
        final name = await _askName(
          context,
          from == null ? 'Thư mục mới' : 'Đổi tên thư mục',
          from ?? '',
        );
        if (name == null || name == from) return;
        final ok = from == null
            ? await Bookmarks.createFolder(name)
            : await Bookmarks.renameFolder(from, name);
        if (!ok && mounted) {
          showAppSnackBar(
            context,
            const SnackBar(content: Text('Tên thư mục trống hoặc đã có')),
            replace: false,
          );
        }
        if (ok && (from == null || _expanded.remove(from))) {
          _expanded.add(name.trim());
        }
    }
    if (!mounted) return;
    _rememberFolders();
    await _load();
  }

  Future<void> _pageAction(Bookmark b, String action) async {
    switch (action) {
      case 'picture':
        await editStoredPicture(context, b.url);
      case 'rename':
        final title = await _askName(context, 'Đổi tên trang', b.title);
        if (title != null) await Bookmarks.rename(b.url, title);
      case 'move':
        final folder = await pickFolder(context, current: b.folder);
        if (folder != null) await Bookmarks.move(b.url, folder);
      case 'newtab':
        requestOpenPages([b.url]);
      case 'remove':
        if (!isCloudPage(b.url)) await Bookmarks.remove(b.url);
    }
    await _load();
  }

  Future<void> _manyAction(String action) async {
    final chosen = [
      for (final b in _all ?? const <Bookmark>[])
        if (_picked.contains(b.url)) b,
    ];
    if (chosen.isEmpty) return;
    switch (action) {
      case 'open':
        requestOpenPages([for (final b in chosen) b.url]);
      case 'move':
        final folder = await pickFolder(context);
        if (folder == null) return;
        for (final b in chosen) {
          await Bookmarks.move(b.url, folder);
        }
        if (folder.isNotEmpty) _expanded.add(folder);
        if (mounted) _rememberFolders();
      case 'remove':
        final removable = chosen.where((b) => !isCloudPage(b.url)).toList();
        if (removable.isEmpty) return;
        if (!await confirmMany(
          context,
          'Xoá ${removable.length} trang đã lưu?',
          'Phụ đề và bản dịch của các trang vẫn còn trong Kho phụ đề.',
        )) {
          return;
        }
        for (final b in removable) {
          await Bookmarks.remove(b.url);
        }
    }
    if (!mounted) return;
    setState(_picked.clear);
    await _load();
  }

  void _toggle(String url) => setState(() {
    if (!_picked.remove(url)) _picked.add(url);
  });

  Widget _picture(Bookmark b) => StoredPicture(
    pictureKey: b.url,
    width: double.infinity,
    height: double.infinity,
    cacheWidth: 640,
    directory: _thumbs,
    placeholder: const ColoredBox(
      color: Color(0x22FFC107),
      child: Icon(Icons.star, color: Colors.amber),
    ),
  );

  Widget _page(Bookmark b) {
    final subs = _subs[SubtitleStore.pageKey(b.url)];
    final translated = (subs?.translated ?? 0) > 0;
    final audio = _audioPages.contains(SubtitleStore.pageKey(b.url));
    final picked = _picked.contains(b.url);
    return SavedThumbnailCard(
      move: (folder) async {
        final urls = picked ? _picked.toList() : [b.url];
        for (final url in urls) {
          await Bookmarks.move(url, folder);
        }
        if (!mounted) return;
        _picked.clear();
        if (folder.isNotEmpty) _expanded.add(folder);
        await _load();
      },
      picture: _picture(b),
      sourceLabel: b.host,
      picking: _picking,
      selected: picked,
      actions: Visibility(
        visible: !_picking,
        maintainSize: true,
        maintainAnimation: true,
        maintainState: true,
        child: PopupMenuButton<String>(
          tooltip: 'Sửa trang',
          onSelected: (v) => _pageAction(b, v),
          itemBuilder: (_) => [
            if (isCloudPage(b.url))
              const PopupMenuItem(value: 'newtab', child: Text('Mở video'))
            else
              const PopupMenuItem(
                value: 'newtab',
                child: Text('Mở trong tab mới'),
              ),
            const PopupMenuItem(
              value: 'picture',
              child: Text('Đổi ảnh đại diện'),
            ),
            const PopupMenuItem(value: 'rename', child: Text('Đổi tên')),
            const PopupMenuItem(
              value: 'move',
              child: Text('Chuyển vào thư mục…'),
            ),
            if (!isCloudPage(b.url))
              const PopupMenuItem(value: 'remove', child: Text('Xoá')),
          ],
        ),
      ),
      onTap: _picking ? () => _toggle(b.url) : () => widget.onOpen(b.url),
      onLongPress: () => _toggle(b.url),
      child: ListTile(
        selected: picked,
        title: Text(
          b.title.isEmpty ? b.host : b.title,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
        ),
        subtitle: subs == null && !audio
            ? null
            : Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Wrap(
                    spacing: 6,
                    runSpacing: 4,
                    children: [
                      if (subs != null) SubsMark(subs),
                      AssetMarks(translated: translated, audio: audio),
                    ],
                  ),
                ],
              ),
        onTap: _picking ? () => _toggle(b.url) : () => widget.onOpen(b.url),
        onLongPress: () => _toggle(b.url),
      ),
    );
  }

  Widget _folderRow(String folder, bool open, int count) => FolderGroupHeader(
    expanded: open,
    title: folder,
    subtitle: '$count trang',
    onTap: () => setState(() {
      if (!_expanded.remove(folder)) _expanded.add(folder);
      _rememberFolders();
    }),
    actions: PopupMenuButton<String>(
      tooltip: 'Sửa thư mục',
      onSelected: (v) => _folderAction(folder, v),
      itemBuilder: (_) => const [
        PopupMenuItem(value: 'pick', child: Text('Chọn cả thư mục')),
        PopupMenuItem(value: 'rename', child: Text('Đổi tên')),
        PopupMenuItem(value: 'delete', child: Text('Xoá thư mục')),
      ],
    ),
  );

  Widget _header() {
    if (_picking) {
      return Row(
        children: [
          IconButton(
            tooltip: 'Thôi chọn',
            icon: const Icon(Icons.close),
            onPressed: () => setState(_picked.clear),
          ),
          Expanded(child: Text('Đã chọn ${_picked.length}')),
          IconButton(
            tooltip: 'Chọn tất cả',
            icon: const Icon(Icons.select_all),
            onPressed: () => setState(
              () => _picked.addAll([
                for (final b in _all ?? const <Bookmark>[]) b.url,
              ]),
            ),
          ),
          IconButton(
            tooltip: 'Mở các trang',
            icon: const Icon(Icons.open_in_new),
            onPressed: () => _manyAction('open'),
          ),
          IconButton(
            tooltip: 'Chuyển vào thư mục',
            icon: const Icon(Icons.drive_file_move_outline),
            onPressed: () => _manyAction('move'),
          ),
          IconButton(
            tooltip: 'Xoá',
            icon: const Icon(Icons.delete_outline),
            onPressed: () => _manyAction('remove'),
          ),
        ],
      );
    }
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Row(
        children: [
          Expanded(
            child: Text(
              'Trang đã lưu',
              style: Theme.of(context).textTheme.titleMedium,
            ),
          ),
          if (_all?.isNotEmpty ?? false)
            IconButton(
              tooltip: 'Chọn nhiều',
              icon: const Icon(Icons.checklist),
              onPressed: () => setState(() => _picked.add(_all!.first.url)),
            ),
          TextButton.icon(
            onPressed: () => _folderAction(null, 'new'),
            icon: const Icon(Icons.create_new_folder_outlined),
            label: const Text('Thư mục mới'),
          ),
        ],
      ),
    );
  }

  /// Rows of the list, built only as they scroll into view.
  MediaRows _rows(List<Bookmark> shown, bool searching) {
    final rows = MediaRows();
    final needle = _filter.trim().toLowerCase();
    for (final folder in _folders) {
      final inside = shown.where((b) => b.folder == folder).toList();
      if (searching &&
          !folder.toLowerCase().contains(needle) &&
          inside.isEmpty) {
        continue;
      }
      final open = searching || _expanded.contains(folder);
      rows.add(() => _folderRow(folder, open, inside.length));
      if (open) {
        if (inside.isEmpty) {
          rows.add(
            () => const FolderGroupEntry(
              last: true,
              child: ListTile(title: Text('Thư mục trống')),
            ),
          );
        }
        for (final b in inside) {
          rows.card(
            () => FolderGroupEntry(last: b == inside.last, child: _page(b)),
          );
        }
      }
    }
    final unfiled = shown.where((b) => b.folder.isEmpty).toList();
    if (unfiled.isNotEmpty) {
      rows.add(
        () => FolderGroupHeader(
          title: 'Chưa có thư mục',
          subtitle: '${unfiled.length} trang',
          expanded: true,
        ),
      );
      for (final b in unfiled) {
        rows.card(
          () => FolderGroupEntry(last: b == unfiled.last, child: _page(b)),
        );
      }
    }
    if (shown.isEmpty &&
        (_folders.isEmpty ||
            searching &&
                !_folders.any((f) => f.toLowerCase().contains(needle)))) {
      rows.add(
        () => ListTile(
          title: Text(
            searching ? 'Không tìm thấy trang' : 'Chưa lưu trang nào',
          ),
        ),
      );
    }
    return rows;
  }

  @override
  Widget build(BuildContext context) {
    final shown = _all?.where((b) => b.matches(_filter)).toList() ?? [];
    final searching = _filter.trim().isNotEmpty;
    final rows = _rows(shown, searching);
    return RefreshIndicator(
      onRefresh: _load,
      child: Column(
        children: [
          _header(),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: ClearableField(
              controller: _search,
              hint: 'Tìm tên, địa chỉ hoặc thư mục',
              prefixIcon: const Icon(Icons.search),
              onChanged: (v) => setState(() => _filter = v),
            ),
          ),
          Expanded(
            child: _all == null
                ? const Center(child: CircularProgressIndicator())
                : MediaBrowser(
                    rows: rows,
                    screen: 'browser',
                    key: const PageStorageKey('bookmark-list'),
                  ),
          ),
        ],
      ),
    );
  }
}

/// "Có phụ đề · 45%": the page has subtitles (made or being made) in the
/// subtitle store.
class SubsMark extends StatelessWidget {
  const SubsMark(this.subs, {super.key});
  final PageSubs subs;

  @override
  Widget build(BuildContext context) {
    final color = subs.whole
        ? Colors.green
        : Theme.of(context).colorScheme.primary;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(4),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.closed_caption, size: 14, color: color),
          const SizedBox(width: 4),
          Text(
            subs.label,
            style: TextStyle(
              fontSize: 12,
              color: color,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      ),
    );
  }
}

/// Asks which folder (the saved pages' folders, shared with subtitles) to
/// put things in, with a way to make a new one. '' = top level; null when
/// cancelled.
Future<String?> pickFolder(
  BuildContext context, {
  String title = 'Chuyển vào thư mục',
  String current = '',
}) async {
  final folders = await Bookmarks.recentFolders();
  if (!context.mounted) return null;
  var folder = folders.contains(current) ? current : '';
  return showDialog<String>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setState) => AlertDialog(
        title: Text(title),
        content: SizedBox(
          width: double.maxFinite,
          child: ListView(
            shrinkWrap: true,
            children: [
              RadioGroup<String>(
                groupValue: folder,
                onChanged: (v) => setState(() => folder = v ?? ''),
                child: Column(
                  children: [
                    for (final f in ['', ...folders])
                      RadioListTile<String>(
                        contentPadding: EdgeInsets.zero,
                        value: f,
                        secondary: Icon(
                          f.isEmpty ? Icons.vertical_align_top : Icons.folder,
                        ),
                        title: Text(
                          _folderName(f),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                  ],
                ),
              ),
              TextButton.icon(
                icon: const Icon(Icons.create_new_folder_outlined),
                label: const Text('Thư mục mới…'),
                onPressed: () async {
                  final made = await askText(ctx, 'Thư mục mới');
                  if (made == null || made.isEmpty) return;
                  await Bookmarks.createFolder(made);
                  if (!folders.contains(made)) folders.add(made);
                  setState(() => folder = made);
                },
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Huỷ'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, folder),
            child: const Text('Chuyển'),
          ),
        ],
      ),
    ),
  );
}
