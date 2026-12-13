import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import '../services/pc_link.dart';
import '../services/pc_sync.dart';
import '../services/subtitle_store.dart';
import 'common.dart';

/// Asks for the computer's address and pairing code (both shown in the
/// computer app) and checks they work. True when paired.
Future<bool> pairWithPc(BuildContext context) async {
  final link = PcLink.instance;
  await link.load();
  if (!context.mounted) return false;
  final ok = await showDialog<bool>(
    context: context,
    builder: (_) => _PairDialog(address: link.address),
  );
  return ok == true;
}

class _PairDialog extends StatefulWidget {
  const _PairDialog({required this.address});
  final String address;

  @override
  State<_PairDialog> createState() => _PairDialogState();
}

class _PairDialogState extends State<_PairDialog> {
  late final _address = TextEditingController(text: widget.address);
  final _code = TextEditingController();
  String _error = '';
  bool _busy = false;

  @override
  void dispose() {
    _address.dispose();
    _code.dispose();
    super.dispose();
  }

  Future<void> _pair() async {
    setState(() {
      _busy = true;
      _error = '';
    });
    try {
      final name = await PcLink.instance.pair(_address.text, _code.text);
      if (!mounted) return;
      toast(context, 'Đã ghép đôi với $name');
      Navigator.pop(context, true);
    } on PcSyncError catch (e) {
      if (mounted) setState(() => _error = e.message);
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('Ghép đôi với máy tính'),
    content: SingleChildScrollView(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            'Mở app Video Sub trên máy tính, rồi nhập địa chỉ và mã ghép đôi '
            'nó hiện. Điện thoại và máy tính phải cùng mạng Wi-Fi.',
          ),
          const SizedBox(height: 12),
          ClearableField(
            controller: _address,
            label: 'Địa chỉ máy tính (vd 192.168.1.5)',
          ),
          const SizedBox(height: 8),
          ClearableField(
            controller: _code,
            label: 'Mã ghép đôi (XXXX-XXXX-XXXX)',
          ),
          if (_error.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text(
              _error,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          ],
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: _busy ? null : () => Navigator.pop(context, false),
        child: const Text('Huỷ'),
      ),
      FilledButton(
        onPressed: _busy ? null : _pair,
        child: _busy
            ? const SizedBox(
                width: 18,
                height: 18,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            : const Text('Ghép đôi'),
      ),
    ],
  );
}

/// Sends [films] to the computer, pairing first if needed, and says how it
/// went. True when sent.
Future<bool> sendToPc(BuildContext context, List<SubsInfo> films) async {
  final link = PcLink.instance;
  await link.load();
  if (!link.paired) {
    if (!context.mounted || !await pairWithPc(context)) return false;
  }
  if (films.any((s) => link.needsPhone(s.id))) {
    if (!context.mounted) return false;
    final send = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Nên làm trên điện thoại'),
        content: const Text(
          'Máy tính từng không mở được link của phim này. Link có thể hết hạn hoặc bị khoá theo IP.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Huỷ'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Vẫn gửi'),
          ),
        ],
      ),
    );
    if (send != true) return false;
  }
  try {
    final n = await link.send(films);
    if (context.mounted) {
      toast(context, 'Đã gửi $n phim sang máy tính; phụ đề tự về khi xong');
    }
    return true;
  } on PcSyncError catch (e) {
    if (context.mounted) toast(context, e.message);
  } catch (e) {
    if (context.mounted) toast(context, 'Chưa gửi được: $e');
  }
  return false;
}

/// "Máy tính đang làm": the films on the computer and how each is going.
class PcWorkCard extends StatelessWidget {
  const PcWorkCard({super.key});

  String _state(PcJobStatus? s) => switch (s?.state) {
    null => 'Đã gửi, chờ máy tính trả lời',
    PcJobState.queued => 'Đang chờ đến lượt',
    PcJobState.working =>
      'Đang làm${s!.progress == null ? '' : ' ${(s.progress! * 100).round()}%'}'
          '${s.lines > 0 ? ' · ${s.lines} câu' : ''}'
          '${s.detail.isEmpty ? '' : ' · ${s.detail}'}',
    PcJobState.done => 'Xong, đang mang về',
    PcJobState.failed => 'Lỗi: ${s!.detail}',
  };

  @override
  Widget build(BuildContext context) {
    final link = PcLink.instance;
    return ListenableBuilder(
      listenable: Listenable.merge([link.sent, link.status, link.problem]),
      builder: (context, _) {
        final sent = link.sent.value.values.toList()
          ..sort((a, b) => a.sentAt.compareTo(b.sentAt));
        if (sent.isEmpty) return const SizedBox.shrink();
        final theme = Theme.of(context);
        return Card(
          margin: const EdgeInsets.fromLTRB(12, 12, 12, 4),
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const Icon(Icons.computer),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        'Máy tính đang làm ${sent.length} phim',
                        style: theme.textTheme.titleSmall,
                      ),
                    ),
                    TextButton(
                      onPressed: () async {
                        final n = await link.refresh();
                        if (context.mounted) {
                          toast(
                            context,
                            n > 0
                                ? 'Đã nhận $n phụ đề từ máy tính'
                                : link.problem.value.isNotEmpty
                                ? link.problem.value
                                : 'Chưa có phim nào xong',
                          );
                        }
                      },
                      child: const Text('Cập nhật'),
                    ),
                  ],
                ),
                if (link.problem.value.isNotEmpty)
                  Text(
                    link.problem.value,
                    style: TextStyle(color: theme.colorScheme.error),
                  ),
                for (final job in sent) ...[
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              job.title.isEmpty ? 'Phim' : job.title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            Text(
                              _state(link.status.value[job.id]),
                              style: theme.textTheme.bodySmall,
                            ),
                            if (link.status.value[job.id]?.progress
                                case final double p)
                              Padding(
                                padding: const EdgeInsets.only(top: 4),
                                child: LinearProgressIndicator(
                                  value: p,
                                  minHeight: 3,
                                ),
                              ),
                          ],
                        ),
                      ),
                      IconButton(
                        tooltip: 'Lấy về làm trên điện thoại',
                        icon: const Icon(Icons.phone_iphone),
                        onPressed: () async {
                          try {
                            await link.cancel([job.id]);
                          } catch (e) {
                            if (context.mounted) toast(context, '$e');
                          }
                        },
                      ),
                    ],
                  ),
                ],
              ],
            ),
          ),
        );
      },
    );
  }
}

/// Saves [films] as a JSON file for the computer app (Tệp, Drive, Zalo…).
/// Work on them stops on the phone. True when saved.
Future<bool> exportJobsFile(BuildContext context, List<SubsInfo> films) async {
  try {
    await PcLink.instance.load();
    if (!context.mounted) return false;
    final code = PcLink.instance.paired
        ? ''
        : await askText(context, 'Mã ghép đôi trên máy tính');
    if (code == null) return false;
    final text = await PcLink.exportJobs(films, code: code);
    final saved = await FilePicker.saveFile(
      fileName: datedFileName('viec'),
      bytes: Uint8List.fromList(utf8.encode(text)),
      mimeType: 'application/json',
      dialogTitle: 'Lưu file việc cho máy tính',
    );
    if (saved == null) return false;
    if (context.mounted) {
      toast(
        context,
        'Đã lưu file ${films.length} phim. Mở file này trong app máy tính '
        '(đã mã hoá bằng mã ghép đôi)',
      );
    }
    return true;
  } on PcSyncError catch (e) {
    if (context.mounted) toast(context, e.message);
  } catch (e) {
    if (context.mounted) toast(context, 'Chưa lưu được file: $e');
  }
  return false;
}

/// Opens the subtitles file the computer app saved and adds them to the
/// store (the phone's own lines stay).
Future<int> importResultsFile(BuildContext context) async {
  final picked = await FilePicker.pickFiles(type: FileType.any);
  final path = picked.isEmpty ? null : picked.first.path;
  if (path == null) return 0;
  try {
    final file = File(path);
    if (await file.length() > 200 * 1024 * 1024) {
      throw const PcSyncError('File quá lớn, không phải file phụ đề');
    }
    final n = await PcLink.instance.importResults(await file.readAsString());
    if (context.mounted) toast(context, 'Đã nhận $n phụ đề từ máy tính');
    return n;
  } on PcSyncError catch (e) {
    if (context.mounted) toast(context, e.message);
  } catch (e) {
    if (context.mounted) toast(context, 'Không đọc được file: $e');
  }
  return 0;
}
