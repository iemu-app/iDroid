# Android Camera2 scanner probe

`AndariumCamera2Probe` is a foreground application that uses a camera the way
a QR code scanner does, through Camera2: a preview in a view that covers part
of the screen (a `TextureView` or a `SurfaceView`) and YUV_420_888 analysis
images from an `ImageReader`, both targets of one repeating request, with a
JPEG output beside them for a still where a step asks for one. It runs a list
of steps on one open camera, each a capture session made while the previous
one streams, and writes what each target received to `files/result.json`; read
it with `adb exec-out run-as org.example.andarium.camera2probe cat
files/result.json`. The extras are documented on the activity, for example
`am start -n org.example.andarium.camera2probe/.ScannerActivity --es steps
'preview+yuv=640x480;preview+yuv=1280x720+jpeg' --ei seconds 6`.

`tests/integration/android/run_android_camera_scanner.py` drives it
(`android-camera-scanner`). Build the APK without Soong, from an Android
source tree's prebuilts: `build-apk.sh ANDROID_ROOT OUTPUT_DIR` signs it with
the AOSP test key. It is not a product package and is never installed in a
release image.
