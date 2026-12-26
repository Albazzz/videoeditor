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

/// What a tag is about, for grouping them on screen.
enum FilmTagKind { genre, code, other }

final _code = RegExp(r'^[A-Z]{2,6}$');

/// [custom]: genres the user added, in any case.
FilmTagKind filmTagKind(String tag, {Iterable<String> custom = const []}) {
  final key = tag.trim().toLowerCase();
  if (_known.containsKey(key) ||
      _sameGenre.containsKey(key) ||
      custom.any((g) => g.toLowerCase() == key)) {
    return FilmTagKind.genre;
  }
  return _code.hasMatch(tag.trim()) ? FilmTagKind.code : FilmTagKind.other;
}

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
