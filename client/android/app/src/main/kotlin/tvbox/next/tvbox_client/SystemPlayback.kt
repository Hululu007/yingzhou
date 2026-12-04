package tvbox.next.tvbox_client

import android.content.Context
import android.media.AudioAttributes
import android.media.MediaCodecList
import android.media.MediaFormat
import android.media.MediaPlayer
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.util.Base64
import android.view.Surface
import okhttp3.OkHttpClient
import okhttp3.Request
import java.io.File
import java.io.IOException
import java.io.InputStream
import java.util.concurrent.Executors

/** The Android framework player uses the device vendor's media stack. Its prepare and track APIs are stateful. */
internal class SystemPlayback(private val context: Context, private val event: PlayerEvent) : NativePlayback {
    private val player = MediaPlayer()
    private val main = Handler(Looper.getMainLooper())
    private var prepared = false
    private var started = false
    private var wanted = false
    private var buffering = true
    private var completed = false
    private var released = false
    private var percent = 0
    private var speed = 1f
    private var loudness = 1f
    private var pendingSeek = 0L
    private var audioOnly = false
    private var rendered = false
    private var metricsAt = 0L
    private var metadata: Map<String, Any?> = emptyMap()
    private var checkedCodec: String? = null
    private var hardware: Boolean? = null
    private val sidecars = mutableMapOf<Int, Sidecar>()
    private val subtitleFiles = mutableListOf<File>()
    private var source = Uri.EMPTY
    private var headers: Map<String, String> = emptyMap()

    init {
        player.setAudioAttributes(AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_MEDIA).setContentType(AudioAttributes.CONTENT_TYPE_MOVIE).build())
        player.setOnTimedTextListener { _, text -> if (!released) event("subtitle", mapOf("text" to text?.text.orEmpty())) }
        player.setOnVideoSizeChangedListener { _, _, _ -> if (prepared) event("state", state()) }
        player.setOnBufferingUpdateListener { _, value -> percent = value.coerceIn(0, 100) }
        player.setOnInfoListener { _, what, _ ->
            when (what) {
                MediaPlayer.MEDIA_INFO_VIDEO_RENDERING_START -> if (!rendered) { rendered = true; event("firstFrame", emptyMap()) }
                MediaPlayer.MEDIA_INFO_BUFFERING_START -> { buffering = true; event("state", state()) }
                MediaPlayer.MEDIA_INFO_BUFFERING_END -> { buffering = false; event("state", state()) }
                MediaPlayer.MEDIA_INFO_METADATA_UPDATE -> if (prepared) tracksChanged()
            }
            false
        }
        player.setOnCompletionListener {
            started = false; wanted = false; completed = true; buffering = false
            event("state", state())
        }
        player.setOnErrorListener { _, what, extra ->
            prepared = false; started = false; wanted = false; buffering = false
            val category = when (extra) {
                MediaPlayer.MEDIA_ERROR_IO, MediaPlayer.MEDIA_ERROR_TIMED_OUT, MediaPlayer.MEDIA_ERROR_MALFORMED -> "source"
                MediaPlayer.MEDIA_ERROR_UNSUPPORTED -> "decoder"
                else -> "playback"
            }
            event("error", mapOf("category" to category, "message" to "系统播放器错误 $what ($extra)"))
            true
        }
    }

    override fun open(uri: Uri, headers: Map<String, String>, position: Long, play: Boolean, subtitle: Sidecar?) {
        source = uri
        this.headers = headers
        wanted = play
        pendingSeek = position
        player.setOnPreparedListener {
            if (!released) {
                prepared = true; buffering = false
                if (pendingSeek > 0) seek(pendingSeek)
                if (wanted) play(true)
                tracksChanged()
                event("state", state())
                if (subtitle != null) addSubtitle(subtitle) { }
            }
        }
        player.setDataSource(context, uri, headers)
        player.prepareAsync()
    }

    override fun surface(value: Surface?) { player.setSurface(value) }
    override fun play(value: Boolean) {
        wanted = value
        if (!prepared) return
        if (value) {
            completed = false
            if (speed != 1f) player.playbackParams = player.playbackParams.setSpeed(speed)
            player.start()
        } else if (started || player.isPlaying) player.pause()
        started = value
        event("state", state())
    }
    override fun seek(ms: Long) {
        pendingSeek = ms
        if (!prepared) return
        if (Build.VERSION.SDK_INT >= 26) player.seekTo(ms, MediaPlayer.SEEK_CLOSEST_SYNC)
        else @Suppress("DEPRECATION") player.seekTo(ms.coerceIn(0, Int.MAX_VALUE.toLong()).toInt())
        completed = false
    }
    override fun rate(value: Float) {
        if (prepared && started) player.playbackParams = player.playbackParams.setSpeed(value)
        speed = value
    }
    override fun volume(value: Float) { loudness = value; player.setVolume(value, value) }

    override fun state(): Map<String, Any?> {
        val duration = if (prepared) player.duration.toLong().coerceAtLeast(0) else 0L
        val position = if (prepared) player.currentPosition.toLong().coerceAtLeast(0) else pendingSeek
        if (prepared && Build.VERSION.SDK_INT >= 26 && SystemClock.elapsedRealtime() - metricsAt >= 1000L) {
            metricsAt = SystemClock.elapsedRealtime()
            val metrics = runCatching { player.metrics }.getOrNull()
            val name = metrics?.getString(MediaPlayer.MetricsConstants.CODEC_VIDEO)
            if (Build.VERSION.SDK_INT >= 29 && name != checkedCodec) {
                checkedCodec = name
                hardware = runCatching { MediaCodecList(MediaCodecList.ALL_CODECS).codecInfos.firstOrNull { it.name == name }?.isHardwareAccelerated }.getOrNull()
            }
            metadata = mapOf(
                "decoder" to name, "hardware" to hardware,
                "format" to metrics?.getString(MediaPlayer.MetricsConstants.MIME_TYPE_VIDEO),
                "audioCodec" to metrics?.getString(MediaPlayer.MetricsConstants.MIME_TYPE_AUDIO),
                "dropped" to (metrics?.get(MediaPlayer.MetricsConstants.FRAMES_DROPPED) as? Number)?.toLong(),
            )
        }
        return metadata + mapOf("playing" to (wanted && !completed), "buffering" to buffering, "completed" to completed,
            "position" to position, "duration" to duration, "buffer" to if (duration > 0) maxOf(position, duration * percent / 100) else position,
            "width" to if (prepared) player.videoWidth else 0, "height" to if (prepared) player.videoHeight else 0,
            "rate" to speed.toDouble(), "volume" to loudness.toDouble(), "audioOnly" to audioOnly)
    }

    private fun tracksChanged() {
        val tracks = runCatching { player.trackInfo }.getOrNull() ?: return
        val audio = mutableListOf<Map<String, Any?>>()
        val subtitle = mutableListOf<Map<String, Any?>>()
        tracks.forEachIndexed { i, t ->
            val format = runCatching { t.format }.getOrNull()
            val data = mapOf("id" to i.toString(), "language" to (sidecars[i]?.language ?: t.language), "title" to sidecars[i]?.title,
                "codec" to runCatching { format?.getString(MediaFormat.KEY_MIME) }.getOrNull())
            when (t.trackType) {
                MediaPlayer.TrackInfo.MEDIA_TRACK_TYPE_AUDIO -> audio.add(data)
                MediaPlayer.TrackInfo.MEDIA_TRACK_TYPE_TIMEDTEXT, MediaPlayer.TrackInfo.MEDIA_TRACK_TYPE_SUBTITLE -> subtitle.add(data)
            }
        }
        audioOnly = audio.isNotEmpty() && tracks.none { it.trackType == MediaPlayer.TrackInfo.MEDIA_TRACK_TYPE_VIDEO }
        val audioId = selected(MediaPlayer.TrackInfo.MEDIA_TRACK_TYPE_AUDIO)
        val subtitleId = selected(MediaPlayer.TrackInfo.MEDIA_TRACK_TYPE_TIMEDTEXT) ?: selected(MediaPlayer.TrackInfo.MEDIA_TRACK_TYPE_SUBTITLE)
        event("tracks", mapOf("audio" to audio, "subtitle" to subtitle, "audioId" to (audioId?.toString() ?: "no"), "subtitleId" to (subtitleId?.toString() ?: "no")))
    }

    private fun selected(type: Int): Int? = runCatching { player.getSelectedTrack(type) }.getOrNull()?.takeIf { it >= 0 }

    override fun select(kind: String, track: String) {
        if (!prepared) return
        if (track == "no") {
            val selected = if (kind == "audio") selected(MediaPlayer.TrackInfo.MEDIA_TRACK_TYPE_AUDIO)
            else selected(MediaPlayer.TrackInfo.MEDIA_TRACK_TYPE_TIMEDTEXT) ?: selected(MediaPlayer.TrackInfo.MEDIA_TRACK_TYPE_SUBTITLE)
            if (selected != null) player.deselectTrack(selected)
            if (kind == "subtitle") event("subtitle", mapOf("text" to ""))
        } else if (track != "auto") player.selectTrack(track.toInt())
        tracksChanged()
    }

    /** MediaPlayer only accepts file descriptors for SRT. Stage a network or in-memory sidecar off the UI thread. */
    override fun addSubtitle(subtitle: Sidecar, done: (Exception?) -> Unit) {
        require(prepared) { "播放器正在准备" }
        val mime = subtitle.mime
        val ext = subtitle.url.lastPathSegment.orEmpty().substringAfterLast('.').lowercase()
        require(mime == MediaPlayer.MEDIA_MIMETYPE_TEXT_SUBRIP || (mime == null && ext !in setOf("ass", "ssa", "vtt", "ttml", "xml"))) { "系统播放器外挂字幕支持 SRT" }
        val from = source
        val requestHeaders = headers
        subtitleIo.execute {
            val result = runCatching {
                val file = File.createTempFile("sidecar-", ".srt", context.cacheDir)
                try {
                    val uri = subtitle.url
                    when (uri.scheme) {
                        "http", "https" -> {
                            val builder = Request.Builder().url(uri.toString())
                            if (uri.scheme == from.scheme && uri.authority == from.authority) requestHeaders.forEach { (k, v) -> builder.header(k, v) }
                            http.newCall(builder.build()).execute().use { response ->
                                if (!response.isSuccessful) throw IOException("字幕 HTTP ${response.code}")
                                copySubtitle(requireNotNull(response.body).byteStream(), file)
                            }
                        }
                        "data" -> {
                            val raw = uri.encodedSchemeSpecificPart
                            val data = raw.substringAfter(',', "")
                            val bytes = if (raw.substringBefore(',').endsWith(";base64")) Base64.decode(data, Base64.DEFAULT) else Uri.decode(data).toByteArray()
                            copySubtitle(bytes.inputStream(), file)
                        }
                        else -> copySubtitle(requireNotNull(context.contentResolver.openInputStream(uri)) { "无法打开字幕" }, file)
                    }
                    file
                } catch (ex: Exception) { file.delete(); throw ex }
            }
            main.post {
                val file = result.getOrNull()
                if (file == null || released) {
                    file?.delete()
                    done(result.exceptionOrNull() as? Exception ?: IllegalStateException("播放会话已结束"))
                } else {
                    try {
                        val index = player.trackInfo.size
                        player.addTimedTextSource(file.absolutePath, MediaPlayer.MEDIA_MIMETYPE_TEXT_SUBRIP)
                        subtitleFiles.add(file)
                        sidecars[index] = subtitle
                        player.selectTrack(index)
                        tracksChanged()
                        done(null)
                    } catch (e: Exception) { file.delete(); done(e) }
                }
            }
        }
    }

    override fun release() {
        released = true
        prepared = false
        player.release()
        subtitleFiles.forEach { it.delete() }
    }

    private companion object {
        val subtitleIo = Executors.newFixedThreadPool(2)
        val http = OkHttpClient()
        fun copySubtitle(input: InputStream, target: File) {
            input.use { source -> target.outputStream().use { out ->
                val buffer = ByteArray(8192)
                var total = 0L
                while (true) {
                    val read = source.read(buffer)
                    if (read < 0) break
                    total += read
                    if (total > 16 * 1024 * 1024) throw IOException("字幕文件超过 16 MiB")
                    out.write(buffer, 0, read)
                }
            } }
        }
    }
}
