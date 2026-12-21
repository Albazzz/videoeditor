import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../app_log.dart';

enum DownloadState { waiting, running, verifying, paused, failed, done }

/// A video coming to the device: from the cloud (`vsub-cloud:KEY`) or the
/// computer (`vsub-pc:ID`).
class DownloadTask {
  DownloadTask({
    required this.id,
    required this.source,
    required this.name,
    this.total = 0,
    this.sha256 = '',
    this.offerId = '',
    this.state = DownloadState.waiting,
    this.error = '',
    this.savedPath = '',
  });

  final String id, source, name;

  /// SHA-256 the sender worked out; checked before the file is kept.
  final String sha256;

  /// The computer's offer this answers (to say it arrived).
  final String offerId;
  int total;
  DownloadState state;
  String error, savedPath;

  int received = 0;
  double speed = 0;

  double? get progress => total <= 0 ? null : (received / total).clamp(0, 1);
  Duration? get remaining => speed <= 0 || total <= 0
      ? null
      : Duration(seconds: ((total - received) / speed).round());

  Map<String, Object?> toJson() => {
    'id': id,
    'source': source,
    'name': name,
    'total': total,
    'sha256': sha256,
    'offerId': offerId,
    'state': state.name,
    'error': error,
    'savedPath': savedPath,
  };

  static DownloadTask fromJson(Map<String, Object?> j) => DownloadTask(
    id: '${j['id']}',
    source: '${j['source']}',
    name: '${j['name'] ?? ''}',
    total: (j['total'] as num?)?.toInt() ?? 0,
    sha256: '${j['sha256'] ?? ''}',
    offerId: '${j['offerId'] ?? ''}',
    state: DownloadState.values.firstWhere(
      (s) => s.name == j['state'],
      orElse: () => DownloadState.paused,
    ),
    error: '${j['error'] ?? ''}',
    savedPath: '${j['savedPath'] ?? ''}',
  );
}

class DownloadError implements Exception {
  const DownloadError(this.message, {this.retry = true});
  final String message;
  final bool retry;
  @override
  String toString() => message;
}

/// Turns a task's source into a link to read (fresh each attempt, so an
/// expired signature or token never stops a download).
typedef LinkResolver = Future<Uri> Function(String source);

/// Where a finished file goes; returns its final path.
typedef FileKeeper = Future<String> Function(File part, String name);

/// Downloads read in pieces with Range: a dropped connection carries on
/// from the bytes already on disk (in a `.part` file outside the library),
/// nothing is held in memory, and the file joins the library only when it
/// is whole and its check matches.
class Downloads extends ChangeNotifier {
  Downloads({@visibleForTesting Directory? dir, HttpClient? http})
    : _dirOverride = dir,
      _http =
          http ??
          (HttpClient()..connectionTimeout = const Duration(seconds: 15));

  static final instance = Downloads();

  /// Uses the normal resumable downloader for a file that belongs to a
  /// processing operation instead of the user's video library.
  static Future<File> forProcessing({
    required Directory dir,
    required String source,
    required LinkResolver resolve,
    required int total,
    required String etag,
    required String name,
    void Function(DownloadTask task)? progress,
  }) async {
    final download = Downloads(dir: dir);
    final task = DownloadTask(
      id: 'input',
      source: source,
      name: name,
      total: total,
      state: DownloadState.running,
    );
    void notify() => progress?.call(task);
    download.register(source, resolve);
    download.addListener(notify);
    try {
      await download._run(task, etag: etag);
      if (task.state != DownloadState.done) throw DownloadError(task.error);
      return File(task.savedPath);
    } finally {
      download._http.close(force: true);
      download.dispose();
    }
  }

  final Directory? _dirOverride;
  final HttpClient _http;
  final _tasks = <DownloadTask>[];
  List<DownloadTask> get tasks => List.unmodifiable(_tasks);
  final _resolvers = <String, LinkResolver>{};
  FileKeeper? keeper;

  /// Called when a task finished (to tell the computer, refresh a list).
  void Function(DownloadTask task)? onDone;

  /// Checked before a cloud download starts (Wi-Fi only setting).
  Future<String?> Function(DownloadTask task)? beforeStart;
  bool _loaded = false;
  final _running = <String, HttpClientRequest?>{};
  static const atOnce = 2;

  @visibleForTesting
  Duration retryWait = const Duration(seconds: 2);

  /// Sources starting with [prefix] are read through [resolve].
  void register(String prefix, LinkResolver resolve) =>
      _resolvers[prefix] = resolve;

  Future<Directory> _dir() async {
    final d =
        _dirOverride ??
        Directory(
          p.join((await getApplicationSupportDirectory()).path, 'downloads'),
        );
    await d.create(recursive: true);
    return d;
  }

  Future<File> _partFile(DownloadTask t) async =>
      File(p.join((await _dir()).path, '${t.id}.part'));

  Future<void> load() async {
    if (_loaded) return;
    _loaded = true;
    try {
      final f = File(p.join((await _dir()).path, 'tasks.json'));
      if (await f.exists()) {
        for (final j in jsonDecode(await f.readAsString()) as List) {
          final t = DownloadTask.fromJson((j as Map).cast<String, Object?>());
          if (t.state == DownloadState.running ||
              t.state == DownloadState.verifying ||
              t.state == DownloadState.waiting) {
            t.state = DownloadState.paused;
          }
          final part = await _partFile(t);
          if (await part.exists()) t.received = await part.length();
          if (t.state == DownloadState.done) t.received = t.total;
          _tasks.add(t);
        }
      }
    } catch (e) {
      AppLog.e('tải về', 'Không đọc được danh sách tải về: $e');
    }
    notifyListeners();
  }

  Future<void> _save() async {
    try {
      final f = File(p.join((await _dir()).path, 'tasks.json'));
      await f.writeAsString(jsonEncode([for (final t in _tasks) t.toJson()]));
    } catch (_) {}
  }

  DownloadTask? taskFor(String source) => _tasks
      .where((t) => t.source == source && t.state != DownloadState.done)
      .lastOrNull;

  /// The latest task for [source], finished or not.
  DownloadTask? lastFor(String source) =>
      _tasks.where((t) => t.source == source).lastOrNull;

  Future<DownloadTask> add({
    required String source,
    required String name,
    int total = 0,
    String sha256 = '',
    String offerId = '',
  }) async {
    await load();
    final existing = taskFor(source);
    if (existing != null) {
      resume(existing.id);
      return existing;
    }
    final t = DownloadTask(
      id: '${DateTime.now().microsecondsSinceEpoch}',
      source: source,
      name: name,
      total: total,
      sha256: sha256,
      offerId: offerId,
    );
    _tasks.add(t);
    await _save();
    notifyListeners();
    _pump();
    return t;
  }

  void pause(String id) {
    final t = _tasks.where((t) => t.id == id).firstOrNull;
    if (t == null || t.state == DownloadState.done) return;
    t.state = DownloadState.paused;
    _abort(id);
    unawaited(_save());
    notifyListeners();
  }

  void resume(String id) {
    final t = _tasks.where((t) => t.id == id).firstOrNull;
    if (t == null ||
        (t.state != DownloadState.paused && t.state != DownloadState.failed)) {
      return;
    }
    t.state = DownloadState.waiting;
    t.error = '';
    unawaited(_save());
    notifyListeners();
    _pump();
  }

  /// Stops and deletes what was downloaded.
  Future<void> cancel(String id) async {
    final t = _tasks.where((t) => t.id == id).firstOrNull;
    if (t == null) return;
    _tasks.remove(t);
    _abort(id);
    try {
      final part = await _partFile(t);
      if (await part.exists()) await part.delete();
    } catch (_) {}
    await _save();
    notifyListeners();
  }

  Future<void> clearDone() async {
    _tasks.removeWhere((t) => t.state == DownloadState.done);
    await _save();
    notifyListeners();
  }

  void _abort(String id) {
    _retryWaits.remove(id)?.complete();
    try {
      _running[id]?.abort();
    } catch (_) {}
  }

  final _retryWaits = <String, Completer<void>>{};
  final _runTokens = <String, int>{};
  int _nextToken = 0;

  Future<void> _sleepRetry(String id, Duration wait) {
    final c = _retryWaits[id] = Completer<void>();
    final timer = Timer(wait, () {
      if (!c.isCompleted) c.complete();
    });
    return c.future.whenComplete(() {
      timer.cancel();
      if (identical(_retryWaits[id], c)) _retryWaits.remove(id);
    });
  }

  void _pump() {
    while (_running.length < atOnce) {
      final next = _tasks
          .where(
            (t) =>
                t.state == DownloadState.waiting &&
                !_running.containsKey(t.id),
          )
          .firstOrNull;
      if (next == null) return;
      next.state = DownloadState.running;
      _running[next.id] = null;
      final token = ++_nextToken;
      _runTokens[next.id] = token;
      unawaited(
        _run(next, token: token).whenComplete(() {
          if (_runTokens[next.id] == token) {
            _running.remove(next.id);
            notifyListeners();
            _pump();
          }
        }),
      );
    }
  }

  Future<Uri> _link(String source) {
    for (final e in _resolvers.entries) {
      if (source.startsWith(e.key)) return e.value(source);
    }
    throw DownloadError('Không biết tải "$source" từ đâu', retry: false);
  }

  Future<void> _run(DownloadTask t, {String? etag, int? token}) async {
    var wait = retryWait;
    bool active() =>
        t.state == DownloadState.running &&
        (token == null || _runTokens[t.id] == token);
    for (var attempt = 0; ; attempt++) {
      if (!active()) return;
      try {
        final blocked = await beforeStart?.call(t);
        if (!active()) return;
        if (blocked != null) {
          t.state = DownloadState.paused;
          t.error = blocked;
          break;
        }
        await _fetch(t, etag: etag);
        if (!active()) return;
        await _finish(t);
        break;
      } on DownloadError catch (e) {
        if (!active()) return;
        if (!e.retry || attempt >= 5) {
          t.state = DownloadState.failed;
          t.error = e.message;
          break;
        }
        t.error = '${e.message} · thử lại sau ${wait.inSeconds} giây';
        notifyListeners();
        await _sleepRetry(t.id, wait);
        if (!active()) return;
        wait *= 2;
      } catch (e) {
        if (!active()) return;
        if (attempt >= 5) {
          t.state = DownloadState.failed;
          t.error = '$e';
          break;
        }
        t.error = 'Mất kết nối · thử lại sau ${wait.inSeconds} giây';
        notifyListeners();
        await _sleepRetry(t.id, wait);
        if (!active()) return;
        wait *= 2;
      }
    }
    t.speed = 0;
    if (t.state == DownloadState.failed) {
      AppLog.e('tải về', '${t.name}: ${t.error}');
    }
    await _save();
    notifyListeners();
  }

  Future<void> _fetch(DownloadTask t, {String? etag}) async {
    final part = await _partFile(t);
    var have = await part.exists() ? await part.length() : 0;
    if (t.total > 0 && have >= t.total) {
      t.received = have;
      return;
    }
    final uri = await _link(t.source);
    final HttpClientResponse res;
    try {
      final req = await _http.getUrl(uri).timeout(const Duration(seconds: 20));
      _running[t.id] = req;
      if (etag != null) req.headers.set(HttpHeaders.ifMatchHeader, etag);
      if (have > 0) req.headers.set(HttpHeaders.rangeHeader, 'bytes=$have-');
      res = await req.close().timeout(const Duration(seconds: 30));
    } on TimeoutException {
      throw const DownloadError('Không có trả lời');
    } on SocketException {
      throw const DownloadError('Không kết nối được');
    } on HttpException {
      if (t.state != DownloadState.running) return;
      throw const DownloadError('Mất kết nối');
    }
    if (etag != null &&
        (res.statusCode == 412 ||
            (res.statusCode < 300 &&
                res.headers.value(HttpHeaders.etagHeader) != etag))) {
      await res.listen(null).cancel();
      throw const DownloadError('Video gốc đã thay đổi trên R2', retry: false);
    }
    if (res.statusCode == 416 && t.total > 0 && have >= t.total) {
      await res.drain<void>();
      return;
    }
    if (res.statusCode == 401 || res.statusCode == 403) {
      await res.drain<void>();
      throw const DownloadError(
        'Bị từ chối (key hoặc mã ghép đôi sai)',
        retry: false,
      );
    }
    if (res.statusCode == 404) {
      await res.drain<void>();
      throw const DownloadError('Không còn file này ở nơi gửi', retry: false);
    }
    if (res.statusCode != 200 && res.statusCode != 206) {
      await res.drain<void>();
      throw DownloadError('Nơi gửi trả lỗi ${res.statusCode}');
    }
    if (res.statusCode == 200) {
      // The server sent everything from the start.
      have = 0;
      if (res.contentLength > 0) t.total = res.contentLength;
    } else {
      final range = res.headers.value(HttpHeaders.contentRangeHeader) ?? '';
      final m = RegExp(r'bytes (\d+)-\d+/(\d+)').firstMatch(range);
      if (m != null) {
        if (int.parse(m.group(1)!) != have) {
          await res.drain<void>();
          await part.delete();
          throw const DownloadError(
            'Phần tiếp theo không khớp, tải lại từ đầu',
          );
        }
        t.total = int.parse(m.group(2)!);
      }
    }
    final sink = part.openWrite(
      mode: have == 0 ? FileMode.write : FileMode.append,
    );
    t.received = have;
    final clock = Stopwatch()..start();
    var windowStart = have;
    var lastNotify = 0;
    try {
      await for (final chunk in res.timeout(const Duration(seconds: 30))) {
        sink.add(chunk);
        t.received += chunk.length;
        final ms = clock.elapsedMilliseconds;
        if (ms - lastNotify > 400) {
          lastNotify = ms;
          if (ms > 1500) {
            t.speed = (t.received - windowStart) / (ms / 1000);
          }
          if (ms > 10000) {
            windowStart = t.received;
            clock.reset();
            lastNotify = 0;
          }
          notifyListeners();
        }
      }
    } on TimeoutException {
      throw const DownloadError('Đứng yên quá lâu');
    } on HttpException {
      if (t.state != DownloadState.running) return;
      throw const DownloadError('Mất kết nối giữa chừng');
    } on SocketException {
      if (t.state != DownloadState.running) return;
      throw const DownloadError('Mất kết nối giữa chừng');
    } finally {
      await sink.flush();
      await sink.close();
    }
    if (t.total > 0 && t.received < t.total) {
      throw const DownloadError('Chưa nhận đủ');
    }
  }

  Future<void> _finish(DownloadTask t) async {
    final part = await _partFile(t);
    final size = await part.length();
    if (t.total > 0 && size != t.total) {
      await part.delete();
      t.received = 0;
      throw const DownloadError('Sai dung lượng, tải lại từ đầu');
    }
    if (t.sha256.isNotEmpty) {
      t.state = DownloadState.verifying;
      notifyListeners();
      final got = await fileSha256(part.path);
      if (got != t.sha256.toLowerCase()) {
        await part.delete();
        t.received = 0;
        t.state = DownloadState.failed;
        t.error =
            'File bị lỗi khi truyền (mã kiểm tra không khớp). Bấm thử lại.';
        return;
      }
    }
    final keep = keeper;
    t.savedPath = keep == null ? part.path : await keep(part, t.name);
    t.state = DownloadState.done;
    t.received = t.total = size;
    t.error = '';
    AppLog.i('tải về', 'Đã lưu ${t.name}');
    onDone?.call(t);
  }

  Future<int> partialBytes() async {
    var total = 0;
    final active = {
      for (final t in _tasks)
        if (t.state != DownloadState.done) '${t.id}.part',
    };
    try {
      await for (final e in (await _dir()).list()) {
        if (e is File &&
            e.path.endsWith('.part') &&
            !active.contains(p.basename(e.path))) {
          total += await e.length();
        }
      }
    } catch (_) {}
    return total;
  }

  /// Removes leftover pieces of downloads no longer in the list.
  Future<void> clearLeftovers() async {
    final active = {
      for (final t in _tasks)
        if (t.state != DownloadState.done) '${t.id}.part',
    };
    try {
      await for (final e in (await _dir()).list()) {
        if (e is File &&
            e.path.endsWith('.part') &&
            !active.contains(p.basename(e.path))) {
          await e.delete();
        }
      }
    } catch (_) {}
  }
}

/// SHA-256 of a file, read in a background isolate (big files take a
/// while and must not freeze the screen).
Future<String> fileSha256(String path) => Isolate.run(() async {
  final digest = await sha256.bind(File(path).openRead()).first;
  return digest.toString();
});
