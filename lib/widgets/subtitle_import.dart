import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;

import '../models/cue.dart';
import '../models/subtitle_file.dart';
import '../services/app_settings.dart';
import '../services/batch_retranslate.dart';
import '../services/openrouter_translator.dart';
import '../services/translator.dart';
import 'common.dart';
import 'picture_picker.dart';

typedef AiLanguageDetector = Future<String?> Function(List<Cue> cues);

/// Uses the configured AI model to identify the subtitle language code from
/// [kSubtitleLanguages] using representative lines from [cues]. Returns null
/// when AI is unconfigured or cannot determine the language.
Future<String?> detectSubtitleLanguageWithAi(
  List<Cue> cues, {
  OpenRouterTranslator? summarizer,
}) async {
  final sample = sampleLinesForDetection(cues);
  if (sample.isEmpty) return null;
  final ai = summarizer ?? Translator.createSummarizer();
  if (ai == null) return null;
  final instruction =
      'Identify the main spoken language of these subtitle lines. '
      'Reply with ONLY one ISO language code from: '
      '${kSubtitleLanguages.keys.join(", ")}. '
      'Do not include any explanation or punctuation.';
  try {
    final reply = await ai
        .askModel(
          instruction,
          {'lines': sample},
          tokens: 40,
          modelOverride: ai.summaryModel,
          providerOverride: ai.summaryProvider,
          apiKeyOverride: ai.summaryApiKey,
          endpointOverride: ai.summaryEndpoint,
        )
        .timeout(const Duration(seconds: 12));
    return parseSubtitleLanguageCode(reply);
  } catch (_) {
    return null;
  } finally {
    if (summarizer == null) await ai.dispose();
  }
}

/// Queues non-blocking background translation (and AI summary/metadata when
/// configured) for an already-saved imported subtitle entry or local video.
void enqueueImportedSubtitleTranslation(
  String videoId, {
  void Function(String? error)? onDone,
}) {
  BatchRetranslate.enqueue(
    [videoId],
    resummarize: true,
    requireSummary: false,
    replaceExisting: true,
    onFilmDone: onDone == null ? null : (_, err) => onDone(err),
  );
}

/// Queues non-blocking AI context, title & tag generation for an imported
/// subtitle file whose lines do not need translation (e.g. already Vietnamese).
void enqueueImportedSubtitleContextOnly(
  String videoId, {
  void Function(String? error)? onDone,
}) {
  BatchRetranslate.enqueueRetitle(
    [videoId],
    replaceTags: false,
    onFilmDone: onDone == null ? null : (_, err) => onDone(err),
  );
}

/// Subtitles read from a file, ready to be used immediately or translated
/// asynchronously in the background.
class ImportedSubtitles {
  const ImportedSubtitles({
    required this.cues,
    required this.language,
    required this.fileName,
    this.picture,
    this.translateInBackground = false,
    this.summarizeContextInBackground = false,
  });

  /// [Cue.text] is initially the original line when [translateInBackground] is
  /// true (and [Cue.source] preserves it for background translation).
  final List<Cue> cues;
  final String language;
  final String fileName;
  final Uint8List? picture;
  final bool translateInBackground;
  final bool summarizeContextInBackground;
}

/// Lets the user pick a subtitle file, check/auto-detect its language with AI,
/// and choose whether to translate it to Vietnamese in the background.
/// Returns null when cancelled.
Future<ImportedSubtitles?> importSubtitleFile(
  BuildContext context, {
  CapturePicture? capture,
  AiLanguageDetector? detectLanguage,
  String? path,
}) async {
  var chosen = path;
  if (chosen == null) {
    // Any type: iOS greys out .srt/.ass when filtering by extension.
    final picked = await FilePicker.pickFiles(type: FileType.any);
    chosen = picked.isEmpty ? null : picked.first.path;
  }
  if (chosen == null || !context.mounted) return null;
  final file = chosen;

  List<Cue> cues;
  try {
    // Subtitle files are small; a film picked by mistake must not be read
    // into memory.
    if (await File(file).length() > 20 * 1024 * 1024) {
      if (context.mounted) {
        toast(
          context,
          'File quá lớn, không phải file phụ đề (.srt, .vtt, .ass)',
        );
      }
      return null;
    }
    final text = decodeSubtitleBytes(await File(file).readAsBytes());
    cues = parseSubtitleFile(text);
  } catch (e) {
    if (context.mounted) toast(context, 'Không đọc được file: $e');
    return null;
  }
  if (!context.mounted) return null;
  if (cues.isEmpty) {
    toast(
      context,
      'File này không có dòng phụ đề nào (cần .srt, .vtt hoặc .ass)',
    );
    return null;
  }

  final choice = await showModalBottomSheet<(String, bool, Uint8List?, bool)>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (_) => SubtitleImportSheet(
      fileName: p.basename(file),
      cues: cues,
      capture: capture,
      detectLanguage: detectLanguage,
    ),
  );
  if (choice == null || !context.mounted) return null;
  final (language, translate, picture, summarizeContext) = choice;

  final rawCues = [
    for (final c in cues)
      Cue(start: c.start, end: c.end, text: c.text, source: c.text),
  ];
  return ImportedSubtitles(
    cues: rawCues,
    language: language,
    fileName: p.basename(file),
    picture: picture,
    translateInBackground: translate,
    summarizeContextInBackground: !translate && summarizeContext,
  );
}

/// Translates a file while keeping successful lines available for retry.
Future<List<Cue>?> translateImportedCues(
  BuildContext context,
  List<Cue> cues,
  String language, {
  Translator? translator,
}) => showDialog<List<Cue>>(
  context: context,
  barrierDismissible: false,
  builder: (_) =>
      _TranslateDialog(cues: cues, language: language, translator: translator),
);

/// Shifts every line by [seconds]; negative shows them earlier.
List<Cue> shiftCues(List<Cue> cues, double seconds) => [
  for (final c in cues)
    if (c.end + seconds > 0)
      Cue(
        start: (c.start + seconds).clamp(0, double.infinity).toDouble(),
        end: c.end + seconds,
        text: c.text,
        source: c.source,
      ),
];

/// Modal bottom sheet allowing the user to review the subtitle language
/// (heuristic + AI detection), toggle background translation, and attach a
/// thumbnail before importing.
class SubtitleImportSheet extends StatefulWidget {
  const SubtitleImportSheet({
    super.key,
    required this.fileName,
    required this.cues,
    this.capture,
    this.detectLanguage,
  });
  final CapturePicture? capture;
  final String fileName;
  final List<Cue> cues;
  final AiLanguageDetector? detectLanguage;

  @override
  State<SubtitleImportSheet> createState() => _SubtitleImportSheetState();
}

class _SubtitleImportSheetState extends State<SubtitleImportSheet> {
  Uint8List? _picture;
  bool _pictureBusy = false;
  late String _language = guessLanguage(widget.cues.map((c) => c.text));
  late bool _translate = _language != 'vi';
  late bool _summarizeContext =
      appSettings.filmPlanning &&
      (appSettings.resolveSummaryTarget()?.configured ?? false);
  bool _aiDetecting = false;
  String? _aiDetectedLanguage;
  bool _userPickedLanguage = false;
  bool _userToggledTranslate = false;

  @override
  void initState() {
    super.initState();
    unawaited(_detectLanguage());
  }

  Future<void> _detectLanguage() async {
    final canUseAi =
        widget.detectLanguage != null ||
        (appSettings.resolveSummaryTarget()?.configured ?? false);
    if (!canUseAi) return;
    _aiDetecting = true;
    final detector = widget.detectLanguage ?? detectSubtitleLanguageWithAi;
    final detected = await detector(widget.cues);
    if (!mounted) return;
    setState(() {
      _aiDetecting = false;
      if (detected != null && kSubtitleLanguages.containsKey(detected)) {
        _aiDetectedLanguage = detected;
        if (!_userPickedLanguage) {
          _language = detected;
          if (!_userToggledTranslate) _translate = detected != 'vi';
        }
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final preview = widget.cues.take(4).map((c) => c.text).join('\n');
    final canTranslate = Translator.available && _language != 'vi';
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('Nhập phụ đề', style: theme.textTheme.titleMedium),
              const SizedBox(height: 4),
              Text(
                '${widget.fileName} · ${widget.cues.length} dòng · '
                'dài ${formatTime(widget.cues.last.end)}',
                style: theme.textTheme.bodySmall,
              ),
              const SizedBox(height: 12),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: theme.colorScheme.surfaceContainerHighest,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Text(
                  preview,
                  maxLines: 6,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              const SizedBox(height: 12),
              PicturePicker(
                capture: widget.capture,
                onChanged: (v) => _picture = v,
                onBusy: (v) => setState(() => _pictureBusy = v),
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  const Text('Phụ đề đang là: '),
                  const SizedBox(width: 8),
                  Expanded(
                    child: DropdownButton<String>(
                      isExpanded: true,
                      value: _language,
                      items: [
                        for (final e in kSubtitleLanguages.entries)
                          DropdownMenuItem(value: e.key, child: Text(e.value)),
                      ],
                      onChanged: (v) => setState(() {
                        _userPickedLanguage = true;
                        _language = v!;
                        _translate = v != 'vi';
                      }),
                    ),
                  ),
                ],
              ),
              if (_aiDetecting)
                Row(
                  children: [
                    const SizedBox(
                      width: 12,
                      height: 12,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        'Đang nhận diện ngôn ngữ bằng AI…',
                        style: theme.textTheme.bodySmall,
                      ),
                    ),
                  ],
                )
              else
                Text(
                  _aiDetectedLanguage != null
                      ? 'AI nhận diện: '
                            '${kSubtitleLanguages[_aiDetectedLanguage] ?? _aiDetectedLanguage} '
                            '($_aiDetectedLanguage) — sai có thể chọn lại.'
                      : 'App đoán ngôn ngữ từ nội dung, sai thì chọn lại.',
                  style: theme.textTheme.bodySmall,
                ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('Dịch sang tiếng Việt'),
                subtitle: Text(
                  !Translator.available
                      ? 'Máy này không có bộ dịch'
                      : _language == 'vi'
                      ? 'Phụ đề đã là tiếng Việt'
                      : appSettings.useCloud
                      ? 'Dịch ngầm qua ${Translator.label} (có thể rời trang ngay)'
                      : 'Dịch ngầm trên máy (lần đầu tải gói ~30 MB)',
                ),
                value: canTranslate && _translate,
                onChanged: canTranslate
                    ? (v) => setState(() {
                        _userToggledTranslate = true;
                        _translate = v;
                      })
                    : null,
              ),
              if (!(canTranslate && _translate) &&
                  (appSettings.resolveSummaryTarget()?.configured ?? false))
                CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  value: _summarizeContext,
                  onChanged: (v) =>
                      setState(() => _summarizeContext = v ?? false),
                  title: const Text('AI tạo lại bối cảnh, tiêu đề & tag'),
                  subtitle: const Text(
                    'Chạy nền từ lời thoại của file phụ đề vừa nhập',
                  ),
                ),
              const SizedBox(height: 8),
              SizedBox(
                width: double.infinity,
                child: FilledButton(
                  onPressed: _pictureBusy
                      ? null
                      : () => Navigator.pop(context, (
                          _language,
                          canTranslate && _translate,
                          _picture,
                          _summarizeContext,
                        )),
                  child: const Text('Nhập'),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Translates every line with a progress bar. Pops the translated lines,
/// or null when cancelled.
class _TranslateDialog extends StatefulWidget {
  const _TranslateDialog({
    required this.cues,
    required this.language,
    this.translator,
  });
  final List<Cue> cues;
  final String language;
  final Translator? translator;

  @override
  State<_TranslateDialog> createState() => _TranslateDialogState();
}

class _TranslateDialogState extends State<_TranslateDialog> {
  late final _translator = widget.translator ?? Translator.create(force: true);
  String _status = 'Đang chuẩn bị bộ dịch…';
  int _done = 0;
  final _translated = <String, String>{};
  bool _running = false;
  bool _cancelled = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _run();
  }

  @override
  void dispose() {
    _translator.dispose();
    super.dispose();
  }

  late final _flat = [
    for (final c in widget.cues) c.text.replaceAll(RegExp(r'\s*\n\s*'), ' '),
  ];

  void _complete() {
    Navigator.pop(context, [
      for (var i = 0; i < widget.cues.length; i++)
        Cue(
          start: widget.cues[i].start,
          end: widget.cues[i].end,
          text: _translated[_flat[i]] ?? widget.cues[i].text,
          source: widget.cues[i].text,
        ),
    ]);
  }

  Future<void> _run() async {
    if (_running) return;
    setState(() {
      _running = true;
      _error = null;
      _status = 'Đang chuẩn bị bộ dịch…';
    });
    final name = kSubtitleLanguages[widget.language] ?? widget.language;
    final missing = _flat
        .toSet()
        .where((t) => !_translated.containsKey(t))
        .toList();
    try {
      await _translator.prepare(widget.language);
      if (!mounted || _cancelled) return;
      setState(() => _status = 'Đang dịch $name → tiếng Việt');
      final got = await _translator.translateBatch(
        missing,
        widget.language,
        onProgress: (n) {
          if (mounted && !_cancelled) {
            setState(() {
              final count = _translated.length + n;
              _done = (count / _flat.toSet().length * widget.cues.length)
                  .round()
                  .clamp(0, widget.cues.length);
            });
          }
        },
      );
      if (!mounted || _cancelled) return;
      for (var i = 0; i < missing.length && i < got.length; i++) {
        final text = got[i]?.trim();
        if (text != null && text.isNotEmpty) _translated[missing[i]] = text;
      }
      _done = _flat.where(_translated.containsKey).length;
      if (_done < widget.cues.length) {
        setState(
          () => _error =
              '${widget.cues.length - _done} dòng chưa dịch được. '
              'Kiểm tra kết nối rồi thử lại; phần đã dịch vẫn được giữ.',
        );
        return;
      }
      _complete();
    } catch (e) {
      if (mounted && !_cancelled) {
        setState(() {
          _done = _flat.where(_translated.containsKey).length;
          _error = 'Dịch lỗi: $e';
        });
      }
    } finally {
      if (mounted) setState(() => _running = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final total = widget.cues.length;
    return AlertDialog(
      title: const Text('Dịch phụ đề'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(_error ?? _status),
          if (_error == null) ...[
            const SizedBox(height: 16),
            LinearProgressIndicator(value: _done == 0 ? null : _done / total),
            const SizedBox(height: 8),
            Text('$_done / $total dòng'),
          ],
        ],
      ),
      actions: [
        if (_error != null && !_running) ...[
          TextButton(
            onPressed: _complete,
            child: const Text('Nhập phần đã dịch'),
          ),
          FilledButton.icon(
            onPressed: _run,
            icon: const Icon(Icons.refresh),
            label: const Text('Thử lại'),
          ),
        ],
        TextButton(
          onPressed: () {
            _cancelled = true;
            Navigator.pop(context);
          },
          child: Text(_error == null ? 'Huỷ' : 'Đóng'),
        ),
      ],
    );
  }
}
