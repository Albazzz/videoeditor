import 'package:flutter/material.dart';

import '../models/cue.dart';
import 'common.dart';

/// Lists subtitle lines: time, Vietnamese text and the original speech.
class CueList extends StatelessWidget {
  const CueList({
    super.key,
    required this.cues,
    this.controller,
    this.shrinkWrap = false,
    this.onTap,
    this.indices,
    this.statusFor,
    this.emptyMessage = 'Chưa có dòng phụ đề nào',
  });

  final List<Cue> cues;
  final List<int>? indices;
  final String? Function(Cue cue)? statusFor;
  final String emptyMessage;

  /// Called with the index of a tapped line (for editing).
  final void Function(int index)? onTap;
  final ScrollController? controller;
  final bool shrinkWrap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final count = indices?.length ?? cues.length;
    if (count == 0) {
      return Padding(
        padding: const EdgeInsets.all(24),
        child: Center(child: Text(emptyMessage)),
      );
    }
    return ListView.separated(
      controller: controller,
      shrinkWrap: shrinkWrap,
      itemCount: count,
      separatorBuilder: (_, _) => const Divider(height: 1),
      itemBuilder: (context, rowIndex) {
        final i = indices?[rowIndex] ?? rowIndex;
        final c = cues[i];
        final status = statusFor?.call(c);
        final showSource = c.source.isNotEmpty && c.source != c.text;
        final tap = onTap;
        final row = Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SizedBox(
                width: 52,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('#${i + 1}', style: theme.textTheme.labelSmall),
                    Text(
                      formatTime(c.start),
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.primary,
                      ),
                    ),
                  ],
                ),
              ),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (status != null)
                      Text(
                        status,
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: theme.colorScheme.error,
                        ),
                      ),
                    SelectableText(c.text.isEmpty ? c.source : c.text),
                    if (showSource && c.text.isNotEmpty)
                      SelectableText(
                        c.source,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
        );
        if (tap == null) return row;
        return InkWell(onTap: () => tap(i), child: row);
      },
    );
  }
}
