import 'package:media_kit/media_kit.dart';

// media_kit supplies a NativePlayer type on Web for API compatibility. Browser playback has no libmpv properties.
Future<String> readNativeMpvProperty(NativePlayer player, String name) async => '';
Future<void> writeNativeMpvProperty(NativePlayer player, String name, String value) async {}
