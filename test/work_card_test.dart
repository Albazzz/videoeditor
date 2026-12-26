import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video/screens/subtitle_library_screen.dart';
import 'package:video/services/active_work.dart';
import 'package:video/services/app_settings.dart';
import 'package:video/services/pc_link.dart';
import 'package:video/services/subtitle_session.dart';
import 'package:video/services/translator.dart';
import 'package:video/widgets/work_cards.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    await appSettings.load();
  });

  StoppedWork stopped(int i) => StoppedWork(
    id: 's$i',
    title: 'Phim dừng $i',
    page: 'https://phim.example/$i',
    label: '10 dòng',
  );

  Future<void> show(WidgetTester tester) async {
    tester.view.physicalSize = const Size(428, 926);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(body: SingleChildScrollView(child: WorkCard())),
      ),
    );
  }

  testWidgets('nothing being made: no card', (tester) async {
    await show(tester);
    expect(find.byType(Card), findsNothing);
  });

  testWidgets('waiting progress is visible and removable in an empty library', (
    tester,
  ) async {
    final work = stopped(1);
    ActiveWork.remember(work);
    addTearDown(() => ActiveWork.forgetStopped(work.id));
    await tester.pumpWidget(
      MaterialApp(
        home: SubtitleLibraryScreen(
          source: SubtitleLibrarySource(
            loadSummaries: () async => const [],
            loadStorageBytes: () async => 0,
            loadSubtitleFolders: () async => const {},
            loadBookmarks: () async => const [],
            loadFolders: () async => const [],
            loadVideos: ({required hidden}) async => const [],
            loadAudio: () async => const [],
            loadThumbDir: () async => null,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text(work.title), findsOneWidget);
    await tester.tap(find.byTooltip('Việc khác với phim này'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Xoá khỏi tiến trình'));
    await tester.pumpAndSettle();
    expect(ActiveWork.stopped.value, isEmpty);
    expect(find.text(work.title), findsNothing);
  });

  testWidgets('phone can remove PC tracking when the PC is offline', (
    tester,
  ) async {
    final link = PcLink.instance..resetForTest();
    addTearDown(link.resetForTest);
    final job = PcSent(
      id: 'pc-offline',
      title: 'Phim trên PC',
      sentAt: DateTime.now(),
    );
    SharedPreferences.setMockInitialValues({
      'pcAddress': '127.0.0.1:1',
      'pcSent': jsonEncode([job.toJson()]),
    });
    FlutterSecureStorage.setMockInitialValues({'pcCode': 'K7Q2-M9XD-4PWA'});
    await link.load();
    await show(tester);
    expect(find.text(job.title), findsOneWidget);
    await tester.tap(find.byTooltip('Việc khác với phim này'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Xoá tiến trình trên điện thoại'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Xoá tiến trình'));
    await tester.pumpAndSettle();
    expect(find.text(job.title), findsNothing);
    await link.load(force: true);
    expect(link.sent.value, isEmpty);
  });

  testWidgets('many films fold into one line, approval stays in sight', (
    tester,
  ) async {
    final session = SubtitleSession(
      input: 'https://cdn.example/a.mp4',
      videoId: 'a',
      language: 'ja',
      translator: PassthroughTranslator(),
    );
    ActiveWork.begin('a', 'Phim đang làm', session);
    ActiveWork.stopped.value = [for (var i = 0; i < 6; i++) stopped(i)];
    await show(tester);
    expect(find.text('Đang xử lý (7)'), findsOneWidget);
    expect(find.text('1 đang làm · 6 chờ làm tiếp'), findsOneWidget);
    expect(find.text('Phim dừng 0'), findsNothing);
    expect(find.text('Phim đang làm'), findsNothing);

    session.awaitingApproval = true;
    session.applyCues(const []);
    await tester.pump();
    expect(find.text('Phim đang làm'), findsOneWidget);
    expect(find.text('Duyệt'), findsOneWidget);

    await tester.tap(find.text('Đang xử lý (7)'));
    await tester.pump();
    expect(find.text('Phim dừng 5'), findsOneWidget);
    expect(find.text('Làm tiếp'), findsNWidgets(6));
    expect(tester.takeException(), isNull);
    await tester.tap(find.text('Đang xử lý (7)'));
    await tester.pump();
    expect(find.text('Phim dừng 5'), findsNothing);
    await tester.pumpWidget(const SizedBox());
    ActiveWork.stopped.value = const [];
    await tester.runAsync(() => ActiveWork.stop(session));
  });
}
