import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../models/jasmr_work.dart';
import '../providers/jasmr_providers.dart';
import '../screens/jasmr_work_detail_screen.dart';
import '../services/jasmr_api_service.dart';
import 'jasmr_bookmark_manager.dart';
import 'review_progress_dialog.dart';

class JasmrWorkCard extends ConsumerWidget {
  final JasmrWork work;
  final VoidCallback? onTap;

  const JasmrWorkCard({super.key, required this.work, this.onTap});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final stateAsync = ref.watch(jasmrWorkStateProvider(work.id));
    final state = stateAsync.hasValue ? stateAsync.value : null;
    final display = stateAsync.hasValue ? work.withState(state) : work;

    Future<void> openDetail() async {
      if (onTap != null) {
        onTap!();
        return;
      }
      await Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) =>
              JasmrWorkDetailScreen(workId: work.id, initialWork: work),
        ),
      );
    }

    Future<void> openMarkDialog() async {
      final manager = JasmrBookmarkManager(ref: ref, context: context);
      await manager.showMarkDialog(work: work, state: state);
    }

    final visibleTags = display.tags.isNotEmpty
        ? display.tags
        : display.categories.where((c) {
            final lower = c.toLowerCase();
            return lower != 'nsfw' && lower != 'requested';
          }).toList();

    return Card(
      margin: EdgeInsets.zero,
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: openDetail,
        onLongPress: openMarkDialog,
        child: Padding(
          padding: const EdgeInsets.all(10),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _buildCover(context),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      display.title,
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.w600,
                        height: 1.3,
                      ),
                    ),
                    if (display.artistLine.isNotEmpty) ...[
                      const SizedBox(height: 4),
                      Text(
                        display.artistLine,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                    if (visibleTags.isNotEmpty) ...[
                      const SizedBox(height: 6),
                      Text(
                        visibleTags.take(3).join(' · '),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: theme.colorScheme.primary,
                        ),
                      ),
                    ],
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 6,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Text(
                          display.displayId,
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                        if (display.releaseDate != null &&
                            display.releaseDate!.isNotEmpty)
                          Text(
                            display.releaseDate!,
                            style: theme.textTheme.labelSmall?.copyWith(
                              color: theme.colorScheme.onSurfaceVariant,
                            ),
                          ),
                        if (display.progress != null)
                          _buildStatusChip(context, display.progress!),
                        if (display.category != null &&
                            display.category!.isNotEmpty)
                          _buildCategoryChip(context, display.category!),
                        if (display.rating != null)
                          _buildStars(context, display.rating!),
                      ],
                    ),
                  ],
                ),
              ),
              if (display.progress != null)
                Padding(
                  padding: const EdgeInsets.only(left: 4),
                  child: Icon(
                    ReviewProgressDialog.getProgressIcon(display.progress),
                    size: 20,
                    color: theme.colorScheme.primary,
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildCover(BuildContext context) {
    final theme = Theme.of(context);
    final coverUrl = work.coverUrl;
    final placeholder = Container(
      width: 92,
      height: 92,
      color: theme.colorScheme.surfaceContainerHighest,
      alignment: Alignment.center,
      child: Icon(Icons.headphones, color: theme.colorScheme.outline),
    );

    return ClipRRect(
      borderRadius: BorderRadius.circular(12),
      child: SizedBox(
        width: 92,
        height: 92,
        child: coverUrl == null || coverUrl.isEmpty
            ? placeholder
            : CachedNetworkImage(
                imageUrl: coverUrl,
                httpHeaders: JasmrApiService.headersForUrl(coverUrl),
                fit: BoxFit.cover,
                placeholder: (context, url) => placeholder,
                errorWidget: (context, url, error) => placeholder,
              ),
      ),
    );
  }

  Widget _buildStatusChip(BuildContext context, String progress) {
    final theme = Theme.of(context);
    final label = ReviewProgressDialog.getProgressLabel(progress, context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: theme.colorScheme.primaryContainer,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Text(
        label,
        style: theme.textTheme.labelSmall?.copyWith(
          color: theme.colorScheme.primary,
        ),
      ),
    );
  }

  Widget _buildCategoryChip(BuildContext context, String category) {
    final theme = Theme.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: theme.colorScheme.secondaryContainer,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Text(
        category,
        style: theme.textTheme.labelSmall?.copyWith(
          color: theme.colorScheme.onSecondaryContainer,
        ),
      ),
    );
  }

  Widget _buildStars(BuildContext context, int rating) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: List.generate(
        5,
        (index) => Icon(
          index < rating ? Icons.star : Icons.star_border,
          size: 14,
          color: Colors.amber,
        ),
      ),
    );
  }
}
