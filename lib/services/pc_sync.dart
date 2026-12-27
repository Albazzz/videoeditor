import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:http/http.dart' as http;

import '../models/cue.dart';
import 'app_identity.dart';
import 'openrouter_translator.dart';
import 'subtitle_store.dart';
import 'transfer/pc_media.dart';

/// Phone and computer talk over the home Wi-Fi: the phone sends films to
/// make subtitles for, the computer (faster, plugged in) does the long
/// part and sends the subtitles back.
///
/// The computer listens on [kSyncPort]. Everything travels sealed with
/// AES-GCM under a key made from the pairing code the computer shows, so
/// nobody else on the network can read the jobs (they carry the sites'
/// cookies) or use the computer's AI key.
const kSyncPort = 8765;

/// Letters that cannot be mistaken for one another when typed.
const _codeLetters = 'ABCDEFGHJKMNPQRSTUVWXYZ23456789';

/// A new pairing code: 12 letters (about 59 bits) shown as XXXX-XXXX-XXXX.
String newPairingCode([Random? random]) {
  final r = random ?? Random.secure();
  final raw = List.generate(
    12,
    (_) => _codeLetters[r.nextInt(_codeLetters.length)],
  ).join();
  return '${raw.substring(0, 4)}-${raw.substring(4, 8)}-${raw.substring(8)}';
}

/// The code as typed ("k7q2 m9xd-4pwa") in its one written form.
String normalizeCode(String code) {
  final letters = code.toUpperCase().replaceAll(RegExp('[^A-Z0-9]'), '');
  if (letters.length != 12) return letters;
  return '${letters.substring(0, 4)}-${letters.substring(4, 8)}-'
      '${letters.substring(8)}';
}

/// Seals and opens messages with the key made from a pairing code.
class SyncCipher {
  SyncCipher._(this._key);
  final SecretKey _key;
  static final _aes = AesGcm.with256bits();
  static final _cache = <String, Future<SyncCipher>>{};

  /// Making the key is deliberately slow (so a captured message cannot be
  /// tried against every code); it is done once per code.
  static Future<SyncCipher> forCode(String code) =>
      _cache[normalizeCode(code)] ??= () async {
        final key =
            await Pbkdf2(
              macAlgorithm: Hmac.sha256(),
              iterations: 60000,
              bits: 256,
            ).deriveKeyFromPassword(
              password: normalizeCode(code),
              nonce: utf8.encode('vsub-pc-sync-v1'),
            );
        return SyncCipher._(key);
      }();

  List<int>? _mediaKey;

  /// A separate key for video links (derived, so the AES key itself never
  /// signs anything that travels in clear).
  Future<List<int>> mediaKey() async => _mediaKey ??= crypto.Hmac(
    crypto.sha256,
    await _key.extractBytes(),
  ).convert(utf8.encode('vsub-media-v1')).bytes;

  Future<Uint8List> seal(Map<String, Object?> message) async {
    final box = await _aes.encrypt(
      utf8.encode(jsonEncode({...message, 'sentAt': _now()})),
      secretKey: _key,
    );
    return Uint8List.fromList(box.concatenation());
  }

  /// The message, or null when it was not sealed with this code (or was
  /// tampered with).
  Future<Map<String, Object?>?> open(List<int> bytes) async {
    try {
      final box = SecretBox.fromConcatenation(
        bytes,
        nonceLength: _aes.nonceLength,
        macLength: _aes.macAlgorithm.macLength,
      );
      final clear = await _aes.decrypt(box, secretKey: _key);
      final data = jsonDecode(utf8.decode(clear));
      return data is Map<String, Object?> ? data : null;
    } catch (_) {
      return null;
    }
  }

  static int _now() => DateTime.now().millisecondsSinceEpoch;
}

/// One film for the computer: where to fetch it and what is already done.
class PcJob {
  const PcJob({
    required this.id,
    required this.page,
    required this.source,
    this.title = '',
    this.pageTitle = '',
    this.pageDescription = '',
    this.filmContext = '',
    this.headers = const {},
    this.duration = 0,
    this.language = 'auto',
    this.covered = const [],
    this.mode = 'make',
    this.cues = const [],
    this.tags = const [],
    this.userTitled = false,
    this.resummarize = false,
    this.replaceTags = false,
    this.folder = '',
    this.thumbnailBase64 = '',
  });

  /// The subtitle store's id on the phone; results come back under it.
  final String id;
  final String page, source, title, pageTitle, language, filmContext, mode;
  final String pageDescription;

  /// What the phone's browser sent for this video (user agent, referer,
  /// cookies): signed links often only answer with them.
  final Map<String, String> headers;
  final double duration;

  /// Stretches the phone already has: the computer does the rest.
  final List<(double, double)> covered;

  /// Optional cues/metadata sent from phone so the computer can re-translate
  /// or regenerate title/tags without downloading audio again.
  final List<Cue> cues;
  final List<String> tags;
  final bool userTitled, resummarize, replaceTags;
  final String folder, thumbnailBase64;

  PcJob copyWith({
    String? source,
    String? title,
    String? filmContext,
    Map<String, String>? headers,
    double? duration,
    List<(double, double)>? covered,
    String? mode,
    List<Cue>? cues,
    List<String>? tags,
    bool? resummarize,
    bool? replaceTags,
  }) => PcJob(
    id: id,
    page: page,
    source: source ?? this.source,
    title: title ?? this.title,
    pageTitle: pageTitle,
    pageDescription: pageDescription,
    filmContext: filmContext ?? this.filmContext,
    headers: headers ?? this.headers,
    duration: duration ?? this.duration,
    language: language,
    covered: covered ?? this.covered,
    mode: mode ?? this.mode,
    cues: cues ?? this.cues,
    tags: tags ?? this.tags,
    userTitled: userTitled,
    resummarize: resummarize ?? this.resummarize,
    replaceTags: replaceTags ?? this.replaceTags,
    folder: folder,
    thumbnailBase64: thumbnailBase64,
  );

  Map<String, Object?> toJson() => {
    'id': id,
    'page': page,
    'source': source,
    'title': title,
    'pageTitle': pageTitle,
    if (pageDescription.isNotEmpty) 'pageDescription': pageDescription,
    if (filmContext.isNotEmpty) 'filmContext': filmContext,
    'headers': headers,
    'duration': duration,
    'language': language,
    'covered': [
      for (final r in covered) [r.$1, r.$2],
    ],
    if (mode != 'make') 'mode': mode,
    if (tags.isNotEmpty) 'tags': tags,
    if (userTitled) 'userTitled': true,
    if (resummarize) 'resummarize': true,
    if (replaceTags) 'replaceTags': true,
    if (folder.isNotEmpty) 'folder': folder,
    if (thumbnailBase64.isNotEmpty) 'thumbnail': thumbnailBase64,
    if (cues.isNotEmpty)
      'cues': [
        for (final c in cues)
          [
            (c.start * 1000).round() / 1000,
            (c.end * 1000).round() / 1000,
            c.text,
            if (c.source != c.text || c.trace.isNotEmpty) c.source,
            if (c.trace.isNotEmpty) c.trace,
          ],
      ],
  };

  static PcJob fromJson(Map<String, Object?> j) {
    double d(Object? v) => (v as num).toDouble();
    return PcJob(
      id: '${j['id']}',
      page: '${j['page'] ?? ''}',
      source: '${j['source'] ?? ''}',
      title: '${j['title'] ?? ''}',
      filmContext: j['filmContext'] as String? ?? '',
      pageTitle: '${j['pageTitle'] ?? ''}',
      pageDescription: '${j['pageDescription'] ?? ''}',
      headers: {
        for (final e in ((j['headers'] as Map?) ?? const {}).entries)
          '${e.key}': '${e.value}',
      },
      duration: (j['duration'] as num?)?.toDouble() ?? 0,
      language: '${j['language'] ?? 'auto'}',
      covered: [
        for (final r in (j['covered'] as List? ?? const []))
          (d((r as List)[0]), d(r[1])),
      ],
      mode: '${j['mode'] ?? 'make'}',
      tags: normalizeFilmTags([
        for (final t in (j['tags'] as List? ?? const [])) '$t',
      ]),
      userTitled: j['userTitled'] == true,
      resummarize: j['resummarize'] == true,
      replaceTags: j['replaceTags'] == true,
      folder: '${j['folder'] ?? ''}',
      thumbnailBase64: '${j['thumbnail'] ?? ''}',
      cues: [
        for (final c in (j['cues'] as List? ?? const []))
          Cue(
            start: d((c as List)[0]),
            end: d(c[1]),
            text: c[2] as String,
            trace: c.length > 4 && c[4] is Map
                ? Map<String, String>.from(c[4])
                : const {},
            source: c.length > 3 ? c[3] as String : c[2] as String,
          ),
      ],
    );
  }
}

enum PcJobState { queued, working, done, failed }

/// How a job is going on the computer.
class PcJobStatus {
  const PcJobStatus({
    required this.id,
    required this.state,
    this.title = '',
    this.progress,
    this.lines = 0,
    this.detail = '',
  });
  final String id, title, detail;
  final PcJobState state;

  /// Share of the film heard, 0..1, when its length is known.
  final double? progress;
  final int lines;

  bool get hasResult => state == PcJobState.done || lines > 0;

  Map<String, Object?> toJson() => {
    'id': id,
    'state': state.name,
    'title': title,
    'progress': progress,
    'lines': lines,
    'detail': detail,
  };

  static PcJobStatus fromJson(Map<String, Object?> j) => PcJobStatus(
    id: '${j['id']}',
    state: PcJobState.values.firstWhere(
      (s) => s.name == j['state'],
      orElse: () => PcJobState.queued,
    ),
    title: '${j['title'] ?? ''}',
    progress: (j['progress'] as num?)?.toDouble(),
    lines: (j['lines'] as num?)?.toInt() ?? 0,
    detail: '${j['detail'] ?? ''}',
  );
}

class PcSyncError implements Exception {
  const PcSyncError(this.message);
  final String message;
  @override
  String toString() => message;
}

/// A video currently running or waiting in the phone's queue, offered to the
/// paired computer so the user can take it over on the computer right away.
class PcPhoneQueueItem {
  const PcPhoneQueueItem({
    required this.job,
    this.stage = '',
    this.active = false,
    this.progress,
    this.lines = 0,
  });

  final PcJob job;
  final String stage;
  final bool active;
  final double? progress;
  final int lines;

  Map<String, Object?> toJson() => {
    'job': job.toJson(),
    if (stage.isNotEmpty) 'stage': stage,
    if (active) 'active': true,
    if (progress != null) 'progress': progress,
    if (lines > 0) 'lines': lines,
  };

  static PcPhoneQueueItem fromJson(Map<String, Object?> j) => PcPhoneQueueItem(
    job: PcJob.fromJson(j['job'] as Map<String, Object?>),
    stage: '${j['stage'] ?? ''}',
    active: j['active'] == true,
    progress: (j['progress'] as num?)?.toDouble(),
    lines: (j['lines'] as num?)?.toInt() ?? 0,
  );
}

/// Optional handler implemented by the computer queue to receive the phone's
/// pending queue and claim items to run on the computer instead.
abstract class PcPhoneQueueHandler {
  Future<List<String>> syncPhoneQueue(List<PcPhoneQueueItem> items);
}

/// Optional handler implemented by the computer queue to accept a fresh
/// video stream URL/headers for an existing job (even while running or failed).
abstract class PcRelinkHandler {
  Future<bool> relink(
    String id, {
    required String source,
    Map<String, String> headers = const {},
    double duration = 0,
  });
}

/// What the computer does with each request; the server only carries them.
abstract class PcSyncHandler {
  String get name;
  Future<int> addJobs(List<PcJob> jobs);
  Future<List<PcJobStatus>> status(List<String> ids);
  Future<SavedSubs?> result(String id);
  Future<void> forget(List<String> ids);
}

/// The computer's side: answers sealed requests from paired phones.
class PcSyncServer {
  PcSyncServer._(this._server, this._cipher, this._handler, this._media);
  final HttpServer _server;
  final SyncCipher _cipher;
  final PcSyncHandler _handler;

  /// Videos for the phone (shared folders, offers, files it sends).
  final PcMediaHandler? _media;

  int get port => _server.port;

  static Future<PcSyncServer> start(
    String code,
    PcSyncHandler handler, {
    int port = kSyncPort,
    InternetAddress? address,
    PcMediaHandler? media,
  }) async {
    final cipher = await SyncCipher.forCode(code);
    final server = await HttpServer.bind(
      address ?? InternetAddress.anyIPv4,
      port,
    );
    final sync = PcSyncServer._(server, cipher, handler, media);
    server.listen(sync._handle);
    return sync;
  }

  Future<void> _handle(HttpRequest req) async {
    try {
      if (req.method != 'POST' && req.uri.path.startsWith('/media/')) {
        await _plainMedia(req);
        return;
      }
      if (req.method != 'POST') {
        req.response.statusCode = HttpStatus.methodNotAllowed;
        await req.response.close();
        return;
      }
      final body = await req.fold<List<int>>([], (a, b) => a..addAll(b));
      final message = await _cipher.open(body);
      if (message == null) {
        // Wrong code: say nothing more.
        req.response.statusCode = HttpStatus.unauthorized;
        await req.response.close();
        return;
      }
      final answer = await _answer(req.uri.path, message);
      final sealed = await _cipher.seal(answer);
      req.response.headers.contentType = ContentType.binary;
      req.response.add(sealed);
      await req.response.close();
    } catch (e) {
      try {
        req.response.statusCode = HttpStatus.internalServerError;
        req.response.add(await _cipher.seal({'error': '$e'}));
        await req.response.close();
      } catch (_) {}
    }
  }

  /// Video bytes go in clear (the player cannot open sealed messages),
  /// each link signed for one file and a limited time.
  Future<void> _plainMedia(HttpRequest req) async {
    final res = req.response;
    Future<void> refuse(int status) async {
      res.statusCode = status;
      res.contentLength = 0;
      await res.close();
    }

    final media = _media;
    if (media == null) return refuse(HttpStatus.notFound);
    final q = req.uri.queryParameters;
    final expires = int.tryParse(q['e'] ?? '') ?? 0;
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final segments = req.uri.pathSegments;
    final String what;
    if (segments.length == 3 &&
        segments[1] == 'file' &&
        (req.method == 'GET' || req.method == 'HEAD')) {
      what = segments[2];
    } else if (segments.length == 2 &&
        segments[1] == 'upload' &&
        req.method == 'PUT') {
      what = 'upload:${q['n'] ?? ''}';
    } else {
      return refuse(HttpStatus.notFound);
    }
    final key = await _cipher.mediaKey();
    if (expires < now ||
        !sameToken(q['t'] ?? '', mediaToken(key, what, expires))) {
      return refuse(HttpStatus.unauthorized);
    }
    if (what.startsWith('upload:')) {
      final info = await media.receive(req, q['n'] ?? '');
      res.headers.contentType = ContentType.json;
      res.write(jsonEncode(info));
      await res.close();
      return;
    }
    final file = await media.fileFor(what);
    if (file == null) return refuse(HttpStatus.notFound);
    await serveFile(
      req,
      file,
      onServed: (end, total) => media.served(what, end, total),
    );
  }

  Future<Map<String, Object?>> _answer(
    String path,
    Map<String, Object?> m,
  ) async {
    if (path.startsWith('/media/')) {
      final media = _media;
      if (media == null) {
        return {'error': 'App máy tính chưa bật chia sẻ video'};
      }
      switch (path) {
        case '/media/list':
          return {
            'files': [for (final f in await media.list()) f.toJson()],
          };
        case '/media/offers':
          return {
            'offers': [for (final o in await media.offers()) o.toWire()],
          };
        case '/media/answer':
          await media.answer('${m['id']}', '${m['answer']}');
          return {'ok': true};
        case '/media/received':
          await media.confirmReceived('${m['id']}', m['ok'] == true);
          return {'ok': true};
      }
    }
    List<String> ids() => [
      for (final id in (m['ids'] as List? ?? const [])) '$id',
    ];
    switch (path) {
      case '/hello':
        return {'name': _handler.name, 'app': kAppName, 'version': 1};
      case '/jobs':
        final jobs = [
          for (final j in (m['jobs'] as List? ?? const []))
            PcJob.fromJson(j as Map<String, Object?>),
        ];
        return {'accepted': await _handler.addJobs(jobs)};
      case '/status':
        return {
          'jobs': [for (final s in await _handler.status(ids())) s.toJson()],
        };
      case '/result':
        final subs = await _handler.result('${m['id']}');
        return {'subs': subs?.toJson()};
      case '/forget':
        await _handler.forget(ids());
        return {'ok': true};
      case '/phone/queue':
        final Object h = _handler;
        if (h is! PcPhoneQueueHandler) return {'claimed': const <String>[]};
        final items = [
          for (final item in (m['items'] as List? ?? const []))
            PcPhoneQueueItem.fromJson(item as Map<String, Object?>),
        ];
        return {'claimed': await h.syncPhoneQueue(items)};
      case '/relink':
        final Object h = _handler;
        if (h is! PcRelinkHandler) return {'ok': false};
        final headers = <String, String>{
          for (final e in ((m['headers'] as Map?) ?? const {}).entries)
            '${e.key}': '${e.value}',
        };
        final ok = await h.relink(
          '${m['id'] ?? ''}',
          source: '${m['source'] ?? ''}',
          headers: headers,
          duration: (m['duration'] as num?)?.toDouble() ?? 0,
        );
        return {'ok': ok};
    }
    return {'error': 'Không hiểu yêu cầu $path'};
  }

  Future<void> close() => _server.close(force: true);
}

/// The phone's side: talks to the computer at [address] ("192.168.1.5" or
/// "192.168.1.5:8765").
class PcSyncClient {
  PcSyncClient(this.address, this.code, {http.Client? client})
    : _client = client ?? http.Client();
  final String address, code;
  final http.Client _client;

  late final Uri _base = _parseAddress();

  Uri _parseAddress() {
    final input = address.trim();
    final uri = Uri.tryParse(input.contains('://') ? input : 'http://$input');
    if (uri == null ||
        uri.scheme != 'http' ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        (uri.path.isNotEmpty && uri.path != '/') ||
        uri.hasQuery ||
        uri.hasFragment ||
        (uri.hasPort && (uri.port <= 0 || uri.port > 65535))) {
      throw const PcSyncError(
        'Nhập địa chỉ máy tính hiển thị trong Video Sub.',
      );
    }
    return Uri(
      scheme: 'http',
      host: uri.host,
      port: uri.hasPort ? uri.port : kSyncPort,
    );
  }

  Uri _uri(String path) => _base.replace(path: path);

  Future<Map<String, Object?>> _call(
    String path,
    Map<String, Object?> body, {
    Duration timeout = const Duration(seconds: 20),
  }) async {
    final uri = _uri(path);
    final cipher = await SyncCipher.forCode(code);
    final http.Response res;
    try {
      res = await _client
          .post(
            uri,
            headers: {'Content-Type': 'application/octet-stream'},
            body: await cipher.seal(body),
          )
          .timeout(timeout);
    } on TimeoutException {
      throw const PcSyncError(
        'Máy tính không trả lời. App máy tính có đang mở và cùng Wi-Fi không?',
      );
    } on SocketException {
      throw const PcSyncError(
        'Không kết nối được máy tính. Kiểm tra địa chỉ và cùng mạng Wi-Fi.',
      );
    } on http.ClientException {
      throw const PcSyncError(
        'Không kết nối được máy tính. Kiểm tra địa chỉ và cùng mạng Wi-Fi.',
      );
    }
    if (res.statusCode == HttpStatus.unauthorized) {
      throw const PcSyncError('Sai mã ghép đôi: xem lại mã trên máy tính.');
    }
    final answer = await cipher.open(res.bodyBytes);
    if (answer == null) throw const PcSyncError('Máy tính trả lời lạ');
    if (answer['error'] != null) throw PcSyncError('${answer['error']}');
    return answer;
  }

  /// The computer's name, to show that pairing works.
  Future<String> hello() async =>
      '${(await _call('/hello', {}, timeout: const Duration(seconds: 8)))['name']}';

  Future<int> send(List<PcJob> jobs) async =>
      ((await _call('/jobs', {
                'jobs': [for (final j in jobs) j.toJson()],
              }, timeout: const Duration(seconds: 40)))['accepted']
              as num?)
          ?.toInt() ??
      0;

  Future<List<PcJobStatus>> status(List<String> ids) async => [
    for (final j
        in ((await _call('/status', {'ids': ids}))['jobs'] as List? ??
            const []))
      PcJobStatus.fromJson(j as Map<String, Object?>),
  ];

  Future<SavedSubs?> result(String id) async {
    final subs = (await _call('/result', {
      'id': id,
    }, timeout: const Duration(seconds: 60)))['subs'];
    return subs is Map<String, Object?> ? SavedSubs.fromJson(subs) : null;
  }

  Future<void> forget(List<String> ids) => _call('/forget', {'ids': ids});

  Future<List<String>> syncPhoneQueue(List<PcPhoneQueueItem> items) async {
    final res = await _call('/phone/queue', {
      'items': [for (final i in items) i.toJson()],
    });
    return [for (final id in (res['claimed'] as List? ?? const [])) '$id'];
  }

  Future<bool> relink(
    String id, {
    required String source,
    Map<String, String> headers = const {},
    double duration = 0,
  }) async {
    final res = await _call('/relink', {
      'id': id,
      'source': source,
      'headers': headers,
      if (duration > 0) 'duration': duration,
    });
    return res['ok'] == true;
  }

  /// Videos in the computer's shared folders.
  Future<List<PcMediaFile>> mediaList() async => [
    for (final f
        in ((await _call(
                  '/media/list',
                  {},
                  timeout: const Duration(seconds: 40),
                ))['files']
                as List? ??
            const []))
      PcMediaFile.fromJson((f as Map).cast<String, Object?>()),
  ];

  /// Videos the computer is asking the phone to take.
  Future<List<PcOffer>> offers() async => [
    for (final o
        in ((await _call('/media/offers', {}))['offers'] as List? ?? const []))
      PcOffer.fromJson({
        ...(o as Map).cast<String, Object?>(),
        'state': 'ready',
      }),
  ];

  /// 'accept', 'decline' or 'done'.
  Future<void> answerOffer(String id, String answer) =>
      _call('/media/answer', {'id': id, 'answer': answer});

  Future<void> confirmReceived(String id, bool ok) =>
      _call('/media/received', {'id': id, 'ok': ok});

  Future<String> _signed(String what, Duration valid) async {
    final key = await (await SyncCipher.forCode(code)).mediaKey();
    final e = DateTime.now().add(valid).millisecondsSinceEpoch ~/ 1000;
    return 'e=$e&t=${mediaToken(key, what, e)}';
  }

  /// A link the player or a download reads with Range requests.
  Future<Uri> fileUri(
    String id, {
    Duration valid = const Duration(hours: 12),
  }) async => Uri.parse(
    '$_base/media/file/${Uri.encodeComponent(id)}?${await _signed(id, valid)}',
  );

  /// Sends a file to the computer (streamed, never whole in memory) and
  /// checks the computer got exactly the same bytes.
  Future<void> upload(
    File file,
    String name, {
    void Function(int sent, int total)? onSent,
    bool Function()? cancelled,
  }) async {
    final total = await file.length();
    final query = await _signed('upload:$name', const Duration(hours: 6));
    final uri = Uri.parse(
      '$_base/media/upload?n=${Uri.encodeQueryComponent(name)}&$query',
    );
    final io = HttpClient()..connectionTimeout = const Duration(seconds: 15);
    final digest = _DigestSink();
    final hasher = crypto.sha256.startChunkedConversion(digest);
    try {
      final req = await io.putUrl(uri);
      req.contentLength = total;
      var sent = 0;
      await req.addStream(
        file.openRead().map((chunk) {
          if (cancelled?.call() == true) {
            req.abort();
            throw const PcSyncError('Đã huỷ');
          }
          hasher.add(chunk);
          sent += chunk.length;
          onSent?.call(sent, total);
          return chunk;
        }),
      );
      final res = await req.close().timeout(const Duration(minutes: 2));
      final body = await res.transform(utf8.decoder).join();
      if (res.statusCode == HttpStatus.unauthorized) {
        throw const PcSyncError('Sai mã ghép đôi: xem lại mã trên máy tính.');
      }
      if (res.statusCode != 200) {
        throw PcSyncError(
          'Máy tính không nhận được file (lỗi ${res.statusCode})',
        );
      }
      hasher.close();
      final info = jsonDecode(body) as Map<String, Object?>;
      final ok =
          info['sha256'] == digest.value?.toString() && info['size'] == total;
      await confirmReceived('${info['id']}', ok);
      if (!ok) {
        throw const PcSyncError(
          'File đến máy tính bị lỗi (mã kiểm tra không khớp). Thử lại.',
        );
      }
    } on SocketException {
      throw const PcSyncError(
        'Không kết nối được máy tính. Kiểm tra địa chỉ và cùng mạng Wi-Fi.',
      );
    } on HttpException {
      if (cancelled?.call() == true) throw const PcSyncError('Đã huỷ');
      throw const PcSyncError('Mất kết nối với máy tính giữa chừng');
    } finally {
      io.close(force: true);
    }
  }

  void close() => _client.close();
}

class _DigestSink implements Sink<crypto.Digest> {
  crypto.Digest? value;
  @override
  void add(crypto.Digest data) => value = data;
  @override
  void close() {}
}

/// The computer's subtitles merged into what the phone has: the phone's
/// lines (including ones the user corrected) stay; the computer's fill
/// the stretches the phone did not have, unless [theirs.replaceCues] is set
/// (e.g. from a redo/retranslate run on the computer).
SavedSubs mergeFromPc(SavedSubs? mine, SavedSubs theirs) {
  if (mine == null) return theirs;
  final List<Cue> cues;
  final List<(double, double)> merged;
  if (theirs.replaceCues) {
    cues = List<Cue>.of(theirs.cues)..sort((a, b) => a.start.compareTo(b.start));
    merged = List<(double, double)>.of(theirs.covered);
  } else {
    cues = List<Cue>.of(mine.cues);
    for (final c in theirs.cues) {
      final clash = cues.any((m) {
        final overlap =
            (c.end < m.end ? c.end : m.end) -
            (c.start > m.start ? c.start : m.start);
        return overlap > 0.5 * (c.end - c.start);
      });
      if (!clash) cues.add(c);
    }
    cues.sort((a, b) => a.start.compareTo(b.start));
    final covered = <(double, double)>[...mine.covered, ...theirs.covered]
      ..sort((a, b) => a.$1.compareTo(b.$1));
    merged = <(double, double)>[];
    for (final r in covered) {
      if (merged.isNotEmpty && r.$1 <= merged.last.$2 + 0.5) {
        final last = merged.removeLast();
        merged.add((last.$1, r.$2 > last.$2 ? r.$2 : last.$2));
      } else {
        merged.add(r);
      }
    }
  }
  final language = mine.language.isNotEmpty && mine.language != 'auto'
      ? mine.language
      : theirs.language;
  final nextTitle = mine.userTitled
      ? mine.title
      : (theirs.aiTitled && theirs.title.isNotEmpty)
      ? theirs.title
      : (mine.title.isNotEmpty ? mine.title : theirs.title);
  final nextTags = theirs.replaceTags && theirs.tags.isNotEmpty
      ? normalizeFilmTags(theirs.tags)
      : mergeFilmTags(mine.tags, theirs.tags);
  return SavedSubs(
    id: mine.id,
    filmContext: theirs.filmContext.isNotEmpty
        ? theirs.filmContext
        : mine.filmContext,
    title: nextTitle,
    page: mine.page.isNotEmpty ? mine.page : theirs.page,
    source: mine.source.isNotEmpty ? mine.source : theirs.source,
    language: language,
    updated: DateTime.now(),
    cues: cues,
    covered: merged,
    duration: mine.duration > 0 ? mine.duration : theirs.duration,
    complete: theirs.replaceCues ? theirs.complete : (mine.complete || theirs.complete),
    imported: mine.imported,
    pageTitle: mine.pageTitle.isNotEmpty ? mine.pageTitle : theirs.pageTitle,
    pageDescription: mine.pageDescription.isNotEmpty
        ? mine.pageDescription
        : theirs.pageDescription,
    tags: nextTags,
    excludedTagKeys: {...mine.excludedTagKeys, ...theirs.excludedTagKeys},
    userTitled: mine.userTitled,
    aiTitled: mine.userTitled ? false : (theirs.aiTitled || mine.aiTitled),
    speed: mine.speed,
    rating: mine.rating > 0 ? mine.rating : theirs.rating,
  );
}

// ---- the same work by file (when Wi-Fi is not handy) ----
//
// The phone saves the films as a JSON file (Tệp, Drive, Zalo, USB…); the
// computer app opens it, makes them, and saves the subtitles as another
// JSON file for the phone to open. The jobs file carries the sites'
// cookies, as the Wi-Fi way does: it is for your own devices only.

const kJobsFileFormat = 'vsub-jobs';
const kResultsFileFormat = 'vsub-results';

Future<String> sealJobsFile(List<PcJob> jobs, String code) async {
  final cipher = await SyncCipher.forCode(code);
  final bytes = await cipher.seal({
    'jobs': [for (final j in jobs) j.toJson()],
  });
  return jsonEncode({
    'format': kJobsFileFormat,
    'version': 2,
    'encrypted': base64Encode(bytes),
  });
}

Future<List<PcJob>> openJobsFile(String text, String code) async {
  final data = _readFile(text, kJobsFileFormat, 'file việc');
  if (data['version'] != 2) return decodeJobsFile(text);
  final cipher = await SyncCipher.forCode(code);
  final clear = await cipher.open(base64Decode(data['encrypted'] as String));
  if (clear == null) {
    throw const PcSyncError('Mã ghép đôi không khớp với file việc');
  }
  return [for (final j in clear['jobs'] as List) PcJob.fromJson(j)];
}

/// The unencrypted form older versions wrote; still read, no longer written.
@visibleForTesting
String encodeJobsFile(List<PcJob> jobs) =>
    const JsonEncoder.withIndent(' ').convert({
      'format': kJobsFileFormat,
      'version': 1,
      'created': DateTime.now().toIso8601String(),
      'jobs': [for (final j in jobs) j.toJson()],
    });

String encodeResultsFile(List<SavedSubs> subs) =>
    const JsonEncoder.withIndent(' ').convert({
      'format': kResultsFileFormat,
      'version': 1,
      'created': DateTime.now().toIso8601String(),
      'subs': [for (final s in subs) s.toJson()],
    });

Map<String, Object?> _readFile(String text, String format, String what) {
  Object? data;
  try {
    data = jsonDecode(text);
  } catch (_) {
    throw PcSyncError('File không phải JSON của Video Sub ($what)');
  }
  if (data is! Map<String, Object?> || data['format'] != format) {
    final other = data is Map ? data['format'] : null;
    throw PcSyncError(
      other == kJobsFileFormat
          ? 'Đây là file việc gửi cho máy tính, không phải file phụ đề'
          : other == kResultsFileFormat
          ? 'Đây là file phụ đề trả về, không phải file việc'
          : 'File không phải $what của Video Sub',
    );
  }
  return data;
}

List<PcJob> decodeJobsFile(String text) => [
  for (final j
      in (_readFile(text, kJobsFileFormat, 'file việc')['jobs'] as List? ??
          const []))
    PcJob.fromJson(j as Map<String, Object?>),
];

List<SavedSubs> decodeResultsFile(String text) => [
  for (final j
      in (_readFile(text, kResultsFileFormat, 'file phụ đề')['subs'] as List? ??
          const []))
    SavedSubs.fromJson(j as Map<String, Object?>),
];

/// A file name with the date: vsub-viec-20261210-1530.json.
String datedFileName(String kind) {
  final n = DateTime.now();
  String two(int v) => v.toString().padLeft(2, '0');
  return 'vsub-$kind-${n.year}${two(n.month)}${two(n.day)}-'
      '${two(n.hour)}${two(n.minute)}.json';
}
