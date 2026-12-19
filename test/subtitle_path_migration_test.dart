import 'dart:convert';
import 'dart:typed_data';
import 'dart:io' as io;
import 'package:archive/archive_io.dart';
import 'package:file/memory.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:kikoeru_flutter/src/services/subtitle_database.dart';
import 'package:kikoeru_flutter/src/services/subtitle_library_migrator.dart';
import 'package:kikoeru_flutter/src/services/subtitle_library_storage.dart';
import 'package:kikoeru_flutter/src/services/subtitle_storage_path_policy.dart';
import 'package:kikoeru_flutter/src/services/subtitle_library_import.dart';
import 'package:kikoeru_flutter/src/services/subtitle_zip_names.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late MemoryFileSystem fs;
  late Database db;
  late io.Directory databaseDir;
  late SubtitleDatabase library;
  late SubtitleStoragePathPolicy policy;
  late SubtitleLibraryStorage storage;
  const root = '/library';

  Future<void> open() async {
    db = await databaseFactoryFfi.openDatabase(
      '${databaseDir.path}/index.db',
      options: OpenDatabaseOptions(
        version: SubtitleDatabase.schemaVersion,
        onCreate: SubtitleDatabase.createSchema,
        onUpgrade: SubtitleDatabase.upgradeSchema,
      ),
    );
    library = SubtitleDatabase.fromDatabase(db, policy: policy);
    storage = SubtitleLibraryStorage(
      rootPath: root,
      database: library,
      fileSystem: fs,
    );
  }

  Future<void> file(String relative, String content, {int? id}) async {
    final f = fs.file('$root/$relative');
    await f.parent.create(recursive: true);
    await f.writeAsString(content);
    if (id != null) {
      await db.insert('subtitle_files', {
        'id': id,
        'file_name': '原始显示名 $id',
        'relative_path': relative,
        'category': '已解析',
        'work_id': 123456,
        'file_size': utf8.encode(content).length,
        'created_at': '2020-01-01',
        'modified_at': '2020-01-02',
        'normalized_name': 'match-$id',
      });
    }
  }

  SubtitleLibraryMigrator migrator({SubtitleMigrationCheckpoint? checkpoint}) =>
      SubtitleLibraryMigrator(
        database: library,
        rootPath: root,
        fileSystem: fs,
        onCheckpoint: checkpoint,
      );

  setUp(() async {
    fs = MemoryFileSystem.test();
    policy = SubtitleStoragePathPolicy.forPlatform('ios');
    databaseDir = await io.Directory.systemTemp.createTemp(
      'subtitle-migration-test-',
    );
    await open();
  });
  tearDown(() async {
    await db.close();
    await databaseDir.delete(recursive: true);
  });

  test(
    'refresh keeps legacy work folders in place and ignores nested IDs',
    () async {
      await file('00123456/声.lrc', 'legacy');
      await file('BJ123457/声.lrc', 'legacy');
      await file('已解析/RJ123458/声.lrc', 'current');
      await file('未知作品/合集/声RJ123459.lrc', 'other');
      await storage.initialize();
      expect(await library.getDistinctWorkIds(), {123456, 123457, 123458});
      expect(
        (await library.getFilesByWorkId(123456)).single.relativePath,
        '00123456/声.lrc',
      );
      expect(await fs.file('$root/00123456/声.lrc').readAsString(), 'legacy');
    },
  );

  for (final platform in ['ios', 'macos', 'android', 'windows', 'linux']) {
    test(
      '$platform: nested parents, contents and IDs survive upgrade and rescan',
      () async {
        policy = SubtitleStoragePathPolicy.forPlatform(platform);
        library = SubtitleDatabase.fromDatabase(db, policy: policy);
        const raw = '已解析/RJ123456/が/é/声か\u3099.lrc';
        await file(raw, '[00:01]你好 e\u0301', id: 77);
        await migrator().migrate();
        final normalized = const {'ios', 'macos'}.contains(platform)
            ? '已解析/RJ123456/か\u3099/e\u0301/声か\u3099.lrc'
            : '已解析/RJ123456/が/é/声が.lrc';
        final row = (await db.query('subtitle_files', where: 'id=77')).single;
        expect(row['relative_path'], normalized);
        expect(row['file_name'], '原始显示名 77');
        expect(row['created_at'], '2020-01-01');
        expect(row['modified_at'], '2020-01-02');
        expect(row['normalized_name'], 'match-77');
        expect(row['work_id'], 123456);
        expect(
          await fs.file('$root/$normalized').readAsString(),
          '[00:01]你好 e\u0301',
        );
        await for (final e in fs.directory(root).list(recursive: true)) {
          expect(
            fs.path.basename(e.path),
            policy.normalizeUnicode(fs.path.basename(e.path)),
          );
        }
        expect(
          await library.getMeta('unicode_repair_version'),
          startsWith('1-${policy.unicodeForm.name}-'),
        );
        expect(await db.getVersion(), 2);
        final before = await db.query('subtitle_files');
        await migrator().migrate();
        await migrator().migrate(force: true);
        expect(await db.query('subtitle_files'), before);
      },
    );
  }

  test(
    'v2 upgrade touches only affected rows, never the schema, even on refresh',
    () async {
      await library.setMeta('migration_version', '1');
      await library.setMeta('custom', 'retain');
      await file('已解析/😀%_が/01.lrc', 'repaired', id: 81);
      await file('已解析/😀XXが/01.lrc', 'sibling', id: 82);
      await file('CON/keep:trailing. /Case.lrc', 'foreign', id: 83);
      await file('CON/keep:trailing. /case.lrc', 'different', id: 84);
      await file(r'a:b/é\a.lrc', 'literal', id: 85);
      await db.execute("""
      CREATE TRIGGER untouched BEFORE UPDATE ON subtitle_files
      WHEN OLD.id IN (83,84) BEGIN SELECT RAISE(ABORT, 'unexpected UPDATE'); END
    """);
      await db.execute("""
      CREATE TRIGGER no_delete BEFORE DELETE ON subtitle_files
      BEGIN SELECT RAISE(ABORT, 'unexpected DELETE'); END
    """);
      final schema = await db.rawQuery(
        'SELECT * FROM sqlite_master ORDER BY name',
      );
      final previous = await library.getAllFiles();
      await storage.initialize();
      await storage.rescan();
      expect(await db.getVersion(), 2);
      expect(
        await db.rawQuery('SELECT * FROM sqlite_master ORDER BY name'),
        schema,
      );
      expect(await library.getMeta('custom'), 'retain');
      final rows = await library.getAllFiles();
      expect(rows, hasLength(previous.length));
      for (final before in previous) {
        final after = rows.singleWhere((row) => row['id'] == before['id']);
        final path = policy.normalizeUnicode(before['relative_path'] as String);
        expect(after, {...before, 'relative_path': path});
        expect(await fs.file('$root/$path').exists(), isTrue);
      }
      expect(
        await storage.readBytes('$root/a:b/é\\a.lrc'),
        utf8.encode('literal'),
      );
    },
  );

  for (final platform in ['ios', 'macos', 'android', 'windows', 'linux']) {
    test(
      '$platform repairs only Unicode, refresh and import reuse the same parent',
      () async {
        policy = SubtitleStoragePathPolicy.forPlatform(platform);
        library = SubtitleDatabase.fromDatabase(db, policy: policy);
        storage = SubtitleLibraryStorage(
          rootPath: root,
          database: library,
          fileSystem: fs,
        );
        await library.setMeta('migration_version', '1');
        final decomposed = policy.unicodeForm == SubtitlePathUnicodeForm.nfd;
        final legacy = decomposed ? 'é' : 'e\u0301';
        final canonical = decomposed ? 'e\u0301' : 'é';
        final parent = '已解析/RJ123456/$canonical';
        final original = '已解析/RJ123456/$legacy/$legacy.lrc';
        await file(original, 'old', id: 100);
        final expected = {
          ...(await library.getAllFiles()).single,
          'relative_path': '$parent/$canonical.lrc',
        };
        await storage.initialize();
        await storage.rescan();
        expect(await library.getAllFiles(), [expected]);
        expect(await storage.readBytes('$root/$original'), utf8.encode('old'));
        final dir = fs.directory('/external/RJ123456');
        await fs.directory('${dir.path}/$legacy').create(recursive: true);
        await fs
            .file('${dir.path}/$legacy/new-$legacy.lrc')
            .writeAsString('new');
        await storage.access(() => SubtitleLibraryImport(storage).folder(dir));
        expect(
          await fs.file('$root/$parent/new-$canonical.lrc').readAsString(),
          'new',
        );
        expect(
          await fs.file('$root/$parent/$canonical.lrc').readAsString(),
          'old',
        );
        expect(
          (await library.getAllFiles()).singleWhere((row) => row['id'] == 100),
          expected,
        );
        expect(await library.getMeta('unicode_repair_pending'), isNull);
      },
    );
  }

  for (final platform in ['macos', 'linux']) {
    test(
      '$platform aligns a lone old v2 reference to an already normalized file',
      () async {
        policy = SubtitleStoragePathPolicy.forPlatform(platform);
        library = SubtitleDatabase.fromDatabase(db, policy: policy);
        storage = SubtitleLibraryStorage(
          rootPath: root,
          database: library,
          fileSystem: fs,
        );
        await library.setMeta('migration_version', '1');
        final old = platform == 'linux' ? 'e\u0301/か\u3099.lrc' : 'é/が.lrc';
        final actual = policy.normalizeUnicode(old);
        await file(actual, 'unchanged', id: 71);
        final expected = (await library.getAllFiles()).single;
        await db.update('subtitle_files', {'relative_path': old});
        await storage.initialize();
        expect(await library.getAllFiles(), [expected]);
        await storage.rescan();
        expect(await library.getAllFiles(), [expected]);
        await storage.rename('$root/$actual', 'renamed.lrc');
        expect((await library.getAllFiles()).single['id'], 71);
        await storage.delete('$root/${actual.split('/').first}/renamed.lrc');
        expect(await library.getFileCount(), 0);
      },
    );
  }

  test(
    'a file replacing an old directory keeps other records readable',
    () async {
      await file('a.lrc/old.lrc', 'old', id: 12);
      await fs.directory('$root/a.lrc').delete(recursive: true);
      await file('a.lrc', 'replacement');
      await file('keep.lrc', 'unchanged', id: 13);
      await storage.initialize();
      expect(await storage.existingFile('a.lrc/old.lrc'), isNull);
      expect(
        await storage.readBytes('$root/keep.lrc'),
        utf8.encode('unchanged'),
      );
      expect(await library.getFileCount(), 3);
    },
  );

  test(
    'a conflict does not prevent indexing unrelated files on refresh',
    () async {
      await library.setMeta('migration_version', '1');
      await file('é.lrc', 'nfc', id: 4);
      await file('e\u0301.lrc', 'nfd', id: 5);
      await storage.initialize();
      await file('new.lrc', 'unrelated');
      await storage.rescan();
      expect(await library.containsPath('new.lrc'), isTrue);
      expect(await library.getMeta('unicode_repair_version'), 'checking');
      expect(await library.getMeta('unicode_repair_pending'), isNull);
    },
  );

  test(
    'a pending operation is scoped to its library and cannot consume a foreign file',
    () async {
      await file('が.lrc', 'source', id: 14);
      await expectLater(
        migrator(
          checkpoint: (event) async {
            if (event == 'afterInstall') throw StateError('power loss');
          },
        ).migrate(),
        throwsStateError,
      );
      await fs.directory('/other').create();
      await fs.file('/other/か\u3099.lrc').writeAsString('source');
      final other = SubtitleLibraryStorage(
        rootPath: '/other',
        database: library,
        fileSystem: fs,
      );
      await expectLater(
        other.initialize(),
        throwsA(isA<SubtitleStoragePathException>()),
      );
      expect((await library.getAllFiles()).single['relative_path'], 'が.lrc');
      await fs.file('$root/か\u3099.lrc').writeAsString('changed');
      await expectLater(
        storage.initialize(),
        throwsA(isA<SubtitleStoragePathException>()),
      );
      expect(await library.getMeta('unicode_repair_pending'), isNotNull);
      await fs.file('$root/か\u3099.lrc').writeAsString('source');
      await storage.initialize();
      expect(await library.getMeta('unicode_repair_pending'), isNull);
      expect(
        (await library.getAllFiles()).single['relative_path'],
        'か\u3099.lrc',
      );
    },
  );

  test(
    'unfinished save and ambiguous names leave unrelated files usable',
    () async {
      await file('é.lrc', 'one', id: 1);
      await file('e\u0301.lrc', 'two', id: 2);
      await file('new.lrc', 'interrupted');
      await library.setMeta('path_dirty', '1');
      await storage.initialize();
      expect(
        await storage.readBytes('$root/new.lrc'),
        utf8.encode('interrupted'),
      );
      expect(await library.getMeta('unicode_repair_version'), 'checking');
      expect(await library.getMeta('path_dirty'), '0');
      expect(await library.getFileCount(), 3);
      await storage.delete('$root/é.lrc');
      await expectLater(
        storage.delete('$root/é.lrc'),
        throwsA(isA<SubtitleStoragePathException>()),
      );
      expect(await fs.file('$root/e\u0301.lrc').readAsString(), 'two');
      await storage.rescan();
      expect(
        await library.getMeta('unicode_repair_version'),
        startsWith('1-nfd-'),
      );
    },
  );

  test('missing parents are not substituted when moving or deleting', () async {
    await file('é/a.lrc', 'unique', id: 1);
    await storage.initialize();
    await expectLater(
      storage.rename('$root/é/a.lrc', 'b.lrc'),
      throwsA(isA<SubtitleStoragePathException>()),
    );
    expect(await fs.file('$root/e\u0301/a.lrc').readAsString(), 'unique');
  });

  test(
    'disk ZIP probe accepts CP437 and preserves archive work folder',
    () async {
      final archive = Archive()
        ..addFile(ArchiveFile('Disc 1/x.lrc', 2, [1, 2]));
      final data = Uint8List.fromList(ZipEncoder().encode(archive)!);
      final central = ZipDirectory.read(
        InputStream(data),
      ).centralDirectoryOffset;
      final view = ByteData.sublistView(data);
      for (final start in [6, central + 8]) {
        view.setUint16(
          start,
          view.getUint16(start, Endian.little) & ~0x800,
          Endian.little,
        );
      }
      data[30 + 7] = 0x82;
      data[central + 46 + 7] = 0x82;
      final zip = io.File('${databaseDir.path}/RJ123456.zip');
      await zip.writeAsBytes(data);
      final probe = SubtitleZipInput(zip.path);
      try {
        expect(SubtitleZipNames.needsLegacyChoice(probe), isTrue);
      } finally {
        await probe.close();
      }
      final input = SubtitleZipInput(zip.path);
      final importer = SubtitleLibraryImport(storage);
      try {
        await storage.access(() => importer.zip(input, 'RJ123456'));
      } finally {
        await input.close();
      }
      expect(importer.errors, 0);
      expect(importer.imported, 1);
      expect(
        (await library.getFilesByWorkId(123456)).single.relativePath,
        '已解析/RJ123456/Disc 1/e\u0301.lrc',
      );
    },
  );

  test(
    'recovery never replays an interrupted rename against a retained copy',
    () async {
      await file('a.lrc', 'old', id: 5);
      await storage.copyTo('/copy');
      final moved = SubtitleLibraryMigrator(
        database: library,
        rootPath: '/copy',
        fileSystem: fs,
        onCheckpoint: (at) async {
          if (at == 'planned') throw StateError('power loss');
        },
      );
      await expectLater(moved.relocate('a.lrc', 'b.lrc'), throwsStateError);
      await expectLater(
        storage.initialize(),
        throwsA(isA<SubtitleStoragePathException>()),
      );
      expect(await fs.file('$root/a.lrc').readAsString(), 'old');
      expect(await library.getMeta('unicode_repair_pending'), isNotNull);
      await SubtitleLibraryStorage(
        rootPath: '/copy',
        database: library,
        fileSystem: fs,
      ).initialize();
      expect(await fs.file('/copy/b.lrc').readAsString(), 'old');
      expect(await library.getMeta('unicode_repair_pending'), isNull);
    },
  );

  test(
    'a directory replacing a selected file cannot be deleted recursively',
    () async {
      await file('已保存/a.lrc', 'file', id: 9);
      await storage.initialize();
      await fs.file('$root/已保存/a.lrc').delete();
      await file('已保存/a.lrc/child.lrc', 'keep');
      await expectLater(
        storage.delete('$root/已保存/a.lrc'),
        throwsA(isA<SubtitleStoragePathException>()),
      );
      expect(await fs.file('$root/已保存/a.lrc/child.lrc').readAsString(), 'keep');
      expect(await storage.existingFile('已保存/a.lrc'), isNull);
    },
  );

  test(
    'saving another subtitle with the same title keeps both and prefers newest',
    () async {
      await storage.saveBytes('name.lrc', [1]);
      final latest = await storage.saveBytes('name.lrc', [2]);
      final records = await library.getFilesByCategory('已保存');
      expect(records.length, 2);
      expect(storage.absolute(records.first.relativePath), latest);
      expect(
        await storage.readBytes(storage.absolute(records.last.relativePath)),
        [1],
      );
    },
  );

  test(
    'mixed parent spellings with disjoint children keep both references',
    () async {
      await file('é/old.lrc', 'one', id: 8);
      await file('é/new.lrc', 'two', id: 9);
      await db.update('subtitle_files', {
        'relative_path': 'e\u0301/new.lrc',
      }, where: 'id = 9');
      await storage.initialize();
      expect(
        await library.getMeta('unicode_repair_version'),
        startsWith('1-nfd-'),
      );
      expect(await library.getFileCount(), 2);
      expect(await fs.file('$root/e\u0301/old.lrc').readAsString(), 'one');
      expect(await fs.file('$root/e\u0301/new.lrc').readAsString(), 'two');
    },
  );

  test('v1 duplicate references leave the original database intact', () async {
    final path = '${databaseDir.path}/duplicates.db';
    final old = await databaseFactoryFfi.openDatabase(
      path,
      options: OpenDatabaseOptions(
        version: 1,
        onCreate: (db, _) async {
          await db.execute(
            'CREATE TABLE subtitle_files (id INTEGER PRIMARY KEY, file_name TEXT,'
            'relative_path TEXT, file_path TEXT UNIQUE, category TEXT, work_id INTEGER,'
            'file_size INTEGER, modified_at TEXT, normalized_name TEXT, created_at TEXT)',
          );
          for (final id in [12, 13]) {
            await db.insert('subtitle_files', {
              'id': id,
              'file_name': 'a.lrc',
              'relative_path': 'a.lrc',
              'file_path': '/old-$id/a.lrc',
              'category': '',
            });
          }
        },
      ),
    );
    await old.close();
    await expectLater(
      databaseFactoryFfi.openDatabase(
        path,
        options: OpenDatabaseOptions(
          version: SubtitleDatabase.schemaVersion,
          onUpgrade: SubtitleDatabase.upgradeSchema,
        ),
      ),
      throwsA(isA<DatabaseException>()),
    );
    final original = await databaseFactoryFfi.openDatabase(path);
    try {
      expect(await original.getVersion(), 1);
      expect((await original.query('subtitle_files')).map((r) => r['id']), [
        12,
        13,
      ]);
    } finally {
      await original.close();
    }
  });

  test(
    'Unicode and case collisions retain both files and distinguish records',
    () async {
      await file('é/é.lrc', 'first', id: 1);
      await file('e\u0301/e\u0301.lrc', 'second', id: 2);
      await file('Case.lrc', 'upper', id: 3);
      await file('case.lrc', 'lower', id: 4);
      await migrator().migrate();
      final rows = await db.query('subtitle_files', orderBy: 'id');
      expect(rows.map((r) => r['relative_path']).toSet().length, 4);
      final contents = <String>[];
      for (final row in rows) {
        contents.add(
          await fs.file('$root/${row['relative_path']}').readAsString(),
        );
      }
      expect(contents, ['first', 'second', 'upper', 'lower']);
      expect(
        rows.any((r) => (r['relative_path'] as String).contains('~')),
        isFalse,
      );
      expect(await library.getMeta('unicode_repair_version'), 'checking');
      await storage.rescan();
      expect(library.deferredRepairRoot, isNotNull);
      expect(await db.query('subtitle_files', orderBy: 'id'), rows);
    },
  );

  test(
    'orphan, equivalent DB reference, alias and missing records are preserved',
    () async {
      await file('é/a.lrc', 'existing');
      await file('未收录.lrc', 'unindexed');
      for (final entry in {
        12: 'e\u0301/a.lrc',
        13: 'é/a.lrc',
        14: '不存在.lrc',
        15: '../escape.lrc',
      }.entries) {
        await db.insert('subtitle_files', {
          'id': entry.key,
          'file_name': 'old',
          'relative_path': entry.value,
          'category': 'old',
          'work_id': 42,
        });
      }
      await storage.initialize();
      final rows = await db.query('subtitle_files', orderBy: 'id');
      expect(rows.length, 5);
      expect(rows.take(4).map((r) => r['id']), [12, 13, 14, 15]);
      expect(rows.take(4).map((r) => r['relative_path']), [
        'e\u0301/a.lrc',
        'é/a.lrc',
        '不存在.lrc',
        '../escape.lrc',
      ]);
      expect(await fs.file('$root/é/a.lrc').readAsString(), 'existing');
      expect(await library.getMeta('unicode_repair_version'), 'checking');
      expect(rows.take(4).every((r) => r['work_id'] == 42), isTrue);
    },
  );

  test('resume refuses a replacement directory at the original path', () async {
    await file('é/a.lrc', 'original', id: 8);
    await expectLater(
      migrator(
        checkpoint: (at) async {
          if (at == 'planned') throw StateError('power loss');
        },
      ).migrate(),
      throwsStateError,
    );
    await fs.directory('$root/é').rename('/removed');
    await file('é/a.lrc', 'replacement');
    await db.close();
    await open();
    await expectLater(
      migrator().migrate(),
      throwsA(isA<SubtitleStoragePathException>()),
    );
    expect(await fs.file('$root/é/a.lrc').readAsString(), 'replacement');
    expect(
      (await db.query('subtitle_files')).single['relative_path'],
      'é/a.lrc',
    );
    expect(await library.getMeta('unicode_repair_pending'), isNotNull);
    await fs.directory('$root/é').rename('/other');
    await fs.directory('/removed').rename('$root/é');
    await migrator().migrate();
    expect(await fs.file('$root/e\u0301/a.lrc').readAsString(), 'original');
    expect(await library.getMeta('unicode_repair_pending'), isNull);
  });

  for (final event in [
    'beforeMarker',
    'planned',
    'beforeStage',
    'afterStage',
    'afterInstall',
    'beforeDatabase',
    'insideDatabase',
    'afterDatabase',
  ]) {
    test(
      'resume after process loss at $event with real persisted SQLite journal',
      () async {
        await file('が/é/aé.lrc', 'retained bytes', id: 8);
        var fired = false;
        await expectLater(
          migrator(
            checkpoint: (at) async {
              if (at == event && !fired) {
                fired = true;
                throw StateError('power loss');
              }
            },
          ).migrate(),
          throwsStateError,
        );
        expect(fired, isTrue);
        await db.close();
        await open();
        await migrator().migrate();
        final row = (await db.query('subtitle_files', where: 'id=8')).single;
        expect(
          await fs.file('$root/${row['relative_path']}').readAsString(),
          'retained bytes',
        );
        expect(await library.getMeta('unicode_repair_pending'), isNull);
        expect(
          await library.getMeta('unicode_repair_version'),
          startsWith('1-nfd-'),
        );
        expect(row['relative_path'], 'か\u3099/e\u0301/ae\u0301.lrc');
        expect(row['created_at'], '2020-01-01');
      },
    );
  }

  test(
    'unexpected target after staging is never overwritten, retry can resume',
    () async {
      await file('é.lrc', 'original', id: 9);
      await expectLater(
        migrator(
          checkpoint: (at) async {
            if (at == 'afterStage') throw StateError('crash');
          },
        ).migrate(),
        throwsStateError,
      );
      const target = '$root/e\u0301.lrc';
      await fs.file(target).writeAsString('foreign');
      await expectLater(
        migrator().migrate(),
        throwsA(isA<SubtitleStoragePathException>()),
      );
      expect(await fs.file(target).readAsString(), 'foreign');
      await fs.file(target).rename('$root/foreign.lrc');
      await migrator().migrate();
      expect(await fs.file(target).readAsString(), 'original');
      expect(await fs.file('$root/foreign.lrc').readAsString(), 'foreign');
    },
  );

  test(
    'save, rename, move, read, delete and rescan keep one record identity',
    () async {
      final a = await storage.saveBytes('é が.lrc', [1, 2, 3]);
      final b = await storage.saveBytes('e\u0301 か\u3099.lrc', [4, 5]);
      expect(a, isNot(b));
      final first = (await db.query('subtitle_files', orderBy: 'id')).first;
      await storage.rename(a, '新é.lrc');
      final renamed = policy.absolutePath(root, '已保存/新é.lrc', context: fs.path);
      await fs.directory('$root/target').create();
      await storage.move(renamed, '$root/target');
      final moved = policy.absolutePath(
        root,
        'target/新é.lrc',
        context: fs.path,
      );
      expect(await storage.readBytes(moved), [1, 2, 3]);
      expect(
        (await db.query(
          'subtitle_files',
          where: 'id=?',
          whereArgs: [first['id']],
        )).single['relative_path'],
        policy.normalizeRelativePath('target/新é.lrc'),
      );
      await storage.delete(moved);
      await storage.rescan();
      expect((await library.getAllFiles()).length, 1);
      expect(await storage.readBytes(b), [4, 5]);
    },
  );

  test('directory move resumes with children at the new depth', () async {
    await file('é/a/が.lrc', 'bytes', id: 1);
    await storage.initialize();
    await fs.directory('$root/deep/target').create(recursive: true);
    await storage.move('$root/e\u0301', '$root/deep/target');
    expect(
      await fs.file('$root/deep/target/e\u0301/a/か\u3099.lrc').readAsString(),
      'bytes',
    );
    expect((await db.query('subtitle_files')).single['id'], 1);
  });

  test('parallel saves serialize, stale translation never publishes', () async {
    final paths = await Future.wait(
      List.generate(5, (i) => storage.saveBytes('same.lrc', [i])),
    );
    expect(paths.toSet().length, 5);
    await expectLater(
      storage.saveBytes('stale.lrc', [9], stillCurrent: () => false),
      throwsA(isA<SubtitleWriteCancelled>()),
    );
    expect((await library.getAllFiles()).length, 5);
  });

  test('symlink outside library cannot be read or written through', () async {
    await storage.initialize();
    await fs.directory('/outside').create();
    await fs.file('/outside/a.lrc').writeAsString('secret');
    await fs.link('$root/link').create('/outside');
    await expectLater(
      storage.readBytes('$root/link/a.lrc'),
      throwsA(isA<SubtitleStoragePathException>()),
    );
    await expectLater(
      storage.writeBytes('link', 'b.lrc', [1]),
      throwsA(isA<SubtitleStoragePathException>()),
    );
    expect(await fs.file('/outside/b.lrc').exists(), isFalse);
  });

  test(
    'ZIP import keeps UTF8 names, parent collisions, bytes and rejects traversal',
    () async {
      final zip = Archive();
      for (final entry in {
        'RJ123456/é/a.lrc': 'one',
        'RJ123456/e\u0301/a.lrc': 'two',
        '../escape.lrc': 'bad',
        'RJ123456/が/中文.lrc': 'three',
      }.entries) {
        final bytes = utf8.encode(entry.value);
        zip.addFile(ArchiveFile(entry.key, bytes.length, bytes));
      }
      final importer = SubtitleLibraryImport(storage);
      await storage.access(() async {
        await importer.zip(InputStream(ZipEncoder().encode(zip)!), 'subtitles');
      });
      expect(importer.imported, 3);
      expect(importer.errors, 1);
      final rows = await library.getAllFiles();
      expect(rows.map((r) => r['relative_path']).toSet().length, 3);
      expect(rows.every((r) => r['work_id'] == 123456), isTrue);
      final actual = <String>[];
      for (final row in rows) {
        final relative = row['relative_path'] as String;
        expect(relative, policy.normalizeRelativePath(relative));
        actual.add(await fs.file('$root/$relative').readAsString());
      }
      expect(actual, unorderedEquals(['one', 'two', 'three']));
      expect(await fs.file('/escape.lrc').exists(), isFalse);
    },
  );

  test(
    'folder import handles Unicode, portable escapes and case collision',
    () async {
      final source = fs.directory('/external/RJ123456');
      await source.create(recursive: true);
      for (final name in [
        'é.lrc',
        'e\u0301.lrc',
        'Case.lrc',
        'case.lrc',
        'a:b.lrc',
        '  x  .lrc',
      ]) {
        await fs.file('${source.path}/$name').writeAsString(name);
      }
      final importer = SubtitleLibraryImport(storage);
      await storage.access(() async {
        await importer.folder(source);
      });
      expect(importer.imported, 6);
      expect(importer.errors, 0);
      expect(
        (await library.getAllFiles())
            .map((r) => r['relative_path'])
            .toSet()
            .length,
        6,
      );
      expect(await fs.file('${source.path}/a:b.lrc').readAsString(), 'a:b.lrc');
    },
  );

  for (final version in [1, 2]) {
    test(
      'v$version SQLite upgrade preserves IDs, all metadata and old missing rows',
      () async {
        final path = '${databaseDir.path}/old-$version.db';
        var old = await databaseFactoryFfi.openDatabase(
          path,
          options: OpenDatabaseOptions(
            version: version,
            onCreate: (db, _) async {
              await db.execute(
                'CREATE TABLE subtitle_files ('
                'id INTEGER PRIMARY KEY AUTOINCREMENT, file_name TEXT NOT NULL,'
                'relative_path TEXT NOT NULL ${version == 2 ? 'UNIQUE' : ''},'
                '${version == 1 ? 'file_path TEXT UNIQUE,' : ''}'
                'category TEXT NOT NULL,work_id INTEGER,file_size INTEGER,modified_at TEXT,'
                'normalized_name TEXT,created_at TEXT)',
              );
              await db.execute(
                'CREATE INDEX idx_files_category ON subtitle_files(category)',
              );
              await db.execute(
                'CREATE INDEX idx_files_work_id ON subtitle_files(work_id)',
              );
              await db.execute(
                'CREATE TABLE library_meta (key TEXT PRIMARY KEY,value TEXT)',
              );
            },
          ),
        );
        for (final id in [51, 52]) {
          await old.insert('subtitle_files', {
            'id': id,
            'file_name': '显示标题',
            'relative_path': id == 51 ? 'é/声.lrc' : 'missing.lrc',
            if (version == 1) 'file_path': '/old-sandbox/$id.lrc',
            'category': '自定义',
            'work_id': 456,
            'file_size': 4,
            'modified_at': 'old-modified',
            'normalized_name': 'old-name',
            'created_at': 'old-created',
          });
        }
        await old.insert('library_meta', {'key': 'custom', 'value': 'retain'});
        await old.close();
        old = await databaseFactoryFfi.openDatabase(
          path,
          options: OpenDatabaseOptions(
            version: SubtitleDatabase.schemaVersion,
            onUpgrade: SubtitleDatabase.upgradeSchema,
          ),
        );
        try {
          final upgraded = SubtitleDatabase.fromDatabase(old, policy: policy);
          await file('é/声.lrc', 'data');
          await SubtitleLibraryMigrator(
            database: upgraded,
            rootPath: root,
            fileSystem: fs,
          ).migrate();
          final rows = await old.query('subtitle_files', orderBy: 'id');
          expect(rows.map((r) => r['id']), [51, 52]);
          expect(
            rows.every(
              (r) =>
                  r['file_name'] == '显示标题' &&
                  r['work_id'] == 456 &&
                  r['created_at'] == 'old-created' &&
                  r['normalized_name'] == 'old-name',
            ),
            isTrue,
          );
          expect(await upgraded.getMeta('custom'), 'retain');
          expect(rows.last['relative_path'], 'missing.lrc');
          expect(await old.getVersion(), 2);
          expect(rows.first['relative_path'], 'e\u0301/声.lrc');
          expect(rows.first.keys.toSet(), {
            'id',
            'file_name',
            'relative_path',
            'category',
            'work_id',
            'file_size',
            'modified_at',
            'normalized_name',
            'created_at',
          });
        } finally {
          await old.close();
        }
      },
    );
  }

  test(
    'old JSON cache streams leaves, preserves missing references and original cache',
    () async {
      await file('é/a.lrc', 'data');
      final cache = fs.file('$root/library_cache.json');
      await cache.writeAsString(
        jsonEncode({
          'fileTree': [
            {
              'type': 'folder',
              'title': 'é',
              'children': [
                {
                  'type': 'text',
                  'title': 'a',
                  'path': '/old/Documents/downloads/subtitle_library/é/a.lrc',
                },
                {
                  'type': 'text',
                  'title': 'missing',
                  'path':
                      '/old/Documents/downloads/subtitle_library/é/missing.lrc',
                },
              ],
            },
          ],
        }),
      );
      await storage.initialize();
      expect(await cache.exists(), isTrue);
      final rows = await db.query('subtitle_files');
      expect(rows.length, 2);
      expect(rows.map((r) => r['relative_path']), [
        'e\u0301/a.lrc',
        'e\u0301/missing.lrc',
      ]);
      await storage.initialize();
      expect((await db.query('subtitle_files')).length, 2);
    },
  );

  test(
    'download-root copy is verified, keeps source and refuses an occupied target',
    () async {
      await file('é/a.lrc', 'bytes', id: 1);
      await storage.copyTo('/new/subtitle_library');
      expect(
        await fs.file('/new/subtitle_library/e\u0301/a.lrc').readAsString(),
        'bytes',
      );
      expect(await fs.file('$root/e\u0301/a.lrc').readAsString(), 'bytes');
      await fs.directory('/foreign/subtitle_library').create(recursive: true);
      await expectLater(
        storage.copyTo('/foreign/subtitle_library'),
        throwsA(isA<SubtitleStoragePathException>()),
      );
    },
  );

  test('interrupted publication is indexed on next initialization', () async {
    await storage.initialize();
    await library.setMeta('path_dirty', '1');
    await file('已保存/é.lrc', 'published-before-index');
    await storage.initialize();
    expect(
      (await library.getAllFiles()).single['relative_path'],
      '已保存/e\u0301.lrc',
    );
    expect(await library.getMeta('path_dirty'), '0');
  });

  test(
    'large library crosses SQLite pages without losing paths or metadata',
    () async {
      // Durability is covered by the process-loss tests. About 1,800 fully
      // synced commits here exceed the 30 s timeout on the Windows runner.
      await db.execute('PRAGMA synchronous=OFF');
      await db.rawQuery('PRAGMA journal_mode=MEMORY');
      final batch = db.batch();
      for (var i = 0; i < 600; i++) {
        final relative = '已解析/RJ123456/が/$i-é.lrc';
        await file(relative, 'bytes-$i');
        batch.insert('subtitle_files', {
          'id': i + 1000,
          'file_name': 'title-$i',
          'relative_path': relative,
          'category': '已解析',
          'work_id': 123456,
        });
      }
      await batch.commit(noResult: true);
      await storage.initialize();
      expect(await library.getFileCount(), 600);
      for (final i in [0, 127, 128, 255, 256, 599]) {
        final record = (await db.query(
          'subtitle_files',
          where: 'id=?',
          whereArgs: [i + 1000],
        )).single;
        expect(
          await fs.file('$root/${record['relative_path']}').readAsString(),
          'bytes-$i',
        );
        expect(record['file_name'], 'title-$i');
      }
    },
  );

  test(
    'real local filesystem migrates Apple spelling and preserves bytes',
    () async {
      final localRoot = '${databaseDir.path}/physical-library';
      final source = io.File('$localRoot/é/が.lrc');
      await source.parent.create(recursive: true);
      await source.writeAsString('native filesystem');
      final local = SubtitleLibraryStorage(
        rootPath: localRoot,
        database: library,
      );
      await local.initialize();
      final rows = await library.getAllFiles();
      final relative = rows.single['relative_path'] as String;
      expect(relative, 'e\u0301/か\u3099.lrc');
      expect(
        await io.File('$localRoot/$relative').readAsString(),
        'native filesystem',
      );
      await for (final entry in io.Directory(localRoot).list(recursive: true)) {
        final name = entry.path.split(io.Platform.pathSeparator).last;
        expect(name, policy.normalizeUnicode(name));
      }
    },
  );
}
