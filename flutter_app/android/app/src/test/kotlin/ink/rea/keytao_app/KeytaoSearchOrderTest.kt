package ink.rea.keytao_app

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

class KeytaoSearchOrderTest {
    private fun loadKeywordEntries(file: File): KeytaoPreparedSearchIndex {
        assertTrue("keyword file must exist: ${file.absolutePath}", file.isFile)
        val ordered = KeytaoUnifiedSearch.parseKeywordJson(file.readText())
        return KeytaoPreparedSearchIndex.build(
            ordered.entries.map { (key, words) -> KeytaoSearchIndexEntry(text = key, keywords = words) },
        )
    }

    @Test
    fun `matches search-order reference across all 27 queries on real emoji and symbol data`() {
        val resourceDir = File("../../../crates/keytao-theme/resources")
        val emojiIndex = loadKeywordEntries(File(resourceDir, "emoji-keywords-zh.json"))
        val symbolIndex = loadKeywordEntries(File(resourceDir, "symbol-keywords.json"))

        val expectedJson = javaClass.classLoader!!.getResourceAsStream("search-order.json")!!
            .bufferedReader().use { JSONObject(it.readText()) }
        val queries = expectedJson.keys().asSequence().toList()
        assertEquals(27, queries.size)

        for (query in queries) {
            val expectedObj = expectedJson.getJSONObject(query)
            val expectedEmoji = expectedObj.getJSONArray("emoji").let { arr ->
                List(arr.length()) { arr.getString(it) }
            }
            val expectedSymbols = expectedObj.getJSONArray("symbols").let { arr ->
                List(arr.length()) { arr.getString(it) }
            }
            val actualEmoji = KeytaoUnifiedSearch.rankPrepared(emojiIndex, query, emptyList(), limit = 12)
            val actualSymbols = KeytaoUnifiedSearch.rankPrepared(symbolIndex, query, emptyList(), limit = 12)
            assertEquals("emoji order mismatch for query '$query'", expectedEmoji, actualEmoji)
            assertEquals("symbol order mismatch for query '$query'", expectedSymbols, actualSymbols)
        }

        // Measure one search pass over both precomputed indices (warmed up).
        repeat(20) {
            for (query in queries) {
                KeytaoUnifiedSearch.rankPrepared(emojiIndex, query, emptyList(), limit = 40)
                KeytaoUnifiedSearch.rankPrepared(symbolIndex, query, emptyList(), limit = 40)
            }
        }
        val iterations = 100
        val startedNs = System.nanoTime()
        repeat(iterations) {
            for (query in queries) {
                KeytaoUnifiedSearch.rankPrepared(emojiIndex, query, emptyList(), limit = 40)
                KeytaoUnifiedSearch.rankPrepared(symbolIndex, query, emptyList(), limit = 40)
            }
        }
        val elapsedMs = (System.nanoTime() - startedNs) / 1_000_000.0
        val perSearchMs = elapsedMs / (iterations * queries.size)
        println(String.format("KeytaoUnifiedSearch average latency per search (emoji+symbols): %.3f ms", perSearchMs))
        assertTrue("single search should stay fast (< 10ms), was ${perSearchMs}ms", perSearchMs < 10.0)
    }

    @Test
    fun `tab label keywords never outrank rank 5`() {
        val entries = KeytaoUnifiedSearch.buildSymbolSearchEntries(
            tabs = listOf(
                "数学" to listOf("∫", "+"),
            ),
            keywordMap = mapOf(
                "∫" to listOf("积分", "integral"),
                "+" to listOf("加号", "数学", "plus"),
            ),
        )
        val index = KeytaoPreparedSearchIndex.build(entries)
        // "+" has "数学" as an actual keyword (rank 2), while "∫" only has it as tab label (rank 5).
        assertEquals(listOf("+", "∫"), KeytaoUnifiedSearch.rankPrepared(index, "数学", emptyList(), limit = 10))
    }
}
