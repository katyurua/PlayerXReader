import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';

import 'mpv_player_models.dart';

export 'mpv_player_models.dart';

/// Direct Dart controller for the native `mpv-android` (`is.xyz.mpv.MPVLib`) engine.
class MpvPlayer {
  static const MethodChannel _channel =
      MethodChannel('com.katyurua.playerxreader/mpv');
  static const EventChannel _eventChannel =
      EventChannel('com.katyurua.playerxreader/mpv_events');
  static const String viewType = 'com.katyurua.playerxreader/mpv_surface';

  final MpvPlayerState state = MpvPlayerState();
  final MpvPlayerStreams stream = MpvPlayerStreams();

  StreamSubscription<dynamic>? _eventSub;
  bool _initialized = false;
  bool _disposed = false;

  MpvPlayer() {
    _eventSub = _eventChannel.receiveBroadcastStream().listen(
      _handleEvent,
      onError: (_) {},
    );
  }

  Future<void> initialize({
    String hwdec = 'mediacodec,mediacodec-copy,auto-safe',
    int? demuxerMaxBytes,
    String vo = 'gpu',
  }) async {
    if (_disposed) return;
    await _channel.invokeMethod('initialize', {
      'hwdec': hwdec,
      'vo': vo,
      if (demuxerMaxBytes != null) 'demuxerMaxBytes': demuxerMaxBytes,
    });
    _initialized = true;
  }

  bool get isInitialized => _initialized;

  Future<void> open(MpvMedia media, {bool play = true}) async {
    if (_disposed) return;
    state.completed = false;
    state.buffering = true;
    stream.bufferingCtrl.add(true);
    await _channel.invokeMethod('open', {
      'uri': media.uri,
      'startSec': media.start != null ? media.start!.inMilliseconds / 1000.0 : 0.0,
      'play': play,
    });
  }

  Future<void> play() async {
    if (_disposed) return;
    await _channel.invokeMethod('play');
  }

  Future<void> pause() async {
    if (_disposed) return;
    await _channel.invokeMethod('pause');
  }

  Future<void> playOrPause() async {
    if (_disposed) return;
    await _channel.invokeMethod('playOrPause');
  }

  Future<void> stop() async {
    if (_disposed) return;
    await _channel.invokeMethod('stop');
  }

  /// Hides the native SurfaceView layer (View.INVISIBLE) without unmounting
  /// the PlatformView, preventing last-frame flashes during route pop.
  Future<void> hideSurface() async {
    if (_disposed) return;
    try {
      await _channel.invokeMethod('hideSurface');
    } catch (e) {
      debugPrint('[MPV_PLAYER] 捕获异常(L89): $e');
    }
  }

  Future<void> seek(Duration position, {bool exact = false}) async {
    if (_disposed) return;
    await _channel.invokeMethod('seek', {
      'positionSec': position.inMilliseconds / 1000.0,
      'exact': exact,
    });
  }

  Future<void> setRate(double rate) async {
    if (_disposed) return;
    state.rate = rate;
    await _channel.invokeMethod('setRate', rate);
  }

  /// Applies playback speed and its decoder frame policy in one native task.
  /// This avoids several sequential MethodChannel round-trips during gestures.
  Future<void> setPlaybackRate({
    required double rate,
    required String skipFrame,
    required String frameDrop,
  }) async {
    if (_disposed) return;
    state.rate = rate;
    await _channel.invokeMethod('setPlaybackRate', {
      'rate': rate,
      'skipFrame': skipFrame,
      'frameDrop': frameDrop,
    });
  }

  Future<void> setProperty(String name, String value) async {
    if (_disposed) return;
    await _channel.invokeMethod('setProperty', {
      'name': name,
      'value': value,
    });
  }

  /// Batch-set multiple mpv properties in a single platform-channel round-trip
  /// and single native lock acquisition.
  Future<void> setProperties(Map<String, String> props) async {
    if (_disposed || props.isEmpty) return;
    await _channel.invokeMethod('setProperties', props);
  }

  Future<String> getProperty(String name) async {
    if (_disposed) return '';
    final res = await _channel.invokeMethod<String>('getProperty', name);
    return res ?? '';
  }

  /// Batch-read multiple mpv properties in a single platform-channel round-trip.
  Future<Map<String, String>> getProperties(List<String> names) async {
    if (_disposed || names.isEmpty) return const {};
    final res =
        await _channel.invokeMapMethod<String, String>('getProperties', names);
    return res ?? const {};
  }

  Future<void> command(List<String> args) async {
    if (_disposed || args.isEmpty) return;
    await _channel.invokeMethod('command', args);
  }

  Future<void> setAudioTrack(AudioTrack track) async {
    if (_disposed) return;
    state.track = MpvActiveTrack(
      video: state.track.video,
      audio: track,
      subtitle: state.track.subtitle,
    );
    stream.trackCtrl.add(state.track);
    await _channel.invokeMethod('setAudioTrack', track.id);
  }

  Future<void> setSubtitleTrack(SubtitleTrack track) async {
    if (_disposed) return;
    state.track = MpvActiveTrack(
      video: state.track.video,
      audio: state.track.audio,
      subtitle: track,
    );
    stream.trackCtrl.add(state.track);
    await _channel.invokeMethod('setSubtitleTrack', {
      'id': track.id,
      if (track.uri != null) 'uri': track.uri,
      if (track.title != null) 'title': track.title,
      if (track.language != null) 'language': track.language,
    });
  }

  Future<MpvTracks> refreshTracks() async {
    if (_disposed) return state.tracks;
    final res = await _channel.invokeMapMethod<String, Object?>('getTracks');
    if (res != null) {
      _applyTracksMap(res);
    }
    return state.tracks;
  }

  void _handleEvent(dynamic raw) {
    if (_disposed || raw is! Map) return;
    final type = raw['type'];
    final value = raw['value'];
    switch (type) {
      case 'positionMs':
        if (value is num) {
          final d = Duration(milliseconds: value.toInt());
          state.position = d;
          stream.positionCtrl.add(d);
        }
        break;
      case 'durationMs':
        if (value is num) {
          final d = Duration(milliseconds: value.toInt());
          state.duration = d;
          stream.durationCtrl.add(d);
        }
        break;
      case 'playing':
        if (value is bool) {
          state.playing = value;
          stream.playingCtrl.add(value);
        }
        break;
      case 'buffering':
        if (value is bool) {
          state.buffering = value;
          stream.bufferingCtrl.add(value);
        }
        break;
      case 'completed':
        if (value is bool) {
          state.completed = value;
          stream.completedCtrl.add(value);
        }
        break;
      case 'rate':
        if (value is num) {
          state.rate = value.toDouble();
        }
        break;
      case 'size':
        if (value is Map) {
          final w = (value['width'] as num?)?.toInt();
          final h = (value['height'] as num?)?.toInt();
          if (w != null && w > 0) state.width = w;
          if (h != null && h > 0) state.height = h;
        }
        break;
      case 'tracks':
        if (value is Map) {
          _applyTracksMap(value);
        }
        break;
      case 'activeTrack':
        if (value is Map) {
          final key = value['key']?.toString();
          final val = value['value']?.toString() ?? 'auto';
          if (key == 'aid') {
            final match = state.tracks.audio.firstWhere(
              (a) => a.id == val,
              orElse: () => AudioTrack(id: val),
            );
            state.track = MpvActiveTrack(
              video: state.track.video,
              audio: match,
              subtitle: state.track.subtitle,
            );
            stream.trackCtrl.add(state.track);
          } else if (key == 'sid') {
            final match = state.tracks.subtitle.firstWhere(
              (s) => s.id == val,
              orElse: () => SubtitleTrack(id: val),
            );
            state.track = MpvActiveTrack(
              video: state.track.video,
              audio: state.track.audio,
              subtitle: match,
            );
            stream.trackCtrl.add(state.track);
          } else if (key == 'vid') {
            final match = state.tracks.video.firstWhere(
              (v) => v.id == val,
              orElse: () => VideoTrack(id: val),
            );
            state.track = MpvActiveTrack(
              video: match,
              audio: state.track.audio,
              subtitle: state.track.subtitle,
            );
            stream.trackCtrl.add(state.track);
          }
        }
        break;
    }
  }

  void _applyTracksMap(Map<Object?, Object?> m) {
    final audioList = <AudioTrack>[
      AudioTrack.auto(),
      AudioTrack.no(),
      if (m['audio'] is List)
        ...(m['audio'] as List)
            .whereType<Map<Object?, Object?>>()
            .map(AudioTrack.fromMap),
    ];
    final subList = <SubtitleTrack>[
      SubtitleTrack.auto(),
      SubtitleTrack.no(),
      if (m['subtitle'] is List)
        ...(m['subtitle'] as List)
            .whereType<Map<Object?, Object?>>()
            .map(SubtitleTrack.fromMap),
    ];
    final videoList = <VideoTrack>[
      VideoTrack.auto(),
      VideoTrack.no(),
      if (m['video'] is List)
        ...(m['video'] as List)
            .whereType<Map<Object?, Object?>>()
            .map(VideoTrack.fromMap),
    ];

    state.tracks = MpvTracks(
      video: videoList,
      audio: audioList,
      subtitle: subList,
    );
    stream.tracksCtrl.add(state.tracks);

    final aid = m['aid']?.toString() ?? 'auto';
    final sid = m['sid']?.toString() ?? 'auto';
    final vid = m['vid']?.toString() ?? 'auto';
    state.track = MpvActiveTrack(
      video: videoList.firstWhere(
        (v) => v.id == vid,
        orElse: () => VideoTrack(id: vid),
      ),
      audio: audioList.firstWhere(
        (a) => a.id == aid,
        orElse: () => AudioTrack(id: aid),
      ),
      subtitle: subList.firstWhere(
        (s) => s.id == sid,
        orElse: () => SubtitleTrack(id: sid),
      ),
    );
    stream.trackCtrl.add(state.track);
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    await _eventSub?.cancel();
    _eventSub = null;
    stream.close();
    try {
      await _channel.invokeMethod('dispose');
    } catch (e) {
      debugPrint('[MPV_PLAYER] 捕获异常(L335): $e');
    }
  }
}

/// Hardware zero-copy SurfaceView widget backed by `mpv-android`.
class MpvVideoView extends StatelessWidget {
  final BoxFit fit;

  const MpvVideoView({
    super.key,
    this.fit = BoxFit.contain,
  });

  @override
  Widget build(BuildContext context) {
    // mpv handles aspect ratio scaling natively inside its SurfaceView when vo=gpu;
    // BoxFit is applied to the view container cleanly.
    // Use Hybrid Composition so SurfaceView stays directly attached to Android's
    // hardware compositor (zero-copy HWC, avoids Virtual Display recreation jank
    // during portrait/landscape orientation switches).
    return SizedBox.expand(
      child: PlatformViewLink(
        viewType: MpvPlayer.viewType,
        surfaceFactory: (context, controller) {
          return AndroidViewSurface(
            controller: controller as AndroidViewController,
            gestureRecognizers: const <Factory<OneSequenceGestureRecognizer>>{},
            hitTestBehavior: PlatformViewHitTestBehavior.opaque,
          );
        },
        onCreatePlatformView: (params) {
          return PlatformViewsService.initExpensiveAndroidView(
            id: params.id,
            viewType: MpvPlayer.viewType,
            layoutDirection: TextDirection.ltr,
            creationParamsCodec: const StandardMessageCodec(),
            onFocus: () => params.onFocusChanged(true),
          )
            ..addOnPlatformViewCreatedListener(params.onPlatformViewCreated)
            ..create();
        },
      ),
    );
  }
}
