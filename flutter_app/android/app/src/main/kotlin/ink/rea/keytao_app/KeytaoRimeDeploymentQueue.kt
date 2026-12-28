package ink.rea.keytao_app

// The service main handler owns this queue; plan runs and standalone runs never mix.
internal class KeytaoRimeDeploymentQueue<T>(
    private val busyGiveUpMs: Long = defaultBusyGiveUpMs,
) {
    private data class Entry<T>(
        val request: T,
        val firstBusyAtMs: Long? = null,
    )

    private var current = emptyList<Entry<T>>()
    private var currentHasPlan = false
    private val app = mutableListOf<Entry<T>>()
    private val ime = mutableListOf<Entry<T>>()

    val running: Boolean get() = current.isNotEmpty()
    val hasPlan: Boolean get() = currentHasPlan
    val requests: List<T> get() = current.map { it.request }
    val waiting: List<T> get() = app.map { it.request } + ime.map { it.request }

    fun enqueue(request: T, hasPlan: Boolean): Boolean {
        (if (hasPlan) app else ime).add(Entry(request))
        if (running) return false
        startNext()
        return true
    }

    fun complete(busy: Boolean = false, nowMs: Long = 0L): List<T> {
        val finished = current
        val deliver = mutableListOf<T>()
        if (busy && !currentHasPlan) {
            val requeued = mutableListOf<Entry<T>>()
            for (entry in finished) {
                val firstBusy = entry.firstBusyAtMs
                if (firstBusy != null && nowMs - firstBusy >= busyGiveUpMs) {
                    deliver.add(entry.request)
                } else {
                    requeued.add(if (firstBusy == null) entry.copy(firstBusyAtMs = nowMs) else entry)
                }
            }
            ime.addAll(0, requeued)
        } else {
            finished.mapTo(deliver) { it.request }
        }
        startNext()
        return deliver
    }

    private fun startNext() {
        val next = when {
            app.isNotEmpty() -> { currentHasPlan = true; app }
            ime.isNotEmpty() -> { currentHasPlan = false; ime }
            else -> { currentHasPlan = false; current = emptyList(); return }
        }
        current = next.toList()
        next.clear()
    }

    companion object {
        internal const val defaultBusyGiveUpMs = 600_000L
    }
}
