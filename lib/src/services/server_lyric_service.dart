import '../models/audio_track.dart';
import '../models/lyric.dart';
import '../utils/server_utils.dart';
import 'kikoeru_api_service.dart';

typedef ServerLyric = ({List<LyricLine> lines, bool isAI, String url});

/// 自建服务的媒体接口仅适用于同站在线曲目。
class ServerLyricService {
  static int? trackIndex(AudioTrack track) {
    final uri = Uri.tryParse(track.url);
    if (track.workId == null ||
        uri == null ||
        !uri.hasAuthority ||
        !['http', 'https'].contains(uri.scheme) ||
        ServerUtils.isOfficialServer(uri.host)) {
      return null;
    }
    final parts = track.hash?.split('/');
    if (parts == null ||
        parts.length > 2 ||
        (parts.length == 2 && int.tryParse(parts.first) != track.workId)) {
      return null;
    }
    final index = int.tryParse(parts.last);
    return index != null && index >= 0 ? index : null;
  }

  static Future<ServerLyric?> load(
    KikoeruApiService api,
    AudioTrack track,
    bool Function() isCurrent,
  ) async {
    final seq = trackIndex(track);
    final host = Uri.tryParse(api.currentHost ?? '');
    if (seq == null ||
        host == null ||
        !host.hasAuthority ||
        !['http', 'https'].contains(host.scheme) ||
        host.origin != Uri.parse(track.url).origin ||
        !isCurrent()) {
      return null;
    }
    final workId = track.workId!;
    final query = await api.queryLrc(workId, seq);
    if (!isCurrent()) return null;
    final candidates = query?['lyricList'];
    if (query?['result'] == true && candidates is List) {
      var score = double.infinity;
      String? hash;
      var isAI = false;
      for (final item in candidates.whereType<Map>()) {
        final level = double.tryParse(item['matchLevel'].toString());
        if (level == null || !level.isFinite || level < 0 || level >= score) {
          continue;
        }
        final ai = item['isAI'] == true;
        final raw = item['hash'].toString();
        final id = ai ? raw : raw.split('/').last;
        if (!RegExp(r'^[0-9]+$').hasMatch(id)) continue;
        hash = id;
        score = level;
        isAI = ai;
      }
      if (hash != null) {
        final data = await api.fetchLrc(workId, hash, isAI);
        if (!isCurrent()) return null;
        final lines = _parse(data);
        if (lines.isNotEmpty) {
          return (
            lines: lines,
            isAI: isAI,
            url: '/api/media/fetch-lrc/$workId/$hash/${isAI ? 1 : 0}',
          );
        }
      }
    }
    final data = await api.checkLrc(workId, seq);
    if (!isCurrent()) return null;
    final lines = _parse(data);
    if (lines.isEmpty) return null;
    final hash = data?['hash']?.toString() ?? '';
    return (
      lines: lines,
      isAI: RegExp(r'^[0-9]+$').hasMatch(hash),
      url: '/api/media/check-lrc/$workId/$seq',
    );
  }

  static List<LyricLine> _parse(Map<String, dynamic>? response) {
    final raw = response?['lrc'];
    if (response?['result'] == false || raw is! List) return [];
    final cues = <({int start, int? end, String text})>[];
    for (final entry in raw.whereType<Map>()) {
      final start = int.tryParse(entry['time'].toString());
      final end = int.tryParse(entry['timeEnd'].toString());
      final text = entry['text'];
      if (start == null || start < 0 || text is! String) continue;
      cues.add((start: start, end: end, text: text));
    }
    cues.sort((a, b) => a.start.compareTo(b.start));
    final lines = <LyricLine>[];
    for (var i = 0; i < cues.length; i++) {
      final cue = cues[i];
      if (cue.text.trim().isEmpty) continue;
      final next = i + 1 < cues.length ? cues[i + 1].start : cue.start + 5000;
      lines.add(
        LyricLine(
          startTime: Duration(milliseconds: cue.start),
          endTime: Duration(
            milliseconds: (cue.end ?? -1) > cue.start ? cue.end! : next,
          ),
          text: cue.text,
        ),
      );
    }
    return lines;
  }
}
