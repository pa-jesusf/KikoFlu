import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:kikoeru_flutter/src/models/audio_track.dart';
import 'package:kikoeru_flutter/src/models/lyric/lyric_parser.dart';
import 'package:kikoeru_flutter/src/providers/audio_provider.dart';
import 'package:kikoeru_flutter/src/providers/lyric_provider.dart';
import 'package:kikoeru_flutter/src/providers/settings_provider.dart';
import 'package:kikoeru_flutter/src/services/storage_service.dart';
import 'package:kikoeru_flutter/src/services/subtitle_database.dart';
import 'package:kikoeru_flutter/src/services/subtitle_library_access.dart';
import 'package:kikoeru_flutter/src/services/subtitle_library_service.dart';
import 'package:kikoeru_flutter/src/services/translation_service.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _Documents extends PathProviderPlatform {
  _Documents(this.directory);
  final String directory;
  @override
  Future<String?> getApplicationDocumentsPath() async => directory;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  test(
    'queued auto-save respects opt-out and keeps multiline cues on retry',
    () async {
      final temp = await Directory.systemTemp.createTemp('kiko-subtitle-save-');
      final provider = PathProviderPlatform.instance;
      PathProviderPlatform.instance = _Documents(temp.path);
      databaseFactory = databaseFactoryFfi;
      Hive.init('${temp.path}/hive');
      final downloads = await Directory('${temp.path}/external').create();
      SharedPreferences.setMockInitialValues({
        'custom_download_path': downloads.path,
        'auto_translate_lyrics': true,
      });
      await StorageService.init();
      await SubtitleLibraryService.ensureInitialized();
      addTearDown(() async {
        await (await SubtitleDatabase.instance.database).close();
        await Hive.close();
        PathProviderPlatform.instance = provider;
        await temp.delete(recursive: true);
      });

      final file = await File('${temp.path}/song.vtt').writeAsString(
        'WEBVTT\n\n00:00:01.000 --> 00:00:02.000\nfirst\nsecond\n\n'
        '00:00:03.000 --> 00:00:04.000\nthird\n',
      );
      const track = AudioTrack(
        id: 'a',
        url: 'file:///song.mp3',
        title: 'song.mp3',
      );
      final service = TranslationService.forTesting(
        (_) async => '[1] 第一\n[2] 第二\n[3] 第三',
      );
      final container = ProviderContainer(
        overrides: [
          currentTrackProvider.overrideWith((ref) => Stream.value(track)),
          lyricTranslationServiceProvider.overrideWithValue(service),
        ],
      );
      addTearDown(container.dispose);
      await container.read(currentTrackProvider.future);
      final settings = container.read(autoTranslateLyricsProvider.notifier);
      expect(await settings.resolvedEnabled(), isTrue);
      final controller = container.read(lyricControllerProvider.notifier);
      await controller.loadLyricManually({
        'title': 'song.vtt',
        'localPath': file.path,
      });
      final release = Completer<void>();
      final lock = SubtitleLibraryAccess.run(() => release.future);
      final pending = controller.translateAndSaveCurrentLyrics(automatic: true);
      for (
        var i = 0;
        i < 60 && container.read(lyricControllerProvider).translatedCount < 3;
        i++
      ) {
        await Future<void>.delayed(const Duration(milliseconds: 2));
      }
      expect(container.read(lyricControllerProvider).translatedCount, 3);
      await settings.setEnabled(false);
      release.complete();
      await lock;
      expect(await pending, isNull);
      expect(container.read(lyricControllerProvider).isTranslating, isFalse);
      expect(container.read(lyricControllerProvider).isTranslated, isFalse);
      final root = await SubtitleLibraryService.getSubtitleLibraryDirectory();
      expect(
        root
            .listSync(recursive: true)
            .whereType<File>()
            .where((f) => f.path.contains('song')),
        isEmpty,
      );

      final path = await controller.translateAndSaveCurrentLyrics();
      expect(path, endsWith('.vtt'));
      final lyrics = LyricParser.parse(await File(path!).readAsString());
      expect(lyrics.map((line) => line.text), ['第一\n第二', '第三']);
      expect(lyrics.last.startTime, const Duration(seconds: 3));
      final lrc = LyricParser.parse(
        controller.exportTranslatedLyrics(format: 'lrc'),
      );
      expect(lrc.map((line) => line.text), ['第一 第二', '第三']);
    },
  );
}
