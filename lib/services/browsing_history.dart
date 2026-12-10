import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// One visit to a page.
class HistoryEntry {
  const HistoryEntry({
    required this.url,
    required this.title,
    required this.time,
  });
  final String url, title;
  final DateTime time;

  String get host => Uri.tryParse(url)?.host ?? url;

  HistoryEntry copyWith({String? title, DateTime? time}) => HistoryEntry(
    url: url,
    title: title ?? this.title,
    time: time ?? this.time,
  );

  Map<String, Object?> toJson() => {
    'u': url,
    't': title,
    'at': time.millisecondsSinceEpoch,
  };

  static HistoryEntry? fromJson(Object? j) {
    if (j is! Map) return null;
    final url = '${j['u'] ?? ''}';
    if (url.isEmpty) return null;
    return HistoryEntry(
      url: url,
      title: '${j['t'] ?? ''}',
      time: DateTime.fromMillisecondsSinceEpoch(
        (j['at'] as num?)?.toInt() ?? 0,
      ),
    );
  }

  bool matches(String query) {
    final q = query.trim().toLowerCase();
    return q.isEmpty ||
        title.toLowerCase().contains(q) ||
        url.toLowerCase().contains(q);
  }
}

/// Every page opened in the browser, newest first, kept on the phone
/// across launches (a tab's own back list ends with the app).
class BrowsingHistory {
  BrowsingHistory({File? file}) : _fileOverride = file;
  static final instance = BrowsingHistory();

  /// The most kept; the oldest go first.
  static const limit = 5000;

  final File? _fileOverride;
  final entries = ValueNotifier<List<HistoryEntry>>(const []);
  Future<void>? _loading;
  Timer? _soon;

  Future<File?> _file() async {
    final f = _fileOverride;
    if (f != null) return f;
    try {
      final dir = await getApplicationSupportDirectory();
      return File(p.join(dir.path, 'browsing_history.json'));
    } catch (_) {
      return null;
    }
  }

  Future<void> load() => _loading ??= () async {
    final f = await _file();
    if (f == null || !await f.exists()) return;
    try {
      final data = jsonDecode(await f.readAsString());
      entries.value = List.unmodifiable([
        for (final j in data as List) ?HistoryEntry.fromJson(j),
      ]);
    } catch (_) {}
  }();

  static bool _worthKeeping(String url) {
    final u = Uri.tryParse(url);
    return u != null && (u.isScheme('http') || u.isScheme('https'));
  }

  /// A page was opened (or a site moved to another address in place).
  Future<void> add(String url, {String title = ''}) async {
    if (!_worthKeeping(url)) return;
    await load();
    final list = List.of(entries.value);
    final now = DateTime.now();
    if (list.isNotEmpty && list.first.url == url) {
      // Reloads and title changes are the same visit.
      list[0] = list.first.copyWith(
        title: title.isEmpty ? null : title,
        time: now,
      );
    } else {
      list.insert(0, HistoryEntry(url: url, title: title, time: now));
      if (list.length > limit) list.removeRange(limit, list.length);
    }
    entries.value = List.unmodifiable(list);
    _saveSoon();
  }

  /// The page at [url] got its title.
  Future<void> setTitle(String url, String title) async {
    if (title.isEmpty || !_worthKeeping(url)) return;
    await load();
    final list = List.of(entries.value);
    final i = list.indexWhere((e) => e.url == url);
    if (i < 0 || i > 20 || list[i].title == title) return;
    list[i] = list[i].copyWith(title: title);
    entries.value = List.unmodifiable(list);
    _saveSoon();
  }

  Future<void> remove(HistoryEntry entry) async {
    await load();
    entries.value = List.unmodifiable(
      entries.value.where((e) => !identical(e, entry)),
    );
    _saveSoon();
  }

  Future<void> clear() async {
    await load();
    entries.value = const [];
    await flush();
  }

  void _saveSoon() {
    _soon?.cancel();
    _soon = Timer(const Duration(seconds: 2), () => unawaited(flush()));
  }

  Future<void> _writing = Future.value();

  /// Writes now (tests; the app writes a moment after each visit).
  Future<void> flush() {
    _soon?.cancel();
    _soon = null;
    final snapshot = entries.value;
    return _writing = _writing.then((_) async {
      final f = await _file();
      if (f == null) return;
      try {
        await f.parent.create(recursive: true);
        final tmp = File('${f.path}.tmp');
        await tmp.writeAsString(
          jsonEncode([for (final e in snapshot) e.toJson()]),
        );
        await tmp.rename(f.path);
      } catch (_) {}
    });
  }
}

/// The tabs open when the app was closed, to open them again.
class SavedTabs {
  static const key = 'openTabs';

  static String encode(List<(String, String)> tabs, int selected) =>
      jsonEncode({
        'selected': selected,
        'tabs': [
          for (final (url, title) in tabs) {'u': url, 't': title},
        ],
      });

  /// (tabs as (url, title), selected index), or null when nothing usable.
  static (List<(String, String)>, int)? decode(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    try {
      final data = jsonDecode(raw) as Map;
      final tabs = <(String, String)>[
        for (final t in data['tabs'] as List)
          if (BrowsingHistory._worthKeeping('${(t as Map)['u']}'))
            ('${t['u']}', '${t['t'] ?? ''}'),
      ];
      if (tabs.isEmpty) return null;
      final selected = ((data['selected'] as num?)?.toInt() ?? 0).clamp(
        0,
        tabs.length - 1,
      );
      return (tabs, selected);
    } catch (_) {
      return null;
    }
  }
}
