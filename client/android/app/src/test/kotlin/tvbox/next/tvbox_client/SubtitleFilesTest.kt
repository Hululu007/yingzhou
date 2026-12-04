package tvbox.next.tvbox_client

import java.io.File
import java.io.IOException
import java.util.concurrent.Executor
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class SubtitleFilesTest {
    @get:Rule val temporary = TemporaryFolder()
    private val immediate = Executor { it.run() }

    @Test fun missingAndInvalidSubtitlesReportAnErrorWithoutReplacingTheExistingTrack() {
        val files = SubtitleFiles(temporary.root, { url ->
            if (url == "missing") throw IOException("HTTP 404")
            url.byteInputStream()
        }, immediate, immediate)
        val attached = mutableListOf<File>()
        var result: Exception? = null
        files.load("old track", attach = { attached += it }, done = { result = it })
        assertNull(result)
        files.load("missing", attach = { attached += it }, done = { result = it })
        assertEquals("HTTP 404", result?.message)
        files.load("invalid", validate = { throw IllegalArgumentException("invalid subtitle") },
            attach = { attached += it }, done = { result = it })
        assertEquals("invalid subtitle", result?.message)
        assertEquals("old track", attached.single().readText())
        assertEquals(attached, temporary.root.listFiles()?.toList())
        files.release()
        assertFalse(attached.single().exists())
    }

    @Test fun aDownloadFinishingAfterSwitchOrDisposeCannotChangeTheSelectedTrack() {
        val pending = ArrayDeque<Runnable>()
        val files = SubtitleFiles(temporary.root, { it.byteInputStream() }, immediate, Executor { pending.addLast(it) })
        val attached = mutableListOf<String>()
        val results = mutableListOf<Exception?>()
        for (name in listOf("old", "new")) {
            files.load(name, attach = { attached += it.readText() }, done = { results += it })
        }
        while (pending.isNotEmpty()) pending.removeFirst().run()
        assertEquals(listOf("new"), attached)
        assertEquals(listOf(true, false), results.map { it != null })
        files.load("late", attach = { attached += it.readText() }, done = { results += it })
        files.release()
        pending.removeFirst().run()
        assertEquals(listOf("new"), attached)
        assertTrue(results.last() != null)
        assertTrue(temporary.root.listFiles().isNullOrEmpty())
    }
}
