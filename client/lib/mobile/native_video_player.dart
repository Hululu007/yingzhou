import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart' show PlatformViewHitTestBehavior;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:media_kit/media_kit.dart';

import '../playback_preferences.dart';

/// Connects one Android Media3/MediaPlayer or iOS AVPlayer instance to the playback page.
class NativeVideoPlayer extends PlatformPlayer {
  NativeVideoPlayer._(this.options) : super(configuration: const PlayerConfiguration());

  static const _channel = MethodChannel('yingzhou/native_player');
  static const _viewType = 'yingzhou/native_video';
  static final _instances = <int, NativeVideoPlayer>{};
  static int _nextId = 0;

  final PlaybackPreferences options;
  final int id = ++_nextId;
  final _frames = StreamController<void>.broadcast();
  final _style = ValueNotifier<(double, double)>((1, 0));
  final _stats = <Object?, Object?>{};
  int _generation = 0;
  bool _acceptEvents = false;
  bool compatibilityFailure = false;
  bool audioOnly = false;

  Stream<void> get firstFrame => _frames.stream;

  static Future<NativeVideoPlayer> create(PlaybackPreferences options) async {
    final player = NativeVideoPlayer._(options);
    if (_instances.isEmpty) _channel.setMethodCallHandler(_dispatch);
    _instances[player.id] = player;
    try {
      await player._call('create', {
        'backend': options.resolvedKernel.name,
        'decoder': options.effectiveDecoder.name,
        'output': options.effectiveRenderer == PlaybackRenderer.texture ? 'texture' : 'surface',
      });
      return player;
    } catch (_) {
      await player.dispose();
      rethrow;
    }
  }

  static Future<void> _dispatch(MethodCall call) async {
    if (call.method != 'event' || call.arguments is! Map) return;
    final event = call.arguments as Map<Object?, Object?>;
    final player = _instances[event['id']];
    if (player != null && player._acceptEvents && event['generation'] == player._generation) player._event(event);
  }

  Future<void> _call(String method, [Map<String, Object?> values = const {}]) => _channel.invokeMethod<void>(method, {'id': id, ...values});

  void _event(Map<Object?, Object?> event) {
    switch (event['type']) {
      case 'state':
        _stats.addAll(event);
        audioOnly = event['audioOnly'] as bool? ?? audioOnly;
        final volume = event['volume'] as num?;
        _publish(
          state.copyWith(
            playing: event['playing'] as bool?,
            buffering: event['buffering'] as bool?,
            completed: event['completed'] as bool?,
            position: _duration(event['position']),
            duration: _duration(event['duration']),
            buffer: _duration(event['buffer']),
            width: (event['width'] as num?)?.toInt(),
            height: (event['height'] as num?)?.toInt(),
            volume: volume == null ? null : volume.toDouble().clamp(0.0, 1.0) * 100,
            rate: (event['rate'] as num?)?.toDouble(),
          ),
        );
      case 'firstFrame':
        _frames.add(null);
      case 'error':
        compatibilityFailure = {'decoder', 'output'}.contains(event['category']);
        errorController.add(event['message']?.toString() ?? '播放器出错');
      case 'tracks':
        List<Map> tracks(String key) => ((event[key] as List?) ?? const []).whereType<Map>().toList();
        final audio = [
          AudioTrack.auto(),
          AudioTrack.no(),
          for (final t in tracks('audio')) AudioTrack('${t['id']}', t['title'] as String?, t['language'] as String?, codec: t['codec'] as String?),
        ];
        final subs = [
          SubtitleTrack.auto(),
          SubtitleTrack.no(),
          for (final t in tracks('subtitle')) SubtitleTrack('${t['id']}', t['title'] as String?, t['language'] as String?, codec: t['codec'] as String?),
        ];
        final available = Tracks(
          video: [VideoTrack.auto(), VideoTrack.no(), if ((state.width ?? 0) > 0) const VideoTrack('video', null, null)],
          audio: audio,
          subtitle: subs,
        );
        final chosen = state.track.copyWith(
          audio: audio.where((t) => t.id == event['audioId']).firstOrNull ?? AudioTrack.auto(),
          subtitle: subs.where((t) => t.id == event['subtitleId']).firstOrNull ?? SubtitleTrack.no(),
        );
        state = state.copyWith(tracks: available, track: chosen);
        tracksController.add(available);
        trackController.add(chosen);
      case 'subtitle':
        final text = [event['text']?.toString() ?? '', ''];
        state = state.copyWith(subtitle: text);
        subtitleController.add(text);
    }
  }

  static Duration? _duration(Object? value) => value is num ? Duration(milliseconds: value < 0 ? 0 : value.toInt()) : null;

  void _publish(PlayerState next) {
    final last = state;
    state = next;
    if (last.playing != next.playing) playingController.add(next.playing);
    if (last.buffering != next.buffering) bufferingController.add(next.buffering);
    if (last.completed != next.completed) completedController.add(next.completed);
    if (last.position != next.position) positionController.add(next.position);
    if (last.duration != next.duration) durationController.add(next.duration);
    if (last.buffer != next.buffer) bufferController.add(next.buffer);
    if (last.width != next.width) widthController.add(next.width);
    if (last.height != next.height) heightController.add(next.height);
    if (last.volume != next.volume) volumeController.add(next.volume);
    if (last.rate != next.rate) rateController.add(next.rate);
  }

  /// Only report measurements the native backend supplies. A missing property stays unknown.
  String? statistic(String name) {
    final Object? value = switch (name) {
      'video-params/w' => state.width,
      'video-params/h' => state.height,
      'container-fps' => _stats['fps'],
      'video-format' => _stats['format'],
      'video-decoder' => _stats['decoder'],
      'hwdec-current' => switch (_stats['hardware']) {
        true => 'hardware',
        false => 'no',
        _ => null,
      },
      'current-vo' => _stats['output'],
      'display-fps' => _stats['displayFps'],
      'video-params/colormatrix' => _stats['color'],
      'frame-drop-count' => _stats['dropped'],
      'video-bitrate' => _stats['bitrate'],
      'audio-codec-name' => _stats['audioCodec'],
      _ => null,
    };
    return value?.toString();
  }

  void _resetMedia() {
    _stats.clear();
    compatibilityFailure = false;
    audioOnly = false;
    _publish(PlayerState(volume: state.volume, rate: state.rate));
    tracksController.add(state.tracks);
    trackController.add(state.track);
    subtitleController.add(state.subtitle);
  }

  @override
  Future<void> open(Playable playable, {bool play = true}) async {
    final media = switch (playable) {
      Media m => m,
      Playlist p when p.medias.length == 1 => p.medias.single,
      _ => throw UnsupportedError('原生后端每次打开一个视频'),
    };
    _generation++;
    _acceptEvents = true;
    _resetMedia();
    state = state.copyWith(playlist: Playlist([media]));
    playlistController.add(state.playlist);
    try {
      await _call('open', {
        'generation': _generation,
        'url': media.uri,
        'headers': media.httpHeaders ?? const {},
        'play': play,
        'position': media.start?.inMilliseconds ?? 0,
      });
    } on PlatformException catch (error) {
      if (error.code == 'decoder' || error.code == 'output' || error.code == 'unsupported_source') compatibilityFailure = true;
      rethrow;
    }
  }

  @override
  Future<void> stop() async {
    _acceptEvents = false;
    _resetMedia();
    await _call('stop');
  }

  @override
  Future<void> play() => _call('play');
  @override
  Future<void> pause() => _call('pause');
  @override
  Future<void> playOrPause() => state.playing ? pause() : play();
  @override
  Future<void> seek(Duration duration) => _call('seek', {'position': duration.inMilliseconds});

  Future<void> setAspect(String aspect) async {
    if (defaultTargetPlatform == TargetPlatform.android) await _call('setAspect', {'aspect': aspect});
  }

  @override
  Future<void> setVolume(double volume) async {
    await _call('setVolume', {'volume': (volume / 100).clamp(0.0, 1.0)});
    if (_instances.containsKey(id)) _publish(state.copyWith(volume: volume.clamp(0.0, 100.0)));
  }

  @override
  Future<void> setRate(double rate) async {
    await _call('setRate', {'rate': rate});
    if (_instances.containsKey(id)) _publish(state.copyWith(rate: rate));
  }

  @override
  Future<void> setAudioTrack(AudioTrack track) => _call('selectTrack', {'kind': 'audio', 'track': track.id});
  @override
  Future<void> setSubtitleTrack(SubtitleTrack track) async {
    if (track.uri || track.data) return addSubtitle(track);
    await _call('selectTrack', {'kind': 'subtitle', 'track': track.id});
  }

  Future<void> addSubtitle(SubtitleTrack track, [String? format]) async {
    final mime = switch (format?.toLowerCase()) {
      'srt' => 'application/x-subrip',
      'ass' || 'ssa' => 'text/x-ssa',
      'vtt' || 'webvtt' => 'text/vtt',
      'ttml' => 'application/ttml+xml',
      _ when track.data => track.id.trimLeft().startsWith('WEBVTT') ? 'text/vtt' : 'application/x-subrip',
      _ => null,
    };
    final url = track.data ? Uri.dataFromBytes(utf8.encode(track.id), mimeType: mime ?? 'application/x-subrip').toString() : track.id;
    await _call('addSubtitle', {'url': url, 'title': track.title, 'language': track.language, 'mime': ?mime});
  }

  void setSubtitleStyle(String name, String value) {
    final number = double.tryParse(value);
    if (number == null) return;
    if (name == 'sub-scale') _style.value = (number, _style.value.$2);
    if (name == 'sub-pos') _style.value = (_style.value.$1, (100 - number) / 100);
  }

  Widget buildView() {
    final params = <String, Object>{'id': id};
    final Widget video;
    if (defaultTargetPlatform == TargetPlatform.iOS) {
      video = UiKitView(
        viewType: _viewType,
        creationParams: params,
        creationParamsCodec: const StandardMessageCodec(),
        hitTestBehavior: PlatformViewHitTestBehavior.transparent,
      );
    } else {
      video = PlatformViewLink(
        viewType: _viewType,
        surfaceFactory: (_, controller) => AndroidViewSurface(
          controller: controller as AndroidViewController,
          gestureRecognizers: const <Factory<OneSequenceGestureRecognizer>>{},
          hitTestBehavior: PlatformViewHitTestBehavior.transparent,
        ),
        onCreatePlatformView: (args) =>
            PlatformViewsService.initExpensiveAndroidView(
                id: args.id,
                viewType: _viewType,
                layoutDirection: TextDirection.ltr,
                creationParams: params,
                creationParamsCodec: const StandardMessageCodec(),
              )
              ..addOnPlatformViewCreatedListener(args.onPlatformViewCreated)
              ..create(),
      );
    }
    return Stack(
      fit: StackFit.expand,
      children: [
        video,
        IgnorePointer(
          child: StreamBuilder<List<String>>(
            stream: stream.subtitle,
            initialData: state.subtitle,
            builder: (_, snapshot) {
              final text = (snapshot.data ?? const []).where((s) => s.isNotEmpty).join('\n');
              if (text.isEmpty) return const SizedBox.shrink();
              return ValueListenableBuilder<(double, double)>(
                valueListenable: _style,
                builder: (_, style, _) => FractionalTranslation(
                  translation: Offset(0, -style.$2),
                  child: Align(
                    alignment: Alignment.bottomCenter,
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
                      child: Text(
                        text,
                        textAlign: TextAlign.center,
                        style: TextStyle(fontSize: 22 * style.$1, color: const Color(0xFFFFFFFF), backgroundColor: const Color(0xA6000000)),
                      ),
                    ),
                  ),
                ),
              );
            },
          ),
        ),
      ],
    );
  }

  @override
  Future<void> dispose() async {
    _instances.remove(id);
    _acceptEvents = false;
    try {
      await _call('dispose');
    } on PlatformException {
      // The host may already have torn the session down.
    } on MissingPluginException {
      // Creation also fails if no native host is registered.
    } finally {
      await _frames.close();
      _style.dispose();
      await super.dispose();
    }
  }
}
