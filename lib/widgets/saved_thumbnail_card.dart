import '../services/app_settings.dart';
import 'media_browser.dart';
import 'folder_group.dart';
import 'package:flutter/material.dart';

/// The photo remains in place while selecting; only its overlay changes.
class SavedThumbnailCard extends StatelessWidget {
  const SavedThumbnailCard({
    super.key,
    required this.picture,
    required this.child,
    required this.onTap,
    required this.onLongPress,
    required this.picking,
    required this.selected,
    this.actions,
    this.onSecondaryTap,
    this.sourceLabel,
    this.duration,
    this.badge,
    this.progress,
    this.compact,
    this.move,
  });
  final Widget picture, child;
  final Widget? actions;
  final VoidCallback? onTap, onLongPress, onSecondaryTap;
  final bool picking, selected;
  final String? sourceLabel, duration, badge;
  final double? progress;
  final Widget? compact;
  final Future<void> Function(String)? move;

  Widget _image(BuildContext context) {
    final drag = move;
    final image = InkWell(
      onTap: onTap,
      onLongPress: drag == null ? onLongPress : null,
      child: ListenableBuilder(
        listenable: appSettings,
        builder: (context, _) => AspectRatio(
          aspectRatio: appSettings.cardAspectRatio,
          child: picture,
        ),
      ),
    );
    if (drag == null) return image;
    final data = FolderMove(drag);
    const feedback = Material(
      color: Colors.transparent,
      child: Chip(
        avatar: Icon(Icons.drive_file_move_outline),
        label: Text('Chuyển vào thư mục'),
      ),
    );
    final desktop = {
      TargetPlatform.windows,
      TargetPlatform.macOS,
      TargetPlatform.linux,
    }.contains(Theme.of(context).platform);
    if (desktop) {
      return Draggable<FolderMove>(
        data: data,
        feedback: feedback,
        dragAnchorStrategy: pointerDragAnchorStrategy,
        child: image,
      );
    }
    return LongPressDraggable<FolderMove>(
      data: data,
      feedback: feedback,
      dragAnchorStrategy: pointerDragAnchorStrategy,
      onDraggableCanceled: (_, _) {
        if (context.mounted) onLongPress?.call();
      },
      child: image,
    );
  }

  /// Top strip used instead of the picture when [showPictures] is off.
  Widget _bar(BuildContext context) {
    final badges = [?badge, ?duration];
    return InkWell(
      onTap: onTap,
      onLongPress: onLongPress,
      child: SizedBox(
        height: kNoPictureBarHeight,
        child: Row(
          children: [
            if (picking)
              Checkbox(value: selected, onChanged: (_) => onTap?.call())
            else
              const SizedBox(width: 8),
            Expanded(
              child: ClipRect(
                child: Wrap(
                  spacing: 4,
                  runSpacing: 4,
                  children: [for (final b in badges) MediaBadge(b)],
                ),
              ),
            ),
            if (!picking && actions != null) actions!,
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<bool>(
    valueListenable: showPictures,
    builder: (context, pictures, _) => _card(context, pictures),
  );

  Widget _card(BuildContext context, bool pictures) {
    final colors = Theme.of(context).colorScheme;
    final grid = GridCard.of(context);
    final tile = child is ListTile ? child as ListTile : null;
    final card = Material(
      color: selected
          ? colors.secondaryContainer
          : colors.surfaceContainerLow,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(
          color: selected ? colors.primary : colors.outline,
          width: selected ? 2 : 1.5,
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (!pictures)
            _bar(context)
          else
            Stack(
              children: [
                _image(context),
                if (duration != null)
                  Positioned(
                    bottom: 6,
                    right: 5,
                    child: IgnorePointer(child: MediaBadge(duration!)),
                  ),
                if (badge != null)
                  Positioned(
                    left: 5,
                    bottom: 6,
                    right: duration == null ? 5 : 74,
                    child: IgnorePointer(
                      child: Align(
                        alignment: Alignment.centerLeft,
                        child: MediaBadge(badge!),
                      ),
                    ),
                  ),
                if (picking)
                  Positioned(
                    top: 8,
                    left: 8,
                    child: Material(
                      color: Colors.black54,
                      shape: const CircleBorder(),
                      child: Checkbox(
                        value: selected,
                        onChanged: (_) => onTap?.call(),
                      ),
                    ),
                  ),
                if (!picking && actions != null)
                  Positioned(
                    top: 8,
                    right: 8,
                    child: Material(
                      color: Colors.black54,
                      shape: const CircleBorder(),
                      child: actions,
                    ),
                  ),
              ],
            ),
          if (grid)
            if (progress != null)
              LinearProgressIndicator(value: progress, minHeight: 3)
            else
              const SizedBox(height: 3),
          if (!grid)
            if (sourceLabel case final String label when label.isNotEmpty)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 10, 16, 0),
                child: Row(
                  children: [
                    Icon(
                      Icons.public,
                      size: 15,
                      color: colors.onSurfaceVariant,
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.labelMedium
                            ?.copyWith(color: colors.onSurfaceVariant),
                      ),
                    ),
                  ],
                ),
              ),
          if (grid && tile != null)
            ListTile(
              contentPadding: const EdgeInsets.symmetric(horizontal: 9),
              minVerticalPadding: 4,
              dense: true,
              title: Stack(
                children: [
                  const ExcludeSemantics(child: Text(' \n ')),
                  ?tile.title,
                ],
              ),
              titleTextStyle: Theme.of(context).textTheme.titleSmall,
              subtitle:
                  compact ??
                  tile.subtitle ??
                  Text(
                    sourceLabel ?? '',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
              onTap: onTap,
              onLongPress: onLongPress,
            )
          else
            child,
        ],
      ),
    );
    return Padding(
      padding: grid
          ? EdgeInsets.zero
          : const EdgeInsets.symmetric(vertical: 10),
      child: onSecondaryTap == null || picking
          ? card
          : GestureDetector(
              behavior: HitTestBehavior.translucent,
              onSecondaryTap: onSecondaryTap,
              child: card,
            ),
    );
  }
}
