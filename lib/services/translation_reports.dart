import 'dart:convert';
import 'dart:io';
import 'package:file_picker/file_picker.dart';
import 'package:path_provider/path_provider.dart';
import '../models/cue.dart';

class TranslationReports {
  static Map<String, Object> build(List<Cue> cues, int index, String language) {
    final c = cues[index];
    Map<String, Object> line(Cue x) => {
      'start': x.start,
      'source': x.source,
      'translation': x.text,
    };
    return {
      ...line(c),
      'language': language,
      'provider': c.trace['provider'] ?? '',
      'model': c.trace['model'] ?? '',
      'request': c.trace['request'] ?? '',
      'before': cues
          .sublist((index - 3).clamp(0, index), index)
          .map(line)
          .toList(),
      'after': cues.skip(index + 1).take(3).map(line).toList(),
      'reportedAt': DateTime.now().toUtc().toIso8601String(),
    };
  }

  static Future<File> _file() async => File(
    '${(await getApplicationSupportDirectory()).path}/translation_reports.jsonl',
  );
  static Future<void> add(List<Cue> cues, int i, String language) async {
    final report = build(cues, i, language);
    await (await _file()).writeAsString(
      '${jsonEncode(report)}\n',
      mode: FileMode.append,
      flush: true,
    );
  }

  static Future<String> export() async {
    final f = await _file();
    if (!await f.exists()) return 'Chưa có báo cáo';
    final bytes = await f.readAsBytes();
    final path = await FilePicker.saveFile(
      fileName: 'bao-cao-dich.jsonl',
      bytes: bytes,
      dialogTitle: 'Xuất báo cáo dịch sai',
    );
    if (path == null) return 'Đã huỷ';
    if (Platform.isWindows || Platform.isMacOS || Platform.isLinux) {
      await File.fromUri(path).writeAsBytes(bytes);
    }
    return 'Đã lưu báo cáo dịch sai';
  }
}
