import 'package:media_kit/media_kit.dart';

Future<String> readNativeMpvProperty(NativePlayer player, String name) => player.getProperty(name);
Future<void> writeNativeMpvProperty(NativePlayer player, String name, String value) => player.setProperty(name, value);
