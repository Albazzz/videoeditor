import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video/services/bookmarks.dart';
import 'package:video/widgets/bookmarks_sheet.dart';

void main() {
  test(
    'page and subtitle pictures persist separately in app storage',
    () async {
      final support = await Directory.systemTemp.createTemp('pictures_');
      Bookmarks.overrideThumbDir = support;
      try {
        const page = 'https://example.org/watch';
        final subtitle = Bookmarks.subtitlePictureKey('video-1');
        final pageBytes = Uint8List.fromList([1, 2, 3]);
        final subBytes = Uint8List.fromList([4, 5, 6]);
        await Bookmarks.saveThumb(page, pageBytes);
        await Bookmarks.saveThumb(subtitle, subBytes);
        expect(await Bookmarks.loadThumb(page), pageBytes);
        expect(await Bookmarks.loadThumb(subtitle), subBytes);
        // Removing a subtitle image must not change the saved page's picture.
        await Bookmarks.saveThumb(subtitle, Uint8List(0));
        expect(await Bookmarks.loadThumb(subtitle), isNull);
        expect(await Bookmarks.loadThumb(subtitle, fallbackKey: page), isNull);
        expect(await Bookmarks.loadThumb(page), pageBytes);
        expect((await Bookmarks.thumbDir())!.parent.path, support.path);
      } finally {
        Bookmarks.overrideThumbDir = null;
        await support.delete(recursive: true);
      }
    },
  );

  testWidgets('a picture can be retaken; cancelling never commits the draft', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final png = base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=',
    );
    var shots = 0, commits = 0;
    Uint8List? saved;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () async {
                await askBookmarkPlace(
                  context,
                  'Trang',
                  capture: () async {
                    shots++;
                    return png;
                  },
                  onPicture: (image) {
                    commits++;
                    saved = image;
                  },
                );
              },
              child: const Text('Mở'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Mở'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Chụp lại trang'));
    await tester.pumpAndSettle();
    expect(find.byType(Image), findsOneWidget);
    expect(commits, 0);
    await tester.tap(find.text('Huỷ'));
    await tester.pumpAndSettle();
    expect(commits, 0);
    await tester.tap(find.text('Mở'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Chụp lại trang'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Chụp lại trang'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Lưu'));
    await tester.pumpAndSettle();
    expect(shots, 3);
    expect(commits, 1);
    expect(saved, png);
    expect(tester.takeException(), isNull);
  });
}
