import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show compute;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import '../services/app_settings.dart';
import '../services/jpeg_encoder.dart';
import 'common.dart';

/// Computes the largest centered normalized rectangle (0..1) inside an image of
/// [imageWidth]×[imageHeight] matching [aspectRatio].
Rect maxCenteredNormalizedRect(
  int imageWidth,
  int imageHeight,
  double aspectRatio,
) {
  final w = imageWidth.toDouble();
  final h = imageHeight.toDouble();
  if (w <= 0 || h <= 0 || aspectRatio <= 0) {
    return const Rect.fromLTWH(0, 0, 1, 1);
  }
  final double cropW;
  final double cropH;
  if (w / h >= aspectRatio) {
    cropH = h;
    cropW = h * aspectRatio;
  } else {
    cropW = w;
    cropH = w / aspectRatio;
  }
  final nw = (cropW / w).clamp(0.0, 1.0);
  final nh = (cropH / h).clamp(0.0, 1.0);
  return Rect.fromLTWH((1.0 - nw) / 2.0, (1.0 - nh) / 2.0, nw, nh);
}

/// Center-crops and scales [bytes] to match [spec], returning JPEG (quality 85).
Future<Uint8List?> centerCropToAvatarFrame(
  Uint8List bytes,
  AvatarFrameSpec spec, {
  int quality = 85,
}) async {
  final codec = await ui.instantiateImageCodec(bytes);
  final frame = await codec.getNextFrame();
  codec.dispose();
  final image = frame.image;
  try {
    final norm = maxCenteredNormalizedRect(
      image.width,
      image.height,
      spec.aspectRatio,
    );
    return await _renderCroppedImage(
      image,
      norm,
      frame: spec,
      jpegQuality: quality,
    );
  } finally {
    image.dispose();
  }
}

Future<Uint8List?> _renderCroppedImage(
  ui.Image image,
  Rect selection, {
  AvatarFrameSpec? frame,
  int jpegQuality = 85,
}) async {
  final srcLeft = (selection.left * image.width).clamp(
    0.0,
    image.width - 1.0,
  );
  final srcTop = (selection.top * image.height).clamp(
    0.0,
    image.height - 1.0,
  );
  final srcWidth = (selection.width * image.width).clamp(
    1.0,
    image.width - srcLeft,
  );
  final srcHeight = (selection.height * image.height).clamp(
    1.0,
    image.height - srcTop,
  );
  final outW = frame?.width ?? srcWidth.ceil().clamp(1, image.width);
  final outH = frame?.height ?? srcHeight.ceil().clamp(1, image.height);
  final recorder = ui.PictureRecorder();
  Canvas(recorder).drawImageRect(
    image,
    Rect.fromLTWH(srcLeft, srcTop, srcWidth, srcHeight),
    Rect.fromLTWH(0, 0, outW.toDouble(), outH.toDouble()),
    Paint()..filterQuality = FilterQuality.high,
  );
  final picture = recorder.endRecording();
  final cropped = await picture.toImage(outW, outH);
  picture.dispose();
  try {
    if (frame == null) {
      final data = await cropped.toByteData(format: ui.ImageByteFormat.png);
      return data?.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
    }
    final rgba = await cropped.toByteData(format: ui.ImageByteFormat.rawRgba);
    if (rgba == null) return null;
    final rawBytes = rgba.buffer.asUint8List(
      rgba.offsetInBytes,
      rgba.lengthInBytes,
    );
    return compute(_encodeCrop, (rawBytes, outW, outH, jpegQuality));
  } finally {
    cropped.dispose();
  }
}

Uint8List _encodeCrop((Uint8List, int, int, int) crop) =>
    encodeJpeg(crop.$1, crop.$2, crop.$3, quality: crop.$4);

/// Crop in memory; cancellation leaves the existing thumbnail untouched.
Future<Uint8List?> cropPicture(
  BuildContext context,
  Uint8List bytes, {
  AvatarFrameSpec? initialFrame,
}) async {
  final codec = await ui.instantiateImageCodec(bytes);
  final frame = await codec.getNextFrame();
  codec.dispose();
  final image = frame.image;
  try {
    if (!context.mounted) return null;
    final route = MaterialPageRoute<Uint8List>(
      builder: (_) => _CropPicture(
        image: image,
        initialFrame: initialFrame ?? appSettings.avatarFrameSpec,
      ),
    );
    final result = await Navigator.of(context).push<Uint8List>(route);
    // The route still paints while its closing animation runs.
    await route.completed;
    return result;
  } finally {
    image.dispose();
  }
}

enum _CropDragMode { freeDraw, move, corner, pinch }

class _CropPicture extends StatefulWidget {
  const _CropPicture({required this.image, this.initialFrame});
  final ui.Image image;
  final AvatarFrameSpec? initialFrame;
  @override
  State<_CropPicture> createState() => _CropPictureState();
}

class _CropPictureState extends State<_CropPicture> {
  late AvatarFrameSpec? _frame = widget.initialFrame;
  late Rect _selection = _initialSelection(_frame);
  Offset? _anchor;
  Rect? _startSelection;
  Offset? _startFocal;
  Offset? _fixedCornerPx;
  int? _cornerSignX;
  int? _cornerSignY;
  _CropDragMode _dragMode = _CropDragMode.freeDraw;
  bool _saving = false;

  Rect _initialSelection(AvatarFrameSpec? frame) => frame == null
      ? const Rect.fromLTWH(0, 0, 1, 1)
      : maxCenteredNormalizedRect(
          widget.image.width,
          widget.image.height,
          frame.aspectRatio,
        );

  void _applyFrameOverride(AvatarFrameSpec? next) {
    setState(() {
      _frame = next;
      _selection = _initialSelection(next);
    });
  }

  Future<void> _save() async {
    setState(() => _saving = true);
    try {
      final bytes = await _renderCroppedImage(
        widget.image,
        _selection,
        frame: _frame,
        jpegQuality: 85,
      );
      if (mounted && bytes != null) {
        Navigator.pop(context, bytes);
      }
    } catch (e) {
      if (mounted) toast(context, 'Không cắt được ảnh: $e');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  void _resetToFull() {
    setState(() => _selection = _initialSelection(_frame));
  }

  @override
  Widget build(BuildContext context) {
    final fixed = _frame != null;
    final settingSpec = appSettings.avatarFrameSpec;
    final options = <(String key, String label, AvatarFrameSpec? spec)>[
      ('free', 'Tự do', null),
      if (settingSpec != null && settingSpec.mode == AvatarFrameMode.custom)
        ('custom', 'Ảnh mẫu (${settingSpec.dimensionLabel})', settingSpec),
      (
        'ratio16x9',
        '16:9',
        const AvatarFrameSpec(
          mode: AvatarFrameMode.ratio16x9,
          width: 1280,
          height: 720,
        ),
      ),
      (
        'ratio4x3',
        '4:3',
        const AvatarFrameSpec(
          mode: AvatarFrameMode.ratio4x3,
          width: 1200,
          height: 900,
        ),
      ),
      (
        'ratio1x1',
        '1:1',
        const AvatarFrameSpec(
          mode: AvatarFrameMode.ratio1x1,
          width: 1000,
          height: 1000,
        ),
      ),
      (
        'ratio2x3',
        '2:3',
        const AvatarFrameSpec(
          mode: AvatarFrameMode.ratio2x3,
          width: 800,
          height: 1200,
        ),
      ),
    ];

    return Scaffold(
      appBar: AppBar(
        title: const Text('Khoanh vùng ảnh đại diện'),
        actions: [
          PopupMenuButton<String>(
            tooltip: 'Tỉ lệ khung',
            enabled: !_saving,
            onSelected: (key) {
              final chosen = options.where((o) => o.$1 == key).firstOrNull;
              if (chosen != null) _applyFrameOverride(chosen.$3);
            },
            itemBuilder: (_) => [
              for (final o in options)
                CheckedPopupMenuItem(
                  value: o.$1,
                  checked:
                      (_frame == null && o.$3 == null) ||
                      (_frame != null &&
                          o.$3 != null &&
                          _frame!.mode == o.$3!.mode &&
                          _frame!.width == o.$3!.width &&
                          _frame!.height == o.$3!.height),
                  child: Text(o.$2),
                ),
            ],
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(Icons.aspect_ratio, size: 18),
                  const SizedBox(width: 4),
                  Text(_frame?.mode.label.replaceAll('…', '') ?? 'Tự do'),
                ],
              ),
            ),
          ),
          TextButton(
            onPressed: _saving ? null : _resetToFull,
            child: Text(fixed ? 'Vừa khung lớn nhất' : 'Chọn toàn ảnh'),
          ),
        ],
      ),
      body: SafeArea(
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.all(12),
              child: Text(
                fixed
                    ? 'Kéo khung để di chuyển, kéo góc hoặc chụm để phóng to/thu nhỏ (${_frame!.dimensionLabel}).'
                    : 'Kéo để khoanh vùng cần chụp. Kéo lại để chọn vùng khác.',
              ),
            ),
            Expanded(
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final size = constraints.biggest;
                  final imgW = widget.image.width.toDouble();
                  final imgH = widget.image.height.toDouble();
                  final fitted = applyBoxFit(
                    BoxFit.contain,
                    Size(imgW, imgH),
                    size,
                  );
                  final bounds = Alignment.center.inscribe(
                    fitted.destination,
                    Offset.zero & size,
                  );

                  Offset normalized(Offset point) => Offset(
                    ((point.dx - bounds.left) / bounds.width).clamp(0, 1),
                    ((point.dy - bounds.top) / bounds.height).clamp(0, 1),
                  );

                  Rect selectionInBounds() => Rect.fromLTRB(
                    bounds.left + _selection.left * bounds.width,
                    bounds.top + _selection.top * bounds.height,
                    bounds.left + _selection.right * bounds.width,
                    bounds.top + _selection.bottom * bounds.height,
                  );

                  return GestureDetector(
                    key: const Key('picture-crop-area'),
                    dragStartBehavior: DragStartBehavior.down,
                    behavior: HitTestBehavior.opaque,
                    onScaleStart: _saving
                        ? null
                        : (details) {
                            if (_frame == null) {
                              _dragMode = _CropDragMode.freeDraw;
                              _anchor = normalized(details.localFocalPoint);
                              setState(
                                () => _selection = Rect.fromPoints(
                                  _anchor!,
                                  _anchor!,
                                ),
                              );
                              return;
                            }
                            _startSelection = _selection;
                            _startFocal = details.localFocalPoint;
                            if (details.pointerCount >= 2) {
                              _dragMode = _CropDragMode.pinch;
                              return;
                            }
                            final box = selectionInBounds();
                            final p = details.localFocalPoint;
                            const hit = 26.0;
                            final corners = [
                              (box.topLeft, box.bottomRight, -1, -1),
                              (box.topRight, box.bottomLeft, 1, -1),
                              (box.bottomLeft, box.topRight, -1, 1),
                              (box.bottomRight, box.topLeft, 1, 1),
                            ];
                            (Offset, Offset, int, int)? hitCorner;
                            double bestDist = hit;
                            for (final c in corners) {
                              final d = (p - c.$1).distance;
                              if (d <= bestDist) {
                                bestDist = d;
                                hitCorner = c;
                              }
                            }
                            if (hitCorner != null) {
                              _dragMode = _CropDragMode.corner;
                              final opp = hitCorner.$2;
                              _fixedCornerPx = Offset(
                                ((opp.dx - bounds.left) / bounds.width)
                                        .clamp(0.0, 1.0) *
                                    imgW,
                                ((opp.dy - bounds.top) / bounds.height)
                                        .clamp(0.0, 1.0) *
                                    imgH,
                              );
                              _cornerSignX = hitCorner.$3;
                              _cornerSignY = hitCorner.$4;
                              return;
                            }
                            _dragMode = _CropDragMode.move;
                          },
                    onScaleUpdate: _saving
                        ? null
                        : (details) {
                            if (_frame == null) {
                              setState(
                                () => _selection = Rect.fromPoints(
                                  _anchor!,
                                  normalized(details.localFocalPoint),
                                ),
                              );
                              return;
                            }
                            final spec = _frame!;
                            final startSel = _startSelection ?? _selection;
                            final ratio = spec.aspectRatio;
                            final minW = math.min(
                              48.0,
                              math.min(imgW, imgH * ratio),
                            );

                            if (details.pointerCount >= 2 ||
                                _dragMode == _CropDragMode.pinch ||
                                (details.scale - 1.0).abs() > 0.01) {
                              final maxFit = maxCenteredNormalizedRect(
                                widget.image.width,
                                widget.image.height,
                                ratio,
                              );
                              final maxW = maxFit.width * imgW;
                              final cx =
                                  (startSel.left + startSel.width / 2) * imgW;
                              final cy =
                                  (startSel.top + startSel.height / 2) * imgH;
                              final wPx = (startSel.width * imgW * details.scale)
                                  .clamp(minW, maxW);
                              final hPx = wPx / ratio;
                              final leftPx = (cx - wPx / 2).clamp(
                                0.0,
                                imgW - wPx,
                              );
                              final topPx = (cy - hPx / 2).clamp(
                                0.0,
                                imgH - hPx,
                              );
                              setState(
                                () => _selection = Rect.fromLTWH(
                                  leftPx / imgW,
                                  topPx / imgH,
                                  wPx / imgW,
                                  hPx / imgH,
                                ),
                              );
                              return;
                            }

                            if (_dragMode == _CropDragMode.corner &&
                                _fixedCornerPx != null) {
                              final anchor = _fixedCornerPx!;
                              final sx = _cornerSignX ?? 1;
                              final sy = _cornerSignY ?? 1;
                              final pNorm = normalized(details.localFocalPoint);
                              final px = pNorm.dx * imgW;
                              final py = pNorm.dy * imgH;
                              final rawDx = sx > 0 ? px - anchor.dx : anchor.dx - px;
                              final rawDy = sy > 0 ? py - anchor.dy : anchor.dy - py;
                              final availW = sx > 0 ? imgW - anchor.dx : anchor.dx;
                              final availH = sy > 0 ? imgH - anchor.dy : anchor.dy;
                              final maxW = math.min(availW, availH * ratio);
                              final desiredW = math.max(
                                rawDx,
                                rawDy * ratio,
                              );
                              final wPx = desiredW.clamp(
                                math.min(minW, maxW),
                                maxW,
                              );
                              final hPx = wPx / ratio;
                              final leftPx = sx > 0 ? anchor.dx : anchor.dx - wPx;
                              final topPx = sy > 0 ? anchor.dy : anchor.dy - hPx;
                              setState(
                                () => _selection = Rect.fromLTWH(
                                  (leftPx / imgW).clamp(0.0, 1.0),
                                  (topPx / imgH).clamp(0.0, 1.0),
                                  (wPx / imgW).clamp(0.0, 1.0),
                                  (hPx / imgH).clamp(0.0, 1.0),
                                ),
                              );
                              return;
                            }

                            final focalDelta =
                                details.localFocalPoint -
                                (_startFocal ?? details.localFocalPoint);
                            final dxPx = focalDelta.dx / bounds.width * imgW;
                            final dyPx = focalDelta.dy / bounds.height * imgH;
                            final wPx = startSel.width * imgW;
                            final hPx = startSel.height * imgH;
                            final leftPx = (startSel.left * imgW + dxPx).clamp(
                              0.0,
                              math.max(0.0, imgW - wPx),
                            );
                            final topPx = (startSel.top * imgH + dyPx).clamp(
                              0.0,
                              math.max(0.0, imgH - hPx),
                            );
                            setState(
                              () => _selection = Rect.fromLTWH(
                                leftPx / imgW,
                                topPx / imgH,
                                wPx / imgW,
                                hPx / imgH,
                              ),
                            );
                          },
                    child: CustomPaint(
                      size: size,
                      painter: _CropPainter(
                        widget.image,
                        bounds,
                        _selection,
                        fixedRatio: fixed,
                      ),
                    ),
                  );
                },
              ),
            ),
            Padding(
              padding: const EdgeInsets.all(12),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TextButton(
                    onPressed: _saving ? null : () => Navigator.pop(context),
                    child: const Text('Huỷ'),
                  ),
                  const SizedBox(width: 12),
                  FilledButton(
                    onPressed:
                        _saving ||
                            _selection.width * widget.image.width < 1 ||
                            _selection.height * widget.image.height < 1
                        ? null
                        : _save,
                    child: Text(_saving ? 'Đang cắt…' : 'Dùng vùng đã chọn'),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _CropPainter extends CustomPainter {
  _CropPainter(
    this.image,
    this.bounds,
    this.selection, {
    required this.fixedRatio,
  });
  final ui.Image image;
  final Rect bounds, selection;
  final bool fixedRatio;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawImageRect(
      image,
      Rect.fromLTWH(0, 0, image.width.toDouble(), image.height.toDouble()),
      bounds,
      Paint(),
    );
    final selected = Rect.fromLTRB(
      bounds.left + selection.left * bounds.width,
      bounds.top + selection.top * bounds.height,
      bounds.left + selection.right * bounds.width,
      bounds.top + selection.bottom * bounds.height,
    );
    final shade = Path()
      ..fillType = PathFillType.evenOdd
      ..addRect(Offset.zero & size)
      ..addRect(selected);
    canvas.drawPath(shade, Paint()..color = Colors.black54);
    canvas.drawRect(
      selected,
      Paint()
        ..color = Colors.white
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2,
    );
    if (fixedRatio) {
      final dotPaint = Paint()..color = Colors.white;
      for (final corner in [
        selected.topLeft,
        selected.topRight,
        selected.bottomLeft,
        selected.bottomRight,
      ]) {
        canvas.drawCircle(corner, 5, dotPaint);
      }
    }
  }

  @override
  bool shouldRepaint(_CropPainter old) =>
      image != old.image ||
      bounds != old.bounds ||
      selection != old.selection ||
      fixedRatio != old.fixedRatio;
}
