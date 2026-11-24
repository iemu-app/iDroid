# Android biometric probe

`AndariumBiometricProbe` checks the guest's fingerprint sensor, which is the
host's biometrics ([fingerprint sensor](../../../../android/lineage-24/README.md#fingerprint-sensor)),
end to end: it asks BiometricPrompt for strong biometrics with a Keystore AES
key that needs them for every use and is invalidated by a new enrollment, and
encrypts with it, which only an auth token whose MAC KeyMint accepts allows.
Each start logs one line, tag `AndariumBiometricProbe`, `result=<outcome>`:
`encrypted 21`, `error <code> <message>`, `negative`, `invalidated` (the
enrolled set changed since the key was made), or `status <code>` when
BiometricManager answers other than success. The extra `mode` set to `status`
reports BiometricManager, alone and with the screen lock, and whether the device
is secure; `reset` makes a new key first; `credential` uses a key that strong
biometrics or the screen lock authorize, which binds to the user's secure ID.

`build-apk.sh ANDROID_ROOT OUTPUT_DIR` builds and signs it with the AOSP test
key from the SDK tools in an Android source tree's prebuilts, with no Soong run.
It is not a product package; the target-files verifier refuses it in a release
image.

In the iOS Simulator, enroll Face ID and answer the prompt with a matching or
a non-matching face (Features > Face ID).
