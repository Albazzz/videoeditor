import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../models/cue.dart';
import 'film_genres.dart';
import 'openrouter_translator.dart';
import 'subtitle_session.dart';
import 'app_log.dart';
import 'open_page.dart';
import 'serial_queue.dart';

/// Joins overlapping or touching ranges and sorts them.
List<(double, double)> mergeRanges(
  List<(double, double)> ranges, {
  double gapTolerance = 1,
}) {
  final sorted = ranges.where((r) => r.$2 > r.$1).toList()
    ..sort((a, b) => a.$1.compareTo(b.$1));
  final out = <(double, double)>[];
  for (final r in sorted) {
    if (out.isNotEmpty && r.$1 <= out.last.$2 + gapTolerance) {
      final last = out.removeLast();
      out.add((last.$1, r.$2 > last.$2 ? r.$2 : last.$2));
    } else {
      out.add(r);
    }
  }
  return out;
}

/// Seconds of video that have been listened to.
double coveredSeconds(List<(double, double)> ranges) =>
    mergeRanges(ranges).fold(0.0, (sum, r) => sum + r.$2 - r.$1);

/// True when the listened ranges span the whole video. [reachedEnd] means
/// the audio ran out, for when the length of the video is unknown.
bool coversWholeVideo(
  List<(double, double)> ranges,
  double duration, {
  bool reachedEnd = false,
  bool strict = false,
}) {
  final merged = mergeRanges(ranges, gapTolerance: strict ? .06 : 1);
  if (merged.length != 1 || merged.first.$1 > (strict ? .06 : 3)) return false;
  if (duration > 0) return merged.first.$2 >= duration - (strict ? .06 : 15);
  return reachedEnd;
}

/// A page title reduced to its words, for comparing
/// ("▶ Tập 2 | Phim" → "tập 2 phim").
String titleKey(String title) => title
    .toLowerCase()
    .split(RegExp(r'[^\p{L}\p{N}]+', unicode: true))
    .where((w) => w.isNotEmpty)
    .join(' ');

const _genericMediaNames = {
  'master',
  'index',
  'playlist',
  'chunklist',
  'video',
  'stream',
  'media',
  'manifest',
  'out',
  'play',
  'hls',
  'dash',
};

const _identityQueryKeys = {
  'ep',
  'episode',
  'e',
  'id',
  'v',
  'vid',
  'video',
  'part',
  'p',
  'clip',
  'item',
  'movie',
  'film',
};

bool _looksOpaqueSegment(String s) {
  if (s.length >= 20 && RegExp(r'^[0-9a-fA-F]+$').hasMatch(s)) return true;
  if (s.length >= 24 &&
      RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(s) &&
      !s.contains('ep')) {
    return true;
  }
  return false;
}

String _stripQualityTag(String s) => s
    .replaceAll(
      RegExp(
        r'(?:^|[_-])(?:\d{3,4}p|[24]k|uhd|fhd|hd|sd|auto)(?=$|[_-])',
        caseSensitive: false,
      ),
      '',
    )
    .toLowerCase();

/// True when two HTTP media URLs clearly identify different videos/episodes
/// (for instance `ep1.m3u8` vs `ep2.m3u8` or `?id=1` vs `?id=2`), rather than
/// two signed/CDN addresses or qualities of the same video.
bool differentMediaSource(String a, String b) {
  if (a.isEmpty || b.isEmpty || a == b) return false;
  final ua = Uri.tryParse(a), ub = Uri.tryParse(b);
  if (ua == null || ub == null) return false;
  if (!(ua.isScheme('http') || ua.isScheme('https')) ||
      !(ub.isScheme('http') || ub.isScheme('https'))) {
    return false;
  }
  for (final key in _identityQueryKeys) {
    final va = ua.queryParameters[key];
    final vb = ub.queryParameters[key];
    if (va != null &&
        vb != null &&
        va.isNotEmpty &&
        vb.isNotEmpty &&
        va != vb) {
      return true;
    }
  }
  final segA = [
    for (final s in ua.pathSegments)
      if (s.isNotEmpty) s,
  ];
  final segB = [
    for (final s in ub.pathSegments)
      if (s.isNotEmpty) s,
  ];
  if (segA.isEmpty || segB.isEmpty) return false;
  String stem(String name) {
    final dot = name.lastIndexOf('.');
    return (dot > 0 ? name.substring(0, dot) : name).toLowerCase();
  }

  final rawLastA = stem(segA.last), rawLastB = stem(segB.last);
  final lastA = _stripQualityTag(rawLastA), lastB = _stripQualityTag(rawLastB);
  if (!_genericMediaNames.contains(rawLastA) &&
      !_genericMediaNames.contains(rawLastB) &&
      !_looksOpaqueSegment(rawLastA) &&
      !_looksOpaqueSegment(rawLastB) &&
      lastA.isNotEmpty &&
      lastB.isNotEmpty &&
      lastA != lastB) {
    return true;
  }
  if (segA.length == segB.length) {
    for (var i = 0; i < segA.length - 1; i++) {
      final rawA = segA[i].toLowerCase(), rawB = segB[i].toLowerCase();
      final sa = _stripQualityTag(rawA), sb = _stripQualityTag(rawB);
      if (sa.isEmpty && sb.isEmpty) continue;
      if (rawA != rawB &&
          !_looksOpaqueSegment(rawA) &&
          !_looksOpaqueSegment(rawB)) {
        return true;
      }
    }
  }
  return false;
}

/// Whether a video seen now is the film that other subtitles (or running
/// work) belong to, although its address changed (pages sign their links
/// anew on every visit): the same page, the same length and, when both
/// are known, the same page title. Episodes of a series often share a
/// page address (#/tap-2, or none at all) and a length within seconds,
/// never a title; without titles the lengths must agree more closely.
bool sameFilm({
  required String page,
  required double duration,
  String title = '',
  String source = '',
  required String otherPage,
  required double otherDuration,
  String otherTitle = '',
  String otherSource = '',
}) {
  if (SubtitleStore.pageKey(page) != SubtitleStore.pageKey(otherPage)) {
    return false;
  }
  if (differentMediaSource(source, otherSource)) {
    return false;
  }
  if (isMediaPage(page)) {
    return duration <= 0 ||
        otherDuration <= 0 ||
        (duration - otherDuration).abs() <= 5;
  }
  final a = titleKey(title), b = titleKey(otherTitle);
  final titled = a.isNotEmpty && b.isNotEmpty;
  if (titled && a != b) return false;
  if (duration <= 0 || otherDuration <= 0) {
    return titled && a == b;
  }
  return (duration - otherDuration).abs() <= (titled ? 2 : 1);
}

/// What lists show of an entry: [SavedSubs] and [SubsInfo] both have it.
abstract class SubsHeader {
  String get id;
  String get title;
  String get page;
  DateTime get updated;
}

/// An entry without its lines: what lists need, read from a small file
/// next to the entry instead of unpacking every film's subtitles.
class SubsInfo implements SubsHeader {
  const SubsInfo({
    required this.id,
    required this.title,
    required this.page,
    required this.source,
    required this.language,
    required this.updated,
    required this.lines,
    required this.untranslated,
    required this.covered,
    this.duration = 0,
    this.complete = false,
    this.imported = false,
    this.pageTitle = '',
    this.tags = const [],
    this.userTitled = false,
    this.speed = 1,
    this.rating = 0,
  });

  factory SubsInfo.of(SavedSubs s) => SubsInfo(
    id: s.id,
    title: s.title,
    page: s.page,
    source: s.source,
    language: s.language,
    updated: s.updated,
    lines: s.cues.length,
    untranslated: s.untranslated,
    covered: s.covered,
    duration: s.duration,
    complete: s.complete,
    imported: s.imported,
    pageTitle: s.pageTitle,
    tags: s.tags,
    userTitled: s.userTitled,
    speed: s.speed,
    rating: s.rating,
  );

  /// The page's own title when the subtitles were made (not renamed).
  final String pageTitle;
  final List<String> tags;
  final bool userTitled;
  final double speed;
  final int rating;

  @override
  final String id, title, page;
  final String source, language;
  @override
  final DateTime updated;
  final int lines, untranslated;
  final List<(double, double)> covered;
  final double duration;
  final bool complete, imported;

  bool get isWholeVideo =>
      imported ||
      coversWholeVideo(
        covered,
        duration,
        reachedEnd: complete,
        strict: !complete,
      );
  double? get progress => isWholeVideo
      ? 1
      : duration <= 0
      ? null
      : (coveredSeconds(covered) / duration).clamp(0.0, 1.0);
  bool get canResume => !imported && (!isWholeVideo || untranslated > 0);

  Map<String, Object?> toJson(int stamp) => {
    'stamp': stamp,
    'id': id,
    'title': title,
    'page': page,
    'source': source,
    'language': language,
    'updated': updated.millisecondsSinceEpoch,
    'lines': lines,
    'untranslated': untranslated,
    'covered': [
      for (final r in covered) [r.$1, r.$2],
    ],
    'duration': duration,
    'complete': complete,
    'imported': imported,
    'pageTitle': pageTitle,
    if (tags.isNotEmpty) 'tags': tags,
    if (userTitled) 'userTitled': true,
    if (speed != 1) 'speed': speed,
    if (rating > 0) 'rating': rating,
  };

  static SubsInfo fromJson(Map<String, Object?> j) {
    double d(Object? v) => (v as num).toDouble();
    return SubsInfo(
      id: j['id'] as String,
      title: (j['title'] as String?) ?? '',
      page: (j['page'] as String?) ?? '',
      source: (j['source'] as String?) ?? '',
      language: (j['language'] as String?) ?? '',
      updated: DateTime.fromMillisecondsSinceEpoch((j['updated'] as int?) ?? 0),
      lines: (j['lines'] as int?) ?? 0,
      untranslated: (j['untranslated'] as int?) ?? 0,
      covered: [
        for (final r in (j['covered'] as List? ?? const []))
          (d((r as List)[0]), d(r[1])),
      ],
      duration: (j['duration'] as num?)?.toDouble() ?? 0,
      complete: j['complete'] == true,
      imported: j['imported'] == true,
      pageTitle: (j['pageTitle'] as String?) ?? '',
      tags: normalizeFilmTags([
        for (final t in (j['tags'] as List? ?? const [])) '$t',
      ]),
      userTitled: j['userTitled'] == true,
      speed: (j['speed'] as num?)?.toDouble() ?? 1,
      rating: normalizeFilmRating((j['rating'] as num?)?.toInt()),
    );
  }
}

/// Scales cue timestamps for a fast-forwarded video (`speed > 1`), ensuring each
/// subtitle stays visible for at least [minDuration] without overlapping the next
/// cue's shifted start.
List<Cue> speedUpCues(
  List<Cue> cues,
  double speed, {
  double minDuration = 0.7,
  double maxDuration = 0,
}) {
  if (cues.isEmpty) return const [];
  final factor = speed > 0 ? speed : 1.0;
  final sorted = [...cues]..sort((a, b) => a.start.compareTo(b.start));
  final out = <Cue>[];
  for (var i = 0; i < sorted.length; i++) {
    final c = sorted[i];
    final start = (c.start / factor).clamp(0.0, double.infinity);
    var end = c.end / factor;
    if (end < start + minDuration) end = start + minDuration;
    if (i + 1 < sorted.length) {
      final nextStart = (sorted[i + 1].start / factor).clamp(
        start,
        double.infinity,
      );
      if (end > nextStart) end = nextStart;
    }
    if (maxDuration > 0 && end > maxDuration && start <= maxDuration) {
      end = maxDuration;
    }
    if (end < start) end = start;
    out.add(
      Cue(
        start: start,
        end: end,
        text: c.text,
        source: c.source,
        trace: c.trace,
      ),
    );
  }
  return out;
}

/// Subtitles generated for one web video, kept so they can be read later
/// and reused the next time the same page is watched.
class SavedSubs implements SubsHeader {
  SavedSubs({
    required this.id,
    required this.title,
    required this.page,
    required this.language,
    required this.updated,
    required this.cues,
    required this.covered,
    this.duration = 0,
    this.complete = false,
    this.imported = false,
    this.source = '',
    this.pageTitle = '',
    this.pageDescription = '',
    this.filmContext = '',
    List<String> tags = const [],
    this.excludedTagKeys = const {},
    this.userTitled = false,
    this.aiTitled = false,
    this.replaceCues = false,
    this.replaceTags = false,
    this.speed = 1,
    int rating = 0,
  }) : tags = normalizeFilmTags(withoutExcludedFilmTags(tags, excludedTagKeys)),
       rating = normalizeFilmRating(rating);

  /// The page's own title when the subtitles were made: [title] may be
  /// renamed, this tells episodes on one page apart.
  final String pageTitle, pageDescription, filmContext;

  String get metadataDescription => [
    if (pageTitle.isNotEmpty && pageTitle != title) pageTitle,
    if (pageDescription.isNotEmpty) pageDescription,
  ].join('\n');
  final List<String> tags;
  final Set<String> excludedTagKeys;
  final bool userTitled;
  final bool aiTitled;
  final bool replaceCues;
  final bool replaceTags;
  final double speed;
  final int rating;

  @override
  final String id;
  @override
  final String title;

  /// Address of the page the video was on.
  @override
  final String page;

  /// Exact media source. Old page-only entries require manual selection.
  final String source;
  final String language;
  @override
  final DateTime updated;
  final List<Cue> cues;

  /// Stretches of the video that were listened to, in seconds.
  final List<(double, double)> covered;

  /// Length of the video in seconds, 0 when the page did not say.
  final double duration;

  /// The audio was listened to all the way to the end.
  final bool complete;

  /// Read from a subtitle file instead of made from the audio.
  final bool imported;

  /// The one place that copies an entry: a field added later is only added
  /// here. [updated] stays as it is unless given.
  SavedSubs copyWith({
    String? title,
    String? page,
    String? source,
    String? language,
    DateTime? updated,
    List<Cue>? cues,
    List<(double, double)>? covered,
    double? duration,
    bool? complete,
    bool? imported,
    String? pageTitle,
    String? pageDescription,
    String? filmContext,
    List<String>? tags,
    Set<String>? excludedTagKeys,
    bool? userTitled,
    bool? aiTitled,
    bool? replaceCues,
    bool? replaceTags,
    double? speed,
    int? rating,
  }) => SavedSubs(
    id: id,
    title: title ?? this.title,
    page: page ?? this.page,
    source: source ?? this.source,
    language: language ?? this.language,
    updated: updated ?? this.updated,
    cues: cues ?? this.cues,
    covered: covered ?? this.covered,
    duration: duration ?? this.duration,
    complete: complete ?? this.complete,
    imported: imported ?? this.imported,
    pageTitle: pageTitle ?? this.pageTitle,
    pageDescription: pageDescription ?? this.pageDescription,
    filmContext: filmContext ?? this.filmContext,
    tags: tags ?? this.tags,
    excludedTagKeys: excludedTagKeys ?? this.excludedTagKeys,
    userTitled: userTitled ?? this.userTitled,
    aiTitled: aiTitled ?? this.aiTitled,
    replaceCues: replaceCues ?? this.replaceCues,
    replaceTags: replaceTags ?? this.replaceTags,
    speed: speed ?? this.speed,
    rating: rating ?? this.rating,
  );

  SavedSubs withContext(String value) =>
      copyWith(filmContext: value, updated: DateTime.now());

  SavedSubs withTitle(String newTitle, {bool? userTitled}) => copyWith(
    title: newTitle,
    userTitled: userTitled,
    aiTitled: (userTitled ?? this.userTitled) ? false : aiTitled,
  );

  SavedSubs withTags(
    List<String> newTags, {
    Iterable<String> shownTags = const [],
  }) => copyWith(
    tags: newTags,
    excludedTagKeys: excludedFilmTags(
      [...tags, ...shownTags],
      newTags,
      excludedTagKeys,
    ),
    updated: DateTime.now(),
  );

  SavedSubs withRating(int value) => copyWith(rating: value);

  SavedSubs withMetadata({
    String? title,
    bool? userTitled,
    bool? aiTitled,
    List<String>? tags,
    String? filmContext,
    bool? replaceCues,
    bool? replaceTags,
    int? rating,
  }) => copyWith(
    title: title,
    userTitled: userTitled,
    aiTitled: aiTitled,
    tags: tags,
    filmContext: filmContext,
    replaceCues: replaceCues,
    replaceTags: replaceTags,
    rating: rating,
    updated: DateTime.now(),
  );

  /// What an AI summary changes: context, title (never one the user typed)
  /// and tags, added to the present ones or, with [replaceTags], instead.
  SavedSubs withSummary(
    FilmSummaryMetadata meta, {
    bool replaceTags = false,
    bool overwriteUserTitle = false,
  }) {
    final retitle =
        meta.suggestedTitle.isNotEmpty && (!userTitled || overwriteUserTitle);
    return copyWith(
      filmContext: meta.filmContext,
      title: retitle ? meta.suggestedTitle : null,
      aiTitled: retitle ? true : null,
      userTitled: retitle ? false : null,
      tags: meta.tagsFor(tags, replace: replaceTags),
      updated: DateTime.now(),
    );
  }

  SavedSubs withLink({required String page, String? source}) =>
      copyWith(page: page, source: source, updated: DateTime.now());

  /// Resets cues and coverage to re-recognize from kept audio while preserving
  /// title, tags, context, AI flags, and playback speed.
  SavedSubs forRelisten() => copyWith(
    cues: const [],
    covered: const [],
    complete: false,
    imported: false,
    replaceCues: false,
    updated: DateTime.now(),
  );

  /// Unified builder when saving an imported subtitle file, preserving existing
  /// user/AI metadata and speed unless overwritten explicitly.
  static SavedSubs forImport({
    required String id,
    required String title,
    required String page,
    required String source,
    required String language,
    required List<Cue> cues,
    // 0 = not known. The last line is not the end of the film: a guessed
    // length would keep the page's video from finding these lines.
    double duration = 0,
    String pageTitle = '',
    String pageDescription = '',
    String filmContext = '',
    SavedSubs? previous,
    bool preserveContext = true,
  }) => SavedSubs(
    id: id,
    title: previous != null && previous.title.isNotEmpty
        ? previous.title
        : title,
    page: previous != null && previous.page.isNotEmpty ? previous.page : page,
    source: previous != null && previous.source.isNotEmpty
        ? previous.source
        : source,
    language: language,
    updated: DateTime.now(),
    cues: cues,
    covered: const [],
    duration: (previous?.duration ?? 0) > 0 ? previous!.duration : duration,
    complete: true,
    imported: true,
    pageTitle: previous != null && previous.pageTitle.isNotEmpty
        ? previous.pageTitle
        : pageTitle,
    pageDescription: pageDescription.isNotEmpty
        ? pageDescription
        : (previous?.pageDescription ?? ''),
    filmContext: filmContext.isNotEmpty
        ? filmContext
        : (preserveContext ? (previous?.filmContext ?? '') : ''),
    tags: previous?.tags ?? const [],
    excludedTagKeys: previous?.excludedTagKeys ?? const {},
    userTitled: previous?.userTitled ?? false,
    aiTitled: previous?.aiTitled ?? false,
    replaceCues: previous?.replaceCues ?? false,
    replaceTags: previous?.replaceTags ?? false,
    speed: previous?.speed ?? 1,
    rating: previous?.rating ?? 0,
  );

  /// Lines still in the original language (translation failed or was
  /// off when they were made).
  int get untranslated => cues.where((c) => c.needsTranslation).length;

  SavedSubs withCues(List<Cue> newCues) =>
      copyWith(cues: newCues, updated: DateTime.now());

  bool get canResume => !imported && (!isWholeVideo || untranslated > 0);

  SavedSubs withLanguage(String value) =>
      copyWith(language: value, updated: DateTime.now());

  /// A temporary playback connection; the subtitle/audio identity stays fixed.
  SavedSubs forSource(String value) => copyWith(source: value);

  bool get isWholeVideo =>
      imported ||
      coversWholeVideo(
        covered,
        duration,
        reachedEnd: complete,
        strict: !complete,
      );

  /// Share of the video listened to, 0..1, or null when the length is
  /// unknown.
  double? get progress => isWholeVideo
      ? 1
      : duration <= 0
      ? null
      : (coveredSeconds(covered) / duration).clamp(0.0, 1.0);

  Map<String, Object?> toJson() => {
    'id': id,
    'title': title,
    'page': page,
    'source': source,
    'language': language,
    'updated': updated.millisecondsSinceEpoch,
    'duration': duration,
    'complete': complete,
    'imported': imported,
    if (pageTitle.isNotEmpty) 'pageTitle': pageTitle,
    if (pageDescription.isNotEmpty) 'pageDescription': pageDescription,
    if (filmContext.isNotEmpty) 'filmContext': filmContext,
    if (tags.isNotEmpty) 'tags': tags,
    if (excludedTagKeys.isNotEmpty) 'excludedTagKeys': excludedTagKeys.toList(),
    if (userTitled) 'userTitled': true,
    if (aiTitled) 'aiTitled': true,
    if (replaceCues) 'replaceCues': true,
    if (replaceTags) 'replaceTags': true,
    if (speed != 1) 'speed': speed,
    if (rating > 0) 'rating': rating,
    'covered': [
      for (final r in covered) [_ms(r.$1), _ms(r.$2)],
    ],
    // Times to the millisecond; the original is left out when it is the
    // same as the shown line (not translated yet).
    'cues': [
      for (final c in cues)
        [
          _ms(c.start),
          _ms(c.end),
          c.text,
          if (c.source != c.text || c.trace.isNotEmpty) c.source,
          if (c.trace.isNotEmpty) c.trace,
        ],
    ],
  };

  static double _ms(double v) => (v * 1000).round() / 1000;

  static SavedSubs fromJson(Map<String, Object?> j) {
    double d(Object? v) => (v as num).toDouble();
    return SavedSubs(
      id: j['id'] as String,
      title: (j['title'] as String?) ?? '',
      page: (j['page'] as String?) ?? '',
      source: (j['source'] as String?) ?? '',
      language: (j['language'] as String?) ?? '',
      updated: DateTime.fromMillisecondsSinceEpoch((j['updated'] as int?) ?? 0),
      duration: (j['duration'] as num?)?.toDouble() ?? 0,
      complete: j['complete'] == true,
      imported: j['imported'] == true,
      filmContext: j['filmContext'] as String? ?? '',
      pageTitle: (j['pageTitle'] as String?) ?? '',
      pageDescription: (j['pageDescription'] as String?) ?? '',
      excludedTagKeys: {
        for (final key in (j['excludedTagKeys'] as List? ?? const [])) '$key',
      },
      tags: normalizeFilmTags([
        for (final t in (j['tags'] as List? ?? const [])) '$t',
      ]),
      userTitled: j['userTitled'] == true,
      aiTitled: j['aiTitled'] == true,
      replaceCues: j['replaceCues'] == true,
      replaceTags: j['replaceTags'] == true,
      speed: (j['speed'] as num?)?.toDouble() ?? 1,
      rating: normalizeFilmRating((j['rating'] as num?)?.toInt()),
      covered: [
        for (final r in (j['covered'] as List? ?? const []))
          (d((r as List)[0]), d(r[1])),
      ],
      cues: [
        for (final c in (j['cues'] as List? ?? const []))
          Cue(
            start: d((c as List)[0]),
            end: d(c[1]),
            text: c[2] as String,
            trace: c.length > 4 && c[4] is Map
                ? Map<String, String>.from(c[4])
                : const {},
            source: c.length > 3 ? c[3] as String : c[2] as String,
          ),
      ],
    );
  }
}

class SubtitleStore {
  /// Set in tests to avoid the platform directory lookup.
  static Directory? overrideDir;

  /// Bumped after every save or delete, for screens showing summaries.
  static final changes = ValueNotifier<int>(0);
  static Future<Directory> _dir() async {
    final base = overrideDir ?? await getApplicationSupportDirectory();
    final dir = Directory(p.join(base.path, 'subs'));
    await dir.create(recursive: true);
    return dir;
  }

  /// One entry per page: the stream address changes on every visit, the
  /// page address does not.
  static String idFor(String page) =>
      sha1.convert(utf8.encode(pageKey(page))).toString().substring(0, 20);

  /// Keep query parameters: they may identify different episodes. A signed
  /// URL changing is safer to select manually than to match the wrong film.
  static String idForVideo(String page, String source) =>
      isMediaPage(page) ? idFor(page) : idFor('${pageKey(page)}\n$source');

  /// A page's address without the part after # ("#t=30"), except a
  /// route ("#/tap-2", "#!/ep/2"), which names another video.
  static String pageKey(String page) => pageKeyOf(page);

  static Future<SavedSubs?> loadVideo(
    String page,
    String source, {
    double duration = 0,
    String pageTitle = '',
  }) async {
    final id = idForVideo(page, source);
    final linked = await _linkedVideo(page, source, duration, pageTitle);
    if (linked != null) return linked;
    final saved = await load(id);
    if (saved != null && saved.page == page) {
      if (duration > 0 &&
          saved.duration > 0 &&
          (saved.duration - duration).abs() > 5) {
        return null;
      }
      return saved;
    }
    // Streams usually get a new signed address on every visit (tokens,
    // expiry, IP). The same page with a film of the same length is the same
    // film: carry its subtitles over to the new address instead of starting
    // again (and leaving a duplicate in the store). Entries saved before
    // videos had their own key (no source) are matched the same way. Both
    // lengths must be known and agree: a page can hold several videos, and
    // a guess would put one film's lines on another.
    SubsInfo? found;
    for (final s in await summaries()) {
      if (s.id == id ||
          !sameFilm(
            page: page,
            duration: duration,
            title: pageTitle,
            source: source,
            otherPage: s.page,
            otherDuration: s.duration,
            otherTitle: s.pageTitle,
            otherSource: s.source,
          )) {
        continue;
      }
      if (found == null ||
          (s.lines > 0 && found.lines == 0) ||
          ((s.lines > 0) == (found.lines > 0) &&
              s.updated.isAfter(found.updated))) {
        found = s;
      }
    }
    final best = found == null
        ? await _importedForPage(page, duration)
        : await load(found.id);
    if (best == null) return null;
    await linkVideo(
      page,
      source,
      best.id,
      duration: duration,
      pageTitle: pageTitle,
    );
    return best;
  }

  /// Lines read from a file for this very page before its video was seen:
  /// neither the video's address nor its length was known then, and the
  /// page may have been renamed. A video shorter than the lines (an advert)
  /// is not the film.
  static Future<SavedSubs?> _importedForPage(
    String page,
    double duration,
  ) async {
    if (!page.startsWith('http') || duration <= 0) return null;
    final key = pageKey(page);
    for (final s in await summaries()) {
      if (!s.imported || s.source.isNotEmpty || s.lines == 0) continue;
      if (!s.page.startsWith('http') || pageKey(s.page) != key) continue;
      final saved = await load(s.id);
      if (saved == null || saved.cues.isEmpty) continue;
      final end = saved.cues.last.end;
      // Older entries kept the last line's end as the length.
      final guessed = saved.duration <= 0 || (saved.duration - end).abs() < .01;
      if (guessed && duration >= end - 5) return saved;
    }
    return null;
  }

  /// Explicit reuse points to the original entry; no subtitles or audio move.
  static Future<void> linkVideo(
    String page,
    String source,
    String id, {
    double duration = 0,
    String pageTitle = '',
  }) async {
    final key = idForVideo(page, source);
    await _serial('link:$key', () async {
      final directory = await Directory(
        p.join((await _dir()).path, 'video_links'),
      ).create(recursive: true);
      final target = File(p.join(directory.path, '$key.json'));
      final temp = File('${target.path}.tmp');
      await temp.writeAsString(
        jsonEncode({
          'id': id,
          'page': page,
          'source': source,
          'duration': duration,
          'title': pageTitle,
        }),
        flush: true,
      );
      await temp.rename(target.path);
    });
    _changed();
  }

  static Future<SavedSubs?> _linkedVideo(
    String page,
    String source,
    double duration,
    String pageTitle,
  ) async {
    try {
      final file = File(
        p.join(
          (await _dir()).path,
          'video_links',
          '${idForVideo(page, source)}.json',
        ),
      );
      if (!await file.exists()) {
        if (duration <= 0 || !await file.parent.exists()) return null;
        final ids = <String>{};
        await for (final entry in file.parent.list(followLinks: false)) {
          if (entry is! File || !entry.path.endsWith('.json')) continue;
          try {
            final candidate = jsonDecode(await entry.readAsString()) as Map;
            if (sameFilm(
              page: page,
              duration: duration,
              title: pageTitle,
              source: source,
              otherPage: candidate['page'] as String? ?? '',
              otherDuration: (candidate['duration'] as num?)?.toDouble() ?? 0,
              otherTitle: candidate['title'] as String? ?? '',
              otherSource: candidate['source'] as String? ?? '',
            )) {
              final target = candidate['id'];
              if (target is String && await load(target) != null) {
                ids.add(target);
              }
            }
          } catch (_) {
            /* Ignore an incomplete or old link. */
          }
        }
        if (ids.length != 1) return null;
        await linkVideo(
          page,
          source,
          ids.single,
          duration: duration,
          pageTitle: pageTitle,
        );
        return load(ids.single);
      }
      final link = jsonDecode(await file.readAsString()) as Map;
      final expected = (link['duration'] as num?)?.toDouble() ?? 0;
      if (duration > 0 && expected > 0 && (duration - expected).abs() > 5) {
        return null;
      }
      final expectedTitle = link['title'] as String? ?? '';
      if (pageTitle.isNotEmpty &&
          expectedTitle.isNotEmpty &&
          titleKey(pageTitle) != titleKey(expectedTitle)) {
        return null;
      }
      return load(link['id'] as String);
    } catch (_) {
      return null;
    }
  }

  /// Entries are gzip-compressed JSON (a film's lines shrink to about a
  /// fifth); `.json` is the older, uncompressed form, still read.
  static const _ext = '.jsonz';

  static Future<File> _file(String id) async =>
      File(p.join((await _dir()).path, '$id$_ext'));

  static Future<File> _oldFile(String id) async =>
      File(p.join((await _dir()).path, '$id.json'));

  /// Writes to one entry go one after another, so overlapping saves
  /// (autosave, rename, edit, delete) neither share a temporary file nor
  /// land out of order.
  static final _queues = KeyedSerialQueue();

  /// Bumped when an entry is deleted; a session's autosave that started
  /// before must not bring it back.
  static final _epochs = <String, int>{};
  static int _tmpCounter = 0;

  static int epochOf(String id) => _epochs[id] ?? 0;

  static Future<T> _serial<T>(String id, Future<T> Function() body) =>
      _queues.run(id, body);

  /// [ifEpoch]: skip the write if the entry was deleted since (autosave).
  static Future<void> save(SavedSubs subs, {int? ifEpoch}) =>
      _serial(subs.id, () async {
        if (ifEpoch != null && ifEpoch != epochOf(subs.id)) return;
        await _saveEntry(subs);
      });

  static Future<void> updateTags(
    String id,
    List<String> Function(List<String>) transform, {
    int? ifEpoch,
  }) => _serial(id, () async {
    if (ifEpoch != null && ifEpoch != epochOf(id)) return;
    final current = await load(id);
    if (current == null) return;
    final tags = transform(current.tags);
    if (!listEquals(current.tags, tags)) {
      await _saveEntry(current.withTags(tags));
    }
  });

  static Future<void> updateFilmMetadata(
    String id,
    String title,
    List<String> tags, {
    int? ifEpoch,
    bool userTitled = false,
    bool Function()? isCancelled,
  }) => _serial(id, () async {
    final current = await load(id);
    if (current == null ||
        (ifEpoch != null && ifEpoch != epochOf(id)) ||
        (isCancelled?.call() ?? false)) {
      return;
    }
    var next = current.withSummary(
      FilmSummaryMetadata(
        filmContext: current.filmContext,
        suggestedTitle: title,
        suggestedTags: tags,
      ),
    );
    if (userTitled && title.isNotEmpty && !current.userTitled) {
      next = next.withTitle(title, userTitled: true);
    }
    if (current.title != next.title ||
        current.userTitled != next.userTitled ||
        !listEquals(current.tags, next.tags)) {
      await _saveEntry(next);
    }
  });

  static Future<void> _saveEntry(SavedSubs subs) async {
    final file = await _file(subs.id);
    final tmp = File('${file.path}.${pid}_${_tmpCounter++}.tmp');
    try {
      await tmp.writeAsBytes(
        gzip.encode(utf8.encode(jsonEncode(subs.toJson()))),
        flush: true,
      );
      for (var attempt = 0; ; attempt++) {
        try {
          await tmp.rename(file.path);
          break;
        } on FileSystemException {
          if (!Platform.isWindows || attempt >= 5) rethrow;
          await Future<void>.delayed(
            Duration(milliseconds: 10 * (attempt + 1)),
          );
        }
      }
    } catch (_) {
      if (await tmp.exists()) await tmp.delete();
      rethrow;
    }
    final old = await _oldFile(subs.id);
    if (await old.exists()) await old.delete();
    final info = SubsInfo.of(subs);
    await _writeInfo(file, info);
    _changed(id: subs.id, info: info, dir: p.dirname(file.path));
  }

  /// Tells the lists, and keeps the ready-made list current: an autosave
  /// changes one film, the others need not be looked at again.
  static void _changed({String? id, SubsInfo? info, String? dir}) {
    if (id != null) _versions[id] = versionOf(id) + 1;
    final list = _cachedSummaries;
    final fresh =
        list != null &&
        _cachedSummariesAt == changes.value &&
        (dir == null || dir == _cachedSummariesDir);
    if (fresh && id != null) {
      final next = [
        for (final s in list)
          if (s.id != id) s,
      ];
      if (info != null) {
        var at = next.indexWhere((s) => !s.updated.isAfter(info.updated));
        if (at < 0) at = next.length;
        next.insert(at, info);
      }
      _cachedSummaries = List.unmodifiable(next);
    }
    if (fresh) _cachedSummariesAt = changes.value + 1;
    changes.value++;
  }

  static final _versions = <String, int>{};

  /// Grows each time this one entry is written or deleted, for a screen or
  /// autosave that only cares about one film.
  static int versionOf(String id) => _versions[id] ?? 0;

  static final _infos = <String, (int, SubsInfo)>{};

  static File _infoFile(File data, String id) =>
      File(p.join(p.dirname(data.path), '$id.meta'));

  static Future<void> _writeInfo(File data, SubsInfo info) async {
    try {
      final stamp = (await data.stat()).modified.microsecondsSinceEpoch;
      _infos[info.id] = (stamp, info);
      await _infoFile(
        data,
        info.id,
      ).writeAsString(jsonEncode(info.toJson(stamp)));
    } catch (_) {
      // Only a shortcut for lists: they read the entry itself without it.
    }
  }

  static List<SubsInfo>? _cachedSummaries;
  static int _cachedSummariesAt = -1;
  static String _cachedSummariesDir = '';

  static Future<SubsInfo?> _readSummaryEntry(String id, File data) async {
    final int stamp;
    try {
      stamp = (await data.stat()).modified.microsecondsSinceEpoch;
    } catch (_) {
      return null;
    }
    final cached = _infos[id];
    if (cached != null && cached.$1 == stamp) return cached.$2;
    SubsInfo? info;
    try {
      final meta = _infoFile(data, id);
      if (await meta.exists()) {
        final j = jsonDecode(await meta.readAsString());
        if (j is Map<String, Object?> && j['stamp'] == stamp) {
          info = SubsInfo.fromJson(j);
        }
      }
    } catch (_) {}
    if (info == null) {
      final full = await load(id);
      if (full == null) return null;
      info = SubsInfo.of(full);
      await _writeInfo(data, info);
    }
    _infos[id] = (stamp, info);
    return info;
  }

  /// Every entry without its lines, newest first: what lists show. Keeps
  /// parsed summaries cached in RAM while store version and dir stay unchanged.
  static Future<List<SubsInfo>> summaries() async {
    final dir = await _dir();
    final at = changes.value;
    if (_cachedSummaries != null &&
        _cachedSummariesAt == at &&
        _cachedSummariesDir == dir.path) {
      return List.of(_cachedSummaries!);
    }
    final files = <String, File>{};
    await for (final e in dir.list()) {
      if (e is! File) continue;
      final name = p.basename(e.path);
      if (name.endsWith(_ext)) {
        files[name.substring(0, name.length - _ext.length)] = e;
      } else if (name.endsWith('.json')) {
        files.putIfAbsent(name.substring(0, name.length - 5), () => e);
      }
    }
    _infos.removeWhere((id, _) => !files.containsKey(id));
    final entries = files.entries.toList();
    final out = <SubsInfo>[];
    for (var i = 0; i < entries.length; i += 24) {
      final end = i + 24 < entries.length ? i + 24 : entries.length;
      final chunk = await Future.wait([
        for (var j = i; j < end; j++)
          _readSummaryEntry(entries[j].key, entries[j].value),
      ]);
      for (final info in chunk) {
        if (info != null) out.add(info);
      }
    }
    out.sort((a, b) => b.updated.compareTo(a.updated));
    if (changes.value == at) {
      _cachedSummariesAt = at;
      _cachedSummariesDir = dir.path;
      _cachedSummaries = List.unmodifiable(out);
    }
    return out;
  }

  static Future<SavedSubs?> load(String id) async {
    try {
      final file = await _file(id);
      final String text;
      if (await file.exists()) {
        text = utf8.decode(gzip.decode(await file.readAsBytes()));
      } else {
        final old = await _oldFile(id);
        if (!await old.exists()) return null;
        text = await old.readAsString();
      }
      return SavedSubs.fromJson(jsonDecode(text) as Map<String, Object?>);
    } catch (_) {
      return null;
    }
  }

  static String? _idOf(String path) {
    final name = p.basename(path);
    for (final ext in [_ext, '.json']) {
      if (name.endsWith(ext)) {
        return name.substring(0, name.length - ext.length);
      }
    }
    return null;
  }

  /// Everything in full, newest first; the app reads [summaries] instead.
  @visibleForTesting
  static Future<List<SavedSubs>> list() async {
    final ids = <String>{};
    await for (final e in (await _dir()).list()) {
      final id = e is File ? _idOf(e.path) : null;
      if (id != null) ids.add(id);
    }
    final out = <SavedSubs>[];
    for (final id in ids) {
      final s = await load(id);
      if (s != null) out.add(s);
    }
    out.sort((a, b) => b.updated.compareTo(a.updated));
    return out;
  }

  /// Space the saved subtitles take, in bytes.
  static Future<int> storageBytes() async {
    var total = 0;
    await for (final e in (await _dir()).list()) {
      if (e is File && _idOf(e.path) != null) {
        try {
          total += await e.length();
        } on FileSystemException {
          /* File removed or busy while scanning. */
        }
      }
    }
    return total;
  }

  static Future<void> _deleteWithRetry(File file) async {
    for (var attempt = 0; attempt < 4; attempt++) {
      try {
        if (await file.exists()) await file.delete();
        return;
      } on PathAccessException {
        if (attempt == 3) rethrow;
        await Future<void>.delayed(const Duration(milliseconds: 120));
      }
    }
  }

  static Future<void> delete(String id) => _serial(id, () async {
    _epochs[id] = epochOf(id) + 1;
    final data = await _file(id);
    for (final file in [
      data,
      await _oldFile(id),
      _infoFile(data, id),
      await _backupFile(id),
    ]) {
      await _deleteWithRetry(file);
    }
    try {
      final linksDir = Directory(p.join((await _dir()).path, 'video_links'));
      if (await linksDir.exists()) {
        await for (final entry in linksDir.list(followLinks: false)) {
          if (entry is! File || !entry.path.endsWith('.json')) continue;
          try {
            final parsed = jsonDecode(await entry.readAsString());
            if (parsed is Map && parsed['id'] == id) {
              await entry.delete();
            }
          } catch (_) {}
        }
      }
    } catch (_) {}
    _infos.remove(id);
    _changed(id: id, dir: p.dirname(data.path));
  });

  // ---- the lines from before "Làm lại" ----
  //
  // Hearing a film again starts from nothing, and it may never get
  // anywhere (model not downloaded, link dead, audio incomplete). The old
  // lines wait in subs/backup until the user is happy with the new ones.

  static Future<File> _backupFile(String id) async =>
      File(p.join((await _dir()).path, 'backup', '$id$_ext'));

  static Future<SavedSubs?> _readBackup(String id) async {
    try {
      final file = await _backupFile(id);
      if (!await file.exists()) return null;
      return SavedSubs.fromJson(
        jsonDecode(utf8.decode(gzip.decode(await file.readAsBytes())))
            as Map<String, Object?>,
      );
    } catch (_) {
      return null;
    }
  }

  static Future<void> _writeBackup(SavedSubs subs) async {
    final file = await _backupFile(subs.id);
    await file.parent.create(recursive: true);
    final tmp = File('${file.path}.${pid}_${_tmpCounter++}.tmp');
    await tmp.writeAsBytes(
      gzip.encode(utf8.encode(jsonEncode(subs.toJson()))),
      flush: true,
    );
    await tmp.rename(file.path);
  }

  /// The lines [startOver] put aside, if any.
  static Future<SavedSubs?> backupOf(String id) => _readBackup(id);

  /// Empties an entry to make it again, its lines kept aside first (see
  /// [restoreBackup]). Title, tags, rating and folder stay. With [fromPage]
  /// the language and summary are found out anew too. Autosaves of work
  /// begun earlier can no longer write here. Null when there is no entry.
  static Future<SavedSubs?> startOver(
    String id, {
    bool fromPage = false,
  }) async {
    final saved = await _serial(id, () async {
      final current = await load(id);
      if (current == null) return null;
      // A second "Làm lại" before any new line must not lose the old ones.
      if (current.cues.isNotEmpty) await _writeBackup(current);
      _epochs[id] = epochOf(id) + 1;
      return current;
    });
    if (saved == null) return null;
    var next = saved.forRelisten();
    if (fromPage) next = next.copyWith(filmContext: '', language: '');
    await save(next);
    return next;
  }

  /// Puts the lines from before "Làm lại" back. Lines made since take their
  /// place aside, so this can be undone the same way. False without any.
  static Future<bool> restoreBackup(String id) async {
    final next = await _serial(id, () async {
      final old = await _readBackup(id);
      if (old == null) return null;
      final now = await load(id);
      if (now != null && now.cues.isNotEmpty) {
        await _writeBackup(now);
      } else {
        await _deleteWithRetry(await _backupFile(id));
      }
      _epochs[id] = epochOf(id) + 1;
      // What was changed meanwhile about the film itself is kept.
      return now == null
          ? old
          : old.copyWith(
              title: now.title,
              userTitled: now.userTitled,
              aiTitled: now.aiTitled,
              tags: now.tags,
              excludedTagKeys: now.excludedTagKeys,
              rating: now.rating,
              page: now.page,
              source: now.source,
              updated: DateTime.now(),
            );
    });
    if (next == null) return false;
    await save(next);
    return true;
  }

  /// An entry that never got a line: removed, or, when it was being made
  /// again, back to how it was.
  static Future<void> dropEmpty(String id) async {
    if (!await restoreBackup(id)) await delete(id);
  }

  /// Writes an .srt into the folder the Files app shows. Returns its name.
  static Future<String> exportSrt(String title, List<Cue> cues) async {
    final docs = await getApplicationDocumentsDirectory();
    final dir = await Directory(p.join(docs.path, 'subs')).create();
    var name = title.replaceAll(RegExp(r'[\\/:*?"<>|\n\r]'), ' ').trim();
    if (name.isEmpty) name = 'phu-de';
    if (name.length > 60) name = name.substring(0, 60).trim();
    final file = File(p.join(dir.path, '$name.srt'));
    await file.writeAsString(toSrt(cues));
    return 'subs/$name.srt';
  }
}

/// Keeps a web session's subtitles in the store while it runs.
class SessionSaver {
  SessionSaver({
    required this.session,
    required this.page,
    required this.title,
    this.duration,
    this.source = '',
    this.pageTitle = '',
    String? videoId,
  }) : id =
           videoId ??
           (source.isEmpty
               ? SubtitleStore.idFor(page)
               : SubtitleStore.idForVideo(page, source)) {
    if (source.isNotEmpty &&
        (source != session.input || id != session.videoId)) {
      throw ArgumentError('Phiên dịch và nơi lưu không cùng video');
    }
    _epoch = SubtitleStore.epochOf(id);
    session.addListener(_changed);
  }

  /// The store's epoch for this page when the session began: if the entry
  /// is deleted meanwhile, autosave stops rather than bring it back.
  late final int _epoch;

  /// Current length of the video, read at every save.
  final double Function()? duration;

  final SubtitleSession session;
  final String page;
  final String source;
  final String title;

  /// The page's title when the work began (tells episodes apart).
  final String pageTitle;
  final String id;
  int _savedRevision = -1;
  bool _savedFinished = false;
  double _savedCovered = 0;
  SavedSubs? _written;
  int _writtenVersion = -1;
  Timer? _timer;
  bool _closed = false;

  void _changed() {
    if (_closed) return;
    final moved = coveredSeconds(session.covered) - _savedCovered > 60;
    if (session.cueRevision == _savedRevision &&
        session.finished == _savedFinished &&
        !moved) {
      return;
    }
    // Lines arrive in bursts; one write a few seconds later covers them.
    _timer ??= Timer(const Duration(seconds: 5), () {
      _timer = null;
      unawaited(
        save().catchError((Object e) {
          AppLog.e('phụ đề', 'Chưa lưu được phụ đề: $e');
        }),
      );
    });
  }

  Future<void> _pending = Future.value();
  Future<void> save() {
    final saving = _pending.then((_) => _save());
    _pending = saving.catchError((Object _) {});
    return saving;
  }

  Future<void> updateTags(List<String> Function(List<String>) transform) {
    final saving = _pending.then((_) async {
      await SubtitleStore.updateTags(id, transform, ifEpoch: _epoch);
      if (SubtitleStore.epochOf(id) == _epoch) {
        session.editTags(transform(session.tags));
      }
    });
    _pending = saving.catchError((Object _) {});
    return saving;
  }

  Future<void> updateFilmMetadata(
    String title,
    List<String> tags, {
    required bool Function() isCancelled,
    bool userTitled = false,
  }) {
    final saving = _pending.then((_) async {
      await SubtitleStore.updateFilmMetadata(
        id,
        title,
        tags,
        userTitled: userTitled,
        ifEpoch: _epoch,
        isCancelled: isCancelled,
      );
      if (!isCancelled() && SubtitleStore.epochOf(id) == _epoch) {
        session.mergeFilmMetadata(title, tags);
      }
    });
    _pending = saving.catchError((Object _) {});
    return saving;
  }

  /// A film waiting in line or still fetching its audio has no lines yet.
  /// Its entry is made at once, so closing the app does not forget it.
  Future<void> keepPlace() {
    _pending = _pending
        .then((_) async {
          if (await SubtitleStore.load(id) != null) return;
          final length = duration?.call() ?? 0;
          final initialTags = mergeFilmTags(
            session.tags,
            extractMovieCodes(title),
          );
          await SubtitleStore.save(
            ifEpoch: _epoch,
            SavedSubs(
              id: id,
              // Keep AI suggested clean title if already computed, else raw title.
              title: session.suggestedTitle.isNotEmpty
                  ? session.suggestedTitle
                  : title,
              page: page,
              source: source,
              language: session.language,
              updated: DateTime.now(),
              cues: const [],
              covered: session.covered,
              duration: length > 0 ? length : session.duration,
              pageTitle: pageTitle,
              pageDescription: session.filmDescription,
              tags: initialTags,
            ),
          );
        })
        .catchError((Object _) {});
    return _pending;
  }

  Future<void> _save() async {
    if (session.cues.isEmpty && session.covered.isEmpty) return;
    // Read and unpacked again only when someone else wrote to it since.
    final previous =
        _written != null && SubtitleStore.versionOf(id) == _writtenVersion
        ? _written
        : await SubtitleStore.load(id);
    // Snapshot after the disk lookup so a user revision accepted during that
    // lookup cannot be overwritten by an older background snapshot.
    final cues = List.of(session.cues);
    final covered = session.covered;
    final finished = session.finished;
    final length = duration?.call() ?? 0;
    final language = session.language;
    _savedRevision = session.cueRevision;
    _savedFinished = finished;
    _savedCovered = coveredSeconds(covered);
    final prevUserTitled = previous?.userTitled ?? false;
    final aiGeneratedTitle =
        !prevUserTitled && session.suggestedTitle.isNotEmpty;
    final resolvedTitle = aiGeneratedTitle
        ? session.suggestedTitle
        : (previous?.title.isNotEmpty == true ? previous!.title : title);
    final mergedTags = mergeFilmTags([
      ...?previous?.tags,
      ...session.tags,
      ...extractMovieCodes(resolvedTitle),
    ], const []);
    final next = SavedSubs(
      id: id,
      title: resolvedTitle,
      page: page,
      source: source,
      language: language,
      updated: DateTime.now(),
      cues: cues,
      covered: covered,
      duration: length > 0 ? length : (previous?.duration ?? 0),
      filmContext: session.filmContext.isNotEmpty
          ? session.filmContext
          : previous?.filmContext ?? '',
      complete: session.hasWholeVideo || (previous?.complete ?? false),
      pageTitle: pageTitle.isNotEmpty ? pageTitle : (previous?.pageTitle ?? ''),
      pageDescription: session.filmDescription.isNotEmpty
          ? session.filmDescription
          : (previous?.pageDescription ?? ''),
      tags: mergedTags,
      excludedTagKeys: previous?.excludedTagKeys ?? session.excludedTagKeys,
      userTitled: prevUserTitled,
      aiTitled: aiGeneratedTitle || (previous?.aiTitled ?? false),
      replaceCues: previous?.replaceCues ?? false,
      replaceTags: previous?.replaceTags ?? false,
      speed: previous?.speed ?? 1,
      rating: previous?.rating ?? 0,
    );
    try {
      final before = SubtitleStore.versionOf(id);
      await SubtitleStore.save(ifEpoch: _epoch, next);
      final after = SubtitleStore.versionOf(id);
      _written = after == before + 1 ? next : null;
      _writtenVersion = after;
    } catch (e) {
      AppLog.e('phụ đề', 'Chưa lưu được kết quả: $e');
      rethrow;
    }
  }

  /// Call before the session is disposed.
  Future<void> close() {
    _closed = true;
    _timer?.cancel();
    session.removeListener(_changed);
    return save();
  }
}
