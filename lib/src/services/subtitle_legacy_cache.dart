import 'dart:convert';

/// The historical fileTree cache stores absolute paths on each leaf. Read
/// leaf objects incrementally: parent arrays can contain millions of entries.
/// Each leaf is decoded by Dart's JSON decoder; path escapes are decoded once.
Stream<Map<String, dynamic>> subtitleLegacyLeaves(
  Stream<List<int>> bytes,
) async* {
  StringBuffer? leaf;
  var inString = false;
  var escaped = false;
  var depth = 0;
  await for (final chunk in bytes.transform(utf8.decoder)) {
    for (final rune in chunk.runes) {
      final char = String.fromCharCode(rune);
      if (inString) {
        leaf?.write(char);
        if (escaped) {
          escaped = false;
        } else if (char == '\\') {
          escaped = true;
        } else if (char == '"') {
          inString = false;
        }
      } else if (char == '{') {
        depth++;
        leaf = StringBuffer('{');
      } else if (char == '}') {
        depth--;
        if (depth < 0) throw const FormatException('旧缓存括号不匹配');
        if (leaf != null) {
          leaf.write('}');
          final value = jsonDecode(leaf.toString()) as Map<String, dynamic>;
          if (value['type'] == 'text' && value['path'] is String) yield value;
        }
        leaf = null;
      } else {
        leaf?.write(char);
        if (char == '"') inString = true;
      }
    }
  }
  if (depth != 0 || inString) throw const FormatException('旧缓存不完整');
}
