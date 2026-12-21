import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:video/models/cue.dart';
import 'package:video/services/batch_retranslate.dart';
import 'package:video/services/openrouter_translator.dart';
import 'package:video/services/subtitle_revision.dart';
import 'package:video/services/subtitle_store.dart';
import 'package:video/services/translator.dart';
import 'package:video/services/video_library.dart';

/// Translates every line to "VI:<source>".
class _FakeTranslator implements Translator {
  @override
  Future<void> prepare(String lang) async {}
  @override
  Future<String> translate(String text, String lang) async => 'VI:$text';
  @override
  Future<List<String?>> translateBatch(
    List<String> lines,
    String lang, {
    void Function(int done)? onProgress,
  }) async {
    onProgress?.call(lines.length);
    return [for (final l in lines) 'VI:$l'];
  }

  @override
  Future<void> dispose() async {}
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

SavedSubs _subs(String id, {String context = ''}) => SavedSubs(
  id: id,
  title: 'Phim $id',
  page: 'https://example.com/$id',
  source: 'https://example.com/$id.m3u8',
  language: 'zh',
  updated: DateTime(2026),
  cues: const [
    Cue(start: 0, end: 1, source: '你好', text: 'Chào'),
    Cue(start: 2, end: 3, source: '再见', text: 'Tạm biệt'),
  ],
  covered: const [(0.0, 3.0)],
  duration: 3,
  complete: true,
  filmContext: context,
);

void main() {
  late Directory dir;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('batch_retranslate');
    SubtitleStore.overrideDir = dir;
    SubtitleRevisionManager.overrideDir = dir;
  });

  tearDown(() async {
    await SubtitleRevisionManager.instance.resetForTest();
    SubtitleStore.overrideDir = null;
    SubtitleRevisionManager.overrideDir = null;
    try {
      await dir.delete(recursive: true);
    } catch (_) {}
  });

  test('summarizes films with no summary, then re-translates and saves', () async {
    await SubtitleStore.save(_subs('a'));
    await SubtitleStore.save(_subs('b', context: 'Tóm tắt cũ'));
    final summarized = <String>[];
    final prompts = <String>[];
    OpenRouterTranslator summarizer(String id) => OpenRouterTranslator(
      apiKey: 'k',
      model: 'm',
      client: MockClient((request) async {
        summarized.add(id);
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        prompts.add('${(body['messages'] as List).first['content']}');
        return http.Response.bytes(
          utf8.encode(
            jsonEncode({
              'choices': [
                {
                  'message': {'content': '1. Cổ trang\n2. Gặp nhau\n3. A ↔ B'},
                },
              ],
            }),
          ),
          200,
        );
      }),
    );
    final done = <String, String?>{};
    final added = BatchRetranslate.enqueue(
      ['a', 'b'],
      createSummarizer: summarizer,
      createTranslator:
          ({
            required videoId,
            required instruction,
            required filmContext,
            required contextBefore,
          }) => _FakeTranslator(),
      onFilmDone: (id, error) => done[id] = error,
    );
    expect(added, 2);
    await BatchRetranslate.idle();
    expect(done, {'a': null, 'b': null});
    // Only the film without a summary was summarized, with the 3-part prompt.
    expect(summarized, ['a']);
    expect(prompts.single, contains('Xưng hô lẫn nhau'));

    final a = (await SubtitleStore.load('a'))!;
    expect(a.filmContext, contains('Cổ trang'));
    expect([for (final c in a.cues) c.text], ['VI:你好', 'VI:再见']);
    expect([for (final c in a.cues) c.source], ['你好', '再见']);
    final b = (await SubtitleStore.load('b'))!;
    expect(b.filmContext, 'Tóm tắt cũ');
    expect([for (final c in b.cues) c.text], ['VI:你好', 'VI:再见']);
    expect(SubtitleRevisionManager.instance.jobFor('a')?.applied, isTrue);
    expect(BatchRetranslate.pending.value, 0);
  });

  test('skips a film with no summary when no summarizer is set up', () async {
    await SubtitleStore.save(_subs('c'));
    final done = <String, String?>{};
    BatchRetranslate.enqueue(
      ['c'],
      createSummarizer: (_) => null,
      createTranslator:
          ({
            required videoId,
            required instruction,
            required filmContext,
            required contextBefore,
          }) => _FakeTranslator(),
      onFilmDone: (id, error) => done[id] = error,
    );
    await BatchRetranslate.idle();
    expect(done['c'], isNotNull);
    final c = (await SubtitleStore.load('c'))!;
    expect(c.cues.first.text, 'Chào');
  });

  test('translates imported cues without summary when requireSummary is false', () async {
    await SubtitleStore.save(
      SavedSubs(
        id: 'imported_srt',
        title: 'movie.srt',
        page: '',
        source: '',
        language: 'en',
        updated: DateTime(2026),
        cues: const [
          Cue(start: 0, end: 1, source: 'Hello world', text: 'Hello world'),
          Cue(start: 2, end: 3, source: 'Goodbye', text: 'Goodbye'),
        ],
        covered: const [],
        duration: 3,
        complete: true,
        imported: true,
      ),
    );
    final done = <String, String?>{};
    BatchRetranslate.enqueue(
      ['imported_srt'],
      requireSummary: false,
      replaceExisting: true,
      createSummarizer: (_) => null,
      createTranslator:
          ({
            required videoId,
            required instruction,
            required filmContext,
            required contextBefore,
          }) => _FakeTranslator(),
      onFilmDone: (id, error) => done[id] = error,
    );
    await BatchRetranslate.idle();
    expect(done, {'imported_srt': null});
    final updated = (await SubtitleStore.load('imported_srt'))!;
    expect([for (final c in updated.cues) c.text], ['VI:Hello world', 'VI:Goodbye']);
    expect([for (final c in updated.cues) c.source], ['Hello world', 'Goodbye']);
  });

  test('translates local VideoItem imported subtitles in background and saves sidecar', () async {
    final videoFile = File('${dir.path}${Platform.pathSeparator}demo.mp4');
    await videoFile.writeAsBytes(const [0, 1, 2]);
    final item = VideoItem(videoFile, false);
    await VideoLibrary.saveCues(
      item,
      const [
        Cue(start: 0, end: 1, source: 'Good morning', text: 'Good morning'),
      ],
      language: 'en',
      complete: true,
      imported: true,
    );
    final videoId = 'file:${item.file.absolute.path}';
    final done = <String, String?>{};
    BatchRetranslate.enqueue(
      [videoId],
      requireSummary: false,
      createSummarizer: (_) => null,
      createTranslator:
          ({
            required videoId,
            required instruction,
            required filmContext,
            required contextBefore,
          }) => _FakeTranslator(),
      onFilmDone: (id, error) => done[id] = error,
    );
    await BatchRetranslate.idle();
    expect(done, {videoId: null});
    final savedCues = await VideoLibrary.loadCues(item);
    expect([for (final c in savedCues) c.text], ['VI:Good morning']);
    expect([for (final c in savedCues) c.source], ['Good morning']);
    expect(await item.srtFile.readAsString(), contains('VI:Good morning'));
  });
}
