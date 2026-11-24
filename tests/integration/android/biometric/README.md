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
reports BiometricManager alone, and `reset` makes a new key first.

Build this directory as an explicit Soong module in the Android workspace
(`m AndariumBiometricProbe`), with a temporary source copy at
`test/andarium-biometric`. It is not a product package and is never installed
in a release image; after exporting the APK, remove that copy and
`system/app/AndariumBiometricProbe` below the product output before a release
build, which the target-files verifier refuses otherwise.

In the iOS Simulator, enroll Face ID and answer the prompt with a matching or
a non-matching face (Features > Face ID).
