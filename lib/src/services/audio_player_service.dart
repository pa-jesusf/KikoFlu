import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:just_audio/just_audio.dart';
import 'package:audio_service/audio_service.dart';
import 'package:audio_session/audio_session.dart';
import 'package:dio/dio.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:smtc_windows/smtc_windows.dart';

import '../models/audio_track.dart';
import '../models/playback_repeat_mode.dart';
import '../models/audio_gain_settings.dart';
import 'cache_service.dart';
import 'floating_lyric_service.dart';
import 'caching_stream_audio_source.dart';
import 'audio_haptics_service.dart';
import 'log_service.dart';
import 'playback_history_service.dart';
import 'playback_session_store.dart';
import 'download_path_service.dart';
import 'storage_service.dart';
import '../utils/image_blur_util.dart';
import '../utils/local_file_url.dart';

final _log = LogService.instance;

/// 音频会话焦点操作抽象，便于在单元测试中替换真实 `audio_session` 通道。
@visibleForTesting
abstract interface class AudioFocusSession {
  Future<bool> setActive(bool active);
  Stream<AudioInterruptionEvent> get interruptionEventStream;
}

class _AudioSessionFocusSession implements AudioFocusSession {
  @override
  Future<bool> setActive(bool active) async {
    final session = await AudioSession.instance;
    return session.setActive(active);
  }

  @override
  Stream<AudioInterruptionEvent> get interruptionEventStream =>
      Stream<AudioSession>.fromFuture(AudioSession.instance).asyncExpand(
        (session) => session.interruptionEventStream,
      );
}

class AudioPlayerService {
  static AudioPlayerService? _instance;
  static AudioPlayerService get instance =>
      _instance ??= AudioPlayerService._();

  AudioPlayerService._() : _shuffleRandom = math.Random() {
    if (Platform.isAndroid) {
      _androidLoudnessEnhancer = AndroidLoudnessEnhancer();
      _player = AudioPlayer(
        audioPipeline: AudioPipeline(
          androidAudioEffects: [_androidLoudnessEnhancer!],
        ),
        // 音频焦点申请与打断响应统一由本服务接管，支持“同时播放”免重建热切换。
        handleAudioSessionActivation: false,
        handleInterruptions: false,
      );
    } else {
      _player = AudioPlayer();
    }
    _setupAudioFocusAndNoisyHandling();
  }

  @visibleForTesting
  AudioPlayerService.forTesting(
    AudioPlayer player, {
    List<AudioTrack> queue = const [],
    math.Random? shuffleRandom,
    this._isAndroidForTesting,
    AudioFocusSession? focusSession,
    Stream<void>? noisyEventStream,
    this._simultaneousPlaybackLoader,
  }) : _shuffleRandom = shuffleRandom ?? math.Random(),
       _audioFocusSession = focusSession,
       _noisyEventStreamForTesting = noisyEventStream {
    _player = player;
    _queue.addAll(queue);
    _setupPlayerListeners();
    _setupAudioFocusAndNoisyHandling();
  }

  late final AudioPlayer _player;
  AndroidLoudnessEnhancer? _androidLoudnessEnhancer;
  final AudioHapticsService _hapticsService = AudioHapticsService.instance;
  final List<AudioTrack> _queue = [];
  int _currentIndex = 0;
  AudioHandler? _audioHandler;
  PlaybackRepeatMode _repeatMode = PlaybackRepeatMode.off;
  final List<int> _shuffleOrder = [];
  final math.Random _shuffleRandom;
  String? _tempPlaybackFilePath; // 临时音频副本路径，用于规避字幕冲突
  Directory? _tempAudioDirectory;
  bool _isSwitchingTrack = false; // Flag to indicate track switching state

  static const Duration _sessionCheckpointInterval = Duration(seconds: 5);
  final PlaybackSessionStore _playbackSessionStore =
      const SharedPreferencesPlaybackSessionStore();
  Future<void> _sessionWrite = Future.value();
  int _lastSessionPositionMs = 0;
  bool _isRestoringSession = false;
  bool _sessionCompleted = false;
  bool _handlingTrackCompletion = false;
  int _pauseGeneration = 0;
  int _loadGeneration = 0;
  int _historyRequest = 0;
  AudioTrack? _readyTrack;
  String? _sessionOwnerKey;

  // 下一首预加载：剩余时长低于此阈值时提前缓存下一首，避免切歌空档
  // null 表示关闭预加载。默认 10 秒，可由设置更新。
  Duration? _preloadThreshold = const Duration(seconds: 10);
  String? _prefetchedNextHash; // 已为哪个 hash 触发过预取，避免重复

  static const List<String> _lyricExtensions = [
    '.lrc',
    '.srt',
    '.vtt',
    '.ass',
    '.ssa',
  ];

  static const Set<String> _audioExtensions = {
    '.mp3',
    '.wav',
    '.flac',
    '.m4a',
    '.aac',
    '.ogg',
    '.opus',
    '.wma',
    '.m4b',
  };

  // macOS specific: Track completion state to prevent duplicate triggers
  bool _completionHandled = false;
  Timer?
  _completionCheckTimer; // macOS workaround for StreamAudioSource completion bug

  // Windows SMTC support
  SMTCWindows? _smtc;

  // Privacy mode settings
  bool _privacyEnabled = false;
  bool _privacyBlurCover = true;
  bool _privacyMaskTitle = true;
  String _privacyCustomTitle = '正在播放音频';

  // Audio haptics settings
  bool _hapticsEnabled = false;
  double _hapticsIntensity = 0.85;

  // Logical user volume and the independent global gain setting.
  double _userVolume = 1;
  double _audioGainDecibels = AudioGainSettings.defaultDecibels;
  bool _audioPassthroughEnabled = false;

  // 允许与其他应用同时播放（仅 Android）：开启时不申请也不响应音频焦点。
  static const String simultaneousPlaybackPreferenceKey =
      'audio_simultaneous_playback_enabled';
  static const MethodChannel _noisyChannel = MethodChannel(
    'com.meteor.kikoeruflutter/audio_noisy',
  );
  static const double _duckVolumeFactor = 0.5;

  bool _allowSimultaneousPlayback = false;
  bool _audioFocusHeld = false;
  Future<bool>? _audioFocusRequestInFlight;
  bool _playInterrupted = false;
  int _interruptedPauseGeneration = -1;
  double _focusDuckFactor = 1.0;
  int _simultaneousPlaybackSettingGeneration = 0;
  Future<void>? _simultaneousPlaybackPrefLoad;

  AudioFocusSession? _audioFocusSession;
  StreamSubscription<AudioInterruptionEvent>? _interruptionSubscription;
  StreamSubscription<void>? _noisySubscription;
  bool _noisyChannelHandlerAttached = false;
  bool? _isAndroidForTesting;
  Stream<void>? _noisyEventStreamForTesting;
  Future<bool> Function()? _simultaneousPlaybackLoader;

  bool get _isAndroidAudioTarget => _isAndroidForTesting ?? Platform.isAndroid;
  bool get _hasRealAndroidAudioPlugins =>
      _isAndroidForTesting == null && Platform.isAndroid;

  /// 当前是否开启了“允许与其他应用同时播放”（非 Android 平台始终为 false）。
  bool get allowSimultaneousPlayback =>
      _isAndroidAudioTarget && _allowSimultaneousPlayback;

  // Stream controllers
  final StreamController<List<AudioTrack>> _queueController =
      StreamController.broadcast();
  final StreamController<AudioTrack?> _currentTrackController =
      StreamController.broadcast();
  final StreamController<bool> _trackLoadingController =
      StreamController<bool>.broadcast();
  // Synchronous delivery lets a sleep timer veto repeat/advance before it starts.
  final StreamController<void> _trackEndController =
      StreamController<void>.broadcast(sync: true);

  Stream<void> get trackEndStream => _trackEndController.stream;

  // Initialize the service
  Future<void> initialize() async {
    // Initialize audio service handler for system integration
    _audioHandler = await AudioService.init(
      builder: () => _AudioPlayerHandler(this),
      config: const AudioServiceConfig(
        androidNotificationChannelId:
            'com.example.kikoeru_flutter.channel.audio',
        androidNotificationChannelName: 'Kikoeru Audio',
        androidNotificationOngoing: false,
        androidStopForegroundOnPause: false,
        androidShowNotificationBadge: true,
      ),
    );

    // Set initial playback state for all platforms
    _updatePlaybackState();
    _hapticsService.attachPlaybackState(
      positionProvider: () => _player.position,
      playingProvider: () => _player.playing,
    );

    // Initialize Windows SMTC (System Media Transport Controls)
    if (Platform.isWindows) {
      try {
        _smtc = SMTCWindows(
          config: const SMTCConfig(
            fastForwardEnabled: false,
            nextEnabled: true,
            pauseEnabled: true,
            playEnabled: true,
            rewindEnabled: false,
            prevEnabled: true,
            stopEnabled: true,
          ),
        );

        // Register SMTC button callbacks
        _smtc!.buttonPressStream.listen((button) {
          if (_instance == null) return; // Prevent callback after disposal
          switch (button) {
            case PressedButton.play:
              play();
              break;
            case PressedButton.pause:
              pause();
              break;
            case PressedButton.next:
              skipToNext();
              break;
            case PressedButton.previous:
              skipToPrevious();
              break;
            case PressedButton.stop:
              stop();
              break;
            default:
              break;
          }
        });

        // Enable SMTC
        _smtc!.enableSmtc();
      } catch (e) {
        _log.captureOutput(
          '[AudioPlayerService] Failed to initialize SMTC: $e',
        );
      }
    }

    _setupPlayerListeners();
  }

  /// 更新音频会话配置（直通/独占模式）
  Future<void> updateAudioSessionConfig(bool enablePassthrough) async {
    _audioPassthroughEnabled = enablePassthrough;
    await _applyOutputLevel();

    if (!Platform.isAndroid && !Platform.isIOS) return;

    // iOS 平台如果用户认为不支持，则不应用直通配置，或者仅应用基础配置
    // 这里根据需求，如果是在 iOS 上，我们可能不希望开启 "movie" 模式，或者保持默认
    // 但为了代码一致性，我们还是允许配置，但可以通过平台判断来调整参数
    if (Platform.isIOS && enablePassthrough) {
      // 如果用户明确说 iOS 不支持，我们可以选择在这里直接返回，或者应用一个"无害"的配置
      // 暂时保持与 Android 一致的逻辑，但如果用户反馈有问题，可以随时禁用
      // _log.captureOutput('[AudioPlayerService] iOS passthrough requested but might not be fully supported.');
    }

    try {
      _log.captureOutput(
        '[AudioPlayerService] Updating AudioSession config. Passthrough enabled: $enablePassthrough',
      );
      final session = await AudioSession.instance;

      if (enablePassthrough) {
        // Keep Apple playback non-mixable so this app can own the system Now
        // Playing session. The Android attributes remain movie-oriented.
        await session.configure(
          const AudioSessionConfiguration(
            avAudioSessionCategory: AVAudioSessionCategory.playback,
            avAudioSessionMode: AVAudioSessionMode.moviePlayback,
            androidAudioAttributes: AndroidAudioAttributes(
              contentType: AndroidAudioContentType.movie,
              flags: AndroidAudioFlags.none,
              usage: AndroidAudioUsage.media,
            ),
            androidAudioFocusGainType: AndroidAudioFocusGainType.gain,
            androidWillPauseWhenDucked: true,
          ),
        );
      } else {
        await session.configure(const AudioSessionConfiguration.music());
      }
      _log.captureOutput(
        '[AudioPlayerService] AudioSession updated successfully.',
      );
    } catch (e) {
      _log.captureOutput(
        '[AudioPlayerService] Error updating AudioSession: $e',
      );
    }
  }

  void _setupAudioFocusAndNoisyHandling() {
    if (!_isAndroidAudioTarget) return;

    final focusSession =
        _audioFocusSession ??
        (_hasRealAndroidAudioPlugins ? _AudioSessionFocusSession() : null);
    if (focusSession != null) {
      _audioFocusSession = focusSession;
      _interruptionSubscription = focusSession.interruptionEventStream.listen(
        _handleAudioInterruption,
        onError: (Object e) {
          _log.captureOutput(
            '[AudioPlayerService] Interruption stream error: $e',
          );
        },
      );
    }

    final injectedNoisyStream = _noisyEventStreamForTesting;
    if (injectedNoisyStream != null) {
      _noisySubscription = injectedNoisyStream.listen(
        (_) => _handleBecomingNoisy(),
      );
    } else if (_hasRealAndroidAudioPlugins) {
      _noisyChannelHandlerAttached = true;
      _noisyChannel.setMethodCallHandler((call) async {
        if (call.method == 'onBecomingNoisy') {
          _handleBecomingNoisy();
        }
      });
      unawaited(
        _noisyChannel.invokeMethod<void>('startListening').catchError((
          Object e,
        ) {
          _log.captureOutput(
            '[AudioPlayerService] Failed to start noisy receiver: $e',
          );
        }),
      );
    }
  }

  /// 更新是否允许与其他应用同时播放（仅 Android 生效）。
  /// 开启时释放已持有的音频焦点并忽略打断；关闭时若正在播放则重新获取焦点。
  Future<void> updateSimultaneousPlaybackEnabled(bool enabled) async {
    if (!_isAndroidAudioTarget) return;
    _log.captureOutput(
      '[AudioPlayerService] Simultaneous playback update: enabled=$enabled, playing=${_player.playing}',
    );
    _simultaneousPlaybackSettingGeneration++;
    // 显式调用优先于尚未完成的冷启动读取，避免旧值回写覆盖。
    _simultaneousPlaybackPrefLoad ??= Future.value();
    await _applySimultaneousPlaybackSetting(enabled);
  }

  Future<void> _ensureSimultaneousPlaybackPreferenceLoaded() {
    if (!_isAndroidAudioTarget) return Future.value();
    return _simultaneousPlaybackPrefLoad ??=
        _loadSimultaneousPlaybackPreference();
  }

  Future<void> _loadSimultaneousPlaybackPreference() async {
    final generation = _simultaneousPlaybackSettingGeneration;
    bool? loadedValue;
    try {
      final loader = _simultaneousPlaybackLoader;
      if (loader != null) {
        loadedValue = await loader();
      } else {
        final prefs = await SharedPreferences.getInstance();
        loadedValue =
            prefs.getBool(simultaneousPlaybackPreferenceKey) ?? false;
      }
    } catch (e) {
      _log.captureOutput(
        '[AudioPlayerService] Failed to load simultaneous playback setting: $e',
      );
    }
    if (loadedValue == null ||
        generation != _simultaneousPlaybackSettingGeneration) {
      return;
    }
    await _applySimultaneousPlaybackSetting(loadedValue);
  }

  Future<void> _applySimultaneousPlaybackSetting(bool enabled) async {
    if (!_isAndroidAudioTarget) return;
    final changed = _allowSimultaneousPlayback != enabled;
    _allowSimultaneousPlayback = enabled;

    if (enabled) {
      _playInterrupted = false;
      final wasDucked = _focusDuckFactor != 1.0;
      _focusDuckFactor = 1.0;
      if (_audioFocusHeld) {
        await _abandonAudioFocus();
      }
      if (changed || wasDucked) {
        await _applyOutputLevel();
      }
    } else if (_player.playing && !_audioFocusHeld) {
      await _requestAudioFocus();
    }
  }

  Future<bool> _requestAudioFocus() {
    if (_audioFocusHeld) return Future.value(true);
    final session = _audioFocusSession;
    if (session == null) return Future.value(true);
    return _audioFocusRequestInFlight ??= () async {
      try {
        final granted = await session.setActive(true);
        _log.captureOutput(
          '[AudioPlayerService] Audio focus request result: $granted',
        );
        if (granted) {
          _audioFocusHeld = true;
        } else {
          _log.captureOutput(
            '[AudioPlayerService] Audio focus request was denied.',
          );
        }
        return granted;
      } catch (e) {
        _log.captureOutput(
          '[AudioPlayerService] Failed to request audio focus: $e',
        );
        return false;
      } finally {
        _audioFocusRequestInFlight = null;
      }
    }();
  }

  Future<void> _abandonAudioFocus() async {
    if (!_audioFocusHeld) return;
    _audioFocusHeld = false;
    final session = _audioFocusSession;
    if (session == null) return;
    try {
      await session.setActive(false);
      _log.captureOutput(
        '[AudioPlayerService] Audio focus abandoned',
      );
    } catch (e) {
      _log.captureOutput(
        '[AudioPlayerService] Failed to abandon audio focus: $e',
      );
    }
  }

  void _handleAudioInterruption(AudioInterruptionEvent event) {
    if (!_isAndroidAudioTarget) return;
    _log.captureOutput(
      '[AudioPlayerService] Interruption begin=${event.begin} type=${event.type} '
      'mix=$_allowSimultaneousPlayback playing=${_player.playing} '
      'pauseGen=$_pauseGeneration interrupted=$_playInterrupted',
    );
    if (_allowSimultaneousPlayback) return;

    if (event.begin) {
      switch (event.type) {
        case AudioInterruptionType.duck:
          _playInterrupted = false;
          _focusDuckFactor = _duckVolumeFactor;
          unawaited(_applyOutputLevel());
          break;
        case AudioInterruptionType.pause:
          if (_player.playing) {
            _interruptedPauseGeneration = _pauseGeneration + 1;
            _playInterrupted = true;
            // pause() 会将 _focusDuckFactor 归 1 并恢复音量；焦点在暂停时保留，
            // 确保 transient 打断结束后仍能收到焦点恢复回调。
            unawaited(pause());
          } else {
            _focusDuckFactor = 1.0;
            unawaited(_applyOutputLevel());
          }
          break;
        case AudioInterruptionType.unknown:
          // AUDIOFOCUS_LOSS（永久丢失）：原生侧已放弃焦点，暂停且不自动续播。
          // 清掉本地持有标记，确保下次 play() 会重新申请焦点。
          _audioFocusHeld = false;
          _playInterrupted = false;
          if (_player.playing) {
            unawaited(pause());
          } else {
            _focusDuckFactor = 1.0;
            unawaited(_applyOutputLevel());
          }
          break;
      }
      return;
    }

    switch (event.type) {
      case AudioInterruptionType.duck:
        _focusDuckFactor = 1.0;
        _playInterrupted = false;
        unawaited(_applyOutputLevel());
        break;
      case AudioInterruptionType.pause:
        _focusDuckFactor = 1.0;
        final shouldResume =
            _playInterrupted &&
            _interruptedPauseGeneration == _pauseGeneration;
        _log.captureOutput(
          '[AudioPlayerService] Interruption end-pause shouldResume=$shouldResume '
          '(interrupted=$_playInterrupted, intGen=$_interruptedPauseGeneration, gen=$_pauseGeneration)',
        );
        _playInterrupted = false;
        if (shouldResume) {
          unawaited(_resumeAfterInterruption(_pauseGeneration));
        } else {
          unawaited(_applyOutputLevel());
        }
        break;
      case AudioInterruptionType.unknown:
        _focusDuckFactor = 1.0;
        _playInterrupted = false;
        unawaited(_applyOutputLevel());
        break;
    }
  }

  Future<void> _resumeAfterInterruption(int expectedPauseGeneration) async {
    await _applyOutputLevel();
    if (_allowSimultaneousPlayback ||
        _pauseGeneration != expectedPauseGeneration ||
        _player.playing) {
      _log.captureOutput(
        '[AudioPlayerService] Resume vetoed: mix=$_allowSimultaneousPlayback, '
        'gen=$_pauseGeneration expected=$expectedPauseGeneration playing=${_player.playing}',
      );
      return;
    }
    _log.captureOutput(
      '[AudioPlayerService] Resuming after interruption: calling play()',
    );
    await play();
  }

  void _handleBecomingNoisy() {
    if (!_isAndroidAudioTarget || !_player.playing) return;
    _log.captureOutput(
      '[AudioPlayerService] Audio becoming noisy, pausing playback.',
    );
    _playInterrupted = false;
    unawaited(pause());
  }

  void _setupPlayerListeners() {
    // 预加载下一首：当前剩余时长低于阈值时，后台提前缓存队列中下一首
    _player.positionStream.listen((position) {
      _maybePreloadNextTrack(position, _player.duration);
      _checkpointPlaybackSession(position);
    });

    // Listen to player state changes
    _player.playerStateStream.listen((state) {
      if (!_isSwitchingTrack &&
          state.playing &&
          state.processingState == ProcessingState.completed) {
        if (Platform.isMacOS) {
          // macOS: Use dedicated handler to prevent duplicate triggers
          if (!_completionHandled) {
            _completionHandled = true;
            unawaited(_handleTrackCompletion());
          }
        } else {
          // Other platforms: Use simple direct handling
          unawaited(_handleTrackCompletion());
        }
      }

      // Update audio service playback state
      _updatePlaybackState();
    });

    // macOS specific: Additional position-based completion detection
    if (Platform.isMacOS) {
      Duration lastPosition = Duration.zero;
      _player.positionStream.listen((position) {
        final duration = _player.duration;

        // Reset completion flag when track changes or seeks backward
        if (position < lastPosition - const Duration(seconds: 1)) {
          _completionHandled = false;
        }

        // Fallback: detect completion when position reaches duration
        if (!_isSwitchingTrack &&
            duration != null &&
            position >= duration - const Duration(milliseconds: 100) &&
            _player.playing &&
            !_completionHandled) {
          // Check if position is stuck at the end
          if (lastPosition != Duration.zero &&
              (position - lastPosition).inMilliseconds.abs() < 50 &&
              position >= duration - const Duration(milliseconds: 100)) {
            _completionHandled = true;
            unawaited(_handleTrackCompletion());
          }
        }

        lastPosition = position;
        _updatePlaybackState();
      });

      // Start periodic completion check timer as final fallback
      _startCompletionCheckTimer();
    } else {
      // Other platforms: Simple position stream for playback state updates
      _player.positionStream.listen((position) {
        _updatePlaybackState();
      });
    }
  }

  // Update audio service playback state for system controls
  void _updatePlaybackState() {
    if (_audioHandler == null) return;

    final playing = _player.playing;
    final processingState = _player.processingState;

    // Determine the effective processing state
    // If we are switching tracks, force buffering state to keep system controls active
    final effectiveProcessingState = _isSwitchingTrack
        ? AudioProcessingState.buffering
        : {
                ProcessingState.idle: AudioProcessingState.idle,
                ProcessingState.loading: AudioProcessingState.loading,
                ProcessingState.buffering: AudioProcessingState.buffering,
                ProcessingState.ready: AudioProcessingState.ready,
                ProcessingState.completed: AudioProcessingState.completed,
              }[processingState] ??
              AudioProcessingState.idle;

    (_audioHandler as _AudioPlayerHandler).playbackState.add(
      PlaybackState(
        controls: [
          MediaControl.skipToPrevious,
          if (playing) MediaControl.pause else MediaControl.play,
          MediaControl.skipToNext,
        ],
        systemActions: const {
          MediaAction.seek,
          MediaAction.seekForward,
          MediaAction.seekBackward,
        },
        androidCompactActionIndices: const [0, 1, 2],
        processingState: effectiveProcessingState,
        playing: playing,
        updatePosition: _player.position,
        bufferedPosition: _player.bufferedPosition,
        speed: _player.speed,
        queueIndex: _currentIndex >= 0 ? _currentIndex : null,
      ),
    );

    // Update Windows SMTC playback status
    if (Platform.isWindows && _smtc != null) {
      _smtc!.setPlaybackStatus(
        playing ? PlaybackStatus.Playing : PlaybackStatus.Paused,
      );
    }
  }

  // 历史卡需要先异步获取目录和解析地址，这期间还没有开始加载音源。
  bool Function() beginHistoryResume() {
    final history = ++_historyRequest;
    final load = _loadGeneration;
    final pause = _pauseGeneration;
    return () => history == _historyRequest &&
        load == _loadGeneration &&
        pause == _pauseGeneration;
  }

  // Queue management
  Future<bool> playQueue(
    List<AudioTrack> tracks, {
    int startIndex = 0,
    Duration? initialPosition,
  }) async {
    final pause = _pauseGeneration;
    final request = await _replaceQueue(tracks, startIndex: startIndex);
    if (request == null ||
        request != _loadGeneration ||
        pause != _pauseGeneration) {
      return false;
    }
    bool current() => request == _loadGeneration && pause == _pauseGeneration;
    if (initialPosition != null) {
      await seek(initialPosition);
      if (!current()) return false;
    }
    await play();
    return current();
  }

  Future<int?> _replaceQueue(
    List<AudioTrack> tracks, {
    int startIndex = 0,
  }) async {
    if (tracks.isEmpty) {
      await clearQueue();
      return null;
    }

    _sessionCompleted = false;
    _sessionOwnerKey = _currentSessionOwnerKey();
    final request = ++_loadGeneration;
    _readyTrack = null;
    _queue.clear();
    _queue.addAll(tracks);
    _currentIndex = startIndex.clamp(0, tracks.length - 1);
    _shuffleOrder.clear();
    _queueController.add(List.from(_queue));
    try {
      await _loadTrack(tracks[_currentIndex], request);
      return request;
    } catch (_) {
      if (request != _loadGeneration) return null;
      await clearQueue();
      rethrow;
    }
  }

  Future<void> clearQueue() async {
    final request = ++_loadGeneration;
    _readyTrack = null;
    _isSwitchingTrack = false;
    _trackLoadingController.add(false);
    _queue.clear();
    _shuffleOrder.clear();
    _currentIndex = 0;
    _queueController.add(const []);
    _currentTrackController.add(null);
    await stop();
    if (request != _loadGeneration) return;
    if (_audioHandler case final _AudioPlayerHandler handler) {
      handler.mediaItem.add(null);
    }
    await _clearPlaybackSession();
  }

  Future<void> _loadTrack(
    AudioTrack track,
    int request, {
    bool emitCurrentTrack = true,
  }) async {
    final localPath = LocalFileUrl.pathFromUrl(track.url);
    final sourceUri = Uri.tryParse(track.url);
    final sourceKind = localPath != null
        ? 'local'
        : (sourceUri?.scheme.isNotEmpty ?? false)
        ? sourceUri!.scheme
        : 'unknown';
    _log.captureOutput(
      '[Audio] _loadTrack: id="${track.id}", title="${track.title}", '
      'source=$sourceKind',
    );

    // 换曲目后清空预加载标记，让新的"下一首"可重新触发预取
    _prefetchedNextHash = null;
    _sessionCompleted = false;
    _lastSessionPositionMs = 0;

    _trackLoadingController.add(true);

    // Set switching flag and update state to buffering immediately
    _isSwitchingTrack = true;
    _updatePlaybackState();

    // Reset completion flag for new track (macOS specific)
    if (Platform.isMacOS) {
      _completionHandled = false;
    }

    try {
      // 清理上一首歌创建的临时文件
      await _cleanupTempPlaybackFile();
      if (request != _loadGeneration) return;
      await _hapticsService.stop();
      if (request != _loadGeneration) return;

      String? audioFilePath;
      String? fallbackStreamUrl;
      bool loaded = false;

      // 优先检查是否是本地文件（file:// 协议）
      if (localPath != null) {
        final localFile = File(localPath);
        _log.captureOutput('[Audio] 检查本地文件: $localPath');

        if (await localFile.exists()) {
          final fileStat = await localFile.stat();
          _log.captureOutput(
            '[Audio] 本地文件存在: size=${fileStat.size} bytes, modified=${fileStat.modified}',
          );
          final isCachedAudio =
              track.hash != null &&
              localPath.toLowerCase().endsWith('.audio') &&
              await CacheService.isAudioCachePath(localPath, track.hash!);
          if (request != _loadGeneration) return;
          if (isCachedAudio) {
            loaded = await _tryPlayCachedAudio(localPath, track, request);
            if (!loaded) {
              fallbackStreamUrl = _remoteAudioUrlForHash(track.hash!);
            }
          } else {
            final playbackPath =
                await _prepareLocalPlaybackPath(localPath, request) ??
                localPath;
            if (request != _loadGeneration) return;
            await _player.setFilePath(playbackPath);
            if (request != _loadGeneration) return;
            await _prepareHapticsForDownloadedFile(
              track,
              downloadPath: localPath,
              analysisPath: playbackPath,
            );
            _log.captureOutput('[Audio] 使用本地文件播放: ${track.title}');
            loaded = true;
          }
        } else {
          _log.captureOutput('[Audio] 本地文件不存在: $localPath');
        }
      }

      // 如果不是本地文件，且有 hash，尝试使用缓存
      if (request != _loadGeneration) return;
      if (!loaded && track.hash != null && track.hash!.isNotEmpty) {
        final streamUrl = fallbackStreamUrl ?? track.url;
        audioFilePath = await CacheService.settleAudioCacheDownload(
          track.hash!,
        );

        if (request != _loadGeneration) return;
        if (audioFilePath != null) {
          loaded = await _tryPlayCachedAudio(audioFilePath, track, request);
        }

        if (!loaded) {
          try {
            if (request != _loadGeneration) return;
            await CacheService.resetAudioCachePartial(track.hash!);
            if (request != _loadGeneration) return;
            final source = CachingStreamAudioSource(
              uri: Uri.parse(streamUrl),
              hash: track.hash!,
            );
            await _player.setAudioSource(source);
            if (request != _loadGeneration) return;
            unawaited(_hapticsService.prepareForTrack(track));
            _log.captureOutput('[Audio] 流式播放并写入缓存: ${track.title}');
            loaded = true;
          } catch (error) {
            _log.captureOutput('[Audio] 构建缓存流失败，回退到直接流式: $error');
          }
        }
      }

      if (!loaded) {
        final streamUrl = fallbackStreamUrl ?? track.url;
        if (request != _loadGeneration) return;
        await _player.setUrl(streamUrl);
        if (request != _loadGeneration) return;
        unawaited(_hapticsService.prepareForTrack(track));
        _log.captureOutput('[Audio] 流式播放: $streamUrl');
      }

      // Do not replace system Now Playing metadata until the source itself is
      // known to be usable. Metadata failure must not invalidate playable audio.
      try {
        if (request != _loadGeneration) return;
        await _updateMediaItem(
          track,
          privacyEnabled: _privacyEnabled,
          blurCover: _privacyBlurCover,
          maskTitle: _privacyMaskTitle,
          customTitle: _privacyCustomTitle,
        );
      } catch (error) {
        _log.captureOutput('[Audio] Failed to update media item: $error');
      }
    } catch (e) {
      _log.captureOutput('Error loading audio source: $e');
      rethrow;
    } finally {
      if (request == _loadGeneration) {
        _isSwitchingTrack = false;
        _trackLoadingController.add(false);
        _updatePlaybackState();
      }
    }

    // Publish and persist only after the source is ready. A failed URL or a
    // missing local file must never become the app's current resumable track.
    if (request != _loadGeneration) return;
    _readyTrack = track;
    if (emitCurrentTrack) {
      _currentTrackController.add(track);
    }
    await persistPlaybackSession();
  }

  // Update media item for system notification
  // privacySettings: 可选的防社死设置，如果提供则应用隐私保护
  Future<void> _updateMediaItem(
    AudioTrack track, {
    bool privacyEnabled = false,
    bool blurCover = true,
    bool maskTitle = true,
    String customTitle = '正在播放音频',
  }) async {
    if (_audioHandler == null) return;
    final request = _loadGeneration;

    // 应用防社死设置
    String displayTitle = track.title;
    String? displayArtworkUrl = track.artworkUrl;

    if (privacyEnabled) {
      // 替换标题
      if (maskTitle) {
        displayTitle = customTitle;
      }

      // 模糊封面
      if (blurCover && displayArtworkUrl != null) {
        try {
          // 生成模糊后的封面并保存到临时文件
          final blurredFilePath = await ImageBlurUtil.blurNetworkImageToFile(
            displayArtworkUrl,
          );
          if (blurredFilePath != null) {
            displayArtworkUrl = blurredFilePath;
          } else {
            // 模糊失败，隐藏封面
            displayArtworkUrl = null;
          }
        } catch (e) {
          _log.captureOutput('模糊封面失败: $e');
          displayArtworkUrl = null;
        }
      }
    }

    if (request != _loadGeneration) return;
    (_audioHandler as _AudioPlayerHandler).mediaItem.add(
      MediaItem(
        id: track.id,
        album: track.album ?? '',
        title: displayTitle,
        artist: track.artist ?? '',
        duration: track.duration,
        artUri: displayArtworkUrl != null ? Uri.parse(displayArtworkUrl) : null,
      ),
    );

    // Update Windows SMTC media info
    if (Platform.isWindows && _smtc != null) {
      _smtc!.updateMetadata(
        MusicMetadata(
          title: displayTitle,
          artist: track.artist ?? '',
          album: track.album ?? '',
          thumbnail: displayArtworkUrl,
        ),
      );
    }

    // Update playback state immediately after media item change
    _updatePlaybackState();
  }

  // Handle track completion logic
  Future<void> _handleTrackCompletion() async {
    if (!_player.playing || _sessionCompleted || _handlingTrackCompletion) {
      return;
    }
    _handlingTrackCompletion = true;
    try {
      final pauseGeneration = _pauseGeneration;
      final request = _loadGeneration;
      bool current() =>
          request == _loadGeneration && pauseGeneration == _pauseGeneration;
      _trackEndController.add(null);
      if (!current()) return;
      final nextIndex = _adjacentIndex(1);
      if (_repeatMode == PlaybackRepeatMode.one) {
        // Single track repeat - replay current track
        // macOS: Reset completion flag before replaying to allow next completion detection
        if (Platform.isMacOS) {
          _completionHandled = false;
        }
        await seek(Duration.zero);
        if (!current()) return;
        unawaited(play());
      } else if (nextIndex != null) {
        await _switchToIndexAndPlay(nextIndex, automatic: true);
      } else {
        // A naturally completed non-looping queue must not reappear next launch.
        _sessionCompleted = true;
        await pause();
        if (request == _loadGeneration) await _clearPlaybackSession();
      }
    } catch (e) {
      _log.captureOutput('[Audio] Failed to advance playback queue: $e');
    } finally {
      _handlingTrackCompletion = false;
    }
  }

  // 预加载下一首：当当前曲目接近播放结束（剩余 < _preloadThreshold），
  // 在后台提前把下一首流式音频拉到缓存，切歌时即可命中本地缓存，避免卡顿空档。
  // 单曲循环、本地文件、已缓存曲目均自动跳过，不影响正常播放逻辑。
  void _maybePreloadNextTrack(Duration position, Duration? duration) {
    final threshold = _preloadThreshold;
    if (threshold == null || threshold <= Duration.zero) return;
    if (_repeatMode == PlaybackRepeatMode.one) return;
    if (duration == null || duration <= Duration.zero) return;

    final remaining = duration - position;
    if (remaining > threshold) return;

    final nextIndex = _adjacentIndex(1);
    if (nextIndex == null || nextIndex == _currentIndex) return;
    final nextTrack = _queue[nextIndex];

    final hash = nextTrack.hash;
    final url = nextTrack.url;
    if (hash == null || hash.isEmpty) return;

    // 本地文件 / 已预取过 / 已缓存：无需再次预取
    if (_prefetchedNextHash == hash) return;

    final localPath = LocalFileUrl.pathFromUrl(url);
    if (localPath != null) return; // 本地文件，秒加载，无需预取

    _prefetchedNextHash = hash;
    unawaited(_preloadNextTrackToCache(nextTrack));
  }

  Future<void> _preloadNextTrackToCache(AudioTrack track) async {
    final hash = track.hash;
    if (hash == null || hash.isEmpty) return;
    final url = track.url;

    var succeeded = false;
    try {
      // 若已命中缓存（含已下载文件），直接跳过
      final cached = await CacheService.getCachedAudioFile(hash);
      if (cached != null) {
        _log.captureOutput('[Audio] 下一首已缓存，无需预加载: ${track.title}');
        succeeded = true;
        return;
      }

      // 复用 CacheService 的下载 + finalize 流程，把整首流式音频写到本地缓存
      final dio = Dio();
      dio.options.headers.addAll(StorageService.serverCookieHeaders);
      dio.options.connectTimeout = const Duration(seconds: 15);
      dio.options.receiveTimeout = const Duration(seconds: 60);

      _log.captureOutput('[Audio] 开始预加载下一首: ${track.title}');
      final cachedPath = await CacheService.cacheAudioFile(
        hash: hash,
        url: url,
        dio: dio,
      );
      if (cachedPath == null) {
        _log.captureOutput('[Audio] 预加载下一首未完成: ${track.title}');
        return;
      }
      succeeded = true;
      _log.captureOutput('[Audio] 预加载下一首完成: ${track.title}');
    } catch (e) {
      _log.captureOutput('[Audio] 预加载下一首失败: ${track.title} - $e');
    } finally {
      if (!succeeded && _prefetchedNextHash == hash) {
        _prefetchedNextHash = null;
      }
    }
  }

  // macOS specific: Start periodic timer to check for track completion
  // This is needed because StreamAudioSource on macOS doesn't properly fire completion events
  void _startCompletionCheckTimer() {
    if (!Platform.isMacOS) return;

    _completionCheckTimer?.cancel();
    _completionCheckTimer = Timer.periodic(const Duration(milliseconds: 500), (
      timer,
    ) {
      final position = _player.position;
      final duration = _player.duration;
      final processingState = _player.processingState;
      final playing = _player.playing;

      if (playing && !_isSwitchingTrack && !_completionHandled) {
        // Check if track is completed
        if (processingState == ProcessingState.completed) {
          _completionHandled = true;
          unawaited(_handleTrackCompletion());
        } else if (duration != null &&
            duration > Duration.zero &&
            position >= duration - const Duration(milliseconds: 50)) {
          _completionHandled = true;
          unawaited(_handleTrackCompletion());
        }
      }
    });
  }

  // Playback controls
  Future<void> play() async {
    _historyRequest++;
    final request = _loadGeneration;
    final pause = _pauseGeneration;
    // 位置兜底也会在 ready 状态触发曲终。换曲和主动定位都会重置标记。
    if (Platform.isMacOS && _completionHandled && !_player.playing) {
      await seek(Duration.zero);
      if (request != _loadGeneration || pause != _pauseGeneration) return;
    }
    _sessionCompleted = false;

    // macOS specific: Ensure completion check timer is running
    if (Platform.isMacOS &&
        (_completionCheckTimer == null || !_completionCheckTimer!.isActive)) {
      _startCompletionCheckTimer();
    }

    if (_isAndroidAudioTarget) {
      // 兜底确保冷启动时通知栏/媒体按钮触发的首次 play 已读取最新开关值。
      await _ensureSimultaneousPlaybackPreferenceLoaded();
      if (request != _loadGeneration || pause != _pauseGeneration) return;
      if (!_allowSimultaneousPlayback) {
        final focusGranted = await _requestAudioFocus();
        if (request != _loadGeneration || pause != _pauseGeneration) return;
        // 非混播模式下未拿到焦点（如通话独占）不起播，避免意外外放叠音。
        if (!focusGranted) return;
      }
    }
    _playInterrupted = false;

    final playback = _player.play();
    _updatePlaybackState();
    if (_hapticsEnabled) {
      _hapticsService.start();
    }
    await persistPlaybackPosition();

    // 短曲可能在加载封面期间播完，切换中忽略的完成事件不会由 play 再次发出。
    // 等本轮切歌返回，再核对当前音源、暂停及实际播放状态，避免重复前进。
    if (_player.processingState == ProcessingState.completed) {
      Future.delayed(const Duration(milliseconds: 100), () {
        if (request == _loadGeneration &&
            pause == _pauseGeneration &&
            _player.playing &&
            _player.processingState == ProcessingState.completed &&
            (!Platform.isMacOS || !_completionHandled)) {
          if (Platform.isMacOS) _completionHandled = true;
          unawaited(_handleTrackCompletion());
        }
      });
    }
    // just_audio completes this Future when playback is paused, stopped, or
    // reaches the end. Keep observing errors without blocking callers for the
    // lifetime of the track.
    unawaited(
      playback.catchError((Object error, StackTrace stackTrace) {
        _log.captureOutput('[Audio] Playback failed: $error');
      }),
    );
  }

  Future<void> pause() async {
    _pauseGeneration++;
    final wasDucked = _focusDuckFactor != 1.0;
    _focusDuckFactor = 1.0;
    await _player.pause();
    if (wasDucked) await _applyOutputLevel();
    _updatePlaybackState();
    await _hapticsService.pause();
    await persistPlaybackPosition();
  }

  Future<void> stop() async {
    _pauseGeneration++;
    _playInterrupted = false;
    final wasDucked = _focusDuckFactor != 1.0;
    _focusDuckFactor = 1.0;
    await _player.stop();
    if (wasDucked) await _applyOutputLevel();
    _updatePlaybackState();
    await _hapticsService.stop();
    await persistPlaybackPosition();
    if (_isAndroidAudioTarget) {
      await _abandonAudioFocus();
    }
  }

  Future<void> seek(Duration position) async {
    // macOS specific: Reset completion flag when seeking to allow new completion detection
    if (Platform.isMacOS) {
      _completionHandled = false;
    }
    final request = _loadGeneration;
    await _player.seek(position);
    if (request != _loadGeneration) return;
    _hapticsService.seek(position);
    _updatePlaybackState();
    await persistPlaybackPosition();
  }

  Future<void> seekForward(Duration duration) async {
    final currentPosition = _player.position;
    final totalDuration = _player.duration;
    if (totalDuration != null) {
      final newPosition = currentPosition + duration;
      await seek(newPosition > totalDuration ? totalDuration : newPosition);
    }
  }

  Future<void> seekBackward(Duration duration) async {
    final currentPosition = _player.position;
    final newPosition = currentPosition - duration;
    await seek(newPosition < Duration.zero ? Duration.zero : newPosition);
  }

  Future<void> skipToNext() async {
    final nextIndex = _adjacentIndex(1);
    if (nextIndex != null) {
      await _switchToIndexAndPlay(nextIndex);
    } else {
      // No next track available
      throw Exception('没有下一首可播放');
    }
  }

  Future<void> skipToPrevious() async {
    final previousIndex = _adjacentIndex(-1);
    if (previousIndex != null) {
      await _switchToIndexAndPlay(previousIndex);
    } else {
      // No previous track available
      throw Exception('没有上一首可播放');
    }
  }

  Future<bool> skipToIndex(int index) async {
    if (index < 0 || index >= _queue.length) return false;
    return _switchToIndexAndPlay(index);
  }

  Future<bool> _switchToIndexAndPlay(
    int index, {
    bool automatic = false,
  }) async {
    final request = ++_loadGeneration;
    final pauseGeneration = _pauseGeneration;
    final previous = _readyTrack ??= _queue[_currentIndex];
    _currentIndex = index;
    try {
      await _loadTrack(_queue[index], request);
      if (request != _loadGeneration || pauseGeneration != _pauseGeneration) {
        return false;
      }
      await play();
      return request == _loadGeneration && pauseGeneration == _pauseGeneration;
    } catch (_) {
      if (request == _loadGeneration) {
        final previousIndex = _queue.indexOf(previous);
        if (previousIndex >= 0) _currentIndex = previousIndex;
        if (automatic && _player.playing) await pause();
      }
      rethrow;
    }
  }

  Future<void> removeTrackAt(int index) async {
    if (index < 0 || index >= _queue.length) return;

    final wasCurrent = index == _currentIndex;
    final currentTrackId = (_queue.isNotEmpty && _currentIndex < _queue.length)
        ? _queue[_currentIndex].id
        : null;

    _queue.removeAt(index);
    _shuffleOrder.clear();
    _queueController.add(List.from(_queue));

    if (_queue.isEmpty) {
      await clearQueue();
      return;
    }

    if (wasCurrent) {
      if (_currentIndex >= _queue.length) {
        _currentIndex = _queue.length - 1;
      }
      _readyTrack = null;
      await _switchToIndexAndPlay(_currentIndex);
      return;
    }

    if (currentTrackId != null) {
      final updatedIndex = _queue.indexWhere(
        (track) => track.id == currentTrackId,
      );
      if (updatedIndex != -1) {
        _currentIndex = updatedIndex;
      }
    }
    await persistPlaybackSession();
  }

  Future<void> moveTrack(int oldIndex, int newIndex) async {
    if (oldIndex < 0 || oldIndex >= _queue.length) return;

    if (newIndex < 0) {
      newIndex = 0;
    } else if (newIndex > _queue.length) {
      newIndex = _queue.length;
    }

    if (newIndex > oldIndex) {
      newIndex -= 1;
    }

    if (oldIndex == newIndex) return;

    final currentTrackId = (_queue.isNotEmpty && _currentIndex < _queue.length)
        ? _queue[_currentIndex].id
        : null;

    final track = _queue.removeAt(oldIndex);
    _queue.insert(newIndex, track);
    _shuffleOrder.clear();

    if (currentTrackId != null) {
      final updatedIndex = _queue.indexWhere(
        (element) => element.id == currentTrackId,
      );
      if (updatedIndex != -1) {
        _currentIndex = updatedIndex;
      }
    }

    _queueController.add(List.from(_queue));
    await persistPlaybackSession();
  }

  Future<Map<String, int>> appendTracks(List<AudioTrack> tracks) async {
    final indexMap = <String, int>{};
    if (tracks.isEmpty) return indexMap;

    if (_queue.isEmpty) {
      final request = await _replaceQueue(tracks);
      if (request != _loadGeneration) return indexMap;
      for (var i = 0; i < _queue.length; i++) {
        indexMap[_queue[i].id] = i;
      }
      return indexMap;
    }

    final existingIndex = <String, int>{};
    for (var i = 0; i < _queue.length; i++) {
      existingIndex[_queue[i].id] = i;
    }

    bool appended = false;
    for (final track in tracks) {
      final existing = existingIndex[track.id];
      if (existing != null) {
        indexMap[track.id] = existing;
        continue;
      }

      _queue.add(track);
      final newIndex = _queue.length - 1;
      existingIndex[track.id] = newIndex;
      indexMap[track.id] = newIndex;
      appended = true;
    }

    if (appended) {
      _shuffleOrder.clear();
      _queueController.add(List.from(_queue));
      await persistPlaybackSession();
    }

    // Ensure we still report indexes for tracks that already existed
    for (final track in tracks) {
      indexMap[track.id] ??=
          existingIndex[track.id] ??
          _queue.indexWhere((element) => element.id == track.id);
    }

    return indexMap;
  }

  void _checkpointPlaybackSession(Duration position) {
    if (_queue.isEmpty ||
        _isRestoringSession ||
        _isSwitchingTrack ||
        _sessionCompleted) {
      return;
    }

    final positionMs = position.inMilliseconds;
    if ((positionMs - _lastSessionPositionMs).abs() <
        _sessionCheckpointInterval.inMilliseconds) {
      return;
    }
    _lastSessionPositionMs = positionMs;
    unawaited(persistPlaybackPosition());
  }

  Future<void> persistPlaybackSession() {
    if (_queue.isEmpty ||
        _isRestoringSession ||
        _isSwitchingTrack ||
        _sessionCompleted) {
      return _sessionWrite;
    }

    final snapshot = PlaybackSessionSnapshot(
      queue: List<AudioTrack>.from(_queue),
      currentIndex: _currentIndex,
      position: _player.position,
      ownerKey: _sessionOwnerKey ??= _currentSessionOwnerKey() ?? '',
    );
    if (snapshot.ownerKey.isEmpty) return _sessionWrite;
    _lastSessionPositionMs = snapshot.position.inMilliseconds;
    return _enqueueSessionWrite(() => _playbackSessionStore.save(snapshot));
  }

  Future<void> persistPlaybackPosition() {
    if (_queue.isEmpty || _isRestoringSession || _sessionCompleted) {
      return _sessionWrite;
    }
    final position = _player.position;
    _lastSessionPositionMs = position.inMilliseconds;
    return _enqueueSessionWrite(
      () => _playbackSessionStore.savePosition(position),
    );
  }

  Future<void> _clearPlaybackSession() {
    return _enqueueSessionWrite(_playbackSessionStore.clear);
  }

  Future<void> _enqueueSessionWrite(Future<void> Function() operation) {
    _sessionWrite = _sessionWrite.then((_) => operation()).catchError((error) {
      _log.captureOutput('[AudioSession] Failed to persist session: $error');
    });
    return _sessionWrite;
  }

  Future<void> restorePlaybackSession() async {
    final request = _loadGeneration;
    final snapshot = await _playbackSessionStore.load();
    if (request != _loadGeneration) return;
    if (snapshot == null) return;
    final currentOwnerKey = _currentSessionOwnerKey();
    if (currentOwnerKey == null || snapshot.ownerKey != currentOwnerKey) {
      await _clearPlaybackSession();
      return;
    }

    _isRestoringSession = true;
    _sessionCompleted = false;
    _sessionOwnerKey = currentOwnerKey;
    try {
      _queue
        ..clear()
        ..addAll(snapshot.queue.map(_refreshStoredTrackCredentials));
      _currentIndex = snapshot.currentIndex;
      _queueController.add(List<AudioTrack>.from(_queue));
      _log.captureOutput(
        '[AudioSession] Loading restored source at index=$_currentIndex',
      );
      await _loadTrack(_queue[_currentIndex], request, emitCurrentTrack: false);
      if (request != _loadGeneration) return;

      var restoredPosition = snapshot.position;
      final trackDuration = _player.duration;
      if (trackDuration != null &&
          trackDuration > Duration.zero &&
          restoredPosition >= trackDuration) {
        restoredPosition = trackDuration - const Duration(milliseconds: 1);
      }
      await _player.seek(restoredPosition);
      if (request != _loadGeneration) return;
      _lastSessionPositionMs = restoredPosition.inMilliseconds;
      _updatePlaybackState();
      _currentTrackController.add(_queue[_currentIndex]);
      _log.captureOutput(
        '[AudioSession] Restored ${_queue.length} tracks at '
        'index=$_currentIndex position=${restoredPosition.inMilliseconds}ms',
      );
    } catch (error) {
      if (request != _loadGeneration) return;
      _log.captureOutput('[AudioSession] Failed to restore session: $error');
      await clearQueue();
    } finally {
      _isRestoringSession = false;
    }
  }

  String? _currentSessionOwnerKey() {
    final host = StorageService.getString(
      'server_host',
    )?.trim().replaceFirst(RegExp(r'/+$'), '').toLowerCase();
    final userName = StorageService.getMap(
      'current_user',
    )?['name']?.toString().trim();
    if (host == null || host.isEmpty || userName == null || userName.isEmpty) {
      return null;
    }
    return '$host\n$userName';
  }

  AudioTrack _refreshStoredTrackCredentials(AudioTrack track) {
    return track.copyWith(
      url: _refreshStoredUrlToken(track.url) ?? track.url,
      artworkUrl: _refreshStoredUrlToken(track.artworkUrl),
      lyricUrl: _refreshStoredUrlToken(track.lyricUrl),
    );
  }

  String? _refreshStoredUrlToken(String? value) {
    if (value == null || value.isEmpty) return value;
    final token = StorageService.getString('auth_token');
    if (token == null || token.isEmpty) return value;

    final uri = Uri.tryParse(value);
    if (uri == null ||
        (uri.scheme != 'http' && uri.scheme != 'https') ||
        !uri.queryParameters.containsKey('token')) {
      return value;
    }
    return uri
        .replace(queryParameters: {...uri.queryParameters, 'token': token})
        .toString();
  }

  // Getters and Streams
  Stream<PlayerState> get playerStateStream => _player.playerStateStream;
  Stream<Duration> get positionStream => _player.positionStream;
  Stream<Duration?> get durationStream => _player.durationStream;
  Stream<List<AudioTrack>> get queueStream => _queueController.stream;
  Stream<AudioTrack?> get currentTrackStream => _currentTrackController.stream;
  Stream<bool> get trackLoadingStream => _trackLoadingController.stream;

  Duration get position => _player.position;
  Duration? get duration => _player.duration;
  bool get playing => _player.playing;
  PlayerState get playerState => _player.playerState;

  AudioTrack? get currentTrack =>
      _queue.isNotEmpty && _currentIndex < _queue.length
      ? _queue[_currentIndex]
      : null;

  List<AudioTrack> get queue => List.unmodifiable(_queue);
  int get currentIndex => _currentIndex;

  bool get hasNext => _adjacentIndex(1) != null;
  bool get hasPrevious => _adjacentIndex(-1) != null;

  int? _adjacentIndex(int offset) {
    if (_queue.isEmpty) return null;

    if (_repeatMode == PlaybackRepeatMode.shuffle) {
      if (_shuffleOrder.isEmpty) {
        _shuffleOrder.addAll(List.generate(_queue.length, (index) => index));
        _shuffleOrder.shuffle(_shuffleRandom);
      }
      final position = _shuffleOrder.indexOf(_currentIndex);
      return _shuffleOrder[(position + offset) % _shuffleOrder.length];
    }

    final index = _currentIndex + offset;
    // Single-track repeat only affects automatic completion, not manual skips.
    if (_repeatMode != PlaybackRepeatMode.off) return index % _queue.length;
    return index >= 0 && index < _queue.length ? index : null;
  }

  // just_audio loads one source at a time. Queue repeat and shuffle are
  // handled here so manual skips, completion, and preloading use one order.
  Future<void> setRepeatMode(PlaybackRepeatMode mode) async {
    await _player.setLoopMode(LoopMode.off);
    if (_repeatMode != mode) _shuffleOrder.clear();
    _repeatMode = mode;
  }

  Future<void> setVolume(double volume) async {
    _userVolume = volume.clamp(0.0, 1.0).toDouble();
    await _applyOutputLevel();
  }

  Future<void> updateAudioGain(double decibels) async {
    _audioGainDecibels = AudioGainSettings.normalize(decibels);
    await _applyOutputLevel();
  }

  Future<void> _applyOutputLevel() async {
    final gainDecibels = _audioPassthroughEnabled
        ? AudioGainSettings.defaultDecibels
        : _audioGainDecibels;

    if (Platform.isAndroid) {
      final enhancer = _androidLoudnessEnhancer;
      if (enhancer != null) {
        await enhancer.setTargetGain(math.max(gainDecibels, 0));
        await enhancer.setEnabled(gainDecibels > 0);
      }
      final effectiveVolume =
          (gainDecibels < 0
              ? _userVolume * AudioGainSettings.linearMultiplier(gainDecibels)
              : _userVolume) *
          _focusDuckFactor;
      await _player.setVolume(effectiveVolume);
      return;
    }

    if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) {
      final effectiveVolume =
          _userVolume *
          AudioGainSettings.linearMultiplier(gainDecibels) *
          _focusDuckFactor;
      await _player.setVolume(effectiveVolume);
      return;
    }

    // AVPlayer cannot boost above its native 1.0 ceiling, but attenuation is
    // reliable. Ignore positive values instead of pretending they work.
    final effectiveVolume =
        _userVolume *
        AudioGainSettings.linearMultiplier(math.min(gainDecibels, 0)) *
        _focusDuckFactor;
    await _player.setVolume(effectiveVolume);
  }

  Future<void> setSpeed(double speed) async {
    await _player.setSpeed(speed.clamp(0.5, 2.0));
  }

  // Privacy mode settings
  /// 更新防社死设置
  Future<void> updatePrivacySettings({
    required bool enabled,
    required bool blurCover,
    required bool maskTitle,
    required String customTitle,
  }) async {
    _privacyEnabled = enabled;
    _privacyBlurCover = blurCover;
    _privacyMaskTitle = maskTitle;
    _privacyCustomTitle = customTitle;

    // 如果当前有正在播放的音轨，立即更新媒体信息
    if (currentTrack != null) {
      await _updateMediaItem(
        currentTrack!,
        privacyEnabled: _privacyEnabled,
        blurCover: _privacyBlurCover,
        maskTitle: _privacyMaskTitle,
        customTitle: _privacyCustomTitle,
      );
    }
  }

  Future<void> updateHapticsSettings({
    required bool enabled,
    required double intensity,
  }) async {
    _hapticsEnabled = enabled;
    _hapticsIntensity = intensity.clamp(0.2, 1.0);
    await _hapticsService.updateSettings(
      enabled: _hapticsEnabled,
      intensity: _hapticsIntensity,
    );
  }

  /// 更新下一首预加载阈值，null 表示关闭预加载。
  void updatePreloadThreshold(Duration? threshold) {
    if (threshold != null && threshold < Duration.zero) {
      threshold = Duration.zero;
    }
    _preloadThreshold = threshold;
    if (threshold == null) {
      _log.captureOutput('[Audio] 预加载下一首已关闭');
    } else {
      _log.captureOutput('[Audio] 预加载阈值已更新: ${threshold.inSeconds} 秒');
    }
  }

  // Cleanup
  Future<void> dispose() async {
    ++_loadGeneration;
    await _interruptionSubscription?.cancel();
    _interruptionSubscription = null;
    await _noisySubscription?.cancel();
    _noisySubscription = null;
    if (_noisyChannelHandlerAttached) {
      _noisyChannelHandlerAttached = false;
      _noisyChannel.setMethodCallHandler(null);
      try {
        await _noisyChannel.invokeMethod<void>('stopListening');
      } catch (_) {
        // Platform cleanup is best-effort during teardown.
      }
    }
    if (_isAndroidAudioTarget) {
      await _abandonAudioFocus();
    }
    await persistPlaybackPosition();
    _completionCheckTimer?.cancel();
    await _hapticsService.stop();
    await _cleanupTempPlaybackFile();
    await _queueController.close();
    await _currentTrackController.close();
    await _trackEndController.close();
    await _player.dispose();
  }

  Future<void> _prepareHapticsForDownloadedFile(
    AudioTrack track, {
    required String downloadPath,
    String? analysisPath,
  }) async {
    if (!await _isInDownloadDirectory(downloadPath)) {
      _log.captureOutput('[Audio] 跳过触感分析，非下载目录文件: ${track.title}');
      await _hapticsService.skipForTrack(track);
      return;
    }

    final resolvedAnalysisPath = analysisPath ?? downloadPath;
    if (!p.equals(
      p.normalize(resolvedAnalysisPath),
      p.normalize(downloadPath),
    )) {
      _log.captureOutput('[Audio] 使用播放副本进行触感分析: $resolvedAnalysisPath');
    }

    await _hapticsService.prepareForTrack(
      track.copyWith(sourcePath: resolvedAnalysisPath),
    );
  }

  Future<bool> _isInDownloadDirectory(String filePath) async {
    try {
      final downloadDir = await DownloadPathService.getDownloadDirectory();
      final root = p.normalize(downloadDir.path);
      final path = p.normalize(filePath);

      if (p.equals(path, root)) return true;
      return p.isWithin(root, path);
    } catch (e) {
      _log.captureOutput('[Audio] 检查下载目录失败: $e');
      return false;
    }
  }

  Future<void> _cleanupTempPlaybackFile() async {
    if (_tempPlaybackFilePath == null) return;
    try {
      final tempFile = File(_tempPlaybackFilePath!);
      _tempPlaybackFilePath = null;
      if (await tempFile.exists()) {
        await tempFile.delete();
        _log.captureOutput('[Audio] 已删除临时音频文件: ${tempFile.path}');
      }
    } catch (e) {
      _log.captureOutput('[Audio] 删除临时音频文件失败: $e');
    }
  }

  Future<String?> _prepareLocalPlaybackPath(
    String originalPath,
    int request,
  ) async {
    final lowerPath = originalPath.toLowerCase();
    final shouldInspect =
        lowerPath.endsWith('.wav') ||
        lowerPath.endsWith('.flac') ||
        lowerPath.endsWith('.m4a') ||
        lowerPath.endsWith('.aac') ||
        lowerPath.endsWith('.ogg') ||
        lowerPath.endsWith('.opus') ||
        lowerPath.endsWith('.mp3');

    if (!shouldInspect) {
      return null;
    }

    final file = File(originalPath);
    final directory = file.parent;
    final baseName = p.basenameWithoutExtension(originalPath);
    final ext = p.extension(originalPath);

    // 检查文件名是否包含非 ASCII 字符（可能导致 MPV 崩溃）
    final hasNonAscii = baseName.codeUnits.any((c) => c > 127);

    // 检查是否有同名字幕文件
    bool hasLyricFile = false;
    for (final lyricExt in _lyricExtensions) {
      final lyricPath = p.join(directory.path, '$baseName$lyricExt');
      final lyricFile = File(lyricPath);
      if (await lyricFile.exists()) {
        hasLyricFile = true;
        _log.captureOutput('[Audio] 检测到同名字幕文件: $lyricPath');
        break;
      }
    }

    // 如果有非 ASCII 字符或同名字幕文件，复制到临时目录使用纯 ASCII 文件名
    if (hasNonAscii || hasLyricFile) {
      final reason = hasNonAscii ? '文件名含非ASCII字符' : '存在同名字幕文件';
      _log.captureOutput('[Audio] $reason，需要使用临时文件');

      final tempDir = await _getTempAudioDirectory();
      // 使用纯 ASCII 文件名：时间戳 + 简单哈希
      final hash = originalPath.hashCode.abs().toRadixString(16);
      final timestamp = DateTime.now().millisecondsSinceEpoch;
      final newName = 'audio_${timestamp}_${request}_$hash$ext';
      final tempPath = p.join(tempDir.path, newName);

      try {
        await file.copy(tempPath);
        if (request != _loadGeneration) {
          await File(tempPath).delete();
          return null;
        }
        _tempPlaybackFilePath = tempPath;
        _log.captureOutput('[Audio] 已复制音频到临时路径: $tempPath');
        return tempPath;
      } catch (e) {
        _log.captureOutput('[Audio] 复制文件失败: $e');
        return null;
      }
    }

    return null;
  }

  /// AVFoundation may reject the historical hash-based `.audio` cache because
  /// it has no media extension. Keep that cache format for compatibility, but
  /// give Darwin a temporary copy with the track's real extension.
  Future<String?> _prepareCachedPlaybackPath(
    String originalPath,
    AudioTrack track,
    int request,
  ) async {
    if (!(Platform.isIOS || Platform.isMacOS) ||
        !originalPath.toLowerCase().endsWith('.audio')) {
      return null;
    }

    final file = File(originalPath);
    if (!await file.exists()) return null;

    final extension = _audioExtensionForTrack(track);
    final tempDir = await _getTempAudioDirectory();
    final hash = originalPath.hashCode.abs().toRadixString(16);
    final timestamp = DateTime.now().millisecondsSinceEpoch;
    final tempPath = p.join(
      tempDir.path,
      'cached_audio_${timestamp}_${request}_$hash$extension',
    );

    try {
      await file.copy(tempPath);
      if (request != _loadGeneration) {
        await File(tempPath).delete();
        return null;
      }
      _tempPlaybackFilePath = tempPath;
      _log.captureOutput('[Audio] 使用带扩展名的缓存播放副本: $tempPath');
      return tempPath;
    } catch (error) {
      _log.captureOutput('[Audio] 创建缓存播放副本失败: $error');
      return null;
    }
  }

  Future<bool> _tryPlayCachedAudio(
    String cachePath,
    AudioTrack track,
    int request,
  ) async {
    try {
      final playbackPath = await _prepareCachedPlaybackPath(
        cachePath,
        track,
        request,
      );
      if (request != _loadGeneration) return false;
      await _player.setFilePath(playbackPath ?? cachePath);
      if (request != _loadGeneration) return false;
      await _prepareHapticsForDownloadedFile(
        track,
        downloadPath: cachePath,
        analysisPath: playbackPath,
      );
      _log.captureOutput('[Audio] 使用缓存文件播放: ${track.title}');
      return true;
    } catch (error) {
      if (request != _loadGeneration) return false;
      _log.captureOutput('[Audio] 缓存文件无法播放，清除后回退到远程流: $error');
      try {
        final hash = track.hash;
        if (hash != null && hash.isNotEmpty) {
          await CacheService.invalidateAudioCache(hash);
        }
      } catch (invalidateError) {
        _log.captureOutput('[Audio] 清除失效音频缓存失败: $invalidateError');
      }
      if (request == _loadGeneration) await _cleanupTempPlaybackFile();
      return false;
    }
  }

  String _audioExtensionForTrack(AudioTrack track) {
    final candidates = <String>[track.title];
    final uri = Uri.tryParse(track.url);
    if (uri != null && uri.path.isNotEmpty) {
      candidates.add(uri.path);
    }

    for (final candidate in candidates) {
      final extension = p.extension(candidate).toLowerCase();
      if (_audioExtensions.contains(extension)) return extension;
    }
    return '.mp3';
  }

  String? _remoteAudioUrlForHash(String hash) {
    final host = StorageService.getString(
      'server_host',
    )?.trim().replaceFirst(RegExp(r'/+$'), '');
    if (host == null || host.isEmpty) return null;

    final normalizedHost =
        host.startsWith('http://') || host.startsWith('https://')
        ? host
        : 'https://$host';
    final token = StorageService.getString('auth_token');
    final uri = Uri.parse('$normalizedHost/api/media/stream/$hash');
    return token == null || token.isEmpty
        ? uri.toString()
        : uri.replace(queryParameters: {'token': token}).toString();
  }

  Future<Directory> _getTempAudioDirectory() async {
    if (_tempAudioDirectory != null) return _tempAudioDirectory!;
    final dir = Directory(
      p.join(Directory.systemTemp.path, 'kikoflu_audio_temp'),
    );
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    _tempAudioDirectory = dir;
    return dir;
  }
}

// Custom AudioHandler for system integration
class _AudioPlayerHandler extends BaseAudioHandler with SeekHandler {
  final AudioPlayerService _service;

  _AudioPlayerHandler(this._service);

  @override
  Future<void> play() => _service.play();

  @override
  Future<void> pause() async {
    await _service.pause();
    // 系统通知栏/锁屏暂停时也要立即落盘历史
    PlaybackHistoryService.instance.onPaused();
  }

  @override
  Future<void> stop() async {
    await _service.stop();
    // 系统通知栏停止时立即落盘历史
    PlaybackHistoryService.instance.onStopped();
  }

  @override
  Future<void> onTaskRemoved() async {
    // 仅移除最近任务时关闭窗口，普通切后台或 Activity 重建继续显示。
    if (Platform.isAndroid) await FloatingLyricService.instance.hide();
    await stop();
  }

  @override
  Future<void> seek(Duration position) async {
    await _service.seek(position);
    // 系统通知栏/锁屏 seek 时立即落盘历史
    PlaybackHistoryService.instance.onSeekCommitted(position);
  }

  @override
  Future<void> skipToNext() => _service.skipToNext();

  @override
  Future<void> skipToPrevious() => _service.skipToPrevious();
}
