// SPDX-License-Identifier: Apache-2.0
package org.example.andarium.arm32exec;

import android.app.Activity;
import android.os.Bundle;
import android.os.Process;
import android.util.Log;

import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

import java.io.BufferedReader;
import java.io.File;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStreamReader;
import java.nio.charset.StandardCharsets;
import java.util.List;
import java.util.concurrent.CopyOnWriteArrayList;
import java.util.concurrent.TimeUnit;

/**
 * Runs the static AArch32 program that the package manager extracted to the native library directory
 * (libarm32exec.so) as a child of this 64-bit process, and reports its output and exit status: each output line and
 * then a "done" line go to the log under the tag Arm32Exec as JSON, and the whole result to files/result.json.
 * The program has 30 seconds; it is killed after.
 *
 * <p>Extra, optional: "run" (string), a token every log line carries, so that a reader can tell this run from
 * earlier ones.
 */
public final class ExecActivity extends Activity {
    static final String TAG = "Arm32Exec";
    static final long DEADLINE_MS = 30_000;

    private String mRun = "";

    @Override
    protected void onCreate(Bundle state) {
        super.onCreate(state);
        String run = getIntent().getStringExtra("run");
        mRun = run == null ? "" : run;
        Thread worker = new Thread(this::execute, "arm32exec");
        worker.setDaemon(true);
        worker.start();
    }

    private void execute() {
        File program = new File(getApplicationInfo().nativeLibraryDir, "libarm32exec.so");
        List<String> lines = new CopyOnWriteArrayList<>();
        JSONObject done = event("done");
        put(done, "is64Bit", Process.is64Bit());
        put(done, "program", program.getParentFile().getName() + "/" + program.getName());
        int exit = -1;
        String error = "";
        try {
            java.lang.Process child = new ProcessBuilder(program.getPath()).redirectErrorStream(true).start();
            child.getOutputStream().close();
            Thread reader = new Thread(() -> {
                try (BufferedReader output = new BufferedReader(
                        new InputStreamReader(child.getInputStream(), StandardCharsets.UTF_8))) {
                    for (String line; (line = output.readLine()) != null; ) {
                        lines.add(line);
                        JSONObject event = event("line");
                        put(event, "text", line);
                        Log.i(TAG, event.toString());
                    }
                } catch (IOException e) {
                    Log.w(TAG, "output: " + e);
                }
            }, "arm32exec-output");
            reader.start();
            if (child.waitFor(DEADLINE_MS, TimeUnit.MILLISECONDS)) {
                exit = child.exitValue();
            } else {
                child.destroyForcibly();
                error = "no exit within " + DEADLINE_MS + " ms";
            }
            reader.join(5_000);
        } catch (IOException | InterruptedException e) {
            error = e.toString();
        }
        put(done, "exit", exit);
        put(done, "lines", lines.size());
        put(done, "error", error);
        Log.i(TAG, done.toString());
        put(done, "output", new JSONArray(lines));
        write(done);
    }

    private JSONObject event(String kind) {
        JSONObject event = new JSONObject();
        put(event, "run", mRun);
        put(event, "event", kind);
        return event;
    }

    private static void put(JSONObject object, String key, Object value) {
        try {
            object.put(key, value);
        } catch (JSONException e) {
            throw new IllegalStateException(e);
        }
    }

    private void write(JSONObject result) {
        File target = new File(getFilesDir(), "result.json");
        File temporary = new File(getFilesDir(), "result.json.tmp");
        try (FileOutputStream stream = new FileOutputStream(temporary)) {
            stream.write(result.toString().getBytes(StandardCharsets.UTF_8));
            stream.getFD().sync();
        } catch (IOException e) {
            Log.e(TAG, "result.json: " + e);
            return;
        }
        if (!temporary.renameTo(target)) Log.e(TAG, "result.json could not be replaced");
    }
}
