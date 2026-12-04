package tvbox.next.tvbox_client

import android.app.Activity
import android.content.ClipData
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.provider.Browser
import android.view.Surface
import androidx.core.content.FileProvider
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMessageCodec
import io.flutter.plugin.platform.PlatformViewFactory
import java.io.File

internal fun MethodCall.number(key: String, default: Number = 0): Number = argument<Number>(key) ?: default
internal fun MethodCall.url(): Uri {
    val value = requireNotNull(argument<String>("url")).also { require(it.isNotBlank()) }
    return if (value.startsWith('/')) Uri.fromFile(File(value)) else Uri.parse(value)
}

internal data class Sidecar(val url: Uri, val title: String?, val language: String?, val mime: String?)

/** One decoder per open. Releasing the previous decoder also invalidates its late callbacks. */
internal interface NativePlayback {
    fun open(uri: Uri, headers: Map<String, String>, position: Long, play: Boolean, subtitle: Sidecar?)
    fun surface(value: Surface?)
    fun play(value: Boolean)
    fun seek(ms: Long)
    fun rate(value: Float)
    fun volume(value: Float)
    fun select(kind: String, track: String)
    fun addSubtitle(subtitle: Sidecar, done: (Exception?) -> Unit)
    fun state(): Map<String, Any?>
    fun release()
}

internal typealias PlayerEvent = (String, Map<String, Any?>) -> Unit

internal class NativePlayerChannel(private val activity: Activity, engine: FlutterEngine) {
    private val channel = MethodChannel(engine.dartExecutor.binaryMessenger, "yingzhou/native_player")
    private val sessions = mutableMapOf<Int, Session>()
    private val views = mutableMapOf<Int, NativeVideoView>()
    private val handler = Handler(Looper.getMainLooper())
    // Phone/tablet pages already handle going into the background, including PiP and live resume.
    private val television = DeviceChannel.info(activity).let { it["tv"] == true || (it["leanback"] == true && it["touchscreen"] == false) }
    private var activityVisible = false
    private val mayPlay get() = !television || activityVisible

    init {
        channel.setMethodCallHandler(::onCall)
        engine.platformViewsController.registry.registerViewFactory("yingzhou/native_video", object : PlatformViewFactory(StandardMessageCodec.INSTANCE) {
            override fun create(context: Context, viewId: Int, args: Any?): NativeVideoView {
                val id = ((args as Map<*, *>)["id"] as Number).toInt()
                val view = NativeVideoView(context) { owner, surface ->
                    if (views[id] === owner) sessions[id]?.attach(surface)
                }
                views.put(id, view)?.detach()
                view.onDispose = { if (views[id] === view) views.remove(id) }
                sessions[id]?.let {
                    it.attach(null)
                    view.configure(it.output)
                    view.overrideAspect(it.aspect)
                    view.view.keepScreenOn = it.keepScreenOn
                }
                return view
            }
        })
    }

    private inner class Session(val id: Int, val backend: String, val decoder: String, val output: String) {
        var generation = 0
        var player: NativePlayback? = null
        var currentSurface: Surface? = null
        var speed = 1f
        var loudness = 1f
        var aspect: Float? = null
        var keepScreenOn = false
            private set
        private var epoch = 0L
        private var lastState = emptyMap<String, Any?>()
        private val clock = object : Runnable {
            override fun run() {
                val state = try { player?.state() ?: return } catch (_: IllegalStateException) { return }
                if (state != lastState) {
                    lastState = state
                    emit("state", state + mapOf("output" to output, "displayFps" to views[id]?.displayFps))
                    val width = (state["width"] as? Number)?.toInt() ?: 0
                    val height = (state["height"] as? Number)?.toInt() ?: 0
                    views[id]?.aspect(width, height, (state["pixelRatio"] as? Number)?.toFloat() ?: 1f)
                }
                handler.postDelayed(this, if (state["playing"] == true) 350L else 750L)
            }
        }
        fun open(call: MethodCall) {
            stop()
            generation = call.number("generation").toInt()
            val at = epoch
            val event: PlayerEvent = { type, payload ->
                if (epoch == at) {
                    emit(type, payload)
                    if (type == "error") handler.removeCallbacks(clock)
                }
            }
            val next = if (backend == "system") SystemPlayback(activity, event) else Media3Playback(activity, decoder, event) { cues ->
                if (epoch == at) views[id]?.bitmapCues(cues)
            }
            player = next
            try {
                next.surface(currentSurface)
                next.rate(speed)
                next.volume(loudness)
                val subtitle = call.argument<String>("subtitleUrl")?.let {
                    Sidecar(Uri.parse(it), call.argument("subtitleTitle"), call.argument("subtitleLanguage"), call.argument("subtitleMime"))
                }
                next.open(call.url(), call.argument("headers") ?: emptyMap(), call.number("position").toLong(), mayPlay && call.argument<Boolean>("play") != false, subtitle)
                handler.post(clock)
            } catch (e: Exception) {
                stop()
                throw e
            }
        }
        fun emit(type: String, payload: Map<String, Any?>) {
            if (type == "state" || type == "error") setScreenOn(type == "state" && payload["playing"] == true)
            channel.invokeMethod("event", payload + mapOf("id" to id, "generation" to generation, "type" to type))
        }
        private fun setScreenOn(on: Boolean) {
            keepScreenOn = on
            views[id]?.view?.keepScreenOn = on
        }
        fun attach(surface: Surface?) {
            currentSurface = surface
            try { player?.surface(surface) } catch (e: RuntimeException) {
                emit("error", mapOf("category" to "output", "message" to (e.localizedMessage ?: "视频输出失败")))
            }
        }
        fun stop() {
            epoch++
            handler.removeCallbacks(clock)
            setScreenOn(false)
            val old = player
            player = null
            old?.release()
            views[id]?.bitmapCues(emptyList())
            lastState = emptyMap()
        }
    }

    private fun onCall(call: MethodCall, result: MethodChannel.Result) {
        try {
            if (call.method == "openExternal") {
                external(call)
                result.success(true)
                return
            }
            val id = call.number("id").toInt()
            if (call.method == "create") {
                val backend = call.argument<String>("backend") ?: "media3"
                val output = call.argument<String>("output") ?: "surface"
                val decoder = call.argument<String>("decoder") ?: "auto"
                require(backend in setOf("system", "media3") && output in setOf("surface", "texture"))
                require(decoder in setOf("auto", "hardware", "software") && (backend != "system" || decoder == "auto"))
                sessions.remove(id)?.stop()
                sessions[id] = Session(id, backend, decoder, output)
                views[id]?.configure(output)
            } else if (call.method == "dispose") {
                sessions.remove(id)?.stop()
            } else {
                val session = requireNotNull(sessions[id]) { "播放会话已结束" }
                when (call.method) {
                    "open" -> session.open(call)
                    "stop" -> session.stop()
                    "play", "pause" -> session.player?.play(call.method == "play" && mayPlay)
                    "seek" -> session.player?.seek(call.number("position").toLong().coerceAtLeast(0L))
                    "setAspect" -> {
                        val spec = call.argument<String>("aspect") ?: "-1"
                        session.aspect = if (spec == "-1") null else {
                            val parts = spec.split(':')
                            require(parts.size == 2) { "无效的画面比例" }
                            (parts[0].toFloat() / parts[1].toFloat()).also { require(it.isFinite() && it > 0) }
                        }
                        views[id]?.overrideAspect(session.aspect)
                    }
                    "setRate" -> {
                        val speed = call.number("rate", 1).toFloat().also { require(it.isFinite() && it > 0) }
                        session.player?.rate(speed)
                        session.speed = speed
                    }
                    "setVolume" -> {
                        session.loudness = call.number("volume", 1).toFloat().coerceIn(0f, 1f)
                        session.player?.volume(session.loudness)
                    }
                    "selectTrack" -> session.player?.select(call.argument<String>("kind")!!, call.argument<String>("track")!!)
                    "addSubtitle" -> {
                        val player = requireNotNull(session.player) { "请先打开视频" }
                        player.addSubtitle(Sidecar(call.url(), call.argument("title"), call.argument("language"), call.argument("mime"))) { failure ->
                            if (failure == null) result.success(null) else result.error("subtitle", failure.localizedMessage, null)
                        }
                        return
                    }
                    else -> { result.notImplemented(); return }
                }
            }
            result.success(null)
        } catch (e: Exception) {
            val code = when {
                call.method == "openExternal" -> "external"
                call.method == "open" && e is UnsupportedOperationException -> "unsupported_source"
                else -> "playback"
            }
            result.error(code, e.localizedMessage ?: "播放命令执行失败", null)
        }
    }

    private fun external(call: MethodCall) {
        val source = call.url()
        val uri = when (source.scheme) {
            "file" -> FileProvider.getUriForFile(activity, activity.packageName + ".exports", File(requireNotNull(source.path)))
            "http", "https", "rtsp", "rtsps", "rtmp", "rtmps", "content", "udp", "rtp" -> source
            else -> throw IllegalArgumentException("不支持外部播放的地址类型")
        }
        val intent = Intent(Intent.ACTION_VIEW).setDataAndType(uri, "video/*")
        if (uri.scheme == "content") {
            intent.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            intent.clipData = ClipData.newRawUri("视频", uri)
        }
        val headers = call.argument<Map<String, String>>("headers").orEmpty()
        if (headers.isNotEmpty()) {
            intent.putExtra(Browser.EXTRA_HEADERS, Bundle().apply { headers.forEach { (key, value) -> putString(key, value) } })
            intent.putExtra("headers", headers.flatMap { listOf(it.key, it.value) }.toTypedArray())
        }
        call.argument<String>("title")?.let { intent.putExtra("title", it) }
        intent.putExtra("position", call.number("position").toLong().coerceIn(0, Int.MAX_VALUE.toLong()).toInt())
        activity.startActivity(intent)
    }

    fun setActivityVisible(visible: Boolean) {
        activityVisible = visible
        if (!mayPlay) sessions.values.forEach { session ->
            try { session.player?.play(false) } catch (_: IllegalStateException) { session.stop() }
        }
    }

    fun dispose() {
        sessions.values.forEach { it.stop() }
        sessions.clear()
        views.values.toList().forEach { it.detach() }
        views.clear()
        channel.setMethodCallHandler(null)
    }
}
