import 'dart:js_interop';

@JS('window.open')
external _PlayerTab? _open(String url, String target);

extension type _PlayerTab(JSObject _) implements JSObject {
  external set opener(JSAny? value);
  external set location(String url);
}

Future<void> openVideo(String url, Map<String, String> headers, String title, Duration position) async {
  if (headers.isNotEmpty) throw const FormatException('这个片源需要专用请求头，请使用内置播放器或经引擎播放');
  final tab = _open('about:blank', '_blank');
  if (tab == null) throw const FormatException('请允许打开新标签页，再试一次');
  tab.opener = null;
  tab.location = url;
}
