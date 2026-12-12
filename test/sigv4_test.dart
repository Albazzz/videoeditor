import 'package:flutter_test/flutter_test.dart';
import 'package:video/services/cloud/sigv4.dart';

// The worked examples from Amazon's S3 Signature Version 4 pages.
final _signer = SigV4(
  accessKey: 'AKIAIOSFODNN7EXAMPLE',
  secretKey: 'wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY',
  region: 'us-east-1',
);
final _when = DateTime.utc(2013, 5, 24);
const _host = 'examplebucket.s3.amazonaws.com';

String _sig(Map<String, String> h) =>
    RegExp(r'Signature=([0-9a-f]+)').firstMatch(h['Authorization']!)!.group(1)!;

void main() {
  test('GET object with a range', () {
    final h = _signer.signHeaders(
      method: 'GET',
      path: '/test.txt',
      headers: {'host': _host, 'range': 'bytes=0-9'},
      now: _when,
    );
    expect(
      _sig(h),
      'f0e8bdb87c964420e857bd35b5d6ed310bd44f0170aba48dd91039c6036bdb41',
    );
    expect(
      h['Authorization'],
      contains('SignedHeaders=host;range;x-amz-content-sha256;x-amz-date'),
    );
  });

  test('GET bucket lifecycle (a query key with no value)', () {
    final h = _signer.signHeaders(
      method: 'GET',
      path: '/',
      query: {'lifecycle': ''},
      headers: {'host': _host},
      now: _when,
    );
    expect(
      _sig(h),
      'fea454ca298b7da1c68078a5d1bdbfbbe0d65c699e0f91ac7a200a0136783543',
    );
  });

  test('list objects (query sorted and encoded)', () {
    final h = _signer.signHeaders(
      method: 'GET',
      path: '/',
      query: {'prefix': 'J', 'max-keys': '2'},
      headers: {'host': _host},
      now: _when,
    );
    expect(
      _sig(h),
      '34b48302e7b5fa45bde8084f4b7868a86f0a534bc59db6670ed5711ef69dc6f7',
    );
  });

  test('presigned GET link', () {
    final q = _signer.presignQuery(
      method: 'GET',
      host: _host,
      path: '/test.txt',
      expires: const Duration(seconds: 86400),
      now: _when,
    );
    expect(
      q,
      endsWith(
        'X-Amz-Signature='
        'aeeed9bbccd4d02ee5c0109b86d86835f995330da4c265957d157751f604d404',
      ),
    );
    expect(q, contains('X-Amz-Expires=86400'));
  });

  test('encoding keeps only unreserved characters', () {
    expect(SigV4.encode('a b+c/d=é\$'), 'a%20b%2Bc%2Fd%3D%C3%A9%24');
    expect(SigV4.encode('videos/a b.mp4', keepSlash: true), 'videos/a%20b.mp4');
  });

  test('R2 GET and HEAD match botocore for an escaped object key', () {
    const host = 'example-account.r2.cloudflarestorage.com';
    final signer = SigV4(
      accessKey: 'example-r2-key',
      secretKey: 'example-r2-secret',
    );
    final path = '/films/${SigV4.encode('videos/A +%#脆.mp4', keepSlash: true)}';
    expect(path, '/films/videos/A%20%2B%25%23%E8%84%86.mp4');
    const signatures = {
      'GET': '31a39eeb33c13b4d1cc0f4eb236957f4cd283da26584495eccd26047c2342fc7',
      'HEAD':
          'fadd687a43bfe8afd77b0045978eab5df6ebf618a3b31ab582a07949a9aa39e5',
    };
    for (final entry in signatures.entries) {
      final query = signer.presignQuery(
        method: entry.key,
        host: host,
        path: path,
        expires: const Duration(hours: 1),
        now: DateTime.utc(2026, 12, 12, 7, 22),
      );
      final uri = Uri.parse('https://$host$path?$query');
      expect(uri.path, path);
      expect(uri.query, query);
      expect(
        uri.query,
        contains(
          'X-Amz-Credential=example-r2-key%2F20261212%2Fauto%2Fs3%2Faws4_request',
        ),
      );
      expect(uri.queryParameters['X-Amz-Expires'], '3600');
      expect(uri.queryParameters['X-Amz-Signature'], entry.value);
    }
  });

  test('presigned expiry stays in the supported range', () {
    String expiry(Duration duration) {
      final query = _signer.presignQuery(
        method: 'GET',
        host: _host,
        path: '/test.txt',
        expires: duration,
        now: _when,
      );
      return Uri.splitQueryString(query)['X-Amz-Expires']!;
    }

    expect(expiry(Duration.zero), '1');
    expect(expiry(const Duration(days: 8)), '604800');
  });
}
