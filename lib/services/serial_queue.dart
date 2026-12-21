import 'dart:async';

/// Serializes async read/write actions per string key to prevent concurrent
/// filesystem races on the same entry.
class KeyedSerialQueue {
  final _tails = <String, Future<void>>{};

  Future<T> run<T>(String key, Future<T> Function() action) {
    final result = (_tails[key] ?? Future<void>.value()).then((_) => action());
    final done = result.then<void>((_) {}, onError: (_) {});
    _tails[key] = done;
    unawaited(
      done.whenComplete(() {
        if (identical(_tails[key], done)) _tails.remove(key);
      }),
    );
    return result;
  }
}
