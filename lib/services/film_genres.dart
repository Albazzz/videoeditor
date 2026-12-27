/// Genres are ordinary tags the app knows by name: nothing new is stored, so
/// older files, bookmarks and the computer read them like any other tag.
library;

/// Suggested genres, by group. A film may have several.
const kFilmGenres = <String, List<String>>{
  'Thể loại': [
    'Tình cảm',
    'Lãng mạn',
    'Tâm lý',
    'Hài',
    'Hành động',
    'Phiêu lưu',
    'Hình sự',
    'Trinh thám',
    'Bí ẩn',
    'Giật gân',
    'Kinh dị',
    'Viễn tưởng',
    'Kỳ ảo',
    'Võ thuật',
    'Kiếm hiệp',
    'Tiên hiệp',
    'Xuyên không',
    'Chiến tranh',
    'Lịch sử',
    'Âm nhạc',
    'Thể thao',
    'Hoạt hình',
    'Tài liệu',
    'Người lớn',
  ],
  'Bối cảnh': [
    'Hiện đại',
    'Cổ trang',
    'Cung đấu',
    'Gia đình',
    'Công sở',
    'Học đường',
    'Y khoa',
    'Pháp đình',
    'Quân đội',
    'Giải trí',
    'Nông thôn',
  ],
  'Dạng phim': ['Phim lẻ', 'Phim bộ', 'Phim ngắn', 'Chương trình'],
};

/// Other words for the same genre, as the AI or a site may write them.
const _sameGenre = <String, String>{
  'tình yêu': 'Tình cảm',
  'romance': 'Lãng mạn',
  'drama': 'Tâm lý',
  'chính kịch': 'Tâm lý',
  'hài hước': 'Hài',
  'hài kịch': 'Hài',
  'phim hài': 'Hài',
  'comedy': 'Hài',
  'action': 'Hành động',
  'adventure': 'Phiêu lưu',
  'tội phạm': 'Hình sự',
  'crime': 'Hình sự',
  'mystery': 'Bí ẩn',
  'thriller': 'Giật gân',
  'ly kỳ': 'Giật gân',
  'horror': 'Kinh dị',
  'ma': 'Kinh dị',
  'khoa học viễn tưởng': 'Viễn tưởng',
  'sci-fi': 'Viễn tưởng',
  'fantasy': 'Kỳ ảo',
  'huyền huyễn': 'Kỳ ảo',
  'thần thoại': 'Kỳ ảo',
  'cung đình': 'Cung đấu',
  'văn phòng': 'Công sở',
  'thanh xuân vườn trường': 'Học đường',
  'trường học': 'Học đường',
  'y học': 'Y khoa',
  'bệnh viện': 'Y khoa',
  'anime': 'Hoạt hình',
  'animation': 'Hoạt hình',
  'documentary': 'Tài liệu',
  'movie': 'Phim lẻ',
  'series': 'Phim bộ',
  'phim dài tập': 'Phim bộ',
};

final _known = {
  for (final names in kFilmGenres.values)
    for (final name in names) name.toLowerCase(): name,
};

/// The usual name of a genre written another way, or [raw] itself.
String canonicalGenre(String raw) {
  final key = raw.trim().toLowerCase();
  return _known[key] ?? _sameGenre[key] ?? raw.trim();
}

final _genreTerms = {
  for (final name in _known.values)
    name: [
      name,
      ..._sameGenre.keys.where((alias) => _sameGenre[alias] == name),
    ],
};

Iterable<String> genreSearchTerms(String tag) =>
    _genreTerms[canonicalGenre(tag)] ?? [tag];

final _vietnameseLetters = {
  for (final (plain, accented) in const [
    ('a', 'àáảãạăằắẳẵặâầấẩẫậ'),
    ('d', 'đ'),
    ('e', 'èéẻẽẹêềếểễệ'),
    ('i', 'ìíỉĩị'),
    ('o', 'òóỏõọôồốổỗộơờớởỡợ'),
    ('u', 'ùúủũụưừứửữự'),
    ('y', 'ỳýỷỹỵ'),
  ])
    for (final code in accented.codeUnits) code: plain,
};

String foldFilmSearch(String text) =>
    text.toLowerCase().replaceAllMapped(RegExp(r'[à-ỹ]|[\u0300-\u036f]'), (m) {
      final char = m[0]!;
      final code = char.codeUnitAt(0);
      if (code >= 0x0300 && code <= 0x036f) return '';
      return _vietnameseLetters[code] ?? char;
    });

bool matchesTagSearch(String label, String foldedQuery) => genreSearchTerms(
  label,
).any((term) => foldFilmSearch(term).contains(foldedQuery));

/// Extracts known genres from the genre part of a summary, including prose.
Iterable<String> genresInSummary(String text) sync* {
  final normalized =
      ' ${foldFilmSearch(text).replaceAll(RegExp(r'[^a-z0-9]+'), ' ')} ';
  for (final MapEntry(key: genre, value: terms) in _genreTerms.entries) {
    if (terms.any((term) {
      final words = foldFilmSearch(term).replaceAll('-', ' ');
      return words.length > 2 && normalized.contains(' $words ');
    })) {
      yield genre;
    }
  }
}

/// What a tag is about, for grouping them on screen.
enum FilmTagKind { genre, code, other }

final _code = RegExp(r'^[A-Z]{2,6}$');
final _fullCode = RegExp(r'^([A-Za-z]{2,6})([-_\s]?)\d{3,5}$');
const _ignoredCodePrefixes = {
  'MP',
  'MKV',
  'H264',
  'H265',
  'X264',
  'X265',
  'AVC',
  'HEVC',
  'AAC',
  'UTF',
  'HTTP',
  'HTTPS',
  'VP',
  'AV',
  'HD',
  'FHD',
  'UHD',
  'EP',
  'CH',
};

/// Uses the letters of a standalone film code as its tag, e.g. ABC-121 → ABC.
/// Ordinary tags are returned as written, and technical codes yield ''.
String normalizeMovieCodeTag(String tag) {
  final match = _fullCode.firstMatch(tag);
  if (match == null) return tag;
  final prefix = match.group(1)!.toUpperCase();
  return _ignoredCodePrefixes.contains(prefix) ? '' : prefix;
}

/// [custom]: genres the user added, in any case.
FilmTagKind filmTagKind(String tag, {Iterable<String> custom = const []}) {
  final key = tag.trim().toLowerCase();
  if (_known.containsKey(key) ||
      _sameGenre.containsKey(key) ||
      custom.any((g) => g.toLowerCase() == key)) {
    return FilmTagKind.genre;
  }
  final label = tag.trim();
  if (_code.hasMatch(label)) return FilmTagKind.code;
  final full = _fullCode.firstMatch(label);
  if (full != null &&
      (full.group(2)!.isNotEmpty || _code.hasMatch(full.group(1)!)) &&
      normalizeMovieCodeTag(label).isNotEmpty) {
    return FilmTagKind.code;
  }
  return FilmTagKind.other;
}

String filmTagKey(String tag) {
  final label = canonicalGenre(tag.trim());
  return (filmTagKind(label) == FilmTagKind.code
          ? normalizeMovieCodeTag(label)
          : label)
      .toLowerCase();
}

/// A manual edit removes tags from future automatic suggestions for this film.
Set<String> excludedFilmTags(
  Iterable<String> before,
  Iterable<String> after,
  Iterable<String> previouslyExcluded,
) {
  final kept = after.map(filmTagKey).toSet();
  return {...previouslyExcluded, ...before.map(filmTagKey)}.difference(kept);
}

Iterable<String> withoutExcludedFilmTags(
  Iterable<String> tags,
  Set<String> excluded,
) => excluded.isEmpty
    ? tags
    : tags.where((tag) => !excluded.contains(filmTagKey(tag)));

/// Genres first, then the rest, each in the order they were given.
List<String> genresFirst(
  Iterable<String> tags, {
  Iterable<String> custom = const [],
}) => [
  for (final t in tags)
    if (filmTagKind(t, custom: custom) == FilmTagKind.genre) t,
  for (final t in tags)
    if (filmTagKind(t, custom: custom) != FilmTagKind.genre) t,
];
