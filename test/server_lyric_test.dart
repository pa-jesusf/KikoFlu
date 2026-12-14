import 'dart:async';
import 'package:flutter_test/flutter_test.dart';
import 'package:kikoeru_flutter/src/models/audio_track.dart';
import 'package:kikoeru_flutter/src/services/server_lyric_service.dart';
import 'package:kikoeru_flutter/src/services/kikoeru_api_service.dart';

const track = AudioTrack(
  id: '42/3',
  title: 'song',
  url: 'https://test.example/audio',
  workId: 42,
  hash: '42/3',
);

class _Api extends KikoeruApiService {
  final calls = <String>[];
  final query = Completer<Map<String, dynamic>?>();
  Map<String, dynamic>? fetched;
  @override
  Future<Map<String, dynamic>?> queryLrc(int workId, int trackIndex) {
    calls.add('query/$workId/$trackIndex');
    return query.future;
  }

  @override
  Future<Map<String, dynamic>?> fetchLrc(
    int workId,
    String hash,
    bool isAI,
  ) async {
    calls.add('fetch/$workId/$hash/$isAI');
    return fetched;
  }

  @override
  Future<Map<String, dynamic>?> checkLrc(int workId, int trackIndex) async {
    calls.add('check/$workId/$trackIndex');
    return {
      'hash': '42/7',
      'lrc': [
        {'time': 0, 'text': 'fallback'},
      ],
    };
  }
}

void main() {
  late _Api api;
  setUp(() => api = _Api()..init('', 'https://test.example'));
  tearDown(() => api.dispose());
  final results = {
    'result': true,
    'lyricList': [
      {'matchLevel': -1, 'hash': '42/6'},
      {'matchLevel': 0, 'hash': 'broken'},
      {'matchLevel': 2, 'hash': '42/7'},
      {'matchLevel': '0.5', 'hash': '8', 'isAI': true},
    ],
  };

  test(
    'selects AI match, ignores bad times and preserves explicit ends',
    () async {
      api.query.complete(results);
      api.fetched = {
        'lrc': [
          {'time': '3200', 'text': 'second'},
          {'time': -1, 'text': 'invalid'},
          {'time': '?', 'text': 'invalid'},
          {'time': 50, 'timeEnd': 1000, 'text': 'first'},
        ],
      };
      final result = await ServerLyricService.load(api, track, () => true);
      expect(api.calls, ['query/42/3', 'fetch/42/8/true']);
      expect(result!.isAI, isTrue);
      expect(result.lines.map((e) => e.text), ['first', 'second']);
      expect(result.lines.first.endTime.inMilliseconds, 1000);
    },
  );
  test('ordinary failed fetch falls back to check-lrc', () async {
    api.query.complete({
      'result': true,
      'lyricList': [
        {'matchLevel': 0, 'hash': '42/7'},
      ],
    });
    final result = await ServerLyricService.load(api, track, () => true);
    expect(api.calls, ['query/42/3', 'fetch/42/7/false', 'check/42/3']);
    expect(result!.isAI, isFalse);
    expect(result.lines.single.text, 'fallback');
  });
  test('older servers can return check-lrc only', () async {
    api.query.complete(null);
    expect(await ServerLyricService.load(api, track, () => true), isNotNull);
    expect(api.calls, ['query/42/3', 'check/42/3']);
  });
  test('a superseded request never fetches on the new session', () async {
    var active = true;
    final pending = ServerLyricService.load(api, track, () => active);
    active = false;
    api.query.complete(results);
    expect(await pending, isNull);
    expect(api.calls, ['query/42/3']);
  });
  test('offline, official, foreign site and wrong work never query', () async {
    for (final item in [
      track.copyWith(url: 'file:///song'),
      track.copyWith(url: 'https://api.asmr.one/song'),
      track.copyWith(url: 'https://other.example/song'),
      track.copyWith(hash: '44/3'),
    ]) {
      expect(await ServerLyricService.load(api, item, () => true), isNull);
    }
    expect(api.calls, isEmpty);
  });
}
