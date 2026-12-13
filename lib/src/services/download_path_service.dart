import 'dart:io';
import 'package:file_picker/file_picker.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';
import 'local_work_metadata_service.dart';
import 'storage_service.dart';
import 'log_service.dart';
import 'subtitle_library_service.dart';
import 'subtitle_library_access.dart';

final _log = LogService.instance;

/// 下载路径管理服务
class DownloadPathService {
  static const String _customPathKey = 'custom_download_path';

  /// 外置卷可能暂时离线。字幕库和目录迁移必须等待原目录恢复。
  static Future<Directory> getDownloadDirectory() async {
    final customPath = getCustomPath();
    if (customPath == null || customPath.isEmpty) {
      return _getDefaultDownloadDirectory();
    }
    return Directory(customPath);
  }

  /// 获取默认下载路径
  static Future<Directory> _getDefaultDownloadDirectory() async {
    final appDir = await getApplicationDocumentsDirectory();
    final downloadDir = Directory(p.join(appDir.path, 'downloads'));
    if (!await downloadDir.exists()) {
      await downloadDir.create(recursive: true);
    }
    return downloadDir;
  }

  /// 获取自定义路径（如果设置了）
  static String? getCustomPath() {
    return StorageService.getString(_customPathKey);
  }

  /// 检查是否设置了自定义路径
  static bool hasCustomPath() {
    final path = StorageService.getString(_customPathKey);
    return path != null && path.isNotEmpty;
  }

  /// 清除自定义路径
  static Future<void> clearCustomPath() async {
    await StorageService.remove(_customPathKey);
  }

  /// 选择自定义下载目录
  /// 返回 null 表示用户取消选择
  /// 返回路径字符串表示成功
  static Future<String?> pickCustomDirectory() async {
    // 根据平台不同处理
    if (Platform.isAndroid) {
      return await _pickDirectoryAndroid();
    } else if (Platform.isIOS) {
      return await _pickDirectoryIOS();
    } else if (Platform.isWindows || Platform.isMacOS || Platform.isLinux) {
      return await _pickDirectoryDesktop();
    }
    return null;
  }

  /// Android 平台选择目录
  static Future<String?> _pickDirectoryAndroid() async {
    // Android 11+ 需要 MANAGE_EXTERNAL_STORAGE 权限
    if (await _requestStoragePermission()) {
      final result = await FilePicker.platform.getDirectoryPath();
      return result;
    }
    return null;
  }

  /// iOS 平台选择目录
  static Future<String?> _pickDirectoryIOS() async {
    // iOS 使用文档选择器
    final result = await FilePicker.platform.getDirectoryPath();
    return result;
  }

  /// 桌面平台（Windows/macOS/Linux）选择目录
  static Future<String?> _pickDirectoryDesktop() async {
    final result = await FilePicker.platform.getDirectoryPath();
    return result;
  }

  /// 请求存储权限（Android）
  static Future<bool> _requestStoragePermission() async {
    if (!Platform.isAndroid) return true;

    // Android 13+ (API 33+) 使用新的权限模型
    if (Platform.version.contains('13') ||
        Platform.version.contains('14') ||
        Platform.version.contains('15')) {
      // Android 13+ 不再需要 MANAGE_EXTERNAL_STORAGE
      // 使用 scoped storage
      return true;
    }

    // Android 11-12 需要 MANAGE_EXTERNAL_STORAGE
    var status = await Permission.manageExternalStorage.status;
    if (!status.isGranted) {
      status = await Permission.manageExternalStorage.request();
    }

    if (!status.isGranted) {
      // 如果没有获得权限，尝试基本的存储权限
      var storageStatus = await Permission.storage.status;
      if (!storageStatus.isGranted) {
        storageStatus = await Permission.storage.request();
      }
      return storageStatus.isGranted;
    }

    return status.isGranted;
  }

  /// 设置自定义下载路径并迁移文件
  /// 返回迁移结果消息
  static Future<MigrationResult> setCustomPath(String newPath) =>
      SubtitleLibraryAccess.run(() => _setCustomPath(newPath));

  static Future<MigrationResult> _setCustomPath(String newPath) async {
    final oldDir = await getDownloadDirectory();
    if (!await oldDir.exists()) return _unavailable();
    final newDir = Directory(newPath);

    // 确保新目录存在
    if (!await newDir.exists()) {
      try {
        await newDir.create(recursive: true);
      } catch (e) {
        return MigrationResult(
          success: false,
          message: '无法创建目录: $e',
        );
      }
    }

    // 如果新旧路径相同，不需要迁移
    if (oldDir.path == newPath) {
      return MigrationResult(
        success: true,
        message: '目录未改变，无需迁移',
      );
    }

    // 执行文件迁移
    final migrationResult = await _migrateFiles(oldDir, newDir);

    if (migrationResult.success) {
      // 保存新路径
      await StorageService.setString(_customPathKey, newPath);
    }

    return migrationResult;
  }

  /// 将下载目录迁移回默认路径
  static Future<MigrationResult> migrateToDefaultPath() =>
      SubtitleLibraryAccess.run(_migrateToDefaultPath);

  static Future<MigrationResult> _migrateToDefaultPath() async {
    final currentDir = await getDownloadDirectory();
    if (!await currentDir.exists()) return _unavailable();
    final defaultDir = await _getDefaultDownloadDirectory();

    if (currentDir.path == defaultDir.path) {
      await clearCustomPath();
      return MigrationResult(
        success: true,
        message: '当前已使用默认路径',
      );
    }

    final result = await _migrateFiles(currentDir, defaultDir);

    if (result.success) {
      await clearCustomPath();
    }

    return result;
  }

  static MigrationResult _unavailable() => MigrationResult(
    success: false,
    message: '原下载目录不可用',
    error: DownloadFolderError.unavailable,
  );

  /// 迁移文件从旧目录到新目录
  /// 只迁移符合下载结构的文件（数字或 RJ 命名的 workId 文件夹）
  /// 保护用户可能存放在下载目录中的其他文件
  static Future<MigrationResult> _migrateFiles(
    Directory oldDir,
    Directory newDir,
  ) async {
    try {
      // 检查旧目录是否存在
      if (!await oldDir.exists()) {
        return _unavailable();
      }

      // A destination inside an old work folder would be copied into
      // itself, then removed when the source work folder is cleaned up.
      final source = await oldDir.resolveSymbolicLinks();
      final destination = await newDir.resolveSymbolicLinks();
      if (await FileSystemEntity.identical(source, destination) ||
          p.isWithin(source, destination) || p.isWithin(destination, source)) {
        return MigrationResult(
          success: false,
          message: '下载目录重叠',
          error: DownloadFolderError.overlap,
        );
      }

      int fileCount = 0;
      int workFolderCount = 0;
      int skippedCount = 0;
      int errorCount = 0;
      final List<String> skippedItems = [];

      // Prepare the subtitle library before touching downloaded works. An
      // unfinished path migration blocks relocation; never copy staged names
      // into a different root or delete a partially copied source library.
      final oldLibrary = Directory(p.join(oldDir.path, 'subtitle_library'));
      if (await oldLibrary.exists()) {
        await SubtitleLibraryService.withStorage((storage) =>
          storage.copyTo(p.join(newDir.path, 'subtitle_library')));
      }

      // 只遍历旧目录的第一层（不递归）
      await for (final entity in oldDir.list(followLinks: false)) {
        if (entity is Directory) {
          // 获取文件夹名称
          final folderName = entity.path.split(Platform.pathSeparator).last;
          if (folderName == 'subtitle_library') continue;
          final workId = LocalWorkMetadataService.parseWorkIdFromName(
            folderName,
          );

          // 字幕库已单独处理，这里仅迁移作品文件夹。
          if (workId != null) {
            try {
              final before = errorCount;
              final newWorkDir = Directory(p.join(newDir.path, folderName));
              await newWorkDir.create(recursive: true);

              // 递归复制该作品文件夹的所有内容
              int folderFileCount = 0;
              await for (final fileEntity
                  in entity.list(recursive: true, followLinks: false)) {
                try {
                  final relativePath =
                      fileEntity.path.substring(entity.path.length + 1);
                  final newPath = p.join(newWorkDir.path, relativePath);

                  if (fileEntity is File) {
                    final newFile = File(newPath);
                    await newFile.parent.create(recursive: true);
                    await fileEntity.copy(newPath);
                    folderFileCount++;
                  } else if (fileEntity is Directory) {
                    await Directory(newPath).create(recursive: true);
                  }
                } catch (e) {
                  _log.error('复制文件失败: ${fileEntity.path}, 错误: $e',
                      tag: 'DownloadPath');
                  errorCount++;
                }
              }

              fileCount += folderFileCount;
              if (errorCount != before) continue;
              workFolderCount++;
              _log.info('已迁移作品文件夹 $folderName: $folderFileCount 个文件',
                  tag: 'DownloadPath');

              // 迁移成功后删除原文件夹
              try {
                await entity.delete(recursive: true);
              } catch (e) {
                _log.error('删除原文件夹失败: $folderName, 错误: $e',
                    tag: 'DownloadPath');
                errorCount++;
              }
            } catch (e) {
              _log.error('迁移文件夹失败: $folderName, 错误: $e', tag: 'DownloadPath');
              errorCount++;
            }
          } else {
            // 跳过非作品命名且不是字幕库的文件夹（可能是用户的其他文件）
            skippedCount++;
            skippedItems.add(folderName);
            _log.debug('跳过文件夹: $folderName', tag: 'DownloadPath');
          }
        } else if (entity is File) {
          // 跳过下载目录根目录下的文件（可能是用户的其他文件）
          final fileName = entity.path.split(Platform.pathSeparator).last;
          skippedCount++;
          skippedItems.add(fileName);
          _log.debug('跳过根目录文件: $fileName', tag: 'DownloadPath');
        }
      }

      // 检查旧目录是否为空，只有为空时才删除
      bool isOldDirEmpty = true;
      try {
        final remainingEntities = await oldDir.list().toList();
        isOldDirEmpty = remainingEntities.isEmpty;

        if (isOldDirEmpty) {
          try {
            await oldDir.delete(recursive: false);
            _log.info('已删除空的旧目录', tag: 'DownloadPath');
          } catch (e) {
            _log.error('删除空目录失败: $e', tag: 'DownloadPath');
            // 不影响迁移结果
          }
        } else {
          _log.info('旧目录中还有 ${remainingEntities.length} 个项目，保留目录',
              tag: 'DownloadPath');
        }
      } catch (e) {
        _log.error('检查旧目录是否为空时出错: $e', tag: 'DownloadPath');
      }

      String resultMessage = '迁移完成: $workFolderCount 个作品文件夹, $fileCount 个文件';
      if (await oldLibrary.exists()) {
        resultMessage += '\n字幕库已复制并校验，原字幕库保留用于恢复';
      }
      if (skippedCount > 0) {
        resultMessage += '\n跳过 $skippedCount 个非下载项目（已保留）';
        if (skippedItems.length <= 5) {
          resultMessage += ': ${skippedItems.join(", ")}';
        }
      }
      if (errorCount > 0) {
        resultMessage += '\n$errorCount 个错误';
      }
      if (!isOldDirEmpty) {
        resultMessage += '\n原目录保留（包含其他文件）';
      }

      return MigrationResult(
        success: true,
        message: resultMessage,
        fileCount: fileCount,
        errorCount: errorCount,
        subtitleLibraryRetained: await oldLibrary.exists(),
      );
    } catch (e) {
      return MigrationResult(
        success: false,
        message: '迁移失败: $e',
        error: e,
      );
    }
  }

  /// 检查平台是否支持自定义路径
  static bool isPlatformSupported() {
    // iOS 在沙盒限制下不建议支持自定义路径
    // 但可以通过文档选择器访问
    return Platform.isWindows ||
        Platform.isMacOS ||
        Platform.isAndroid ||
        Platform.isLinux;
  }

  /// 获取平台友好的提示信息
  static String getPlatformHint() {
    if (Platform.isAndroid) {
      return 'Android: 将使用系统文件选择器，可能需要存储权限';
    } else if (Platform.isIOS) {
      return 'iOS: 受系统限制，使用默认路径，可使用系统默认文件浏览器查看';
    } else if (Platform.isWindows) {
      return 'Windows: 可选择任意可访问的目录';
    } else if (Platform.isMacOS) {
      return 'macOS: 可选择任意可访问的目录';
    }
    return '选择一个用于保存下载文件的目录';
  }
}

enum DownloadFolderError { unavailable, overlap }

/// 迁移结果
class MigrationResult {
  final bool success;
  final String message;
  final int fileCount;
  final int errorCount;
  final bool subtitleLibraryRetained;
  final Object? error;

  MigrationResult({
    required this.success,
    required this.message,
    this.fileCount = 0,
    this.errorCount = 0,
    this.subtitleLibraryRetained = false,
    this.error,
  });
}
