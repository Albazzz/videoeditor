import '../widgets/media_browser.dart';
import 'package:flutter/material.dart';

class FolderMove {
  const FolderMove(this.apply);
  final Future<void> Function(String) apply;
}

/// A folder boundary shared by saved pages and the subtitle library.
class FolderGroupHeader extends StatelessWidget {
  const FolderGroupHeader({
    super.key,
    required this.title,
    required this.subtitle,
    required this.expanded,
    this.folderKey,
    this.isUnclassified = false,
    this.onTap,
    this.actions,
  });

  final String title;
  final String subtitle;
  final bool expanded;
  final String? folderKey;
  final bool isUnclassified;
  final VoidCallback? onTap;
  final Widget? actions;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return DragTarget<FolderMove>(
      onAcceptWithDetails: (d) =>
          d.data.apply(folderKey ?? (isUnclassified || onTap == null ? '' : title)),
      builder: (context, hover, _) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
        child: Material(
          color: hover.isEmpty
              ? colors.surfaceContainerHigh
              : colors.primaryContainer,
          shape: RoundedRectangleBorder(
            side: BorderSide(color: colors.outlineVariant),
            borderRadius: BorderRadius.vertical(
              top: const Radius.circular(12),
              bottom: Radius.circular(expanded ? 0 : 12),
            ),
          ),
          clipBehavior: Clip.antiAlias,
          child: ListTile(
            leading: Icon(
              isUnclassified || onTap == null
                  ? Icons.folder_off_outlined
                  : expanded
                  ? Icons.folder_open_outlined
                  : Icons.folder_outlined,
            ),
            title: Text(
              title,
              style: const TextStyle(fontWeight: FontWeight.w600),
            ),
            subtitle: Text(subtitle),
            onTap: onTap,
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (onTap != null)
                  Icon(expanded ? Icons.expand_less : Icons.expand_more),
                ?actions,
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Keeps each lazily built child visibly inside its folder's boundary.
class FolderGroupEntry extends StatelessWidget {
  const FolderGroupEntry({super.key, required this.child, required this.last});

  final Widget child;
  final bool last;

  @override
  Widget build(BuildContext context) {
    if (GridCard.of(context)) return child;
    final colors = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Material(
        color: colors.surfaceContainerLow,
        shape: RoundedRectangleBorder(
          side: BorderSide(color: colors.outlineVariant),
          borderRadius: BorderRadius.vertical(
            bottom: Radius.circular(last ? 12 : 0),
          ),
        ),
        clipBehavior: Clip.antiAlias,
        child: Padding(
          padding: const EdgeInsetsDirectional.only(start: 16),
          child: child,
        ),
      ),
    );
  }
}
