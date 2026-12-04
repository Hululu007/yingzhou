package tvbox.next.tvbox_client

import android.content.Context
import android.media.AudioAttributes
import android.media.MediaCodecList
import android.media.MediaFormat
import android.media.MediaPlayer
import android.net.Uri
import android.os.Build
import android.os.SystemClock
import android.view.Surface

/** The Android framework player uses the device vendor's media stack. Its prepare and track APIs are stateful. */
internal class SystemPlayback(private val context: Context, private val event: PlayerEvent) : NativePlayback {
    private val player = MediaPlayer()
    private var prepared = false
    private var started = false
    private var wanted = false
    private var buffering = true
    private var completed = false
    private var released = false
    private var percent = 0
    private var speed = 1f
    private var appliedSpeed = 1f
    private var loudness = 1f
    private var pendingSeek = 0L
    private var audioOnly = false
    private var rendered = false
    private var metricsAt = 0L
    private var metadata: Map<String, Any?> = emptyMap()
    private var checkedCodec: String? = null
    private var hardware: Boolean? = null
    private val sidecars = mutableMapOf<Int, Sidecar>()
    private val subtitleHttp = PlaybackHttp()
    private val subtitleFiles = SubtitleFiles(context, subtitleHttp)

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
        subtitleHttp.setSource(uri.toString(), headers)
        wanted = play
        pendingSeek = position
        player.setOnPreparedListener {
            if (released) return@setOnPreparedListener
            try {
                prepared = true; buffering = false
                if (pendingSeek > 0) seek(pendingSeek)
                if (wanted) play(true)
                tracksChanged()
                event("state", state())
            } catch (failure: RuntimeException) {
                prepared = false; started = false; wanted = false; buffering = false
                event("error", mapOf("category" to "playback", "message" to (failure.localizedMessage ?: "系统播放器启动失败")))
                return@setOnPreparedListener
            }
            if (subtitle != null) runCatching { addSubtitle(subtitle) { } }
        }
        player.setDataSource(context, uri, PlaybackHttp.frameworkHeaders(headers))
        player.prepareAsync()
    }

    override fun surface(value: Surface?) { player.setSurface(value) }
    override fun play(value: Boolean) {
        wanted = value
        if (!prepared) return
        if (value) {
            completed = false
            if (speed != appliedSpeed) {
                // A vendor player can reject a speed chosen before prepare. Keep playing at the accepted rate.
                try { applySpeed(speed) } catch (_: IllegalArgumentException) { speed = appliedSpeed }
            }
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
        if (prepared && started) applySpeed(value)
        speed = value
    }
    private fun applySpeed(value: Float) {
        player.playbackParams = player.playbackParams.setSpeed(value)
        appliedSpeed = value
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
        if (kind == "subtitle") subtitleFiles.cancelPending()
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
        subtitleFiles.load(subtitle.url.toString(), attach = { file ->
            val index = player.trackInfo.size
            player.addTimedTextSource(file.absolutePath, MediaPlayer.MEDIA_MIMETYPE_TEXT_SUBRIP)
            sidecars[index] = subtitle
            player.selectTrack(index)
            tracksChanged()
        }, done = done)
    }

    override fun release() {
        released = true
        prepared = false
        player.release()
        subtitleFiles.release()
    }
}
