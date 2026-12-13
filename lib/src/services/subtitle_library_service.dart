import 'dart:async';
import 'dart:io';
import 'package:file_picker/file_picker.dart';
import 'package:path/path.dart' as p;
import 'android_subtitle_directory_picker.dart';
import 'download_path_service.dart';
import 'log_service.dart';
import 'subtitle_database.dart';
import 'subtitle_library_access.dart';
import 'subtitle_library_import.dart';
import 'subtitle_library_rules.dart';
import 'subtitle_library_storage.dart';
import 'subtitle_matching.dart';
import 'subtitle_zip_names.dart';
import 'subtitle_storage_path_policy.dart';

export 'subtitle_library_storage.dart' show SubtitleWriteCancelled;
export 'subtitle_zip_names.dart' show SubtitleZipLegacyEncoding;

/// Serialize library access with path repairs and root selection.
class SubtitleLibraryService {
  static final _log = LogService.instance;
  static const parsedFolderName = SubtitleLibraryRules.parsedFolderName;
  static const unknownFolderName = SubtitleLibraryRules.unknownFolderName;
  static const savedFolderName = SubtitleLibraryRules.savedFolderName;
  static final _extensions = SubtitleLibraryRules.extensions
      .map((ext) => ext.substring(1))
      .toList();
  static const _androidPicker = AndroidSubtitleDirectoryPicker();
  static final _cacheUpdateController = StreamController<void>.broadcast();
  static Stream<void> get onCacheUpdated => _cacheUpdateController.stream;

  static Future<T> withStorage<T>(
    Future<T> Function(SubtitleLibraryStorage storage) action,
  ) => SubtitleLibraryAccess.run(() async {
    final root = await getSubtitleLibraryDirectory();
    final storage = SubtitleLibraryStorage(
      rootPath: root.path,
      database: SubtitleDatabase.instance,
      log: _log.captureOutput,
    );
    return storage.access(() => action(storage));
  });

  static Future<Directory> getSubtitleLibraryDirectory() async {
    final download = await DownloadPathService.getDownloadDirectory();
    if (!await download.exists()) {
      throw const SubtitleStoragePathException('原下载目录不可用');
    }
    return Directory(p.join(download.path, 'subtitle_library')).create();
  }

  static Future<void> ensureInitialized() => withStorage((_) async {});
  static Future<bool> exists() async =>
      (await getSubtitleLibraryDirectory()).exists();

  static (bool, double) checkMatch(String subtitle, String audio) =>
      SubtitleMatcher.check(subtitle, audio).toRecord();
  static bool isSubtitleForAudio(String subtitle, String audio) =>
      SubtitleMatcher.isSubtitleForAudio(subtitle, audio);
  static String removeAudioExtension(String name) =>
      SubtitleMatcher.removeAudioExtension(name);

  static Future<List<String>> getParsedSubtitleFolders() =>
      withStorage((s) => s.database.getParsedFolderNames(parsedFolderName));
  static Future<void> clearCache() => withStorage((s) async {
    await s.rescan();
    _cacheUpdateController.add(null);
  });
  static Future<void> refreshDirectoryCache(String _) => clearCache();
  static Future<
    ({String root, List<Map<String, dynamic>> files, bool conflicts})
  >
  getSubtitleFiles({bool forceRefresh = false}) => withStorage((s) async {
    if (forceRefresh) await s.rescan();
    final rows = await s.database.getAllFiles();
    final visible = <Map<String, dynamic>>[];
    for (final row in rows) {
      final raw = row['relative_path'] as String;
      final path = await s.existingFile(raw);
      if (path == null) continue;
      if (path != s.absolute(raw)) {
        final actual = p.split(p.relative(path, from: s.rootPath)).join('/');
        // Do not display a stale reference a second time under another name.
        if (await s.database.containsPath(actual)) continue;
      }
      visible.add(row);
    }
    return (
      root: s.rootPath,
      files: _buildTreeFromRecords(visible, s.rootPath),
      conflicts: s.database.deferredRepairRoot != null,
    );
  });

  static Future<String> saveSubtitleBytes(
    String name,
    List<int> bytes, {
    bool Function()? stillCurrent,
  }) => withStorage((s) async {
    final path = await s.saveBytes(name, bytes, stillCurrent: stillCurrent);
    _cacheUpdateController.add(null);
    return path;
  });

  /// A picker can point back into the library (including a symlink alias).
  /// Route that export through the same migration/write boundary.
  static Future<String> exportSubtitleBytes(
    String directory,
    String name,
    List<int> bytes,
  ) => SubtitleLibraryAccess.run(() async {
    final realDirectory = await Directory(directory).resolveSymbolicLinks();
    final download = await DownloadPathService.getDownloadDirectory();
    final root = Directory(p.join(download.path, 'subtitle_library'));
    final realRoot = await root.exists()
        ? await root.resolveSymbolicLinks()
        : null;
    if (realRoot != null &&
        (p.equals(realRoot, realDirectory) ||
            p.isWithin(realRoot, realDirectory))) {
      return withStorage((storage) async {
        final raw = p.relative(realDirectory, from: realRoot);
        final parent = raw == '.'
            ? ''
            : await storage.resolve(p.join(storage.rootPath, raw));
        final path = await storage.writeBytes(parent, name, bytes);
        _cacheUpdateController.add(null);
        return path;
      });
    }
    final safe = SubtitleStoragePathPolicy.currentPlatform().normalizeComponent(
      name,
      sanitize: true,
    );
    var output = p.join(realDirectory, safe);
    var counter = 0;
    while (await FileSystemEntity.type(output, followLinks: false) !=
        FileSystemEntityType.notFound) {
      counter++;
      output = p.join(
        realDirectory,
        '${p.basenameWithoutExtension(safe)}_$counter${p.extension(safe)}',
      );
    }
    await File(output).writeAsBytes(bytes, flush: true);
    return output;
  });

  /// Downloaded/local subtitles outside the library retain their existing
  /// audio-download path contract. Only library paths enter this migration.
  static Future<List<int>> readSubtitleBytes(String path) {
    if (!p.split(path).contains('subtitle_library')) {
      return File(path).readAsBytes();
    }
    return SubtitleLibraryAccess.run(() async {
      final root = await getSubtitleLibraryDirectory();
      if (!p.isWithin(root.path, path)) return File(path).readAsBytes();
      return withStorage((s) => s.readBytes(path));
    });
  }

  static Future<bool> _change(
    Future<void> Function(SubtitleLibraryStorage) action,
  ) async {
    try {
      await withStorage(action);
      _cacheUpdateController.add(null);
      return true;
    } catch (e) {
      _log.captureOutput('[SubtitleLibrary] 操作未完成，文件和迁移日志保留: $e');
      return false;
    }
  }

  static Future<bool> delete(String path, {required bool directory}) =>
      _change((s) => s.delete(path, directory: directory));
  static Future<bool> rename(String path, String name) =>
      _change((s) => s.rename(path, name));
  static Future<bool> move(String path, String directory) =>
      _change((s) => s.move(path, directory));

  static Future<List<Map<String, dynamic>>> getSubFolders(String parentPath) =>
      withStorage((s) async {
        final parent = parentPath == s.rootPath
            ? s.rootPath
            : s.absolute(await s.resolve(parentPath));
        final folders = <Map<String, dynamic>>[];
        await for (final entity
            in s.fs.directory(parent).list(followLinks: false)) {
          if (await s.fs.directory(entity.path).exists() &&
              !p.basename(entity.path).startsWith('.kikoflu-') &&
              await s.fs.type(entity.path, followLinks: false) ==
                  FileSystemEntityType.directory) {
            folders.add({'name': p.basename(entity.path), 'path': entity.path});
          }
        }
        folders.sort(
          (a, b) => (a['name'] as String).compareTo(b['name'] as String),
        );
        return folders;
      });
  @Deprecated('Use getSubFolders for lazy loading instead')
  static Future<List<Map<String, dynamic>>> getAvailableFolders() async {
    final root = await getSubtitleLibraryDirectory();
    final folders = <Map<String, dynamic>>[
      {'name': '根目录', 'path': root.path},
    ];
    for (var i = 0; i < folders.length; i++) {
      folders.addAll(await getSubFolders(folders[i]['path'] as String));
    }
    return folders;
  }

  static ImportResult _result(int imported, int errors) =>
      ImportResult(importedCount: imported, errorCount: errors);
  static ImportResult _failure(Object error) {
    _log.captureOutput('[SubtitleLibrary] 导入未完成: $error');
    return const ImportResult(status: SubtitleImportStatus.failed);
  }

  static Future<ImportResult> importSubtitleFile() async {
    try {
      final picked = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: _extensions,
        allowMultiple: true,
      );
      if (picked == null) {
        return const ImportResult(status: SubtitleImportStatus.cancelled);
      }
      return await withStorage((s) async {
        var imported = 0;
        var errors = 0;
        for (final file in picked.files) {
          try {
            if (file.path == null ||
                !_extensions.contains(
                  p.extension(file.name).substring(1).toLowerCase(),
                )) {
              throw const FormatException('不是支持的字幕文件');
            }
            await s.copyFile(
              s.fs.file(file.path!),
              savedFolderName,
              name: file.name,
            );
            imported++;
          } catch (e) {
            errors++;
            if (errors <= 10) _log.captureOutput('[SubtitleLibrary] $e');
          }
        }
        _cacheUpdateController.add(null);
        return _result(imported, errors);
      });
    } catch (e) {
      return _failure(e);
    }
  }

  static Future<ImportResult> importFolder({
    void Function(int)? onProgress,
  }) async {
    AndroidSubtitleDirectorySelection? android;
    try {
      final String? path;
      if (Platform.isAndroid) {
        android = await _androidPicker.pick(allowedExtensions: _extensions);
        path = android?.path;
      } else {
        path = await FilePicker.platform.getDirectoryPath();
      }
      if (path == null) {
        return const ImportResult(status: SubtitleImportStatus.cancelled);
      }
      return await withStorage((s) async {
        final source = await Directory(path!).resolveSymbolicLinks();
        final root = await Directory(s.rootPath).resolveSymbolicLinks();
        if (p.equals(source, root) ||
            p.isWithin(source, root) ||
            p.isWithin(root, source)) {
          return const ImportResult(status: SubtitleImportStatus.invalidSource);
        }
        final importer = SubtitleLibraryImport(s, onProgress: onProgress);
        await importer.folder(s.fs.directory(path));
        _cacheUpdateController.add(null);
        return _result(
          importer.imported,
          importer.errors + (android?.errorCount ?? 0),
        );
      });
    } catch (e) {
      return _failure(e);
    } finally {
      if (android != null) await _androidPicker.release(android.token);
    }
  }

  static Future<ImportResult> importArchive({
    void Function(int)? onProgress,
    Future<SubtitleZipLegacyEncoding?> Function()? selectLegacyEncoding,
  }) async {
    try {
      final picked = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: ['zip'],
      );
      final path = picked?.files.single.path;
      if (path == null) {
        return const ImportResult(status: SubtitleImportStatus.cancelled);
      }
      var legacy = SubtitleZipLegacyEncoding.cp437;
      // Inspect nested ZIPs as well, outside the library lock.
      final probe = SubtitleZipInput(path);
      var needsChoice = false;
      try {
        needsChoice = SubtitleZipNames.needsLegacyChoice(probe);
      } finally {
        await probe.close();
      }
      if (needsChoice && selectLegacyEncoding != null) {
        final chosen = await selectLegacyEncoding();
        if (chosen == null) {
          return const ImportResult(status: SubtitleImportStatus.cancelled);
        }
        legacy = chosen;
      }
      return await withStorage((s) async {
        final importer = SubtitleLibraryImport(s, onProgress: onProgress);
        final stream = SubtitleZipInput(path);
        try {
          await importer.zip(
            stream,
            p.basenameWithoutExtension(path),
            legacy: legacy,
          );
        } finally {
          await stream.close();
        }
        _cacheUpdateController.add(null);
        return _result(importer.imported, importer.errors);
      });
    } catch (e) {
      return _failure(e);
    }
  }

  /// 从数据库记录构建文件树（用于 UI 展示）
  static List<Map<String, dynamic>> _buildTreeFromRecords(
    List<Map<String, dynamic>> records,
    String libraryRootPath,
  ) {
    // 使用嵌套 Map 构建树结构
    final rootChildren = <String, dynamic>{};

    for (final record in records) {
      final relativePath = record['relative_path'] as String;
      final parts = relativePath.split('/');

      Map<String, dynamic> current = rootChildren;
      var currentFullPath = libraryRootPath;

      // 遍历路径的每一级目录
      for (int i = 0; i < parts.length - 1; i++) {
        currentFullPath =
            '$currentFullPath${Platform.pathSeparator}${parts[i]}';
        if (!current.containsKey(parts[i])) {
          current[parts[i]] = <String, dynamic>{
            '_meta': {
              'type': 'folder',
              'title': parts[i],
              'path': currentFullPath,
            },
            '_children': <String, dynamic>{},
          };
        }
        current =
            (current[parts[i]] as Map<String, dynamic>)['_children']
                as Map<String, dynamic>;
      }

      // 添加文件叶节点
      final fileName = parts.last;
      current[fileName] = <String, dynamic>{
        '_meta': {
          'type': 'text',
          'title': fileName,
          'path': '$currentFullPath${Platform.pathSeparator}$fileName',
          'size': record['file_size'] as int?,
          'modified': record['modified_at'] as String?,
        },
      };
    }

    return _convertNodeMapToList(rootChildren);
  }

  /// 将嵌套 Map 转换为 UI 期望的 List 格式
  static List<Map<String, dynamic>> _convertNodeMapToList(
    Map<String, dynamic> nodeMap,
  ) {
    final items = <Map<String, dynamic>>[];

    for (final entry in nodeMap.entries) {
      final node = entry.value as Map<String, dynamic>;
      final meta = node['_meta'] as Map<String, dynamic>;

      if (meta['type'] == 'folder') {
        final childrenMap = node['_children'] as Map<String, dynamic>?;
        if (childrenMap != null && childrenMap.isNotEmpty) {
          final children = _convertNodeMapToList(childrenMap);
          if (children.isNotEmpty) {
            items.add({
              'type': 'folder',
              'title': meta['title'],
              'path': meta['path'],
              'children': children,
            });
          }
        }
      } else {
        items.add(Map<String, dynamic>.from(meta));
      }
    }

    // 排序：文件夹在前，然后按名称排序
    items.sort((a, b) {
      if (a['type'] == 'folder' && b['type'] != 'folder') return -1;
      if (a['type'] != 'folder' && b['type'] == 'folder') return 1;
      return (a['title'] as String).compareTo(b['title'] as String);
    });

    return items;
  }
}

enum SubtitleImportStatus { completed, cancelled, invalidSource, failed }

/// Data only: UI localizes status/counts at display time; logs retain details.
class ImportResult {
  final SubtitleImportStatus status;
  final int importedCount;
  final int errorCount;
  bool get success =>
      status == SubtitleImportStatus.completed && importedCount > 0;

  const ImportResult({
    this.status = SubtitleImportStatus.completed,
    this.importedCount = 0,
    this.errorCount = 0,
  });
}

/// 字幕库统计信息
class LibraryStats {
  final int totalFiles;
  final int totalSize;
  final int folderCount;

  LibraryStats({
    required this.totalFiles,
    required this.totalSize,
    required this.folderCount,
  });

  factory LibraryStats.fromTree(List<Map<String, dynamic>> files) {
    var count = 0;
    var size = 0;
    var folders = 0;
    void visit(List<Map<String, dynamic>> items) {
      for (final item in items) {
        if (item['type'] == 'folder') {
          folders++;
          visit(item['children'] as List<Map<String, dynamic>>);
        } else {
          count++;
          size += item['size'] as int? ?? 0;
        }
      }
    }

    visit(files);
    return LibraryStats(
      totalFiles: count,
      totalSize: size,
      folderCount: folders,
    );
  }

  String get sizeFormatted {
    if (totalSize < 1024) {
      return '$totalSize B';
    } else if (totalSize < 1024 * 1024) {
      return '${(totalSize / 1024).toStringAsFixed(1)} KB';
    } else if (totalSize < 1024 * 1024 * 1024) {
      return '${(totalSize / (1024 * 1024)).toStringAsFixed(1)} MB';
    } else {
      return '${(totalSize / (1024 * 1024 * 1024)).toStringAsFixed(1)} GB';
    }
  }
}
