import 'dart:async';

import 'package:flutter/material.dart';
import '../services/film_genres.dart';

import '../services/open_page.dart';
import '../services/openrouter_translator.dart';
import 'tag_dialogs.dart';

/// The page of a film and, when asked for, its stream address.
class VideoLinkDialog extends StatefulWidget {
  const VideoLinkDialog({
    super.key,
    required this.initialPage,
    required this.initialSource,
    required this.showSourceField,
  });

  final String initialPage;
  final String initialSource;
  final bool showSourceField;

  @override
  State<VideoLinkDialog> createState() => _VideoLinkDialogState();
}

class _VideoLinkDialogState extends State<VideoLinkDialog> {
  late final _pageCtrl = TextEditingController(text: widget.initialPage);
  late final _sourceCtrl = TextEditingController(text: widget.initialSource);
  String? _errorText;

  @override
  void dispose() {
    _pageCtrl.dispose();
    _sourceCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Sửa link video'),
      content: SizedBox(
        width: double.maxFinite,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              controller: _pageCtrl,
              autocorrect: false,
              keyboardType: TextInputType.url,
              decoration: InputDecoration(
                labelText: 'Địa chỉ trang web',
                hintText: 'https://…',
                errorText: _errorText,
                border: const OutlineInputBorder(),
              ),
            ),
            if (widget.showSourceField) ...[
              const SizedBox(height: 12),
              TextField(
                controller: _sourceCtrl,
                autocorrect: false,
                keyboardType: TextInputType.url,
                decoration: const InputDecoration(
                  labelText: 'Link luồng video (tuỳ chọn)',
                  hintText: 'Để trống để xoá link luồng cũ',
                  border: OutlineInputBorder(),
                ),
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Huỷ'),
        ),
        FilledButton(
          onPressed: () {
            final nextPage = _pageCtrl.text.trim();
            final uri = Uri.tryParse(nextPage);
            final validHttp =
                uri != null &&
                {'http', 'https'}.contains(uri.scheme.toLowerCase()) &&
                uri.host.isNotEmpty;
            if (!validHttp && !isMediaPage(nextPage)) {
              setState(
                () => _errorText = 'Nhập link hợp lệ (http:// hoặc https://)',
              );
              return;
            }
            Navigator.pop(context, (nextPage, _sourceCtrl.text.trim()));
          },
          child: const Text('Lưu'),
        ),
      ],
    );
  }
}

class _StarRatingRow extends StatelessWidget {
  const _StarRatingRow({
    required this.rating,
    required this.onChanged,
  });

  final int rating;
  final ValueChanged<int> onChanged;

  @override
  Widget build(BuildContext context) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      for (var star = 1; star <= 5; star++)
        IconButton(
          tooltip: '$star sao',
          padding: const EdgeInsets.symmetric(horizontal: 2),
          constraints: const BoxConstraints(minWidth: 36, minHeight: 36),
          onPressed: () => onChanged(rating == star ? 0 : star),
          icon: Icon(
            star <= rating ? Icons.star_rounded : Icons.star_outline_rounded,
            size: 30,
            color: star <= rating
                ? Colors.amber
                : Theme.of(context).colorScheme.outline,
          ),
        ),
    ],
  );
}

/// One to five stars, 0 for none; null when cancelled.
Future<int?> pickFilmRating(
  BuildContext context, {
  required String title,
  required int initialRating,
}) {
  var value = normalizeFilmRating(initialRating);
  return showDialog<int>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setDialog) => AlertDialog(
        title: const Text('Chấm điểm phim'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (title.trim().isNotEmpty) ...[
              Text(
                title.trim(),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(ctx).textTheme.bodyMedium,
              ),
              const SizedBox(height: 12),
            ],
            Center(
              child: _StarRatingRow(
                rating: value,
                onChanged: (next) => setDialog(() => value = next),
              ),
            ),
            const SizedBox(height: 6),
            Center(
              child: Text(
                value > 0 ? '$value/5 sao' : 'Chưa chấm điểm',
                style: Theme.of(ctx).textTheme.labelLarge,
              ),
            ),
          ],
        ),
        actions: [
          if (value > 0)
            TextButton(
              onPressed: () => setDialog(() => value = 0),
              child: const Text('Bỏ chấm'),
            ),
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Huỷ'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, value),
            child: const Text('Lưu'),
          ),
        ],
      ),
    ),
  );
}

/// Name, folder, tags, genres and stars of a film in one place.
class QuickInfoDialog extends StatefulWidget {
  const QuickInfoDialog({
    super.key,
    required this.initialTitle,
    required this.initialFolder,
    required this.folders,
    required this.initialTags,
    required this.initialRating,
    required this.suggestions,
  });

  final String initialTitle;
  final String initialFolder;
  final List<String> folders;
  final List<String> initialTags;
  final int initialRating;
  final List<String> suggestions;

  @override
  State<QuickInfoDialog> createState() => _QuickInfoDialogState();
}

class _QuickInfoDialogState extends State<QuickInfoDialog> {
  late final TextEditingController _titleCtrl;
  late final TextEditingController _tagsCtrl;
  late String _folder;
  late int _rating;

  @override
  void initState() {
    super.initState();
    _titleCtrl = TextEditingController(text: widget.initialTitle);
    _tagsCtrl = TextEditingController(text: widget.initialTags.join(', '));
    _folder = widget.initialFolder;
    _rating = normalizeFilmRating(widget.initialRating);
  }

  @override
  void dispose() {
    _titleCtrl.dispose();
    _tagsCtrl.dispose();
    super.dispose();
  }

  List<String> _parseTags(String text) =>
      normalizeFilmTags(text.split(RegExp(r'[,;\n]')));

  void _toggleSuggestion(String label) {
    final current = _parseTags(_tagsCtrl.text);
    final key = label.toLowerCase();
    final idx = current.indexWhere((t) => t.toLowerCase() == key);
    if (idx >= 0) {
      current.removeAt(idx);
    } else {
      current.add(label);
    }
    setState(() => _tagsCtrl.text = current.join(', '));
  }

  @override
  Widget build(BuildContext context) {
    final activeKeys = {
      for (final t in _parseTags(_tagsCtrl.text)) t.toLowerCase(),
    };
    return AlertDialog(
      title: const Text('Sửa nhanh thông tin'),
      content: SizedBox(
        width: double.maxFinite,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              TextField(
                controller: _titleCtrl,
                decoration: const InputDecoration(
                  labelText: 'Tên phim',
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 12),
              DropdownButtonFormField<String>(
                initialValue: _folder,
                isExpanded: true,
                decoration: const InputDecoration(
                  labelText: 'Thư mục',
                  border: OutlineInputBorder(),
                ),
                items: [
                  const DropdownMenuItem(
                    value: '',
                    child: Text('Chưa phân loại'),
                  ),
                  for (final f in widget.folders)
                    DropdownMenuItem(
                      value: f,
                      child: Text(f, overflow: TextOverflow.ellipsis),
                    ),
                ],
                onChanged: (v) => setState(() => _folder = v ?? ''),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _tagsCtrl,
                onChanged: (_) => setState(() {}),
                decoration: const InputDecoration(
                  labelText: 'Tag (cách nhau dấu phẩy)',
                  border: OutlineInputBorder(),
                ),
              ),
              if (widget.suggestions.isNotEmpty) ...[
                const SizedBox(height: 8),
                Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  children: [
                    for (final tag in widget.suggestions.take(12))
                      FilterChip(
                        label: Text(tag),
                        selected: activeKeys.contains(tag.toLowerCase()),
                        onSelected: (_) => _toggleSuggestion(tag),
                      ),
                  ],
                ),
              ],
              ExpansionTile(
                tilePadding: EdgeInsets.zero,
                title: const Text('Thể loại'),
                children: [
                  GenrePicker(
                    tags: _parseTags(_tagsCtrl.text),
                    onChanged: (genre, on) => setState(
                      () => _tagsCtrl.text = [
                        // Also takes away the same genre in English.
                        for (final t in _parseTags(_tagsCtrl.text))
                          if (canonicalGenre(t).toLowerCase() !=
                              genre.toLowerCase())
                            t,
                        if (on) genre,
                      ].join(', '),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  const Text('Điểm đánh giá:'),
                  const Spacer(),
                  Text(
                    _rating > 0 ? '$_rating/5 sao' : 'Chưa chấm',
                    style: Theme.of(context).textTheme.labelMedium,
                  ),
                ],
              ),
              _StarRatingRow(
                rating: _rating,
                onChanged: (next) => setState(() => _rating = next),
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Huỷ'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(context, (
            title: _titleCtrl.text.trim(),
            folder: _folder,
            tags: _parseTags(_tagsCtrl.text),
            rating: _rating,
          )),
          child: const Text('Lưu'),
        ),
      ],
    );
  }
}
