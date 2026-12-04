package tvbox.next.tvbox_client

import okhttp3.Call
import okhttp3.Headers.Companion.toHeaders
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.OkHttpClient
import okhttp3.Request

/** Media3 loads, HLS segments and external subtitles can all redirect independently. */
internal class PlaybackHttp : Call.Factory {
    @Volatile private var client = sharedClient

    fun setSource(url: String, headers: Map<String, String>) {
        val origin = url.toHttpUrlOrNull()
        // Validate on open, before these values reach OkHttp's asynchronous network thread.
        val siteHeaders = headers.filterKeys { !it.equals(FRAMEWORK_REDIRECT, ignoreCase = true) }.toHeaders()
        client = if (siteHeaders.size == 0) sharedClient else sharedClient.newBuilder().addNetworkInterceptor { chain ->
            val request = chain.request()
            val target = request.url
            val sameOrigin = origin != null && origin.scheme == target.scheme && origin.host == target.host && origin.port == target.port
            val outgoing = request.newBuilder()
            for ((name, value) in siteHeaders) {
                if (!sameOrigin && !publicHeader(name)) continue
                // The data source owns the byte range and encoding for this particular seek/segment.
                if (name.equals("Accept-Encoding", true) || (name.equals("Range", true) && request.header("Range") != null)) continue
                outgoing.header(name, value)
            }
            chain.proceed(outgoing.build())
        }.build()
    }

    override fun newCall(request: Request): Call = client.newCall(request)

    companion object {
        private val sharedClient = OkHttpClient()
        private val publicHeaders = setOf("user-agent", "referer", "origin", "accept", "accept-language")
        private const val FRAMEWORK_REDIRECT = "android-allow-cross-domain-redirect"
        private fun publicHeader(name: String) = name.lowercase() in publicHeaders

        /** MediaPlayer handles its own HTTP. AOSP's flag refuses a change of host or scheme. */
        fun frameworkHeaders(headers: Map<String, String>): Map<String, String> {
            if (headers.keys.all { publicHeader(it) || it.equals(FRAMEWORK_REDIRECT, true) }) return headers
            return headers.filterKeys { !it.equals(FRAMEWORK_REDIRECT, true) } + (FRAMEWORK_REDIRECT to "0")
        }
    }
}
