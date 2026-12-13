import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:unorm_dart/unorm_dart.dart' as unicode;

enum SubtitlePathUnicodeForm { nfc, nfd }

class SubtitleStoragePathException implements Exception {
  const SubtitleStoragePathException(this.message);
  final String message;
  @override
  String toString() => '字幕库路径错误: $message';
}

/// Storage names only; never rewrite a work/track UI title with this policy.
/// Apple NFD is our Finder-compatible contract, NOT a claim that APFS converts
/// names (APFS can preserve supplied spelling). Other native targets use NFC.
class SubtitleStoragePathPolicy {
  const SubtitleStoragePathPolicy({
    required this.unicodeForm,
    required this.caseInsensitive,
  });

  factory SubtitleStoragePathPolicy.currentPlatform() =>
      SubtitleStoragePathPolicy.forPlatform(Platform.operatingSystem);

  factory SubtitleStoragePathPolicy.forPlatform(String platform) {
    switch (platform) {
      case 'ios':
      case 'macos':
        return const SubtitleStoragePathPolicy(
          unicodeForm: SubtitlePathUnicodeForm.nfd,
          caseInsensitive: true,
        );
      case 'windows':
        return const SubtitleStoragePathPolicy(
          unicodeForm: SubtitlePathUnicodeForm.nfc,
          caseInsensitive: true,
        );
      case 'android':
      case 'linux':
        return const SubtitleStoragePathPolicy(
          unicodeForm: SubtitlePathUnicodeForm.nfc,
          caseInsensitive: false,
        );
      default:
        throw UnsupportedError('Subtitle library: $platform');
    }
  }

  final SubtitlePathUnicodeForm unicodeForm;
  final bool caseInsensitive;

  String normalizeUnicode(String value) =>
      unicodeForm == SubtitlePathUnicodeForm.nfd
      ? unicode.nfd(value)
      : unicode.nfc(value);

  /// Decode once at the import boundary, validate structure, normalize each
  /// component, escape illegal characters, then check collisions. Storage
  /// escapes are never decoded on read. Portable Windows-invalid spellings
  /// are escaped on every platform. Meaningful spaces are never collapsed.
  String normalizeComponent(String raw, {bool sanitize = false}) {
    if (raw.isEmpty || raw == '.' || raw == '..') {
      throw const SubtitleStoragePathException('空名称或 . / ..');
    }
    if (utf8.decode(utf8.encode(raw)) != raw) {
      throw const SubtitleStoragePathException('无效 Unicode');
    }
    var value = normalizeUnicode(raw);
    final out = StringBuffer();
    final runes = value.runes.toList();
    var trailing = runes.length;
    while (trailing > 0 &&
        (runes[trailing - 1] == 32 || runes[trailing - 1] == 46)) {
      trailing--;
    }
    for (var i = 0; i < runes.length; i++) {
      final c = String.fromCharCode(runes[i]);
      final illegal =
          runes[i] < 32 || '<>:"/\\\\|?*'.contains(c) || i >= trailing;
      if (illegal && !sanitize) {
        throw const SubtitleStoragePathException('非法字符或末尾空格/句点');
      }
      out.write(illegal ? '%${runes[i].toRadixString(16).padLeft(4, '0')}' : c);
    }
    value = out.toString();
    // Reserve recovery/journal names. User imports must remain ordinary,
    // discoverable files after a rescan, even if they share this prefix.
    if (value.toLowerCase().startsWith('.kikoflu-')) {
      if (!sanitize) throw const SubtitleStoragePathException('迁移保留名称');
      value = '%002e${value.substring(1)}';
    }
    if (RegExp(
      r'^(CON|PRN|AUX|NUL|COM[1-9¹²³]|LPT[1-9¹²³])(?:\.|$)',
      caseSensitive: false,
    ).hasMatch(value)) {
      if (!sanitize) throw const SubtitleStoragePathException('Windows 保留名称');
      value =
          '%${value.codeUnitAt(0).toRadixString(16).padLeft(4, '0')}${value.substring(1)}';
    }
    if (utf8.encode(value).length > 240) {
      if (!sanitize) throw const SubtitleStoragePathException('名称过长');
      value = withSuffix(value, stableSuffix(raw));
    }
    return normalizeUnicode(value);
  }

  String normalizeRelativePath(String raw, {bool sanitize = false}) =>
      splitRelative(
        raw,
      ).map((s) => normalizeComponent(s, sanitize: sanitize)).join('/');

  /// Accept legacy Windows separators at external/DB boundaries only.
  /// POSIX filesystem names containing a backslash are treated as components.
  static List<String> splitRelative(
    String raw, {
    bool windowsSeparators = true,
  }) {
    final value = windowsSeparators ? raw.replaceAll('\\', '/') : raw;
    if (value.isEmpty ||
        value.startsWith('/') ||
        (windowsSeparators && RegExp(r'^[a-zA-Z]:').hasMatch(value)) ||
        value.contains('\u0000')) {
      throw const SubtitleStoragePathException('空路径、绝对路径或 NUL');
    }
    final parts = value.split('/');
    if (parts.any((s) => s.isEmpty || s == '.' || s == '..')) {
      throw const SubtitleStoragePathException('路径穿越或空路径组件');
    }
    return parts;
  }

  String canonicalKey(String relativePath) {
    final value = normalizeRelativePath(relativePath);
    // A reservation key, not a complete emulation of a volume's Unicode
    // case folding. Physical destination probes remain mandatory before IO.
    return normalizeUnicode(caseInsensitive ? value.toLowerCase() : value);
  }

  // Disk paths are already split into native components. In particular a
  // literal backslash or colon in a legacy POSIX name must survive a read.
  static String existingPath(String root, String relative, p.Context context) {
    final windows = context.style == p.Style.windows;
    if (windows && (relative.contains('\\') || relative.contains(':'))) {
      throw const SubtitleStoragePathException('无效的 Windows 相对路径');
    }
    return context.joinAll([
      root,
      ...splitRelative(relative, windowsSeparators: false),
    ]);
  }

  String absolutePath(String root, String relativePath, {p.Context? context}) {
    final ctx = context ?? p.context;
    return ctx.joinAll([
      root,
      ...normalizeRelativePath(relativePath).split('/'),
    ]);
  }

  static String stableSuffix(String identity) =>
      sha256.convert(utf8.encode(identity)).toString().substring(0, 12);

  /// Byte-bounded and scalar-safe. A stable suffix distinguishes shortened names, checked again by callers.
  String withSuffix(String name, String suffix) {
    var ext = p.posix.extension(name);
    if (utf8.encode(ext).length > 32) ext = '';
    final stem = ext.isEmpty
        ? name
        : name.substring(0, name.length - ext.length);
    final tail = '~$suffix$ext';
    var bytes = utf8.encode(tail).length;
    final prefix = StringBuffer();
    for (final rune in stem.runes) {
      final char = String.fromCharCode(rune);
      bytes += utf8.encode(char).length;
      if (bytes > 240) break;
      prefix.write(char);
    }
    return normalizeUnicode('$prefix$tail');
  }
}
