import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../app_log.dart';
import '../transfer/downloads.dart';
import 'cloud_library.dart';
import 'cloud_upload.dart';
import 'media_optimization.dart';
import 'media_probe.dart';
import 'r2_client.dart';
import 'r2_usage.dart';
import 'storage_quota.dart';

class CloudOptimizer {
  CloudOptimizer(this.library);
  final CloudLibrary library;

  /// Stages a verified video, then atomically replaces the original key.
  Future<String> optimize(
    CloudVideo video,
    UploadMode mode, {
    required void Function(String status) progress,
  }) async {
    if (mode == UploadMode.original) return 'Giữ nguyên file';
    await library.load();
    final client = library.client();
    final config = library.settings.config;
    final original = await client.head(video.key);
    if (original.size <= 0 || original.etag.isEmpty) {
      throw const R2Error('Không xác nhận được video gốc trên R2');
    }
    if ({
      '.mp4',
      '.m4v',
      '.mov',
    }.contains(p.extension(video.key).toLowerCase())) {
      final prefix = await client.readPrefix(video.key);
      if (mode == UploadMode.faststart && moovInPrefix(prefix.bytes) == true) {
        return 'Chỉ mục đã ở đầu file';
      }
    }

    final temp = await getTemporaryDirectory();
    if (!await hasTemporarySpace(temp, original.size * 2 + 16 * 1024 * 1024)) {
      throw const R2Error('Không đủ chỗ để tải và tối ưu video');
    }
    final work = await temp.createTemp('vsub-opt-');
    try {
      progress('Đang tải bản gốc về máy');
      final download = await Downloads.forProcessing(
        dir: work,
        source: video.page,
        resolve: (_) async {
          R2Usage.instance.count(R2OpClass.b);
          return client.presignGet(
            video.key,
            expires: const Duration(hours: 6),
          );
        },
        total: original.size,
        etag: original.etag,
        name: video.name,
        progress: (task) => progress(
          'Đang tải về · ${formatBytes(task.received)} / ${formatBytes(original.size)}',
        ),
      );
      if (await download.length() != original.size) {
        throw const R2Error(
          'Kích thước video tải về không khớp bản gốc trên R2',
        );
      }
      final input = await download.rename(
        p.join(work.path, 'input${p.extension(video.key)}'),
      );
      final before = await MediaProbe.info(input.path, keyframes: true);
      if (before == null || before.duration <= 0) {
        throw const R2Error('FFprobe không đọc được video gốc');
      }
      if (mode == UploadMode.faststart && before.faststart == true) {
        return 'Chỉ mục đã ở đầu file';
      }
      final gap = before.keyframeGap;
      progress(
        gap != null && gap > 4 && !mode.compresses
            ? 'Đang chuyển chỉ mục · keyframe ${gap.toStringAsFixed(1)} giây, có thể chọn nén để tua nhanh hơn'
            : 'Đang tối ưu · ${mode.label}',
      );
      final output = File(
        p.join(
          work.path,
          mode.compresses
              ? 'optimized.mp4'
              : 'optimized${p.extension(input.path)}',
        ),
      );
      final info = await MediaOptimization.prepare(
        input,
        output,
        mode,
        info: before,
        checkKeyframes: true,
      );
      if (info == null) {
        throw const R2Error('Không tạo được bản tối ưu đạt kiểm tra');
      }
      final size = await output.length();
      await library.refreshQuota();
      if (!identical(config, library.settings.config)) {
        throw const R2Error('Cài đặt R2 đã thay đổi');
      }
      await stageAndReplace(
        original: original,
        file: output,
        client: client,
        progress: progress,
      );
      await _saveDetails(client, video, info, size);
      return '${formatBytes(original.size)} → ${formatBytes(size)}';
    } finally {
      try {
        await work.delete(recursive: true);
      } catch (_) {
        AppLog.e('cloud', 'Chưa xoá được thư mục tối ưu tạm');
      }
      await R2Usage.instance.save();
    }
  }

  /// Requires a fresh quota measurement. Each stage up to the conditional
  /// copy leaves the original object untouched.
  Future<void> stageAndReplace({
    required R2Object original,
    required File file,
    required R2Client client,
    required void Function(String status) progress,
  }) async {
    final size = await file.length();
    if (size <= 0 || size >= 5 * 1024 * 1024 * 1024) {
      throw const R2Error('Bản tối ưu vượt giới hạn sao chép R2 hoặc rỗng');
    }
    final key = '_vsub_optimization/${newCloudId()}${p.extension(file.path)}';
    var reserved = key;
    library.quota.reserve(reserved, size + max(0, size - original.size));
    String? upload;
    var committed = false;
    var deleted = false;
    var aborted = true;
    try {
      final type = contentTypeFor(file.path);
      progress('Đang tải bản tối ưu · ${formatBytes(size)}');
      if (size <= kSinglePutLimit) {
        await client.putFile(key, file, contentType: type);
      } else {
        upload = await client.createUpload(key, contentType: type);
        aborted = false;
        library.keepUploads.add(upload);
        library.quota.rename(reserved, upload);
        reserved = upload;
        final parts = <R2Part>[];
        for (var start = 0; start < size; start += kPartSize) {
          final length = min(kPartSize, size - start);
          final number = parts.length + 1;
          final etag = await client.uploadPart(
            key,
            upload,
            number,
            file,
            start,
            length,
          );
          parts.add(R2Part(number: number, etag: etag, size: length));
          progress(
            'Đang tải bản tối ưu · ${formatBytes(start + length)} / ${formatBytes(size)}',
          );
        }
        await client.completeUpload(key, upload, parts);
        aborted = true;
      }
      final staged = await client.head(key);
      if (staged.size != size || staged.etag.isEmpty) {
        throw const R2Error('Kích thước bản tạm trên R2 không khớp');
      }
      progress('Đang thay video đã kiểm tra trên R2');
      await client.replaceFrom(
        original.key,
        staged,
        originalEtag: original.etag,
      );
      committed = true;
    } finally {
      if (upload != null) {
        if (!aborted) {
          try {
            await client.abortUpload(key, upload);
            aborted = true;
          } catch (_) {
            AppLog.e('cloud', 'R2 chưa xác nhận huỷ các phần tối ưu');
          }
        }
        library.keepUploads.remove(upload);
      }
      try {
        await client.delete(key);
        deleted = true;
      } catch (_) {
        AppLog.e('cloud', 'R2 chưa xác nhận xoá bản tối ưu tạm');
      }
      if (aborted) {
        library.quota.release(reserved, stored: deleted ? 0 : size);
      } else {
        library.quota.releaseReservation(reserved);
        // The exact size of abandoned parts will be measured at the next refresh.
        library.quota.release(key, stored: size);
      }
      if (committed) {
        if (size < original.size) library.quota.removed(original.size - size);
        if (size > original.size) {
          library.quota.release(key, stored: size - original.size);
        }
      }
    }
  }

  Future<void> _saveDetails(
    R2Client client,
    CloudVideo video,
    MediaInfo info,
    int size,
  ) async {
    try {
      final latest = library.byKey(video.key) ?? video;
      if (latest.metaEtag.isNotEmpty || latest.name == p.basename(latest.key)) {
        await client.putBytes(
          latest.metaKey,
          utf8.encode(
            jsonEncode(
              CloudVideo.meta(
                name: latest.name,
                size: size,
                info: info,
                created: latest.created ?? DateTime.now(),
                speed: latest.speed,
              ),
            ),
          ),
          contentType: 'application/json',
          conditions: latest.metaEtag.isEmpty
              ? const {'if-none-match': '*'}
              : {'if-match': latest.metaEtag},
        );
      }
      await library.added(
        CloudVideo(
          id: latest.id,
          key: latest.key,
          name: latest.name,
          size: size,
          storedBytes: max(0, latest.storedBytes - latest.size) + size,
          created: latest.created,
          info: info,
          hasThumb: latest.hasThumb,
          metaEtag: latest.metaEtag,
          speed: latest.speed,
        ),
      );
    } catch (_) {
      AppLog.i(
        'cloud',
        'Video đã thay trên R2, thông tin phụ cần cập nhật lại',
      );
    }
  }
}
