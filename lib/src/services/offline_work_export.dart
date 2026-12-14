import 'dart:io';
import 'dart:isolate';

import 'package:archive/archive_io.dart';
import 'package:path/path.dart' as p;

/// 在独立目录中创建临时包，分享或复制完成后再清理。
Future<void> exportOfflineWork({
  required Directory work,
  required Directory temporaryRoot,
  required String fileName,
  required Future<void> Function(File archive) deliver,
}) async {
  final folder = await temporaryRoot.createTemp('kikoflu-export-');
  try {
    final output = File(p.join(folder.path, fileName));
    await _encode(work.path, output.path);
    await deliver(output);
  } finally {
    await folder.delete(recursive: true);
  }
}

// 保持 STORE 模式。archive 3.x 的压缩分支会先把整个单文件读入内存。
Future<void> _encode(String source, String output) => Isolate.run(() async {
  final encoder = ZipFileEncoder()..create(output);
  try {
    await for (final entry in Directory(
      source,
    ).list(recursive: true, followLinks: false)) {
      if (entry is! File ||
          entry.path.endsWith('.downloading') ||
          p.equals(entry.path, output)) {
        continue;
      }
      final name = p.split(p.relative(entry.path, from: source)).join('/');
      final input = InputFileStream(entry.path);
      try {
        final file = ArchiveFile.stream(name, input.length, input)
          ..compress = false;
        encoder.addArchiveFile(file);
      } finally {
        await input.close();
      }
    }
  } finally {
    await encoder.close();
  }
});
