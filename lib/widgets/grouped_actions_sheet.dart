import 'dart:async';

import 'package:flutter/material.dart';

/// Header displayed at the top of [showGroupedActions].
class GroupedSheetHeader {
  const GroupedSheetHeader({this.leading, required this.title, this.subtitle});

  final Widget? leading;
  final String title;
  final String? subtitle;
}

/// Prominent primary button shown directly below [GroupedSheetHeader].
class GroupedPrimaryAction {
  const GroupedPrimaryAction({
    required this.label,
    required this.icon,
    required this.onTap,
    this.active = false,
  });

  final String label;
  final IconData icon;
  final FutureOr<void> Function() onTap;
  final bool active;
}

/// Single row inside a [GroupedActionSection].
class GroupedActionItem {
  const GroupedActionItem({
    required this.label,
    required this.onTap,
    this.icon,
    this.value,
    this.subtitle,
    this.destructive = false,
    this.enabled = true,
  });

  final String label;
  final IconData? icon;
  final String? value;
  final String? subtitle;
  final FutureOr<void> Function() onTap;
  final bool destructive;
  final bool enabled;
}

/// Named group of [GroupedActionItem]s; empty groups are hidden automatically.
class GroupedActionSection {
  const GroupedActionSection({
    required this.title,
    required this.items,
    this.actionLabel,
    this.onAction,
    this.secondaryAction,
  });

  final String title;
  final List<GroupedActionItem> items;
  final String? actionLabel;
  final FutureOr<void> Function()? onAction;
  final GroupedPrimaryAction? secondaryAction;
}

bool _useDesktopDialog(BuildContext context) {
  final platform = Theme.of(context).platform;
  return platform == TargetPlatform.windows ||
      platform == TargetPlatform.macOS ||
      platform == TargetPlatform.linux ||
      MediaQuery.sizeOf(context).width >= 600;
}

/// Opens a scrollable, grouped action chooser: bottom sheet on narrow touch
/// screens (e.g. iPhone 428pt) and a centered max-480 dialog on Windows/desktop.
Future<void> showGroupedActions(
  BuildContext context, {
  GroupedSheetHeader? header,
  List<GroupedPrimaryAction> primary = const [],
  required List<GroupedActionSection> groups,
  VoidCallback? onDismissed,
}) async {
  final nonEmptyGroups = [
    for (final g in groups)
      if (g.items.isNotEmpty) g,
  ];
  if (primary.isEmpty && nonEmptyGroups.isEmpty) {
    onDismissed?.call();
    return;
  }

  final FutureOr<void> Function()? chosen;
  if (_useDesktopDialog(context)) {
    chosen = await showDialog<FutureOr<void> Function()>(
      context: context,
      requestFocus: false,
      builder: (ctx) => Dialog(
        insetPadding: const EdgeInsets.all(20),
        clipBehavior: Clip.antiAlias,
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxWidth: 480,
            maxHeight: MediaQuery.sizeOf(ctx).height * 0.85,
          ),
          child: _GroupedActionsBody(
            header: header,
            primary: primary,
            groups: nonEmptyGroups,
            isDialog: true,
          ),
        ),
      ),
    );
  } else {
    chosen = await showModalBottomSheet<FutureOr<void> Function()>(
      context: context,
      requestFocus: false,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (ctx) => SafeArea(
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.sizeOf(ctx).height * 0.85,
          ),
          child: _GroupedActionsBody(
            header: header,
            primary: primary,
            groups: nonEmptyGroups,
            isDialog: false,
          ),
        ),
      ),
    );
  }

  onDismissed?.call();
  if (chosen != null) {
    await chosen();
  }
}

class _GroupedActionsBody extends StatelessWidget {
  const _GroupedActionsBody({
    required this.header,
    required this.primary,
    required this.groups,
    required this.isDialog,
  });

  final GroupedSheetHeader? header;
  final List<GroupedPrimaryAction> primary;
  final List<GroupedActionSection> groups;
  final bool isDialog;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;

    return SingleChildScrollView(
      primary: false,
      padding: EdgeInsets.fromLTRB(16, isDialog ? 12 : 4, 16, 16),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (header != null) ...[
            Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                if (header!.leading != null) ...[
                  ClipRRect(
                    borderRadius: BorderRadius.circular(8),
                    child: SizedBox(
                      width: 60,
                      height: 44,
                      child: header!.leading!,
                    ),
                  ),
                  const SizedBox(width: 12),
                ],
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        header!.title,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.titleMedium,
                      ),
                      if (header!.subtitle != null &&
                          header!.subtitle!.isNotEmpty) ...[
                        const SizedBox(height: 2),
                        Text(
                          header!.subtitle!,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: colors.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                if (isDialog)
                  IconButton(
                    tooltip: 'Đóng',
                    onPressed: () => Navigator.pop(context),
                    icon: const Icon(Icons.close),
                  ),
              ],
            ),
            const SizedBox(height: 8),
          ] else if (isDialog) ...[
            Align(
              alignment: Alignment.centerRight,
              child: IconButton(
                tooltip: 'Đóng',
                onPressed: () => Navigator.pop(context),
                icon: const Icon(Icons.close),
              ),
            ),
          ],
          if (primary.isNotEmpty) ...[
            // Up to three side by side; more take a second row.
            for (final row in [
              if (primary.length <= 3)
                primary
              else ...[
                primary.sublist(0, (primary.length + 1) ~/ 2),
                primary.sublist((primary.length + 1) ~/ 2),
              ],
            ]) ...[
              Row(
                children: [
                  for (final (i, action) in row.indexed) ...[
                    if (i > 0) const SizedBox(width: 8),
                    Expanded(child: _PrimaryActionButton(action: action)),
                  ],
                ],
              ),
              const SizedBox(height: 8),
            ],
            const SizedBox(height: 2),
          ],
          for (var g = 0; g < groups.length; g++) ...[
            if (g > 0) const SizedBox(height: 12),
            Padding(
              padding: const EdgeInsets.only(left: 4, right: 4, bottom: 4),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      groups[g].title,
                      style: theme.textTheme.labelMedium?.copyWith(
                        color: colors.primary,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  if (groups[g].secondaryAction case final sec?) ...[
                    InkWell(
                      borderRadius: BorderRadius.circular(6),
                      onTap: () => Navigator.pop(context, sec.onTap),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              sec.icon,
                              size: 13,
                              color: sec.active ? Colors.amber : colors.primary,
                            ),
                            const SizedBox(width: 3),
                            Text(
                              sec.label,
                              style: theme.textTheme.labelMedium?.copyWith(
                                color: colors.primary,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                  ],
                  if (groups[g].actionLabel != null &&
                      groups[g].onAction != null)
                    InkWell(
                      borderRadius: BorderRadius.circular(6),
                      onTap: () =>
                          Navigator.pop(context, groups[g].onAction),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 1,
                        ),
                        child: Text(
                          groups[g].actionLabel!,
                          style: theme.textTheme.labelMedium?.copyWith(
                            color: colors.primary,
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
            Material(
              color: colors.surfaceContainerLow,
              borderRadius: BorderRadius.circular(12),
              clipBehavior: Clip.antiAlias,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (var i = 0; i < groups[g].items.length; i++) ...[
                    if (i > 0)
                      Divider(
                        height: 1,
                        thickness: 1,
                        color: colors.outlineVariant.withValues(alpha: 0.45),
                      ),
                    _GroupedActionTile(item: groups[g].items[i]),
                  ],
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _PrimaryActionButton extends StatelessWidget {
  const _PrimaryActionButton({required this.action});

  final GroupedPrimaryAction action;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final bg = action.active
        ? colors.primaryContainer
        : colors.secondaryContainer.withValues(alpha: 0.65);
    final fg = action.active
        ? colors.onPrimaryContainer
        : colors.onSecondaryContainer;
    return Material(
      color: bg,
      borderRadius: BorderRadius.circular(12),
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: () => Navigator.pop(context, action.onTap),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 10),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(action.icon, size: 22, color: fg),
              const SizedBox(height: 4),
              Text(
                action.label,
                maxLines: 2,
                textAlign: TextAlign.center,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.labelMedium?.copyWith(
                  color: fg,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _GroupedActionTile extends StatelessWidget {
  const _GroupedActionTile({required this.item});

  final GroupedActionItem item;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final textColor = !item.enabled
        ? colors.onSurface.withValues(alpha: 0.38)
        : item.destructive
        ? colors.error
        : colors.onSurface;
    final iconColor = !item.enabled
        ? colors.onSurface.withValues(alpha: 0.38)
        : item.destructive
        ? colors.error
        : colors.onSurfaceVariant;

    return InkWell(
      onTap: item.enabled ? () => Navigator.pop(context, item.onTap) : null,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        child: Row(
          children: [
            if (item.icon != null) ...[
              Icon(item.icon, size: 20, color: iconColor),
              const SizedBox(width: 12),
            ],
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    item.label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: textColor,
                      fontWeight: item.destructive
                          ? FontWeight.w600
                          : FontWeight.w500,
                    ),
                  ),
                  if (item.subtitle != null && item.subtitle!.isNotEmpty) ...[
                    const SizedBox(height: 2),
                    Text(
                      item.subtitle!,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: colors.onSurfaceVariant,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            if (item.value != null && item.value!.isNotEmpty) ...[
              const SizedBox(width: 10),
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 165),
                child: Text(
                  item.value!,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.end,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: colors.onSurfaceVariant,
                  ),
                ),
              ),
            ],
            if (item.enabled && !item.destructive && item.value != null) ...[
              const SizedBox(width: 4),
              Icon(
                Icons.chevron_right,
                size: 18,
                color: colors.onSurfaceVariant,
              ),
            ],
          ],
        ),
      ),
    );
  }
}
