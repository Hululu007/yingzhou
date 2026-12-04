import AVFoundation
import Flutter
import UIKit

final class AppleVideoPlugin: NSObject, FlutterPlugin, FlutterPlatformViewFactory {
  private let channel: FlutterMethodChannel
  private var players: [Int: ApplePlayback] = [:]

  private init(_ messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: "yingzhou/native_player", binaryMessenger: messenger)
  }

  static func register(with registrar: FlutterPluginRegistrar) {
    let plugin = AppleVideoPlugin(registrar.messenger())
    registrar.addMethodCallDelegate(plugin, channel: plugin.channel)
    registrar.register(plugin, withId: "yingzhou/native_video")
  }

  func createArgsCodec() -> FlutterMessageCodec & NSObjectProtocol { FlutterStandardMessageCodec.sharedInstance() }

  func create(withFrame frame: CGRect, viewIdentifier viewId: Int64, arguments args: Any?) -> FlutterPlatformView {
    let id = (args as? [String: Any])?["id"] as? Int
    return VideoSurface(frame: frame, session: id.flatMap { players[$0] })
  }

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]
    if call.method == "openExternal" {
      openExternal(args, result: result)
      return
    }
    guard let id = args["id"] as? Int else { result(FlutterError(code: "id", message: "缺少播放会话", details: nil)); return }
    if call.method == "create" {
      players.removeValue(forKey: id)?.stop()
      players[id] = ApplePlayback(id: id, channel: channel)
      result(nil)
      return
    }
    guard let session = players[id] else { result(nil); return }
    switch call.method {
    case "dispose": session.stop(); players.removeValue(forKey: id)
    case "open":
      guard let address = args["url"] as? String, let url = URL(string: address) else {
        result(FlutterError(code: "source", message: "播放地址无效", details: nil)); return
      }
      let headers = args["headers"] as? [String: String] ?? [:]
      guard let asset = makeAsset(url, headers: headers) else {
        result(FlutterError(code: "unsupported_source", message: "这个片源需要额外的请求头，请使用兼容播放器", details: nil)); return
      }
      session.open(asset, args: args)
    case "stop": session.stop()
    case "play": session.setPlaying(true)
    case "pause": session.setPlaying(false)
    case "seek": session.seek(ms: args["position"] as? Int ?? 0)
    case "setRate": session.setRate((args["rate"] as? NSNumber)?.floatValue ?? 1)
    case "setVolume": session.player.volume = (args["volume"] as? NSNumber)?.floatValue ?? 1
    case "selectTrack": session.select(kind: args["kind"] as? String ?? "", id: args["track"] as? String ?? "auto")
    case "addSubtitle": session.addSubtitle(args, result: result); return
    default: result(FlutterMethodNotImplemented); return
    }
    result(nil)
  }

  private func makeAsset(_ url: URL, headers: [String: String]) -> AVURLAsset? {
    var options: [String: Any] = [:]
    for (name, value) in headers {
      switch name.lowercased() {
      case "user-agent":
        guard #available(iOS 16.0, *) else { return nil }
        options[AVURLAssetHTTPUserAgentKey] = value
      case "cookie":
        guard let host = url.host else { return nil }
        let cookies = value.split(separator: ";").compactMap { pair -> HTTPCookie? in
          let fields = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
          guard fields.count == 2 else { return nil }
          var properties: [HTTPCookiePropertyKey: Any] = [.originURL: url, .domain: host, .path: "/", .name: fields[0].trimmingCharacters(in: .whitespaces), .value: String(fields[1])]
          if url.scheme == "https" { properties[.secure] = "TRUE" }
          return HTTPCookie(properties: properties)
        }
        guard !cookies.isEmpty else { return nil }
        options[AVURLAssetHTTPCookiesKey] = cookies
      default: return nil
      }
    }
    return AVURLAsset(url: url, options: options)
  }

  private func openExternal(_ args: [String: Any], result: @escaping FlutterResult) {
    guard let address = args["url"] as? String else { result(false); return }
    let headers = args["headers"] as? [String: String] ?? [:]
    guard headers.isEmpty else {
      result(FlutterError(code: "headers", message: "这个片源需要专用请求头，请使用内置播放器或经引擎播放", details: nil)); return
    }
    // These apps register URL schemes for opening a network stream on iOS.
    let apps = [("VLC", "vlc-x-callback", "/stream"), ("Infuse", "infuse", "/play")].compactMap { name, scheme, path -> (String, URL)? in
      var target = URLComponents()
      target.scheme = scheme
      target.host = "x-callback-url"
      target.path = path
      target.queryItems = [URLQueryItem(name: "url", value: address)]
      if scheme == "infuse", let position = args["position"] as? Int, position >= 1000 {
        target.queryItems?.append(URLQueryItem(name: "position", value: "\(position / 1000)"))
      }
      guard let url = target.url, UIApplication.shared.canOpenURL(url) else { return nil }
      return (name, url)
    }
    guard let first = apps.first else { result(FlutterError(code: "no_player", message: "请先安装 VLC 或 Infuse", details: nil)); return }
    func launch(_ url: URL) { UIApplication.shared.open(url, options: [:]) { result($0) } }
    if apps.count == 1 { launch(first.1); return }
    let window = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap { $0.windows }.first { $0.isKeyWindow }
    var controller = window?.rootViewController
    while let next = controller?.presentedViewController { controller = next }
    guard let presenter = controller else { result(false); return }
    let picker = UIAlertController(title: "选择播放器", message: nil, preferredStyle: .alert)
    for (name, url) in apps { picker.addAction(UIAlertAction(title: name, style: .default) { _ in launch(url) }) }
    picker.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in result(false) })
    presenter.present(picker, animated: true)
  }
}

private final class PlayerCanvas: UIView {
  override class var layerClass: AnyClass { AVPlayerLayer.self }
  var video: AVPlayerLayer { layer as! AVPlayerLayer }
}

private final class VideoSurface: NSObject, FlutterPlatformView {
  let canvas: PlayerCanvas
  init(frame: CGRect, session: ApplePlayback?) {
    canvas = PlayerCanvas(frame: frame)
    super.init()
    canvas.backgroundColor = .black
    canvas.video.videoGravity = .resizeAspect
    session?.attach(canvas.video)
  }
  func view() -> UIView { canvas }
}

private final class ApplePlayback: NSObject, AVPlayerItemLegibleOutputPushDelegate {
  let player = AVPlayer()
  private let id: Int
  private let channel: FlutterMethodChannel
  private var generation = 0
  private var playing = false
  private var rate: Float = 1
  private var ended = false
  private var firstFrame = false
  private var ready = false
  private var observations: [NSKeyValueObservation] = []
  private var notifications: [NSObjectProtocol] = []
  private var clock: Any?
  private weak var layer: AVPlayerLayer?
  private var layerReady: NSKeyValueObservation?
  private var captions: AVPlayerItemLegibleOutput?
  private var external: [String: SidecarTrack] = [:]
  private var externalID: String?
  private var subtitleText = ""
  private var subtitleRequest: URLSessionDataTask?
  private var audioOnly = false

  init(id: Int, channel: FlutterMethodChannel) { self.id = id; self.channel = channel }

  func attach(_ layer: AVPlayerLayer) {
    self.layer?.player = nil
    self.layer = layer
    layer.player = player
    observeLayer()
  }

  private func observeLayer() {
    layerReady?.invalidate()
    guard let layer = layer, let item = player.currentItem else { return }
    layerReady = layer.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak self, weak item] _, _ in
      DispatchQueue.main.async {
        guard let self = self, let item = item, self.player.currentItem === item, self.layer?.isReadyForDisplay == true, !self.firstFrame else { return }
        self.firstFrame = true
        self.emit("firstFrame")
      }
    }
  }

  func open(_ asset: AVURLAsset, args: [String: Any]) {
    stop()
    generation = args["generation"] as? Int ?? 0
    playing = args["play"] as? Bool ?? true
    let item = AVPlayerItem(asset: asset, automaticallyLoadedAssetKeys: ["tracks", "availableMediaCharacteristicsWithMediaSelectionOptions"])
    let output = AVPlayerItemLegibleOutput()
    output.suppressesPlayerRendering = true
    output.setDelegate(self, queue: .main)
    item.add(output)
    captions = output
    player.replaceCurrentItem(with: item)
    layer?.player = player
    let start = args["position"] as? Int ?? 0
    observations.append(item.observe(\.status, options: [.initial, .new]) { [weak self, weak item] _, _ in
      DispatchQueue.main.async {
        guard let self = self, let item = item, self.player.currentItem === item else { return }
        switch item.status {
        case .readyToPlay:
          if !self.ready {
            self.ready = true
            self.audioOnly = item.asset.tracks(withMediaType: .video).isEmpty && !item.asset.tracks(withMediaType: .audio).isEmpty
            self.publishState()
            self.publishTracks()
            if start > 0 { self.seek(ms: start) }
            if self.playing { self.player.playImmediately(atRate: self.rate) }
          }
        case .failed: self.fail(item.error)
        default: break
        }
      }
    })
    let center = NotificationCenter.default
    notifications.append(center.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
      guard let self = self, self.player.currentItem === item else { return }
      self.ended = true
      self.playing = false
      self.publishState()
    })
    notifications.append(center.addObserver(forName: .AVPlayerItemFailedToPlayToEndTime, object: item, queue: .main) { [weak self] note in
      guard let self = self, self.player.currentItem === item else { return }
      self.fail(note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error)
    })
    notifications.append(center.addObserver(forName: .AVPlayerItemNewAccessLogEntry, object: item, queue: .main) { [weak self] _ in
      guard let self = self, self.player.currentItem === item else { return }
      self.publishTracks()
    })
    observeLayer()
    clock = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 4), queue: .main) { [weak self] _ in
      guard let self = self, self.player.currentItem === item else { return }
      self.publishState()
    }
    publishState()
  }

  func stop() {
    observations.removeAll()
    notifications.forEach { NotificationCenter.default.removeObserver($0) }
    notifications.removeAll()
    layerReady?.invalidate()
    layerReady = nil
    if let clock = clock { player.removeTimeObserver(clock); self.clock = nil }
    subtitleRequest?.cancel()
    subtitleRequest = nil
    player.pause()
    layer?.player = nil
    player.replaceCurrentItem(with: nil)
    captions = nil
    external.removeAll()
    externalID = nil
    subtitleText = ""
    playing = false
    ended = false
    ready = false
    audioOnly = false
    firstFrame = false
  }

  func seek(ms: Int) { ended = false; player.seek(to: CMTime(value: Int64(max(0, ms)), timescale: 1000)) }
  func setPlaying(_ value: Bool) {
    playing = value
    if value { if ended { seek(ms: 0) }; if ready { player.playImmediately(atRate: rate) } } else { player.pause() }
    publishState()
  }
  func setRate(_ value: Float) { rate = value; if playing && ready { player.rate = rate }; publishState() }

  private func emit(_ type: String, _ data: [String: Any] = [:]) {
    var event = data
    event["id"] = id
    event["generation"] = generation
    event["type"] = type
    channel.invokeMethod("event", arguments: event)
  }

  private func fail(_ error: Error?) {
    let reason = error as NSError?
    let decoderCodes: [AVError.Code] = [.fileFormatNotRecognized, .decoderNotFound, .decoderTemporarilyUnavailable, .decodeFailed, .operationNotSupportedForAsset]
    let codec = reason?.domain == AVFoundationErrorDomain && decoderCodes.contains { $0.rawValue == reason?.code }
    emit("error", ["category": codec ? "decoder" : "source", "message": reason?.localizedDescription ?? "无法播放这个片源"])
  }

  private func milliseconds(_ time: CMTime) -> Int {
    let seconds = CMTimeGetSeconds(time)
    return seconds.isFinite ? Int(max(0, seconds) * 1000) : 0
  }

  private func publishState() {
    guard let item = player.currentItem else { return }
    let now = player.currentTime()
    let position = milliseconds(now)
    let range = item.loadedTimeRanges.map { $0.timeRangeValue }.first { CMTimeRangeContainsTime($0, time: now) }
    var state: [String: Any] = ["playing": playing, "buffering": playing && (!ready || player.timeControlStatus == .waitingToPlayAtSpecifiedRate),
      "completed": ended, "position": position, "duration": milliseconds(item.duration), "buffer": range.map { milliseconds(CMTimeRangeGetEnd($0)) } ?? position,
      "volume": player.volume, "rate": rate, "width": Int(item.presentationSize.width), "height": Int(item.presentationSize.height), "output": "AVPlayerLayer", "audioOnly": audioOnly]
    if let log = item.accessLog()?.events.last {
      if log.numberOfDroppedVideoFrames >= 0 { state["dropped"] = log.numberOfDroppedVideoFrames }
      if log.indicatedBitrate > 0 { state["bitrate"] = Int64(log.indicatedBitrate) }
    }
    emit("state", state)
    if let id = externalID { showSubtitle(external[id]?.text(at: position) ?? "") }
  }

  private func group(_ kind: String) -> AVMediaSelectionGroup? { player.currentItem?.asset.mediaSelectionGroup(forMediaCharacteristic: kind == "audio" ? .audible : .legible) }
  private func publishTracks() {
    guard let item = player.currentItem else { return }
    var data: [String: Any] = [:]
    for kind in ["audio", "subtitle"] {
      let group = group(kind)
      let selected = group.flatMap { item.currentMediaSelection.selectedMediaOption(in: $0) }
      var tracks: [[String: String]] = []
      var active = kind == "audio" ? "auto" : "no"
      for (index, option) in (group?.options ?? []).enumerated() {
        let id = "\(kind)-\(index)"
        tracks.append(["id": id, "title": option.displayName, "language": option.extendedLanguageTag ?? option.locale?.identifier ?? ""])
        if option == selected { active = id }
      }
      if kind == "subtitle" {
        for (id, track) in external.sorted(by: { $0.key < $1.key }) { tracks.append(["id": id, "title": track.title, "language": track.language]) }
        active = externalID ?? active
      }
      data[kind] = tracks
      data[kind + "Id"] = active
    }
    emit("tracks", data)
  }

  func select(kind: String, id: String) {
    guard let item = player.currentItem else { return }
    if kind == "subtitle" { externalID = external[id] == nil ? nil : id; showSubtitle("") }
    if let group = group(kind) {
      if id == "auto" { item.selectMediaOptionAutomatically(in: group) }
      else if id == "no" || (kind == "subtitle" && externalID != nil) { item.select(nil, in: group) }
      else if let index = Int(id.dropFirst(kind.count + 1)), group.options.indices.contains(index) { item.select(group.options[index], in: group) }
    }
    publishTracks()
    publishState()
  }

  func addSubtitle(_ args: [String: Any], result: @escaping FlutterResult) {
    guard let address = args["url"] as? String, let url = URL(string: address), let item = player.currentItem else { result(nil); return }
    let title = args["title"] as? String ?? "字幕"
    let language = args["language"] as? String ?? ""
    subtitleRequest?.cancel()
    func loaded(_ data: Data?) {
      guard self.player.currentItem === item else { result(nil); return }
      guard let data = data, let text = String(data: data, encoding: .utf8), let track = SidecarTrack(text, title: title, language: language) else {
        result(FlutterError(code: "subtitle", message: "系统播放器支持 SRT 和 WebVTT 外挂字幕", details: nil)); return
      }
      let id = "sidecar-\(self.external.count)"
      self.external[id] = track
      self.select(kind: "subtitle", id: id)
      result(nil)
    }
    if url.isFileURL || url.scheme == "data" {
      DispatchQueue.global(qos: .userInitiated).async { let data = try? Data(contentsOf: url); DispatchQueue.main.async { loaded(data) } }
    } else {
      subtitleRequest = URLSession.shared.dataTask(with: url) { data, _, error in DispatchQueue.main.async { if (error as NSError?)?.code == NSURLErrorCancelled { result(nil) } else { loaded(data) } } }
      subtitleRequest?.resume()
    }
  }

  private func showSubtitle(_ text: String) { if text != subtitleText { subtitleText = text; emit("subtitle", ["text": text]) } }
  func legibleOutput(_ output: AVPlayerItemLegibleOutput, didOutputAttributedStrings strings: [NSAttributedString], nativeSampleBuffers: [Any], forItemTime itemTime: CMTime) {
    if output === captions && externalID == nil { showSubtitle(strings.map(\.string).joined(separator: "\n")) }
  }
}

private struct SidecarTrack {
  let title: String
  let language: String
  let cues: [(start: Int, end: Int, text: String)]
  init?(_ contents: String, title: String, language: String) {
    self.title = title
    self.language = language
    func parseTime(_ stamp: Substring) -> Int? {
      let fields = stamp.replacingOccurrences(of: ",", with: ".").split(separator: ":")
      guard (2...3).contains(fields.count) else { return nil }
      var seconds = 0.0
      for field in fields { guard let n = Double(field), n.isFinite, n >= 0, n < 10000 else { return nil }; seconds = seconds * 60 + n }
      return Int((seconds * 1000).rounded())
    }
    var parsed: [(Int, Int, String)] = []
    for block in contents.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n\n") {
      let lines = block.components(separatedBy: .newlines)
      guard let index = lines.firstIndex(where: { $0.contains("-->") }) else { continue }
      let stamps = lines[index].components(separatedBy: "-->")
      guard stamps.count == 2, let a = stamps[0].split(whereSeparator: \.isWhitespace).first, let b = stamps[1].split(whereSeparator: \.isWhitespace).first,
        let start = parseTime(a), let end = parseTime(b), end > start else { continue }
      parsed.append((start, end, lines.dropFirst(index + 1).joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)))
    }
    guard !parsed.isEmpty else { return nil }
    cues = parsed.sorted { $0.0 < $1.0 }
  }
  func text(at time: Int) -> String {
    var low = 0, high = cues.count
    while low < high { let mid = (low + high) / 2; if cues[mid].start <= time { low = mid + 1 } else { high = mid } }
    guard low > 0, time < cues[low - 1].end else { return "" }
    return cues[low - 1].text
  }
}
