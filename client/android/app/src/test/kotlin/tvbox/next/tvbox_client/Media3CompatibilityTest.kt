package tvbox.next.tvbox_client

import androidx.media3.common.C
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class Media3CompatibilityTest {
    @Test fun engineLiveSchemesUseThePackagedTransports() {
        for (scheme in listOf("http", "https", "udp", "rtsp", "RTSP")) assertTrue(scheme, media3SupportsScheme(scheme))
        for (scheme in listOf("rtmp", "rtmps", "mms", "rtp")) assertFalse(scheme, media3SupportsScheme(scheme))
    }

    @Test fun localMediaAndSidecarsCanStillOpen() {
        for (scheme in listOf(null, "file", "asset", "content", "data")) assertTrue(scheme, media3SupportsScheme(scheme))
    }

    @Test fun unsupportedAudioOrVideoTriggersFallbackOnlyIfNoPlayableAlternativeExists() {
        val video = C.TRACK_TYPE_VIDEO
        val audio = C.TRACK_TYPE_AUDIO
        val unsupportedAudio = mapOf(video to listOf(true), audio to listOf(false))
        assertEquals(audio, unsupportedMediaTrack(unsupportedAudio, emptySet()))
        assertEquals(video, unsupportedMediaTrack(mapOf(video to listOf(false), audio to listOf(true)), emptySet()))
        assertNull(unsupportedMediaTrack(mapOf(video to listOf(true), audio to listOf(false, true)), emptySet()))
        assertNull(unsupportedMediaTrack(mapOf(audio to listOf(true)), emptySet()))
        assertNull(unsupportedMediaTrack(unsupportedAudio, setOf(audio)))
    }
}
