import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video/services/pc_sync.dart';
import 'package:video/services/subtitle_store.dart';
import 'package:video/services/transfer/downloads.dart';
import 'package:video/services/transfer/pc_media.dart';

class _NoJobs implements PcSyncHandler {
  @override
  String get name => 'Laptop';
  @override
  Future<int> addJobs(List<PcJob> jobs) async => 0;
  @override
  Future<List<PcJobStatus>> status(List<String> ids) async => const [];
  @override
  Future<SavedSubs?> result(String id) async => null;
  @override
  Future<void> forget(List<String> ids) async {}
}

Uint8List _bytes(int n, [int seed = 7]) =>
    Uint8List.fromList(List.generate(n, (i) => (i * 31 + seed) % 251));

Future<(int, Map<String, String>, List<int>)> _get(
  Uri uri, {
  String? range,
}) async {
  final c = HttpClient();
  try {
    final req = await c.getUrl(uri);
    if (range != null) req.headers.set('range', range);
    final res = await req.close();
    final body = await res.fold<List<int>>([], (a, b) => a..addAll(b));
    final headers = <String, String>{};
    res.headers.forEach((k, v) => headers[k] = v.join(','));
    return (res.statusCode, headers, body);
  } finally {
    c.close(force: true);
  }
}

void main() {
  const code = 'K7Q2-M9XD-4PWA';
  late Directory tmp, shared, outside, inbox;
  late PcMediaShare share;
  late PcSyncServer server;
  late PcSyncClient phone;
  late File video;
  final content = _bytes(300000);

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    tmp = await Directory.systemTemp.createTemp('pcmedia');
    shared = await Directory(p.join(tmp.path, 'Phim')).create();
    outside = await Directory(p.join(tmp.path, 'Riêng')).create();
    inbox = await Directory(p.join(tmp.path, 'inbox')).create();
    video = File(p.join(shared.path, 'tap 1.mp4'))..writeAsBytesSync(content);
    File(p.join(shared.path, 'ghi chu.txt')).writeAsStringSync('không phải video');
    File(p.join(outside.path, 'bi mat.mp4')).writeAsBytesSync(_bytes(1000));
    share = PcMediaShare(inbox: inbox, store: false);
    await share.addFolder(shared.path);
    server = await PcSyncServer.start(
      code,
      _NoJobs(),
      port: 0,
      address: InternetAddress.loopbackIPv4,
      media: share,
    );
    phone = PcSyncClient('127.0.0.1:${server.port}', code);
  });

  tearDown(() async {
    phone.close();
    await server.close();
    // Windows may hold a file a moment after it is closed.
    for (var i = 0; ; i++) {
      try {
        await tmp.delete(recursive: true);
        break;
      } on FileSystemException {
        if (i == 20) rethrow;
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
    }
  });

  test('ranges are read the way players ask', () {
    expect(parseRange(null, 1000), isNull);
    expect(parseRange('bytes=0-', 1000)!.end, 999);
    final r = parseRange('bytes=100-199', 1000)!;
    expect((r.start, r.end, r.length), (100, 199, 100));
    expect(parseRange('bytes=-200', 1000)!.start, 800);
    expect(parseRange('bytes=900-5000', 1000)!.end, 999);
    expect(parseRange('bytes=0-1,5-9', 1000)!.end, 1);
    expect(() => parseRange('bytes=1000-', 1000), throwsRangeError);
    expect(() => parseRange('bytes=5-2', 1000), throwsRangeError);
  });

  test('only videos in shared folders are listed and served', () async {
    final files = await phone.mediaList();
    expect(files.map((f) => f.name), ['tap 1.mp4']);
    final id = files.single.id;

    final uri = await phone.fileUri(id);
    final (status, headers, body) = await _get(uri, range: 'bytes=1000-1999');
    expect(status, 206);
    expect(headers['content-range'], 'bytes 1000-1999/${content.length}');
    expect(headers['accept-ranges'], 'bytes');
    expect(headers['content-type'], 'video/mp4');
    expect(body, content.sublist(1000, 2000));

    final whole = await _get(uri);
    expect(whole.$1, 200);
    expect(whole.$3.length, content.length);

    final past = await _get(uri, range: 'bytes=${content.length}-');
    expect(past.$1, 416);

    // A folder no longer shared is no longer served.
    await share.removeFolder(shared.path);
    expect((await _get(uri)).$1, 404);
  });

  test('links need the pairing code and expire', () async {
    final id = (await phone.mediaList()).single.id;
    final good = await phone.fileUri(id);
    final forged = good.replace(
      queryParameters: {...good.queryParameters, 't': 'a' * 64},
    );
    expect((await _get(forged)).$1, 401);

    final other = PcSyncClient('127.0.0.1:${server.port}', 'AAAA-BBBB-CCCC');
    addTearDown(other.close);
    expect((await _get(await other.fileUri(id))).$1, 401);

    final expired = await phone.fileUri(id, valid: const Duration(seconds: -5));
    expect((await _get(expired)).$1, 401);

    // A valid link to something not shared (a guessed path) finds nothing.
    final guessed = await phone.fileUri('../Riêng/bi mat.mp4');
    expect((await _get(guessed)).$1, 404);
  });

  test('an offered video arrives whole and checked', () async {
    await share.offer([video.path]);
    for (var i = 0; i < 100 && (await phone.offers()).isEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    final offer = (await phone.offers()).single;
    expect(offer.sha256, isNotEmpty);
    await phone.answerOffer(offer.id, 'accept');

    final downloads = Downloads(dir: await Directory(p.join(tmp.path, 'dl')).create())
      ..retryWait = const Duration(milliseconds: 10);
    downloads.register(kPcScheme, (s) => phone.fileUri(s.substring(kPcScheme.length)));
    final finished = Completer<DownloadTask>();
    downloads.onDone = (t) async {
      await phone.answerOffer(t.offerId, 'done');
      finished.complete(t);
    };
    await downloads.add(
      source: '$kPcScheme${offer.id}',
      name: offer.name,
      total: offer.size,
      sha256: offer.sha256,
      offerId: offer.id,
    );
    final t = await finished.future.timeout(const Duration(seconds: 20));
    expect(await File(t.savedPath).readAsBytes(), content);
    expect(share.allOffers.single.state, OfferState.done);
    expect(await phone.offers(), isEmpty);
  });

  test('a wrong checksum is not kept', () async {
    final id = (await phone.mediaList()).single.id;
    final downloads = Downloads(dir: await Directory(p.join(tmp.path, 'dl')).create())
      ..retryWait = const Duration(milliseconds: 10);
    downloads.register(kPcScheme, (s) => phone.fileUri(s.substring(kPcScheme.length)));
    final t = await downloads.add(
      source: '$kPcScheme$id',
      name: 'tap 1.mp4',
      sha256: '0' * 64,
    );
    for (var i = 0; i < 200 && t.state != DownloadState.failed; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
    expect(t.state, DownloadState.failed);
    expect(t.error, contains('mã kiểm tra'));
    expect(File(p.join(tmp.path, 'dl', '${t.id}.part')).existsSync(), isFalse);
  });

  test('a phone video reaches the computer intact', () async {
    final mine = File(p.join(tmp.path, 'tu dien thoai.mp4'))
      ..writeAsBytesSync(_bytes(123457, 3));
    var last = 0;
    await phone.upload(mine, 'tu dien thoai.mp4', onSent: (s, _) => last = s);
    expect(last, 123457);
    final got = File(p.join(inbox.path, 'tu dien thoai.mp4'));
    expect(await got.readAsBytes(), await mine.readAsBytes());
    expect(share.fromPhone.single.ok, isTrue);

    // A name that tries to leave the folder stays in it.
    await phone.upload(mine, '..\\..\\thoat.mp4');
    expect(File(p.join(inbox.path, 'thoat.mp4')).existsSync(), isTrue);
    expect(File(p.join(tmp.path, 'thoat.mp4')).existsSync(), isFalse);
  });

  test('a download cut off carries on from where it stopped', () async {
    // A server that drops the first connection halfway through.
    final data = _bytes(200000, 11);
    var requests = 0;
    final ranges = <String?>[];
    final flaky = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(flaky.close);
    flaky.listen((socket) {
      final head = <int>[];
      var answered = false;
      socket.listen((chunk) async {
        if (answered) return;
        head.addAll(chunk);
        final text = String.fromCharCodes(head);
        if (!text.contains('\r\n\r\n')) return;
        answered = true;
        requests++;
        final m = RegExp(r'range: *(.+)\r', caseSensitive: false).firstMatch(text);
        final asked = m?.group(1)?.trim();
        ranges.add(asked);
        final r = parseRange(asked, data.length);
        final start = r?.start ?? 0;
        final status = r == null ? '200 OK' : '206 Partial Content';
        socket.add(
          ('HTTP/1.1 $status\r\n'
                  'Content-Length: ${data.length - start}\r\n'
                  '${r == null ? '' : 'Content-Range: bytes $start-${data.length - 1}/${data.length}\r\n'}'
                  'Connection: close\r\n\r\n')
              .codeUnits,
        );
        if (requests == 1) {
          socket.add(data.sublist(0, 80000));
          await socket.flush();
          socket.destroy();
          return;
        }
        socket.add(data.sublist(start));
        await socket.flush();
        await socket.close();
      });
    });
    final downloads = Downloads(dir: await Directory(p.join(tmp.path, 'dl')).create())
      ..retryWait = const Duration(milliseconds: 10);
    downloads.register(
      'test:',
      (_) async => Uri.parse('http://127.0.0.1:${flaky.port}/v.mp4'),
    );
    final finished = Completer<DownloadTask>();
    downloads.onDone = finished.complete;
    await downloads.add(source: 'test:v', name: 'v.mp4');
    final t = await finished.future.timeout(const Duration(seconds: 20));
    expect(await File(t.savedPath).readAsBytes(), data);
    expect(requests, 2);
    expect(ranges.last, 'bytes=80000-');
  });

  test('a cloud download on the computer lands in its folder', () async {
    final part = File(p.join(tmp.path, 'x.part'))..writeAsBytesSync(_bytes(500));
    final first = await share.keep(part, 'phim/../tap 2.mp4');
    expect(p.dirname(first), inbox.path);
    expect(p.basename(first), 'tap 2.mp4');
    expect(part.existsSync(), isFalse);
    final again = File(p.join(tmp.path, 'y.part'))..writeAsBytesSync(_bytes(5));
    expect(p.basename(await share.keep(again, 'tap 2.mp4')), 'tap 2 (1).mp4');
  });
}
