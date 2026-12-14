import 'dart:io';
import 'package:crypto/crypto.dart';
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
    return _migrateFiles(oldDir, Directory(newPath), newPath);
  }

  static Future<MigrationResult> migrateToDefaultPath() =>
      SubtitleLibraryAccess.run(() async {
        final current = await getDownloadDirectory();
        if (!await current.exists()) return _unavailable();
        return _migrateFiles(current, await _getDefaultDownloadDirectory(), null);
      });

  static MigrationResult _unavailable() => MigrationResult(
    success: false,
    message: '原下载目录不可用',
    error: DownloadFolderError.unavailable,
  );

  // 复制、校验并保存新路径后才允许清理源文件。目标已有的作品不合并或覆盖。
  static Future<MigrationResult> _migrateFiles(
    Directory oldDir,
    Directory newDir,
    String? preference,
  ) async {
    final copied = <({File source, File target, FileStat stat})>[];
    final created = <Directory>[];
    final sourceDirs = <Directory>[];
    final previous = getCustomPath();
    var saving = false;
    var libraryCopied = false;
    try {
      if (!await oldDir.exists()) return _unavailable();
      await newDir.create(recursive: true);
      final source = await oldDir.resolveSymbolicLinks();
      final destination = await newDir.resolveSymbolicLinks();
      if (await FileSystemEntity.identical(source, destination)) {
        if (preference == null) {
          await StorageService.saveStringChecked(_customPathKey, null);
        }
        return MigrationResult(success: true, message: '目录未改变，无需迁移');
      }
      if (p.isWithin(source, destination) || p.isWithin(destination, source)) {
        return MigrationResult(
          success: false,
          message: '下载目录重叠',
          error: DownloadFolderError.overlap,
        );
      }

      Future<void> copyDirectory(Directory original, Directory target) async {
        if (await FileSystemEntity.type(target.path, followLinks: false) !=
            FileSystemEntityType.notFound) {
          throw FileSystemException('目标已存在，请选择空目录', target.path);
        }
        await target.create();
        created.add(target);
        sourceDirs.add(original);
        await for (final entry in original.list(followLinks: false)) {
          final path = p.join(target.path, p.basename(entry.path));
          if (entry is Directory) {
            await copyDirectory(entry, Directory(path));
          } else if (entry is File) {
            final stat = await entry.stat();
            final file = await File(path).create(exclusive: true);
            copied.add((source: entry, target: file, stat: stat));
            await entry.openRead().pipe(file.openWrite());
            if (await file.length() != stat.size ||
                await sha256.bind(entry.openRead()).first !=
                    await sha256.bind(file.openRead()).first) {
              throw FileSystemException('下载文件副本校验失败', path);
            }
          } else {
            throw FileSystemException('作品内包含不能安全移动的链接', entry.path);
          }
        }
      }

      await for (final entry in oldDir.list(followLinks: false)) {
        final name = p.basename(entry.path);
        if (LocalWorkMetadataService.parseWorkIdFromName(name) == null) continue;
        if (entry is Link) {
          throw FileSystemException('作品目录是链接，无法确认归属', entry.path);
        }
        if (entry is Directory) {
          await copyDirectory(entry, Directory(p.join(destination, name)));
        }
      }
      final oldLibrary = Directory(p.join(oldDir.path, 'subtitle_library'));
      if (await FileSystemEntity.isLink(oldLibrary.path)) {
        throw FileSystemException('原字幕库是链接，无法确认目录归属', oldLibrary.path);
      }
      if (await oldLibrary.exists()) {
        await SubtitleLibraryService.withStorage((storage) =>
            storage.copyTo(p.join(destination, 'subtitle_library')));
        libraryCopied = true;
      }
      if (previous != getCustomPath() || !await oldDir.exists()) {
        throw StateError('原下载目录已改变');
      }
      saving = true;
      await StorageService.saveStringChecked(_customPathKey, preference);
    } catch (e, stack) {
      _log.error('下载目录迁移失败: $e\n$stack', tag: 'DownloadPath');
      // 保存失败时磁盘上的最终偏好可能未知，保留两份。复制阶段只清理本次新建项。
      if (!saving) {
        for (final entry in <FileSystemEntity>[
          ...copied.map((item) => item.target),
          ...created.reversed,
        ]) {
          try {
            await entry.delete();
          } on FileSystemException catch (error) {
            _log.error('保留未清理副本: $error', tag: 'DownloadPath');
          }
        }
      }
      return MigrationResult(
        success: false,
        message: '迁移失败，原件已保留: $e',
        errorCount: 1,
        error: e,
      );
    }

    // 已切换的目录始终有完整副本。新写入或变化的文件留在原处。
    var errors = 0;
    for (final item in copied) {
      try {
        final stat = await item.source.stat();
        if (stat.modified != item.stat.modified || stat.size != item.stat.size ||
            await item.target.length() != stat.size) {
          errors++;
          continue;
        }
        await item.source.delete();
      } on FileSystemException catch (e) {
        _log.error('原下载文件未清理: $e', tag: 'DownloadPath');
        errors++;
      }
    }
    for (final dir in sourceDirs.reversed) {
      try {
        await dir.delete();
      } on FileSystemException catch (e) {
        _log.error('原目录已保留: $e', tag: 'DownloadPath');
        errors++;
      }
    }
    return MigrationResult(
      success: true,
      message: '迁移完成: ${copied.length} 个文件，$errors 个清理错误',
      fileCount: copied.length,
      errorCount: errors,
      subtitleLibraryRetained: libraryCopied,
    );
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
