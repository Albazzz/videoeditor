import 'package:flutter_test/flutter_test.dart';
import 'package:video/models/cue.dart';
import 'package:video/services/bookmarks.dart';
import 'package:video/services/saved_library.dart';
import 'package:video/services/subtitle_store.dart';
import 'package:video/services/web_navigation.dart';

void main() {
  SubsInfo sub(String id, String page, {int day = 1}) => SubsInfo.of(
    SavedSubs(
      id: id,
      title: 'Bộ $id',
      page: page,
      language: 'ja',
      updated: DateTime(2026, 12, day),
      cues: const [Cue(start: 0, end: 1, text: 'Chào')],
      covered: const [(0, 1)],
    ),
  );

  test(
    'one row per saved page keeps all subtitle sets and the saved folder',
    () {
      final saved = Bookmark(
        url: 'https://example.org/watch',
        title: 'Tên đã lưu',
        added: DateTime(2026, 12, 1),
        folder: 'Phim',
      );
      final entries = mergeSavedLibrary(
        [saved],
        [
          sub('episode-1', '${saved.url}#one'),
          sub('episode-2', '${saved.url}#two', day: 2),
          sub('other', 'https://example.org/watch?episode=3'),
        ],
        {'episode-1': 'Thư mục cũ', 'other': 'Khác'},
      );
      expect(entries, hasLength(2));
      final merged = entries.singleWhere((e) => e.bookmark != null);
      expect(merged.subtitles.map((s) => s.id), ['episode-2', 'episode-1']);
      expect(merged.title, 'Tên đã lưu');
      expect(merged.folder, 'Phim');
      expect(merged.matches('Phim Bộ episode-1'), isTrue);
      expect(entries.singleWhere((e) => e.bookmark == null).folder, 'Khác');
    },
  );

  test('pages without subtitles and imported files remain independent', () {
    final saved = Bookmark(
      url: 'https://example.org/page',
      title: 'Trang',
      added: DateTime(2026),
      folder: '',
    );
    final entries = mergeSavedLibrary(
      [saved],
      [sub('file-a', ''), sub('file-b', '')],
      {},
    );
    expect(entries, hasLength(3));
    expect(entries.map((e) => e.id).toSet(), hasLength(3));
    expect(entries.singleWhere((e) => e.bookmark != null).subtitles, isEmpty);
  });

  test(
    'web navigation rejects app intents and keeps browser resources working',
    () {
      for (final url in [
        'intent://watch#Intent;scheme=video;end',
        'market://details?id=app',
        'youtube://watch?v=1',
        'tel:123',
        'mailto:test@example.org',
        'file:///private/data',
        'https-not-web://example.org',
      ]) {
        expect(isInAppNavigation(Uri.parse(url)), isFalse, reason: url);
      }
      for (final url in [
        'https://example.org',
        'http://example.org',
        'about:blank',
        'about:srcdoc',
        'blob:https://example.org/video',
        'data:text/html,test',
        'javascript:void(0)',
      ]) {
        expect(isInAppNavigation(Uri.parse(url)), isTrue, reason: url);
      }
      expect(isInAppNavigation(null), isFalse);
      expect(isInAppNavigation(Uri.parse('about:external')), isFalse);
    },
  );
}
