import 'package:flutter_test/flutter_test.dart';
import 'package:kikoeru_flutter/src/models/lyric/parsers/web_vtt_lyric_parser.dart';
import 'package:kikoeru_flutter/src/services/translation_service.dart';
import 'package:kikoeru_flutter/src/services/subtitle_translation.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));
  test(
    '200 SRT cues keep timestamps, separators, CRLF and indexes across batches',
    () async {
      final srt = [
        for (var i = 0; i < 200; i++)
          '$i\r\n00:00:01,000 --> 00:00:02,000\r\nline $i\r\nline two\r\n\r\n',
      ].join();
      var batches = 0;
      final translator = SubtitleTranslation(
        TranslationService.forTesting((text) async {
          expect(text, isNot(contains('-->')));
          batches++;
          return text.trim().replaceAll('line', '正文');
        }),
      );
      final result = await translator.preview(srt);
      expect(batches, greaterThan(1));
      expect(result, srt.replaceAll('line', '正文'));
      expect(WebVttLyricParser.parse(result), hasLength(200));
    },
  );
  test(
    'maps reordered lines back to their multiline cue and preserves LRC tags',
    () async {
      final translator = SubtitleTranslation(
        TranslationService.forTesting(
          (text) async =>
              text.split('\n').reversed.join('\n').replaceAll('line', '译文'),
        ),
      );
      expect(
        await translator.translateCues(['line1', 'line2\nline3', 'line4']),
        ['译文1', '译文2\n译文3', '译文4'],
      );
      expect(
        await translator.preview('[ar:name]\n[00:12.34]line1\n'),
        '[ar:name]\n[00:12.34]译文1\n',
      );
    },
  );
  test('preview preserves short LRC timestamps and comma fractions', () async {
    final translator = SubtitleTranslation(
      TranslationService.forTesting((text) async {
        expect(text, '[1] line1\n[2] line2');
        return text.replaceAll('line', '译文');
      }),
    );
    expect(
      await translator.preview('[0:1,50]line1\n[00:02][1:3.4]line2'),
      '[0:1,50]译文1\n[00:02][1:3.4]译文2',
    );
  });

  test('changing language mid-batch stops before the next request', () async {
    var calls = 0;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('locale_language', 'en');
    final translator = SubtitleTranslation(
      TranslationService.forTesting((text) async {
        calls++;
        await prefs.setString('locale_language', 'zh');
        return text.replaceAll('line', '翻译');
      }),
    );
    await expectLater(
      translator.translateCues(List.filled(500, 'line')),
      throwsStateError,
    );
    expect(calls, 1);
  });

  test(
    'unchanged bodies with different numbering whitespace are retried',
    () async {
      var calls = 0;
      final translator = SubtitleTranslation(
        TranslationService.forTesting(
          (text) async => ++calls == 1 ? '[2]b\n[1]a' : '[1]甲\n[2]乙',
        ),
      );
      expect(await translator.translateCues(['a', 'b']), ['a', 'b']);
      expect(await translator.translateCues(['a', 'b']), ['甲', '乙']);
      expect(calls, 2);
    },
  );

  test('duplicate or missing lines are rejected before caching', () async {
    var calls = 0;
    final translator = SubtitleTranslation(
      TranslationService.forTesting(
        (text) async =>
            ++calls == 1 ? '[1] wrong\n[1] duplicate' : '[1] first\n[2] second',
      ),
    );
    await expectLater(
      translator.translateCues(['a', 'b']),
      throwsFormatException,
    );
    expect(await translator.translateCues(['a', 'b']), ['first', 'second']);
    expect(calls, 2);
  });
}
