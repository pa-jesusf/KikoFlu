import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../providers/works_provider.dart';
import '../utils/scroll_optimization.dart';
import '../widgets/sort_dialog.dart';
import '../widgets/works_grid_view.dart';
import '../widgets/virtualized_sliver_collection.dart';
import '../utils/snackbar_util.dart';
import '../widgets/floating_feed_toolbar.dart';
import '../../l10n/app_localizations.dart';
import '../widgets/download_fab.dart';
import '../models/sort_options.dart';
import '../utils/subtitle_filter.dart';
import '../utils/l10n_extensions.dart';
import '../utils/system_ui_style.dart';
import '../utils/ui_tokens.dart';
import '../widgets/async_state_view.dart';
import '../providers/content_source_provider.dart';
import '../widgets/source_switch_bar.dart';
import 'jasmr_browse_view.dart';

class WorksScreen extends ConsumerStatefulWidget {
  const WorksScreen({super.key});

  @override
  ConsumerState<WorksScreen> createState() => _WorksScreenState();
}

class _WorksScreenState extends ConsumerState<WorksScreen>
    with AutomaticKeepAliveClientMixin {
  // 每个模式一个滚动控制器：切换模式时 AnimatedSwitcher 会让新旧两个列表同时
  // 存在约 250ms，共用一个控制器会同时挂上两个列表，读取 offset/position 时
  // 抛出异常，导致滚动位置恢复失败、快速连点时模式切换不了。
  final Map<DisplayMode, ScrollController> _scrollControllers = {
    for (final mode in DisplayMode.values) mode: ScrollController(),
  };

  // 动画结束前切回某个模式时，该模式的旧列表还在退场，仍挂着它的控制器。
  // 这时给新列表换一个控制器（见 _changeDisplayMode），换下来的控制器放在
  // 这里，等旧列表卸载后再释放。
  final List<ScrollController> _retiredScrollControllers = [];

  // 每个模式在 PageStorage 里各用一个位置（见 _buildLayoutView）：共用一个
  // 位置时各模式会互相覆盖偏移；而 PageStorage 必须保留，因为 MainScreen
  // 横竖屏切换时会重建 WorksScreen，State 中的偏移随之丢失，只能靠
  // PageStorage 恢复。
  static PageStorageKey<String> _pageStorageKeyFor(DisplayMode mode) =>
      PageStorageKey<String>('works_${mode.name}');

  int _slideDirection = 0;
  // 本 State 内切换模式时手动记录的偏移。没有记录的模式（例如 WorksScreen
  // 重建之后）不做跳转，交给 PageStorage 恢复。
  final Map<DisplayMode, double> _scrollPositions = {};

  @override
  bool get wantKeepAlive => true; // 保持状态不被销毁

  @override
  void initState() {
    super.initState();
    // 只在首次加载时获取数据，如果已有数据则不重新加载
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final worksState = ref.read(worksProvider);
      if (worksState.works.isEmpty) {
        ref.read(worksProvider.notifier).loadWorks(refresh: true);
      }
    });
  }

  @override
  void dispose() {
    for (final controller in _scrollControllers.values) {
      controller.dispose();
    }
    for (final controller in _retiredScrollControllers) {
      controller.dispose();
    }
    super.dispose();
  }

  void _showSortDialog(BuildContext context) {
    final displayMode = ref.read(worksProvider).displayMode;
    final isRecommendMode =
        displayMode == DisplayMode.popular ||
        displayMode == DisplayMode.recommended;

    if (isRecommendMode) {
      SnackBarUtil.showInfo(
        context,
        displayMode == DisplayMode.popular
            ? S.of(context).popularNoSort
            : S.of(context).recommendedNoSort,
      );
      return;
    }

    final state = ref.read(worksProvider);
    showDialog(
      context: context,
      builder: (context) => CommonSortDialog(
        currentOption: state.sortOption,
        currentDirection: state.sortDirection,
        availableOptions: SortOrder.values
            .where((option) => option != SortOrder.updatedAt)
            .toList(),
        onSort: (option, direction) {
          ref.read(worksProvider.notifier).setSortOption(option);
          ref.read(worksProvider.notifier).setSortDirection(direction);
        },
        autoClose: true,
      ),
    );
  }

  IconData _getLayoutIcon(LayoutType layoutType) {
    switch (layoutType) {
      case LayoutType.bigGrid:
        return Icons.grid_3x3;
      case LayoutType.smallGrid:
        return Icons.view_list;
      case LayoutType.list:
        return Icons.view_agenda;
    }
  }

  String _getLayoutTooltip(LayoutType layoutType) {
    switch (layoutType) {
      case LayoutType.bigGrid:
        return S.of(context).switchToSmallGrid;
      case LayoutType.smallGrid:
        return S.of(context).switchToList;
      case LayoutType.list:
        return S.of(context).switchToLargeGrid;
    }
  }

  IconData _getSubtitleFilterIcon(int subtitleFilter) {
    final mode = SubtitleFilterMode.fromValue(subtitleFilter);
    return mode == SubtitleFilterMode.withSubtitles
        ? Icons.closed_caption
        : Icons.closed_caption_disabled;
  }

  void _changeDisplayMode(DisplayMode mode) {
    final currentMode = ref.read(worksProvider).displayMode;
    if (currentMode == mode) return;

    final currentController = _scrollControllers[currentMode]!;
    if (currentController.hasClients) {
      _scrollPositions[currentMode] = currentController.offset;
    }

    // 释放旧列表已经卸载的控制器。
    _retiredScrollControllers.removeWhere((controller) {
      if (controller.hasClients) return false;
      controller.dispose();
      return true;
    });
    final targetController = _scrollControllers[mode]!;
    if (targetController.hasClients) {
      // 快速切回时该模式的旧列表还没退场，给新列表换一个控制器，保证每个
      // 控制器只挂一个列表。偏移仍由 PageStorage（按模式区分的 key）和
      // _scrollPositions 恢复，与控制器无关。
      _retiredScrollControllers.add(targetController);
      _scrollControllers[mode] = ScrollController();
    }

    ref.read(worksProvider.notifier).setDisplayMode(mode);
  }

  void _restoreScrollPosition(DisplayMode mode) {
    final targetOffset = _scrollPositions[mode];
    if (targetOffset == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final controller = _scrollControllers[mode]!;
      if (!controller.hasClients) return;
      final maxExtent = controller.position.maxScrollExtent;
      final safeMax = maxExtent.isFinite ? maxExtent : targetOffset;
      final clamped = targetOffset.clamp(0.0, safeMax).toDouble();
      controller.jumpTo(clamped);
    });
  }

  void _handleSwipe(DragEndDetails details) {
    if (details.primaryVelocity == null) return;

    final velocity = details.primaryVelocity!;
    final worksState = ref.read(worksProvider);

    // Sensitivity threshold
    if (velocity.abs() < 500) return;

    if (velocity < 0) {
      // Swipe Left (Next Tab)
      if (worksState.displayMode == DisplayMode.all) {
        _changeDisplayMode(DisplayMode.popular);
      } else if (worksState.displayMode == DisplayMode.popular) {
        _changeDisplayMode(DisplayMode.recommended);
      }
    } else {
      // Swipe Right (Previous Tab)
      if (worksState.displayMode == DisplayMode.recommended) {
        _changeDisplayMode(DisplayMode.popular);
      } else if (worksState.displayMode == DisplayMode.popular) {
        _changeDisplayMode(DisplayMode.all);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    super.build(context); // 必须调用以保持状态
    ref.listen<WorksState>(worksProvider, (previous, next) {
      if (!mounted) return;
      if (previous == null) return;
      if (previous.displayMode == next.displayMode) return;

      final prevIndex = DisplayMode.values.indexOf(previous.displayMode);
      final nextIndex = DisplayMode.values.indexOf(next.displayMode);

      setState(() {
        _slideDirection = nextIndex >= prevIndex ? 1 : -1;
      });

      _restoreScrollPosition(next.displayMode);
    });
    final worksState = ref.watch(worksProvider);
    final isRecommendMode =
        worksState.displayMode == DisplayMode.popular ||
        worksState.displayMode == DisplayMode.recommended;
    final contentSource = ref.watch(contentSourceProvider);

    final horizontalPadding = FloatingToolbarLayout.horizontalPadding(context);
    final topPadding = MediaQuery.paddingOf(context).top;
    final toolbarTop = topPadding + 8 + 42;
    final contentTopPadding = toolbarTop + 56;
    final systemOverlayStyle = transparentSystemBarsForBrightness(
      Theme.of(context).brightness,
    );

    if (contentSource == ContentSource.japaneseAsmr) {
      return AnnotatedRegion(
        value: systemOverlayStyle,
        child: Scaffold(
          body: Stack(
            children: [
              Positioned.fill(
                child: JasmrBrowseView(
                  padding: EdgeInsets.fromLTRB(
                    horizontalPadding,
                    topPadding + 54,
                    horizontalPadding,
                    96,
                  ),
                ),
              ),
              Positioned(
                top: 0,
                left: 0,
                right: 0,
                child: ProgressiveTopScrim(height: topPadding + 58),
              ),
              Positioned(
                top: topPadding + 8,
                left: horizontalPadding,
                right: horizontalPadding,
                child: const SourceSwitchBar(),
              ),
            ],
          ),
        ),
      );
    }

    return AnnotatedRegion(
      value: systemOverlayStyle,
      child: Scaffold(
        floatingActionButton: const DownloadFab(),
        body: Stack(
          children: [
            Positioned.fill(
              child: GestureDetector(
                onHorizontalDragEnd: _handleSwipe,
                child: AnimatedSwitcher(
                  duration: const Duration(milliseconds: 250),
                  switchInCurve: Curves.easeOut,
                  switchOutCurve: Curves.easeIn,
                  transitionBuilder: (child, animation) {
                    final direction = _slideDirection == 0
                        ? 0.0
                        : (_slideDirection > 0 ? 0.12 : -0.12);
                    final offsetAnimation = Tween<Offset>(
                      begin: Offset(direction, 0),
                      end: Offset.zero,
                    ).animate(animation);
                    return FadeTransition(
                      opacity: animation,
                      child: SlideTransition(
                        position: offsetAnimation,
                        child: child,
                      ),
                    );
                  },
                  child: KeyedSubtree(
                    key: ValueKey(worksState.displayMode),
                    child: _buildBody(
                      worksState,
                      EdgeInsets.fromLTRB(
                        horizontalPadding,
                        contentTopPadding,
                        horizontalPadding,
                        horizontalPadding,
                      ),
                    ),
                  ),
                ),
              ),
            ),
            Positioned(
              top: 0,
              left: 0,
              right: 0,
              child: ProgressiveTopScrim(height: topPadding + 114),
            ),
            Positioned(
              top: topPadding + 8,
              left: horizontalPadding,
              right: horizontalPadding,
              child: const SourceSwitchBar(),
            ),
            Positioned(
              top: toolbarTop,
              left: horizontalPadding,
              right: horizontalPadding,
              child: FloatingFeedToolbar(
                collapseModesWhenNeeded: false,
                modeActions: _buildModeActions(context, worksState),
                toolActions: _buildToolActions(
                  context,
                  worksState,
                  isRecommendMode: isRecommendMode,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  List<FloatingFeedModeAction> _buildModeActions(
    BuildContext context,
    WorksState worksState,
  ) {
    return [
      FloatingFeedModeAction(
        icon: Icons.grid_view,
        label: S.of(context).displayModeAll,
        isSelected: worksState.displayMode == DisplayMode.all,
        onPressed: () => _changeDisplayMode(DisplayMode.all),
      ),
      FloatingFeedModeAction(
        icon: Icons.local_fire_department,
        label: S.of(context).displayModePopular,
        isSelected: worksState.displayMode == DisplayMode.popular,
        onPressed: () => _changeDisplayMode(DisplayMode.popular),
      ),
      FloatingFeedModeAction(
        icon: Icons.auto_awesome,
        label: S.of(context).displayModeRecommended,
        isSelected: worksState.displayMode == DisplayMode.recommended,
        onPressed: () => _changeDisplayMode(DisplayMode.recommended),
      ),
    ];
  }

  List<FloatingFeedToolAction> _buildToolActions(
    BuildContext context,
    WorksState worksState, {
    required bool isRecommendMode,
  }) {
    final subtitleMode = SubtitleFilterMode.fromValue(
      worksState.subtitleFilter,
    );
    return [
      FloatingFeedToolAction(
        icon: _getLayoutIcon(worksState.layoutType),
        tooltip: _getLayoutTooltip(worksState.layoutType),
        onPressed: () => ref.read(worksProvider.notifier).toggleLayoutType(),
      ),
      FloatingFeedToolAction(
        icon: _getSubtitleFilterIcon(worksState.subtitleFilter),
        tooltip: subtitleMode.localizedTooltip(context),
        isSelected: subtitleMode.isActive,
        onPressed: () =>
            ref.read(worksProvider.notifier).toggleSubtitleFilter(),
      ),
      FloatingFeedToolAction(
        icon: Icons.sort,
        tooltip: isRecommendMode
            ? S.of(context).recommendedNoSort
            : S.of(context).sort,
        onPressed: isRecommendMode ? null : () => _showSortDialog(context),
      ),
    ];
  }

  Widget _buildBody(WorksState worksState, EdgeInsetsGeometry padding) {
    return _buildLayoutView(worksState, padding);
  }

  Widget _buildLayoutView(WorksState worksState, EdgeInsetsGeometry padding) {
    final notifier = ref.read(worksProvider.notifier);
    return WorksGridView(
      // 新账号的首屏可能与旧账号相同，不能复用旧列表的翻页去重记录。
      key: ValueKey(worksState.sessionRevision),
      works: worksState.works,
      layoutType: worksState.layoutType,
      scrollController: _scrollControllers[worksState.displayMode],
      pageStorageKey: _pageStorageKeyFor(worksState.displayMode),
      padding: padding,
      physics: ScrollOptimization.physics,
      isLoading: worksState.isLoading,
      isRefreshing: worksState.isLoading && worksState.works.isNotEmpty,
      isLoadingMore: worksState.isLoadingMore,
      hasMore: worksState.hasMore,
      error: worksState.error,
      loadMoreError: worksState.loadMoreError,
      onLoadMore: worksState.displayMode == DisplayMode.all
          ? null
          : notifier.loadMore,
      onRetry: notifier.refresh,
      onRefresh: worksState.works.isEmpty ? null : notifier.refresh,
      pagination: worksState.displayMode == DisplayMode.all
          ? VirtualizedPagination(
              currentPage: worksState.currentPage,
              pageSize: worksState.pageSize,
              totalCount: worksState.totalCount,
              hasMore: worksState.hasMore,
              isLoading: worksState.isLoading || worksState.isRefreshing,
              onPreviousPage: notifier.previousPage,
              onNextPage: notifier.nextPage,
              onGoToPage: notifier.goToPage,
              nextPageOnOverscroll: true,
              scrollDuration: const Duration(milliseconds: 500),
              scrollCurve: Curves.easeInOut,
              extraBuilder: worksState.rawWorks.length > worksState.works.length
                  ? (context) => Text(
                      S
                          .of(context)
                          .pageExcludedNWorks(
                            worksState.rawWorks.length -
                                worksState.works.length,
                          ),
                      style: TextStyle(
                        color: Theme.of(context).colorScheme.onSurfaceVariant,
                        fontSize: 12,
                      ),
                    )
                  : null,
            )
          : null,
      showEndMessage:
          worksState.displayMode != DisplayMode.all && worksState.isLastPage,
      loadingBuilder: (context) => AsyncStateView(
        icon: const CircularProgressIndicator(),
        message: Text(S.of(context).loading),
        iconToTitleSpacing: UiSpacing.large,
      ),
      errorBuilder: (context, error, retry) => AsyncStateView(
        icon: Icon(
          Icons.error_outline,
          size: 64,
          color: Theme.of(context).colorScheme.error,
        ),
        title: Text(
          S.of(context).loadFailed,
          style: Theme.of(context).textTheme.titleLarge,
        ),
        message: Text(
          error.toString(),
          style: Theme.of(context).textTheme.bodyMedium?.copyWith(
            color: Theme.of(context).colorScheme.onSurfaceVariant,
          ),
          textAlign: TextAlign.center,
        ),
        action: ElevatedButton.icon(
          onPressed: retry,
          icon: const Icon(Icons.refresh),
          label: Text(S.of(context).retry),
        ),
      ),
      emptyBuilder: (context) => AsyncStateView(
        icon: Icon(
          Icons.audiotrack,
          size: 64,
          color: Theme.of(context).colorScheme.outline,
        ),
        title: Text(
          S.of(context).noWorks,
          style: Theme.of(context).textTheme.titleLarge,
        ),
        message: Text(
          S.of(context).checkNetworkOrRetry,
          style: Theme.of(context).textTheme.bodyMedium?.copyWith(
            color: Theme.of(context).colorScheme.onSurfaceVariant,
          ),
        ),
      ),
      endBuilder: (context) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 24, horizontal: 16),
        child: Column(
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(
                  Icons.check_circle_outline,
                  size: 16,
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
                const SizedBox(width: 8),
                Text(
                  S.of(context).reachedEnd,
                  style: TextStyle(
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                    fontSize: 14,
                  ),
                ),
              ],
            ),
            if (worksState.rawWorks.length > worksState.works.length) ...[
              const SizedBox(height: 8),
              Text(
                S
                    .of(context)
                    .excludedNWorks(
                      worksState.rawWorks.length - worksState.works.length,
                    ),
                style: TextStyle(
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                  fontSize: 12,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
