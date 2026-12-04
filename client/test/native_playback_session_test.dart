import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart';
import 'package:tvbox_client/pages/player_dev.dart';
import 'package:tvbox_client/playback_preferences.dart';
import 'package:tvbox_client/player_backend.dart';

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('yingzhou/native_player');
  final messenger = binding.defaultBinaryMessenger;
  final requests = <MethodCall>[];

  setUp(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    requests.clear();
    messenger.setMockMethodCallHandler(channel, (call) async {
      requests.add(call);
      return null;
    });
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
    debugDefaultTargetPlatformOverride = null;
  });

  Future<void> event(MethodCall open, String type, [Map<String, Object?> fields = const {}]) async {
    final args = open.arguments as Map;
    final data = const StandardMethodCodec().encodeMethodCall(
      MethodCall('event', {'id': args['id'], 'generation': args['generation'], 'type': type, ...fields}),
    );
    await messenger.handlePlatformMessage(channel.name, data, (_) {});
    await Future<void>.delayed(Duration.zero);
  }

  test('mpv desktop defaults select the platform accelerator, software explicitly disables it', () {
    for (final (platform, hwdec) in [(TargetPlatform.windows, 'd3d11va,auto'), (TargetPlatform.macOS, 'videotoolbox,auto'), (TargetPlatform.linux, 'auto')]) {
      debugDefaultTargetPlatformOverride = platform;
      expect(const PlaybackPreferences().resolvedKernel, PlaybackKernel.mpv);
      expect(androidVideoConfiguration().hwdec, hwdec);
      expect(androidVideoConfiguration(const PlaybackPreferences(decoder: PlaybackDecoder.software)).hwdec, 'no');
    }
  });

  test('a stop or disposal cancels an open queued behind selection', () async {
    final player = createPlaybackBackend().player;
    final session = PlaybackSession.forPlayer(player)!;
    final creating = Completer<void>();
    final releaseCreate = Completer<void>();
    messenger.setMockMethodCallHandler(channel, (call) async {
      requests.add(call);
      if (call.method == 'create') { creating.complete(); await releaseCreate.future; }
      return null;
    });
    final selecting = session.select(const PlaybackPreferences());
    final opening = player.open(Media('https://example.org/stale'));
    await creating.future;
    final stopping = player.stop();
    releaseCreate.complete();
    await Future.wait([selecting, opening, stopping]);
    expect(requests.map((c) => c.method), ['create', 'stop']);
    final cancelled = player.open(Media('https://example.org/disposed'));
    await Future.wait([cancelled, player.dispose()]);
    expect(requests.last.method, 'dispose');
    expect(requests.where((c) => c.method == 'open'), isEmpty);
  });

  test('reopening or switching engines keeps subscribers and ignores stale frames and errors', () async {
    final player = createPlaybackBackend().player;
    final session = PlaybackSession.forPlayer(player)!;
    final positions = <Duration>[];
    final errors = <String>[];
    var frames = 0;
    final subs = [player.stream.position.listen(positions.add), player.stream.error.listen(errors.add), session.firstFrame.listen((_) => frames++)];
    addTearDown(() async {
      for (final sub in subs) {
        await sub.cancel();
      }
      await player.dispose();
    });
    const options = PlaybackPreferences(decoder: PlaybackDecoder.software, renderer: PlaybackRenderer.texture);
    await player.setVolume(40);
    await session.select(options);
    await session.select(options);
    expect(requests.where((call) => call.method == 'create'), hasLength(1));
    expect(requests.first.arguments, containsPair('backend', 'media3'));
    expect(requests.first.arguments, containsPair('decoder', 'software'));
    expect(requests.first.arguments, containsPair('output', 'texture'));
    await player.open(Media('https://example.org/1', httpHeaders: {'Referer': 'https://example.org'}));
    final first = requests.last;
    expect(first.arguments['headers'], {'Referer': 'https://example.org'});
    await event(first, 'state', {'position': 2000, 'width': 3840, 'hardware': false});
    expect(positions.last.inSeconds, 2);
    expect(await readMpvProperty(player, 'hwdec-current'), 'no');
    expect(frames, 0);
    await event(first, 'firstFrame');
    expect(frames, 1);
    await player.open(Media('https://example.org/2'));
    final second = requests.last;
    await event(first, 'error', {'category': 'decoder', 'message': 'outdated'});
    await event(first, 'firstFrame');
    expect(errors, isEmpty);
    expect(frames, 1);
    await event(second, 'error', {'category': 'source', 'message': 'http'});
    expect(session.compatibilityFailure, isFalse);
    await event(second, 'error', {'category': 'output', 'message': 'surface'});
    expect(session.compatibilityFailure, isTrue);
    await session.select(const PlaybackPreferences(kernel: PlaybackKernel.system));
    expect(requests.lastWhere((c) => c.method == 'setVolume').arguments['volume'], .4);
    await player.open(Media('https://example.org/2'));
    await event(second, 'state', {'position': 99999});
    await event(requests.last, 'state', {'position': 5000});
    expect(positions.last.inSeconds, 5);
    expect(positions, isNot(contains(const Duration(milliseconds: 99999))));
  });
}
