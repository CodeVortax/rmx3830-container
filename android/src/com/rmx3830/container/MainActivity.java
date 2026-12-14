package com.rmx3830.container;

import android.app.Activity;
import android.app.AlertDialog;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.view.View;
import android.widget.Button;
import android.widget.TextView;
import java.io.*;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

/** Small, deliberately boring root controller. All real policy remains in bin/. */
public final class MainActivity extends Activity {
    private static final String BASE = "/data/local/oneos";
    private static final String DEPLOY = BASE + "/bin";
    private TextView status, log;
    private final ExecutorService worker = Executors.newSingleThreadExecutor();
    private final Handler ui = new Handler(Looper.getMainLooper());
    private String su = "su";

    @Override public void onCreate(Bundle state) {
        super.onCreate(state);
        setContentView(R.layout.activity_main);
        status = findViewById(R.id.status); log = findViewById(R.id.log);
        bind(R.id.audit, "check_kernel.sh --json");
        bind(R.id.layout, "make_layout.sh");
        bind(R.id.stage, "setup_guest.sh");
        bind(R.id.status_button, "container_ctl.sh status");
        bind(R.id.return_button, "container_ctl.sh return");
        bind(R.id.unmount, "setup_guest.sh --unmount");
        findViewById(R.id.enter).setOnClickListener(v -> confirmEnter());
        worker.execute(() -> { deploy(); run("id"); });
    }

    private void bind(int id, String command) {
        findViewById(id).setOnClickListener(v -> worker.execute(() -> run(command)));
    }

    private void confirmEnter() {
        new AlertDialog.Builder(this).setTitle("Enter guest userspace?")
            .setMessage("This replaces the running userspace and is untested on hardware. Have a recovery path ready.")
            .setNegativeButton("Cancel", null)
            .setPositiveButton("Enter", (d, w) -> worker.execute(() -> run("container_ctl.sh enter"))).show();
    }

    private void deploy() {
        try {
            File dir = new File(getFilesDir(), "engine"); dir.mkdirs();
            String[] files = {"check_kernel.sh", "make_layout.sh", "setup_guest.sh", "container_ctl.sh", "guards.sh"};
            String[] optional = {"root_switch", "key_watcher"};
            for (String name : files) {
                File out = new File(dir, name);
                try (InputStream in = getAssets().open(name); OutputStream o = new FileOutputStream(out)) {
                    byte[] b = new byte[8192]; int n; while ((n = in.read(b)) >= 0) o.write(b, 0, n);
                }
                out.setExecutable(true);
            }
            for (String name : optional) {
                try (InputStream in = getAssets().open(name); OutputStream o = new FileOutputStream(new File(dir, name))) {
                    byte[] b = new byte[8192]; int n; while ((n = in.read(b)) >= 0) o.write(b, 0, n);
                } catch (FileNotFoundException ignored) {
                    // A local build may omit cross-compiled helpers; the app
                    // remains useful for audit and preparation in that case.
                }
                File out = new File(dir, name); if (out.exists()) out.setExecutable(true);
            }
            StringBuilder copy = new StringBuilder("mkdir -p ").append(DEPLOY).append("; ");
            for (String name : files) copy.append("cp ").append(q(new File(dir, name).getPath())).append(" ")
                .append(DEPLOY).append("/").append(name).append("; ");
            for (String name : optional) if (new File(dir, name).exists())
                copy.append("cp ").append(q(new File(dir, name).getPath())).append(" ")
                    .append(DEPLOY).append("/").append(name).append("; ");
            copy.append("chmod 755 ").append(DEPLOY).append("/*.sh ").append(DEPLOY).append("/root_switch ").append(DEPLOY).append("/key_watcher 2>/dev/null || true");
            root(copy.toString());
            append("Engine scripts deployed to " + DEPLOY);
        } catch (Exception e) { append("Deploy failed: " + e); }
    }

    private void run(String command) {
        String output = root("cd " + DEPLOY + " && sh " + command);
        ui.post(() -> { status.setText(output.contains("uid=0") ? "Root active\n" + output : output); append(output); });
    }

    private String root(String command) {
        try {
            Process p = new ProcessBuilder(su, "-c", command).redirectErrorStream(true).start();
            StringBuilder out = new StringBuilder(); BufferedReader r = new BufferedReader(new InputStreamReader(p.getInputStream()));
            String line; while ((line = r.readLine()) != null) out.append(line).append('\n');
            int code = p.waitFor(); return "exit=" + code + "\n" + out;
        } catch (Exception e) { return "root command failed: " + e; }
    }

    private String q(String s) { return "'" + s.replace("'", "'\\''") + "'"; }
    private void append(String text) { ui.post(() -> log.append(text + "\n")); }
    @Override protected void onDestroy() { worker.shutdownNow(); super.onDestroy(); }
}
