// SPDX-License-Identifier: Apache-2.0
package org.example.andarium.webviewprobe;

import android.content.pm.PackageInfo;
import android.graphics.Color;
import android.net.Uri;
import android.net.http.SslError;
import android.os.Bundle;
import android.os.SystemClock;
import android.view.MotionEvent;
import android.webkit.CookieManager;
import android.webkit.JavascriptInterface;
import android.webkit.ServiceWorkerClient;
import android.webkit.ServiceWorkerController;
import android.webkit.ServiceWorkerWebSettings;
import android.webkit.SslErrorHandler;
import android.webkit.WebBackForwardList;
import android.webkit.WebMessage;
import android.webkit.WebMessagePort;
import android.webkit.WebSettings;
import android.webkit.WebStorage;
import android.webkit.WebView;
import android.webkit.WebViewClient;
import android.webkit.WebViewDatabase;

import androidx.webkit.CookieManagerCompat;
import androidx.webkit.JavaScriptReplyProxy;
import androidx.webkit.ProfileStore;
import androidx.webkit.WebMessageCompat;
import androidx.webkit.WebViewCompat;
import androidx.webkit.WebViewFeature;
import androidx.webkit.internal.WebViewGlueCommunicator;

import org.json.JSONObject;

import java.util.ArrayList;
import java.util.Arrays;
import java.util.Collections;
import java.util.HashSet;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.atomic.AtomicReference;
import java.util.function.Consumer;

/**
 * The cases, in the order they run. Each is one WebView API or callback with the result an application expects of
 * Android's WebView; a question records what the device's web view answers (README.md). The probe serves its own
 * pages: Run.ORIGIN through shouldInterceptRequest, as WebViewAssetLoader and Tauri do, and Run.DATA_ORIGIN as the
 * base of loadDataWithBaseURL. Network cases reach the Internet and run only when asked for.
 */
final class Cases {
    interface Body {
        void run(Run r) throws Exception;
    }

    static final class Spec {
        final String name;
        final Body body;
        boolean network;
        boolean question;
        /** Runs only when it is named: the runner does something to the application before it. */
        boolean step;
        String expect;
        int timeoutMs = 30000;

        Spec(String name, Body body) {
            this.name = name;
            this.body = body;
        }

        Spec network() {
            network = true;
            return this;
        }

        Spec step() {
            step = true;
            return this;
        }

        /** A question whose answer is `expect`; null for any. */
        Spec question(String expect) {
            question = true;
            this.expect = expect;
            return this;
        }

        Spec timeout(int ms) {
            timeoutMs = ms;
            return this;
        }
    }

    private Cases() {}

    static final String INDEX = Run.ORIGIN + "/index.html";
    static final String PAGE2 = Run.ORIGIN + "/page2.html";
    static final String PAGE3 = Run.ORIGIN + "/page3.html";
    static final String TALL = Run.ORIGIN + "/tall.html";
    static final String DATA = Run.DATA_ORIGIN + "/data.html";

    /** The AndroidX WebKit features the provider names (getSupportedFeatures) that the probe looks for. */
    static final List<String> FEATURES = Arrays.asList(
            "DOCUMENT_START_SCRIPT:1", "WEB_MESSAGE_LISTENER", "POST_WEB_MESSAGE", "CREATE_WEB_MESSAGE_CHANNEL",
            "WEB_MESSAGE_PORT_POST_MESSAGE", "WEB_MESSAGE_PORT_CLOSE", "WEB_MESSAGE_PORT_SET_MESSAGE_CALLBACK",
            "WEB_MESSAGE_CALLBACK_ON_MESSAGE", "VISUAL_STATE_CALLBACK", "RECEIVE_WEB_RESOURCE_ERROR",
            "RECEIVE_HTTP_ERROR", "WEB_RESOURCE_ERROR_GET_CODE", "WEB_RESOURCE_ERROR_GET_DESCRIPTION",
            "GET_WEB_VIEW_CLIENT", "GET_WEB_CHROME_CLIENT", "SERVICE_WORKER_BASIC_USAGE", "SERVICE_WORKER_CACHE_MODE",
            "SERVICE_WORKER_CONTENT_ACCESS", "SERVICE_WORKER_FILE_ACCESS", "SERVICE_WORKER_BLOCK_NETWORK_LOADS",
            "SERVICE_WORKER_SHOULD_INTERCEPT_REQUEST", "GET_COOKIE_INFO", "MUTE_AUDIO", "SHOULD_OVERRIDE_WITH_REDIRECTS",
            "WEB_RESOURCE_REQUEST_IS_REDIRECT");
    /** What the provider must not claim: proxies belong to another part of iDroid. */
    static final List<String> NOT_CLAIMED = Collections.singletonList("PROXY_OVERRIDE");

    static String providerVersion() {
        PackageInfo info = WebView.getCurrentWebViewPackage();
        return info == null ? "" : info.packageName + " " + info.versionName;
    }

    /**
     * Whether the guest's relay and the host take the newer WebView messages (host services `webview.api`), with
     * which the application answers a page's dialogs and requests for a device first. Without them the device
     * answers the page itself, with questions of its own on the screen that no case can answer.
     */
    static boolean appFirst(android.content.Context context) {
        try {
            Bundle answer = context.getContentResolver().call(Uri.parse("content://app.iemu.idroid.host.webview"),
                    "available", null, null);
            return answer != null && answer.getBoolean("api");
        } catch (RuntimeException e) {
            return false;
        }
    }

    /** Skips a case that needs the application asked first; true when it may run. */
    private static boolean asksApplication(Run r) {
        if (appFirst(r.activity)) return true;
        r.skip("the guest or the host predates webview.api: the device asks the person itself");
        return false;
    }

    /** The features the provider names, through AndroidX's own glue. */
    static Set<String> providerFeatures() {
        return new HashSet<>(Arrays.asList(WebViewGlueCommunicator.getFactory().getWebViewFeatures()));
    }

    static final List<Spec> ALL = Arrays.asList(
            // ---- What iDroid's WebView already did: the regression cases ----
            new Spec("load.intercept", Cases::loadIntercept),
            new Spec("load.asset", Cases::loadAsset),
            new Spec("load.absolute", Cases::loadAbsolute),
            new Spec("load.escaped", Cases::loadEscaped),
            new Spec("load.content", Cases::loadContent),
            new Spec("load.data", Cases::loadData),
            new Spec("nav.link", Cases::navLink),
            new Spec("nav.override", Cases::navOverride),
            new Spec("eval.values", Cases::evalValues),
            new Spec("js.interface", Cases::jsInterface),
            new Spec("cookies.manager", Cases::cookies),
            new Spec("state.restore", Cases::stateRestore),
            new Spec("docstart.script", Cases::documentStart),
            new Spec("message.listener", Cases::messageListener),
            new Spec("message.channel", Cases::messageChannel),
            new Spec("console", Cases::console),
            new Spec("http.error", Cases::httpError),
            new Spec("load.error", Cases::loadError),
            new Spec("scroll", Cases::scroll),
            new Spec("find", Cases::find),
            new Spec("windows", Cases::windows),
            new Spec("history.list", Cases::historyList),
            new Spec("title.progress", Cases::titleProgress),
            new Spec("download.attachment", r -> download(r, "download/attachment.bin", "application/octet-stream")),
            new Spec("download.type", r -> download(r, "download/archive.zip", "application/zip")),
            new Spec("download.anchor", Cases::downloadAnchor),
            new Spec("post.url", Cases::postUrl).network(),
            new Spec("http.auth", Cases::httpAuth).network(),
            new Spec("ssl.error", Cases::sslError).network(),
            new Spec("ssl.refused", Cases::sslRefused).network(),
            // ---- Questions about the device's web view ----
            new Spec("question.secure-context", Cases::secureContext).question(null),
            new Spec("question.service-workers", Cases::serviceWorkers).question(null),
            new Spec("question.tauri", Cases::tauri).question("ipc=Hello, probe fetch=GET"),
            // ---- What this round adds ----
            new Spec("features", Cases::features),
            new Spec("serviceworker.settings", Cases::serviceWorkerSettings),
            new Spec("storage.web", Cases::webStorage),
            new Spec("storage.origin", Cases::webStorageOrigin),
            new Spec("database.httpauth", Cases::httpAuthDatabase),
            new Spec("visited.history", Cases::visitedHistory),
            new Spec("finished.fragment", Cases::finishedFragment),
            new Spec("finished.cookie", Cases::finishedCookie),
            new Spec("finished.error", Cases::finishedError),
            new Spec("touch.tap", Cases::touchTap),
            new Spec("touch.scroll", Cases::touchScroll),
            new Spec("touch.press", Cases::touchPress),
            new Spec("cookie.framed", Cases::framedCookie),
            new Spec("commit.visible", Cases::commitVisible),
            new Spec("icons", Cases::icons),
            new Spec("dialog.alert", Cases::dialogAlert),
            new Spec("dialog.confirm", Cases::dialogConfirm),
            new Spec("dialog.prompt", Cases::dialogPrompt),
            new Spec("permission.media", Cases::permissionMedia),
            new Spec("permission.geolocation", Cases::permissionGeolocation),
            new Spec("pause.media", Cases::pauseMedia),
            new Spec("timers.media", Cases::pauseTimers),
            new Spec("history.clear", Cases::clearHistory),
            new Spec("cache.clear", Cases::clearCache),
            new Spec("zoom", Cases::zoom),
            new Spec("fling", Cases::fling),
            new Spec("background", Cases::background),
            new Spec("debugging", Cases::debugging),
            new Spec("favicon", Cases::favicon),
            new Spec("cookie.info", Cases::cookieInfo),
            new Spec("mute.audio", Cases::muteAudio),
            new Spec("profile", Cases::profile),
            new Spec("message.arraybuffer", Cases::arrayBuffer),
            new Spec("load.preloaded", Cases::loadPreloaded).network(),
            new Spec("redirect", Cases::redirect).network(),
            new Spec("data.keep", Cases::dataKeep).step(),
            new Spec("data.kept", r -> data(r, "1")).step(),
            new Spec("data.cleared", r -> data(r, "null")).step());

    // ---- Regression ----

    /** An origin the application serves itself: the page, its script and its style come from the client. */
    static void loadIntercept(Run r) {
        WebView w = r.web();
        w.loadUrl(INDEX);
        r.finished(INDEX, () -> r.evalJson(w, "{app: !!window.__appjs, margin: getComputedStyle(document.body)"
                + ".marginTop, href: location.href}", page -> r.check(page.optBoolean("app")
                        && "17px".equals(page.optString("margin")) && INDEX.equals(w.getUrl())
                        && r.has("started " + INDEX) && "Probe Index".equals(w.getTitle())
                        && r.has("intercept GET " + Run.ORIGIN + "/app.js"),
                "page " + page + ", getUrl " + w.getUrl() + ", title " + w.getTitle())));
    }

    static void loadAsset(Run r) {
        WebView w = r.web();
        w.getSettings().setAllowFileAccess(true);
        String url = "file:///android_asset/www/file.html";
        w.loadUrl(url);
        r.finished(url, () -> r.evalJson(w, "{app: !!window.__appjs, title: document.title}",
                page -> r.check(page.optBoolean("app") && url.equals(w.getUrl()), "page " + page + ", getUrl "
                        + w.getUrl())));
    }

    /**
     * A page of the application's text that names its files by their whole file: URLs, in its markup and from its
     * scripts, as many applications' templates do.
     */
    static void loadAbsolute(Run r) {
        WebView w = r.web();
        w.getSettings().setAllowFileAccess(true);
        w.getSettings().setAllowFileAccessFromFileURLs(true);
        String www = "file:///android_asset/www/";
        w.loadDataWithBaseURL(www, "<html><head><title>Absolute</title><link rel='stylesheet' href='" + www
                + "style.css'><script src=\"" + www + "app.js\"></script></head><body><img id='shown' src='" + www
                + "dot.svg'><div id='late'></div><script>var got = {};"
                + "var image = new Image(); image.onload = function () { got.image = image.src; };"
                + "image.src = '" + www + "dot.svg';"
                + "document.getElementById('late').innerHTML = \"<img id='inner' src='" + www + "dot.svg'>\";"
                + "var script = document.createElement('script'); script.onload = function () { got.script = true; };"
                + "script.src = '" + www + "app.js'; document.head.appendChild(script);"
                + "var x = new XMLHttpRequest(); x.onload = function () { got.xhr = x.responseText.length > 0; };"
                + "x.open('GET', '" + www + "style.css'); x.send();"
                + "</script></body></html>", "text/html", "utf-8", null);
        r.until(() -> r.hasPrefix("finished "), "onPageFinished", () -> r.activity.main.postDelayed(() -> r.evalJson(w,
                "{css: getComputedStyle(document.body).marginTop, js: !!window.__appjs, "
                + "shown: document.getElementById('shown').naturalWidth, "
                + "inner: document.getElementById('inner').naturalWidth, image: got.image || null, "
                + "script: !!got.script, xhr: !!got.xhr}", page -> r.check("17px".equals(page.optString("css"))
                        && page.optBoolean("js") && page.optInt("shown") == 8 && page.optInt("inner") == 8
                        && !page.isNull("image") && page.optBoolean("script") && page.optBoolean("xhr"),
                "page " + page)), 1000));
    }

    /**
     * loadData's text is the rest of a data: URL, so its percent escapes stand for bytes, and a percent sign that
     * begins none for itself. loadDataWithBaseURL takes its text as it is, and getUrl answers its history URL.
     */
    static void loadEscaped(Run r) {
        WebView w = r.web();
        String text = "caf\u00e9 100%";
        w.loadData(Uri.encode("<html><head><title>" + text + "</title></head><body><img src='x'></body></html>")
                + "<table width=\"100%\"></table>", "text/html; charset=utf-8", "utf-8");
        r.until(() -> r.hasPrefix("finished "), "onPageFinished", () -> r.evalJson(w, "{title: document.title,"
                + " width: document.querySelector('table').getAttribute('width')}", page -> {
                    WebView other = r.web();
                    other.loadDataWithBaseURL(DATA, "<title>%41</title>", "text/html", "utf-8", null);
                    r.finished(DATA, () -> r.eval(other, "document.title", title -> r.check(
                            text.equals(page.optString("title")) && "100%".equals(page.optString("width"))
                                    && "\"%41\"".equals(title) && "about:blank".equals(other.getUrl()),
                            "page " + page + ", with a base " + title + ", getUrl " + other.getUrl())));
                }));
    }

    /**
     * Sites that browsers' own list says are HTTPS only (HSTS preload), whose certificate no one may wave through,
     * load for an application that answers requests itself as well.
     */
    static void loadPreloaded(Run r) {
        WebView w = r.web();
        // Of its own each time: WebKit's cache answers ahead of the client.
        String query = "?probe=" + System.currentTimeMillis();
        String first = "https://en.wikipedia.org/robots.txt" + query;
        String second = "https://github.com/robots.txt" + query;
        w.loadUrl(first);
        r.finished(first, () -> {
            w.loadUrl(second);
            r.finished(second, () -> r.eval(w, "document.body.innerText.length", length -> r.check(
                    !r.hasPrefix("error ") && !"0".equals(length) && !"null".equals(length)
                            && r.asked.contains(first) && r.asked.contains(second), "length " + length + ", asked "
                            + r.asked.contains(first) + " " + r.asked.contains(second))));
        });
    }

    static void loadContent(Run r) {
        WebView w = r.web();
        String url = "content://" + FilesProvider.AUTHORITY + "/page.html";
        w.loadUrl(url);
        r.finished(url, () -> r.eval(w, "document.title", title -> r.check("\"Content Page\"".equals(title),
                "title " + title)));
    }

    static void loadData(Run r) {
        WebView w = r.web();
        w.loadDataWithBaseURL(DATA, "<html><head><title>Data</title></head><body><script>window.__data = 1;"
                + "</script></body></html>", "text/html", "utf-8", null);
        r.until(() -> r.hasPrefix("finished "), "onPageFinished", () -> r.evalJson(w,
                "{data: window.__data, origin: location.origin}", page -> r.check(page.optInt("data") == 1
                        && Run.DATA_ORIGIN.equals(page.optString("origin")), "page " + page)));
    }

    static void navLink(Run r) {
        WebView w = r.web();
        w.loadUrl(INDEX);
        r.finished(INDEX, () -> r.eval(w, "document.getElementById('next').click()", ignored ->
                r.finished(PAGE2, () -> {
                    if (!r.has("override " + PAGE2)) {
                        r.fail("shouldOverrideUrlLoading did not hear " + PAGE2 + "; events: " + r.tail());
                        return;
                    }
                    r.until(w::canGoBack, 3000, "canGoBack", () -> {
                        w.goBack();
                        r.finished(INDEX, 2, () -> r.until(w::canGoForward, 3000, "canGoForward",
                                () -> r.pass("link, back, forward")));
                    });
                })));
    }

    static void navOverride(Run r) {
        WebView w = r.web();
        w.loadUrl(INDEX);
        r.finished(INDEX, () -> r.eval(w, "location.href = 'blocked.html'", ignored ->
                r.until(() -> r.has("override " + Run.ORIGIN + "/blocked.html"), 5000, "the override",
                        () -> r.after(1500, () -> r.check(INDEX.equals(w.getUrl())
                                && !r.has("started " + Run.ORIGIN + "/blocked.html"), "getUrl " + w.getUrl())))));
    }

    static void evalValues(Run r) {
        WebView w = r.web();
        w.loadUrl(INDEX);
        String[][] expected = {
            {"1 + 2", "3"},
            {"'a' + 'b'", "\"ab\""},
            {"({x: [1, true, null]})", "{\"x\":[1,true,null]}"},
            {"(function () { throw new Error('x'); })()", "null"},
            {"undefined", "null"},
        };
        List<String> got = Collections.synchronizedList(new ArrayList<>());
        r.finished(INDEX, () -> {
            for (String[] pair : expected) r.eval(w, pair[0], got::add);
            r.until(() -> got.size() == expected.length, 5000, "every result", () -> {
                for (int i = 0; i < expected.length; i++) {
                    if (!expected[i][1].equals(got.get(i))) {
                        r.fail(expected[i][0] + " gave " + got.get(i) + ", not " + expected[i][1]);
                        return;
                    }
                }
                r.pass(String.join(" ", got));
            });
        });
    }

    /** An object the page calls: annotated methods only, on a thread other than the main one. */
    public static final class Bridge {
        volatile String thread;

        @JavascriptInterface
        public String echo(String text) {
            thread = Thread.currentThread().getName();
            return "echo:" + text;
        }

        @JavascriptInterface
        public int add(int a, int b) {
            return a + b;
        }

        public String secret() {
            return "secret";
        }
    }

    static void jsInterface(Run r) {
        WebView w = r.web();
        Bridge bridge = new Bridge();
        w.addJavascriptInterface(bridge, "probeJava");
        w.loadUrl(INDEX);
        r.finished(INDEX, () -> r.evalJson(w, "{echo: probeJava.echo('x'), add: probeJava.add(2, 3), "
                + "secret: typeof probeJava.secret}", page -> r.check("echo:x".equals(page.optString("echo"))
                        && page.optInt("add") == 5 && "undefined".equals(page.optString("secret"))
                        && bridge.thread != null && !"main".equals(bridge.thread) && !r.hasPrefix("prompt "),
                "page " + page + ", thread " + bridge.thread)));
    }

    static void cookies(Run r) {
        CookieManager cookies = CookieManager.getInstance();
        cookies.setAcceptCookie(true);
        cookies.removeAllCookies(removed -> cookies.setCookie(Run.DATA_ORIGIN + "/", "fromApp=1; path=/", set -> {
            WebView w = r.web();
            w.loadDataWithBaseURL(DATA, "<html><body>cookies</body></html>", "text/html", "utf-8", null);
            r.until(() -> r.hasPrefix("finished "), "onPageFinished", () -> r.eval(w,
                    "document.cookie = 'fromPage=2; path=/'; document.cookie", seen -> {
                        if (!seen.contains("fromApp=1")) {
                            r.fail("the page saw " + seen);
                            return;
                        }
                        r.until(() -> String.valueOf(cookies.getCookie(Run.DATA_ORIGIN + "/")).contains("fromPage=2"),
                                5000, "the page's cookie in getCookie", () -> cookies.removeAllCookies(done ->
                                        r.until(() -> cookies.getCookie(Run.DATA_ORIGIN + "/") == null, 5000,
                                                "no cookie after removeAllCookies", () -> r.pass(seen))));
                    }));
        }));
    }

    private static final String KEPT = "(document.cookie.match(/kept=(\\d)/) || [])[1] + '|' + localStorage.getItem('kept')";

    /** A cookie and an item in the page's storage, for the runs of the application after this one. */
    static void dataKeep(Run r) {
        CookieManager.getInstance().removeAllCookies(removed -> {
            WebView w = r.web();
            w.loadDataWithBaseURL(DATA, "<html><body>kept</body></html>", "text/html", "utf-8", null);
            r.until(() -> r.hasPrefix("finished "), "onPageFinished", () -> r.eval(w,
                    "document.cookie = 'kept=1; path=/; max-age=3600'; localStorage.setItem('kept', '1'); " + KEPT,
                    seen -> r.check(seen.contains("1|1"), "the page saw " + seen)));
        });
    }

    /** What the application's pages find of it: all, or nothing once Android cleared the application's data. */
    private static void data(Run r, String expected) {
        WebView w = r.web();
        w.loadDataWithBaseURL(DATA, "<html><body>kept</body></html>", "text/html", "utf-8", null);
        r.until(() -> r.hasPrefix("finished "), "onPageFinished", () -> r.eval(w, KEPT, seen -> {
            boolean kept = "1".equals(expected);
            boolean cookie = CookieManager.getInstance().getCookie(Run.DATA_ORIGIN + "/") != null;
            r.check(seen.contains(kept ? "1|1" : "undefined|null") && cookie == kept,
                    "the page saw " + seen + ", getCookie " + (cookie ? "has some" : "has none"));
        }));
    }

    static void stateRestore(Run r) {
        WebView first = r.web();
        first.loadUrl(PAGE2);
        r.finished(PAGE2, () -> {
            Bundle state = new Bundle();
            if (first.saveState(state) == null) {
                r.fail("saveState saved nothing");
                return;
            }
            WebView second = r.web();
            second.restoreState(state);
            r.finished(PAGE2, 2, () -> r.check(PAGE2.equals(second.getUrl()), "getUrl " + second.getUrl()));
        });
    }

    static void documentStart(Run r) {
        if (!WebViewFeature.isFeatureSupported(WebViewFeature.DOCUMENT_START_SCRIPT)) {
            r.fail("DOCUMENT_START_SCRIPT is not supported");
            return;
        }
        WebView w = r.web();
        WebViewCompat.addDocumentStartJavaScript(w, "window.__ds = (window.__ds || 0) + 1;"
                + " window.__dsFirst = !window.__appjs;", Collections.singleton("*"));
        w.loadUrl(INDEX);
        r.finished(INDEX, () -> r.evalJson(w, "{ds: window.__ds, first: window.__dsFirst}", page ->
                r.check(page.optInt("ds") == 1 && page.optBoolean("first"), "page " + page)));
    }

    static void messageListener(Run r) {
        if (!WebViewFeature.isFeatureSupported(WebViewFeature.WEB_MESSAGE_LISTENER)) {
            r.fail("WEB_MESSAGE_LISTENER is not supported");
            return;
        }
        WebView w = r.web();
        AtomicReference<String> heard = new AtomicReference<>();
        WebViewCompat.addWebMessageListener(w, "probeBridge", Collections.singleton(Run.ORIGIN),
                (view, message, origin, main, reply) -> {
                    heard.set(message.getData() + " " + origin + " " + main);
                    reply.postMessage("pong:" + message.getData());
                });
        w.loadUrl(INDEX);
        r.finished(INDEX, () -> r.eval(w, "probeBridge.onmessage = function (e) { window.__reply = e.data; };"
                + " probeBridge.postMessage('ping'); 1", ignored -> r.until(() -> heard.get() != null, 5000,
                        "the listener's message", () -> r.untilPage(w, "window.__reply === 'pong:ping'", 5000,
                                "the reply in the page", () -> r.check(("ping " + Run.ORIGIN + " true")
                                        .equals(heard.get()), "heard " + heard.get())))));
    }

    static void messageChannel(Run r) {
        WebView w = r.web();
        w.loadUrl(INDEX);
        List<String> heard = Collections.synchronizedList(new ArrayList<>());
        r.finished(INDEX, () -> r.eval(w, "window.onmessage = function (e) { var port = e.ports[0];"
                + " port.onmessage = function (m) { port.postMessage('echo:' + m.data); };"
                + " port.postMessage('ready:' + e.data); }; 1", ignored -> {
                    WebMessagePort[] ports = w.createWebMessageChannel();
                    ports[0].setWebMessageCallback(new WebMessagePort.WebMessageCallback() {
                        @Override
                        public void onMessage(WebMessagePort port, WebMessage message) {
                            heard.add(message.getData());
                        }
                    });
                    w.postWebMessage(new WebMessage("hello", new WebMessagePort[] {ports[1]}), Uri.parse("*"));
                    r.until(() -> heard.contains("ready:hello"), 5000, "ready:hello", () -> {
                        ports[0].postMessage(new WebMessage("x"));
                        r.until(() -> heard.contains("echo:x"), 5000, "echo:x", () -> r.pass(heard.toString()));
                    });
                }));
    }

    static void console(Run r) {
        WebView w = r.web();
        w.loadUrl(INDEX);
        r.finished(INDEX, () -> r.eval(w, "console.warn('probe-console-42'); 1", ignored -> r.until(
                () -> r.first("console WARNING") != null && r.first("console WARNING").endsWith("probe-console-42"),
                5000, "onConsoleMessage", () -> r.pass(r.first("console WARNING")))));
    }

    static void httpError(Run r) {
        WebView w = r.web();
        String url = Run.ORIGIN + "/status/404";
        w.loadUrl(url);
        r.until(() -> r.has("httperror 404 " + url + " main"), 10000, "onReceivedHttpError 404",
                () -> r.pass("404 main"));
    }

    static void loadError(Run r) {
        WebView w = r.web();
        String url = "https://nonexistent.invalid/";
        w.loadUrl(url);
        r.until(() -> r.hasPrefix("error "), 20000, "onReceivedError", () -> {
            String error = r.first("error ");
            r.check(error.equals("error " + android.webkit.WebViewClient.ERROR_HOST_LOOKUP + " " + url), error);
        });
    }

    static void scroll(Run r) {
        WebView w = r.web();
        List<Integer> scrolls = Collections.synchronizedList(new ArrayList<>());
        w.setOnScrollChangeListener((v, x, y, oldX, oldY) -> scrolls.add(y));
        w.loadUrl(TALL);
        r.finished(TALL, () -> r.after(1000, () -> {
            w.scrollTo(0, 600);
            r.untilPage(w, "window.scrollY > 0", 5000, "the page scrolled by scrollTo", () -> {
                int listened = scrolls.size();
                r.eval(w, "window.scrollTo(0, 2000); 1", ignored -> r.until(() -> scrolls.size() > listened
                        && w.getScrollY() > 600, 5000, "onScrollChanged of the page's scroll", () ->
                        r.check(w.canScrollVertically(1) && w.canScrollVertically(-1),
                                "getScrollY " + w.getScrollY() + ", content height " + w.getContentHeight())));
            });
        }));
    }

    static void find(Run r) {
        WebView w = r.web();
        AtomicReference<String> found = new AtomicReference<>();
        w.setFindListener((active, count, done) -> {
            if (done) found.set(active + "/" + count);
        });
        w.loadUrl(TALL);
        r.finished(TALL, () -> {
            w.findAllAsync("needle");
            r.until(() -> found.get() != null, 5000, "the find result", () -> {
                w.clearMatches();
                r.check(found.get().endsWith("/3"), "found " + found.get());
            });
        });
    }

    static void windows(Run r) {
        WebView w = r.web();
        w.getSettings().setSupportMultipleWindows(true);
        w.getSettings().setJavaScriptCanOpenWindowsAutomatically(true);
        w.loadUrl(INDEX);
        r.finished(INDEX, () -> r.eval(w, "window.__child = window.open('page2.html'); 1", ignored ->
                r.until(() -> r.window != null, 5000, "onCreateWindow", () -> r.finished(PAGE2, () ->
                        r.eval(r.window, "window.close(); 1", closed -> r.until(() -> r.hasPrefix("closewindow"),
                                5000, "onCloseWindow", () -> r.check(r.has("closewindow child")
                                        && PAGE2.equals(r.window.getUrl()), r.first("closewindow")
                                        + ", child " + r.window.getUrl())))))));
    }

    static void historyList(Run r) {
        WebView w = r.web();
        w.loadUrl(INDEX);
        r.finished(INDEX, () -> {
            w.loadUrl(PAGE2);
            r.finished(PAGE2, () -> {
                w.loadUrl(PAGE3);
                r.finished(PAGE3, () -> r.after(300, () -> {
                    WebBackForwardList list = w.copyBackForwardList();
                    String described = list.getSize() + " " + list.getCurrentIndex() + " "
                            + (list.getCurrentItem() == null ? "" : list.getCurrentItem().getTitle());
                    r.check(list.getSize() == 3 && list.getCurrentIndex() == 2
                            && INDEX.equals(list.getItemAtIndex(0).getUrl())
                            && "Page 3".equals(list.getCurrentItem().getTitle()), described);
                }));
            });
        });
    }

    static void titleProgress(Run r) {
        WebView w = r.web();
        w.loadUrl(PAGE2);
        r.finished(PAGE2, () -> r.until(() -> r.has("title Page 2") && r.has("progress 100"), 3000,
                "the title and the progress", () -> r.pass("title, progress")));
    }

    static void download(Run r, String path, String mime) {
        WebView w = r.web();
        AtomicReference<String> heard = new AtomicReference<>();
        w.setDownloadListener((url, agent, disposition, type, length) -> heard.set(url + " " + type + " "
                + disposition));
        w.loadUrl(INDEX);
        r.finished(INDEX, () -> r.eval(w, "location.href = '" + path + "'; 1", ignored -> r.until(
                () -> heard.get() != null, 10000, "onDownloadStart", () -> r.check(heard.get().startsWith(
                        Run.ORIGIN + "/" + path + " " + mime), heard.get()))));
    }

    static void downloadAnchor(Run r) {
        WebView w = r.web();
        AtomicReference<String> heard = new AtomicReference<>();
        w.setDownloadListener((url, agent, disposition, type, length) -> heard.set(url + " " + disposition));
        w.loadUrl(INDEX);
        r.finished(INDEX, () -> r.eval(w, "var a = document.createElement('a'); a.href = 'page3.html';"
                + " a.download = 'saved.html'; document.body.appendChild(a); a.click(); 1", ignored -> r.until(
                () -> heard.get() != null, 10000, "onDownloadStart", () -> r.check(heard.get().startsWith(PAGE3),
                        heard.get()))));
    }

    static void postUrl(Run r) {
        WebView w = r.web();
        String url = "https://httpbin.org/post";
        w.postUrl(url, "probe=1".getBytes());
        r.finished(url, () -> r.eval(w, "document.body.innerText", body -> r.check(Run.unquote(body)
                .contains("\"probe\": \"1\""), body.length() > 200 ? body.substring(0, 200) : body)));
    }

    static void httpAuth(Run r) {
        WebView w = r.web();
        String url = "https://httpbin.org/basic-auth/user/passwd";
        w.loadUrl(url);
        r.until(() -> r.hasPrefix("auth httpbin.org"), 20000, "onReceivedHttpAuthRequest", () -> r.finished(url,
                () -> r.eval(w, "document.body.innerText", body -> r.check(Run.unquote(body)
                        .contains("\"authenticated\": true"), body))));
    }

    static void sslError(Run r) {
        WebView w = r.web();
        String url = "https://self-signed.badssl.com/";
        w.loadUrl(url);
        r.until(() -> r.hasPrefix("ssl "), 20000, "onReceivedSslError", () -> r.finished(url,
                () -> r.pass(r.first("ssl ") + ", and the refused page finished")));
    }

    /** The same in an application that leaves its requests to the network, whose pages load without the proxy. */
    static void sslRefused(Run r) {
        WebView w = r.web();
        List<String> heard = new ArrayList<>();
        w.setWebViewClient(new WebViewClient() {
            @Override
            public void onReceivedSslError(WebView view, SslErrorHandler handler, SslError error) {
                heard.add("ssl");
                super.onReceivedSslError(view, handler, error);
            }

            @Override
            public void onPageFinished(WebView view, String url) {
                heard.add("finished " + url);
            }
        });
        String url = "https://self-signed.badssl.com/";
        r.after(500, () -> w.loadUrl(url));
        // Asked once however many connections the load opened, and asked again when it loads again.
        r.until(() -> heard.contains("finished " + url), 20000, "onPageFinished", () -> r.after(1000, () -> {
            int first = Collections.frequency(heard, "ssl");
            heard.clear();
            w.loadUrl(url);
            r.until(() -> heard.contains("finished " + url), 20000, "onPageFinished again", () -> r.check(
                    first == 1 && Collections.frequency(heard, "ssl") == 1, "asked " + first + ", then heard "
                            + heard));
        }));
    }

    // ---- Questions ----

    static void secureContext(Run r) {
        WebView w = r.web();
        w.loadUrl(INDEX);
        r.finished(INDEX, () -> r.evalJson(w, "{secure: window.isSecureContext, subtle: typeof crypto.subtle,"
                + " cookie: (document.cookie = 'pc=1; path=/', document.cookie.indexOf('pc=1') >= 0),"
                + " secureCookie: (document.cookie = 'sc=1; Secure; path=/', document.cookie.indexOf('sc=1') >= 0)}",
                page -> r.answer("secure=" + page.optBoolean("secure") + " subtle=" + page.optString("subtle")
                        + " cookie=" + page.optBoolean("cookie") + " securecookie=" + page.optBoolean("secureCookie"))));
    }

    static void serviceWorkers(Run r) {
        WebView w = r.web();
        w.loadUrl(INDEX);
        r.finished(INDEX, () -> r.eval(w, "window.__sw = 'pending'; if (!('serviceWorker' in navigator)) {"
                + " window.__sw = 'unavailable'; } else { navigator.serviceWorker.register('sw.js').then("
                + "function () { window.__sw = 'registered'; }, function (e) { window.__sw = 'refused:' + e.name; }); }"
                + " 1", ignored -> r.untilPage(w, "window.__sw !== 'pending'", 10000, "the registration", () ->
                        r.eval(w, "window.__sw", value -> r.answer("index=" + Run.unquote(value))))));
    }

    /** A Tauri application: its origin served by the client and its commands through a JavaScript interface. */
    public static final class Ipc {
        private final Run mRun;
        private final WebView mView;

        Ipc(Run run, WebView view) {
            mRun = run;
            mView = view;
        }

        @JavascriptInterface
        public void postMessage(String message) {
            mRun.activity.main.post(() -> {
                try {
                    JSONObject call = new JSONObject(message);
                    mView.evaluateJavascript("window.__tauriResolve(" + call.getInt("id") + ", 'Hello, "
                            + call.getString("name") + "')", null);
                } catch (org.json.JSONException e) {
                    mRun.fail("the page's message " + message);
                }
            });
        }
    }

    static void tauri(Run r) {
        WebView w = r.web();
        w.addJavascriptInterface(new Ipc(r, w), "ipc");
        w.loadUrl(INDEX);
        r.finished(INDEX, () -> r.eval(w, "window.__pending = {}; window.__tauriResolve = function (id, value) {"
                + " window.__pending[id](value); };"
                + " new Promise(function (resolve) { window.__pending[1] = resolve;"
                + " ipc.postMessage(JSON.stringify({id: 1, cmd: 'greet', name: 'probe'})); })"
                + ".then(function (value) { window.__ipc = value; });"
                + " fetch('api/data.json').then(function (response) { return response.json(); })"
                + ".then(function (data) { window.__fetch = data.method; }, function (e) { window.__fetch = 'failed'; });"
                + " 1", ignored -> r.untilPage(w, "window.__ipc && window.__fetch", 10000, "the command's result",
                        () -> r.evalJson(w, "{ipc: window.__ipc, fetch: window.__fetch}", page -> r.answer("ipc="
                                + page.optString("ipc") + " fetch=" + page.optString("fetch"))))));
    }

    // ---- New ----

    static void features(Run r) {
        Set<String> named = providerFeatures();
        List<String> missing = new ArrayList<>();
        for (String feature : FEATURES) if (!named.contains(feature)) missing.add(feature);
        List<String> wrong = new ArrayList<>();
        for (String feature : NOT_CLAIMED) if (named.contains(feature)) wrong.add(feature);
        List<String> sorted = new ArrayList<>(named);
        Collections.sort(sorted);
        r.answer = String.join(",", sorted);
        r.check(missing.isEmpty() && wrong.isEmpty(), "missing " + missing + ", wrongly claimed " + wrong);
    }

    static void serviceWorkerSettings(Run r) {
        ServiceWorkerController controller = ServiceWorkerController.getInstance();
        ServiceWorkerWebSettings settings = controller.getServiceWorkerWebSettings();
        if (settings == null) {
            r.fail("getServiceWorkerWebSettings answered null");
            return;
        }
        settings.setCacheMode(WebSettings.LOAD_NO_CACHE);
        settings.setAllowContentAccess(false);
        settings.setAllowFileAccess(true);
        settings.setBlockNetworkLoads(true);
        boolean kept = settings.getCacheMode() == WebSettings.LOAD_NO_CACHE && !settings.getAllowContentAccess()
                && settings.getAllowFileAccess() && settings.getBlockNetworkLoads();
        settings.setCacheMode(WebSettings.LOAD_DEFAULT);
        settings.setAllowContentAccess(true);
        settings.setAllowFileAccess(false);
        settings.setBlockNetworkLoads(false);
        controller.setServiceWorkerClient(new ServiceWorkerClient());
        controller.setServiceWorkerClient(null);
        r.check(kept, "the settings kept what was set: " + kept);
    }

    /**
     * A site whose storage WebKit lists: it lists data by registrable domain, so neither the probe's own origins
     * nor a .local name have a record.
     */
    static final String STORAGE_ORIGIN = "https://storage.example.org";

    /** A page of STORAGE_ORIGIN that stores a value in localStorage, then `then` with the WebView. */
    private static void storePage(Run r, java.util.function.Consumer<WebView> then) {
        WebView w = r.web();
        w.getSettings().setDomStorageEnabled(true);
        w.loadDataWithBaseURL(STORAGE_ORIGIN + "/", "<html><body><script>localStorage.setItem('k', 'v');</script></body></html>",
                "text/html", "utf-8", null);
        r.until(() -> r.hasPrefix("finished "), "onPageFinished", () -> r.eval(w, "localStorage.getItem('k')",
                value -> {
                    if (!"\"v\"".equals(value)) {
                        r.fail("localStorage did not keep the value: " + value);
                        return;
                    }
                    // WebKit lists stored data once its storage has written it.
                    r.after(2500, () -> then.accept(w));
                }));
    }

    /** Reloads the stored page and checks that localStorage is empty. */
    private static void storageGone(Run r, WebView w, String detail) {
        w.loadDataWithBaseURL(STORAGE_ORIGIN + "/", "<html><body>again</body></html>", "text/html", "utf-8", null);
        r.until(() -> r.countPrefix("finished ") >= 2, "the second onPageFinished",
                () -> r.untilPage(w, "localStorage.getItem('k') === null", 5000, "an empty localStorage",
                        () -> r.pass(detail)));
    }

    static void webStorage(Run r) {
        storePage(r, w -> WebStorage.getInstance().getOrigins(origins -> {
            Map<?, ?> map = origins == null ? Collections.emptyMap() : (Map<?, ?>) origins;
            String listed = String.valueOf(map.keySet());
            // WebKit lists the site, the registrable domain.
            if (!listed.contains("https://example.org")) {
                r.fail("getOrigins listed " + listed);
                return;
            }
            WebStorage.getInstance().deleteAllData();
            r.after(500, () -> storageGone(r, w, "listed " + listed));
        }));
    }

    static void webStorageOrigin(Run r) {
        storePage(r, w -> {
            WebStorage.getInstance().deleteOrigin(STORAGE_ORIGIN);
            r.after(500, () -> storageGone(r, w, "deleteOrigin"));
        });
    }

    static void httpAuthDatabase(Run r) {
        WebViewDatabase database = WebViewDatabase.getInstance(r.activity);
        database.clearHttpAuthUsernamePassword();
        database.setHttpAuthUsernamePassword("auth.example", "realm", "user", "secret");
        String[] kept = database.getHttpAuthUsernamePassword("auth.example", "realm");
        boolean has = database.hasHttpAuthUsernamePassword();
        database.clearHttpAuthUsernamePassword();
        r.check(kept != null && kept.length == 2 && "user".equals(kept[0]) && "secret".equals(kept[1]) && has
                && !database.hasHttpAuthUsernamePassword(), "kept " + Arrays.toString(kept) + ", has " + has);
    }

    static void visitedHistory(Run r) {
        WebView w = r.web();
        w.loadUrl(INDEX);
        String pushed = Run.ORIGIN + "/pushed.html";
        r.finished(INDEX, () -> r.until(() -> r.has("visited " + INDEX), 3000, "doUpdateVisitedHistory of the load",
                () -> r.eval(w, "history.pushState({}, '', 'pushed.html'); 1", ignored -> r.until(
                        () -> r.has("visited " + pushed), 3000, "doUpdateVisitedHistory of pushState", () -> r.eval(w,
                                "location.hash = 'h'; 1", hashed -> r.until(() -> r.has("visited " + pushed + "#h"),
                                        3000, "doUpdateVisitedHistory of a fragment", () -> {
                                            w.reload();
                                            r.until(() -> r.hasPrefix("visited " + pushed + "#h reload"), 10000,
                                                    "doUpdateVisitedHistory of a reload", () -> r.pass("load, "
                                                            + "pushState, fragment, reload"));
                                        }))))));
    }

    /**
     * A navigation to a fragment ends with onPageFinished and has no onPageStarted, which is how a sign-in page
     * says it is done; pushState to another URL has neither. The page's title and URL are the new ones by then.
     */
    static void finishedFragment(Run r) {
        WebView w = r.web();
        w.loadUrl(INDEX);
        String pushed = Run.ORIGIN + "/pushed.html";
        r.finished(INDEX, () -> r.eval(w, "location.href = location.href + '#close'; 1", ignored -> r.until(
                () -> r.has("finished " + INDEX + "#close"), 3000, "onPageFinished of a fragment", () -> {
                    boolean shown = (INDEX + "#close").equals(w.getUrl());
                    r.eval(w, "history.pushState({}, '', 'pushed.html'); 1", more -> r.until(
                            () -> r.has("visited " + pushed), 3000, "doUpdateVisitedHistory of pushState",
                            () -> r.after(500, () -> r.check(shown && !r.has("started " + INDEX + "#close")
                                    && !r.has("finished " + pushed), "getUrl was the fragment's: " + shown
                                    + ", onPageStarted: " + r.has("started " + INDEX + "#close")
                                    + ", onPageFinished of pushState: " + r.has("finished " + pushed)))));
                })));
    }

    /**
     * A load that fails starts and finishes as any other, with onReceivedError between: applications take their
     * progress away in onPageFinished. Nothing listens on the address.
     */
    static void finishedError(Run r) {
        WebView w = r.web();
        String url = "http://127.0.0.1:59871/";
        w.loadUrl(url);
        r.finished(url, () -> {
            int started;
            int error;
            int finished;
            synchronized (r.events) {
                started = r.events.indexOf("started " + url);
                error = r.events.indexOf("error " + WebViewClient.ERROR_CONNECT + " " + url);
                finished = r.events.indexOf("finished " + url);
            }
            r.check(started >= 0 && started < error && error < finished, "started " + started + ", error " + error
                    + ", finished " + finished);
        });
    }

    // ---- Touches a program makes, which have no finger on the device ----

    private static final String TOUCH = Run.ORIGIN + "/touch.html";

    /** One touch along `points` (x, y in the page's CSS pixels), `ms` in all, then `then`. */
    private static void touch(Run r, WebView w, int ms, Runnable then, double... points) {
        r.eval(w, "innerWidth", width -> {
            float scale = (float) (w.getWidth() / Double.parseDouble(width));
            int last = points.length / 2 - 1;
            long down = SystemClock.uptimeMillis();
            for (int i = 0; i <= last; i++) {
                float x = (float) points[2 * i] * scale;
                float y = (float) points[2 * i + 1] * scale;
                int action = i == 0 ? MotionEvent.ACTION_DOWN : MotionEvent.ACTION_MOVE;
                r.after(last == 0 ? 0 : (long) ms * i / last, () -> send(w, down, action, x, y));
                if (i == last) r.after(ms + 5, () -> { send(w, down, MotionEvent.ACTION_UP, x, y); then.run(); });
            }
        });
    }

    private static void send(WebView w, long down, int action, float x, float y) {
        MotionEvent event = MotionEvent.obtain(down, SystemClock.uptimeMillis(), action, x, y, 0);
        w.dispatchTouchEvent(event);
        event.recycle();
    }

    /** Taps the middle of the element `id`. */
    private static void tap(Run r, WebView w, String id, Runnable then) {
        r.evalJson(w, "(function (b) { return {x: b.left + b.width / 2, y: b.top + b.height / 2}; })("
                + "document.getElementById('" + id + "').getBoundingClientRect())", at -> touch(r, w, 40,
                        () -> r.after(250, then), at.optDouble("x"), at.optDouble("y")));
    }

    /** A swipe of 200 CSS pixels up from the middle of the element `id`, in ten steps. */
    private static void swipe(Run r, WebView w, String id, Runnable then) {
        r.evalJson(w, "(function (b) { return {x: b.left + b.width / 2, y: b.top + b.height / 2}; })("
                + "document.getElementById('" + id + "').getBoundingClientRect())", at -> {
                    double[] points = new double[22];
                    for (int i = 0; i <= 10; i++) {
                        points[2 * i] = at.optDouble("x") + i;
                        points[2 * i + 1] = at.optDouble("y") - 20 * i;
                    }
                    touch(r, w, 160, () -> r.after(1500, then), points);
                });
    }

    /** A program's taps click, check, follow a link, focus, and open a file input as a person's do. */
    static void touchTap(Run r) {
        WebView w = r.web();
        w.loadUrl(TOUCH);
        r.finished(TOUCH, () -> tap(r, w, "button", () -> tap(r, w, "check", () -> tap(r, w, "link",
                () -> tap(r, w, "text", () -> r.eval(w, "document.activeElement.id", focused -> tap(r, w, "file",
                        () -> r.evalJson(w, "{clicks: got.clicks, order: got.order, hash: location.hash,"
                                + " checked: document.getElementById('check').checked}", page -> r.check(
                                page.optInt("clicks") == 1 && page.optBoolean("checked")
                                        && "#went".equals(page.optString("hash")) && "\"text\"".equals(focused)
                                        && page.optString("order").equals("pointerdown touchstart pointerup touchend "
                                                + "mousedown mouseup click ") && r.hasPrefix("filechooser "),
                                "page " + page + ", focus " + focused + ", file chooser "
                                        + r.hasPrefix("filechooser "))))))))));
    }

    /** A program's swipe scrolls what is under it, glides on, and leaves a drag to the page that takes it. */
    static void touchScroll(Run r) {
        WebView w = r.web();
        w.loadUrl(TOUCH);
        r.finished(TOUCH, () -> swipe(r, w, "pad", () -> r.evalJson(w, "{drags: got.drags, captured: !!got.captured,"
                + " y: Math.round(scrollY)}", pad -> swipe(r, w, "list", () -> r.evalJson(w, "{list: Math.round("
                + "document.getElementById('list').scrollTop), y: Math.round(scrollY)}", list -> swipe(r, w, "text",
                () -> r.evalJson(w, "{y: Math.round(scrollY), focus: document.activeElement.id}", page -> r.check(
                        pad.optInt("drags") >= 9 && pad.optBoolean("captured") && pad.optInt("y") == 0
                                && list.optInt("list") > 210 && list.optInt("y") == 0 && page.optInt("y") > 210
                                && !"text".equals(page.optString("focus")),
                        "pad " + pad + ", list " + list + ", page " + page))))))));
    }

    /** A program's long press is the application's long click, with what it is on. */
    static void touchPress(Run r) {
        WebView w = r.web();
        AtomicReference<WebView.HitTestResult> hit = new AtomicReference<>();
        w.setOnLongClickListener(view -> {
            hit.set(w.getHitTestResult());
            return true;
        });
        w.loadUrl(TOUCH);
        r.finished(TOUCH, () -> r.evalJson(w, "(function (b) { return {x: b.left + b.width / 2, y: b.top + b.height"
                + " / 2}; })(document.getElementById('link').getBoundingClientRect())", at -> touch(r, w, 900,
                () -> r.after(300, () -> r.eval(w, "location.hash", hash -> r.check(hit.get() != null
                        && hit.get().getType() == WebView.HitTestResult.SRC_ANCHOR_TYPE
                        && (TOUCH + "#went").equals(hit.get().getExtra()) && "\"\"".equals(hash), "long click "
                        + (hit.get() == null ? "none" : hit.get().getType() + " " + hit.get().getExtra())
                        + ", hash " + hash))), at.optDouble("x"), at.optDouble("y"))));
    }

    /**
     * A framed page of another site has its cookies only in a view that accepts them
     * (setAcceptThirdPartyCookies), from the next load on.
     */
    static void framedCookie(Run r) {
        WebView w = r.web();
        CookieManager cookies = CookieManager.getInstance();
        cookies.setCookie(Run.ORIGIN + "/", "framed=1; Secure; SameSite=None; Path=/");
        framed(r, w, "/one.html", before -> {
            cookies.setAcceptThirdPartyCookies(w, true);
            framed(r, w, "/two.html", allowed -> {
                cookies.setAcceptThirdPartyCookies(w, false);
                framed(r, w, "/three.html", after -> r.check("\"cookies []\"".equals(before)
                        && allowed.contains("framed=1") && "\"cookies []\"".equals(after), "by default " + before
                        + ", accepted " + allowed + ", no longer " + after));
            });
        });
    }

    private static void framed(Run r, WebView w, String path, Consumer<String> heard) {
        String page = Run.DATA_ORIGIN + path;
        w.loadDataWithBaseURL(page, "<title>Framing</title><script>var heard = ''; onmessage = function (e) {"
                + " heard = e.data; };</script><iframe src='" + Run.ORIGIN + "/framed.html'></iframe>", "text/html",
                "utf-8", null);
        r.finished(page, () -> r.after(1000, () -> r.eval(w, "heard", heard::accept)));
    }

    /** A cookie the page set just before it said it is done is there to read in that onPageFinished. */
    static void finishedCookie(Run r) {
        WebView w = r.web();
        CookieManager cookies = CookieManager.getInstance();
        cookies.setAcceptCookie(true);
        cookies.getCookie(Run.DATA_ORIGIN + "/");
        String[] read = {null};
        w.setWebViewClient(new WebViewClient() {
            @Override
            public void onPageFinished(WebView view, String url) {
                if (String.valueOf(view.getUrl()).endsWith("#close")) {
                    read[0] = String.valueOf(cookies.getCookie(Run.DATA_ORIGIN + "/"));
                }
            }
        });
        String value = "v" + System.nanoTime();
        w.loadDataWithBaseURL(Run.DATA_ORIGIN + "/", "<html><body>consent<script>setTimeout(function () {"
                + "document.cookie = 'token=" + value + "; path=/'; location.hash = 'close'; }, 700);"
                + "</script></body></html>", "text/html", "utf-8", Run.DATA_ORIGIN + "/");
        r.until(() -> read[0] != null, 5000, "onPageFinished of the fragment",
                () -> r.check(read[0].contains("token=" + value), "getCookie in onPageFinished: " + read[0]));
    }

    static void commitVisible(Run r) {
        WebView w = r.web();
        w.loadUrl(PAGE2);
        r.finished(PAGE2, () -> r.until(() -> r.has("visible " + PAGE2), 3000, "onPageCommitVisible",
                () -> r.check(r.index("started " + PAGE2) < r.index("visible " + PAGE2), "after onPageStarted")));
    }

    static void icons(Run r) {
        WebView w = r.web();
        String url = Run.ORIGIN + "/icons.html";
        w.loadUrl(url);
        r.finished(url, () -> r.until(() -> r.hasPrefix("icon ") && r.hasPrefix("touchicon "), 10000,
                "onReceivedIcon and onReceivedTouchIconUrl", () -> r.check(r.has("icon 32x32")
                        && r.has("touchicon " + Run.ORIGIN + "/touch.png"), r.first("icon ") + ", "
                        + r.first("touchicon "))));
    }

    static void dialogAlert(Run r) {
        if (!asksApplication(r)) return;
        WebView w = r.web();
        w.loadUrl(INDEX);
        r.finished(INDEX, () -> r.eval(w, "alert('a1'); 'after'", value -> r.check("\"after\"".equals(value)
                && r.has("alert a1 " + INDEX), "eval " + value)));
    }

    static void dialogConfirm(Run r) {
        if (!asksApplication(r)) return;
        WebView w = r.web();
        w.loadUrl(INDEX);
        r.finished(INDEX, () -> r.eval(w, "confirm('c1')", yes -> {
            r.dialogs = "cancel";
            r.eval(w, "confirm('c2')", no -> r.check("true".equals(yes) && "false".equals(no)
                    && r.has("confirm c1") && r.has("confirm c2"), "confirm " + yes + ", cancel " + no));
        }));
    }

    static void dialogPrompt(Run r) {
        if (!asksApplication(r)) return;
        WebView w = r.web();
        w.loadUrl(INDEX);
        r.finished(INDEX, () -> r.eval(w, "prompt('p1', 'def')", typed -> {
            r.dialogs = "cancel";
            r.eval(w, "prompt('p2', 'x')", cancelled -> r.check("\"typed\"".equals(typed) && "null".equals(cancelled)
                    && r.has("prompt p1 def"), "typed " + typed + ", cancelled " + cancelled));
        }));
    }

    static void permissionMedia(Run r) {
        if (!asksApplication(r)) return;
        WebView w = r.web();
        r.permissions = "deny";
        w.loadUrl(INDEX);
        r.finished(INDEX, () -> r.eval(w, "window.__gum = 'pending'; navigator.mediaDevices.getUserMedia("
                + "{video: true}).then(function () { window.__gum = 'granted'; }, function (e) {"
                + " window.__gum = e.name; }); 1", ignored -> r.untilPage(w, "window.__gum !== 'pending'", 10000,
                        "getUserMedia's answer", () -> r.eval(w, "window.__gum", result -> {
                            String answer = Run.unquote(result);
                            if (r.hasPrefix("permission ")) {
                                r.check(r.has("permission " + android.webkit.PermissionRequest.RESOURCE_VIDEO_CAPTURE
                                        + " " + Run.ORIGIN + "/") && "NotAllowedError".equals(answer),
                                        r.first("permission ") + ", getUserMedia " + answer);
                            } else if ("NotFoundError".equals(answer) || "NotReadableError".equals(answer)) {
                                r.skip("the device has no camera: getUserMedia " + answer);
                            } else {
                                r.fail("onPermissionRequest was not called; getUserMedia " + answer);
                            }
                        }))));
    }

    static void permissionGeolocation(Run r) {
        if (!asksApplication(r)) return;
        WebView w = r.web();
        w.getSettings().setGeolocationEnabled(true);
        r.geolocation = "deny";
        w.loadDataWithBaseURL(DATA, "<html><body>where</body></html>", "text/html", "utf-8", null);
        r.until(() -> r.hasPrefix("finished "), "onPageFinished", () -> r.eval(w, "window.__geo = 'pending';"
                + " navigator.geolocation.getCurrentPosition(function () { window.__geo = 'position'; },"
                + " function (e) { window.__geo = 'error' + e.code; }); 1", ignored -> r.untilPage(w,
                        "window.__geo !== 'pending'", 15000, "the position's answer", () -> r.eval(w, "window.__geo",
                                result -> r.check(r.has("geolocation " + Run.DATA_ORIGIN + "/")
                                        && "\"error1\"".equals(result), "prompt " + r.first("geolocation ")
                                        + ", page " + result)))));
    }

    /** A playing muted video of a canvas's stream, which a page may play without a gesture. */
    static final String PLAY = "var canvas = document.createElement('canvas'); canvas.width = 64; canvas.height = 64;"
            + " document.body.appendChild(canvas); var g = canvas.getContext('2d'); var n = 0;"
            + " setInterval(function () { g.fillStyle = 'hsl(' + (n++ * 10 % 360) + ',80%,50%)';"
            + " g.fillRect(0, 0, 64, 64); }, 50); var video = document.createElement('video');"
            + " video.muted = true; video.playsInline = true; video.srcObject = canvas.captureStream(20);"
            + " document.body.appendChild(video); window.__video = video; video.play(); 1";

    private static void pausedBy(Run r, Runnable pause, Runnable resume, String what) {
        WebView w = r.web();
        w.loadUrl(INDEX);
        r.finished(INDEX, () -> r.eval(w, PLAY, ignored -> r.untilPage(w, "window.__video && !window.__video.paused",
                5000, "the video playing", () -> {
                    pause.run();
                    r.untilPage(w, "window.__video.paused", 5000, "the video paused by " + what, () -> {
                        resume.run();
                        r.eval(w, "window.__video.play(); 1", played -> r.untilPage(w, "!window.__video.paused",
                                5000, "the video playing again", () -> r.pass(what)));
                    });
                })));
    }

    static void pauseMedia(Run r) {
        pausedBy(r, () -> currentView(r).onPause(), () -> currentView(r).onResume(), "onPause");
    }

    static void pauseTimers(Run r) {
        pausedBy(r, () -> currentView(r).pauseTimers(), () -> currentView(r).resumeTimers(), "pauseTimers");
    }

    private static WebView currentView(Run r) {
        return (WebView) r.activity.root.getChildAt(r.activity.root.getChildCount() - 1);
    }

    static void clearHistory(Run r) {
        WebView w = r.web();
        w.loadUrl(INDEX);
        r.finished(INDEX, () -> {
            w.loadUrl(PAGE2);
            r.finished(PAGE2, () -> {
                w.loadUrl(PAGE3);
                r.finished(PAGE3, () -> r.until(w::canGoBack, 3000, "canGoBack before clearHistory", () -> {
                    w.clearHistory();
                    r.until(() -> !w.canGoBack() && w.copyBackForwardList().getSize() == 1, 3000,
                            "an empty back list", () -> {
                                w.loadUrl(INDEX);
                                r.finished(INDEX, 2, () -> r.until(w::canGoBack, 3000, "canGoBack after a load",
                                        () -> {
                                            w.goBack();
                                            r.finished(PAGE3, 2, () -> r.until(() -> !w.canGoBack(), 3000,
                                                    "the floor of the back list", () -> r.pass(
                                                            w.copyBackForwardList().getSize() + " pages")));
                                        }));
                            });
                }));
            });
        });
    }

    static void clearCache(Run r) {
        WebView w = r.web();
        w.loadUrl(INDEX);
        r.finished(INDEX, () -> {
            w.clearCache(true);
            w.reload();
            r.finished(INDEX, 2, () -> r.pass("cleared and reloaded"));
        });
    }

    static void zoom(Run r) {
        WebView w = r.web();
        w.loadUrl(TALL);
        r.finished(TALL, () -> r.after(1000, () -> {
            int before = r.countPrefix("scale ");
            float scale = w.getScale();
            w.zoomBy(2.0f);
            r.after(2000, () -> r.eval(w, "window.visualViewport.scale", page -> {
                if (r.countPrefix("scale ") <= before) {
                    r.fail("no onScaleChanged of zoomBy; the page's scale " + page + ", getScale " + scale + " then "
                            + w.getScale());
                    return;
                }
                boolean out = w.zoomOut();
                r.check(out && w.getScale() > scale, "zoomOut " + out + ", page " + page + ", getScale " + scale
                        + " then " + w.getScale());
            }));
        }));
    }

    static void fling(Run r) {
        WebView w = r.web();
        w.loadUrl(TALL);
        r.finished(TALL, () -> r.after(1000, () -> {
            w.flingScroll(0, 4000);
            r.until(() -> w.getScrollY() > 0, 5000, "a scroll from flingScroll", () -> r.pass("getScrollY "
                    + w.getScrollY()));
        }));
    }

    static void background(Run r) {
        WebView w = r.web();
        w.setBackgroundColor(Color.rgb(255, 0, 255));
        w.loadDataWithBaseURL(DATA, "<html><body style='background: transparent'>background</body></html>",
                "text/html", "utf-8", null);
        r.until(() -> r.hasPrefix("finished "), "onPageFinished", () -> r.after(1500, () ->
                r.pass("set; the device shows magenta under the page")));
    }

    static void debugging(Run r) {
        WebView.setWebContentsDebuggingEnabled(true);
        WebView w = r.web();
        w.loadUrl(INDEX);
        r.finished(INDEX, () -> {
            WebView.setWebContentsDebuggingEnabled(false);
            r.pass("set; Safari's Web Inspector lists the page while it is on");
        });
    }

    static void favicon(Run r) {
        WebView w = r.web();
        String url = Run.ORIGIN + "/icons.html";
        w.loadUrl(url);
        r.finished(url, () -> r.until(() -> w.getFavicon() != null, 10000, "getFavicon", () -> r.pass(
                w.getFavicon().getWidth() + "x" + w.getFavicon().getHeight())));
    }

    static void cookieInfo(Run r) {
        if (!WebViewFeature.isFeatureSupported(WebViewFeature.GET_COOKIE_INFO)) {
            r.fail("GET_COOKIE_INFO is not supported");
            return;
        }
        CookieManager cookies = CookieManager.getInstance();
        cookies.setCookie(Run.DATA_ORIGIN + "/", "info=1; Path=/; Secure; HttpOnly", set -> r.until(
                () -> !CookieManagerCompat.getCookieInfo(cookies, Run.DATA_ORIGIN + "/").isEmpty(), 5000,
                "getCookieInfo", () -> {
                    List<String> info = CookieManagerCompat.getCookieInfo(cookies, Run.DATA_ORIGIN + "/");
                    String line = "";
                    for (String entry : info) if (entry.startsWith("info=1")) line = entry;
                    String lower = line.toLowerCase(java.util.Locale.ROOT);
                    cookies.removeAllCookies(null);
                    r.check(lower.contains("path=/") && lower.contains("secure") && lower.contains("httponly"),
                            String.valueOf(info));
                }));
    }

    static void muteAudio(Run r) {
        if (!WebViewFeature.isFeatureSupported(WebViewFeature.MUTE_AUDIO)) {
            r.fail("MUTE_AUDIO is not supported");
            return;
        }
        WebView w = r.web();
        w.loadUrl(INDEX);
        r.finished(INDEX, () -> r.eval(w, "var a = document.createElement('audio'); document.body.appendChild(a);"
                + " window.__audio = a; 1", ignored -> {
                    WebViewCompat.setAudioMuted(w, true);
                    r.untilPage(w, "window.__audio.muted", 5000, "a muted element", () -> {
                        boolean muted = WebViewCompat.isAudioMuted(w);
                        WebViewCompat.setAudioMuted(w, false);
                        r.untilPage(w, "!window.__audio.muted", 5000, "an element no longer muted",
                                () -> r.check(muted && !WebViewCompat.isAudioMuted(w), "isAudioMuted " + muted));
                    });
                }));
    }

    static void profile(Run r) {
        if (!WebViewFeature.isFeatureSupported(WebViewFeature.MULTI_PROFILE)) {
            r.skip("MULTI_PROFILE is not supported");
            return;
        }
        ProfileStore store = ProfileStore.getInstance();
        store.getOrCreateProfile("probe");
        CookieManager.getInstance().setCookie(Run.DATA_ORIGIN + "/", "profile=default; path=/", set -> {
            WebView w = r.web();
            WebViewCompat.setProfile(w, "probe");
            w.loadDataWithBaseURL(DATA, "<html><body>profile</body></html>", "text/html", "utf-8", null);
            r.until(() -> r.hasPrefix("finished "), "onPageFinished", () -> r.eval(w, "document.cookie", seen -> {
                boolean listed = store.getAllProfileNames().contains("probe");
                CookieManager.getInstance().removeAllCookies(null);
                r.check(!seen.contains("profile=default") && listed && "probe".equals(
                        WebViewCompat.getProfile(w).getName()), "cookies in the profile " + seen + ", listed "
                        + listed);
            }));
        });
    }

    static void arrayBuffer(Run r) {
        if (!WebViewFeature.isFeatureSupported(WebViewFeature.WEB_MESSAGE_ARRAY_BUFFER)) {
            r.skip("WEB_MESSAGE_ARRAY_BUFFER is not supported");
            return;
        }
        WebView w = r.web();
        AtomicReference<String> heard = new AtomicReference<>();
        WebViewCompat.addWebMessageListener(w, "probeBytes", Collections.singleton("*"),
                (view, message, origin, main, reply) -> {
                    if (message.getType() != WebMessageCompat.TYPE_ARRAY_BUFFER) {
                        heard.set("type " + message.getType());
                        return;
                    }
                    heard.set(Arrays.toString(message.getArrayBuffer()));
                    reply.postMessage(new byte[] {9, 8, 7, 6});
                });
        w.loadUrl(INDEX);
        r.finished(INDEX, () -> r.eval(w, "probeBytes.onmessage = function (e) { window.__bytes ="
                + " Array.from(new Uint8Array(e.data)).join(','); }; probeBytes.postMessage(new Uint8Array([1, 2, 3])"
                + ".buffer); 1", ignored -> r.until(() -> heard.get() != null, 5000, "the listener's message",
                        () -> r.untilPage(w, "window.__bytes === '9,8,7,6'", 5000, "the bytes in the page",
                                () -> r.check("[1, 2, 3]".equals(heard.get()), heard.get())))));
    }

    static void redirect(Run r) {
        WebView w = r.web();
        w.loadUrl(INDEX);
        String target = "https://example.com/";
        String url = "https://httpbin.org/redirect-to?url=" + Uri.encode(target);
        r.finished(INDEX, () -> r.eval(w, "location.href = '" + url + "'; 1", ignored -> r.until(
                () -> r.hasPrefix("override " + target), 20000, "shouldOverrideUrlLoading of the redirect",
                () -> r.check(r.has("override " + target + " redirect"), r.first("override " + target)))));
    }
}
