import 'dart:convert';
import 'dart:io';
import 'package:dio/dio.dart';
import 'package:kikoeru_flutter/src/models/download_task.dart';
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

  test(
    'concurrent downloads keep the headers of their own account and site',
    () async {
      const site = 'https://site.example/audio';
      final dio = Dio();
      addTearDown(dio.close);
      dio.interceptors.add(
        InterceptorsWrapper(
          onRequest: (request, handler) {
            handler.resolve(
              Response<String>(
                requestOptions: request,
                data: request.headers['Cookie'] as String?,
              ),
            );
          },
        ),
      );
      Future<String?> cookie(String url, String? owner) async {
        final options = DownloadService.downloadOptions(url, owner: owner);
        return (await dio.get<String>(url, options: options)).data;
      }

      await StorageService.setString('server_host', 'https://site.example');
      await StorageService.setString('current_user', '{"name":"one"}');
      await StorageService.setString('auth_token', 'a');
      await StorageService.setString('server_cookie', 'first');
      final task = DownloadTask(
        id: '1',
        workId: 1,
        workTitle: 'work',
        fileName: 'file',
        downloadUrl: site,
        createdAt: DateTime.now(),
        requestOwner: DownloadService.currentRequestOwner(),
      );
      final old = DownloadTask.fromJson(task.toJson()).copyWith().requestOwner;
      final first = cookie(site, old);
      await StorageService.setString('current_user', '{"name":"two"}');
      await StorageService.setString('auth_token', 'b');
      await StorageService.setString('server_cookie', 'second');
      final owner = DownloadService.currentRequestOwner();
      expect(
        await Future.wait([
          first,
          cookie(site, owner),
          cookie(site, old),
          cookie('$site?token=a', owner),
          cookie('$site?token=b', null),
          cookie(site, null),
          cookie('https://other.example/cover', owner),
        ]),
        ['first', 'second', null, null, 'second', null, null],
      );
      await StorageService.setString('server_host', 'https://other.example');
      expect(await cookie(site, owner), isNull);
      await StorageService.remove('server_cookie');
      expect(
        await cookie(
          'https://other.example/cover',
          DownloadService.currentRequestOwner(),
        ),
        isNull,
      );
    },
  );

  test(
    'before metadata sync a download never deletes a renamed import',
    () async {
      final task = DownloadTask(
        id: '123456:path:a.wav',
        workId: 123456,
        workTitle: 'original',
        fileName: 'a.wav',
        downloadUrl: 'https://site.example/audio',
        status: DownloadStatus.completed,
        createdAt: DateTime.now(),
      );
      await StorageService.setString(
        'download_tasks',
        jsonEncode([task.toJson()]),
      );
      // 离线启动，保留没有目录名的任务，挂载后先删除再重扫。
      await service.initialize();
      final imported = await Directory(
        '$root/RJ0123456 Other',
      ).create(recursive: true);
      final replacement = await File(
        '${imported.path}/a.wav',
      ).writeAsString('keep');
      await expectLater(service.deleteTask(task.id), throwsStateError);
      expect(await replacement.readAsString(), 'keep');
      await imported.rename('${tmp.path}/other');
      await Directory('$root/123456').create();
      final original = await File(
        '$root/123456/a.wav',
      ).writeAsString('original');
      await service.deleteTask(task.id);
      expect(await original.exists(), isFalse);
    },
  );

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
      final replacement = await File(
        '${other.path}/a.wav',
      ).writeAsString('keep');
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
