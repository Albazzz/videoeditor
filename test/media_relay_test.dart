import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video/services/transfer/media_relay.dart';
import 'package:video/services/transfer/playback_stats.dart';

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
}
