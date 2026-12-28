import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../app_log.dart';
import '../background_subtitles.dart';
import '../pc_queue.dart';
import '../pc_sync.dart';
import '../subtitle_store.dart';
import '../video_library.dart';
import 'cloud_library.dart';
import 'media_probe.dart';
import 'media_optimization.dart';
import 'r2_client.dart';
import 'r2_usage.dart';
import 'storage_quota.dart';

enum UploadState { waiting, preparing, uploading, paused, failed, done }

/// Files up to this size go up in one request; bigger ones in parts.
const kSinglePutLimit = 48 * 1024 * 1024;
const kPartSize = 16 * 1024 * 1024;

class QueueUploadResult {
  const QueueUploadResult({
    this.added = 0,
    this.alreadyQueued = 0,
    this.missing = 0,
  });
  final int added, alreadyQueued, missing;
  int get skipped => alreadyQueued + missing;
}

String formatUploadSpeedLabel(double speed) =>
    speed == speed.roundToDouble() ? 'x${speed.round()}' : 'x$speed';

String withSpeedSuffix(String name, double speed) {
  if (speed <= 1) return name;
  final tag = ' (${formatUploadSpeedLabel(speed)})';
  return name.endsWith(tag) ? name : '$name$tag';
}

class UploadJob {
  UploadJob({
    required this.id,
    required this.path,
    required this.name,
    this.state = UploadState.waiting,
    this.size = 0,
    this.sourceSize = 0,
    this.mode = UploadMode.faststart,
    double videoSpeed = 1,
    this.subsId = '',
    this.waitingForSubtitles = false,
    this.uploadPath = '',
    this.thumbPath = '',
    this.uploadId,
    this.partSize = kPartSize,
    List<R2Part>? parts,
    this.info,
    this.error = '',
    DateTime? created,
    this.temps = const [],
  }) : videoSpeed = videoSpeed > 1 ? videoSpeed : 1,
       parts = parts ?? [],
       created = created ?? DateTime.now();

  /// Also the cloud id, so the video's key is known from the start.
  final String id;

  /// The file chosen; [uploadPath] is what is sent (a copy made ready
  /// for streaming, or the same file).
  final String path, name;
  UploadState state;
  int size;
  int sourceSize;
  final UploadMode mode;
  final double videoSpeed;
  String subsId;
  bool waitingForSubtitles;
  String uploadPath, thumbPath;
  String? uploadId;
  int partSize;
  final List<R2Part> parts;
  MediaInfo? info;
  String error;
  final DateTime created;
  List<String> temps;

  /// Bytes sent so far (not saved: worked out from the parts on resume).
  int sent = 0;
  double speed = 0;

  String get ext {
    final e = p.extension(path).toLowerCase();
    return e.isEmpty ? '.mp4' : e;
  }

  String get key {
    final preparedExt = p.extension(uploadPath).toLowerCase();
    return '$kCloudPrefix$id${preparedExt.isEmpty ? ext : preparedExt}';
  }

  String get contentType =>
      contentTypeFor(uploadPath.isEmpty ? path : uploadPath);
  double? get progress => size <= 0 ? null : (sent / size).clamp(0, 1);
  bool get active =>
      state == UploadState.preparing || state == UploadState.uploading;

  Map<String, Object?> toJson() => {
    'id': id,
    'path': path,
    'name': name,
    'state': state.name,
    'size': size,
    'sourceSize': sourceSize,
    'mode': mode.name,
    if (videoSpeed != 1) 'speed': videoSpeed,
    if (subsId.isNotEmpty) 'subsId': subsId,
    if (waitingForSubtitles) 'waitingForSubtitles': true,
    'uploadPath': uploadPath,
    'thumbPath': thumbPath,
    'uploadId': uploadId,
    'partSize': partSize,
    'parts': [
      for (final x in parts) [x.number, x.etag, x.size],
    ],
    'info': info?.toJson(),
    'error': error,
    'created': created.millisecondsSinceEpoch,
    'temps': temps,
  };

  static UploadJob fromJson(Map<String, Object?> j) => UploadJob(
    id: '${j['id']}',
    path: '${j['path']}',
    name: '${j['name'] ?? ''}',
    state: UploadState.values.firstWhere(
      (s) => s.name == j['state'],
      orElse: () => UploadState.waiting,
    ),
    size: (j['size'] as num?)?.toInt() ?? 0,
    sourceSize:
        (j['sourceSize'] as num?)?.toInt() ?? (j['size'] as num?)?.toInt() ?? 0,
    mode: UploadMode.fromName(j['mode']),
    videoSpeed: (j['speed'] as num?)?.toDouble() ?? 1,
    subsId: '${j['subsId'] ?? ''}',
    waitingForSubtitles: j['waitingForSubtitles'] == true,
    uploadPath: '${j['uploadPath'] ?? ''}',
    thumbPath: '${j['thumbPath'] ?? ''}',
    uploadId: j['uploadId'] as String?,
    partSize: (j['partSize'] as num?)?.toInt() ?? kPartSize,
    parts: [
      for (final x in (j['parts'] as List? ?? const []))
        R2Part(
          number: ((x as List)[0] as num).toInt(),
          etag: '${x[1]}',
          size: (x[2] as num).toInt(),
        ),
    ],
    info: j['info'] == null
        ? null
        : MediaInfo.fromJson((j['info'] as Map).cast<String, Object?>()),
    error: '${j['error'] ?? ''}',
    created: DateTime.fromMillisecondsSinceEpoch(
      (j['created'] as num?)?.toInt() ?? 0,
    ),
    temps: [for (final t in (j['temps'] as List? ?? const [])) '$t'],
  );
}

class _Stop implements Exception {
  const _Stop();
}

/// Videos going up to R2, one at a time. Big files go in 16 MB parts read
/// straight from the file; finished parts are remembered, so a pause, a
/// lost connection or closing the app carries on from the last part.
class CloudUploads extends ChangeNotifier {
  CloudUploads({CloudLibrary? library, @visibleForTesting File? file})
    : library = library ?? CloudLibrary.instance,
      _fileOverride = file;

  static final instance = CloudUploads();

  final CloudLibrary library;
  final File? _fileOverride;
  final _jobs = <UploadJob>[];
  Set<String> _keptIds = {};
  List<UploadJob> get jobs => List.unmodifiable(_jobs);
  bool _loaded = false;
  UploadJob? _running;
  R2Cancel? _cancel;
  PcQueue? _subtitleQueue;
  bool _checkingSubtitles = false;
  bool _checkSubtitlesAgain = false;
  final _retrySubtitles = <String>{};

  void useSubtitleQueue(PcQueue? queue) {
    if (identical(_subtitleQueue, queue)) return;
    _subtitleQueue?.removeListener(_checkSubtitleJobs);
    _subtitleQueue = queue;
    queue?.addListener(_checkSubtitleJobs);
    _checkSubtitleJobs();
  }

  /// Phone only: checks it is on Wi-Fi when the setting asks for it.
  @visibleForTesting
  Future<bool> Function() wifiCheck = onWifi;

  /// Making the copy ready for streaming and the thumbnail; tests skip it.
  @visibleForTesting
  bool prepareMedia = true;

  @visibleForTesting
  int singlePutLimit = kSinglePutLimit;
  @visibleForTesting
  int partSize = kPartSize;
  @visibleForTesting
  Duration retryWait = const Duration(seconds: 2);

  Future<File> _file() async {
    final f = _fileOverride;
    if (f != null) return f;
    final dir = await getApplicationSupportDirectory();
    return File(p.join(dir.path, 'cloud', 'uploads.json'));
  }

  Future<void> load() async {
    if (_loaded) return;
    _loaded = true;
    await library.load();
    try {
      final f = await _file();
      if (await f.exists()) {
        for (final j in jsonDecode(await f.readAsString()) as List) {
          final job = UploadJob.fromJson((j as Map).cast<String, Object?>());
          if (job.active) job.state = UploadState.waiting;
          job.sent = job.parts.fold(0, (a, b) => a + b.size);
          _jobs.add(job);
        }
      }
    } catch (e) {
      AppLog.e('cloud', 'Không đọc được hàng đợi tải lên: $e');
    }
    _keepIds();
    notifyListeners();
    _pump();
  }

  void _keepIds() {
    final next = {
      for (final j in _jobs)
        if (j.uploadId != null && j.state != UploadState.done) j.uploadId!,
    };
    library.keepUploads
      ..removeAll(_keptIds)
      ..addAll(next);
    _keptIds = next;
  }

  Future<void> _saving = Future.value();

  Future<void> _save() => _saving = _saving.then((_) async {
    _keepIds();
    try {
      final f = await _file();
      await f.parent.create(recursive: true);
      final tmp = File('${f.path}.tmp');
      await tmp.writeAsString(jsonEncode([for (final j in _jobs) j.toJson()]));
      await tmp.rename(f.path);
    } catch (e) {
      AppLog.e('cloud', 'Không lưu được hàng đợi tải lên: $e');
    }
  });

  UploadJob? jobFor(String path) => _jobs
      .where((j) => j.path == path && j.state != UploadState.done)
      .lastOrNull;

  /// Finds complete subtitles made for [path] (either alongside the local
  /// video file or stored in [SubtitleStore]), to copy onto the Cloud entry.
  static Future<SavedSubs?> findCompleteSubtitles(
    String path, {
    String subsId = '',
  }) async {
    if (subsId.isNotEmpty) {
      final byId = await SubtitleStore.load(subsId);
      if (byId != null && byId.cues.isNotEmpty && byId.isWholeVideo) {
        return byId;
      }
    }
    final file = File(path);
    final local = await VideoLibrary.loadSubtitleState(VideoItem(file, false));
    if (local != null && local.cues.isNotEmpty && local.isWholeVideo) {
      return local;
    }
    final absId = 'file:${file.absolute.path}';
    final stored =
        await SubtitleStore.load(absId) ??
        await SubtitleStore.loadVideo(file.uri.toString(), path);
    if (stored != null && stored.cues.isNotEmpty && stored.isWholeVideo) {
      return stored;
    }
    return null;
  }

  /// Queues files to upload. [names] are the names shown (default: file
  /// name). Returns counts of queued and skipped paths.
  Future<QueueUploadResult> add(
    List<String> paths, {
    List<String>? names,
    UploadMode mode = UploadMode.faststart,
    double videoSpeed = 1,
    List<String>? subsIds,
    bool subtitlesFirst = false,
  }) async {
    await load();
    final factor = videoSpeed > 1 ? videoSpeed : 1.0;
    final effectiveMode = factor > 1 && !mode.compresses
        ? UploadMode.balanced
        : mode;
    var added = 0, alreadyQueued = 0, missing = 0;
    for (var i = 0; i < paths.length; i++) {
      final path = paths[i];
      if (jobFor(path) != null) {
        alreadyQueued++;
        continue;
      }
      final f = File(path);
      if (!await f.exists()) {
        missing++;
        continue;
      }
      final size = await f.length();
      final baseName = names != null && i < names.length
          ? names[i]
          : p.basename(path);
      _jobs.add(
        UploadJob(
          id: newCloudId(),
          path: path,
          name: withSpeedSuffix(baseName, factor),
          size: size,
          sourceSize: size,
          mode: effectiveMode,
          videoSpeed: factor,
          subsId: subsIds != null && i < subsIds.length ? subsIds[i] : '',
          waitingForSubtitles: subtitlesFirst,
        ),
      );
      added++;
    }
    AppLog.i(
      'cloud',
      'Xếp hàng tải lên (${effectiveMode.label}, x${formatUploadSpeedLabel(factor).substring(1)}): thêm $added, trùng $alreadyQueued, thiếu $missing',
    );
    if (added > 0) {
      await _save();
      notifyListeners();
      _pump();
    }
    return QueueUploadResult(
      added: added,
      alreadyQueued: alreadyQueued,
      missing: missing,
    );
  }

  void pause(String id) {
    final job = _jobs.where((j) => j.id == id).firstOrNull;
    if (job == null || job.state == UploadState.done) return;
    job.state = UploadState.paused;
    job.error = '';
    if (identical(job, _running)) _cancel?.cancel();
    library.quota.releaseReservation(job.uploadId ?? job.id);
    unawaited(_save());
    notifyListeners();
  }

  void resume(String id) {
    final job = _jobs.where((j) => j.id == id).firstOrNull;
    if (job == null ||
        (job.state != UploadState.paused && job.state != UploadState.failed)) {
      return;
    }
    if (job.waitingForSubtitles) _retrySubtitles.add(id);
    job.state = UploadState.waiting;
    job.error = '';
    unawaited(_save());
    notifyListeners();
    _pump();
  }

  /// Stops and forgets an upload; its parts on R2 are removed.
  Future<void> cancel(String id) async {
    final job = _jobs.where((j) => j.id == id).firstOrNull;
    if (job == null) return;
    _retrySubtitles.remove(id);
    _jobs.remove(job);
    if (identical(job, _running)) {
      _cancel?.cancel();
    } else {
      await _abortFailed(job);
      await _dropTemps(job);
    }
    await _save();
    notifyListeners();
  }

  Future<void> clearDone() async {
    _jobs.removeWhere((j) => j.state == UploadState.done);
    await _save();
    notifyListeners();
  }

  void _pump() {
    _checkSubtitleJobs();
    _pumpUploads();
  }

  bool _needsSubtitles(UploadJob job) =>
      job.waitingForSubtitles && job.state == UploadState.waiting;

  void _checkSubtitleJobs() {
    final queue = _subtitleQueue;
    if (queue == null || !_jobs.any(_needsSubtitles)) return;
    if (_checkingSubtitles) {
      _checkSubtitlesAgain = true;
      return;
    }
    _checkingSubtitles = true;
    unawaited(
      _advanceSubtitleJobs(queue).whenComplete(() {
        _checkingSubtitles = false;
        if (_checkSubtitlesAgain) {
          _checkSubtitlesAgain = false;
          _checkSubtitleJobs();
        }
        _pumpUploads();
      }),
    );
  }

  Future<void> _advanceSubtitleJobs(PcQueue queue) async {
    bool stillWaiting(UploadJob job) =>
        identical(_subtitleQueue, queue) &&
        _jobs.contains(job) &&
        _needsSubtitles(job);
    try {
      await queue.load();
    } catch (error) {
      for (final job in _jobs.where(stillWaiting).toList()) {
        job.state = UploadState.failed;
        job.error = 'Không mở được hàng đợi phụ đề. $error';
      }
      await _save();
      notifyListeners();
      return;
    }
    var changed = false;
    for (final job in _jobs.where(_needsSubtitles).toList()) {
      if (!stillWaiting(job)) continue;
      final source = File(job.path).absolute;
      final page = source.uri.toString();
      final id = SubtitleStore.idForVideo(page, source.path);
      final queued = queue.items.where((item) => item.job.id == id).firstOrNull;
      if (queued?.state == PcJobState.queued ||
          queued?.state == PcJobState.working ||
          queued?.session != null) {
        _retrySubtitles.remove(job.id);
        continue;
      }
      try {
        final subtitles = await findCompleteSubtitles(
          source.path,
          subsId: job.subsId.isNotEmpty ? job.subsId : id,
        );
        if (!stillWaiting(job)) continue;
        if (subtitles != null) {
          job.subsId = subtitles.id;
          job.waitingForSubtitles = false;
          _retrySubtitles.remove(job.id);
          changed = true;
        } else if (queued != null) {
          if (_retrySubtitles.remove(job.id)) {
            await queue.again(id);
          } else {
            final detail = queued.state == PcJobState.failed
                ? queued.detail
                : 'Chưa có phụ đề cho toàn bộ video';
            throw R2Error(detail);
          }
        } else {
          if (!await source.exists()) {
            throw const R2Error('Video gốc không còn trên máy');
          }
          if (!stillWaiting(job)) continue;
          _retrySubtitles.remove(job.id);
          await queue.addJobs([
            PcJob(
              id: id,
              page: page,
              source: source.path,
              title: p.basename(source.path),
            ),
          ]);
        }
      } catch (e) {
        if (!stillWaiting(job)) continue;
        job.state = UploadState.failed;
        job.error = 'Chưa làm xong phụ đề. ${e is R2Error ? e.message : e}';
        changed = true;
      }
    }
    if (changed) {
      await _save();
      notifyListeners();
    }
  }

  void _pumpUploads() {
    if (_running != null) return;
    final next = _jobs
        .where((j) => j.state == UploadState.waiting && !j.waitingForSubtitles)
        .firstOrNull;
    if (next == null) return;
    _running = next;
    unawaited(
      _run(next).whenComplete(() {
        _running = null;
        _cancel = null;
        notifyListeners();
        _pump();
      }),
    );
  }

  void _check(UploadJob job, R2Cancel cancel) {
    if (cancel.cancelled || job.state != UploadState.uploading) {
      throw const _Stop();
    }
  }

  Future<void> _run(UploadJob job) async {
    final cancel = _cancel = R2Cancel();
    BackgroundSubtitles.instance.begin(job);
    unawaited(BackgroundSubtitles.instance.requestNativeTask());
    try {
      if (!library.configured) {
        throw const R2Error(
          'Chưa nhập key Cloudflare R2 (Cài đặt → Cloudflare R2)',
        );
      }
      if (library.settings.wifiOnly && !await wifiCheck()) {
        job.state = UploadState.paused;
        job.error =
            'Chờ Wi-Fi: đang dùng dữ liệu di động (tắt "Chỉ khi có Wi-Fi" '
            'trong Cài đặt Cloud để tải lên bằng 4G)';
        return;
      }
      BackgroundSubtitles.instance.update(job, active: true, fraction: 0.05);
      if (job.uploadPath.isEmpty || !await File(job.uploadPath).exists()) {
        if (job.uploadId != null) {
          await library.client().abortUpload(job.key, job.uploadId!);
          library.quota.release(job.uploadId!);
          job.uploadId = null;
          job.parts.clear();
        }
        await _prepare(job, cancel);
      }
      if (cancel.cancelled) throw const _Stop();
      if (job.state != UploadState.waiting &&
          job.state != UploadState.preparing) {
        throw const _Stop();
      }
      final thumbBytes =
          job.thumbPath.isNotEmpty && await File(job.thumbPath).exists()
          ? await File(job.thumbPath).length()
          : 0;
      final total = job.size + thumbBytes + 4096;
      // Fresh numbers before taking space (another device may have
      // uploaded since).
      await library.refreshQuota();
      library.quota.reserve(job.uploadId ?? job.id, total);
      job.state = UploadState.uploading;
      BackgroundSubtitles.instance.update(job, active: true, fraction: 0.25);
      notifyListeners();
      if (job.size <= singlePutLimit) {
        await _single(job, cancel);
      } else {
        await _multipart(job, cancel);
      }
      _check(job, cancel);
      final c = library.client();
      if (thumbBytes > 0) {
        await c.putBytes(
          '$kCloudPrefix${job.id}.jpg',
          await File(job.thumbPath).readAsBytes(),
          contentType: 'image/jpeg',
        );
        await library.keepThumbnail(job.id, File(job.thumbPath));
      }
      final created = DateTime.now();
      final info = job.info ?? const MediaInfo();
      final meta = utf8.encode(
        jsonEncode(
          CloudVideo.meta(
            name: job.name,
            size: job.size,
            info: info,
            created: created,
            speed: job.videoSpeed,
          ),
        ),
      );
      await c.putBytes(
        '$kCloudPrefix${job.id}.json',
        meta,
        contentType: 'application/json',
      );
      final stored = job.size + thumbBytes + meta.length;
      library.quota.release(job.uploadId ?? job.id, stored: stored);
      final video = CloudVideo(
        id: job.id,
        key: job.key,
        name: job.name,
        size: job.size,
        storedBytes: stored,
        created: created,
        info: info,
        hasThumb: thumbBytes > 0,
        speed: job.videoSpeed,
      );
      await library.added(video);
      await _attachSubtitles(job, video);
      job.state = UploadState.done;
      job.sent = job.size;
      job.error = '';
      BackgroundSubtitles.instance.finish(job);
      AppLog.i('cloud', 'Đã tải lên ${job.name}');
      await _dropTemps(job);
    } on _Stop {
      BackgroundSubtitles.instance.cancel(job);
      // Paused or cancelled: the hold was let go there.
    } on QuotaExceeded catch (e) {
      BackgroundSubtitles.instance.cancel(job);
      job.state = UploadState.failed;
      job.error = e.toString();
    } on R2Error catch (e) {
      if (e.code == 'Cancelled' || cancel.cancelled) {
        BackgroundSubtitles.instance.cancel(job);
        return;
      }
      await _abortFailed(job);
      BackgroundSubtitles.instance.cancel(job);
      job.state = UploadState.failed;
      job.error = e.message;
      AppLog.e('cloud', 'Tải lên ${job.name} lỗi: ${e.message}');
    } catch (e) {
      if (cancel.cancelled) {
        BackgroundSubtitles.instance.cancel(job);
        return;
      }
      await _abortFailed(job);
      BackgroundSubtitles.instance.cancel(job);
      job.state = UploadState.failed;
      job.error = '$e';
      AppLog.e('cloud', 'Tải lên ${job.name} lỗi: $e');
    } finally {
      if (job.state != UploadState.done) {
        BackgroundSubtitles.instance.cancel(job);
      }
      if (!_jobs.contains(job)) {
        await _abortFailed(job);
        await _dropTemps(job);
      }
      job.speed = 0;
      await R2Usage.instance.save();
      if (_jobs.contains(job)) await _save();
    }
  }

  Future<void> _attachSubtitles(UploadJob job, CloudVideo video) async {
    try {
      final src = await findCompleteSubtitles(job.path, subsId: job.subsId);
      if (src == null) return;
      final factor = job.videoSpeed > 1 ? job.videoSpeed : 1.0;
      final outDuration = video.info.duration > 0
          ? video.info.duration
          : (src.duration > 0 ? src.duration / factor : 0.0);
      final outCues = factor > 1
          ? speedUpCues(src.cues, factor, minDuration: 0.7, maxDuration: outDuration)
          : src.cues;
      final outCovered = factor > 1
          ? [for (final r in src.covered) (r.$1 / factor, r.$2 / factor)]
          : src.covered;
      await SubtitleStore.save(
        SavedSubs(
          id: SubtitleStore.idFor(video.page),
          title: video.name,
          page: video.page,
          source: video.key,
          language: src.language,
          updated: DateTime.now(),
          cues: outCues,
          covered: outCovered,
          duration: outDuration,
          complete: true,
          imported: src.imported,
          filmContext: src.filmContext,
          tags: src.tags,
          userTitled: true,
          speed: factor,
          rating: src.rating,
        ),
      );
      AppLog.i(
        'cloud',
        'Đã gắn ${outCues.length} dòng phụ đề${factor > 1 ? ' (x${formatUploadSpeedLabel(factor).substring(1)})' : ''} cho ${video.name}',
      );
    } catch (e) {
      AppLog.e('cloud', 'Chưa tạo được phụ đề đi kèm cho ${video.name}: $e');
    }
  }

  Future<void> _abortFailed(UploadJob job) async {
    final id = job.uploadId;
    if (id == null) {
      library.quota.release(job.id);
      return;
    }
    try {
      await library.client().abortUpload(job.key, id);
      library.quota.release(id);
      job.uploadId = null;
      job.parts.clear();
    } catch (_) {
      AppLog.e('cloud', 'R2 chưa xác nhận huỷ lượt tải lên dở');
    }
  }

  Future<void> _prepare(UploadJob job, R2Cancel cancel) async {
    job.state = UploadState.preparing;
    notifyListeners();
    var path = job.path;
    job.sourceSize = await File(job.path).length();
    if (prepareMedia) {
      final tmp = await getTemporaryDirectory();
      job.info = await MediaProbe.info(job.path);
      final info = job.info;
      if (info != null &&
          (job.mode != UploadMode.original || job.videoSpeed > 1) &&
          !cancel.cancelled) {
        final ext = (job.mode.compresses || job.videoSpeed > 1) ? '.mp4' : job.ext;
        final out = File(p.join(tmp.path, 'upload_${job.id}$ext'));
        try {
          final optimized = await MediaOptimization.prepare(
            File(job.path),
            out,
            job.mode,
            info: info,
            speed: job.videoSpeed,
            cancelled: () => cancel.cancelled,
            checkKeyframes: Platform.isWindows,
          );
          if (optimized != null) {
            path = out.path;
            job.info = optimized;
            job.temps = [...job.temps, path];
          } else if (job.videoSpeed > 1 && !cancel.cancelled) {
            throw R2Error(
              'Không tạo được bản tua ${formatUploadSpeedLabel(job.videoSpeed)} cho ${job.name}',
            );
          } else if (!cancel.cancelled &&
              (job.mode.compresses || info.faststart == false)) {
            AppLog.i('cloud', 'Dùng bản gốc vì không tối ưu được ${job.name}');
          }
        } catch (e) {
          if (job.videoSpeed > 1 && !cancel.cancelled) rethrow;
          AppLog.e('cloud', 'Dùng bản gốc sau lỗi chuẩn bị (${e.runtimeType})');
        }
      } else if (job.videoSpeed > 1 && !cancel.cancelled) {
        throw R2Error(
          'Không đọc được thông tin video để tạo bản tua ${formatUploadSpeedLabel(job.videoSpeed)}',
        );
      }
      if (Platform.isWindows &&
          path == job.path &&
          info != null &&
          !cancel.cancelled) {
        job.info = await MediaProbe.info(path, keyframes: true) ?? info;
      }
      if (!cancel.cancelled && await hasTemporarySpace(tmp, 1024 * 1024)) {
        final thumb = File(p.join(tmp.path, 'upload_${job.id}.jpg'));
        if (await MediaProbe.thumbnail(
          path,
          thumb.path,
          duration: job.info?.duration ?? 0,
        )) {
          job.thumbPath = thumb.path;
          job.temps = [...job.temps, thumb.path];
        } else if (await thumb.exists()) {
          await thumb.delete();
        }
      }
    }
    if (cancel.cancelled) {
      await _dropTemps(job);
      job.thumbPath = '';
      throw const _Stop();
    }
    job.uploadPath = path;
    job.size = await File(path).length();
    AppLog.i(
      'cloud',
      '${job.mode.label} · ${formatBytes(job.sourceSize)} → ${formatBytes(job.size)}',
    );
    await _save();
  }

  void _progress(UploadJob job, int sent, Stopwatch clock, int base) {
    job.sent = sent;
    final secs = clock.elapsedMilliseconds / 1000;
    if (secs > 0.5) job.speed = (sent - base) / secs;
    final share = job.size <= 0 ? 0.25 : 0.25 + 0.74 * (sent / job.size).clamp(0.0, 1.0);
    BackgroundSubtitles.instance.update(job, active: true, fraction: share);
    notifyListeners();
  }

  Future<void> _single(UploadJob job, R2Cancel cancel) async {
    final clock = Stopwatch()..start();
    await _retry(job, cancel, () async {
      job.sent = 0;
      await library.client().putFile(
        job.key,
        File(job.uploadPath),
        contentType: job.contentType,
        cancel: cancel,
        onSent: (s) => _progress(job, s, clock, 0),
      );
    });
  }

  Future<void> _multipart(UploadJob job, R2Cancel cancel) async {
    final c = library.client();
    final file = File(job.uploadPath);
    for (var attempt = 0; attempt < 2; attempt++) {
      try {
        if (job.uploadId == null) {
          final id = await c.createUpload(
            job.key,
            contentType: job.contentType,
          );
          library.quota.rename(job.id, id);
          job.uploadId = id;
          job.parts.clear();
          // At most 10000 parts.
          job.partSize = job.size ~/ 9000 > partSize
              ? job.size ~/ 9000 + 1
              : partSize;
          await _save();
        }
        final count = (job.size + job.partSize - 1) ~/ job.partSize;
        final done = {for (final x in job.parts) x.number};
        final base = job.parts.fold(0, (a, b) => a + b.size);
        final clock = Stopwatch()..start();
        var sentBefore = base;
        for (var n = 1; n <= count; n++) {
          if (done.contains(n)) continue;
          _check(job, cancel);
          final start = (n - 1) * job.partSize;
          final length = n == count ? job.size - start : job.partSize;
          final etag = await _retry(
            job,
            cancel,
            () => c.uploadPart(
              job.key,
              job.uploadId!,
              n,
              file,
              start,
              length,
              cancel: cancel,
              onSent: (s) => _progress(job, sentBefore + s, clock, base),
            ),
          );
          job.parts.add(R2Part(number: n, etag: etag, size: length));
          sentBefore += length;
          await _save();
        }
        _check(job, cancel);
        await _retry(
          job,
          cancel,
          () => c.completeUpload(job.key, job.uploadId!, job.parts),
        );
        return;
      } on R2Error catch (e) {
        if (!e.missingUpload || attempt > 0) rethrow;
        // Cleaned away or expired on R2: start this file again.
        AppLog.i('cloud', 'Lượt tải lên cũ không còn, gửi lại ${job.name}');
        library.quota.rename(job.uploadId!, job.id);
        job.uploadId = null;
        job.parts.clear();
        job.sent = 0;
      }
    }
  }

  /// Tries a request a few times when the network falters.
  Future<T> _retry<T>(
    UploadJob job,
    R2Cancel cancel,
    Future<T> Function() step,
  ) async {
    var wait = retryWait;
    for (var i = 0; ; i++) {
      _check(job, cancel);
      try {
        return await step();
      } on R2Error catch (e) {
        final retryable =
            e.code != 'Cancelled' &&
            !e.missingUpload &&
            (e.status == 0 || e.status >= 500 || e.status == 429);
        if (!retryable || i >= 4 || cancel.cancelled) rethrow;
        job.error = '${e.message} · thử lại sau ${wait.inSeconds} giây';
        notifyListeners();
        await Future<void>.delayed(wait);
        job.error = '';
        wait *= 2;
      }
    }
  }

  Future<void> _dropTemps(UploadJob job) async {
    for (final t in job.temps) {
      try {
        final f = File(t);
        if (await f.exists()) await f.delete();
      } catch (_) {}
    }
    job.temps = const [];
  }
}
