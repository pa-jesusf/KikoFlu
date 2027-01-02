import 'dart:async';

import 'package:audio_session/audio_session.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:kikoeru_flutter/l10n/app_localizations.dart';
import 'package:kikoeru_flutter/src/providers/settings_provider.dart';
import 'package:kikoeru_flutter/src/screens/preferences_screen.dart';
import 'package:kikoeru_flutter/src/services/audio_player_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakePlayer extends Fake implements AudioPlayer {
  final StreamController<PlayerState> _stateController =
      StreamController<PlayerState>.broadcast();

  @override
  bool playing = false;

  @override
  ProcessingState processingState = ProcessingState.ready;

  @override
  PlayerState get playerState => PlayerState(playing, processingState);

  @override
  Stream<PlayerState> get playerStateStream => _stateController.stream;

  @override
  Stream<Duration> get positionStream => const Stream<Duration>.empty();

  @override
  Stream<Duration?> get durationStream => const Stream<Duration>.empty();

  @override
  Duration get position => Duration.zero;

  @override
  Duration? get duration => const Duration(minutes: 1);

  @override
  Duration get bufferedPosition => Duration.zero;

  @override
  double volume = 1.0;

  @override
  double speed = 1.0;

  final List<double> volumeHistory = <double>[];
  int playCalls = 0;
  int pauseCalls = 0;
  int stopCalls = 0;

  void _emit() {
    if (!_stateController.isClosed) _stateController.add(playerState);
  }

  @override
  Future<void> play() async {
    playCalls++;
    playing = true;
    _emit();
  }

  @override
  Future<void> pause() async {
    pauseCalls++;
    playing = false;
    _emit();
  }

  @override
  Future<void> stop() async {
    stopCalls++;
    playing = false;
    _emit();
  }

  @override
  Future<void> setVolume(double volume) async {
    this.volume = volume;
    volumeHistory.add(volume);
  }

  @override
  Future<void> seek(Duration? position, {int? index}) async {}

  @override
  Future<void> setLoopMode(LoopMode mode) async {}

  @override
  Future<void> dispose() => _stateController.close();
}

class _FakeFocusSession implements AudioFocusSession {
  final StreamController<AudioInterruptionEvent> interruptions =
      StreamController<AudioInterruptionEvent>.broadcast();
  final List<bool> calls = <bool>[];
  bool nextResult = true;
  Completer<bool>? pendingCompleter;

  @override
  Future<bool> setActive(bool active) async {
    calls.add(active);
    final pending = pendingCompleter;
    if (pending != null) {
      pendingCompleter = null;
      return pending.future;
    }
    return nextResult;
  }

  @override
  Stream<AudioInterruptionEvent> get interruptionEventStream =>
      interruptions.stream;

  Future<void> close() => interruptions.close();
}

class _TestAudioPlayerService extends AudioPlayerService {
  _TestAudioPlayerService(
    super.player, {
    bool isAndroidForTesting = true,
    super.focusSession,
    super.noisyEventStream,
    super.simultaneousPlaybackLoader,
  }) : super.forTesting(isAndroidForTesting: isAndroidForTesting);

  @override
  Future<void> persistPlaybackPosition() async {}
}

Future<void> flushAsync() async {
  // Flush broadcast stream deliveries and chained microtasks deterministically.
  await Future<void>.delayed(Duration.zero);
  await Future<void>.delayed(Duration.zero);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  group('AudioPlayerService simultaneous playback policy (Android)', () {
    test('non-mix mode requests focus on play and abandons on stop', () async {
      final player = _FakePlayer();
      final focus = _FakeFocusSession();
      final service = _TestAudioPlayerService(player, focusSession: focus);
      addTearDown(service.dispose);
      addTearDown(focus.close);

      expect(service.allowSimultaneousPlayback, isFalse);

      await service.play();
      expect(focus.calls, <bool>[true]);
      expect(player.playing, isTrue);
      expect(service.allowSimultaneousPlayback, isFalse);

      // Pause keeps focus (like just_audio default) so transient resume works.
      await service.pause();
      expect(player.playing, isFalse);
      expect(focus.calls, <bool>[true]);

      await service.stop();
      expect(focus.calls, <bool>[true, false]);
    });

    test(
      'cold-start SharedPreferences value is honored on first play',
      () async {
        SharedPreferences.setMockInitialValues(<String, Object>{
          'audio_simultaneous_playback_enabled': true,
        });
        final player = _FakePlayer();
        final focus = _FakeFocusSession();
        final service = _TestAudioPlayerService(player, focusSession: focus);
        addTearDown(service.dispose);
        addTearDown(focus.close);

        // Before preference finishes loading, service defaults to non-mix.
        await service.play();
        expect(service.allowSimultaneousPlayback, isTrue);
        expect(focus.calls, isEmpty, reason: 'mix mode must not request focus');
        expect(player.playing, isTrue);
      },
    );

    test(
      'explicit toggle during pending pref load is not overwritten',
      () async {
        final loaderCompleter = Completer<bool>();
        final player = _FakePlayer();
        final focus = _FakeFocusSession();
        final service = _TestAudioPlayerService(
          player,
          focusSession: focus,
          simultaneousPlaybackLoader: () => loaderCompleter.future,
        );
        addTearDown(service.dispose);
        addTearDown(focus.close);

        final playFuture = service.play();
        await service.updateSimultaneousPlaybackEnabled(true);
        loaderCompleter.complete(false);
        await playFuture;
        await flushAsync();

        expect(service.allowSimultaneousPlayback, isTrue);
        expect(focus.calls, isEmpty);
        expect(player.playing, isTrue);
      },
    );

    test('pause during pending focus request blocks late auto-start', () async {
      final player = _FakePlayer();
      final focus = _FakeFocusSession();
      final pendingCompleter = Completer<bool>();
      focus.pendingCompleter = pendingCompleter;
      final service = _TestAudioPlayerService(player, focusSession: focus);
      addTearDown(service.dispose);
      addTearDown(focus.close);

      final playFuture = service.play();
      for (var i = 0; i < 20 && focus.calls.isEmpty; i++) {
        await Future<void>.delayed(Duration.zero);
      }
      expect(focus.calls, <bool>[true]);

      await service.pause();
      pendingCompleter.complete(true);
      await playFuture;
      await flushAsync();

      expect(player.playing, isFalse);
      expect(player.playCalls, 0);
    });

    test('mix mode ignores duck and pause interruptions', () async {
      final player = _FakePlayer();
      final focus = _FakeFocusSession();
      final service = _TestAudioPlayerService(player, focusSession: focus);
      addTearDown(service.dispose);
      addTearDown(focus.close);

      await service.updateSimultaneousPlaybackEnabled(true);
      await service.setVolume(0.8);
      await service.play();
      expect(focus.calls, isEmpty);
      expect(player.volume, closeTo(0.8, 1e-6));

      focus.interruptions.add(
        AudioInterruptionEvent(true, AudioInterruptionType.duck),
      );
      await flushAsync();
      expect(player.volume, closeTo(0.8, 1e-6));

      focus.interruptions.add(
        AudioInterruptionEvent(true, AudioInterruptionType.pause),
      );
      await flushAsync();
      expect(player.playing, isTrue);
      expect(player.pauseCalls, 0);
    });

    test('non-mix duck scales volume and restores cleanly', () async {
      final player = _FakePlayer();
      final focus = _FakeFocusSession();
      final service = _TestAudioPlayerService(player, focusSession: focus);
      addTearDown(service.dispose);
      addTearDown(focus.close);

      await service.setVolume(0.8);
      await service.play();

      focus.interruptions.add(
        AudioInterruptionEvent(true, AudioInterruptionType.duck),
      );
      await flushAsync();
      expect(player.volume, closeTo(0.4, 1e-6));

      focus.interruptions.add(
        AudioInterruptionEvent(false, AudioInterruptionType.duck),
      );
      await flushAsync();
      expect(player.volume, closeTo(0.8, 1e-6));

      // Duck followed by pause loss: volume factor must be restored on pause.
      focus.interruptions.add(
        AudioInterruptionEvent(true, AudioInterruptionType.duck),
      );
      await flushAsync();
      focus.interruptions.add(
        AudioInterruptionEvent(true, AudioInterruptionType.pause),
      );
      await flushAsync();
      expect(player.playing, isFalse);
      expect(player.volume, closeTo(0.8, 1e-6));
    });

    test(
      'transient pause interruption resumes, user pause blocks resume',
      () async {
        final player = _FakePlayer();
        final focus = _FakeFocusSession();
        final service = _TestAudioPlayerService(player, focusSession: focus);
        addTearDown(service.dispose);
        addTearDown(focus.close);

        await service.play();
        focus.interruptions.add(
          AudioInterruptionEvent(true, AudioInterruptionType.pause),
        );
        await flushAsync();
        expect(player.playing, isFalse);

        focus.interruptions.add(
          AudioInterruptionEvent(false, AudioInterruptionType.pause),
        );
        await flushAsync();
        expect(player.playing, isTrue);

        // Permanent loss (AUDIOFOCUS_LOSS -> begin unknown) pauses without resume.
        focus.interruptions.add(
          AudioInterruptionEvent(true, AudioInterruptionType.unknown),
        );
        await flushAsync();
        expect(player.playing, isFalse);
        // Next play must request focus again (native focus request was cleared).
        await service.play();
        expect(player.playing, isTrue);
        expect(focus.calls, <bool>[true, true]);

        // If user explicitly pauses during interruption, do not auto-resume.
        focus.interruptions.add(
          AudioInterruptionEvent(true, AudioInterruptionType.pause),
        );
        await flushAsync();
        expect(player.playing, isFalse);
        await service.pause();
        focus.interruptions.add(
          AudioInterruptionEvent(false, AudioInterruptionType.pause),
        );
        await flushAsync();
        expect(player.playing, isFalse);
      },
    );

    test('denied focus prevents playback in non-mix mode only', () async {
      final player = _FakePlayer();
      final focus = _FakeFocusSession()..nextResult = false;
      final service = _TestAudioPlayerService(player, focusSession: focus);
      addTearDown(service.dispose);
      addTearDown(focus.close);

      await service.play();
      expect(player.playing, isFalse);
      expect(player.playCalls, 0);
      expect(focus.calls, <bool>[true]);

      await service.updateSimultaneousPlaybackEnabled(true);
      await service.play();
      expect(player.playing, isTrue);
      expect(focus.calls, <bool>[true]);
    });

    test(
      'hot toggle releases/reacquires focus without pausing playback',
      () async {
        final player = _FakePlayer();
        final focus = _FakeFocusSession();
        final service = _TestAudioPlayerService(player, focusSession: focus);
        addTearDown(service.dispose);
        addTearDown(focus.close);

        await service.play();
        expect(focus.calls, <bool>[true]);

        await service.updateSimultaneousPlaybackEnabled(true);
        expect(focus.calls, <bool>[true, false]);
        expect(player.playing, isTrue);
        expect(player.pauseCalls, 0);
        expect(service.allowSimultaneousPlayback, isTrue);

        await service.updateSimultaneousPlaybackEnabled(false);
        expect(focus.calls, <bool>[true, false, true]);
        expect(player.playing, isTrue);
        expect(player.pauseCalls, 0);
        expect(service.allowSimultaneousPlayback, isFalse);

        // Turning mix off while paused must not request focus until next play.
        await service.pause();
        await service.updateSimultaneousPlaybackEnabled(true);
        await service.updateSimultaneousPlaybackEnabled(false);
        expect(focus.calls, <bool>[true, false, true, false]);

        // Toggling does not depend on audio passthrough setting.
        await service.updateAudioSessionConfig(true);
        await service.updateSimultaneousPlaybackEnabled(true);
        expect(service.allowSimultaneousPlayback, isTrue);
      },
    );

    test('becoming noisy pauses in both mix and non-mix modes', () async {
      final noisyController = StreamController<void>.broadcast();
      final player = _FakePlayer();
      final focus = _FakeFocusSession();
      final service = _TestAudioPlayerService(
        player,
        focusSession: focus,
        noisyEventStream: noisyController.stream,
      );
      addTearDown(noisyController.close);
      addTearDown(service.dispose);
      addTearDown(focus.close);

      await service.play();
      expect(player.playing, isTrue);
      noisyController.add(null);
      await flushAsync();
      expect(player.playing, isFalse);

      await service.updateSimultaneousPlaybackEnabled(true);
      await service.play();
      expect(player.playing, isTrue);
      noisyController.add(null);
      await flushAsync();
      expect(player.playing, isFalse);
    });

    test('non-Android platforms never manage Android focus', () async {
      final player = _FakePlayer();
      final focus = _FakeFocusSession();
      final service = _TestAudioPlayerService(
        player,
        isAndroidForTesting: false,
        focusSession: focus,
      );
      addTearDown(service.dispose);
      addTearDown(focus.close);

      await service.updateSimultaneousPlaybackEnabled(true);
      await service.play();
      expect(service.allowSimultaneousPlayback, isFalse);
      expect(focus.calls, isEmpty);
      expect(player.playing, isTrue);
    });
  });

  group('allowSimultaneousPlaybackProvider persistence', () {
    test('default is false and key matches service preference key', () async {
      final container = ProviderContainer();
      addTearDown(container.dispose);

      final notifier = container.read(
        allowSimultaneousPlaybackProvider.notifier,
      );
      await notifier.ready;

      expect(
        AllowSimultaneousPlaybackNotifier.preferenceKey,
        AudioPlayerService.simultaneousPlaybackPreferenceKey,
      );
      expect(container.read(allowSimultaneousPlaybackProvider), isFalse);

      await notifier.toggle(true);
      final prefs = await SharedPreferences.getInstance();
      expect(
        prefs.getBool(AudioPlayerService.simultaneousPlaybackPreferenceKey),
        isTrue,
      );
    });

    test('auto-restores persisted value without reading ready first', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        AudioPlayerService.simultaneousPlaybackPreferenceKey: true,
      });
      final container = ProviderContainer();
      addTearDown(container.dispose);

      container.read(allowSimultaneousPlaybackProvider);
      for (
        var i = 0;
        i < 20 && !container.read(allowSimultaneousPlaybackProvider);
        i++
      ) {
        await Future<void>.delayed(Duration.zero);
      }
      expect(container.read(allowSimultaneousPlaybackProvider), isTrue);
    });

    test('local toggle before load completes is not overwritten', () async {
      final container = ProviderContainer();
      addTearDown(container.dispose);

      final notifier = container.read(
        allowSimultaneousPlaybackProvider.notifier,
      );
      await notifier.toggle(true);
      await notifier.ready;
      expect(container.read(allowSimultaneousPlaybackProvider), isTrue);
    });
  });

  group('PreferencesScreen simultaneous playback tile', () {
    const title = 'Allow simultaneous playback with other apps';

    Widget buildApp(ProviderContainer container, TargetPlatform platform) {
      return UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          locale: const Locale('en'),
          theme: ThemeData(platform: platform),
          localizationsDelegates: S.localizationsDelegates,
          supportedLocales: S.supportedLocales,
          home: const PreferencesScreen(),
        ),
      );
    }

    testWidgets('Android shows toggle and stays independent of passthrough', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(390, 1200);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      SharedPreferences.setMockInitialValues(<String, Object>{
        'audio_passthrough_enabled': true,
      });
      final container = ProviderContainer();
      addTearDown(container.dispose);
      await container.read(audioPassthroughProvider.notifier).toggle(true);
      await container.read(allowSimultaneousPlaybackProvider.notifier).ready;

      await tester.pumpWidget(buildApp(container, TargetPlatform.android));
      await tester.pumpAndSettle();

      await tester.scrollUntilVisible(
        find.text(title),
        250,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();

      final tileFinder = find.widgetWithText(SwitchListTile, title);
      expect(tileFinder, findsOneWidget);
      var tile = tester.widget<SwitchListTile>(tileFinder);
      expect(tile.value, isFalse);
      expect(
        tile.onChanged,
        isNotNull,
        reason: 'passthrough must not grey it out',
      );

      await tester.tap(tileFinder);
      await tester.pumpAndSettle();

      tile = tester.widget<SwitchListTile>(tileFinder);
      expect(tile.value, isTrue);
      expect(container.read(allowSimultaneousPlaybackProvider), isTrue);
      expect(container.read(audioPassthroughProvider), isTrue);
      final prefs = await SharedPreferences.getInstance();
      expect(
        prefs.getBool(AudioPlayerService.simultaneousPlaybackPreferenceKey),
        isTrue,
      );
    });

    for (final platform in <TargetPlatform>[
      TargetPlatform.iOS,
      TargetPlatform.windows,
      TargetPlatform.macOS,
    ]) {
      testWidgets('$platform does not show simultaneous playback tile', (
        tester,
      ) async {
        tester.view.physicalSize = const Size(390, 1200);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final container = ProviderContainer();
        addTearDown(container.dispose);

        await tester.pumpWidget(buildApp(container, platform));
        await tester.pumpAndSettle();

        for (var i = 0; i < 12; i++) {
          await tester.drag(
            find.byType(Scrollable).first,
            const Offset(0, -800),
          );
          await tester.pumpAndSettle();
        }

        expect(find.text(title), findsNothing);
      });
    }
  });
}
