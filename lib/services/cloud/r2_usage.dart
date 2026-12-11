import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Free each month on R2 Standard.
const kFreeClassA = 1000000;
const kFreeClassB = 10000000;

/// Billed kinds of request. Deleting and aborting uploads are free.
enum R2OpClass { a, b, free }

/// Requests this device made to R2 this month, to see how far from the
/// free allowance the app is. Other devices count their own.
class R2Usage extends ChangeNotifier {
  R2Usage._();
  static final instance = R2Usage._();

  String month = '';
  int classA = 0, classB = 0;
  bool _loaded = false;
  int _unsaved = 0;

  static String _monthOf(DateTime t) =>
      '${t.year}-${t.month.toString().padLeft(2, '0')}';

  Future<void> load() async {
    if (_loaded) return;
    _loaded = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      month = prefs.getString('r2UsageMonth') ?? '';
      classA = prefs.getInt('r2UsageA') ?? 0;
      classB = prefs.getInt('r2UsageB') ?? 0;
    } catch (_) {}
    _roll();
  }

  void _roll() {
    final now = _monthOf(DateTime.now());
    if (month != now) {
      month = now;
      classA = 0;
      classB = 0;
    }
  }

  void count(R2OpClass c) {
    if (c == R2OpClass.free) return;
    _roll();
    if (c == R2OpClass.a) {
      classA++;
    } else {
      classB++;
    }
    notifyListeners();
    if (++_unsaved >= 10) {
      _unsaved = 0;
      save();
    }
  }

  Future<void> save() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('r2UsageMonth', month);
      await prefs.setInt('r2UsageA', classA);
      await prefs.setInt('r2UsageB', classB);
    } catch (_) {}
  }
}
