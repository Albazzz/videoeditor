import 'dart:async';

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

typedef MakeRow = Widget Function();

class MediaRows {
  MediaRows([List<MakeRow> initial = const []]) : builders = [...initial];
  final List<MakeRow> builders;
  final cards = <int>{};
  void add(MakeRow row) => builders.add(row);
  void card(MakeRow row) {
    cards.add(builders.length);
    add(row);
  }
}

class GridCard extends InheritedWidget {
  const GridCard({super.key, required super.child});
  static bool of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<GridCard>() != null;
  @override
  bool updateShouldNotify(GridCard oldWidget) => false;
}

/// Whether cards show their picture (cover image). Off gives a compact
/// card with just the badges, name and details; kept for every list.
final showPictures = ValueNotifier<bool>(true);
bool _picturesLoaded = false;

/// Height of a card's top strip when [showPictures] is off.
const kNoPictureBarHeight = 44.0;

Future<void> loadShowPictures() async {
  if (_picturesLoaded) return;
  _picturesLoaded = true;
  final prefs = await SharedPreferences.getInstance();
  final v = prefs.getBool('showPictures');
  if (v != null) showPictures.value = v;
}

Future<void> toggleShowPictures() async {
  _picturesLoaded = true;
  showPictures.value = !showPictures.value;
  final prefs = await SharedPreferences.getInstance();
  await prefs.setBool('showPictures', showPictures.value);
}

class MediaBrowser extends StatefulWidget {
  const MediaBrowser({
    super.key,
    required this.screen,
    this.rows,
    this.controller,
    this.headers = const [],
    this.itemCount = 0,
    this.itemBuilder,
    this.bottom = 20,
    this.fitCardHeight = false,
  });
  final String screen;
  final MediaRows? rows;
  final List<Widget> headers;
  final int itemCount;
  final IndexedWidgetBuilder? itemBuilder;
  final ScrollController? controller;
  final double bottom;
  final bool fitCardHeight;
  @override
  State<MediaBrowser> createState() => _MediaBrowserState();
}

class _MediaBrowserState extends State<MediaBrowser> {
  bool grid = true, touched = false;
  String get pref => 'grid.${widget.screen}';
  @override
  void initState() {
    super.initState();
    showPictures.addListener(_picturesChanged);
    unawaited(loadShowPictures());
    SharedPreferences.getInstance().then((prefs) {
      if (mounted && !touched && prefs.getBool(pref) == false) {
        setState(() => grid = false);
      }
    });
  }

  void _picturesChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    showPictures.removeListener(_picturesChanged);
    super.dispose();
  }

  Future<void> toggle() async {
    final mode = !grid;
    setState(() {
      grid = mode;
      touched = true;
    });
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(pref, mode);
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) {
      final cols = box.maxWidth >= 1000
          ? 4
          : box.maxWidth >= 600
          ? 3
          : 2;
      final width = (box.maxWidth - 24 - (cols - 1) * 10) / cols;
      final scale = MediaQuery.textScalerOf(context).scale(14) / 14;
      final rows = widget.rows;
      final count = rows?.builders.length ?? widget.itemCount;
      Widget item(BuildContext c, int i) =>
          rows == null ? widget.itemBuilder!(c, i) : rows.builders[i]();
      final slivers = <Widget>[
        SliverToBoxAdapter(
          child: Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              TextButton.icon(
                onPressed: toggleShowPictures,
                icon: Icon(
                  showPictures.value
                      ? Icons.hide_image_outlined
                      : Icons.image_outlined,
                  size: 19,
                ),
                label: Text(showPictures.value ? 'Ẩn ảnh' : 'Hiện ảnh'),
              ),
              TextButton.icon(
                onPressed: toggle,
                icon: Icon(
                  grid ? Icons.view_list_outlined : Icons.grid_view_outlined,
                  size: 19,
                ),
                label: Text(grid ? 'Danh sách' : 'Lưới'),
              ),
              const SizedBox(width: 8),
            ],
          ),
        ),
        if (widget.headers.isNotEmpty)
          SliverList.list(children: widget.headers),
      ];
      for (int i = 0; i < count;) {
        final start = i;
        final cards = grid && (rows == null || rows.cards.contains(start));
        do {
          i++;
        } while (i < count &&
            cards == (grid && (rows == null || rows.cards.contains(i))));
        if (cards) {
          final length = i - start;
          slivers.add(
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
              sliver: widget.fitCardHeight
                  ? SliverList.builder(
                      itemCount: (length + cols - 1) ~/ cols,
                      itemBuilder: (context, row) => Padding(
                        padding: EdgeInsets.only(
                          bottom: (row + 1) * cols < length ? 10 : 0,
                        ),
                        child: IntrinsicHeight(
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              for (var col = 0; col < cols; col++) ...[
                                if (col > 0) const SizedBox(width: 10),
                                Expanded(
                                  child: row * cols + col < length
                                      ? GridCard(
                                          child: item(
                                            context,
                                            start + row * cols + col,
                                          ),
                                        )
                                      : const SizedBox.shrink(),
                                ),
                              ],
                            ],
                          ),
                        ),
                      ),
                    )
                  : SliverGrid.builder(
                      gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                        crossAxisCount: cols,
                        mainAxisSpacing: 10,
                        crossAxisSpacing: 10,
                        mainAxisExtent:
                            (showPictures.value
                                ? width * 9 / 16
                                : kNoPictureBarHeight) +
                            80 * scale.clamp(1, 3) +
                            48,
                      ),
                      itemCount: i - start,
                      itemBuilder: (c, j) =>
                          GridCard(child: item(c, start + j)),
                    ),
            ),
          );
        } else {
          slivers.add(
            SliverList.builder(
              itemCount: i - start,
              itemBuilder: (c, j) => item(c, start + j),
            ),
          );
        }
      }
      return CustomScrollView(
        controller: widget.controller,
        physics: const AlwaysScrollableScrollPhysics(),
        slivers: [
          ...slivers,
          SliverToBoxAdapter(child: SizedBox(height: widget.bottom)),
        ],
      );
    },
  );
}

class MediaBadge extends StatelessWidget {
  const MediaBadge(this.label, {super.key});
  final String label;
  @override
  Widget build(BuildContext context) => DecoratedBox(
    decoration: BoxDecoration(
      color: Colors.black87,
      borderRadius: BorderRadius.circular(5),
    ),
    child: Padding(
      padding: const EdgeInsets.symmetric(vertical: 2, horizontal: 5),
      child: Text(
        label,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: const TextStyle(
          color: Colors.white,
          fontSize: 11,
          fontWeight: FontWeight.w600,
        ),
      ),
    ),
  );
}
