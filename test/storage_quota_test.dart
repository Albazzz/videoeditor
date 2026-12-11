import 'package:flutter_test/flutter_test.dart';
import 'package:video/services/cloud/storage_quota.dart';

const gb = 1000000000;

void main() {
  test('uploads running together cannot pass the limit', () {
    final q = StorageQuota(limit: 9 * gb)..measure(objects: 7 * gb);
    q.reserve('a', gb);
    expect(
      () => q.reserve('b', (gb * 1.5).round()),
      throwsA(isA<QuotaExceeded>()),
    );
    q.reserve('c', gb);
    expect(q.projected, 9 * gb);
    expect(q.level, QuotaLevel.full);
    expect(() => q.reserve('d', 1), throwsA(isA<QuotaExceeded>()));
  });

  test('a single file larger than what is left is refused', () {
    final q = StorageQuota(limit: 9 * gb)..measure(objects: 8 * gb);
    expect(q.fits(2 * gb), isFalse);
    expect(() => q.reserve('x', 2 * gb), throwsA(isA<QuotaExceeded>()));
    expect(q.projected, 8 * gb);
  });

  test('parts already on R2 and the hold are not counted twice', () {
    final q = StorageQuota(limit: 9 * gb)..measure(objects: 2 * gb);
    q.reserve('local', 3 * gb);
    q.rename('local', 'up1');
    q.measure(objects: 2 * gb, parts: {'up1': gb, 'other': gb});
    // up1 counts its 3 GB hold, other device's unfinished upload its 1 GB.
    expect(q.projected, 6 * gb);
    expect(q.used, 4 * gb);
    q.release('up1', stored: 3 * gb);
    expect(q.projected, 6 * gb);
    expect(q.holds('up1'), isFalse);
  });

  test('deleting frees space and warnings follow the share', () {
    final q = StorageQuota(limit: 10 * gb)..measure(objects: 8 * gb);
    expect(q.level, QuotaLevel.warn80);
    q.reserve('a', gb);
    expect(q.level, QuotaLevel.warn90);
    q.release('a');
    q.removed(5 * gb);
    expect(q.projected, 3 * gb);
    expect(q.level, QuotaLevel.ok);
    q.removed(10 * gb);
    expect(q.objects, 0);
  });

  test('a failed reservation keeps the earlier hold', () {
    final q = StorageQuota(limit: 9 * gb)..measure(objects: 0);
    q.reserve('a', 5 * gb);
    expect(() => q.reserve('a', 10 * gb), throwsA(isA<QuotaExceeded>()));
    expect(q.projected, 5 * gb);
  });

  test('sizes read in decimal units like the limit', () {
    expect(formatBytes(6500000000), '6.50 GB');
    expect(formatBytes(350000000), '350.0 MB');
  });
}
