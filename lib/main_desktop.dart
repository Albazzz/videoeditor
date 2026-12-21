import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'screens/log_screen.dart';
import 'screens/subtitle_library_screen.dart';
import 'screens/translation_settings_screen.dart';
import 'services/app_identity.dart';
import 'services/app_log.dart';
import 'services/app_settings.dart';
import 'services/crash_trail.dart';
import 'services/model_store.dart';
import 'services/pc_queue.dart';
import 'services/pc_link_refresh.dart';
import 'services/pc_sync.dart';
import 'services/subtitle_store.dart';
import 'services/transfer/pc_media.dart';
import 'services/translator.dart';
import 'widgets/avatar_frame_settings.dart';
import 'widgets/common.dart';
import 'widgets/context_approval_sheet.dart';
import 'widgets/desktop_media.dart';
import 'widgets/live_summary_sheet.dart';

/// Video Sub for the computer: makes subtitles for films the phone sends
/// over Wi-Fi and sends them back; shares video folders with the phone,
/// sends videos to it and uploads videos to Cloudflare R2. Built with
/// `flutter build windows -t lib/main_desktop.dart`.
Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await AppLog.init();
  await CrashTrail.init();
  await appSettings.load();
  runApp(const DesktopApp());
}

class DesktopApp extends StatelessWidget {
  const DesktopApp({super.key});

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: '$kAppName - Máy tính',
    debugShowCheckedModeBanner: false,
    theme: ThemeData(colorSchemeSeed: Colors.indigo, useMaterial3: true),
    darkTheme: ThemeData(
      colorSchemeSeed: Colors.indigo,
      brightness: Brightness.dark,
      useMaterial3: true,
    ),
    home: const PcHomeScreen(),
  );
}

class PcHomeScreen extends StatefulWidget {
  const PcHomeScreen({super.key});

  @override
  State<PcHomeScreen> createState() => _PcHomeScreenState();
}

class _PcHomeScreenState extends State<PcHomeScreen> {
  final _queue = PcQueue(name: '$kAppName (${Platform.localHostname})');
  final _share = PcMediaShare();
  PcSyncServer? _server;
  String _code = '';
  List<String> _addresses = [];
  String _serverError = '';
  bool? _modelReady;
  double? _modelProgress;
  final _selectedPhoneIds = <String>{};

  @override
  void initState() {
    super.initState();
    _queue.addListener(_changed);
    appSettings.addListener(_changed);
    unawaited(_start());
  }

  @override
  void dispose() {
    _queue.removeListener(_changed);
    appSettings.removeListener(_changed);
    unawaited(_server?.close());
    super.dispose();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  Future<void> _start() async {
    final prefs = await SharedPreferences.getInstance();
    var code = prefs.getString('pcPairCode') ?? '';
    if (code.isEmpty) {
      code = newPairingCode();
      await prefs.setString('pcPairCode', code);
    }
    _queue.atOnce = prefs.getInt('pcAtOnce') ?? 1;
    await _share.load();
    setupDesktopTransfers(_share);
    final ready = await ModelStore.isReady();
    if (!mounted) return;
    setState(() {
      _code = code;
      _modelReady = ready;
    });
    await _listen();
    await _queue.load();
    await _findAddresses();
  }

  Future<void> _listen() async {
    await _server?.close();
    try {
      _server = await PcSyncServer.start(_code, _queue, media: _share);
      _serverError = '';
      AppLog.i('máy tính', 'Đang chờ điện thoại ở cổng $kSyncPort');
    } catch (e) {
      _serverError =
          'Không mở được cổng $kSyncPort (có app khác đang dùng?): $e';
      AppLog.e('máy tính', _serverError);
    }
    if (mounted) setState(() {});
  }

  Future<void> _findAddresses() async {
    final out = <String>[];
    try {
      for (final ni in await NetworkInterface.list(
        type: InternetAddressType.IPv4,
      )) {
        for (final a in ni.addresses) {
          if (!a.isLoopback && !a.isLinkLocal) out.add(a.address);
        }
      }
    } catch (_) {}
    // Home networks first.
    out.sort((a, b) {
      int rank(String x) => x.startsWith('192.168.')
          ? 0
          : x.startsWith('10.')
          ? 1
          : 2;
      return rank(a).compareTo(rank(b));
    });
    if (mounted) setState(() => _addresses = out);
  }

  Future<void> _newCode() async {
    final ok = await confirmMany(
      context,
      'Đổi mã ghép đôi?',
      'Điện thoại sẽ phải nhập mã mới. Phim đang làm vẫn tiếp tục.',
      action: 'Đổi mã',
    );
    if (!ok) return;
    final code = newPairingCode();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('pcPairCode', code);
    setState(() => _code = code);
    await _listen();
  }

  Future<void> _downloadModel() async {
    setState(() => _modelProgress = 0);
    try {
      await ModelStore.download((v) {
        if (mounted) setState(() => _modelProgress = v);
      });
      final ready = await ModelStore.isReady();
      if (mounted) setState(() => _modelReady = ready);
    } catch (e) {
      if (mounted) toast(context, 'Tải mô hình lỗi: $e');
    } finally {
      if (mounted) setState(() => _modelProgress = null);
    }
  }

  Widget _pairingCard(ThemeData theme) => Card(
    child: Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('Ghép đôi điện thoại', style: theme.textTheme.titleMedium),
          const SizedBox(height: 4),
          const Text(
            'Trên điện thoại: Cài đặt → Máy tính làm phụ đề, nhập địa chỉ và '
            'mã dưới đây. Hai máy phải cùng mạng Wi-Fi. Lần đầu Windows hỏi '
            'tường lửa: chọn cho phép ở mạng riêng (Private).',
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 32,
            runSpacing: 12,
            children: [
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('Địa chỉ', style: theme.textTheme.labelMedium),
                  if (_addresses.isEmpty)
                    const Text('Chưa thấy mạng nào')
                  else
                    for (final a in _addresses)
                      SelectableText(a, style: theme.textTheme.headlineSmall),
                ],
              ),
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('Mã ghép đôi', style: theme.textTheme.labelMedium),
                  SelectableText(
                    _code,
                    style: theme.textTheme.headlineSmall?.copyWith(
                      fontFamily: 'Consolas',
                      letterSpacing: 2,
                    ),
                  ),
                ],
              ),
            ],
          ),
          if (_serverError.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text(
              _serverError,
              style: TextStyle(color: theme.colorScheme.error),
            ),
          ],
          Align(
            alignment: Alignment.centerRight,
            child: TextButton.icon(
              onPressed: _newCode,
              icon: const Icon(Icons.refresh),
              label: const Text('Đổi mã'),
            ),
          ),
        ],
      ),
    ),
  );

  Widget _readyCard(ThemeData theme) {
    final summaryTarget = appSettings.resolveSummaryTarget();
    final translating = appSettings.useCloud
        ? Translator.label
        : (summaryTarget?.configured ?? false)
        ? 'Chưa chọn AI dịch · tóm tắt/tiêu đề: ${summaryTarget!.model}'
        : 'Chưa chọn AI: phụ đề sẽ chỉ có câu gốc';
    return Card(
      child: Column(
        children: [
          ListTile(
            leading: Icon(
              _modelReady == true ? Icons.check_circle : Icons.download,
              color: _modelReady == true ? Colors.green : null,
            ),
            title: const Text('Mô hình nghe (SenseVoice)'),
            subtitle: _modelProgress != null
                ? LinearProgressIndicator(value: _modelProgress)
                : Text(
                    _modelReady == null
                        ? 'Đang kiểm tra…'
                        : _modelReady!
                        ? 'Đã có'
                        : 'Chưa tải: cần tải một lần (khoảng 230 MB)',
                  ),
            trailing: _modelReady == false && _modelProgress == null
                ? FilledButton(
                    onPressed: _downloadModel,
                    child: const Text('Tải'),
                  )
                : null,
          ),
          ListTile(
            leading: Icon(
              appSettings.useCloud ? Icons.check_circle : Icons.translate,
              color: appSettings.useCloud ? Colors.green : null,
            ),
            title: const Text('Dịch sang tiếng Việt'),
            subtitle: Text(translating),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => Navigator.push(
              context,
              MaterialPageRoute(
                builder: (_) => const TranslationSettingsScreen(),
              ),
            ).then((_) => setState(() {})),
          ),
          ListTile(
            leading: const Icon(Icons.hearing),
            title: const Text('Độ nhạy nghe'),
            subtitle: Text(appSettings.listenSensitivity.note),
            trailing: DropdownButton<ListenSensitivity>(
              value: appSettings.listenSensitivity,
              onChanged: (v) {
                if (v != null) appSettings.setListenSensitivity(v);
              },
              items: [
                for (final s in ListenSensitivity.values)
                  DropdownMenuItem(value: s, child: Text(s.label)),
              ],
            ),
          ),
          ListTile(
            leading: const Icon(Icons.crop_free),
            title: const Text('Khung ảnh đại diện'),
            subtitle: Text(appSettings.avatarFrameSummary),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => showAvatarFrameDialog(context),
          ),
          ListTile(
            leading: const Icon(Icons.layers),
            title: const Text('Số phim làm cùng lúc'),
            subtitle: const Text('Mỗi phim đã chạy 2 lượt nghe song song'),
            trailing: DropdownButton<int>(
              value: _queue.atOnce,
              onChanged: (v) async {
                if (v == null) return;
                setState(() => _queue.atOnce = v);
                final prefs = await SharedPreferences.getInstance();
                await prefs.setInt('pcAtOnce', v);
              },
              items: const [
                DropdownMenuItem(value: 1, child: Text('1')),
                DropdownMenuItem(value: 2, child: Text('2')),
                DropdownMenuItem(value: 3, child: Text('3')),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// Films sent as a file from the phone (when Wi-Fi is not handy).
  Future<void> _openJobsFile() async {
    final picked = await FilePicker.pickFiles(
      type: FileType.custom,
      allowedExtensions: ['json'],
    );
    final path = picked.isEmpty ? null : picked.first.path;
    if (path == null) return;
    try {
      final jobs = await openJobsFile(await File(path).readAsString(), _code);
      final n = await _queue.addJobs(jobs);
      if (mounted) toast(context, 'Đã nhận $n phim từ file');
    } on PcSyncError catch (e) {
      if (mounted) toast(context, e.message);
    } catch (e) {
      if (mounted) toast(context, 'Không đọc được file: $e');
    }
  }

  /// Subtitles of the films that are done, as a file for the phone.
  Future<void> _saveResultsFile() async {
    final ready = [
      for (final q in _queue.items)
        if (_queue.statusOf(q).hasResult && q.session == null) q,
    ];
    final subs = <SavedSubs>[];
    for (final q in ready) {
      if (await SubtitleStore.load(q.job.id) case final s?) subs.add(s);
    }
    if (subs.isEmpty) {
      if (mounted) toast(context, 'Chưa có phim nào xong để lưu');
      return;
    }
    final saved = await FilePicker.saveFile(
      fileName: datedFileName('phude'),
      bytes: Uint8List.fromList(utf8.encode(encodeResultsFile(subs))),
      mimeType: 'application/json',
      dialogTitle: 'Lưu file phụ đề cho điện thoại',
    );
    if (saved == null || !mounted) return;
    final drop = await confirmMany(
      context,
      'Đã lưu ${subs.length} phim',
      'Mở file này trên điện thoại: Kho phụ đề → nút nhập phụ đề từ máy '
          'tính. Bỏ các phim đã lưu khỏi danh sách máy tính?',
      action: 'Bỏ khỏi danh sách',
    );
    if (drop) await _queue.forget([for (final s in subs) s.id]);
  }

  bool _needsRelink(PcJobStatus s) {
    final d = s.detail.toLowerCase();
    return (s.state == PcJobState.failed || s.state == PcJobState.working) &&
        (d.contains('hết hạn') ||
            d.contains('mở trang') ||
            d.contains('khoá theo ip') ||
            d.contains('403') ||
            d.contains('401') ||
            d.contains('404'));
  }

  Future<void> _openForFreshLink(PcQueued q) async {
    final fresh = await openFilmWindow(context, q.job.page, q.job.duration);
    if (fresh == null) return;
    await _queue.useFreshLink(q, fresh);
    if (!mounted) return;
    final host = Uri.tryParse(fresh.src)?.host ?? '';
    toast(
      context,
      'Đã lấy link mới${host.isEmpty ? '' : ' ($host)'} · đang xếp chạy lại',
    );
  }
  String _stateText(PcJobStatus s) => switch (s.state) {
    PcJobState.queued => 'Đang chờ đến lượt',
    PcJobState.working =>
      '${s.progress == null ? '' : '${(s.progress! * 100).round()}% · '}'
          '${s.lines} câu · ${s.detail}',
    PcJobState.done =>
      '${s.detail.isEmpty || s.detail == 'Xong' ? 'Xong' : s.detail} · '
          '${s.lines} câu · chờ điện thoại lấy về',
    PcJobState.failed => 'Lỗi: ${s.detail}',
  };

  Future<void> _again(PcQueued q, PcRunMode mode) async {
    final running =
        q.state == PcJobState.working || q.state == PcJobState.queued;
    if (mode == PcRunMode.redo &&
        !await confirmMany(
          context,
          'Làm lại từ đầu?',
          '${running ? 'Dừng tiến trình đang chạy/chờ, bỏ ' : 'Bỏ '}${_queue.statusOf(q).lines} câu đã có của phim này và nghe lại '
              'từ đầu.${_queue.hasAudio(q.job.id) ? ' Âm thanh đã tải được dùng lại, không tải lại.' : ' Máy tính sẽ tải lại âm thanh.'}',
          action: 'Làm lại',
        )) {
      return;
    }
    if (mode == PcRunMode.retitle) {
      if (!(appSettings.resolveSummaryTarget()?.configured ?? false)) {
        if (mounted) {
          toast(
            context,
            'Chưa chọn nguồn/API key tóm tắt trong Cài đặt dịch',
          );
        }
        return;
      }
      var replaceTags = true;
      if (!mounted) return;
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => StatefulBuilder(
          builder: (ctx, setDialog) => AlertDialog(
            title: const Text('AI làm lại tiêu đề & tag?'),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'Giữ nguyên các câu phụ đề đã có; dùng AI tóm tắt lại bối cảnh, '
                  'tiêu đề chuẩn và tag từ lời thoại.',
                ),
                CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  value: replaceTags,
                  onChanged: (v) => setDialog(() => replaceTags = v ?? true),
                  title: const Text('Thay tag cũ bằng tag AI mới'),
                ),
              ],
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('Huỷ'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: const Text('Làm lại'),
              ),
            ],
          ),
        ),
      );
      if (ok != true) return;
      await _queue.again(
        q.job.id,
        mode: PcRunMode.retitle,
        replaceTags: replaceTags,
      );
      return;
    }
    if (mode == PcRunMode.retranslate) {
      var resummarize = appSettings.resolveSummaryTarget()?.configured ?? false;
      var replaceTags = true;
      final canSum = appSettings.resolveSummaryTarget()?.configured ?? false;
      if (!mounted) return;
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => StatefulBuilder(
          builder: (ctx, setDialog) => AlertDialog(
            title: const Text('Dịch lại phụ đề?'),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'Giữ nguyên các câu gốc đã nhận dạng và dịch lại sang tiếng Việt.',
                ),
                if (canSum) ...[
                  CheckboxListTile(
                    contentPadding: EdgeInsets.zero,
                    value: resummarize,
                    onChanged: (v) => setDialog(() => resummarize = v ?? false),
                    title: const Text('AI làm lại tiêu đề, tag & bối cảnh'),
                  ),
                  if (resummarize)
                    CheckboxListTile(
                      contentPadding: EdgeInsets.zero,
                      value: replaceTags,
                      onChanged: (v) =>
                          setDialog(() => replaceTags = v ?? true),
                      title: const Text('Thay tag cũ bằng tag AI mới'),
                    ),
                ],
              ],
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('Huỷ'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: const Text('Dịch lại'),
              ),
            ],
          ),
        ),
      );
      if (ok != true) return;
      await _queue.again(
        q.job.id,
        mode: PcRunMode.retranslate,
        resummarize: resummarize,
        replaceTags: resummarize && replaceTags,
      );
      return;
    }
    await _queue.again(q.job.id, mode: mode);
  }

  Future<void> _retitleAllReady() async {
    if (!(appSettings.resolveSummaryTarget()?.configured ?? false)) {
      toast(context, 'Chưa chọn nguồn/API key tóm tắt trong Cài đặt dịch');
      return;
    }
    final ready = [
      for (final q in _queue.items)
        if (_queue.statusOf(q).state != PcJobState.working &&
            _queue.statusOf(q).lines > 0)
          q,
    ];
    if (ready.isEmpty) {
      toast(context, 'Chưa có phim nào có lời thoại để làm lại tiêu đề & tag');
      return;
    }
    var replaceTags = true;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialog) => AlertDialog(
          title: Text('AI làm lại tiêu đề & tag cho ${ready.length} phim?'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'Giữ nguyên các câu phụ đề; AI sẽ đọc lời thoại để tạo lại tiêu đề, '
                'tag và bối cảnh phim.',
              ),
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                value: replaceTags,
                onChanged: (v) => setDialog(() => replaceTags = v ?? true),
                title: const Text('Thay tag cũ bằng tag AI mới'),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Huỷ'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Bắt đầu'),
            ),
          ],
        ),
      ),
    );
    if (ok != true) return;
    for (final q in ready) {
      await _queue.again(
        q.job.id,
        mode: PcRunMode.retitle,
        replaceTags: replaceTags,
      );
    }
  }

  Widget _phoneQueueCard(ThemeData theme) {
    final phoneItems = _queue.phoneQueue;
    if (phoneItems.isEmpty) return const SizedBox.shrink();
    final validIds = {for (final i in phoneItems) i.job.id};
    _selectedPhoneIds.removeWhere((id) => !validIds.contains(id));
    final allSelected =
        phoneItems.isNotEmpty && _selectedPhoneIds.length == phoneItems.length;
    return Card(
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 8, 4),
              child: Wrap(
                spacing: 8,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text(
                    'Hàng chờ trên điện thoại (${phoneItems.length})',
                    style: theme.textTheme.titleMedium,
                  ),
                  TextButton(
                    onPressed: () => setState(() {
                      if (allSelected) {
                        _selectedPhoneIds.clear();
                      } else {
                        _selectedPhoneIds.addAll(validIds);
                      }
                    }),
                    child: Text(allSelected ? 'Bỏ chọn' : 'Chọn tất cả'),
                  ),
                  FilledButton.icon(
                    onPressed: _selectedPhoneIds.isEmpty
                        ? null
                        : () async {
                            final ids = _selectedPhoneIds.toList();
                            setState(_selectedPhoneIds.clear);
                            final n = await _queue.claimFromPhone(ids);
                            if (mounted && n > 0) {
                              toast(
                                context,
                                'Máy tính đang nhận làm thay $n phim',
                              );
                            }
                          },
                    icon: const Icon(Icons.devices, size: 18),
                    label: Text(
                      _selectedPhoneIds.isEmpty
                          ? 'Làm thay đã chọn'
                          : 'Làm thay (${_selectedPhoneIds.length})',
                    ),
                  ),
                ],
              ),
            ),
            const Padding(
              padding: EdgeInsets.symmetric(horizontal: 16),
              child: Text(
                'Chọn video đang chờ hoặc đang tải trên điện thoại để máy tính '
                'tải và làm tiếp thay cho điện thoại.',
              ),
            ),
            const SizedBox(height: 4),
            for (final item in phoneItems)
              CheckboxListTile(
                value: _selectedPhoneIds.contains(item.job.id),
                onChanged: (v) => setState(() {
                  if (v == true) {
                    _selectedPhoneIds.add(item.job.id);
                  } else {
                    _selectedPhoneIds.remove(item.job.id);
                  }
                }),
                controlAffinity: ListTileControlAffinity.leading,
                title: Text(
                  item.job.title.isEmpty ? item.job.page : item.job.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                subtitle: Text(
                  [
                    if (item.active) 'Đang chạy trên điện thoại' else 'Đang chờ',
                    if (item.stage.isNotEmpty) item.stage,
                    '${item.lines} câu',
                  ].join(' · '),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
                secondary: TextButton.icon(
                  icon: const Icon(Icons.play_arrow),
                  label: const Text('Làm thay'),
                  onPressed: () async {
                    final n = await _queue.claimFromPhone([item.job.id]);
                    if (mounted && n > 0) {
                      toast(
                        context,
                        'Đã nhận "${item.job.title.isEmpty ? item.job.id : item.job.title}" sang máy tính',
                      );
                    }
                  },
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _queueCard(ThemeData theme) {
    final items = _queue.items;
    return Card(
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 8, 4),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      items.isEmpty
                          ? 'Chưa có phim nào từ điện thoại'
                          : 'Phim từ điện thoại (${items.length})',
                      style: theme.textTheme.titleMedium,
                    ),
                  ),
                  Flexible(
                    child: Wrap(
                      alignment: WrapAlignment.end,
                      spacing: 4,
                      runSpacing: 4,
                      children: [
                        if (_queue.preloadingAudio)
                          TextButton.icon(
                            onPressed: _queue.cancelPreloadAudio,
                            icon: const Icon(Icons.stop_circle_outlined),
                            label: Text(
                              'Dừng tải trước (${_queue.preloadDoneCount}/${_queue.preloadTotalCount})',
                            ),
                          )
                        else if (items.any(
                          (q) =>
                              _queue.statusOf(q).state == PcJobState.queued &&
                              q.job.source.startsWith('http') &&
                              !_queue.hasAudio(q.job.id),
                        ))
                          // Yêu cầu F7 (chốt phương án B): chỉ tải trước âm thanh khi bấm nút.
                          TextButton.icon(
                            onPressed: () =>
                                unawaited(_queue.preloadAllAudio()),
                            icon: const Icon(Icons.downloading),
                            label: const Text('Tải trước tất cả âm thanh'),
                          ),
                        if (items.any(
                          (q) =>
                              _queue.statusOf(q).state != PcJobState.working &&
                              _queue.statusOf(q).lines > 0,
                        ))
                          TextButton.icon(
                            onPressed: _retitleAllReady,
                            icon: const Icon(Icons.auto_awesome),
                            label: const Text('AI làm tiêu đề & tag'),
                          ),
                        if (items.any(
                          (q) => _queue.statusOf(q).state == PcJobState.failed,
                        ))
                          TextButton.icon(
                            onPressed: () async {
                              for (final q in List.of(_queue.items)) {
                                if (_queue.statusOf(q).state ==
                                    PcJobState.failed) {
                                  await _queue.again(q.job.id);
                                }
                              }
                            },
                            icon: const Icon(Icons.replay),
                            label: const Text('Làm tiếp các phim lỗi'),
                          ),
                        TextButton.icon(
                          onPressed: _openJobsFile,
                          icon: const Icon(Icons.file_open_outlined),
                          label: const Text('Mở file việc'),
                        ),
                        TextButton.icon(
                          onPressed: _saveResultsFile,
                          icon: const Icon(Icons.save_alt),
                          label: const Text('Lưu file phụ đề'),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            for (final q in items)
              Builder(
                builder: (context) {
                  final s = _queue.statusOf(q);
                  return ListTile(
                    leading: Icon(switch (s.state) {
                      PcJobState.queued => Icons.schedule,
                      PcJobState.working => Icons.graphic_eq,
                      PcJobState.done => Icons.check_circle,
                      PcJobState.failed => Icons.error_outline,
                    }),
                    title: Text(
                      q.job.title.isEmpty ? q.job.page : q.job.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    subtitle: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          _stateText(s),
                          maxLines: 3,
                          overflow: TextOverflow.ellipsis,
                        ),
                        if (_queue.isPreloadingAudio(q.job.id))
                          Text(
                            'Đang tải trước âm thanh…',
                            style: TextStyle(
                              fontSize: 12,
                              color: theme.colorScheme.secondary,
                            ),
                          )
                        else if (_queue.hasAudio(q.job.id) &&
                            s.state != PcJobState.working)
                          Text(
                            'Còn âm thanh trên máy tính',
                            style: TextStyle(
                              fontSize: 12,
                              color: theme.colorScheme.primary,
                            ),
                          ),
                        if (s.state == PcJobState.working)
                          Padding(
                            padding: const EdgeInsets.only(top: 4),
                            // Moving even before the length is known.
                            child: LinearProgressIndicator(value: s.progress),
                          ),
                      ],
                    ),
                    trailing: Wrap(
                      crossAxisAlignment: WrapCrossAlignment.center,
                      spacing: 2,
                      runSpacing: 4,
                      children: [
                        if (q.session != null)
                          IconButton(
                            tooltip: 'Xem tóm tắt',
                            icon: const Icon(Icons.summarize_outlined),
                            onPressed: () => showLiveFilmSummarySheet(
                              context,
                              q.session!,
                              title: q.job.title,
                            ),
                          ),
                        if (q.session?.awaitingApproval == true)
                          Padding(
                            padding: const EdgeInsets.only(right: 6),
                            child: FilledButton.tonalIcon(
                              icon: const Icon(
                                Icons.rate_review_outlined,
                                size: 18,
                              ),
                              label: const Text('Duyệt & Dịch'),
                              onPressed: () => showContextApproval(
                                context,
                                q.session!,
                                title: q.job.title,
                              ),
                            ),
                          ),
                        if (q.job.page.startsWith('http'))
                          _needsRelink(s)
                              ? Padding(
                                  padding: const EdgeInsets.only(right: 6),
                                  child: FilledButton.tonalIcon(
                                    icon: const Icon(
                                      Icons.open_in_browser,
                                      size: 18,
                                    ),
                                    label: const Text('Mở trang lấy link'),
                                    onPressed: () => _openForFreshLink(q),
                                  ),
                                )
                              : IconButton(
                                  tooltip: 'Mở trang lấy lại link',
                                  icon: const Icon(Icons.open_in_browser),
                                  onPressed: () => _openForFreshLink(q),
                                ),
                        if (s.state == PcJobState.working ||
                            s.state == PcJobState.queued)
                          IconButton(
                            tooltip: 'Dừng (giữ phần đã có)',
                            icon: const Icon(Icons.stop_circle_outlined),
                            onPressed: () => _queue.stopJob(q.job.id),
                          ),
                        if (s.state == PcJobState.failed)
                          IconButton(
                            tooltip: 'Làm tiếp (giữ phần đã có)',
                            icon: const Icon(Icons.play_arrow),
                            onPressed: () => _again(q, PcRunMode.make),
                          ),
                        IconButton(
                          tooltip: 'Làm lại từ đầu',
                          icon: const Icon(Icons.restart_alt),
                          onPressed: () => _again(q, PcRunMode.redo),
                        ),
                        if ((s.state == PcJobState.done ||
                                s.state == PcJobState.failed) &&
                            s.lines > 0) ...[
                          IconButton(
                            tooltip: 'AI làm lại tiêu đề & tag',
                            icon: const Icon(Icons.auto_awesome),
                            onPressed: () => _again(q, PcRunMode.retitle),
                          ),
                          IconButton(
                            tooltip: 'Dịch lại (giữ câu gốc)',
                            icon: const Icon(Icons.translate),
                            onPressed: () => _again(q, PcRunMode.retranslate),
                          ),
                        ],
                        IconButton(
                          tooltip: 'Bỏ phim này',
                          icon: const Icon(Icons.close),
                          onPressed: () => _queue.forget([q.job.id]),
                        ),
                      ],
                    ),
                  );
                },
              ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(
        title: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(7),
              child: Image.asset(
                'assets/logo.png',
                width: 28,
                height: 28,
                fit: BoxFit.cover,
                errorBuilder: (_, _, _) => const SizedBox.shrink(),
              ),
            ),
            const SizedBox(width: 10),
            const Flexible(
              child: Text(
                'Video Sub · Máy tính làm phụ đề',
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ],
        ),
        actions: [
          IconButton(
            tooltip: 'Kho phụ đề',
            icon: const Icon(Icons.subtitles_outlined),
            onPressed: () => Navigator.push(
              context,
              MaterialPageRoute(
                builder: (_) => const SubtitleLibraryScreen(
                  desktop: true,
                  includeBookmarks: true,
                ),
              ),
            ),
          ),
          IconButton(
            tooltip: 'Nhật ký',
            icon: const Icon(Icons.receipt_long),
            onPressed: () => Navigator.push(
              context,
              MaterialPageRoute(builder: (_) => const LogScreen()),
            ),
          ),
          IconButton(
            tooltip: 'Tìm lại địa chỉ mạng',
            icon: const Icon(Icons.wifi_find),
            onPressed: _findAddresses,
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          _pairingCard(theme),
          const SizedBox(height: 8),
          _readyCard(theme),
          const SizedBox(height: 8),
          _phoneQueueCard(theme),
          if (_queue.phoneQueue.isNotEmpty) const SizedBox(height: 8),
          _queueCard(theme),
          const SizedBox(height: 8),
          SharedFoldersCard(share: _share),
          const SizedBox(height: 8),
          SendToPhoneCard(share: _share),
          const SizedBox(height: 8),
          const CloudCard(),
        ],
      ),
    );
  }
}
