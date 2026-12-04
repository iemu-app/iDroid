# Android WebView probe

`AndariumWebViewProbe` runs WebView cases one after another, each with
WebViews of its own that fill its screen: one WebView API or callback with the
result an application expects of Android's WebView, or a question whose answer
it records (a secure context, service workers, a Tauri-style application). It
serves its own pages: `https://tauri.localhost` through
`shouldInterceptRequest`, as WebViewAssetLoader and Tauri do, the base URL of
`loadDataWithBaseURL`, its assets and a content provider. Network cases reach
the Internet and run only when asked for. It carries AndroidX WebKit, as
applications do, for the features that go through it. Verdicts go to
`files/result.json` as they come; read it with `adb exec-out run-as
org.example.andarium.webviewprobe cat files/result.json`. The extras are
documented on the activity, for example `am start -n
org.example.andarium.webviewprobe/.ProbeActivity --es cases
load.intercept,dialog.alert`.
With `--es show quadrants` it runs no case and holds one page of four colours,
for the capture runner (`run_android_capture.py`) to look for in a
screenshot and a screen recording.

The cases need a guest whose WebViews the host shows: iDroid's WebView provider
with a host that offers the `webview` service (Andarium on iOS or in the iOS
Simulator). `tests/integration/android/run_android_webview.py --serial
HOST:PORT --probe-apk APK` installs it with its runtime permissions, runs it and
prints a line per case (`android-webview`). Build the APK without Soong, from an
Android source tree's prebuilts: `build-apk.sh ANDROID_ROOT OUTPUT_DIR` signs it
with the AOSP test key. It is not a product package and is never installed in a
release image.
