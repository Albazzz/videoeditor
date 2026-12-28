import 'package:flutter/material.dart';

import '../screens/ai_work_settings_screen.dart';
import '../services/ai_work.dart';
import '../services/app_settings.dart';
import '../services/film_genres.dart';
import '../services/openrouter_translator.dart';
import 'common.dart';

FilmTagKind tagKind(String tag) =>
    filmTagKind(tag, custom: appSettings.customGenres);

List<String> _split(String text) => normalizeFilmTags(
  text.split(RegExp(r'[,;|\n]+')).map((e) => e.trim()),
);

/// Genres to tick, several at once, with a way to add one's own.
class GenrePicker extends StatelessWidget {
  const GenrePicker({super.key, required this.tags, required this.onChanged});

  /// Every tag of the film: the genres among them are ticked.
  final List<String> tags;
  final void Function(String genre, bool on) onChanged;

  Future<void> _addOwn(BuildContext context) async {
    final name = await askText(
      context,
      'Thêm thể loại',
      label: 'Tên thể loại',
      action: 'Thêm',
    );
    final clean = name?.trim() ?? '';
    if (clean.isEmpty || !context.mounted) return;
    appSettings.addGenre(clean);
    onChanged(canonicalGenre(clean), true);
  }

  Future<void> _manageSuggestions(BuildContext context) => showDialog<void>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: const Text('Quản lý thể loại có sẵn'),
      content: SizedBox(
        width: 480,
        height: MediaQuery.sizeOf(ctx).height * 0.58,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('Bỏ tích để ẩn thể loại khỏi gợi ý. Tích lại để hiện.'),
            const SizedBox(height: 8),
            Expanded(
              child: ListenableBuilder(
                listenable: appSettings,
                builder: (context, _) => ListView(
                  children: [
                    for (final genre in kFilmGenres.values.expand((g) => g))
                      CheckboxListTile(
                        dense: true,
                        contentPadding: EdgeInsets.zero,
                        title: Text(genre),
                        value: appSettings.isGenreSuggested(genre),
                        onChanged: (v) =>
                            appSettings.setGenreSuggested(genre, v == true),
                      ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
      actions: [
        FilledButton(
          onPressed: () => Navigator.pop(ctx),
          child: const Text('Xong'),
        ),
      ],
    ),
  );

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: appSettings,
    builder: (context, _) {
      final on = {for (final t in tags) canonicalGenre(t).toLowerCase()};
      Widget chip(String name, {bool own = false}) => FilterChip(
        label: Text(name),
        selected: on.contains(name.toLowerCase()),
        visualDensity: VisualDensity.compact,
        onSelected: (v) => onChanged(name, v),
        onDeleted: own ? () => appSettings.removeGenre(name) : null,
        deleteButtonTooltipMessage: 'Bỏ khỏi danh sách gợi ý',
      );
      final label = Theme.of(context).textTheme.labelMedium;
      final groups = {
        for (final MapEntry(:key, :value) in kFilmGenres.entries)
          key: value.where(appSettings.isGenreSuggested).toList(),
      };
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          TextButton.icon(
            onPressed: () => _manageSuggestions(context),
            icon: const Icon(Icons.tune, size: 18),
            label: const Text('Quản lý gợi ý thể loại…'),
          ),
          for (final MapEntry(:key, :value) in groups.entries)
            if (value.isNotEmpty) ...[
              Text(key, style: label),
              const SizedBox(height: 4),
              Wrap(
                spacing: 6,
                runSpacing: 2,
                children: [for (final g in value) chip(g)],
              ),
              const SizedBox(height: 8),
            ],
          Wrap(
            spacing: 6,
            runSpacing: 2,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              for (final g in appSettings.customGenres.where(
                appSettings.isGenreSuggested,
              ))
                chip(g, own: true),
              ActionChip(
                avatar: const Icon(Icons.add, size: 16),
                label: const Text('Thể loại khác…'),
                visualDensity: VisualDensity.compact,
                onPressed: () => _addOwn(context),
              ),
            ],
          ),
        ],
      );
    },
  );
}

/// Edits the tags of one film. Pops the new list, or null.
class TagEditDialog extends StatefulWidget {
  const TagEditDialog({
    super.key,
    required this.initialTags,
    required this.suggestions,
  });

  final List<String> initialTags;
  final List<String> suggestions;

  @override
  State<TagEditDialog> createState() => _TagEditDialogState();
}

class _TagEditDialogState extends State<TagEditDialog> {
  late List<String> _tags = List.of(widget.initialTags);
  final _controller = TextEditingController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _add(Iterable<String> more) =>
      setState(() => _tags = List.of(mergeFilmTags(_tags, more)));

  void _addInput() {
    _add(_split(_controller.text));
    _controller.clear();
  }

  void _removeTag(String tag) {
    final key = canonicalGenre(tag).toLowerCase();
    setState(() {
      if (tagKind(tag) == FilmTagKind.genre) {
        _tags.removeWhere((t) => canonicalGenre(t).toLowerCase() == key);
      } else {
        _tags.remove(tag);
      }
    });
  }

  Future<void> _renameTag(String tag) async {
    final value = await askText(
      context,
      'Đổi tên tag',
      initial: tag,
      label: 'Tên tag',
      action: 'Đổi tên',
    );
    if (!mounted || value == null) return;
    final renamed = _split(value).singleOrNull;
    if (renamed == null) {
      toast(context, 'Nhập một tên tag mới.');
      return;
    }
    if (_tags.any((t) => t != tag && t.toLowerCase() == renamed.toLowerCase())) {
      toast(context, 'Tag "$renamed" đã có trên phim này.');
      return;
    }
    final index = _tags.indexOf(tag);
    if (index >= 0) setState(() => _tags[index] = renamed);
  }

  @override
  Widget build(BuildContext context) {
    final label = Theme.of(context).textTheme.labelMedium;
    final current = {for (final t in _tags) t.toLowerCase()};
    final suggestions = [
      for (final t in widget.suggestions)
        if (!current.contains(t.toLowerCase()) &&
            tagKind(t) != FilmTagKind.genre)
          t,
    ];
    return AlertDialog(
      title: const Text('Gắn / sửa tag'),
      content: SizedBox(
        width: double.maxFinite,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (_tags.isEmpty)
                const Text('Chưa có tag nào.')
              else ...[
                Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  children: [
                    for (final t in _tags)
                      InputChip(
                        label: Text(t),
                        avatar: const Icon(Icons.edit_outlined, size: 16),
                        tooltip: 'Đổi tên tag $t',
                        onPressed: () => _renameTag(t),
                        onDeleted: () => _removeTag(t),
                        deleteButtonTooltipMessage: 'Xoá tag $t',
                      ),
                  ],
                ),
                TextButton(
                  onPressed: () => setState(_tags.clear),
                  child: const Text('Xoá tất cả tag'),
                ),
              ],
              const SizedBox(height: 12),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _controller,
                      decoration: const InputDecoration(
                        hintText: 'Nhập tag (phân cách bằng dấu phẩy)',
                        border: OutlineInputBorder(),
                      ),
                      onSubmitted: (_) => _addInput(),
                    ),
                  ),
                  const SizedBox(width: 8),
                  IconButton.filledTonal(
                    tooltip: 'Thêm tag',
                    icon: const Icon(Icons.add),
                    onPressed: _addInput,
                  ),
                ],
              ),
              if (suggestions.isNotEmpty) ...[
                const SizedBox(height: 12),
                Text('Chọn nhanh tag có sẵn:', style: label),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  children: [
                    for (final s in suggestions.take(24))
                      ActionChip(
                        label: Text(s),
                        onPressed: () => _add([s]),
                      ),
                  ],
                ),
              ],
              const Divider(height: 24),
              GenrePicker(
                tags: _tags,
                onChanged: (genre, on) =>
                    on ? _add([genre]) : _removeTag(genre),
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
          onPressed: () {
            if (_controller.text.trim().isNotEmpty) _addInput();
            Navigator.pop(context, List<String>.of(_tags));
          },
          child: const Text('Lưu'),
        ),
      ],
    );
  }
}

/// What to do to the tags of several films.
class TagChange {
  const TagChange({
    required this.add,
    this.remove = const {},
    this.replaceAll = false,
  });
  final List<String> add;

  /// In lower case.
  final Set<String> remove;

  /// Every old tag goes, [add] is all that is left.
  final bool replaceAll;

  bool get isEmpty => add.isEmpty && remove.isEmpty && !replaceAll;

  List<String> apply(List<String> current) => replaceAll
      ? normalizeFilmTags(add)
      : mergeFilmTags([
          for (final t in current)
            if (!remove.contains(t.toLowerCase())) t,
        ], add);
}

/// Edits the tags of several films at once. Pops a [TagChange], or null.
class BatchTagEditDialog extends StatefulWidget {
  const BatchTagEditDialog({super.key, required this.existingTags});

  final List<String> existingTags;

  @override
  State<BatchTagEditDialog> createState() => _BatchTagEditDialogState();
}

class _BatchTagEditDialogState extends State<BatchTagEditDialog> {
  final _addCtrl = TextEditingController();
  final _remove = <String>{};
  List<String> _genres = const [];
  bool _replaceAll = false;

  @override
  void dispose() {
    _addCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final label = Theme.of(context).textTheme.labelMedium;
    return AlertDialog(
      title: const Text('Gắn / sửa tag hàng loạt'),
      content: SizedBox(
        width: double.maxFinite,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              TextField(
                controller: _addCtrl,
                decoration: const InputDecoration(
                  labelText: 'Thêm tag mới (cách nhau dấu phẩy)',
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 12),
              GenrePicker(
                tags: _genres,
                onChanged: (genre, on) => setState(
                  () => _genres = on
                      ? mergeFilmTags(_genres, [genre])
                      : [
                          for (final g in _genres)
                            if (g.toLowerCase() != genre.toLowerCase()) g,
                        ],
                ),
              ),
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                value: _replaceAll,
                onChanged: (v) => setState(() => _replaceAll = v ?? false),
                title: const Text('Bỏ hết tag cũ, chỉ giữ tag chọn ở trên'),
              ),
              if (widget.existingTags.isNotEmpty && !_replaceAll) ...[
                Text('Chạm tag để gỡ khỏi các mục đã chọn:', style: label),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  children: [
                    for (final t in widget.existingTags)
                      FilterChip(
                        label: Text(t),
                        selected: _remove.contains(t.toLowerCase()),
                        onSelected: (on) => setState(
                          () => on
                              ? _remove.add(t.toLowerCase())
                              : _remove.remove(t.toLowerCase()),
                        ),
                      ),
                  ],
                ),
              ],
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
          onPressed: () => Navigator.pop(
            context,
            TagChange(
              add: mergeFilmTags(_split(_addCtrl.text), _genres),
              remove: Set.of(_remove),
              replaceAll: _replaceAll,
            ),
          ),
          child: const Text('Áp dụng'),
        ),
      ],
    );
  }
}

/// Picks existing tags to remove from the selected films.
class BatchTagRemoveDialog extends StatefulWidget {
  const BatchTagRemoveDialog({super.key, required this.tags});

  final Map<String, String> tags;

  @override
  State<BatchTagRemoveDialog> createState() => _BatchTagRemoveDialogState();
}

class _BatchTagRemoveDialogState extends State<BatchTagRemoveDialog> {
  final _picked = <String>{};
  late final _tags = widget.tags.entries.toList()
    ..sort(
      (a, b) => foldFilmSearch(a.value).compareTo(foldFilmSearch(b.value)),
    );

  @override
  Widget build(BuildContext context) {
    final allPicked = _picked.length == _tags.length;
    return AlertDialog(
      title: const Text('Xoá tag của các mục đã chọn'),
      content: SizedBox(
        width: 420,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                onPressed: () => setState(() {
                  _picked.clear();
                  if (!allPicked) _picked.addAll(widget.tags.keys);
                }),
                icon: Icon(allPicked ? Icons.deselect : Icons.select_all),
                label: Text(
                  allPicked ? 'Bỏ chọn tất cả tag' : 'Chọn tất cả tag',
                ),
              ),
            ),
            Flexible(
              child: ListView.builder(
                shrinkWrap: true,
                itemCount: _tags.length,
                itemBuilder: (context, index) {
                  final tag = _tags[index];
                  return CheckboxListTile(
                    contentPadding: EdgeInsets.zero,
                    controlAffinity: ListTileControlAffinity.leading,
                    dense: true,
                    title: Text(tag.value),
                    value: _picked.contains(tag.key),
                    onChanged: (on) => setState(() {
                      if (on == true) {
                        _picked.add(tag.key);
                      } else {
                        _picked.remove(tag.key);
                      }
                    }),
                  );
                },
              ),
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
          onPressed: _picked.isEmpty
              ? null
              : () => Navigator.pop(context, Set<String>.of(_picked)),
          child: Text(
            _picked.isEmpty ? 'Xoá tag' : 'Xoá ${_picked.length} tag',
          ),
        ),
      ],
    );
  }
}

/// How the AI should describe films again.
typedef RetitleChoice = ({
  bool tagsOnly,
  bool replaceTags,
  bool overwriteUserTitle,
});

/// Asks before the AI redoes the tags (and title) of [count] films.
Future<RetitleChoice?> askRetitle(
  BuildContext context, {
  int count = 1,
  bool tagsOnly = false,
  bool createTags = false,
  bool hasUserTitle = false,
}) {
  tagsOnly = tagsOnly || createTags;
  var replaceTags = !createTags, overwriteUserTitle = false;
  final films = count == 1 ? '' : ' cho $count phim';
  return showDialog<RetitleChoice>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setDialog) => AlertDialog(
        title: Text(
          createTags
              ? 'Tạo tag bằng AI$films'
              : tagsOnly
              ? 'AI làm lại toàn bộ tag$films?'
              : 'AI làm lại tiêu đề & tag$films?',
        ),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                tagsOnly
                    ? 'AI đọc lời thoại để gắn lại tag và thể loại. Phụ đề, '
                          'tiêu đề và tóm tắt giữ nguyên.'
                    : 'Giữ nguyên phụ đề đã có; AI sẽ đọc lời thoại để tạo lại '
                          'tiêu đề chuẩn, tag, thể loại và tóm tắt bối cảnh phim.',
              ),
              const SizedBox(height: 8),
              if (!createTags)
                SegmentedButton<bool>(
                  segments: const [
                    ButtonSegment(value: true, label: Text('Chỉ tag')),
                    ButtonSegment(value: false, label: Text('Cả tiêu đề')),
                  ],
                  selected: {tagsOnly},
                  onSelectionChanged: (v) =>
                      setDialog(() => tagsOnly = v.single),
                ),
              const AiWorkModelTile(work: AiWork.tags, title: 'Model tạo tag'),
              if (!tagsOnly) ...[
                const AiWorkModelTile(
                  work: AiWork.title,
                  title: 'Model làm tiêu đề',
                ),
                const AiWorkModelTile(
                  work: AiWork.summary,
                  title: 'Model tóm tắt',
                ),
              ],
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                value: replaceTags,
                onChanged: (v) => setDialog(() => replaceTags = v ?? true),
                title: const Text('Thay tag cũ bằng tag AI mới'),
                subtitle: const Text('Bỏ chọn để chỉ thêm tag còn thiếu'),
              ),
              if (hasUserTitle && !tagsOnly)
                CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  value: overwriteUserTitle,
                  onChanged: (v) =>
                      setDialog(() => overwriteUserTitle = v ?? false),
                  title: const Text('Ghi đè cả tiêu đề đã đặt tay'),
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
            onPressed: () => Navigator.pop(ctx, (
              tagsOnly: tagsOnly,
              replaceTags: replaceTags,
              overwriteUserTitle: overwriteUserTitle && !tagsOnly,
            )),
            child: Text(createTags ? 'Tạo tag' : 'Làm lại'),
          ),
        ],
      ),
    ),
  );
}

typedef TagStat = ({String key, String label, int count});

class SharedTagCatalogDialog extends StatefulWidget {
  const SharedTagCatalogDialog({super.key, required this.discovered});

  final List<String> discovered;

  @override
  State<SharedTagCatalogDialog> createState() => _SharedTagCatalogDialogState();
}

class _SharedTagCatalogDialogState extends State<SharedTagCatalogDialog> {
  final _search = TextEditingController();
  final _selected = <String>{};

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  Future<void> _add() async {
    final tag = await askText(
      context,
      'Thêm tag vào kho',
      label: 'Tên tag',
      action: 'Thêm',
    );
    if (tag == null || tag.isEmpty || !mounted) return;
    appSettings.addSharedTag(tag);
    setState(_search.clear);
  }

  @override
  Widget build(BuildContext context) {
    final all = appSettings.sharedTags(widget.discovered);
    final query = foldFilmSearch(_search.text.trim());
    final shown = all.where((tag) => matchesTagSearch(tag, query)).toList()
      ..sort((a, b) => foldFilmSearch(a).compareTo(foldFilmSearch(b)));
    final allShownSelected =
        shown.isNotEmpty && shown.every(_selected.contains);
    return AlertDialog(
      title: Text('Kho tag (${all.length})'),
      content: SizedBox(
        width: 420,
        height: MediaQuery.sizeOf(context).height * 0.52,
        child: Column(
          children: [
            ClearableField(
              controller: _search,
              hint: 'Tìm trong kho tag…',
              prefixIcon: const Icon(Icons.search),
              onChanged: (_) => setState(_selected.clear),
            ),
            Wrap(
              children: [
                TextButton.icon(
                  onPressed: shown.isEmpty
                      ? null
                      : () => setState(() {
                          _selected.clear();
                          if (!allShownSelected) _selected.addAll(shown);
                        }),
                  icon: Icon(
                    allShownSelected ? Icons.deselect : Icons.select_all,
                  ),
                  label: Text(
                    allShownSelected ? 'Bỏ chọn tất cả' : 'Chọn tất cả',
                  ),
                ),
                TextButton.icon(
                  onPressed: _add,
                  icon: const Icon(Icons.add),
                  label: const Text('Thêm tag'),
                ),
              ],
            ),
            Expanded(
              child: shown.isEmpty
                  ? Center(
                      child: Text(
                        all.isEmpty ? 'Kho tag trống' : 'Không tìm thấy tag',
                      ),
                    )
                  : ListView.builder(
                      itemCount: shown.length,
                      itemBuilder: (_, index) {
                        final tag = shown[index];
                        return CheckboxListTile(
                          title: Text(tag),
                          value: _selected.contains(tag),
                          dense: true,
                          contentPadding: EdgeInsets.zero,
                          controlAffinity: ListTileControlAffinity.leading,
                          onChanged: (on) => setState(() {
                            if (on == true) {
                              _selected.add(tag);
                            } else {
                              _selected.remove(tag);
                            }
                          }),
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Xong'),
        ),
        FilledButton(
          onPressed: _selected.isEmpty
              ? null
              : () => setState(() {
                  appSettings.removeSharedTags(_selected);
                  _selected.clear();
                }),
          child: Text(
            _selected.isEmpty
                ? 'Xoá khỏi kho'
                : 'Xoá ${_selected.length} tag khỏi kho',
          ),
        ),
      ],
    );
  }
}

/// Picks the tags films must have, genres first.
class TagFilterSheet extends StatefulWidget {
  const TagFilterSheet({
    super.key,
    required this.stats,
    required this.selectedTags,
    required this.onToggle,
    required this.onClear,
    this.onManage,
  });

  final List<TagStat> stats;
  final Set<String> selectedTags;
  final ValueChanged<String> onToggle;
  final VoidCallback onClear;
  final VoidCallback? onManage;

  @override
  State<TagFilterSheet> createState() => _TagFilterSheetState();
}

class _TagFilterSheetState extends State<TagFilterSheet> {
  final _filterCtrl = TextEditingController();
  bool _genresOnly = false;

  @override
  void dispose() {
    _filterCtrl.dispose();
    super.dispose();
  }

  Widget _tile(TagStat tag) => CheckboxListTile(
    value: widget.selectedTags.contains(tag.key),
    onChanged: (_) {
      widget.onToggle(tag.key);
      setState(() {});
    },
    title: Text(tag.label, maxLines: 1, overflow: TextOverflow.ellipsis),
    subtitle: Text('${tag.count} phim'),
    controlAffinity: ListTileControlAffinity.leading,
    dense: true,
  );

  Widget _codes(List<TagStat> tags, int start) => Row(
    children: [
      for (var i = start; i < start + 3; i++)
        Expanded(
          child: i >= tags.length
              ? const SizedBox.shrink()
              : Align(
                  alignment: Alignment.centerLeft,
                  child: FilterChip(
                    label: Text(
                      '${tags[i].label} (${tags[i].count})',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    selected: widget.selectedTags.contains(tags[i].key),
                    onSelected: (_) {
                      widget.onToggle(tags[i].key);
                      setState(() {});
                    },
                  ),
                ),
        ),
    ],
  );

  @override
  Widget build(BuildContext context) {
    final query = _filterCtrl.text.trim();
    final q = foldFilmSearch(query);
    final codeQuery = foldFilmSearch(normalizeMovieCodeTag(query));
    final groups = {for (final kind in FilmTagKind.values) kind: <TagStat>[]};
    for (final t in widget.stats) {
      final kind = tagKind(t.label);
      final search = kind == FilmTagKind.code && codeQuery.isNotEmpty
          ? codeQuery
          : q;
      if ((!_genresOnly || kind == FilmTagKind.genre) &&
          matchesTagSearch(t.label, search)) {
        groups[kind]!.add(t);
      }
    }
    final genres = groups[FilmTagKind.genre]!;
    final codes = groups[FilmTagKind.code]!;
    final other = groups[FilmTagKind.other]!;
    Widget heading(String label) => Padding(
      padding: const EdgeInsets.fromLTRB(4, 10, 4, 0),
      child: Text(label, style: Theme.of(context).textTheme.labelLarge),
    );
    final rows = <Widget>[
      if (genres.isNotEmpty) ...[
        heading('Thể loại'),
        for (final tag in genres) _tile(tag),
      ],
      if (codes.isNotEmpty || other.isNotEmpty) ...[
        heading('Tag chung'),
        if (codes.isNotEmpty) heading('Mã phim'),
        for (var start = 0; start < codes.length; start += 3)
          _codes(codes, start),
        if (other.isNotEmpty) heading('Tên diễn viên và tag khác'),
        for (final tag in other) _tile(tag),
      ],
    ];
    final size = MediaQuery.sizeOf(context);
    final bottomInset = MediaQuery.viewInsetsOf(context).bottom;
    final available = (size.height * 0.78 - bottomInset).clamp(220.0, 620.0);
    final many = widget.stats.length > 5;
    Widget note(String text) => Padding(
      padding: const EdgeInsets.symmetric(vertical: 24),
      child: Text(text, textAlign: TextAlign.center),
    );

    return SafeArea(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 560),
        child: SizedBox(
          height: many ? available + bottomInset : null,
          child: Padding(
            padding: EdgeInsets.fromLTRB(16, 4, 16, 16 + bottomInset),
            child: Column(
              mainAxisSize: many ? MainAxisSize.max : MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        'Lọc theo tag (${widget.stats.length})',
                        style: Theme.of(context).textTheme.titleMedium,
                      ),
                    ),
                    TextButton(
                      onPressed: widget.selectedTags.isEmpty
                          ? null
                          : () {
                              widget.onClear();
                              setState(() {});
                            },
                      child: const Text('Xoá lọc'),
                    ),
                  ],
                ),
                Wrap(
                  spacing: 6,
                  children: [
                    ChoiceChip(
                      label: const Text('Tất cả tag'),
                      selected: !_genresOnly,
                      onSelected: (_) => setState(() => _genresOnly = false),
                    ),
                    ChoiceChip(
                      label: const Text('Chỉ thể loại'),
                      selected: _genresOnly,
                      onSelected: (_) => setState(() => _genresOnly = true),
                    ),
                    if (widget.onManage != null)
                      TextButton(
                        onPressed: widget.onManage,
                        child: const Text('Kho tag'),
                      ),
                  ],
                ),
                const SizedBox(height: 8),
                ClearableField(
                  controller: _filterCtrl,
                  hint: _genresOnly ? 'Tìm thể loại…' : 'Tìm tag…',
                  prefixIcon: const Icon(Icons.search),
                  onChanged: (_) => setState(() {}),
                ),
                if (widget.stats.isEmpty)
                  note('Chưa có tag nào trong thư viện.')
                else if (rows.isEmpty)
                  note(
                    _genresOnly
                        ? 'Không tìm thấy thể loại phù hợp.'
                        : 'Không tìm thấy tag phù hợp.',
                  )
                else
                  Flexible(
                    fit: many ? FlexFit.tight : FlexFit.loose,
                    child: ListView.builder(
                      shrinkWrap: !many,
                      itemCount: rows.length,
                      itemBuilder: (_, i) => rows[i],
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
