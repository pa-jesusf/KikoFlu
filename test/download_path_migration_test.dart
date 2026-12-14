import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:kikoeru_flutter/src/services/storage_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:kikoeru_flutter/src/services/download_path_service.dart';
import 'package:path/path.dart' as p;

// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

class _RejectWrite extends InMemorySharedPreferencesStore {
  _RejectWrite(String path)
    : super.withData({'flutter.custom_download_path': path});

  @override
  Future<bool> setValue(String valueType, String key, Object value) async =>
      false;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('kikoflu_migration_');
    Hive.init(p.join(root.path, 'hive'));
    SharedPreferences.setMockInitialValues({
      'custom_download_path': p.join(root.path, 'old'),
    });
    await StorageService.init();
  });

  tearDown(() async {
    await Hive.close();
    if (await root.exists()) {
      if (!Platform.isWindows) {
        await Process.run('chmod', ['-R', 'u+rwx', root.path]);
      }
      await root.delete(recursive: true);
    }
  });

  Future<File> writeFile(String relative, String content) async {
    final file = File(p.join(root.path, relative));
    await file.parent.create(recursive: true);
    return file.writeAsString(content);
  }

  test('moves work folders and removes the originals', () async {
    await writeFile('old/RJ01234567/01.mp3', 'a');
    await writeFile('old/RJ01234567/sub/02.mp3', 'b');
    final oldDir = Directory(p.join(root.path, 'old'));
    final newDir = Directory(p.join(root.path, 'new'))..createSync();

    final result = await DownloadPathService.setCustomPath(newDir.path);

    expect(result.success, isTrue);
    expect(result.errorCount, 0);
    expect(
      File(p.join(newDir.path, 'RJ01234567/sub/02.mp3')).readAsStringSync(),
      'b',
    );
    expect(Directory(p.join(oldDir.path, 'RJ01234567')).existsSync(), isFalse);
    expect(DownloadPathService.getCustomPath(), newDir.path);
  });

  test(
    'a rejected preference write keeps originals and the old root',
    () async {
      final file = await writeFile('old/123456/a.wav', 'original');
      final old = file.parent.parent.path;
      SharedPreferencesStorePlatform.instance = _RejectWrite(old);
      final result = await DownloadPathService.setCustomPath(
        p.join(root.path, 'new'),
      );
      expect(result.success, isFalse);
      expect(await file.readAsString(), 'original');
      expect(DownloadPathService.getCustomPath(), old);
    },
  );

  test(
    'a conflicting second work preserves both originals and the target',
    () async {
      final first = await writeFile('old/123456/a.wav', 'a');
      final second = await writeFile('old/234567/a.wav', 'b');
      final existing = await writeFile('new/234567/a.wav', 'keep');
      final result = await DownloadPathService.setCustomPath(
        p.join(root.path, 'new'),
      );
      expect(result.success, isFalse);
      expect(DownloadPathService.getCustomPath(), p.join(root.path, 'old'));
      expect(await first.readAsString(), 'a');
      expect(await second.readAsString(), 'b');
      expect(await existing.readAsString(), 'keep');
      expect(
        await Directory(p.join(root.path, 'new/123456')).exists(),
        isFalse,
      );
    },
  );

  test('a linked work prevents switching the root', () async {
    final data = await writeFile('external/track.wav', 'original');
    final old = await Directory(p.join(root.path, 'old')).create();
    await Link(p.join(old.path, 'RJ01234567')).create(data.parent.path);
    final result = await DownloadPathService.setCustomPath(p.join(root.path, 'new'));
    expect(result.success, isFalse);
    expect(DownloadPathService.getCustomPath(), old.path);
    expect(await data.readAsString(), 'original');
  }, skip: Platform.isWindows);

  test(
    'an alias of the current directory leaves the work unchanged',
    () async {
      final file = await writeFile('old/123456/a.wav', 'a');
      final alias = await Link(
        p.join(root.path, 'alias'),
      ).create(file.parent.parent.path);
      final result = await DownloadPathService.setCustomPath(alias.path);
      expect(result.success, isTrue);
      expect(await file.readAsString(), 'a');
      expect(DownloadPathService.getCustomPath(), file.parent.parent.path);
    },
    skip: Platform.isWindows,
  );

  test(
    'keeps every original when a file cannot be copied',
    () async {
      await writeFile('old/RJ01234567/01.mp3', 'a');
      final unreadable = await writeFile('old/RJ07654321/02.mp3', 'b');
      await Process.run('chmod', ['000', unreadable.path]);
      final oldDir = Directory(p.join(root.path, 'old'));
      final newDir = Directory(p.join(root.path, 'new'))..createSync();

      final result = await DownloadPathService.setCustomPath(newDir.path);

      expect(result.success, isFalse);
      expect(result.errorCount, greaterThan(0));
      expect(
        File(p.join(oldDir.path, 'RJ01234567/01.mp3')).existsSync(),
        isTrue,
      );
      expect(File(unreadable.path).existsSync(), isTrue);
      // Partial copies made by this attempt are cleaned up.
      expect(
        Directory(p.join(newDir.path, 'RJ01234567')).existsSync(),
        isFalse,
      );
      expect(
        Directory(p.join(newDir.path, 'RJ07654321')).existsSync(),
        isFalse,
      );
    },
    skip: Platform.isWindows || _isRoot(),
  );
}

bool _isRoot() {
  if (Platform.isWindows) return false;
  final result = Process.runSync('id', ['-u']);
  return result.stdout.toString().trim() == '0';
}
