package app.velum.scopelab;

import android.os.Build;
import android.os.Process;

/** Same two fixed test sockets as ProbeActivity, under the lab's second UID. */
public final class ShellProbe {
    public static void main(String[] args) {
        if (Process.myUid() != 2000 || args.length != 0
                || !("ranchu".equals(Build.HARDWARE) || "goldfish".equals(Build.HARDWARE))
                || !"x86_64".equals(Build.SUPPORTED_ABIS[0])) {
            throw new IllegalStateException("Expected unprivileged x86_64 emulator shell");
        }
        // A connected socket is a failure even if its HTTP response is bad.
        System.out.println("uid=2000 v4=" + FixtureHttp.check(false, "direct-test")
                + " v6=" + FixtureHttp.check(true, "direct-test"));
    }
}
