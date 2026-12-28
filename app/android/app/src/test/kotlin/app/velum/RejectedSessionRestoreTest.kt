package app.velum

import java.io.IOException

// Compile alongside Recovery.kt in the same way as SessionStorageTest.kt.
fun main() {
    val accepted = SessionRequest("old request", "old")
    val rejected = SessionRequest("new request", "new")
    val disk = object : SessionStorage {
        var unavailable = false
        private var value: String? = accepted.body
        var draft: String? = null

        override fun read(): String? {
            if (unavailable) throw IOException()
            return value
        }

        override fun stage(body: String): String? {
            // The candidate write fails late. Any attempted rollback write
            // would fail early. Reads recover only after the operation.
            if (body == rejected.body) draft = body
            unavailable = true
            throw IOException()
        }

        override fun publish() = error("failed draft was published")
        override fun discard() { draft = null }
        override fun clear() { value = null; discard() }
    }

    val result = runCatching { rejected.persist(disk) { true } }
    check(result.exceptionOrNull() is IOException)
    check(disk.unavailable && disk.draft == null)
    disk.unavailable = false
    val restored = readRestoreRequest(disk::read, { true }, {})
    check(restored == accepted.body) {
        "A failed replacement became the next automatic restore request"
    }
}
