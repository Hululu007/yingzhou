import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tvbox_client/app_state.dart';
import 'package:tvbox_client/engine/engine_client.dart';
import 'package:tvbox_client/main.dart';
import 'package:tvbox_client/player_backend.dart';
import 'package:tvbox_client/settings.dart';
import 'package:tvbox_client/ui/device_form.dart';
import 'package:tvbox_client/ui/user_mode.dart';

import 'fake_engine.dart';

void main() {
  testWidgets('a paused VOD switches engines on the same resolved stream with its headers and position', (tester) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    const channel = MethodChannel('yingzhou/native_player');
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    final resolves = <String>[];
    const headers = {'Referer': 'https://catalogue.example/film', 'User-Agent': 'TV player test'};
    final httpClient = fakeEngine(hasConfig: true, resolved: resolves, playHeaders: headers);
    final settings = MemorySettings();
    await settings.setString(UserModeController.key, UserMode.standard.name);
    final app = AppState(
      clientFactory: (url) => EngineClient(url, httpClient: httpClient),
      settings: settings,
      playerBackend: () => (player: createPlaybackBackend().player, view: const SizedBox.expand()),
    );
    tester.view.physicalSize = const Size(800, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    Future<void> pass() async {
      for (var i = 0; i < 5; i++) { await tester.pump(const Duration(milliseconds: 100)); }
    }

    Future<void> tap(Finder finder) async {
      await tester.ensureVisible(finder);
      await tester.tap(finder);
      await pass();
    }

    Future<void> event(MethodCall open, String type, [Map<String, Object?> payload = const {}]) async {
      final args = open.arguments as Map;
      final data = const StandardMethodCodec().encodeMethodCall(MethodCall('event', {'id': args['id'], 'generation': args['generation'], 'type': type, ...payload}));
      await messenger.handlePlatformMessage(channel.name, data, (_) {});
      await tester.pump();
    }

    await tester.pumpWidget(DeviceFormScope.fixed(DeviceForm.phone, child: TvboxApp(state: app)));
    await tester.pumpAndSettle();
    await tap(find.text('推荐片'));
    await tap(find.byKey(const Key('detail-playback-options')));
    await tap(find.byKey(const Key('播放器-media3')));
    await tap(find.byKey(const Key('playback-apply')));
    final original = calls.lastWhere((c) => c.method == 'open');
    expect(original.arguments['headers'], headers);
    expect(calls.lastWhere((c) => c.method == 'create').arguments['backend'], 'media3');
    await event(original, 'state', {'playing': true, 'duration': 600000, 'position': 42000, 'width': 1920, 'height': 1080});
    await event(original, 'firstFrame');
    await tap(find.byIcon(Icons.pause_rounded).first);
    expect(calls.lastWhere((c) => c.method == 'pause').arguments['id'], original.arguments['id']);
    await event(original, 'state', {'playing': false, 'position': 42000});
    await tap(find.byKey(const Key('phone-backend')));
    await tap(find.byKey(const Key('播放器-system')));
    await tap(find.byKey(const Key('playback-apply')));
    for (var i = 0; i < 30 && calls.where((c) => c.method == 'open').length < 2; i++) {
      // Let the binding dispatch cancellation of the previous host subscriptions.
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(resolves, hasLength(1));
    expect(calls.where((c) => c.method == 'open'), hasLength(2), reason: '$calls; player errors: ${tester.widgetList<Text>(find.byType(Text)).map((t) => t.data).whereType<String>().where((s) => s.contains('播放') || s.contains('出错'))}');
    final reopened = calls.lastWhere((c) => c.method == 'open');
    expect(calls.lastWhere((c) => c.method == 'create').arguments['backend'], 'system');
    expect(reopened.arguments['url'], original.arguments['url']);
    expect(reopened.arguments['headers'], headers);
    expect(reopened.arguments['play'], isFalse);
    await event(reopened, 'state', {'playing': false, 'duration': 600000});
    expect(calls.lastWhere((c) => c.method == 'seek').arguments['position'], 42000);
    await tester.pumpWidget(const SizedBox());
    await pass();
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));
}
