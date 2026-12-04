import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'settings.dart';

enum PlaybackKernel {
  auto('推荐'),
  media3('Media3（ExoPlayer）'),
  system('Android 系统播放器'),
  mpv('mpv'),
  avplayer('Apple 系统播放器（AVPlayer）'),
  browser('浏览器播放器');

  const PlaybackKernel(this.label);
  final String label;
}

enum PlaybackDecoder { auto, hardware, software }

enum PlaybackRenderer { auto, surface, texture, gpu, embed }

@immutable
class PlaybackPreferences {
  const PlaybackPreferences({
    this.kernel = PlaybackKernel.auto,
    this.decoder = PlaybackDecoder.auto,
    this.renderer = PlaybackRenderer.auto,
    this.mpvOptions = '',
    this.externalByDefault = false,
  });

  final PlaybackKernel kernel;
  final PlaybackDecoder decoder;
  final PlaybackRenderer renderer;
  final String mpvOptions;
  final bool externalByDefault;

  List<PlaybackKernel> get availableKernels {
    if (kIsWeb) return const [PlaybackKernel.auto, PlaybackKernel.browser];
    return switch (defaultTargetPlatform) {
      TargetPlatform.android => const [PlaybackKernel.auto, PlaybackKernel.media3, PlaybackKernel.system, PlaybackKernel.mpv],
      TargetPlatform.iOS => const [PlaybackKernel.auto, PlaybackKernel.avplayer, PlaybackKernel.mpv],
      _ => const [PlaybackKernel.auto, PlaybackKernel.mpv],
    };
  }

  PlaybackKernel get resolvedKernel => kernel != PlaybackKernel.auto && availableKernels.contains(kernel) ? kernel : availableKernels[1];

  List<PlaybackDecoder> get availableDecoders => switch (resolvedKernel) {
    PlaybackKernel.media3 || PlaybackKernel.mpv => PlaybackDecoder.values,
    _ => const [PlaybackDecoder.auto],
  };

  PlaybackDecoder get effectiveDecoder => availableDecoders.contains(decoder) ? decoder : PlaybackDecoder.auto;

  List<PlaybackRenderer> get availableRenderers {
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
      if (resolvedKernel == PlaybackKernel.mpv) {
        return [PlaybackRenderer.auto, PlaybackRenderer.gpu, if (effectiveDecoder != PlaybackDecoder.software) PlaybackRenderer.embed];
      }
      return const [PlaybackRenderer.auto, PlaybackRenderer.surface, PlaybackRenderer.texture];
    }
    return const [PlaybackRenderer.auto];
  }

  PlaybackRenderer get effectiveRenderer => availableRenderers.contains(renderer) ? renderer : PlaybackRenderer.auto;

  bool get supportsExternal => kIsWeb || defaultTargetPlatform != TargetPlatform.fuchsia;

  PlaybackPreferences copyWith({PlaybackKernel? kernel, PlaybackDecoder? decoder, PlaybackRenderer? renderer, String? mpvOptions, bool? externalByDefault}) =>
      PlaybackPreferences(
        kernel: kernel ?? this.kernel,
        decoder: decoder ?? this.decoder,
        renderer: renderer ?? this.renderer,
        mpvOptions: mpvOptions ?? this.mpvOptions,
        externalByDefault: externalByDefault ?? this.externalByDefault,
      );

  static const _key = 'player.playbackOptions';

  static PlaybackPreferences load(SettingsStore store) {
    final value = store.getString(_key);
    if (value == null) return const PlaybackPreferences();
    try {
      final map = jsonDecode(value);
      if (map is! Map<String, dynamic>) return const PlaybackPreferences();
      final options = map['mpvOptions'];
      final saved = PlaybackPreferences(
        kernel: PlaybackKernel.values.asNameMap()[map['kernel']] ?? PlaybackKernel.auto,
        decoder: PlaybackDecoder.values.asNameMap()[map['decoder']] ?? PlaybackDecoder.auto,
        renderer: PlaybackRenderer.values.asNameMap()[map['renderer']] ?? PlaybackRenderer.auto,
        mpvOptions: options is String && validateMpvOptions(options) == null ? options : '',
        externalByDefault: map['external'] == true,
      );
      return saved.availableKernels.contains(saved.kernel)
          ? saved
          : saved.copyWith(kernel: PlaybackKernel.auto, decoder: PlaybackDecoder.auto, renderer: PlaybackRenderer.auto);
    } on FormatException {
      return const PlaybackPreferences();
    }
  }

  Future<void> save(SettingsStore store) => store.setString(
    _key,
    jsonEncode({'kernel': kernel.name, 'decoder': decoder.name, 'renderer': renderer.name, 'mpvOptions': mpvOptions, 'external': externalByDefault}),
  );

  /// Display and audio properties that can be applied to a running libmpv player.
  /// Source networking, output surfaces and playback state have dedicated controls.
  static const mpvOptionNames = [
    'deinterlace',
    'scale',
    'dscale',
    'cscale',
    'video-sync',
    'interpolation',
    'audio-spdif',
    'deband',
    'correct-downscaling',
    'sigmoid-upscaling',
  ];

  static Map<String, String> _parse(String text) {
    final result = <String, String>{};
    for (final raw in const LineSplitter().convert(text)) {
      final line = raw.trim();
      if (line.isEmpty || line.startsWith('#')) continue;
      final equals = line.indexOf('=');
      if (equals <= 0 || equals == line.length - 1) throw const FormatException('请每行填写一个 参数=值');
      final name = line.substring(0, equals).trim();
      if (!mpvOptionNames.contains(name)) throw FormatException('不支持的播放参数 $name');
      final value = line.substring(equals + 1).trim();
      if (value.isEmpty || value.contains('\u0000')) throw FormatException('请填写 $name 的值');
      result[name] = value;
    }
    return result;
  }

  static String? validateMpvOptions(String text) {
    try {
      _parse(text);
      return null;
    } on FormatException catch (error) {
      return error.message;
    }
  }

  Map<String, String> get parsedMpvOptions => _parse(mpvOptions);

  @override
  bool operator ==(Object other) =>
      other is PlaybackPreferences &&
      kernel == other.kernel &&
      decoder == other.decoder &&
      renderer == other.renderer &&
      mpvOptions == other.mpvOptions &&
      externalByDefault == other.externalByDefault;

  @override
  int get hashCode => Object.hash(kernel, decoder, renderer, mpvOptions, externalByDefault);
}
