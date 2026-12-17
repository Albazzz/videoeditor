import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video/screens/subtitle_library_screen.dart';
import 'package:video/services/app_settings.dart';
import 'package:video/services/subtitle_store.dart';
import 'package:video/widgets/common.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await appSettings.load();
  });

  tearDown(() {
    appSettings.setBottomNotifications(false);
  });

  test('bottomNotifications defaults to false and persists changes', () async {
    final fresh = AppSettings();
    await fresh.load();
    expect(fresh.bottomNotifications, isFalse);

    fresh.setBottomNotifications(true);
    final reloaded = AppSettings();
    await reloaded.load();
    expect(reloaded.bottomNotifications, isTrue);
  });

  testWidgets('toast and showAppSnackBar obey bottomNotifications and 1-tap toggle clears bar', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => Column(
              children: [
                TextButton(
                  onPressed: () => toast(context, 'Hidden notice'),
                  child: const Text('Toast'),
                ),
                TextButton(
                  onPressed: () => showAppSnackBar(
                    context,
                    const SnackBar(content: Text('Direct notice')),
                  ),
                  child: const Text('Direct'),
                ),
                TextButton(
                  onPressed: () => toggleBottomNotifications(context),
                  child: const Text('Bell'),
                ),
              ],
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Toast'));
    await tester.pump();
    expect(find.text('Hidden notice'), findsNothing);

    await tester.tap(find.text('Direct'));
    await tester.pump();
    expect(find.text('Direct notice'), findsNothing);

    await tester.tap(find.text('Bell'));
    await tester.pump();
    expect(appSettings.bottomNotifications, isTrue);
    expect(find.text('Đã bật thông báo nổi ở dưới'), findsOneWidget);

    await tester.tap(find.text('Toast'));
    await tester.pump();
    expect(find.text('Hidden notice'), findsOneWidget);

    await tester.tap(find.text('Bell'));
    await tester.pump();
    expect(appSettings.bottomNotifications, isFalse);
    expect(find.text('Hidden notice'), findsNothing);
  });

  testWidgets('SubtitleLibraryScreen toolbar includes 1-tap bell toggle', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: SubtitleLibraryScreen(
          includeBookmarks: false,
          source: SubtitleLibrarySource(
            loadSummaries: () async => const <SubsInfo>[],
            loadBookmarks: () async => const [],
            loadSubtitleFolders: () async => const {},
          ),
        ),
      ),
    );
    await tester.pump();

    expect(find.byIcon(Icons.notifications_off_outlined), findsOneWidget);
    await tester.tap(find.byIcon(Icons.notifications_off_outlined));
    await tester.pump();

    expect(appSettings.bottomNotifications, isTrue);
    expect(find.byIcon(Icons.notifications_active_outlined), findsOneWidget);
  });
}
