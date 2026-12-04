package tvbox.next.tvbox_client

import android.content.Context
import android.net.Uri
import android.os.Handler
import android.os.Looper
import androidx.media3.datasource.DataSourceInputStream
import androidx.media3.datasource.DataSpec
import androidx.media3.datasource.DefaultDataSource
import androidx.media3.datasource.okhttp.OkHttpDataSource
import java.io.File
import java.io.IOException
import java.io.InputStream
import java.util.concurrent.Executor
import java.util.concurrent.Executors

/** A session owns its subtitle files. Only the latest selection can attach a completed download. */
internal class SubtitleFiles(
    private val directory: File,
    private val open: (String) -> InputStream,
    private val io: Executor,
    private val main: Executor,
) {
    constructor(context: Context, http: PlaybackHttp) : this(context.cacheDir, reader(context, http), downloads,
        Handler(Looper.getMainLooper()).let { handler -> Executor { handler.post(it) } })

    private val files = mutableListOf<File>()
    @Volatile private var selection = 0L

    fun cancelPending() { selection++ }

    fun load(url: String, validate: (File) -> Unit = {}, attach: (File) -> Unit, done: (Exception?) -> Unit) {
        val current = ++selection
        io.execute {
            var staged: File? = null
            val failure = try {
                check(current == selection) { "字幕选择已变更" }
                val file = File.createTempFile("sidecar-", ".sub", directory)
                staged = file
                open(url).use { input -> file.outputStream().use { output ->
                    val buffer = ByteArray(8192)
                    var total = 0L
                    while (true) {
                        val read = input.read(buffer)
                        if (read < 0) break
                        total += read
                        if (total > 16 * 1024 * 1024) throw IOException("字幕文件超过 16 MiB")
                        output.write(buffer, 0, read)
                    }
                } }
                check(current == selection) { "字幕选择已变更" }
                validate(file)
                null
            } catch (e: Exception) { e }
            main.execute {
                val result = try {
                    check(current == selection) { "字幕选择已变更" }
                    if (failure != null) throw failure
                    val file = checkNotNull(staged)
                    attach(file)
                    files.add(file)
                    null
                } catch (e: Exception) { staged?.delete(); e }
                done(result)
            }
        }
    }

    fun release() {
        cancelPending()
        files.forEach { it.delete() }
        files.clear()
    }

    private companion object {
        val downloads = Executors.newFixedThreadPool(2)

        fun reader(context: Context, http: PlaybackHttp): (String) -> InputStream {
            val factory = DefaultDataSource.Factory(context, OkHttpDataSource.Factory(http))
            return { url -> DataSourceInputStream(factory.createDataSource(), DataSpec(Uri.parse(url))) }
        }
    }
}
