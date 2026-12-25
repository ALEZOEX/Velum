package app.velum

// Run with scripts/test-android-qr-camera.sh. Drain the UI queue explicitly
// to force cancellation between frame acquisition, decoding and delivery.
fun main() {
    val main = ArrayDeque<Runnable>()
    val results = mutableListOf<String>()
    var releases = 0
    fun camera() = QrCameraScan({ releases++ }, main::addLast) { results.add(it) }

    val scan = camera()
    check(scan.open() == null)
    scan.resume()
    val first = checkNotNull(scan.open())
    check(scan.open() == null)
    var decoded = false
    first.onFrame {
        scan.pause() // Foreground lost inside acquireLatestImage.
        decoded = first.shouldDecode(1000)
        "stale"
    }
    check(!decoded && main.isEmpty() && releases == 1)
    check(scan.open() == null)

    scan.resume()
    val second = checkNotNull(scan.open())
    var reads = 0
    first.onFrame { reads++; "old preview" }
    check(reads == 0)
    second.onFrame {
        scan.detach() // Surface lost while decoding.
        "stale"
    }
    check(main.isEmpty() && releases == 2)

    // The surface can return before the next onResume.
    val third = checkNotNull(scan.open())
    third.onFrame { "queued before pause" }
    check(main.size == 1)
    scan.pause()
    scan.resume()
    val current = checkNotNull(scan.open())
    main.removeFirst().run()
    check(results.isEmpty() && current.active && releases == 3)

    // Failed frames can retry. A successful decode reserves the only result
    // even if the UI takes longer than the 300 ms throttle interval.
    fun frame(now: Long, value: () -> String) = current.onFrame {
        if (!current.shouldDecode(now)) null else { reads++; value() }
    }
    frame(1000) { error("synthetic decoder error") }
    frame(1299) { "too soon" }
    check(reads == 1 && main.isEmpty())
    frame(1300) { "accepted" }
    frame(1600) { "duplicate" }
    check(reads == 2 && main.size == 1)
    main.removeFirst().run()
    check(results == listOf("accepted") && releases == 4)
    check(!current.active && scan.open() == null)

    // Cancel/finish can precede both onPause and onDestroy.
    val cancelled = camera()
    cancelled.resume()
    val late = checkNotNull(cancelled.open())
    late.onFrame { "queued before finish" }
    cancelled.dispose()
    check(!late.active && releases == 5)
    main.removeFirst().run()
    cancelled.pause()
    cancelled.dispose()
    cancelled.resume()
    check(cancelled.open() == null && releases == 5)
    check(results == listOf("accepted") && main.isEmpty())
}
