import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:kikoeru_flutter/src/services/download_service.dart';
import 'package:kikoeru_flutter/src/services/storage_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final service = DownloadService.instance;
  late Directory tmp;
  late String root;
  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('kiko-delete-');
    Hive.init('${tmp.path}/hive');
    root = '${tmp.path}/root';
    SharedPreferences.setMockInitialValues({'custom_download_path': root});
    await StorageService.init();
  });
  tearDown(() async {
    await Hive.close();
    await tmp.delete(recursive: true);
  });

  test('download options use only this request and the current site', () async {
    const url = 'https://site.example/audio';
    await StorageService.setString('server_host', 'https://site.example');
    await StorageService.setString('server_cookie', 'first');
    final first = DownloadService.downloadOptions(url);
    await StorageService.setString('server_host', 'https://other.example');
    expect(DownloadService.downloadOptions(url).headers, isEmpty);
    await StorageService.remove('server_cookie');
    expect(DownloadService.downloadOptions('https://other.example/cover').headers, isEmpty);
    expect(first.headers?['Cookie'], 'first');
  });

  test('single file deletion keeps downloads and imported sidecars', () async {
    final path = '$root/123456';
    await Directory(path).create(recursive: true);
    for (final name in ['a.wav', 'b.wav.downloading', 'info.json']) {
      await File('$path/$name').writeAsString('keep');
    }
    await service.deleteFile(123456, 'a.wav', workDirPath: path);
    expect(await File('$path/a.wav').exists(), isFalse);
    expect(await File('$path/b.wav.downloading').readAsString(), 'keep');
    expect(await File('$path/info.json').readAsString(), 'keep');
  });

  test(
    'a scanned task deletes its actual file and stays gone on rescan',
    () async {
      final path = '$root/RJ0234567 Sample';
      await Directory(path).create(recursive: true);
      await File('$path/work_metadata.json').writeAsString(
        '{"id":234567,"title":"test","children":[{"title":"a.wav","type":"audio"}]}',
      );
      final file = await File('$path/a.wav').writeAsString('sample');
      await service.reloadMetadataFromDisk();
      final id = service.tasks.single.id;
      final other = await Directory('$root/234567').create();
      await expectLater(service.deleteTask(id), throwsStateError);
      expect(await file.exists(), isTrue);
      expect(service.tasks.single.id, id);
      final replacement = await File('${other.path}/a.wav').writeAsString('keep');
      final original = await Directory(path).rename('${tmp.path}/moved');
      await expectLater(service.deleteTask(id), throwsStateError);
      expect(await replacement.readAsString(), 'keep');
      expect(service.tasks.single.id, id);
      await original.rename(path);
      await other.delete(recursive: true);
      await service.deleteTask(id);
      expect(await file.exists(), isFalse);
      await service.reloadMetadataFromDisk();
      expect(service.tasks, isEmpty);
    },
  );
}
