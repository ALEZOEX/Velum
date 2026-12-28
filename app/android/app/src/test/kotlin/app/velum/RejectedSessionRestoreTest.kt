package app.velum

import java.io.IOException

// Run with scripts/test-android-recovery.sh.
fun main() {
    for (previous in listOf(null, "old request")) {
        failedReplacementNeverRestoresDraft(previous, cleanupFails = false)
        failedReplacementNeverRestoresDraft(previous, cleanupFails = true)
    }
}

private fun failedReplacementNeverRestoresDraft(previous: String?, cleanupFails: Boolean) {
    val rejected = SessionRequest("new request", "new")
    val disk = object : SessionStorage {
        var unavailable = false
        var writes = 0
        var draft: String? = null
        private var value = previous

        override fun read(): String? {
            // Like LastSession, remove a stale draft before opening the accepted file.
            discard()
            if (unavailable) throw IOException()
            return value
        }

        override fun stage(body: String): String? {
            writes++
            // The first write fails after storing the bytes, the next fails
            // before storing anything. Neither failure permits a rollback write.
            if (writes == 1) draft = body
            unavailable = true
            throw IOException()
        }

        override fun publish() = error("failed draft was published")
        override fun discard() {
            if (cleanupFails && unavailable && draft != null) throw IOException()
            draft = null
        }
        override fun clear() { value = null; discard() }
    }

    repeat(2) { attempt ->
        val result = runCatching { rejected.persist(disk) { true } }
        check(result.exceptionOrNull() is IOException)
        check(disk.unavailable && disk.writes == attempt + 1)
        val retainedDraft = cleanupFails && attempt == 0
        check(disk.draft == if (retainedDraft) rejected.body else null)

        val failures = mutableListOf<String>()
        fun restore() = readRestoreRequest(disk::read, { true }, { failures.add(it) })
        check(restore() == null && failures.size == 1)
        disk.unavailable = false
        failures.clear()
        check(restore() == previous) { "A failed replacement changed the automatic restore request" }
        check(disk.draft == null && failures.size == if (previous == null) 1 else 0)
    }
}
