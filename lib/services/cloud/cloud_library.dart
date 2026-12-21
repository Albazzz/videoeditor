import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../app_log.dart';
import 'media_probe.dart';
import 'r2_client.dart';
import 'r2_config.dart';
import 'r2_usage.dart';
import 'storage_quota.dart';

/// Where videos sit in the bucket: `videos/ID.mp4`, with `videos/ID.json`
/// (name, length, size) and `videos/ID.jpg` beside it.
const kCloudPrefix = 'videos/';

/// The "page" the player and the subtitle store know a cloud video by.
const kCloudScheme = 'vsub-cloud:';

String newCloudId() {
  final r = Random.secure();
  final tail = List.generate(
    6,
    (_) => r.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();
  return '${DateTime.now().millisecondsSinceEpoch.toRadixString(36)}$tail';
}

class CloudVideo {
  const CloudVideo({
    required this.id,
    required this.key,
    required this.name,
    required this.size,
    this.storedBytes = 0,
    this.created,
    this.info = const MediaInfo(),
    this.hasThumb = false,
    this.metaEtag = '',
    this.speed = 1,
  });

  final String id, key, name, metaEtag;

  /// The video file's size.
  final int size;

  /// Everything kept for it (video, metadata, thumbnail).
  final int storedBytes;
  final DateTime? created;
  final MediaInfo info;
  final bool hasThumb;
  final double speed;

  String get page => '$kCloudScheme$key';
  String get metaKey => '$kCloudPrefix$id.json';
  String get thumbKey => '$kCloudPrefix$id.jpg';

  CloudVideo copyWith({String? name, String? metaEtag}) => CloudVideo(
    id: id,
    key: key,
    name: name ?? this.name,
    size: size,
    storedBytes: storedBytes,
    created: created,
    info: info,
    hasThumb: hasThumb,
    metaEtag: metaEtag ?? this.metaEtag,
    speed: speed,
  );

  Map<String, Object?> toJson() => {
    'id': id,
    'key': key,
    'name': name,
    'size': size,
    'stored': storedBytes,
    'created': created?.millisecondsSinceEpoch,
    'info': info.toJson(),
    'thumb': hasThumb,
    'metaEtag': metaEtag,
    if (speed != 1) 'speed': speed,
  };

  static CloudVideo fromJson(Map<String, Object?> j) => CloudVideo(
    id: '${j['id']}',
    key: '${j['key']}',
    name: '${j['name'] ?? ''}',
    size: (j['size'] as num?)?.toInt() ?? 0,
    storedBytes: (j['stored'] as num?)?.toInt() ?? 0,
    created: j['created'] == null
        ? null
        : j['created'] is num
        ? DateTime.fromMillisecondsSinceEpoch((j['created'] as num).toInt())
        : DateTime.tryParse('${j['created']}'),
    info: MediaInfo.fromJson(
      (j['info'] as Map?)?.cast<String, Object?>() ?? const {},
    ),
    hasThumb: j['thumb'] == true,
    metaEtag: '${j['metaEtag'] ?? ''}',
    speed: (j['speed'] as num?)?.toDouble() ?? 1,
  );

  /// The metadata file kept next to the video.
  static Map<String, Object?> meta({
    required String name,
    required int size,
    required MediaInfo info,
    required DateTime created,
    double speed = 1,
  }) => {
    'name': name,
    'size': size,
    ...info.toJson(),
    'created': created.toIso8601String(),
    if (speed != 1) 'speed': speed,
  };
}

/// The videos in your R2 bucket, kept on the device so the list opens
/// without asking R2. It is asked only when you open the Cloud tab after a
/// while, pull to refresh, or before an upload (to check the space).
class CloudLibrary extends ChangeNotifier {
  CloudLibrary({
    R2Settings? settings,
    @visibleForTesting this.makeClient,
    @visibleForTesting Directory? dir,
  }) : settings = settings ?? R2Settings.instance,
       _dirOverride = dir;

  static final instance = CloudLibrary();

  final R2Settings settings;
  final R2Client Function(R2Config config)? makeClient;
  final Directory? _dirOverride;

  late final quota = StorageQuota(limit: settings.limitBytes);
  List<CloudVideo> videos = const [];
  String problem = '';
  bool busy = false;
  DateTime? refreshedAt;
  int _successfulLists = 0;
  int get successfulLists => _successfulLists;
  bool _partsMeasured = false;

  /// Unfinished uploads this device will carry on; never cleaned away.
  final keepUploads = <String>{};

  bool get configured => settings.config.complete;

  R2Client? _client;
  R2Config? _clientConfig;
  Future<void>? _loading;

  R2Client client() {
    final config = settings.config;
    if (_client == null || !identical(config, _clientConfig)) {
      _client?.close();
      _client = makeClient?.call(config) ?? R2Client(config);
      _clientConfig = config;
    }
    return _client!;
  }

  Future<Directory> _dir() async {
    final d =
        _dirOverride ??
        Directory(
          p.join((await getApplicationSupportDirectory()).path, 'cloud'),
        );
    await d.create(recursive: true);
    return d;
  }

  Future<File> _cacheFile() async =>
      File(p.join((await _dir()).path, 'list.json'));
  Future<Directory> _thumbDir() async {
    final d = Directory(p.join((await _dir()).path, 'thumbs'));
    await d.create(recursive: true);
    return d;
  }

  Future<void> load() => _loading ??= _load();

  Future<void> _load() async {
    await settings.load();
    await R2Usage.instance.load();
    quota.limit = settings.limitBytes;
    _seenConfig = settings.config;
    settings.addListener(_settingsChanged);
    try {
      final f = await _cacheFile();
      if (await f.exists()) {
        final j = jsonDecode(await f.readAsString()) as Map<String, Object?>;
        if (j['bucket'] == settings.config.bucket) {
          videos = [
            for (final v in (j['videos'] as List? ?? const []))
              CloudVideo.fromJson((v as Map).cast<String, Object?>()),
          ];
          quota.measure(objects: (j['objects'] as num?)?.toInt() ?? 0);
          quota.measuredAt = null;
          final at = j['refreshedAt'] as num?;
          refreshedAt = at == null
              ? null
              : DateTime.fromMillisecondsSinceEpoch(at.toInt());
        }
      }
    } catch (e) {
      AppLog.e('cloud', 'Không đọc được danh sách cloud đã lưu: $e');
    }
    notifyListeners();
  }

  R2Config? _seenConfig;
  void _settingsChanged() {
    quota.limit = settings.limitBytes;
    if (_seenConfig != null && !identical(_seenConfig, settings.config)) {
      // Another bucket or key: what was listed no longer applies.
      videos = const [];
      refreshedAt = null;
      _partsMeasured = false;
      problem = '';
    }
    _seenConfig = settings.config;
    notifyListeners();
  }

  Future<void> _saveCache() async {
    try {
      final f = await _cacheFile();
      await f.writeAsString(
        jsonEncode({
          'bucket': settings.config.bucket,
          'objects': quota.objects,
          'refreshedAt': refreshedAt?.millisecondsSinceEpoch,
          'videos': [for (final v in videos) v.toJson()],
        }),
      );
    } catch (_) {}
  }

  Future<void>? _refreshing;

  /// Lists the bucket again. Without [force] it does nothing when the list
  /// is less than 10 minutes old.
  Future<void> refresh({bool force = false}) {
    if (!configured) {
      problem = 'Chưa nhập key Cloudflare R2 (Cài đặt → Cloudflare R2)';
      notifyListeners();
      return Future.value();
    }
    final at = refreshedAt;
    if (!force &&
        at != null &&
        quota.measured &&
        DateTime.now().difference(at) < const Duration(minutes: 10)) {
      return Future.value();
    }
    return _refreshing ??= _refresh().whenComplete(() => _refreshing = null);
  }

  Future<void> _refresh() async {
    await load();
    busy = true;
    notifyListeners();
    try {
      final config = settings.config;
      final c = client();
      final objects = await c.listObjects();
      _partsMeasured = true;
      final parts = await _unfinishedParts(c);
      final listed = await _build(c, objects);
      if (!identical(settings.config, config)) return;
      quota.measure(
        objects: objects.fold(0, (a, b) => a + b.size),
        parts: parts,
      );
      videos = listed;
      refreshedAt = DateTime.now();
      _successfulLists++;
      problem = '';
      await _saveCache();
    } on R2Error catch (e) {
      problem = e.message;
      rethrow;
    } catch (e) {
      problem = '$e';
      rethrow;
    } finally {
      busy = false;
      await R2Usage.instance.save();
      notifyListeners();
    }
  }

  Future<void> refreshQuota() async {
    final before = successfulLists;
    await refresh(force: true);
    if (successfulLists <= before || !_partsMeasured || !configured) {
      throw const R2Error(
        'R2 chưa cho kiểm tra đủ dung lượng, gồm các lượt tải lên dở',
      );
    }
  }

  /// A key may be allowed to read and write objects but not to list
  /// multipart uploads (R2 answers 403). Then unfinished parts count as 0
  /// instead of failing the whole listing.
  static bool _notAllowed(R2Error e) =>
      e.status == 401 || e.status == 403 || e.status == 501;

  /// Bytes held by unfinished multipart uploads, by upload id.
  Future<Map<String, int>> _unfinishedParts(R2Client c) async {
    List<R2Upload> uploads;
    try {
      uploads = await c.listUploads();
    } on R2Error catch (e) {
      if (!_notAllowed(e)) rethrow;
      _partsMeasured = false;
      AppLog.i(
        'cloud',
        'Không liệt kê được lượt tải lên dở (${e.status}), coi như 0: '
            '${e.message}',
      );
      return const {};
    }
    uploads = await _cleanStale(c, uploads);
    final parts = <String, int>{};
    for (final u in uploads) {
      try {
        final list = await c.listParts(u.key, u.uploadId);
        parts[u.uploadId] = list.fold(0, (a, b) => a + b.size);
      } on R2Error catch (e) {
        if (e.missingUpload) continue;
        if (!_notAllowed(e)) rethrow;
        _partsMeasured = false;
        AppLog.i(
          'cloud',
          'Không đọc được các phần của ${u.key} (${e.status}), coi như 0',
        );
        parts[u.uploadId] = 0;
      }
    }
    return parts;
  }

  /// Aborts uploads left over for more than a day (they take space),
  /// at most once a day. Returns those still open. Never fails: a key
  /// not allowed to abort just leaves them for R2's lifecycle rule.
  Future<List<R2Upload>> _cleanStale(R2Client c, List<R2Upload> all) async {
    final SharedPreferences prefs;
    try {
      prefs = await SharedPreferences.getInstance();
    } catch (e) {
      AppLog.e('cloud', 'Bỏ qua dọn lượt tải lên dở: $e');
      return all;
    }
    final last = prefs.getInt('r2LastCleanup') ?? 0;
    final now = DateTime.now();
    if (now.millisecondsSinceEpoch - last < 86400000) return all;
    final open = <R2Upload>[];
    for (final u in all) {
      final old =
          u.initiated != null &&
          now.difference(u.initiated!) > const Duration(hours: 24);
      if (old && !keepUploads.contains(u.uploadId)) {
        try {
          await c.abortUpload(u.key, u.uploadId);
          AppLog.i('cloud', 'Dọn lượt tải lên dở: ${u.key}');
          continue;
        } on R2Error catch (e) {
          AppLog.i(
            'cloud',
            'Không dọn được lượt tải lên dở ${u.key} (${e.status}): '
                '${e.message}',
          );
        } catch (e) {
          AppLog.i('cloud', 'Không dọn được lượt tải lên dở ${u.key}: $e');
        }
      }
      open.add(u);
    }
    try {
      await prefs.setInt('r2LastCleanup', now.millisecondsSinceEpoch);
    } catch (_) {}
    return open;
  }

  Future<List<CloudVideo>> _build(R2Client c, List<R2Object> objects) async {
    final known = {for (final v in videos) v.id: v};
    final byId = <String, List<R2Object>>{};
    for (final o in objects) {
      if (!o.key.startsWith(kCloudPrefix)) continue;
      final rest = o.key.substring(kCloudPrefix.length);
      if (rest.contains('/')) continue;
      final dot = rest.lastIndexOf('.');
      final id = dot <= 0 ? rest : rest.substring(0, dot);
      byId.putIfAbsent(id, () => []).add(o);
    }
    final out = <CloudVideo>[];
    for (final e in byId.entries) {
      final id = e.key;
      final files = e.value;
      final video = files
          .where((o) => !o.key.endsWith('.json') && !o.key.endsWith('.jpg'))
          .firstOrNull;
      if (video == null) continue;
      final meta = files.where((o) => o.key.endsWith('.json')).firstOrNull;
      final thumb = files.any((o) => o.key.endsWith('.jpg'));
      final stored = files.fold(0, (a, b) => a + b.size);
      final old = known[id];
      if (old != null && meta != null && old.metaEtag == meta.etag) {
        out.add(
          CloudVideo(
            id: id,
            key: video.key,
            name: old.name,
            size: video.size,
            storedBytes: stored,
            created: old.created ?? video.modified,
            info: old.info,
            hasThumb: thumb,
            metaEtag: meta.etag,
            speed: old.speed,
          ),
        );
        continue;
      }
      var name = p.basename(video.key);
      var info = const MediaInfo();
      var speed = 1.0;
      DateTime? created = video.modified;
      if (meta != null) {
        try {
          final bytes = await c.getBytes(meta.key);
          if (bytes != null) {
            final j = jsonDecode(utf8.decode(bytes)) as Map<String, Object?>;
            name = '${j['name'] ?? name}';
            info = MediaInfo.fromJson(j);
            speed = (j['speed'] as num?)?.toDouble() ?? 1;
            created = DateTime.tryParse('${j['created']}') ?? created;
          }
        } catch (_) {}
      }
      out.add(
        CloudVideo(
          id: id,
          key: video.key,
          name: name,
          size: video.size,
          storedBytes: stored,
          created: created,
          info: info,
          hasThumb: thumb,
          metaEtag: meta?.etag ?? '',
          speed: speed,
        ),
      );
    }
    out.sort(
      (a, b) => (b.created ?? DateTime(0)).compareTo(a.created ?? DateTime(0)),
    );
    return out;
  }

  /// An upload finished: shown at once, without listing the bucket.
  Future<void> added(CloudVideo v) async {
    videos = [v, ...videos.where((x) => x.id != v.id)];
    await _saveCache();
    notifyListeners();
  }

  Future<void> delete(CloudVideo v) async {
    final c = client();
    await c.delete(v.key);
    await c.delete(v.metaKey);
    if (v.hasThumb) await c.delete(v.thumbKey);
    quota.removed(v.storedBytes > 0 ? v.storedBytes : v.size);
    videos = videos.where((x) => x.id != v.id).toList();
    try {
      final t = File(p.join((await _thumbDir()).path, '${v.id}.jpg'));
      if (await t.exists()) await t.delete();
    } catch (_) {}
    await _saveCache();
    await R2Usage.instance.save();
    notifyListeners();
  }

  Future<void> rename(CloudVideo v, String name) async {
    final clean = name.trim();
    if (clean.isEmpty || clean == v.name) return;
    await client().putBytes(
      v.metaKey,
      utf8.encode(
        jsonEncode(
          CloudVideo.meta(
            name: clean,
            size: v.size,
            info: v.info,
            created: v.created ?? DateTime.now(),
            speed: v.speed,
          ),
        ),
      ),
      contentType: 'application/json',
    );
    // The next listing reads the new metadata once.
    videos = [
      for (final x in videos)
        x.id == v.id ? x.copyWith(name: clean, metaEtag: '') : x,
    ];
    await _saveCache();
    notifyListeners();
  }

  CloudVideo? byKey(String key) =>
      videos.where((v) => v.key == key).firstOrNull;

  /// A fresh link for the player or a download.
  Uri linkFor(
    String key, {
    Duration expires = const Duration(hours: 1),
    bool head = false,
  }) => client().presignGet(key, expires: expires, head: head);

  final _thumbs = <String, Future<File?>>{};

  /// The thumbnail, fetched once and kept on the device.
  Future<File?> thumbnail(CloudVideo v) {
    if (!v.hasThumb || !configured) return Future.value();
    return _thumbs[v.id] ??= () async {
      final f = File(p.join((await _thumbDir()).path, '${v.id}.jpg'));
      if (await f.exists()) return f;
      try {
        final bytes = await client().getBytes(v.thumbKey);
        if (bytes == null) return null;
        await f.writeAsBytes(bytes);
        return f;
      } catch (_) {
        _thumbs.remove(v.id);
        return null;
      }
    }();
  }

  /// Puts a thumbnail made here into the device's cache (after an upload).
  Future<void> keepThumbnail(String id, File jpg) async {
    try {
      await jpg.copy(p.join((await _thumbDir()).path, '$id.jpg'));
    } catch (_) {}
  }

  Future<int> cacheSize() async {
    var total = 0;
    try {
      await for (final e in (await _thumbDir()).list()) {
        if (e is File) total += await e.length();
      }
    } catch (_) {}
    return total;
  }

  Future<void> clearCache() async {
    _thumbs.clear();
    try {
      final d = await _thumbDir();
      if (await d.exists()) await d.delete(recursive: true);
    } catch (_) {}
  }
}

/// Whether a subtitle-store page is a cloud video.
bool isCloudPage(String page) => page.startsWith(kCloudScheme);
String cloudKeyOf(String page) => page.substring(kCloudScheme.length);
