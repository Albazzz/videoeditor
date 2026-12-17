import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';

import '../services/app_settings.dart';
import 'common.dart';

/// Shows a dialog to pick the fixed avatar crop aspect ratio & output size
/// (or pick a sample image whose dimensions define the frame).
Future<void> showAvatarFrameDialog(BuildContext context) => showDialog<void>(
  context: context,
  builder: (_) => const _AvatarFrameDialog(),
);

class _AvatarFrameDialog extends StatefulWidget {
  const _AvatarFrameDialog();

  @override
  State<_AvatarFrameDialog> createState() => _AvatarFrameDialogState();
}

class _AvatarFrameDialogState extends State<_AvatarFrameDialog> {
  bool _reading = false;

  Future<void> _pickSampleImage() async {
    setState(() => _reading = true);
    try {
      final Uint8List bytes;
      if (Platform.isAndroid || Platform.isIOS) {
        final file = await ImagePicker().pickImage(source: ImageSource.gallery);
        if (file == null) return;
        bytes = await file.readAsBytes();
      } else {
        final picked = await FilePicker.pickFiles(type: FileType.image);
        final path = picked.firstOrNull?.path ?? '';
        if (path.isEmpty) return;
        bytes = await File(path).readAsBytes();
      }
      if (bytes.isEmpty) return;
      final dims = await AppSettings.readSampleImageDimensions(bytes);
      if (dims == null) {
        if (mounted) toast(context, 'Không đọc được kích thước ảnh mẫu');
        return;
      }
      appSettings.setCustomAvatarFrame(dims.$1, dims.$2);
    } catch (e) {
      if (mounted) toast(context, 'Chưa đọc được ảnh mẫu: $e');
    } finally {
      if (mounted) setState(() => _reading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return ListenableBuilder(
      listenable: appSettings,
      builder: (context, _) {
        final spec = appSettings.avatarFrameSpec;
        return AlertDialog(
          title: const Text('Khung ảnh đại diện'),
          content: SizedBox(
            width: 360,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'Chọn tỉ lệ khung cố định để các thẻ phim hiển thị đều nhau '
                    'khi chụp hoặc chọn ảnh đại diện.',
                  ),
                  const SizedBox(height: 12),
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      for (final mode in AvatarFrameMode.values)
                        ChoiceChip(
                          label: Text(mode.label),
                          selected: appSettings.avatarFrameMode == mode,
                          onSelected: _reading
                              ? null
                              : (_) {
                                  if (mode == AvatarFrameMode.custom) {
                                    if (appSettings.avatarFrameWidth > 0 &&
                                        appSettings.avatarFrameHeight > 0) {
                                      appSettings.setAvatarFrameMode(mode);
                                    } else {
                                      _pickSampleImage();
                                    }
                                  } else {
                                    appSettings.setAvatarFrameMode(mode);
                                  }
                                },
                        ),
                    ],
                  ),
                  const SizedBox(height: 16),
                  if (spec != null) ...[
                    Center(
                      child: Container(
                        width: 150,
                        padding: const EdgeInsets.all(6),
                        decoration: BoxDecoration(
                          color: theme.colorScheme.surfaceContainerHighest,
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: AspectRatio(
                          aspectRatio: spec.aspectRatio,
                          child: Container(
                            decoration: BoxDecoration(
                              border: Border.all(
                                color: theme.colorScheme.primary,
                                width: 2,
                              ),
                              borderRadius: BorderRadius.circular(6),
                            ),
                            child: Center(
                              child: Text(
                                spec.dimensionLabel,
                                style: theme.textTheme.labelMedium?.copyWith(
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(height: 8),
                    Center(
                      child: Text(
                        'Xuất JPEG · ${spec.dimensionLabel} px',
                        style: theme.textTheme.bodySmall,
                      ),
                    ),
                  ] else
                    Text(
                      appSettings.avatarFrameMode == AvatarFrameMode.custom
                          ? 'Chưa chọn ảnh mẫu từ máy.'
                          : 'Đang dùng chế độ Tự do: kéo vùng bất kỳ.',
                      style: theme.textTheme.bodySmall,
                    ),
                  const SizedBox(height: 12),
                  OutlinedButton.icon(
                    onPressed: _reading ? null : _pickSampleImage,
                    icon: _reading
                        ? const SizedBox.square(
                            dimension: 14,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.photo_size_select_actual_outlined),
                    label: Text(
                      appSettings.avatarFrameWidth > 0
                          ? 'Chọn lại ảnh mẫu (${appSettings.avatarFrameWidth} × ${appSettings.avatarFrameHeight})'
                          : 'Chọn ảnh mẫu từ máy…',
                    ),
                  ),
                ],
              ),
            ),
          ),
          actions: [
            FilledButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Xong'),
            ),
          ],
        );
      },
    );
  }
}
