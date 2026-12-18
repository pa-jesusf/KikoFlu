import 'package:json_annotation/json_annotation.dart';
import 'package:equatable/equatable.dart';

part 'audio_track.g.dart';

/// 单音频内的一个章节/时间戳节点（主要用于 Japanese ASMR 的整轨作品）。
class AudioChapter extends Equatable {
  final int startMs;
  final String title;

  const AudioChapter({required this.startMs, required this.title});

  factory AudioChapter.fromJson(Map<String, dynamic> json) => AudioChapter(
    startMs: (json['startMs'] as num?)?.toInt() ?? 0,
    title: json['title'] as String? ?? '',
  );

  Map<String, dynamic> toJson() => {'startMs': startMs, 'title': title};

  @override
  List<Object?> get props => [startMs, title];
}

@JsonSerializable()
class AudioTrack extends Equatable {
  final String id;
  final String title;
  final String url;
  final String? artist;
  final String? album;
  final String? artworkUrl;
  final Duration? duration;
  final String? lyricUrl;
  final int? workId;
  final String? hash;
  final String? sourcePath;
  final String? subtitleWorkDirPath;

  /// 音频源标识，例如 'jasmr'；为空表示原有 Kikoeru/asmr.one 音源。
  final String? source;

  /// 部分第三方 CDN 播放时需要附加的请求头（如 Referer）。
  final Map<String, String>? headers;

  /// 单音频内的时间戳章节，点击章节会 seek 到对应位置。
  final List<AudioChapter>? chapters;

  const AudioTrack({
    required this.id,
    required this.title,
    required this.url,
    this.artist,
    this.album,
    this.artworkUrl,
    this.duration,
    this.lyricUrl,
    this.workId,
    this.hash,
    this.sourcePath,
    this.subtitleWorkDirPath,
    this.source,
    this.headers,
    this.chapters,
  });

  factory AudioTrack.fromJson(Map<String, dynamic> json) =>
      _$AudioTrackFromJson(json);

  Map<String, dynamic> toJson() => _$AudioTrackToJson(this);

  AudioTrack copyWith({
    String? id,
    String? title,
    String? url,
    String? artist,
    String? album,
    String? artworkUrl,
    Duration? duration,
    String? lyricUrl,
    int? workId,
    String? hash,
    String? sourcePath,
    String? subtitleWorkDirPath,
    String? source,
    Map<String, String>? headers,
    List<AudioChapter>? chapters,
  }) {
    return AudioTrack(
      id: id ?? this.id,
      title: title ?? this.title,
      url: url ?? this.url,
      artist: artist ?? this.artist,
      album: album ?? this.album,
      artworkUrl: artworkUrl ?? this.artworkUrl,
      duration: duration ?? this.duration,
      lyricUrl: lyricUrl ?? this.lyricUrl,
      workId: workId ?? this.workId,
      hash: hash ?? this.hash,
      sourcePath: sourcePath ?? this.sourcePath,
      subtitleWorkDirPath: subtitleWorkDirPath ?? this.subtitleWorkDirPath,
      source: source ?? this.source,
      headers: headers ?? this.headers,
      chapters: chapters ?? this.chapters,
    );
  }

  @override
  List<Object?> get props => [
    id,
    title,
    url,
    artist,
    album,
    artworkUrl,
    duration,
    lyricUrl,
    workId,
    hash,
    sourcePath,
    subtitleWorkDirPath,
    source,
    headers,
    chapters,
  ];
}

@JsonSerializable()
class Playlist extends Equatable {
  final String id;
  final String name;
  final List<AudioTrack> tracks;
  final int currentIndex;

  const Playlist({
    required this.id,
    required this.name,
    required this.tracks,
    this.currentIndex = 0,
  });

  factory Playlist.fromJson(Map<String, dynamic> json) =>
      _$PlaylistFromJson(json);

  Map<String, dynamic> toJson() => _$PlaylistToJson(this);

  AudioTrack? get currentTrack {
    if (tracks.isEmpty || currentIndex < 0 || currentIndex >= tracks.length) {
      return null;
    }
    return tracks[currentIndex];
  }

  bool get hasNext => currentIndex < tracks.length - 1;
  bool get hasPrevious => currentIndex > 0;

  Playlist copyWith({
    String? id,
    String? name,
    List<AudioTrack>? tracks,
    int? currentIndex,
  }) {
    return Playlist(
      id: id ?? this.id,
      name: name ?? this.name,
      tracks: tracks ?? this.tracks,
      currentIndex: currentIndex ?? this.currentIndex,
    );
  }

  @override
  List<Object?> get props => [id, name, tracks, currentIndex];
}
