// SPDX-License-Identifier: Apache-2.0
package org.example.andarium.arm32probe;

import android.app.Activity;
import android.content.pm.PackageInfo;
import android.os.Build;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.os.Process;
import android.os.SystemClock;
import android.system.Os;
import android.util.Log;
import android.view.WindowManager;
import android.webkit.WebView;
import android.webkit.WebViewClient;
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
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Set;

/**
 * Runs the cases of a 32-bit application one after another: abi, jni, gles, vulkan and webview. Each verdict goes
 * to the log under the tag Arm32Probe as a JSON line and to files/result.json; the log carries a "start" line with
 * the process id first and a "done" line last. Every case has a deadline; a case that passes it fails.
 *
 * <p>Extras, both optional: "cases" (string), the cases to run, separated by commas, all by default; "run"
 * (string), a token every log line carries, so that a reader can tell this run from earlier ones.
 */
public final class ProbeActivity extends Activity {
    static final String TAG = "Arm32Probe";
    static final List<String> ALL = Arrays.asList("abi", "jni", "gles", "vulkan", "webview");
    static final long NATIVE_DEADLINE_MS = 20_000;
    static final long WEBVIEW_DEADLINE_MS = 30_000;
    static final String PAGE = "<!doctype html><html><head><title>arm32</title></head><body><p id=out>waiting</p>"
            + "<script>var squares = [1, 2, 3, 4].map(function (x) { return x * x; });"
            + "window.probeValue = 'arm32:' + squares.reduce(function (a, b) { return a + b; }, 0);"
            + "document.getElementById('out').textContent = window.probeValue;</script></body></html>";
    static final String EXPECTED = "\"arm32:30\"";

    private final Handler mMain = new Handler(Looper.getMainLooper());
    private final List<String> mQueue = new ArrayList<>();
    private final JSONArray mResults = new JSONArray();
    private FrameLayout mRoot;
    private WebView mWebView;
    private String mRun = "";
    private int mNext;
    /** The case that waits for its verdict; the token of its deadline. */
    private String mCurrent;
    private long mCaseStart;

    @Override
    protected void onCreate(Bundle state) {
        super.onCreate(state);
        getWindow().addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
        mRoot = new FrameLayout(this);
        setContentView(mRoot);
        String run = getIntent().getStringExtra("run");
        mRun = run == null ? "" : run;
        String named = getIntent().getStringExtra("cases");
        Set<String> wanted = new LinkedHashSet<>();
        if (named != null && !named.isEmpty()) wanted.addAll(Arrays.asList(named.split(",")));
        else wanted.addAll(ALL);
        mQueue.addAll(wanted);
        JSONObject start = event("start");
        put(start, "pid", Process.myPid());
        put(start, "queued", new JSONArray(mQueue));
        log(start);
        write(false);
        mMain.post(this::runNext);
    }

    private void runNext() {
        if (mNext >= mQueue.size()) {
            write(true);
            JSONObject done = event("done");
            put(done, "cases", mResults.length());
            log(done);
            return;
        }
        String name = mQueue.get(mNext++);
        mCurrent = name;
        mCaseStart = SystemClock.uptimeMillis();
        if (name.equals("webview")) {
            try {
                webview(name);
            } catch (RuntimeException e) {
                verdict(name, "fail", "threw " + e);
            }
            return;
        }
        mMain.postAtTime(() -> verdict(name, "fail", "no answer within " + NATIVE_DEADLINE_MS + " ms"), name,
                mCaseStart + NATIVE_DEADLINE_MS);
        Thread worker = new Thread(() -> {
            String[] answer;
            try {
                answer = check(name);
            } catch (Throwable e) {
                answer = new String[] {"fail", "threw " + e};
            }
            String[] result = answer;
            mMain.post(() -> verdict(name, result[0], result[1]));
        }, "arm32probe-" + name);
        worker.setDaemon(true);
        worker.start();
    }

    /** A case that runs on a worker thread: its status and detail. */
    private String[] check(String name) {
        switch (name) {
            case "abi": {
                String libraries = getApplicationInfo().nativeLibraryDir;
                String detail = "is64Bit=" + Process.is64Bit() + " abis32="
                        + String.join(",", Build.SUPPORTED_32_BIT_ABIS) + " os.arch=" + System.getProperty("os.arch")
                        + " uname=" + Os.uname().machine + " libdir="
                        + libraries.substring(libraries.lastIndexOf('/') + 1);
                boolean ok = !Process.is64Bit() && Build.SUPPORTED_32_BIT_ABIS.length > 0
                        && libraries.endsWith("/arm");
                return new String[] {ok ? "pass" : "fail", detail};
            }
            case "jni": {
                Native.load();
                long a = 0x0123456789abcdefL;
                int b = 12345;
                int size = Native.pointerSize();
                long mixed = Native.mix(a, b);
                long want = Native.mixInJava(a, b);
                double scaled = Native.scale(1.5, 2.25f, 7);
                boolean ok = size == 4 && mixed == want && scaled == 10.375;
                return new String[] {ok ? "pass" : "fail", "sizeof(void*)=" + size + " mix=" + Long.toHexString(mixed)
                        + (mixed == want ? "" : " (Java: " + Long.toHexString(want) + ")") + " scale=" + scaled};
            }
            case "gles":
                Native.load();
                return split(Native.gles());
            case "vulkan":
                Native.load();
                return split(Native.vulkan());
            default:
                return new String[] {"fail", "no such case"};
        }
    }

    private static String[] split(String answer) {
        int space = answer.indexOf(' ');
        return space < 0 ? new String[] {"fail", answer} : new String[] {answer.substring(0, space),
                answer.substring(space + 1)};
    }

    /** A WebView loads a page whose script sets window.probeValue; the case passes when evaluateJavascript reads it. */
    private void webview(String name) {
        mMain.postAtTime(() -> verdict(name, "fail", "no value within " + WEBVIEW_DEADLINE_MS + " ms"), name,
                mCaseStart + WEBVIEW_DEADLINE_MS);
        WebView view = new WebView(this);
        mWebView = view;
        view.getSettings().setJavaScriptEnabled(true);
        view.setWebViewClient(new WebViewClient() {
            @Override
            public void onPageFinished(WebView page, String url) {
                read(name, page);
            }
        });
        mRoot.addView(view, new FrameLayout.LayoutParams(FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT));
        view.loadDataWithBaseURL("https://arm32.probe.example/", PAGE, "text/html", "utf-8", null);
    }

    private void read(String name, WebView view) {
        if (!name.equals(mCurrent) || view != mWebView) return;
        view.evaluateJavascript("window.probeValue", value -> {
            if (EXPECTED.equals(value)) {
                PackageInfo provider = WebView.getCurrentWebViewPackage();
                verdict(name, "pass", "value=" + value + " provider="
                        + (provider == null ? "?" : provider.packageName + " " + provider.versionName));
            } else {
                // The page may not have run its script yet; ask again until the deadline.
                mMain.postDelayed(() -> read(name, view), 500);
            }
        });
    }

    private void verdict(String name, String status, String detail) {
        if (!name.equals(mCurrent)) return;
        mCurrent = null;
        mMain.removeCallbacksAndMessages(name);
        if (mWebView != null) {
            mRoot.removeView(mWebView);
            mWebView.destroy();
            mWebView = null;
        }
        JSONObject result = event("case");
        put(result, "name", name);
        put(result, "status", status);
        put(result, "detail", detail);
        put(result, "ms", SystemClock.uptimeMillis() - mCaseStart);
        mResults.put(result);
        log(result);
        write(false);
        mMain.post(this::runNext);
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

    private static void log(JSONObject event) {
        Log.i(TAG, event.toString());
    }

    private void write(boolean done) {
        JSONObject out = event("result");
        put(out, "done", done);
        put(out, "queued", new JSONArray(mQueue));
        put(out, "cases", mResults);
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
        mMain.removeCallbacksAndMessages(null);
        if (mWebView != null) mWebView.destroy();
        super.onDestroy();
    }
}
