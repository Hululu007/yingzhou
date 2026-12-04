import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'external_playback_stub.dart' if (dart.library.io) 'external_playback_io.dart' if (dart.library.js_interop) 'external_playback_web.dart' as platform;

Future<void> openExternalPlayback(String url, {required Map<String, String> headers, required String title, String relay = '', Duration? position}) async {
  // The engine's relay supplies the source headers itself. Prefer it for apps which cannot accept headers.
  final useRelay = headers.isNotEmpty && relay.isNotEmpty;
  final address = useRelay ? relay : url;
  final uri = Uri.tryParse(address);
  if (uri == null ||
      !const {'http', 'https', 'rtsp', 'rtsps', 'rtmp', 'rtmps', 'rtp', 'udp', 'file', 'content'}.contains(uri.scheme) ||
      address.contains(RegExp(r'[\x00-\x1f]'))) {
    throw const FormatException('这个地址无法交给其他播放器');
  }
  final requestHeaders = useRelay ? const <String, String>{} : headers;
  if (!kIsWeb && (defaultTargetPlatform == TargetPlatform.android || defaultTargetPlatform == TargetPlatform.iOS)) {
    final opened = await const MethodChannel('yingzhou/native_player')
        .invokeMethod<bool>('openExternal', {'url': address, 'headers': requestHeaders, 'title': title, 'position': position?.inMilliseconds ?? 0});
    if (opened != true) throw const FormatException('没有可打开这段视频的播放器');
    return;
  }
  await platform.openVideo(address, requestHeaders, title, position ?? Duration.zero);
}
