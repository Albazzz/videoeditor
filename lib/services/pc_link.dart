import 'audio_source.dart';
import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'active_work.dart';
import 'app_log.dart';
import 'cloud/cloud_library.dart';
import 'pc_sync.dart';
import 'subtitle_store.dart';
import 'web_video.dart';

/// A film handed to the computer, as the phone keeps track of it.
class PcSent {
  const PcSent({required this.id, required this.title, required this.sentAt});
  final String id, title;
  final DateTime sentAt;

  Map<String, Object?> toJson() => {
    'id': id,
    'title': title,
    'sentAt': sentAt.millisecondsSinceEpoch,
  };

  static PcSent fromJson(Map<String, Object?> j) => PcSent(
    id: '${j['id']}',
    title: '${j['title'] ?? ''}',
    sentAt: DateTime.fromMillisecondsSinceEpoch(
      (j['sentAt'] as num?)?.toInt() ?? 0,
    ),
  );
}

/// The phone's link to the computer making subtitles: where it is, what
/// was sent, how it is going, and bringing the results home.
class PcLink {
  PcLink._();
  static final instance = PcLink._();

  static const _secure = FlutterSecureStorage();
  String address = '';
  String _code = '';
  bool get paired => address.isNotEmpty && _code.isNotEmpty;

  /// Films on the computer, by subtitle id.
  final sent = ValueNotifier<Map<String, PcSent>>(const {});

  /// What the computer said last, by subtitle id.
  final status = ValueNotifier<Map<String, PcJobStatus>>(const {});

  /// What went wrong last time it was asked ('' when all is well).
  final problem = ValueNotifier<String>('');
  bool _loaded = false;
  Timer? _poll;

  Future<void> load() async {
    if (_loaded) return;
    _loaded = true;
    final prefs = await SharedPreferences.getInstance();
    _needsPhone.addAll(prefs.getStringList('pcNeedsPhone') ?? []);
    address = prefs.getString('pcAddress') ?? '';
    try {
      _code = await _secure.read(key: 'pcCode') ?? '';
    } catch (_) {}
    try {
      final raw = jsonDecode(prefs.getString('pcSent') ?? '[]') as List;
      sent.value = {
        for (final j in raw)
          if (j is Map<String, Object?>) '${j['id']}': PcSent.fromJson(j),
      };
    } catch (_) {}
  }

  PcSyncClient _client() => PcSyncClient(address, _code);

  /// A client for the media requests; the caller closes it.
  PcSyncClient client() {
    if (!paired) {
      throw const PcSyncError('Chưa ghép đôi với máy tính (Cài đặt)');
    }
    return _client();
  }

  /// A signed link to one of the computer's videos.
  Future<Uri> fileUri(String id) async {
    await load();
    final c = client();
    try {
      return await c.fileUri(id);
    } finally {
      c.close();
    }
  }

  /// Checks the computer answers with this code, then keeps both.
  Future<String> pair(String newAddress, String code) async {
    final client = PcSyncClient(newAddress, normalizeCode(code));
    try {
      final name = await client.hello();
      address = newAddress.trim();
      _code = normalizeCode(code);
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('pcAddress', address);
      await _secure.write(key: 'pcCode', value: _code);
      problem.value = '';
      return name;
    } finally {
      client.close();
    }
  }

  Future<void> _saveSent(Map<String, PcSent> next) async {
    sent.value = Map.unmodifiable(next);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      'pcSent',
      jsonEncode([for (final s in next.values) s.toJson()]),
    );
  }

  /// Hands [films] to the computer. Work on them stops on the phone first
  /// (what is done is saved and sent along, so the computer does only the
  /// rest). Returns how many the computer took.
  Future<int> send(List<SubsInfo> films) async {
    if (!paired) {
      throw const PcSyncError('Chưa ghép đôi với máy tính (Cài đặt)');
    }
    final jobs = await prepare(films);
    final client = _client();
    try {
      final accepted = await client.send(jobs);
      await _saveSent({
        ...sent.value,
        for (final j in jobs)
          j.id: PcSent(id: j.id, title: j.title, sentAt: DateTime.now()),
      });
      for (final j in jobs) {
        ActiveWork.forgetStopped(j.id);
      }
      AppLog.i('máy tính', 'Gửi ${jobs.length} phim sang máy tính');
      unawaited(refresh());
      return accepted;
    } finally {
      client.close();
    }
  }

  /// The films as jobs for the computer. Work on them stops on the phone
  /// first, so the latest lines are saved and counted as done (the
  /// computer does only the rest).
  static Future<List<PcJob>> prepare(List<SubsInfo> films) async {
    final supported = [
      for (final f in films)
        if (isCloudPage(f.page) ||
            (f.page.startsWith('http') && f.source.startsWith('http')))
          f,
    ];
    if (supported.isEmpty) {
      throw const PcSyncError('Chỉ gửi được phim trên web hoặc Cloud');
    }
    final cloud = CloudLibrary.instance;
    if (supported.any((f) => isCloudPage(f.page))) {
      await cloud.load();
      if (!cloud.configured) {
        throw const PcSyncError('Chưa nhập key Cloudflare R2');
      }
    }
    await Future.wait([
      for (final f in supported)
        ActiveWork.stop(ActiveWork.find(f.id)?.session),
    ]);
    final latest = {for (final s in await SubtitleStore.summaries()) s.id: s};
    return [
      for (final f in supported)
        await () async {
          final info = latest[f.id] ?? f;
          final fromCloud = isCloudPage(info.page);
          final cached = fromCloud
              ? null
              : await AudioSource.usable(
                  info.id,
                  language: info.language,
                  duration: info.duration,
                );
          return PcJob(
            id: info.id,
            filmContext: (await SubtitleStore.load(info.id))?.filmContext ?? '',
            page: info.page,
            source: fromCloud
                ? cloud
                      .linkFor(
                        cloudKeyOf(info.page),
                        expires: const Duration(days: 7),
                      )
                      .toString()
                : cached?.url ?? info.source,
            title: info.title,
            pageTitle: info.pageTitle,
            headers: fromCloud
                ? const {}
                : cached?.outgoing ?? await _headersFor(info.page, info.source),
            duration: info.duration,
            language: info.language.isEmpty ? 'auto' : info.language,
            covered: info.covered,
          );
        }(),
    ];
  }

  /// The films as a JSON file for the computer app (no Wi-Fi needed).
  static Future<String> exportJobs(
    List<SubsInfo> films, {
    String code = '',
  }) async {
    await instance.load();
    final secret = code.isEmpty ? instance._code : code;
    if (normalizeCode(secret).replaceAll('-', '').length != 12) {
      throw const PcSyncError('Cần mã ghép đôi 12 ký tự của máy tính');
    }
    final jobs = await prepare(films);
    for (final j in jobs) {
      ActiveWork.forgetStopped(j.id);
    }
    AppLog.i('máy tính', 'Xuất ${jobs.length} phim ra file cho máy tính');
    return sealJobsFile(jobs, secret);
  }

  /// Subtitles from the computer's JSON file go into the store. Returns how
  /// many films came home.
  Future<int> importResults(String text) async {
    final subs = decodeResultsFile(text);
    for (final s in subs) {
      await importResult(s);
    }
    await load();
    if (subs.any((s) => sent.value.containsKey(s.id))) {
      await _saveSent({
        for (final e in sent.value.entries)
          if (!subs.any((s) => s.id == e.key)) e.key: e.value,
      });
    }
    AppLog.i('máy tính', 'Nhập ${subs.length} phụ đề từ file của máy tính');
    return subs.length;
  }

  /// What the phone's browser would send for this video.
  static Future<Map<String, String>> _headersFor(
    String page,
    String source,
  ) async {
    var cookies = '';
    try {
      final list = await CookieManager.instance().getCookies(
        url: WebUri(source),
      );
      cookies = list.map((c) => '${c.name}=${c.value}').join('; ');
    } catch (_) {}
    return WebVideo(
      src: source,
      time: 0,
      paused: true,
      duration: 0,
      page: page,
      userAgent: WebVideo.lastUserAgent,
    ).headers(cookies);
  }

  final _needsPhone = <String>{};
  bool needsPhone(String id) => _needsPhone.contains(id);
  bool _refreshing = false;

  /// Asks how the films are going and brings home those that are done.
  /// Returns how many came home.
  Future<int> refresh() async {
    await load();
    if (!paired || sent.value.isEmpty || _refreshing) return 0;
    _refreshing = true;
    final client = _client();
    var home = 0;
    try {
      final list = await client.status(sent.value.keys.toList());
      status.value = {for (final s in list) s.id: s};
      problem.value = '';
      var warningsChanged = false;
      for (final s in list) {
        if (s.state == PcJobState.failed && s.detail.contains('khoá theo IP')) {
          warningsChanged |= _needsPhone.add(s.id);
        }
        if (s.state == PcJobState.done) {
          warningsChanged |= _needsPhone.remove(s.id);
        }
      }
      if (warningsChanged) {
        await (await SharedPreferences.getInstance()).setStringList(
          'pcNeedsPhone',
          _needsPhone.toList(),
        );
      }
      final finished = [
        for (final s in list)
          if (s.state == PcJobState.done ||
              (s.state == PcJobState.failed &&
                  s.lines > 0 &&
                  !s.detail.contains('Thử lại sau 20 phút')))
            s,
      ];
      final gone = <String>[];
      for (final s in finished) {
        final theirs = await client.result(s.id);
        if (theirs != null) {
          await importResult(theirs);
          home++;
        }
        gone.add(s.id);
      }
      // The computer no longer knows these (restarted, cleared).
      final known = {for (final s in list) s.id};
      gone.addAll(sent.value.keys.where((id) => !known.contains(id)));
      if (gone.isNotEmpty) {
        await client.forget(gone);
        await _saveSent({
          for (final e in sent.value.entries)
            if (!gone.contains(e.key)) e.key: e.value,
        });
      }
      if (home > 0) AppLog.i('máy tính', 'Nhận $home phụ đề từ máy tính');
    } on PcSyncError catch (e) {
      problem.value = e.message;
    } catch (e) {
      problem.value = '$e';
    } finally {
      client.close();
      _refreshing = false;
    }
    return home;
  }

  /// Puts the computer's subtitles in the store, keeping the phone's own.
  static Future<SavedSubs> importResult(SavedSubs theirs) async {
    final mine = await SubtitleStore.load(theirs.id);
    final merged = mergeFromPc(mine, theirs);
    await SubtitleStore.save(merged);
    // Shown at once where the film is open.
    ActiveWork.find(merged.id)?.session.applyCues(merged.cues);
    return merged;
  }

  /// Takes a film back (to make it on the phone instead).
  Future<void> cancel(List<String> ids) async {
    final client = _client();
    try {
      await client.forget(ids);
    } finally {
      client.close();
    }
    await _saveSent({
      for (final e in sent.value.entries)
        if (!ids.contains(e.key)) e.key: e.value,
    });
  }

  /// Asks every [every] while films are on the computer.
  void watch({Duration every = const Duration(seconds: 15)}) {
    _poll ??= Timer.periodic(every, (_) {
      if (sent.value.isNotEmpty) unawaited(refresh());
    });
  }

  void unwatch() {
    _poll?.cancel();
    _poll = null;
  }

  @visibleForTesting
  void resetForTest() {
    unwatch();
    _loaded = false;
    address = '';
    _code = '';
    _needsPhone.clear();
    sent.value = const {};
    status.value = const {};
    problem.value = '';
  }
}
