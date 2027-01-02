package ink.rea.keytao_app

import org.junit.Assert.assertEquals
import org.junit.Test

class KeytaoEmojiSearchTest {
    @Test
    fun `exact name outranks name contains then other word prefix then contains even when less recent`() {
        val entries = listOf(
            KeytaoSearchIndexEntry("🙂", listOf("表情", "开心微笑")),
            KeytaoSearchIndexEntry("😄", listOf("表情", "微笑的脸")),
            KeytaoSearchIndexEntry("😀", listOf("微笑的脸")),
            KeytaoSearchIndexEntry("😊", listOf("微笑")),
        )

        assertEquals(
            listOf("😊", "😀", "😄", "🙂"),
            KeytaoUnifiedSearch.rank(entries, "微笑", listOf("🙂", "😄")),
        )
    }

    @Test
    fun `single chinese character allows contains while single latin letter requires prefix`() {
        val zhEntries = listOf(
            KeytaoSearchIndexEntry("🙂", listOf("大笑")),
            KeytaoSearchIndexEntry("😄", listOf("笑脸")),
            KeytaoSearchIndexEntry("😂", listOf("笑")),
        )
        assertEquals(
            listOf("😂", "😄", "🙂"),
            KeytaoUnifiedSearch.rank(zhEntries, "笑", emptyList()),
        )

        val enEntries = listOf(
            KeytaoSearchIndexEntry("🐶", listOf("dog", "oh")),
            KeytaoSearchIndexEntry("🏠", listOf("house")),
            KeytaoSearchIndexEntry("😀", listOf("happy")),
        )
        assertEquals(
            listOf("🏠", "😀"),
            KeytaoUnifiedSearch.rank(enEntries, "h", emptyList()),
        )
    }

    @Test
    fun `recent order boosts equal tiers then data order breaks ties`() {
        val entries = listOf(
            KeytaoSearchIndexEntry("😄", listOf("笑")),
            KeytaoSearchIndexEntry("😁", listOf("笑")),
            KeytaoSearchIndexEntry("😂", listOf("笑")),
        )

        assertEquals(
            listOf("😂", "😁", "😄"),
            KeytaoUnifiedSearch.rank(entries, "笑", listOf("😂", "😁", "😂")),
        )
        assertEquals(
            listOf("😄", "😁", "😂"),
            KeytaoUnifiedSearch.rank(entries, "笑", emptyList()),
        )
    }

    @Test
    fun `multi word queries require every word to match case insensitively`() {
        val entries = listOf(
            KeytaoSearchIndexEntry("😂", listOf("喜极而泣", "LOL", "happy", "tears")),
            KeytaoSearchIndexEntry("🥲", listOf("含泪的笑脸", "happy", "smile")),
            KeytaoSearchIndexEntry("🛜", listOf("无线", "Wi-Fi", "网络")),
        )

        assertEquals(listOf("😂"), KeytaoUnifiedSearch.rank(entries, " loL ", emptyList()))
        assertEquals(listOf("😂"), KeytaoUnifiedSearch.rank(entries, "happy tears", emptyList()))
        assertEquals(listOf("😂"), KeytaoUnifiedSearch.rank(entries, "极而", emptyList()))
        assertEquals(listOf("🛜"), KeytaoUnifiedSearch.rank(entries, "wi-f", emptyList()))
        assertEquals(emptyList<String>(), KeytaoUnifiedSearch.rank(entries, "happy wifi", listOf("😂")))
    }

    @Test
    fun `empty query shows unique recents and result count caps at 40 by default`() {
        val entries = (1..55).map { idx ->
            KeytaoSearchIndexEntry("E$idx", listOf("smile"))
        }

        assertEquals(
            listOf("😁", "😄"),
            KeytaoUnifiedSearch.rank(entries, " ", listOf("😁", "😁", "😄")),
        )
        assertEquals(40, KeytaoUnifiedSearch.rank(entries, "smile", emptyList()).size)
        assertEquals(listOf("E1"), KeytaoUnifiedSearch.rank(entries, "smile", emptyList(), limit = 1))
        assertEquals(emptyList<String>(), KeytaoUnifiedSearch.rank(entries, "smile", emptyList(), limit = -1))
        assertEquals(emptyList<String>(), KeytaoUnifiedSearch.rank(entries, "", listOf("😄"), limit = 0))
    }

    /**
     * The view adds its first candidate to a Chinese query. Told about the query before it has the
     * new state, it searched "笑笑" after "笑" was committed and never searched again.
     */
    @Test
    fun `a committed word is searched with the engine state that follows it`() {
        val source = java.io.File("src/main/kotlin/ink/rea/keytao_app")
        val service = source.resolve("KeytaoInputMethodService.kt").readText()
        val gate = service.substringAfter("private val hostInputGate = KeytaoHostInputGate(")
            .substringBefore("isWordCardActive = ")
        assertEquals(false, gate.contains("updateUnifiedSearch"))

        val updateState = source.resolve("KeytaoKeyboardView.kt").readText()
            .substringAfter("fun updateState(").substringBefore("\n    fun ")
        val newState = updateState.indexOf("state = next\n")
        assertEquals(true, newState >= 0 && updateState.indexOf("refreshUnifiedSearchResults()") > newState)
    }
}
