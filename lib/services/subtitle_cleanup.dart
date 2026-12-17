import 'active_work.dart';
import 'retained_audio.dart';
import 'saved_library.dart';
import 'subtitle_store.dart';

/// Compares two subtitle summaries so the best one comes first:
/// 1. Most translated lines (`lines - untranslated`)
/// 2. Whole video listened (`isWholeVideo`)
/// 3. Most total lines (`lines`)
/// 4. Newest update (`updated`)
int compareBestSubtitle(SubsInfo a, SubsInfo b) {
  final byTranslated = (b.lines - b.untranslated).compareTo(
    a.lines - a.untranslated,
  );
  if (byTranslated != 0) return byTranslated;
  final byWhole = (b.isWholeVideo ? 1 : 0).compareTo(a.isWholeVideo ? 1 : 0);
  if (byWhole != 0) return byWhole;
  final byLines = b.lines.compareTo(a.lines);
  if (byLines != 0) return byLines;
  return b.updated.compareTo(a.updated);
}

bool _sameCleanableVideo(SubsInfo a, SubsInfo b) {
  if (differentMediaSource(a.source, b.source)) return false;
  final ta = titleKey(a.pageTitle);
  final tb = titleKey(b.pageTitle);
  if (ta.isNotEmpty && tb.isNotEmpty && ta != tb) return false;
  if (a.duration > 0 && b.duration > 0 && (a.duration - b.duration).abs() > 5) {
    return false;
  }
  return true;
}

class DuplicateSubtitleGroup {
  const DuplicateSubtitleGroup({required this.kept, required this.extras});

  final SubsInfo kept;
  final List<SubsInfo> extras;
}

class SubtitleCleanupPlan {
  const SubtitleCleanupPlan({
    required this.emptySubs,
    required this.duplicateGroups,
    required this.audioBytes,
    required this.runningIds,
  });

  final List<SubsInfo> emptySubs;
  final List<DuplicateSubtitleGroup> duplicateGroups;
  final Map<String, int> audioBytes;
  final Set<String> runningIds;

  List<SubsInfo> get duplicateExtras => [
    for (final g in duplicateGroups) ...g.extras,
  ];

  int get emptyCount => emptySubs.length;
  int get duplicateCount => duplicateExtras.length;
  int get keptCount => duplicateGroups.length;
  bool get hasWork => emptySubs.isNotEmpty || duplicateGroups.isNotEmpty;

  List<String> orphanAudioIds({
    bool includeEmpty = true,
    bool includeDuplicates = true,
  }) {
    final ids = <String>{
      if (includeEmpty)
        for (final s in emptySubs) s.id,
      if (includeDuplicates)
        for (final s in duplicateExtras) s.id,
    };
    return [
      for (final id in ids)
        if (!runningIds.contains(id) && (audioBytes[id] ?? 0) > 0) id,
    ];
  }

  int orphanAudioBytes({
    bool includeEmpty = true,
    bool includeDuplicates = true,
  }) => orphanAudioIds(
    includeEmpty: includeEmpty,
    includeDuplicates: includeDuplicates,
  ).fold<int>(0, (sum, id) => sum + (audioBytes[id] ?? 0));

  static SubtitleCleanupPlan build(
    List<SubsInfo> all, {
    Set<String>? runningIds,
    Map<String, int> audioBytes = const {},
  }) {
    final running = runningIds ?? {for (final w in ActiveWork.all.value) w.id};
    final emptySubs = [
      for (final s in all)
        if (s.lines == 0 && !running.contains(s.id)) s,
    ];
    final byPage = <String, List<SubsInfo>>{};
    for (final s in all) {
      if (s.lines <= 0) continue;
      byPage.putIfAbsent(SavedLibraryEntry.subtitleId(s), () => []).add(s);
    }
    final duplicateGroups = <DuplicateSubtitleGroup>[];
    for (final pageSubs in byPage.values) {
      if (pageSubs.length < 2) continue;
      final clusters = <List<SubsInfo>>[];
      for (final s in pageSubs) {
        var placed = false;
        for (final cluster in clusters) {
          if (cluster.every((other) => _sameCleanableVideo(s, other))) {
            cluster.add(s);
            placed = true;
            break;
          }
        }
        if (!placed) clusters.add([s]);
      }
      for (final cluster in clusters) {
        if (cluster.length < 2) continue;
        final sorted = List.of(cluster)..sort(compareBestSubtitle);
        final kept = sorted.first;
        final extras = [
          for (final s in sorted)
            if (s.id != kept.id && !running.contains(s.id)) s,
        ];
        if (extras.isNotEmpty) {
          duplicateGroups.add(
            DuplicateSubtitleGroup(kept: kept, extras: extras),
          );
        }
      }
    }
    return SubtitleCleanupPlan(
      emptySubs: emptySubs,
      duplicateGroups: duplicateGroups,
      audioBytes: audioBytes,
      runningIds: running,
    );
  }
}

class SubtitleCleanupResult {
  const SubtitleCleanupResult({
    required this.deletedSubs,
    required this.deletedAudio,
    required this.deletedBytes,
  });

  final int deletedSubs;
  final int deletedAudio;
  final int deletedBytes;
}

Future<SubtitleCleanupResult> executeSubtitleCleanup(
  SubtitleCleanupPlan plan, {
  bool deleteEmpty = true,
  bool deleteDuplicates = true,
  bool deleteOrphanAudio = false,
  Future<void> Function(String id)? deleteSub,
  Future<void> Function(String id)? deleteAudio,
}) async {
  final subIds = <String>{
    if (deleteEmpty)
      for (final s in plan.emptySubs) s.id,
    if (deleteDuplicates)
      for (final s in plan.duplicateExtras) s.id,
  };
  final removeSub = deleteSub ?? SubtitleStore.delete;
  for (final id in subIds) {
    if (plan.runningIds.contains(id)) continue;
    await removeSub(id);
  }
  var deletedAudio = 0;
  var deletedBytes = 0;
  if (deleteOrphanAudio) {
    final audioIds = plan.orphanAudioIds(
      includeEmpty: deleteEmpty,
      includeDuplicates: deleteDuplicates,
    );
    final removeAudio =
        deleteAudio ?? RetainedAudioStore.instance.deleteConfirmed;
    for (final id in audioIds) {
      await removeAudio(id);
      deletedAudio++;
      deletedBytes += plan.audioBytes[id] ?? 0;
    }
  }
  return SubtitleCleanupResult(
    deletedSubs: subIds.length,
    deletedAudio: deletedAudio,
    deletedBytes: deletedBytes,
  );
}
