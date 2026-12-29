// SPDX-License-Identifier: Apache-2.0
package org.example.andarium.webviewprobe;

import android.graphics.Bitmap;
import android.graphics.Canvas;
import android.graphics.Color;
import android.net.Uri;
import android.os.Message;
import android.os.SystemClock;
import android.util.Log;
import android.view.View;
import android.webkit.ConsoleMessage;
import android.webkit.GeolocationPermissions;
import android.webkit.JsPromptResult;
import android.webkit.JsResult;
import android.webkit.PermissionRequest;
import android.webkit.RenderProcessGoneDetail;
import android.webkit.ValueCallback;
import android.webkit.WebChromeClient;
import android.webkit.WebResourceError;
import android.webkit.WebResourceRequest;
import android.webkit.WebResourceResponse;
import android.webkit.WebView;
import android.webkit.WebViewClient;

import org.json.JSONException;
import org.json.JSONObject;
import org.json.JSONTokener;

import java.io.ByteArrayInputStream;
import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Collections;
import java.util.HashMap;
import java.util.HashSet;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.function.BooleanSupplier;
import java.util.function.Consumer;

/**
 * One run of a case: the WebViews it made, what their clients heard (events, one line each, in order), how its
 * clients answer the page, and its verdict. A case ends once, by pass, fail, skip or answer, or by its deadline.
 */
final class Run {
    /** The origins the probe serves itself through shouldInterceptRequest, as WebViewAssetLoader and Tauri do. */
    static final String ORIGIN = "https://tauri.localhost";
    static final String DATA_ORIGIN = "https://probe.example";

    final ProbeActivity activity;
    final Cases.Spec spec;
    final List<String> events = Collections.synchronizedList(new ArrayList<>());
    private final List<WebView> mViews = new ArrayList<>();
    private final long mStart = SystemClock.uptimeMillis();
    private boolean mDone;
    String status = "fail";
    String detail = "";
    String answer;

    // How the clients answer, per case.
    /** onJsAlert, onJsConfirm, onJsPrompt: "confirm", "cancel" or "decline" (return false). */
    volatile String dialogs = "confirm";
    volatile String promptText = "typed";
    /** onPermissionRequest: "grant", "deny" or "none" (not handled). */
    volatile String permissions = "grant";
    /** onGeolocationPermissionsShowPrompt: "allow", "deny" or "none". */
    volatile String geolocation = "allow";
    /** onRenderProcessGone's answer. */
    volatile boolean renderGoneHandled = true;
    /** What onCreateWindow does: a WebView of the run shows the window, or none. */
    volatile boolean adoptWindows = true;
    /** The WebView onCreateWindow made last. */
    volatile WebView window;
    /** Every URL the client's shouldInterceptRequest was asked about. */
    final Set<String> asked = Collections.synchronizedSet(new HashSet<>());
    /** What it answered of the origins the probe serves, by URL. */
    final Map<String, WebResourceRequest> intercepted = Collections.synchronizedMap(new HashMap<>());

    Run(ProbeActivity activity, Cases.Spec spec) {
        this.activity = activity;
        this.spec = spec;
    }

    void start() {
        activity.main.postDelayed(() -> fail("no verdict within " + spec.timeoutMs + " ms; events: " + tail()),
                spec.timeoutMs);
        try {
            spec.body.run(this);
        } catch (Throwable e) {
            Log.w(ProbeActivity.TAG, spec.name, e);
            fail("threw " + e);
        }
    }

    long elapsed() {
        return SystemClock.uptimeMillis() - mStart;
    }

    boolean done() {
        return mDone;
    }

    private void end(String status, String detail) {
        if (mDone) return;
        mDone = true;
        this.status = status;
        this.detail = detail == null ? "" : detail;
        activity.finished(this);
    }

    void pass(String detail) {
        end("pass", detail);
    }

    void fail(String detail) {
        end("fail", detail);
    }

    void skip(String detail) {
        end("skip", detail);
    }

    /** A question's answer; it passes when it is the one the case expects (Cases.Spec.expect), or any without one. */
    void answer(String value) {
        answer = value;
        if (spec.expect == null || spec.expect.equals(value)) end("pass", value);
        else end("fail", "answered " + value + ", expected " + spec.expect);
    }

    void check(boolean ok, String detail) {
        if (ok) pass(detail);
        else fail(detail + "; events: " + tail());
    }

    String tail() {
        synchronized (events) {
            int from = Math.max(0, events.size() - 12);
            return String.join(" | ", events.subList(from, events.size()));
        }
    }

    void event(String text) {
        events.add(text);
        Log.d(ProbeActivity.TAG, spec.name + ": " + text);
    }

    boolean has(String text) {
        synchronized (events) {
            for (String event : events) if (event.equals(text)) return true;
        }
        return false;
    }

    boolean hasPrefix(String prefix) {
        return first(prefix) != null;
    }

    String first(String prefix) {
        synchronized (events) {
            for (String event : events) if (event.startsWith(prefix)) return event;
        }
        return null;
    }

    int index(String text) {
        synchronized (events) {
            return events.indexOf(text);
        }
    }

    int countPrefix(String prefix) {
        int count = 0;
        synchronized (events) {
            for (String event : events) if (event.startsWith(prefix)) count++;
        }
        return count;
    }

    int count(String text) {
        int count = 0;
        synchronized (events) {
            for (String event : events) if (event.equals(text)) count++;
        }
        return count;
    }

    /** A WebView with JavaScript on and the probe's clients, on the screen. */
    WebView web() {
        WebView view = new WebView(activity);
        view.getSettings().setJavaScriptEnabled(true);
        view.setWebViewClient(new Client());
        view.setWebChromeClient(new Chrome());
        mViews.add(view);
        activity.show(view);
        return view;
    }

    void cleanUp() {
        for (WebView view : mViews) {
            activity.root.removeView(view);
            view.destroy();
        }
        mViews.clear();
    }

    void after(long ms, Runnable then) {
        activity.main.postDelayed(() -> {
            if (!mDone) guard(then);
        }, ms);
    }

    /** Runs `then` once `condition` holds, checking every 50 ms; fails naming `what` after `timeoutMs`. */
    void until(BooleanSupplier condition, long timeoutMs, String what, Runnable then) {
        long deadline = SystemClock.uptimeMillis() + timeoutMs;
        Runnable poll = new Runnable() {
            @Override
            public void run() {
                if (mDone) return;
                boolean holds;
                try {
                    holds = condition.getAsBoolean();
                } catch (RuntimeException e) {
                    fail("checking " + what + " threw " + e);
                    return;
                }
                if (holds) {
                    guard(then);
                } else if (SystemClock.uptimeMillis() > deadline) {
                    fail("no " + what + " within " + timeoutMs + " ms; events: " + tail());
                } else {
                    activity.main.postDelayed(this, 50);
                }
            }
        };
        activity.main.post(poll);
    }

    void until(BooleanSupplier condition, String what, Runnable then) {
        until(condition, 10000, what, then);
    }

    /** Waits for onPageFinished of `url`, the `nth` time (from 1). */
    void finished(String url, int nth, Runnable then) {
        until(() -> count("finished " + url) >= nth, 15000, "onPageFinished " + url, then);
    }

    void finished(String url, Runnable then) {
        finished(url, 1, then);
    }

    private void guard(Runnable work) {
        try {
            work.run();
        } catch (Throwable e) {
            Log.w(ProbeActivity.TAG, spec.name, e);
            fail("threw " + e);
        }
    }

    /** Runs `script` and hands its result, as evaluateJavascript gives it, to `then`. */
    void eval(WebView view, String script, Consumer<String> then) {
        view.evaluateJavascript(script, value -> {
            if (!mDone) guard(() -> then.accept(value));
        });
    }

    /** Runs `JSON.stringify(expression)` and hands the object it made to `then`. */
    void evalJson(WebView view, String expression, Consumer<JSONObject> then) {
        eval(view, "JSON.stringify(" + expression + ")", value -> {
            Object text;
            try {
                text = new JSONTokener(value).nextValue();
                then.accept(new JSONObject((String) text));
            } catch (JSONException | ClassCastException | NullPointerException e) {
                fail("the page answered " + value + ", not a JSON object");
            }
        });
    }

    /** Polls `expression` in the page until it is true. */
    void untilPage(WebView view, String expression, long timeoutMs, String what, Runnable then) {
        final boolean[] seen = {false};
        long deadline = SystemClock.uptimeMillis() + timeoutMs;
        Runnable poll = new Runnable() {
            @Override
            public void run() {
                if (mDone) return;
                view.evaluateJavascript("!!(" + expression + ")", value -> {
                    if (mDone || seen[0]) return;
                    if ("true".equals(value)) {
                        seen[0] = true;
                        guard(then);
                    } else if (SystemClock.uptimeMillis() > deadline) {
                        fail("no " + what + " within " + timeoutMs + " ms; events: " + tail());
                    } else {
                        activity.main.postDelayed(this, 100);
                    }
                });
            }
        };
        activity.main.post(poll);
    }

    static String unquote(String json) {
        try {
            Object value = new JSONTokener(json).nextValue();
            return value instanceof String ? (String) value : String.valueOf(value);
        } catch (JSONException e) {
            return json;
        }
    }

    // ---- What the probe serves ----

    static boolean served(Uri url) {
        String origin = url.getScheme() + "://" + url.getHost();
        return ORIGIN.equals(origin) || DATA_ORIGIN.equals(origin);
    }

    /** The probe's answer for a URL of its own origins: its assets, and a few made here. */
    WebResourceResponse serve(WebResourceRequest request) {
        Uri url = request.getUrl();
        String path = url.getPath() == null || url.getPath().isEmpty() || url.getPath().equals("/")
                ? "/index.html" : url.getPath();
        Map<String, String> headers = new HashMap<>();
        switch (path) {
            case "/status/404":
                return new WebResourceResponse("text/html", "utf-8", 404, "Not Found", headers,
                        text("<html><head><title>Missing</title></head><body>404</body></html>"));
            case "/download/attachment.bin":
                headers.put("Content-Disposition", "attachment; filename=\"probe.bin\"");
                return new WebResourceResponse("application/octet-stream", null, 200, "OK", headers,
                        new ByteArrayInputStream(new byte[] {1, 2, 3, 4}));
            case "/download/archive.zip":
                return new WebResourceResponse("application/zip", null, 200, "OK", headers,
                        new ByteArrayInputStream(new byte[] {'P', 'K', 5, 6, 0, 0}));
            case "/icon.png":
                return new WebResourceResponse("image/png", null, 200, "OK", headers, png(32, Color.RED));
            case "/touch.png":
                return new WebResourceResponse("image/png", null, 200, "OK", headers, png(64, Color.BLUE));
            case "/api/data.json":
                headers.put("Access-Control-Allow-Origin", "*");
                return new WebResourceResponse("application/json", "utf-8", 200, "OK", headers,
                        text("{\"ok\":true,\"method\":\"" + request.getMethod() + "\"}"));
            case "/sw.js":
                return new WebResourceResponse("application/javascript", "utf-8", 200, "OK", headers,
                        text("self.addEventListener('fetch', function () {});"));
            default:
                break;
        }
        try {
            InputStream asset = activity.getAssets().open("www" + path);
            return new WebResourceResponse(mime(path), mime(path).startsWith("image/") ? null : "utf-8", asset);
        } catch (IOException e) {
            return new WebResourceResponse("text/html", "utf-8", 404, "Not Found", headers, text("missing"));
        }
    }

    static InputStream text(String text) {
        return new ByteArrayInputStream(text.getBytes(StandardCharsets.UTF_8));
    }

    static String mime(String path) {
        if (path.endsWith(".js")) return "application/javascript";
        if (path.endsWith(".css")) return "text/css";
        if (path.endsWith(".png")) return "image/png";
        if (path.endsWith(".json")) return "application/json";
        return "text/html";
    }

    static InputStream png(int size, int color) {
        Bitmap bitmap = Bitmap.createBitmap(size, size, Bitmap.Config.ARGB_8888);
        new Canvas(bitmap).drawColor(color);
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        bitmap.compress(Bitmap.CompressFormat.PNG, 100, out);
        return new ByteArrayInputStream(out.toByteArray());
    }

    // ---- The clients: each records what it hears ----

    final class Client extends WebViewClient {
        @Override
        public WebResourceResponse shouldInterceptRequest(WebView view, WebResourceRequest request) {
            asked.add(request.getUrl().toString());
            if (!served(request.getUrl())) return null;
            intercepted.put(request.getUrl().toString(), request);
            event("intercept " + request.getMethod() + " " + request.getUrl());
            return serve(request);
        }

        @Override
        public boolean shouldOverrideUrlLoading(WebView view, WebResourceRequest request) {
            String url = request.getUrl().toString();
            event("override " + url + (request.isRedirect() ? " redirect" : ""));
            return url.contains("blocked");
        }

        @Override
        public void onPageStarted(WebView view, String url, Bitmap favicon) {
            event("started " + url);
        }

        @Override
        public void onPageCommitVisible(WebView view, String url) {
            event("visible " + url);
        }

        @Override
        public void onPageFinished(WebView view, String url) {
            event("finished " + url);
        }

        @Override
        public void doUpdateVisitedHistory(WebView view, String url, boolean isReload) {
            event("visited " + url + (isReload ? " reload" : ""));
        }

        @Override
        public void onReceivedError(WebView view, WebResourceRequest request, WebResourceError error) {
            event("error " + error.getErrorCode() + " " + request.getUrl());
        }

        @Override
        public void onReceivedHttpError(WebView view, WebResourceRequest request, WebResourceResponse response) {
            event("httperror " + response.getStatusCode() + " " + request.getUrl()
                    + (request.isForMainFrame() ? " main" : ""));
        }

        @Override
        public boolean onRenderProcessGone(WebView view, RenderProcessGoneDetail detail) {
            event("gone " + detail.didCrash());
            return renderGoneHandled;
        }

        @Override
        public void onScaleChanged(WebView view, float oldScale, float newScale) {
            event("scale " + oldScale + " " + newScale);
        }

        @Override
        public void onReceivedHttpAuthRequest(WebView view, android.webkit.HttpAuthHandler handler, String host,
                String realm) {
            event("auth " + host + " " + realm);
            handler.proceed("user", "passwd");
        }

        @Override
        public void onReceivedSslError(WebView view, android.webkit.SslErrorHandler handler,
                android.net.http.SslError error) {
            event("ssl " + error.getPrimaryError());
            handler.cancel();
        }
    }

    final class Chrome extends WebChromeClient {
        @Override
        public void onReceivedTitle(WebView view, String title) {
            event("title " + title);
        }

        @Override
        public void onProgressChanged(WebView view, int progress) {
            if (progress == 100) event("progress 100");
        }

        @Override
        public boolean onConsoleMessage(ConsoleMessage message) {
            event("console " + message.messageLevel() + " " + message.lineNumber() + " " + message.message());
            return true;
        }

        @Override
        public void onReceivedIcon(WebView view, Bitmap icon) {
            event("icon " + icon.getWidth() + "x" + icon.getHeight());
        }

        @Override
        public void onReceivedTouchIconUrl(WebView view, String url, boolean precomposed) {
            event("touchicon " + url + (precomposed ? " precomposed" : ""));
        }

        @Override
        public boolean onJsAlert(WebView view, String url, String message, JsResult result) {
            event("alert " + message + " " + url);
            return answer(result);
        }

        @Override
        public boolean onJsConfirm(WebView view, String url, String message, JsResult result) {
            event("confirm " + message);
            return answer(result);
        }

        @Override
        public boolean onJsPrompt(WebView view, String url, String message, String defaultValue,
                JsPromptResult result) {
            event("prompt " + message + " " + defaultValue);
            if ("decline".equals(dialogs)) return false;
            // The person takes a moment, as with a dialog of the application's own.
            activity.main.postDelayed(() -> {
                if ("confirm".equals(dialogs)) result.confirm(promptText);
                else result.cancel();
            }, 100);
            return true;
        }

        @Override
        public boolean onJsBeforeUnload(WebView view, String url, String message, JsResult result) {
            event("beforeunload " + message);
            return answer(result);
        }

        private boolean answer(JsResult result) {
            if ("decline".equals(dialogs)) return false;
            activity.main.postDelayed(() -> {
                if ("confirm".equals(dialogs)) result.confirm();
                else result.cancel();
            }, 100);
            return true;
        }

        @Override
        public void onPermissionRequest(PermissionRequest request) {
            event("permission " + String.join(",", request.getResources()) + " " + request.getOrigin());
            switch (permissions) {
                case "grant":
                    request.grant(request.getResources());
                    break;
                case "deny":
                    request.deny();
                    break;
                default:
                    super.onPermissionRequest(request);
                    break;
            }
        }

        @Override
        public void onGeolocationPermissionsShowPrompt(String origin, GeolocationPermissions.Callback callback) {
            event("geolocation " + origin);
            if ("none".equals(geolocation)) return;
            callback.invoke(origin, "allow".equals(geolocation), false);
        }

        @Override
        public boolean onShowFileChooser(WebView view, ValueCallback<Uri[]> callback, FileChooserParams params) {
            event("filechooser " + params.getMode() + " " + String.join(",", params.getAcceptTypes()));
            callback.onReceiveValue(new Uri[] {Uri.parse("content://" + FilesProvider.AUTHORITY + "/upload.txt")});
            return true;
        }

        @Override
        public void onShowCustomView(View view, CustomViewCallback callback) {
            event("customview shown");
            activity.main.postDelayed(callback::onCustomViewHidden, 500);
        }

        @Override
        public void onHideCustomView() {
            event("customview hidden");
        }

        @Override
        public boolean onCreateWindow(WebView view, boolean dialog, boolean gesture, Message created) {
            event("createwindow " + dialog + " " + gesture);
            if (!adoptWindows) return false;
            WebView child = web();
            WebView.WebViewTransport transport = (WebView.WebViewTransport) created.obj;
            transport.setWebView(child);
            created.sendToTarget();
            window = child;
            return true;
        }

        @Override
        public void onCloseWindow(WebView view) {
            event("closewindow " + (view == window ? "child" : "other"));
        }
    }
}
