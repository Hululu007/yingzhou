import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tvbox_client/app_state.dart';
import 'package:tvbox_client/pages/playback_options.dart';
import 'package:tvbox_client/playback_preferences.dart';
import 'package:tvbox_client/settings.dart';
import 'package:tvbox_client/ui/device_form.dart';
import 'package:tvbox_client/ui/tv/tv_app.dart';
import 'package:tvbox_client/ui/user_mode.dart';

void main() {
  final android = TargetPlatformVariant.only(TargetPlatform.android);

  Future<MemorySettings> mount(WidgetTester tester, UserMode mode, {DeviceForm form = DeviceForm.phone, PlaybackPreferences? initial, ValueChanged<PlaybackChoice?>? onChoice}) async {
    final settings = MemorySettings();
    await settings.setString(UserModeController.key, mode.name);
    await initial?.save(settings);
    final state = AppState(clientFactory: (_) => throw UnimplementedError(), settings: settings);
    await tester.pumpWidget(
      DeviceFormScope.fixed(
        form,
        child: AppScope(
          state: state,
          child: MaterialApp(
            builder: (context, child) => TvAppFrame(child: child!),
            home: Scaffold(
              body: Builder(
                builder: (context) => Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const PlaybackSettings(),
                    TextButton(
                      onPressed: () async => onChoice?.call(await showPlaybackOptions(context, initial: PlaybackPreferences.load(settings))),
                      child: const Text('选择播放器'),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    return settings;
  }

  Future<void> tap(WidgetTester tester, Finder item) async {
    await tester.ensureVisible(item);
    await tester.tap(item);
    await tester.pumpAndSettle();
  }

  testWidgets('电视简单模式用方向键和 OK 选择本次内核，返回键取消', (tester) async {
    PlaybackChoice? choice;
    final store = await mount(tester, UserMode.simple, form: DeviceForm.tv, onChoice: (v) => choice = v);
    await tap(tester, find.text('选择播放器'));
    expect(find.byKey(const Key('播放器-mpv')), findsOneWidget);
    expect(find.byKey(const Key('playback-external')), findsOneWidget);
    expect(find.text('解码方式'), findsNothing);
    expect(find.byKey(const Key('playback-mpv-options')), findsNothing);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.select);
    await tester.pumpAndSettle();
    expect(choice?.options.kernel, PlaybackKernel.system);
    expect(PlaybackPreferences.load(store).kernel, PlaybackKernel.auto);

    await tap(tester, find.text('选择播放器'));
    await tester.sendKeyEvent(LogicalKeyboardKey.goBack, platform: 'android', physicalKey: PhysicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(choice, isNull);
    expect(find.byKey(const Key('playback-options')), findsNothing);
  }, variant: android);

  testWidgets('global external preference persists and an internal session override leaves it intact', (tester) async {
    PlaybackChoice? session;
    final store = await mount(tester, UserMode.standard, onChoice: (v) => session = v);
    await tap(tester, find.byKey(const Key('playback-defaults')));
    await tap(tester, find.byKey(const Key('playback-external')));
    await tap(tester, find.byKey(const Key('playback-apply')));
    expect(PlaybackPreferences.load(store).externalByDefault, isTrue);
    expect(find.descendant(of: find.byKey(const Key('playback-defaults')), matching: find.text('第三方播放器')), findsOneWidget);

    await tap(tester, find.text('选择播放器'));
    await tap(tester, find.byKey(const Key('播放器-system')));
    expect(find.text('解码方式'), findsNothing);
    await tap(tester, find.byKey(const Key('视频输出-surface')));
    await tap(tester, find.byKey(const Key('playback-apply')));
    expect(session, (options: const PlaybackPreferences(kernel: PlaybackKernel.system, renderer: PlaybackRenderer.surface), external: false));
    expect(PlaybackPreferences.load(store).externalByDefault, isTrue);

    await tap(tester, find.byKey(const Key('playback-defaults')));
    await tap(tester, find.byKey(const Key('播放器-media3')));
    await tap(tester, find.byKey(const Key('playback-apply')));
    expect(PlaybackPreferences.load(store).externalByDefault, isFalse);
    await tap(tester, find.text('选择播放器'));
    await tap(tester, find.byKey(const Key('playback-external')));
    expect(session?.external, isTrue);
    expect(PlaybackPreferences.load(store).externalByDefault, isFalse);
  }, variant: android);

  testWidgets('developer mode validates mpv options and removes direct MediaCodec output with software decoding', (tester) async {
    final store = await mount(tester, UserMode.developer);
    await tap(tester, find.byKey(const Key('playback-defaults')));
    await tap(tester, find.byKey(const Key('播放器-mpv')));
    await tap(tester, find.byKey(const Key('视频输出-embed')));
    await tap(tester, find.byKey(const Key('解码方式-software')));
    expect(find.byKey(const Key('视频输出-embed')), findsNothing);
    final field = find.byKey(const Key('playback-mpv-options'));
    await tester.ensureVisible(field);
    await tester.enterText(field, 'typo=value');
    await tester.pump();
    expect(tester.widget<FilledButton>(find.byKey(const Key('playback-apply'))).onPressed, isNull);
    await tester.enterText(field, 'scale=bilinear');
    await tester.pump();
    await tap(tester, find.byKey(const Key('playback-apply')));
    expect(PlaybackPreferences.load(store), const PlaybackPreferences(kernel: PlaybackKernel.mpv, decoder: PlaybackDecoder.software, mpvOptions: 'scale=bilinear'));
  }, variant: android);

  testWidgets('Apple playback offers its native player and hides Android renderers', (tester) async {
    await mount(tester, UserMode.standard);
    await tap(tester, find.byKey(const Key('playback-defaults')));
    expect(find.byKey(const Key('播放器-avplayer')), findsOneWidget);
    expect(find.byKey(const Key('播放器-media3')), findsNothing);
    expect(find.byKey(const Key('播放器-system')), findsNothing);
    expect(find.text('视频输出'), findsNothing);
    expect(find.text('解码方式'), findsNothing);
    await tap(tester, find.byKey(const Key('播放器-mpv')));
    expect(find.text('解码方式'), findsOneWidget);
    expect(find.byKey(const Key('playback-mpv-options')), findsNothing);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));
}
