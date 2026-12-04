// SPDX-License-Identifier: Apache-2.0
package org.example.andarium.webproxyprobe;

import android.app.Activity;
import android.net.http.SslCertificate;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.util.Log;
import android.webkit.CookieManager;
import android.webkit.WebResourceRequest;
import android.webkit.WebResourceResponse;
import android.webkit.WebView;
import android.webkit.WebViewClient;

import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

import java.io.ByteArrayInputStream;
import java.io.File;
import java.io.FileOutputStream;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Collections;
import java.util.HashMap;
import java.util.List;
import java.util.Map;

/**
 * A WebView whose client answers some of its pages' requests itself
 * (shouldInterceptRequest), as ad blockers and offline web applications do.
 * The page https://probe.idroid.test/ and its parts on *.idroid.test exist
 * only in the client: it serves the page, a script that stands in for the
 * real one, a stylesheet and an API answer, refuses a script of a blocked
 * host, and leaves everything else to the network. The page reports what it
 * got (its secure context, cookies, a WebSocket to a public echo server);
 * then the WebView loads a public page that sets a cookie, for the network's
 * cookies and certificate. Everything the client saw and the results go to
 * files/result.json (`adb exec-out run-as org.example.andarium.webproxyprobe
 * cat files/result.json`), written when the run ends; extra `seconds` (default
 * 6) is how long the page runs before it reports.
 */
public final class ProbeActivity extends Activity {
    private static final String TAG = "AndariumWebProxyProbe";
    static final String PAGE = "https://probe.idroid.test/";
    static final String COOKIE_PAGE = "https://httpbin.org/cookies/set?webproxy=1";

    private final Handler mMain = new Handler(Looper.getMainLooper());
    private final List<JSONObject> mSeen = Collections.synchronizedList(new ArrayList<>());
    private final List<String> mLoaded = Collections.synchronizedList(new ArrayList<>());
    private final JSONObject mResult = new JSONObject();
    private WebView mView;
    /** A query of its own on each run's network image: a response WebKit cached never reaches the client. */
    private final String mNonce = Long.toString(System.nanoTime());
    private int mStep;
    private long mSeconds;

    @Override
    protected void onCreate(Bundle state) {
        super.onCreate(state);
        mSeconds = getIntent().getIntExtra("seconds", 6);
        new File(getFilesDir(), "result.json").delete();
        mView = new WebView(this);
        mView.getSettings().setJavaScriptEnabled(true);
        CookieManager.getInstance().setAcceptCookie(true);
        mView.setWebViewClient(new Client());
        setContentView(mView);
        mView.loadUrl(PAGE);
    }

    private final class Client extends WebViewClient {
        @Override
        public WebResourceResponse shouldInterceptRequest(WebView view, WebResourceRequest request) {
            String url = request.getUrl().toString();
            try {
                mSeen.add(new JSONObject().put("url", url).put("main", request.isForMainFrame())
                        .put("method", request.getMethod())
                        .put("cookie", request.getRequestHeaders().containsKey("Cookie")));
            } catch (JSONException e) {
                Log.w(TAG, "seen: " + e);
            }
            String host = request.getUrl().getHost();
            String path = request.getUrl().getPath();
            if ("probe.idroid.test".equals(host)) {
                if ("/".equals(path)) return text("text/html", page(mNonce));
                if ("/app.js".equals(path)) return text("text/javascript", "window.substituted = 'yes';");
                if ("/api".equals(path)) return text("application/json", "{\"value\": 42}");
                return null;
            }
            if ("cdn.idroid.test".equals(host)) return text("text/css", "h1 { color: rgb(1, 2, 3); }");
            if ("blocked.idroid.test".equals(host)) {
                return new WebResourceResponse("text/plain", "utf-8", 403, "Blocked", new HashMap<>(),
                        new ByteArrayInputStream(new byte[0]));
            }
            return null;
        }

        @Override
        public void onLoadResource(WebView view, String url) {
            mLoaded.add(url);
        }

        @Override
        public void onPageFinished(WebView view, String url) {
            if (mStep == 0 && url.startsWith(PAGE)) {
                mStep = 1;
                mMain.postDelayed(ProbeActivity.this::readPage, mSeconds * 1000);
            } else if (mStep == 2 && url.startsWith("https://httpbin.org/cookies")) {
                mStep = 3;
                mMain.postDelayed(ProbeActivity.this::readCookiePage, 1000);
            }
        }
    }

    private static WebResourceResponse text(String mime, String body) {
        Map<String, String> headers = new HashMap<>();
        headers.put("Cache-Control", "no-store");
        headers.put("Access-Control-Allow-Origin", "*");
        return new WebResourceResponse(mime, "utf-8", 200, "OK", headers,
                new ByteArrayInputStream(body.getBytes(StandardCharsets.UTF_8)));
    }

    /** The page reports into window.R as its parts arrive. */
    private static String page(String nonce) {
        return "<!doctype html><html><head><meta name=viewport content='width=device-width'><title>webproxy</title>"
                + "<script>window.R = {};</script>"
                + "<link rel=stylesheet href='https://cdn.idroid.test/style.css'>"
                + "<script src='/app.js'></script>"
                + "<script src='https://blocked.idroid.test/ad.js' onerror='R.blockedError = true'"
                + " onload='R.blockedLoaded = true'></script>"
                + "</head><body><h1 id=h>webproxy probe</h1>"
                + "<img src='https://www.example.com/?probe=" + nonce + "' onerror='R.networkImage = \"done\"'"
                + " onload='R.networkImage = \"done\"'>"
                + "<script>"
                + "R.secure = isSecureContext; R.subtle = !!(self.crypto && crypto.subtle);"
                + "R.substituted = window.substituted || 'no';"
                + "R.color = getComputedStyle(document.getElementById('h')).color;"
                + "document.cookie = 'page=1; Secure; SameSite=Lax; Path=/'; R.cookie = document.cookie;"
                + "fetch('/api').then(r => r.json()).then(j => R.fetch = j.value, e => R.fetch = 'error ' + e);"
                + "crypto.subtle.digest('SHA-256', new TextEncoder().encode('x'))"
                + ".then(() => R.digest = true, e => R.digest = 'error ' + e);"
                + "try { const ws = new WebSocket('wss://ws.postman-echo.com/raw');"
                + " ws.onopen = () => ws.send('webproxy');"
                + " ws.onmessage = e => { R.webSocket = e.data; ws.close(); };"
                + " ws.onerror = () => R.webSocket = 'error'; } catch (e) { R.webSocket = 'throw ' + e; }"
                + "</script></body></html>";
    }

    private void readPage() {
        mView.evaluateJavascript("JSON.stringify(window.R)", value -> {
            try {
                // evaluateJavascript hands back the JSON of the string.
                String json = new JSONArray("[" + value + "]").optString(0, "{}");
                mResult.put("page", new JSONObject(json));
                mResult.put("pageCookies", String.valueOf(CookieManager.getInstance().getCookie(PAGE)));
            } catch (JSONException e) {
                Log.w(TAG, "page: " + e);
            }
            mStep = 2;
            mView.loadUrl(COOKIE_PAGE);
        });
    }

    private void readCookiePage() {
        mView.evaluateJavascript("document.body ? document.body.innerText : ''", value -> {
            try {
                mResult.put("cookieBody", new JSONArray("[" + value + "]").optString(0, ""));
                mResult.put("networkCookies", String.valueOf(CookieManager.getInstance().getCookie("https://httpbin.org/")));
                SslCertificate certificate = mView.getCertificate();
                if (certificate != null) {
                    mResult.put("certificateTo", certificate.getIssuedTo().getCName());
                    mResult.put("certificateBy", certificate.getIssuedBy().getCName());
                }
            } catch (JSONException e) {
                Log.w(TAG, "cookie page: " + e);
            }
            write();
        });
    }

    private void write() {
        try {
            synchronized (mSeen) {
                mResult.put("seen", new JSONArray(mSeen));
            }
            synchronized (mLoaded) {
                mResult.put("loaded", new JSONArray(mLoaded));
            }
            File file = new File(getFilesDir(), "result.json");
            try (FileOutputStream out = new FileOutputStream(file)) {
                out.write(mResult.toString(1).getBytes(StandardCharsets.UTF_8));
            }
            Log.i(TAG, "result written");
        } catch (JSONException | IOException e) {
            Log.w(TAG, "result: " + e);
        }
    }
}
