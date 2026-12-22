import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;

import '../services/app_backup.dart';
import '../services/cloud/storage_quota.dart' show formatBytes;
import 'common.dart';

/// Opens the local Backup & Restore dialog (.zip saved to `Documents/backups/`
/// and optionally exported to iCloud Drive / external folder).
Future<void> showBackupRestoreDialog(BuildContext context) => showDialog<void>(
  context: context,
  builder: (_) => const _BackupRestoreDialog(),
);

class _BackupRestoreDialog extends StatefulWidget {
  const _BackupRestoreDialog();

  @override
  State<_BackupRestoreDialog> createState() => _BackupRestoreDialogState();
}

class _BackupRestoreDialogState extends State<_BackupRestoreDialog> {
  BackupEstimate? _estimate;
  bool _includeMedia = false;
  bool _includeAudio = false;
  bool _includeSecrets = true;
  bool _busy = false;
  double? _progress;
  String? _status;
  File? _lastBackup;

  @override
  void initState() {
    super.initState();
    _loadEstimate();
  }

  Future<void> _loadEstimate() async {
    try {
      final est = await AppBackup.instance.estimate();
      if (!mounted) return;
      setState(() => _estimate = est);
    } catch (_) {}
  }

  Future<void> _runBackup() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _progress = null;
      _status = 'Đang chuẩn bị danh sách file…';
    });
    try {
      final res = await AppBackup.instance.createBackup(
        includeMedia: _includeMedia,
        includeAudio: _includeAudio,
        includeSecrets: _includeSecrets,
        onProgress: (done, total, label) {
          if (!mounted) return;
          setState(() {
            _progress = total > 0 ? (done / total).clamp(0.0, 1.0) : null;
            _status = 'Đang sao lưu ($done/$total): $label';
          });
        },
      );
      if (!mounted) return;
      setState(() {
        _progress = null;
        _lastBackup = res.file;
        _status =
            'Đã sao lưu ${res.fileCount} mục (${formatBytes(res.bytes)}) vào '
            'Tệp → Video Sub → backups/${p.basename(res.file.path)}';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _progress = null;
        _status = 'Lỗi khi sao lưu: $e';
      });
      toastError(context, 'Không sao lưu được: $e');
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _progress = null;
        });
      }
    }
  }

  Future<void> _exportCopy() async {
    final file = _lastBackup;
    if (file == null || _busy) return;
    try {
      final len = await file.length();
      // iOS FilePicker.saveFile requires passing full bytes in memory; large
      // archives (>150 MB) are already visible in Files -> Video Sub -> backups
      // and can be copied/moved from there without triggering OOM jetsam.
      if (len > 150 * 1024 * 1024) {
        if (!mounted) return;
        toast(
          context,
          'File sao lưu nặng ${formatBytes(len)} — hãy mở app Tệp → Video Sub → backups để copy/chia sẻ (tránh tràn RAM)',
          important: true,
        );
        return;
      }
      final saved = await FilePicker.saveFile(
        dialogTitle: 'Lưu bản sao lưu ra ngoài / iCloud',
        fileName: p.basename(file.path),
        bytes: await file.readAsBytes(),
      );
      if (!mounted || saved == null) return;
      toast(context, 'Đã lưu thêm bản sao ra $saved');
    } catch (e) {
      if (mounted) toastError(context, 'Chưa lưu ra ngoài được: $e');
    }
  }

  Future<void> _runRestore() async {
    if (_busy) return;
    final picked = await FilePicker.pickFiles(type: FileType.any);
    final path = picked.isEmpty ? null : picked.first.path;
    if (path == null || !mounted) return;

    final ok = await confirmMany(
      context,
      'Khôi phục dữ liệu từ sao lưu?',
      'Dữ liệu hiện tại trùng tên (phụ đề, trang đã lưu, cài đặt'
          '${_includeSecrets ? ', API key' : ''}) sẽ được ghi đè theo file '
          '"${p.basename(path)}".',
      action: 'Khôi phục',
    );
    if (!ok || !mounted) return;

    setState(() {
      _busy = true;
      _progress = null;
      _status = 'Đang khôi phục từ ${p.basename(path)}…';
    });
    try {
      final res = await AppBackup.instance.restoreFromFile(
        File(path),
        restoreSecrets: _includeSecrets,
        onProgress: (done, total, label) {
          if (!mounted) return;
          setState(() {
            _progress = total > 0 ? (done / total).clamp(0.0, 1.0) : null;
            _status = 'Đang khôi phục ($done/$total): $label';
          });
        },
      );
      if (!mounted) return;
      setState(() {
        _status =
            'Đã khôi phục ${res.restoredFiles} file, ${res.prefsCount} cài đặt'
            '${res.secretsCount > 0 ? ', ${res.secretsCount} key' : ''}.';
      });
      toast(
        context,
        'Khôi phục thành công (${res.restoredFiles} file)',
        important: true,
      );
      await _loadEstimate();
    } catch (e) {
      if (!mounted) return;
      setState(() => _status = 'Lỗi khi khôi phục: $e');
      toastError(context, 'Không khôi phục được: $e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final est = _estimate;
    return AlertDialog(
      title: const Text('Sao lưu & Khôi phục dữ liệu'),
      content: SizedBox(
        width: double.maxFinite,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Đóng gói toàn bộ phụ đề web, trang đã lưu, thư mục và cài đặt '
                'thành file .zip trong mục Tệp → Video Sub → backups để giữ an toàn '
                'khi cài lại qua SideStore/Sideloadly.'
                '${est == null ? '' : ' (Dữ liệu chính: ${formatBytes(est.coreBytes)})'}',
                style: Theme.of(context).textTheme.bodySmall,
              ),
              const SizedBox(height: 8),
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                value: _includeSecrets,
                onChanged: _busy
                    ? null
                    : (v) => setState(() => _includeSecrets = v ?? true),
                title: const Text('Kèm API key, Cloudflare R2 & mã khoá'),
                subtitle: const Text(
                  'Giữ file .zip ở nơi riêng tư nếu bật mục này',
                ),
              ),
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                value: _includeMedia,
                onChanged: _busy
                    ? null
                    : (v) => setState(() => _includeMedia = v ?? false),
                title: Text(
                  'Kèm video trên máy & Kho ẩn'
                  '${est == null ? '' : ' (${formatBytes(est.mediaBytes)})'}',
                ),
              ),
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                value: _includeAudio,
                onChanged: _busy
                    ? null
                    : (v) => setState(() => _includeAudio = v ?? false),
                title: Text(
                  'Kèm âm thanh đã giữ'
                  '${est == null ? '' : ' (${formatBytes(est.audioBytes)})'}',
                ),
              ),
              if (_busy) ...[
                const SizedBox(height: 8),
                LinearProgressIndicator(value: _progress),
              ],
              if (_status != null) ...[
                const SizedBox(height: 10),
                Text(_status!, style: Theme.of(context).textTheme.bodySmall),
              ],
              if (_lastBackup != null) ...[
                const SizedBox(height: 8),
                OutlinedButton.icon(
                  onPressed: _busy ? null : _exportCopy,
                  icon: const Icon(Icons.ios_share),
                  label: const Text('Lưu thêm bản ra ngoài / iCloud…'),
                ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: _busy ? null : () => Navigator.pop(context),
          child: const Text('Đóng'),
        ),
        OutlinedButton.icon(
          onPressed: _busy ? null : _runRestore,
          icon: const Icon(Icons.restore),
          label: const Text('Khôi phục (.zip)'),
        ),
        FilledButton.icon(
          onPressed: _busy ? null : _runBackup,
          icon: const Icon(Icons.save_alt),
          label: const Text('Sao lưu ngay'),
        ),
      ],
    );
  }
}
