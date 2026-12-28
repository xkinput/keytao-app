package ink.rea.keytao_app

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream

class KeytaoFontPickerTest {
    @Test
    fun copyStreamWithLimitCopiesExactLimit() {
        val data = ByteArray(1024) { (it % 251).toByte() }
        val out = ByteArrayOutputStream()
        val copied = copyStreamWithLimit(ByteArrayInputStream(data), out, 1024L, bufferSize = 128)
        assertEquals(1024L, copied)
        assertArrayEquals(data, out.toByteArray())
    }

    @Test
    fun copyStreamWithLimitStopsWhenOverLimit() {
        val data = ByteArray(1025) { 7 }
        val out = ByteArrayOutputStream()
        try {
            copyStreamWithLimit(ByteArrayInputStream(data), out, 1024L, bufferSize = 256)
            fail("Expected StreamLimitExceededException")
        } catch (ex: StreamLimitExceededException) {
            assertEquals(1024L, ex.limitBytes)
            assertTrue(out.size() <= 1024)
        }
    }

    @Test
    fun sanitizePickedFontFileNameStripsPathsAndControlChars() {
        assertEquals("MyFont.ttf", sanitizePickedFontFileName("MyFont.ttf", 0))
        assertEquals("evil.ttf", sanitizePickedFontFileName("../../evil.ttf", 1))
        assertEquals("win.otf", sanitizePickedFontFileName("C:\\fonts\\win.otf", 2))
        assertEquals("clean.woff2", sanitizePickedFontFileName("cle\u0000an\n.woff2", 3))
        assertEquals("font-4", sanitizePickedFontFileName("..", 4))
        assertEquals("font-5", sanitizePickedFontFileName(null, 5))
    }

    @Test
    fun fontImportLimitIs100MiB() {
        assertEquals(100L * 1024 * 1024, MAX_FONT_IMPORT_BYTES)
    }
}
