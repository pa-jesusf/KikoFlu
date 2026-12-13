import 'dart:async';

/// Shared with download-directory relocation. The main engine owns subtitle
/// writes; native floating lyric engines only consume lyric text.
class SubtitleLibraryAccess {
  static Future<void> _tail = Future<void>.value();
  static final Object _zoneKey = Object();

  static Future<T> run<T>(Future<T> Function() action) {
    if (Zone.current[_zoneKey] == true) return action();
    final next = _tail.then(
      (_) => runZoned(action, zoneValues: {_zoneKey: true}),
    );
    _tail = next.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    return next;
  }
}
