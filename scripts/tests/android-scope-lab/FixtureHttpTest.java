package app.velum.scopelab;

/** Host-side parser checks. No sockets or Android runtime. */
public final class FixtureHttpTest {
    public static void main(String[] args) {
        String ok = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 4\r\n\r\ntest";
        if (!FixtureHttp.valid(ok, "test") || !FixtureHttp.valid(ok.replace("1.1", "1.0"), "test")) {
            throw new AssertionError("fixture reply rejected");
        }
        for (String invalid : new String[] {
                "", ok.replace("200", "302"), ok.replace("test", "nope"), ok + "!",
                ok.replace("Length: 4", "Length: 3"), ok.replace("Content-Length", "X-Length"),
                ok.replace("Content-Type", "Content-Length: 4\r\nContent-Type"),
                ok.replace("Content-Type", "Transfer-Encoding: chunked\r\nContent-Type")}) {
            if (FixtureHttp.valid(invalid, "test")) throw new AssertionError("invalid reply accepted");
        }
    }
}
