import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../models/cue.dart';
import 'active_work.dart';
import 'app_log.dart';
import 'ai_work.dart';
import 'app_settings.dart';
import 'background_subtitles.dart';
import 'keep_awake.dart';
import 'openrouter_translator.dart';
import 'subtitle_store.dart';
import 'translator.dart';
import 'video_library.dart';

Map<String, Object?> _cueToJson(Cue c) => {
  's': c.start,
  'e': c.end,
  't': c.text,
  if (c.source.isNotEmpty) 'src': c.source,
  if (c.trace.isNotEmpty) 'tr': c.trace,
};

Cue _cueFromJson(Map<String, Object?> j) => Cue(
  start: (j['s'] as num?)?.toDouble() ?? 0,
  end: (j['e'] as num?)?.toDouble() ?? 0,
  text: '${j['t'] ?? ''}',
  source: '${j['src'] ?? ''}',
  trace: {
    for (final e in (j['tr'] as Map? ?? const {}).entries)
      '${e.key}': '${e.value}',
  },
);

class CueRevisionApplyResult {
  const CueRevisionApplyResult({
    required this.cues,
    required this.applied,
    required this.conflicts,
    required this.appliedMask,
  });

  final List<Cue> cues;
  final int applied;
  final int conflicts;
  final List<bool> appliedMask;
}

class CueRevision {
  CueRevision(this.videoId, this.before, this.after, {this.skipped = 0});
  final String videoId;
  final List<Cue> before, after;

  /// Lines asked for that could not be translated (refused, missing from
  /// the answer); they keep their current text.
  final int skipped;

  Map<String, Object?> toJson() => {
    'videoId': videoId,
    'skipped': skipped,
    'before': [for (final c in before) _cueToJson(c)],
    'after': [for (final c in after) _cueToJson(c)],
  };

  static CueRevision? fromJson(Map<String, Object?>? j) {
    if (j == null) return null;
    try {
      final before = <Cue>[
        for (final item in j['before'] as List? ?? const [])
          _cueFromJson(item as Map<String, Object?>),
      ];
      final after = <Cue>[
        for (final item in j['after'] as List? ?? const [])
          _cueFromJson(item as Map<String, Object?>),
      ];
      if (before.length != after.length || before.isEmpty) return null;
      return CueRevision(
        '${j['videoId'] ?? ''}',
        before,
        after,
        skipped: (j['skipped'] as num?)?.toInt() ?? 0,
      );
    } catch (_) {
      return null;
    }
  }

  List<Cue> apply(
    String targetVideoId,
    List<Cue> current, {
    bool undo = false,
  }) {
    if (targetVideoId != videoId) throw StateError('Bản dịch thuộc video khác');
    final expected = undo ? after : before;
    final replacement = undo ? before : after;
    final next = List.of(current);
    for (var k = 0; k < expected.length; k++) {
      final old = expected[k];
      final index = next.indexWhere(
        (c) =>
            c.start == old.start && c.end == old.end && c.source == old.source,
      );
      if (index < 0 || next[index].text != old.text) {
        throw StateError(
          'Phụ đề đã thay đổi. Hãy tạo lại bản dịch để không ghi đè nội dung mới.',
        );
      }
      next[index] = replacement[k];
    }
    return next;
  }

  /// Applies matching unchanged lines while skipping cues edited or deleted
  /// while the revision was running, so newer user edits are never overwritten.
  CueRevisionApplyResult applyFlexible(
    String targetVideoId,
    List<Cue> current, {
    bool undo = false,
    List<bool>? onlyMask,
  }) {
    if (targetVideoId != videoId) throw StateError('Bản dịch thuộc video khác');
    final expected = undo ? after : before;
    final replacement = undo ? before : after;
    final next = List.of(current);
    final mask = List<bool>.filled(expected.length, false);
    var applied = 0;
    var conflicts = 0;
    for (var k = 0; k < expected.length; k++) {
      if (onlyMask != null && (k >= onlyMask.length || !onlyMask[k])) continue;
      final old = expected[k];
      final index = next.indexWhere(
        (c) =>
            c.start == old.start &&
            c.end == old.end &&
            c.source == old.source &&
            c.text == old.text,
      );
      if (index < 0) {
        conflicts++;
        continue;
      }
      next[index] = replacement[k];
      mask[k] = true;
      applied++;
    }
    if (applied == 0) {
      throw StateError(
        'Các câu đã thay đổi hoặc bị xoá trong lúc dịch lại, chưa thể áp dụng.',
      );
    }
    return CueRevisionApplyResult(
      cues: next,
      applied: applied,
      conflicts: conflicts,
      appliedMask: mask,
    );
  }

  static Future<CueRevision> generate({
    required String videoId,
    required List<Cue> cues,
    required List<int> indices,
    required String language,
    required Translator translator,
    void Function(int)? onProgress,
  }) async {
    final selected = indices.toSet().toList()..sort();
    if (selected.isEmpty ||
        selected.first < 0 ||
        selected.last >= cues.length) {
      throw ArgumentError('Chọn ít nhất một câu hợp lệ');
    }
    final before = [for (final i in selected) cues[i]];
    if (before.any((cue) => cue.source.trim().isEmpty)) {
      throw StateError(
        'Có câu chưa có lời gốc để dịch lại. Hãy chọn các câu được nhận dạng từ video.',
      );
    }
    await translator.prepare(language);
    final result = await translator.translateBatch(
      before.map((c) => c.source).toList(),
      language,
      onProgress: onProgress,
    );
    // A line the provider refuses must not throw away all the others:
    // keep what was translated, leave the rest as it is.
    final kept = <Cue>[];
    final changed = <Cue>[];
    for (var i = 0; i < before.length; i++) {
      final text = i < result.length ? result[i]?.trim() : null;
      if (text == null || text.isEmpty) continue;
      kept.add(before[i]);
      changed.add(
        Cue(
          start: before[i].start,
          end: before[i].end,
          source: before[i].source,
          trace: translator is OpenRouterTranslator
              ? translator.traceFor(before[i].source, text)
              : const {},
          text: text,
        ),
      );
    }
    if (kept.isEmpty) {
      throw StateError('Chưa dịch được câu nào. Bản cũ vẫn được giữ.');
    }
    return CueRevision(
      videoId,
      kept,
      changed,
      skipped: before.length - kept.length,
    );
  }
}

typedef RevisionTranslatorFactory =
    Translator Function({
      required String videoId,
      required String instruction,
      required String filmContext,
      required List<(String, String)> contextBefore,
    });

class SubtitleRevisionJob {
  SubtitleRevisionJob({
    required this.videoId,
    required this.title,
    required this.language,
    required this.scope,
    required this.filmContext,
    required this.instruction,
    required this.before,
    required this.translated,
    required this.contextBefore,
    this.fromLine = 1,
    this.toLine = 1,
    this.running = false,
    this.paused = false,
    this.cancelled = false,
    this.applied = false,
    this.done = 0,
    this.skipped = 0,
    this.error,
    this.draft,
    this.appliedMask,
    this.autoApply = false,
    this.importedFile = false,
    DateTime? updated,
  }) : updated = updated ?? DateTime.now();

  final String videoId;
  String title;
  String language;
  String scope;
  String filmContext;
  String instruction;
  int fromLine;
  int toLine;
  List<Cue> before;
  List<Cue?> translated;
  List<(String, String)> contextBefore;
  bool running;
  bool paused;
  bool cancelled;
  bool applied;
  int done;
  int skipped;
  String? error;
  CueRevision? draft;
  List<bool>? appliedMask;

  /// Started from "Dịch lại" on several films at once: the new lines go
  /// straight into the saved subtitles when done (still undoable).
  bool autoApply;
  final bool importedFile;
  DateTime updated;
  Translator? _translator;
  int _runVersion = 0;

  int get total => before.length;
  int get translatedCount => translated.where((c) => c != null).length;
  int get remainingCount => before.length - translatedCount;
  bool get hasIncomplete => remainingCount > 0;
  List<Cue> get failedLines => [
    for (var i = 0; i < before.length; i++)
      if (translated[i]?.text.trim().isEmpty == true ||
          (!running && paused && error != null && translated[i] == null))
        before[i],
  ];
  double get fraction => total <= 0 ? 0 : (done / total).clamp(0.0, 1.0);

  CueRevision? buildDraft({bool allowPartial = false}) {
    final kept = <Cue>[];
    final changed = <Cue>[];
    var refused = 0;
    for (var i = 0; i < before.length; i++) {
      final next = translated[i];
      if (next == null) {
        if (!allowPartial) refused++;
        continue;
      }
      if (next.text.trim().isEmpty) {
        refused++;
        continue;
      }
      kept.add(before[i]);
      changed.add(next);
    }
    if (kept.isEmpty) return null;
    return CueRevision(videoId, kept, changed, skipped: refused);
  }

  Map<String, Object?> toJson() => {
    'videoId': videoId,
    'title': title,
    'language': language,
    'scope': scope,
    'filmContext': filmContext,
    'instruction': instruction,
    'fromLine': fromLine,
    'toLine': toLine,
    'before': [for (final c in before) _cueToJson(c)],
    'translated': [
      for (final c in translated) c == null ? null : _cueToJson(c),
    ],
    'contextBefore': [
      for (final (s, t) in contextBefore) [s, t],
    ],
    'running': running,
    'paused': paused,
    'cancelled': cancelled,
    'applied': applied,
    'done': done,
    'skipped': skipped,
    'error': error,
    'draft': draft?.toJson(),
    'appliedMask': appliedMask,
    if (autoApply) 'autoApply': true,
    if (importedFile) 'importedFile': true,
    'updated': updated.millisecondsSinceEpoch,
  };

  static SubtitleRevisionJob? fromJson(Map<String, Object?> j) {
    try {
      final videoId = '${j['videoId'] ?? ''}';
      if (videoId.isEmpty) return null;
      final before = <Cue>[
        for (final item in j['before'] as List? ?? const [])
          _cueFromJson(item as Map<String, Object?>),
      ];
      if (before.isEmpty) return null;
      final rawTranslated = j['translated'] as List? ?? const [];
      final translated = List<Cue?>.generate(before.length, (i) {
        if (i >= rawTranslated.length || rawTranslated[i] == null) return null;
        return _cueFromJson(rawTranslated[i] as Map<String, Object?>);
      });
      final ctx = <(String, String)>[];
      for (final pair in j['contextBefore'] as List? ?? const []) {
        if (pair is List && pair.length >= 2) {
          ctx.add(('${pair[0]}', '${pair[1]}'));
        }
      }
      final maskList = j['appliedMask'] as List?;
      final job = SubtitleRevisionJob(
        videoId: videoId,
        title: '${j['title'] ?? ''}',
        language: '${j['language'] ?? 'auto'}',
        scope: '${j['scope'] ?? 'all'}',
        filmContext: '${j['filmContext'] ?? ''}',
        instruction: '${j['instruction'] ?? ''}',
        before: before,
        translated: translated,
        contextBefore: ctx,
        fromLine: (j['fromLine'] as num?)?.toInt() ?? 1,
        toLine: (j['toLine'] as num?)?.toInt() ?? before.length,
        running: j['running'] == true,
        paused: j['paused'] == true,
        cancelled: j['cancelled'] == true,
        applied: j['applied'] == true,
        done: (j['done'] as num?)?.toInt() ?? 0,
        skipped: (j['skipped'] as num?)?.toInt() ?? 0,
        error: j['error'] as String?,
        draft: CueRevision.fromJson(j['draft'] as Map<String, Object?>?),
        appliedMask: maskList == null
            ? null
            : [for (final v in maskList) v == true],
        autoApply: j['autoApply'] == true,
        importedFile: j['importedFile'] == true,
        updated: DateTime.fromMillisecondsSinceEpoch(
          (j['updated'] as num?)?.toInt() ?? 0,
        ),
      );
      job.draft ??= job.buildDraft(allowPartial: true);
      return job;
    } catch (_) {
      return null;
    }
  }
}

/// Manages background subtitle revision jobs independently of modal widgets so
/// closing the sheet, switching tabs, or opening another video keeps work alive
/// and preserves partial drafts across interruptions.
class SubtitleRevisionManager extends ChangeNotifier {
  SubtitleRevisionManager._();
  static final instance = SubtitleRevisionManager._();

  static Directory? overrideDir;
  final Map<String, SubtitleRevisionJob> _jobs = {};
  Future<void> _diskQueue = Future.value();

  List<SubtitleRevisionJob> get jobs {
    final list = _jobs.values.toList()
      ..sort((a, b) => b.updated.compareTo(a.updated));
    return List.unmodifiable(list);
  }

  List<SubtitleRevisionJob> get activeJobs =>
      List.unmodifiable(_jobs.values.where((j) => j.running));

  SubtitleRevisionJob? jobFor(String videoId) => _jobs[videoId];

  static Future<Directory> _dir() async {
    final base =
        overrideDir ??
        SubtitleStore.overrideDir ??
        await getApplicationDocumentsDirectory();
    final dir = Directory(p.join(base.path, 'subtitle_revisions'));
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  static String _fileName(String videoId) =>
      '${sha256.convert(utf8.encode(videoId))}.json';

  Future<void> _saveJob(SubtitleRevisionJob job) => Zone.root.run(
    () => _diskQueue = _diskQueue.then((_) async {
      try {
        final dir = await _dir();
        if (!identical(_jobs[job.videoId], job)) return;
        final file = File(p.join(dir.path, _fileName(job.videoId)));
        final tmp = File('${file.path}.tmp');
        await tmp.writeAsString(jsonEncode(job.toJson()));
        await tmp.rename(file.path);
      } catch (e) {
        AppLog.e('dịch lại', 'Chưa lưu nháp dịch lại: $e');
      }
    }),
  );

  Future<void> _deleteJobFile(String videoId) => Zone.root.run(
    () => _diskQueue = _diskQueue.then((_) async {
      try {
        final dir = await _dir();
        final file = File(p.join(dir.path, _fileName(videoId)));
        if (await file.exists()) await file.delete();
      } catch (_) {}
    }),
  );

  static Translator _defaultTranslator({
    required String videoId,
    required String instruction,
    required String filmContext,
    required List<(String, String)> contextBefore,
  }) => Translator.create(
    force: true,
    work: AiWork.revision,
    videoId: videoId,
    additionalInstruction: instruction,
    filmContext: filmContext,
    contextBefore: contextBefore,
  );

  /// Starts a background revision job for [videoId]. If one is already running
  /// for the same [videoId], returns the active job without double-billing.
  Future<SubtitleRevisionJob> start({
    required String videoId,
    required List<Cue> cues,
    required List<int> indices,
    required String language,
    String title = '',
    String scope = 'all',
    String filmContext = '',
    String instruction = '',
    int fromLine = 1,
    int toLine = 1,
    int batchSize = 15,
    bool autoApply = false,
    bool importedFile = false,
    RevisionTranslatorFactory? createTranslator,
  }) async {
    final existing = _jobs[videoId];
    if (existing != null && existing.running) {
      return existing;
    }
    final selected = indices.toSet().toList()..sort();
    if (selected.isEmpty ||
        selected.first < 0 ||
        selected.last >= cues.length) {
      throw ArgumentError('Chọn ít nhất một câu hợp lệ');
    }
    final before = [for (final i in selected) cues[i]];
    if (before.any((cue) => cue.source.trim().isEmpty)) {
      throw StateError(
        'Có câu chưa có lời gốc để dịch lại. Hãy chọn các câu được nhận dạng từ video.',
      );
    }
    final first = selected.first;
    final nearby = [
      for (var i = (first - 4).clamp(0, cues.length); i < first; i++)
        (cues[i].source, cues[i].text),
    ];
    final job = SubtitleRevisionJob(
      videoId: videoId,
      title: title,
      language: language,
      scope: scope,
      filmContext: filmContext,
      instruction: instruction,
      fromLine: fromLine,
      toLine: toLine,
      before: before,
      translated: List<Cue?>.filled(before.length, null),
      contextBefore: nearby,
      running: true,
      autoApply: autoApply,
      importedFile: importedFile,
    );
    _jobs[videoId] = job;
    BackgroundSubtitles.instance.begin(job);
    KeepAwake.hold(job, true);
    notifyListeners();
    unawaited(_saveJob(job));
    unawaited(
      _runJob(
        job,
        batchSize: batchSize,
        createTranslator: createTranslator ?? _defaultTranslator,
      ),
    );
    return job;
  }

  /// Continues only the remaining untranslated lines after an interruption,
  /// error, or partial cancellation without re-requesting completed lines.
  Future<SubtitleRevisionJob?> retry(
    String videoId, {
    int batchSize = 15,
    RevisionTranslatorFactory? createTranslator,
  }) async {
    final job = _jobs[videoId];
    if (job == null) return null;
    if (job.running) return job;
    if (!job.hasIncomplete && job.draft != null) return job;
    job.running = true;
    job.paused = false;
    job.cancelled = false;
    job.error = null;
    job.updated = DateTime.now();
    BackgroundSubtitles.instance.begin(job);
    KeepAwake.hold(job, true);
    notifyListeners();
    unawaited(_saveJob(job));
    unawaited(
      _runJob(
        job,
        batchSize: batchSize,
        createTranslator: createTranslator ?? _defaultTranslator,
      ),
    );
    return job;
  }

  Future<void> _runJob(
    SubtitleRevisionJob job, {
    required int batchSize,
    required RevisionTranslatorFactory createTranslator,
  }) async {
    final version = ++job._runVersion;
    bool isCurrent() =>
        version == job._runVersion && identical(_jobs[job.videoId], job);
    final step = batchSize < 1 ? 15 : batchSize;
    final pendingIndices = <int>[
      for (var i = 0; i < job.before.length; i++)
        if (job.translated[i] == null) i,
    ];
    if (pendingIndices.isEmpty) {
      job.draft = job.buildDraft(allowPartial: false);
      job.running = false;
      job.paused = false;
      job.updated = DateTime.now();
      BackgroundSubtitles.instance.finish(job);
      KeepAwake.hold(job, false);
      await _saveJob(job);
      notifyListeners();
      return;
    }

    final sharedClient =
        identical(createTranslator, _defaultTranslator) ? http.Client() : null;
    var baseDone = job.translatedCount;
    try {
      for (var start = 0; start < pendingIndices.length; start += step) {
        if (!isCurrent()) return;
        final end = (start + step).clamp(0, pendingIndices.length);
        final sliceIndices = pendingIndices.sublist(start, end);
        final firstIdx = sliceIndices.first;
        final ctx = <(String, String)>[
          if (firstIdx == 0)
            ...job.contextBefore
          else
            for (var k = (firstIdx - 4).clamp(0, firstIdx); k < firstIdx; k++)
              (
                job.before[k].source,
                job.translated[k]?.text ?? job.before[k].text,
              ),
        ];
        final translator = sharedClient != null
            ? Translator.create(
                force: true,
                work: job.importedFile ? AiWork.imported : AiWork.revision,
                videoId: job.videoId,
                additionalInstruction: job.instruction,
                filmContext: job.filmContext,
                contextBefore: ctx,
                client: sharedClient,
              )
            : createTranslator(
                videoId: job.videoId,
                instruction: job.instruction,
                filmContext: job.filmContext,
                contextBefore: ctx,
              );
        job._translator = translator;
        try {
          await translator.prepare(job.language);
          if (!isCurrent()) return;
          final result = await translator.translateBatch(
            [for (final idx in sliceIndices) job.before[idx].source],
            job.language,
            onProgress: (n) {
              if (!isCurrent()) return;
              job.done = (baseDone + n).clamp(0, job.total);
              job.updated = DateTime.now();
              BackgroundSubtitles.instance.update(
                job,
                active: true,
                fraction: job.fraction,
              );
              notifyListeners();
            },
          );
          if (!isCurrent()) return;
          for (var j = 0; j < sliceIndices.length; j++) {
            final idx = sliceIndices[j];
            final text = j < result.length ? result[j]?.trim() : null;
            final cue = job.before[idx];
            if (text == null || text.isEmpty) {
              // Empty sentinel marks refused/skipped so retry doesn't loop
              // unless user starts fresh; preserved as original cue text below.
              job.translated[idx] = Cue(
                start: cue.start,
                end: cue.end,
                source: cue.source,
                text: '',
              );
              job.skipped++;
            } else {
              job.translated[idx] = Cue(
                start: cue.start,
                end: cue.end,
                source: cue.source,
                trace: translator is OpenRouterTranslator
                    ? translator.traceFor(cue.source, text)
                    : const {},
                text: text,
              );
            }
          }
          baseDone = job.translatedCount;
          job.done = baseDone;
          job.draft = job.buildDraft(allowPartial: true);
          job.updated = DateTime.now();
          BackgroundSubtitles.instance.update(
            job,
            active: true,
            fraction: job.fraction,
          );
          unawaited(_saveJob(job));
          notifyListeners();
        } finally {
          if (identical(job._translator, translator)) {
            job._translator = null;
            await translator.dispose();
          }
        }
      }

      if (!isCurrent()) return;

      final completed = job.buildDraft(allowPartial: false);
      if (completed == null) {
        throw StateError('Chưa dịch được câu nào. Bản cũ vẫn được giữ.');
      }
      job.draft = completed;
      job.paused = false;
      job.applied = false;
      job.appliedMask = null;
      job.error = completed.skipped > 0
          ? '${completed.skipped} câu không dịch được (bị từ chối hoặc thiếu), '
                'giữ nguyên bản cũ; các câu còn lại xem bên dưới.'
          : null;
      job.updated = DateTime.now();
      if (job.autoApply) await _autoApply(job, isCurrent);
      if (!isCurrent()) return;
      job.running = false;
      BackgroundSubtitles.instance.finish(job);
      KeepAwake.hold(job, false);
      unawaited(_saveJob(job));
      notifyListeners();
    } catch (e) {
      if (!isCurrent()) return;
      job.running = false;
      job.paused = true;
      job.draft = job.buildDraft(allowPartial: true);
      job.error = '$e';
      BackgroundSubtitles.instance.cancel(job);
      job.updated = DateTime.now();
      KeepAwake.hold(job, false);
      await _saveJob(job);
      notifyListeners();
    } finally {
      sharedClient?.close();
    }
  }

  Future<void> cancel(String videoId) async {
    final job = _jobs[videoId];
    if (job == null || !job.running) return;
    job._runVersion++;
    job.cancelled = true;
    job.running = false;
    job.paused = true;
    job.updated = DateTime.now();
    final t = job._translator;
    job._translator = null;
    if (t != null) unawaited(t.dispose());
    job.draft = job.buildDraft(allowPartial: true);
    BackgroundSubtitles.instance.cancel(job);
    KeepAwake.hold(job, false);
    final Future<void> disk;
    if (job.draft == null) {
      _jobs.remove(videoId);
      disk = _deleteJobFile(videoId);
    } else {
      disk = _saveJob(job);
    }
    notifyListeners();
    await disk;
  }

  /// Puts a finished [SubtitleRevisionJob.autoApply] job into the saved
  /// subtitles (and the running session, if any). The job keeps its mask
  /// so "Hoàn tác" in the revision sheet still restores the old lines.
  Future<void> _autoApply(
    SubtitleRevisionJob job,
    bool Function() isCurrent,
  ) async {
    try {
      final draft = job.draft;
      if (draft == null) return;
      final live = ActiveWork.find(job.videoId)?.session;
      final saved = await SubtitleStore.load(job.videoId);
      if (!isCurrent()) return;
      if (saved != null) {
        final result = draft.applyFlexible(
          job.videoId,
          List.of(live?.cues ?? saved.cues),
        );
        await SubtitleStore.save(saved.withCues(result.cues));
        if (!isCurrent()) return;
        live?.applyCues(result.cues);
        job.applied = true;
        job.appliedMask = result.appliedMask;
        return;
      }
      if (job.videoId.startsWith('file:')) {
        final item = VideoItem(File(job.videoId.substring(5)), false);
        final current = await VideoLibrary.loadCues(item);
        if (!isCurrent() || current.isEmpty) return;
        final result = draft.applyFlexible(job.videoId, current);
        await VideoLibrary.saveCues(
          item,
          result.cues,
          language: job.language,
          complete: true,
          imported: true,
        );
        if (!isCurrent()) return;
        live?.applyCues(result.cues);
        job.applied = true;
        job.appliedMask = result.appliedMask;
      }
    } catch (e) {
      if (!isCurrent()) return;
      job.error = 'Chưa tự áp dụng được bản dịch mới: $e';
      AppLog.e('dịch lại', 'Chưa tự áp dụng bản dịch mới: $e');
    }
  }

  CueRevisionApplyResult applyToCues(
    String videoId,
    List<Cue> currentCues, {
    bool undo = false,
  }) {
    final job = _jobs[videoId];
    final draft = job?.draft;
    if (job == null || draft == null) {
      throw StateError('Chưa có bản dịch mới để áp dụng.');
    }
    final result = draft.applyFlexible(
      videoId,
      currentCues,
      undo: undo,
      onlyMask: undo ? job.appliedMask : null,
    );
    job.applied = !undo;
    job.appliedMask = undo ? null : result.appliedMask;
    job.updated = DateTime.now();
    unawaited(_saveJob(job));
    notifyListeners();
    return result;
  }

  Future<void> dismiss(String videoId) async {
    final job = _jobs[videoId];
    if (job != null && job.running) await cancel(videoId);
    if (_jobs[videoId] != null && !identical(_jobs[videoId], job)) return;
    _jobs.remove(videoId);
    await _deleteJobFile(videoId);
    notifyListeners();
  }

  /// Restores saved partial revisions after an app restart or OS termination,
  /// respecting [autoStart] / [appSettings.autoCarryOn].
  Future<void> restore({
    bool? autoStart,
    RevisionTranslatorFactory? createTranslator,
    int batchSize = 15,
  }) async {
    final shouldAutoStart = autoStart ?? appSettings.autoCarryOn;
    final dir = await _dir();
    if (!await dir.exists()) return;
    await for (final entity in dir.list(followLinks: false)) {
      if (entity is! File || !entity.path.endsWith('.json')) continue;
      try {
        final raw = jsonDecode(await entity.readAsString());
        if (raw is! Map<String, Object?>) continue;
        final job = SubtitleRevisionJob.fromJson(raw);
        if (job == null) continue;
        if (_jobs.containsKey(job.videoId)) continue;
        final wasRunning = job.running;
        job.running = false;
        if (wasRunning && job.hasIncomplete) {
          job.paused = true;
        }
        _jobs[job.videoId] = job;
        if (wasRunning &&
            job.hasIncomplete &&
            shouldAutoStart &&
            (createTranslator != null ||
                appSettings.hasAiWorkKeys(
                  job.importedFile ? AiWork.imported : AiWork.revision,
                ))) {
          unawaited(
            retry(
              job.videoId,
              batchSize: batchSize,
              createTranslator: createTranslator,
            ),
          );
        }
      } catch (_) {}
    }
    notifyListeners();
  }

  @visibleForTesting
  Future<void> resetForTest() async {
    for (final job in _jobs.values.toList()) {
      job.cancelled = true;
      final t = job._translator;
      job._translator = null;
      if (t != null) await t.dispose();
      BackgroundSubtitles.instance.cancel(job);
      KeepAwake.hold(job, false);
    }
    _jobs.clear();
    await _diskQueue;
    notifyListeners();
  }
}
