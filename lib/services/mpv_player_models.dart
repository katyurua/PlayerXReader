import 'dart:async';

class AudioTrack {
  final String id;
  final String? title;
  final String? language;
  final String? codec;
  final bool selected;
  final bool external;
  final bool isDefault;

  const AudioTrack({
    required this.id,
    this.title,
    this.language,
    this.codec,
    this.selected = false,
    this.external = false,
    this.isDefault = false,
  });

  factory AudioTrack.auto() => const AudioTrack(id: 'auto');
  factory AudioTrack.no() => const AudioTrack(id: 'no');

  factory AudioTrack.fromMap(Map<Object?, Object?> m) => AudioTrack(
        id: m['id']?.toString() ?? 'auto',
        title: m['title']?.toString(),
        language: m['language']?.toString(),
        codec: m['codec']?.toString(),
        selected: m['selected'] == true,
        external: m['external'] == true,
        isDefault: m['default'] == true,
      );

  @override
  bool operator ==(Object other) =>
      identical(this, other) || (other is AudioTrack && other.id == id);

  @override
  int get hashCode => id.hashCode;
}

class SubtitleTrack {
  final String id;
  final String? title;
  final String? language;
  final String? codec;
  final bool selected;
  final bool external;
  final bool isDefault;
  final String? uri;

  const SubtitleTrack({
    required this.id,
    this.title,
    this.language,
    this.codec,
    this.selected = false,
    this.external = false,
    this.isDefault = false,
    this.uri,
  });

  factory SubtitleTrack.auto() => const SubtitleTrack(id: 'auto');
  factory SubtitleTrack.no() => const SubtitleTrack(id: 'no');

  factory SubtitleTrack.uri(
    String uri, {
    String? title,
    String? language,
  }) =>
      SubtitleTrack(
        id: uri,
        uri: uri,
        title: title,
        language: language,
        external: true,
      );

  factory SubtitleTrack.fromMap(Map<Object?, Object?> m) => SubtitleTrack(
        id: m['id']?.toString() ?? 'auto',
        title: m['title']?.toString(),
        language: m['language']?.toString(),
        codec: m['codec']?.toString(),
        selected: m['selected'] == true,
        external: m['external'] == true,
        isDefault: m['default'] == true,
      );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is SubtitleTrack && other.id == id && other.uri == uri);

  @override
  int get hashCode => Object.hash(id, uri);
}

class VideoTrack {
  final String id;
  final String? title;
  final String? language;
  final String? codec;
  final bool selected;

  const VideoTrack({
    required this.id,
    this.title,
    this.language,
    this.codec,
    this.selected = false,
  });

  factory VideoTrack.auto() => const VideoTrack(id: 'auto');
  factory VideoTrack.no() => const VideoTrack(id: 'no');

  factory VideoTrack.fromMap(Map<Object?, Object?> m) => VideoTrack(
        id: m['id']?.toString() ?? 'auto',
        title: m['title']?.toString(),
        language: m['language']?.toString(),
        codec: m['codec']?.toString(),
        selected: m['selected'] == true,
      );

  @override
  bool operator ==(Object other) =>
      identical(this, other) || (other is VideoTrack && other.id == id);

  @override
  int get hashCode => id.hashCode;
}

class MpvTracks {
  final List<VideoTrack> video;
  final List<AudioTrack> audio;
  final List<SubtitleTrack> subtitle;

  const MpvTracks({
    this.video = const [],
    this.audio = const [],
    this.subtitle = const [],
  });
}

class MpvActiveTrack {
  final VideoTrack video;
  final AudioTrack audio;
  final SubtitleTrack subtitle;

  const MpvActiveTrack({
    required this.video,
    required this.audio,
    required this.subtitle,
  });

  factory MpvActiveTrack.initial() => MpvActiveTrack(
        video: VideoTrack.auto(),
        audio: AudioTrack.auto(),
        subtitle: SubtitleTrack.auto(),
      );
}

class MpvMedia {
  final String uri;
  final Duration? start;

  const MpvMedia(this.uri, {this.start});
}

class MpvPlayerState {
  Duration position = Duration.zero;
  Duration duration = Duration.zero;
  Duration buffer = Duration.zero;
  bool playing = false;
  bool buffering = true;
  bool completed = false;
  int? width;
  int? height;
  double rate = 1.0;
  MpvTracks tracks = MpvTracks(
    video: [VideoTrack.auto(), VideoTrack.no()],
    audio: [AudioTrack.auto(), AudioTrack.no()],
    subtitle: [SubtitleTrack.auto(), SubtitleTrack.no()],
  );
  MpvActiveTrack track = MpvActiveTrack.initial();
}

class MpvPlayerStreams {
  final StreamController<Duration> positionCtrl =
      StreamController<Duration>.broadcast();
  final StreamController<Duration> durationCtrl =
      StreamController<Duration>.broadcast();
  final StreamController<bool> playingCtrl = StreamController<bool>.broadcast();
  final StreamController<bool> bufferingCtrl =
      StreamController<bool>.broadcast();
  final StreamController<bool> completedCtrl =
      StreamController<bool>.broadcast();
  final StreamController<MpvTracks> tracksCtrl =
      StreamController<MpvTracks>.broadcast();
  final StreamController<MpvActiveTrack> trackCtrl =
      StreamController<MpvActiveTrack>.broadcast();

  Stream<Duration> get position => positionCtrl.stream;
  Stream<Duration> get duration => durationCtrl.stream;
  Stream<bool> get playing => playingCtrl.stream;
  Stream<bool> get buffering => bufferingCtrl.stream;
  Stream<bool> get completed => completedCtrl.stream;
  Stream<MpvTracks> get tracks => tracksCtrl.stream;
  Stream<MpvActiveTrack> get track => trackCtrl.stream;

  void close() {
    positionCtrl.close();
    durationCtrl.close();
    playingCtrl.close();
    bufferingCtrl.close();
    completedCtrl.close();
    tracksCtrl.close();
    trackCtrl.close();
  }
}
