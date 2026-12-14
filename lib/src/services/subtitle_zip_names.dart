import 'dart:convert';
import 'package:archive/archive_io.dart';
import 'package:charset/charset.dart';
import 'package:gbk_codec/gbk_codec.dart';
import 'subtitle_storage_path_policy.dart';

// archive 3.x decodes the local header before a caller can inspect bit 11.
// Ignore its string representation and decode only the raw central name.
class SubtitleZipInput extends InputFileStream {
  SubtitleZipInput(String path) : super.clone(InputFileStream(path));

  @override
  String readString({int? size, bool utf8 = true}) =>
      super.readString(size: size, utf8: false);
}

enum SubtitleZipLegacyEncoding { cp437, gbk, shiftJis, utf8 }

class SubtitleZipNames {
  /// APPNOTE bit 11 and Info-ZIP Unicode Path (0x7075) take precedence.
  /// GBK or Shift-JIS is only an explicit user choice for an unmarked legacy archive.
  static String decode(
    List<int> raw,
    int flags,
    List<int> extra, {
    SubtitleZipLegacyEncoding legacy = SubtitleZipLegacyEncoding.cp437,
  }) {
    String? name;
    if (flags & 0x800 != 0) {
      name = utf8.decode(raw);
    } else {
      final input = InputStream(extra);
      while (input.length >= 4) {
        final kind = input.readUint16();
        final length = input.readUint16();
        if (length > input.length) {
          throw const FormatException('ZIP extra field');
        }
        final data = input.readBytes(length);
        if (kind == 0x7075 &&
            length >= 5 &&
            data.readByte() == 1 &&
            data.readUint32() == getCrc32(raw)) {
          name = utf8.decode(data.toUint8List());
          break;
        }
      }
      if (name == null) {
        // Unmarked GBK bytes can also be valid UTF-8: 漏 = C2 A9, © in
        // UTF-8. Respect the explicit choice before guessing UTF-8.
        if (legacy == SubtitleZipLegacyEncoding.gbk ||
            legacy == SubtitleZipLegacyEncoding.shiftJis) {
          final japanese = legacy == SubtitleZipLegacyEncoding.shiftJis;
          name = japanese ? shiftJis.decode(raw) : gbk_bytes.decode(raw);
          final encoded = japanese ? shiftJis.encode(name) : gbk_bytes.encode(name);
          if (encoded.length != raw.length ||
              List.generate(
                raw.length,
                (i) => raw[i] != encoded[i],
              ).any((v) => v)) {
            throw const FormatException('文件名不能按所选编码无损解码');
          }
        } else if (legacy == SubtitleZipLegacyEncoding.utf8) {
          name = utf8.decode(raw);
        } else {
          name = cp437.decode(raw);
        }
      }
    }
    // Do not URI-decode ZIP names. A literal %2e stays literal on disk.
    final path = name.replaceAll('\\', '/');
    final checked = path.endsWith('/')
        ? path.substring(0, path.length - 1)
        : path;
    SubtitleStoragePathPolicy.splitRelative(checked);
    return path;
  }

  static Iterable<(ZipFileHeader, List<int>)> entries(
    InputStreamBase input,
    ZipDirectory directory,
  ) sync* {
    var offset = directory.centralDirectoryOffset;
    for (final header in directory.fileHeaders) {
      final fixed = input.subset(offset, 46);
      if (fixed.readUint32() != ZipFileHeader.SIGNATURE) {
        throw const FormatException('ZIP central directory');
      }
      fixed.skip(24);
      final names = fixed.readUint16();
      final extras = fixed.readUint16();
      final comments = fixed.readUint16();
      yield (header, input.subset(offset + 46, names).toUint8List());
      offset += 46 + names + extras + comments;
    }
  }

  /// Probe nested archives before acquiring the library lock or asking for
  /// encoding input. A GBK-only nested ZIP must get the same choice as a root.
  static bool needsLegacyChoice(
    InputStreamBase input, {
    int depth = 0,
    List<int>? budget,
  }) {
    if (depth > 6) throw const FormatException('嵌套 ZIP 超过 6 层');
    final used = budget ?? [0];
    final directory = ZipDirectory.read(input);
    for (final (header, raw) in entries(input, directory)) {
      try {
        if (header.generalPurposeBitFlag & 0x800 == 0 &&
            raw.any((b) => b >= 128)) {
          return true;
        }
        final name = decode(
          raw,
          header.generalPurposeBitFlag,
          header.extraField,
        );
        if (name.toLowerCase().endsWith('.zip')) {
          if ((header.uncompressedSize ?? 0) > 64 * 1024 * 1024) {
            throw const FormatException('嵌套 ZIP 超过 64 MiB');
          }
          final bytes = header.file!.content;
          used[0] += bytes.length;
          if (used[0] > 1024 * 1024 * 1024 || getCrc32(bytes) != header.crc32) {
            throw const FormatException('嵌套 ZIP 预算或 CRC 校验失败');
          }
          if (needsLegacyChoice(
            InputStream(bytes),
            depth: depth + 1,
            budget: used,
          )) {
            return true;
          }
        }
      } on SubtitleStoragePathException {
        // The importer reports the invalid entry and keeps valid siblings.
        continue;
      } finally {
        header.file = null;
      }
    }
    return false;
  }
}
