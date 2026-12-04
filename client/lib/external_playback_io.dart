import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

Future<void> openVideo(String url, Map<String, String> headers, String title, Duration position) async {
  if (headers.entries.any((entry) => '${entry.key}${entry.value}'.contains(RegExp(r'[\r\n\x00]')))) throw const FormatException('片源的请求头无效');
  // mpv accepts the complete header set. A playlist opened through the desktop's video association
  // can carry VLC's standard user-agent and referrer options, but cannot convey arbitrary HTTP headers.
  final args = [
    for (final entry in headers.entries) '--http-header-fields-append=${entry.key}: ${entry.value}',
    if (position > Duration.zero) '--start=${position.inMilliseconds / 1000}',
    '--',
    url,
  ];
  try {
    await Process.start('mpv', args, mode: ProcessStartMode.detached);
    return;
  } on ProcessException {
    // Use the user's registered playlist player when mpv is not installed on PATH.
  }
  final options = <String>[];
  for (final entry in headers.entries) {
    final name = switch (entry.key.toLowerCase()) {
      'referer' => 'http-referrer',
      'user-agent' => 'http-user-agent',
      _ => null,
    };
    if (name == null) throw const FormatException('这个片源需要带请求头播放。请使用内置播放器、经引擎播放或安装 mpv');
    options.add('#EXTVLCOPT:$name=${entry.value}');
  }
  final folder = Directory('${(await getTemporaryDirectory()).path}${Platform.pathSeparator}external-playback');
  await folder.create(recursive: true);
  await for (final entry in folder.list(followLinks: false)) {
    if (entry is File && (await entry.lastModified()).isBefore(DateTime.now().subtract(const Duration(days: 1)))) {
      try {
        await entry.delete();
      } on FileSystemException {
        /* Another player still has the file open. */
      }
    }
  }
  final playlist = File('${folder.path}${Platform.pathSeparator}${DateTime.now().microsecondsSinceEpoch}.m3u8');
  final label = title.replaceAll(RegExp(r'[\r\n\x00]'), ' ');
  await playlist.writeAsString(
    ['#EXTM3U', '#EXTINF:-1,$label', ...options, if (position > Duration.zero) '#EXTVLCOPT:start-time=${position.inMilliseconds / 1000}', url, ''].join('\n'),
    encoding: utf8,
  );
  final ProcessResult result;
  if (Platform.isWindows) {
    result = await Process.run('rundll32.exe', ['shell32.dll,OpenAs_RunDLL', playlist.path]);
  } else {
    result = await Process.run(Platform.isMacOS ? '/usr/bin/open' : 'xdg-open', [playlist.path]);
  }
  if (result.exitCode != 0) throw const FormatException('没有找到能打开播放列表的应用');
}
