import 'package:flutter/foundation.dart';

enum QuotaLevel { ok, warn80, warn90, full }

class QuotaExceeded implements Exception {
  const QuotaExceeded(this.needed, this.free);
  final int needed, free;
  @override
  String toString() =>
      'Không đủ chỗ trên Cloud: cần ${formatBytes(needed)}, '
      'chỉ còn ${formatBytes(free)} trong giới hạn';
}

String formatBytes(int bytes) {
  if (bytes >= 1000000000) {
    return '${(bytes / 1e9).toStringAsFixed(bytes >= 10e9 ? 1 : 2)} GB';
  }
  if (bytes >= 1000000) return '${(bytes / 1e6).toStringAsFixed(1)} MB';
  if (bytes >= 1000) return '${(bytes / 1e3).toStringAsFixed(0)} KB';
  return '$bytes B';
}

/// Keeps the bucket under the limit.
///
/// What R2 holds is measured (every object, thumbnails and metadata
/// included, plus the parts of uploads not finished yet). Uploads running
/// on this device hold their full size from the start, so several at once
/// cannot pass the limit together. A reservation is keyed by the upload's
/// id: once R2 has some of its parts, the larger of the two counts, never
/// both.
class StorageQuota extends ChangeNotifier {
  StorageQuota({required this.limit});

  /// Bytes never to go over.
  int limit;

  /// Bytes of finished objects in the bucket.
  int _objects = 0;

  /// Bytes of parts already on R2, by upload id.
  Map<String, int> _parts = const {};

  final _reserved = <String, int>{};
  DateTime? measuredAt;

  int get objects => _objects;
  bool get measured => measuredAt != null;

  /// What the bucket would hold if everything running finished.
  int get projected {
    var total = _objects;
    final ids = {..._parts.keys, ..._reserved.keys};
    for (final id in ids) {
      final a = _parts[id] ?? 0, b = _reserved[id] ?? 0;
      total += a > b ? a : b;
    }
    return total;
  }

  /// What is really stored now (finished objects and stored parts).
  int get used => _objects + _parts.values.fold(0, (a, b) => a + b);

  int get free => (limit - projected).clamp(0, limit);

  double get share => limit <= 0 ? 1 : projected / limit;

  QuotaLevel get level {
    final s = share;
    if (s >= 1) return QuotaLevel.full;
    if (s >= 0.9) return QuotaLevel.warn90;
    if (s >= 0.8) return QuotaLevel.warn80;
    return QuotaLevel.ok;
  }

  /// Fresh numbers from R2.
  void measure({required int objects, Map<String, int> parts = const {}}) {
    _objects = objects;
    _parts = Map.unmodifiable(parts);
    measuredAt = DateTime.now();
    notifyListeners();
  }

  bool fits(int bytes) => projected + bytes <= limit;

  /// Holds [bytes] for upload [id], or throws [QuotaExceeded].
  void reserve(String id, int bytes) {
    final before = _reserved.remove(id);
    if (!fits(bytes)) {
      if (before != null) _reserved[id] = before;
      throw QuotaExceeded(bytes, free);
    }
    _reserved[id] = bytes;
    notifyListeners();
  }

  /// The upload got its id on R2: the hold moves to it.
  void rename(String from, String to) {
    final v = _reserved.remove(from);
    if (v != null) _reserved[to] = v;
  }

  bool holds(String id) => _reserved.containsKey(id);

  void releaseReservation(String id) {
    _reserved.remove(id);
    notifyListeners();
  }

  /// The upload ended. When it finished, its bytes are now an object.
  void release(String id, {int stored = 0}) {
    _reserved.remove(id);
    if (stored > 0) _objects += stored;
    if (_parts.containsKey(id)) {
      _parts = Map.unmodifiable({..._parts}..remove(id));
    }
    notifyListeners();
  }

  /// Objects were deleted.
  void removed(int bytes) {
    _objects = (_objects - bytes).clamp(0, 1 << 62);
    notifyListeners();
  }
}
