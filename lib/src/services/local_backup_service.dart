import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:file_picker/file_picker.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import 'jasmr_database.dart';

/// 导出结果：文件本体 + 是否已通过系统分享面板交给用户。
class LocalBackupExportResult {
  final File file;
  final bool shared;
  const LocalBackupExportResult({required this.file, required this.shared});
}

/// 导入结果：恢复后的数据统计。
class LocalBackupImportResult {
  final bool cancelled;
  final Map<String, int>? stats;
  const LocalBackupImportResult({this.cancelled = false, this.stats});
}

class LocalBackupException implements Exception {
  final String message;
  const LocalBackupException(this.message);
  @override
  String toString() => message;
}

/// 本地数据备份/恢复：把 jasmr_local.db（ASMR One 本地标记、Japanese ASMR
/// 本地状态、播放列表本地条目）打包成一个 zip，在电脑与手机之间搬运。
///
/// zip 结构：
/// - manifest.json  导出时间、版本、数据量（仅用于校验和提示）
/// - jasmr_local.db 数据库原文件
class LocalBackupService {
  static const String _dbEntryName = 'jasmr_local.db';
  static const String _manifestName = 'manifest.json';
  static const int _backupVersion = 1;

  static String _timestamp() {
    final now = DateTime.now();
    String two(int n) => n.toString().padLeft(2, '0');
    return '${now.year}${two(now.month)}${two(now.day)}-'
        '${two(now.hour)}${two(now.minute)}${two(now.second)}';
  }

  static bool get _isDesktop =>
      Platform.isWindows || Platform.isLinux || Platform.isMacOS;

  /// 导出本地数据。桌面端保存到「下载」文件夹；手机端保存到应用文档目录，
  /// 并调起系统分享面板（可存到“文件”/iCloud/微信/隔空投送）。
  static Future<LocalBackupExportResult> exportBackup() async {
    final db = await JasmrDatabase.instance.database;
    // 把 WAL 日志合并进主文件，保证拷出来的 db 是完整的。
    try {
      await db.rawQuery('PRAGMA wal_checkpoint(TRUNCATE)');
    } catch (_) {
      // 某些平台不支持该 PRAGMA，忽略继续。
    }
    final stats = await JasmrDatabase.instance.getLocalDataStats();
    final dbPath = await JasmrDatabase.instance.getDatabasePath();
    final dbFile = File(dbPath);
    if (!await dbFile.exists()) {
      throw const LocalBackupException('本地数据库文件不存在');
    }
    final dbBytes = await dbFile.readAsBytes();

    final manifest = jsonEncode({
      'app': 'KikoFlu',
      'version': _backupVersion,
      'exportedAt': DateTime.now().toIso8601String(),
      'platform': Platform.operatingSystem,
      'stats': stats,
    });
    final manifestBytes = Uint8List.fromList(utf8.encode(manifest));

    final archive = Archive();
    archive.addFile(
      ArchiveFile(_manifestName, manifestBytes.length, manifestBytes),
    );
    archive.addFile(
      ArchiveFile(_dbEntryName, dbBytes.length, Uint8List.fromList(dbBytes)),
    );
    final zipBytes = ZipEncoder().encode(archive);
    if (zipBytes == null) {
      throw const LocalBackupException('压缩备份失败');
    }

    final fileName = 'KikoFlu-backup-${_timestamp()}.zip';
    Directory targetDir;
    if (_isDesktop) {
      targetDir =
          await getDownloadsDirectory() ??
          await getApplicationDocumentsDirectory();
    } else {
      targetDir = await getApplicationDocumentsDirectory();
    }
    final file = File(p.join(targetDir.path, fileName));
    await file.writeAsBytes(zipBytes, flush: true);

    var shared = false;
    if (!_isDesktop) {
      try {
        await Share.shareXFiles([
          XFile(file.path, mimeType: 'application/zip'),
        ], subject: 'KikoFlu 本地数据备份');
        shared = true;
      } catch (_) {
        // 分享面板不可用时仍保留文件在应用文档目录。
        shared = false;
      }
    }
    return LocalBackupExportResult(file: file, shared: shared);
  }

  /// 选择备份文件并恢复。调用方需在成功后刷新界面状态。
  static Future<LocalBackupImportResult> pickAndImportBackup() async {
    final picked = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: ['zip'],
    );
    if (picked == null || picked.files.isEmpty) {
      return const LocalBackupImportResult(cancelled: true);
    }
    final pickedFile = picked.files.first;
    Uint8List zipBytes;
    if (pickedFile.bytes != null) {
      zipBytes = pickedFile.bytes!;
    } else if (pickedFile.path != null) {
      zipBytes = await File(pickedFile.path!).readAsBytes();
    } else {
      throw const LocalBackupException('无法读取所选文件');
    }
    final stats = await importFromZipBytes(zipBytes);
    return LocalBackupImportResult(stats: stats);
  }

  /// 从 zip 字节恢复本地数据库（独立出来便于测试/复用）。
  static Future<Map<String, int>> importFromZipBytes(Uint8List zipBytes) async {
    final Archive archive;
    try {
      archive = ZipDecoder().decodeBytes(zipBytes);
    } catch (_) {
      throw const LocalBackupException('备份文件无效或已损坏');
    }
    ArchiveFile? dbEntry;
    for (final entry in archive) {
      if (entry.name == _dbEntryName || entry.name.endsWith('/$_dbEntryName')) {
        dbEntry = entry;
        break;
      }
    }
    if (dbEntry == null) {
      throw const LocalBackupException('备份文件缺少本地数据库');
    }
    final newDbBytes = Uint8List.fromList(dbEntry.content as List<int>);
    // SQLite 文件头校验，防止选错文件。
    const sqliteHeader = 'SQLite format 3';
    if (newDbBytes.length < 16 ||
        String.fromCharCodes(newDbBytes.take(sqliteHeader.length)) !=
            sqliteHeader) {
      throw const LocalBackupException('备份文件无效或已损坏');
    }

    final dbPath = await JasmrDatabase.instance.getDatabasePath();
    final dbFile = File(dbPath);
    // 先留一份当前数据库的副本，恢复失败时回滚。
    File? rollback;
    if (await dbFile.exists()) {
      rollback = File('$dbPath.bak');
      await dbFile.copy(rollback.path);
    }

    await JasmrDatabase.instance.close();
    try {
      await dbFile.writeAsBytes(newDbBytes, flush: true);
      // 旧的 WAL/SHM 属于旧库，必须删掉，否则 SQLite 会拿旧日志回放。
      for (final suffix in const ['-wal', '-shm', '-journal']) {
        final f = File('$dbPath$suffix');
        if (await f.exists()) {
          await f.delete();
        }
      }
      // 重新打开（触发迁移/校验）。
      final db = await JasmrDatabase.instance.database;
      // 简单校验：能查到标记表说明结构正确。
      await db.rawQuery('SELECT COUNT(*) FROM asmr_marks');
      final stats = await JasmrDatabase.instance.getLocalDataStats();
      if (rollback != null && await rollback.exists()) {
        await rollback.delete();
      }
      return stats;
    } catch (e) {
      // 回滚到恢复前的数据库。
      await JasmrDatabase.instance.close();
      if (rollback != null && await rollback.exists()) {
        await rollback.copy(dbPath);
        await rollback.delete();
      }
      await JasmrDatabase.instance.database;
      throw const LocalBackupException('备份文件无效或已损坏');
    }
  }
}
