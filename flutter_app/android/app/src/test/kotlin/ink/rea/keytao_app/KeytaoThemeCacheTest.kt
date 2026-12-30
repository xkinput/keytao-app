package ink.rea.keytao_app

import java.io.File
import java.nio.file.Files
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNotSame
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

class KeytaoThemeCacheTest {
    private lateinit var root: File

    @Before
    fun setUp() {
        root = Files.createTempDirectory("keytao-theme-cache").toFile()
    }

    @After
    fun tearDown() {
        root.deleteRecursively()
    }

    private fun advanceDirectoryMtime(dir: File, previous: Long) {
        val next = maxOf(System.currentTimeMillis() + 2_000L, previous + 2_000L)
        assertTrue("failed to advance directory mtime", dir.setLastModified(next))
    }

    @Test
    fun `fonts directory import, delete, and re-import invalidate theme cache without theme yaml change`() {
        val themeFile = File(root, "theme.yaml").apply { writeText("font:\n  family: CustomFont\n") }
        val fontsDir = File(root, "fonts")
        val cache = KeytaoThemeCache<String>()
        var loads = 0

        fun resolve(reloadStamp: String? = null): String {
            val sig = themeCacheSignature(themeFile, fontsDir, reloadStamp, "light")
            return cache.getOrLoad(sig) { "theme-${++loads}" }
        }

        val initial = resolve()
        assertEquals(1, loads)
        assertSame(initial, resolve())
        assertEquals(1, loads)

        // Import a font for a family the theme already names; theme.yaml does not change.
        assertTrue(fontsDir.mkdirs())
        val fontFile = File(fontsDir, "0123456789abcdef.ttf").apply { writeBytes(byteArrayOf(1, 2, 3, 4)) }
        val mtimeAfterImport = fontsDir.lastModified()
        val afterImport = resolve()
        assertEquals(2, loads)
        assertNotSame(initial, afterImport)
        assertSame(afterImport, resolve())
        assertEquals(2, loads)

        // Delete the imported font; theme.yaml still does not change.
        assertTrue(fontFile.delete())
        if (fontsDir.lastModified() == mtimeAfterImport) advanceDirectoryMtime(fontsDir, mtimeAfterImport)
        val mtimeAfterDelete = fontsDir.lastModified()
        val afterDelete = resolve()
        assertEquals(3, loads)
        assertNotSame(afterImport, afterDelete)

        // Re-import the same file (same path and content).
        fontFile.writeBytes(byteArrayOf(1, 2, 3, 4))
        if (fontsDir.lastModified() == mtimeAfterDelete) advanceDirectoryMtime(fontsDir, mtimeAfterDelete)
        val afterReimport = resolve()
        assertEquals(4, loads)
        assertNotSame(afterDelete, afterReimport)
    }

    @Test
    fun `reload stamp change invalidates theme cache even when theme file and fonts dir mtime stay equal`() {
        val themeFile = File(root, "theme.yaml").apply { writeText("font:\n  family: CustomFont\n") }
        val fontsDir = File(root, "fonts").apply { mkdirs() }
        val cache = KeytaoThemeCache<String>()
        var loads = 0

        fun resolve(stamp: String?): String =
            cache.getOrLoad(themeCacheSignature(themeFile, fontsDir, stamp, "dark")) { "theme-${++loads}" }

        val v1 = resolve(null)
        assertEquals(1, loads)
        assertSame(v1, resolve(null))
        assertEquals(1, loads)

        val v2 = resolve("20:100:aaaaaaaaaaaaaaaa")
        assertEquals(2, loads)
        assertNotSame(v1, v2)
        assertSame(v2, resolve("20:100:aaaaaaaaaaaaaaaa"))
        assertEquals(2, loads)

        val v3 = resolve("20:200:bbbbbbbbbbbbbbbb")
        assertEquals(3, loads)
        assertNotSame(v2, v3)
    }

    @Test
    fun `directoryMtimeSignature uses stat only and ignores missing or non-directory paths`() {
        val missing = File(root, "fonts")
        val missingSig = directoryMtimeSignature(missing)
        assertTrue(missingSig.endsWith(":-"))

        val regularFile = File(root, "not-a-dir").apply { writeText("x") }
        assertTrue(directoryMtimeSignature(regularFile).endsWith(":-"))

        assertTrue(missing.mkdirs())
        val createdSig = directoryMtimeSignature(missing)
        assertNotEquals(missingSig, createdSig)
        assertFalse(createdSig.endsWith(":-"))

        val nested = File(missing, "sub").apply { mkdirs() }
        val beforeNestedWrite = directoryMtimeSignature(missing)
        File(nested, "ignored.ttf").writeBytes(byteArrayOf(9, 8, 7))
        // Stat of fonts/ does not list subdirectories or entries.
        assertEquals(beforeNestedWrite, directoryMtimeSignature(missing))

        advanceDirectoryMtime(missing, missing.lastModified())
        assertNotEquals(beforeNestedWrite, directoryMtimeSignature(missing))
    }

    @Test
    fun `unreadable font file is tried once per change and retried after fonts dir or reload stamp changes`() {
        val gate = KeytaoFontLoadGate()
        var attempts = 0
        val path = File(root, "fonts/0123456789abcdef.ttf").absolutePath
        val key1 = KeytaoFontLoadKey(path, 0, "fonts:100", "stamp-1")

        assertNull(gate.load(key1) { _, _ -> attempts++; null })
        assertEquals(1, attempts)

        // Repeated loads without a fonts/ or reload-stamp change must not touch the file again.
        assertNull(gate.load(key1) { _, _ -> attempts++; "unexpected" })
        assertNull(gate.load(key1) { _, _ -> attempts++; error("should not retry") })
        assertEquals(1, attempts)

        // After delete + re-import (fonts dir signature changed), retry once at the same path.
        val key2 = KeytaoFontLoadKey(path, 0, "fonts:200", "stamp-1")
        val loaded = gate.load(key2) { _, _ -> attempts++; "face-v2" }
        assertEquals("face-v2", loaded)
        assertEquals(2, attempts)

        // A throwing loader also negative-caches until reload stamp changes.
        val key3 = KeytaoFontLoadKey(path, 0, "fonts:300", "stamp-1")
        assertNull(gate.load(key3) { _, _ -> attempts++; throw IllegalStateException("corrupt") })
        assertNull(gate.load(key3) { _, _ -> attempts++; "should-not-run" })
        assertEquals(3, attempts)

        val key4 = KeytaoFontLoadKey(path, 0, "fonts:300", "stamp-2")
        assertEquals("face-v4", gate.load(key4) { _, _ -> attempts++; "face-v4" })
        assertEquals(4, attempts)
    }

    @Test
    fun `theme cache drops previous theme before loading replacement so only one theme is retained`() {
        val cache = KeytaoThemeCache<Any>()
        val first = Any()
        var sawCacheEmptyDuringReload = false

        assertSame(first, cache.getOrLoad("sig-1") { first })
        val second = Any()
        val loaded = cache.getOrLoad("sig-2") {
            sawCacheEmptyDuringReload = cache.isStale("sig-1")
            second
        }
        assertTrue(sawCacheEmptyDuringReload)
        assertSame(second, loaded)
        assertTrue(cache.isStale("sig-1"))
        assertFalse(cache.isStale("sig-2"))
    }

    @Test
    fun `same path after change invokes font loader fresh and never returns stale typeface`() {
        val gate = KeytaoFontLoadGate()
        val path = File(root, "fonts/same.ttf").absolutePath
        var version = 0

        val first = gate.load(KeytaoFontLoadKey(path, 0, "fonts:1", "stamp-1")) { _, _ -> "face-${++version}" }
        val second = gate.load(KeytaoFontLoadKey(path, 0, "fonts:2", "stamp-2")) { _, _ -> "face-${++version}" }
        assertEquals("face-1", first)
        assertEquals("face-2", second)
        assertNotSame(first, second)
    }

    @Test
    fun `availability refresh resolves and applies theme while keyboard is open on stamp or stale change`() {
        assertFalse(shouldRefreshThemeOnAvailability(recovered = false, stampChanged = false, themeStale = false))
        assertTrue(shouldRefreshThemeOnAvailability(recovered = true, stampChanged = false, themeStale = false))
        assertTrue(shouldRefreshThemeOnAvailability(recovered = false, stampChanged = true, themeStale = false))
        assertTrue(shouldRefreshThemeOnAvailability(recovered = false, stampChanged = false, themeStale = true))

        assertTrue(shouldApplyLiveTheme(recovered = true, viewHasSameTheme = true))
        assertTrue(shouldApplyLiveTheme(recovered = false, viewHasSameTheme = false))
        assertFalse(shouldApplyLiveTheme(recovered = false, viewHasSameTheme = true))
    }

    @Test
    fun `system font cache warm coordinator deduplicates concurrent runs and notifies completion`() {
        val pending = ArrayDeque<() -> Unit>()
        val coordinator = KeytaoSystemFontWarmCoordinator { pending.addLast(it) }
        var warmRuns = 0
        val completed = mutableListOf<Boolean>()

        assertTrue(coordinator.trigger(warm = { warmRuns++; true }, onCompleted = { completed.add(it) }))
        // Second trigger while the first scan is still queued/running must be coalesced.
        assertFalse(coordinator.trigger(warm = { warmRuns++; true }, onCompleted = { completed.add(it) }))
        assertEquals(1, pending.size)

        pending.removeFirst().invoke()
        assertEquals(1, warmRuns)
        assertEquals(listOf(true), completed)

        // After completion (even after a throwing warm), a subsequent trigger can run again.
        assertTrue(
            coordinator.trigger(
                warm = { warmRuns++; throw IllegalStateException("unwritable") },
                onCompleted = { completed.add(it) },
            ),
        )
        pending.removeFirst().invoke()
        assertEquals(2, warmRuns)
        assertEquals(listOf(true, false), completed)

        assertTrue(coordinator.trigger(warm = { warmRuns++; false }, onCompleted = { completed.add(it) }))
        pending.removeFirst().invoke()
        assertEquals(3, warmRuns)
        assertEquals(listOf(true, false, false), completed)
    }
}
