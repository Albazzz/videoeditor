import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video/services/app_identity.dart';
import 'package:video/services/cloud/r2_client.dart';
import 'package:video/services/cloud/r2_config.dart';
import 'package:video/services/openrouter_translator.dart';
import 'package:video/services/pc_sync.dart';
import 'package:video/services/subtitle_store.dart';
import 'package:video/services/vercel_credits.dart';

class _NamedHandler implements PcSyncHandler {
  @override
  String get name => 'Aicall (Workstation)';
  @override
  Future<int> addJobs(List<PcJob> list) async => 0;
  @override
  Future<void> forget(List<String> ids) async {}
  @override
  Future<SavedSubs?> result(String id) async => null;
  @override
  Future<List<PcJobStatus>> status(List<String> ids) async => const [];
}

void main() {
  setUp(() {
    OpenRouterTranslator.resetRateLimits();
    SharedPreferences.setMockInitialValues({});
  });

  test('OpenRouter, Vercel gateway, and Vercel credits send Aicall headers', () async {
    late Map<String, String> translateHeaders;
    late Map<String, String> creditsHeaders;

    final client = MockClient((req) async {
      if (req.url.path.endsWith('/credits')) {
        creditsHeaders = req.headers;
        return http.Response(
          jsonEncode({'balance': '5.0', 'total_used': '1.0'}),
          200,
        );
      }
      translateHeaders = req.headers;
      return http.Response(
        jsonEncode({
          'model': kVercel.defaultModel,
          'choices': [
            {
              'message': {'content': '{"1":"OK"}'},
            },
          ],
        }),
        200,
      );
    });

    final t = OpenRouterTranslator(
      apiKey: 'vc-k',
      model: kVercel.defaultModel,
      provider: kVercel,
      client: client,
    );
    addTearDown(t.dispose);

    await t.translateBatch(['Hello'], 'en');
    expect(translateHeaders['X-Title'], kAppName);
    expect(translateHeaders['User-Agent'], appUserAgent());

    await VercelCreditsApi.fetch('vc-k', client: client);
    expect(creditsHeaders['X-Title'], kAppName);
    expect(creditsHeaders['User-Agent'], appUserAgent());
  });

  test('R2 upload signs x-amz-meta-app: Aicall in SigV4 and sends User-Agent', () async {
    String? seenMeta;
    String? seenSignedHeaders;
    String? seenUa;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((req) async {
      await req.drain<void>();
      seenMeta = req.headers.value('x-amz-meta-app');
      seenSignedHeaders = req.headers.value('authorization');
      seenUa = req.headers.value(HttpHeaders.userAgentHeader);
      req.response.statusCode = 200;
      await req.response.close();
    });

    final r2 = R2Client(
      const R2Config(
        accountId: 'acc',
        accessKeyId: 'ak',
        secretAccessKey: 'sk',
        bucket: 'bucket',
      ),
      endpoint: Uri.parse('http://127.0.0.1:${server.port}'),
    );
    addTearDown(r2.close);

    await r2.putBytes('test/meta.txt', utf8.encode('hi'));
    expect(seenMeta, kAppName);
    expect(seenSignedHeaders, contains('x-amz-meta-app'));
    expect(seenUa, appUserAgent());
  });

  test('PC pairing hello announces Aicall app identity without changing protocol', () async {
    final server = await PcSyncServer.start('ABCD-EFGH-IJKL', _NamedHandler());
    addTearDown(server.close);
    final client = PcSyncClient('127.0.0.1:${server.port}', 'ABCD-EFGH-IJKL');
    expect(await client.hello(), 'Aicall (Workstation)');
  });
}
