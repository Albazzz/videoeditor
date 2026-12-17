import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import '../app_identity.dart';
import 'r2_config.dart';
import 'r2_usage.dart';
import 'sigv4.dart';

class R2Object {
  const R2Object({
    required this.key,
    required this.size,
    this.etag = '',
    this.modified,
  });
  final String key, etag;
  final int size;
  final DateTime? modified;
}

/// A multipart upload started and not yet finished or aborted.
class R2Upload {
  const R2Upload({required this.key, required this.uploadId, this.initiated});
  final String key, uploadId;
  final DateTime? initiated;
}

class R2Part {
  const R2Part({required this.number, required this.etag, this.size = 0});
  final int number, size;
  final String etag;
}

class R2Error implements Exception {
  const R2Error(this.message, {this.status = 0, this.code = ''});

  factory R2Error.fromXml(String xml, {required int status}) =>
      R2Error(_tag(xml, 'Message'), status: status, code: _tag(xml, 'Code'));

  final String message, code;
  final int status;
  bool get missingUpload => code == 'NoSuchUpload';
  @override
  String toString() => message;
}

/// Lets a running upload be stopped at once (pause, cancel).
class R2Cancel {
  bool cancelled = false;
  HttpClientRequest? _request;
  void cancel() {
    cancelled = true;
    try {
      _request?.abort();
    } catch (_) {}
  }
}

class _Response {
  _Response(this.status, this.headers, this.body);
  final int status;
  final HttpHeaders headers;
  final Uint8List body;
  String get text => utf8.decode(body, allowMalformed: true);
}

String _unescape(String s) => s
    .replaceAll('&lt;', '<')
    .replaceAll('&gt;', '>')
    .replaceAll('&quot;', '"')
    .replaceAll('&apos;', "'")
    .replaceAll('&#34;', '"')
    .replaceAll('&amp;', '&');

String _escape(String s) => s
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;')
    .replaceAll('"', '&quot;');

Iterable<String> _blocks(String xml, String tag) => RegExp(
  '<$tag>(.*?)</$tag>',
  dotAll: true,
).allMatches(xml).map((m) => m.group(1)!);

String _tag(String xml, String tag) {
  final m = RegExp('<$tag>(.*?)</$tag>', dotAll: true).firstMatch(xml);
  return m == null ? '' : _unescape(m.group(1)!);
}

/// Talks to an R2 bucket over the S3 API. Each request is counted in
/// [R2Usage] as R2 bills it.
class R2Client {
  R2Client(this.config, {Uri? endpoint, HttpClient? http, R2Usage? usage})
    : _endpoint = endpoint ?? Uri.parse('https://${config.host}'),
      _http =
          http ??
          (HttpClient()..connectionTimeout = const Duration(seconds: 20)),
      _usage = usage ?? R2Usage.instance,
      _signer = SigV4(
        accessKey: config.accessKeyId,
        secretKey: config.secretAccessKey,
      );

  final R2Config config;
  final Uri _endpoint;
  final HttpClient _http;
  final R2Usage _usage;
  final SigV4 _signer;

  String get _hostHeader =>
      _endpoint.hasPort &&
          !((_endpoint.scheme == 'https' && _endpoint.port == 443) ||
              (_endpoint.scheme == 'http' && _endpoint.port == 80))
      ? '${_endpoint.host}:${_endpoint.port}'
      : _endpoint.host;

  String _path(String? key) {
    final bucket = '/${SigV4.encode(config.bucket)}';
    return key == null
        ? bucket
        : '$bucket/${SigV4.encode(key, keepSlash: true)}';
  }

  Uri _url(String path, Map<String, String> query) => Uri.parse(
    '${_endpoint.scheme}://$_hostHeader$path'
    '${query.isEmpty ? '' : '?${SigV4.canonicalQuery(query)}'}',
  );

  Future<_Response> _send(
    String method, {
    String? key,
    Map<String, String> query = const {},
    Map<String, String> headers = const {},
    List<int>? body,
    Stream<List<int>>? stream,
    int? length,
    required R2OpClass cls,
    R2Cancel? cancel,
    void Function(int sent)? onSent,
    Duration timeout = const Duration(seconds: 60),
    int? prefixLimit,
  }) async {
    final path = _path(key);
    final signed = _signer.signHeaders(
      method: method,
      path: path,
      query: query,
      headers: {'host': _hostHeader, ...headers},
      payloadHash: stream != null
          ? kUnsignedPayload
          : body == null || body.isEmpty
          ? kEmptySha256
          : sha256.convert(body).toString(),
    );
    _usage.count(cls);
    if (cancel?.cancelled == true) {
      throw const R2Error('Đã dừng', code: 'Cancelled');
    }
    try {
      final req = await _http
          .openUrl(method, _url(path, query))
          .timeout(timeout);
      cancel?._request = req;
      if (cancel?.cancelled == true) {
        unawaited(req.done.then<void>((_) {}, onError: (Object _) {}));
        req.abort();
        throw const R2Error('Đã dừng', code: 'Cancelled');
      }
      for (final e in {...headers, ...signed}.entries) {
        req.headers.set(e.key, e.value);
      }
      req.headers.set(HttpHeaders.userAgentHeader, appUserAgent());
      if (stream != null) {
        req.contentLength = length ?? -1;
        var sent = 0;
        await req.addStream(
          stream.map((chunk) {
            sent += chunk.length;
            onSent?.call(sent);
            return chunk;
          }),
        );
      } else {
        req.contentLength = body?.length ?? 0;
        if (body != null && body.isNotEmpty) req.add(body);
      }
      final res = await req.close().timeout(
        timeout,
        onTimeout: () {
          req.abort();
          throw TimeoutException('R2');
        },
      );
      if (prefixLimit != null && res.statusCode < 300) {
        final range = res.headers.value(HttpHeaders.contentRangeHeader) ?? '';
        final match = RegExp(r'^bytes 0-(\d+)/\d+$').firstMatch(range);
        if (res.statusCode != HttpStatus.partialContent ||
            match == null ||
            int.parse(match[1]!) >= prefixLimit ||
            res.contentLength > prefixLimit) {
          await res.listen(null).cancel();
          throw const R2Error('R2 không trả đúng phần đầu của video');
        }
      }
      final bytes = await res
          .fold<BytesBuilder>(BytesBuilder(copy: false), (b, c) {
            if (prefixLimit != null && b.length + c.length > prefixLimit) {
              throw const R2Error('Phần đầu video vượt quá giới hạn');
            }
            return b..add(c);
          })
          .timeout(timeout);
      final out = _Response(res.statusCode, res.headers, bytes.takeBytes());
      if (out.status >= 300) throw _error(out, method);
      return out;
    } on R2Error {
      rethrow;
    } on TimeoutException {
      throw const R2Error('Cloudflare R2 không trả lời (hết thời gian chờ)');
    } on SocketException {
      throw const R2Error('Không kết nối được Cloudflare R2: kiểm tra mạng');
    } on HttpException catch (e) {
      if (cancel?.cancelled == true) {
        throw const R2Error('Đã dừng', code: 'Cancelled');
      }
      throw R2Error('Mất kết nối với Cloudflare R2: ${e.message}');
    } finally {
      cancel?._request = null;
    }
  }

  R2Error _error(_Response r, String method) {
    final R2Error(:code, :message) = R2Error.fromXml(r.text, status: r.status);
    final write = method == 'PUT' || method == 'POST';
    final friendly = switch (r.status) {
      401 || 403 when code == 'SignatureDoesNotMatch' =>
        'Sai Secret Access Key (chữ ký không khớp)',
      401 || 403 when code == 'InvalidAccessKeyId' => 'Sai Access Key ID',
      401 || 403 when write =>
        'R2 không cho ghi${code.isEmpty ? '' : ' ($code)'}: token chỉ có quyền '
            'đọc. Tạo token mới với quyền "Object Read & Write" cho bucket '
            '"${config.bucket}" rồi nhập lại',
      401 || 403 =>
        'R2 từ chối${code.isEmpty ? '' : ' ($code)'}: token không dùng được '
            'cho bucket "${config.bucket}"',
      404 when code == 'NoSuchBucket' => 'Không có bucket "${config.bucket}"',
      404 when code == 'NoSuchUpload' => 'Lượt tải lên đã hết hạn trên R2',
      404 => 'Không có trên R2',
      _ => 'R2 lỗi ${r.status}${message.isEmpty ? '' : ': $message'}',
    };
    return R2Error(friendly, status: r.status, code: code);
  }

  /// Every object under [prefix] (the whole bucket when empty).
  Future<List<R2Object>> listObjects({String prefix = ''}) async {
    final out = <R2Object>[];
    String? token;
    do {
      final r = await _send(
        'GET',
        query: {
          'list-type': '2',
          'max-keys': '1000',
          if (prefix.isNotEmpty) 'prefix': prefix,
          'continuation-token': ?token,
        },
        cls: R2OpClass.a,
      );
      final xml = r.text;
      for (final c in _blocks(xml, 'Contents')) {
        out.add(
          R2Object(
            key: _tag(c, 'Key'),
            size: int.tryParse(_tag(c, 'Size')) ?? 0,
            etag: _tag(c, 'ETag'),
            modified: DateTime.tryParse(_tag(c, 'LastModified')),
          ),
        );
      }
      token = _tag(xml, 'IsTruncated') == 'true'
          ? _tag(xml, 'NextContinuationToken')
          : null;
      if (token != null && token.isEmpty) token = null;
    } while (token != null);
    return out;
  }

  /// Multipart uploads that were started and never finished.
  Future<List<R2Upload>> listUploads({String prefix = ''}) async {
    final out = <R2Upload>[];
    String? keyMarker, idMarker;
    do {
      final r = await _send(
        'GET',
        query: {
          'uploads': '',
          if (prefix.isNotEmpty) 'prefix': prefix,
          'key-marker': ?keyMarker,
          'upload-id-marker': ?idMarker,
        },
        cls: R2OpClass.a,
      );
      final xml = r.text;
      for (final u in _blocks(xml, 'Upload')) {
        out.add(
          R2Upload(
            key: _tag(u, 'Key'),
            uploadId: _tag(u, 'UploadId'),
            initiated: DateTime.tryParse(_tag(u, 'Initiated')),
          ),
        );
      }
      if (_tag(xml, 'IsTruncated') == 'true') {
        keyMarker = _tag(xml, 'NextKeyMarker');
        idMarker = _tag(xml, 'NextUploadIdMarker');
        if (keyMarker.isEmpty) keyMarker = null;
      } else {
        keyMarker = null;
      }
    } while (keyMarker != null);
    return out;
  }

  Future<List<R2Part>> listParts(String key, String uploadId) async {
    final out = <R2Part>[];
    String? marker;
    do {
      final r = await _send(
        'GET',
        key: key,
        query: {
          'uploadId': uploadId,
          'max-parts': '1000',
          'part-number-marker': ?marker,
        },
        cls: R2OpClass.a,
      );
      final xml = r.text;
      for (final p in _blocks(xml, 'Part')) {
        out.add(
          R2Part(
            number: int.tryParse(_tag(p, 'PartNumber')) ?? 0,
            etag: _tag(p, 'ETag'),
            size: int.tryParse(_tag(p, 'Size')) ?? 0,
          ),
        );
      }
      marker = _tag(xml, 'IsTruncated') == 'true'
          ? _tag(xml, 'NextPartNumberMarker')
          : null;
      if (marker != null && marker.isEmpty) marker = null;
    } while (marker != null);
    return out;
  }

  /// A small object (metadata, thumbnail), or null when it is not there.
  Future<Uint8List?> getBytes(String key) async {
    try {
      return (await _send('GET', key: key, cls: R2OpClass.b)).body;
    } on R2Error catch (e) {
      if (e.status == 404) return null;
      rethrow;
    }
  }

  Future<({Uint8List bytes, String contentType})> readPrefix(String key) async {
    const size = 32768;
    final r = await _send(
      'GET',
      key: key,
      headers: {HttpHeaders.rangeHeader: 'bytes=0-${size - 1}'},
      prefixLimit: size,
      cls: R2OpClass.b,
      timeout: const Duration(seconds: 12),
    );
    return (
      bytes: r.body,
      contentType: r.headers.value(HttpHeaders.contentTypeHeader) ?? '',
    );
  }

  Future<R2Object> head(String key) async {
    final r = await _send('HEAD', key: key, cls: R2OpClass.b);
    return R2Object(
      key: key,
      size:
          int.tryParse(
            r.headers.value(HttpHeaders.contentLengthHeader) ?? '',
          ) ??
          -1,
      etag: r.headers.value(HttpHeaders.etagHeader) ?? '',
    );
  }

  Future<void> replaceFrom(
    String key,
    R2Object staged, {
    required String originalEtag,
  }) async {
    if (staged.etag.isEmpty || originalEtag.isEmpty) {
      throw const R2Error('R2 thiếu ETag để xác nhận video trước khi thay');
    }
    final response = await _send(
      'PUT',
      key: key,
      headers: {
        'x-amz-copy-source': _path(staged.key),
        'x-amz-copy-source-if-match': staged.etag,
        'cf-copy-destination-if-match': originalEtag,
        'x-amz-meta-app': kAppName,
      },
      cls: R2OpClass.a,
      timeout: const Duration(minutes: 5),
    );
    if (_tag(response.text, 'ETag').isEmpty ||
        response.text.contains('<Error>')) {
      throw const R2Error('R2 chưa xác nhận thay video');
    }
  }

  Future<void> putBytes(
    String key,
    List<int> bytes, {
    String contentType = 'application/octet-stream',
    Map<String, String> conditions = const {},
  }) async {
    await _send(
      'PUT',
      key: key,
      body: bytes,
      headers: {
        'content-type': contentType,
        'x-amz-meta-app': kAppName,
        ...conditions,
      },
      cls: R2OpClass.a,
    );
  }

  /// A whole file in one request (small files); read as a stream.
  Future<void> putFile(
    String key,
    File file, {
    String contentType = 'application/octet-stream',
    R2Cancel? cancel,
    void Function(int sent)? onSent,
  }) async {
    final length = await file.length();
    await _send(
      'PUT',
      key: key,
      stream: file.openRead(),
      length: length,
      headers: {'content-type': contentType, 'x-amz-meta-app': kAppName},
      cls: R2OpClass.a,
      cancel: cancel,
      onSent: onSent,
      timeout: const Duration(minutes: 10),
    );
  }

  Future<String> createUpload(
    String key, {
    String contentType = 'application/octet-stream',
  }) async {
    final r = await _send(
      'POST',
      key: key,
      query: {'uploads': ''},
      headers: {'content-type': contentType, 'x-amz-meta-app': kAppName},
      cls: R2OpClass.a,
    );
    final id = _tag(r.text, 'UploadId');
    if (id.isEmpty) throw const R2Error('R2 không mở được lượt tải lên');
    return id;
  }

  /// One part, read from [file] between [start] and [start] + [length].
  Future<String> uploadPart(
    String key,
    String uploadId,
    int number,
    File file,
    int start,
    int length, {
    R2Cancel? cancel,
    void Function(int sent)? onSent,
  }) async {
    final r = await _send(
      'PUT',
      key: key,
      query: {'partNumber': '$number', 'uploadId': uploadId},
      stream: file.openRead(start, start + length),
      length: length,
      cls: R2OpClass.a,
      cancel: cancel,
      onSent: onSent,
      timeout: const Duration(minutes: 5),
    );
    final etag = r.headers.value('etag') ?? '';
    if (etag.isEmpty) throw const R2Error('R2 không xác nhận phần vừa gửi');
    return etag;
  }

  Future<void> completeUpload(
    String key,
    String uploadId,
    List<R2Part> parts,
  ) async {
    final sorted = List.of(parts)..sort((a, b) => a.number.compareTo(b.number));
    final xml = StringBuffer('<CompleteMultipartUpload>');
    for (final p in sorted) {
      xml.write(
        '<Part><PartNumber>${p.number}</PartNumber>'
        '<ETag>${_escape(p.etag)}</ETag></Part>',
      );
    }
    xml.write('</CompleteMultipartUpload>');
    final r = await _send(
      'POST',
      key: key,
      query: {'uploadId': uploadId},
      body: utf8.encode(xml.toString()),
      headers: {'content-type': 'application/xml'},
      cls: R2OpClass.a,
      timeout: const Duration(minutes: 3),
    );
    // S3 may answer 200 with an error inside.
    if (r.text.contains('<Error>')) {
      throw R2Error(
        'R2 không ghép được các phần: ${_tag(r.text, 'Message')}',
        code: _tag(r.text, 'Code'),
      );
    }
  }

  /// Checks the key may write and delete, not only read: a tiny object
  /// is written at the bucket root and removed at once.
  Future<void> checkWrite() async {
    const key = '.vsub-check';
    await putBytes(key, utf8.encode('ok'), contentType: 'text/plain');
    await delete(key);
  }

  Future<void> abortUpload(String key, String uploadId) async {
    try {
      await _send(
        'DELETE',
        key: key,
        query: {'uploadId': uploadId},
        cls: R2OpClass.free,
      );
    } on R2Error catch (e) {
      if (e.status != 404) rethrow;
    }
  }

  Future<void> delete(String key) async {
    try {
      await _send('DELETE', key: key, cls: R2OpClass.free);
    } on R2Error catch (e) {
      if (e.status != 404) rethrow;
    }
  }

  /// Signed URL and headers for [key] using the same SigV4 header signing
  /// as [readPrefix] and [getBytes].
  ({Uri url, Map<String, String> headers}) signObjectRequest(
    String key, {
    String method = 'GET',
    String? range,
  }) {
    final path = _path(key);
    final extra = <String, String>{
      'host': _hostHeader,
      HttpHeaders.rangeHeader: ?range,
    };
    final signed = _signer.signHeaders(
      method: method,
      path: path,
      headers: extra,
      payloadHash: kEmptySha256,
    );
    return (url: _url(path, const {}), headers: {...extra, ...signed});
  }

  /// A link the player (or a download) can read with Range requests until
  /// it expires. Signing costs nothing; each read is a Class B request.
  Uri presignGet(
    String key, {
    Duration expires = const Duration(hours: 1),
    bool head = false,
  }) {
    final path = _path(key);
    final q = _signer.presignQuery(
      method: head ? 'HEAD' : 'GET',
      host: _hostHeader,
      path: path,
      expires: expires,
    );
    return Uri.parse('${_endpoint.scheme}://$_hostHeader$path?$q');
  }

  void close() => _http.close(force: true);
}
