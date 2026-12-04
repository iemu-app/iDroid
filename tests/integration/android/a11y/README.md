# Android accessibility probe

`AndariumAccessibilityProbe` shows Android's standard widgets on one screen for
the VoiceOver bridge (Andarium's `GuestAccessibility`, lineage
`protocol/host-services.md` `a11y`): a heading, a button with an action of its
own, a status line that is a live region, a check box, a switch, a seek bar,
an edit text, a button that opens a dialog, a list, and a WebView. Each widget logs what
it was made to do under the tag `A11yProbe`, and every widget has a resource
id the accessibility tree reports. Start it with `am start -n
org.example.andarium.a11yprobe/.ProbeActivity`.

The hosted test `AndariumTests/AccessibilityBridgeGuestTests`
(`ANDARIUM_A11Y_TESTS=1`) installs it from `ANDARIUM_A11Y_PROBE_APK`, turns the
bridge on with `ANDARIUM_ACCESSIBILITY_BRIDGE=1` and checks the display's
elements against it. Build the APK without Soong, from an Android source
tree's prebuilts: `build-apk.sh ANDROID_ROOT OUTPUT_DIR` signs it with the AOSP
test key. It is not a product package and is never installed in a release
image.
