import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/audio_track.dart';
import '../models/work.dart';
import '../models/jasmr_work.dart';
import '../providers/audio_provider.dart';
import '../providers/auth_provider.dart';
import '../providers/jasmr_providers.dart';
import '../providers/lyric_provider.dart';
import '../utils/chapter_time.dart';
import '../utils/local_file_url.dart';
import '../utils/system_ui_style.dart';
import '../widgets/player/player_cover_widget.dart';
import '../widgets/player/player_controls_widget.dart';
import '../widgets/player/lyric_display_widget.dart';
import '../widgets/player/playlist_dialog.dart';
import '../widgets/jasmr_bookmark_manager.dart';
import '../widgets/work_bookmark_manager.dart';
import '../widgets/confirmation_dialog.dart';
import 'jasmr_work_detail_screen.dart';
import 'work_detail_screen.dart';
import '../../l10n/app_localizations.dart';

/// 音频播放器主屏幕
class AudioPlayerScreen extends ConsumerStatefulWidget {
  const AudioPlayerScreen({super.key});

  @override
  ConsumerState<AudioPlayerScreen> createState() => _AudioPlayerScreenState();
}

class _AudioPlayerScreenState extends ConsumerState<AudioPlayerScreen> {
  static const _lyricTranslationConfirmKey = 'lyric_translation_confirmed_once';

  bool _isSeekingManually = false;
  double _seekValue = 0.0;
  bool _showLyricHint = false;
  String? _currentProgress;
  int? _currentRating;
  int? _currentWorkId;
  String? _currentJasmrWorkId;
  Timer? _jasmrProgressTimer;
  Duration? _seekingPosition;
  bool _showLyricView = false;

  // 全屏锁定状态
  bool _isLyricLocked = false;
  bool _showUnlockButton = false;

  @override
  void initState() {
    super.initState();
    _checkAndShowLyricHint();
    _jasmrProgressTimer = Timer.periodic(
      const Duration(seconds: 5),
      (_) => _persistJasmrProgress(),
    );
  }

  bool _isJasmrTrack(AudioTrack track) {
    return track.source == 'jasmr' || track.id.startsWith('jasmr:');
  }

  String? _jasmrWorkId(AudioTrack track) {
    if (track.id.startsWith('jasmr:')) {
      return track.id.substring('jasmr:'.length);
    }
    return null;
  }

  void _persistJasmrProgress() {
    final track = ref.read(currentTrackProvider).valueOrNull;
    if (track == null || !_isJasmrTrack(track)) return;
    if (_isLyricLocked) return;
    final workId = _jasmrWorkId(track);
    if (workId == null) return;
    final position = ref.read(positionProvider).valueOrNull;
    if (position == null || position.inMilliseconds <= 0) return;
    final duration = ref.read(durationProvider).valueOrNull;
    unawaited(
      ref
          .read(jasmrDatabaseProvider)
          .updatePlaybackPosition(
            workId,
            positionMs: position.inMilliseconds,
            durationMs: duration?.inMilliseconds,
          )
          .catchError((_) {}),
    );
  }

  Future<void> _loadJasmrProgress(AudioTrack track) async {
    final workId = _jasmrWorkId(track);
    if (workId == null) return;
    _currentJasmrWorkId = workId;
    try {
      final state = await ref.read(jasmrDatabaseProvider).getUserState(workId);
      if (mounted && _currentJasmrWorkId == workId) {
        setState(() {
          _currentProgress = state?.progress;
          _currentRating = state?.rating;
        });
      }
    } catch (e) {
      debugPrint('Failed to load local state for $workId: $e');
    }
  }

  /// 进入全屏锁定模式
  void _enterLyricFullscreen() {
    setState(() {
      _isLyricLocked = true;
      _showUnlockButton = false;
    });
    // 隐藏状态栏和导航栏
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
  }

  /// 退出全屏锁定模式
  void _exitLyricFullscreen() {
    setState(() {
      _isLyricLocked = false;
      _showUnlockButton = false;
    });
    // 恢复系统UI，并在 Android 上重新启用 edge-to-edge。
    unawaited(
      restoreSystemUiAfterImmersiveMode(useEdgeToEdge: Platform.isAndroid),
    );
  }

  @override
  void dispose() {
    _jasmrProgressTimer?.cancel();
    if (_isLyricLocked) {
      unawaited(
        restoreSystemUiAfterImmersiveMode(useEdgeToEdge: Platform.isAndroid),
      );
    }
    super.dispose();
  }

  /// 处理锁定状态下的点击
  void _handleLockedTap() {
    setState(() {
      _showUnlockButton = !_showUnlockButton;
    });
    // 如果显示解锁按钮，3秒后自动隐藏
    if (_showUnlockButton) {
      Future.delayed(const Duration(seconds: 3), () {
        if (mounted && _showUnlockButton) {
          setState(() {
            _showUnlockButton = false;
          });
        }
      });
    }
  }

  Future<void> _checkAndShowLyricHint() async {
    final prefs = await SharedPreferences.getInstance();
    final hasShown = prefs.getBool('lyric_hint_has_shown') ?? false;

    if (!hasShown) {
      setState(() {
        _showLyricHint = true;
      });

      await prefs.setBool('lyric_hint_has_shown', true);

      Future.delayed(const Duration(seconds: 8), () {
        if (mounted) {
          setState(() {
            _showLyricHint = false;
          });
        }
      });
    }
  }

  Future<void> _loadCurrentProgress(int workId) async {
    try {
      final apiService = ref.read(kikoeruApiServiceProvider);
      final workData = await apiService.getWork(workId);
      final work = Work.fromJson(workData);

      if (mounted && _currentWorkId == workId) {
        setState(() {
          _currentProgress = work.progress;
          _currentRating = work.userRating;
        });
      }
    } catch (e) {
      debugPrint('Failed to load progress for work $workId: $e');
    }
  }

  String? _buildWorkCoverUrl(int? workId, String? artworkUrl) {
    // 优先使用 track.artworkUrl（可能是本地文件 file:// 或第三方 https 封面）
    if (LocalFileUrl.isLocalFileUrl(artworkUrl)) {
      return artworkUrl;
    }
    if (artworkUrl != null &&
        (artworkUrl.startsWith('http://') ||
            artworkUrl.startsWith('https://'))) {
      return artworkUrl;
    }

    if (workId == null) return null;

    final authState = ref.read(authProvider);
    final host = authState.host ?? '';
    final token = authState.token ?? '';

    if (host.isEmpty) return null;

    var normalizedHost = host;
    if (!normalizedHost.startsWith('http://') &&
        !normalizedHost.startsWith('https://')) {
      normalizedHost = 'https://$normalizedHost';
    }

    return token.isNotEmpty
        ? '$normalizedHost/api/cover/$workId?token=$token'
        : '$normalizedHost/api/cover/$workId';
  }

  void _handleSeekChanged(double value) {
    final dur = ref.read(durationProvider).value ?? Duration.zero;
    setState(() {
      _isSeekingManually = true;
      _seekValue = value;
      _seekingPosition = Duration(
        milliseconds: (value * dur.inMilliseconds).round(),
      );
    });
  }

  void _handleSeekEnd(double value) {
    final dur = ref.read(durationProvider).value ?? Duration.zero;
    final newPosition = Duration(
      milliseconds: (value * dur.inMilliseconds).round(),
    );

    setState(() {
      _seekingPosition = newPosition;
    });

    ref
        .read(audioPlayerControllerProvider.notifier)
        .seekAndPersist(newPosition);

    Future.delayed(const Duration(milliseconds: 100), () {
      if (mounted) {
        setState(() {
          _isSeekingManually = false;
          _seekingPosition = null;
        });
      }
    });
  }

  Future<bool> _confirmLyricTranslationIfNeeded(BuildContext context) async {
    final prefs = await SharedPreferences.getInstance();
    if (prefs.getBool(_lyricTranslationConfirmKey) ?? false) {
      return true;
    }
    if (!context.mounted) return false;

    final confirmed = await showCommonConfirmationDialog(
      context: context,
      title: S.of(context).translateLyrics,
      content: Text(S.of(context).lyricTranslationConfirmMessage),
      confirmLabel: S.of(context).confirm,
      variant: ConfirmationDialogVariant.warning,
    );

    if (confirmed) {
      await prefs.setBool(_lyricTranslationConfirmKey, true);
      return true;
    }
    return false;
  }

  @override
  Widget build(BuildContext context) {
    final currentTrack = ref.watch(currentTrackProvider);
    final isPlaying = ref.watch(isPlayingProvider);
    final position = ref.watch(positionProvider);
    final duration = ref.watch(durationProvider);
    final audioState = ref.watch(audioPlayerControllerProvider);
    final isTrackLoading =
        ref.watch(isTrackLoadingProvider).valueOrNull ?? false;
    final isLandscape =
        MediaQuery.of(context).orientation == Orientation.landscape;

    // 启用自动字幕加载器
    ref.watch(lyricAutoLoaderProvider);

    // 根据主题亮度设置状态栏图标颜色
    final brightness = Theme.of(context).brightness;
    final systemOverlayStyle = transparentSystemBarsForBrightness(brightness);

    // 全屏锁定模式：隐藏所有UI，只显示歌词
    if (_isLyricLocked) {
      return Scaffold(body: _buildPortraitLyricView());
    }

    return Scaffold(
      appBar: _buildAppBar(context, systemOverlayStyle, currentTrack),
      body: isLandscape
          ? _buildLandscapeLayout(
              context,
              currentTrack,
              isPlaying,
              position,
              duration,
              audioState,
              isTrackLoading,
            )
          : _buildPortraitLayout(
              context,
              currentTrack,
              isPlaying,
              position,
              duration,
              audioState,
              isTrackLoading,
            ),
    );
  }

  PreferredSizeWidget _buildAppBar(
    BuildContext context,
    SystemUiOverlayStyle systemOverlayStyle,
    AsyncValue<AudioTrack?> currentTrack,
  ) {
    final track = currentTrack.valueOrNull;
    final hasChapters = track?.chapters?.isNotEmpty ?? false;
    return AppBar(
      backgroundColor: Colors.transparent,
      elevation: 0,
      scrolledUnderElevation: 0,
      systemOverlayStyle: systemOverlayStyle,
      leading: Padding(
        padding: const EdgeInsets.only(left: 8.0),
        child: IconButton(
          icon: const Icon(Icons.arrow_back),
          onPressed: () => Navigator.of(context).pop(),
        ),
      ),
      actions: [
        if (hasChapters && track != null)
          IconButton(
            icon: const Icon(Icons.format_list_numbered),
            onPressed: () => _showChaptersSheet(context, track),
            tooltip: S.of(context).jasmrChapters(track.chapters!.length),
          ),
        Consumer(
          builder: (context, ref, child) {
            final lyricState = ref.watch(lyricControllerProvider);
            if (lyricState.lyrics.isEmpty || lyricState.isLoading) {
              return const SizedBox.shrink();
            }

            return Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                IconButton(
                  icon: const Icon(Icons.fullscreen),
                  onPressed: _enterLyricFullscreen,
                  tooltip: S.of(context).fullscreenLyrics,
                ),
                _buildLyricTranslateAppBarButton(context),
              ],
            );
          },
        ),
        Padding(
          padding: const EdgeInsets.only(right: 8.0),
          child: IconButton(
            icon: const Icon(Icons.queue_music),
            onPressed: () => PlaylistDialog.show(context),
            tooltip: S.of(context).playlistTitle,
          ),
        ),
      ],
      automaticallyImplyLeading: false,
    );
  }

  Widget _buildPortraitLayout(
    BuildContext context,
    AsyncValue<AudioTrack?> currentTrack,
    bool isPlaying,
    AsyncValue<Duration> position,
    AsyncValue<Duration?> duration,
    AudioPlayerState audioState,
    bool isTrackLoading,
  ) {
    return Stack(
      children: [
        currentTrack.when(
          data: (track) {
            if (track == null) {
              return Center(child: Text(S.of(context).noAudioPlaying));
            }

            // 加载进度信息
            if (_isJasmrTrack(track)) {
              final jasmrWorkId = _jasmrWorkId(track);
              if (jasmrWorkId != null && _currentJasmrWorkId != jasmrWorkId) {
                WidgetsBinding.instance.addPostFrameCallback((_) {
                  if (mounted) {
                    setState(() {
                      _currentProgress = null;
                      _currentRating = null;
                    });
                    _loadJasmrProgress(track);
                  }
                });
              }
            } else if (track.workId != null && _currentWorkId != track.workId) {
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (mounted) {
                  setState(() {
                    _currentWorkId = track.workId;
                    _currentProgress = null;
                  });
                  _loadCurrentProgress(track.workId!);
                }
              });
            }

            final workCoverUrl = _buildWorkCoverUrl(
              track.workId,
              track.artworkUrl,
            );

            return Padding(
              padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 16),
              child: Column(
                children: [
                  if (_showLyricView)
                    Expanded(child: _buildPortraitLyricView())
                  else ...[
                    Flexible(
                      child: Consumer(
                        builder: (context, ref, child) {
                          final lyricState = ref.watch(lyricControllerProvider);
                          final hasLyrics = lyricState.lyrics.isNotEmpty;

                          return PlayerCoverWidget(
                            track: track,
                            workCoverUrl: workCoverUrl,
                            onTap: hasLyrics
                                ? () {
                                    setState(() {
                                      _showLyricView = true;
                                    });
                                  }
                                : null,
                          );
                        },
                      ),
                    ),
                    const SizedBox(height: 16),
                    // 标题/歌词区块必须是可收缩的，否则在较矮的窗口里会与
                    // 下方播放控制一起撑破 Column（RenderFlex overflow，
                    // 表现为底部黄色条纹且控制按钮点不到）。
                    Flexible(
                      child: Consumer(
                        builder: (context, ref, child) {
                          final lyricState = ref.watch(lyricControllerProvider);
                          final hasLyrics = lyricState.lyrics.isNotEmpty;

                          return GestureDetector(
                            onTap: hasLyrics
                                ? () {
                                    setState(() {
                                      _showLyricView = true;
                                    });
                                  }
                                : null,
                            child: SingleChildScrollView(
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Text(
                                    track.title,
                                    style: Theme.of(context)
                                        .textTheme
                                        .headlineSmall
                                        ?.copyWith(fontWeight: FontWeight.bold),
                                    textAlign: TextAlign.center,
                                    maxLines: 3,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                  const SizedBox(height: 2),
                                  if (track.artist != null)
                                    Text(
                                      track.artist!,
                                      style: Theme.of(context)
                                          .textTheme
                                          .bodyLarge
                                          ?.copyWith(
                                            color: Theme.of(
                                              context,
                                            ).colorScheme.onSurfaceVariant,
                                          ),
                                      textAlign: TextAlign.center,
                                      maxLines: 2,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  LyricDisplay(albumName: track.album),
                                ],
                              ),
                            ),
                          );
                        },
                      ),
                    ),
                    const SizedBox(height: 4),
                  ],
                  PlayerControlsWidget(
                    isLandscape: false,
                    audioState: audioState,
                    isPlaying: isPlaying,
                    position: position,
                    duration: duration,
                    isSeekingManually: _isSeekingManually,
                    seekValue: _seekValue,
                    onSeekChanged: _handleSeekChanged,
                    onSeekEnd: _handleSeekEnd,
                    seekingPosition: _seekingPosition,
                    workId: track.workId,
                    currentProgress: _currentProgress,
                    onMarkPressed: track.workId != null
                        ? () => _showMarkDialog(
                            context,
                            track.workId!,
                            track.title,
                          )
                        : (_isJasmrTrack(track)
                              ? () => _showJasmrMarkDialog(context, track)
                              : null),
                    onDetailPressed: track.workId != null
                        ? () => _navigateToWorkDetail(context, track.workId!)
                        : (_isJasmrTrack(track)
                              ? () => _navigateToJasmrDetail(track)
                              : null),
                  ),
                ],
              ),
            );
          },
          loading: () => const Center(child: CircularProgressIndicator()),
          error: (error, stack) => Center(
            child: Text(S.of(context).errorWithMessage(error.toString())),
          ),
        ),
        if (_showLyricHint) _buildLyricHintBanner(),
        if (isTrackLoading) _buildTrackLoadingOverlay(context),
      ],
    );
  }

  Widget _buildLandscapeLayout(
    BuildContext context,
    AsyncValue<AudioTrack?> currentTrack,
    bool isPlaying,
    AsyncValue<Duration> position,
    AsyncValue<Duration?> duration,
    AudioPlayerState audioState,
    bool isTrackLoading,
  ) {
    final content = currentTrack.when(
      data: (track) {
        if (track == null) {
          return Center(child: Text(S.of(context).noAudioPlaying));
        }

        // 加载进度信息
        if (_isJasmrTrack(track)) {
          final jasmrWorkId = _jasmrWorkId(track);
          if (jasmrWorkId != null && _currentJasmrWorkId != jasmrWorkId) {
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (mounted) {
                setState(() {
                  _currentProgress = null;
                  _currentRating = null;
                });
                _loadJasmrProgress(track);
              }
            });
          }
        } else if (track.workId != null && _currentWorkId != track.workId) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) {
              setState(() {
                _currentWorkId = track.workId;
                _currentProgress = null;
              });
              _loadCurrentProgress(track.workId!);
            }
          });
        }

        final workCoverUrl = _buildWorkCoverUrl(track.workId, track.artworkUrl);

        return Row(
          children: [
            // 左侧：封面和控制
            Expanded(
              flex: 2,
              child: LayoutBuilder(
                builder: (context, constraints) {
                  // 计算所有固定元素的高度
                  const double padding = 32.0; // 上下padding 16 * 2
                  const double titleHeight = 60.0; // 标题预估高度（2行）
                  const double artistHeight = 20.0; // 艺术家名称高度
                  const double controlsHeight = 200.0; // 控制组件预估高度

                  // 计算封面之间和控制组件之间需要的间距
                  const double minSpacing1 = 12.0; // 封面到标题最小间距
                  const double minSpacing2 = 6.0; // 标题到艺术家最小间距
                  const double minSpacing3 = 12.0; // 艺术家到控制器最小间距
                  const double minTotalSpacing =
                      minSpacing1 + minSpacing2 + minSpacing3;

                  // 固定元素总高度
                  final fixedHeight =
                      padding +
                      titleHeight +
                      (track.artist != null ? artistHeight : 0.0) +
                      controlsHeight +
                      minTotalSpacing;

                  // 可用于封面的高度
                  final availableForCover = constraints.maxHeight - fixedHeight;

                  // 封面最大高度限制
                  final maxCoverHeight = constraints.maxHeight * 0.6;
                  final coverHeight = availableForCover.clamp(
                    120.0,
                    maxCoverHeight,
                  );

                  // 计算剩余可分配的空间
                  final usedHeight =
                      padding +
                      coverHeight +
                      titleHeight +
                      (track.artist != null ? artistHeight : 0.0) +
                      controlsHeight +
                      minTotalSpacing;
                  final extraSpace = (constraints.maxHeight - usedHeight).clamp(
                    0.0,
                    double.infinity,
                  );

                  // 将额外空间分配到间距上
                  final spacing1 = minSpacing1 + (extraSpace * 0.4);
                  final spacing2 = minSpacing2 + (extraSpace * 0.1);
                  final spacing3 = minSpacing3 + (extraSpace * 0.5);

                  // 判断是否需要滚动
                  final needsScroll = usedHeight > constraints.maxHeight;

                  final content = Padding(
                    padding: const EdgeInsets.all(16),
                    child: Column(
                      mainAxisAlignment: needsScroll
                          ? MainAxisAlignment.start
                          : MainAxisAlignment.center,
                      children: [
                        // 封面
                        ConstrainedBox(
                          constraints: BoxConstraints(
                            maxHeight: coverHeight,
                            maxWidth: constraints.maxWidth - 32,
                          ),
                          child: PlayerCoverWidget(
                            track: track,
                            workCoverUrl: workCoverUrl,
                            isLandscape: true,
                          ),
                        ),
                        SizedBox(height: spacing1),
                        // 标题
                        Text(
                          track.title,
                          style: Theme.of(context).textTheme.titleLarge
                              ?.copyWith(fontWeight: FontWeight.bold),
                          textAlign: TextAlign.center,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                        if (track.artist != null) ...[
                          SizedBox(height: spacing2),
                          Text(
                            track.artist!,
                            style: Theme.of(context).textTheme.bodyMedium
                                ?.copyWith(
                                  color: Theme.of(
                                    context,
                                  ).colorScheme.onSurfaceVariant,
                                ),
                            textAlign: TextAlign.center,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ],
                        SizedBox(height: spacing3),
                        // 控制组件
                        PlayerControlsWidget(
                          isLandscape: true,
                          audioState: audioState,
                          isPlaying: isPlaying,
                          position: position,
                          duration: duration,
                          isSeekingManually: _isSeekingManually,
                          seekValue: _seekValue,
                          onSeekChanged: _handleSeekChanged,
                          onSeekEnd: _handleSeekEnd,
                          seekingPosition: _seekingPosition,
                          workId: track.workId,
                          currentProgress: _currentProgress,
                          onMarkPressed: track.workId != null
                              ? () => _showMarkDialog(
                                  context,
                                  track.workId!,
                                  track.title,
                                )
                              : (_isJasmrTrack(track)
                                    ? () => _showJasmrMarkDialog(context, track)
                                    : null),
                          onDetailPressed: track.workId != null
                              ? () => _navigateToWorkDetail(
                                  context,
                                  track.workId!,
                                )
                              : (_isJasmrTrack(track)
                                    ? () => _navigateToJasmrDetail(track)
                                    : null),
                        ),
                      ],
                    ),
                  );

                  // 根据是否需要滚动返回不同的widget
                  return needsScroll
                      ? SingleChildScrollView(child: content)
                      : content;
                },
              ),
            ),
            const VerticalDivider(width: 1, thickness: 1),
            // 右侧：字幕
            Expanded(
              flex: 3,
              child: Consumer(
                builder: (context, ref, child) {
                  final lyricState = ref.watch(lyricControllerProvider);
                  final hasLyrics = lyricState.lyrics.isNotEmpty;

                  if (!hasLyrics) {
                    return Center(
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Icon(
                            Icons.lyrics_outlined,
                            size: 64,
                            color: Theme.of(context)
                                .colorScheme
                                .onSurfaceVariant
                                .withValues(alpha: 0.5),
                          ),
                          const SizedBox(height: 16),
                          Text(
                            S.of(context).noSubtitlesAvailable,
                            style: Theme.of(context).textTheme.bodyLarge
                                ?.copyWith(
                                  color: Theme.of(
                                    context,
                                  ).colorScheme.onSurfaceVariant,
                                ),
                          ),
                        ],
                      ),
                    );
                  }

                  return Stack(
                    children: [
                      FullLyricDisplay(seekingPosition: _seekingPosition),
                    ],
                  );
                },
              ),
            ),
          ],
        );
      },
      loading: () => const Center(child: CircularProgressIndicator()),
      error: (error, stack) =>
          Center(child: Text(S.of(context).errorWithMessage(error.toString()))),
    );
    return _buildTrackLoadingState(
      context: context,
      isLoading: isTrackLoading,
      child: content,
    );
  }

  Widget _buildTrackLoadingState({
    required BuildContext context,
    required Widget child,
    required bool isLoading,
  }) {
    if (!isLoading) return child;
    return Stack(children: [child, _buildTrackLoadingOverlay(context)]);
  }

  Widget _buildTrackLoadingOverlay(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Positioned.fill(
      child: AbsorbPointer(
        child: ColoredBox(
          color: colorScheme.surface.withValues(alpha: 0.18),
          child: Center(
            child: SizedBox(
              width: 36,
              height: 36,
              child: CircularProgressIndicator(
                strokeWidth: 3,
                color: colorScheme.primary,
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildPortraitLyricView() {
    final theme = Theme.of(context);

    // 全屏锁定模式
    if (_isLyricLocked) {
      return GestureDetector(
        onTap: _handleLockedTap,
        onLongPress: _handleLockedTap,
        child: Stack(
          children: [
            FullLyricDisplay(
              seekingPosition: _seekingPosition,
              isPortrait: true,
              isLocked: true,
            ),
            // 解锁按钮
            if (_showUnlockButton)
              Positioned(
                top: MediaQuery.of(context).padding.top + 16,
                left: 0,
                right: 0,
                child: Center(
                  child: AnimatedOpacity(
                    opacity: _showUnlockButton ? 1.0 : 0.0,
                    duration: const Duration(milliseconds: 200),
                    child: Container(
                      decoration: BoxDecoration(
                        color: theme.colorScheme.surfaceContainerHighest
                            .withValues(alpha: 0.9),
                        borderRadius: BorderRadius.circular(24),
                        boxShadow: [
                          BoxShadow(
                            color: Colors.black.withValues(alpha: 0.1),
                            blurRadius: 8,
                            offset: const Offset(0, 2),
                          ),
                        ],
                      ),
                      child: Material(
                        color: Colors.transparent,
                        child: InkWell(
                          onTap: _exitLyricFullscreen,
                          borderRadius: BorderRadius.circular(24),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 20,
                              vertical: 12,
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  Icons.lock_open,
                                  size: 20,
                                  color: theme.colorScheme.primary,
                                ),
                                const SizedBox(width: 8),
                                Text(
                                  S.of(context).unlock,
                                  style: theme.textTheme.labelLarge?.copyWith(
                                    color: theme.colorScheme.primary,
                                    fontWeight: FontWeight.bold,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      );
    }

    // 正常模式
    return Stack(
      children: [
        FullLyricDisplay(
          seekingPosition: _seekingPosition,
          isPortrait: true,
          onLongPress: _enterLyricFullscreen,
        ),
        Positioned(
          right: 16,
          bottom: 16,
          child: FloatingActionButton(
            onPressed: () {
              setState(() {
                _showLyricView = false;
              });
            },
            tooltip: S.of(context).backToCover,
            child: const Icon(Icons.album),
          ),
        ),
      ],
    );
  }

  Widget _buildLyricTranslateAppBarButton(BuildContext context) {
    return Consumer(
      builder: (context, ref, child) {
        final lyricState = ref.watch(lyricControllerProvider);

        if (lyricState.lyrics.isEmpty || lyricState.isLoading) {
          return const SizedBox.shrink();
        }

        final isTranslating = lyricState.isTranslating;
        final isTranslated = lyricState.isTranslated;
        final showTranslated = lyricState.showTranslated;
        final total = lyricState.translationTotal;
        final completed = total > 0
            ? lyricState.translatedCount.clamp(0, total).toInt()
            : 0;
        final progressValue = total > 0 ? completed / total : null;
        final progressLabel = total > 0 ? '$completed/$total' : null;

        final String tooltip;
        if (isTranslating) {
          tooltip = total > 0
              ? S.of(context).translatingProgress(completed, total)
              : S.of(context).translatingLyrics;
        } else if (isTranslated && showTranslated) {
          tooltip = S.of(context).showOriginalLyrics;
        } else if (isTranslated && !showTranslated) {
          tooltip = S.of(context).showTranslatedLyrics;
        } else {
          tooltip = S.of(context).translateLyrics;
        }

        return IconButton(
          onPressed: isTranslating
              ? null
              : () async {
                  try {
                    final controller = ref.read(
                      lyricControllerProvider.notifier,
                    );

                    if (isTranslated) {
                      await controller.toggleTranslation();
                      return;
                    }

                    final confirmed = await _confirmLyricTranslationIfNeeded(
                      context,
                    );
                    if (!confirmed) return;

                    final savedPath = await controller
                        .translateAndSaveCurrentLyrics();
                    if (context.mounted) {
                      ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(
                          content: Text(
                            savedPath != null
                                ? S.of(context).savedToSubtitleLibrary
                                : S.of(context).translatedLyricsNotSaved,
                          ),
                          behavior: SnackBarBehavior.floating,
                        ),
                      );
                    }
                  } catch (e) {
                    if (context.mounted) {
                      ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(
                          content: Text(S.of(context).lyricTranslationFailed),
                          behavior: SnackBarBehavior.floating,
                        ),
                      );
                    }
                  }
                },
          tooltip: tooltip,
          icon: isTranslating
              ? SizedBox(
                  width: 32,
                  height: 32,
                  child: Stack(
                    alignment: Alignment.center,
                    children: [
                      SizedBox(
                        width: 30,
                        height: 30,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          value: progressValue?.toDouble(),
                        ),
                      ),
                      if (progressLabel != null)
                        SizedBox(
                          width: 24,
                          child: FittedBox(
                            fit: BoxFit.scaleDown,
                            child: Text(
                              progressLabel,
                              style: Theme.of(context).textTheme.labelSmall
                                  ?.copyWith(
                                    fontSize: 8,
                                    fontWeight: FontWeight.w700,
                                  ),
                            ),
                          ),
                        ),
                    ],
                  ),
                )
              : Icon(
                  Icons.translate,
                  color: (isTranslated && showTranslated)
                      ? Theme.of(context).colorScheme.primary
                      : null,
                ),
        );
      },
    );
  }

  Widget _buildLyricHintBanner() {
    return Positioned(
      top: 0,
      left: 0,
      right: 0,
      child: Consumer(
        builder: (context, ref, child) {
          final lyricState = ref.watch(lyricControllerProvider);
          if (lyricState.lyrics.isEmpty) {
            return const SizedBox.shrink();
          }

          return Material(
            color: Colors.transparent,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              decoration: BoxDecoration(
                color: Theme.of(context).colorScheme.primaryContainer,
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withValues(alpha: 0.1),
                    blurRadius: 8,
                    offset: const Offset(0, 2),
                  ),
                ],
              ),
              child: Row(
                children: [
                  Icon(
                    Icons.info_outline,
                    size: 18,
                    color: Theme.of(context).colorScheme.onPrimaryContainer,
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      S.of(context).lyricHintTapCover,
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: Theme.of(context).colorScheme.onPrimaryContainer,
                      ),
                    ),
                  ),
                  IconButton(
                    onPressed: () {
                      setState(() {
                        _showLyricHint = false;
                      });
                    },
                    icon: Icon(
                      Icons.close,
                      size: 18,
                      color: Theme.of(context).colorScheme.onPrimaryContainer,
                    ),
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  void _showChaptersSheet(BuildContext context, AudioTrack track) {
    final chapters = track.chapters;
    if (chapters == null || chapters.isEmpty) return;

    final theme = Theme.of(context);
    final s = S.of(context);

    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (sheetContext) {
        return Consumer(
          builder: (context, ref, child) {
            final position =
                ref.watch(positionProvider).valueOrNull ?? Duration.zero;
            final posMs = position.inMilliseconds;
            var currentIndex = -1;
            for (var i = 0; i < chapters.length; i++) {
              if (chapters[i].startMs <= posMs) {
                currentIndex = i;
              } else {
                break;
              }
            }

            return SafeArea(
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxHeight: MediaQuery.sizeOf(context).height * 0.65,
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
                      child: Row(
                        children: [
                          Expanded(
                            child: Text(
                              s.jasmrChapters(chapters.length),
                              style: theme.textTheme.titleMedium?.copyWith(
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                          ),
                          Text(
                            formatChapterTime(posMs),
                            style: theme.textTheme.labelMedium?.copyWith(
                              color: theme.colorScheme.primary,
                            ),
                          ),
                        ],
                      ),
                    ),
                    Flexible(
                      child: ListView.builder(
                        shrinkWrap: true,
                        itemCount: chapters.length,
                        itemBuilder: (context, index) {
                          final chapter = chapters[index];
                          final isCurrent = index == currentIndex;
                          return ListTile(
                            selected: isCurrent,
                            dense: true,
                            leading: SizedBox(
                              width: 58,
                              child: Text(
                                formatChapterTime(chapter.startMs),
                                style: theme.textTheme.labelMedium?.copyWith(
                                  color: isCurrent
                                      ? theme.colorScheme.primary
                                      : theme.colorScheme.onSurfaceVariant,
                                  fontWeight: isCurrent
                                      ? FontWeight.w600
                                      : FontWeight.w400,
                                ),
                              ),
                            ),
                            title: Text(
                              chapter.title,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                            ),
                            trailing: Icon(
                              isCurrent
                                  ? Icons.equalizer
                                  : Icons.play_circle_outline,
                              size: 20,
                            ),
                            onTap: () {
                              Navigator.of(sheetContext).pop();
                              _jumpToChapter(chapter);
                            },
                          );
                        },
                      ),
                    ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
  }

  Future<void> _jumpToChapter(AudioChapter chapter) async {
    final controller = ref.read(audioPlayerControllerProvider.notifier);
    await controller.seekAndPersist(Duration(milliseconds: chapter.startMs));
    final isPlaying = ref.read(isPlayingProvider);
    if (!isPlaying) {
      await controller.play();
    }
  }

  Future<void> _showJasmrMarkDialog(
    BuildContext context,
    AudioTrack track,
  ) async {
    final workId = _jasmrWorkId(track);
    if (workId == null) return;

    final manager = JasmrBookmarkManager(ref: ref, context: context);
    await manager.showMarkDialog(
      work: JasmrWork(id: workId, title: track.title),
      state: JasmrUserState(
        workId: workId,
        progress: _currentProgress,
        rating: _currentRating,
      ),
      onChanged: (newState) {
        if (mounted) {
          setState(() {
            _currentProgress = newState?.progress;
            _currentRating = newState?.rating;
          });
        }
      },
    );
  }

  void _navigateToJasmrDetail(AudioTrack track) {
    final workId = _jasmrWorkId(track);
    if (workId == null) return;
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (context) => JasmrWorkDetailScreen(workId: workId),
      ),
    );
  }

  Future<void> _showMarkDialog(
    BuildContext context,
    int workId,
    String? workTitle,
  ) async {
    final manager = WorkBookmarkManager(ref: ref, context: context);

    await manager.showMarkDialog(
      workId: workId,
      currentProgress: _currentProgress,
      currentRating: _currentRating,
      workTitle: workTitle,
      onChanged: (newProgress, newRating) {
        if (mounted) {
          setState(() {
            _currentProgress = newProgress;
            _currentRating = newRating;
          });
        }
      },
    );
  }

  Future<void> _navigateToWorkDetail(BuildContext context, int workId) async {
    try {
      if (context.mounted) {
        showDialog(
          context: context,
          barrierDismissible: false,
          builder: (context) =>
              const Center(child: CircularProgressIndicator()),
        );
      }

      final apiService = ref.read(kikoeruApiServiceProvider);
      final workData = await apiService.getWork(workId);
      final work = Work.fromJson(workData);

      if (context.mounted) {
        Navigator.of(context).pop();

        Navigator.of(context).push(
          MaterialPageRoute(builder: (context) => WorkDetailScreen(work: work)),
        );
      }
    } catch (e) {
      if (context.mounted) {
        Navigator.of(context).pop();

        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(S.of(context).loadFailedWithError(e.toString())),
          ),
        );
      }
    }
  }
}
