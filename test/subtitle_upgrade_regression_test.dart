import 'dart:convert';
import 'dart:io' as io;
import 'package:charset/charset.dart';
import 'package:file/file.dart' as f;
import 'package:file/memory.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbk_codec/gbk_codec.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:kikoeru_flutter/src/services/subtitle_database.dart';
import 'package:kikoeru_flutter/src/services/subtitle_library_migrator.dart';
import 'package:kikoeru_flutter/src/services/subtitle_library_storage.dart';
import 'package:kikoeru_flutter/src/services/subtitle_matching.dart';
import 'package:kikoeru_flutter/src/services/subtitle_storage_path_policy.dart';
import 'package:kikoeru_flutter/src/services/subtitle_zip_names.dart';

// Destination-volume lookup is authoritative even when it folds more than
// Dart (APFS can equate ss/ß). Other operations use the normal memory FS.
class _FoldingDestination extends f.ForwardingFileSystem {
  _FoldingDestination(super.delegate);
  @override
  Future<io.FileSystemEntityType> type(
    String path, {
    bool followLinks = true,
  }) async {
    if (path.startsWith('/new/') &&
        path.endsWith('/ß.lrc') &&
        await delegate.file(path.replaceFirst('/ß.lrc', '/ss.lrc')).exists()) {
      return io.FileSystemEntityType.file;
    }
    return super.type(path, followLinks: followLinks);
  }
}

// Both literal names exist even though their underlying file is identical.
class _HardLinks extends f.ForwardingFileSystem {
  _HardLinks(super.delegate);

  @override
  Future<bool> identical(String path1, String path2) async => true;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late MemoryFileSystem fs;
  late Database db;
  late io.Directory databaseDir;
  late SubtitleDatabase library;
  late SubtitleLibraryStorage storage;
  const root = '/library';
  setUp(() async {
    fs = MemoryFileSystem.test();
    databaseDir = await io.Directory.systemTemp.createTemp(
      'subtitle-review-db-',
    );
    db = await databaseFactoryFfi.openDatabase(
      '${databaseDir.path}/index.db',
      options: OpenDatabaseOptions(
        version: SubtitleDatabase.schemaVersion,
        onCreate: SubtitleDatabase.createSchema,
      ),
    );
    library = SubtitleDatabase.fromDatabase(
      db,
      policy: SubtitleStoragePathPolicy.forPlatform('ios'),
    );
    storage = SubtitleLibraryStorage(
      rootPath: root,
      database: library,
      fileSystem: fs,
    );
  });
  tearDown(() async {
    await db.close();
    await databaseDir.delete(recursive: true);
  });

  test(
    'explicit CP437 does not guess UTF8, unmarked UTF8 is a separate choice',
    () {
      final raw = [0xc3, 0xa9, ...ascii.encode('.lrc')];
      expect(
        SubtitleZipNames.decode(
          raw,
          0,
          [],
          legacy: SubtitleZipLegacyEncoding.cp437,
        ),
        cp437.decode(raw),
      );
      expect(
        SubtitleZipNames.decode(
          raw,
          0,
          [],
          legacy: SubtitleZipLegacyEncoding.utf8,
        ),
        'é.lrc',
      );
    },
  );

  test(
    'destination volume alias refuses publication and preserves both sources',
    () async {
      await fs.directory(root).create();
      await fs.file('$root/ss.lrc').writeAsString('first');
      await fs.file('$root/ß.lrc').writeAsString('second');
      final aliasStorage = SubtitleLibraryStorage(
        rootPath: root,
        database: library,
        fileSystem: _FoldingDestination(fs),
      );
      await expectLater(
        aliasStorage.copyTo('/new/library'),
        throwsA(isA<SubtitleStoragePathException>()),
      );
      expect(await fs.file('$root/ss.lrc').readAsString(), 'first');
      expect(await fs.file('$root/ß.lrc').readAsString(), 'second');
      expect(await fs.directory('/new/library').exists(), isFalse);
    },
  );

  test(
    'two hard links keep both directory entries without a pending move',
    () async {
      await fs.directory(root).create();
      await fs.file('$root/é.lrc').writeAsString('same');
      await fs.file('$root/e\u0301.lrc').writeAsString('same');
      final local = SubtitleLibraryStorage(
        rootPath: root,
        database: library,
        fileSystem: _HardLinks(fs),
      );
      await local.initialize();
      expect(await library.getMeta('unicode_repair_pending'), isNull);
      expect(await fs.file('$root/é.lrc').exists(), isTrue);
      expect(await fs.file('$root/e\u0301.lrc').exists(), isTrue);
      expect(await library.getFileCount(), 2);
    },
  );

  test(
    'native dangling proof symlink is never followed',
    () async {
      final localRoot = '${databaseDir.path}/local-library';
      await io.Directory('$localRoot/é').create(recursive: true);
      await io.File('$localRoot/é/a.lrc').writeAsString('subtitle');
      final outside = '${databaseDir.path}/outside-created';
      await io.Link('$localRoot/é/.kikoflu-proof-1').create(outside);
      final local = SubtitleLibraryStorage(
        rootPath: localRoot,
        database: library,
      );
      await local.initialize();
      expect(await io.File(outside).exists(), isFalse);
      expect(
        await io.FileSystemEntity.type(
          '$localRoot/e\u0301/.kikoflu-proof-1',
          followLinks: false,
        ),
        io.FileSystemEntityType.link,
      );
    },
    skip: io.Platform.isWindows
        ? 'Creating Windows symlinks requires a privileged runner'
        : false,
  );

  test('explicit GBK must decode a name that is also valid UTF8 as GBK', () {
    final raw = gbk_bytes.encode('漏.lrc');
    expect(raw, [0xc2, 0xa9, 0x2e, 0x6c, 0x72, 0x63]);
    expect(
      SubtitleZipNames.decode(
        raw,
        0,
        [],
        legacy: SubtitleZipLegacyEncoding.gbk,
      ),
      '漏.lrc',
    );
  });

  test('legacy Windows JSON cache restores record metadata', () async {
    await fs.directory(root).create();
    await fs.directory('$root/已解析/RJ42').create(recursive: true);
    await fs.file('$root/已解析/RJ42/a.lrc').writeAsString('old content');
    await fs
        .file('$root/library_cache.json')
        .writeAsString(
          jsonEncode({
            'fileTree': [
              {
                'type': 'text',
                'title': 'legacy title',
                'path': r'C:\old\subtitle_library\已解析\RJ42\a.lrc',
                'size': 11,
                'modified': '2001-02-03',
              },
            ],
          }),
        );
    await storage.initialize();
    final rows = await db.query('subtitle_files');
    expect(rows, hasLength(1));
    expect(rows.single['file_name'], 'legacy title');
    expect(rows.single['modified_at'], '2001-02-03');
    expect(rows.single['work_id'], 42);
  });

  test('unknown proof marker is never overwritten or deleted', () async {
    await fs.directory('$root/é').create(recursive: true);
    await fs.file('$root/é/a.lrc').writeAsString('subtitle');
    await fs.file('$root/é/.kikoflu-proof-1').writeAsString('user data');
    final migrator = SubtitleLibraryMigrator(
      database: library,
      rootPath: root,
      fileSystem: fs,
    );
    try {
      await migrator.migrate();
    } catch (_) {}
    final files = await fs.directory(root).list(recursive: true).toList();
    final proofFiles = files.where(
      (f) => fs.path.basename(f.path) == '.kikoflu-proof-1',
    );
    expect(proofFiles, hasLength(1));
    expect(await fs.file(proofFiles.single.path).readAsString(), 'user data');
  });

  test(
    'returning to the original download root retains the ability to copy back',
    () async {
      await storage.saveBytes('a.lrc', [1]);
      await storage.copyTo('/new/library');
      final movedStorage = SubtitleLibraryStorage(
        rootPath: '/new/library',
        database: library,
        fileSystem: fs,
      );
      await movedStorage.saveBytes('b.lrc', [2]);
      await movedStorage.copyTo(root);
      expect(await fs.file('$root/已保存/b.lrc').readAsBytes(), [2]);
    },
  );

  test(
    'a newly indexed Apple subtitle still matches its NFC audio title',
    () async {
      await fs.directory('$root/已解析/RJ42').create(recursive: true);
      await fs.file('$root/已解析/RJ42/が.lrc').writeAsString('subtitle');
      expect(SubtitleMatcher.isSubtitleForAudio('が.lrc', 'が.mp3'), isTrue);
      await storage.initialize();
      final record = (await library.getFilesByWorkId(42)).single;
      expect(
        SubtitleMatcher.isSubtitleForAudio(record.fileName, 'が.mp3'),
        isTrue,
      );
    },
  );
}
