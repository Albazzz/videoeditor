import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

import '../services/browsing_history.dart';
import 'common.dart';

/// What was picked in the history: a step in this tab's own back/forward
/// list (kept as the native item, so the forward stack survives), or a
/// page from the history kept across launches.
class HistoryChoice {
  const HistoryChoice.step(WebHistoryItem this.item)
    : url = null,
      newTab = false;
  const HistoryChoice.page(String this.url, {this.newTab = false})
    : item = null;
  final WebHistoryItem? item;
  final String? url;
  final bool newTab;
}

Future<HistoryChoice?> showBrowserHistory(
  BuildContext context,
  WebHistory history,
) => showModalBottomSheet<HistoryChoice>(
  context: context,
  showDragHandle: true,
  isScrollControlled: true,
  builder: (context) => SafeArea(
    child: SizedBox(
      height: MediaQuery.sizeOf(context).height * 0.8,
      child: DefaultTabController(
        length: 2,
        initialIndex: (history.list?.length ?? 0) > 1 ? 0 : 1,
        child: Column(
          children: [
            const TabBar(
              tabs: [
                Tab(text: 'Tab này'),
                Tab(text: 'Tất cả'),
              ],
            ),
            Expanded(
              child: TabBarView(
                children: [_TabSteps(history), const _AllHistory()],
              ),
            ),
          ],
        ),
      ),
    ),
  ),
);

class _TabSteps extends StatelessWidget {
  const _TabSteps(this.history);
  final WebHistory history;

  @override
  Widget build(BuildContext context) {
    final items = history.list ?? <WebHistoryItem>[];
    final current = history.currentIndex;
    if (items.isEmpty) {
      return const Center(child: Text('Tab này chưa có lịch sử'));
    }
    return ListView.builder(
      itemCount: items.length,
      itemBuilder: (context, row) {
        final index = items.length - row - 1;
        final item = items[index];
        final isCurrent = index == current;
        final forward = current != null && index > current;
        final url = item.url?.toString() ?? '';
        return ListTile(
          selected: isCurrent,
          leading: Icon(
            isCurrent
                ? Icons.radio_button_checked
                : forward
                ? Icons.arrow_forward
                : Icons.arrow_back,
          ),
          title: Text(
            item.title?.isNotEmpty == true ? item.title! : url,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          subtitle: Text(url, maxLines: 1, overflow: TextOverflow.ellipsis),
          trailing: isCurrent ? const Text('Hiện tại') : null,
          onTap: () => Navigator.pop(context, HistoryChoice.step(item)),
        );
      },
    );
  }
}

class _AllHistory extends StatefulWidget {
  const _AllHistory();

  @override
  State<_AllHistory> createState() => _AllHistoryState();
}

class _AllHistoryState extends State<_AllHistory> {
  final _search = TextEditingController();
  String _query = '';
  final history = BrowsingHistory.instance;

  @override
  void initState() {
    super.initState();
    history.load();
  }

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  static String _day(DateTime d) {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final that = DateTime(d.year, d.month, d.day);
    final days = today.difference(that).inDays;
    if (days == 0) return 'Hôm nay';
    if (days == 1) return 'Hôm qua';
    return '${d.day}/${d.month}/${d.year}';
  }

  static String _time(DateTime d) =>
      '${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}';

  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
    valueListenable: history.entries,
    builder: (context, all, _) {
      final shown = all.where((e) => e.matches(_query)).toList();
      return Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 8, 0),
            child: Row(
              children: [
                Expanded(
                  child: ClearableField(
                    controller: _search,
                    hint: 'Tìm trong lịch sử',
                    prefixIcon: const Icon(Icons.search),
                    onChanged: (v) => setState(() => _query = v),
                  ),
                ),
                IconButton(
                  tooltip: 'Xoá toàn bộ lịch sử',
                  icon: const Icon(Icons.delete_sweep_outlined),
                  onPressed: all.isEmpty
                      ? null
                      : () async {
                          if (await confirmMany(
                            context,
                            'Xoá toàn bộ lịch sử?',
                            'Xoá ${all.length} trang đã mở. Trang đã lưu và '
                                'phụ đề không bị ảnh hưởng.',
                          )) {
                            await history.clear();
                          }
                        },
                ),
              ],
            ),
          ),
          const Padding(
            padding: EdgeInsets.fromLTRB(16, 4, 16, 0),
            child: Text(
              'Bấm để mở ở tab này · giữ lâu để mở tab mới',
              style: TextStyle(fontSize: 12),
            ),
          ),
          Expanded(
            child: shown.isEmpty
                ? Center(
                    child: Text(
                      all.isEmpty ? 'Chưa có lịch sử' : 'Không tìm thấy trang',
                    ),
                  )
                : ListView.builder(
                    itemCount: shown.length,
                    itemBuilder: (context, i) {
                      final e = shown[i];
                      final header =
                          i == 0 || _day(shown[i - 1].time) != _day(e.time);
                      final tile = ListTile(
                        dense: true,
                        title: Text(
                          e.title.isEmpty ? e.host : e.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        subtitle: Text(
                          '${_time(e.time)} · ${e.host}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        trailing: IconButton(
                          tooltip: 'Xoá khỏi lịch sử',
                          icon: const Icon(Icons.close, size: 18),
                          onPressed: () => history.remove(e),
                        ),
                        onTap: () =>
                            Navigator.pop(context, HistoryChoice.page(e.url)),
                        onLongPress: () => Navigator.pop(
                          context,
                          HistoryChoice.page(e.url, newTab: true),
                        ),
                      );
                      if (!header) return tile;
                      return Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Padding(
                            padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
                            child: Text(
                              _day(e.time),
                              style: Theme.of(context).textTheme.labelLarge,
                            ),
                          ),
                          tile,
                        ],
                      );
                    },
                  ),
          ),
        ],
      );
    },
  );
}
