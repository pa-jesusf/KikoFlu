import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../models/jasmr_work.dart';
import '../providers/jasmr_providers.dart';
import '../utils/snackbar_util.dart';
import '../../l10n/app_localizations.dart';
import 'review_progress_dialog.dart';
import 'add_local_to_playlist_dialog.dart';

/// Japanese ASMR 的本地标记管理器：复用原软件的收藏状态 + 五星评分弹窗，
/// 把结果写入本地 SQLite，并额外提供自定义分类编辑。
class JasmrBookmarkManager {
  final WidgetRef ref;
  final BuildContext context;

  JasmrBookmarkManager({required this.ref, required this.context});

  Future<void> showMarkDialog({
    required JasmrWork work,
    required JasmrUserState? state,
    ValueChanged<JasmrUserState?>? onChanged,
  }) async {
    final s = S.of(context);
    final result = await ReviewProgressDialog.show(
      context: context,
      currentProgress: state?.progress,
      currentRating: state?.rating,
      title: s.markWork,
      onAddToPlaylist: () => AddLocalToPlaylistDialog.show(
        context: context,
        source: 'jasmr',
        refId: work.id,
        title: work.title,
        coverUrl: work.coverUrl,
        payload: work.toJsonString(),
      ),
    );
    if (result == null || !context.mounted) return;

    final db = ref.read(jasmrDatabaseProvider);
    try {
      JasmrUserState updated;
      if (result['progress'] == '__REMOVE__') {
        updated = await db.updateMark(
          work.id,
          clearProgress: true,
          clearRating: true,
          clearCategory: true,
        );
        if (context.mounted) {
          SnackBarUtil.showSuccess(context, s.bookmarkRemoved);
        }
      } else {
        final newProgress = result['progress'] as String?;
        final newRating = result['rating'] as int?;
        updated = await db.updateMark(
          work.id,
          progress: newProgress,
          rating: newRating,
        );
        if (context.mounted) {
          SnackBarUtil.showSuccess(
            context,
            _buildUpdateMessage(
              s,
              newProgress: newProgress,
              newRating: newRating,
            ),
          );
        }
      }
      ref.read(jasmrLocalRevisionProvider.notifier).state++;
      onChanged?.call(updated.hasAnyState ? updated : null);
    } catch (e) {
      if (context.mounted) {
        SnackBarUtil.showError(
          context,
          s.operationFailedWithError(e.toString()),
        );
      }
    }
  }

  Future<void> showCategoryDialog({
    required JasmrWork work,
    required JasmrUserState? state,
    ValueChanged<JasmrUserState?>? onChanged,
  }) async {
    final s = S.of(context);
    final db = ref.read(jasmrDatabaseProvider);
    List<String> suggestions = const [];
    try {
      suggestions = await db.getCategories();
    } catch (_) {
      // 分类建议读取失败不影响编辑。
    }
    if (!context.mounted) return;

    final controller = TextEditingController(text: state?.category ?? '');
    final result = await showDialog<String>(
      context: context,
      builder: (dialogContext) {
        return AlertDialog(
          title: Text(s.jasmrCategory),
          content: SizedBox(
            width: 360,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  TextField(
                    controller: controller,
                    autofocus: true,
                    textInputAction: TextInputAction.done,
                    decoration: InputDecoration(
                      hintText: s.jasmrCategoryHint,
                      border: const OutlineInputBorder(),
                    ),
                    onSubmitted: (value) =>
                        Navigator.of(dialogContext).pop(value.trim()),
                  ),
                  if (suggestions.isNotEmpty) ...[
                    const SizedBox(height: 12),
                    Wrap(
                      spacing: 6,
                      runSpacing: 4,
                      children: suggestions
                          .map(
                            (category) => ActionChip(
                              label: Text(category),
                              onPressed: () {
                                controller.text = category;
                                controller.selection = TextSelection.collapsed(
                                  offset: category.length,
                                );
                              },
                            ),
                          )
                          .toList(),
                    ),
                  ],
                ],
              ),
            ),
          ),
          actions: [
            if ((state?.category ?? '').isNotEmpty)
              TextButton(
                onPressed: () => Navigator.of(dialogContext).pop('__CLEAR__'),
                child: Text(s.remove),
              ),
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: Text(s.cancel),
            ),
            FilledButton(
              onPressed: () =>
                  Navigator.of(dialogContext).pop(controller.text.trim()),
              child: Text(s.confirm),
            ),
          ],
        );
      },
    );
    controller.dispose();
    if (result == null || !context.mounted) return;

    try {
      final JasmrUserState updated;
      if (result == '__CLEAR__') {
        updated = await db.updateMark(work.id, clearCategory: true);
      } else if (result.isEmpty) {
        updated = await db.updateMark(work.id, clearCategory: true);
      } else {
        updated = await db.updateMark(work.id, category: result);
      }
      ref.read(jasmrLocalRevisionProvider.notifier).state++;
      if (context.mounted) {
        SnackBarUtil.showSuccess(context, s.jasmrSaved);
      }
      onChanged?.call(updated.hasAnyState ? updated : null);
    } catch (e) {
      if (context.mounted) {
        SnackBarUtil.showError(
          context,
          s.operationFailedWithError(e.toString()),
        );
      }
    }
  }

  String _buildUpdateMessage(
    S s, {
    required String? newProgress,
    required int? newRating,
  }) {
    if (newProgress != null && newRating != null) {
      final label = ReviewProgressDialog.getProgressLabel(newProgress, context);
      return s.setProgressAndRating(label, newRating);
    }
    if (newProgress != null) {
      final label = ReviewProgressDialog.getProgressLabel(newProgress, context);
      return s.setProgressTo(label);
    }
    if (newRating != null) {
      return s.ratingSetTo(newRating);
    }
    return s.updated;
  }
}
