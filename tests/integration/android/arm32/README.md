# Android 32-bit ARM probes

`AndariumArm32Probe` (`probe/`) is a 32-bit application: its only native
library, `libarm32probe.so`, is armeabi-v7a (Thumb-2, softfp). Its activity
runs five cases in its 32-bit process: `abi` (the process is not 64-bit, the
device lists 32-bit ABIs, the libraries come from `lib/arm`), `jni` (pointer
size, 64-bit arithmetic and floating-point arguments across JNI), `gles` (an
EGL pbuffer, a clear and a shader draw read back with `glReadPixels`),
`vulkan` (an instance, a device and a buffer filled on its queue and read back;
no driver is a failure) and `webview` (a page loaded with
`loadDataWithBaseURL` whose script's value `evaluateJavascript` reads).

`AndariumArm32ExecProbe` (`exec/`) is a 64-bit application whose only native
library, `lib/arm64-v8a/libarm32exec.so`, is `arm32exec`: a static AArch32
program (A32 code, no C library) that makes its system calls itself and prints
one line per check (write, process and thread IDs, uname, both clocks, mmap2,
the 32-bit `getdents` and `getdents64` of `/proc/self`, integer divide, NEON,
Thumb interworking, `set_tls`, `cacheflush`, a signal and its return). Its
activity runs the program from the native library directory. The same program
is built as a plain file to run from `adb shell`.

Both probes log their events as JSON lines (tags `Arm32Probe` and `Arm32Exec`)
carrying the token of the `run` extra, and write `files/result.json`; the
cases of the 32-bit probe can be chosen with the `cases` extra, for example
`am start -n org.example.andarium.arm32probe/.ProbeActivity --es cases jni`.

`tests/integration/android/run_android_arm32.py --serial HOST:PORT --probe-apk
APK --exec-apk APK --exec-binary arm32exec` runs both on a running guest
(`android-arm32`). On an image without 32-bit applications it requires the
32-bit probe's install to be refused with `INSTALL_FAILED_NO_MATCHING_ABIS`;
on one with them, it also requires the secondary zygote to be started for the
probe's first launch, to be its parent, and to stop after the probe ends.
Build the APKs without Soong, from an Android source tree with an NDK sysroot
in its Soong output: `build-apk.sh ANDROID_ROOT OUTPUT_DIR` signs them with the
AOSP test key. They are not product packages and are never installed in a
release image.
