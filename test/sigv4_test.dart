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
}
