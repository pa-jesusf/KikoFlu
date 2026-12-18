import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/app_localizations.dart';
import '../providers/auth_provider.dart';
import '../providers/local_marks_provider.dart';
import '../providers/my_reviews_provider.dart';
import '../services/jasmr_api_service.dart';
import '../utils/l10n_extensions.dart';
import '../utils/work_cover_prefetch.dart';
import 'jasmr_work_detail_screen.dart';
import 'work_detail_screen.dart';

/// "我的 → 标记"：完全读取本地数据。
///
/// ASMR.one 的作品只有在点"同步"时才会从服务器拉取，Japanese ASMR 的作品
/// 一直是本地记录，两者都不会因为同步而互相覆盖。
class LocalMarksView extends ConsumerStatefulWidget {
  final double topInset;

  const LocalMarksView({super.key, this.topInset = 0});

  @override
  ConsumerState<LocalMarksView> createState() => _LocalMarksViewState();
}

class _LocalMarksViewState extends ConsumerState<LocalMarksView> {
  MyReviewFilter _filter = MyReviewFilter.all;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final state = ref.read(localMarksProvider);
      if (!state.isLoading) ref.read(localMarksProvider.notifier).load();
    });
  }

  Future<void> _sync() async {
    final notifier = ref.read(localMarksProvider.notifier);
    final count = await notifier.syncAsmrOne();
    if (!mounted) return;
    final error = ref.read(localMarksProvider).error;
    final s = S.of(context);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          error != null ? '${s.syncFailed}: $error' : s.syncDone(count),
        ),
      ),
    );
  }

  String _stateLabel(BuildContext context, String? state) {
    if (state == null || state.isEmpty) return '';
    for (final filter in MyReviewFilter.values) {
      if (filter.value == state) return filter.localizedLabel(context);
    }
    return state;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final s = S.of(context);
    final state = ref.watch(localMarksProvider);
    final entries = state.byState(_filter.value);

    return RefreshIndicator(
      onRefresh: () => ref.read(localMarksProvider.notifier).load(),
      child: CustomScrollView(
        physics: const AlwaysScrollableScrollPhysics(),
        slivers: [
          SliverPadding(
            padding: EdgeInsets.fromLTRB(12, widget.topInset + 52, 12, 0),
            sliver: SliverToBoxAdapter(
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      state.lastSyncAt == null
                          ? s.marksLocalHint
                          : '${s.lastSync}: ${_formatTime(state.lastSyncAt!)}',
                      maxLines: 2,
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  FilledButton.tonalIcon(
                    onPressed: state.isSyncing ? null : _sync,
                    icon: state.isSyncing
                        ? const SizedBox(
                            width: 14,
                            height: 14,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.sync, size: 18),
                    label: Text(s.syncAsmrOne),
                  ),
                ],
              ),
            ),
          ),
          SliverToBoxAdapter(
            child: SizedBox(
              height: 48,
              child: ListView(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(horizontal: 12),
                children: [
                  for (final filter in MyReviewFilter.values)
                    Padding(
                      padding: const EdgeInsets.only(right: 8, top: 10),
                      child: ChoiceChip(
                        label: Text(filter.localizedLabel(context)),
                        selected: _filter == filter,
                        onSelected: (_) => setState(() => _filter = filter),
                      ),
                    ),
                ],
              ),
            ),
          ),
          if (state.isLoading && entries.isEmpty)
            const SliverFillRemaining(
              hasScrollBody: false,
              child: Center(child: CircularProgressIndicator()),
            )
          else if (entries.isEmpty)
            SliverFillRemaining(
              hasScrollBody: false,
              child: Center(
                child: Text(
                  s.marksEmpty,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
            )
          else
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(12, 4, 12, 100),
              sliver: SliverList.builder(
                itemCount: entries.length,
                itemBuilder: (context, index) =>
                    _MarkRow(entry: entries[index], stateLabel: _stateLabel),
              ),
            ),
        ],
      ),
    );
  }

  String _formatTime(DateTime time) {
    final local = time.toLocal();
    String two(int v) => v.toString().padLeft(2, '0');
    return '${local.month}/${local.day} ${two(local.hour)}:${two(local.minute)}';
  }
}

class _MarkRow extends ConsumerWidget {
  final LocalMarkEntry entry;
  final String Function(BuildContext, String?) stateLabel;

  const _MarkRow({required this.entry, required this.stateLabel});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final s = S.of(context);
    final auth = ref.watch(authProvider);

    Widget cover;
    if (entry.work != null && (auth.host ?? '').isNotEmpty) {
      cover = Image(
        image: createWorkCoverImageProvider(
          work: entry.work!,
          host: auth.host ?? '',
          token: auth.token ?? '',
        ),
        width: 56,
        height: 56,
        fit: BoxFit.cover,
      );
    } else if ((entry.coverUrl ?? '').isNotEmpty) {
      cover = CachedNetworkImage(
        imageUrl: entry.coverUrl!,
        httpHeaders: JasmrApiService.headersForUrl(entry.coverUrl),
        width: 56,
        height: 56,
        fit: BoxFit.cover,
      );
    } else {
      cover = Container(
        width: 56,
        height: 56,
        color: theme.colorScheme.surfaceContainerHighest,
        child: Icon(
          Icons.audiotrack,
          color: theme.colorScheme.onSurfaceVariant,
        ),
      );
    }

    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: () {
          if (entry.work != null) {
            Navigator.of(context).push(
              MaterialPageRoute(
                builder: (_) => WorkDetailScreen(work: entry.work!),
              ),
            );
          } else if (entry.jasmr != null) {
            Navigator.of(context).push(
              MaterialPageRoute(
                builder: (_) => JasmrWorkDetailScreen(
                  workId: entry.jasmr!.id,
                  initialWork: entry.jasmr,
                ),
              ),
            );
          }
        },
        child: Padding(
          padding: const EdgeInsets.all(10),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              ClipRRect(borderRadius: BorderRadius.circular(8), child: cover),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      entry.title,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodyMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Row(
                      children: [
                        _SourcePill(
                          label: entry.isAsmr
                              ? s.sourceAsmrOne
                              : s.sourceJapaneseAsmr,
                        ),
                        if ((entry.state ?? '').isNotEmpty) ...[
                          const SizedBox(width: 6),
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              color: theme.colorScheme.secondaryContainer,
                              borderRadius: BorderRadius.circular(6),
                            ),
                            child: Text(
                              stateLabel(context, entry.state),
                              style: theme.textTheme.labelSmall?.copyWith(
                                color: theme.colorScheme.onSecondaryContainer,
                              ),
                            ),
                          ),
                        ],
                        if ((entry.rating ?? 0) > 0) ...[
                          const SizedBox(width: 6),
                          Icon(
                            Icons.star,
                            size: 14,
                            color: theme.colorScheme.tertiary,
                          ),
                          Text(
                            '${entry.rating}',
                            style: theme.textTheme.labelSmall,
                          ),
                        ],
                      ],
                    ),
                    if ((entry.circle ?? '').isNotEmpty ||
                        (entry.cv ?? '').isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.only(top: 4),
                        child: Text(
                          [
                            entry.circle,
                            entry.cv,
                          ].whereType<String>().where((e) => e.isNotEmpty).join(' · '),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _SourcePill extends StatelessWidget {
  final String label;

  const _SourcePill({required this.label});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: theme.colorScheme.primary.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        label,
        style: theme.textTheme.labelSmall?.copyWith(
          color: theme.colorScheme.primary,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }
}