import 'dart:collection';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';

enum PlaybackCommandSource { user, app, page }

class PlaybackTraceEntry {
  const PlaybackTraceEntry({
    required this.at,
    required this.tabId,
    required this.videoId,
    required this.state,
    required this.source,
    required this.reason,
  });

  final DateTime at;
  final String tabId;
  final String videoId;
  final String state;
  final PlaybackCommandSource source;
  final String reason;

  Map<String, Object?> toJson() => {
    'at': at.toIso8601String(),
    'tab': tabId,
    'video': videoId,
    'state': state,
    'source': source.name,
    'reason': reason,
  };
}

/// Bounded privacy-safe ring log of playback transitions and commands.
/// Never stores URLs, cookies, tokens, titles, or subtitle lines.
class PlaybackTrace {
  PlaybackTrace._();
  static final instance = PlaybackTrace._();

  static const int maxEntries = 120;
  final _entries = ListQueue<PlaybackTraceEntry>();

  List<PlaybackTraceEntry> get entries => List.unmodifiable(_entries);

  static String anonTab(int tabId) => 't-$tabId';

  static String anonVideo(String raw) {
    if (raw.isEmpty) return 'v-none';
    final hex = sha256.convert(utf8.encode(raw)).toString();
    return 'v-${hex.substring(0, 8)}';
  }

  static String sanitizeReason(String reason) {
    var clean = reason
        .replaceAll(RegExp(r'https?://\S+'), '[url]')
        .replaceAll(
          RegExp(r'(cookie|token|auth|key|sig)=\S+', caseSensitive: false),
          '[redacted]',
        )
        .trim();
    if (clean.length > 64) clean = clean.substring(0, 64);
    return clean;
  }

  void record({
    required String tabId,
    required String videoId,
    required String state,
    required PlaybackCommandSource source,
    required String reason,
    DateTime? at,
  }) {
    if (_entries.length >= maxEntries) _entries.removeFirst();
    _entries.addLast(
      PlaybackTraceEntry(
        at: at ?? DateTime.now(),
        tabId: sanitizeReason(tabId),
        videoId: videoId.startsWith('v-') ? videoId : anonVideo(videoId),
        state: sanitizeReason(state),
        source: source,
        reason: sanitizeReason(reason),
      ),
    );
  }

  @visibleForTesting
  void clear() => _entries.clear();
}
