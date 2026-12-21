import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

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

/// Full local backup & restore (.zip in Documents/backups/) so users switching
/// between sideload tools or reinstalling on iOS can keep all web subtitles,
/// bookmarks, folders, settings, keys, and optional local media/audio.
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

  Future<BackupResult> createBackup({
    bool includeMedia = false,
    bool includeAudio = false,
    bool includeSecrets = true,
    File? outputFile,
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

    final writer = _ZipArchiveWriter();
    var fileCount = 0;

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
        final bytes = await entity.readAsBytes();
        writer.addFile('$archivePrefix/$rel', bytes);
        fileCount++;
      }
    }

    Future<void> addFile(File file, String archivePath) async {
      if (!await file.exists()) return;
      writer.addFile(archivePath, await file.readAsBytes());
      fileCount++;
    }

    // Core app data.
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

    // SharedPreferences (bookmarks, folders, settings, watch positions).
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
    writer.addFile('prefs.json', utf8.encode(jsonEncode(prefsMap)));
    fileCount++;

    var hasSecrets = false;
    if (includeSecrets) {
      final secrets = await _secrets.readAllKnown(knownSecretKeys);
      if (secrets.isNotEmpty) {
        writer.addFile('secure.json', utf8.encode(jsonEncode(secrets)));
        fileCount++;
        hasSecrets = true;
      }
    }

    writer.addFile(
      'manifest.json',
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
    );

    final tmp = File('${target.path}.tmp');
    await tmp.writeAsBytes(writer.build(), flush: true);
    if (await target.exists()) await target.delete();
    await tmp.rename(target.path);
    return BackupResult(
      file: target,
      fileCount: fileCount + 1,
      bytes: await target.length(),
    );
  }

  Future<RestoreResult> restoreFromFile(
    File backupFile, {
    bool restoreSecrets = true,
  }) async {
    if (!await backupFile.exists()) {
      throw const FormatException('Không tìm thấy file sao lưu');
    }
    final raw = await backupFile.readAsBytes();
    final entries = _ZipArchiveReader.read(raw);
    final manifestBytes = entries['manifest.json'];
    if (manifestBytes == null) {
      throw const FormatException(
        'File sao lưu không hợp lệ (thiếu manifest.json)',
      );
    }
    final manifest = jsonDecode(utf8.decode(manifestBytes));
    if (manifest is! Map || manifest['app'] != 'video_sub') {
      throw const FormatException('File này không phải bản sao lưu của Video Sub');
    }
    final createdAt = DateTime.tryParse('${manifest['createdAt'] ?? ''}');

    final support = await _supportDir();
    final docs = await _docsDir();
    var restoredFiles = 0;

    for (final e in entries.entries) {
      final path = e.key;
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
      final out = File(targetPath);
      await out.parent.create(recursive: true);
      await out.writeAsBytes(e.value, flush: true);
      restoredFiles++;
    }

    var prefsCount = 0;
    final prefsBytes = entries['prefs.json'];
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
    final secretBytes = entries['secure.json'];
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

int _crc32(List<int> bytes) {
  var c = 0xffffffff;
  for (final b in bytes) {
    c = _crcTable[(c ^ b) & 0xff] ^ (c >>> 8);
  }
  return (c ^ 0xffffffff) & 0xffffffff;
}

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

class _ZipArchiveWriter {
  final _out = BytesBuilder(copy: false);
  final _records = <_ZipRecord>[];
  static final _deflate = ZLibCodec(raw: true, level: 6);

  void addFile(String name, Uint8List data) {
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

    final localOffset = _out.length;
    final header = ByteData(30);
    header.setUint32(0, 0x04034b50, Endian.little);
    header.setUint16(4, 20, Endian.little);
    header.setUint16(6, 0x0800, Endian.little); // UTF-8 filename flag
    header.setUint16(8, method, Endian.little);
    header.setUint16(10, 0, Endian.little);
    header.setUint16(12, 0x5421, Endian.little);
    header.setUint32(14, crc, Endian.little);
    header.setUint32(18, payload.length, Endian.little);
    header.setUint32(22, data.length, Endian.little);
    header.setUint16(26, nameBytes.length, Endian.little);
    header.setUint16(28, 0, Endian.little);

    _out.add(header.buffer.asUint8List());
    _out.add(nameBytes);
    _out.add(payload);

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

  Uint8List build() {
    final centralStart = _out.length;
    for (final r in _records) {
      final cd = ByteData(46);
      cd.setUint32(0, 0x02014b50, Endian.little);
      cd.setUint16(4, 20, Endian.little);
      cd.setUint16(6, 20, Endian.little);
      cd.setUint16(8, 0x0800, Endian.little);
      cd.setUint16(10, r.method, Endian.little);
      cd.setUint16(12, 0, Endian.little);
      cd.setUint16(14, 0x5421, Endian.little);
      cd.setUint32(16, r.crc, Endian.little);
      cd.setUint32(20, r.compressedSize, Endian.little);
      cd.setUint32(24, r.uncompressedSize, Endian.little);
      cd.setUint16(28, r.nameBytes.length, Endian.little);
      cd.setUint16(30, 0, Endian.little);
      cd.setUint16(32, 0, Endian.little);
      cd.setUint16(34, 0, Endian.little);
      cd.setUint16(36, 0, Endian.little);
      cd.setUint32(38, 0, Endian.little);
      cd.setUint32(42, r.localOffset, Endian.little);
      _out.add(cd.buffer.asUint8List());
      _out.add(r.nameBytes);
    }

    final centralSize = _out.length - centralStart;
    final eocd = ByteData(22);
    eocd.setUint32(0, 0x06054b50, Endian.little);
    eocd.setUint16(4, 0, Endian.little);
    eocd.setUint16(6, 0, Endian.little);
    eocd.setUint16(8, _records.length, Endian.little);
    eocd.setUint16(10, _records.length, Endian.little);
    eocd.setUint32(12, centralSize, Endian.little);
    eocd.setUint32(16, centralStart, Endian.little);
    eocd.setUint16(20, 0, Endian.little);
    _out.add(eocd.buffer.asUint8List());
    return _out.takeBytes();
  }
}

class _ZipArchiveReader {
  static final _inflate = ZLibCodec(raw: true);

  static Map<String, Uint8List> read(Uint8List bytes) {
    final view = ByteData.sublistView(bytes);
    var eocdOffset = -1;
    final minStart = (bytes.length - 65557).clamp(0, bytes.length);
    for (var i = bytes.length - 22; i >= minStart; i--) {
      if (view.getUint32(i, Endian.little) == 0x06054b50) {
        eocdOffset = i;
        break;
      }
    }
    if (eocdOffset < 0) {
      throw const FormatException('Không phải file ZIP hợp lệ');
    }

    final count = view.getUint16(eocdOffset + 10, Endian.little);
    final centralOffset = view.getUint32(eocdOffset + 16, Endian.little);
    var pos = centralOffset;
    final out = <String, Uint8List>{};

    for (var i = 0; i < count; i++) {
      if (pos + 46 > bytes.length ||
          view.getUint32(pos, Endian.little) != 0x02014b50) {
        throw const FormatException('Cấu trúc file ZIP bị hỏng');
      }
      final method = view.getUint16(pos + 10, Endian.little);
      final expectedCrc = view.getUint32(pos + 16, Endian.little);
      final compSize = view.getUint32(pos + 20, Endian.little);
      final nameLen = view.getUint16(pos + 28, Endian.little);
      final extraLen = view.getUint16(pos + 30, Endian.little);
      final commentLen = view.getUint16(pos + 32, Endian.little);
      final localOffset = view.getUint32(pos + 42, Endian.little);
      final name = utf8.decode(
        Uint8List.sublistView(bytes, pos + 46, pos + 46 + nameLen),
      );
      pos += 46 + nameLen + extraLen + commentLen;

      if (name.endsWith('/')) continue;
      if (localOffset + 30 > bytes.length ||
          view.getUint32(localOffset, Endian.little) != 0x04034b50) {
        throw FormatException('Lỗi dữ liệu tại $name');
      }
      final localNameLen = view.getUint16(localOffset + 26, Endian.little);
      final localExtraLen = view.getUint16(localOffset + 28, Endian.little);
      final dataStart = localOffset + 30 + localNameLen + localExtraLen;
      final dataEnd = dataStart + compSize;
      if (dataEnd > bytes.length) {
        throw FormatException('Thiếu dữ liệu tại $name');
      }

      final slice = Uint8List.sublistView(bytes, dataStart, dataEnd);
      final Uint8List decoded;
      if (method == 0) {
        decoded = Uint8List.fromList(slice);
      } else if (method == 8) {
        decoded = Uint8List.fromList(_inflate.decode(slice));
      } else {
        throw FormatException('Chưa hỗ trợ kiểu nén $method ($name)');
      }

      if (_crc32(decoded) != expectedCrc) {
        throw FormatException('Sai checksum CRC32 ở $name');
      }
      out[name] = decoded;
    }
    return out;
  }
}

@visibleForTesting
Uint8List encodeZipForTest(Map<String, Uint8List> files) {
  final w = _ZipArchiveWriter();
  for (final e in files.entries) {
    w.addFile(e.key, e.value);
  }
  return w.build();
}
