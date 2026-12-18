import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../providers/content_source_provider.dart';
import '../../l10n/app_localizations.dart';

/// 主页 / 搜索页顶部的内容源切换：ASMR.one 与 Japanese ASMR。
class SourceSwitchBar extends ConsumerWidget {
  final EdgeInsetsGeometry padding;

  const SourceSwitchBar({super.key, this.padding = EdgeInsets.zero});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final current = ref.watch(contentSourceProvider);
    final theme = Theme.of(context);
    final s = S.of(context);

    Widget buildTab(ContentSource source, String label) {
      final selected = current == source;
      return Expanded(
        child: Material(
          color: selected
              ? theme.colorScheme.primaryContainer
              : Colors.transparent,
          borderRadius: BorderRadius.circular(18),
          child: InkWell(
            borderRadius: BorderRadius.circular(18),
            onTap: () {
              if (current != source) {
                ref.read(contentSourceProvider.notifier).state = source;
              }
            },
            child: Center(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 10),
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.labelLarge?.copyWith(
                    color: selected
                        ? theme.colorScheme.primary
                        : theme.colorScheme.onSurfaceVariant,
                    fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    }

    return Padding(
      padding: padding,
      child: Container(
        height: 36,
        decoration: BoxDecoration(
          color: theme.colorScheme.surfaceContainerHighest.withValues(
            alpha: 0.7,
          ),
          borderRadius: BorderRadius.circular(18),
        ),
        child: Row(
          children: [
            buildTab(ContentSource.asmrOne, s.sourceAsmrOne),
            buildTab(ContentSource.japaneseAsmr, s.sourceJapaneseAsmr),
          ],
        ),
      ),
    );
  }
}
