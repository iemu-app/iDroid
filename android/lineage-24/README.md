# LineageOS 24 UML guest producer

This directory owns the standalone LineageOS 24 (Android 17, AOSP
`android-17.0.0_r1` plus LineageOS forks) guest producer for Darwin UML. Exact
source identity and product name live in
[`metadata/lineage.env`](metadata/lineage.env). The guest kernel is owned by
[`../../kernel/mainline-6.18`](../../kernel/mainline-6.18/README.md#android-product).

The producer runs locally on an x86_64 Linux builder with builder-local paths
only; transport, hosts, accounts, and credentials stay outside this repository.

## Producer boundary

`build/prepare-sources.sh` is the only producer command allowed to access the
network; patching, builds, verification, image assembly, and publication are
offline (`p0002` keeps `lunch` from calling `roomservice.py`).

The producer produces three outputs using scripts under `build/` (each script's
`--help` owns its interface): `lineage_andarium` target files (with kernel-less
`init_boot` and no recovery), one static GPT system disk, and a compact
rootfs release for Apple consumers. The `android-6.18` kernel artifact is an
input (`--kernel-artifact`), verified against the tracked mainline source and
shipped unchanged; updating the kernel never republishes the GPT or invalidates
a guest bundle.

## Source and patch ownership

- `metadata/`: pinned Repo manifest (`base-manifest.xml`), snapshot/product
  identity (`lineage.env`), Magisk pin (`magisk.env`), and accepted release/AOT
  descriptors.
- `patches/projects.tsv` and `patches/projects/`: generated per-project series
  (`pNNNN` routes), the only maintained modifications to upstream projects.
- `overlay/`: the `device/kernarium/andarium` product tree, synchronized as one
  verified unit.
- `third_party/`: pins for guest Mesa (`mesa-venus/`) and Soong conversion
  (`meson2hermetic/`), each with its own series.
- `tools/` and `support/`: regenerators, verifiers, release tools, and tracked
  disk/release/instance policies.

Every series uses [`scripts/patch_series.py`](../../scripts/patch_series.py)
and is identified by its final tree. Never edit generated patch files; amend
clean topic branches and run the matching regenerator under `tools/`.

## Android product

The product is `lineage_andarium` (brand and manufacturer iDroid, model
`iDroid Emu`, device `andarium`; lunch target `lineage_andarium-cp2a-user`),
built on Cuttlefish plus LineageOS's `common_full_tablet_wifionly` chain with
absent Cuttlefish hardware excluded in `overlay/lineage_andarium.mk`.
`Build.SOC_MANUFACTURER` and `SOC_MODEL` are `iDroid` and `UML vCPU`, which
joined are the host's name for its virtual CPU.

- **ABIs.** By default 64-bit only: `arm64-v8a` with one zygote (`zygote64`),
  and an application whose native libraries are all 32-bit does not install.
  When the product sets `UML_ANDROID_MULTILIB` (the iDroid build option
  `ABI_32BIT_APPS`, through `vendor/idroid/config/variables.mk`), the board adds
  the arm second architecture and route `p0001`'s multilib core: the ABIs are
  `arm64-v8a`, `armeabi-v7a` and `armeabi` (`zygote64_32`); daemons, HALs,
  ramdisks and WebView renderers (`p0007`) stay 64-bit. The 32-bit zygote and
  the 32-bit WebView relro file then start only when a package needs the 32-bit
  ABI: `system_server` asks init by property, waits without the zygote lock for
  a bounded time, preloads it before its first connection is published, and
  gives it the settings it missed (`p0007`, `p0037`); while the 32-bit zygote
  first starts, other app starts wait for it. `build/build-aosp.sh` and the
  target-files verifier hold a build to the configuration its iDroid
  `build-config.txt` records; with neither the record nor the option a build is
  the 64-bit-only product. The host AOT rewrites A64 code only, and the engine
  runs 32-bit code. `p0036` keeps 32-bit `getdents` (ARM 141) in the app
  seccomp allowlist. ABI support does not lower the minimum installable target
  SDK (`adb install --bypass-low-target-sdk-block` for older APKs).
- **Compiler target.** The 64-bit native code and ART's compiler (boot image,
  preopted code, the on-device compiler and the JIT) target ARMv8.2-A with LSE
  atomics and the dot product, which the virtual CPU runs natively, and ask
  for no pointer authentication, branch targets, memory tagging, SVE or
  half-precision arithmetic (the engines run half precision natively only on
  hosts that have it, and the AOT rewriter steps out on it). The ARMv8.2-A
  target also admits LOR and DPB encodings, which the guest neither implements
  nor advertises; compilers do not emit them on their own. The board names the
  architecture variant, keeps CPU variant `cortex-a53` and names ART's feature
  list (`overlay/BoardConfig.mk`; a `build/make` topic of route `p0002` reads
  it); `build/build-aosp.sh` checks the list in the generated dexpreopt config
  before anything compiles, and the target-files verifier checks the vendor
  properties against the boot images' recorded features and the native code's
  atomics. The 32-bit side is unchanged.
- **Applications.** Settings, a home screen, Files, Package Installer and the
  LineageOS WebView; no browser, app store, install restriction, microG, or
  Google apps, services or closed-source Google code (open-source components
  built from source and the pinned unmodified files under
  [Root files](#root-files) are admitted). Applications that need absent
  hardware or LineageOS cloud services are excluded by name in the product
  makefile, and the build and the verifier assert that list. So are the ones
  the host stands in for: the gallery, the PDF and media viewers, the
  calendar, the calculator, the backup app, the keyboard, the camera
  application ([Camera](#camera)), the SMS application, the screen reader and
  the speech engine ([Accessibility](#accessibility)); iDroid's host services
  application carries the host's input method, camera and voices. Android's
  accessibility menu and easter egg are left out too.
- **Signature spoofing.** The image ships no Google or microG software, and no
  guest interface names Google's services. LineageOS's restricted signature
  spoofing is enabled in `user` builds (`p0007`): only
  `com.google.android.gms` and `com.android.vending` signed with microG's key
  and carrying Google's certificate metadata present that certificate; no
  setting or API is exposed.
- **A Play Store of the user's own.** The image never carries Google's Play
  Store. When the user installs it under `/data`, it gets the privileged
  permissions that the product's system_ext allowlist names for
  `com.android.vending` (`p0007`), and only while Google's certificate, or one
  that proves its rotation from it, signs the package. Every application sees
  that store, as one of the image would be seen. microG's Companion, which
  stands in for the store under the same name, belongs in a
  [seed](../../docs/android-seeds.md) and not in the image: installing
  Google's store then removes it, with its data, once the APKs' signer has
  been verified. A store with any other signer conflicts with it as before.
- **Settings.** Stock Settings minus pages for absent hardware (`p0009`):
  Bluetooth developer/pairing/hearing/media-output, telephony, biometric, USB,
  hotspot, wireless display, System update, and Display's Screen timeout.
  Connected devices and Bluetooth appear only when the host passes Bluetooth LE
  ([Bluetooth](#bluetooth)).
- **Hardware not advertised.** Telephony and messaging, NFC, UWB, Thread,
  biometrics, secure element, USB, and Trusty; Bluetooth, haptics, and cameras
  appear only when the host enables them, and the host's position is declared
  on every device ([Location](#location)). SecureElement is kept
  non-persistent (route `p0024`), starting on demand for `SEService` clients.
  TelephonyProvider is kept and answers applications' SMS and carrier queries
  with empty results; without TeleService it requests `MANAGE_APP_OPS_MODES`
  itself (`p0034`), and `config_sms_capable` stays false.
- **Diagnostics.** A `user` image uses host console, UML mconsole, and tracefs
  rather than guest root; only work beyond those needs `userdebug`.

### Build variants

`LINEAGE24_BUILD_VARIANT` in `metadata/lineage.env` selects `user` (default,
the only signed/published/accepted variant: no `su`, no `adb root`,
`ro.debuggable=0`, enforcing SELinux, no test apps) or `userdebug` (debuggable,
AOSP test keys, never re-signed). Each variant uses its own output directory.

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
The display turns with the device by swapping its width and height, its
rotation unchanged; the windows turn with it as on a display that rotates, and
the wallpaper behind them shows from the start of a transition (route `p0007`).
Trebuchet's is one empty page with a dock of Files and Settings: no
widget, no second page and no other item; the app drawer lists the same two. The Launcher3 resource
overlay owns the layouts and the verifier requires them. The launcher reads its
layout once, so a guest created earlier keeps its home screen. An item the
launcher adds by itself, such as a newly installed application, goes on the
first page while it has room, then on the later pages in order (route `p0010`).

### Accessibility

The image has no screen reader and no eSpeak NG of its own. The host's
VoiceOver and its other assistive technologies read and drive Android through
Android's own accessibility tree: iDroid's host services application carries an
accessibility service that exports the tree of every window and performs what
the host asks, and it lists that service in `enabled_accessibility_services`
only while the host asks ([Andarium's VoiceOver](../../Andarium/README.md#runtime)).
Android's text-to-speech speaks with the host's voices
([Speech engine](#speech-engine)). The product leaves the accessibility menu
out, and the target-files verifier refuses it and TalkBack in the image.

### Motion sensors

`overlay/sensors/` provides an AIDL multi-HAL motion sub-HAL exposing an
accelerometer and gyroscope (10 ms minimum period) over a single host-only
connection on vsock port 5556 (CID 2; wire in
`overlay/sensors/motion_protocol.hpp` and `MotionStream.swift`). Axes match the
virtual display with guest `CLOCK_BOOTTIME` timestamps
([scene policy](../../Andarium/README.md#devices)).

Optional launch flags:

- `androidboot.kernarium.orientation=1`: exposes `TYPE_DEVICE_ORIENTATION` so
  window rotation follows host orientation proposals under Android policy.
- `androidboot.kernarium.compass=1`: exposes `TYPE_MAGNETIC_FIELD` and declares
  `android.hardware.sensor.compass` (`p0007` `SystemConfig`), using the 20-byte
  `"ANC3"` control frame.

### Haptics

The vibrator exists only when the host passes
`androidboot.product.hardware.sku=haptics`, which selects ODM manifest
`overlay/vibrator/manifest_haptics.xml` and starts the vendor AIDL `IVibrator`
v4 HAL (`overlay/vibrator/`). It listens on vsock port 5557 (CID 2; wire in
`overlay/vibrator/haptics_protocol.hpp` and `HapticsProtocol.swift`, pinned by
golden frames in `tests/unit/andarium/fixtures`), supports amplitude control,
predefined effects, composition primitives, and fixed-duration completion
callbacks, and omits PWLE, frequency control, audio-coupled, always-on, and
vendor effects.

### Location

`/dev/gnss0` (Virtio GNSS, [stream contract](../../darwin/device/gnss/README.md))
backs vendor AIDL `IGnss/default` v7 (`overlay/gnss/`), declared on every
device with `android.hardware.location` and `android.hardware.location.gps`.
The HAL powers `/dev/gnss0` from `start()` to `stop()`, holds an autosuspend
wakelock during sessions, reports NMEA epoch fixes (never setting clock or time
zone, and downgrading host-approximate fixes to >= 2000 m uncertainty with no
altitude/speed/bearing), and answers unsupported hardware extensions
(satellites, raw measurements, ephemeris, geofencing, batching) with
`EX_UNSUPPORTED_OPERATION`. Non-blocking reporter-thread and queue mechanics
live in `overlay/gnss/*.hpp` (tested by `gnss-hal-*` unit tests).

### Thermal

`overlay/thermal/` replaces AOSP's example thermal HAL with vendor AIDL
`IThermal/default` exposing one `SKIN` sensor driven by the host
(`overlay/thermal/thermal_protocol.hpp` and `ThermalProtocol.swift`, golden
frames in `tests/unit/andarium/fixtures`), capped at `CRITICAL` (never
`EMERGENCY` or `SHUTDOWN`). `/vendor/etc/displayconfig/default.xml` (`p0007`)
caps display render rate to 60 Hz at `MODERATE` and 30 Hz from `SEVERE`
upwards without changing display mode (`tests/integration/android/run_android_thermal.py`).

### High-refresh display

For a 120 Hz host display, the launch passes
`androidboot.kernarium.high_refresh=1` and exposes a single 120 Hz EDID mode;
Android renders at the mode rate and steps down per content or thermal cap.

### Speech engine

`android.kernarium.speech` appears as **iOS voices** and is available during
Direct Boot; the image leaves engine selection to Android and the user. In
Android user 0 it uses eligible host voices through `kernarium_speech_relay`
on vsock port 5564. The image carries no eSpeak NG, so the engine has no local
voice for secondary users and profiles. The image advertises the
protocol major through `ro.kernarium.speech` and the release manifest's
`android.speech`. The [wire fixture](../../tests/unit/andarium/fixtures/speech-golden-frames.txt)
pins the protocol. The engine's settings button in Android opens a read-only
page that describes it.

The relay is built from the stream relay (`overlay/stream_relay/`), which pairs
one guest UNIX socket with one host vsock stream; its init entry gives the port,
the socket, the frame profile and the peer. Without options the peer is
`system_server`; `--peer-type` selects the peer's SELinux type at any MLS level,
`--peer-app` with that type accepts application UIDs and `--peer-user-zero`
only those of Android user 0, and `--hold-host` keeps the newest host connection
while waiting for a guest peer without a replacement deadline. The speech relay
uses all four.

Without eSpeak NG there is no fallback for unsupported languages, an
unavailable host or unfinished speech. Deadlines use guest uptime, and the
engine records counts without speech text.
The [speech proof test](../../tests/integration/android/speech/README.md)
checks the engine on an enforcing Android image.

### Game controllers

`kernarium_gamepad` (`overlay/gamepad/`) starts at boot,
listens on vsock port 5558 (CID 2; wire in `gamepad_protocol.hpp` and
`GamepadProtocol.swift`), and exposes up to eight host controllers as
`/dev/uhid` devices so kernel HID drivers and Android key layouts bind them.
All controller descriptors and report semantics stay on the host; reconnecting
recreates devices (`android-gamepad`,
[`tests/integration/android/gamepad`](../../tests/integration/android/gamepad/README.md)).

### Bluetooth

Bluetooth is active only when the launch passes
`androidboot.kernarium.bluetooth=1` (manifest boot option `bluetooth`), exposing
Bluetooth LE central mode (GATT only; no pairing, classic Bluetooth, audio,
SCO, or ISO). Without it no Bluetooth features, service, HAL, or Settings pages
are active.

The stock `com.android.bt` APEX runs over vendor AIDL
`IBluetoothHci/default` (`overlay/bluetooth/`, vsock port 5561, CID 2; wire in
`bluetooth_wire.hpp` and `BluetoothWire.swift`, timeouts and state machine in
`hal_core.hpp`). With the property, `SystemConfig` (`p0007`) loads
`permissions/kernarium_bluetooth/` (enabling Bluetooth features and Settings'
Connected devices/Bluetooth component overrides) and `kernarium_bluetooth.rc`
enables GATT only. `BluetoothComponentReset` (`p0009`) resets the seven
Settings components to default on `PRE_BOOT_COMPLETED` after image updates;
pairing, device picker, hearing, audio sharing, media output, Bluetooth
developer pages, and the "Pair new device" rows stay unavailable.

### Camera

Host cameras arrive on Virtio camera (ID 65533;
[`../../kernel/common/video/README.md`](../../kernel/common/video/README.md#camera-device-id-65533))
at `/dev/video10`+ and are served by the lazy Google emulated camera HAL
(`hardware/google/camera`, `p0030`; rules in `overlay/camera/hal/` tested by
`andarium-camera-*`), restarted via a `system_ext` init trigger whenever
`cameraserver` starts. The image has no camera application: an application
that asks for a photo or a video gets the host's camera through iDroid's host
services application, and the HAL serves applications that use Camera2 or
CameraX. The host publishes each back lens as a camera of its own and no zoom
camera; a phone's cameras are the wide lens "0", the front camera "1", the
ultra wide "3" and the telephoto "4".

The host selects a closed camera feature/media-profile layout via
`androidboot.product.vendor.sku=<layout>`; [`tools/camera_layouts.py`](tools/camera_layouts.py)
is the single source of the layout matrix, fallback order, and generated files
under `overlay/camera/generated/` (no layout declares `camera.level.full`).
Blocked camera sessions assert `SW_CAMERA_LENS_COVER=1` on the side-key device
so Android holds the hardware privacy toggle without showing an unblock prompt
(`p0007` `SensorPrivacyService`). When the host ends video on backgrounding,
`camera_session.hpp` fails encoder sessions with `ERROR_REQUEST` +
`ERROR_DEVICE` and silently reopens non-encoder streams; `camera_plan.hpp`,
`camera_crop.hpp`, `camera_streams.hpp`, and `camera_exif.hpp` own synthesized
sizes, crop/zoom, idle stream shutdown, Exif, and RAW metadata. Smoke test:
`tests/integration/android/run_android_camera.py` (`android-camera`,
`android-camera-restart`).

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

The vendor audio policy exposes one built-in Virtio microphone
(`android.hardware.microphone`, carrying silence unless host capture is
enabled) and `android.software.midi` (virtual MIDI only). Playback uses a 5 ms
`SCHED_FIFO` primary fast-mixer output and a 2048-frame `deep_buffer` output
across Virtio sound's two playback substreams (`p0005`; `p0028` sets initial
AAudio callback capacity to two bursts and grows on underrun; timestamp and
real-time capture pacing details live in `p0005` and
[`../../darwin/device/audio/README.md`](../../darwin/device/audio/README.md)).
The primary playback PCM stays running when its ring empties.
Virtio battery reports host level and charging state (5% steps on iOS).
The default audio HAL's APEX leaves the sound eraser effect out (`p0005`).

The guest never shows a lock screen and Settings offers no screen lock
(`config_disableLockscreenByDefault`, `ro.lockscreen.disable.default`); the
host app gates the guest instead. Every user's screen lock is nevertheless
automatic (`config_automaticScreenLock`, `p0007`): once a user's storage is
first unlocked, LockSettingsService sets a random password that it alone knows
and verifies it whenever the user starts, so keys and apps that require a
screen lock work; the software Gatekeeper signs it with an HMAC (`p0005`).
Nothing can change or remove it, the power menu offers no lockdown, Settings
confirms the screen lock as none (`p0009`), and the
[fingerprint sensor](#fingerprint-sensor) satisfies keys bound to the screen
lock; an app's `KeyguardManager` confirmation asks the fingerprint sensor,
passes when the host has no biometrics, and fails when they are locked out.

An application the user installed opens only once user 0 is unlocked. On every
boot but a release's first, the automatic screen lock is therefore verified and
the user's storage prepared while the system server starts (`p0007`,
`UserController.prepareSystemUserEarly`), so that the unlock at the end of the
boot waits for neither. SystemUI starts on its scene without a lock screen
(`p0007`; AOSP's flag `start_on_gone_scene_if_no_lockscreen`): otherwise it
reports one when it comes up, a second after Home, and WindowManager stops the
application in front until SystemUI finds that there is none.
The window of the notification shade, whose first frames are black, starts
hidden (`p0007`; AOSP's flag `black_screen_on_scene_container_start_fix`).
A boot that is neither the first nor one after an update prepares the core
applications' data beside the package manager's start instead of within it
(`p0007`).


### Keyboard and mouse

Host input exposes permanent Virtio-input identities (`1af4:0003` Hardware
Keyboard, `1af4:0004` Mouse, `1af4:0005` Pointer, hot-plugged on demand, plus
always-present `1af4:0002` side keys with a five-key layout, and `1af4:0006`
Stylus (an Apple Pencil on iPads, absent on other hosts); config in
`overlay/input/` and host contract in
[`../../darwin/device/input/README.md`](../../darwin/device/input/README.md)).
"Show on-screen keyboard" defaults to off (migrated once for older guests by
`kernarium_keyboard_default.sh`). `p0022` toggles mouse `LED_MISC` during
pointer capture so the host captures its pointer. Product init defines no
`bugreport` keychord (enforced by verifier).

Android never turns its screen off by itself (`def_screen_off_timeout` is
`INT_MAX`): the host device decides when it sleeps. iDroid's host services
report whether something keeps the screen on (an app's window or wake lock) as
`screen.keep_on`, and the host keeps its device awake only while it does.
"Stay awake" while charging is off (`kernarium_screen_default` turns it off
once in a guest an older release created with it on), and the side-key device
maps `KEY_WAKEUP` to WAKEUP, which the host sends for a touch on a screen that
is off.

### Debugging and adb

Developer options and USB debugging default to off; `ro.adb.secure` follows the
build variant (`p0001`). `adbd` listens on TCP port `ro.boot.kernarium.adb_port`
(5555 by default) and vsock 5555 and honors three host-controlled launch
properties (`p0011`):

- `ro.boot.kernarium.adb_auth`: `1` on iOS (automation runtime may disable on
  loopback, [`../../Kernarium/README.md`](../../Kernarium/README.md#automation-runs)),
  `0` on standalone macOS.
- `ro.boot.kernarium.adb_tcp=0`: disables ADB over TCP (vsock only, used by
  iOS Release).
- `ro.boot.kernarium.adb_key`: host-authorized adb public key, restricted to
  `kernarium_adb_key_prop` (readable by `adbd` and `dumpstate`, never apps).

Toggling user debugging restarts `adbd` rather than stopping it (`p0007`), and
while user debugging is off `adbd` accepts only the host key (`p0011`). `p0011`
also refuses `adb root` on `user` builds and refuses `adb reverse` targeting
vsock or inherited descriptors (`run_android_adb_debugging.py`).

The keys adbd trusts besides the host's are the lines of `/data/misc/adb/adb_keys`,
whoever added them. Route `p0007` makes that file the authority over the
framework's key store, which applies a change someone else makes to it, and gives
`IAdbManager` `getUserKeys`, `addUserKey` and `removeUserKey` (`MANAGE_DEBUGGING`);
removing a key ends its sessions. The guest's host services expose them as
`adb.keys`, which Andarium's Settings lists and edits while the guest runs.

### Framework and CTS behaviour

Framework, policy, and CTS fixes live in `patches/projects/` and `overlay/`.
The product uses software KeyMint/gatekeeper, enforcing SELinux, no
`system_other`, and no modules/DLKMs. Known non-defect CTS outcomes:

- LineageOS `restricted_networking_mode` stays on by default (CTS runs set 0).
- `HostsideVpnTests#testAutomaticOnOffKeepaliveModeClose`, `...NoClose`, and
  `#testDownloadWithDownloadManagerDisallowed` fail on LineageOS netd's
  split-tunnel VPN fallback behavior.
- Device-reboot CTS tests cannot pass when the emulator exits on reboot.
- `JobSchedulingTest#testAnr_*` and `SurfaceSyncGroupTests#testProcessCrash`
  assume `hw_timeout_multiplier < 5`.
- Upstream dEQP `deqp:testercore` exit-race abort and quiet-host requirement
  for EGL `get_frame_timestamps`.
- HEVC 4K60 decode and largest 32-bit encode performance points
  ([hardware video](#hardware-video-encoding-and-decoding)).
- `CtsLocationGnssTestCases` / `VtsHalGnssTargetTest` satellite, raw
  measurement, and navigation-message cases (absent from host position).
- Upstream DocumentsUI `CascadingMenuPopup` `IllegalStateException` at >= 720 dp.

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
  through route `p0041`, overrides it from the next boot). The zygote starts
  while init still prepares `/data`, once the persistent properties, the class
  path and the mainline flags are there (route `p0037`), and forks the system
  server only when init has set `sys.init.data_ready` to 1 (route `p0007`). The
  media services (codecs, media server, extractor, camera server) are in the
  class `late_media`, which `tools/kernarium_late_media.rc` starts once the
  boot has completed. The extractor also starts on request, and an application
  that asks for the cameras earlier waits for them (routes `p0007` and
  `p0028`). There is no odsign: ART runs the system image's boot image, and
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
  has exited (routes `p0037` and `p0003`). Init runs no vold checkpoint step
  (the fstab asks for none), no cleanup of a virtualization service, no
  BoringSSL self test (route `p0037`; the product leaves the self tests out)
  and no ART boot step. The vendor init script starts KeyMint at `post-fs`,
  ahead of keystore2. apexd mounts each preinstalled EROFS APEX from its file
  rather than through a loop device: route `p0046` lets
  `apexd.config.erofs_file_backed_mount`, which the product sets because the
  host verifies the partitions it serves, decide without dm-verity. An APEX
  mounted from its file has no vbmeta check, and apexd makes no loop or dm
  device ahead for it. The guest activates only its preinstalled APEXes
  (`apexd.config.preinstalled_only`, routes `p0037` and `p0046`): init keeps one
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
- The kernel draws no text console on the GPU's display before Android's first
  frame (`drm_client_lib.active=`, without a value), and makes one RAM disk, the
  nominal `/dev/ram0` of `root=`, in place of sixteen (`brd.rd_nr=1`). Each
  start spent some 40 ms on them.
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

The host passes `androidboot.kernarium.timezone` (validated IANA name; omitted
by the standalone macOS launcher). At boot completion, `kernarium_time_zone.sh`
applies it via `cmd alarm set-timezone` only if the current zone matches the
last zone it applied (`persist.sys.kernarium.timezone_applied`), preserving
user-chosen zones.

### Launcher applications

`kernarium_apps` (`overlay/app_shortcuts/`, `system_ext` Java shell tool, no
permissions, read-only) and `KernariumIcons` (`overlay/app_icons/`, unprivileged
`system_ext` app rendering icons in an isolated service via
`content://com.kernarium.icons`, verified by `check_icons_app`) power Andarium's
Add to Home Screen.

Verbs: `digest`, `list`, `icons` (192x192 PNGs checked by `PngCheck.java`), and
`launch` (`cmd activity start-activity` on current launcher entries only).
Grammar, sanitization, timeouts, size bounds, and exit codes (0/1/2/64) live in
`overlay/app_shortcuts/` and `overlay/app_icons/` (`run_android_app_shortcuts.py`).
Kept compatible across releases: CLI verbs, framing, grammar, bounds, and
statuses (the tool-to-renderer IPC ships as one image unit).

### Media sessions

`kernarium_media` (`overlay/media_bridge/`, `system_ext` Java shell tool,
advertised by `ro.kernarium.media_bridge=1` / manifest `media_bridge`) bridges
Android's active media session and transport controls over stdin/stdout when
the host runs `kernarium_media serve 1` as adb shell (using shell's
`MEDIA_CONTENT_CONTROL`, no persistent service or wakelock).

Protocol frames, field/size/rate bounds, artwork scaling/deduplication, toggle
handling, and exit codes (0/1/2/64) are owned by `overlay/media_bridge/` and
`tests/unit/andarium/fixtures/media-bridge-golden-frames.txt`
(`run_android_media_bridge.py`). Kept compatible across releases: CLI, framing,
bounds, and exit statuses.

### Branding and diagnostics

The guest reports itself as the application's device, by the names in
[`branding.toml`](../../branding.toml) (`overlay/branding.mk`,
`overlay/config/odm.prop`): iDroid Emu, with brand and maker iDroid, device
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
Early-init sets `debug.mesa.vn.perf=no_async_mem_alloc` so host GPU budget
refusals return `VK_ERROR_OUT_OF_DEVICE_MEMORY` instead of aborting.

The boot command line is the sole writer of graphics HAL properties, OpenGL ES
version, and `androidboot.lcd_density` (verifier rejects vendor copies;
launchers always pass density). Touch uses fixed 0..32767 coordinates (10
contacts on iOS, single pointer on VNC).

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
screen's edges (`overlay/overlay`). `p0007` also makes `CutoutSpecification`
read a malformed cutout path as no cutout instead of crashing `system_server`,
and syncs a fabricated overlay's files in `Idmap2Service` before enabling it.

`third_party/mesa-venus/` pins upstream Mesa, the guest Vulkan series
([`../../tools/rootfs/vulkan/`](../../tools/rootfs/vulkan/README.md)), and the
Android Soong port series; changing Venus protocol or Vulkan-Headers requires
regenerating codecs (`tools/generate-mesa-venus-port.py protocol`), verified by
`tools/verify-mesa-venus-source.py`. The verifier requires
`MESA_VENUS_UPSTREAM_RELEASE` to name the release of the `mesa` row in
`tools/rootfs/vulkan/sources.tsv`; `MESA_VENUS_GUEST_EPOCH` is a label for the
guest series pin (its tree) and is not compared.

The product declares OpenGL ES 3.2 (`androidboot.opengles.version=196610`),
`android.hardware.opengles.aep`, and pinned `opengles.deqp.level` 132776705
(verified against Android 17 CTS on both ABIs). It declares Vulkan 1.4 (`level`
1, `compute` 0) with no `vulkan.deqp.level` until Vulkan dEQP must-pass lists
pass (enforced by verifier). Known limit: `vkMapMemory` on host-visible
hardware buffers fails with `VK_ERROR_MEMORY_MAP_FAILED` because gralloc uses a
classic 3D resource; `VK_KHR_external_memory_fd` and
`VK_EXT_external_memory_dma_buf` map and share blobs normally (checked by
`kernarium_vk_*` / `kernarium_ahb_*` tools in `overlay/tools/`).

`gralloc.minigbm` backs a GPU-only `R8G8B8_UNORM` hardware buffer (texture,
render target or overlay usage) with the four-byte X format, since the host has
no 24-bit pixel format, and reports every 24-bit buffer that the CPU, a camera
or a video codec touches as unsupported (`kernarium_ahb_rgb888`). The guest
Vulkan driver refuses such a buffer, since the renderer has no 24-bit image: its
image-format query and its hardware-buffer format properties say so. The
platform's Vulkan loader asks it that way before it lists a 24-bit surface
format, and lists none to an instance that has no such query. Nor does it give a
Vulkan 1.0 instance without `VK_KHR_get_physical_device_properties2` the queries
of that extension (`kernarium_vk_surface_formats`).

Where the host renders them, apps get 10-bit (`RGBA_1010102`) and half-float
(`RGBA_FP16`) EGL window and pbuffer configs and Vulkan images and swapchains,
and EGL advertises `EGL_EXT_pixel_format_float`. A request that an 8-bit config
satisfies gets that one first, and neither wide config is recordable or a
framebuffer target. The screen stays 8-bit SDR: neither format is scanned out,
so Android composes such windows itself. A CPU read of such a window through
an `AImageReader` locks the buffer with its producer's fence without ending the
process; the NDK offers no plane of a 10-bit one (`kernarium_wide_render_targets`).
An image reader, NDK or Java, gives an `RGBA_FP16` image one plane of 8 bytes a
pixel (`kernarium_wide_render_targets`, `kernarium_image_reader`).

## Fingerprint sensor

`android.hardware.biometrics.fingerprint-service.andarium`
(`overlay/fingerprint`) is a strong rear fingerprint sensor that stands for the
host's biometrics. It listens on vsock port 5565 (host CID 2 only): the host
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

Host VideoToolbox codecs attach via Virtio video
([`darwin/device/video`](../../darwin/device/video/README.md)) and expose
Codec2 hardware AVC/HEVC encoders and AVC/HEVC/VP9 decoders via
`external/v4l2_codec2` (`p0018`) alongside software `c2.android.*` codecs
(hardware decoders preferred; AV1 stays software; HDR renders as SDR).
The V4L2 encoders use the framework's picture-size colour defaults for each
aspect the client leaves unspecified.
Unsupported VP9 profiles (12-bit, 4:2:2, 4:4:4) fail on the hardware decoder.
`overlay/config/media_codecs_c2.xml` owns performance points and limits,
checked by `verify-target-files.py` (opt-in qualification in
[`../../docs/testing.md`](../../docs/testing.md#android)).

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
ranging, device lock and NFC ship their APIs the same way: routes `p0051`,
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

To keep adb connected across idle screen-off, `p0011` sets
`sys.kernarium.adb.host_connected` while an adb host is attached and product
init holds `suspend_blocker` against Android autosuspend (host mconsole suspend
still suspends the guest,
[kernel](../../kernel/common/README.md#suspend-wake-and-the-management-console)).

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
physical clusters on 4 KiB blocks), and so is every APEX payload. What nearly
every start uses is stored uncompressed in both (`config/erofs_compress_hints.txt`,
`config/erofs_apex_payload_hints.txt`), because the guest uses the pages of such
a file in place
([`darwin/device/block`](../../darwin/device/block/README.md#files-used-in-place)).
`tools/uncompressed-files.py` chooses those files from the recording of a start.
The parameters are written once as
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
message without labels, and init.rc (route `p0037`) labels `/metadata` and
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
target-file support, source provenance (`outer.input_trees` covering every
path marked `input` in [`support/release/input-paths.tsv`](support/release/input-paths.tsv);
unclassified files fail `lineage24-release-inputs`) and, when the release has
them, its [root](#root-files) and its [seeds](#seeds). The Android section
records the security patch level and the build number
(`ro.build.version.incremental`), which a release sets to its release number
(`build-aosp.sh --build-number N`), and so does every proof build or rebuild
of that release. The host orders releases by it and refuses a downgrade
([Guest instance storage](#guest-instance-storage)).
`metadata/accepted-release.env` selects the reviewed release without builder
paths, and [`scripts/check-embedded-artifacts.py`](../../scripts/check-embedded-artifacts.py)
verifies it against archived commits.

Install a reviewed release on the workstation:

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

Every `user` release is signed with one maintainer-managed private key set kept
outside the repository, logs, and releases (no unsigned publication, no
per-build keys). `tools/publish-release.py --signing-keys DIR` requires an
owner-only key directory, refuses non-`user` variants, signs in a private work
directory deleted unconditionally afterwards, rewrites release certificates to
`keys/releasekey.x509.pem` (`verify-target-files.py --signed`), and requires
`otacerts.zip` in system to trust only the release certificate.

The [attended release request](../../tools/android-release-request) gates
installation on the signing invocation's final result, checks selected signing
keys against public identities from the prior release before transfer, and
requires operator settlement after an interrupted run.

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

Passing `androidboot.kernarium.safe_mode=1` on a run's first boot maps to
`ro.sys.safemode` (`overlay/tools/kernarium_safe_mode.rc`, manifest boot option
`safe_mode`), Android's own safe mode, which starts no app the person
installed; a Magisk root also turns its modules off. KernelSU's safe mode is the
host-private `hostpriv.ksu=safe`
([host-private boot parameters](../../darwin/README.md#host-private-boot-parameters)).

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
`p0050`; only vold may create the directory), owned by `media_rw` and labelled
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
`misc` in it ([Guest storage](#guest-storage)); `identity.json` and
`identity.json.bluetooth`
([installation identity](../../darwin/device/block/README.md#installation-identity)),
which the host makes when it makes the data folder; and `instance.json`, which records the release the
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

Andarium additionally isolates unsigned proof images (`acceptance=unsigned-proof`,
instance record schema 2): they never update populated instances and instances
they create never update to another system (Erase is the way out).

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
are separate Apple-product gates. The
[overlay sepolicy checker](tools/check-overlay-sepolicy.py) enforces Android's
vendor and ODM property namespaces before the policy build.

Producer checks cover source/patch identity, target files, VINTF, SELinux,
alignment, module exclusions, partition layout, ramdisks, and release
inventory; runtime gates are owned by Apple products. Historical boot, ART,
memory, and topology work lives in
[`../../docs/optimization-history.md`](../../docs/optimization-history.md).
