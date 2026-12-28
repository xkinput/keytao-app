package ink.rea.keytao_app

import org.junit.Assert.*
import org.junit.Test

class KeytaoRimeDeploymentQueueTest {
    @Test fun `second request waits for the rerun result`() {
        val harness = Harness()
        val first = mutableListOf<String>()
        val joined = mutableListOf<String>()
        assertTrue(harness.request(first))
        assertFalse(harness.request(joined))

        harness.complete("original result")
        assertEquals(listOf("original result"), first)
        assertTrue(joined.isEmpty())
        assertTrue(harness.queue.running)

        harness.complete("rerun result")
        assertEquals(listOf("rerun result"), joined)
        assertFalse(harness.queue.running)
        assertEquals(2, harness.runs)
    }

    @Test fun `all requests during a run coalesce into one rerun`() {
        val harness = Harness()
        harness.request(mutableListOf())
        val joined = List(20) { mutableListOf<String>() }
        joined.forEach { assertFalse(harness.request(it)) }
        assertEquals(1, harness.runs)
        assertEquals(1, harness.queue.requests.size)

        harness.complete("original result")
        assertEquals(2, harness.runs)
        assertEquals(joined.size, harness.queue.requests.size)
        assertTrue(joined.all { it.isEmpty() })
        harness.complete("rerun result")

        assertTrue(joined.all { it == listOf("rerun result") })
        assertFalse(harness.queue.running)
        assertEquals(2, harness.runs)
    }

    @Test fun `nothing queued means no rerun and the next request can start`() {
        val harness = Harness()
        val result = mutableListOf<String>()
        assertTrue(harness.request(result))
        harness.complete("success")

        assertEquals(listOf("success"), result)
        assertFalse(harness.queue.running)
        assertTrue(harness.queue.requests.isEmpty())
        assertEquals(1, harness.runs)
        assertTrue(harness.request(mutableListOf()))
        assertEquals(2, harness.runs)
    }

    @Test fun `failure and timeout release the batch and preserve waiting requests`() {
        for (failure in listOf("failure", "timeout")) {
            val harness = Harness()
            val first = mutableListOf<String>()
            val joined = mutableListOf<String>()
            harness.request(first)
            harness.request(joined)
            harness.complete(failure)

            assertEquals(listOf(failure), first)
            assertTrue(joined.isEmpty())
            assertTrue(harness.queue.running)
            harness.complete(failure)

            assertEquals(listOf(failure), joined)
            assertFalse(harness.queue.running)
            assertTrue(harness.request(mutableListOf()))
        }
    }

    @Test fun `requests arriving during a rerun wait for its own followup`() {
        val harness = Harness()
        val duringFirst = mutableListOf<String>()
        val duringRerun = mutableListOf<String>()
        harness.request(mutableListOf())
        harness.request(duringFirst)
        harness.complete("first")
        assertFalse(harness.request(duringRerun))
        harness.complete("second")

        assertEquals(listOf("second"), duringFirst)
        assertTrue(duringRerun.isEmpty())
        harness.complete("third")
        assertEquals(listOf("third"), duringRerun)
        assertFalse(harness.queue.running)
        assertEquals(3, harness.runs)
    }

    @Test fun `busy batch runs IME then App then IME once and gives every receiver one final answer`() {
        val harness = Harness()
        val ime = mutableListOf<String>()
        val app = mutableListOf<String>()
        val waiting = mutableListOf<String>()
        val order = mutableListOf<String>()

        assertTrue(harness.request(ime, "ime", waiting, hasPlan = false))
        assertFalse(harness.batchHasPlan())
        order.add("ime-1")
        assertFalse(harness.request(app, "app", waiting, hasPlan = true))

        // Batch 1 (IME) hits busy: App becomes active next (with hasPlan=true), IME waits behind App (no error yet).
        harness.completeBusy("busy")
        assertTrue(ime.isEmpty())
        assertTrue(app.isEmpty())
        assertEquals(listOf("ime"), waiting)
        assertTrue(harness.queue.running)
        assertEquals(listOf("app"), harness.activeLabels())
        assertTrue(harness.batchHasPlan())
        order.add("app")

        // Batch 2 (App) succeeds: App gets its one final answer; IME starts Batch 3 (with hasPlan=false).
        harness.complete("app-ok")
        assertEquals(listOf("app-ok"), app)
        assertTrue(ime.isEmpty())
        assertTrue(harness.queue.running)
        assertEquals(listOf("ime"), harness.activeLabels())
        assertFalse(harness.batchHasPlan())
        order.add("ime-2")

        // Batch 3 (IME) succeeds: IME gets its one final answer; queue drains.
        harness.complete("ime-ok")
        assertEquals(listOf("ime-ok"), ime)
        assertFalse(harness.queue.running)
        assertEquals(listOf("ime-1", "app", "ime-2"), order)
        assertEquals(3, harness.runs)
    }

    @Test fun `busy batch retries at most once per request and delivers second busy as final`() {
        val harness = Harness()
        val ime = mutableListOf<String>()
        val app1 = mutableListOf<String>()
        val app2 = mutableListOf<String>()
        val waiting = mutableListOf<String>()

        assertTrue(harness.request(ime, "ime", waiting))
        assertFalse(harness.request(app1, "app1", waiting))

        // First busy requeues IME behind app1.
        harness.completeBusy("busy-1")
        assertTrue(ime.isEmpty())
        assertEquals(listOf("ime"), waiting)

        // app1 finishes, IME starts its single retry.
        harness.complete("app1-ok")
        assertEquals(listOf("app1-ok"), app1)
        assertEquals(listOf("ime"), harness.activeLabels())

        // Second app arrives and IME hits busy a second time: delivered as-is (no second retry).
        assertFalse(harness.request(app2, "app2", waiting))
        harness.completeBusy("busy-2")
        assertEquals(listOf("busy-2"), ime)
        assertEquals(listOf("ime"), waiting)
        assertEquals(listOf("app2"), harness.activeLabels())

        harness.complete("app2-ok")
        assertEquals(listOf("app2-ok"), app2)
        assertFalse(harness.queue.running)
        assertEquals(1, ime.size)
        assertEquals(1, app1.size)
        assertEquals(1, app2.size)
    }

    @Test fun `late app arrival after busy retry keeps its plan and delivers one answer each`() {
        val harness = Harness()
        val ime = mutableListOf<String>()
        val app = mutableListOf<String>()
        val waiting = mutableListOf<String>()

        // Batch 1: IME standalone (hasPlan = false) hits busy before App arrives in queue.
        assertTrue(harness.request(ime, "ime", waiting, hasPlan = false))
        assertFalse(harness.batchHasPlan())
        harness.completeBusy("busy-1")

        // Retry batch starts immediately for IME, still with hasPlan = false (never claims App's plan).
        assertTrue(ime.isEmpty())
        assertTrue(harness.queue.running)
        assertEquals(listOf("ime"), harness.activeLabels())
        assertFalse(harness.batchHasPlan())

        // App arrives late (hasPlan = true) while IME retry is running; waits behind IME retry.
        assertFalse(harness.request(app, "app", waiting, hasPlan = true))
        assertFalse(harness.batchHasPlan())

        // IME retry sees App's plan and ends busy a second time -> delivered as final, App runs next with hasPlan = true.
        harness.completeBusy("busy-2")
        assertEquals(listOf("busy-2"), ime)
        assertTrue(app.isEmpty())
        assertTrue(harness.queue.running)
        assertEquals(listOf("app"), harness.activeLabels())
        assertTrue(harness.batchHasPlan())

        harness.complete("app-ok")
        assertEquals(listOf("app-ok"), app)
        assertFalse(harness.queue.running)
        assertEquals(1, ime.size)
        assertEquals(1, app.size)
    }

    private class Harness {
        data class Entry(
            val label: String,
            val hasPlan: Boolean,
            val deliver: (String) -> Unit,
            val waiting: MutableList<String>?,
        )

        val queue = KeytaoRimeDeploymentQueue<Entry>()
        var runs = 0

        fun request(
            results: MutableList<String>,
            label: String = "",
            waiting: MutableList<String>? = null,
            hasPlan: Boolean = false,
        ): Boolean {
            val starts = queue.enqueue(Entry(label, hasPlan, { results.add(it) }, waiting))
            if (starts) runs++
            return starts
        }

        fun activeLabels(): List<String> = queue.requests.map { it.label }
        fun batchHasPlan(): Boolean = queue.requests.any { it.hasPlan }

        fun complete(result: String) {
            val completed = queue.complete()
            completed.forEach { it.deliver(result) }
            if (queue.running) runs++
        }

        fun completeBusy(result: String) {
            val completion = queue.completeBusy()
            completion.deliver.forEach { it.deliver(result) }
            completion.waiting.forEach { it.waiting?.add(it.label) }
            if (queue.running) runs++
        }
    }
}
