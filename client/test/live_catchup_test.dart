import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';
import 'package:tvbox_client/app_state.dart';
import 'package:tvbox_client/engine/engine_client.dart';
import 'package:tvbox_client/engine/live_models.dart';
import 'package:tvbox_client/main.dart';
import 'package:tvbox_client/playback_preferences.dart';
import 'package:tvbox_client/player_backend.dart';
import 'package:tvbox_client/settings.dart';

import 'fake_engine.dart';
import 'fake_player.dart';

/// Catch-up on the live page: the fake engine's 回看台 has two days of it, 普通台 none.
void main() {
  late FakePlayer player;

  Future<void> pass(WidgetTester tester, Duration time) async {
    for (var t = Duration.zero; t < time; t += const Duration(milliseconds: 100)) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> openLive(WidgetTester tester, {PlayerBackendFactory? backend, SettingsStore? store}) async {
    tester.view.physicalSize = const Size(1600, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    player = FakePlayer();
    final engine = fakeEngine(hasConfig: true);
    await tester.pumpWidget(
      TvboxApp(
        state: AppState(clientFactory: (url) => EngineClient(url, httpClient: engine), settings: store, playerBackend: backend ?? () => player.backend()),
      ),
    );
    await pass(tester, const Duration(seconds: 1));
    await tester.tap(find.text('直播').first);
    await pass(tester, const Duration(seconds: 1));
  }

  String yesterday() => chinaDate(DateTime.now(), daysAgo: 1).substring(5);

  testWidgets('a native live stream waits for video and retries a compatibility error once, on the same URL', (tester) async {
    final session = _LiveSession();
    await openLive(tester, backend: session.backend);
    final opening = find.text('正在打开线路 1…');
    expect(opening, findsOneWidget);
    session.reportPosition(const Duration(seconds: 2));
    await pass(tester, const Duration(milliseconds: 250));
    expect(opening, findsOneWidget);
    session.frames.add(null);
    await pass(tester, const Duration(milliseconds: 250));
    expect(opening, findsNothing);
    session.fail(compatibility: true);
    await pass(tester, const Duration(milliseconds: 500));
    expect(session.kernels, [PlaybackKernel.auto, PlaybackKernel.mpv]);
    expect(session.opened.last.uri, session.opened.first.uri);
    session.fail(compatibility: true);
    await pass(tester, const Duration(milliseconds: 250));
    expect(session.opened, hasLength(2));
    await tester.tap(find.text('普通台').first);
    await pass(tester, const Duration(milliseconds: 500));
    session.frames.add(null);
    await tester.pump();
    expect(session.current.playing, isTrue);
    session.fail(compatibility: false);
    await pass(tester, const Duration(milliseconds: 250));
    expect(session.kernels, [PlaybackKernel.auto, PlaybackKernel.mpv, PlaybackKernel.auto]);
    expect(find.text('线路 1 播放中断'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets('a known video whose clock advances without a native frame gets one output fallback', (tester) async {
    final session = _LiveSession();
    await openLive(tester, backend: session.backend);
    session.current = PlayerState(playing: true, width: 3840, height: 2160);
    session.reportPosition(const Duration(seconds: 1));
    session.reportPosition(const Duration(seconds: 2));
    await tester.pump();
    await tester.pump(const Duration(seconds: 16));
    await tester.pump();
    expect(session.kernels, [PlaybackKernel.auto, PlaybackKernel.mpv]);
    expect(session.opened.last.uri, session.opened.first.uri);
    await tester.pump(const Duration(seconds: 16));
    await tester.pump();
    expect(session.opened, hasLength(2));
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets('switching a paused catch-up keeps its timestamp; returning to live opens at the live edge', (tester) async {
    final session = _LiveSession();
    await openLive(tester, backend: session.backend);
    await tester.tap(find.widgetWithText(ChoiceChip, '昨天'));
    await pass(tester, const Duration(milliseconds: 300));
    await tester.tap(find.text('${yesterday()} 节目 2'));
    await pass(tester, const Duration(milliseconds: 300));
    final catchupUrl = session.opened.last.uri;
    session.frames.add(null);
    session.current = PlayerState(position: const Duration(minutes: 7), playing: false);
    await pass(tester, const Duration(milliseconds: 300));
    await tester.tap(find.byKey(const Key('live-playback-options')));
    await pass(tester, const Duration(milliseconds: 400));
    await tester.tap(find.byKey(const Key('播放器-mpv')));
    await tester.tap(find.byKey(const Key('playback-apply')));
    await pass(tester, const Duration(milliseconds: 400));
    expect(session.opened.last.uri, catchupUrl);
    expect(session.opened.last.start, const Duration(minutes: 7));
    expect(session.playOnOpen.last, isFalse);
    await tester.tap(find.byKey(const Key('back-to-live')));
    await pass(tester, const Duration(milliseconds: 300));
    expect(session.opened.last.start, isNull);
    expect(session.playOnOpen.last, isTrue);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets('an external default plays the channel once and returning to the live tab does not relaunch it', (tester) async {
    final store = MemorySettings();
    await const PlaybackPreferences(externalByDefault: true).save(store);
    const native = MethodChannel('yingzhou/native_player');
    final launches = <Map>[];
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(native, (call) async {
      if (call.method != 'openExternal') return null;
      launches.add(call.arguments as Map);
      return true;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(native, null));
    await openLive(tester, store: store);
    expect(launches.single['url'], 'https://cdn.test/live/a.m3u8');
    await tester.tap(find.text('首页').first);
    await pass(tester, const Duration(milliseconds: 300));
    await tester.tap(find.text('直播').first);
    await pass(tester, const Duration(milliseconds: 500));
    expect(launches, hasLength(1));
    expect(player.opened, isEmpty);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('a past programme of a channel with catch-up plays back with a seek bar; one click goes back to live', (tester) async {
    await openLive(tester);
    expect(player.opened, ['https://cdn.test/live/a.m3u8'], reason: 'the first channel plays live');
    expect(find.byKey(const Key('back-to-live')), findsNothing);

    // Today back to the two days the channel allows.
    expect(find.widgetWithText(ChoiceChip, '今天'), findsOneWidget);
    expect(find.widgetWithText(ChoiceChip, '昨天'), findsOneWidget);
    expect(find.widgetWithText(ChoiceChip, '前天'), findsOneWidget);
    expect(find.byType(ChoiceChip), findsNWidgets(3), reason: 'no further back than the channel allows');

    await tester.tap(find.widgetWithText(ChoiceChip, '昨天'));
    await pass(tester, const Duration(milliseconds: 500));
    expect(find.text('${yesterday()} 节目 1'), findsOneWidget, reason: 'yesterday\'s guide');
    expect(find.text('回看'), findsWidgets, reason: 'every programme of yesterday can be played back');

    await tester.tap(find.text('${yesterday()} 节目 2'));
    await pass(tester, const Duration(seconds: 1));
    final start = DateTime.parse('${chinaDate(DateTime.now(), daysAgo: 1)}T02:00:00+08:00');
    final end = start.add(const Duration(hours: 2));
    expect(player.opened.last, 'https://cdn.test/catchup/a.m3u8?start=${start.millisecondsSinceEpoch}&end=${end.millisecondsSinceEpoch}');
    expect(find.byKey(const Key('back-to-live')), findsOneWidget);
    expect(find.text('回看中'), findsOneWidget, reason: 'the programme being played back is marked in the guide');
    expect(find.byKey(const Key('catchup-seek')), findsOneWidget);

    // The seek bar moves the playback.
    final slider = tester.widget<Slider>(find.byKey(const Key('catchup-seek')));
    slider.onChanged!(slider.max / 2);
    expect(player.seeks.last, const Duration(minutes: 20), reason: 'half of the 40 minutes the fake media lasts');

    await tester.tap(find.byKey(const Key('back-to-live')));
    await pass(tester, const Duration(seconds: 1));
    expect(player.opened.last, 'https://cdn.test/live/a.m3u8');
    expect(find.byKey(const Key('back-to-live')), findsNothing);
    expect(find.byKey(const Key('catchup-seek')), findsNothing);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('changing channel goes back to live, and a channel without catch-up has no days or marks', (tester) async {
    await openLive(tester);
    await tester.tap(find.widgetWithText(ChoiceChip, '昨天'));
    await pass(tester, const Duration(milliseconds: 500));
    await tester.tap(find.text('${yesterday()} 节目 3'));
    await pass(tester, const Duration(seconds: 1));
    expect(find.byKey(const Key('back-to-live')), findsOneWidget);

    await tester.tap(find.text('普通台').first);
    await pass(tester, const Duration(seconds: 1));
    expect(player.opened.last, 'https://cdn.test/live/b.m3u8');
    expect(find.byKey(const Key('back-to-live')), findsNothing);
    expect(find.widgetWithText(ChoiceChip, '昨天'), findsNothing, reason: 'no days to choose from');
    expect(find.text('回看'), findsNothing, reason: 'nothing is marked for playing back');
    expect(find.text('直播中'), findsOneWidget, reason: 'today\'s guide, as before');

    // Clicking a programme that has ended does nothing on such a channel.
    // The programme before the one on air (in view: the guide scrolls to the current one). Before 02:00 in China
    // there is none, and this is skipped.
    final current = DateTime.now().toUtc().add(const Duration(hours: 8)).hour ~/ 2;
    final ended = find.text('${chinaDate(DateTime.now()).substring(5)} 节目 $current');
    if (current >= 1) {
      await tester.tap(ended.first);
      await pass(tester, const Duration(milliseconds: 500));
      expect(player.opened.last, 'https://cdn.test/live/b.m3u8');
    }
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
  });
}

class _LiveSession extends PlaybackSession {
  final frames = StreamController<void>.broadcast();
  final kernels = <PlaybackKernel>[];
  final opened = <Media>[];
  final playOnOpen = <bool>[];
  var current = PlayerState();
  var compatibleError = false;

  PlayerBackend backend() => (player: Player(platformPlayer: this), view: const ColoredBox(color: Colors.black));

  @override
  PlayerState get state => current;
  @override
  bool get reportsFirstFrame => true;
  @override
  Stream<void> get firstFrame => frames.stream;
  @override
  bool get compatibilityFailure => compatibleError;
  @override
  PlaybackKernel get kernel => kernels.last;

  void reportPosition(Duration position) => positionController.add(position);

  void fail({required bool compatibility}) {
    compatibleError = compatibility;
    errorController.add('播放失败');
  }

  @override
  Future<void> select(PlaybackPreferences options) async => kernels.add(options.kernel);

  @override
  Future<void> open(Playable playable, {bool play = true}) async {
    compatibleError = false;
    opened.add(playable as Media);
    playOnOpen.add(play);
    current = PlayerState(playing: play);
  }

  @override
  Future<void> dispose() async {
    await frames.close();
    await super.dispose();
  }
}
