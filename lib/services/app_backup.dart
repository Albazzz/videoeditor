import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'app_log.dart';
import 'app_settings.dart';
import 'bookmarks.dart';
import 'cloud/r2_config.dart';
import 'pc_link.dart';
import 'retained_audio.dart';
import 'subtitle_store.dart';

class BackupEstimate {
  const BackupEstimate({
    required this.coreBytes,
    required this.mediaBytes,
    required this.audioBytes,
  });

  final int coreBytes;
  final int mediaBytes;
  final int audioBytes;
}

class BackupResult {
  const BackupResult({
    required this.file,
    required this.fileCount,
    required this.bytes,
  });

  final File file;
  final int fileCount;
  final int bytes;
}

class RestoreResult {
  const RestoreResult({
    required this.restoredFiles,
    required this.prefsCount,
    required this.secretsCount,
    required this.createdAt,
  });

  final int restoredFiles;
  final int prefsCount;
  final int secretsCount;
  final DateTime? createdAt;
}

typedef BackupProgressCallback = void Function(int done, int total, String label);

abstract class BackupSecretStore {
  Future<Map<String, String>> readAllKnown(List<String> keys);
  Future<void> write(String key, String value);
}

class _FlutterBackupSecretStore implements BackupSecretStore {
  const _FlutterBackupSecretStore();
  static const _secure = FlutterSecureStorage();

  @override
  Future<Map<String, String>> readAllKnown(List<String> keys) async {
    final out = <String, String>{};
    try {
      final all = await _secure.readAll();
      for (final e in all.entries) {
        if (e.value.isNotEmpty) out[e.key] = e.value;
      }
    } catch (_) {}
    for (final k in keys) {
      if (out.containsKey(k)) continue;
      try {
        final v = await _secure.read(key: k);
        if (v != null && v.isNotEmpty) out[k] = v;
      } catch (_) {}
    }
    return out;
  }

  @override
  Future<void> write(String key, String value) =>
      _secure.write(key: key, value: value);
}

/// Full local backup & restore (.zip in Documents/backups/) streamed in small
/// chunks so large videos & vaults never cause iOS Out-Of-Memory jetsam crashes.
class AppBackup {
  AppBackup({
    Future<Directory> Function()? supportDir,
    Future<Directory> Function()? docsDir,
    BackupSecretStore? secrets,
    this.onAfterRestore,
  }) : _supportDir = supportDir ?? getApplicationSupportDirectory,
       _docsDir = docsDir ?? getApplicationDocumentsDirectory,
       _secrets = secrets ?? const _FlutterBackupSecretStore();

  static final instance = AppBackup();

  final Future<Directory> Function() _supportDir;
  final Future<Directory> Function() _docsDir;
  final BackupSecretStore _secrets;
  final Future<void> Function()? onAfterRestore;

  static const knownSecretKeys = <String>[
    'openrouter_key',
    'openrouter_extra_keys',
    'vercel_key',
    'vercel_extra_keys',
    'summary_key',
    'r2AccountId',
    'r2AccessKeyId',
    'r2SecretAccessKey',
    'r2Bucket',
    'pcCode',
    'queueCipher',
    'key_app',
    'key_vault',
    'vault_uses_same_key',
    'ask_key_on_open',
  ];

  static const _coreSupportDirs = <String>[
    'subs',
    'thumbs',
    'browsing_history',
    'page_translations',
    'cloud',
  ];

  static const _coreSupportFiles = <String>[
    'pc_queue.json',
    'translation_reports.jsonl',
  ];

  static const _coreDocsDirs = <String>[
    'subs',
    'subtitle_revisions',
  ];

  static const _mediaSupportDirs = <String>['vault'];
  static const _mediaDocsDirs = <String>['videos'];
  static const _audioSupportDirs = <String>['retained_audio'];

  Future<int> _dirBytes(Directory dir) async {
    if (!await dir.exists()) return 0;
    var total = 0;
    await for (final entity in dir.list(recursive: true, followLinks: false)) {
      if (entity is File) {
        try {
          total += await entity.length();
        } catch (_) {}
      }
    }
    return total;
  }

  Future<BackupEstimate> estimate() async {
    final support = await _supportDir();
    final docs = await _docsDir();
    var core = 0;
    for (final name in _coreSupportDirs) {
      core += await _dirBytes(Directory(p.join(support.path, name)));
    }
    for (final name in _coreSupportFiles) {
      final f = File(p.join(support.path, name));
      if (await f.exists()) core += await f.length();
    }
    for (final name in _coreDocsDirs) {
      core += await _dirBytes(Directory(p.join(docs.path, name)));
    }

    var media = 0;
    for (final name in _mediaSupportDirs) {
      media += await _dirBytes(Directory(p.join(support.path, name)));
    }
    for (final name in _mediaDocsDirs) {
      media += await _dirBytes(Directory(p.join(docs.path, name)));
    }

    var audio = 0;
    for (final name in _audioSupportDirs) {
      audio += await _dirBytes(Directory(p.join(support.path, name)));
    }
    return BackupEstimate(
      coreBytes: core,
      mediaBytes: media,
      audioBytes: audio,
    );
  }

  Future<List<({File file, String archivePath})>> _collectEntries({
    required Directory support,
    required Directory docs,
    required bool includeMedia,
    required bool includeAudio,
  }) async {
    final items = <({File file, String archivePath})>[];

    Future<void> addDir(Directory dir, String archivePrefix) async {
      if (!await dir.exists()) return;
      await for (final entity in dir.list(
        recursive: true,
        followLinks: false,
      )) {
        if (entity is! File) continue;
        final base = p.basename(entity.path);
        if (base.endsWith('.tmp') || base.startsWith('.DS_Store')) continue;
        final rel = p
            .relative(entity.path, from: dir.path)
            .replaceAll('\\', '/');
        items.add((file: entity, archivePath: '$archivePrefix/$rel'));
      }
    }

    Future<void> addFile(File file, String archivePath) async {
      if (await file.exists()) {
        items.add((file: file, archivePath: archivePath));
      }
    }

    for (final name in _coreSupportDirs) {
      await addDir(Directory(p.join(support.path, name)), 'support/$name');
    }
    for (final name in _coreSupportFiles) {
      await addFile(File(p.join(support.path, name)), 'support/$name');
    }
    for (final name in _coreDocsDirs) {
      await addDir(Directory(p.join(docs.path, name)), 'documents/$name');
    }

    if (includeMedia) {
      for (final name in _mediaSupportDirs) {
        await addDir(Directory(p.join(support.path, name)), 'support/$name');
      }
      for (final name in _mediaDocsDirs) {
        await addDir(Directory(p.join(docs.path, name)), 'documents/$name');
      }
    }

    if (includeAudio) {
      for (final name in _audioSupportDirs) {
        await addDir(Directory(p.join(support.path, name)), 'support/$name');
      }
    }

    return items;
  }

  Future<BackupResult> createBackup({
    bool includeMedia = false,
    bool includeAudio = false,
    bool includeSecrets = true,
    File? outputFile,
    BackupProgressCallback? onProgress,
  }) async {
    final support = await _supportDir();
    final docs = await _docsDir();
    final now = DateTime.now();

    final target =
        outputFile ??
        await () async {
          final dir = await Directory(p.join(docs.path, 'backups')).create(
            recursive: true,
          );
          String two(int n) => n.toString().padLeft(2, '0');
          final stamp =
              '${now.year}${two(now.month)}${two(now.day)}_'
              '${two(now.hour)}${two(now.minute)}${two(now.second)}';
          return File(p.join(dir.path, 'video_sub_backup_$stamp.zip'));
        }();
    await target.parent.create(recursive: true);

    final diskEntries = await _collectEntries(
      support: support,
      docs: docs,
      includeMedia: includeMedia,
      includeAudio: includeAudio,
    );

    final prefs = await SharedPreferences.getInstance();
    final prefsMap = <String, Object?>{};
    for (final key in prefs.getKeys()) {
      final val = prefs.get(key);
      if (val is bool) {
        prefsMap[key] = {'t': 'bool', 'v': val};
      } else if (val is int) {
        prefsMap[key] = {'t': 'int', 'v': val};
      } else if (val is double) {
        prefsMap[key] = {'t': 'double', 'v': val};
      } else if (val is String) {
        prefsMap[key] = {'t': 'string', 'v': val};
      } else if (val is List<String>) {
        prefsMap[key] = {'t': 'list', 'v': val};
      } else if (val is List) {
        prefsMap[key] = {'t': 'list', 'v': [for (final e in val) '$e']};
      }
    }

    final secrets = includeSecrets
        ? await _secrets.readAllKnown(knownSecretKeys)
        : const <String, String>{};
    final hasSecrets = secrets.isNotEmpty;
    final totalSteps = diskEntries.length + 2 + (hasSecrets ? 1 : 0);

    final tmp = File('${target.path}.tmp');
    final writer = await _StreamingZipWriter.open(tmp);
    var fileCount = 0;

    try {
      for (var i = 0; i < diskEntries.length; i++) {
        final item = diskEntries[i];
        onProgress?.call(
          i,
          totalSteps,
          p.basename(item.file.path),
        );
        await writer.addFileStreamed(item.archivePath, item.file);
        fileCount++;
      }

      onProgress?.call(fileCount, totalSteps, 'prefs.json');
      await writer.addBytes(
        'prefs.json',
        Uint8List.fromList(utf8.encode(jsonEncode(prefsMap))),
      );
      fileCount++;

      if (hasSecrets) {
        onProgress?.call(fileCount, totalSteps, 'secure.json');
        await writer.addBytes(
          'secure.json',
          Uint8List.fromList(utf8.encode(jsonEncode(secrets))),
        );
        fileCount++;
      }

      onProgress?.call(fileCount, totalSteps, 'manifest.json');
      await writer.addBytes(
        'manifest.json',
        Uint8List.fromList(
          utf8.encode(
            jsonEncode({
              'version': 1,
              'app': 'video_sub',
              'createdAt': now.toUtc().toIso8601String(),
              'includesMedia': includeMedia,
              'includesAudio': includeAudio,
              'includesSecrets': hasSecrets,
              'fileCount': fileCount,
            }),
          ),
        ),
      );
      fileCount++;

      await writer.finish();
    } catch (e) {
      await writer.abort();
      if (await tmp.exists()) {
        try {
          await tmp.delete();
        } catch (_) {}
      }
      rethrow;
    }

    if (await target.exists()) await target.delete();
    await tmp.rename(target.path);
    onProgress?.call(totalSteps, totalSteps, p.basename(target.path));
    return BackupResult(
      file: target,
      fileCount: fileCount,
      bytes: await target.length(),
    );
  }

  Future<RestoreResult> restoreFromFile(
    File backupFile, {
    bool restoreSecrets = true,
    BackupProgressCallback? onProgress,
  }) async {
    if (!await backupFile.exists()) {
      throw const FormatException('Không tìm thấy file sao lưu');
    }
    final reader = await _StreamingZipReader.open(backupFile);
    try {
      final manifestBytes = await reader.readSmallEntry('manifest.json');
      if (manifestBytes == null) {
        throw const FormatException(
          'File sao lưu không hợp lệ (thiếu manifest.json)',
        );
      }
      final manifest = jsonDecode(utf8.decode(manifestBytes));
      if (manifest is! Map || manifest['app'] != 'video_sub') {
        throw const FormatException(
          'File này không phải bản sao lưu của Video Sub',
        );
      }
      final createdAt = DateTime.tryParse('${manifest['createdAt'] ?? ''}');

      final support = await _supportDir();
      final docs = await _docsDir();
      final entries = reader.entries;
      var restoredFiles = 0;

      for (var i = 0; i < entries.length; i++) {
        final entry = entries[i];
        final path = entry.name;
        if (!_isSafeArchivePath(path)) continue;
        String? targetPath;
        if (path.startsWith('support/')) {
          final sub = path.substring('support/'.length);
          targetPath = p.join(support.path, sub);
          if (!p.isWithin(support.path, targetPath)) continue;
        } else if (path.startsWith('documents/')) {
          final sub = path.substring('documents/'.length);
          targetPath = p.join(docs.path, sub);
          if (!p.isWithin(docs.path, targetPath)) continue;
        }
        if (targetPath == null) continue;
        onProgress?.call(i, entries.length, p.basename(path));
        final out = File(targetPath);
        await out.parent.create(recursive: true);
        await reader.extractToFile(entry, out);
        restoredFiles++;
      }

      var prefsCount = 0;
      final prefsBytes = await reader.readSmallEntry('prefs.json');
      if (prefsBytes != null) {
        final prefsMap = jsonDecode(utf8.decode(prefsBytes));
        if (prefsMap is Map) {
          final prefs = await SharedPreferences.getInstance();
          for (final entry in prefsMap.entries) {
            final key = '${entry.key}';
            final spec = entry.value;
            if (spec is! Map) continue;
            final type = '${spec['t']}';
            final val = spec['v'];
            switch (type) {
              case 'bool' when val is bool:
                await prefs.setBool(key, val);
                prefsCount++;
              case 'int' when val is num:
                await prefs.setInt(key, val.toInt());
                prefsCount++;
              case 'double' when val is num:
                await prefs.setDouble(key, val.toDouble());
                prefsCount++;
              case 'string' when val is String:
                await prefs.setString(key, val);
                prefsCount++;
              case 'list' when val is List:
                await prefs.setStringList(key, [for (final s in val) '$s']);
                prefsCount++;
            }
          }
        }
      }

      var secretsCount = 0;
      final secretBytes = await reader.readSmallEntry('secure.json');
      if (restoreSecrets && secretBytes != null) {
        final secretMap = jsonDecode(utf8.decode(secretBytes));
        if (secretMap is Map) {
          for (final entry in secretMap.entries) {
            final k = '${entry.key}';
            final v = '${entry.value}';
            if (k.isEmpty || v.isEmpty) continue;
            await _secrets.write(k, v);
            secretsCount++;
          }
        }
      }

      await _reloadAppState();
      onProgress?.call(entries.length, entries.length, 'Hoàn tất');
      AppLog.i(
        'sao lưu',
        'Đã khôi phục $restoredFiles file, $prefsCount cài đặt, $secretsCount key',
      );
      return RestoreResult(
        restoredFiles: restoredFiles,
        prefsCount: prefsCount,
        secretsCount: secretsCount,
        createdAt: createdAt,
      );
    } finally {
      await reader.close();
    }
  }

  Future<void> _reloadAppState() async {
    SubtitleStore.changes.value++;
    RetainedAudioStore.changes.value++;
    Bookmarks.invalidateCache();
    await appSettings.load();
    await R2Settings.instance.load(force: true);
    await PcLink.instance.load(force: true);
    await onAfterRestore?.call();
  }

  static bool _isSafeArchivePath(String raw) {
    if (raw.isEmpty || raw.startsWith('/') || raw.startsWith('\\')) return false;
    if (raw.contains('\\') || raw.contains(':') || raw.contains('\x00')) {
      return false;
    }
    final parts = raw.split('/');
    for (final seg in parts) {
      if (seg.isEmpty || seg == '.' || seg == '..') return false;
    }
    return true;
  }
}

const int _kStreamThresholdBytes = 2 * 1024 * 1024;
const int _kChunkSize = 512 * 1024;

bool _skipCompression(String name) {
  final lower = name.toLowerCase();
  const skipExt = [
    '.mp4',
    '.mov',
    '.mkv',
    '.m4v',
    '.webm',
    '.avi',
    '.ts',
    '.jpg',
    '.jpeg',
    '.png',
    '.webp',
    '.wav',
    '.aac',
    '.mp3',
    '.jsonz',
    '.zip',
  ];
  return skipExt.any(lower.endsWith);
}

final List<int> _crcTable = List<int>.generate(256, (n) {
  var c = n;
  for (var k = 0; k < 8; k++) {
    c = (c & 1) != 0 ? (0xedb88320 ^ (c >>> 1)) : (c >>> 1);
  }
  return c;
});

int _crc32Update(int crc, List<int> bytes) {
  var c = crc;
  for (var i = 0; i < bytes.length; i++) {
    c = _crcTable[(c ^ bytes[i]) & 0xff] ^ (c >>> 8);
  }
  return c;
}

int _crc32(List<int> bytes) =>
    (_crc32Update(0xffffffff, bytes) ^ 0xffffffff) & 0xffffffff;

class _ZipRecord {
  const _ZipRecord({
    required this.nameBytes,
    required this.method,
    required this.crc,
    required this.compressedSize,
    required this.uncompressedSize,
    required this.localOffset,
  });

  final Uint8List nameBytes;
  final int method;
  final int crc;
  final int compressedSize;
  final int uncompressedSize;
  final int localOffset;
}

/// Streams ZIP entries directly onto a temporary file on disk using constant
/// memory (<= a few MB regardless of total backup size).
class _StreamingZipWriter {
  _StreamingZipWriter._(this._raf);

  final RandomAccessFile _raf;
  final _records = <_ZipRecord>[];
  int _written = 0;
  bool _closed = false;
  static final _deflate = ZLibCodec(raw: true, level: 6);

  static Future<_StreamingZipWriter> open(File target) async {
    final raf = await target.open(mode: FileMode.write);
    return _StreamingZipWriter._(raf);
  }

  Future<void> _writeBytes(List<int> data) async {
    await _raf.writeFrom(data);
    _written += data.length;
  }

  Future<void> addBytes(String name, Uint8List data) async {
    final nameBytes = Uint8List.fromList(utf8.encode(name));
    final crc = _crc32(data);
    var method = 0;
    var payload = data;
    if (data.length > 64 && !_skipCompression(name)) {
      final deflated = Uint8List.fromList(_deflate.encode(data));
      if (deflated.length < data.length) {
        method = 8;
        payload = deflated;
      }
    }

    final localOffset = _written;
    await _writeBytes(
      _localHeader(
        nameBytes: nameBytes,
        method: method,
        crc: crc,
        compSize: payload.length,
        uncompSize: data.length,
      ),
    );
    await _writeBytes(nameBytes);
    await _writeBytes(payload);

    _records.add(
      _ZipRecord(
        nameBytes: nameBytes,
        method: method,
        crc: crc,
        compressedSize: payload.length,
        uncompressedSize: data.length,
        localOffset: localOffset,
      ),
    );
  }

  Future<void> addFileStreamed(String name, File source) async {
    final size = await source.length();
    if (size <= _kStreamThresholdBytes) {
      final bytes = await source.readAsBytes();
      await addBytes(name, bytes);
      return;
    }

    // Pass 1: stream chunks to compute CRC-32 & exact byte length (~512 KB RAM).
    var crcState = 0xffffffff;
    var actualSize = 0;
    final reader = await source.open(mode: FileMode.read);
    try {
      while (true) {
        final chunk = await reader.read(_kChunkSize);
        if (chunk.isEmpty) break;
        crcState = _crc32Update(crcState, chunk);
        actualSize += chunk.length;
      }
    } finally {
      await reader.close();
    }
    final crc = (crcState ^ 0xffffffff) & 0xffffffff;

    final nameBytes = Uint8List.fromList(utf8.encode(name));
    final localOffset = _written;
    await _writeBytes(
      _localHeader(
        nameBytes: nameBytes,
        method: 0,
        crc: crc,
        compSize: actualSize,
        uncompSize: actualSize,
      ),
    );
    await _writeBytes(nameBytes);

    // Pass 2: stream raw bytes straight to the output ZIP file.
    final streamer = await source.open(mode: FileMode.read);
    try {
      var remaining = actualSize;
      while (remaining > 0) {
        final toRead = remaining < _kChunkSize ? remaining : _kChunkSize;
        final chunk = await streamer.read(toRead);
        if (chunk.isEmpty) {
          throw StateError('File bị rút ngắn khi đang sao lưu: $name');
        }
        await _writeBytes(chunk);
        remaining -= chunk.length;
      }
    } finally {
      await streamer.close();
    }

    _records.add(
      _ZipRecord(
        nameBytes: nameBytes,
        method: 0,
        crc: crc,
        compressedSize: actualSize,
        uncompressedSize: actualSize,
        localOffset: localOffset,
      ),
    );
  }

  static Uint8List _localHeader({
    required Uint8List nameBytes,
    required int method,
    required int crc,
    required int compSize,
    required int uncompSize,
  }) {
    final needZip64 = compSize > 0xffffffff || uncompSize > 0xffffffff;
    final extraLen = needZip64 ? 20 : 0;
    final h = ByteData(30 + extraLen);
    h.setUint32(0, 0x04034b50, Endian.little);
    h.setUint16(4, needZip64 ? 45 : 20, Endian.little);
    h.setUint16(6, 0x0800, Endian.little);
    h.setUint16(8, method, Endian.little);
    h.setUint16(10, 0, Endian.little);
    h.setUint16(12, 0x5421, Endian.little);
    h.setUint32(14, crc, Endian.little);
    h.setUint32(18, needZip64 ? 0xffffffff : compSize, Endian.little);
    h.setUint32(22, needZip64 ? 0xffffffff : uncompSize, Endian.little);
    h.setUint16(26, nameBytes.length, Endian.little);
    h.setUint16(28, extraLen, Endian.little);
    if (needZip64) {
      h.setUint16(30, 0x0001, Endian.little);
      h.setUint16(32, 16, Endian.little);
      h.setUint64(34, uncompSize, Endian.little);
      h.setUint64(42, compSize, Endian.little);
    }
    return h.buffer.asUint8List();
  }

  Future<void> finish() async {
    if (_closed) return;
    final centralStart = _written;
    for (final r in _records) {
      final zip64Fields = <int>[
        if (r.uncompressedSize > 0xffffffff) r.uncompressedSize,
        if (r.compressedSize > 0xffffffff) r.compressedSize,
        if (r.localOffset > 0xffffffff) r.localOffset,
      ];
      final extraLen = zip64Fields.isEmpty ? 0 : 4 + zip64Fields.length * 8;
      final cd = ByteData(46 + extraLen);
      cd.setUint32(0, 0x02014b50, Endian.little);
      cd.setUint16(4, extraLen > 0 ? 45 : 20, Endian.little);
      cd.setUint16(6, extraLen > 0 ? 45 : 20, Endian.little);
      cd.setUint16(8, 0x0800, Endian.little);
      cd.setUint16(10, r.method, Endian.little);
      cd.setUint16(12, 0, Endian.little);
      cd.setUint16(14, 0x5421, Endian.little);
      cd.setUint32(16, r.crc, Endian.little);
      cd.setUint32(
        20,
        r.compressedSize > 0xffffffff ? 0xffffffff : r.compressedSize,
        Endian.little,
      );
      cd.setUint32(
        24,
        r.uncompressedSize > 0xffffffff ? 0xffffffff : r.uncompressedSize,
        Endian.little,
      );
      cd.setUint16(28, r.nameBytes.length, Endian.little);
      cd.setUint16(30, extraLen, Endian.little);
      cd.setUint16(32, 0, Endian.little);
      cd.setUint16(34, 0, Endian.little);
      cd.setUint16(36, 0, Endian.little);
      cd.setUint32(38, 0, Endian.little);
      cd.setUint32(
        42,
        r.localOffset > 0xffffffff ? 0xffffffff : r.localOffset,
        Endian.little,
      );
      if (extraLen > 0) {
        cd.setUint16(46, 0x0001, Endian.little);
        cd.setUint16(48, zip64Fields.length * 8, Endian.little);
        for (var i = 0; i < zip64Fields.length; i++) {
          cd.setUint64(50 + i * 8, zip64Fields[i], Endian.little);
        }
      }
      await _writeBytes(cd.buffer.asUint8List());
      await _writeBytes(r.nameBytes);
    }

    final centralSize = _written - centralStart;
    final needZip64Eocd =
        centralSize > 0xffffffff ||
        centralStart > 0xffffffff ||
        _records.length > 0xffff;
    if (needZip64Eocd) {
      final zip64EocdOffset = _written;
      final z64 = ByteData(56);
      z64.setUint32(0, 0x06064b50, Endian.little);
      z64.setUint64(4, 44, Endian.little);
      z64.setUint16(12, 45, Endian.little);
      z64.setUint16(14, 45, Endian.little);
      z64.setUint32(16, 0, Endian.little);
      z64.setUint32(20, 0, Endian.little);
      z64.setUint64(24, _records.length, Endian.little);
      z64.setUint64(32, _records.length, Endian.little);
      z64.setUint64(40, centralSize, Endian.little);
      z64.setUint64(48, centralStart, Endian.little);
      await _writeBytes(z64.buffer.asUint8List());

      final loc = ByteData(20);
      loc.setUint32(0, 0x07064b50, Endian.little);
      loc.setUint32(4, 0, Endian.little);
      loc.setUint64(8, zip64EocdOffset, Endian.little);
      loc.setUint32(16, 1, Endian.little);
      await _writeBytes(loc.buffer.asUint8List());
    }

    final eocd = ByteData(22);
    eocd.setUint32(0, 0x06054b50, Endian.little);
    eocd.setUint16(4, 0, Endian.little);
    eocd.setUint16(6, 0, Endian.little);
    eocd.setUint16(
      8,
      _records.length > 0xffff ? 0xffff : _records.length,
      Endian.little,
    );
    eocd.setUint16(
      10,
      _records.length > 0xffff ? 0xffff : _records.length,
      Endian.little,
    );
    eocd.setUint32(
      12,
      centralSize > 0xffffffff ? 0xffffffff : centralSize,
      Endian.little,
    );
    eocd.setUint32(
      16,
      centralStart > 0xffffffff ? 0xffffffff : centralStart,
      Endian.little,
    );
    eocd.setUint16(20, 0, Endian.little);
    await _writeBytes(eocd.buffer.asUint8List());
    await _raf.flush();
    await _raf.close();
    _closed = true;
  }

  Future<void> abort() async {
    if (_closed) return;
    _closed = true;
    try {
      await _raf.close();
    } catch (_) {}
  }
}

class _ZipEntryMeta {
  const _ZipEntryMeta({
    required this.name,
    required this.method,
    required this.crc,
    required this.compressedSize,
    required this.uncompressedSize,
    required this.localOffset,
  });

  final String name;
  final int method;
  final int crc;
  final int compressedSize;
  final int uncompressedSize;
  final int localOffset;
}

/// Streams entries out of a ZIP file using `RandomAccessFile` seeks without
/// loading the entire archive into memory.
class _StreamingZipReader {
  _StreamingZipReader._(this._raf, this._fileLength, this.entries)
    : _byName = {for (final e in entries) e.name: e};

  final RandomAccessFile _raf;
  final int _fileLength;
  final List<_ZipEntryMeta> entries;
  final Map<String, _ZipEntryMeta> _byName;

  static Future<_StreamingZipReader> open(File file) async {
    final raf = await file.open(mode: FileMode.read);
    try {
      final len = await raf.length();
      if (len < 22) {
        throw const FormatException('Không phải file ZIP hợp lệ');
      }
      final tailLen = len < 65557 ? len : 65557;
      final tailStart = len - tailLen;
      await raf.setPosition(tailStart);
      final tail = await raf.read(tailLen);
      final tailView = ByteData.sublistView(tail);

      var eocdRel = -1;
      for (var i = tail.length - 22; i >= 0; i--) {
        if (tailView.getUint32(i, Endian.little) == 0x06054b50) {
          eocdRel = i;
          break;
        }
      }
      if (eocdRel < 0) {
        throw const FormatException('Không phải file ZIP hợp lệ');
      }

      var count = tailView.getUint16(eocdRel + 10, Endian.little);
      var centralSize = tailView.getUint32(eocdRel + 12, Endian.little);
      var centralOffset = tailView.getUint32(eocdRel + 16, Endian.little);

      if (count == 0xffff ||
          centralSize == 0xffffffff ||
          centralOffset == 0xffffffff) {
        final locRel = eocdRel - 20;
        if (locRel >= 0 &&
            tailView.getUint32(locRel, Endian.little) == 0x07064b50) {
          final z64Offset = tailView.getUint64(locRel + 8, Endian.little);
          await raf.setPosition(z64Offset);
          final z64Bytes = await raf.read(56);
          final z64View = ByteData.sublistView(z64Bytes);
          if (z64Bytes.length < 56 ||
              z64View.getUint32(0, Endian.little) != 0x06064b50) {
            throw const FormatException('Cấu trúc ZIP64 bị hỏng');
          }
          count = z64View.getUint64(32, Endian.little);
          centralSize = z64View.getUint64(40, Endian.little);
          centralOffset = z64View.getUint64(48, Endian.little);
        }
      }

      if (centralOffset + centralSize > len) {
        throw const FormatException('Cấu trúc file ZIP bị hỏng');
      }
      await raf.setPosition(centralOffset);
      final cdBytes = await raf.read(centralSize);
      final cdView = ByteData.sublistView(cdBytes);
      var pos = 0;
      final out = <_ZipEntryMeta>[];

      for (var i = 0; i < count; i++) {
        if (pos + 46 > cdBytes.length ||
            cdView.getUint32(pos, Endian.little) != 0x02014b50) {
          throw const FormatException('Cấu trúc file ZIP bị hỏng');
        }
        final method = cdView.getUint16(pos + 10, Endian.little);
        final expectedCrc = cdView.getUint32(pos + 16, Endian.little);
        var compSize = cdView.getUint32(pos + 20, Endian.little);
        var uncompSize = cdView.getUint32(pos + 24, Endian.little);
        final nameLen = cdView.getUint16(pos + 28, Endian.little);
        final extraLen = cdView.getUint16(pos + 30, Endian.little);
        final commentLen = cdView.getUint16(pos + 32, Endian.little);
        var localOffset = cdView.getUint32(pos + 42, Endian.little);
        final name = utf8.decode(
          Uint8List.sublistView(cdBytes, pos + 46, pos + 46 + nameLen),
        );

        if (extraLen >= 4) {
          final extraEnd = pos + 46 + nameLen + extraLen;
          var ex = pos + 46 + nameLen;
          while (ex + 4 <= extraEnd && ex + 4 <= cdBytes.length) {
            final tag = cdView.getUint16(ex, Endian.little);
            final size = cdView.getUint16(ex + 2, Endian.little);
            if (tag == 0x0001) {
              var p64 = ex + 4;
              if (uncompSize == 0xffffffff && p64 + 8 <= ex + 4 + size) {
                uncompSize = cdView.getUint64(p64, Endian.little);
                p64 += 8;
              }
              if (compSize == 0xffffffff && p64 + 8 <= ex + 4 + size) {
                compSize = cdView.getUint64(p64, Endian.little);
                p64 += 8;
              }
              if (localOffset == 0xffffffff && p64 + 8 <= ex + 4 + size) {
                localOffset = cdView.getUint64(p64, Endian.little);
              }
              break;
            }
            ex += 4 + size;
          }
        }
        pos += 46 + nameLen + extraLen + commentLen;
        if (name.endsWith('/')) continue;
        out.add(
          _ZipEntryMeta(
            name: name,
            method: method,
            crc: expectedCrc,
            compressedSize: compSize,
            uncompressedSize: uncompSize,
            localOffset: localOffset,
          ),
        );
      }
      return _StreamingZipReader._(raf, len, out);
    } catch (_) {
      await raf.close();
      rethrow;
    }
  }

  Future<int> _dataStart(_ZipEntryMeta entry) async {
    if (entry.localOffset + 30 > _fileLength) {
      throw FormatException('Lỗi dữ liệu tại ${entry.name}');
    }
    await _raf.setPosition(entry.localOffset);
    final lh = await _raf.read(30);
    final v = ByteData.sublistView(lh);
    if (lh.length < 30 || v.getUint32(0, Endian.little) != 0x04034b50) {
      throw FormatException('Lỗi dữ liệu tại ${entry.name}');
    }
    final localNameLen = v.getUint16(26, Endian.little);
    final localExtraLen = v.getUint16(28, Endian.little);
    final dataStart = entry.localOffset + 30 + localNameLen + localExtraLen;
    if (dataStart + entry.compressedSize > _fileLength) {
      throw FormatException('Thiếu dữ liệu tại ${entry.name}');
    }
    return dataStart;
  }

  Future<Uint8List?> readSmallEntry(String name) async {
    final entry = _byName[name];
    if (entry == null) return null;
    if (entry.uncompressedSize > 32 * 1024 * 1024) {
      throw FormatException('Mục metadata quá lớn: $name');
    }
    final start = await _dataStart(entry);
    await _raf.setPosition(start);
    final slice = await _raf.read(entry.compressedSize);
    final Uint8List decoded;
    if (entry.method == 0) {
      decoded = slice;
    } else if (entry.method == 8) {
      decoded = Uint8List.fromList(ZLibCodec(raw: true).decode(slice));
    } else {
      throw FormatException('Chưa hỗ trợ kiểu nén ${entry.method} ($name)');
    }
    if (_crc32(decoded) != entry.crc) {
      throw FormatException('Sai checksum CRC32 ở $name');
    }
    return decoded;
  }

  Stream<List<int>> _chunkStream(int start, int length) async* {
    await _raf.setPosition(start);
    var remaining = length;
    while (remaining > 0) {
      final toRead = remaining < _kChunkSize ? remaining : _kChunkSize;
      final chunk = await _raf.read(toRead);
      if (chunk.isEmpty) break;
      yield chunk;
      remaining -= chunk.length;
    }
  }

  Future<void> extractToFile(_ZipEntryMeta entry, File target) async {
    final start = await _dataStart(entry);
    if (entry.method != 0 && entry.method != 8) {
      throw FormatException(
        'Chưa hỗ trợ kiểu nén ${entry.method} (${entry.name})',
      );
    }

    final tmp = File('${target.path}.tmp');
    final outRaf = await tmp.open(mode: FileMode.write);
    var crcState = 0xffffffff;
    try {
      final Stream<List<int>> stream = entry.method == 0
          ? _chunkStream(start, entry.compressedSize)
          : ZLibDecoder(
              raw: true,
            ).bind(_chunkStream(start, entry.compressedSize));
      await for (final chunk in stream) {
        crcState = _crc32Update(crcState, chunk);
        await outRaf.writeFrom(chunk);
      }
      final crc = (crcState ^ 0xffffffff) & 0xffffffff;
      if (crc != entry.crc) {
        throw FormatException('Sai checksum CRC32 ở ${entry.name}');
      }
      await outRaf.flush();
      await outRaf.close();
      if (await target.exists()) await target.delete();
      await tmp.rename(target.path);
    } catch (_) {
      try {
        await outRaf.close();
      } catch (_) {}
      try {
        if (await tmp.exists()) await tmp.delete();
      } catch (_) {}
      rethrow;
    }
  }

  Future<void> close() => _raf.close();
}

@visibleForTesting
Future<File> writeZipFileForTest(File target, Map<String, Uint8List> files) async {
  final w = await _StreamingZipWriter.open(target);
  try {
    for (final e in files.entries) {
      await w.addBytes(e.key, e.value);
    }
    await w.finish();
    return target;
  } catch (_) {
    await w.abort();
    rethrow;
  }
}
