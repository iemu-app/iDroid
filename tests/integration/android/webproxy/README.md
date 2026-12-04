# Android WebView proxy probe

`AndariumWebProxyProbe` is an application whose `WebViewClient` answers some
of its pages' requests itself (`shouldInterceptRequest`), as ad blockers and
offline web applications do. Its client serves `https://probe.idroid.test/`
and that page's script, stylesheet and API answer, refuses a script of a
blocked host and leaves everything else to the network; it then loads a
public page that sets a cookie. The page reports its secure context, its
cookies and a WebSocket to a public echo server, and every request the client
saw and every `onLoadResource` go to `files/result.json` (`adb exec-out run-as
org.example.andarium.webproxyprobe cat files/result.json`).

`tests/integration/android/run_android_webproxy.py` drives it on a running
guest of the iOS application (`--serial`) whose WebView provider answers the
device's proxy (host services capability `webview.proxy`); it needs network
access. Build the APK without Soong, from an Android source tree's prebuilts:
`build-apk.sh ANDROID_ROOT OUTPUT_DIR` signs it with the AOSP test key. It is
not a product package and is never installed in a release image.
