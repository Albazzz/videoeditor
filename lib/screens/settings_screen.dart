import 'dart:io';

import 'package:flutter/material.dart';

import '../services/app_settings.dart';
import '../services/background_subtitles.dart';
import '../services/model_store.dart';
import '../services/pc_link.dart';
import '../widgets/avatar_frame_settings.dart';
import '../widgets/backup_dialog.dart';
import '../widgets/common.dart';
import '../widgets/pc_link_ui.dart';
import 'cloud_settings_screen.dart';
import 'downloads_screen.dart';
import 'library_screen.dart';
import 'log_screen.dart';
import 'translation_settings_screen.dart';

class SettingsScreen extends StatefulWidget {
  const SettingsScreen({super.key});

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  bool _vaultShared = true;
  bool _modelsReady = false;
  bool _askOnOpen = true;
  bool _checkingAppKey = false;

  @override
  void initState() {
    super.initState();
    appSettings.addListener(_refresh);
    _load();
  }

  @override
  void dispose() {
    appSettings.removeListener(_refresh);
    super.dispose();
  }

  void _refresh() {
    if (mounted) setState(() {});
  }

  Future<void> _load() async {
    final shared = await keyStore.vaultUsesAppKey();
    final askOnOpen = await keyStore.asksOnOpen();
    final ready = await ModelStore.isReady();
    if (mounted) {
      setState(() {
        _vaultShared = shared;
        _askOnOpen = askOnOpen;
        _modelsReady = ready;
      });
    }
  }

  Future<void> _setAskOnOpen(bool ask) async {
    setState(() => _checkingAppKey = true);
    try {
      final current = await askKey(context, 'Nhập key mở app hiện tại');
      if (current == null || !mounted) return;
      if (!await keyStore.verifyApp(current)) {
        if (mounted) toast(context, 'Sai key');
        return;
      }
      await keyStore.setAsksOnOpen(ask);
      if (mounted) setState(() => _askOnOpen = ask);
    } catch (_) {
      if (mounted) toast(context, 'Không lưu được cài đặt khoá');
    } finally {
      if (mounted) setState(() => _checkingAppKey = false);
    }
  }

  /// Asks twice for a new key. Returns null when cancelled or mismatched.
  Future<String?> _newKey(String what) async {
    final first = await askKey(context, 'Key mới cho $what', label: 'Key mới');
    if (first == null || !mounted) return null;
    if (first.length < 4) {
      toast(context, 'Key cần ít nhất 4 ký tự');
      return null;
    }
    final second = await askKey(context, 'Nhập lại key mới', label: 'Key mới');
    if (second == null || !mounted) return null;
    if (first != second) {
      toast(context, 'Hai lần nhập không khớp');
      return null;
    }
    return first;
  }

  Future<void> _changeAppKey() async {
    final current = await askKey(context, 'Nhập key mở app hiện tại');
    if (current == null || !mounted) return;
    if (!await keyStore.verifyApp(current)) {
      if (mounted) toast(context, 'Sai key');
      return;
    }
    if (!mounted) return;
    final key = await _newKey('app');
    if (key == null) return;
    await keyStore.setKey(KeySlot.app, key);
    if (mounted) toast(context, 'Đã đổi key mở app');
  }

  Future<bool> _checkVault() async {
    final current = await askKey(context, 'Nhập key kho ẩn hiện tại');
    if (current == null || !mounted) return false;
    if (await keyStore.verifyVault(current)) return true;
    if (mounted) toast(context, 'Sai key');
    return false;
  }

  Future<void> _setVaultShared(bool shared) async {
    if (!await _checkVault() || !mounted) return;
    if (shared) {
      await keyStore.setVaultKey(null);
    } else {
      final key = await _newKey('kho ẩn');
      if (key == null) return;
      await keyStore.setVaultKey(key);
    }
    await _load();
    if (mounted) {
      toast(
        context,
        shared ? 'Kho ẩn giờ dùng key mở app' : 'Đã đặt key riêng cho kho ẩn',
      );
    }
  }

  Future<void> _changeVaultKey() async {
    if (!await _checkVault() || !mounted) return;
    final key = await _newKey('kho ẩn');
    if (key == null) return;
    await keyStore.setVaultKey(key);
    if (mounted) toast(context, 'Đã đổi key kho ẩn');
  }

  @override
  Widget build(BuildContext context) {
    final mb = (ModelStore.totalBytes / 1e6).round();
    return Scaffold(
      appBar: AppBar(title: const Text('Cài đặt')),
      body: ListView(
        children: [
          const _Header('Cơ bản · Phụ đề & Dịch'),
          ListTile(
            title: const Text('Ngôn ngữ trong video'),
            subtitle: const Text('Phụ đề luôn được dịch sang tiếng Việt'),
            trailing: DropdownButton<String>(
              value: appSettings.language,
              underline: const SizedBox.shrink(),
              items: [
                for (final e in kLanguages.entries)
                  DropdownMenuItem(value: e.key, child: Text(e.value)),
              ],
              onChanged: (v) => appSettings.setLanguage(v!),
            ),
          ),
          SwitchListTile(
            title: const Text('Dịch sang tiếng Việt'),
            subtitle: const Text('Tắt thì phụ đề hiện nguyên tiếng Nhật/Trung'),
            value: appSettings.translate,
            onChanged: appSettings.setTranslate,
          ),
          ListTile(
            leading: const Icon(Icons.translate),
            title: const Text('Cách dịch'),
            subtitle: Text(translationSummary()),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => Navigator.push(
              context,
              MaterialPageRoute(
                builder: (_) => const TranslationSettingsScreen(),
              ),
            ),
          ),
          SwitchListTile(
            title: const Text('Hiện cả câu gốc'),
            subtitle: const Text(
              'Câu tiếng Nhật/Trung nằm trên câu tiếng Việt',
            ),
            value: appSettings.showSource,
            onChanged: appSettings.setShowSource,
          ),
          ListTile(
            title: const Text('Bộ nhận dạng giọng nói'),
            subtitle: Text(
              _modelsReady
                  ? 'Đã tải ($mb MB), chạy không cần mạng'
                  : 'Chưa tải ($mb MB)',
            ),
            trailing: _modelsReady
                ? TextButton(
                    onPressed: () async {
                      await ModelStore.deleteAll();
                      await _load();
                    },
                    child: const Text('Xoá'),
                  )
                : FilledButton.tonal(
                    onPressed: () async {
                      await ensureModels(context);
                      await _load();
                    },
                    child: const Text('Tải'),
                  ),
          ),
          SwitchListTile(
            title: const Text('Tự làm tiếp phụ đề khi mở app'),
            subtitle: const Text(
              'Khi tắt, vẫn giữ tiến độ và nút Làm tiếp để tự bấm lại',
            ),
            value: appSettings.autoCarryOn,
            onChanged: appSettings.setAutoCarryOn,
          ),
          const _Header('Thư viện & Máy tính'),
          ListTile(
            leading: const Icon(Icons.video_library_outlined),
            title: const Text('Thư viện video'),
            subtitle: const Text(
              'Video trên máy, trên Cloud và trên máy tính qua Wi-Fi',
            ),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => Navigator.push(
              context,
              MaterialPageRoute(builder: (_) => const LibraryScreen()),
            ),
          ),
          ListenableBuilder(
            listenable: PcLink.instance.problem,
            builder: (context, _) => ListTile(
              leading: const Icon(Icons.computer),
              title: Text(
                PcLink.instance.paired
                    ? 'Đã ghép đôi · ${PcLink.instance.address}'
                    : 'Ghép đôi với máy tính',
              ),
              subtitle: const Text(
                'Gửi phim còn dở sang máy tính cùng Wi-Fi: máy tính tải, '
                'nghe, dịch rồi gửi phụ đề về',
              ),
              trailing: const Icon(Icons.chevron_right),
              onTap: () async {
                await pairWithPc(context);
                if (mounted) setState(() {});
              },
            ),
          ),
          ListTile(
            leading: const Icon(Icons.backup_outlined),
            title: const Text('Sao lưu & Khôi phục dữ liệu'),
            subtitle: const Text(
              'Xuất hoặc nhập toàn bộ phụ đề web, trang lưu, cài đặt & key (.zip)',
            ),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => showBackupRestoreDialog(context),
          ),
          const Divider(height: 24),
          ExpansionTile(
            leading: const Icon(Icons.tune),
            title: const Text('Cài đặt nâng cao'),
            subtitle: const Text(
              'Song song, độ nhạy nghe, thông báo, R2, trình duyệt, khoá, log',
            ),
            children: [
              SwitchListTile(
                title: const Text('Làm phụ đề song song'),
                subtitle: const Text(
                  'Nhanh hơn khi làm hết phim, dùng thêm pin và bộ nhớ',
                ),
                value: appSettings.parallelSubtitles,
                onChanged: appSettings.setParallelSubtitles,
              ),
              ListTile(
                title: const Text('Độ nhạy nghe'),
                subtitle: Text(
                  '${appSettings.listenSensitivity.note}. Áp dụng cho phụ đề '
                  'bắt đầu sau khi đổi.',
                ),
                trailing: DropdownButton<ListenSensitivity>(
                  value: appSettings.listenSensitivity,
                  onChanged: (v) {
                    if (v == null) return;
                    setState(() => appSettings.setListenSensitivity(v));
                  },
                  items: [
                    for (final s in ListenSensitivity.values)
                      DropdownMenuItem(value: s, child: Text(s.label)),
                  ],
                ),
              ),
              if (Platform.isIOS || Platform.isAndroid)
                SwitchListTile(
                  title: const Text('Thông báo tiến trình nền của hệ thống'),
                  subtitle: Text(
                    BackgroundSubtitles.instance.permissionDenied
                        ? 'Chưa chạy nền được'
                              '${BackgroundSubtitles.instance.denialReason.isEmpty ? '' : ' (${BackgroundSubtitles.instance.denialReason})'}. '
                              'Kiểm tra: Cài đặt iPhone → Làm mới ứng dụng trong nền, và tắt Chế độ nguồn điện thấp.'
                        : 'Hiện tiến trình làm phụ đề khi rời khỏi app',
                  ),
                  value:
                      appSettings.nativeProgress &&
                      !BackgroundSubtitles.instance.permissionDenied,
                  onChanged: (v) {
                    appSettings.setNativeProgress(v);
                    BackgroundSubtitles.instance.setNativeAllowed(v);
                    setState(() {});
                  },
                ),
              SwitchListTile(
                title: const Text('Thông báo nổi ở dưới'),
                subtitle: const Text(
                  'Chỉ ẩn thông báo thường; các lỗi quan trọng vẫn luôn hiện',
                ),
                value: appSettings.bottomNotifications,
                onChanged: (v) {
                  appSettings.setBottomNotifications(v);
                  if (!v) ScaffoldMessenger.maybeOf(context)?.clearSnackBars();
                  setState(() {});
                },
              ),
              ListTile(
                leading: const Icon(Icons.cloud_outlined),
                title: const Text('Cloudflare R2'),
                subtitle: const Text(
                  'Key, giới hạn dung lượng, chỉ dùng Wi-Fi, bộ nhớ đệm',
                ),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => Navigator.push(
                  context,
                  MaterialPageRoute(builder: (_) => const CloudSettingsScreen()),
                ),
              ),
              ListTile(
                leading: const Icon(Icons.download_done),
                title: const Text('Tình trạng tải về'),
                subtitle: const Text(
                  'Bộ nhận dạng, gói dịch và phần trăm phụ đề từng phim',
                ),
                trailing: const Icon(Icons.chevron_right),
                onTap: () async {
                  await Navigator.push(
                    context,
                    MaterialPageRoute(builder: (_) => const DownloadsScreen()),
                  );
                  await _load();
                },
              ),
              const _Header('Trình duyệt'),
              ListenableBuilder(
                listenable: appSettings,
                builder: (context, _) => ListTile(
                  leading: const Icon(Icons.crop_free),
                  title: const Text('Khung ảnh đại diện'),
                  subtitle: Text(appSettings.avatarFrameSummary),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => showAvatarFrameDialog(context),
                ),
              ),
              ListTile(
                title: const Text('Liên kết mở cửa sổ mới'),
                trailing: DropdownButton<bool>(
                  value: appSettings.backgroundLinks,
                  items: const [
                    DropdownMenuItem(value: false, child: Text('Tab hiện tại')),
                    DropdownMenuItem(
                      value: true,
                      child: Text('Tab mới (chạy nền)'),
                    ),
                  ],
                  onChanged: (v) => appSettings.setBackgroundLinks(v!),
                ),
              ),
              const _Header('Khoá & Nhật ký'),
              SwitchListTile(
                secondary: const Icon(Icons.lock_open_outlined),
                title: const Text('Hỏi key khi mở app'),
                subtitle: const Text(
                  'Tắt thì vào app không cần key. Kho ẩn vẫn luôn hỏi key',
                ),
                value: _askOnOpen,
                onChanged: _checkingAppKey ? null : _setAskOnOpen,
              ),
              ListTile(
                leading: const Icon(Icons.key_outlined),
                title: const Text('Đổi key mở app'),
                onTap: _changeAppKey,
              ),
              SwitchListTile(
                secondary: const Icon(Icons.lock_outline),
                title: const Text('Kho ẩn dùng chung key mở app'),
                subtitle: const Text('Tắt để kho ẩn có key riêng'),
                value: _vaultShared,
                onChanged: _setVaultShared,
              ),
              if (!_vaultShared)
                ListTile(
                  leading: const Icon(Icons.password),
                  title: const Text('Đổi key kho ẩn'),
                  onTap: _changeVaultKey,
                ),
              ListTile(
                leading: const Icon(Icons.bug_report_outlined),
                title: const Text('Nhật ký lỗi (log)'),
                subtitle: const Text('Sao chép gửi người làm app khi có sự cố'),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => Navigator.push(
                  context,
                  MaterialPageRoute(builder: (_) => const LogScreen()),
                ),
              ),
              Padding(
                padding: const EdgeInsets.all(16),
                child: Text(
                  _askOnOpen
                      ? 'App tự khoá mỗi khi bạn thoát ra màn hình chính. Quên key thì không lấy lại được.'
                      : 'Kho ẩn vẫn khoá bằng key. Quên key thì không lấy lại được.',
                  style: const TextStyle(fontSize: 12),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _Header extends StatelessWidget {
  const _Header(this.text);
  final String text;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(16, 20, 16, 4),
    child: Text(
      text,
      style: TextStyle(
        color: Theme.of(context).colorScheme.primary,
        fontWeight: FontWeight.w600,
      ),
    ),
  );
}
