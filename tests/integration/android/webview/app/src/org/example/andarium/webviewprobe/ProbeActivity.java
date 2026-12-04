// SPDX-License-Identifier: Apache-2.0
package org.example.andarium.webviewprobe;

import android.app.Activity;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.util.Log;
import android.view.WindowManager;
import android.webkit.WebView;
import android.widget.FrameLayout;

import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

import java.io.File;
import java.io.FileOutputStream;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.HashSet;
import java.util.List;
import java.util.Set;

/**
 * Runs the WebView cases of Cases.ALL one after another, each with WebViews of its own that fill the screen,
 * and writes each verdict to files/result.json as it comes (README.md). Every case has a deadline; a case that
 * passes it fails. A line per case also goes to the log under the tag AndariumWebViewProbe.
 *
 * <p>Extras, all optional:
 * <ul>
 * <li>"cases" (string): the names of the cases to run, separated by commas; all but the network ones by default;
 * <li>"network" (boolean): also run the cases that reach the Internet.
 * </ul>
 */
public final class ProbeActivity extends Activity {
    static final String TAG = "AndariumWebViewProbe";

    final Handler main = new Handler(Looper.getMainLooper());
    FrameLayout root;
    private final List<Cases.Spec> mQueue = new ArrayList<>();
    private final JSONArray mResults = new JSONArray();
    private int mNext;
    private Run mCurrent;
    private long mStarted;

    @Override
    protected void onCreate(Bundle state) {
        super.onCreate(state);
        getWindow().addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
        root = new FrameLayout(this);
        setContentView(root);
        String named = getIntent().getStringExtra("cases");
        boolean network = getIntent().getBooleanExtra("network", false);
        Set<String> wanted = new HashSet<>();
        if (named != null && !named.isEmpty()) wanted.addAll(Arrays.asList(named.split(",")));
        for (Cases.Spec spec : Cases.ALL) {
            if (wanted.isEmpty() ? !spec.network || network : wanted.contains(spec.name)) mQueue.add(spec);
        }
        mStarted = System.currentTimeMillis();
        write(false);
        main.post(this::runNext);
    }

    private void runNext() {
        if (mNext >= mQueue.size()) {
            write(true);
            Log.i(TAG, "done " + mResults.length());
            return;
        }
        Cases.Spec spec = mQueue.get(mNext++);
        mCurrent = new Run(this, spec);
        Log.i(TAG, "start " + spec.name);
        mCurrent.start();
    }

    /** A case reached its verdict: the next one starts once its WebViews are gone. */
    void finished(Run run) {
        if (run != mCurrent) return;
        JSONObject result = new JSONObject();
        try {
            result.put("name", run.spec.name);
            result.put("kind", run.spec.question ? "question" : "check");
            result.put("network", run.spec.network);
            result.put("status", run.status);
            result.put("detail", run.detail);
            result.put("ms", run.elapsed());
            if (run.answer != null) result.put("answer", run.answer);
        } catch (JSONException e) {
            throw new IllegalStateException(e);
        }
        mResults.put(result);
        Log.i(TAG, "case " + run.spec.name + " " + run.status + " " + run.detail);
        write(false);
        run.cleanUp();
        mCurrent = null;
        // WebViews leave the screen with the next frame; the next case starts after.
        main.postDelayed(this::runNext, 300);
    }

    private void write(boolean done) {
        JSONObject out = new JSONObject();
        try {
            out.put("done", done);
            out.put("started", mStarted);
            out.put("provider", Cases.providerVersion());
            out.put("cases", mResults);
            JSONArray queued = new JSONArray();
            for (Cases.Spec spec : mQueue) queued.put(spec.name);
            out.put("queued", queued);
        } catch (JSONException e) {
            throw new IllegalStateException(e);
        }
        File target = new File(getFilesDir(), "result.json");
        File temporary = new File(getFilesDir(), "result.json.tmp");
        try (FileOutputStream stream = new FileOutputStream(temporary)) {
            stream.write(out.toString().getBytes(StandardCharsets.UTF_8));
            stream.getFD().sync();
        } catch (IOException e) {
            Log.e(TAG, "result.json: " + e);
            return;
        }
        if (!temporary.renameTo(target)) Log.e(TAG, "result.json could not be replaced");
    }

    @Override
    protected void onDestroy() {
        if (mCurrent != null) mCurrent.cleanUp();
        super.onDestroy();
    }

    /** Puts a WebView on the screen, over whatever the case already shows. */
    void show(WebView view) {
        root.addView(view, new FrameLayout.LayoutParams(FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT));
    }
}
