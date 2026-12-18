import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../models/playlist.dart';
import '../providers/auth_provider.dart';
import '../services/jasmr_database.dart';
import '../utils/snackbar_util.dart';
import '../../l10n/app_localizations.dart';
import 'responsive_dialog.dart';

/// 把 Japanese ASMR（或其他无法写回服务器的作品）加入某个播放列表。
///
/// 条目只存在本地，播放列表同步时不会被服务器数据覆盖。
class AddLocalToPlaylistDialog extends ConsumerStatefulWidget {
  final String source;
  final String refId;
  final String title;
  final String? coverUrl;
  final String? payload;

  const AddLocalToPlaylistDialog({
    super.key,
    required this.source,
    required this.refId,
    required this.title,
    this.coverUrl,
    this.payload,
  });

  static Future<bool?> show({
    required BuildContext context,
    required String source,
    required String refId,
    required String title,
    String? coverUrl,
    String? payload,
  }) {
    return showResponsiveBottomSheet<bool>(
      context: context,
      builder: (context) => AddLocalToPlaylistDialog(
        source: source,
        refId: refId,
        title: title,
        coverUrl: coverUrl,
        payload: payload,
      ),
    );
  }

  @override
  ConsumerState<AddLocalToPlaylistDialog> createState() =>
      _AddLocalToPlaylistDialogState();
}

class _AddLocalToPlaylistDialogState
    extends ConsumerState<AddLocalToPlaylistDialog> {
  bool _loading = true;
  String? _error;
  List<Playlist> _playlists = const [];
  final Set<String> _alreadyIn = {};

  @override
  void initState() {
    super.initState();
    Future.microtask(_load);
  }

  Future<void> _load() async {
    try {
      final api = ref.read(kikoeruApiServiceProvider);
      final all = <Playlist>[];
      var page = 1;
      while (page <= 5) {
        final result = await api.getUserPlaylists(
          page: page,
          pageSize: 96,
          filterBy: 'all',
        );
        final list = (result['playlists'] as List? ?? [])
            .map((item) => Playlist.fromJson(item as Map<String, dynamic>))
            .toList();
        all.addAll(list);
        if (list.length < 96) break;
        page++;
      }
      for (final playlist in all) {
        final items = await JasmrDatabase.instance.getPlaylistItems(
          playlist.id,
        );
        if (items.any(
          (row) =>
              row['source'] == widget.source && row['ref_id'] == widget.refId,
        )) {
          _alreadyIn.add(playlist.id);
        }
      }
      if (!mounted) return;
      setState(() {
        _playlists = all;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.toString();
        _loading = false;
      });
    }
  }

  Future<void> _add(Playlist playlist) async {
    await JasmrDatabase.instance.addPlaylistItem(
      playlistId: playlist.id,
      source: widget.source,
      refId: widget.refId,
      title: widget.title,
      coverUrl: widget.coverUrl,
      payload: widget.payload,
    );
    if (!mounted) return;
    setState(() => _alreadyIn.add(playlist.id));
    SnackBarUtil.showSuccess(context, S.of(context).addedToPlaylist(playlist.name));
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final s = S.of(context);

    return SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          BottomSheetHeader(
            title: s.addToPlaylist,
            subtitle: widget.title,
          ),
          if (_loading)
            const Padding(
              padding: EdgeInsets.all(32),
              child: Center(child: CircularProgressIndicator()),
            )
          else if (_error != null)
            Padding(
              padding: const EdgeInsets.all(24),
              child: Text(
                '$_error',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.error,
                ),
              ),
            )
          else
            Flexible(
              child: ListView.builder(
                shrinkWrap: true,
                itemCount: _playlists.length,
                itemBuilder: (context, index) {
                  final playlist = _playlists[index];
                  final added = _alreadyIn.contains(playlist.id);
                  return ListTile(
                    leading: Icon(
                      added ? Icons.check_circle : Icons.playlist_play,
                      color: added ? theme.colorScheme.primary : null,
                    ),
                    title: Text(
                      playlist.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    subtitle: Text('${playlist.worksCount}'),
                    trailing: IconButton(
                      icon: const Icon(Icons.add),
                      onPressed: added ? null : () => _add(playlist),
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