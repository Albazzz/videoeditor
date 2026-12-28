import '../widgets/media_browser.dart';
import 'dart:io';

import 'package:flutter/material.dart';

import '../services/cloud/cloud_upload.dart';
import '../services/cloud/media_optimization.dart';
import '../services/cloud/r2_usage.dart';
import '../services/cloud/storage_quota.dart';
import '../services/transfer/downloads.dart';
import 'common.dart';

/// One video in the Local, Cloud or Wi-Fi list: thumbnail (loaded only
/// when the row is built), name, details, how far it was watched and
/// what is happening to it.
class VideoTile extends StatelessWidget {
  const VideoTile({
    super.key,
    required this.title,
    this.thumbnail,
    this.details = const [],
    this.place,
    this.watched,
    this.status,
    this.onTap,
    this.actions = const [],
    this.onAction,
  });

  final String title;
  final Future<File?>? thumbnail;
  final List<String> details;

  /// Where it is kept: an icon and a word.
  final (IconData, String)? place;

  /// Seconds watched and length.
  final Future<(double, double)?>? watched;
  final Widget? status;
  final VoidCallback? onTap;
  final List<PopupMenuEntry<String>> actions;
  final void Function(String action)? onAction;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<bool>(
    valueListenable: showPictures,
    builder: (context, pictures, _) => _build(context, pictures),
  );

  Widget _menu() => PopupMenuButton<String>(
    onSelected: onAction,
    itemBuilder: (_) => actions,
  );

  Widget _build(BuildContext context, bool pictures) {
    final theme = Theme.of(context);
    final small = theme.textTheme.bodySmall;
    if (GridCard.of(context)) {
      final duration = details.firstOrNull?.contains(':') == true
          ? details.first
          : null;
      return Material(
        color: theme.colorScheme.surfaceContainerLow,
        clipBehavior: Clip.antiAlias,
        borderRadius: BorderRadius.circular(12),
        child: InkWell(
          onTap: onTap,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (!pictures)
                SizedBox(
                  height: kNoPictureBarHeight,
                  child: Row(
                    children: [
                      const SizedBox(width: 8),
                      Expanded(
                        child: ClipRect(
                          child: Wrap(
                            spacing: 4,
                            children: [
                              if (place != null) MediaBadge(place!.$2),
                              if (duration != null) MediaBadge(duration),
                            ],
                          ),
                        ),
                      ),
                      if (actions.isNotEmpty) _menu(),
                    ],
                  ),
                )
              else
                AspectRatio(
                  aspectRatio: 16 / 9,
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      _Thumb(thumbnail),
                      if (actions.isNotEmpty)
                        Positioned(
                          top: 4,
                          right: 4,
                          child: Material(
                            color: Colors.black54,
                            shape: const CircleBorder(),
                            child: PopupMenuButton<String>(
                              iconColor: Colors.white,
                              onSelected: onAction,
                              itemBuilder: (_) => actions,
                            ),
                          ),
                        ),
                      if (place != null)
                        Positioned(
                          left: 5,
                          bottom: 5,
                          child: MediaBadge(place!.$2),
                        ),
                      if (duration != null)
                        Positioned(
                          right: 5,
                          bottom: 5,
                          child: MediaBadge(duration),
                        ),
                      if (watched != null)
                        Positioned(
                          left: 0,
                          right: 0,
                          bottom: 0,
                          child: FutureBuilder(
                            future: watched,
                            builder: (context, snap) {
                              final w = snap.data;
                              return w == null || w.$2 <= 0
                                  ? const SizedBox.shrink()
                                  : LinearProgressIndicator(
                                      value: (w.$1 / w.$2).clamp(0, 1),
                                      minHeight: 3,
                                    );
                            },
                          ),
                        ),
                    ],
                  ),
                ),
              Padding(
                padding: const EdgeInsets.fromLTRB(9, 6, 9, 0),
                child: Text(
                  title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.titleSmall,
                ),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 9),
                child: Text(
                  details
                      .where((d) => d.isNotEmpty && d != duration)
                      .join(' · '),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: small,
                ),
              ),
              if (status != null)
                Expanded(child: SingleChildScrollView(child: status)),
            ],
          ),
        ),
      );
    }
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 8, 0, 8),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (pictures) ...[
              ClipRRect(
                borderRadius: BorderRadius.circular(6),
                child: SizedBox(
                  width: 112,
                  height: 63,
                  child: _Thumb(thumbnail),
                ),
              ),
              const SizedBox(width: 12),
            ],
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodyMedium,
                  ),
                  const SizedBox(height: 2),
                  Text(
                    [
                      ...details.where((d) => d.isNotEmpty),
                      if (place != null) place!.$2,
                    ].join(' · '),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: small,
                  ),
                  if (watched != null)
                    FutureBuilder<(double, double)?>(
                      future: watched,
                      builder: (context, snap) {
                        final w = snap.data;
                        if (w == null || w.$1 < 15) {
                          return const SizedBox.shrink();
                        }
                        return Padding(
                          padding: const EdgeInsets.only(top: 4),
                          child: Row(
                            children: [
                              if (w.$2 > 0)
                                SizedBox(
                                  width: 60,
                                  child: LinearProgressIndicator(
                                    value: (w.$1 / w.$2).clamp(0, 1),
                                    minHeight: 3,
                                  ),
                                ),
                              const SizedBox(width: 6),
                              Text(
                                'Đã xem ${formatTime(w.$1)}'
                                '${w.$2 > 0 ? ' / ${formatTime(w.$2)}' : ''}',
                                style: small,
                              ),
                            ],
                          ),
                        );
                      },
                    ),
                  ?status,
                ],
              ),
            ),
            if (actions.isNotEmpty)
              PopupMenuButton<String>(
                onSelected: onAction,
                itemBuilder: (_) => actions,
              )
            else
              const SizedBox(width: 12),
          ],
        ),
      ),
    );
  }
}

class _Thumb extends StatelessWidget {
  const _Thumb(this.file);
  final Future<File?>? file;

  @override
  Widget build(BuildContext context) {
    final empty = ColoredBox(
      color: Theme.of(context).colorScheme.surfaceContainerHighest,
      child: const Icon(Icons.movie_outlined),
    );
    if (file == null) return empty;
    return FutureBuilder<File?>(
      future: file,
      builder: (context, snap) {
        final f = snap.data;
        if (f == null) return empty;
        return Image.file(
          f,
          fit: BoxFit.cover,
          cacheWidth: GridCard.of(context) ? 640 : 240,
          errorBuilder: (_, _, _) => empty,
        );
      },
    );
  }
}

String speedText(double bytesPerSecond) =>
    bytesPerSecond <= 0 ? '' : '${formatBytes(bytesPerSecond.round())}/s';

/// "45% · 12.0 MB/s · còn 1:20" for a transfer.
String transferText(int done, int total, double speed) {
  final parts = <String>[
    if (total > 0) '${(done * 100 / total).floor()}%',
    '${formatBytes(done)}${total > 0 ? ' / ${formatBytes(total)}' : ''}',
    if (speed > 0) speedText(speed),
    if (speed > 0 && total > done) 'còn ${formatTime((total - done) / speed)}',
  ];
  return parts.join(' · ');
}

/// Progress line under a video.
class TransferLine extends StatelessWidget {
  const TransferLine({
    super.key,
    required this.label,
    this.progress,
    this.error = '',
    this.trailing = const [],
  });

  final String label, error;
  final double? progress;
  final List<Widget> trailing;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.only(top: 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  label,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.primary,
                  ),
                ),
              ),
              ...trailing,
            ],
          ),
          if (progress != null || error.isEmpty)
            LinearProgressIndicator(value: progress, minHeight: 3),
          if (error.isNotEmpty)
            Text(
              error,
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.error,
              ),
            ),
        ],
      ),
    );
  }
}

Widget _iconButton(IconData icon, String tip, VoidCallback onPressed) =>
    IconButton(
      icon: Icon(icon, size: 20),
      tooltip: tip,
      visualDensity: VisualDensity.compact,
      onPressed: onPressed,
    );

/// An upload's state, with pause / carry on / stop.
Widget uploadStatus(UploadJob job, CloudUploads queue) {
  final label = switch (job.state) {
    UploadState.waiting =>
      job.waitingForSubtitles
          ? 'Chờ làm phụ đề trên video gốc'
          : 'Chờ tải lên Cloud',
    UploadState.preparing => 'Đang chuẩn bị · ${job.mode.label}…',
    UploadState.uploading =>
      'Đang tải lên · ${transferText(job.sent, job.size, job.speed)}',
    UploadState.paused =>
      'Đã tạm dừng · ${transferText(job.sent, job.size, 0)}',
    UploadState.failed => 'Tải lên lỗi',
    UploadState.done => 'Đã có trên Cloud',
  };
  return TransferLine(
    label: job.sourceSize > 0 && job.sourceSize != job.size
        ? '$label · ${formatBytes(job.sourceSize)} → ${formatBytes(job.size)}'
        : label,
    progress:
        job.state == UploadState.preparing || job.state == UploadState.waiting
        ? null
        : job.progress,
    error: job.error,
    trailing: [
      if (job.state == UploadState.uploading ||
          job.state == UploadState.waiting ||
          job.state == UploadState.preparing)
        _iconButton(Icons.pause, 'Tạm dừng', () => queue.pause(job.id)),
      if (job.state == UploadState.paused || job.state == UploadState.failed)
        _iconButton(Icons.play_arrow, 'Tiếp tục', () => queue.resume(job.id)),
      if (job.state != UploadState.done)
        _iconButton(Icons.close, 'Huỷ tải lên', () => queue.cancel(job.id)),
    ],
  );
}

typedef UploadChoice = ({UploadMode mode, double speed, bool subtitlesFirst});

const kUploadSpeeds = <double>[1, 1.5, 2];

String formatUploadSpeed(double speed) =>
    speed == speed.roundToDouble() ? 'x${speed.round()}' : 'x$speed';

Future<UploadChoice?> chooseUploadOptions(
  BuildContext context, {
  bool replacing = false,
  UploadMode initial = UploadMode.faststart,
  bool canMakeSubtitles = false,
  double initialSpeed = 1,
}) => showDialog<UploadChoice>(
  context: context,
  builder: (context) {
    var speed = kUploadSpeeds.contains(initialSpeed) ? initialSpeed : 1.0;
    var subtitlesFirst = false;
    var selected = speed > 1 && !initial.compresses
        ? UploadMode.balanced
        : initial;
    return StatefulBuilder(
      builder: (context, setState) {
        final mustCompress = speed > 1;
        return AlertDialog(
          title: Text(replacing ? 'Tối ưu video' : 'Chế độ tải lên'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                for (final mode in UploadMode.values)
                  if (!replacing || mode != UploadMode.original)
                    ListTile(
                      enabled: !mustCompress || mode.compresses,
                      selected: selected == mode,
                      leading: Icon(
                        selected == mode
                            ? Icons.radio_button_checked
                            : Icons.radio_button_unchecked,
                      ),
                      title: Text(mode.label),
                      subtitle: Text(mode.description),
                      onTap: !mustCompress || mode.compresses
                          ? () => setState(() => selected = mode)
                          : null,
                    ),
                if (!replacing) ...[
                  const Divider(),
                  const Padding(
                    padding: EdgeInsets.fromLTRB(12, 4, 12, 6),
                    child: Text(
                      'Tua nhanh',
                      style: TextStyle(fontWeight: FontWeight.w600),
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    child: Wrap(
                      spacing: 8,
                      children: [
                        for (final s in kUploadSpeeds)
                          ChoiceChip(
                            label: Text(formatUploadSpeed(s)),
                            selected: speed == s,
                            onSelected: (_) => setState(() {
                              speed = s;
                              if (speed > 1 && !selected.compresses) {
                                selected = UploadMode.balanced;
                              }
                            }),
                          ),
                      ],
                    ),
                  ),
                  if (canMakeSubtitles && speed > 1)
                    CheckboxListTile(
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 12,
                      ),
                      title: const Text('Làm phụ đề trước khi tải lên'),
                      value: subtitlesFirst,
                      onChanged: (value) =>
                          setState(() => subtitlesFirst = value ?? false),
                    ),
                ],
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Huỷ'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, (
                mode: selected,
                speed: speed,
                subtitlesFirst: !replacing && speed > 1 && subtitlesFirst,
              )),
              child: Text(replacing ? 'Tối ưu' : 'Tải lên'),
            ),
          ],
        );
      },
    );
  },
);

Future<UploadMode?> chooseUploadMode(
  BuildContext context, {
  bool replacing = false,
  UploadMode initial = UploadMode.faststart,
}) async {
  final choice = await chooseUploadOptions(
    context,
    replacing: replacing,
    initial: initial,
  );
  return choice?.mode;
}

/// A download's state, with pause / carry on / stop.
Widget downloadStatus(DownloadTask t, Downloads downloads) {
  final label = switch (t.state) {
    DownloadState.waiting => 'Chờ tải về máy',
    DownloadState.running =>
      'Đang tải về · ${transferText(t.received, t.total, t.speed)}',
    DownloadState.verifying => 'Đang kiểm tra file…',
    DownloadState.paused =>
      'Đã tạm dừng · ${transferText(t.received, t.total, 0)}',
    DownloadState.failed => 'Tải về lỗi',
    DownloadState.done => 'Đã lưu vào máy',
  };
  return TransferLine(
    label: label,
    progress: t.state == DownloadState.verifying ? null : t.progress,
    error: t.error,
    trailing: [
      if (t.state == DownloadState.running || t.state == DownloadState.waiting)
        _iconButton(Icons.pause, 'Tạm dừng', () => downloads.pause(t.id)),
      if (t.state == DownloadState.paused || t.state == DownloadState.failed)
        _iconButton(Icons.play_arrow, 'Tiếp tục', () => downloads.resume(t.id)),
      if (t.state != DownloadState.done)
        _iconButton(Icons.close, 'Huỷ tải về', () => downloads.cancel(t.id)),
    ],
  );
}

/// "6.50 GB / 9.00 GB" with a bar that turns orange at 80% and red at 90%.
class CloudQuotaBar extends StatelessWidget {
  const CloudQuotaBar({super.key, required this.quota});
  final StorageQuota quota;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: quota,
    builder: (context, _) {
      final theme = Theme.of(context);
      final level = quota.level;
      final color = switch (level) {
        QuotaLevel.ok => theme.colorScheme.primary,
        QuotaLevel.warn80 => Colors.orange,
        _ => theme.colorScheme.error,
      };
      final warning = switch (level) {
        QuotaLevel.ok => '',
        QuotaLevel.warn80 => 'Đã dùng trên 80% giới hạn Cloud',
        QuotaLevel.warn90 => 'Đã dùng trên 90%: sắp hết chỗ, nên xoá bớt video',
        QuotaLevel.full => 'Đã đầy giới hạn: không tải lên thêm được',
      };
      return Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(Icons.cloud_outlined, size: 18),
                const SizedBox(width: 6),
                Text(
                  '${formatBytes(quota.projected)} / ${formatBytes(quota.limit)}',
                  style: theme.textTheme.titleSmall,
                ),
                const Spacer(),
                if (!quota.measured)
                  Text('chưa cập nhật', style: theme.textTheme.bodySmall),
              ],
            ),
            const SizedBox(height: 6),
            LinearProgressIndicator(
              value: quota.share.clamp(0, 1),
              color: color,
              minHeight: 6,
              borderRadius: BorderRadius.circular(3),
            ),
            if (warning.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(
                  warning,
                  style: theme.textTheme.bodySmall?.copyWith(color: color),
                ),
              ),
          ],
        ),
      );
    },
  );
}

/// This month's R2 requests against the free allowance.
class R2UsageText extends StatelessWidget {
  const R2UsageText({super.key});

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: R2Usage.instance,
    builder: (context, _) {
      final u = R2Usage.instance;
      String share(int n, int free) =>
          '$n / ${free ~/ 1000000} triệu (${(n * 100 / free).toStringAsFixed(n * 100 / free < 1 ? 2 : 1)}%)';
      return Text(
        'Tháng ${u.month} (máy này): ghi ${share(u.classA, kFreeClassA)}, '
        'đọc ${share(u.classB, kFreeClassB)}',
      );
    },
  );
}

/// Every detail of a video in a dialog.
Future<void> showVideoInfo(
  BuildContext context,
  String title,
  Map<String, String> rows,
) => showDialog<void>(
  context: context,
  builder: (context) => AlertDialog(
    title: Text(title, maxLines: 3, overflow: TextOverflow.ellipsis),
    content: SingleChildScrollView(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (final e in rows.entries)
            if (e.value.isNotEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 3),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    SizedBox(
                      width: 110,
                      child: Text(
                        e.key,
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ),
                    Expanded(child: SelectableText(e.value)),
                  ],
                ),
              ),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Đóng'),
      ),
    ],
  ),
);

String dateText(DateTime? t) {
  if (t == null) return '';
  String two(int v) => v.toString().padLeft(2, '0');
  final l = t.toLocal();
  return '${two(l.day)}/${two(l.month)}/${l.year} ${two(l.hour)}:${two(l.minute)}';
}
