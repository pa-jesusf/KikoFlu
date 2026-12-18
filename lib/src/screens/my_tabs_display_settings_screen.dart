import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/app_localizations.dart';
import '../providers/my_tabs_display_provider.dart';
import '../providers/auth_provider.dart';
import '../utils/server_utils.dart';
import '../widgets/settings_section.dart';

/// "我的"页面标签页设置：每一项都可以自由开关，并可以拖动手柄排序。
class MyTabsDisplaySettingsScreen extends ConsumerWidget {
  const MyTabsDisplaySettingsScreen({super.key});

  Future<void> _resetToDefault(BuildContext context, WidgetRef ref) async {
    await confirmAndRestoreSettingsDefaults(
      context: context,
      restore: ref.read(myTabsDisplayProvider.notifier).resetToDefault,
    );
  }

  IconData _iconFor(MyTabKind kind) {
    switch (kind) {
      case MyTabKind.onlineMarks:
        return Icons.bookmark;
      case MyTabKind.playlists:
        return Icons.playlist_play;
      case MyTabKind.downloads:
        return Icons.download_done;
      case MyTabKind.subtitleLibrary:
        return Icons.subtitles;
      case MyTabKind.jasmrLibrary:
        return Icons.library_music_outlined;
    }
  }

  String _titleFor(BuildContext context, MyTabKind kind) {
    final s = S.of(context);
    switch (kind) {
      case MyTabKind.onlineMarks:
        return s.onlineMarks;
      case MyTabKind.playlists:
        return s.playlists;
      case MyTabKind.downloads:
        return s.downloaded;
      case MyTabKind.subtitleLibrary:
        return s.subtitleLibrary;
      case MyTabKind.jasmrLibrary:
        return s.jasmrLibrary;
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final settings = ref.watch(myTabsDisplayProvider);
    final notifier = ref.read(myTabsDisplayProvider.notifier);
    final authState = ref.watch(authProvider);
    final isOfficialServer = ServerUtils.isOfficialServer(authState.host);
    final theme = Theme.of(context);

    final kinds = settings.order
        .where(
          (kind) => kind != MyTabKind.playlists || isOfficialServer,
        )
        .toList(growable: false);

    return SettingsSubpageScaffold(
      title: S.of(context).myTabsDisplaySettings,
      onRestoreDefaults: () => _resetToDefault(context, ref),
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 16, 20, 8),
            child: Text(
              S.of(context).myTabsOrderHint,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ),
          Expanded(
            child: ReorderableListView.builder(
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 24),
              buildDefaultDragHandles: false,
              itemCount: kinds.length,
              onReorder: notifier.reorder,
              itemBuilder: (context, index) {
                final kind = kinds[index];
                final enabled = settings.isEnabled(kind);
                return Card(
                  key: ValueKey(kind),
                  margin: const EdgeInsets.only(bottom: 8),
                  child: ListTile(
                    leading: Icon(
                      _iconFor(kind),
                      color: enabled
                          ? theme.colorScheme.primary
                          : theme.colorScheme.onSurfaceVariant,
                    ),
                    title: Text(_titleFor(context, kind)),
                    trailing: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Switch(
                          value: enabled,
                          onChanged: (value) =>
                              notifier.setEnabled(kind, value),
                        ),
                        ReorderableDragStartListener(
                          index: index,
                          child: const Padding(
                            padding: EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 12,
                            ),
                            child: Icon(Icons.drag_handle),
                          ),
                        ),
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}