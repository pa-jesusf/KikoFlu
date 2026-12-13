import 'dart:async';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../services/subtitle_library_service.dart';
import '../services/log_service.dart';

final subtitleLibraryProvider = StateNotifierProvider<SubtitleLibraryNotifier, Set<int>>((ref) {
  return SubtitleLibraryNotifier();
});

class SubtitleLibraryNotifier extends StateNotifier<Set<int>> {
  StreamSubscription? _subscription;

  SubtitleLibraryNotifier() : super({}) {
    _init();
  }

  void _init() {
    refresh();
    _subscription = SubtitleLibraryService.onCacheUpdated.listen((_) {
      refresh();
    });
  }

  Future<void> refresh() async {
    try {
      final ids = await SubtitleLibraryService.withStorage(
        (storage) => storage.database.getDistinctWorkIds());
      if (mounted) {
        state = ids;
      }
    } catch (e) {
      // A paused migration is not an empty library. Keep the previous state;
      // opening/refreshing the library provides the visible retry/error path.
      LogService.instance.captureOutput('[SubtitleLibrary] 字幕标记暂未刷新: $e');
    }
  }

  @override
  void dispose() {
    _subscription?.cancel();
    super.dispose();
  }
}
