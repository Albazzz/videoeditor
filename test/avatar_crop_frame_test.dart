import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video/services/app_settings.dart';
import 'package:video/services/jpeg_encoder.dart';
import 'package:video/widgets/crop_picture.dart';
import 'package:video/widgets/saved_thumbnail_card.dart';

Future<Uint8List> _solidImageBytes(int width, int height, Color color) async {
  final recorder = ui.PictureRecorder();
  Canvas(recorder).drawRect(
    Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble()),
    Paint()..color = color,
  );
  final picture = recorder.endRecording();
  final image = await picture.toImage(width, height);
  picture.dispose();
  try {
    return (await image.toByteData(
      format: ui.ImageByteFormat.png,
    ))!.buffer.asUint8List();
  } finally {
    image.dispose();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await appSettings.load();
  });

  tearDown(() {
    appSettings.setAvatarFrameMode(AvatarFrameMode.free);
  });

  test('capAvatarDimensions limits longest side to 1600 and persists custom frame', () async {
    expect(AppSettings.capAvatarDimensions(3200, 1800), (1600, 900));
    expect(AppSettings.capAvatarDimensions(1200, 2400), (800, 1600));
    expect(AppSettings.capAvatarDimensions(640, 480), (640, 480));

    final samplePng = await _solidImageBytes(800, 1200, Colors.teal);
    final dims = await AppSettings.readSampleImageDimensions(samplePng);
    expect(dims, (800, 1200));

    appSettings.setCustomAvatarFrame(2000, 3000);
    expect(appSettings.avatarFrameMode, AvatarFrameMode.custom);
    expect(appSettings.avatarFrameWidth, 1067);
    expect(appSettings.avatarFrameHeight, 1600);

    final reloaded = AppSettings();
    await reloaded.load();
    expect(reloaded.avatarFrameMode, AvatarFrameMode.custom);
    expect(reloaded.avatarFrameSpec?.width, 1067);
    expect(reloaded.avatarFrameSpec?.height, 1600);
    expect(reloaded.cardAspectRatio, closeTo(1067 / 1600, 0.001));
  });

  test('encodeJpeg and centerCropToAvatarFrame output valid scaled JPEG', () async {
    final rgba = Uint8List.fromList([
      for (var i = 0; i < 64 * 48; i++) ...[200, 90, 40, 255],
    ]);
    final jpg = encodeJpeg(rgba, 64, 48, quality: 85);
    expect(jpg[0], 0xFF);
    expect(jpg[1], 0xD8);
    expect(jpg[jpg.length - 2], 0xFF);
    expect(jpg[jpg.length - 1], 0xD9);

    final codec = await ui.instantiateImageCodec(jpg);
    final frame = await codec.getNextFrame();
    codec.dispose();
    expect(frame.image.width, 64);
    expect(frame.image.height, 48);
    frame.image.dispose();

    final src = await _solidImageBytes(120, 60, Colors.indigo);
    final cropped = await centerCropToAvatarFrame(
      src,
      const AvatarFrameSpec(
        mode: AvatarFrameMode.custom,
        width: 48,
        height: 72,
      ),
    );
    expect(cropped, isNotNull);
    expect(cropped![0], 0xFF);
    expect(cropped[1], 0xD8);
    final outCodec = await ui.instantiateImageCodec(cropped);
    final outFrame = await outCodec.getNextFrame();
    outCodec.dispose();
    expect(outFrame.image.width, 48);
    expect(outFrame.image.height, 72);
    outFrame.image.dispose();
  });

  testWidgets('cropPicture uses fixed frame ratio, allows per-crop ratio override without mutating settings, and outputs scaled JPEG', (tester) async {
    appSettings.setCustomAvatarFrame(120, 180);
    final src = await tester.runAsync(
      () => _solidImageBytes(240, 180, Colors.deepOrange),
    );
    Uint8List? output;
    var done = false;

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () async {
                output = await cropPicture(context, src!);
                done = true;
              },
              child: const Text('Crop'),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Crop'));
    for (var i = 0; i < 30 && find.text('Vừa khung lớn nhất').evaluate().isEmpty; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump();
    }
    await tester.pumpAndSettle();
    expect(find.text('Vừa khung lớn nhất'), findsOneWidget);

    // Override ratio for THIS crop only (1:1 -> 1000x1000) -> does NOT change appSettings!
    await tester.tap(find.byTooltip('Tỉ lệ khung'));
    await tester.pumpAndSettle();
    await tester.tap(
      find.ancestor(
        of: find.text('1:1'),
        matching: find.byType(CheckedPopupMenuItem<String>),
      ),
    );
    await tester.pumpAndSettle();
    expect(appSettings.avatarFrameMode, AvatarFrameMode.custom);
    expect(appSettings.avatarFrameWidth, 120);

    // Switch back to custom ratio (Ảnh mẫu (120 × 180)) so output is compact 120x180 JPEG.
    await tester.tap(find.byTooltip('Tỉ lệ khung'));
    await tester.pumpAndSettle();
    await tester.tap(
      find.ancestor(
        of: find.text('Ảnh mẫu (120 × 180)'),
        matching: find.byType(CheckedPopupMenuItem<String>),
      ),
    );
    await tester.pumpAndSettle();

    // Drag inside crop box to move frame within bounds, then tap save.
    final area = tester.getRect(find.byKey(const Key('picture-crop-area')));
    await tester.timedDragFrom(
      area.center,
      const Offset(24, 0),
      const Duration(milliseconds: 200),
    );
    await tester.pump();
    await tester.tap(find.text('Dùng vùng đã chọn'));
    for (var i = 0; i < 30 && !done; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();
    }
    await tester.pumpAndSettle();

    expect(output, isNotNull);
    expect(output![0], 0xFF);
    expect(output![1], 0xD8);
    await tester.runAsync(() async {
      final codec = await ui.instantiateImageCodec(output!);
      final frame = await codec.getNextFrame();
      codec.dispose();
      expect(frame.image.width, 120);
      expect(frame.image.height, 180);
      frame.image.dispose();
    });
  });

  testWidgets('SavedThumbnailCard uses cardAspectRatio from AppSettings', (tester) async {
    appSettings.setCustomAvatarFrame(200, 300);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 300,
            child: SavedThumbnailCard(
              picture: const ColoredBox(color: Colors.amber),
              onTap: () {},
              onLongPress: () {},
              picking: false,
              selected: false,
              child: const ListTile(title: Text('Card')),
            ),
          ),
        ),
      ),
    );
    final boxSize = tester.getSize(find.byType(AspectRatio).first);
    expect(boxSize.width / boxSize.height, closeTo(200 / 300, 0.02));
  });
}
