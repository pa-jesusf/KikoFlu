import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:url_launcher/url_launcher.dart';

import '../models/jasmr_work.dart';
import '../providers/audio_provider.dart';
import '../providers/jasmr_providers.dart';
import '../services/jasmr_api_service.dart';
import '../services/jasmr_session.dart';
import 'jasmr_verify_screen.dart';
import '../utils/chapter_time.dart';
import '../utils/snackbar_util.dart';
import '../widgets/jasmr_bookmark_manager.dart';
import '../widgets/review_progress_dialog.dart';
import '../../l10n/app_localizations.dart';
import 'audio_player_screen.dart';

/// Japanese ASMR 作品详情页：支持整轨播放、时间戳章节、本地收藏/评分/分类。
class JasmrWorkDetailScreen extends ConsumerStatefulWidget {
  final String workId;
  final JasmrWork? initialWork;

  /// 进入页面后自动开始播放（用于歌单随机播放等场景）。
  final bool autoplayOnOpen;

  const JasmrWorkDetailScreen({
    super.key,
    required this.workId,
    this.initialWork,
    this.autoplayOnOpen = false,
  });

  @override
  ConsumerState<JasmrWorkDetailScreen> createState() =>
      _JasmrWorkDetailScreenState();
}

class _JasmrWorkDetailScreenState extends ConsumerState<JasmrWorkDetailScreen> {
  bool _isOpeningPlayer = false;

  @override
  void initState() {
    super.initState();
    if (widget.autoplayOnOpen) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _autoPlay());
    }
  }

  Future<void> _autoPlay() async {
    if (!mounted) return;
    try {
      var work = widget.initialWork;
      if (work == null || work.audioUrl == null || work.audioUrl!.isEmpty) {
        work = await ref.read(jasmrDetailProvider(widget.workId).future);
      }
      if (!mounted) return;
      final resolved = work;
      if (resolved == null ||
          resolved.audioUrl == null ||
          resolved.audioUrl!.isEmpty) {
        return;
      }
      // 随机播放从作品开头开始，不沿用上次听到的位置。
      await _play(resolved, null);
    } catch (_) {
      // 详情加载失败由页面本身展示错误，这里不重复提示。
    }
  }

  Future<void> _play(
    JasmrWork work,
    JasmrUserState? state, {
    int? startMs,
  }) async {
    if (_isOpeningPlayer) return;
    setState(() => _isOpeningPlayer = true);

    try {
      var playable = work;
      if (playable.audioUrl == null || playable.audioUrl!.isEmpty) {
        // 如果详情页正在后台加载，直接复用同一次请求，避免重复等待。
        if (!ref.read(jasmrDetailProvider(widget.workId)).isLoading) {
          ref.invalidate(jasmrDetailProvider(widget.workId));
        }
        final refreshed = await ref.read(
          jasmrDetailProvider(widget.workId).future,
        );
        playable = refreshed;
        if (playable.audioUrl == null || playable.audioUrl!.isEmpty) {
          if (mounted) {
            SnackBarUtil.showError(
              context,
              S.of(context).jasmrAudioUnavailable,
            );
          }
          return;
        }
      }

      final track = buildJasmrAudioTrack(playable);
      try {
        await ref.read(jasmrDatabaseProvider).recordPlayStart(playable.id);
      } catch (_) {
        // 本地记录失败不阻塞播放。
      }
      ref.read(jasmrLocalRevisionProvider.notifier).state++;

      final controller = ref.read(audioPlayerControllerProvider.notifier);
      await controller.playTracks([track]);
      final targetMs = startMs ?? (state?.positionMs ?? 0);
      if (targetMs > 0) {
        await controller.seek(Duration(milliseconds: targetMs));
      }

      if (!mounted) return;
      await Navigator.of(
        context,
      ).push(MaterialPageRoute(builder: (_) => const AudioPlayerScreen()));
    } catch (e) {
      if (mounted) {
        SnackBarUtil.showError(
          context,
          S.of(context).operationFailedWithError(e.toString()),
        );
      }
    } finally {
      if (mounted) {
        setState(() => _isOpeningPlayer = false);
      }
    }
  }

  Future<void> _openSource(JasmrWork work) async {
    final pageUrl = work.pageUrl;
    if (pageUrl == null || pageUrl.isEmpty) return;
    try {
      final launched = await launchUrl(
        Uri.parse(pageUrl),
        mode: LaunchMode.externalApplication,
      );
      if (!launched && mounted) {
        SnackBarUtil.showWarning(context, S.of(context).cannotOpenLink);
      }
    } catch (e) {
      if (mounted) {
        SnackBarUtil.showError(
          context,
          S.of(context).openLinkFailed(e.toString()),
        );
      }
    }
  }

  Future<void> _refresh() async {
    final db = ref.read(jasmrDatabaseProvider);
    final api = ref.read(jasmrApiServiceProvider);
    try {
      final cached = await db.getWork(widget.workId);
      if (cached != null) {
        final detailed = await api.fetchWorkDetails(cached);
        await db.upsertWork(detailed);
      }
    } catch (_) {
      // 强制刷新失败时保留已有缓存。
    }
    ref.invalidate(jasmrDetailProvider(widget.workId));
    try {
      await ref.read(jasmrDetailProvider(widget.workId).future);
    } catch (_) {
      // 错误已在页面中展示。
    }
  }

  Future<void> _showMark(JasmrWork work, JasmrUserState? state) async {
    final manager = JasmrBookmarkManager(ref: ref, context: context);
    await manager.showMarkDialog(work: work, state: state);
    if (mounted) {
      setState(() {});
    }
  }

  Future<void> _showCategory(JasmrWork work, JasmrUserState? state) async {
    final manager = JasmrBookmarkManager(ref: ref, context: context);
    await manager.showCategoryDialog(work: work, state: state);
    if (mounted) {
      setState(() {});
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final s = S.of(context);
    final detailAsync = ref.watch(jasmrDetailProvider(widget.workId));
    final stateAsync = ref.watch(jasmrWorkStateProvider(widget.workId));

    final work = detailAsync.valueOrNull ?? widget.initialWork;
    final state = stateAsync.hasValue ? stateAsync.value : null;
    final display = work?.withState(state);

    return Scaffold(
      appBar: AppBar(
        title: Text(display?.displayId ?? widget.workId),
        actions: [
          if (display != null)
            IconButton(
              icon: Icon(
                display.progress != null
                    ? Icons.bookmark
                    : Icons.bookmark_border,
              ),
              tooltip: s.markWork,
              onPressed: () => _showMark(display, state),
            ),
          if (display?.pageUrl != null && display!.pageUrl!.isNotEmpty)
            IconButton(
              icon: const Icon(Icons.open_in_new),
              tooltip: s.jasmrOpenSource,
              onPressed: () => _openSource(display),
            ),
        ],
      ),
      body: _buildBody(context, theme, s, detailAsync, display, state),
    );
  }

  Widget _buildBody(
    BuildContext context,
    ThemeData theme,
    S s,
    AsyncValue<JasmrWork> detailAsync,
    JasmrWork? work,
    JasmrUserState? state,
  ) {
    if (work == null) {
      if (detailAsync.isLoading) {
        return const Center(child: CircularProgressIndicator());
      }
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.cloud_off_outlined,
                size: 56,
                color: theme.colorScheme.outline,
              ),
              const SizedBox(height: 12),
              Text(s.loadFailed, style: theme.textTheme.titleMedium),
              const SizedBox(height: 6),
              Text(
                detailAsync.error?.toString() ?? '',
                textAlign: TextAlign.center,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 12),
              FilledButton.icon(
                onPressed: () {
                  ref.invalidate(jasmrDetailProvider(widget.workId));
                },
                icon: const Icon(Icons.refresh),
                label: Text(s.retry),
              ),
              if (detailAsync.error?.toString() ==
                  JasmrApiService.challengeRequiredMessage) ...[
                const SizedBox(height: 8),
                OutlinedButton.icon(
                  onPressed: () async {
                    await Navigator.of(context).push(
                      MaterialPageRoute(
                        builder: (_) => const JasmrVerifyScreen(),
                      ),
                    );
                    if (JasmrSession.hasClearance && mounted) {
                      ref.invalidate(jasmrDetailProvider(widget.workId));
                    }
                  },
                  icon: const Icon(Icons.verified_user_outlined),
                  label: Text(s.jasmrVerify),
                ),
              ],
            ],
          ),
        ),
      );
    }

    final bottomPadding = MediaQuery.paddingOf(context).bottom + 32;
    final resumePosition = state?.positionMs ?? 0;
    final hasResume = resumePosition > 1000;

    return RefreshIndicator(
      onRefresh: _refresh,
      child: ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: EdgeInsets.fromLTRB(16, 8, 16, bottomPadding),
        children: [
          if (detailAsync.isLoading) const LinearProgressIndicator(),
          if (work.coverUrl != null && work.coverUrl!.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(bottom: 16),
              child: Center(
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(16),
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxHeight: 320),
                    child: CachedNetworkImage(
                      imageUrl: work.coverUrl!,
                      httpHeaders: JasmrApiService.headersForUrl(work.coverUrl),
                      fit: BoxFit.contain,
                      width: double.infinity,
                      placeholder: (context, url) => const SizedBox(
                        height: 220,
                        child: Center(child: CircularProgressIndicator()),
                      ),
                      errorWidget: (context, url, error) => const SizedBox(
                        height: 160,
                        child: Center(
                          child: Icon(Icons.image_not_supported_outlined),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          Text(
            work.title,
            style: theme.textTheme.headlineSmall?.copyWith(
              fontWeight: FontWeight.bold,
              height: 1.3,
            ),
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(
                work.displayId,
                style: theme.textTheme.labelMedium?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
              if (work.releaseDate != null && work.releaseDate!.isNotEmpty)
                Text(
                  work.releaseDate!,
                  style: theme.textTheme.labelMedium?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              if (work.ageRating != null && work.ageRating!.isNotEmpty)
                _infoChip(theme, work.ageRating!),
              if (state?.progress != null)
                _infoChip(
                  theme,
                  ReviewProgressDialog.getProgressLabel(
                    state!.progress,
                    context,
                  ),
                ),
              if (state?.category != null && state!.category!.isNotEmpty)
                _infoChip(theme, state.category!),
              if (state?.rating != null) _stars(theme, state!.rating!),
            ],
          ),
          const SizedBox(height: 12),
          if (work.circle != null && work.circle!.isNotEmpty)
            _detailRow(theme, Icons.groups_outlined, work.circle!),
          if (work.cv != null && work.cv!.isNotEmpty)
            _detailRow(theme, Icons.mic_none_outlined, 'CV: ${work.cv!}'),
          const SizedBox(height: 14),
          Row(
            children: [
              Expanded(
                child: FilledButton.icon(
                  onPressed: _isOpeningPlayer ? null : () => _play(work, state),
                  icon: _isOpeningPlayer
                      ? const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.play_arrow),
                  label: Text(hasResume ? s.jasmrResume : s.jasmrPlay),
                ),
              ),
              const SizedBox(width: 8),
              OutlinedButton.icon(
                onPressed: () => _showMark(work, state),
                icon: Icon(
                  state?.progress != null
                      ? Icons.bookmark
                      : Icons.bookmark_border,
                ),
                label: Text(s.jasmrEditMark),
              ),
            ],
          ),
          const SizedBox(height: 8),
          OutlinedButton.icon(
            onPressed: () => _showCategory(work, state),
            icon: const Icon(Icons.folder_outlined),
            label: Text(
              (state?.category != null && state!.category!.isNotEmpty)
                  ? '${s.jasmrCategory}: ${state.category}'
                  : s.jasmrCategory,
            ),
          ),
          if (work.synopsis != null && work.synopsis!.isNotEmpty) ...[
            const SizedBox(height: 16),
            Text(
              work.synopsis!,
              style: theme.textTheme.bodyMedium?.copyWith(height: 1.45),
            ),
          ],
          if (work.tags.isNotEmpty) ...[
            const SizedBox(height: 14),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: work.tags
                  .take(20)
                  .map(
                    (tag) => Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 4,
                      ),
                      decoration: BoxDecoration(
                        color: theme.colorScheme.surfaceContainerHighest,
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: Text(tag, style: theme.textTheme.labelSmall),
                    ),
                  )
                  .toList(),
            ),
          ],
          const SizedBox(height: 18),
          Text(
            s.jasmrChapters(work.chapters.length),
            style: theme.textTheme.titleMedium?.copyWith(
              fontWeight: FontWeight.bold,
            ),
          ),
          if (work.chapters.isEmpty && !detailAsync.isLoading)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(
                s.jasmrNoChapters,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ),
          for (final chapter in work.chapters)
            ListTile(
              contentPadding: EdgeInsets.zero,
              dense: true,
              leading: SizedBox(
                width: 64,
                child: Text(
                  formatChapterTime(chapter.startMs),
                  style: theme.textTheme.labelMedium?.copyWith(
                    color: theme.colorScheme.primary,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ),
              title: Text(
                chapter.title,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
              trailing: const Icon(Icons.play_circle_outline),
              onTap: _isOpeningPlayer
                  ? null
                  : () => _play(work, state, startMs: chapter.startMs),
            ),
        ],
      ),
    );
  }

  Widget _detailRow(ThemeData theme, IconData icon, String text) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 18, color: theme.colorScheme.onSurfaceVariant),
          const SizedBox(width: 8),
          Expanded(child: Text(text, style: theme.textTheme.bodyMedium)),
        ],
      ),
    );
  }

  Widget _infoChip(ThemeData theme, String text) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: theme.colorScheme.primaryContainer,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Text(
        text,
        style: theme.textTheme.labelSmall?.copyWith(
          color: theme.colorScheme.primary,
        ),
      ),
    );
  }

  Widget _stars(ThemeData theme, int rating) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: List.generate(
        5,
        (index) => Icon(
          index < rating ? Icons.star : Icons.star_border,
          size: 16,
          color: Colors.amber,
        ),
      ),
    );
  }
}
