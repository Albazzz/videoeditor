import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import '../services/active_work.dart';
import '../services/audio_source.dart';
import '../services/cloud/cloud_library.dart';
import '../services/pc_link.dart';
import '../services/pc_link_refresh.dart';
import '../services/pc_sync.dart';
import '../services/subtitle_store.dart';
import 'common.dart';

/// Asks for the computer's address and pairing code (both shown in the
/// computer app) and checks they work. True when paired.
Future<bool> pairWithPc(
  BuildContext context, {
  bool offerQueueTransfer = true,
}) async {
  final link = PcLink.instance;
  await link.load();
  if (!context.mounted) return false;
  final ok = await showDialog<bool>(
    context: context,
    builder: (_) => _PairDialog(address: link.address),
  );
  if (ok == true && offerQueueTransfer && context.mounted) {
    final hasQueue =
        ActiveWork.all.value.any(canSendWorkToPc) ||
        ActiveWork.stopped.value.any(
          (w) => w.page.startsWith('http') || isCloudPage(w.page),
        );
    if (hasQueue) {
      await showPhoneQueueTransferSheet(context);
    }
  }
  return ok == true;
}

class _PairDialog extends StatefulWidget {
  const _PairDialog({required this.address});
  final String address;

  @override
  State<_PairDialog> createState() => _PairDialogState();
}

class _PairDialogState extends State<_PairDialog> {
  late final _address = TextEditingController(text: widget.address);
  final _code = TextEditingController();
  String _error = '';
  bool _busy = false;

  @override
  void dispose() {
    _address.dispose();
    _code.dispose();
    super.dispose();
  }

  Future<void> _pair() async {
    setState(() {
      _busy = true;
      _error = '';
    });
    try {
      final name = await PcLink.instance.pair(_address.text, _code.text);
      if (!mounted) return;
      toast(context, 'Đã ghép đôi với $name');
      Navigator.pop(context, true);
    } on PcSyncError catch (e) {
      if (mounted) setState(() => _error = e.message);
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('Ghép đôi với máy tính'),
    content: SingleChildScrollView(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            'Mở app Video Sub trên máy tính, rồi nhập địa chỉ và mã ghép đôi '
            'nó hiện. Điện thoại và máy tính phải cùng mạng Wi-Fi.',
          ),
          const SizedBox(height: 12),
          ClearableField(
            controller: _address,
            label: 'Địa chỉ máy tính (vd 192.168.1.5)',
          ),
          const SizedBox(height: 8),
          ClearableField(
            controller: _code,
            label: 'Mã ghép đôi (XXXX-XXXX-XXXX)',
          ),
          if (_error.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text(
              _error,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          ],
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: _busy ? null : () => Navigator.pop(context, false),
        child: const Text('Huỷ'),
      ),
      FilledButton(
        onPressed: _busy ? null : _pair,
        child: _busy
            ? const SizedBox(
                width: 18,
                height: 18,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            : const Text('Ghép đôi'),
      ),
    ],
  );
}

typedef PcJobChoice = ({String mode, bool resummarize, bool replaceTags});

Future<PcJobChoice?> _choosePcJobMode(
  BuildContext context,
  List<SubsInfo> films,
) async {
  final hasLines = films.any((f) => f.lines > 0 && !f.imported);
  if (!hasLines) {
    return (mode: 'make', resummarize: false, replaceTags: false);
  }
  final hasSource = films.any(
    (f) =>
        isCloudPage(f.page) ||
        (f.page.startsWith('http') && f.source.startsWith('http')),
  );
  return showModalBottomSheet<PcJobChoice>(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    builder: (ctx) => SafeArea(
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              title: Text(
                'Máy tính sẽ làm gì? (${films.length} phim)',
                style: Theme.of(ctx).textTheme.titleMedium,
              ),
              subtitle: const Text(
                'Chọn phần việc gửi sang máy tính xử lý rồi tự đồng bộ về',
              ),
            ),
            if (hasSource)
              ListTile(
                leading: const Icon(Icons.play_arrow),
                title: const Text('Làm tiếp phần còn thiếu'),
                subtitle: const Text(
                  'Giữ phụ đề đã có, máy tính nghe & dịch nốt đoạn chưa xong',
                ),
                onTap: () => Navigator.pop(ctx, (
                  mode: 'make',
                  resummarize: false,
                  replaceTags: false,
                )),
              ),
            ListTile(
              leading: const Icon(Icons.auto_awesome),
              title: const Text('AI làm lại tiêu đề & tag'),
              subtitle: const Text(
                'Giữ nguyên phụ đề, máy tính dùng AI tạo lại tiêu đề, tag và tóm tắt',
              ),
              onTap: () => Navigator.pop(ctx, (
                mode: 'retitle',
                resummarize: true,
                replaceTags: true,
              )),
            ),
            ListTile(
              leading: const Icon(Icons.translate),
              title: const Text('Dịch lại & làm lại tiêu đề, tag'),
              subtitle: const Text(
                'Giữ câu gốc, máy tính tóm tắt lại tiêu đề/tag rồi dịch lại toàn bộ',
              ),
              onTap: () => Navigator.pop(ctx, (
                mode: 'retranslate',
                resummarize: true,
                replaceTags: true,
              )),
            ),
            if (hasSource)
              ListTile(
                leading: const Icon(Icons.restart_alt),
                title: const Text('Làm lại phụ đề & tiêu đề từ đầu'),
                subtitle: const Text(
                  'Xoá câu cũ trên máy tính, nghe nhận dạng, tóm tắt và dịch lại từ đầu',
                ),
                onTap: () => Navigator.pop(ctx, (
                  mode: 'redo',
                  resummarize: true,
                  replaceTags: true,
                )),
              ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    ),
  );
}

Future<PcJobChoice?> _chooseTransferMode(
  BuildContext context, {
  required String title,
  required bool hasProgress,
  required String freshMessage,
}) async {
  if (!hasProgress) {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        content: Text(freshMessage),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Huỷ'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Chuyển sang máy tính'),
          ),
        ],
      ),
    );
    if (ok != true) return null;
    return (mode: 'redo', resummarize: true, replaceTags: true);
  }
  return showModalBottomSheet<PcJobChoice>(
    context: context,
    showDragHandle: true,
    builder: (ctx) => SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          ListTile(
            title: Text(title, style: Theme.of(ctx).textTheme.titleMedium),
            subtitle: const Text(
              'Dừng trên điện thoại và chuyển sang máy tính xử lý',
            ),
          ),
          ListTile(
            leading: const Icon(Icons.restart_alt),
            title: const Text('Làm lại phụ đề & tiêu đề từ đầu'),
            subtitle: const Text(
              'Máy tính tải/nghe lại từ đầu và tóm tắt lại tiêu đề, tag',
            ),
            onTap: () => Navigator.pop(ctx, (
              mode: 'redo',
              resummarize: true,
              replaceTags: true,
            )),
          ),
          ListTile(
            leading: const Icon(Icons.play_arrow),
            title: const Text('Làm tiếp phần còn thiếu'),
            subtitle: const Text(
              'Giữ các câu đã làm trên điện thoại, máy tính làm nốt phần còn lại',
            ),
            onTap: () => Navigator.pop(ctx, (
              mode: 'make',
              resummarize: false,
              replaceTags: false,
            )),
          ),
          const SizedBox(height: 8),
        ],
      ),
    ),
  );
}

bool canSendWorkToPc(ActiveWork work) {
  if (work.hidden) return false;
  final page = work.saver?.page ?? '';
  final source = work.session.input;
  return isCloudPage(page) ||
      (page.startsWith('http') && source.startsWith('http'));
}

/// Stops [work] on the phone and sends it to the computer (from scratch by
/// default when waiting/0-line, or letting the user pick redo vs continue).
Future<bool> sendActiveWorkToPc(BuildContext context, ActiveWork work) async {
  if (!canSendWorkToPc(work)) {
    toast(context, 'Chỉ chuyển được phim trên web hoặc Cloud sang máy tính');
    return false;
  }
  final page = work.saver?.page ?? '';
  final source = work.session.input;
  final headers = Map<String, String>.from(work.session.headers);
  final loaded = await SubtitleStore.load(work.id);
  if (!context.mounted) return false;
  final s = work.session;
  final info = loaded != null && loaded.source.isNotEmpty
      ? SubsInfo(
          id: loaded.id,
          title: loaded.title.isNotEmpty ? loaded.title : work.title,
          page: loaded.page.isNotEmpty ? loaded.page : page,
          source: loaded.source,
          language: loaded.language.isNotEmpty ? loaded.language : s.language,
          updated: DateTime.now(),
          lines: s.cues.length > loaded.cues.length
              ? s.cues.length
              : loaded.cues.length,
          untranslated: s.cues.isNotEmpty
              ? s.cues.where((c) => c.source.isNotEmpty && c.text == c.source).length
              : loaded.untranslated,
          covered: s.covered.isNotEmpty ? s.covered : loaded.covered,
          duration: s.duration > 0 ? s.duration : loaded.duration,
          complete: loaded.complete,
          imported: loaded.imported,
          pageTitle: loaded.pageTitle.isNotEmpty
              ? loaded.pageTitle
              : (work.saver?.pageTitle ?? ''),
          tags: loaded.tags,
          userTitled: loaded.userTitled,
          speed: loaded.speed,
        )
      : SubsInfo(
          id: work.id,
          title: work.title,
          page: page,
          source: source,
          language: s.language,
          updated: DateTime.now(),
          lines: s.cues.length,
          untranslated: s.cues
              .where((c) => c.source.isNotEmpty && c.text == c.source)
              .length,
          covered: s.covered,
          duration: s.duration,
          pageTitle: work.saver?.pageTitle ?? '',
        );
  final choice = await _chooseTransferMode(
    context,
    title: 'Chuyển sang máy tính?',
    hasProgress: info.lines > 0 || info.covered.isNotEmpty,
    freshMessage:
        'Dừng việc tải/chờ của "${work.title}" trên điện thoại và chuyển sang máy tính làm từ đầu.',
  );
  if (choice == null || !context.mounted) return false;
  return sendToPc(
    context,
    [info],
    fixedMode: choice,
    headersById: headers.isEmpty ? const {} : {info.id: headers},
  );
}

/// Sends queued/stopped [works] from the phone's waiting list to the computer.
Future<bool> sendStoppedWorksToPc(
  BuildContext context,
  List<StoppedWork> works,
) async {
  if (works.isEmpty) return false;
  final films = <SubsInfo>[];
  final headersById = <String, Map<String, String>>{};
  for (final w in works) {
    final saved = await SubtitleStore.load(w.id);
    if (saved != null &&
        (isCloudPage(saved.page) ||
            (saved.page.startsWith('http') && saved.source.startsWith('http')))) {
      films.add(SubsInfo.of(saved));
      continue;
    }
    final audioSrc = await AudioSource.read(w.id);
    final page = saved?.page.isNotEmpty == true ? saved!.page : w.page;
    final src = saved?.source.isNotEmpty == true
        ? saved!.source
        : (audioSrc?.url ?? '');
    if (isCloudPage(page) ||
        (page.startsWith('http') && src.startsWith('http'))) {
      films.add(
        SubsInfo(
          id: w.id,
          title: saved?.title.isNotEmpty == true ? saved!.title : w.title,
          page: page,
          source: src,
          language: saved?.language.isNotEmpty == true
              ? saved!.language
              : (audioSrc?.language ?? 'auto'),
          updated: DateTime.now(),
          lines: saved?.cues.length ?? 0,
          untranslated: saved?.untranslated ?? 0,
          covered: saved?.covered ?? const [],
          duration: saved?.duration ?? audioSrc?.duration ?? 0,
          pageTitle: saved?.pageTitle ?? '',
          tags: saved?.tags ?? const [],
          userTitled: saved?.userTitled ?? false,
        ),
      );
      if (audioSrc != null && audioSrc.outgoing.isNotEmpty) {
        headersById[w.id] = audioSrc.outgoing;
      }
    }
  }
  if (!context.mounted) return false;
  if (films.isEmpty) {
    toast(
      context,
      'Phim đang chờ chưa có link nguồn video (hãy mở trang vài giây rồi thử lại)',
    );
    return false;
  }
  final hasProgress = films.any((f) => f.lines > 0 || f.covered.isNotEmpty);
  final choice = await _chooseTransferMode(
    context,
    title: films.length == 1
        ? 'Chuyển sang máy tính?'
        : 'Chuyển ${films.length} phim sang máy tính?',
    hasProgress: hasProgress,
    freshMessage: films.length == 1
        ? 'Chuyển "${films.single.title}" sang máy tính để tải và làm phụ đề từ đầu.'
        : 'Chuyển ${films.length} phim đang chờ sang máy tính để tải và làm phụ đề từ đầu.',
  );
  if (choice == null || !context.mounted) return false;
  return sendToPc(
    context,
    films,
    fixedMode: choice,
    headersById: headersById,
  );
}

/// Sends [films] to the computer, pairing first if needed, and says how it
/// went. True when sent.
Future<bool> sendToPc(
  BuildContext context,
  List<SubsInfo> films, {
  bool chooseMode = false,
  PcJobChoice? fixedMode,
  Map<String, Map<String, String>> headersById = const {},
}) async {
  final choice = fixedMode ??
      (chooseMode
          ? await _choosePcJobMode(context, films)
          : (mode: 'make', resummarize: false, replaceTags: false));
  if (choice == null || !context.mounted) return false;
  final link = PcLink.instance;
  await link.load();
  if (!link.paired) {
    if (!context.mounted || !await pairWithPc(context)) return false;
  }
  final needsWeb = choice.mode == 'make' || choice.mode == 'redo';
  if (needsWeb && films.any((s) => link.needsPhone(s.id))) {
    if (!context.mounted) return false;
    final send = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Nên làm trên điện thoại'),
        content: const Text(
          'Máy tính từng không mở được link của phim này. Link có thể hết hạn hoặc bị khoá theo IP.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Huỷ'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Vẫn gửi'),
          ),
        ],
      ),
    );
    if (send != true) return false;
  }
  try {
    final n = await link.send(
      films,
      mode: choice.mode,
      resummarize: choice.resummarize,
      replaceTags: choice.replaceTags,
      headersById: headersById,
    );
    if (context.mounted) {
      toast(context, 'Đã gửi $n phim sang máy tính; kết quả tự về khi xong');
    }
    return true;
  } on PcSyncError catch (e) {
    if (context.mounted) toast(context, e.message);
  } catch (e) {
    if (context.mounted) toast(context, 'Chưa gửi được: $e');
  }
  return false;
}

/// Sends selected [activeWorks] and [stoppedWorks] from the phone's queue
/// straight to the paired computer to run from the start.
Future<bool> sendPhoneQueueSelectionToPc(
  BuildContext context, {
  List<ActiveWork> activeWorks = const [],
  List<StoppedWork> stoppedWorks = const [],
}) async {
  final films = <SubsInfo>[];
  final headersById = <String, Map<String, String>>{};
  final seen = <String>{};
  for (final work in activeWorks) {
    if (!canSendWorkToPc(work) || !seen.add(work.id)) continue;
    final page = work.saver?.page ?? '';
    final source = work.session.input;
    final headers = Map<String, String>.from(work.session.headers);
    final loaded = await SubtitleStore.load(work.id);
    final s = work.session;
    films.add(
      loaded != null && loaded.source.isNotEmpty
          ? SubsInfo.of(loaded)
          : SubsInfo(
              id: work.id,
              title: work.title,
              page: page,
              source: source,
              language: s.language,
              updated: DateTime.now(),
              lines: s.cues.length,
              untranslated: s.cues
                  .where((c) => c.source.isNotEmpty && c.text == c.source)
                  .length,
              covered: s.covered,
              duration: s.duration,
              pageTitle: work.saver?.pageTitle ?? '',
            ),
    );
    if (headers.isNotEmpty) headersById[work.id] = headers;
  }
  for (final w in stoppedWorks) {
    if (!seen.add(w.id)) continue;
    final saved = await SubtitleStore.load(w.id);
    if (saved != null &&
        (isCloudPage(saved.page) ||
            (saved.page.startsWith('http') && saved.source.startsWith('http')))) {
      films.add(SubsInfo.of(saved));
      continue;
    }
    final audioSrc = await AudioSource.read(w.id);
    final page = saved?.page.isNotEmpty == true ? saved!.page : w.page;
    final src = saved?.source.isNotEmpty == true
        ? saved!.source
        : (audioSrc?.url ?? '');
    if (isCloudPage(page) ||
        (page.startsWith('http') && src.startsWith('http'))) {
      films.add(
        SubsInfo(
          id: w.id,
          title: saved?.title.isNotEmpty == true ? saved!.title : w.title,
          page: page,
          source: src,
          language: saved?.language.isNotEmpty == true
              ? saved!.language
              : (audioSrc?.language ?? 'auto'),
          updated: DateTime.now(),
          lines: saved?.cues.length ?? 0,
          untranslated: saved?.untranslated ?? 0,
          covered: saved?.covered ?? const [],
          duration: saved?.duration ?? audioSrc?.duration ?? 0,
          pageTitle: saved?.pageTitle ?? '',
          tags: saved?.tags ?? const [],
          userTitled: saved?.userTitled ?? false,
        ),
      );
      if (audioSrc != null && audioSrc.outgoing.isNotEmpty) {
        headersById[w.id] = audioSrc.outgoing;
      }
    }
  }
  if (!context.mounted) return false;
  if (films.isEmpty) {
    toast(
      context,
      'Các video đang chờ chưa có link nguồn (mở trang vài giây rồi thử lại)',
    );
    return false;
  }
  return sendToPc(
    context,
    films,
    fixedMode: (mode: 'redo', resummarize: true, replaceTags: true),
    headersById: headersById,
  );
}

/// Sheet shown right after pairing so the user can pick queued phone videos
/// for the computer to take over immediately.
Future<void> showPhoneQueueTransferSheet(BuildContext context) =>
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.only(bottom: 12),
          child: SingleChildScrollView(
            child: PhoneQueueTransferCard(
              title: 'Đã kết nối · chuyển hàng chờ sang máy tính?',
              onTransferred: () {
                if (ctx.mounted) Navigator.pop(ctx);
              },
            ),
          ),
        ),
      ),
    );

/// Checklist of videos currently running or waiting in the phone's queue,
/// shown when paired with a computer for 1-tap handoff.
class PhoneQueueTransferCard extends StatefulWidget {
  const PhoneQueueTransferCard({
    super.key,
    this.title = 'Hàng chờ trên điện thoại',
    this.onTransferred,
  });

  final String title;
  final VoidCallback? onTransferred;

  @override
  State<PhoneQueueTransferCard> createState() => _PhoneQueueTransferCardState();
}

class _PhoneQueueTransferCardState extends State<PhoneQueueTransferCard> {
  final _selected = <String>{};
  bool _initialized = false;
  bool _sending = false;

  @override
  Widget build(BuildContext context) {
    final link = PcLink.instance;
    return ListenableBuilder(
      listenable: Listenable.merge([
        ActiveWork.all,
        ActiveWork.stopped,
        link.sent,
      ]),
      builder: (context, _) {
        if (!link.paired) return const SizedBox.shrink();
        final active = [
          for (final w in ActiveWork.all.value)
            if (canSendWorkToPc(w)) w,
        ];
        final activeIds = {for (final w in active) w.id};
        final stopped = [
          for (final w in ActiveWork.stopped.value)
            if (!activeIds.contains(w.id) &&
                (w.page.startsWith('http') || isCloudPage(w.page)))
              w,
        ];
        if (active.isEmpty && stopped.isEmpty) {
          return const SizedBox.shrink();
        }
        final allIds = {
          for (final w in active) w.id,
          for (final w in stopped) w.id,
        };
        if (!_initialized) {
          _initialized = true;
          _selected.addAll(allIds);
        } else {
          _selected.removeWhere((id) => !allIds.contains(id));
        }
        final theme = Theme.of(context);
        final allSelected = _selected.length == allIds.length;
        return Card(
          margin: const EdgeInsets.fromLTRB(12, 8, 12, 4),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 12, 12, 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Wrap(
                  spacing: 8,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    const Icon(Icons.playlist_play, size: 20),
                    Text(
                      '${widget.title} (${allIds.length})',
                      style: theme.textTheme.titleSmall,
                    ),
                    TextButton(
                      onPressed: _sending
                          ? null
                          : () => setState(() {
                              if (allSelected) {
                                _selected.clear();
                              } else {
                                _selected.addAll(allIds);
                              }
                            }),
                      child: Text(allSelected ? 'Bỏ chọn' : 'Chọn tất cả'),
                    ),
                  ],
                ),
                Text(
                  'Chọn video đang làm hoặc đang chờ để máy tính tải & làm từ đầu thay cho điện thoại:',
                  style: theme.textTheme.bodySmall,
                ),
                for (final w in active)
                  CheckboxListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    controlAffinity: ListTileControlAffinity.leading,
                    value: _selected.contains(w.id),
                    onChanged: _sending
                        ? null
                        : (v) => setState(() {
                            if (v == true) {
                              _selected.add(w.id);
                            } else {
                              _selected.remove(w.id);
                            }
                          }),
                    title: Text(
                      w.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    subtitle: Text(
                      'Đang chạy · ${w.session.stage} · ${w.session.cues.length} câu',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                for (final w in stopped)
                  CheckboxListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    controlAffinity: ListTileControlAffinity.leading,
                    value: _selected.contains(w.id),
                    onChanged: _sending
                        ? null
                        : (v) => setState(() {
                            if (v == true) {
                              _selected.add(w.id);
                            } else {
                              _selected.remove(w.id);
                            }
                          }),
                    title: Text(
                      w.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    subtitle: Text(
                      '${w.waiting ? 'Đang chờ' : 'Đã dừng'} · ${w.label}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                Align(
                  alignment: Alignment.centerRight,
                  child: FilledButton.icon(
                    onPressed: _sending || _selected.isEmpty
                        ? null
                        : () async {
                            setState(() => _sending = true);
                            try {
                              final ok = await sendPhoneQueueSelectionToPc(
                                context,
                                activeWorks: active
                                    .where((w) => _selected.contains(w.id))
                                    .toList(),
                                stoppedWorks: stopped
                                    .where((w) => _selected.contains(w.id))
                                    .toList(),
                              );
                              if (ok) widget.onTransferred?.call();
                            } finally {
                              if (mounted) setState(() => _sending = false);
                            }
                          },
                    icon: const Icon(Icons.devices, size: 18),
                    label: Text(
                      _sending
                          ? 'Đang chuyển…'
                          : 'Máy tính làm thay (${_selected.length})',
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

/// "Máy tính đang làm": the films on the computer and how each is going.
class PcWorkCard extends StatelessWidget {
  const PcWorkCard({super.key});

  String _state(PcJobStatus? s) => switch (s?.state) {
    null => 'Đã gửi, chờ máy tính trả lời',
    PcJobState.queued => 'Đang chờ đến lượt',
    PcJobState.working =>
      'Đang làm${s!.progress == null ? '' : ' ${(s.progress! * 100).round()}%'}'
          '${s.lines > 0 ? ' · ${s.lines} câu' : ''}'
          '${s.detail.isEmpty ? '' : ' · ${s.detail}'}',
    PcJobState.done => 'Xong, đang mang về',
    PcJobState.failed => 'Lỗi: ${s!.detail}',
  };

  @override
  Widget build(BuildContext context) {
    final link = PcLink.instance;
    return ListenableBuilder(
      listenable: Listenable.merge([link.sent, link.status, link.problem]),
      builder: (context, _) {
        final sent = link.sent.value.values.toList()
          ..sort((a, b) => a.sentAt.compareTo(b.sentAt));
        if (sent.isEmpty) return const SizedBox.shrink();
        final theme = Theme.of(context);
        return Card(
          margin: const EdgeInsets.fromLTRB(12, 12, 12, 4),
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const Icon(Icons.computer),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        'Máy tính đang làm ${sent.length} phim',
                        style: theme.textTheme.titleSmall,
                      ),
                    ),
                    TextButton(
                      onPressed: () async {
                        final n = await link.refresh();
                        if (context.mounted) {
                          toast(
                            context,
                            n > 0
                                ? 'Đã nhận $n phụ đề từ máy tính'
                                : link.problem.value.isNotEmpty
                                ? link.problem.value
                                : 'Chưa có phim nào xong',
                          );
                        }
                      },
                      child: const Text('Cập nhật'),
                    ),
                  ],
                ),
                if (link.problem.value.isNotEmpty)
                  Text(
                    link.problem.value,
                    style: TextStyle(color: theme.colorScheme.error),
                  ),
                for (final job in sent) ...[
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              job.title.isEmpty ? 'Phim' : job.title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            Text(
                              _state(link.status.value[job.id]),
                              style: theme.textTheme.bodySmall,
                            ),
                            if (link.status.value[job.id]?.progress
                                case final double p)
                              Padding(
                                padding: const EdgeInsets.only(top: 4),
                                child: LinearProgressIndicator(
                                  value: p,
                                  minHeight: 3,
                                ),
                              ),
                          ],
                        ),
                      ),
                      IconButton(
                        tooltip: 'Mở trang lấy lại link cho máy tính',
                        icon: const Icon(Icons.open_in_browser),
                        onPressed: () async {
                          var page = job.page;
                          var dur = job.duration;
                          if (!page.startsWith('http')) {
                            final saved = await SubtitleStore.load(job.id);
                            if (saved != null) {
                              page = saved.page;
                              if (dur <= 0) dur = saved.duration;
                            }
                          }
                          if (!context.mounted) return;
                          if (!page.startsWith('http')) {
                            toast(context, 'Không có địa chỉ trang web để mở');
                            return;
                          }
                          final fresh = await openFilmWindow(context, page, dur);
                          if (fresh == null || !context.mounted) return;
                          try {
                            final ok = await link.sendFreshLink(job.id, fresh);
                            if (context.mounted) {
                              toast(
                                context,
                                ok
                                    ? 'Đã gửi link mới sang máy tính'
                                    : 'Máy tính không còn giữ phim này',
                              );
                            }
                          } catch (e) {
                            if (context.mounted) toast(context, '$e');
                          }
                        },
                      ),
                      IconButton(
                        tooltip: 'Lấy về làm trên điện thoại',
                        icon: const Icon(Icons.phone_iphone),
                        onPressed: () async {
                          try {
                            await link.cancel([job.id]);
                          } catch (e) {
                            if (context.mounted) toast(context, '$e');
                          }
                        },
                      ),
                    ],
                  ),
                ],
              ],
            ),
          ),
        );
      },
    );
  }
}

/// Saves [films] as a JSON file for the computer app (Tệp, Drive, Zalo…).
/// Work on them stops on the phone. True when saved.
Future<bool> exportJobsFile(
  BuildContext context,
  List<SubsInfo> films, {
  bool chooseMode = false,
}) async {
  try {
    final choice = chooseMode
        ? await _choosePcJobMode(context, films)
        : (mode: 'make', resummarize: false, replaceTags: false);
    if (choice == null || !context.mounted) return false;
    await PcLink.instance.load();
    if (!context.mounted) return false;
    final code = PcLink.instance.paired
        ? ''
        : await askText(context, 'Mã ghép đôi trên máy tính');
    if (code == null) return false;
    final text = await PcLink.exportJobs(
      films,
      code: code,
      mode: choice.mode,
      resummarize: choice.resummarize,
      replaceTags: choice.replaceTags,
    );
    final saved = await FilePicker.saveFile(
      fileName: datedFileName('viec'),
      bytes: Uint8List.fromList(utf8.encode(text)),
      mimeType: 'application/json',
      dialogTitle: 'Lưu file việc cho máy tính',
    );
    if (saved == null) return false;
    if (context.mounted) {
      toast(
        context,
        'Đã lưu file ${films.length} phim. Mở file này trong app máy tính '
        '(đã mã hoá bằng mã ghép đôi)',
      );
    }
    return true;
  } on PcSyncError catch (e) {
    if (context.mounted) toast(context, e.message);
  } catch (e) {
    if (context.mounted) toast(context, 'Chưa lưu được file: $e');
  }
  return false;
}

/// Opens the subtitles file the computer app saved and adds them to the
/// store (the phone's own lines stay).
Future<int> importResultsFile(BuildContext context) async {
  final picked = await FilePicker.pickFiles(type: FileType.any);
  final path = picked.isEmpty ? null : picked.first.path;
  if (path == null) return 0;
  try {
    final file = File(path);
    if (await file.length() > 200 * 1024 * 1024) {
      throw const PcSyncError('File quá lớn, không phải file phụ đề');
    }
    final n = await PcLink.instance.importResults(await file.readAsString());
    if (context.mounted) toast(context, 'Đã nhận $n phụ đề từ máy tính');
    return n;
  } on PcSyncError catch (e) {
    if (context.mounted) toast(context, e.message);
  } catch (e) {
    if (context.mounted) toast(context, 'Không đọc được file: $e');
  }
  return 0;
}
