import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video/services/active_work.dart';
import 'package:video/services/app_settings.dart';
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
