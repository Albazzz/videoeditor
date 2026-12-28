import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video/models/cue.dart';
import 'package:video/services/bookmarks.dart';
import 'package:video/services/cloud/cloud_bookmarks.dart';
import 'package:video/services/cloud/cloud_library.dart';
import 'package:video/services/cloud/cloud_optimizer.dart';
import 'package:video/services/cloud/cloud_upload.dart';
import 'package:video/services/cloud/r2_client.dart';
import 'package:video/services/cloud/r2_config.dart';
import 'package:video/services/cloud/storage_quota.dart';
import 'package:video/services/pc_queue.dart';
import 'package:video/services/pc_sync.dart';
import 'package:video/services/subtitle_store.dart';

const mb = 1024 * 1024;
const bucket = 'phim';

Uint8List _bytes(int n, [int seed = 7]) {
  final r = Random(seed);
  return Uint8List.fromList(List.generate(n, (_) => r.nextInt(256)));
}

String _etag(List<int> b) => '"${md5.convert(b)}"';

String _esc(String s) => s
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;')
    .replaceAll('"', '&quot;');

String _unesc(String s) => s
    .replaceAll('&quot;', '"')
    .replaceAll('&lt;', '<')
    .replaceAll('&gt;', '>')
    .replaceAll('&amp;', '&');

class _Upload {
  _Upload(this.key, this.initiated, this.contentType);
  final String key, contentType;
  final DateTime initiated;
  final parts = <int, Uint8List>{};
}

/// Just enough of R2's S3 API (path style `/bucket/key`) for the app.
/// Signatures are not checked, only that requests are signed.
class FakeR2 {
  late HttpServer _server;
  final objects = <String, Uint8List>{};
  final contentTypes = <String, String>{};

  /// Listed with this size but never read (to fill the bucket cheaply).
  final fakeSizes = <String, int>{};
  final uploads = <String, _Upload>{};

  /// Every request as `Operation` or `Operation:detail`.
  final requests = <String>[];

  int failPart = 0, failTimes = 0;
  bool denyMultipartList = false, denyAbort = false;
  bool failObjectList = false;
  String failOptimization = '';
  var _ids = 0;

  Uri get endpoint => Uri.parse('http://127.0.0.1:${_server.port}');

  int count(String op) =>
      requests.where((r) => r == op || r.startsWith('$op:')).length;

  Future<void> start() async {
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server.listen(_handle);
  }

  Future<void> close() => _server.close(force: true);

  String newUpload(
    String key, {
    DateTime? initiated,
    String contentType = 'application/octet-stream',
  }) {
    final id = 'up${++_ids}';
    uploads[id] = _Upload(
      key,
      initiated ?? DateTime.now().toUtc(),
      contentType,
    );
    return id;
  }

  Future<void> _handle(HttpRequest req) async {
    final body = await req.fold<BytesBuilder>(
      BytesBuilder(copy: false),
      (b, c) => b..add(c),
    );
    final data = body.takeBytes();
    final res = req.response;
    try {
      if ((req.headers.value('authorization') ?? '').isEmpty) {
        return _error(res, 403, 'AccessDenied', 'Not signed');
      }
      final segs = req.uri.pathSegments;
      if (segs.isEmpty || segs.first != bucket) {
        return _error(res, 404, 'NoSuchBucket', 'No bucket');
      }
      final key = segs.skip(1).join('/');
      final q = req.uri.queryParameters;
      final m = req.method;
      final type =
          req.headers.value(HttpHeaders.contentTypeHeader) ??
          'application/octet-stream';
      final staged = key.startsWith('_vsub_optimization/');
      if (m == 'HEAD') {
        final o = objects[key];
        if (o == null) return _error(res, 404, 'NoSuchKey', 'No key');
        res.contentLength =
            o.length + (staged && failOptimization == 'head' ? 1 : 0);
        res.headers.set('etag', _etag(o));
        return res.close();
      }
      final copy = req.headers.value('x-amz-copy-source');
      if (m == 'PUT' && copy != null) {
        final from = Uri.parse(copy).pathSegments.skip(1).join('/');
        final source = objects[from];
        final dest = objects[key];
        if (failOptimization == 'copy' ||
            source == null ||
            dest == null ||
            req.headers.value('x-amz-copy-source-if-match') != _etag(source) ||
            req.headers.value('cf-copy-destination-if-match') != _etag(dest)) {
          return _error(res, 412, 'PreconditionFailed', 'Object changed');
        }
        objects[key] = source;
        contentTypes[key] = contentTypes[from] ?? 'application/octet-stream';
        return _xml(
          res,
          '<CopyObjectResult><ETag>${_esc(_etag(source))}</ETag></CopyObjectResult>',
        );
      }
      if (staged && m == 'PUT' && failOptimization == 'upload') {
        return _error(res, 503, 'SlowDown', 'Test failure');
      }
      if (m == 'GET' && key.isEmpty && q['list-type'] == '2') {
        return _listObjects(res, q['prefix'] ?? '');
      }
      if (m == 'GET' && key.isEmpty && q.containsKey('uploads')) {
        requests.add('ListMultipartUploads');
        if (denyMultipartList) return _error(res, 403, 'AccessDenied', 'No');
        return _xml(
          res,
          '<ListMultipartUploadsResult><Bucket>$bucket</Bucket>'
          '<IsTruncated>false</IsTruncated>'
          '${[for (final e in uploads.entries) '<Upload><Key>${_esc(e.value.key)}</Key><UploadId>${e.key}</UploadId><Initiated>${e.value.initiated.toIso8601String()}</Initiated></Upload>'].join()}'
          '</ListMultipartUploadsResult>',
        );
      }
      if (m == 'GET' && q.containsKey('uploadId')) {
        requests.add('ListParts');
        if (denyMultipartList) return _error(res, 403, 'AccessDenied', 'No');
        final u = uploads[q['uploadId']];
        if (u == null) return _error(res, 404, 'NoSuchUpload', 'Gone');
        final nums = u.parts.keys.toList()..sort();
        return _xml(
          res,
          '<ListPartsResult><IsTruncated>false</IsTruncated>'
          '${[for (final n in nums) '<Part><PartNumber>$n</PartNumber><ETag>${_esc(_etag(u.parts[n]!))}</ETag><Size>${u.parts[n]!.length}</Size></Part>'].join()}'
          '</ListPartsResult>',
        );
      }
      if (m == 'POST' && q.containsKey('uploads')) {
        requests.add('CreateMultipartUpload');
        final id = newUpload(key, contentType: type);
        return _xml(
          res,
          '<InitiateMultipartUploadResult><Bucket>$bucket</Bucket>'
          '<Key>${_esc(key)}</Key><UploadId>$id</UploadId>'
          '</InitiateMultipartUploadResult>',
        );
      }
      if (m == 'PUT' && q.containsKey('partNumber')) {
        final n = int.parse(q['partNumber']!);
        requests.add('UploadPart:$n');
        final u = uploads[q['uploadId']];
        if (u == null || u.key != key) {
          return _error(res, 404, 'NoSuchUpload', 'The upload does not exist');
        }
        if (n == failPart && failTimes > 0) {
          failTimes--;
          return _error(res, 500, 'InternalError', 'Try again');
        }
        u.parts[n] = data;
        res.headers.set('etag', _etag(data));
        return res.close();
      }
      if (m == 'POST' && q.containsKey('uploadId')) {
        requests.add('CompleteMultipartUpload');
        final u = uploads[q['uploadId']];
        if (u == null) return _error(res, 404, 'NoSuchUpload', 'Gone');
        final out = BytesBuilder(copy: false);
        final xml = utf8.decode(data);
        var last = 0;
        for (final part in RegExp(
          r'<PartNumber>(\d+)</PartNumber><ETag>(.*?)</ETag>',
        ).allMatches(xml)) {
          final n = int.parse(part.group(1)!);
          final stored = u.parts[n];
          if (n <= last ||
              stored == null ||
              _etag(stored) != _unesc(part.group(2)!)) {
            return _error(res, 400, 'InvalidPart', 'Part $n');
          }
          last = n;
          out.add(stored);
        }
        objects[u.key] = out.takeBytes();
        contentTypes[u.key] = u.contentType;
        uploads.remove(q['uploadId']);
        return _xml(
          res,
          '<CompleteMultipartUploadResult><Key>${_esc(u.key)}</Key>'
          '<ETag>&quot;x-${u.parts.length}&quot;</ETag>'
          '</CompleteMultipartUploadResult>',
        );
      }
      if (m == 'PUT') {
        requests.add('PutObject:$key');
        objects[key] = data;
        contentTypes[key] = type;
        res.headers.set('etag', _etag(data));
        return res.close();
      }
      if (m == 'GET') {
        requests.add('GetObject:$key');
        final o = objects[key];
        if (o == null) return _error(res, 404, 'NoSuchKey', 'No key');
        final range = req.headers.value(HttpHeaders.rangeHeader);
        if (range == 'bytes=0-32767') {
          final end = o.length <= 32768 ? o.length : 32768;
          res.statusCode = 206;
          res.headers.set('content-range', 'bytes 0-${end - 1}/${o.length}');
          res.headers.contentType = ContentType.parse(
            contentTypes[key] ?? 'application/octet-stream',
          );
          res.add(o.sublist(0, end));
          return res.close();
        }
        res.add(o);
        return res.close();
      }
      if (m == 'DELETE' && q.containsKey('uploadId')) {
        requests.add('AbortMultipartUpload');
        if (denyAbort) return _error(res, 403, 'AccessDenied', 'No');
        uploads.remove(q['uploadId']);
        res.statusCode = 204;
        return res.close();
      }
      if (m == 'DELETE') {
        requests.add('DeleteObject:$key');
        objects.remove(key);
        contentTypes.remove(key);
        res.statusCode = 204;
        return res.close();
      }
      return _error(res, 400, 'NotImplemented', '$m ${req.uri}');
    } catch (e) {
      return _error(res, 500, 'InternalError', '$e');
    }
  }

  Future<void> _listObjects(HttpResponse res, String prefix) {
    requests.add('ListObjectsV2');
    if (failObjectList) return _error(res, 503, 'SlowDown', 'Test failure');
    final now = DateTime.now().toUtc().toIso8601String();
    final all = <String, (int, String)>{
      for (final e in fakeSizes.entries) e.key: (e.value, '"fake"'),
      for (final e in objects.entries) e.key: (e.value.length, _etag(e.value)),
    };
    final keys = all.keys.where((k) => k.startsWith(prefix)).toList()..sort();
    return _xml(
      res,
      '<ListBucketResult><Name>$bucket</Name>'
      '<IsTruncated>false</IsTruncated><KeyCount>${keys.length}</KeyCount>'
      '${[for (final k in keys) '<Contents><Key>${_esc(k)}</Key><LastModified>$now</LastModified><ETag>${_esc(all[k]!.$2)}</ETag><Size>${all[k]!.$1}</Size></Contents>'].join()}'
      '</ListBucketResult>',
    );
  }

  Future<void> _xml(HttpResponse res, String body) {
    res.headers.contentType = ContentType('application', 'xml');
    res.write('<?xml version="1.0" encoding="UTF-8"?>$body');
    return res.close();
  }

  Future<void> _error(HttpResponse res, int status, String code, String msg) {
    res.statusCode = status;
    return _xml(
      res,
      '<Error><Code>$code</Code><Message>${_esc(msg)}</Message></Error>',
    );
  }
}

/// Waits until no job is waiting or running.
Future<void> settle(CloudUploads u) async {
  final clock = Stopwatch()..start();
  while (u.jobs.any((j) => j.state == UploadState.waiting || j.active)) {
    if (clock.elapsed > const Duration(seconds: 30)) {
      fail(
        'Uploads did not finish: ${[for (final j in u.jobs) '${j.name} ${j.state} ${j.error}']}',
      );
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  // Lets the last save and queue step run.
  await Future<void>.delayed(const Duration(milliseconds: 50));
}

class _ManualSubtitleQueue extends PcQueue {
  final _queued = <PcQueued>[];

  @override
  List<PcQueued> get items => _queued;

  @override
  Future<void> load() async {}

  @override
  Future<int> addJobs(List<PcJob> jobs) async {
    _queued.addAll(jobs.map(PcQueued.new));
    notifyListeners();
    return jobs.length;
  }

  void finish(PcQueued item) {
    item.state = PcJobState.done;
    notifyListeners();
  }

  void failJob(PcQueued item) {
    item.state = PcJobState.failed;
    item.detail = 'Không đọc được âm thanh';
    notifyListeners();
  }

  @override
  Future<void> again(
    String id, {
    PcRunMode mode = PcRunMode.make,
    bool resummarize = false,
    bool replaceTags = false,
  }) async {
    final item = _queued.singleWhere((q) => q.job.id == id);
    item.state = PcJobState.queued;
    item.detail = '';
    notifyListeners();
  }
}

void main() {
  late Directory tmp;
  late FakeR2 r2;
  late CloudLibrary lib;
  late File queueFile;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await R2Settings.instance.load();
    R2Settings.instance.config = const R2Config(
      accountId: 'acc',
      accessKeyId: 'AKID',
      secretAccessKey: 'SECRET',
      bucket: bucket,
    );
    tmp = await Directory.systemTemp.createTemp('cloudup');
    r2 = FakeR2();
    await r2.start();
    lib = CloudLibrary(
      makeClient: (c) => R2Client(c, endpoint: r2.endpoint),
      dir: Directory(p.join(tmp.path, 'cloud')),
    );
    queueFile = File(p.join(tmp.path, 'uploads.json'));
  });

  tearDown(() async {
    lib.client().close();
    await r2.close();
    try {
      await tmp.delete(recursive: true);
    } catch (_) {}
  });

  test(
    'Cloud bookmarks follow successful lists and keep moved folders',
    () async {
      const key = 'videos/example.mp4';
      const page = 'vsub-cloud:$key';
      final mirror = CloudBookmarks(lib);
      r2.objects[key] = _bytes(1000);
      await lib.refresh(force: true);
      await mirror.sync();
      expect((await Bookmarks.load()).single.folder, 'Cloud');
      await Bookmarks.createFolder('Riêng');
      await Bookmarks.move(page, 'Riêng');
      await lib.rename(lib.videos.single, 'Tên mới');
      await mirror.sync();
      expect((await Bookmarks.load()).single.title, 'Tên mới');
      expect((await Bookmarks.load()).single.folder, 'Riêng');

      r2.objects.clear();
      r2.failObjectList = true;
      await expectLater(lib.refresh(force: true), throwsA(isA<R2Error>()));
      await mirror.sync();
      expect(await Bookmarks.contains(page), isTrue);

      r2.failObjectList = false;
      await lib.refresh(force: true);
      await mirror.sync();
      expect(await Bookmarks.contains(page), isFalse);
    },
  );

  test(
    'optimization preserves the original on quota, upload, HEAD and copy failures',
    () async {
      const key = 'videos/original.mp4';
      final old = _bytes(4000);
      final next = _bytes(2000, 23);
      final file = await File(
        p.join(tmp.path, 'optimized.mp4'),
      ).writeAsBytes(next);
      r2.objects[key] = old;
      await lib.refreshQuota();
      final original = await lib.client().head(key);
      final optimizer = CloudOptimizer(lib);
      Future<void> replace() => optimizer.stageAndReplace(
        original: original,
        file: file,
        client: lib.client(),
        progress: (_) {},
      );
      lib.quota.limit = old.length + next.length - 1;
      await expectLater(replace(), throwsA(isA<QuotaExceeded>()));
      expect(r2.objects.keys, [key]);
      lib.quota.limit++;
      for (final failure in ['upload', 'head', 'copy']) {
        r2.failOptimization = failure;
        await expectLater(replace(), throwsA(isA<R2Error>()));
        expect(r2.objects.keys, [key]);
        expect(r2.objects[key], old);
        expect(lib.quota.projected, old.length);
      }
      r2.failOptimization = '';
      await replace();
      expect(r2.objects.keys, [key]);
      expect(r2.objects[key], next);
      expect(lib.quota.projected, next.length);
      final playback = await lib.client().readPrefix(key);
      expect(playback.bytes, next);
      expect(playback.contentType, 'video/mp4');
    },
  );

  test(
    'R2 prefix probe asks for a bounded range with the video Content-Type',
    () async {
      const key = 'videos/probe.mp4';
      r2.objects[key] = _bytes(40000);
      r2.contentTypes[key] = 'video/mp4';
      final prefix = await lib.client().readPrefix(key);
      expect(prefix.bytes, r2.objects[key]!.sublist(0, 32768));
      expect(prefix.contentType, 'video/mp4');
    },
  );

  CloudUploads uploads() => CloudUploads(library: lib, file: queueFile)
    ..prepareMedia = false
    ..wifiCheck = (() async => true)
    ..singlePutLimit = mb
    ..partSize = mb
    ..retryWait = const Duration(milliseconds: 10);

  Future<File> video(String name, int size, [int seed = 7]) async {
    final f = File(p.join(tmp.path, name));
    await f.writeAsBytes(_bytes(size, seed));
    return f;
  }

  test(
    'x2 uploads directly or waits for subtitles on the original file',
    () async {
      SubtitleStore.overrideDir = tmp;
      addTearDown(() => SubtitleStore.overrideDir = null);
      final queue = _ManualSubtitleQueue();
      final transfers = uploads()..useSubtitleQueue(queue);
      addTearDown(() {
        transfers.useSubtitleQueue(null);
        queue.dispose();
      });
      final withSubtitles = await video('with-subtitles.mp4', 100);
      final direct = await video('direct.mp4', 200);
      await transfers.add(
        [withSubtitles.path],
        videoSpeed: 2,
        subtitlesFirst: true,
      );
      await transfers.add([direct.path], videoSpeed: 2);
      Future<void> waitFor(bool Function() ready) async {
        final timer = Stopwatch()..start();
        while (!ready()) {
          if (timer.elapsed > const Duration(seconds: 5)) {
            fail('Cloud or the subtitle queue did not advance');
          }
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
      }

      await waitFor(() => queue.items.isNotEmpty && lib.videos.isNotEmpty);

      final pending = transfers.jobFor(withSubtitles.path)!;
      final subtitleJob = queue.items.single;
      expect(subtitleJob.job.source, withSubtitles.absolute.path);
      expect(pending.waitingForSubtitles, isTrue);
      expect(r2.objects, isNot(contains(pending.key)));
      expect(lib.videos.single.speed, 2);
      expect(lib.videos.single.name, 'direct.mp4 (x2)');
      expect(UploadJob.fromJson(pending.toJson()).waitingForSubtitles, isTrue);

      queue.failJob(subtitleJob);
      await waitFor(() => pending.state == UploadState.failed);
      expect(pending.error, contains('Không đọc được âm thanh'));
      expect(r2.objects, isNot(contains(pending.key)));
      transfers.resume(pending.id);
      await waitFor(() => subtitleJob.state == PcJobState.queued);
      expect(queue.items, hasLength(1));

      await SubtitleStore.save(
        SavedSubs(
          id: subtitleJob.job.id,
          title: subtitleJob.job.title,
          page: subtitleJob.job.page,
          source: subtitleJob.job.source,
          language: 'vi',
          updated: DateTime.now(),
          cues: const [Cue(start: 2, end: 4, text: 'Xin chào')],
          covered: const [(0, 8)],
          duration: 8,
          complete: true,
        ),
      );
      queue.finish(subtitleJob);
      await settle(transfers);
      expect(pending.state, UploadState.done, reason: pending.error);
      expect(pending.waitingForSubtitles, isFalse);
      final output = lib.videos.singleWhere((v) => v.id == pending.id);
      final outputSubs = await SubtitleStore.load(
        SubtitleStore.idFor(output.page),
      );
      expect(outputSubs?.cues.single.start, 1);
      expect(outputSubs?.cues.single.end, 2);
      expect(
        (await SubtitleStore.load(subtitleJob.job.id))?.cues.single.start,
        2,
      );
    },
  );

  Future<void> saveQueue(List<UploadJob> jobs) =>
      queueFile.writeAsString(jsonEncode([for (final j in jobs) j.toJson()]));

  test('a 2.5 MB file goes up in 3 parts, byte for byte', () async {
    final f = await video('Phim dài.mp4', 2621440);
    final u = uploads();
    await u.add([f.path]);
    await settle(u);

    final job = u.jobs.single;
    expect(job.state, UploadState.done, reason: job.error);
    expect(r2.count('CreateMultipartUpload'), 1);
    expect(r2.count('UploadPart'), 3);
    expect(r2.count('CompleteMultipartUpload'), 1);
    expect(r2.objects[job.key], await f.readAsBytes());
    expect(r2.uploads, isEmpty);
    expect((await lib.client().readPrefix(job.key)).contentType, 'video/mp4');

    final meta = r2.objects['videos/${job.id}.json'];
    expect(meta, isNotNull);
    final j = jsonDecode(utf8.decode(meta!)) as Map<String, Object?>;
    expect(j['name'], 'Phim dài.mp4');
    expect(j['size'], 2621440);

    final v = lib.videos.single;
    expect(v.id, job.id);
    expect(v.key, job.key);
    expect(v.name, 'Phim dài.mp4');
    expect(v.size, 2621440);
    expect(lib.quota.objects, 2621440 + meta.length);
  });

  test('a small file goes up in one PUT', () async {
    final f = await video('ngắn.mp4', 300000, 3);
    final u = uploads();
    await u.add([f.path]);
    await settle(u);

    final job = u.jobs.single;
    expect(job.state, UploadState.done, reason: job.error);
    expect(r2.count('CreateMultipartUpload'), 0);
    expect(r2.count('UploadPart'), 0);
    expect(r2.count('PutObject:${job.key}'), 1);
    expect(r2.objects[job.key], await f.readAsBytes());
    expect(r2.objects.containsKey('videos/${job.id}.json'), isTrue);
    expect(lib.videos.single.id, job.id);
  });

  test(
    'an upload that would pass the limit is refused before sending',
    () async {
      r2.fakeSizes['videos/old.mp4'] = R2Settings.instance.limitBytes - 1000000;
      final f = await video('to.mp4', 2621440);
      final u = uploads();
      await u.add([f.path]);
      await settle(u);

      final job = u.jobs.single;
      expect(job.state, UploadState.failed);
      expect(job.error, startsWith('Không đủ chỗ trên Cloud'));
      expect(r2.count('PutObject'), 0);
      expect(r2.count('UploadPart'), 0);
      expect(r2.count('CreateMultipartUpload'), 0);
      expect(lib.quota.holds(job.id), isFalse);
    },
  );

  test('an upload R2 no longer knows starts again and finishes', () async {
    final f = await video('cũ.mkv', 2621440, 11);
    final job = UploadJob(
      id: newCloudId(),
      path: f.path,
      name: 'cũ.mkv',
      state: UploadState.uploading,
      size: 2621440,
      uploadPath: f.path,
      uploadId: 'gone',
      partSize: mb,
      parts: [const R2Part(number: 1, etag: '"old"', size: mb)],
    );
    await saveQueue([job]);
    final u = uploads();
    await u.load();
    await settle(u);

    final done = u.jobs.single;
    expect(done.state, UploadState.done, reason: done.error);
    expect(done.uploadId, isNot('gone'));
    expect(r2.count('CreateMultipartUpload'), 1);
    // One refused (part 2 of the old upload), then the 3 parts again.
    expect(r2.count('UploadPart'), 4);
    expect(r2.objects[done.key], await f.readAsBytes());
    expect(r2.uploads, isEmpty);
    expect(lib.videos.single.name, 'cũ.mkv');
  });

  test('reopening the app sends only the parts still missing', () async {
    final f = await video('dở.mp4', 2621440, 5);
    final content = await f.readAsBytes();
    final id = newCloudId();
    final key = '$kCloudPrefix$id.mp4';
    final uploadId = r2.newUpload(key);
    final first = Uint8List.sublistView(content, 0, mb);
    r2.uploads[uploadId]!.parts[1] = Uint8List.fromList(first);
    await saveQueue([
      UploadJob(
        id: id,
        path: f.path,
        name: 'dở.mp4',
        state: UploadState.uploading,
        size: content.length,
        uploadPath: f.path,
        uploadId: uploadId,
        partSize: mb,
        parts: [R2Part(number: 1, etag: _etag(first), size: mb)],
      ),
    ]);

    final u = uploads();
    await u.load();
    await settle(u);

    final job = u.jobs.single;
    expect(job.state, UploadState.done, reason: job.error);
    expect(r2.count('CreateMultipartUpload'), 0);
    expect(r2.requests.where((r) => r.startsWith('UploadPart:')).toList(), [
      'UploadPart:2',
      'UploadPart:3',
    ]);
    expect(r2.objects[key], content);
    expect(lib.videos.single.id, id);
  });

  test(
    'a part failing twice with 500 is retried and the upload finishes',
    () async {
      r2
        ..failPart = 2
        ..failTimes = 2;
      final f = await video('mạng yếu.mp4', 2621440, 9);
      final u = uploads();
      await u.add([f.path]);
      await settle(u);

      final job = u.jobs.single;
      expect(job.state, UploadState.done, reason: job.error);
      expect(r2.count('UploadPart:2'), 3);
      expect(r2.count('UploadPart'), 5);
      expect(r2.objects[job.key], await f.readAsBytes());
    },
  );

  test('deleting a video removes its 3 objects and frees the space', () async {
    final f = await video('xoá.mp4', 400000, 13);
    final thumb = File(p.join(tmp.path, 'thumb.jpg'));
    await thumb.writeAsBytes(_bytes(5000, 1));
    await saveQueue([
      UploadJob(
        id: newCloudId(),
        path: f.path,
        name: 'xoá.mp4',
        size: 400000,
        uploadPath: f.path,
        thumbPath: thumb.path,
      ),
    ]);
    r2.objects['other/keep.bin'] = _bytes(1234);
    final u = uploads();
    await u.load();
    await settle(u);

    expect(u.jobs.single.state, UploadState.done, reason: u.jobs.single.error);
    expect(r2.objects.length, 4);
    final v = lib.videos.single;
    expect(v.hasThumb, isTrue);
    final before = lib.quota.objects;
    expect(before, 1234 + v.storedBytes);

    await lib.delete(v);
    expect(r2.count('DeleteObject'), 3);
    expect(r2.objects.keys, ['other/keep.bin']);
    expect(lib.quota.objects, before - v.storedBytes);
    expect(lib.videos, isEmpty);

    await lib.refresh(force: true);
    expect(lib.quota.objects, 1234);
  });

  test('of two queued files near the limit the second is refused', () async {
    r2.fakeSizes['videos/old.mp4'] = R2Settings.instance.limitBytes - 1000000;
    final a = await video('a.mp4', 600000, 21);
    final b = await video('b.mp4', 600000, 22);
    final u = uploads();
    await u.add([a.path, b.path]);
    await settle(u);

    final first = u.jobs[0], second = u.jobs[1];
    expect(first.state, UploadState.done, reason: first.error);
    expect(second.state, UploadState.failed);
    expect(second.error, startsWith('Không đủ chỗ trên Cloud'));
    expect(r2.objects.containsKey(first.key), isTrue);
    expect(r2.objects.containsKey(second.key), isFalse);
    expect(r2.count('PutObject:${second.key}'), 0);
    expect(lib.quota.projected, lessThanOrEqualTo(lib.quota.limit));
  });

  test(
    'a key without multipart visibility can browse but cannot reserve space',
    () async {
      r2.denyMultipartList = true;
      r2.objects['videos/abc.mp4'] = _bytes(1000);
      await lib.refresh(force: true);
      expect(lib.problem, isEmpty);
      expect(lib.quota.measured, isTrue);
      expect(lib.quota.objects, 1000);
      expect(lib.videos.single.id, 'abc');

      final f = await video('quyền hẹp.mp4', 2621440, 4);
      final u = uploads();
      await u.add([f.path]);
      await settle(u);
      expect(u.jobs.single.state, UploadState.failed);
      expect(u.jobs.single.error, contains('dung lượng'));
      expect(r2.objects[u.jobs.single.key], isNull);
    },
  );

  test(
    'stale uploads that cannot be aborted or read do not break listing',
    () async {
      r2.denyAbort = true;
      final stale = r2.newUpload(
        'videos/stale.mp4',
        initiated: DateTime.now().toUtc().subtract(const Duration(days: 2)),
      );
      r2.uploads[stale]!.parts[1] = _bytes(3000);
      await lib.refresh(force: true);
      expect(lib.problem, isEmpty);
      expect(r2.count('AbortMultipartUpload'), 1);
      expect(lib.quota.used, 3000);

      r2.denyMultipartList = true;
      await lib.refresh(force: true);
      expect(lib.problem, isEmpty);
      expect(lib.quota.used, 0);
    },
  );
}
