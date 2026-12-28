package ink.rea.keytao_app

import org.junit.Assert.assertEquals
import org.junit.Test

class KeytaoEmojiSearchTest {
    @Test
    fun `exact keywords outrank prefix then contains even when less recent`() {
        val entries = listOf(
            KeytaoSearchIndexEntry("🙂", listOf("开心微笑")),
            KeytaoSearchIndexEntry("😄", listOf("微笑的脸")),
            KeytaoSearchIndexEntry("😊", listOf("微笑")),
        )

        assertEquals(
            listOf("😊", "😄", "🙂"),
            KeytaoUnifiedSearch.rank(entries, "微笑", listOf("🙂", "😄")),
        )
    }

    @Test
    fun `single character queries match exact or prefix only and never substring`() {
        val entries = listOf(
            KeytaoSearchIndexEntry("🙂", listOf("大笑")),
            KeytaoSearchIndexEntry("😄", listOf("笑脸")),
            KeytaoSearchIndexEntry("😂", listOf("笑")),
        )

        assertEquals(
            listOf("😂", "😄"),
            KeytaoUnifiedSearch.rank(entries, "笑", emptyList()),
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
}
