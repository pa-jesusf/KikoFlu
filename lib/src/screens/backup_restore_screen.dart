import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/app_localizations.dart';
import '../providers/jasmr_providers.dart';
import '../providers/local_marks_provider.dart';
import '../services/jasmr_database.dart';
import '../services/local_backup_service.dart';
import '../utils/snackbar_util.dart';
import '../widgets/confirmation_dialog.dart';
import '../widgets/settings_section.dart';

/// 本地数据备份与恢复：把收藏/评分/播放列表等本地数据导出为 zip 文件，
/// 在电脑与手机之间搬运，实现两边数据同步。
class BackupRestoreScreen extends ConsumerStatefulWidget {
  const BackupRestoreScreen({super.key});

  @override
  ConsumerState<BackupRestoreScreen> createState() =>
      _BackupRestoreScreenState();
}

class _BackupRestoreScreenState extends ConsumerState<BackupRestoreScreen> {
  Map<String, int>? _stats;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _loadStats();
  }

  Future<void> _loadStats() async {
    try {
      final stats = await JasmrDatabase.instance.getLocalDataStats();
      if (mounted) setState(() => _stats = stats);
    } catch (_) {
      // 统计失败不影响导出/导入。
    }
  }

  Future<void> _export() async {
    if (_busy) return;
    setState(() => _busy = true);
    final s = S.of(context);
    try {
      final result = await LocalBackupService.exportBackup();
      if (!mounted) return;
      SnackBarUtil.showSuccess(
        context,
        result.shared ? s.backupShared : s.backupExportedTo(result.file.path),
        duration: const Duration(seconds: 6),
      );
    } catch (e) {
      if (mounted) {
        SnackBarUtil.showError(context, s.backupFailed(e.toString()));
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _import() async {
    if (_busy) return;
    final s = S.of(context);
    final confirmed = await showCommonConfirmationDialog(
      context: context,
      title: s.backupImportConfirmTitle,
      content: Text(s.backupImportConfirmMessage),
      confirmLabel: s.confirm,
      cancelLabel: s.cancel,
      variant: ConfirmationDialogVariant.danger,
    );
    if (!confirmed || !mounted) return;

    setState(() => _busy = true);
    try {
      final result = await LocalBackupService.pickAndImportBackup();
      if (result.cancelled) return;
      // 刷新所有依赖本地数据库的界面。
      ref.read(jasmrLocalRevisionProvider.notifier).state++;
      await ref.read(localMarksProvider.notifier).load();
      final stats =
          result.stats ?? await JasmrDatabase.instance.getLocalDataStats();
      if (!mounted) return;
      setState(() => _stats = stats);
      SnackBarUtil.showSuccess(
        context,
        s.backupImportDone(
          stats['marks'] ?? 0,
          stats['jasmr'] ?? 0,
          stats['playlists'] ?? 0,
        ),
        duration: const Duration(seconds: 5),
      );
    } on LocalBackupException catch (e) {
      if (mounted) {
        SnackBarUtil.showError(
          context,
          e.message == '备份文件无效或已损坏'
              ? s.backupImportInvalid
              : s.backupFailed(e.message),
        );
      }
    } catch (e) {
      if (mounted) {
        SnackBarUtil.showError(context, s.backupFailed(e.toString()));
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final s = S.of(context);
    final stats = _stats;

    return SettingsSubpageScaffold(
      title: s.localBackup,
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(4, 0, 4, 12),
            child: Text(
              s.localBackupSubtitle,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ),
          SettingsSectionCard(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Row(
                children: [
                  Icon(Icons.save_alt, color: theme.colorScheme.primary),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      stats == null
                          ? ''
                          : s.backupStats(
                              stats['marks'] ?? 0,
                              stats['jasmr'] ?? 0,
                              stats['playlists'] ?? 0,
                            ),
                      style: theme.textTheme.bodyMedium,
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 16),
          SettingsSectionList(
            children: [
              ListTile(
                leading: const Icon(Icons.upload_file),
                title: Text(s.exportBackup),
                trailing: _busy
                    ? const SizedBox(
                        width: 20,
                        height: 20,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : null,
                onTap: _busy ? null : _export,
              ),
              ListTile(
                leading: const Icon(Icons.download_for_offline_outlined),
                title: Text(s.importBackup),
                onTap: _busy ? null : _import,
              ),
            ],
          ),
          if (Platform.isWindows || Platform.isLinux || Platform.isMacOS)
            Padding(
              padding: const EdgeInsets.fromLTRB(4, 12, 4, 0),
              child: Text(
                '桌面端导出位置：下载文件夹（KikoFlu-backup-日期.zip），导入时选择该 zip 即可。',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ),
        ],
      ),
    );
  }
}
