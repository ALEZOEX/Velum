package app.velum

import app.velum.SessionTraffic.Counters

// Host JVM test, no Android runtime or network required.
// kotlinc SessionTraffic.kt SessionTrafficTest.kt -include-runtime -d traffic.jar
// java -jar traffic.jar
fun main() {
    var counters: Counters? = Counters(9000, 1000)
    var uidReads = 0
    fun start() = checkNotNull(SessionTraffic.start({ counters }, {
        uidReads++
        Counters(8, 8)
    }))

    val first = start()
    check(first.source == "tun")
    first.update(10)
    check(first.bytes(10) == null)
    counters = Counters(9100, 1300)
    first.update(20)
    check(first.bytes(20) == 400L)
    check(first.bytes(6021) == null)

    // Same tunnel, new profile. Its baseline excludes the preceding profile.
    val second = start()
    counters = Counters(9300, 1300)
    second.update(30)
    check(second.bytes(30) == 200L)
    // A decrease *above* the baseline still invalidates the session total.
    counters = Counters(9200, 1500)
    second.update(40)
    check(second.bytes(40) == null)
    counters = Counters(9500, 2000)
    second.update(50)
    check(second.bytes(50) == null)
    counters = null
    first.update(60)
    check(first.bytes(60) == null && uidReads == 0)

    var app = Counters(200, 300)
    val fallback = checkNotNull(SessionTraffic.start({ throw SecurityException() }, { app }))
    check(fallback.source == "uid")
    app = Counters(300, 1400)
    fallback.update(10)
    check(fallback.bytes(10) == 1200L)
    app = Counters(400, -1)
    fallback.update(20)
    check(fallback.bytes(20) == null)
    check(SessionTraffic.start({ null }, { throw SecurityException() }) == null)
    check(SessionTraffic.start({ Counters(-1, 200) }, { Counters(200, -1) }) == null)

    counters = Counters(0, 0)
    val overflow = start()
    counters = Counters(Long.MAX_VALUE, 1)
    overflow.update(10)
    check(overflow.bytes(10) == null)
}
