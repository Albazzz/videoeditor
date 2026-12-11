import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import '../services/cloud/cloud_library.dart';
import '../services/cloud/media_probe.dart';
import '../services/cloud/r2_client.dart';
import '../services/cloud/r2_config.dart';
import '../services/cloud/storage_quota.dart';
import '../services/transfer/downloads.dart';
import '../widgets/common.dart';
import '../widgets/video_tile.dart';

/// Your Cloudflare R2 keys (kept in the Keychain / Windows credential
/// store), the space limit, Wi-Fi only, requests this month and the cache.
class CloudSettingsScreen extends StatefulWidget {
  const CloudSettingsScreen({super.key});

  @override
  State<CloudSettingsScreen> createState() => _CloudSettingsScreenState();
}

class _CloudSettingsScreenState extends State<CloudSettingsScreen> {
  final _settings = R2Settings.instance;
  final _account = TextEditingController();
  final _access = TextEditingController();
  final _secret = TextEditingController();
  final _bucket = TextEditingController();
  bool _busy = false;
  bool _showSecret = false;
  String _result = '';
  bool _ok = false;
  int? _cacheBytes;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    await CloudLibrary.instance.load();
    final c = _settings.config;
    _account.text = c.accountId;
    _access.text = c.accessKeyId;
    _secret.text = c.secretAccessKey;
    _bucket.text = c.bucket;
    await _measureCache();
    if (mounted) setState(() {});
  }

  Future<void> _measureCache() async {
    var total = await CloudLibrary.instance.cacheSize();
    total += await LocalMediaCache.size();
    if (!Platform.isWindows) total += await Downloads.instance.partialBytes();
    if (mounted) setState(() => _cacheBytes = total);
  }

  @override
  void dispose() {
    _account.dispose();
    _access.dispose();
    _secret.dispose();
    _bucket.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    final next = R2Config(
      accountId: _account.text.trim(),
      accessKeyId: _access.text.trim(),
      secretAccessKey: _secret.text.trim(),
      bucket: _bucket.text.trim(),
    );
    if (!next.complete) {
      setState(() {
        _ok = false;
        _result = 'Cần đủ 4 ô: Account ID, Access Key ID, Secret và bucket';
      });
      return;
    }
    setState(() {
      _busy = true;
      _result = '';
    });
    // Tried before keeping it, so a typo never replaces working keys.
    final client = R2Client(next);
    try {
      await client.listObjects(prefix: kCloudPrefix);
      // Reading is not enough: uploads need to write.
      await client.checkWrite();
      await _settings.saveConfig(next);
      await CloudLibrary.instance.refresh(force: true);
      _ok = true;
      _result =
          'Đã kết nối bucket "${next.bucket}" (đọc và ghi được) và lưu key';
    } on R2Error catch (e) {
      _ok = false;
      _result = e.message;
    } catch (e) {
      _ok = false;
      _result = '$e';
    } finally {
      client.close();
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _forget() async {
    if (!await confirmMany(
      context,
      'Xoá key R2 khỏi máy này?',
      'Video trên Cloud vẫn còn. Muốn xem lại cần nhập key.',
    )) {
      return;
    }
    await _settings.clearConfig();
    _account.clear();
    _access.clear();
    _secret.clear();
    _bucket.clear();
    setState(() => _result = '');
  }

  Future<void> _clearCache() async {
    await CloudLibrary.instance.clearCache();
    await LocalMediaCache.clear();
    if (!Platform.isWindows) await Downloads.instance.clearLeftovers();
    await _measureCache();
    if (mounted) toast(context, 'Đã xoá bộ nhớ đệm');
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final limitGb = (_settings.limitBytes / 1e9).round().clamp(1, 9);
    return Scaffold(
      appBar: AppBar(title: const Text('Cloudflare R2')),
      body: ListenableBuilder(
        listenable: _settings,
        builder: (context, _) => ListView(
          padding: const EdgeInsets.all(16),
          children: [
            Text(
              'Key lấy ở Cloudflare → R2 → Manage R2 API Tokens (quyền Object '
              'Read & Write, chỉ cho một bucket). Key được giữ trong kho khoá '
              'của máy, không nằm trong app.',
              style: theme.textTheme.bodySmall,
            ),
            const SizedBox(height: 12),
            ClearableField(controller: _account, label: 'Account ID'),
            const SizedBox(height: 8),
            ClearableField(controller: _access, label: 'Access Key ID'),
            const SizedBox(height: 8),
            TextField(
              controller: _secret,
              obscureText: !_showSecret,
              autocorrect: false,
              enableSuggestions: false,
              decoration: InputDecoration(
                labelText: 'Secret Access Key',
                suffixIcon: IconButton(
                  icon: Icon(
                    _showSecret ? Icons.visibility_off : Icons.visibility,
                  ),
                  onPressed: () => setState(() => _showSecret = !_showSecret),
                ),
              ),
            ),
            const SizedBox(height: 8),
            ClearableField(controller: _bucket, label: 'Tên bucket'),
            const SizedBox(height: 12),
            Row(
              children: [
                FilledButton.icon(
                  onPressed: _busy ? null : _save,
                  icon: _busy
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.check),
                  label: const Text('Kiểm tra và lưu'),
                ),
                const SizedBox(width: 8),
                if (_settings.config.complete)
                  TextButton(onPressed: _forget, child: const Text('Xoá key')),
              ],
            ),
            if (_result.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(
                  _result,
                  style: TextStyle(
                    color: _ok ? Colors.green : theme.colorScheme.error,
                  ),
                ),
              ),
            const Divider(height: 32),
            if (_settings.config.complete)
              CloudQuotaBar(quota: CloudLibrary.instance.quota),
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('Giới hạn dung lượng'),
              subtitle: Text(
                'Không bao giờ tải lên quá $limitGb GB. Miễn phí của R2 là '
                '10 GB; để trống 1 GB phòng hai máy tải lên cùng lúc.',
              ),
              trailing: DropdownButton<int>(
                value: limitGb,
                onChanged: (v) {
                  if (v != null) _settings.setLimit(v * 1000000000);
                },
                items: [
                  for (var g = 1; g <= 9; g++)
                    DropdownMenuItem(value: g, child: Text('$g GB')),
                ],
              ),
            ),
            if (!Platform.isWindows)
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('Chỉ tải lên / tải về khi có Wi-Fi'),
                subtitle: const Text(
                  'Xem trực tiếp từ Cloud vẫn được khi dùng 4G',
                ),
                value: _settings.wifiOnly,
                onChanged: _settings.setWifiOnly,
              ),
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('Số lần gọi R2'),
              subtitle: const R2UsageText(),
            ),
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('Bộ nhớ đệm'),
              subtitle: Text(
                _cacheBytes == null
                    ? 'Đang tính…'
                    : 'Ảnh nhỏ, thông tin video, phần tải dở bỏ đi: '
                          '${formatBytes(_cacheBytes!)}',
              ),
              trailing: TextButton(
                onPressed: _clearCache,
                child: const Text('Xoá'),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
