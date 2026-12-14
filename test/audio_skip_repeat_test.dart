import 'dart:async';
import 'dart:io';

import 'package:hive_flutter/hive_flutter.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:kikoeru_flutter/src/services/storage_service.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:kikoeru_flutter/src/models/audio_track.dart';
import 'package:kikoeru_flutter/src/models/playback_repeat_mode.dart';
import 'package:kikoeru_flutter/src/services/audio_player_service.dart';

const _tracks = [
  AudioTrack(id: '1', title: 'First', url: 'https://example.test/1'),
  AudioTrack(id: '2', title: 'Second', url: 'https://example.test/2'),
  AudioTrack(id: '3', title: 'Third', url: 'https://example.test/3'),
];

class _Player extends Fake implements AudioPlayer {
  final states = StreamController<PlayerState>.broadcast();
  Completer<Duration?>? slow;
  final started = Completer<void>();
  final loadedUrls = <String>[];

  @override
  bool playing = false;
  @override
  ProcessingState processingState = ProcessingState.ready;
  @override
  PlayerState get playerState => PlayerState(playing, processingState);
  @override
  Stream<PlayerState> get playerStateStream => states.stream;
  @override
  Stream<Duration> get positionStream => const Stream.empty();
  @override
  Stream<Duration?> get durationStream => const Stream.empty();
  @override
  Duration get position => Duration.zero;
  @override
  Duration get duration => const Duration(minutes: 1);

  @override
  Future<void> play() async => playing = true;
  @override
  Future<void> pause() async => playing = false;
  @override
  Future<void> seek(Duration? position, {int? index}) async {}
  @override
  Future<Duration?> setUrl(
    String url, {
    Map<String, String>? headers,
    Duration? initialPosition,
    bool preload = true,
    dynamic tag,
  }) async {
    loadedUrls.add(url);
    if (slow != null && url == _tracks[1].url) {
      started.complete();
      return slow!.future;
    }
    return const Duration(minutes: 1);
  }

  @override
  Future<void> setLoopMode(LoopMode mode) async {}
  @override
  Future<void> dispose() => states.close();
}

class _Service extends AudioPlayerService {
  _Service(super.player, {required super.queue}) : super.forTesting();

  @override
  Future<void> persistPlaybackPosition() async {}

  final seeks = <Duration>[];
  @override
  Future<void> seek(Duration position) async {
    seeks.add(position);
    await super.seek(position);
  }

  @override
  Future<void> persistPlaybackSession() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<(_Player, _Service)> atIndex(
    int index,
    PlaybackRepeatMode mode,
  ) async {
    final player = _Player();
    final service = _Service(player, queue: _tracks);
    await service.setRepeatMode(mode);
    await service.skipToIndex(index);
    player.loadedUrls.clear();
    return (player, service);
  }

  test(
    'skip buttons share the haptics-aware seek and clamp to the track',
    () async {
      final service = _Service(_Player(), queue: _tracks);
      addTearDown(service.dispose);
      await service.seekForward(const Duration(seconds: 10));
      await service.seekForward(const Duration(minutes: 2));
      await service.seekBackward(const Duration(seconds: 10));
      expect(service.seeks, [
        const Duration(seconds: 10),
        const Duration(minutes: 1),
        Duration.zero,
      ]);
    },
  );

  test('pending history lookup expires on a newer request, pause or skip', () async {
    final service = _Service(_Player(), queue: _tracks);
    addTearDown(service.dispose);
    final first = service.beginHistoryResume();
    final second = service.beginHistoryResume();
    expect(first(), isFalse);
    expect(second(), isTrue);
    await service.pause();
    expect(second(), isFalse);
    final third = service.beginHistoryResume();
    await service.skipToNext();
    expect(third(), isFalse);
  });

  test('late history load cannot seek or play a newer paused queue', () async {
    final dir = await Directory.systemTemp.createTemp('kiko-history-');
    Hive.init(dir.path);
    SharedPreferences.setMockInitialValues({});
    await StorageService.init();
    addTearDown(() async {
      await Hive.close();
      await dir.delete(recursive: true);
    });
    final player = _Player()..slow = Completer();
    final service = _Service(player, queue: _tracks);
    addTearDown(service.dispose);
    final first = service.playQueue(
      [_tracks[1]],
      initialPosition: const Duration(seconds: 20),
    );
    await player.started.future;
    expect(await service.playQueue([_tracks[2]]), isTrue);
    await service.pause();
    player.slow!.complete(const Duration(minutes: 1));
    expect(await first, isFalse);
    expect(service.currentTrack, _tracks[2]);
    expect(service.seeks, isEmpty);
    expect(player.playing, isFalse);
  });

  for (final fail in [true, false]) {
    test(
      'late load (failure=$fail) does not replace the newer track',
      () async {
        final player = _Player()..slow = Completer();
        final service = _Service(player, queue: _tracks);
        addTearDown(service.dispose);
        final seen = <AudioTrack?>[];
        final subscription = service.currentTrackStream.listen(seen.add);
        addTearDown(subscription.cancel);
        final slow = service.skipToNext();
        await player.started.future;
        await service.skipToNext();
        if (fail) {
          final failure = expectLater(slow, throwsStateError);
          player.slow!.completeError(StateError('late failure'));
          await failure;
        } else {
          player.slow!.complete(const Duration(minutes: 1));
          await slow;
        }
        await Future<void>.delayed(Duration.zero);
        expect(service.currentIndex, 2);
        expect(player.playing, isTrue);
        expect(seen, [_tracks[2]]);
      },
    );
  }

  for (final mode in [PlaybackRepeatMode.all, PlaybackRepeatMode.one]) {
    test('next on the last track wraps to the first in $mode', () async {
      final (player, service) = await atIndex(2, mode);
      expect(service.hasNext, isTrue);
      await service.skipToNext();
      expect(service.currentIndex, 0);
      expect(player.loadedUrls, ['https://example.test/1']);
      expect(player.playing, isTrue);
      await service.dispose();
    });

    test('previous on the first track wraps to the last in $mode', () async {
      final (player, service) = await atIndex(0, mode);
      expect(service.hasPrevious, isTrue);
      await service.skipToPrevious();
      expect(service.currentIndex, 2);
      expect(player.loadedUrls, ['https://example.test/3']);
      await service.dispose();
    });
  }

  test('shuffle handles empty and one-track queues', () async {
    final service = _Service(_Player(), queue: []);
    await service.setRepeatMode(PlaybackRepeatMode.shuffle);
    expect(service.hasNext, isFalse);
    expect(service.hasPrevious, isFalse);
    await service.dispose();

    final single = _Service(_Player(), queue: [_tracks.first]);
    await single.setRepeatMode(PlaybackRepeatMode.shuffle);
    await single.skipToNext();
    await single.skipToPrevious();
    expect(single.currentTrack, _tracks.first);
    await single.dispose();
  });

  test(
    'without repeat, next on the last track still reports no next track',
    () async {
      final (player, service) = await atIndex(2, PlaybackRepeatMode.off);
      await expectLater(service.skipToNext(), throwsException);
      expect(service.currentIndex, 2);
      expect(player.loadedUrls, isEmpty);
      await service.dispose();
    },
  );

  test('next in the middle of the queue is unchanged', () async {
    final (_, service) = await atIndex(0, PlaybackRepeatMode.all);
    await service.skipToNext();
    expect(service.currentIndex, 1);
    await service.dispose();
  });
}
