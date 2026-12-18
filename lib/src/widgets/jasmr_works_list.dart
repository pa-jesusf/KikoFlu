import 'package:flutter/material.dart';

import '../models/jasmr_work.dart';
import '../services/jasmr_api_service.dart';
import '../services/jasmr_session.dart';
import '../screens/jasmr_verify_screen.dart';
import '../../l10n/app_localizations.dart';
import 'jasmr_work_card.dart';

/// Japanese ASMR 列表视图：下拉刷新、触底加载更多，以及加载/错误/空状态。
class JasmrWorksListView extends StatelessWidget {
  final List<JasmrWork> works;
  final bool isLoading;
  final bool isLoadingMore;
  final String? error;
  final bool hasMore;
  final bool hasSearched;
  final String? emptyMessage;
  final Future<void> Function() onRefresh;
  final VoidCallback onLoadMore;
  final EdgeInsetsGeometry padding;

  const JasmrWorksListView({
    super.key,
    required this.works,
    required this.isLoading,
    required this.isLoadingMore,
    required this.error,
    required this.hasMore,
    required this.onRefresh,
    required this.onLoadMore,
    this.hasSearched = false,
    this.emptyMessage,
    this.padding = EdgeInsets.zero,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final s = S.of(context);

    if (works.isEmpty) {
      return RefreshIndicator(
        onRefresh: onRefresh,
        child: ListView(
          physics: const AlwaysScrollableScrollPhysics(),
          padding: padding,
          children: [
            SizedBox(height: MediaQuery.sizeOf(context).height * 0.16),
            if (isLoading)
              const Center(child: CircularProgressIndicator())
            else if (error != null)
              _buildError(context, error!, retry: onRefresh, theme: theme)
            else
              _buildEmpty(context, theme, hasSearched),
          ],
        ),
      );
    }

    return RefreshIndicator(
      onRefresh: onRefresh,
      child: NotificationListener<ScrollNotification>(
        onNotification: (notification) {
          if (hasMore && !isLoadingMore && !isLoading) {
            final metrics = notification.metrics;
            if (metrics.axis == Axis.vertical &&
                metrics.pixels >= metrics.maxScrollExtent - 320) {
              onLoadMore();
            }
          }
          return false;
        },
        child: ListView.separated(
          physics: const AlwaysScrollableScrollPhysics(),
          padding: padding,
          itemCount: works.length + 1,
          separatorBuilder: (context, index) => const SizedBox(height: 10),
          itemBuilder: (context, index) {
            if (index < works.length) {
              return JasmrWorkCard(work: works[index]);
            }
            return _buildFooter(context, theme, s);
          },
        ),
      ),
    );
  }

  Widget _buildFooter(BuildContext context, ThemeData theme, S s) {
    if (isLoadingMore) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 20),
        child: Center(
          child: SizedBox(
            width: 24,
            height: 24,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
        ),
      );
    }
    if (error != null) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 16),
        child: Column(
          children: [
            Text(
              error!,
              textAlign: TextAlign.center,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.error,
              ),
            ),
            const SizedBox(height: 8),
            OutlinedButton.icon(
              onPressed: onLoadMore,
              icon: const Icon(Icons.refresh, size: 18),
              label: Text(s.retry),
            ),
          ],
        ),
      );
    }
    if (hasMore) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 12),
        child: Center(
          child: OutlinedButton(
            onPressed: onLoadMore,
            child: Text(s.jasmrLoadMore),
          ),
        ),
      );
    }
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 20),
      child: Center(
        child: Text(
          s.reachedEnd,
          style: theme.textTheme.bodySmall?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
      ),
    );
  }

  Widget _buildError(
    BuildContext context,
    String message, {
    required Future<void> Function() retry,
    required ThemeData theme,
  }) {
    final s = S.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 24),
      child: Column(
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
            message,
            textAlign: TextAlign.center,
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 12),
          FilledButton.icon(
            onPressed: () {
              retry();
            },
            icon: const Icon(Icons.refresh),
            label: Text(s.retry),
          ),
          if (message == JasmrApiService.challengeRequiredMessage) ...[
            const SizedBox(height: 8),
            OutlinedButton.icon(
              onPressed: () async {
                await Navigator.of(context).push(
                  MaterialPageRoute(builder: (_) => const JasmrVerifyScreen()),
                );
                if (JasmrSession.hasClearance) {
                  retry();
                }
              },
              icon: const Icon(Icons.verified_user_outlined),
              label: Text(s.jasmrVerify),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildEmpty(BuildContext context, ThemeData theme, bool hasSearched) {
    final s = S.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 24),
      child: Column(
        children: [
          Icon(
            Icons.headphones_outlined,
            size: 56,
            color: theme.colorScheme.outline,
          ),
          const SizedBox(height: 12),
          Text(
            emptyMessage ?? (hasSearched ? s.jasmrNoResults : s.noWorks),
            style: theme.textTheme.titleMedium,
          ),
        ],
      ),
    );
  }
}
