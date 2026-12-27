import 'audio_source.dart';
import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'active_work.dart';
import 'app_log.dart';
import 'bookmarks.dart';
import 'cloud/cloud_library.dart';
import 'openrouter_translator.dart';
import 'pc_link_refresh.dart';
import 'pc_sync.dart';
import 'subtitle_store.dart';
import 'web_video.dart';

/// A film handed to the computer, as the phone keeps track of it.
class PcSent {
  const PcSent({
    required this.id,
    required this.title,
    required this.sentAt,
    this.page = '',
    this.duration = 0,
  });
  final String id, title, page;
  final double duration;
  final DateTime sentAt;

  Map<String, Object?> toJson() => {
    'id': id,
    'title': title,
    'sentAt': sentAt.millisecondsSinceEpoch,
    if (page.isNotEmpty) 'page': page,
    if (duration > 0) 'duration': duration,
  };

  static PcSent fromJson(Map<String, Object?> j) => PcSent(
    id: '${j['id']}',
    title: '${j['title'] ?? ''}',
    page: '${j['page'] ?? ''}',
    duration: (j['duration'] as num?)?.toDouble() ?? 0,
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
  Future<void>? _loading;
  Timer? _poll;
  Timer? _queueDebounce;
  bool _watching = false;
  Future<int>? _syncingQueue;
  final _importedFailedLines = <String, int>{};

  Future<void> load({bool force = false}) async {
    if (_loading case final pending?) {
      await pending;
      if (!force) return;
    }
    if (_loaded && !force) return;
    await (_loading ??= _load(force).whenComplete(() => _loading = null));
  }

  Future<void> _load(bool force) async {
    final prefs = await SharedPreferences.getInstance();
    if (force) _needsPhone.clear();
    _needsPhone.addAll(prefs.getStringList('pcNeedsPhone') ?? []);
    address = prefs.getString('pcAddress') ?? '';
    try {
      _code = await _secure.read(key: 'pcCode') ?? '';
    } catch (_) {
      _code = '';
    }
    try {
      final raw = jsonDecode(prefs.getString('pcSent') ?? '[]') as List;
      sent.value = {
        for (final j in raw)
          if (j is Map<String, Object?>) '${j['id']}': PcSent.fromJson(j),
      };
    } catch (_) {}
    _loaded = true;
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
    await load();
    final normalized = normalizeCode(code);
    if (normalized.length != 14) {
      throw const PcSyncError(
        'Nhập đủ 12 ký tự của mã ghép đôi trên máy tính.',
      );
    }
    final client = PcSyncClient(newAddress, normalized);
    try {
      final name = await client.hello();
      final prefs = await SharedPreferences.getInstance();
      await _secure.write(key: 'pcCode', value: normalized);
      await prefs.setString('pcAddress', newAddress.trim());
      address = newAddress.trim();
      _code = normalized;
      problem.value = '';
      if (sent.value.isNotEmpty) {
        unawaited(refresh());
      } else if (ActiveWork.all.value.isNotEmpty ||
          ActiveWork.stopped.value.isNotEmpty) {
        unawaited(syncPhoneQueue());
      }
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

  /// Hands [films] to the computer and stops local work after it accepts.
  /// Returns how many the computer took.
  Future<int> send(
    List<SubsInfo> films, {
    String mode = 'make',
    bool resummarize = false,
    bool replaceTags = false,
    Map<String, Map<String, String>> headersById = const {},
  }) async {
    if (!paired) {
      throw const PcSyncError('Chưa ghép đôi với máy tính (Cài đặt)');
    }
    final jobs = await prepare(
      films,
      mode: mode,
      resummarize: resummarize,
      replaceTags: replaceTags,
      headersById: headersById,
      stopOnPhone: false,
    );
    final client = _client();
    try {
      final accepted = await client.send(jobs);
      if (accepted != jobs.length) {
        throw const PcSyncError('Máy tính chưa nhận đủ các phim đã chọn.');
      }
      await Future.wait([
        for (final j in jobs) ActiveWork.stop(ActiveWork.find(j.id)?.session),
      ]);
      await _saveSent({
        ...sent.value,
        for (final j in jobs)
          j.id: PcSent(
            id: j.id,
            title: j.title,
            page: j.page,
            duration: j.duration,
            sentAt: DateTime.now(),
          ),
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

  /// The films as jobs for the computer, with the latest saved progress.
  static Future<List<PcJob>> prepare(
    List<SubsInfo> films, {
    String mode = 'make',
    bool resummarize = false,
    bool replaceTags = false,
    Map<String, Map<String, String>> headersById = const {},
    bool stopOnPhone = true,
  }) async {
    final textOnly = mode == 'retranslate' || mode == 'retitle';
    final supported = [
      for (final f in films)
        if (textOnly
            ? (f.lines > 0 && !f.imported)
            : (isCloudPage(f.page) ||
                  (f.page.startsWith('http') && f.source.startsWith('http'))))
          f,
    ];
    if (supported.isEmpty) {
      throw PcSyncError(
        textOnly
            ? 'Chưa có câu gốc để gửi sang máy tính'
            : 'Chỉ gửi được phim trên web hoặc Cloud',
      );
    }
    final cloud = CloudLibrary.instance;
    if (!textOnly && supported.any((f) => isCloudPage(f.page))) {
      await cloud.load();
      if (!cloud.configured) {
        throw const PcSyncError('Chưa nhập key Cloudflare R2');
      }
    }
    await Future.wait([
      for (final f in supported)
        stopOnPhone
            ? ActiveWork.stop(ActiveWork.find(f.id)?.session)
            : ActiveWork.persist(f.id),
    ]);
    Map<String, String> subFolders = const {};
    try {
      subFolders = await Bookmarks.subtitleFolders();
    } catch (_) {}
    Future<String> thumbFor(String id, String page) async {
      try {
        final bytes = await Bookmarks.loadThumb(
          Bookmarks.subtitlePictureKey(id),
          fallbackKey: page.isEmpty ? null : page,
        );
        if (bytes != null && bytes.isNotEmpty && bytes.length <= 512 * 1024) {
          return base64Encode(bytes);
        }
      } catch (_) {}
      return '';
    }
    final latest = {for (final s in await SubtitleStore.summaries()) s.id: s};
    return [
      for (final f in supported)
        await () async {
          final info = latest[f.id] ?? f;
          final saved = await SubtitleStore.load(info.id);
          final fromCloud = !textOnly && isCloudPage(info.page);
          final cached = fromCloud || textOnly
              ? null
              : await AudioSource.usable(
                  info.id,
                  language: info.language,
                  duration: info.duration,
                );
          final explicitHeaders = headersById[info.id];
          return PcJob(
            id: info.id,
            filmContext: mode == 'redo' ? '' : (saved?.filmContext ?? ''),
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
            pageDescription: saved?.pageDescription ?? '',
            headers: fromCloud || textOnly || !info.source.startsWith('http')
                ? const {}
                : (explicitHeaders != null && explicitHeaders.isNotEmpty)
                ? explicitHeaders
                : cached?.outgoing ?? await _headersFor(info.page, info.source),
            duration: info.duration,
            language: info.language.isEmpty ? 'auto' : info.language,
            covered: mode == 'redo' ? const [] : info.covered,
            mode: mode,
            cues: textOnly ? (saved?.cues ?? const []) : const [],
            tags: saved?.tags ?? info.tags,
            userTitled: saved?.userTitled ?? info.userTitled,
            resummarize: resummarize || mode == 'retitle',
            replaceTags: replaceTags,
            folder: subFolders[info.id] ?? '',
            thumbnailBase64: await thumbFor(info.id, info.page),
          );
        }(),
    ];
  }

  /// The films as a JSON file for the computer app (no Wi-Fi needed).
  static Future<String> exportJobs(
    List<SubsInfo> films, {
    String code = '',
    String mode = 'make',
    bool resummarize = false,
    bool replaceTags = false,
    Map<String, Map<String, String>> headersById = const {},
  }) async {
    await instance.load();
    final secret = code.isEmpty ? instance._code : code;
    if (normalizeCode(secret).replaceAll('-', '').length != 12) {
      throw const PcSyncError('Cần mã ghép đôi 12 ký tự của máy tính');
    }
    final jobs = await prepare(
      films,
      mode: mode,
      resummarize: resummarize,
      replaceTags: replaceTags,
      headersById: headersById,
    );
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
  Future<int>? _refreshing;

  /// Collects videos currently running or waiting in the phone's queue so
  /// they can be handed off to the paired computer.
  Future<List<PcPhoneQueueItem>> localQueueItems() async {
    if (ActiveWork.all.value.isEmpty && ActiveWork.stopped.value.isEmpty) {
      return const [];
    }
    Map<String, String> subFolders = const {};
    try {
      subFolders = await Bookmarks.subtitleFolders();
    } catch (_) {}
    final out = <PcPhoneQueueItem>[];
    final seen = <String>{};
    final cloud = CloudLibrary.instance;
    for (final work in ActiveWork.all.value) {
      if (work.hidden || sent.value.containsKey(work.id) || !seen.add(work.id)) {
        continue;
      }
      final page = work.saver?.page ?? '';
      final input = work.session.input;
      final fromCloud = isCloudPage(page);
      if (!fromCloud && !(page.startsWith('http') && input.startsWith('http'))) {
        continue;
      }
      if (fromCloud) {
        await cloud.load();
        if (!cloud.configured) continue;
      }
      final s = work.session;
      final saved = await SubtitleStore.load(work.id);
      final src = fromCloud
          ? cloud
                .linkFor(cloudKeyOf(page), expires: const Duration(days: 7))
                .toString()
          : input;
      out.add(
        PcPhoneQueueItem(
          job: PcJob(
            id: work.id,
            page: page,
            source: src,
            title: saved?.title.isNotEmpty == true ? saved!.title : work.title,
            pageTitle: work.saver?.pageTitle ?? saved?.pageTitle ?? '',
            pageDescription: s.filmDescription,
            filmContext: s.filmContext.isNotEmpty
                ? s.filmContext
                : (saved?.filmContext ?? ''),
            headers: fromCloud
                ? const {}
                : Map<String, String>.from(s.headers),
            duration: s.duration > 0 ? s.duration : (saved?.duration ?? 0),
            language: s.language,
            covered: s.covered,
            tags: saved?.tags ?? const [],
            userTitled: saved?.userTitled ?? false,
            folder: subFolders[work.id] ?? '',
          ),
          stage: s.stage,
          active: true,
          progress: s.duration > 0 ? s.progressFraction : null,
          lines: s.cues.length,
        ),
      );
    }
    for (final w in ActiveWork.stopped.value) {
      if (sent.value.containsKey(w.id) || !seen.add(w.id)) continue;
      final saved = await SubtitleStore.load(w.id);
      final audioSrc = (saved == null || saved.source.isEmpty)
          ? await AudioSource.read(w.id)
          : null;
      final page = saved?.page.isNotEmpty == true ? saved!.page : w.page;
      final fromCloud = isCloudPage(page);
      var src = saved?.source.isNotEmpty == true
          ? saved!.source
          : (audioSrc?.url ?? '');
      if (!fromCloud && !(page.startsWith('http') && src.startsWith('http'))) {
        continue;
      }
      if (fromCloud) {
        await cloud.load();
        if (!cloud.configured) continue;
        src = cloud
            .linkFor(cloudKeyOf(page), expires: const Duration(days: 7))
            .toString();
      }
      final headers = fromCloud
          ? const <String, String>{}
          : (audioSrc != null && audioSrc.outgoing.isNotEmpty
                ? audioSrc.outgoing
                : await _headersFor(page, src));
      final dur = saved?.duration ?? audioSrc?.duration ?? 0;
      final cov = saved?.covered ?? const <(double, double)>[];
      out.add(
        PcPhoneQueueItem(
          job: PcJob(
            id: w.id,
            page: page,
            source: src,
            title: saved?.title.isNotEmpty == true ? saved!.title : w.title,
            pageTitle: saved?.pageTitle ?? '',
            pageDescription: saved?.pageDescription ?? '',
            filmContext: saved?.filmContext ?? '',
            headers: headers,
            duration: dur,
            language: saved?.language.isNotEmpty == true
                ? saved!.language
                : (audioSrc?.language ?? 'auto'),
            covered: cov,
            tags: saved?.tags ?? const [],
            userTitled: saved?.userTitled ?? false,
            folder: subFolders[w.id] ?? '',
          ),
          stage: w.label,
          active: false,
          progress: saved?.progress,
          lines: saved?.cues.length ?? 0,
        ),
      );
    }
    return out;
  }

  /// Sends the phone's current queue to the paired computer and takes over any
  /// videos the user chose to run on the computer instead.
  Future<int> syncPhoneQueue() async {
    await load();
    if (!paired) return 0;
    return _syncingQueue ??= _doSyncPhoneQueue().whenComplete(
      () => _syncingQueue = null,
    );
  }

  Future<int> _doSyncPhoneQueue() async {
    final client = _client();
    try {
      final items = await localQueueItems();
      final stoppedIds = {for (final w in ActiveWork.stopped.value) w.id};
      final claimed = await client.syncPhoneQueue([
        for (final item in items)
          if (!sent.value.containsKey(item.job.id) &&
              (ActiveWork.find(item.job.id) != null ||
                  stoppedIds.contains(item.job.id)))
            item,
      ]);
      if (sent.value.isEmpty) problem.value = '';
      if (claimed.isEmpty) return 0;
      final byId = {for (final i in items) i.job.id: i.job};
      final received = <String, PcSent>{};
      for (final id in claimed) {
        final job = byId[id];
        if (job == null) continue;
        final work = ActiveWork.find(id);
        if (work == null && !ActiveWork.stopped.value.any((w) => w.id == id)) {
          continue;
        }
        if (work != null) await ActiveWork.stop(work.session);
        ActiveWork.forgetStopped(id);
        received[id] = PcSent(
          id: id,
          title: job.title,
          page: job.page,
          duration: job.duration,
          sentAt: DateTime.now(),
        );
      }
      if (received.isEmpty) return 0;
      await _saveSent({...received, ...sent.value});
      AppLog.i(
        'máy tính',
        'Máy tính đã nhận làm thay ${received.length} phim từ hàng chờ',
      );
      unawaited(refresh());
      return received.length;
    } on PcSyncError catch (e) {
      if (sent.value.isEmpty) problem.value = e.message;
      return 0;
    } catch (_) {
      if (sent.value.isEmpty) {
        problem.value = 'Chưa cập nhật được hàng chờ trên máy tính.';
      }
      return 0;
    } finally {
      client.close();
    }
  }

  /// Asks how the films are going and brings home those that are done.
  /// Returns how many came home.
  Future<int> refresh() async {
    await load();
    if (!paired) return 0;
    unawaited(syncPhoneQueue());
    if (sent.value.isEmpty) return 0;
    return _refreshing ??= _doRefresh().whenComplete(() => _refreshing = null);
  }

  Future<int> _doRefresh() async {
    final client = _client();
    final requested = sent.value;
    bool isTracked(String id) => identical(sent.value[id], requested[id]);
    var home = 0;
    try {
      final list = (await client.status(
        requested.keys.toList(),
      )).where((s) => requested.containsKey(s.id) && isTracked(s.id)).toList();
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
      bool needsRelink(PcJobStatus s) {
        final d = s.detail.toLowerCase();
        return s.state == PcJobState.failed &&
            (d.contains('hết hạn') ||
                d.contains('mở trang') ||
                d.contains('khoá theo ip') ||
                d.contains('403') ||
                d.contains('401') ||
                d.contains('404'));
      }

      final finished = [
        for (final s in list)
          if (s.state == PcJobState.done ||
              (s.state == PcJobState.failed &&
                  s.lines > 0 &&
                  !s.detail.contains('Thử lại sau 20 phút') &&
                  _importedFailedLines[s.id] != s.lines))
            s,
      ];
      for (final s in list) {
        if (s.state != PcJobState.failed) _importedFailedLines.remove(s.id);
      }
      final gone = <String>[];
      for (final s in finished) {
        if (!isTracked(s.id)) continue;
        final theirs = await client.result(s.id);
        if (!isTracked(s.id) || theirs == null) continue;
        await importResult(theirs);
        if (s.state == PcJobState.failed) {
          _importedFailedLines[s.id] = s.lines;
        }
        home++;
        // Keep failed expired-link jobs in the PC queue so the user can open
        // the page directly on the computer to refresh the link.
        if (!needsRelink(s)) {
          gone.add(s.id);
          _importedFailedLines.remove(s.id);
        }
      }
      // The computer no longer knows these (restarted, cleared).
      final known = {for (final s in list) s.id};
      final imported = gone.where(isTracked).toList();
      if (imported.isNotEmpty) await client.forget(imported);
      gone.addAll(requested.keys.where((id) => !known.contains(id)));
      await removeTracking(gone.where(isTracked));
      if (home > 0) AppLog.i('máy tính', 'Nhận $home phụ đề từ máy tính');
    } on PcSyncError catch (e) {
      problem.value = e.message;
    } catch (e) {
      problem.value = '$e';
    } finally {
      client.close();
    }
    return home;
  }

  /// Puts the computer's subtitles in the store, keeping the phone's own.
  static Future<SavedSubs> importResult(SavedSubs theirs) async {
    final mine = await SubtitleStore.load(theirs.id);
    final merged = mergeFromPc(mine, theirs);
    final clean = (merged.replaceCues || merged.replaceTags)
        ? merged.withMetadata(replaceCues: false, replaceTags: false)
        : merged;
    await SubtitleStore.save(clean);
    // Shown at once where the film is open.
    final live = ActiveWork.find(clean.id)?.session;
    if (live != null) {
      live.applyCues(clean.cues);
      if (clean.filmContext.isNotEmpty ||
          clean.tags.isNotEmpty ||
          clean.aiTitled) {
        live.applySummaryMetadata(
          FilmSummaryMetadata(
            filmContext: clean.filmContext,
            suggestedTitle:
                !clean.userTitled && clean.aiTitled ? clean.title : '',
            suggestedTags: clean.tags,
          ),
        );
      }
    }
    if (clean.page.startsWith('http') &&
        ((!clean.userTitled && clean.aiTitled && clean.title.isNotEmpty) ||
            clean.tags.isNotEmpty)) {
      try {
        await Bookmarks.applyAiMetadata(
          clean.page,
          suggestedTitle:
              !clean.userTitled && clean.aiTitled ? clean.title : '',
          suggestedTags: clean.tags,
          replaceTags: theirs.replaceTags,
        );
      } catch (_) {
        // Unit tests without widget binding don't initialize SharedPreferences.
      }
    }
    return clean;
  }

  /// Sends a freshly obtained media URL and headers for [id] to the computer
  /// so it can resume/restart immediately without losing progress.
  Future<bool> sendFreshLink(String id, FreshVideo link) async {
    await load();
    if (!paired) {
      throw const PcSyncError('Chưa ghép đôi với máy tính (Cài đặt)');
    }
    final client = _client();
    try {
      final ok = await client.relink(
        id,
        source: link.src,
        headers: link.headers,
        duration: link.duration,
      );
      if (ok) {
        if (_needsPhone.remove(id)) {
          await (await SharedPreferences.getInstance()).setStringList(
            'pcNeedsPhone',
            _needsPhone.toList(),
          );
        }
        _importedFailedLines.remove(id);
        AppLog.i('máy tính', 'Đã gửi link mới cho máy tính ($id)');
        unawaited(refresh());
      }
      return ok;
    } finally {
      client.close();
    }
  }

  /// Takes a film back (to make it on the phone instead).
  Future<void> cancel(List<String> ids) async {
    await load();
    final client = this.client();
    try {
      await client.forget(ids);
    } finally {
      client.close();
    }
    await removeTracking(ids);
  }

  /// Removes the phone's tracking entry even when the computer is offline.
  Future<void> removeTracking(Iterable<String> ids) async {
    final removed = ids.toSet();
    if (!removed.any(sent.value.containsKey)) return;
    final saving = _saveSent({
      for (final e in sent.value.entries)
        if (!removed.contains(e.key)) e.key: e.value,
    });
    status.value = {
      for (final e in status.value.entries)
        if (!removed.contains(e.key)) e.key: e.value,
    };
    _importedFailedLines.removeWhere((id, _) => removed.contains(id));
    await saving;
  }

  void _onLocalQueueChanged() {
    if (!paired) return;
    _queueDebounce?.cancel();
    _queueDebounce = Timer(const Duration(milliseconds: 400), () async {
      await _syncingQueue;
      if (_watching && paired) unawaited(syncPhoneQueue());
    });
  }

  /// Asks every [every] while films are on the computer or waiting in the
  /// phone's queue.
  void watch({Duration every = const Duration(seconds: 15)}) {
    if (!_watching) {
      _watching = true;
      ActiveWork.all.addListener(_onLocalQueueChanged);
      ActiveWork.stopped.addListener(_onLocalQueueChanged);
    }
    _poll ??= Timer.periodic(every, (_) {
      if (!paired) return;
      if (sent.value.isNotEmpty) {
        unawaited(refresh());
      } else if (ActiveWork.all.value.isNotEmpty ||
          ActiveWork.stopped.value.isNotEmpty) {
        unawaited(syncPhoneQueue());
      }
    });
  }

  void unwatch() {
    _poll?.cancel();
    _poll = null;
    _queueDebounce?.cancel();
    _queueDebounce = null;
    if (_watching) {
      _watching = false;
      ActiveWork.all.removeListener(_onLocalQueueChanged);
      ActiveWork.stopped.removeListener(_onLocalQueueChanged);
    }
  }

  @visibleForTesting
  void resetForTest() {
    unwatch();
    _loaded = false;
    _loading = null;
    _syncingQueue = null;
    _refreshing = null;
    address = '';
    _code = '';
    _needsPhone.clear();
    sent.value = const {};
    status.value = const {};
    problem.value = '';
  }
}
