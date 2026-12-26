import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../services/bookmarks.dart';
import 'picture_picker.dart';
import 'common.dart';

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
              final made = await askText(context, 'Thư mục mới');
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
