import 'dart:io';
import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kikoeru_flutter/src/services/offline_work_export.dart';

void main() {
  test(
    'streams a nested file, skips temporary files and releases the archive',
    () async {
      final root = await Directory.systemTemp.createTemp('export-');
      addTearDown(() => root.delete(recursive: true));
      final work = await Directory('${root.path}/work').create();
      final sub = await Directory('${work.path}/日本語').create();
      final file = await File(
        '${sub.path}/a.mp3',
      ).writeAsBytes(List.filled(2100000, 65));
      await File('${sub.path}/b.downloading').writeAsBytes([1]);
      if (!Platform.isWindows) {
        await Link('${work.path}/linked').create(file.path);
      }
      for (final fail in [false, true]) {
        late File output;
        final result = exportOfflineWork(
          work: work,
          temporaryRoot: root,
          fileName: 'audio.zip',
          deliver: (zip) async {
            output = zip;
            final archive = ZipDecoder().decodeBytes(
              await zip.readAsBytes(),
              verify: true,
            );
            expect(archive.files.single.name, '日本語/a.mp3');
            expect(archive.files.single.size, 2100000);
            if (fail) throw StateError('share failed');
          },
        );
        if (fail) {
          await expectLater(result, throwsStateError);
        } else {
          await result;
        }
        expect(await output.parent.exists(), isFalse);
        expect(await file.exists(), isTrue);
      }
    },
  );
}
