package ink.rea.keytao_app

import org.junit.Assert.*
import org.junit.Test
import kotlin.random.Random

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
        val order = mutableListOf<String>()

        assertTrue(harness.request(ime, "ime", hasPlan = false))
        assertFalse(harness.queue.hasPlan)
        order.add("ime-1")
        assertFalse(harness.request(app, "app", hasPlan = true))

        // Batch 1 (IME) hits busy: App runs next (hasPlan=true), IME waits in ime list.
        harness.completeBusy("busy", nowMs = 1_000L)
        assertTrue(ime.isEmpty())
        assertTrue(app.isEmpty())
        assertEquals(listOf("ime"), harness.waitingLabels())
        assertTrue(harness.queue.running)
        assertEquals(listOf("app"), harness.activeLabels())
        assertTrue(harness.queue.hasPlan)
        order.add("app")

        // Batch 2 (App) succeeds: App gets its final answer; IME starts Batch 3 (hasPlan=false).
        harness.complete("app-ok", nowMs = 5_000L)
        assertEquals(listOf("app-ok"), app)
        assertTrue(ime.isEmpty())
        assertTrue(harness.queue.running)
        assertEquals(listOf("ime"), harness.activeLabels())
        assertFalse(harness.queue.hasPlan)
        assertTrue(harness.waitingLabels().isEmpty())
        order.add("ime-2")

        // Batch 3 (IME) succeeds: IME gets its final answer; queue drains.
        harness.complete("ime-ok", nowMs = 6_000L)
        assertEquals(listOf("ime-ok"), ime)
        assertFalse(harness.queue.running)
        assertEquals(listOf("ime-1", "app", "ime-2"), order)
        assertEquals(3, harness.runs)
    }

    @Test fun `standalone busy retries until 600s after first busy and only expired requests give up`() {
        val harness = Harness()
        val ime1 = mutableListOf<String>()
        val ime2 = mutableListOf<String>()

        assertTrue(harness.request(ime1, "ime1", hasPlan = false))
        // First busy starts ime1's 600s clock at 10_000ms.
        harness.completeBusy("busy-1", nowMs = 10_000L)
        assertTrue(ime1.isEmpty())
        assertEquals(listOf("ime1"), harness.activeLabels())

        // Several busy retries under 600s (including 599_999ms) keep ime1 alive.
        harness.completeBusy("busy-2", nowMs = 200_000L)
        harness.completeBusy("busy-3", nowMs = 609_999L)
        assertTrue(ime1.isEmpty())
        assertEquals(listOf("ime1"), harness.activeLabels())

        // ime2 arrives during ime1's busy retry; at 610_000ms ime1 hits 600s and gives up,
        // while ime2 has not had its own busy yet and runs next.
        assertFalse(harness.request(ime2, "ime2", hasPlan = false))
        harness.completeBusy("busy-4", nowMs = 610_000L)
        assertEquals(listOf("busy-4"), ime1)
        assertTrue(ime2.isEmpty())
        assertTrue(harness.queue.running)
        assertFalse(harness.queue.hasPlan)
        assertEquals(listOf("ime2"), harness.activeLabels())

        // ime2's first busy starts its own clock at 611_000ms, then succeeds.
        harness.completeBusy("busy-5", nowMs = 611_000L)
        assertTrue(ime2.isEmpty())
        harness.complete("ime2-ok", nowMs = 612_000L)
        assertEquals(listOf("ime2-ok"), ime2)
        assertFalse(harness.queue.running)
    }

    @Test fun `long app run over 600s does not expire waiting ime if standalone then succeeds`() {
        val harness = Harness()
        val ime = mutableListOf<String>()
        val app = mutableListOf<String>()

        harness.request(ime, "ime", hasPlan = false)
        harness.request(app, "app", hasPlan = true)
        // First busy at 1_000ms starts ime's clock, App starts next.
        harness.completeBusy("busy", nowMs = 1_000L)
        assertTrue(harness.queue.hasPlan)
        assertEquals(listOf("app"), harness.activeLabels())
        assertEquals(listOf("ime"), harness.waitingLabels())

        // App takes 700s (> 600s); ime's clock is only checked on busy, so standalone still runs.
        harness.complete("app-ok", nowMs = 701_000L)
        assertEquals(listOf("app-ok"), app)
        assertTrue(ime.isEmpty())
        assertFalse(harness.queue.hasPlan)
        assertEquals(listOf("ime"), harness.activeLabels())

        // Standalone succeeds at 702_000ms: ime gets success, not busy.
        harness.complete("ime-ok", nowMs = 702_000L)
        assertEquals(listOf("ime-ok"), ime)
        assertFalse(harness.queue.running)
    }

    @Test fun `plan run result is always final even with error or busy text`() {
        for (result in listOf("error", KeytaoRimeDeployService.busyDeployError)) {
            val harness = Harness()
            val app = mutableListOf<String>()
            val ime = mutableListOf<String>()
            assertTrue(harness.request(app, "app", hasPlan = true))
            assertFalse(harness.request(ime, "ime", hasPlan = false))

            val busy = result == KeytaoRimeDeployService.busyDeployError
            harness.complete(result, busy = busy, nowMs = 1_000L)
            assertEquals(listOf(result), app)
            assertTrue(ime.isEmpty())
            assertTrue(harness.queue.running)
            assertFalse(harness.queue.hasPlan)
            assertEquals(listOf("ime"), harness.activeLabels())

            harness.complete("ime-ok", nowMs = 2_000L)
            assertEquals(listOf("ime-ok"), ime)
            assertFalse(harness.queue.running)
        }
    }

    @Test fun `every open request is notified on every run start`() {
        val harness = Harness()
        val ime1 = mutableListOf<String>()
        val app1 = mutableListOf<String>()
        val ime2 = mutableListOf<String>()
        val app2 = mutableListOf<String>()

        harness.request(ime1, "ime1", hasPlan = false)
        assertEquals(listOf(setOf("ime1") to emptySet<String>()), harness.runStartNotifications)

        harness.request(app1, "app1", hasPlan = true)
        harness.request(ime2, "ime2", hasPlan = false)
        harness.completeBusy("busy", nowMs = 1_000L)
        assertEquals(
            setOf("app1") to setOf("ime1", "ime2"),
            harness.runStartNotifications.last(),
        )

        // Second app arrives while app1 runs; app2 runs before ime1+ime2, still notifying ime1+ime2.
        harness.request(app2, "app2", hasPlan = true)
        harness.complete("app1-ok", nowMs = 2_000L)
        assertEquals(
            setOf("app2") to setOf("ime1", "ime2"),
            harness.runStartNotifications.last(),
        )

        harness.complete("app2-ok", nowMs = 3_000L)
        assertEquals(
            setOf("ime1", "ime2") to emptySet<String>(),
            harness.runStartNotifications.last(),
        )

        harness.complete("ime-ok", nowMs = 4_000L)
        assertEquals(listOf("app1-ok"), app1)
        assertEquals(listOf("app2-ok"), app2)
        assertEquals(listOf("ime-ok"), ime1)
        assertEquals(listOf("ime-ok"), ime2)
        assertFalse(harness.queue.running)
    }

    // Round 4 Probe 1 (scenario g): mixed pending [App, IME2] after completed IME1 must not merge.
    @Test fun `probe 1 - pending app and ime2 after completed ime1 run separately`() {
        val harness = Harness()
        val ime1 = mutableListOf<String>()
        val app = mutableListOf<String>()
        val ime2 = mutableListOf<String>()
        harness.request(ime1, "ime1", hasPlan = false)
        harness.request(app, "app", hasPlan = true)
        harness.request(ime2, "ime2", hasPlan = false)

        harness.complete("ime1-ok", nowMs = 1_000L)
        assertEquals(listOf("ime1-ok"), ime1)
        assertTrue(harness.queue.running)
        assertTrue(harness.queue.hasPlan)
        assertEquals(listOf("app"), harness.activeLabels())
        assertEquals(listOf("ime2"), harness.waitingLabels())

        harness.complete("app-plan-ok", nowMs = 2_000L)
        assertEquals(listOf("app-plan-ok"), app)
        assertTrue(ime2.isEmpty())
        assertTrue(harness.queue.running)
        assertFalse(harness.queue.hasPlan)
        assertEquals(listOf("ime2"), harness.activeLabels())

        harness.complete("ime2-ok", nowMs = 3_000L)
        assertEquals(listOf("ime2-ok"), ime2)
        assertFalse(harness.queue.running)
    }

    // Round 4 Probe 2 (scenario g): pending [App, IME2] during IME1 busy retry runs App then standalone [IME1, IME2].
    @Test fun `probe 2 - pending app and ime2 during ime1 busy retry run app then standalone ime`() {
        val harness = Harness()
        val ime1 = mutableListOf<String>()
        val app = mutableListOf<String>()
        val ime2 = mutableListOf<String>()
        harness.request(ime1, "ime1", hasPlan = false)
        harness.completeBusy("busy-1", nowMs = 1_000L)
        assertTrue(ime1.isEmpty())

        harness.request(app, "app", hasPlan = true)
        harness.request(ime2, "ime2", hasPlan = false)

        harness.completeBusy("busy-2", nowMs = 2_000L)
        assertTrue(ime1.isEmpty())
        assertTrue(harness.queue.hasPlan)
        assertEquals(listOf("app"), harness.activeLabels())
        assertEquals(listOf("ime1", "ime2"), harness.waitingLabels())

        harness.complete("app-plan-ok", nowMs = 3_000L)
        assertEquals(listOf("app-plan-ok"), app)
        assertTrue(ime1.isEmpty())
        assertTrue(ime2.isEmpty())
        assertFalse(harness.queue.hasPlan)
        assertEquals(listOf("ime1", "ime2"), harness.activeLabels())

        harness.complete("ime-ok", nowMs = 4_000L)
        assertEquals(listOf("ime-ok"), ime1)
        assertEquals(listOf("ime-ok"), ime2)
        assertFalse(harness.queue.running)
    }

    // Round 4 Probe 3 (scenario a2): late App arrival during IME1 busy retry runs App then IME1 standalone.
    @Test fun `probe 3 - late app arrival during ime1 busy retry still runs ime1 after app`() {
        val harness = Harness()
        val ime1 = mutableListOf<String>()
        val app = mutableListOf<String>()
        harness.request(ime1, "ime1", hasPlan = false)
        harness.completeBusy("busy-1", nowMs = 1_000L)
        assertTrue(ime1.isEmpty())
        assertFalse(harness.queue.hasPlan)
        assertEquals(listOf("ime1"), harness.activeLabels())

        harness.request(app, "app", hasPlan = true)
        harness.completeBusy("busy-2", nowMs = 2_000L)
        assertTrue(ime1.isEmpty())
        assertTrue(harness.queue.hasPlan)
        assertEquals(listOf("app"), harness.activeLabels())
        assertEquals(listOf("ime1"), harness.waitingLabels())

        harness.complete("app-plan-ok", nowMs = 3_000L)
        assertEquals(listOf("app-plan-ok"), app)
        assertTrue(ime1.isEmpty())
        assertFalse(harness.queue.hasPlan)
        assertEquals(listOf("ime1"), harness.activeLabels())

        harness.complete("ime1-ok", nowMs = 4_000L)
        assertEquals(listOf("ime1-ok"), ime1)
        assertFalse(harness.queue.running)
    }

    // Round 4 Probe 4 (scenario d+g): dead App failing with missing plan must never fail live IME2.
    @Test fun `probe 4 - dead app error never fails live ime2`() {
        val harness = Harness()
        val ime1 = mutableListOf<String>()
        val deadApp = mutableListOf<String>()
        val liveIme2 = mutableListOf<String>()
        harness.request(ime1, "ime1", hasPlan = false)
        harness.request(deadApp, "dead-app", hasPlan = true)
        harness.request(liveIme2, "live-ime2", hasPlan = false)

        harness.complete("ime1-ok", nowMs = 1_000L)
        assertEquals(listOf("ime1-ok"), ime1)
        assertTrue(harness.queue.hasPlan)
        assertEquals(listOf("dead-app"), harness.activeLabels())

        harness.complete("invalid Android deployment file", nowMs = 2_000L)
        assertEquals(listOf("invalid Android deployment file"), deadApp)
        assertTrue(liveIme2.isEmpty())
        assertFalse(harness.queue.hasPlan)
        assertEquals(listOf("live-ime2"), harness.activeLabels())

        harness.complete("ime2-ok", nowMs = 3_000L)
        assertEquals(listOf("ime2-ok"), liveIme2)
        assertFalse(harness.queue.running)
    }

    // Outcome-based random walk across fixed seeds modeling plan_lock, plan file,
    // App snapshots, early/late/killed App requests, popup words in every phase,
    // repeated busy results, and clock jumps.
    @Test fun `random walk preserves compiled words and final answer invariants`() {
        var totalRuns = 0
        var totalWords = 0
        var seedsWithoutGiveUp = 0
        var seedsWithGiveUp = 0
        var multiBusySuccesses = 0
        var orphanCleanups = 0
        var deadAppWithLiveIme = 0
        var longAppJumpImeSuccesses = 0

        for (seed in 1L..300L) {
            val stats = runRandomWalk(seed, allowGiveUpJumps = seed % 4L == 0L)
            totalRuns += stats.runs
            totalWords += stats.wordsAdded
            if (stats.anyGaveUp) seedsWithGiveUp++ else seedsWithoutGiveUp++
            multiBusySuccesses += stats.multiBusySuccesses
            orphanCleanups += stats.orphanCleanups
            deadAppWithLiveIme += stats.deadAppWithLiveIme
            longAppJumpImeSuccesses += stats.longAppJumpImeSuccesses
        }

        assertTrue("expected substantial runs, got $totalRuns", totalRuns > 2_000)
        assertTrue("expected substantial words, got $totalWords", totalWords > 2_000)
        assertTrue("expected seeds without give-up, got $seedsWithoutGiveUp", seedsWithoutGiveUp >= 200)
        assertTrue("expected seeds with give-up, got $seedsWithGiveUp", seedsWithGiveUp >= 20)
        assertTrue("expected multi-busy successes, got $multiBusySuccesses", multiBusySuccesses >= 50)
        assertTrue("expected orphan plan cleanups, got $orphanCleanups", orphanCleanups >= 20)
        assertTrue("expected dead App + live IME overlaps, got $deadAppWithLiveIme", deadAppWithLiveIme >= 10)
        assertTrue(
            "expected >600s App jump with IME success, got $longAppJumpImeSuccesses",
            longAppJumpImeSuccesses >= 10,
        )
    }

    private enum class AppPhase { IDLE, STAGING_NO_PLAN, STAGED_NOT_SENT, ENQUEUED }
    private enum class LockHolder { NONE, APP, STANDALONE }
    private enum class StandaloneStage { NONE, STARTED, COMPILING, EXIT_GRACE, BUSY_WAIT }

    private data class PlanFile(val deployId: Int, val snapshot: Set<String>)

    private data class WalkAnswer(
        val runId: Int,
        val runHasPlan: Boolean,
        val runStartedSeq: Int,
        val result: String,
    )

    private class WalkRequest(
        val id: Int,
        val hasPlan: Boolean,
        val arrivedSeq: Int,
        var alive: Boolean = true,
        var busyHits: Int = 0,
        var sawLongAppJumpAfterBusy: Boolean = false,
        val answers: MutableList<WalkAnswer> = mutableListOf(),
        var waitingRefreshCount: Int = 0,
    ) {
        override fun toString(): String = "WalkRequest(id=$id, hasPlan=$hasPlan, arrivedSeq=$arrivedSeq, alive=$alive)"
    }

    private data class ActiveRun(
        val runId: Int,
        val hasPlan: Boolean,
        val startedSeq: Int,
        val planAtStart: PlanFile?,
        var standaloneStage: StandaloneStage = StandaloneStage.NONE,
        var standaloneSnapshot: Set<String>? = null,
    )

    private data class WalkStats(
        val runs: Int,
        val wordsAdded: Int,
        val anyGaveUp: Boolean,
        val multiBusySuccesses: Int,
        val orphanCleanups: Int,
        val deadAppWithLiveIme: Int,
        val longAppJumpImeSuccesses: Int,
    )

    private fun runRandomWalk(seed: Long, allowGiveUpJumps: Boolean): WalkStats {
        val rng = Random(seed)
        val queue = KeytaoRimeDeploymentQueue<WalkRequest>()

        var nowMs = rng.nextLong(0L, 100_000L)
        var eventSeq = 0
        var nextReqId = 0
        var nextRunId = 0
        var nextDeployId = 0
        var nextWordId = 0

        val savedWords = linkedSetOf<String>()
        var compiledWords = emptySet<String>()
        val allRequests = mutableListOf<WalkRequest>()
        val openRequests = linkedSetOf<WalkRequest>()

        var lockHolder = LockHolder.NONE
        var appPhase = AppPhase.IDLE
        var appDeployId: Int? = null
        var appRequest: WalkRequest? = null
        var planFile: PlanFile? = null
        var activeRun: ActiveRun? = null

        var anyGaveUp = false
        var multiBusySuccesses = 0
        var orphanCleanups = 0
        var deadAppWithLiveIme = 0
        var longAppJumpImeSuccesses = 0

        fun onRunStarted() {
            val runHasPlan = queue.hasPlan
            val active = queue.requests
            val waiting = queue.waiting
            assertTrue("seed=$seed: started run has empty requests", active.isNotEmpty())
            val activeSet = active.toSet()
            val waitingSet = waiting.toSet()
            assertTrue("seed=$seed: active and waiting overlap", activeSet.intersect(waitingSet).isEmpty())
            assertEquals("seed=$seed: open request mismatch at run start", openRequests, activeSet + waitingSet)
            for (req in active) req.waitingRefreshCount++
            for (req in waiting) req.waitingRefreshCount++

            activeRun = ActiveRun(
                runId = ++nextRunId,
                hasPlan = runHasPlan,
                startedSeq = ++eventSeq,
                planAtStart = if (runHasPlan) planFile else null,
                standaloneStage = if (runHasPlan) StandaloneStage.NONE else StandaloneStage.STARTED,
            )
        }

        fun enqueueRequest(hasPlan: Boolean): WalkRequest {
            val req = WalkRequest(id = ++nextReqId, hasPlan = hasPlan, arrivedSeq = ++eventSeq)
            allRequests.add(req)
            openRequests.add(req)
            if (queue.enqueue(req, hasPlan)) {
                onRunStarted()
            } else {
                req.waitingRefreshCount++
            }
            return req
        }

        fun addPopupWord() {
            savedWords.add("w${++nextWordId}")
            enqueueRequest(hasPlan = false)
        }

        fun startAppStaging() {
            if (appPhase != AppPhase.IDLE || lockHolder != LockHolder.NONE) return
            appDeployId = ++nextDeployId
            lockHolder = LockHolder.APP
            appPhase = AppPhase.STAGING_NO_PLAN
        }

        fun writeAppPlan() {
            if (appPhase != AppPhase.STAGING_NO_PLAN) return
            val id = checkNotNull(appDeployId)
            planFile = PlanFile(id, savedWords.toSet())
            appPhase = AppPhase.STAGED_NOT_SENT
        }

        fun sendAppRequest() {
            if (appPhase != AppPhase.STAGED_NOT_SENT) return
            appRequest = enqueueRequest(hasPlan = true)
            appPhase = AppPhase.ENQUEUED
        }

        fun killApp() {
            if (appPhase == AppPhase.IDLE) return
            if (lockHolder == LockHolder.APP) lockHolder = LockHolder.NONE
            appRequest?.alive = false
            if (appPhase == AppPhase.ENQUEUED && queue.waiting.any { !it.hasPlan } ||
                (activeRun?.hasPlan == false && appPhase == AppPhase.ENQUEUED)
            ) {
                deadAppWithLiveIme++
            }
            // Plan file stays on disk as an orphan if already written.
            appPhase = AppPhase.IDLE
            appDeployId = null
            appRequest = null
        }

        fun stepActiveRun(draining: Boolean) {
            val run = activeRun ?: return
            if (run.hasPlan) {
                // Plan run executes: may include a large clock jump (>600s) to verify waiting IME is not expired.
                val jumpMs = if (!draining && rng.nextInt(5) == 0) {
                    rng.nextLong(610_000L, 700_000L)
                } else {
                    rng.nextLong(50L, 5_000L)
                }
                nowMs += jumpMs
                if (jumpMs >= 600_000L) {
                    queue.waiting.filter { !it.hasPlan && it.busyHits > 0 }.forEach {
                        it.sawLongAppJumpAfterBusy = true
                    }
                }

                val runPlan = run.planAtStart
                val resultText = if (runPlan != null) {
                    compiledWords = runPlan.snapshot
                    if (planFile?.deployId == runPlan.deployId) {
                        planFile = null
                    }
                    if (appDeployId == runPlan.deployId) {
                        if (lockHolder == LockHolder.APP) lockHolder = LockHolder.NONE
                        appPhase = AppPhase.IDLE
                        appDeployId = null
                        appRequest = null
                    }
                    "plan-ok"
                } else {
                    "invalid Android deployment file"
                }

                val busyText = !draining && runPlan == null && rng.nextInt(4) == 0
                val delivered = queue.complete(busy = busyText, nowMs = nowMs)
                for (req in delivered) {
                    openRequests.remove(req)
                    req.answers.add(WalkAnswer(run.runId, true, run.startedSeq, resultText))
                }
                activeRun = null
                if (queue.running) onRunStarted()
                return
            }

            // Standalone run: 3 phases to model lock acquisition, compile, and exit-grace window after lock drop.
            when (run.standaloneStage) {
                StandaloneStage.STARTED -> {
                    if (lockHolder == LockHolder.APP) {
                        run.standaloneStage = StandaloneStage.BUSY_WAIT
                    } else {
                        assertEquals(LockHolder.NONE, lockHolder)
                        lockHolder = LockHolder.STANDALONE
                        if (planFile != null) {
                            planFile = null
                            orphanCleanups++
                        }
                        run.standaloneSnapshot = savedWords.toSet()
                        run.standaloneStage = StandaloneStage.COMPILING
                    }
                }
                StandaloneStage.COMPILING -> {
                    compiledWords = checkNotNull(run.standaloneSnapshot)
                    assertEquals(LockHolder.STANDALONE, lockHolder)
                    lockHolder = LockHolder.NONE
                    run.standaloneStage = StandaloneStage.EXIT_GRACE
                }
                StandaloneStage.EXIT_GRACE -> {
                    nowMs += rng.nextLong(100L, 1_500L)
                    val delivered = queue.complete(busy = false, nowMs = nowMs)
                    for (req in delivered) {
                        openRequests.remove(req)
                        req.answers.add(WalkAnswer(run.runId, false, run.startedSeq, "standalone-ok"))
                        if (req.busyHits >= 2) multiBusySuccesses++
                        if (req.sawLongAppJumpAfterBusy) longAppJumpImeSuccesses++
                    }
                    activeRun = null
                    if (queue.running) onRunStarted()
                }
                StandaloneStage.BUSY_WAIT -> {
                    nowMs += if (allowGiveUpJumps && !draining && rng.nextInt(4) == 0) {
                        rng.nextLong(250_000L, 700_000L)
                    } else if (planFile == null) {
                        60_000L
                    } else {
                        rng.nextLong(1_000L, 2_000L)
                    }
                    queue.requests.forEach { it.busyHits++ }
                    val delivered = queue.complete(busy = true, nowMs = nowMs)
                    if (delivered.isNotEmpty()) {
                        anyGaveUp = true
                        for (req in delivered) {
                            openRequests.remove(req)
                            req.answers.add(
                                WalkAnswer(
                                    run.runId,
                                    false,
                                    run.startedSeq,
                                    KeytaoRimeDeployService.busyDeployError,
                                ),
                            )
                        }
                    }
                    activeRun = null
                    if (queue.running) onRunStarted()
                }
                StandaloneStage.NONE -> error("standalone run in NONE stage")
            }
        }

        val steps = rng.nextInt(45, 85)
        repeat(steps) {
            when (rng.nextInt(100)) {
                in 0..24 -> addPopupWord()
                in 25..39 -> startAppStaging()
                in 40..54 -> writeAppPlan()
                in 55..67 -> sendAppRequest()
                in 68..74 -> killApp()
                else -> stepActiveRun(draining = false)
            }
        }

        // Drain phase: finish any pending App staging (or kill it) and drain the queue cleanly.
        var drainGuard = 0
        while (appPhase != AppPhase.IDLE || queue.running) {
            drainGuard++
            assertTrue("seed=$seed: drain did not terminate", drainGuard < 5_000)
            when (appPhase) {
                AppPhase.STAGING_NO_PLAN -> if (rng.nextBoolean()) writeAppPlan() else killApp()
                AppPhase.STAGED_NOT_SENT -> if (rng.nextInt(4) != 0) sendAppRequest() else killApp()
                AppPhase.ENQUEUED, AppPhase.IDLE -> stepActiveRun(draining = true)
            }
        }

        assertFalse("seed=$seed: queue still running after drain", queue.running)
        assertTrue("seed=$seed: open requests left after drain", openRequests.isEmpty())
        assertEquals("seed=$seed: lock leaked after drain", LockHolder.NONE, lockHolder)

        // Core outcome invariants.
        for (req in allRequests) {
            if (req.alive) {
                assertEquals("seed=$seed req=${req.id}: live receiver must get 1 answer", 1, req.answers.size)
            } else {
                assertEquals("seed=$seed req=${req.id}: receiver must get 1 answer", 1, req.answers.size)
            }
            val ans = req.answers.single()
            assertEquals(
                "seed=$seed req=${req.id}: answer came from wrong run kind (req.hasPlan=${req.hasPlan}, runHasPlan=${ans.runHasPlan})",
                req.hasPlan,
                ans.runHasPlan,
            )
            assertTrue(
                "seed=$seed req=${req.id}: answer came from run started before request (${ans.runStartedSeq} <= ${req.arrivedSeq})",
                ans.runStartedSeq > req.arrivedSeq,
            )
            assertTrue(
                "seed=$seed req=${req.id}: open request never received resultWaiting",
                req.waitingRefreshCount >= 1,
            )
        }
        if (!anyGaveUp) {
            val missing = savedWords - compiledWords
            assertTrue(
                "seed=$seed: compiled words missing added popup words: $missing (saved=$savedWords, compiled=$compiledWords)",
                missing.isEmpty(),
            )
        }

        return WalkStats(
            runs = nextRunId,
            wordsAdded = savedWords.size,
            anyGaveUp = anyGaveUp,
            multiBusySuccesses = multiBusySuccesses,
            orphanCleanups = orphanCleanups,
            deadAppWithLiveIme = deadAppWithLiveIme,
            longAppJumpImeSuccesses = longAppJumpImeSuccesses,
        )
    }

    private class Harness {
        data class Entry(
            val label: String,
            val deliver: (String) -> Unit,
        )

        val queue = KeytaoRimeDeploymentQueue<Entry>()
        val runStartNotifications = mutableListOf<Pair<Set<String>, Set<String>>>()
        var runs = 0

        fun request(
            results: MutableList<String>,
            label: String = "",
            hasPlan: Boolean = false,
        ): Boolean {
            val starts = queue.enqueue(Entry(label) { results.add(it) }, hasPlan)
            if (starts) recordRunStart()
            return starts
        }

        fun activeLabels(): List<String> = queue.requests.map { it.label }
        fun waitingLabels(): List<String> = queue.waiting.map { it.label }

        fun complete(result: String, busy: Boolean = false, nowMs: Long = 0L) {
            val completed = queue.complete(busy = busy, nowMs = nowMs)
            completed.forEach { it.deliver(result) }
            if (queue.running) recordRunStart()
        }

        fun completeBusy(result: String, nowMs: Long = 0L) {
            complete(result, busy = true, nowMs = nowMs)
        }

        private fun recordRunStart() {
            runs++
            runStartNotifications.add(activeLabels().toSet() to waitingLabels().toSet())
        }
    }
}
