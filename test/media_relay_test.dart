import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video/services/app_log.dart';
import 'package:video/services/cloud/r2_client.dart';
import 'package:video/services/cloud/r2_config.dart';
import 'package:video/services/cloud/sigv4.dart';
import 'package:video/services/transfer/media_relay.dart';
import 'package:video/services/transfer/playback_stats.dart';

Future<HttpServer> _server() async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  addTearDown(() => server.close(force: true));
  return server;
}

Uri _upstream(HttpServer server) =>
    Uri.parse('http://127.0.0.1:${server.port}/file');

MediaRelay _relay(Future<Uri> Function(String, String) resolve) {
  SharedPreferences.setMockInitialValues({});
  return MediaRelay.withBinder((_) => _server(), resolve: resolve);
}

Future<HttpClientResponse> _request(
  MediaRelay relay, {
  String page = 'vsub-cloud:video.mp4',
  String method = 'GET',
  String? range,
  String? ifRange,
  PlaybackStats? stats,
}) async {
  final client = HttpClient();
  addTearDown(() => client.close(force: true));
  final url = Uri.parse(await relay.urlFor(page, stats: stats));
  final request = await client.openUrl(method, url);
  if (range != null) request.headers.set(HttpHeaders.rangeHeader, range);
  if (ifRange != null) request.headers.set(HttpHeaders.ifRangeHeader, ifRange);
  return request.close();
}

Future<void> _sendRange(HttpResponse response) async {
  response.statusCode = HttpStatus.partialContent;
  response.headers.set(HttpHeaders.contentRangeHeader, 'bytes 0-1/32');
  response.headers.contentType = ContentType('video', 'mp4');
  response.contentLength = 2;
  response.add([4, 2]);
  await response.close();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  test('rebinds a closed relay once for concurrent requests', () async {
    SharedPreferences.setMockInitialValues({});
    final servers = <HttpServer>[];
    final relay = MediaRelay.withBinder((_) async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      servers.add(server);
      addTearDown(() => server.close(force: true));
      return server;
    });

    final original = Uri.parse(
      await relay.urlFor('vsub-cloud:folder/video.mp4'),
    );
    await servers.single.close(force: true);

    final urls = await Future.wait([
      relay.urlFor('vsub-cloud:folder/video.mp4'),
      relay.urlFor('vsub-pc:video'),
      relay.checkAfterResume(),
    ]);
    final repaired = Uri.parse(urls.first as String);
    expect(servers, hasLength(2));
    expect(repaired.path, original.path);
    expect(Uri.parse(urls[1] as String).port, repaired.port);

    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    final request = await client.getUrl(repaired.replace(path: '/probe'));
    final response = await request.close();
    expect(response.statusCode, HttpStatus.forbidden);
    await response.drain<void>();
  });

  test('forwards Range and stops the upstream on disconnect', () async {
    SharedPreferences.setMockInitialValues({});
    final upstream = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(upstream.close);
    final served = Completer<void>();
    final closed = Completer<void>();
    upstream.listen((socket) {
      addTearDown(socket.destroy);
      final request = StringBuffer();
      void disconnect() {
        if (!closed.isCompleted) closed.complete();
      }

      socket.listen(
        (chunk) {
          request.write(latin1.decode(chunk));
          if (served.isCompleted || !request.toString().contains('\r\n\r\n')) {
            return;
          }
          expect(request.toString().toLowerCase(), contains('range: bytes=8-'));
          socket.write(
            'HTTP/1.1 206 Partial Content\r\n'
            'Content-Range: bytes 8-10000007/10000008\r\n'
            'Content-Length: 10000000\r\n\r\n',
          );
          socket.add(List<int>.filled(16384, 0));
          served.complete();
        },
        onError: (Object _) => disconnect(),
        onDone: disconnect,
      );
    });
    final relay = MediaRelay.withBinder(
      (_) async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        return server;
      },
      resolve: (_, _) async =>
          Uri.parse('http://127.0.0.1:${upstream.port}/file'),
    );
    final stats = PlaybackStats('Cloud relay');
    final measured = Completer<void>();
    stats.addListener(() {
      if (stats.transferredBytes > 0 && !measured.isCompleted) {
        measured.complete();
      }
    });
    final uri = Uri.parse(
      await relay.urlFor('vsub-cloud:video.mp4', stats: stats),
    );
    final socket = await Socket.connect(uri.host, uri.port);
    addTearDown(socket.destroy);
    socket.write(
      'GET ${uri.path}?${uri.query} HTTP/1.1\r\nHost: ${uri.authority}\r\nRange: bytes=8-\r\n\r\n',
    );
    await served.future.timeout(
      const Duration(seconds: 3),
      onTimeout: () {
        fail('Relay did not contact the upstream');
      },
    );
    final iterator = StreamIterator(socket);
    final headers = StringBuffer();
    while (await iterator.moveNext().timeout(
      const Duration(seconds: 3),
      onTimeout: () {
        fail('Relay did not send response headers');
      },
    )) {
      headers.write(latin1.decode(iterator.current));
      if (headers.toString().contains('\r\n\r\n\x00')) break;
    }
    expect(headers.toString(), contains('206 Partial Content'));
    expect(
      headers.toString().toLowerCase(),
      contains('content-range: bytes 8-10000007/10000008'),
    );
    socket.destroy();
    await iterator.cancel();
    await closed.future.timeout(
      const Duration(seconds: 3),
      onTimeout: () {
        fail('Upstream remained connected after the player disconnected');
      },
    );
    await measured.future.timeout(const Duration(seconds: 3));
    expect(stats.status, 206);
    expect(stats.relayFirstByteMs, isNonNegative);
    expect(stats.bytesPerSecond, greaterThan(0));
  });

  test(
    'Cloud sends one range without If-Range, gzip or a request body',
    () async {
      final server = await _server();
      final seen = <HttpRequest>[];
      final lengths = <int>[];
      server.listen((req) async {
        seen.add(req);
        lengths.add((await req.expand((chunk) => chunk).toList()).length);
        if (req.headers.value(HttpHeaders.ifRangeHeader) != null ||
            req.headers.value(HttpHeaders.rangeHeader)?.contains(',') == true) {
          req.response.statusCode = HttpStatus.badRequest;
          await req.response.close();
          return;
        }
        await _sendRange(req.response);
      });
      final relay = _relay((_, _) async => _upstream(server));
      for (final validator in ['"old-etag"', 'Sat, 12 Dec 2026 07:00:00 GMT']) {
        final response = await _request(
          relay,
          range: 'bytes=0-1,100-200',
          ifRange: validator,
        );
        expect(response.statusCode, HttpStatus.partialContent);
        expect(
          response.headers.value(HttpHeaders.contentRangeHeader),
          'bytes 0-1/32',
        );
        expect(await response.expand((chunk) => chunk).toList(), [4, 2]);
      }
      expect(seen, hasLength(2));
      expect(lengths, [0, 0]);
      for (final req in seen) {
        expect(req.headers.value(HttpHeaders.rangeHeader), 'bytes=0-1');
        for (final header in [
          HttpHeaders.ifRangeHeader,
          HttpHeaders.acceptEncodingHeader,
          HttpHeaders.userAgentHeader,
          HttpHeaders.contentLengthHeader,
          HttpHeaders.transferEncodingHeader,
        ]) {
          expect(req.headers.value(header), isNull, reason: header);
        }
      }
      final invalid = await _request(relay, range: 'bytes=100-10');
      expect(invalid.statusCode, HttpStatus.requestedRangeNotSatisfiable);
      await invalid.drain<void>();
      expect(seen, hasLength(2));
    },
  );

  test('Cloud signs again when the first attempt returns 400', () async {
    final server = await _server();
    final seen = <Uri>[];
    server.listen((req) async {
      seen.add(req.uri);
      if (seen.length == 1) {
        req.response.statusCode = HttpStatus.badRequest;
        req.response.write('<Error><Code>InvalidArgument</Code></Error>');
        await req.response.close();
        return;
      }
      await _sendRange(req.response);
    });
    var signatures = 0;
    final relay = _relay(
      (_, _) async =>
          _upstream(server).replace(query: 'X-Amz-Signature=${++signatures}'),
    );
    final stats = PlaybackStats('Cloud relay');
    final response = await _request(relay, range: 'bytes=0-1', stats: stats);
    expect(response.statusCode, HttpStatus.partialContent);
    expect(await response.expand((chunk) => chunk).toList(), [4, 2]);
    expect(seen.map((url) => url.queryParameters['X-Amz-Signature']), [
      '1',
      '2',
    ]);
    expect(stats.status, HttpStatus.partialContent);
    expect(stats.relayProblem.value, isEmpty);
    expect(relay.problem.value, isEmpty);
  });

  test(
    'logs redacted R2 XML and returns an empty error response after one retry',
    () async {
      final directory = await Directory.systemTemp.createTemp('relay-log');
      final flutterError = FlutterError.onError;
      final dartError = PlatformDispatcher.instance.onError;
      final originalPrint = debugPrint;
      addTearDown(() async {
        FlutterError.onError = flutterError;
        PlatformDispatcher.instance.onError = dartError;
        debugPrint = originalPrint;
        await directory.delete(recursive: true);
      });
      await AppLog.init(directory: directory);

      const accessKey = 'example-account-key';
      const signature = 'abcdef0123456789';
      final server = await _server();
      final url = _upstream(server).replace(
        queryParameters: {
          'X-Amz-Credential': '$accessKey/20261212/auto/s3/aws4_request',
          'X-Amz-Signature': signature,
        },
      );
      var rejected = 0;
      server.listen((req) async {
        if (req.headers.value(HttpHeaders.rangeHeader) == 'bytes=0-1') {
          await _sendRange(req.response);
          return;
        }
        rejected++;
        req.response.statusCode = HttpStatus.badRequest;
        req.response.headers.contentType = ContentType('application', 'xml');
        req.response.write(
          '<Error><Code>InvalidArgument</Code>'
          '<Message>Range rejected &amp; recheck $accessKey $signature '
          '${url.toString().replaceAll('&', '&amp;')}</Message>'
          '<Unused>${'x' * 8192}</Unused></Error>',
        );
        await req.response.close();
      });
      final relay = _relay((_, _) async => url);
      final stats = PlaybackStats('Cloud relay');
      final success = await _request(relay, range: 'bytes=0-1', stats: stats);
      expect(success.statusCode, HttpStatus.partialContent);
      await success.drain<void>();
      final failure = await _request(
        relay,
        range: 'bytes=2-3',
        ifRange: '"last-etag"',
        stats: stats,
      );
      expect(failure.statusCode, HttpStatus.badRequest);
      expect(await failure.expand((chunk) => chunk).toList(), isEmpty);
      expect(failure.headers.contentType?.mimeType, isNot('application/xml'));
      expect(rejected, 2);
      expect(
        relay.problem.value,
        contains('R2 400 InvalidArgument: Range rejected & recheck'),
      );
      expect(stats.relayProblem.value, relay.problem.value);
      final log = await AppLog.read();
      expect(log, contains('[phát video]'));
      expect(log, contains('Range bytes=0-1'));
      expect(log, contains('HTTP 206'));
      expect(log, contains('If-Range "last-etag"'));
      expect(log, contains('range=bytes=2-3'));
      expect(
        log,
        contains('HTTP 400 · Code InvalidArgument · Message Range rejected'),
      );
      expect(log, contains('ký lại và thử một lần'));
      for (final secret in [accessKey, signature, 'X-Amz-Signature=']) {
        expect(log, isNot(contains(secret)));
        expect(stats.relayProblem.value, isNot(contains(secret)));
      }
    },
  );

  test(
    'Cloud HEAD uses a HEAD signature and keeps the object length',
    () async {
      final server = await _server();
      const config = R2Config(
        accountId: 'account',
        accessKeyId: 'fake-id',
        secretAccessKey: 'fake-secret',
        bucket: 'films',
      );
      final r2 = R2Client(config, endpoint: _upstream(server));
      addTearDown(r2.close);
      final seen = <HttpRequest>[];
      server.listen((req) async {
        seen.add(req);
        req.response.contentLength = 32;
        req.response.headers.contentType = ContentType('video', 'mp4');
        await req.response.close();
      });
      final relay = _relay(
        (_, method) async =>
            r2.presignGet('videos/A +%#脆.mp4', head: method == 'HEAD'),
      );
      final response = await _request(
        relay,
        method: 'HEAD',
        range: 'bytes=0-1',
      );
      expect(response.statusCode, HttpStatus.ok);
      expect(response.contentLength, 32);
      expect(await response.expand((chunk) => chunk).toList(), isEmpty);
      final req = seen.single;
      expect(req.method, 'HEAD');
      expect(req.headers.value(HttpHeaders.rangeHeader), isNull);
      expect(req.uri.pathSegments.last, 'A +%#脆.mp4');
      final signer = SigV4(
        accessKey: config.accessKeyId,
        secretKey: config.secretAccessKey,
      );
      expect(
        req.uri.query,
        signer.presignQuery(
          method: 'HEAD',
          host: req.headers.value(HttpHeaders.hostHeader)!,
          path: req.uri.path,
          expires: const Duration(hours: 1),
          now: DateTime.parse(req.uri.queryParameters['X-Amz-Date']!),
        ),
      );
    },
  );

  test('PC keeps If-Range and a PC error is not retried as R2', () async {
    final server = await _server();
    final seen = <HttpRequest>[];
    server.listen((req) async {
      seen.add(req);
      req.response.statusCode = HttpStatus.badRequest;
      await req.response.close();
    });
    final relay = _relay((_, _) async => _upstream(server));
    final response = await _request(
      relay,
      page: 'vsub-pc:video',
      range: 'bytes=8-',
      ifRange: '"pc-etag"',
    );
    expect(response.statusCode, HttpStatus.badRequest);
    await response.drain<void>();
    expect(seen.single.headers.value(HttpHeaders.rangeHeader), 'bytes=8-');
    expect(seen.single.headers.value(HttpHeaders.ifRangeHeader), '"pc-etag"');
    expect(relay.problem.value, 'Nơi phát trả lỗi 400');
  });

  test('non-XML R2 rejection falls back to body snippet or reason phrase', () async {
    final server = await _server();
    server.listen((req) async {
      req.response.statusCode = HttpStatus.badRequest;
      req.response.headers.set('cf-ray', 'ray123');
      req.response.write('<html><body>400 Bad Request</body></html>');
      await req.response.close();
    });
    final relay = _relay((_, _) async => _upstream(server));
    final response = await _request(relay, range: 'bytes=0-1');
    expect(response.statusCode, HttpStatus.badRequest);
    await response.drain<void>();
    expect(relay.problem.value, contains('R2 400 ray123: 400 Bad Request'));
  });

  test('R2Client.signObjectRequest signs host and range in headers', () async {
    final server = await _server();
    const config = R2Config(
      accountId: 'account',
      accessKeyId: 'fake-id',
      secretAccessKey: 'fake-secret',
      bucket: 'films',
    );
    final r2 = R2Client(config, endpoint: _upstream(server));
    addTearDown(r2.close);
    final req = r2.signObjectRequest('videos/test.mp4', range: 'bytes=0-1');
    expect(req.url.query, isEmpty);
    expect(req.url.path, '/films/videos/test.mp4');
    expect(req.headers[HttpHeaders.rangeHeader], 'bytes=0-1');
    expect(req.headers['Authorization'], contains('SignedHeaders=host;range;'));
  });
}
