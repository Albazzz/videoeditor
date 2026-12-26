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
  });

  final List<Cue> cues;

  /// Called with the index of a tapped line (for editing).
  final void Function(int index)? onTap;
  final ScrollController? controller;
  final bool shrinkWrap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    if (cues.isEmpty) {
      return const Padding(
        padding: EdgeInsets.all(24),
        child: Center(child: Text('Chưa có dòng phụ đề nào')),
      );
    }
    return ListView.separated(
      controller: controller,
      shrinkWrap: shrinkWrap,
      itemCount: cues.length,
      separatorBuilder: (_, _) => const Divider(height: 1),
      itemBuilder: (context, i) {
        final c = cues[i];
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
                    SelectableText(c.text),
                    if (showSource)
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
