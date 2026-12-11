import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../app_log.dart';
import '../cloud/media_probe.dart' show contentTypeFor;
import 'downloads.dart' show fileSha256;

/// The "page" the player and the subtitle store know a computer's video by.
const kPcScheme = 'vsub-pc:';

const kVideoExtensions = {
  '.mp4',
  '.mov',
  '.m4v',
  '.mkv',
  '.webm',
  '.avi',
  '.ts',
};

/// A byte range asked for with `Range: bytes=...`.
class ByteRange {
  const ByteRange(this.start, this.end);
  final int start, end;
  int get length => end - start + 1;
}

/// The range to send for [header] in a file of [total] bytes: null for the
/// whole file, or throws [RangeError] when it cannot be served (416).
ByteRange? parseRange(String? header, int total) {
  if (header == null || header.trim().isEmpty) return null;
  final h = header.trim();
  if (!h.startsWith('bytes=')) return null;
  // Several ranges: the first is enough for players.
  final spec = h.substring(6).split(',').first.trim();
  final m = RegExp(r'^(\d*)-(\d*)$').firstMatch(spec);
  if (m == null) return null;
  final a = m.group(1)!, b = m.group(2)!;
  if (a.isEmpty && b.isEmpty) return null;
  int start, end;
  if (a.isEmpty) {
    final n = int.parse(b);
    if (n == 0) throw RangeError('empty suffix');
    start = total - n < 0 ? 0 : total - n;
    end = total - 1;
  } else {
    start = int.parse(a);
    end = b.isEmpty ? total - 1 : int.parse(b);
    if (end >= total) end = total - 1;
  }
  if (start >= total || start > end) throw RangeError('outside the file');
  return ByteRange(start, end);
}

/// Sends [file] (or the part asked for) without reading it into memory.
Future<void> serveFile(
  HttpRequest req,
  File file, {
  void Function(int end, int total)? onServed,
}) async {
  final res = req.response;
  final total = await file.length();
  res.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
  res.headers.set(HttpHeaders.contentTypeHeader, contentTypeFor(file.path));
  ByteRange? range;
  try {
    range = parseRange(req.headers.value(HttpHeaders.rangeHeader), total);
  } on RangeError {
    res.statusCode = HttpStatus.requestedRangeNotSatisfiable;
    res.headers.set(HttpHeaders.contentRangeHeader, 'bytes */$total');
    res.contentLength = 0;
    await res.close();
    return;
  }
  final start = range?.start ?? 0;
  final end = range?.end ?? total - 1;
  if (range != null) {
    res.statusCode = HttpStatus.partialContent;
    res.headers.set(HttpHeaders.contentRangeHeader, 'bytes $start-$end/$total');
  }
  res.contentLength = total == 0 ? 0 : end - start + 1;
  if (req.method == 'HEAD' || total == 0) {
    await res.close();
    return;
  }
  var sent = start;
  try {
    await res.addStream(
      file.openRead(start, end + 1).map((chunk) {
        sent += chunk.length;
        onServed?.call(sent, total);
        return chunk;
      }),
    );
    await res.close();
  } catch (_) {
    // The player stopped reading (seek, pause, closed): normal.
  }
}

/// HMAC so a link to one file works only for a paired phone and only until
/// it expires.
String mediaToken(List<int> key, String id, int expires) =>
    Hmac(sha256, key).convert(utf8.encode('$id\n$expires')).toString();

bool sameToken(String a, String b) {
  if (a.length != b.length) return false;
  var diff = 0;
  for (var i = 0; i < a.length; i++) {
    diff |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
  }
  return diff == 0;
}

/// A video the computer shares (in a shared folder, or offered).
class PcMediaFile {
  const PcMediaFile({
    required this.id,
    required this.name,
    required this.size,
    this.modified = 0,
    this.folder = '',
  });
  final String id, name, folder;
  final int size, modified;

  Map<String, Object?> toJson() => {
    'id': id,
    'name': name,
    'size': size,
    'modified': modified,
    'folder': folder,
  };

  static PcMediaFile fromJson(Map<String, Object?> j) => PcMediaFile(
    id: '${j['id']}',
    name: '${j['name'] ?? ''}',
    size: (j['size'] as num?)?.toInt() ?? 0,
    modified: (j['modified'] as num?)?.toInt() ?? 0,
    folder: '${j['folder'] ?? ''}',
  );
}

enum OfferState { preparing, ready, accepted, done, declined, failed }

/// A video the computer asks the phone to take.
class PcOffer {
  PcOffer({
    required this.id,
    required this.path,
    required this.name,
    required this.size,
    this.sha256 = '',
    this.state = OfferState.preparing,
    this.served = 0,
  });
  final String id, path, name;
  final int size;
  String sha256;
  OfferState state;

  /// How far the phone has read (for the computer's progress bar).
  int served;

  Map<String, Object?> toWire() => {
    'id': id,
    'name': name,
    'size': size,
    'sha256': sha256,
  };

  Map<String, Object?> toJson() => {
    ...toWire(),
    'path': path,
    'state': state.name,
  };

  static PcOffer fromJson(Map<String, Object?> j) => PcOffer(
    id: '${j['id']}',
    path: '${j['path'] ?? ''}',
    name: '${j['name'] ?? ''}',
    size: (j['size'] as num?)?.toInt() ?? 0,
    sha256: '${j['sha256'] ?? ''}',
    state: OfferState.values.firstWhere(
      (s) => s.name == j['state'],
      orElse: () => OfferState.ready,
    ),
  );
}

/// A file the phone sent to the computer.
class PcReceived {
  PcReceived({
    required this.id,
    required this.name,
    required this.path,
    required this.size,
    required this.sha256,
    this.ok = false,
  });
  final String id, name, path, sha256;
  final int size;
  bool ok;
}

/// What the computer does with the media requests (the sync server only
/// checks the pairing and carries them).
abstract class PcMediaHandler {
  Future<List<PcMediaFile>> list();
  Future<List<PcOffer>> offers();
  Future<void> answer(String id, String answer);

  /// A file the phone may read, or null when it is not shared.
  Future<File?> fileFor(String id);
  void served(String id, int end, int total) {}

  /// Saves a file the phone sends; returns its id, size and SHA-256.
  Future<Map<String, Object?>> receive(HttpRequest req, String name);
  Future<void> confirmReceived(String id, bool ok);
}

String _idFor(String path) =>
    sha1.convert(utf8.encode(p.normalize(path))).toString().substring(0, 24);

/// The computer's side: folders you chose to share, videos you offered
/// the phone, and files the phone sent. Nothing outside those is ever
/// served; the phone names files by id, never by path.
class PcMediaShare extends ChangeNotifier implements PcMediaHandler {
  PcMediaShare({
    @visibleForTesting Directory? inbox,
    @visibleForTesting this.store = true,
  }) : _inboxOverride = inbox;

  final Directory? _inboxOverride;
  final bool store;
  List<String> folders = [];
  final _offers = <String, PcOffer>{};
  final _index = <String, String>{};
  final fromPhone = <PcReceived>[];
  bool _loaded = false;

  List<PcOffer> get allOffers => _offers.values.toList();

  Future<void> load() async {
    if (_loaded) return;
    _loaded = true;
    if (!store) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      folders = prefs.getStringList('pcShareFolders') ?? [];
      final raw = jsonDecode(prefs.getString('pcOffers') ?? '[]') as List;
      for (final j in raw) {
        final o = PcOffer.fromJson((j as Map).cast<String, Object?>());
        if (o.state == OfferState.preparing) continue;
        if (o.state == OfferState.accepted) o.state = OfferState.ready;
        if (await File(o.path).exists()) _offers[o.id] = o;
      }
    } catch (e) {
      AppLog.e('máy tính', 'Không đọc được danh sách chia sẻ: $e');
    }
    notifyListeners();
  }

  Future<void> _save() async {
    if (!store) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList('pcShareFolders', folders);
      await prefs.setString(
        'pcOffers',
        jsonEncode([
          for (final o in _offers.values)
            if (o.state != OfferState.preparing) o.toJson(),
        ]),
      );
    } catch (_) {}
  }

  Future<void> addFolder(String path) async {
    await load();
    final n = p.normalize(path);
    if (folders.any((f) => p.equals(f, n))) return;
    folders = [...folders, n];
    _index.clear();
    await _save();
    notifyListeners();
  }

  Future<void> removeFolder(String path) async {
    folders = folders.where((f) => !p.equals(f, path)).toList();
    _index.clear();
    await _save();
    notifyListeners();
  }

  /// Offers [paths] to the phone. Their SHA-256 is worked out first so
  /// the phone can check what it got.
  Future<void> offer(List<String> paths) async {
    await load();
    for (final path in paths) {
      final f = File(path);
      if (!await f.exists()) continue;
      final r = Random.secure();
      final id =
          'o${List.generate(8, (_) => r.nextInt(256).toRadixString(16).padLeft(2, '0')).join()}';
      final o = PcOffer(
        id: id,
        path: path,
        name: p.basename(path),
        size: await f.length(),
      );
      _offers[id] = o;
      notifyListeners();
      unawaited(() async {
        try {
          o.sha256 = await fileSha256(path);
          if (_offers.containsKey(id)) o.state = OfferState.ready;
        } catch (e) {
          o.state = OfferState.failed;
          AppLog.e('máy tính', 'Không đọc được ${o.name}: $e');
        }
        await _save();
        notifyListeners();
      }());
    }
  }

  Future<void> removeOffer(String id) async {
    _offers.remove(id);
    await _save();
    notifyListeners();
  }

  Future<void> _scan() async {
    _index.clear();
    var count = 0;
    for (final folder in folders) {
      final dir = Directory(folder);
      if (!await dir.exists()) continue;
      try {
        await for (final e in dir.list(recursive: true, followLinks: false)) {
          if (e is! File) continue;
          if (!kVideoExtensions.contains(p.extension(e.path).toLowerCase())) {
            continue;
          }
          _index[_idFor(e.path)] = e.path;
          if (++count >= 5000) return;
        }
      } catch (e) {
        AppLog.e('máy tính', 'Không đọc hết thư mục $folder: $e');
      }
    }
  }

  bool _inShared(String path) =>
      folders.any((f) => p.isWithin(f, path) || p.equals(f, p.dirname(path)));

  @override
  Future<List<PcMediaFile>> list() async {
    await load();
    await _scan();
    final out = <PcMediaFile>[];
    for (final e in _index.entries) {
      try {
        final s = await File(e.value).stat();
        final folder = folders.firstWhere(
          (f) => p.isWithin(f, e.value),
          orElse: () => '',
        );
        out.add(
          PcMediaFile(
            id: e.key,
            name: p.basename(e.value),
            size: s.size,
            modified: s.modified.millisecondsSinceEpoch,
            folder: p.basename(folder),
          ),
        );
      } catch (_) {}
    }
    out.sort((a, b) => b.modified.compareTo(a.modified));
    return out;
  }

  @override
  Future<List<PcOffer>> offers() async {
    await load();
    return [
      for (final o in _offers.values)
        if (o.state == OfferState.ready || o.state == OfferState.accepted) o,
    ];
  }

  @override
  Future<void> answer(String id, String answer) async {
    final o = _offers[id];
    if (o == null) return;
    o.state = switch (answer) {
      'accept' => OfferState.accepted,
      'done' => OfferState.done,
      'decline' => OfferState.declined,
      _ => o.state,
    };
    if (o.state == OfferState.done) o.served = o.size;
    AppLog.i(
      'máy tính',
      'Điện thoại ${switch (answer) {
        'accept' => 'nhận',
        'done' => 'đã nhận xong',
        _ => 'từ chối',
      }} ${o.name}',
    );
    await _save();
    notifyListeners();
  }

  @override
  Future<File?> fileFor(String id) async {
    await load();
    final o = _offers[id];
    if (o != null) {
      if (o.state == OfferState.declined || o.state == OfferState.preparing) {
        return null;
      }
      final f = File(o.path);
      return await f.exists() ? f : null;
    }
    var path = _index[id];
    if (path == null) {
      await _scan();
      path = _index[id];
    }
    if (path == null || !_inShared(path)) return null;
    final f = File(path);
    return await f.exists() ? f : null;
  }

  DateTime _lastServedNotice = DateTime(0);

  @override
  void served(String id, int end, int total) {
    final o = _offers[id];
    if (o == null || end <= o.served) return;
    o.served = end;
    final now = DateTime.now();
    if (now.difference(_lastServedNotice).inMilliseconds > 300) {
      _lastServedNotice = now;
      notifyListeners();
    }
  }

  Future<Directory> inbox() async {
    final d =
        _inboxOverride ??
        Directory(
          p.join(
            (await getDownloadsDirectory() ??
                    await getApplicationDocumentsDirectory())
                .path,
            'Video Sub',
          ),
        );
    await d.create(recursive: true);
    return d;
  }

  /// A cloud video downloaded on the computer goes into the same folder
  /// as files from the phone. Returns its path.
  Future<String> keep(File part, String name) async {
    final dir = await inbox();
    var safe = p.basename(name.replaceAll('\\', '/')).trim();
    safe = safe.replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1F]'), '_');
    if (safe.isEmpty || safe == '.' || safe == '..') safe = 'video.mp4';
    var target = p.join(dir.path, safe);
    var n = 1;
    while (await File(target).exists()) {
      target = p.join(
        dir.path,
        '${p.basenameWithoutExtension(safe)} (${n++})${p.extension(safe)}',
      );
    }
    try {
      await part.rename(target);
    } on FileSystemException {
      // Another drive: copy, then remove the piece.
      await part.copy(target);
      await part.delete();
    }
    return target;
  }

  @override
  Future<Map<String, Object?>> receive(HttpRequest req, String name) async {
    final dir = await inbox();
    // Only the name: anything that looks like a path is dropped.
    var safe = p.basename(name.replaceAll('\\', '/')).trim();
    safe = safe.replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1F]'), '_');
    if (safe.isEmpty || safe == '.' || safe == '..') safe = 'video.mp4';
    var target = p.join(dir.path, safe);
    var n = 1;
    while (await File(target).exists()) {
      target = p.join(
        dir.path,
        '${p.basenameWithoutExtension(safe)} (${n++})${p.extension(safe)}',
      );
    }
    final part = File('$target.part');
    final sink = part.openWrite();
    final hash = AccumulatorSink<Digest>();
    final hasher = sha256.startChunkedConversion(hash);
    var size = 0;
    try {
      await for (final chunk in req) {
        sink.add(chunk);
        hasher.add(chunk);
        size += chunk.length;
      }
      await sink.flush();
      await sink.close();
    } catch (e) {
      await sink.close();
      if (await part.exists()) await part.delete();
      rethrow;
    }
    hasher.close();
    final expected = req.headers.contentLength;
    if (expected >= 0 && expected != size) {
      await part.delete();
      throw StateError('Nhận thiếu: $size / $expected byte');
    }
    await part.rename(target);
    final digest = hash.events.single.toString();
    final id = 'r${fromPhone.length}${DateTime.now().millisecondsSinceEpoch}';
    fromPhone.insert(
      0,
      PcReceived(
        id: id,
        name: p.basename(target),
        path: target,
        size: size,
        sha256: digest,
      ),
    );
    notifyListeners();
    return {'id': id, 'size': size, 'sha256': digest};
  }

  @override
  Future<void> confirmReceived(String id, bool ok) async {
    final r = fromPhone.where((x) => x.id == id).firstOrNull;
    if (r == null) return;
    if (ok) {
      r.ok = true;
      AppLog.i('máy tính', 'Nhận từ điện thoại: ${r.name}');
    } else {
      fromPhone.remove(r);
      try {
        await File(r.path).delete();
      } catch (_) {}
      AppLog.e('máy tính', 'File từ điện thoại bị lỗi, đã xoá: ${r.name}');
    }
    notifyListeners();
  }
}

/// Collects the digest a chunked hash produces.
class AccumulatorSink<T> implements Sink<T> {
  final events = <T>[];
  @override
  void add(T event) => events.add(event);
  @override
  void close() {}
}
