package ink.rea.keytao_app

// The service main handler owns this queue; a completed batch never absorbs newer requests.
internal class KeytaoRimeDeploymentQueue<T> {
    private data class Entry<T>(
        val request: T,
        val retriedAfterBusy: Boolean = false,
    )

    internal data class BusyCompletion<T>(
        val deliver: List<T>,
        val waiting: List<T>,
    )

    private var current = emptyList<Entry<T>>()
    private val pending = mutableListOf<Entry<T>>()

    val running: Boolean get() = current.isNotEmpty()
    val requests: List<T> get() = current.map { it.request }

    fun enqueue(request: T): Boolean {
        val entry = Entry(request)
        if (running) {
            pending.add(entry)
            return false
        }
        current = listOf(entry)
        return true
    }

    fun complete(): List<T> {
        val completed = current.map { it.request }
        current = pending.toList()
        pending.clear()
        return completed
    }

    // Requeue requests from a busy standalone batch behind any already-pending batch
    // (typically the App's deployment) at most once per request.
    fun completeBusy(): BusyCompletion<T> {
        val previous = current
        val deliver = mutableListOf<T>()
        val requeued = mutableListOf<Entry<T>>()
        for (entry in previous) {
            if (entry.retriedAfterBusy) {
                deliver.add(entry.request)
            } else {
                requeued.add(entry.copy(retriedAfterBusy = true))
            }
        }
        current = pending.toList()
        pending.clear()
        val waiting = mutableListOf<T>()
        if (current.isNotEmpty()) {
            pending.addAll(requeued)
            waiting.addAll(requeued.map { it.request })
        } else if (requeued.isNotEmpty()) {
            current = requeued
        }
        return BusyCompletion(deliver = deliver, waiting = waiting)
    }
}
