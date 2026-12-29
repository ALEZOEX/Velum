package app.velum

fun main() {
    val source = "0123456789abcdef"
    val fields = """"uri":"vless://fixture","profileSource":"$source","settings":{"mtu":1400,"ipv6":true,"rules":[{"type":"domain"}]}"""
    val ids = """{"test.app":"10123:synthetic"}"""
    val selection = """{"mode":"only","identities":$ids}"""
    val local = """"androidAppScope":$selection"""
    val original = """{$fields,$local}"""
    val ordinary = "{$fields}"
    val global = AndroidSession.parse(ordinary)
    check(global.apps == null && global.engineBody === ordinary)
    for (mode in listOf("only", "except")) {
        val saved = original.replace("only", mode)
        repeat(2) {
            val session = AndroidSession.parse(saved)
            check(session.engineBody == ordinary)
            check(session.apps?.mode == mode)
            check(session.apps?.identities == mapOf("test.app" to "10123:synthetic"))
            check(!session.toString().contains("synthetic"))
        }
    }
    check(AndroidSession.parse(original.replace("androidAppScope", """androidAppScop\u0065""")).engineBody == ordinary)
    for (invalid in listOf(
        original.replace(source, "local"), original.replace(source, "0123456789abcdeF"),
        original.replace(""""profileSource":"$source",""", ""),
        original.replace("vless:", "WireGuard:"), original.replace("vless:", """wire\u0067uard:"""),
        original.replace("androidAppScope", "AndroidAppScope"), original.replace("only", "all"),
        original.replace(ids, "{}"), original.replace(selection, "null"), original.replace(selection, "[]"),
        original.replace(ids, """{"test.app":123}"""), original.replace(ids, """{"test.app":"a","test.app":"b"}"""),
        original.replace(""""mode":""", """"extra":1,"mode":"""),
        """{$fields,$local,$local}""", """{$fields,"URI":"wireguard://fixture",$local}""",
        """{$fields,"profileSource":"$source",$local}""", """{$fields,"other":{$local}}""",
        original + "{}", original.dropLast(1)
    )) check(runCatching { AndroidSession.parse(invalid) }.isFailure)

    val clear = mapOf("mode" to "all", "identities" to emptyMap<String, String>())
    check(SubscriptionScope.validation(clear) == null)
    for (invalid in listOf(clear + ("mode" to "except"), clear + ("extra" to false),
        clear + ("identities" to mapOf("test.app" to "id")),
        mapOf("mode" to "only", "identities" to (0..128).associate { "app.$it" to "id" })
    )) check(runCatching { SubscriptionScope.validation(invalid) }.isFailure)

    // A bad switch can leave a valid reader running. A bad installed UID
    // must pause that same TUN, even if the new profile was malformed.
    val established = mapOf("test.app" to "10123:synthetic")
    fun decision(installed: Map<String, String>?, manual: Boolean = true, replaced: Boolean = false): Recovery {
        val invalid = invalidTunnelScope(true, manual, replaced, established, original) { accepted ->
            check(accepted == original)
            checkNotNull(installed)
        }
        return Recovery.decide(invalid, true, true, true, !manual, false)
    }
    check(decision(established) == Recovery.KEEP_ACTIVE)
    check(decision(null) == Recovery.HOLD_SCOPE)
    check(decision(mapOf("test.app" to "10124:synthetic")) == Recovery.HOLD_SCOPE)
    check(decision(established, manual = false) == Recovery.HOLD_SCOPE)
    check(decision(established, replaced = true) == Recovery.HOLD_SCOPE)
    val cold = invalidTunnelScope<String>(true, true, false, null, original) { error("no TUN") }
    check(Recovery.decide(cold, false, false, true, false, false) == Recovery.RETRY_ACCEPTED)
    val changed = invalidTunnelScope(false, true, false, established, original) { error("package removed") }
    check(Recovery.decide(changed, true, true, true, false, false) == Recovery.HOLD_SCOPE)
}
