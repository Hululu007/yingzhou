package tvbox.next.tvbox_client

import okhttp3.Request
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class PlaybackHttpTest {
    @Test fun credentialsFollowSameOriginRedirectsAndStayOffOtherOrigins() {
        MockWebServer().use { origin ->
            MockWebServer().use { cdn ->
                val stream = origin.url("/video")
                origin.enqueue(MockResponse().setResponseCode(302).setHeader("Location", "/playlist"))
                origin.enqueue(MockResponse().setResponseCode(307).setHeader("Location", cdn.url("/video")))
                cdn.enqueue(MockResponse().setBody("test video"))
                cdn.enqueue(MockResponse().setBody("test subtitle"))
                val http = PlaybackHttp().apply {
                    setSource(stream.toString(), mapOf(
                        "Cookie" to "session=fixture", "Authorization" to "Bearer fixture", "X-Site-Token" to "fixture",
                        "rEfErEr" to "https://player.example/", "Range" to "bytes=0-",
                    ))
                }
                http.newCall(Request.Builder().url(stream).header("Range", "bytes=16-").build()).execute().use {
                    assertEquals("test video", it.body?.string())
                }
                http.newCall(Request.Builder().url(cdn.url("/captions.srt")).build()).execute().use {
                    assertEquals("test subtitle", it.body?.string())
                }
                for (path in listOf("/video", "/playlist")) {
                    val request = origin.takeRequest()
                    assertEquals(path, request.path)
                    assertEquals("session=fixture", request.getHeader("Cookie"))
                    assertEquals("Bearer fixture", request.getHeader("Authorization"))
                    assertEquals("fixture", request.getHeader("X-Site-Token"))
                    assertEquals("bytes=16-", request.getHeader("Range"))
                }
                for (path in listOf("/video", "/captions.srt")) {
                    val request = cdn.takeRequest()
                    assertEquals(path, request.path)
                    assertNull(request.getHeader("Cookie"))
                    assertNull(request.getHeader("Authorization"))
                    assertNull(request.getHeader("X-Site-Token"))
                    assertEquals("https://player.example/", request.getHeader("Referer"))
                }
            }
        }
    }

    @Test fun frameworkRefusesCrossDomainRedirectsWhenPrivateHeadersArePresent() {
        val plain = mapOf("Referer" to "https://player.example/")
        assertEquals(plain, PlaybackHttp.frameworkHeaders(plain))
        val privateHeaders = mapOf("Cookie" to "session=fixture", "Android-Allow-Cross-Domain-Redirect" to "1")
        assertEquals(mapOf("Cookie" to "session=fixture", "android-allow-cross-domain-redirect" to "0"), PlaybackHttp.frameworkHeaders(privateHeaders))
    }
}
