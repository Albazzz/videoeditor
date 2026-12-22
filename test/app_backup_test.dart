import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video/models/cue.dart';
import 'package:video/screens/settings_screen.dart';
import 'package:video/services/app_backup.dart';
import 'package:video/services/app_settings.dart';
import 'package:video/services/bookmarks.dart';
import 'package:video/services/cloud/r2_config.dart';
import 'package:video/services/pc_link.dart';
import 'package:video/services/subtitle_store.dart';

class _MemSecretStore implements BackupSecretStore {
  final values = <String, String>{};

  @override
  Future<Map<String, String>> readAllKnown(List<String> keys) async => {
    for (final k in keys)
      if ((values[k] ?? '').isNotEmpty) k: values[k]!,
  };

  @override
  Future<void> write(String key, String value) async {
    values[key] = value;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  late Directory supportDir;
  late Directory docsDir;
  late _MemSecretStore secretStore;
  late AppBackup backup;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    root = await Directory.systemTemp.createTemp('app_backup_test');
    supportDir = await Directory(p.join(root.path, 'support')).create();
    docsDir = await Directory(p.join(root.path, 'docs')).create();
    SubtitleStore.overrideDir = supportDir;
    Bookmarks.overrideThumbDir = supportDir;
    Bookmarks.invalidateCache();
    secretStore = _MemSecretStore();
    backup = AppBackup(
      supportDir: () async => supportDir,
      docsDir: () async => docsDir,
      secrets: secretStore,
    );
    await appSettings.load();
  });

  tearDown(() async {
    SubtitleStore.overrideDir = null;
    Bookmarks.overrideThumbDir = null;
    Bookmarks.invalidateCache();
    try {
      await root.delete(recursive: true);
    } catch (_) {}
  });

  test('round-trip backup and restore preserves subtitles, bookmarks, settings, media, and keys', () async {
    // Seed core data: subtitles, bookmarks, folders, prefs, secrets, media & audio.
    final subs = SavedSubs(
      id: 'sub-bak-1',
      title: 'Phim Sao Lưu',
      page: 'https://phim.test/watch/1',
      source: 'https://cdn.test/1.m3u8',
      language: 'ja',
      updated: DateTime(2026, 12, 20),
      cues: const [Cue(start: 0, end: 2, source: 'はい', text: 'Vâng')],
      covered: const [(0, 2)],
      duration: 120,
      complete: true,
      filmContext: 'Bối cảnh học đường',
      tags: const ['Học đường', 'Tình cảm'],
      userTitled: true,
      speed: 1.25,
    );
    await SubtitleStore.save(subs);
    await Bookmarks.createFolder('Yêu thích');
    await Bookmarks.add(subs.page, 'Tên Bookmark', folder: 'Yêu thích');
    await Bookmarks.moveSubtitles([subs.id], 'Yêu thích');

    appSettings.setLanguage('ja');
    appSettings.setBottomNotifications(true);
    secretStore.values['openrouter_key'] = 'sk-or-secret-123';
    secretStore.values['r2AccountId'] = 'acc-xyz';
    secretStore.values['r2Bucket'] = 'my-bucket';
    secretStore.values['pcCode'] = '123456';

    final thumbFile = File(p.join(supportDir.path, 'thumbs', 'sample.jpg'));
    await thumbFile.parent.create(recursive: true);
    await thumbFile.writeAsBytes([1, 2, 3, 4, 5]);

    final exportedSrt = File(p.join(docsDir.path, 'subs', 'phim.srt'));
    await exportedSrt.parent.create(recursive: true);
    await exportedSrt.writeAsString('1\n00:00:00,000 --> 00:00:02,000\nVâng\n');

    final localVideo = File(p.join(docsDir.path, 'videos', 'Tập 1.mp4'));
    await localVideo.parent.create(recursive: true);
    await localVideo.writeAsBytes([10, 20, 30, 40]);

    final vaultVideo = File(p.join(supportDir.path, 'vault', 'Riêng tư.mp4'));
    await vaultVideo.parent.create(recursive: true);
    await vaultVideo.writeAsBytes([50, 60, 70]);

    final audioChunk = File(
      p.join(supportDir.path, 'retained_audio', 'abc', 'c0001.wav'),
    );
    await audioChunk.parent.create(recursive: true);
    await audioChunk.writeAsBytes([80, 90, 100]);

    final est = await backup.estimate();
    expect(est.coreBytes, greaterThan(0));
    expect(est.mediaBytes, equals(7));
    expect(est.audioBytes, equals(3));

    final zipOut = File(p.join(root.path, 'external_backup.zip'));
    final res = await backup.createBackup(
      includeMedia: true,
      includeAudio: true,
      includeSecrets: true,
      outputFile: zipOut,
    );
    expect(await res.file.exists(), isTrue);
    expect(res.bytes, greaterThan(100));

    // Wipe sandbox completely as if uninstalled & reinstalled via SideStore.
    await supportDir.delete(recursive: true);
    await docsDir.delete(recursive: true);
    supportDir = await Directory(p.join(root.path, 'support')).create();
    docsDir = await Directory(p.join(root.path, 'docs')).create();
    secretStore.values.clear();
    SharedPreferences.setMockInitialValues({});
    Bookmarks.invalidateCache();
    SubtitleStore.changes.value++;
    await appSettings.load();
    await R2Settings.instance.load(force: true);
    await PcLink.instance.load(force: true);
    expect(await SubtitleStore.load(subs.id), isNull);
    expect(await Bookmarks.load(), isEmpty);

    // Restore from the .zip backup.
    final restore = await backup.restoreFromFile(zipOut, restoreSecrets: true);
    expect(restore.restoredFiles, greaterThanOrEqualTo(5));
    expect(restore.prefsCount, greaterThan(0));
    expect(restore.secretsCount, equals(4));

    final restoredSub = await SubtitleStore.load(subs.id);
    expect(restoredSub, isNotNull);
    expect(restoredSub!.title, 'Phim Sao Lưu');
    expect(restoredSub.filmContext, 'Bối cảnh học đường');
    expect(restoredSub.tags, ['Học đường', 'Tình cảm']);
    expect(restoredSub.speed, 1.25);

    final restoredBookmarks = await Bookmarks.load();
    expect(restoredBookmarks.single.title, 'Tên Bookmark');
    expect(restoredBookmarks.single.folder, 'Yêu thích');
    expect((await Bookmarks.subtitleFolders())[subs.id], 'Yêu thích');

    expect(appSettings.language, 'ja');
    expect(appSettings.bottomNotifications, isTrue);
    expect(secretStore.values['openrouter_key'], 'sk-or-secret-123');
    expect(secretStore.values['r2Bucket'], 'my-bucket');
    expect(await File(p.join(supportDir.path, 'thumbs', 'sample.jpg')).exists(), isTrue);
    expect(await File(p.join(docsDir.path, 'subs', 'phim.srt')).exists(), isTrue);
    expect(await File(p.join(docsDir.path, 'videos', 'Tập 1.mp4')).exists(), isTrue);
    expect(await File(p.join(supportDir.path, 'vault', 'Riêng tư.mp4')).exists(), isTrue);
    expect(
      await File(
        p.join(supportDir.path, 'retained_audio', 'abc', 'c0001.wav'),
      ).exists(),
      isTrue,
    );
  });

  test('restore rejects invalid archives and ignores unsafe traversal paths', () async {
    final badZip = File(p.join(root.path, 'bad.zip'));
    await badZip.writeAsBytes([1, 2, 3, 4]);
    await expectLater(backup.restoreFromFile(badZip), throwsFormatException);

    final traversalZip = await writeZipFileForTest(
      File(p.join(root.path, 'traversal.zip')),
      {
        'manifest.json': Uint8List.fromList(
          utf8.encode('{"version":1,"app":"video_sub"}'),
        ),
        'support/../../escaped.txt': Uint8List.fromList(utf8.encode('pwn')),
        'C:/evil.txt': Uint8List.fromList(utf8.encode('pwn')),
      },
    );
    final res = await backup.restoreFromFile(traversalZip);
    expect(res.restoredFiles, 0);
    expect(await File(p.join(root.path, 'escaped.txt')).exists(), isFalse);
  });

  test('streams large >2MB media files cleanly without loading whole zip into RAM', () async {
    final bigVideo = File(p.join(docsDir.path, 'videos', 'phim_lon.mp4'));
    await bigVideo.parent.create(recursive: true);
    final pattern = Uint8List.fromList(List.generate(1024 * 1024, (i) => i & 0xff));
    final raf = await bigVideo.open(mode: FileMode.write);
    for (var i = 0; i < 5; i++) {
      await raf.writeFrom(pattern); // 5 MB (> 2 MB stream threshold)
    }
    await raf.close();

    final zipOut = File(p.join(root.path, 'streamed_large.zip'));
    final res = await backup.createBackup(
      includeMedia: true,
      outputFile: zipOut,
    );
    expect(res.bytes, greaterThan(5 * 1024 * 1024));

    await bigVideo.delete();
    expect(await bigVideo.exists(), isFalse);

    final restore = await backup.restoreFromFile(zipOut);
    expect(restore.restoredFiles, greaterThanOrEqualTo(1));
    expect(await bigVideo.length(), equals(5 * 1024 * 1024));
    final check = await bigVideo.open(mode: FileMode.read);
    expect(await check.read(16), equals(pattern.sublist(0, 16)));
    await check.close();
  });

  testWidgets('SettingsScreen includes Sao lưu & Khôi phục dữ liệu dialog', (
    tester,
  ) async {
    await tester.pumpWidget(const MaterialApp(home: SettingsScreen()));
    await tester.pumpAndSettle();

    await tester.scrollUntilVisible(
      find.text('Sao lưu & Khôi phục dữ liệu'),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.ensureVisible(find.text('Sao lưu & Khôi phục dữ liệu'));
    await tester.pumpAndSettle();
    expect(find.text('Sao lưu & Khôi phục dữ liệu'), findsOneWidget);
    await tester.tap(find.text('Sao lưu & Khôi phục dữ liệu'));
    await tester.pumpAndSettle();

    expect(find.text('Sao lưu ngay'), findsOneWidget);
    expect(find.text('Khôi phục (.zip)'), findsOneWidget);
    expect(find.text('Kèm API key, Cloudflare R2 & mã khoá'), findsOneWidget);
  });
}
