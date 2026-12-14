import 'package:charset/charset.dart' show shiftJis;
import 'dart:convert';
import 'dart:typed_data';
import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbk_codec/gbk_codec.dart';
import 'package:kikoeru_flutter/src/services/subtitle_storage_path_policy.dart';
import 'package:kikoeru_flutter/src/services/subtitle_zip_names.dart';

void main() {
  for (final platform in ['ios', 'macos', 'android', 'windows', 'linux']) {
    final policy = SubtitleStoragePathPolicy.forPlatform(platform);
    test(
      '$platform normalizes each component and preserves meaningful spaces',
      () {
        expect(
          policy.normalizeRelativePath('é/が/中文 e\u0301.lrc'),
          policy.normalizeRelativePath('e\u0301/か\u3099/中文 é.lrc'),
        );
        expect(
          policy.normalizeComponent('  two  spaces.lrc'),
          '  two  spaces.lrc',
        );
        expect(
          policy.normalizeComponent('file. ', sanitize: true),
          'file%002e%0020',
        );
        expect(
          policy.normalizeComponent('CON.lrc', sanitize: true),
          '%0043ON.lrc',
        );
        expect(
          policy.normalizeComponent('a:b?.lrc', sanitize: true),
          'a%003ab%003f.lrc',
        );
        expect(
          policy.normalizeComponent('.kikoflu-user.lrc', sanitize: true),
          '%002ekikoflu-user.lrc',
        );
        final long = policy.normalizeComponent(
          '${'が' * 240}.lrc',
          sanitize: true,
        );
        expect(utf8.encode(long).length, lessThanOrEqualTo(240));
        expect(long.endsWith('.lrc'), isTrue);
        expect(policy.normalizeRelativePath(r'dir\file.lrc'), 'dir/file.lrc');
        for (final invalid in [
          '',
          '.',
          '..',
          '../a',
          'a/../b',
          '/root',
          r'C:\a',
          r'\\server\a',
          'a//b',
          'a/./b',
        ]) {
          expect(
            () => policy.normalizeRelativePath(invalid, sanitize: true),
            throwsA(isA<SubtitleStoragePathException>()),
            reason: invalid,
          );
        }
      },
    );
  }
  test('Web cannot silently use dart:io storage policy', () {
    expect(
      () => SubtitleStoragePathPolicy.forPlatform('web'),
      throwsUnsupportedError,
    );
  });
  test(
    'nested archives with unmarked names request the same encoding choice',
    () {
      final marked = Uint8List.fromList(
        ZipEncoder().encode(Archive()..addFile(ArchiveFile('é.lrc', 1, [1])))!,
      );
      expect(SubtitleZipNames.needsLegacyChoice(InputStream(marked)), isFalse);
      final directory = ZipDirectory.read(InputStream(marked));
      final bytes = ByteData.sublistView(marked);
      for (final flagsAt in [6, directory.centralDirectoryOffset + 8]) {
        bytes.setUint16(
          flagsAt,
          bytes.getUint16(flagsAt, Endian.little) & ~0x800,
          Endian.little,
        );
      }
      final outer = ZipEncoder().encode(
        Archive()..addFile(ArchiveFile('nested.zip', marked.length, marked)),
      )!;
      expect(SubtitleZipNames.needsLegacyChoice(InputStream(outer)), isTrue);
    },
  );
  test('Shift-JIS filenames respect UTF-8 flags and multibyte backslashes', () {
    const name = '表/テスト.lrc';
    expect(SubtitleZipNames.decode(shiftJis.encode(name), 0, [],
        legacy: SubtitleZipLegacyEncoding.shiftJis), name);
    expect(SubtitleZipNames.decode(utf8.encode(name), 0x800, [],
        legacy: SubtitleZipLegacyEncoding.shiftJis), name);
  });

  test('ZIP UTF8, CP437, explicit GBK and Unicode extra are decoded once', () {
    expect(
      SubtitleZipNames.decode(utf8.encode('é/が.lrc'), 0x800, []),
      'é/が.lrc',
    );
    expect(
      SubtitleZipNames.decode([0x82, ...ascii.encode('.lrc')], 0, []),
      'é.lrc',
    );
    final gbk = gbk_bytes.encode('中文.lrc');
    expect(
      SubtitleZipNames.decode(
        gbk,
        0,
        [],
        legacy: SubtitleZipLegacyEncoding.gbk,
      ),
      '中文.lrc',
    );
    expect(SubtitleZipNames.decode(gbk, 0, []), isNot('中文.lrc'));
    expect(
      () => SubtitleZipNames.decode(gbk, 0x800, []),
      throwsFormatException,
    );
    final raw = ascii.encode('old.lrc');
    final text = utf8.encode('正しい.lrc');
    final crc = getCrc32(raw);
    final data = [
      1,
      crc & 255,
      (crc >> 8) & 255,
      (crc >> 16) & 255,
      (crc >> 24) & 255,
      ...text,
    ];
    final extra = [0x75, 0x70, data.length, 0, ...data];
    expect(SubtitleZipNames.decode(raw, 0, extra), '正しい.lrc');
    expect(
      SubtitleZipNames.decode(ascii.encode('%2e%2e/a.lrc'), 0, []),
      '%2e%2e/a.lrc',
    );
    for (final bad in ['../evil.lrc', r'..\evil.lrc', '/evil', r'C:\evil']) {
      expect(
        () => SubtitleZipNames.decode(utf8.encode(bad), 0x800, []),
        throwsA(isA<SubtitleStoragePathException>()),
      );
    }
  });
}
