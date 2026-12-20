import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video/models/cue.dart';
import 'package:video/screens/cloud_tab.dart';
import 'package:video/services/active_work.dart';
import 'package:video/services/app_log.dart';
import 'package:video/services/background_subtitles.dart';
import 'package:video/services/cloud/cloud_library.dart';
import 'package:video/services/cloud/cloud_upload.dart';
import 'package:video/services/cloud/media_optimization.dart';
import 'package:video/services/cloud/media_probe.dart';
import 'package:video/services/cloud/r2_config.dart';
import 'package:video/services/subtitle_session.dart';
import 'package:video/services/subtitle_store.dart';
import 'package:video/widgets/video_tile.dart';

base class _FakePlatformFile extends PlatformFile {
  _FakePlatformFile({required this.name, this.path});

  @override
  final String name;
  @override
  final String? path;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    root = await Directory.systemTemp.createTemp('vsub_bg_upload_');
    SubtitleStore.overrideDir = root;
    final prevDebugPrint = debugPrint;
    final prevFlutterError = FlutterError.onError;
    final prevPlatformError = PlatformDispatcher.instance.onError;
    await AppLog.init(directory: root);
    debugPrint = prevDebugPrint;
    FlutterError.onError = prevFlutterError;
    PlatformDispatcher.instance.onError = prevPlatformError;
    for (final w in List.of(ActiveWork.all.value)) {
      await ActiveWork.stop(w.session);
    }
    ActiveWork.stopped.value = const [];
  });

  tearDown(() async {
    for (final w in List.of(ActiveWork.all.value)) {
      await ActiveWork.stop(w.session);
    }
    ActiveWork.stopped.value = const [];
    SubtitleStore.overrideDir = null;
    if (await root.exists()) {
      try {
        await root.delete(recursive: true);
      } catch (_) {}
    }
  });

  test('speedUpCues divides timestamps, keeps >=0.7s min duration without overlap, and keeps metadata', () {
    final cues = [
      const Cue(start: 2.0, end: 2.4, text: 'Ngắn 1', source: 'S1'),
      const Cue(start: 2.8, end: 3.0, text: 'Ngắn 2', source: 'S2'),
      const Cue(start: 10.0, end: 14.0, text: 'Dài', source: 'S3'),
    ];
    final fast = speedUpCues(cues, 2.0);
    expect(fast.length, 3);
    // 2.0/2 = 1.0, next start = 2.8/2 = 1.4 -> clamped cleanly without overlap
    expect(fast[0].start, closeTo(1.0, 0.001));
    expect(fast[0].end, closeTo(1.4, 0.001));
    // 2.8/2 = 1.4, min 0.7s -> 2.1 (next starts at 5.0)
    expect(fast[1].start, closeTo(1.4, 0.001));
    expect(fast[1].end, closeTo(2.1, 0.001));
    expect(fast[1].text, 'Ngắn 2');
    expect(fast[1].source, 'S2');
    // 10/2 = 5.0 .. 14/2 = 7.0
    expect(fast[2].start, closeTo(5.0, 0.001));
    expect(fast[2].end, closeTo(7.0, 0.001));
  });

  test('legacy JSON without speed still loads cleanly and speed=2 round-trips', () {
    final oldSubs = SavedSubs.fromJson({
      'id': 'legacy-1',
      'title': 'Cũ',
      'page': 'https://example.test/v',
      'source': '',
      'language': 'en',
      'updated': 1000,
      'duration': 60,
      'complete': true,
      'imported': false,
      'covered': [
        [0, 60],
      ],
      'cues': [
        [1, 3, 'Xin chào'],
      ],
    });
    expect(oldSubs.speed, 1);

    final fastSubs = SavedSubs(
      id: 'fast-1',
      title: 'Phim (x2)',
      page: 'vsub-cloud:videos/abc.mp4',
      language: 'en',
      updated: DateTime.now(),
      cues: const [Cue(start: 1, end: 2, text: 'Hi', source: 'Hi')],
      covered: const [(0, 30)],
      duration: 30,
      complete: true,
      speed: 2,
    );
    expect(SavedSubs.fromJson(fastSubs.toJson()).speed, 2);
    expect(SubsInfo.fromJson(SubsInfo.of(fastSubs).toJson(1)).speed, 2);

    final oldJob = UploadJob.fromJson({
      'id': 'j1',
      'path': '/tmp/a.mp4',
      'name': 'a.mp4',
    });
    expect(oldJob.videoSpeed, 1);
    final fastJob = UploadJob(
      id: 'j2',
      path: '/tmp/b.mp4',
      name: 'b.mp4 (x2)',
      mode: UploadMode.balanced,
      videoSpeed: 2,
      subsId: 's1',
    );
    final roundJob = UploadJob.fromJson(fastJob.toJson());
    expect(roundJob.videoSpeed, 2);
    expect(roundJob.subsId, 's1');

    final oldCloud = CloudVideo.fromJson({'id': 'c1', 'key': 'videos/c1.mp4'});
    expect(oldCloud.speed, 1);
    final fastCloud = CloudVideo.fromJson(
      CloudVideo.meta(
        name: 'c2 (x2)',
        size: 100,
        info: const MediaInfo(duration: 30),
        created: DateTime(2026),
        speed: 2,
      )..addAll({'id': 'c2', 'key': 'videos/c2.mp4'}),
    );
    expect(fastCloud.speed, 2);
  });

  test('enterBackground switches follow mode to whole and pauseForBackgroundExpiration keeps resumable state', () async {
    final session = SubtitleSession(
      input: 'https://example.test/v.mp4',
      language: 'en',
      videoId: 'bg-mode-test',
      mode: SubtitleMode.follow,
    );
    final saver = SessionSaver(
      session: session,
      page: 'https://example.test/watch',
      title: 'Phim Nền',
      source: 'https://example.test/v.mp4',
      videoId: 'bg-mode-test',
    );
    ActiveWork.begin('bg-mode-test', 'Phim Nền', session, saver: saver);
    expect(session.mode, SubtitleMode.follow);

    ActiveWork.enterBackground();
    expect(session.mode, SubtitleMode.whole);

    ActiveWork.leaveBackground();
    expect(session.mode, SubtitleMode.follow);

    // System expiration pauses cleanly and preserves unfinished work for autoCarryOn.
    await ActiveWork.pauseForBackgroundExpiration();
    expect(ActiveWork.find('bg-mode-test'), isNull);
    expect(
      ActiveWork.stopped.value.any((w) => w.id == 'bg-mode-test' && w.waiting),
      isTrue,
    );
    final left = await ActiveWork.restoreKept();
    expect(left.any((w) => w.id == 'bg-mode-test'), isTrue);
  });

  test('BackgroundSubtitles handles not_active without permanently blocking and invokes onExpire', () async {
    const ch = MethodChannel('test/bg_sub_v2');
    var expired = false;
    var throwNotActive = true;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(ch, (call) async {
          if (call.method == 'request' || call.method == 'update') {
            if (throwNotActive) {
              throw PlatformException(
                code: 'subtitle_progress',
                message: 'not_active state=1',
                details: {'reason': 'not_active', 'code': 1},
              );
            }
            throw PlatformException(
              code: 'subtitle_progress',
              message: 'submit failed code=3',
              details: {'reason': 'submit', 'code': 3},
            );
          }
          return null;
        });
    addTearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(ch, null),
    );

    final bg = BackgroundSubtitles(channel: ch, enabled: true);
    bg.initialize(
      onCancel: () async => fail('expire must not call onCancel'),
      onExpire: () async => expired = true,
      onOpen: () {},
    );
    await bg.requestNativeTask();
    expect(bg.permissionDenied, isFalse);

    throwNotActive = false;
    await bg.requestNativeTask();
    expect(bg.permissionDenied, isTrue);
    expect(bg.denialReason, 'submit code=3');

    await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .handlePlatformMessage(
          ch.name,
          const StandardMethodCodec().encodeMethodCall(
            const MethodCall('expire'),
          ),
          (_) {},
        );
    expect(expired, isTrue);
  });

  test('CloudUploads.add reports added, duplicate, and missing file counts', () async {
    final queueFile = File(p.join(root.path, 'uploads.json'));
    final videoFile = File(p.join(root.path, 'clip.mp4'))
      ..writeAsBytesSync([1, 2, 3]);
    final r2 = CloudLibrary(
      settings: R2Settings.instance,
      dir: root,
    );
    final uploads = CloudUploads(library: r2, file: queueFile)
      ..wifiCheck = () async => true;
    final first = await uploads.add(
      [videoFile.path, p.join(root.path, 'missing.mp4')],
      mode: UploadMode.faststart,
      videoSpeed: 2,
    );
    expect(first.added, 1);
    expect(first.missing, 1);
    expect(uploads.jobs.single.name, 'clip.mp4 (x2)');
    expect(uploads.jobs.single.mode, UploadMode.balanced);

    final dup = await uploads.add([videoFile.path]);
    expect(dup.added, 0);
    expect(dup.alreadyQueued, 1);
  });

  testWidgets('chooseUploadOptions disables speed-up without complete subs and enforces compression for 2x', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: Column(
              children: [
                TextButton(
                  onPressed: () => chooseUploadOptions(context, allowSpeedUp: false),
                  child: const Text('NoSub'),
                ),
                TextButton(
                  onPressed: () async {
                    final choice = await chooseUploadOptions(context, allowSpeedUp: true);
                    if (context.mounted && choice != null) {
                      ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(content: Text('${choice.mode.name}:${choice.speed}')),
                      );
                    }
                  },
                  child: const Text('WithSub'),
                ),
              ],
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('NoSub'));
    await tester.pumpAndSettle();
    expect(
      find.text('Làm phụ đề trước (nhận dạng trên âm thanh gốc chính xác hơn)'),
      findsOneWidget,
    );
    await tester.tap(find.text('Huỷ'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('WithSub'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('x2'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Tải lên'));
    await tester.pumpAndSettle();
    expect(find.text('balanced:2.0'), findsOneWidget);
  });

  testWidgets('CloudUploadButton shows iCloud error, missing selection, and exception messages cleanly', (tester) async {
    late CloudLibrary cloud;
    late CloudUploads uploads;
    await tester.runAsync(() async {
      await R2Settings.instance.load();
      await R2Settings.instance.saveConfig(
        const R2Config(
          accountId: 'acc',
          accessKeyId: 'key',
          secretAccessKey: 'sec',
          bucket: 'b',
        ),
      );
      cloud = CloudLibrary(settings: R2Settings.instance, dir: root);
      await cloud.load();
      uploads = CloudUploads(
        library: cloud,
        file: File(p.join(root.path, 'q.json')),
      )
        ..prepareMedia = false
        ..wifiCheck = () async => false;
    });
    addTearDown(() => R2Settings.instance.clearConfig());

    Future<void> settlePicker() async {
      for (var i = 0; i < 6; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 60));
      }
      await tester.pumpAndSettle();
    }

    Future<void> pumpPicker(VideoFilePicker picker) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: CloudUploadButton(
              cloud: cloud,
              uploads: uploads,
              pickFiles: picker,
            ),
          ),
        ),
      );
      await tester.tap(find.text('Tải lên'));
      await settlePicker();
    }

    // Null path -> clear iCloud guidance.
    await pumpPicker(({required type, onFileLoading}) async {
      onFileLoading?.call(FilePickerStatus.picking);
      onFileLoading?.call(FilePickerStatus.done);
      return [_FakePlatformFile(name: 'icloud.mp4')];
    });
    expect(
      find.textContaining('Không lấy được 1 video'),
      findsOneWidget,
    );
    await tester.tap(find.widgetWithText(TextButton, 'Đóng'));
    await tester.pumpAndSettle();

    // Empty pick -> clear feedback instead of silence.
    await pumpPicker(({required type, onFileLoading}) async => const []);
    expect(find.text('Chưa chọn video nào'), findsOneWidget);
    await tester.tap(find.widgetWithText(TextButton, 'Đóng'));
    await tester.pumpAndSettle();

    // Thrown error -> logged and shown cleanly even when bottomNotifications is off.
    await pumpPicker(({required type, onFileLoading}) async {
      throw StateError('boom');
    });
    expect(find.textContaining('Không tải lên được'), findsOneWidget);
    await tester.tap(find.widgetWithText(TextButton, 'Đóng'));
    await tester.pumpAndSettle();
    expect(await tester.runAsync(AppLog.read), contains('boom'));

    // Valid local file -> queued cleanly and triggers onQueued callback.
    final okFile = File(p.join(root.path, 'ok.mp4'))
      ..writeAsBytesSync([1, 2, 3, 4]);
    var queuedNotified = false;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: CloudUploadButton(
            key: const ValueKey('ok_picker'),
            cloud: cloud,
            uploads: uploads,
            onQueued: () => queuedNotified = true,
            pickFiles: ({required type, onFileLoading}) async => [
              _FakePlatformFile(name: 'ok.mp4', path: okFile.path),
            ],
          ),
        ),
      ),
    );
    await tester.tap(find.byType(FloatingActionButton));
    for (var i = 0; i < 20 && find.text('Chế độ tải lên').evaluate().isEmpty; i++) {
      await settlePicker();
    }
    expect(find.text('Chế độ tải lên'), findsOneWidget);
    await tester.tap(find.widgetWithText(FilledButton, 'Tải lên'));
    for (var i = 0; i < 20 && !queuedNotified; i++) {
      await settlePicker();
    }
    expect(queuedNotified, isTrue);
    expect(uploads.jobs.length, 1);
  });
}
