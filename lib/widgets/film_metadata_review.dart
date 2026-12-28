import 'package:flutter/material.dart';

import '../services/ai_metadata.dart';
import '../services/app_settings.dart';
import 'common.dart';
import 'tag_dialogs.dart';

class FilmMetadataReviewRow extends StatelessWidget {
  const FilmMetadataReviewRow({super.key, required this.draft});

  final FilmMetadataDraft draft;

  Future<void> _review(BuildContext context) async {
    final decision = await showDialog<(String, List<String>)>(
      context: context,
      builder: (_) => _ReviewDialog(draft: draft),
    );
    if (decision == null) return;
    try {
      await draft.approve(decision.$1, decision.$2);
    } catch (_) {
      if (context.mounted) {
        toast(context, 'Chưa lưu được tiêu đề và tag. Có thể thử lại.');
      }
    }
  }

  @override
  Widget build(BuildContext context) => ListTile(
    leading: const Icon(Icons.fact_check_outlined),
    title: Text(draft.film, maxLines: 1, overflow: TextOverflow.ellipsis),
    subtitle: const Text('Chờ duyệt tiêu đề và tag'),
    trailing: TextButton(
      onPressed: () => _review(context),
      child: const Text('Duyệt'),
    ),
  );
}

class _ReviewDialog extends StatefulWidget {
  const _ReviewDialog({required this.draft});

  final FilmMetadataDraft draft;

  @override
  State<_ReviewDialog> createState() => _ReviewDialogState();
}

class _ReviewDialogState extends State<_ReviewDialog> {
  late final _title = TextEditingController(text: widget.draft.title);
  late List<String> _tags = List.of(widget.draft.tags);

  @override
  void dispose() {
    _title.dispose();
    super.dispose();
  }

  Future<void> _editTags() async {
    final edited = await showDialog<List<String>>(
      context: context,
      builder: (_) => TagEditDialog(
        initialTags: _tags,
        suggestions: appSettings.sharedTags(_tags),
      ),
    );
    if (mounted && edited != null) setState(() => _tags = edited);
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('Duyệt tiêu đề và tag'),
    scrollable: true,
    content: SizedBox(
      width: 440,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (widget.draft.title.isNotEmpty)
            TextField(
              controller: _title,
              minLines: 1,
              maxLines: 3,
              decoration: const InputDecoration(labelText: 'Tiêu đề'),
            ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 6,
            children: [
              for (final tag in _tags)
                InputChip(
                  label: Text(tag),
                  onDeleted: () => setState(() => _tags.remove(tag)),
                  deleteButtonTooltipMessage: 'Bỏ tag $tag',
                ),
            ],
          ),
          TextButton(onPressed: _editTags, child: const Text('Sửa tag…')),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: () {
          widget.draft.discard();
          Navigator.pop(context);
        },
        child: const Text('Bỏ đề xuất'),
      ),
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Để sau'),
      ),
      FilledButton(
        onPressed: () => Navigator.pop(context, (_title.text, _tags)),
        child: const Text('Áp dụng'),
      ),
    ],
  );
}
