import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// What the app needs to reach your Cloudflare R2 bucket. The keys are
/// typed in by you (Cài đặt → Cloudflare R2) and kept in the Keychain /
/// Windows credential store, never in the code.
class R2Config {
  const R2Config({
    required this.accountId,
    required this.accessKeyId,
    required this.secretAccessKey,
    required this.bucket,
  });

  final String accountId, accessKeyId, secretAccessKey, bucket;

  bool get complete =>
      accountId.isNotEmpty &&
      accessKeyId.isNotEmpty &&
      secretAccessKey.isNotEmpty &&
      bucket.isNotEmpty;

  String get host => '$accountId.r2.cloudflarestorage.com';
}

/// Highest limit allowed: R2's free storage is 10 GB-month; 1 GB is kept
/// free for a second device uploading at the same moment.
const kMaxCloudLimit = 9000000000;

/// The R2 keys (secret) and the cloud preferences (not secret).
class R2Settings extends ChangeNotifier {
  R2Settings._();
  static final instance = R2Settings._();

  static const _secure = FlutterSecureStorage();
  static const _kAccount = 'r2AccountId',
      _kAccess = 'r2AccessKeyId',
      _kSecret = 'r2SecretAccessKey',
      _kBucket = 'r2Bucket';

  R2Config config = const R2Config(
    accountId: '',
    accessKeyId: '',
    secretAccessKey: '',
    bucket: '',
  );

  /// Bytes the app never goes over (at most [kMaxCloudLimit]).
  int limitBytes = kMaxCloudLimit;

  /// Upload to and download from the cloud only on Wi-Fi (phone).
  bool wifiOnly = true;

  bool _loaded = false;

  Future<void> load({bool force = false}) async {
    if (_loaded && !force) return;
    _loaded = true;
    final prefs = await SharedPreferences.getInstance();
    limitBytes = (prefs.getInt('r2Limit') ?? kMaxCloudLimit).clamp(
      100000000,
      kMaxCloudLimit,
    );
    wifiOnly = prefs.getBool('r2WifiOnly') ?? true;
    try {
      config = R2Config(
        accountId: await _secure.read(key: _kAccount) ?? '',
        accessKeyId: await _secure.read(key: _kAccess) ?? '',
        secretAccessKey: await _secure.read(key: _kSecret) ?? '',
        bucket: await _secure.read(key: _kBucket) ?? '',
      );
    } catch (_) {}
    notifyListeners();
  }

  Future<void> saveConfig(R2Config next) async {
    final clean = R2Config(
      accountId: next.accountId.trim(),
      accessKeyId: next.accessKeyId.trim(),
      secretAccessKey: next.secretAccessKey.trim(),
      bucket: next.bucket.trim(),
    );
    await _secure.write(key: _kAccount, value: clean.accountId);
    await _secure.write(key: _kAccess, value: clean.accessKeyId);
    await _secure.write(key: _kSecret, value: clean.secretAccessKey);
    await _secure.write(key: _kBucket, value: clean.bucket);
    config = clean;
    notifyListeners();
  }

  Future<void> clearConfig() => saveConfig(
    const R2Config(
      accountId: '',
      accessKeyId: '',
      secretAccessKey: '',
      bucket: '',
    ),
  );

  Future<void> setLimit(int bytes) async {
    limitBytes = bytes.clamp(100000000, kMaxCloudLimit);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt('r2Limit', limitBytes);
    notifyListeners();
  }

  Future<void> setWifiOnly(bool v) async {
    wifiOnly = v;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('r2WifiOnly', v);
    notifyListeners();
  }
}
