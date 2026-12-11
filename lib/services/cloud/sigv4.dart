import 'dart:convert';

import 'package:crypto/crypto.dart';

/// Hash of an empty body, sent with GET, HEAD and DELETE.
const kEmptySha256 =
    'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855';

/// For bodies streamed from a file: the body is not hashed up front.
const kUnsignedPayload = 'UNSIGNED-PAYLOAD';

/// AWS Signature Version 4, the way S3 (and Cloudflare R2, which speaks
/// the S3 API) expects it. Written here so no AWS SDK is needed.
class SigV4 {
  SigV4({
    required this.accessKey,
    required this.secretKey,
    this.region = 'auto',
    this.service = 's3',
  });

  final String accessKey, secretKey, region, service;

  /// RFC 3986 encoding as S3 wants it: only A-Z a-z 0-9 - _ . ~ stay;
  /// [keepSlash] keeps the path's slashes.
  static String encode(String value, {bool keepSlash = false}) {
    final out = StringBuffer();
    for (final b in utf8.encode(value)) {
      final c = String.fromCharCode(b);
      final plain =
          (b >= 0x41 && b <= 0x5A) ||
          (b >= 0x61 && b <= 0x7A) ||
          (b >= 0x30 && b <= 0x39) ||
          c == '-' ||
          c == '_' ||
          c == '.' ||
          c == '~' ||
          (keepSlash && c == '/');
      if (plain) {
        out.write(c);
      } else {
        out.write('%${b.toRadixString(16).toUpperCase().padLeft(2, '0')}');
      }
    }
    return out.toString();
  }

  /// The query string in canonical form (sorted, strictly encoded). The
  /// same text is used in the request, so both always agree.
  static String canonicalQuery(Map<String, String> query) {
    final pairs =
        [for (final e in query.entries) (encode(e.key), encode(e.value))]
          ..sort((a, b) {
            final k = a.$1.compareTo(b.$1);
            return k != 0 ? k : a.$2.compareTo(b.$2);
          });
    return pairs.map((p) => '${p.$1}=${p.$2}').join('&');
  }

  static String _two(int v) => v.toString().padLeft(2, '0');

  /// 20130524T000000Z
  static String amzDate(DateTime t) {
    final u = t.toUtc();
    return '${u.year}${_two(u.month)}${_two(u.day)}T'
        '${_two(u.hour)}${_two(u.minute)}${_two(u.second)}Z';
  }

  List<int> _signingKey(String day) {
    List<int> h(List<int> key, String data) =>
        Hmac(sha256, key).convert(utf8.encode(data)).bytes;
    final kDate = h(utf8.encode('AWS4$secretKey'), day);
    final kRegion = h(kDate, region);
    final kService = h(kRegion, service);
    return h(kService, 'aws4_request');
  }

  String _signature(String day, String stringToSign) => Hmac(
    sha256,
    _signingKey(day),
  ).convert(utf8.encode(stringToSign)).toString();

  String _scope(String day) => '$day/$region/$service/aws4_request';

  /// The headers to add to a request ([path] already encoded, starting
  /// with '/'). [headers] must include `host`; the result adds
  /// `x-amz-date`, `x-amz-content-sha256` and `Authorization`.
  Map<String, String> signHeaders({
    required String method,
    required String path,
    Map<String, String> query = const {},
    required Map<String, String> headers,
    String payloadHash = kEmptySha256,
    DateTime? now,
  }) {
    final date = amzDate(now ?? DateTime.now());
    final day = date.substring(0, 8);
    final all = <String, String>{
      for (final e in headers.entries) e.key.toLowerCase(): e.value.trim(),
      'x-amz-date': date,
      'x-amz-content-sha256': payloadHash,
    };
    final names = all.keys.toList()..sort();
    final canonicalHeaders = names.map((n) => '$n:${all[n]}\n').join();
    final signedHeaders = names.join(';');
    final request = [
      method,
      path,
      canonicalQuery(query),
      canonicalHeaders,
      signedHeaders,
      payloadHash,
    ].join('\n');
    final toSign = [
      'AWS4-HMAC-SHA256',
      date,
      _scope(day),
      sha256.convert(utf8.encode(request)).toString(),
    ].join('\n');
    return {
      'x-amz-date': date,
      'x-amz-content-sha256': payloadHash,
      'Authorization':
          'AWS4-HMAC-SHA256 Credential=$accessKey/${_scope(day)}, '
          'SignedHeaders=$signedHeaders, '
          'Signature=${_signature(day, toSign)}',
    };
  }

  /// A link anyone can use until it expires (at most 7 days), signed for
  /// the host only. Returns the full query string to append to [path].
  String presignQuery({
    required String method,
    required String host,
    required String path,
    Map<String, String> query = const {},
    required Duration expires,
    DateTime? now,
  }) {
    final date = amzDate(now ?? DateTime.now());
    final day = date.substring(0, 8);
    final seconds = expires.inSeconds.clamp(1, 604800);
    final q = <String, String>{
      ...query,
      'X-Amz-Algorithm': 'AWS4-HMAC-SHA256',
      'X-Amz-Credential': '$accessKey/${_scope(day)}',
      'X-Amz-Date': date,
      'X-Amz-Expires': '$seconds',
      'X-Amz-SignedHeaders': 'host',
    };
    final request = [
      method,
      path,
      canonicalQuery(q),
      'host:$host\n',
      'host',
      kUnsignedPayload,
    ].join('\n');
    final toSign = [
      'AWS4-HMAC-SHA256',
      date,
      _scope(day),
      sha256.convert(utf8.encode(request)).toString(),
    ].join('\n');
    return '${canonicalQuery(q)}&X-Amz-Signature=${_signature(day, toSign)}';
  }
}
