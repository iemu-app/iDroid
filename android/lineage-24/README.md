# LineageOS 24 UML guest producer

This directory owns the standalone LineageOS 24 guest producer for Darwin UML.
LineageOS 24.0 is Android 17: its tree is the AOSP `android-17.0.0_r1` release
with LineageOS's forks of the projects it changes. The exact source identity and
product name live in [`metadata/lineage.env`](metadata/lineage.env). The guest
kernel is not owned here: it is the mainline kernel line built with its Android
overlay, described in
[`../../kernel/mainline-6.18`](../../kernel/mainline-6.18/README.md#android-product).

The producer runs locally on an x86_64 Linux builder. Repository scripts accept
builder-local paths only; transport, machines, accounts, and credentials are
outside this repository.

## Producer boundary

`build/prepare-sources.sh` is the only producer command allowed to use the
network; it pins the Android source and the guest Mesa source. Patching,
builds, verification, image assembly, and publication are offline (a `build/make` topic,
route `p0002`, keeps `lunch` from calling LineageOS's network-reading
`roomservice.py`).

The producer has three independent outputs: the `lineage_andarium` target files
of the configured build variant (with the kernel-less `init_boot` image and no
recovery); one static GPT guest disk containing the boot ramdisk; and a compact
rootfs release installed by Apple consumers. Use the scripts under
`build/` in that order; each script's `--help` is the canonical interface.

The kernel is an input, not an output: the `android-6.18` artifact the Mac
builds with `kernel/mainline-6.18/build/build-kernel.sh --product android` and
publishes with `publish-artifact.py --product android`. The build, the disk
assembly and the release publisher take it with `--kernel-artifact` and verify
it against the tracked mainline source. A release ships its kernel files
unchanged, and updating the artifact never republishes the GPT or invalidates a
guest bundle.

## Source and patch ownership

- `metadata/` pins the Android source: `base-manifest.xml` pins every Repo
  project and `lineage.env` records the snapshot and the product identity.
- `patches/projects.tsv` maps each changed project from its exact base to its
  final tree. The generated series under `patches/projects/` are the only
  maintained modifications to upstream projects; a route (`pNNNN`) is one
  project's series.
- `overlay/` owns the complete `device/kernarium/andarium` product tree and is
  synchronized as one verified unit.
- `third_party/mesa-venus/` and `third_party/meson2hermetic/` pin the guest
  Mesa source and the Soong-port converter, each with its own series.
- `tools/` holds the regenerators, verifiers and release tools; `support/`
  holds the tracked disk, release and instance policies.

Every series uses the shared [`scripts/patch_series.py`](../../scripts/patch_series.py)
format and is identified by the tree it produces: replay applies it to the
pinned base and requires the final tree recorded in `projects.tsv` or the owning
`metadata.env`. Never edit generated patch files; amend clean Git topic branches
and run the matching regenerator under `tools/`.

## Android product

The product is `lineage_andarium` (brand and manufacturer iDroid, model
`iDroid Emu`, device `andarium`; lunch target `lineage_andarium-cp2a-user`):
the Cuttlefish base with LineageOS's `common_full_tablet_wifionly` chain on top.
`overlay/lineage_andarium.mk` sets the LineageOS switches and names what the
product leaves out, chiefly the Cuttlefish virtual hardware that has no Darwin
UML implementation. `Build.SOC_MANUFACTURER` and `SOC_MODEL` are `iDroid` and
`UML vCPU`, which joined are the host's name for its virtual CPU.

- **ABIs.** By default 64-bit only: `arm64-v8a`, with one zygote (`zygote64`),
  and an application whose native libraries are all 32-bit does not install.
  When the product sets `UML_ANDROID_MULTILIB` (the iDroid build option
  `ABI_32BIT_APPS`, through `vendor/idroid/config/variables.mk`), the board adds
  the arm second architecture (ARMv8-A, Cortex-A53, softfp) and the Cuttlefish
  topic of route `p0001` the multilib core: the ABIs are `arm64-v8a`,
  `armeabi-v7a` and `armeabi`, in that order (`zygote64_32`). Daemons, HALs and
  the ramdisks stay 64-bit (`IGNORE_PREFER32_ON_DEVICE`); applications, the
  secondary zygote and the libraries they load, Mesa's GLES, EGL and Vulkan
  drivers and the graphics mapper among them, also have 32-bit builds. The
  secondary zygote does not start at boot: `tools/kernarium_zygote_secondary.rc`
  defines it disabled, a oneshot that restarts nothing, init.rc does not start
  it (route `p0045`), and the system server starts it the first time a process
  needs a 32-bit ABI and stops it once no process it forked is left
  (`ro.zygote.secondary_on_demand`, route `p0007`). `build/build-aosp.sh` and
  the target-files verifier hold a build to the configuration its iDroid
  `build-config.txt` records, and with neither the record nor the option a
  build is the 64-bit-only product. The host AOT rewrites A64 code only, and the
  engine runs 32-bit code. The kernel runs 4 KiB pages, as every arm64 guest
  does. ABI support does not lower the minimum installable target SDK; test an
  older APK with `adb install --bypass-low-target-sdk-block`. Route `p0048`
  (bionic) allows the old 32-bit `getdents` system call (ARM 141) in the
  application seccomp policy, which a 32-bit process inherits: the one line of
  the allowlist that Android 17 dropped; nothing else of the policy changes.
- **Applications.** Settings, a home screen, Files, Package Installer and the
  LineageOS WebView. There is no browser, app store or
  install restriction, no microG, and no Google apps, services or closed-source
  Google code; open-source components built from source are allowed and are the
  ones listed here. The two prebuilt files under `root/` ([Root files](#root-files))
  are admitted too: the official Magisk release the pin names, unmodified, and
  the `init_boot` Magisk's own patcher makes from it. Applications that need
  absent hardware or LineageOS cloud services are excluded by name in the
  product makefile, and the build and the verifier assert that list. So are the
  ones the host stands in for: the gallery (Andarium moves the photos and videos
  Android saves to the device's photo library), the PDF and media viewers (the
  device's Quick Look opens what Android views), the calendar, the calculator,
  the backup app (the guest's data lives in the host application's
  container), the keyboard, the camera application ([Camera](#camera)), the SMS
  application, the screen reader and the speech engine
  ([Accessibility](#accessibility)); iDroid's
  host services application carries the host's input method, camera and voices.
  Android's accessibility menu and easter egg are left out too: the platform
  logo screen that Settings' Android version row opens does without the egg.
- **Signature spoofing.** The image ships no Google or microG software, and
  no guest interface names Google's services; Andarium names them only to say
  that they are left out on purpose ([No Google
  apps](../../Andarium/README.md#runtime)). LineageOS's restricted
  spoofing is on in the `user` build as well as in debuggable ones (route
  `p0007`): only `com.google.android.gms` and `com.android.vending`, signed with
  microG's own key and carrying Google's certificate as their `fake-signature`
  meta-data, present that certificate, and nothing else does. It has no
  setting, permission or API.
- **Settings.** Settings is the stock application apart from route `p0009`,
  which removes the pages for hardware the product lacks (the Connected devices
  entry, the Bluetooth developer option, the media output switcher, and the
  hearing, Bluetooth pairing, telephony, biometric and USB pages) and hides the
  Wi-Fi hotspot, wireless display and System update pages and Display's Screen
  timeout (`config_show_screen_timeout`).
- **Hardware not advertised.** Telephony and messaging, NFC, UWB, Thread, face
  biometrics, secure element, USB, Bluetooth and Trusty; the vibrator only on a
  device with haptics ([Haptics](#haptics)) and the cameras only as the host has
  them ([Camera](#camera)). The host's position is declared on every device
  ([Location](#location)). SecureElement is kept but not persistent
  (route `p0024`): nothing starts it at boot, and the first `SEService` client
  that binds it starts it. TelephonyProvider is kept and answers applications'
  SMS and carrier queries with empty results; without TeleService it requests
  `MANAGE_APP_OPS_MODES` itself (route `p0034`), and `config_sms_capable` stays
  false, as LineageOS's Wi-Fi-only tablet overlay sets it.
- **Diagnostics.** A `user` image needs no guest root for diagnostics: the
  host-captured console, UML's mconsole and tracefs at `/sys/kernel/tracing`
  cover them. Only what these cannot reach needs a `userdebug` build with `su`.

### Build variants

`LINEAGE24_BUILD_VARIANT` in `metadata/lineage.env` is `user` or `userdebug`;
lunch, the target-files verifier, the release manifest and the accepted-release
descriptor all follow it. `user` is the default and the only variant that is
signed, published or accepted. It keeps the stock shell privilege boundary: no
`su`, no `adb root`, `ro.debuggable=0`, no permissive SELinux domain, and the
verifier rejects debug-only payload, debuggable applications and the in-tree
test applications. `userdebug` carries `su`, is debuggable, keeps the AOSP test
keys and is never re-signed. Each variant builds in its own output directory and
`build-aosp.sh` refuses the other one ([Release signing](#release-signing)).

### First boot and provisioning

A fresh guest has no setup wizard: the iOS host sets its language, appearance,
text size and time zone, so LineageOS Setup Wizard is excluded. AOSP's
Provision takes its place and provisions the guest without UI when user 0 first
unlocks (both settings 1, its HOME activity disabled), so every boot goes
straight to the launcher. The verifier requires Provision and refuses the
wizard and its resource overlay. The image has no trade-in mode: its only
boot-time requester, DeviceDiagnostics, is excluded, so adbd stays one process
through a first boot.

A harness that erases a guest may call
[`tools/android_provision.py`](../../tools/android_provision.py) once it has
booted. On this image it waits for Provision and changes nothing; an earlier
release starts a fresh guest in the wizard, and there the helper provisions the
guest over adb the way the wizard's last step does. It changes nothing in the
image.

The home screen is Trebuchet (Launcher3QuickStep), whose taskbar draws the
navigation bar, or a home screen that an overlay of the product puts in its
place (iDroid's), with SystemUI's navigation bar; the verifier takes either.
Settings offers gesture navigation beside three buttons when the home screen
answers gestures: Trebuchet does, and iDroid's does when the service SystemUI
binds for recents declares `app.iemu.idroid.launcher.gestures` (its host
recognises the gestures). The image then carries both navigation mode
overlays, and otherwise the three-button one alone, as the verifier requires.
A fresh guest has three buttons unless the product's `build.prop` names the
gestural overlay in `ro.boot.vendor.overlay.theme` (iDroid's does), which
Android turns on at boot only while no navigation mode is chosen, so a choice
made in Settings stays.
The product declares `android.software.freeform_window_management`, which
Android's desktop windows need; the overlay that puts iDroid's home screen in
place turns them on for large screens (a smallest width of 600 dp or more).
Trebuchet's is one empty page with a dock of Files and Settings: no
widget, no second page and no other item; the app drawer lists the same two. The Launcher3 resource
overlay owns the layouts and the verifier requires them. The launcher reads its
layout once, so a guest created earlier keeps its home screen. An item the
launcher adds by itself, such as a newly installed application, goes on the
first page while it has room, then on the later pages in order (route `p0010`).

### Accessibility

The image has no screen reader and no speech engine of its own. The host's
VoiceOver and its other assistive technologies read and drive Android through
Android's own accessibility tree: iDroid's host services application carries an
accessibility service that exports the tree of every window and performs what
the host asks, and it lists that service in `enabled_accessibility_services`
only while the host asks ([Andarium's VoiceOver](../../Andarium/README.md#runtime)).
Android's text-to-speech service is the host services application's, which
speaks with the host's voices. The product leaves the accessibility menu out,
and the target-files verifier refuses it, TalkBack and a speech engine in the
image.

### Motion sensors

The product installs Android's AIDL multi-HAL service and a motion sub-HAL
(`overlay/sensors/`) advertising an accelerometer and a gyroscope with
continuous delivery and 10 ms minimum periods. Andarium supplies samples only
while an application uses the sensor, on a device that has it. The sub-HAL
accepts a single stream on vsock port 5556 from host CID 2 (no guest-originated
source) and tells the host which sensors are active.
`overlay/sensors/motion_protocol.hpp` and
`Andarium/AndariumCore/Sources/AndariumCore/MotionStream.swift` own the wire
format. Axes match the mounted virtual display, Core Motion acceleration is
multiplied by -9.80665, and events carry the guest's `CLOCK_BOOTTIME` at receipt:
a live input path, not a synchronized recording. Andarium's
[scene policy](../../Andarium/README.md#devices) describes windowed operation.

When the launch passes `androidboot.kernarium.orientation=1`, the sub-HAL also
lists an on-change, non-wake-up `TYPE_DEVICE_ORIENTATION` sensor, and the window
manager follows the host's orientation as a rotation proposal that Android's own
policy (auto-rotate, the foreground application's requested orientation) still
decides on; the sub-HAL gives the framework the host's last orientation when it
enables the sensor, and Android keeps its rotation until the host has said one.
Without the argument the sub-HAL does not list the sensor and Android judges the
accelerometer, as before. The host sends its current
orientation at the start of each connection whose control frames say the guest
has the sensor (`overlay/sensors/motion_protocol.hpp` has the frames).

When the launch passes `androidboot.kernarium.compass=1` (a host with a
magnetometer), the sub-HAL also lists a continuous `TYPE_MAGNETIC_FIELD` sensor
(20 ms to 1 s) fed with the host's field in the device's frame, with the host's
accuracy as the event's status, and says so in a 20-byte "ANC3" control frame;
the framework declares `android.hardware.sensor.compass` from the same property
(the `SystemConfig` topic of route p0007 reads the vendor's `kernarium_compass`
permission directory only then). The property is supplied only by an application
that speaks the 20-byte request, and forcing it for an older application is
unsupported. Without the argument the image lists no magnetometer, declares no
compass and ends the connection on a magnetic field record, as before.

### Haptics

The vibrator exists only on a device with haptics. The host passes
`androidboot.product.hardware.sku=haptics` for one (Android's ODM SKU, which
`Build.ODM_SKU` reports). The ODM manifest of that SKU
(`overlay/vibrator/manifest_haptics.xml`, named by `ODM_MANIFEST_HAPTICS_FILES`
in `overlay/BoardConfig.mk`) is the only place that declares
`android.hardware.vibrator` `IVibrator/default`, and the service's init script
starts it for that SKU alone. Without the SKU nothing is declared or started,
and Android sees no vibrator.

`overlay/vibrator/` is the vendor AIDL HAL (version 4). It offers amplitude
control, the predefined effects CLICK, DOUBLE_CLICK, TICK, THUD, POP,
HEAVY_CLICK and TEXTURE_TICK, the nine composition primitives (up to 128 per
composition, delays up to 1 s) and completion callbacks; the framework's
intensity settings are applied before the HAL. Envelope (PWLE) effects,
frequency control, audio-coupled haptics, always-on effects and vendor effects
are unsupported and not advertised. The HAL fixes the durations it reports
(`haptics_effects.hpp`) and completes each callback at the declared time whether
or not a host is connected; the host's Core Haptics player decides what fills
them. The HAL listens on vsock port 5557 and accepts only host CID 2; a later
connection replaces an earlier one. It sends each frame without waiting and shuts
a connection down when a frame does not go whole. `overlay/vibrator/haptics_protocol.hpp`
and `Andarium/AndariumCore/Sources/AndariumCore/HapticsProtocol.swift` own the
wire format, which the golden frames in `tests/unit/andarium/fixtures` pin.

### Location

The host's position is the guest's GNSS receiver: `/dev/gnss0`, a Kernarium
Virtio device that the guest kernel registers in Linux's GNSS class
([stream contract](../../darwin/device/gnss/README.md)). Every device declares
`android.hardware.location` and `android.hardware.location.gps` and the vendor
manifest declares `android.hardware.gnss` `IGnss/default` (version 7), with no
SKU: the node exists on every device, and the host reports no fix while it has
no position to give. ueventd gives the node to `gps`.

`overlay/gnss/` is the vendor AIDL HAL. It opens the node at the framework's
`start()`, which powers the receiver on the host, and closes it at `stop()`; it
reads the NMEA epochs and reports a location once for each newer fix, at the
interval `setPositionMode` gave. A location carries the fix's own UTC time and
its age, the ellipsoidal altitude (sea level altitude plus the geoid separation,
or none when either is missing), and the accuracies, speed and bearing only
when the host knew them. The HAL declares no capability, so the framework
schedules fixes slower than every 10 s itself, and it answers every extension a
real receiver offers that this one cannot (satellites, measurements, navigation
messages, batching, geofencing, assistance data, antenna information,
corrections) with `EX_UNSUPPORTED_OPERATION`. The satellite list is always
empty, and nothing the framework injects (time, locations, assistance data) is
used. A fix never sets the clock or the time zone.

A fix the host marked approximate (iOS's reduced accuracy) is reported as a GNSS
fix at least 2000 m uncertain with no altitude, speed or bearing, whatever the
stream carries, and the NMEA sentences an application can listen to are
rewritten to the same. A listener gets nothing of an epoch the host ended with
a no-fix sentence after its position sentences had been taken (the host
withdrew the position half way): none of it was vetted. An application that
holds only the coarse permission gets Android's own coarse location of the fix.

A session holds a system-suspend wakelock from `start()` to `stop()`. A guest
that suspends itself with its display off is woken once an epoch while the
receiver is open, and without the lock it would suspend and wake every second
for as long as a client listens. The lock belongs to the HAL's process, so it
goes with the HAL, and it holds back only Android's own autosuspend.

The HAL never calls the framework from an entry point or under one of its own
locks: every announcement, status and report is posted to the HAL's one
reporter thread, which makes the calls in the order posted, so a framework
thread that holds a lock of its own while it calls the HAL cannot wait on a HAL
thread that waits for it, and no entry point waits for a delivery. A callback's
announcement and every status are never dropped: they reach the callback they
were posted for, in one order across callbacks, even if the HAL is closed or
the callback replaced first, and a `start()` is refused while 64 sessions'
statuses are still undelivered. A session's `engine_on` and `session_begin`
come before its first location and its `session_end` and `engine_off` after the
last. Locations, sentences and satellite reports may be dropped: a session's
queued ones go when it is restarted, or the HAL is closed or its callback
replaced, and only the newest 64 are kept when the framework is slow.

`overlay/gnss/nmea.hpp` and `location_policy.hpp` hold the parsing and the
rules, `gnss_engine.hpp` the session, `gnss_reporter.hpp` the calls to the
framework and `gnss_hal.hpp` the state behind the AIDL entry points, with no
Android dependency; the `gnss-hal-*` unit tests read the host writer's own
epochs through them.
`tests/integration/android/location/` is a probe application for the candidate
image, never installed in a release.

### Thermal

The thermal HAL tells Android how hot the host is. `overlay/thermal/` is the
vendor AIDL HAL, which replaces the AOSP example HAL (its APEX is not
installed); the vendor manifest declares `android.hardware.thermal`
`IThermal/default` on every device. Its one SKIN sensor follows the severity
the host application last sent (NONE to CRITICAL), and stays at NONE until a
host connects. The HAL never reports EMERGENCY or SHUTDOWN, whatever the host
sends, and keeps its severity when the host link drops.
`overlay/thermal/thermal_protocol.hpp` and
`Andarium/AndariumCore/Sources/AndariumCore/ThermalProtocol.swift` own the wire,
which the golden frames in `tests/unit/andarium/fixtures` pin.

From SEVERE on, Android holds the display's render rate to 30 Hz, and at
MODERATE to 60 Hz; the display mode does not change. The host application sends
MODERATE only while a 120 Hz run is held to 60 Hz (Low Power Mode, or a screen
that shows under 100 frames a second), so a 60 Hz run never meets it. The
target-files verifier requires each point's range to be exactly one minimum
and one maximum, and the thermal runner checks both ends of the vote. The map is the vendor default display
configuration (`/vendor/etc/displayconfig/default.xml`, from `overlay/config/`),
which the display topic of route `p0007` makes a display with no map of its own
use.
`tests/integration/android/run_android_thermal.py` drives the stream on a
candidate image.

### High-refresh display

When the display the host shows is a 120 Hz mode, the launch passes
`androidboot.kernarium.high_refresh=1` and the virtual display's one mode is
120 Hz (its EDID). Android needs no other input: with one mode it renders at the
mode's rate, picks a lower render rate for content that asks for one, and holds
it to 60 Hz or 30 Hz at the thermal points above. Nothing in the image reads the
property; the mode carries the rate. A 60 Hz host passes neither and behaves as
before.

### Game controllers

The host application's game controllers are HID devices of the guest.
`kernarium_gamepad` (`overlay/gamepad/`) is a vendor daemon that init starts at
boot on every device, in a domain of its own. It listens on vsock port 5558,
accepts only host CID 2, and creates a device through `/dev/uhid` for each
controller the host describes: the node Android's Bluetooth stack uses for a
paired controller, so the kernel's own driver for that device binds it and
Android applies its stock key layout. The relay knows no controller family; the
identity, the descriptor and the meaning of every report are the host's, so a
fix to one ships in an application update. It moves the host's input reports
into the device and the driver's output and feature requests (rumble, lights,
calibration) back to the host.

There is one device per controller, at most eight at a time. A connection that
ends, or a host that connects again, removes every device, and the host creates
its controllers again after the relay's `HELLO`. A driver request that the host
cannot get is answered with `EIO` at once, so a driver never waits out uhid's
five seconds. Writes to the host never block: a frame that does not go whole
shuts the connection down. With no controller the relay only waits.
`overlay/gamepad/gamepad_protocol.hpp` and
`Andarium/AndariumCore/Sources/AndariumCore/GamepadProtocol.swift` own the wire
format, which the golden frames in `tests/unit/andarium/fixtures` pin.
`tests/integration/android/run_android_gamepad.py` (`android-gamepad`) plays the
host against a booted release; its probe app is
[`tests/integration/android/gamepad`](../../tests/integration/android/gamepad/README.md).

### Camera

The host's cameras are the guest's. The camera device (Virtio ID 65533, the
video device's camera function) gives each camera a V4L2 capture node and a
metadata node, and the emulated camera HAL of `hardware/google/camera` (route
`p0030`) takes the cameras, their frames, stills, RAW and per-frame metadata
from them and writes the controls back. Its provider is the lazy service
`android.hardware.camera.provider@2.7-service-google-lazy`
(`ICameraProvider/internal/0`, declared once in the vendor manifest). A
system_ext init file restarts it, for a layout with cameras, whenever
cameraserver starts: cameraserver lists only a provider that has registered,
nothing else starts a lazy AIDL provider, and init drops a property trigger on
cameraserver's status in a vendor file. The provider exits when cameraserver
holds no camera, and init starts it again through its interface line when an
application opens a camera or the torch. A provider crash while cameraserver
holds it leaves the guest without cameras until cameraserver starts again.
The image expects the driver to register the camera
nodes as `/dev/video10` and above; the codec nodes stay in `video0` to
`video9`, which the HAL never opens. The HAL's rules (the wire, camera IDs,
controls, Exif, concurrency) are the headers of `overlay/camera/hal/`, which
the HAL includes and the `andarium-camera-*` unit tests compile without
Android. The image has no camera application: an application that asks for a
photo or a video gets the host's camera through iDroid's host services
application, and the HAL serves the applications that use Camera2 or CameraX. A
CameraX recording goes on across the camera's loss and reopening (the HAL's
report that the host ended the camera's video), and its clip holds the gap.
The host publishes each back lens as a camera of its own and no zoom camera,
and a phone's cameras are the wide lens "0", the front camera "1", the ultra
wide "3" and the telephoto "4".

The image states no camera feature of its own. The host composes a camera
layout from the cameras it has and passes its name as
`androidboot.product.vendor.sku`; the vendor permission directory
`sku_<layout>/` declares the features that layout earns, and an init trigger on
the name selects the media profiles file that matches its size caps. The set is
closed, and `tools/camera_layouts.py` is its only source
(`overlay/camera/generated/layouts.tsv` lists every layout with its dimensions
and fallbacks):

- `none` (no camera), `front` (a front camera) and `front-manual` (a front
  camera with manual sensor control);
- `bf-<small|large>[-flash][-manual[-raw]][-concurrent][-front2160]`, a back
  and a front camera: `small` caps video at 1080p, `large` at 4K; `flash` is
  the back flash, `manual` manual sensor control, `raw` RAW capture (only with
  `manual`), `concurrent` streaming both cameras at once (cameras "0" and "1"
  in one set the host streams together, both meeting the guaranteed concurrent
  stream sizes), and `front2160` the front camera's video at 2160p (only with
  `large`).

That is 39 layouts. A host whose combination the image lacks takes the nearest
by dropping dimensions in this order: concurrent, RAW, front 2160p, flash,
large to small, manual; then `front`, then `none`. The layouts differ in
features and media profiles and never in HALs: there is no manifest per layout,
and none declares `android.hardware.camera.level.full`.

A session started with Camera off lists the same cameras and delivers black
frames. The image expects the always-registered side-key device (1af4:0002) to
report `SW_CAMERA_LENS_COVER` in every boot that has cameras, as 1 while the
host blocks them and 0 while they are live, and its command line's
`androidboot.kernarium.camera_cover=follows` lets the host switch both during a
boot; opening the cover starts no camera app. While it is 1 Android holds the
camera's hardware toggle, and the sensor privacy service shows no reminder
(dialog or notification) for the blocked camera, because the Unblock it would
offer cannot lift a hardware toggle. A
combined camera and microphone reminder becomes the microphone's. The service's
`SensorPrivacyService` topic of route `p0007` does this, the framework overlay
leaves the `config_sensorUseStartedActivity*` strings at the platform's
defaults, and `android-camera` ([testing](../../docs/testing.md#android))
checks it. The host also sends black frames while it interrupts a camera, and
the HAL passes them on as frames of the camera. When the host ends the video of a
camera (the application left the foreground while the guest had a video stream
open on it), the camera's video buffers fail under a black, interrupted record
for as long as the guest keeps the stream, and the HAL decides by the session's
streams (`camera_session.hpp`). A session with a stream whose consumer is a
video encoder is over: the request that met the loss fails with every output
buffer returned as an error and an `ERROR_REQUEST` (the camera service returns a
request's buffers only for a request it was told failed), the HAL reports
`ERROR_DEVICE` once besides, the requests it still holds drain as
`ERROR_REQUEST` without the frame source, and the opened session answers every
later request, flush and configuration with the internal error (a flush first
ends what the session holds as failed requests); a close succeeds. Any other
session is told nothing: the HAL closes the camera's video streams between
requests, which ends the host's loss, and opens them again with the next
request. The rules have limits: the camera service
refuses further work on a device in its error state, so a client that reaches the
HAL after `ERROR_DEVICE` talks to the provider directly, and there a configuration
is refused by the HAL, which reaches the client as an illegal-argument answer and
leaves no capture session behind, so a flush after it returns OK; and a
session closed while it still holds requests returns their buffers as errors
without a request error for each, and a flush notifies the errors of the requests
it holds in the order it reaches them, which can precede the request in the
sensor. Output sizes the host lacks that
CTS and the camera API require (standard JPEG sizes, 3840x2160 where that is the
largest video mode, which is the recording size of the large tier, the YUV sizes
of every smaller JPEG, 1920x1440 and 1280x720 for a concurrent camera) are cut
from the smallest native video mode that covers them, scaled in the HAL and, for
a JPEG, encoded there; the 3840x2160 one is cut from the mode of that size, so
it asks the host for nothing a stream of that mode does not, and it is listed
only when the camera's stills reach that size. A request whose
outputs the host refuses or does not deliver within the HAL's deadline (3 s,
15 s for a request with a still) is a failed request (`ERROR_REQUEST`, which
Camera2 and CameraX report as a failed capture); a request that loses only some
of its outputs reports `ERROR_BUFFER` for those. `BURST_CAPTURE` is never
declared. A camera lists the keys it honours: the frame duration and the black
level lock only with `MANUAL_SENSOR`, the AF regions only with autofocus, and no
camera lists the tone map mode or curves or states the available tone map modes
(the templates carry no tone map key). Every result carries the scene mode
(`DISABLED`) and, with `MANUAL_SENSOR`, the black level lock. A result states
the crop region its centred camera applies (`camera_crop.hpp`: the requested
size centred in the active array, clamped to the array and to the smallest size
the maximum digital zoom allows, which is the array over that zoom; the whole
array when the request has none), because the camera service joins the zoom
ratio and that residual region again in the result. The HAL's session layer has
divided the region by the ratio before the camera sees it and multiplies the
result's back, so the camera's rule has no ratio in it. A video output
that stays configured but leaves the requests has its host stream closed after
half a second and two requests without a still; a request that takes a still
counts for nothing and starts the count again for every open video output, so
a still, or a queue of stills and other captures, never closes the stream of a
preview waiting behind it (the host would close and reopen its capture session
when no other stream, still or torch holds it open; `camera_streams.hpp`, which
states the two limits of the rule). An output that leaves the configuration closes with the
reconfiguration. The Exif focal length in 35 mm film follows from the camera's
stated focal length and physical sensor size and is left out where the camera
states no size (`camera_exif.hpp`). A camera that states RAW
(a lens whose colour data the host has learned) also states the lens shading
map modes OFF and ON, which the stock device info requires of a RAW camera: it
refuses the camera at boot otherwise, and the camera is never listed again. It
states the hot pixel map modes OFF and ON and returns an empty hot pixel map for
ON, since the host hands over no list of defective pixels, and it states that
its lens shading is not applied to the RAW data (the host copies the platform's
Bayer pixels as they are and the shading map it returns is all ones; whether
the platform's own data is corrected is known only from a device). The
candidate's smoke test is
`tests/integration/android/run_android_camera.py` (`android-camera`; its
restart mode, `android-camera-restart`, boots again over a lens's colour data
and expects the same cameras).

### Networking

The launcher states the guest's network mode (`--network-mode`, and to Android
`androidboot.kernarium.net_mode`, which becomes `ro.boot.kernarium.net_mode`;
a boot without it is `host`) ([host network](../../darwin/README.md#host-network)):

- `host`, the default: the guest's TCP, UDP and ping sockets are the host's
  own, and the kernel mirrors the host's interfaces and routes read-only.
  `kernarium_net_setup` (`overlay/tools`) adds `wlan0` at `post-fs-data`, a
  `hostmirror` link of the host's primary path that answers DHCP with its
  address, a router and the host's name server, and ARP.
- `tproxy`: the guest has its own network stack on the kernel's `hostnet0`,
  whose traffic the kernel hands to the host's sockets, so tunnels, VPN
  applications and the guest's firewall work. The tool renames `hostnet0` to
  `wlan0`.
- `null`: the guest has only its loopback, and the tool adds nothing.

The tool turns `wlan0`'s IPv6 off before it brings the link up, so no
link-local address built from its hardware address is on it; the guest's IPv6
is the one the framework enables as it leases the address. The kernel needs
`CONFIG_UML_DARWIN_HOST_NETWORK` built in (the verifier requires it). adbd
listens on TCP at `ro.boot.kernarium.adb_port` (5555 by default), which the
host's sockets carry to the same port of the host in the modes with a network.

The framework's network is the host's (`config_hostNetwork`, route `p0007`):
the system server starts the host network service in the Wi-Fi service's place.
With a network it leases the address on `wlan0` through NetworkStack's IpClient
and registers one Wi-Fi network, the open SSID `VirtWifi` with a `WifiInfo` (and
the open network's key) as its transport information, and keeps captive portal
detection off (`captive_portal_mode` 0), so NetworkMonitor validates the network
without probing it. The network is metered while the global setting
`host_network_metered` is 1, which changes its capabilities in place. A lease
change drops the carrier: the network disconnects, and a new network comes up
with the new lease. The Wi-Fi switch and airplane mode do not touch it. The
service answers `WifiManager` as one station joined to `VirtWifi`; a method it
does not name returns its type's zero value, or an empty list. In the `null`
mode no network comes up and Wi-Fi is disabled, with nothing saved or in range.
The product declares
`android.hardware.wifi` and not `android.hardware.ethernet`, and ships no Wi-Fi
HAL, supplicant or wificond; `service-wifi.jar` stays in the Wi-Fi APEX beside
`framework-wifi.jar` and is never loaded. VpnDialogs, CaptivePortalLogin,
PacProcessor and ProxyHandler are left out. The VPN consent screens are the
iDroid overlay's (`config_customVpnConfirmDialogComponent` and
`config_platformVpnConfirmDialogComponent`, which the verifier requires outside
VpnDialogs): in the `tproxy` mode they ask the person. In the others no
application's traffic passes a VPN's tunnel: they decline, and the VPN manager
prepares no application, starts no tunnel and sets no always-on VPN (route
`p0007`), so no application shows a VPN that its traffic bypasses. With captive
portal detection turned on again, NetworkMonitor validates a Wi-Fi network
before it checks it (route `p0029`) and a failed
check shows a warning in the status bar and the Wi-Fi list (route `p0033`).
netd puts the UID range rule of a bypassable VPN ahead of the implicit network
rules (route `p0032`). `tests/integration/android/run_android_netshim.py`
checks what an application sees on a running guest in each mode.

### Audio, settings and lock screen defaults

The vendor audio policy exposes one built-in microphone, the Virtio sound
capture stream. The product declares `android.hardware.microphone` permanently,
and the host decides whether the stream carries silence (the default) or its
microphone. It also declares `android.software.midi`, which starts MidiService
for applications' virtual MIDI devices; there is no USB or Bluetooth MIDI
transport. The primary output has a 5 ms HAL buffer, so AudioFlinger gives it a
fast mixer, and its writer runs at `SCHED_FIFO` priority 3 and writes straight
into an ALSA ring of four such periods (route `p0005` and the
`ro.hardware.audio.tinyalsa.*` vendor properties); the boot command line lowers
the Virtio sound driver's minimum period to 5 ms for it. The output reports its
position from its ALSA device, less the frames in the ring and the latency the
host reports for its output (route `p0005`). It counts the frames its ALSA write
took: a write that fails, as writes do while the host holds the sound, reports
no frame, so the position never runs ahead of the device; its fast mixer drops
such a buffer, as before (route `p0005`). The input's ALSA read alone
paces its I/O thread, and the frames its client takes keep to real time: a read
waits for its frames until a short slack after the last of them is due and makes
the missing ones up then, so that a stall of the device leaves the audio of a
recording as long as its timestamps span. The count may lead the clock by that
slack at most and the frames beyond are dropped; with the host's capture credit
capped a stall causes none, they are stale backlog or come from a device faster
than the clock. A long interruption of the whole process is not caught up: the
clock starts again and the interruption stays a gap in the timeline of the
audio, as it does in the video (the read that it stopped holds at most one
buffer of silence), and a reader that is late during a stall of the device
leaves a gap of its own. The input's position keeps its client's count and
reports the time its last frame was due, or the time of the reply when that is
too old (route `p0005`). A low-latency AAudio stream with a data callback that
leaves its capacity unspecified starts with a two-burst buffer and grows it by
one burst per underrun until the app sets a size (route `p0028`). The default
audio HAL's APEX holds every effect but the sound eraser, whose library,
TensorFlow Lite runtime and models it leaves out, and the effects configuration
does not list it (route `p0005`; the verifier checks both). A Virtio
battery device reports the Apple host's percentage and charging state; on iOS
the percentage is `UIDevice.batteryLevel`, which moves in 5% steps, so the
guest's does too, and the Mac's is exact.
The guest never shows a lock screen and Settings offers no screen lock: the
framework overlay's `config_disableLockscreenByDefault` disables it whatever the
stored setting says. The host app gates the guest instead (with the device
owner's authentication, when the user turns that on). Every user's screen lock
is nevertheless automatic (`config_automaticScreenLock`, route `p0007`): once a
user's storage is first unlocked, LockSettingsService sets a random password
that it alone knows and keeps in its own storage, and verifies it whenever the
user starts, so the device is secure for the keys and apps that require a
screen lock. The password protects nothing at rest, so the software Gatekeeper
signs it with an HMAC rather than stretching it with scrypt (route `p0005`); a
guest that a release before r56 set up cannot unlock and is created again. Nothing can
change or remove it, the power menu offers no lockdown, and BiometricPrompt offers no
screen lock to fall back on; the
[fingerprint sensor](#fingerprint-sensor) satisfies keys bound to the screen
lock. A request for the screen lock alone has no prompt to answer it. Settings
confirms the screen lock as none and offers no screen lock to choose (route
`p0009`); an app's request to confirm it (`KeyguardManager`) asks the
fingerprint sensor, passes when the host has no biometrics, and fails when
they are locked out.

### Keyboard and mouse

The host's keyboard and mouse are three virtio-input devices of the guest. They
exist from boot and are plugged into Android only while the host reports the
hardware: "Kernarium Hardware Keyboard" (1af4:0003), "Kernarium Mouse" (1af4:0004:
the wheels, and relative motion while an app captures the pointer) and
"Kernarium Pointer" (1af4:0005: the absolute position, which places Android's
cursor). A fourth, "Kernarium Stylus" (1af4:0006), is the host's pen, plugged
once the person uses one; Android reads it as a touchscreen with a stylus and
needs no file for it. The ids and names are permanent, because Android keys a keyboard layout
and its settings to a device's identity. The host sends key positions and never
characters, so Android's own layout, key repeat and Caps Lock apply, and every
key goes to Android.

`overlay/input/` holds the configuration Android reads for them from
`/vendor/usr`. The keyboard and the mouse are external, as USB devices are, so a
key or a click wakes the screen; the pointer follows the display's orientation.
None of the three has a key layout of its own: Android picks one for the
keyboard from the language of the input method, asks when it cannot, and keeps
the user's choice. The side-key keyboard (1af4:0002: Power, Volume Up and Down,
Back, Home and Wakeup) has a layout of those six keys alone, so Android no longer counts
it as a full keyboard that is always attached. The verifier requires each file's
content.

Android hides its on-screen keyboard while a hardware keyboard is attached
unless "Show on-screen keyboard" is on, and the product's default is off (the
SettingsProvider overlay): the keyboard shows until the host's keyboard is
attached. SettingsProvider writes a default only when it first creates a guest's
settings, so a guest that an older release created holds 1. Once boot completes,
`kernarium_keyboard_default` (`overlay/tools`, a script in a core domain of its
own) turns a stored 1 off, once; its marker property records that it has looked,
so a person who turns the setting on afterwards keeps it on. The setting has no
history that tells the old default from a person's choice of 1, so a 1 chosen
earlier is turned off once as well.

Android never turns its screen off by itself (the SettingsProvider overlay's
`def_screen_off_timeout` is `INT_MAX`): the device the guest runs on decides
when it sleeps. IDroidHost reports whether something keeps the screen on (an
app's window or wake lock, PowerManager's screen timeout policy) as
`screen.keep_on`, and the host keeps its device awake only while it does.
"Stay awake" while charging is off, as on a phone; once boot completes
`kernarium_screen_default` (`overlay/tools`, in a core domain of its own) turns
it off, once, under its own marker, in a guest that an older release created
with it on. The side-key keyboard maps
`KEY_WAKEUP` to WAKEUP, which the host sends for a touch on a screen that is
off.

While an app holds pointer capture, Android lights the LED_MISC of a cursor
device that advertises it, and puts it out when the capture ends; the mouse is
that device, and the host reads the LED to take hold of its own pointer for the
guest. A device without the LED sees no change. It is a topic of route `p0022`
(`frameworks/native`), and the verifier requires its dump line in
`libinputflinger.so`.

init starts a service on a keychord whenever its keys are down together on any
input device, so typing would fire one: the product's `bugreport` service has
none (Cuttlefish's was A and B), and the verifier refuses a keychord in the
product's init script. Bug reports are taken over adb.

### Debugging and adb

Fresh settings databases keep Developer options and USB debugging off, and
`ro.adb.secure` keeps the build type's value (route `p0001`). adbd listens on
TCP port `ro.boot.kernarium.adb_port` (5555 by default) and vsock port 5555 and
retains the stock authorization prompt.
Three immutable launch properties, which adbd reads itself (route `p0011`),
carry host-owned choices that bundle command lines may not override:

- `ro.boot.kernarium.adb_auth` can disable the authorization check for host-side
  diagnostics: iOS fixes it to one (only the automation runtime lets a test
  launch turn it off, with ADB over TCP on loopback,
  [`../../Kernarium/README.md`](../../Kernarium/README.md#automation-runs)), the
  standalone macOS product fixes it to zero.
- `ro.boot.kernarium.adb_tcp` is 0 when the launch offers no ADB over TCP, as
  in the iOS release: adbd then listens on `vsock:5555` alone.
- `ro.boot.kernarium.adb_key` is the adb public key the host application
  authorizes for the boot; adbd accepts it whatever the user's setting. Its type
  is `kernarium_adb_key_prop` (`overlay/sepolicy/system_ext/private`), which no
  application may read: the other two are `bootloader_prop`, readable by every
  application, and a key that is unique to an installation would identify it.
  adbd reads it and init sets it; dumpstate can read it too, so a bug report
  that the user shares can carry the key.

The user's debugging setting stays meaningful while adbd remains the host's
channel: route `p0007` records the setting in `persist.sys.usb.config` and
restarts adbd instead of stopping it, and route `p0011` refuses every key but the
host's, with no prompt, while USB and wireless debugging are both off. `adb root`
is refused at once on a `user` build whatever the authorization policy, with
AOSP's answer for a production build (route `p0011`). Route `p0011` also makes adbd
refuse an `adb reverse` whose device side is a vsock socket, the socket family of the
host-to-guest channels, or a descriptor adbd already holds. SELinux stays enforcing in
both variants. `tests/integration/android/run_android_adb_debugging.py`
qualifies this contract.

The keys adbd trusts besides the host's are the lines of `/data/misc/adb/adb_keys`,
whoever added them. Route `p0007` makes that file the authority over the
framework's key store, which applies a change someone else makes to it, and gives
`IAdbManager` `getUserKeys`, `addUserKey` and `removeUserKey` (`MANAGE_DEBUGGING`);
removing a key ends its sessions. The guest's host services expose them as
`adb.keys`, which Andarium's Settings lists and edits while the guest runs.

### Framework and CTS behaviour

Framework, policy and CTS fixes are patch topics under `patches/projects/`
(each topic's commit message states its reason) or overlay files that the
verifier requires; the vendor SELinux additions live in `overlay/sepolicy/`. The
product uses software KeyMint and gatekeeper, enforcing SELinux policy, no
`system_other` image and no loadable modules or DLKM partitions. These CTS
outcomes are known and not defects of the image:

- LineageOS's restricted networking default is kept; a CTS run sets
  `restricted_networking_mode` to 0 when the guest starts.
- `HostsideVpnTests#testAutomaticOnOffKeepaliveModeClose`, `...NoClose` and
  `#testDownloadWithDownloadManagerDisallowed` fail on LineageOS's netd, which
  does not let traffic explicitly bound to a VPN network fall through to the
  underlying network as AOSP does: a socket bound to a split-tunnel VPN cannot
  reach the internet, and the DownloadManager's address lookup returns no data.
- Tests that reboot the device cannot pass where reboots are disabled, as they
  must be when the emulator exits on reboot.
- `JobSchedulingTest#testAnr_*` and `SurfaceSyncGroupTests#testProcessCrash`
  assume a smaller `hw_timeout_multiplier` than a multiplier of 5.
- dEQP's `deqp:testercore` can abort at exit on a destroyed mutex (an upstream
  exit race with no effect on any result), and the EGL `get_frame_timestamps`
  cases need a quiet host.
- HEVC 4K decoding at 60 frames per second and 32-bit encoding at the largest
  sizes miss the published point
  ([hardware video](#hardware-video-encoding-and-decoding)).
- The measurement, satellite and navigation message cases of
  `CtsLocationGnssTestCases` and `VtsHalGnssTargetTest` fail: the host's
  position has no satellites, raw measurements or ephemeris, and the product
  declares `android.hardware.location.gps` regardless.
- DocumentsUI (Files) on a smallest width of 720 dp or more can throw an
  `IllegalStateException` from AppCompat's `CascadingMenuPopup` while its
  overflow menu changes during the popup's exit transition; real tablets share
  this upstream defect, and there is no product fix.

### Boot, memory and time

- A first boot compiles nothing: `tools/precompile-first-boot-apps.py` compiles
  the packages Soong leaves without artifacts (the applications inside APEXes)
  with the filter Soong gives an application of the same name, and
  `build-aosp.sh` verifies the packaged tree.
- ART runs without its JIT (`dalvik.vm.usejit=false` among the vendor
  properties): code it made at run time could only run on the gadget engine,
  while the image's compiled code and ART's interpreter run as the release's AOT
  artifact. The boot images (but for their telephony jars, below) and the
  system server's jars and applications are compiled `speed`, and so are the
  applications that run heavy code of their own (MediaProvider, and the
  microG applications that iDroid's overlay preloads) and the ones whose odex
  the AOT artifact rewrites (`tools/aot/libraries.txt`), and so are the
  release's [seeds](#seeds). Every other
  application is compiled `verify`, as its launch runs mostly framework code,
  and so are the jars outside the system server.
  `build-aosp.sh` verifies the filters in Soong's dexpreopt configuration and
  the target-files verifier the filter each odex records. On the device, ART
  Service verifies what a person installs and then compiles it `speed` in the
  background with two threads (`pm.dexopt.after-install`, route p0007), and
  compiles `verify` at first boot, after an update and in idle maintenance
  (`pm.dexopt.*`), which never lowers an application's filter.
- The classes a boot defines from dex files, captured with
  `tools/class-profiles.py` into `overlay/profiles/`, join the boot image's
  profile for the jars it holds and, through route `p0047`, the dexpreopt
  profile of each system server jar and system application with a listing, so
  its app image holds them; a listed application compiled `verify` otherwise
  compiles `speed-profile` from classes alone, which compiles no method. The
  target-files verifier requires an app image beside the odex of each listing's
  dex file.
- The boot image's telephony jars (`telephony-common`, `ims-common` and
  `voip-common`) compile only the methods a boot runs: route `p0049` gives
  dex2oat `--profile-only-dex-location`, which compiles a named jar from its
  profile alone while every other jar follows the filter, and
  `tools/boot-image-methods.py` writes those methods, with every overload of
  each name the AoT coverage lists of their OAT files hold, to
  `overlay/profiles/boot-image-methods.txt`, which joins the boot image's
  profile. Any other method of theirs runs in ART's interpreter, which no
  coverage recording sees, so their coverage lists come from an image that
  compiles them whole.
- The boot animation is off, and boot runs with expedited RCU grace periods that
  the vendor init script turns off at `sys.boot_completed`. The Mac launcher and
  Kernarium read the release's one command line file.
- The end of the boot waits for the applications' windows only: not for the
  lock screen, which never shows, nor for the system UI's decor windows and the
  wallpaper (`config_bootWaitsForSystemDecorWindows`, route `p0007`). The
  zygote forks the system server before it preloads, and collects only after
  that preload (`ro.zygote.preload_after_system_server`; the `runtime_native_boot` device
  config flag `zygote_preload_after_system_server`, which the shell may write
  through route `p0041`, overrides it from the next boot). There is no odsign: ART runs the system image's boot image, and
  `tools/kernarium_no_odsign.rc` sets the properties init waits for. The
  zygote maps the boot image, which is stored uncompressed, at the address it
  was built for, without relocating it (`dalvik.vm.extra-opts=-Xnorelocate`),
  and ART reads no odex or vdex file ahead (`dalvik.vm.madvise.*`). The
  product's overlay
  directories, Cuttlefish's framework values and the home pin size build into
  framework-res (`PRODUCT_ENFORCE_RRO_EXCLUDED_OVERLAYS`), so before the fork the
  zygote runs idmap2 only for iDroid's framework overlay; the verifier refuses
  the runtime overlays they replace.
- Init starts the zygote before it loads the BPF programs, and the loader runs
  beside the rest of the boot: netd's one-shot setup and netd follow once it
  has exited (routes `p0045` and `p0003`). Init runs no vold checkpoint step
  (the fstab asks for none), no cleanup of a virtualization service, no
  BoringSSL self test (route `p0045`; the product leaves the self tests out)
  and no ART boot step. The vendor init script starts KeyMint at `post-fs`,
  ahead of keystore2. apexd mounts each preinstalled EROFS APEX from its file
  rather than through a loop device: route `p0046` lets
  `apexd.config.erofs_file_backed_mount`, which the product sets because the
  host verifies the partitions it serves, decide without dm-verity. An APEX
  mounted from its file has no vbmeta check, and apexd makes no loop or dm
  device ahead for it. The guest activates only its preinstalled APEXes
  (`apexd.config.preinstalled_only`, routes `p0045` and `p0046`): init keeps one
  mount namespace, apexd mounts every APEX once, before `/data`, and an APEX
  install is refused. The package manager keeps the signing details of the
  preinstalled APEXes in its parse cache, and the WebView provider declares
  that it needs no RELRO file and no WebView zygote ahead (route `p0007`).
- Boot readahead uses the platform's prefetch tool
  (`tools/kernarium_prefetch.rc`): the second boot of a build records the pages
  of the read-only partitions and of the APEXes the boot reads, and each later
  boot reads them ahead, the partitions' from early-init and the APEXes' at
  post-fs-data. The records live in `/metadata/prefetch` and leave `/data` out.
- For a measurement, a launch may give ART one more option
  (`androidboot.kernarium.art_option`) and the size of its readahead of odex and
  vdex files (`androidboot.kernarium.art_madvise`); `tools/boot_android.py
  --boot-property` passes such a property.
- LineageOS's Trust, LiveDisplay, Profiles and Health interfaces and SIP calling
  are taken away (`config/kernarium_excluded_features.xml`, `unavailable-feature`
  elements). Settings lists none of their LineageParts pages
  (`config/kernarium_left_out_settings.xml`), and LineageParts treats a part
  whose service is absent as unavailable (route `p0025`). A new guest starts with
  notification cooldown off (`def_notification_cooldown_enabled`, route
  `p0007`), and the quick settings offer do not disturb, rotation and the next
  alarm only (a SystemUI overlay built into the app). The shade is SystemUI's
  scene container with Dual Shade (the lineage overlay's `release/` values): on a screen
  600 dp wide or more, notifications come from the top left and quick settings
  from the top right; a phone keeps one shade unless its setting says Dual. Safety Center, the virtual
  device manager and the power-key gestures are off (framework values), the
  legacy DRM service (`drm.service.enabled`) and the memory-tracking HAL are
  left out, and the clear-key DRM HAL starts on demand. Network location stays
  declared: the product replaces the platform's `aosp_excluded_hardware.xml`.
  The verifier checks these.
- The guest has one user and no profiles, and no notification assistant. The
  system server leaves out the network watchlist and binary transparency
  services (`config_enableNetworkWatchlist`, `config_enableBinaryTransparency`,
  route `p0007`), which only measure the device for reports, and logs a lookup
  of a service the product leaves out as a warning rather than a terrible
  failure (`config_wtfOnMissingSystemService`). Boot
  receivers that only schedule reminders and refreshes (PermissionController's
  privacy checks and Safety Center) are disabled by default with the others in
  `config/kernarium_boot_components.xml`.
- The launcher sets `androidboot.hw_timeout_multiplier`, which scales the
  framework's ANR, watchdog and input timeouts, from the guest's vCPU count: 3 at
  six or more, 5 below, where the gadget engines are slower than a phone
  (`darwin/device/block/android_boot.hpp`). The release's command line does not
  set it, and the vendor init script falls back to 5 when a launch passes none.
  The launchers refuse any value of it in a release's command line except the
  `=5` that earlier releases carry, which they drop. They also preset
  `lpj`, so the kernel does not spend 0.2 s calibrating its delay loop; the
  value is above any host's calibration.
- The release's command line carries `androidboot.serialno=umlandroid17`, the
  fallback for a launch that states no serial number, so that the guest always
  has exactly one. A launcher that states the installation's own
  ([`../../darwin/device/block/README.md`](../../darwin/device/block/README.md))
  drops the fallback and appends it; the builder and the verifier require the
  one token.
- The release's command line keeps an idle guest from waking for work nothing
  reads: the virtual terminal's cursor does not blink behind Android's display
  (`vt.global_cursor_default=0`), cgroups keep no pressure stall averages
  (`cgroup_disable=pressure`; lmkd reads the system's in `/proc/pressure`),
  compaction is not proactive (`sysctl.vm.compaction_proactiveness=0`; the
  kernel has no huge pages), and vmstat folds per-CPU counters every 10 s
  (`sysctl.vm.stat_interval=10`).
- The guest has a compressed swap of half its RAM (one zram entry in
  `fstab.uml`), enabled at `sys.boot_completed`. PinnerService does not lock the
  home app's files, and `kernarium_reclaim_boot_apps.sh` kills only the cached
  processes of a reviewed list of system apps: those that boot, or the first
  listing of the launcher applications, starts (the SMS provider's process and
  the icon renderer among them), and Settings, the permission controller, the
  photo picker, KeyChain, LineageOS's device configuration and the print,
  storage, contacts and download providers, which stay cached after use. It
  looks once boot has settled and ends every listed package that is cached, then
  looks every two minutes and ends a package whose same processes have been
  cached at every look for five minutes. It also runs once at once, ending every
  listed package that is cached, whenever `sys.kernarium.reclaim_apps` changes,
  which iDroid's host services set as the host application leaves the
  foreground. A package is ended only when a listing taken for it, by its
  complete process name, for user 0, finds every row of the process cached; a
  process that turns previous or service in the instant between its own listing
  and the kill can still be ended once, as a low-memory kill would end it. The
  next use starts them again.
- lmkd ends the cached app that holds the most host graphics memory while the
  kernel reports host GPU pressure in `/sys/class/drm/card0/gpu_memory_report`
  (route `p0027`; `ro.lmk.gpu_reclaim`, set by the product, turns it on). It does
  nothing on a kernel without the file.
- The virtio-gpu display is paced by a kernel vblank timer, so the product drops
  the inherited `present_fence_not_reliable` property and SurfaceFlinger keeps
  its present fences (hardware vsync stops while nothing is drawn), and the
  guest needs a kernel with the pacing. Incremental installs need a kernel with
  Incremental FS.
- The guest's wall clock is the host's, so the platform takes no network time;
  the verifier fails any NTP server or network time origin in the framework
  overlay.

### Time zone

A new guest starts on GMT and the platform has no automatic time zone, so the
host application passes the zone it is in at every start
(`androidboot.kernarium.timezone`, an IANA name the runtime has checked; the
standalone macOS launcher passes none). `kernarium_time_zone.sh` applies it with
`cmd alarm set-timezone` at boot completion, but only while nobody in the guest
has chosen a zone: it replaces a zone only if that is the one it applied last
(marker `persist.sys.kernarium.timezone_applied`), so a zone picked in Android
stays.

### Launcher applications

Andarium's Add to Home Screen puts an Android application's icon on the iOS Home
Screen, so the host asks the guest which applications have a launcher entry, with
their labels and icons, and has one started. The image carries one command for
both, `kernarium_apps` (`overlay/app_shortcuts`, a Java tool that `app_process`
starts, installed on system_ext), and one application that
draws, `KernariumIcons` (`overlay/app_icons`). The command runs as the adb shell
user, holds no permission of its own and writes nothing: no file, property or
setting. It reads the labels (string resources) and nothing else of an application's
resources: it opens no image, drawable or icon file, and `icons` only asks the
renderer for each picture and relays a PNG it has checked. It builds the framework's
system assets for the labels itself, without the static
overlays that target the framework (their idmaps come from `idmap2`, which the
shell domain may not execute), and falls back to the framework's own
initialisation when that is not possible. Reading any resources initialises the
framework's display metrics, which read `qemu.sf.lcd_density` and fall back
when the shell domain may not: the policy's one line for the tool
(`overlay/sepolicy/system_ext/private/kernarium_apps.te`) is a `dontaudit` of
that read, so no call draws a denial and the shell domain gains no permission.

- **Renderer.** `KernariumIcons` (`com.kernarium.icons`) is an ordinary application of
  system_ext: signed with the default key, in `app/` and not `priv-app/`, with no
  launcher entry, no permission, no network, no backup, and no SELinux rule of its
  own (its processes run as `untrusted_app` and `isolated_app`). Its one provider
  (`content://com.kernarium.icons`) only brokers: the platform lets the shell user
  and the system in (`ACCESS_CONTENT_PROVIDERS_EXTERNALLY`) and the provider
  refuses any other uid again. It binds its one service, which runs in an isolated
  process, and that process opens the target application's package files and
  runtime overlays and draws the icon (a fixed density, day mode and locale, so
  that a key is one picture); the PNG comes back to the tool through the provider. The shell
  user cannot bind a service, so the tool reaches the provider through the activity
  manager, for the user it listed the applications for, and takes only the image's own
  provider (package, exact class, system application), checked at every acquisition.
  A worker that dies or hangs costs the one icon (it is `error`, never
  retried at a smaller size) and the next icon is drawn by a fresh one; a provider
  that does not answer a call is no renderer at all. An image
  without the renderer, or with another package's provider for its authority, fails
  `icons` with status 1 and one line, and the tool's
  other commands are unaffected. Each start of the isolated process leaves one
  audit record, AOSP's own and tagged with its bug note: a denied `getattr` of the
  application's data directory, which has no effect. `check_icons_app` in
  `tools/verify-target-files.py` holds the package to this description.

- **Entries.** One entry is a launcher activity of the foreground user: enabled for
  that user (the package manager's own answer, so an alias the manifest disables
  and `pm enable` enabled counts), exported, handling `MAIN` with `LAUNCHER`,
  asking for no permission the shell user lacks. Its identity is `package/activity`, which an update or a
  reinstall keeps. The grammar of both names (ASCII, at most 255 bytes each) is
  the one place that says what the tool lists, takes and passes to a process.
- **Commands.** `digest` prints a header block whose digest changes with the set
  of entries, their versions and update times (a built-in application that was never
  updated also carries the image's build time, an input of its own: its files carry one
  fixed time), the foreground user and Android's language (it opens no application's
  resources); `list` prints the
  block and one row per entry with the label in Android's language list (read for one
  fixed configuration, so the list is its only input), a built-in flag and an icon key; `icons` answers one PNG record (192 by 192, adaptive
  icons composed from their layers with no mask, drawn for a fixed density, day mode
  and locale so that a key is one picture) for each of up to eight components, with
  its length and SHA-256; labels and icons come from the application's effective
  resource files for the user (splits, shared libraries and overlays); the tool
  passes on only a PNG whose signature, header (with its checksum), dimensions
  (the size asked), 8-bit RGB or RGBA, non-interlaced layout and 96 KiB bound it has
  checked, and an icon whose picture fails the check is `error`; `launch` starts exactly one entry as a
  launcher's tap does, by running `cmd activity start-activity` with separate
  arguments, and refuses (status 2) anything that is not an entry now.
  A change of the set is noticed by comparing digests, and an icon is fetched only when
  its key changed.
- **Bounds.** A label is made safe (no control, separator, bidirectional or
  invisible format character) and cut to 80 code points, and cleaned only as far as
  the cut needs; one that cannot be read or does not fit in memory is listed under its
  package name and costs no other entry; at most 8 entries per
  package, 1024 rows, 8 icons per call, 96 KiB per PNG, 20 s before no further icon is
  started and 7 s for one icon's request in the renderer (its queue, bind and drawing together: a drawing that
  hangs or exhausts memory, which its isolated process contains, is `error` for that icon
  alone) within 8 s of the tool's own, after which the renderer is taken as not there; every answer is under 1 MiB, and a command
  that fails prints nothing on standard output and one line of the tool's own words
  on standard error. A question without an answer (the foreground user, a
  permission, the configuration) fails the command: there is no substitute.
  The exit statuses are 0 done, 1 failure, 2 refused, 64 usage.
- **Kept by a later release.** The command's name, verbs, answer framing, grammar,
  bounds and statuses; an older image has no command (the shell's status 127) and
  the host does not offer the feature. The renderer's authority, request and answer
  are between the tool and the application of one image, which ship together. `tests/integration/android/run_android_app_shortcuts.py`
  qualifies it ([testing](../../docs/testing.md#android)).

### Branding and diagnostics

The guest reports itself as iDroid Emu: brand and maker iDroid, device
`idroidemu`, product `lineage_idroidemu` (in its build properties, the build
fingerprint and LineageOS's version) and the SoC `iDroid` `UML vCPU`, while the
build keeps the lunch target `lineage_andarium` and the device tree's paths;
`ro.build.description` and `ro.build.flavor` still name the lunch target. Settings,
About, the boot animation and the version properties keep LineageOS's names. LineageOS's
statistics reporting is removed rather than disabled (route `p0025` removes
LineageParts' statistics feature), and the verifier fails an image that still
carries the uploader.

## Graphics

Both graphics APIs come from one Mesa build of this project's own guest Mesa
source rather than from the AOSP Mesa snapshot, so the Android guest and the
Linux guest run the same drivers against the same renderer. GLES is Mesa's Virgl
gallium driver behind `libEGL_kernarium`, `libGLESv1_CM_kernarium` and
`libGLESv2_kernarium` (`ro.hardware.egl=kernarium`); the Vulkan HAL is Mesa's
Venus driver over Virtio-GPU (`ro.hardware.vulkan=virtio`); gralloc is the
allocator's own `gralloc.minigbm` (`ro.hardware.gralloc=minigbm`); and
presentation is `VK_ANDROID_native_buffer`. hwui draws with Skia's Vulkan
pipeline (`androidboot.hardware.guest_hwui_renderer=skiavk`, which vendor init
copies to `debug.hwui.renderer`). The host side of this stack is in
[`../../docs/graphics.md`](../../docs/graphics.md#android-guest-requirements).

The Android guest allocates Venus memory synchronously: vendor init sets
`debug.mesa.vn.perf=no_async_mem_alloc` at early-init, before any process that
loads the driver starts, so a host GPU budget refusal reaches the application
as `VK_ERROR_OUT_OF_DEVICE_MEMORY` instead of aborting it. The verifier requires
the setting and that applications, SurfaceFlinger and the shell may read it.

The boot command line is the only writer of the three graphics HAL selections,
the OpenGL ES version and `androidboot.lcd_density`; every launcher passes the
density and a release's command line may not set it. The verifier refuses a
vendor `ro.hardware.egl`, `ro.hardware.vulkan` or `ro.hardware.gralloc`. The
display follows the host view
([`../../docs/graphics.md`](../../docs/graphics.md#dynamic-native-geometry)),
density stays at its launch value, and the touchscreen's absolute range is fixed
at 0 through 32767 so touch stays exact at every size. The iOS host's
touchscreen supports ten contacts; VNC remains a single pointer.

The built-in display's cutout and rounded corners are the launch's too: the
iOS host passes `androidboot.kernarium.display_cutout`, for each display size
that covers one of its screens the cutout's bounding rectangle on each edge,
the sensor housing its path is drawn from and the four corner radii, in
pixels. Route `p0007`'s display topic gives the display that cutout and those
corners while it has one of those sizes, as the host resizes it, and none at
any other size; a launch that passes nothing (the macOS launcher) keeps the
resources' cutout, which is none. The status bar is at least as tall as the
cutout's top inset, which reaches the host's safe area, and SystemUI keeps its
icons on either side of a centred cutout; the shade header's top row ends where
the status bar does, so its clock and icons stay in the same band. The launchers refuse the argument in
a release's command line, and the verifier refuses an image whose build
properties or init scripts set the property or whose `services.jar` lacks the
topic. Status bar content keeps `rounded_corner_content_padding` from the
screen's edges (`overlay/overlay`).

`third_party/mesa-venus/` pins the source as three independent inputs: the
upstream Mesa revision, the guest Vulkan series under
[`../../tools/rootfs/vulkan/`](../../tools/rootfs/vulkan/README.md), and the
Android port series (the generated Soong port and the few source changes only
Android needs). A guest replay assigns new commit identities each time, so the
guest half is pinned by tree. The HAL and the host renderer must speak the same
Venus protocol revision: a change to the protocol series or the Vulkan-Headers
pin needs a regenerated codec (`tools/generate-mesa-venus-port.py protocol`), a
port replay and a new release, and `tools/verify-mesa-venus-source.py` refuses a
pin that differs from its owner. The Android hardware buffer handle type that a
swapchain needs arrives with the guest Vulkan epoch pinned in
`third_party/mesa-venus/metadata.env`.

The product declares OpenGL ES 3.2 (`androidboot.opengles.version=196610`),
`android.hardware.opengles.aep` and `android.software.opengles.deqp.level`
132776705, the level at which every EGL, GLES2, GLES3 and GLES31 dEQP list of
the Android 17 CTS passed whole on both ABIs. A declared level makes the CTS run
every list dated up to it, so the verifier pins the level and requires the
extension pack, and a platform update that moves the `latest` level file fails
verification until its new lists pass.

The product declares Vulkan 1.4 (`level` 1, `compute` 0) and deliberately no
`android.software.vulkan.deqp.level`: the driver has not been qualified against
Android's Vulkan dEQP must-pass list, and the verifier refuses a declaration
until those lists pass. One gap is known: `vkMapMemory` of host-visible memory
exported as a hardware buffer fails with `VK_ERROR_MEMORY_MAP_FAILED`, because
gralloc backs such a buffer with a classic 3D resource that Venus refuses to map
by design. Memory an application shares as a file descriptor is not that case:
the driver offers `VK_KHR_external_memory_fd` and `VK_EXT_external_memory_dma_buf`
(the opaque-fd and dma-buf handle types) next to the hardware buffer extensions,
and host-visible memory exported as either is a blob that maps, imports and is
read by the GPU. `overlay/tools` ships pass-or-fail checks of the presentation
and buffer paths (`kernarium_vk_present`, `kernarium_vk_ahb_import`, which
covers both ways of sharing memory, and the `kernarium_ahb_*` and
`kernarium_egl_configs` programs).

## Fingerprint sensor

`android.hardware.biometrics.fingerprint-service.andarium`
(`overlay/fingerprint`) is a strong rear fingerprint sensor that stands for the
host's biometrics. It listens on vsock port 5561 (host CID 2 only): the host
says whether it can authenticate the device owner, with a digest of its enrolled
set, and answers each authentication that an application or BiometricPrompt
starts; the keyguard's never reach it. The sensor has one template exactly while
the host can authenticate, named after the digest, and the authenticator ID
follows the digest too, so a new set on the device invalidates the keys bound
to biometric enrollment. Without a host that answers within 5 seconds of the
HAL's start there is no template.

The process also takes part in the shared secret negotiation
(`ISharedSecret/fingerprint`, which keystore reaches as a client of the
fingerprint HAL), whose key signs the auth tokens; a token carries the user's
secure ID once the framework hands the HAL a Gatekeeper token, as it does after
each credential check. `config_fingerprintHalOwnsEnrollments` (route `p0007`)
makes the framework mirror the HAL's template, which the HAL announces again
whenever it changes, and Settings shows no fingerprint entry or page and
enrolls nothing, even when an app asks it to (route `p0009`). The biometric
prompt asks for Face ID or a fingerprint rather than for a sensor to touch
(route `p0007`).
It runs as `hal_fingerprint_default`, which may listen on vsock.

## Regions the host fills

A sideband stream whose handle holds no file descriptor and two ints, the
"KHOL" magic and an id, names a region of the display that the host fills with
a view of its own ([display layers](../../docs/graphics.md#display-layers)).
Route `p0017`'s composer topic plans such a layer outside planes and client
composition, asks SurfaceFlinger to clear the client target where it lies, and
sends the regions to the host before each commit through the display-layers
context on the GPU's render node, which the composer's policy lets it open.
SurfaceFlinger clears only under an opaque layer, so the surface is opaque.
Route `p0022`'s capture topic has SurfaceFlinger draw the host's pictures of
those regions, and of what the host draws over the display, into captures and
mirroring virtual displays ([captures](../../docs/graphics.md#captures)); its
policy lets SurfaceFlinger listen on vsock.

The same topic names hardware-decoded video layers (NV12 or P010 with a
virtio-gpu resource, allocated with the video decoder's gralloc usage) to the
host; any other NV12 layer, a camera's preview in a SurfaceView among them, is
the guest's to compose. On a host whose capset is at version 3, a
video layer that SurfaceFlinger asks to compose on the device is planned like
a sideband region and left to the host, which shows the decoder's own picture
there; SurfaceFlinger still sees device composition. On a version 2 host, and
for a layer SurfaceFlinger must draw itself, the guest composes the video and
the host only observes it.

While the host shows the display only through the runtime's copy of it (its
Picture in Picture window), the host services application has SurfaceFlinger
compose every layer on the GPU, so the composer is asked to compose no layer
on the device and the video is in the display like any other layer.

## Hardware video encoding and decoding

The host's VideoToolbox encoders and decoders reach the guest as V4L2 stateful
devices (Virtio video, [`darwin/device/video`](../../darwin/device/video/README.md))
and the product exposes them through Codec2. The vendor service
`android.hardware.media.c2-service-v4l2` of `external/v4l2_codec2` (route
`p0018`, which also adds the HEVC component) serves AVC and HEVC encoders and
AVC, HEVC and VP9 decoders beside the software `c2.android.*` components;
MediaCodec chooses the hardware decoders first. The VP9 decoder lists Profile 0
and, where the host's hardware decodes it, Profile 2 (10-bit), which is shown
as 8-bit as HEVC Main 10 is. A VP9 stream of 12 bits or of 4:4:4 or 4:2:2 is
refused by the hardware decoder, so a player that picks the first VP9 decoder
without stating the profile (Media3, for a WebM or MP4 file) reports a playback
error; AV1, which the host does not decode, stays with the software decoder.
Encoder parameters come from the device, and a capability the device does not
list is not advertised. HDR content is shown as SDR because the host has no
P010 sampler.

`overlay/config/media_codecs_c2.xml` is the product's one vendor codec list. Its
performance points, the encoder floors, the instance limits and pixel rates, and
the service's SELinux and seccomp additions are required by the target-files
verifier, which also refuses a hardware decoder beyond the three. Qualification is
opt-in
([`../../docs/testing.md`](../../docs/testing.md#android)).

## Host audio codecs

AAC is decoded and encoded by the host's AudioToolbox. The vendor Codec2 store
`android.hardware.media.c2-service-andarium` (`overlay/codec2`, instance
`IComponentStore/default1`) serves `c2.andarium.aac.decoder` and
`c2.andarium.aac.encoder`, with the parameters of the platform's software AAC
components and their names as aliases. It runs as `mediacodec`, listens on
vsock port 5563 for host CID 2, and sends each access unit or piece of samples
to the [host's codecs](../../darwin/device/audio_codec/README.md); raw and ADTS
input are both accepted. Without a connected host the components fail to start.

The image carries no software AAC, H.264 or HEVC: route `p0028` leaves the
media module's AAC, xHE-AAC, IAMF (which links FDK AAC), AVC and HEVC components
out, and route `p0037` builds Bluetooth's A2DP without AAC. A guest without the
Virtio video device, the iOS Simulator's, therefore decodes no H.264 or HEVC.
The target-files verifier requires the store, its label, seccomp policy and
instance, and refuses any of those components in the media module.

## Payload reduction

Payload reduction is done through product configuration and regenerated AOSP
patches, never by deleting files from a completed image.
`KERNARIUM_REMOVED_PACKAGES` in `overlay/lineage_andarium.mk` lists what the
product omits: HAL APEXes with no Darwin UML hardware, AVF guest payloads, OTA
and DSU executables, Cuttlefish host-monitoring services, the daemons for
incident reports, Perfetto tracing, USB setup and identity credentials, and the
applications the host stands in for. The build and the verifier reject any
excluded module that reappears. The CAS HAL APEX (CTS needs it) stays, as do
DeviceLock, Virtualization and the modular framework containers, which the
platform SDK classes link. Of the ringtones, notification and alarm sounds
under `/product/media/audio` only the defaults stay (`ro.config.ringtone`,
`ro.config.notification_sound` and `ro.config.alarm_alert`), with every UI
sound; the verifier requires exactly those three.

`KERNARIUM_UNUSED_PACKAGES` leaves out what nothing on the machine uses:
gpuservice (its callers find no `gpu` service and carry on, so GPU statistics,
`dumpsys gpu` and an updatable driver path are gone), RenderScript's runtime
compiler (`bcc`, `ld.mc`, `libbcc`, `libLLVM_android`; the runtime and its
intrinsics stay, and a script of an application's own fails to load), and
Cuttlefish's gfxstream guest GLES stack, which the EGL loader never opens
because `ro.hardware.egl` names Mesa's driver. `build-aosp.sh` asserts each
exclusion, and the verifier refuses their files and requires `libRS`,
`libRSCpuRef` and `libRSDriver`.

The privacy sandbox (AdServices and the SDK sandbox) and on-device
personalization ship their APIs only. Routes `p0038` and `p0040` keep each
APEX's framework and system server jars and leave its applications and JNI
libraries out, but for the SDK sandbox application: the package manager
requires exactly one SDK sandbox package, and it defines the AdServices
permissions. Without the AdServices application the SDK sandbox reports itself
disabled, and the system server does not start the personalization system
service (`ro.system_settings.service.odp_enabled`). Bluetooth, UWB with
ranging, device lock and NFC ship their APIs the same way: routes `p0037`,
`p0042`, `p0043` and `p0044` leave out their applications, JNI stacks and stack
configuration, and Cuttlefish's NFC overlays go with them. Their services wait
for features the image does not declare; the device lock controller's
permission file, which declared `android.software.device_lock`, leaves with the
controller. Apps get what Android reports where these modules are unavailable.
Health Connect stays whole, its boot receiver off and its process reclaimed:
its controller defines the health permissions, which the platform's split
permissions give every app that asks for the body sensors, and the system
server stops at a split permission no package defines. The verifier requires
the jars, the SDK sandbox application and the switch, and refuses another
application, a native library or a module's stack files in those APEXes.

Android suspends itself when the screen is off and nothing holds a wakelock, and
this machine's adb host arrives over the network, which only briefly wakes a
suspend ([kernel](../../kernel/common/README.md#suspend-wake-and-the-management-console)).
adbd's `p0011` topic therefore sets `sys.kernarium.adb.host_connected` while it
has an adb host, and product init holds Cuttlefish's `suspend_blocker` wakelock
for it. The wakelock holds back only Android's own autosuspend: a suspend the
host requests through the management console still suspends the guest.

## Static disk and boot contract

The guest has exactly one disk, the release's read-only **system disk**,
`guest/system.img`, attached raw as `ubd0r`, and the kernel command line names
it as the one boot device (`androidboot.boot_devices=uml-blkdev.0`); a second
Android GPT disk would stall boot, because first-stage init mounts a partition
by name from any one it finds. One GPT holds `init_boot` and the five EROFS
partitions (`system`, `system_ext`, `product`, `vendor`, `odm`), each exactly
its image rounded up to 4 KiB and packed back to back. `/metadata` and `/data`
are directories the host shares, not disks ([Guest storage](#guest-storage)).

`support/image/disk-policy.json` is the tracked policy: partition names, GUIDs
and packing rules. `tools/ubd-disk.py assemble` turns it and the built images
into `system.img` and the release's `partition-layout.json` (schema 3). The host
reads only that file, never the policy, so a layout is a release property:
changing a size or an offset needs no host change. A layout that describes a
data disk is an older release's, and the host and the release tools refuse it.
The host does not hash at boot; the installer verifies a release once. There is
no `super`, dynamic partition, Virtual A/B, AVB, OTA slot, DLKM or recovery
partition.

The five read-only partitions are compressed EROFS (Zstandard level 15, 16 KiB
physical clusters on 4 KiB blocks), and so is every APEX payload. The
parameters are written once as
`UML_ANDROID_EROFS_COMPRESSOR` and `UML_ANDROID_EROFS_PCLUSTER_SIZE` in
`overlay/lineage_andarium.mk`, and routes `p0023` and `p0013` give AOSP's EROFS
tools Zstandard support.

`init_boot` is a kernel-less boot-image-v4 ramdisk from the signed AOSP target
files. The kernel stays outside the disk in the selected runtime artifact.

A guest reboot restarts the guest in the same host process, so `adb reboot`
and `adb reboot bootloader` return to a running guest. There is no bootloader
and no recovery to boot: before every start the host reads the bootloader
message in `/misc`, clears a `bootonce-bootloader` command and starts Android,
and answers a `boot-recovery` command itself, a factory reset and RescueParty's
request among them ([`darwin/device/block`](../../darwin/device/block/README.md)).
A guest that restarts five times in a row within 15 s of booting, or eight
times in a row each within 15 s or before its boot had finished
(`sys.boot_completed` or apexd's `markBootCompleted()` on the console, once
init's output was seen there), ends the launch with exit status 3; restarts
after a finished boot that lasted 15 s or more are not limited.

`build/assemble-image.sh` owns ramdisk composition, system disk assembly and
verification.

## Guest storage

[`overlay/config/fstab.uml`](overlay/config/fstab.uml) is the guest's one
fstab, installed in vendor and in the first-stage ramdisk. Beside the system
disk's five EROFS partitions and the zram swap, it mounts two directories the
host shares through darwinfs, both in data mode (`escape_names`, no
revalidation: only the guest changes them while it runs):

- `/metadata` is the share tagged `hostmeta`, mounted by first-stage init, which
  waits for no source outside `/dev`;
- `/data` is the share tagged `hostdata`, mounted at `mount_all --late`.

A tag must not name anything at the root of either stage's root filesystem:
fs_mgr resolves a source with `realpath`. `/misc` is the file `/metadata/misc`,
the 1 MiB bootloader message that Android reads and writes through
libbootloader_message as it would a partition. Its type, `kernarium_misc_file`
([`kernarium_misc.te`](overlay/sepolicy/system_ext/private/kernarium_misc.te)),
is writable by init, uncrypt and vold alone. The host makes both folders and the
message without labels, and init.rc (route `p0045`) labels `/metadata` and
`/metadata/misc` before any other early-init action, as AOSP's init.rc labels
`/data` at post-fs-data. The host acts on the message before each start, a
factory reset and RescueParty's request among it; how it makes, empties and
snapshots the folders is in
[`darwin/device/block`](../../darwin/device/block/README.md).

The folders have no casefolding, quota, fscrypt or fs-verity. The product
turns `external_storage.casefold.enabled` off and asks for no casefolding or
project quota (route `p0001`), so MediaProvider's FUSE daemon folds case
itself. `/data` is unencrypted: the emulator exposes no hardware-backed KeyMint
and the host application sandbox protects the instance. The image carries no
ext4 checker or resizer, and the build makes no metadata or userdata image.

## Release installation

`support/release/release-manifest.schema.json` defines the compact rootfs
release. It binds the system disk and its layout, boot ranges, command line,
target-file support, source provenance and, when the release has them, its
[root](#root-files) and its [seeds](#seeds). The Android section records the
security patch level and the build number (`ro.build.version.incremental`),
which a release sets to its release number (`build-aosp.sh --build-number N`:
`r26` is 26 and `r10000` is 10000, up to ten digits), and so does every proof
build or rebuild of that release. The host orders releases by it and refuses a
downgrade ([Guest instance storage](#guest-instance-storage)). The checked
`metadata/accepted-release.env` selects one reviewed release without recording
a builder path.

The manifest also records, as `outer.input_trees`, the Git object ID of every
path that [`support/release/input-paths.tsv`](support/release/input-paths.tsv)
marks `input`: the overlay, product configuration, patch series, route table,
support files, base manifest and the producing tools, each with its reason in
the list. An object ID follows content, so it survives a history rewrite and a
builder that works from an exported snapshot; the publisher takes it from the
clean checkout it runs in. The accepted descriptor repeats the IDs
(`LINEAGE24_ACCEPTED_INPUT_TREES`), and `install-release.py --print-acceptance`
prints the whole descriptor for a candidate. Andarium's Release configuration
compares them with the commit it archives
([`scripts/check-embedded-artifacts.py`](../../scripts/check-embedded-artifacts.py)).
Verifier-only tools, documentation and tests are excluded, and a tracked file
under this directory that the list does not classify fails
`lineage24-release-inputs`. A release of schema 6 predates the IDs and records
none, so the check refuses it as unverifiable.

After copying a reviewed candidate to the workstation, install it with:

```sh
android/lineage-24/tools/install-release.py \
  --source /absolute/local/path/to/release
```

The installer validates the candidate, including every system disk partition
hash, and installs it atomically below `.build/android/releases`. It never
replaces an existing release. `--aot-artifact` also installs the release's AOT
artifact (`tools/aot/release_artifact.py`) below `.build/android/aot`, once it
verifies against the release; `metadata/accepted-aot.env` accepts it, and its
`LINEAGE24_ACCEPTED_AOT_ARCHIVES` field is whether an archive of Andarium's
Release configuration may carry it. The artifact is not part of the release's file
inventory. Apple CMake does not import the rootfs release
and does not invoke Repo, Soong, Kbuild, image assembly, publication, or
transport.

`tools/extract-release-files.py` reads guest files out of an installed
release as the guest mounts them, from the partitions' EROFS and the APEX
payloads (`tools/erofs.py`), for the profilers that place guest samples and
coverage in the guest's files ([`tests/perf`](../../tests/perf/README.md)).

The release manifest keeps the kernel build that qualified its target files as
historical provenance only. Apple runtime selection uses an independent
compatible Android kernel artifact and compares no rootfs, kernel commit or
emulator release at launch, so a kernel-only update advances only
[`accepted-android-4k.env`](../../kernel/mainline-6.18/artifacts/accepted-android-4k.env)
and keeps the accepted release, whose root the new kernel must carry
([Root files](#root-files)).

### Release signing

Every `user` build is signed with one private key set that never enters the
repository, a log or a release; there is no unsigned publication and no key
generated per build. `tools/publish-release.py --signing-keys DIR` takes the
unsigned target files and `DIR`, a directory owner-only (no group or other
access) that the caller deletes; the tool copies no key and refuses to sign any
other variant. It signs in a private work directory with the AOSP
`sign_target_files_apks`, assembles the system disk from the signed archive, and
deletes the work directory whether or not signing succeeded. `--disk-dir`,
`--mkbootfs`, `--mkbootimg` and `--first-boot-artifacts` are required.

The signed archives name the release certificate `keys/releasekey.x509.pem`
(`verify-target-files.py --signed` checks it), so no build-host path or temporary
name enters a release. Signing fails when any file stays signed with a key
outside `DIR`, and the tool requires the system's `otacerts.zip` to trust the
release certificate and no public AOSP or LineageOS certificate. A presigned file keeps its upstream signature and is named in the
build receipt. The key directory, its backup and the transfer to the builder are
the maintainer's responsibility.

### Root files

A release has at most one root: the Magisk root files of its own `init_boot`, or
KernelSU in its kernel. A release without root is valid, as is every release of
schema 6 and 7, which cannot carry one. `tools/publish-release.py` takes exactly
one of `--magisk-apk APK`, `--kernelsu` and `--without-root`, and the manifest
records the root as its optional `root` object, which its
[schema](support/release/release-manifest.schema.json) defines in two forms.

The Magisk root files are under `root/`: `init_boot-magisk.img`, that image as
Magisk's patcher makes it, and the unmodified official `Magisk-<version>.apk`.
The [`metadata/magisk.env`](metadata/magisk.env) pin names the Magisk release by
name, version and the SHA-256 of its APK; it is a release input, the APK is given
to the producer as a local file, and no Magisk file is in the repository.
`build/assemble-image.sh --magisk-apk APK` makes the files on the builder after
the disk is assembled (`tools/magisk-boot.py`). A manifest of schema 8 or later
records them, and lists both files in its inventory.

`tools/verify-magisk-boot.py` is the one verifier. The producer, the installer
and `Andarium/scripts/stage-system-image.py` run it, and it refuses by name a
`root/` that is partial, holds anything beside the two files or is reached through
a link, a file that is not the recorded one, and a patched image that is not its
own disk's `init_boot` plus exactly what Magisk adds.

KernelSU is built into the KernelSU variant of the Android kernel
(`build-kernel.sh --product android --kernelsu`), when the iDroid build
configuration selects it (`CONFIG_ROOT_KERNELSU` in
`/product/etc/idroid/build-config.txt`; an image without that file has no root).
The image carries no part of KernelSU's userspace, the official KernelSU
release's manager and its ksud, unmodified: they are [seeds](#seeds) of the
release, placed only at a start with Root on (the `root` condition), the manager
the one package seed signed with the certificate the kernel trusts
(`CONFIG_KSU_MANAGER_CERT_SIZE` and `_SHA256`) and ksud the file seed `adb/ksud`.
A kernel that trusts the official manager's certificate reports the interface
version of the official userspace (`CONFIG_KSU_UAPI_VERSION`, 5 for KernelSU
3.x). A schema 10 manifest records KernelSU as the empty
record `{"kernelsu": {}}`, which names no file: a release with it has no `root/`
([`tools/kernelsu_root.py`](tools/kernelsu_root.py)); a schema 9 manifest's
record named the manager the image preloaded. `--kernelsu` requires the KernelSU
kernel, which preloads no manager, an image built with KernelSU and without the
manager, and seeds that hold the manager and ksud; `--magisk-apk` and
`--without-root` refuse a kernel with `CONFIG_KSU=y` and an image built with
KernelSU. The release verifier holds a release's own `kernel/config` and seeds to
its record: `CONFIG_KSU=y`, no preloaded manager, the two seeds with the `root`
condition and the interface version above for the empty KernelSU record;
`CONFIG_KSU=y` and the recorded manager for a schema 9 one; no `CONFIG_KSU=y`
otherwise.

A descriptor of schema 8 and later binds the root record
(`LINEAGE24_ACCEPTED_ROOT_RECORD_SHA256`: a digest of it, or `none` for a release
without root), so releases of different roots never share a descriptor.
`install-release.py --print-acceptance` also checks a candidate's Magisk release
against the tracked pin; an accepted release installed later is history and is
checked against its descriptor alone. `scripts/check-embedded-artifacts.py` ties
the staged and the packaged root to the installed accepted release's, and that
release to the descriptor: a schema 6 or 7 descriptor admits no root, a schema 8
one no KernelSU record, and one of schema 8 or later must name the installed
record's digest, or `none`. It also ties the packaged system's root to the
packaged Android kernel, which is updated on its own: a KernelSU record exactly
when that kernel has `CONFIG_KSU=y`, the empty one when that kernel preloads no
manager and a schema 9 one naming the manager it preloads. Such a
kernel's configuration is also checked against
`kernel/mainline-6.18/config/android-kernelsu.fragment`, which the checkout must
have.

### Seeds

A release of schema 10 can carry [seeds](../../docs/android-seeds.md), the
applications and files the host places in a new guest's `/data`: `seeds/seeds.json`
and `seeds/notices.json`, which the manifest's `seeds` record binds by their
SHA-256 and the inventory lists, and below `seeds/files` every file the first
declares, each by size and SHA-256 ([`tools/seeds.py`](tools/seeds.py)). The
notices acknowledge every seed by its license and license text, and a copyleft
one by where its source is, as the image's notice did a preload. A release without seeds has no `seeds/`. The
publish step builds them with `tools/build-seeds.py` after it signs the target
files, from the seed sources the product's fork writes into the workspace
(`vendor/idroid/seeds/sources.json`); `build-aosp.sh` builds the Soong modules
those sources name without installing them. The release verifier checks the files,
each odex against its seed's final path and filter, and every label against the
image's own `file_contexts` (read from the system disk, which needs Python 3.14);
`install-release.py` and `Andarium/scripts/stage-system-image.py` carry `seeds/`
and check it, `tools/extract-release-files.py` reads the seeds' files at their
`/data` paths, and the AOT artifact covers their code
([`tools/aot`](../../tools/aot/README.md)). A descriptor of schema 10 binds the
seeds record (`LINEAGE24_ACCEPTED_SEEDS_SHA256`: its digest, or `none`), and
`scripts/check-embedded-artifacts.py` ties the staged and the packaged `seeds/` to
the installed accepted release's, file for file.

### Superseded releases

After a replacement release is validated, remove the superseded Android build,
release, transfer, and guest-bundle artifacts from the local `.build` tree,
local temporary directories, and the Android build machine. Resolve releases
and bundles from their manifests and build outputs from their recorded
invocation and canonical output root, and delete only explicit Android paths.
Preserve the current accepted release and its active writable bundle, the
Android source and patch-producer checkouts, accepted kernel inputs, dependency
prefixes, non-Android guests, and unrelated files beside a bundle.

## Clipboard and location for a host

Route `p0007` lets a host stand in for two pieces of hardware Android
expects. A clip whose description carries `com.kernarium.clipboard.DEFERRED_TEXT`
and whose source may read the clipboard in the background defers its text
behind one `text/plain` URI: the clipboard service reads it when an
application reads the clipboard in the foreground, then keeps the text in its
place, so a host clipboard that asks the person before it is read is read only
when an application pastes. Without a GNSS HAL, a device that declares the
location feature and sets `config_useGnssHardwareProvider` to false has its
GNSS location overlay serve `GPS_PROVIDER` alone. The image itself sets
neither; the companion overlay of a host that provides them does. An image with
the GNSS HAL ([Location](#location)) serves `GPS_PROVIDER` from the HAL.

## Storage accounting

The framework reports exact filesystem bytes: `StorageManager` sums `/data`,
which reports the size and free space of the host volume that holds the data
folder, and the five mounted OS filesystems, and Settings derives its used space
and System category from those counts. Retail capacity rounding does not apply.
The `frameworks/base` storage topic in route `p0007` owns this policy.

## Shared storage on the host

A launch may keep the primary user's shared storage (`/data/media/0`, which
`/sdcard` shows) in a host directory of its own instead of the data folder: the
host shares it as `media`
([host directories](../../darwin/README.md#host-directories)) and the kernel
command line carries `androidboot.kernarium.host_media=1`
(`tools/boot_android.py --host-media`, a boot request's
`android_host_media_path`). vold mounts the
share over `/data/media/0` as soon as it prepares the user's storage (route
`p0036`; only vold may create the directory), owned by `media_rw` and labelled
`media_rw_data_file`, before emulated storage comes up. darwinfs keeps the inode
flags and project IDs vold sets and, like the data folder, folds no case, and
the share's files are the host's: the mount is coherent (close-to-open, names
and attributes trusted for a second, and the host's reports of what it changed
taken at once) and keeps the host's names as they are. Beneath the user's root
when the host shares it, MediaProvider's FUSE daemon caches nothing, and a name
whose file the host replaced (renamed another file over it, or deleted and made
it again) gets a node of its own, so an open never passes through to the old
file while one already open keeps it (route `p0019`). What the host's own
applications change, in place or by replacing a file, therefore shows in
Android through `/sdcard` as in `/data/media/0`;
`tests/integration/android/run_android_shared_storage.py` checks both on a
guest. /data and /metadata are the guest's alone while it runs and cache
everything. Locks do not reach the host, so an app's database in shared storage
that a host application writes at the same time is not supported.

## Guest instance storage

A guest instance is the writable half of a guest: a directory holding the data
folder `data/` and the metadata folder `metadata/`, with the bootloader message
`misc` in it ([Guest storage](#guest-storage)); `identity.json`, the
installation's own serial number and eth0 address, which the host makes when it
makes the data folder; and `instance.json`, which records the release the
instance was last started with. How the host makes and keeps them is in
[`darwin/device/block`](../../darwin/device/block/README.md). The system disk
is not part of an instance. An instance of an older release that has only a
`data.img` is made anew; one that also has a `data` folder keeps it, gets a new
metadata folder and loses the disk image. Every launcher that keeps instances,
the macOS script and the Andarium app, applies the same rules before each
start; [`tools/android_instance.py`](../../tools/android_instance.py) is the
reference implementation and
[`support/instance/update-decisions.json`](support/instance/update-decisions.json)
holds decision vectors and the record's transitions that any other
implementation must reproduce. The release's identity comes from its manifest
and layout, never from hashing the disk at launch.

The build number orders releases; the rules compare nothing else. Numbers
compare as integers, except that `2026110800` to `2026110899`, the counter
the first public releases were built with, are older than every number outside
that range (`LEGACY_BUILD_FIRST` and `LEGACY_BUILD_LAST` in the reference
implementation, `BuildNumber.legacyRange` in AndariumCore, and
`legacy_build_numbers` in the vectors). Before a start:

| Case | Action |
| --- | --- |
| no instance | create it; the host makes the folders and the message, which the guest labels and fills on first boot |
| same release | start |
| newer build, same `data_layout` | snapshot, record the pending update, start; Android upgrades its own data |
| newer build, newer `data_layout` | snapshot, run the registered migration, start: layout 1 to 2 keeps the `data` folder and deletes `data.img` and its snapshots; an instance with only `data.img` is refused, and a reset makes it anew |
| older build | refuse: Android's key store, package manager and apexd do not go back |
| same build, another release or system disk, or data without `instance.json` | refuse |
| an unfinished update, same build | retry with its snapshot kept, restore, or reset |
| an unfinished update, newer build | restore the pre-update snapshot, then update directly to the newer build |

The Andarium app adds one rule that the reference implementation and the
vectors do not carry: an unsigned proof image (a manifest whose `acceptance` is
`unsigned-proof`) never updates an instance that has data, and an instance a
proof created never updates to another system. Both are refused as a mismatch,
also when a proof and a signed release share a release ID, and Erase is the way
out; Set up does not replace such files either. The record
of an instance a proof created is schema 2 with `unsigned_proof` true, which a
reader of schema 1 refuses, and a signed release's record stays schema 1.

An update is finished when the host first sees the guest reach
`sys.boot_completed`: the pending update is cleared and the snapshot deleted. A
newer release after that updates from the data as it is, with a snapshot of its
own. Any older build can update directly to any newer build.

The snapshot, `data.pre-<release_id>` and `metadata.pre-<release_id>`, is an
APFS clone of each folder (a volume without clones refuses the update) that
lives only while the update is unfinished; a restore puts back the data the new
release started from and does not boot the previous release. An update whose
first start fails offers three ways out: start it again keeping the snapshot,
restore the snapshot and update afresh, or reset the instance (delete it and
create it anew), which is also the way out of a refused downgrade. The app
decides whether to exclude the instance directory from backup.

## Apple consumers and guest bundles

The macOS Android product is configured with the `macos-android17` preset. Its
build requires a compatible Android kernel artifact; launch takes any rootfs
directory with the expected payload layout and an instance's two folders.
It does not alter the normal Linux executable or search for `rootfs.erofs`.

[`../../tools/boot_android.py`](../../tools/boot_android.py) is the ordinary
macOS launcher. It selects the accepted installed release and a guest instance
(see [Guest instance storage](#guest-instance-storage)), applies the update
rules, and starts the emulator on the release's system disk and the instance's
folders. The launcher exposes guest ADB only on host
loopback; `tools/boot_android.py --help` lists the session options, and the
guest records silence unless `--audio-input host` records from the Mac's
microphone (see the [audio device README](../../darwin/device/audio/README.md#microphone)).

Kernarium represents one Android guest as a `.kern` directory containing:

- `release-manifest.json`;
- `boot/kernel-command-line.txt`;
- `guest/system.img`, the release's read-only system disk, and
  `guest/partition-layout.json`, which describes it; and
- `guest/data/` and `guest/metadata/`, the guest's data and metadata folders,
  which the runtime makes at the first launch, and `guest/identity.json`, the
  installation's identity, which it makes with them.

The kernel is supplied by the runtime framework and is not bundle payload. The
manifest is provenance rather than a runtime compatibility token. Android
appends the host-owned display density, hardware timeout multiplier, ADB
authorization policy, ADB host key, ADB TCP policy, and tagged-pointer option at
launch, and launches write persistent guest changes only to `guest/data/`,
`guest/metadata/` and `guest/identity.json`. How Kernarium keeps, relaunches,
and copies a bundle is in
[`../../Kernarium/README.md`](../../Kernarium/README.md#guest-storage).

Andarium carries the accepted release instead:
`Andarium/scripts/stage-system-image.py` checks it against its own manifest and
stages the system disk, the partition layout, the kernel command line and the
manifest, at their release paths, for the application to bundle. See
[`../../Andarium/README.md`](../../Andarium/README.md#build).

## Validation boundary

Producer verification covers pinned source/patch identity, target files, VINTF,
SELinux policy, executable alignment, module exclusion, partition layout, boot
ramdisks, and release inventory. Runtime boot, persistence, factory reset, graphics,
input, networking, connected-device memory limits, and application compatibility
are separate Apple-product gates.

Historical boot, ART, memory, and topology experiments are summarized in
[`../../docs/optimization-history.md`](../../docs/optimization-history.md).
