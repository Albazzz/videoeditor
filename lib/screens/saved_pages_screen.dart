import 'package:flutter/material.dart';

import 'subtitle_library_screen.dart';

/// The saved pages as a tab: a tap opens the page in the browser.
class SavedPagesScreen extends StatelessWidget {
  const SavedPagesScreen({
    super.key,
    this.visit = 0,
    this.active = true,
    this.source = const SubtitleLibrarySource(),
  });

  final int visit;
  final bool active;
  final SubtitleLibrarySource source;

  @override
  Widget build(BuildContext context) => SubtitleLibraryScreen(
    visit: visit,
    includeBookmarks: true,
    deferHeavy: !active,
    source: source,
  );
}
