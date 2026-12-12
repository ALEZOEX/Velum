package app.velum.scopelab;

import android.app.Activity;
import android.content.Intent;
import android.os.Build;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.os.Process;
import android.util.Log;
import android.widget.TextView;

/** Visible in Android's launcher inventory. Only an explicit lab run sends traffic. */
public final class ProbeActivity extends Activity {
    private final Handler ui = new Handler(Looper.getMainLooper());
    private TextView view;
    private boolean done;

    @Override public void onCreate(Bundle saved) {
        super.onCreate(saved);
        view = new TextView(this);
        setContentView(view);
        Intent intent = getIntent();
        String run = intent.getStringExtra("run");
        String nonce = intent.getStringExtra("nonce");
        if (saved != null || !"app.velum.scopelab.PROBE".equals(intent.getAction())
                || run == null || !run.matches("[a-f0-9]{16}")
                || nonce == null || !nonce.matches("[A-Za-z0-9._-]{1,128}")
                || !("ranchu".equals(Build.HARDWARE) || "goldfish".equals(Build.HARDWARE))
                || !"x86_64".equals(Build.SUPPORTED_ABIS[0])) {
            view.setText("Velum Scope Lab requires an explicit x86_64 emulator test.");
            return;
        }
        String prefix = "run=" + run + " uid=" + Process.myUid();
        view.setText(prefix + " pending");
        ui.postDelayed(() -> publish(prefix + " v4=TIMEOUT v6=TIMEOUT"), 10000);
        new Thread(() -> {
            String ipv4 = FixtureHttp.check(false, nonce);
            String ipv6 = FixtureHttp.check(true, nonce);
            ui.post(() -> publish(prefix + " v4=" + ipv4 + " v6=" + ipv6));
        }, "velum-scope-probe").start();
    }

    private void publish(String result) {
        if (done || isFinishing() || isDestroyed()) return;
        done = true;
        ui.removeCallbacksAndMessages(null);
        view.setText(result);
        Log.i("VelumScopeProbe", result);
    }

    @Override public void onDestroy() {
        ui.removeCallbacksAndMessages(null);
        super.onDestroy();
    }
}
