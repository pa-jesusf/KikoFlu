import 'dart:async';
import 'package:flutter_test/flutter_test.dart';
import 'package:kikoeru_flutter/src/services/translation_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(
    () => SharedPreferences.setMockInitialValues({
      'translation_source': 'llm',
      'locale_language': 'zh',
    }),
  );
  test('missing key fails without caching a message', () async {
    await expectLater(TranslationService().translate('abc'), throwsStateError);
    final prefs = await SharedPreferences.getInstance();
    expect(
      prefs.getKeys().where((key) => key.startsWith('translation_cache_')),
      isEmpty,
    );
  });
  test(
    'invalid result, 429 and timeout are retried, successful result is isolated by model',
    () async {
      var calls = 0;
      final service = TranslationService.forTesting((text) async {
        calls++;
        return switch (calls) {
          1 => 'Error: 429',
          2 => throw TimeoutException('timeout'),
          3 => '   ',
          4 => text,
          _ => '译文$calls',
        };
      });
      for (var i = 0; i < 3; i++) {
        await expectLater(service.translate('test'), throwsA(anything));
      }
      expect(await service.translate('test'), 'test');
      expect(await service.translate('test'), '译文5');
      expect(await service.translate('test'), '译文5');
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('llm_settings_model', 'another');
      expect(await service.translate('test'), '译文6');
      await prefs.setString('translation_source', 'google');
      expect(await service.translate('test'), '译文7');
    },
  );
}
