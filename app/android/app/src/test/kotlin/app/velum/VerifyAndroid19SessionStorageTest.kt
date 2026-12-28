package app.velum

import java.io.IOException

// Compile alongside Recovery.kt in the same way as SessionStorageTest.kt.
fun main() {
    val accepted = SessionRequest("old request", "old")
    val rejected = SessionRequest("new request", "new")
    val disk = object : SessionStorage {
        var unavailable = false
        private var value: String? = accepted.body

        override fun read(): String? {
            if (unavailable) throw IOException()
            return value
        }

        override fun save(body: String) {
            // The first save fails after replacement. The rollback fails
            // before replacement. Reads recover only after the operation.
            if (body == rejected.body) value = body
            unavailable = true
            throw IOException()
        }

        override fun clear() { value = null }
    }

    val result = runCatching { rejected.persist(disk) { true } }
    check(result.exceptionOrNull() is IOException)
    disk.unavailable = false
    val restored = readRestoreRequest(disk::read, { true }, {})
    check(restored == null || restored == accepted.body) {
        "A failed replacement became the next automatic restore request"
    }
}
