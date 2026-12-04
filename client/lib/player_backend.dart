import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

import 'mobile/native_video_player.dart';
import 'mobile/playback_host.dart';
import 'mpv_properties_stub.dart' if (dart.library.io) 'mpv_properties_io.dart';
import 'playback_preferences.dart';

export 'mpv_properties_stub.dart' if (dart.library.io) 'mpv_properties_io.dart';

typedef PlayerBackend = ({Player player, Widget view});
typedef PlayerBackendFactory = PlayerBackend Function();

/// A page keeps its Player, streams and widget when the user changes engines.
PlayerBackend createPlaybackBackend() {
  final session = PlaybackSession();
  return (player: Player(platformPlayer: session), view: ValueListenableBuilder<Widget>(valueListenable: session._view, builder: (_, picture, _) => picture));
}

/// The concrete platform, for features specific to libmpv (cache, properties, track styling).
PlatformPlayer? activePlaybackPlatform(Player player) => PlaybackSession.forPlayer(player)?.activePlatform ?? player.platform;

VideoControllerConfiguration androidVideoConfiguration([PlaybackPreferences preferences = const PlaybackPreferences()]) {
  final renderer = preferences.effectiveRenderer;
  final decoder = preferences.effectiveDecoder;
  final android = !kIsWeb && defaultTargetPlatform == TargetPlatform.android;
  if (android &&
      (renderer == PlaybackRenderer.embed || (renderer == PlaybackRenderer.auto && PlaybackHost.isAndroidEmulator && decoder != PlaybackDecoder.software))) {
    return const VideoControllerConfiguration(vo: 'mediacodec_embed', hwdec: 'mediacodec');
  }
  final hwdec = switch (decoder) {
    PlaybackDecoder.software => 'no',
    PlaybackDecoder.hardware when android => 'mediacodec,mediacodec-copy',
    PlaybackDecoder.hardware when defaultTargetPlatform == TargetPlatform.iOS || defaultTargetPlatform == TargetPlatform.macOS => 'videotoolbox',
    PlaybackDecoder.hardware when defaultTargetPlatform == TargetPlatform.windows => 'd3d11va,d3d11va-copy,dxva2-copy',
    PlaybackDecoder.hardware when defaultTargetPlatform == TargetPlatform.linux => 'vaapi,nvdec,vdpau,vaapi-copy,nvdec-copy,vdpau-copy',
    PlaybackDecoder.hardware => 'auto',
    PlaybackDecoder.auto when !kIsWeb && defaultTargetPlatform == TargetPlatform.windows => 'd3d11va,auto',
    PlaybackDecoder.auto when !kIsWeb && (defaultTargetPlatform == TargetPlatform.iOS || defaultTargetPlatform == TargetPlatform.macOS) => 'videotoolbox,auto',
    PlaybackDecoder.auto when !kIsWeb && defaultTargetPlatform == TargetPlatform.linux => 'auto',
    PlaybackDecoder.auto => null,
  };
  return VideoControllerConfiguration(vo: android && renderer == PlaybackRenderer.gpu ? 'gpu' : null, hwdec: hwdec);
}

PlayerBackend mediaKitBackend([PlaybackPreferences preferences = const PlaybackPreferences()]) {
  final desktop = !kIsWeb && [TargetPlatform.windows, TargetPlatform.macOS, TargetPlatform.linux].contains(defaultTargetPlatform);
  final player = Player(configuration: PlayerConfiguration(libass: desktop));
  final controller = VideoController(player, configuration: androidVideoConfiguration(preferences));
  return (player: player, view: Video(controller: controller, controls: NoVideoControls, fill: Colors.black));
}

class PlaybackSession extends PlatformPlayer {
  PlaybackSession() : super(configuration: const PlayerConfiguration());

  static PlaybackSession? forPlayer(Player player) => player.platform is PlaybackSession ? player.platform as PlaybackSession : null;

  final _view = ValueNotifier<Widget>(const ColoredBox(color: Colors.black));
  final _frames = StreamController<void>.broadcast();
  final _listeners = <StreamSubscription<dynamic>>[];
  final _subtitleStyle = <String, String>{};
  PlayerBackend? _active;
  PlaybackPreferences? _selected;
  Future<void> _changes = Future<void>.value();
  int _request = 0;
  bool _acceptMediaEvents = false;
  bool _disposed = false;
  bool _creationFailure = false;
  double _volume = 100;
  double _rate = 1;

  PlatformPlayer? get activePlatform => _active?.player.platform;
  PlaybackKernel get kernel => (_selected ?? const PlaybackPreferences()).resolvedKernel;
  Stream<void> get firstFrame => _frames.stream;
  NativeVideoPlayer? get _native => activePlatform is NativeVideoPlayer ? activePlatform as NativeVideoPlayer : null;
  bool get reportsFirstFrame => _native != null;
  bool get audioOnly => _native?.audioOnly ?? false;
  bool get compatibilityFailure => _creationFailure || (_native?.compatibilityFailure ?? false);

  @override
  PlayerState get state => _active?.player.state ?? PlayerState(volume: _volume, rate: _rate);

  Future<void> select(PlaybackPreferences options) {
    if (!_sameBackend(options)) {
      ++_request;
      _acceptMediaEvents = false;
    }
    return _enqueue(() => _select(options));
  }

  Future<void> _enqueue(Future<void> Function() operation) {
    final next = _changes.then((_) => operation());
    _changes = next.catchError((Object _) {});
    return next;
  }

  bool _sameBackend(PlaybackPreferences options) {
    final previous = _selected;
    return _active != null &&
        previous != null &&
        previous.resolvedKernel == options.resolvedKernel &&
        previous.effectiveDecoder == options.effectiveDecoder &&
        previous.effectiveRenderer == options.effectiveRenderer &&
        (options.resolvedKernel != PlaybackKernel.mpv || previous.mpvOptions == options.mpvOptions);
  }

  Future<void> _select(PlaybackPreferences options) async {
    final kernel = options.resolvedKernel;
    if (_disposed || _sameBackend(options)) return;
    _creationFailure = false;
    await _detach();
    if (_disposed) return;
    _selected = options;
    PlayerBackend? backend;
    try {
      switch (kernel) {
        case PlaybackKernel.media3 || PlaybackKernel.system || PlaybackKernel.avplayer:
          final native = await NativeVideoPlayer.create(options);
          backend = (player: Player(platformPlayer: native), view: native.buildView());
        default:
          backend = mediaKitBackend(options);
      }
      if (_disposed) {
        await backend.player.dispose();
        return;
      }
      _active = backend;
      _view.value = KeyedSubtree(key: ObjectKey(backend.player), child: backend.view);
      _listen(backend.player);
      if (_volume != 100) await backend.player.setVolume(_volume);
      if (_rate != 1) await backend.player.setRate(_rate);
      for (final entry in _subtitleStyle.entries.toList()) {
        await _applySubtitleStyle(entry.key, entry.value);
      }
    } catch (_) {
      _creationFailure = true;
      if (_active != null) await _detach();
      rethrow;
    }
  }

  void _listen(Player player) {
    final s = player.stream;
    void forward<T>(Stream<T> source, StreamController<T> target, {bool mediaEvent = false}) {
      _listeners.add(
        source.listen((value) {
          if (!_disposed && identical(_active?.player, player) && (!mediaEvent || _acceptMediaEvents)) target.add(value);
        }),
      );
    }

    forward(s.playlist, playlistController);
    forward(s.playing, playingController);
    forward(s.completed, completedController, mediaEvent: true);
    forward(s.position, positionController, mediaEvent: true);
    forward(s.duration, durationController);
    forward(s.buffering, bufferingController);
    forward(s.buffer, bufferController);
    forward(s.rate, rateController);
    forward(s.volume, volumeController);
    forward(s.track, trackController);
    forward(s.tracks, tracksController);
    forward(s.width, widthController);
    forward(s.height, heightController);
    forward(s.subtitle, subtitleController);
    forward(s.audioParams, audioParamsController);
    forward(s.videoParams, videoParamsController);
    forward(s.error, errorController, mediaEvent: true);
    if (_native case final native?) forward(native.firstFrame, _frames, mediaEvent: true);
  }

  Future<void> _detach() async {
    final old = _active;
    _active = null;
    await Future.wait(_listeners.map((sub) => sub.cancel()));
    _listeners.clear();
    if (old == null) return;
    _view.value = const ColoredBox(color: Colors.black);
    await old.player.dispose();
  }

  @override
  Future<void> open(Playable playable, {bool play = true}) {
    final request = ++_request;
    _acceptMediaEvents = false;
    return _enqueue(() async {
      if (_disposed || request != _request) return;
      if (_active == null) await _select(_selected ?? const PlaybackPreferences());
      final player = _active?.player;
      if (player == null) return;
      final platform = player.platform;
      if (platform is NativePlayer && _selected != null) {
        for (final entry in _selected!.parsedMpvOptions.entries) {
          await writeNativeMpvProperty(platform, entry.key, entry.value);
        }
      }
      if (_disposed || request != _request) return;
      _acceptMediaEvents = true;
      await player.open(playable, play: play);
    });
  }

  Future<void> setSubtitleStyle(String name, String value) async {
    _subtitleStyle[name] = value;
    await _applySubtitleStyle(name, value);
  }

  Future<void> _applySubtitleStyle(String name, String value) async {
    final platform = activePlatform;
    if (platform is NativePlayer) await writeNativeMpvProperty(platform, name, value);
    if (platform is NativeVideoPlayer) platform.setSubtitleStyle(name, value);
  }

  @override
  Future<void> stop() {
    ++_request;
    _acceptMediaEvents = false;
    return _enqueue(() async => _active?.player.stop());
  }

  @override
  Future<void> play() async => _active?.player.play();
  @override
  Future<void> pause() async => _active?.player.pause();
  @override
  Future<void> playOrPause() async => _active?.player.playOrPause();
  @override
  Future<void> seek(Duration duration) async => _active?.player.seek(duration);
  @override
  Future<void> setRate(double rate) async {
    _rate = rate;
    await _active?.player.setRate(rate);
  }

  @override
  Future<void> setVolume(double volume) async {
    _volume = volume;
    await _active?.player.setVolume(volume);
  }

  @override
  Future<void> setAudioTrack(AudioTrack track) async => _active?.player.setAudioTrack(track);
  @override
  Future<void> setSubtitleTrack(SubtitleTrack track) async => _active?.player.setSubtitleTrack(track);

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _acceptMediaEvents = false;
    await _changes;
    await _detach();
    await _frames.close();
    _view.dispose();
    await super.dispose();
  }
}
