package app.velum

import app.velum.SessionTraffic.Counters
import app.velum.SessionTraffic.Rates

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
    check(first.reading(10) == null)
    counters = Counters(9100, 1300)
    first.update(2010)
    val sample = checkNotNull(first.reading(2010))
    check(sample.bytes == 400L && sample.rates == Rates(download = 150, upload = 50))
    check(first.reading(2009) == null)
    check(first.reading(8010) == sample && first.reading(8011) == null)

    // Same tunnel, new profile. Its baseline excludes the preceding profile.
    val second = start()
    counters = Counters(9300, 1300)
    second.update(9000)
    val initial = checkNotNull(second.reading(9000))
    check(initial.bytes == 200L && initial.rates == null)
    // A decrease *above* the baseline still invalidates the session total.
    counters = Counters(9200, 1500)
    second.update(12000)
    check(second.reading(12000) == null)
    counters = Counters(9500, 2000)
    second.update(15000)
    check(second.reading(15000) == null)
    counters = null
    first.update(16000)
    check(first.reading(16000) == null && uidReads == 0)

    var app = Counters(200, 300)
    val fallback = checkNotNull(SessionTraffic.start({ throw SecurityException() }, { app }))
    check(fallback.source == "uid")
    app = Counters(300, 1400)
    fallback.update(10)
    check(fallback.reading(10)?.bytes == 1200L)
    app = Counters(600, 1460)
    fallback.update(1510)
    check(fallback.reading(1510)?.rates == Rates(download = 40, upload = 200))
    fallback.update(4510)
    check(fallback.reading(4510)?.rates == Rates(0, 0))

    // Keep the session total, but resume rates only after two fresh samples.
    app = Counters(800, 1500)
    fallback.update(10511)
    val resumed = checkNotNull(fallback.reading(10511))
    check(resumed.bytes == 1800L && resumed.rates == null)
    app = Counters(900, 1500)
    fallback.update(10511)
    check(checkNotNull(fallback.reading(10511)).rates == null)
    app = Counters(900, 4500)
    fallback.update(13511)
    check(fallback.reading(13511)?.rates == Rates(download = 1000, upload = 0))
    app = Counters(900, -1)
    fallback.update(16511)
    check(fallback.reading(16511) == null)
    check(SessionTraffic.start({ null }, { throw SecurityException() }) == null)
    check(SessionTraffic.start({ Counters(-1, 200) }, { Counters(200, -1) }) == null)

    counters = Counters(0, 0)
    val overflow = start()
    overflow.update(0)
    counters = Counters(Long.MAX_VALUE, 0)
    overflow.update(5)
    val huge = checkNotNull(overflow.reading(5))
    check(huge.bytes == Long.MAX_VALUE && huge.rates == null)
    counters = Counters(Long.MAX_VALUE, 1)
    overflow.update(10)
    check(overflow.reading(10) == null)
}
