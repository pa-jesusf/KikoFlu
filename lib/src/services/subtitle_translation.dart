import '../models/lyric/parsers/lrc_lyric_parser.dart';
import '../models/lyric/parsers/web_vtt_lyric_parser.dart';
import 'translation_service.dart';

/// 保留原文件的时间轴和空行，仅翻译带编号的非空正文行。
class SubtitleTranslation {
  SubtitleTranslation(this.service);
  final TranslationService service;

  Future<String> preview(
    String text, {
    void Function(int, int)? onProgress,
  }) async {
    final timing = WebVttLyricParser.cueTimePattern;
    final lrc = RegExp(
      r'^(\s*(?:' + LrcLyricParser.formatPattern.pattern + r'\s*)+)(.+)$',
    );
    final lines = text.split('\n');
    final timed = lines.any((line) => timing.hasMatch(line));
    if (!timed && !lines.any(lrc.hasMatch)) {
      return service.translateLongText(text, onProgress: onProgress);
    }
    final indexes = <int>[];
    final bodies = <String>[];
    final prefixes = <String>[];
    var inCue = false;
    for (var i = 0; i < lines.length; i++) {
      final line = lines[i].replaceFirst(RegExp(r'\r$'), '');
      if (line.trim().isEmpty) {
        inCue = false;
        continue;
      }
      if (timed) {
        if (timing.hasMatch(line)) {
          inCue = true;
          continue;
        }
        if (!inCue) continue;
        prefixes.add('');
        bodies.add(line);
      } else {
        final match = lrc.firstMatch(line);
        if (match == null || match[2]!.trim().isEmpty) continue;
        prefixes.add(match[1]!);
        bodies.add(match[2]!);
      }
      indexes.add(i);
    }
    final result = await translateCues(bodies, onProgress: onProgress);
    for (var i = 0; i < indexes.length; i++) {
      final index = indexes[i];
      final end = lines[index].endsWith('\r') ? '\r' : '';
      lines[index] = '${prefixes[i]}${result[i]}$end';
    }
    return lines.join('\n');
  }

  Future<List<String>> translateCues(
    List<String> texts, {
    void Function(int, int)? onProgress,
    bool Function()? isCurrent,
  }) async {
    final settingsUnchanged = await service.captureSettings();
    final cues = texts.map((text) => text.split('\n')).toList();
    final positions = <(int, int)>[];
    for (var i = 0; i < cues.length; i++) {
      for (var j = 0; j < cues[i].length; j++) {
        if (cues[i][j].trim().isNotEmpty && cues[i][j] != '♪ - ♪') {
          positions.add((i, j));
        }
      }
    }
    var index = 0;
    while (index < positions.length) {
      if (isCurrent?.call() == false) return texts;
      final start = index;
      final block = StringBuffer();
      while (index < positions.length) {
        final (i, j) = positions[index];
        final line = '[${index - start + 1}] ${cues[i][j]}';
        if (block.isNotEmpty && block.length + line.length + 1 > 1500) break;
        if (block.isNotEmpty) block.writeln();
        block.write(line);
        index++;
      }
      final result = <int, String>{};
      bool validate(String response) {
        result.clear();
        for (final line in response.split('\n')) {
          if (line.trim().isEmpty) continue;
          final match = RegExp(r'^\s*\[(\d+)\]\s*(.+)$').firstMatch(line);
          if (match == null) return false;
          final id = int.tryParse(match[1]!);
          final body = match[2]!.trim();
          if (id == null ||
              id < 1 ||
              id > index - start ||
              result.containsKey(id) ||
              body.isEmpty ||
              body.startsWith('Error:') ||
              LrcLyricParser.matches(body) ||
              WebVttLyricParser.cueTimePattern.hasMatch(body)) {
            return false;
          }
          result[id] = body;
        }
        return result.length == index - start;
      }

      bool hasChanges() {
        for (var n = start; n < index; n++) {
          final (i, j) = positions[n];
          if (cues[i][j].trim() != result[n - start + 1]) return true;
        }
        return false;
      }

      await service.translate(
        block.toString(),
        validate: validate,
        shouldCache: hasChanges,
        settingsUnchanged: settingsUnchanged,
      );
      if (!settingsUnchanged()) throw StateError('翻译设置已更改，请重试');
      if (isCurrent?.call() == false) return texts;
      for (var n = start; n < index; n++) {
        final (i, j) = positions[n];
        cues[i][j] = result[n - start + 1]!;
      }
      onProgress?.call(index, positions.length);
    }
    return cues.map((lines) => lines.join('\n')).toList();
  }
}
