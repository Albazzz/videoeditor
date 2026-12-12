import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video/services/transfer/media_relay.dart';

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
}
