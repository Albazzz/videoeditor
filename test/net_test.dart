import 'dart:io';
import 'package:video/services/app_log.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:video/services/audio_source.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:video/services/net.dart';

void main() {
  test(
    'cached link checks first KB and rejects expired HTML without leaking cookies',
    () async {
      FlutterSecureStorage.setMockInitialValues({});
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      var expired = false;
      server.listen((r) async {
        expect(r.headers.value('Range'), 'bytes=0-1023');
        expect(r.headers.value('Cookie'), 'session=private-cookie');
        r.response.write(expired ? '<html>expired</html>' : '#EXTM3U');
        await r.response.close();
      });
      final url = 'http://127.0.0.1:${server.port}/src';
      await AudioSource(url, {
        'Cookie': 'session=private-cookie',
      }).remember('id');
      expect((await AudioSource.usable('id'))?.url, url);
      expired = true;
      expect(await AudioSource.usable('id'), isNull);
      expect(
        AppLog.sanitize('Cookie: session=private-cookie'),
        isNot(contains('private-cookie')),
      );
    },
  );
  test('transient failures retry while permission errors do not', () async {
    var calls = 0;
    final client = MockClient(
      (_) async => http.Response('body', ++calls == 1 ? 503 : 200),
    );
    final res = await Net.fetch(
      Uri.parse('https://cdn.example/segment'),
      {},
      client: client,
    );
    expect(res.status, 200);
    expect(calls, 2);
    calls = 0;
    final forbidden = MockClient((_) async {
      calls++;
      return http.Response('', 403);
    });
    expect(
      (await Net.fetch(
        Uri.parse('https://cdn.example/segment'),
        {},
        client: forbidden,
      )).status,
      403,
    );
    expect(calls, 1);
  });

  test('a range-ignoring server cannot buffer the whole movie', () async {
    final client = MockClient((_) async => http.Response('x' * 1024, 200));
    await expectLater(
      Net.fetch(
        Uri.parse('https://cdn.example/video.mp4'),
        {'Range': 'bytes=0-31'},
        client: client,
        maxBytes: 32,
      ),
      throwsException,
    );
  });
}
