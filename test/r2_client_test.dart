import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video/services/cloud/r2_client.dart';
import 'package:video/services/cloud/r2_config.dart';

void main() {
  test(
    'a read-only key passes listing but is caught by the write check',
    () async {
      SharedPreferences.setMockInitialValues({});
      // Like R2 with an "Object Read only" token: reads work, writes 403.
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        await req.drain<void>();
        final res = req.response;
        if (req.method == 'GET') {
          res.write(
            '<ListBucketResult><IsTruncated>false</IsTruncated>'
            '</ListBucketResult>',
          );
        } else {
          res.statusCode = 403;
          res.write(
            '<Error><Code>AccessDenied</Code><Message>Access Denied'
            '</Message></Error>',
          );
        }
        await res.close();
      });
      final client = R2Client(
        const R2Config(
          accountId: 'acc',
          accessKeyId: 'id',
          secretAccessKey: 'secret',
          bucket: 'phim',
        ),
        endpoint: Uri.parse('http://127.0.0.1:${server.port}'),
      );
      addTearDown(client.close);

      expect(await client.listObjects(), isEmpty);
      await expectLater(
        client.checkWrite(),
        throwsA(
          isA<R2Error>()
              .having((e) => e.status, 'status', 403)
              .having(
                (e) => e.message,
                'message',
                contains('Object Read & Write'),
              )
              .having((e) => e.message, 'message', contains('AccessDenied')),
        ),
      );
    },
  );
}
