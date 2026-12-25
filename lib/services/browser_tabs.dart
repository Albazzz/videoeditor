import 'package:flutter/foundation.dart';

/// A tab's identity survives navigation and changes to its position in the list.
class BrowserTab {
  BrowserTab(this.id, this.initialUrl, {this.windowId}) : url = initialUrl;

  final int id;

  /// Where its web view starts: the page it was on when it was put to sleep.
  String initialUrl;
  int? windowId;
  String url;
  String title = '';
  bool canGoBack = false;

  /// Opened again from last time: its first load is not a new visit.
  bool restored = false;

  /// Its web view is given up to save memory; the page loads again when
  /// the tab is opened. One still [waiting] to begin its film loads by
  /// itself once there is room.
  void sleep({bool waiting = false}) {
    initialUrl = url;
    windowId = null;
    canGoBack = false;
    restored = !waiting;
  }

  String get label => title.isNotEmpty ? title : Uri.tryParse(url)?.host ?? url;
}

/// Which tabs keep a live web view. Each one is a whole browser process on a
/// phone; past [limit] the tab not looked at for longest sleeps, first those
/// whose film is already being made (that work goes on without the page),
/// last those opened to begin one.
class LiveTabs {
  LiveTabs({this.limit = 4});
  final int limit;
  final _recent = <int>[];
  final _live = <int>{};

  bool isLive(int id) => _live.contains(id);

  /// Call for every build; [busyElsewhere] tells that a tab's page is no
  /// longer needed by its film, [waiting] that the film has yet to begin.
  void plan(
    List<BrowserTab> tabs,
    int selected, {
    required bool Function(int id) busyElsewhere,
    bool Function(BrowserTab tab)? waiting,
  }) {
    int rank(int id) => busyElsewhere(id)
        ? 0
        : waiting?.call(tabs.firstWhere((t) => t.id == id)) ?? false
        ? 2
        : 1;
    final byId = {for (final t in tabs) t.id: t};
    _recent.removeWhere((id) => !byId.containsKey(id));
    _live.removeWhere((id) => !byId.containsKey(id));
    _recent
      ..remove(selected)
      ..insert(0, selected);
    _live.add(selected);
    int age(int id) {
      final at = _recent.indexOf(id);
      return at < 0 ? _recent.length : at;
    }

    bool sleepOne({required bool onlyBusy}) {
      final all =
          [
            for (final id in _live)
              if (id != selected && (!onlyBusy || busyElsewhere(id))) id,
          ]..sort((a, b) {
            final byRank = rank(a).compareTo(rank(b));
            return byRank != 0 ? byRank : age(b).compareTo(age(a));
          });
      if (all.isEmpty) return false;
      final id = all.first;
      final isWaiting = rank(id) == 2;
      _live.remove(id);
      byId[id]!.sleep(waiting: isWaiting);
      return true;
    }

    // A window opened by a page exists already and cannot wait.
    for (final t in tabs) {
      if (t.windowId != null) _live.add(t.id);
    }
    while (_live.length > limit) {
      if (!sleepOne(onlyBusy: false)) break;
    }
    // Pages opened in the background take the places that are free.
    for (final t in tabs) {
      if (_live.contains(t.id) || t.restored) continue;
      if (_live.length >= limit && !sleepOne(onlyBusy: true)) break;
      _live.add(t.id);
    }
  }
}

/// Each tab owns a WebView and therefore its own native back/forward stack.
class BrowserTabs extends ChangeNotifier {
  BrowserTabs({required this.homeUrl}) {
    add();
  }

  final String homeUrl;
  final _tabs = <BrowserTab>[];
  int _nextId = 0;
  int _selectedId = 0;

  List<BrowserTab> get tabs => List.unmodifiable(_tabs);
  BrowserTab get selected => _tabs.firstWhere((t) => t.id == _selectedId);
  int get selectedIndex => _tabs.indexOf(selected);

  BrowserTab add({String? url, int? windowId, bool select = true}) {
    final tab = BrowserTab(_nextId++, url ?? homeUrl, windowId: windowId);
    _tabs.add(tab);
    if (select || _tabs.length == 1) _selectedId = tab.id;
    notifyListeners();
    return tab;
  }

  /// Replaces the tabs with those open when the app was last closed.
  void restore(List<(String, String)> saved, int selected) {
    if (saved.isEmpty) return;
    _tabs.clear();
    for (final (url, title) in saved) {
      _tabs.add(
        BrowserTab(_nextId++, url)
          ..title = title
          ..restored = true,
      );
    }
    _selectedId = _tabs[selected.clamp(0, _tabs.length - 1)].id;
    notifyListeners();
  }

  void select(int id) {
    if (id == _selectedId || !_tabs.any((t) => t.id == id)) return;
    _selectedId = id;
    notifyListeners();
  }

  void close(int id) {
    final index = _tabs.indexWhere((t) => t.id == id);
    if (index < 0) return;
    _tabs.removeAt(index);
    if (_tabs.isEmpty) {
      add();
      return;
    }
    if (_selectedId == id) {
      _selectedId = _tabs[index < _tabs.length ? index : index - 1].id;
    }
    notifyListeners();
  }

  void update(int id, {String? url, String? title, bool? canGoBack}) {
    final tab = _tabs.where((t) => t.id == id).firstOrNull;
    if (tab == null) return;
    if ((url == null || tab.url == url) &&
        (title == null || tab.title == title) &&
        (canGoBack == null || tab.canGoBack == canGoBack)) {
      return;
    }
    if (url != null) tab.url = url;
    if (title != null) tab.title = title;
    if (canGoBack != null) tab.canGoBack = canGoBack;
    notifyListeners();
  }
}
