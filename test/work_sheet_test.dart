import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video/models/cue.dart';
import 'package:video/services/app_settings.dart';
import 'package:video/services/subtitle_session.dart';
import 'package:video/services/translator.dart';
import 'package:video/widgets/cue_list.dart';
import 'package:video/widgets/work_sheet.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    await appSettings.load();
  });

  SubtitleSession film(int lines) => SubtitleSession(
    input: 'https://cdn.example/a.mp4',
    videoId: 'a',
    language: 'ja',
    translator: PassthroughTranslator(),
    initialCues: [
      for (var i = 0; i < lines; i++)
        Cue(
          start: i * 2.0,
          end: i * 2.0 + 1.5,
          source: 'gốc $i',
          text: 'Câu $i',
        ),
    ],
    initialCovered: [(0, lines * 2.0)],
  )..audioTitle = 'Phim thử';

  Future<void> open(WidgetTester tester, SubtitleSession s) async {
    tester.view.physicalSize = const Size(428, 926);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    addTearDown(s.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (c) => TextButton(
              onPressed: () => showWorkSheet(c, s),
              child: const Text('mở'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('mở'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
  }

  testWidgets('progress, summary and lines share one sheet', (tester) async {
    await open(tester, film(3));
    expect(find.text('Phim thử'), findsOneWidget);
    expect(find.text('Tiếng gốc của phim'), findsOneWidget);
    await tester.tap(find.text('Tóm tắt'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.enterText(find.byType(TextField), 'Đang gõ dở');
    await tester.tap(find.text('Câu thoại (3)'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('Câu 2'), findsOneWidget);
    await tester.tap(find.text('Tóm tắt'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('Đang gõ dở'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('a long film opens at once: only lines in view are built', (
    tester,
  ) async {
    final s = film(3000);
    await open(tester, s);
    final watch = Stopwatch()..start();
    await tester.tap(find.text('Câu thoại (3000)'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    debugPrint('3000 lines shown in ${watch.elapsedMilliseconds} ms');
    expect(find.byType(CueList), findsOneWidget);
    expect(find.byType(SelectableText).evaluate().length, lessThan(80));
    watch.reset();
    s.applyCues([...s.cues]..removeLast());
    await tester.pump();
    debugPrint('one update: ${watch.elapsedMilliseconds} ms');
    expect(find.text('Câu thoại (2999)'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });
}
