package tvbox.next.tvbox_client

import android.content.Context
import android.net.Uri
import android.view.Surface
import androidx.media3.common.AudioAttributes
import androidx.media3.common.C
import androidx.media3.common.Format
import androidx.media3.common.MediaItem
import androidx.media3.common.MimeTypes
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.common.TrackSelectionOverride
import androidx.media3.common.Tracks
import androidx.media3.common.text.Cue
import androidx.media3.common.text.CueGroup
import androidx.media3.common.util.UnstableApi
import androidx.media3.common.util.Util
import androidx.media3.datasource.DefaultDataSource
import androidx.media3.datasource.okhttp.OkHttpDataSource
import androidx.media3.exoplayer.DefaultRenderersFactory
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.analytics.AnalyticsListener
import androidx.media3.exoplayer.mediacodec.MediaCodecSelector
import androidx.media3.exoplayer.source.DefaultMediaSourceFactory
import androidx.media3.extractor.text.DefaultSubtitleParserFactory
import androidx.media3.extractor.text.SubtitleParser

// DefaultDataSource and the packaged RTSP module handle these transports. The live playlist parser also accepts
// RTMP, MMS and raw RTP, which the bundled mpv can open when Media3 reports a compatibility error.
internal fun media3SupportsScheme(scheme: String?): Boolean = when (scheme?.lowercase()) {
    null, "file", "asset", "content", "rawresource", "android.resource", "data", "http", "https", "udp", "rtsp", "rtspt" -> true
    else -> false
}

internal fun unsupportedMediaTrack(support: Map<Int, List<Boolean>>, disabled: Set<Int>): Int? =
    listOf(C.TRACK_TYPE_VIDEO, C.TRACK_TYPE_AUDIO).firstOrNull { type ->
        val groups = support[type].orEmpty()
        type !in disabled && groups.isNotEmpty() && groups.none { it }
    }

@UnstableApi
internal class Media3Playback(
    private val context: Context,
    decoderMode: String,
    private val event: PlayerEvent,
    private val bitmapCues: (List<Cue>) -> Unit,
) : NativePlayback, Player.Listener, AnalyticsListener {
    private var source = Uri.EMPTY
    private val http = PlaybackHttp()
    private val sources = DefaultMediaSourceFactory(DefaultDataSource.Factory(context, OkHttpDataSource.Factory(http)))
    private val codecKinds = mutableMapOf<String, Boolean>()
    private val renderers = DefaultRenderersFactory(context).setEnableDecoderFallback(true).setMediaCodecSelector { mime, secure, tunnel ->
        val codecs = MediaCodecSelector.DEFAULT.getDecoderInfos(mime, secure, tunnel)
        if (!MimeTypes.isVideo(mime)) codecs else {
            synchronized(codecKinds) { codecs.forEach { codecKinds[it.name] = it.hardwareAccelerated } }
            when (decoderMode) {
                "hardware" -> codecs.filter { it.hardwareAccelerated }
                "software" -> codecs.filter { it.softwareOnly }
                else -> codecs
            }
        }
    }
    private val player = ExoPlayer.Builder(context, renderers).setMediaSourceFactory(sources).build().apply {
        setAudioAttributes(AudioAttributes.DEFAULT, true)
        addListener(this@Media3Playback)
        addAnalyticsListener(this@Media3Playback)
    }
    private val subtitleFiles = SubtitleFiles(context, http)
    private val subtitles = linkedMapOf<Sidecar, MediaItem.SubtitleConfiguration>()
    private var pendingSubtitle: Sidecar? = null
    private var videoDecoder: String? = null
    private var retriedAsHls = false
    private var knownHls = false
    private var unsupportedTrackReported = false
    private var rendered = false
    private var hasSurface = false

    override fun open(uri: Uri, headers: Map<String, String>, position: Long, play: Boolean, subtitle: Sidecar?) {
        if (!media3SupportsScheme(uri.scheme)) throw UnsupportedOperationException("Media3 不支持 ${uri.scheme} 协议")
        if (Util.inferContentType(uri) !in sources.supportedTypes) throw UnsupportedOperationException("Media3 不支持这个流媒体格式")
        source = uri
        val path = uri.path.orEmpty()
        knownHls = path.endsWith(".m3u8", ignoreCase = true) || (path == "/m3u8" && uri.getQueryParameter("url") != null)
        http.setSource(uri.toString(), headers)
        player.playWhenReady = play
        player.setMediaItem(item(), if (position > 0) position else C.TIME_UNSET)
        player.prepare()
        if (subtitle != null) addSubtitle(subtitle) { }
    }

    private fun item(): MediaItem {
        val item = MediaItem.Builder().setUri(source)
        if (knownHls || retriedAsHls) item.setMimeType(MimeTypes.APPLICATION_M3U8)
        item.setSubtitleConfigurations(subtitles.values.toList())
        return item.build()
    }

    override fun surface(value: Surface?) { hasSurface = value != null; player.setVideoSurface(value) }
    override fun play(value: Boolean) { player.playWhenReady = value }
    override fun seek(ms: Long) { player.seekTo(ms) }
    override fun rate(value: Float) { player.setPlaybackSpeed(value) }
    override fun volume(value: Float) { player.volume = value }

    override fun state(): Map<String, Any?> {
        val video = player.videoFormat
        return mapOf(
            "playing" to (player.playWhenReady && player.playbackState != Player.STATE_IDLE && player.playbackState != Player.STATE_ENDED &&
                player.playbackSuppressionReason == Player.PLAYBACK_SUPPRESSION_REASON_NONE), "buffering" to (player.playbackState == Player.STATE_BUFFERING),
            "audioOnly" to (player.currentTracks.groups.any { it.type == C.TRACK_TYPE_AUDIO } && player.currentTracks.groups.none { it.type == C.TRACK_TYPE_VIDEO }),
            "completed" to (player.playbackState == Player.STATE_ENDED), "duration" to player.duration.coerceAtLeast(0L),
            "position" to player.currentPosition.coerceAtLeast(0L), "buffer" to player.bufferedPosition.coerceAtLeast(0L),
            "width" to player.videoSize.width, "height" to player.videoSize.height, "pixelRatio" to player.videoSize.pixelWidthHeightRatio.toDouble(),
            "rate" to player.playbackParameters.speed.toDouble(), "volume" to player.volume.toDouble(),
            "format" to video?.sampleMimeType, "fps" to video?.frameRate?.takeIf { it > 0 }?.toDouble(),
            "bitrate" to video?.bitrate?.takeIf { it > 0 }, "decoder" to videoDecoder,
            "color" to video?.colorInfo?.toString(), "audioCodec" to player.audioFormat?.sampleMimeType,
            "hardware" to synchronized(codecKinds) { codecKinds[videoDecoder] },
            "dropped" to player.videoDecoderCounters?.apply { ensureUpdated() }?.droppedBufferCount,
        )
    }

    override fun onRenderedFirstFrame() {
        if (hasSurface && !rendered) { rendered = true; event("firstFrame", emptyMap()) }
    }
    override fun onVideoDecoderInitialized(eventTime: AnalyticsListener.EventTime, decoderName: String, initializedTimestampMs: Long, initializationDurationMs: Long) {
        videoDecoder = decoderName
    }
    override fun onCues(cueGroup: CueGroup) {
        bitmapCues(cueGroup.cues.filter { it.bitmap != null })
        event("subtitle", mapOf("text" to cueGroup.cues.mapNotNull { it.text }.joinToString("\n")))
    }
    override fun onPlaybackStateChanged(playbackState: Int) { event("state", state()) }
    override fun onPlayerError(error: PlaybackException) {
        // A relay URL may have no extension even when it returns an HLS manifest. Retry only on an unrecognised container.
        if (!knownHls && !retriedAsHls && error.errorCode == PlaybackException.ERROR_CODE_PARSING_CONTAINER_UNSUPPORTED && source.scheme in setOf("http", "https")) {
            retriedAsHls = true
            // At the first open a live playlist should start at its default live edge, not the oldest segment.
            player.setMediaItem(item(), player.currentPosition.takeIf { it > 0 } ?: C.TIME_UNSET)
            player.prepare()
            return
        }
        val category = when (error.errorCode) {
            PlaybackException.ERROR_CODE_PARSING_CONTAINER_UNSUPPORTED, PlaybackException.ERROR_CODE_PARSING_MANIFEST_UNSUPPORTED,
            PlaybackException.ERROR_CODE_PARSING_CONTAINER_MALFORMED -> "decoder"
            PlaybackException.ERROR_CODE_PARSING_MANIFEST_MALFORMED -> if (retriedAsHls) "decoder" else "source"
            in 2000..3999 -> "source"
            in 4000..4999 -> "decoder"
            in 5000..5999 -> "output"
            else -> "playback"
        }
        event("error", mapOf("category" to category, "message" to error.errorCodeName))
    }

    override fun onEvents(player: Player, events: Player.Events) {
        if (unsupportedTrackReported || player.playbackState != Player.STATE_READY ||
            !events.containsAny(Player.EVENT_TRACKS_CHANGED, Player.EVENT_PLAYBACK_STATE_CHANGED)) return
        val support = player.currentTracks.groups.groupBy({ it.type }) { group ->
            group.isSelected || (0 until group.length).any(group::isTrackSupported)
        }
        val unsupported = unsupportedMediaTrack(support, player.trackSelectionParameters.disabledTrackTypes) ?: return
        unsupportedTrackReported = true
        val kind = if (unsupported == C.TRACK_TYPE_VIDEO) "视频" else "音频"
        event("error", mapOf("category" to "decoder", "message" to "Media3 无法解码这条${kind}轨道"))
    }

    override fun onTracksChanged(tracks: Tracks) {
        val audio = mutableListOf<Map<String, Any?>>()
        val text = mutableListOf<Map<String, Any?>>()
        var audioId = "no"
        var subtitleId = "no"
        var requested: String? = null
        tracks.groups.forEachIndexed { g, group ->
            if (group.type != C.TRACK_TYPE_TEXT && group.type != C.TRACK_TYPE_AUDIO) return@forEachIndexed
            for (i in 0 until group.length) {
                if (!group.isTrackSupported(i)) continue
                val f = group.getTrackFormat(i)
                val id = "$g:$i"
                val data = mapOf("id" to id, "title" to f.label, "language" to f.language, "codec" to f.sampleMimeType)
                if (group.type == C.TRACK_TYPE_AUDIO) {
                    audio.add(data)
                    if (group.isTrackSelected(i)) audioId = id
                } else {
                    text.add(data)
                    if (group.isTrackSelected(i)) subtitleId = id
                    pendingSubtitle?.let { if (f.id == subtitles[it]?.id || (it.title != null && f.label == it.title)) requested = id }
                }
            }
        }
        event("tracks", mapOf("audio" to audio, "subtitle" to text, "audioId" to audioId, "subtitleId" to subtitleId))
        requested?.let { pendingSubtitle = null; if (subtitleId != it) select("subtitle", it) }
    }

    override fun select(kind: String, track: String) {
        if (kind == "subtitle") { subtitleFiles.cancelPending(); pendingSubtitle = null }
        val type = if (kind == "audio") C.TRACK_TYPE_AUDIO else C.TRACK_TYPE_TEXT
        val params = player.trackSelectionParameters.buildUpon().clearOverridesOfType(type).setTrackTypeDisabled(type, track == "no")
        if (track != "no" && track != "auto") {
            val indices = track.split(':')
            require(indices.size == 2) { "无效轨道" }
            val group = player.currentTracks.groups[indices[0].toInt()]
            val index = indices[1].toInt()
            require(group.type == type && index in 0 until group.length) { "轨道已变更" }
            params.setOverrideForType(TrackSelectionOverride(group.mediaTrackGroup, index))
        }
        player.trackSelectionParameters = params.build()
    }

    override fun addSubtitle(subtitle: Sidecar, done: (Exception?) -> Unit) {
        if (subtitle in subtitles) {
            subtitleFiles.cancelPending()
            pendingSubtitle = subtitle
            onTracksChanged(player.currentTracks)
            done(null)
            return
        }
        pendingSubtitle = null
        val extension = subtitle.url.lastPathSegment.orEmpty().substringAfterLast('.').lowercase()
        val mime = subtitle.mime ?: when (extension) {
            "vtt" -> MimeTypes.TEXT_VTT
            "ass", "ssa" -> MimeTypes.TEXT_SSA
            "ttml", "dfxp", "xml" -> MimeTypes.APPLICATION_TTML
            else -> MimeTypes.APPLICATION_SUBRIP
        }
        // Media3 merges all configured subtitles into the main timeline. A failing subtitle would otherwise stop the film.
        subtitleFiles.load(subtitle.url.toString(), validate = { file ->
            val format = Format.Builder().setSampleMimeType(mime).build()
            val factory = DefaultSubtitleParserFactory()
            require(factory.supportsFormat(format)) { "Media3 不支持这个字幕格式" }
            val parser = factory.create(format)
            parser.parse(file.readBytes(), SubtitleParser.OutputOptions.allCues()) { }
        }, attach = { file ->
            val config = MediaItem.SubtitleConfiguration.Builder(Uri.fromFile(file)).setMimeType(mime)
                .setId("external-${subtitles.size}").setLabel(subtitle.title).setLanguage(subtitle.language)
                .setSelectionFlags(C.SELECTION_FLAG_DEFAULT).build()
            subtitles[subtitle] = config
            pendingSubtitle = subtitle
            try {
                player.setMediaItem(item(), player.currentPosition)
                player.prepare()
            } catch (e: Exception) {
                subtitles.remove(subtitle)
                pendingSubtitle = null
                throw e
            }
        }, done = done)
    }

    override fun release() {
        player.removeListener(this)
        player.removeAnalyticsListener(this)
        player.release()
        subtitleFiles.release()
        bitmapCues(emptyList())
    }
}
