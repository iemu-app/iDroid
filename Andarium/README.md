# Andarium

Andarium is the iOS application that runs one Android (LineageOS 24, Android
17) guest at a time on the Darwin runtime. Android ships inside the app; the
user keeps one or more virtual machines, and creates and erases the guest of
each. [Kernarium](../Kernarium/README.md) stays
the developer application for Linux guests and Android bundles. Andarium also
runs on Apple silicon Macs in Designed for iPad mode (macOS 27.0 minimum via
`LSMinimumSystemVersion`) and builds for the iOS Simulator, where the guest
renders on the CPU for UI tests
([`graphics.md`](../docs/graphics.md#ios-simulator-software-renderer)).
Every text that names the application takes its displayed name
(`AppName.display`, the bundle's localized `CFBundleDisplayName`) and never
writes it.

## Ownership

`Andarium/Shared/` holds screens and models shared by both app targets;
`Andarium/Preview/` provides Simulator mock screens and launch arguments;
`Andarium/Live/` owns device runtime, storage and session wiring;
`AndariumCore/` is the UIKit-free Swift package for model, storage and ADB
logic (re-exporting `GuestHostCore`); `ShareExtension/` is the share
extension; `AndariumTests/`, `AndariumUITests/`,
`AndariumPreviewUITests/`, `Config/`, `scripts/`, and `Andarium.xcodeproj/`
hold tests, entitlements/manifests/xcconfigs, tooling, and the Xcode project.
Shared hosting code (runtime loader, display/touch view, shader caches) lives
in [`../GuestHost/Sources`](../GuestHost/README.md), and the runtime-free
views both targets build in `../GuestHost/UI`.

`Andarium.xcodeproj/project.xcproj` uses Xcode 27's JSON format; run
`xcrun xcprojformatter --update Andarium/Andarium.xcodeproj` after any hand
edit. All configurations inherit from `Config/Andarium.xcconfig` (Release from
`Config/Release.xcconfig`, which AltStore includes), which
includes `../GuestHost/Config/Signing.xcconfig`; the signing team stays in the
ignored `Signing.local.xcconfig`
([`GuestHost/README.md`](../GuestHost/README.md#signing)).

## Targets

- `Andarium`: the device application (iPhone, iPad, and Apple silicon Mac in
  Designed for iPad mode), embedding the Android runtime frameworks and bundled
  system image. Runs one scene and one guest per process (`AndariumProcess`),
  pauses when backgrounded except during active background media or Picture in
  Picture ([Runtime](#runtime)), and requires the Increased Memory Limit
  entitlement (Extended Virtual Addressing is optional;
  `Config/Andarium.entitlements`). Its `Documents` folder is open to the Files
  app (`UIFileSharingEnabled`, `LSSupportsOpeningDocumentsInPlace`) as the
  guest's shared storage ([Model and storage](#model-and-storage)). It
  supports Game Mode (`LSSupportsGameMode`), in which iOS gives the
  application the first claim on the CPU and the GPU; iOS decides whether the
  application gets it, and its effect here is not measured.
- `AndariumShare`: the share extension (`ShareExtension/`) that puts "Android"
  in the device's share sheet; it shares the App Group container with the
  application ([host services](#runtime)).
- `AndariumUITests`: UI tests of `Andarium`, never shipped in the app.
- `AndariumPreview` and `AndariumPreviewUITests`: Simulator-only mock target
  (`Shared` + `Preview` + `GuestHost/UI`, no runtime) driven by launch
  arguments in `Preview/AppEntry.swift` and `scripts/capture-screens.py`. A
  hook in `Shared` that only the mock target uses sits behind
  `ANDARIUM_PREVIEW`, which only this target defines:

```sh
xcodebuild -project Andarium/Andarium.xcodeproj -scheme AndariumPreview \
    -destination 'platform=iOS Simulator,name=iPad Pro 11-inch (M5)' build
```

## Devices

Andarium requires Metal 4 (A14 or later), verified at launch by
`HostDevice.runsGuestGraphics` (`UIRequiredDeviceCapabilities` lists `metal`;
Simulator software rendering always passes). Every configuration sets
`SUPPORTS_MAC_DESIGNED_FOR_IPHONE_IPAD=YES`, and `ITSAppUsesNonExemptEncryption`
is `NO` in `Config/Info.plist`.

- **iPhone:** portrait-only UI where Android owns display rotation (fed via
  `DeviceOrientationObserver` when the release carries the `orientation` host
  feature, [Kernarium](../Kernarium/README.md#automation-runs)) and sensor axes
  stay fixed.
- **iPad:** full-screen or windowed, host drives rotation (Android stays at
  rotation 0, display follows the scene, sensor axes follow interface
  orientation via `MotionMount` / `SessionOrientationPolicy`). Home draws one
  column, or two where its space is wider than tall (`HomeArrangement`); a
  sheet, an alert or the keyboard over it never changes that.
- **Folding iPhone:** cover display behaves as an iPhone; inner display behaves
  as an iPad, splitting Home/sheets around the hinge when bent and using a
  laptop deck pose when bent sideways (`FoldLayout.swift`, `FoldSceneReader`).
  A guest that does not cover the cover keeps a camera-strip side-key column
  beside it.

### The screen shape

A normal start in a scene that covers its screen draws the guest over the whole
screen, the sensor housing and the home indicator included; a window keeps the
guest inside the safe area. There is no choice of screen area: Android keeps
clear of the housing and the corners itself, from what the boot request tells
it.

A guest drawn over the whole screen in a scene that covers it (`GuestLayer`,
`SessionFill`; status bar hidden, home indicator shown) is told its
cutouts in the boot request's `android_display_cutout` (runtime API 48,
`GuestDisplayCutout`): for each display size that covers a screen the scene can
be on, the cutout's bounding rectangles, the housing (reaching to the safe
area's inset, so Android's status bar is as tall as iOS's) and the corner
radii, which Android applies only while its display has that size
([the Android product](../android/lineage-24/README.md#graphics)).
`DeviceScreens` holds the housing of each iPhone with a notch or a Dynamic
Island and of the folding iPhone's displays by hardware model identifier;
another device's comes from its safe area. A display whose interface turns has
one shape per orientation, with no housing; a Mac passes none. Such a run
defers the system gestures of all four edges (`SessionGestureDeferral`), and
once a swipe up from the bottom edge ends, iOS has that edge for two seconds
(`EdgeSwipeTracker`). On an iPhone a swipe that begins on the device's keyboard,
which lies over the edge, is Android's as well (`KeyboardSwipes`), and the
keyboard goes with the application; iPadOS defers nothing while its keyboard is
up, so there it leaves for the iPad's Home Screen.

Everything behind the guest display stays black
in both light and dark appearance (`AndariumHostingController`); Android is not
told crease geometry.

## Build

Packaging the Android runtime and staging the accepted release require no Linux
runtime build:

```sh
cmake --preset kernarium-ios-device-android
cmake --build --preset kernarium-ios-device-android
Kernarium/scripts/package-ios-frameworks.sh --runtimes android
Andarium/scripts/stage-system-image.py
xcodebuild -project Andarium/Andarium.xcodeproj -scheme Andarium \
    -destination 'generic/platform=iOS' build
```

Frameworks write to `.build/kernarium-xcframeworks` (shared with Kernarium).
`UmlArm64Aot.xcframework` is packaged for Simulator runtimes from the accepted
AOT artifact and for device runtimes when `accepted-aot.env` accepts it for
archives (or via `-DUML_AOT_ARTIFACT=DIR` for measurement builds).
`stage-system-image.py` verifies the accepted release manifest, layout, any
Magisk `root/` files (`verify-magisk-boot.py`) and the release's `seeds/`
([Android seeds](../docs/android-seeds.md)) into `.build/andarium-system`. A
KernelSU release's `root` record names no file, so it stages without `root/`,
and a `root/` beside it is refused.
Developer builds may stage an unsigned proof image (`--release DIR
--unsigned-proof`, optionally `--aot-artifact DIR`), which runs only on a fresh
or isolated guest instance (`ANDARIUM_GUEST_INSTANCE`) and is refused by
Release archives.

Run hosted tests in the Simulator (after packaging Simulator slices with
`package-ios-frameworks.sh --sdk simulator --runtimes android`; test action
uses null audio output):

```sh
xcodebuild test -project Andarium/Andarium.xcodeproj -scheme Andarium \
    -destination 'platform=iOS Simulator,name=iPad Pro 11-inch (M5)' \
    -only-testing:AndariumTests
```

See [`docs/testing.md`](../docs/testing.md#apple-builds-and-kernarium) for
Simulator destinations and Mac Designed-for-iPad derived-data rules.

### Configurations

Debug, Release and AltStore support launch automation variables, harness console
reports, and copy-mode document picking (`Shared/CopyDocumentPicker.swift`,
enforced by the "Check document pickers" build phase running
[`scripts/check-document-pickers.py`](scripts/check-document-pickers.py),
staging copies under `tmp/PickedFiles/` and sweeping stale temporary folders on
startup). JIT policy and UI live in the app target (`Shared/Jit.swift`,
`Live/JitDebugger.swift`), not `AndariumCore`.

The names people see are in [`branding.toml`](../branding.toml) alone: the
application's name, icon and project page, the device Android reports and the
virtual CPU. [`scripts/branding.py`](../scripts/branding.py) writes them to
`Config/Branding.xcconfig`, `AndariumCore`'s `Branding.swift`, the Android
product's `branding.mk` and `config/odm.prop`, and `darwin/cpu/branding.hpp`
(`style-branding` checks that they are current and that no other source spells
them). The permission texts say `$(APP_DISPLAY_NAME)`; Xcode puts the name into
Info.plist and the "Name the application in its permission texts" build phase
into every language. A fork changes that one file, its icon, and
`ANDARIUM_BUNDLE_IDENTIFIER` in `GuestHost/Config/Signing.local.xcconfig`.

Release is used by Archive (`xcodebuild -project Andarium/Andarium.xcodeproj
-scheme Andarium archive`). The app icon is `iDroidEmu`
(`Shared/iDroidEmu.icon`), an Icon Composer document that
[`scripts/app-icon.py`](scripts/app-icon.py) generates (`--verify` compares
it; `andarium-app-icon`); the same script writes
`Shared/AppMarkGeometry.swift`, from which `AppMark` draws the icon in the
app's own screens.

AltStore, for the AltStore PAL marketplace, is archived by the
`AndariumAltStore` scheme. `Config/AltStore.xcconfig` includes Release and
differs in these ways only: the bundle identifier is Release's with `.pal`
appended, the `ALTSTORE` and `NO_JIT` conditions leave out `JitDebugger`, the
StikDebug link, every JIT surface of the app (Home's row and card, the boot
question, the Stats tag) and the `stikdebug` scheme of `Info.plist`, the files
that hold the JIT's words (`JIT.xcstrings`, `WhatsNewJIT.xcstrings`,
`WhatsNewJIT.json`) are not in the bundle, there is no update notice (so no
`altstore` or `sidestore` scheme), What's New lists no entry about a feature
the build lacks, and every feedback report names the configuration and the
install source `AltStore PAL` without the picker, and the person allows the
cookies of other sites within a page (`setAcceptThirdPartyCookies`) for every
application at once, by "Allow Cross-Website Tracking" in iOS Settings, where
Release does so for the application that asks.

Its Android runtime is not Release's: it is built without the JIT engine and
without the owner of executable memory (`UML_ARM64_JIT=OFF`, the presets named
`nojit`; packaged with `package-ios-frameworks.sh --no-jit`). The runtime's and
the loader's JIT entry points stay and answer that there is no JIT, and
GuestHostCore's `Jit/` sources keep the state that says so, without StikDebug's
address and script. An xcconfig does not reach the Swift packages, so the
archive passes them the condition:

```sh
Kernarium/scripts/package-ios-frameworks.sh --sdk device --runtimes android --no-jit
xcodebuild -project Andarium/Andarium.xcodeproj -scheme AndariumAltStore \
  OTHER_SWIFT_FLAGS='$(inherited) -DNO_JIT' archive
```

An archive of this configuration that carries the engine or the address fails
([`scripts/check-no-jit-engine.py`](../scripts/check-no-jit-engine.py)). The
output directory of the frameworks is shared: package the default ones again
before a Release archive.

On Release and AltStore install/archive actions, two gates run:

- [`scripts/check-embedded-artifacts.py`](../scripts/check-embedded-artifacts.py)
  verifies the accepted Android release, kernel (neutral `kernarium@kernarium`
  banner), root record and Magisk root files, seeds (file for file), AOT
  framework (`--aot`), and Acknowledgements digest (`--acknowledgements`) match
  the archived commit and staged/packaged outputs; the system's root record is
  KernelSU's exactly when the packaged Android kernel has `CONFIG_KSU=y`, and
  such a kernel is checked against the checkout's KernelSU fragment. Unsigned
  proofs, dirty inputs and a system and kernel of different roots fail, and
  pending input changes require an explicit `PENDING_INPUTS_DECISION`. The
  same phase fails an
  archive that carries FEXCore or the x86-64 gadget engine in any binary
  (`scripts/check-no-fexcore.py`, `scripts/check-no-x86-engine.py`).
- [`scripts/check-release-archive.py`](scripts/check-release-archive.py)
  rejects invalid or placeholder X handles, feedback receivers (including RFC
  2606/6761 domains), or update hosts; private host paths in binaries,
  frameworks and extensions, or debug maps in frameworks; linked test
  frameworks or test-support modules
  (`AndariumCoreTestSupport`, `GuestHostCoreTestSupport`);
  Simulator-only `KERNARIUM_AUDIO_OUTPUT`; and enforces `CoreBluetooth` /
  `NSBluetoothAlwaysUsageDescription` presence while forbidding peripheral
  usage, Bluetooth background modes, or Bluetooth required-device capabilities.

The release's development seeds (the seeds with the condition `development`,
DeviceChecker today; [Android seeds](../docs/android-seeds.md)) are placed only
by a development build: `ANDROID_DEVELOPMENT_SEEDS` is `YES` in Debug and `NO`
in Release and AltStore, and its `ANDROID_DEVELOPMENT_SEEDS` condition has
every start set the boot request's `android_development_seeds` (runtime API
66). A Release build for testing on a device states
`ANDROID_DEVELOPMENT_SEEDS=YES` on the `xcodebuild` command line
(`andarium-development-seeds-setting`).

Bluetooth code compiles into both configurations under `ANDARIUM_BLUETOOTH`
(central role only, no background mode, hidden behind `ANDARIUM_BLUETOOTH_LE=on`).
Privacy manifests (`Config/PrivacyInfo.xcprivacy`, `Kernarium/PrivacyManifests`)
are checked during framework packaging by `scripts/check-privacy-manifests.py`.
The application also reads `ProcessInfo.systemUptime` for its thermal report,
which `PrivacyInfo.xcprivacy` does not currently declare. The manifest declares
coarse location, not linked and not for tracking, for the weather widget's
request to Open-Meteo.

### Send feedback

Compiled in under `FEEDBACK_MAIL` (every configuration) only when ignored
`Config/Feedback.local.xcconfig` (copied from `.example`) sets
`FEEDBACK_RECEIVER` into `Info.plist` (tests/captures pass
`FEEDBACK_ADDRESS=feedback@example.com` on the `xcodebuild` command line;
`AndariumPreview` never reads the local file). Logic lives in
`Shared/Feedback/Logic/` (also tested via `AndariumCore`) and strings in the
`Feedback` table; the mail subject prefix and diagnostic info block stay
English.

Requires both subject and details, attaches bug reports (inspectable in a
read-only unextracted archive viewer), screenshots, media, and Files via the
copy-mode picker while rejecting Android package files
(`.apk`/`.apks`/`.xapk`/`.apkm`). Nothing about picked files is logged or
retained after the sheet closes.

### Follow developer on X

Compiled in under `FOLLOW_X` in Release and AltStore builds only when ignored
`Config/Developer.local.xcconfig` sets `DEVELOPER_X_HANDLE` (handle only, never
a URL) and ignored `Config/Local/x-logo.svg` is present (neither is tracked;
build and archive gates verify both). Debug tests/captures enable it with
`FOLLOW_X_HANDLE=example_handle` (drawing the stand-in cross of
`XLogoGlyph.xcassets`, or the maker's logo with `FOLLOW_X_LOGO_SOURCE=local`).
Passive `openURL` row in Info with no tracking, badge or stored state
(`Shared/FollowX/`, `FollowX` string table).

### Update notice

Uses [GuestHost's Update notice](../GuestHost/README.md#update-notice).
Compiled in under `UPDATE_NOTICE` in Release builds only (AltStore has none)
when ignored `GuestHost/Config/Update.local.xcconfig` names a host (Debug tests
pass `UPDATE_SOURCE_HOST` / `UPDATE_SOURCE_PATH`; `AndariumPreview` uses a mock
file). Adds `altstore` and `sidestore` to `LSApplicationQueriesSchemes` (every
build declares `stikdebug` but AltStore), checks at most once daily on Home when
idle and never during runs, tests, or Low Data Mode
(`Live/AppUpdateLaunch.swift`).

### Home toolbar menu

When Send feedback is compiled in, Home replaces the Info button
with a toolbar menu keeping Info's glyph and accessibility label (`Info`,
separator, `Send feedback`; `Shared/HomeMenu.swift`). Without it, Info remains
a plain button and no menu code is compiled.

## Model and storage

`AndariumCore` owns all platform-independent state and rules, tested on the
host (`andarium-core`, [`testing.md`](../docs/testing.md#andarium)); UI
controls are gated on runtime `Capabilities`.

- **Memory.** Bounds and defaults come from the loaded runtime (`MemoryPolicy`),
  with a 1.5 GiB Andarium floor (`Limits.minimumMemoryMiB`). Home and System
  warn above conservative RAM (`MemoryWarning`) and VRAM thresholds
  (`GraphicsMemoryWarning`); launches missing Increased Memory Limit (or with
  insufficient address space for a VM) display a persistent `EntitlementNotice`
  card linking to sideloading setup. A start the host refuses for memory on
  such an installation ends on the failure screen under the same notice: its
  title and How to fix button, a text that points at the button to install
  again (`EntitlementNotice.explaining`), and a report line that names the
  capability. The failure screen's column scrolls where the text size makes
  it taller than the screen.
- **Launch and setup.** Home is one page with or without a guest. Without one,
  its rows are the choices Start sets the guest up with (`AppModel.choices`),
  Root and Network included: the host's defaults (`Guest.fresh`), or after a
  factory reset the choices the guest had; it has no Storage, Snapshots or
  Erase yet, and its Start sets the guest up and starts Android. A person's own
  launch with a guest starts Android at once unless Home has something to say
  first (`Lifecycle.startsAtLaunch`, `AppModel.startAtLaunch`); a harness
  launch starts only as it states ([Automation](#automation)). Factory Reset,
  last in the session's Settings, asks first, powers Android off and erases the
  guest as Erase does; Android's own Erase all data ends the run before the
  guest boots again (`KERNARIUM_RUNTIME_RESULT_FACTORY_RESET`,
  `RunEnd.factoryReset`) and Andarium erases it the same way. Both return to
  Home with the guest's choices; an erase that fails says so.
- **Virtual machines.** A process runs one virtual machine. The ordinary one
  keeps `Library/Guest/` and the install's earlier keys and records; each
  other one (`VirtualMachines.swift`, a name of up to 24 characters in any
  language) is a folder `Library/Guests/<identifier>/` with its own guest,
  snapshots, app catalogue and ADB key.
  People call them profiles. Home has one Profiles row, which names the one in
  use and the one chosen and opens the Profiles sheet (`ProfilesSheet`,
  `ProfilesModel`): each profile is a tree, its root and its snapshots. A root's
  dialog chooses it (`VirtualMachineSwitcher`) or deletes it, and a root with
  neither is no button: the one chosen says in a line that another comes first,
  and the one in use says why as its hint; the plus button
  opens the name sheet (`ProfileNameSheet`), and a successful create chooses the
  new one. A choice is stored for the next start and asks to close and reopen
  Andarium; the application never ends itself. The capsule of a Home without a
  guest (`ProfileLaunchCapsule`) opens the sheet, and the card after an icon
  of another profile's app (`ProfileIconCard`) chooses that profile. Only a
  person's own launch reads the choice (`AppEntry.readsSavedChoice`): one that
  states no launch setting, the JIT, engine, debugger and haptics settings and
  `ANDARIUM_GUEST_INSTANCE` included, and is no test or probe. Every other
  launch, and an erase at launch, acts on the ordinary virtual machine. The one
  in use and the one chosen cannot be deleted; a delete renames the folder
  first, and a start finishes one a kill left. What a run leaves for the next
  launch (the pause marker, the session and start records) belongs
  to the virtual machine that ran, the ordinary one's staying in
  `Application Support`; MetricKit reports, the camera's colour data and the
  install's preferences are shared. A Home Screen icon, Shortcuts
  action or Spotlight entry belongs to the virtual machine it was made in (an
  entry made before there were several belongs to the ordinary one): it opens
  there only, and elsewhere says which virtual machine it is in and shows the
  fallback picture, never this one's artwork; Spotlight and the Shortcuts list
  offer the apps of the one in use. A harness's isolated instance offers and
  opens none. A failed create or delete shows its title and, where the reason
  is Andarium's own (a name taken or too long, the list unreadable), that
  reason, never the system's sentence, which names a folder. Erase deletes the
  guest's files and keeps the virtual machine, its name and the records of its
  icons.
- **The icon's menu.** Holding the application's icon offers Manage Emulator
  (`IconMenu`): Andarium opens on Home and leaves Android off, to change a
  setting or a profile first. Where Android runs, or is starting, it goes on, and
  the session's Settings open over it. The item is set at a person's launch, and
  iOS keeps it.
- **Storage and updates.** Guest data lives in the virtual machine's folder,
  `Library/Guest/` for the ordinary one (`GuestStorage`). The read-only system
  disk stays in the release directory, whose path reaches Linux in a kernel
  argument, so it stays free of the characters `DiskPath` refuses. Android's
  /data and /metadata are the folders `data` and `metadata`, which the runtime
  makes at the first start and shares through darwinfs
  (`android_data_folder_path`, `android_metadata_folder_path`; the bootloader
  message is `metadata/misc`). They have no capacity: the data takes the
  device's free space as Android writes it, and Home shows what the folders
  hold. A guest an earlier version kept on a data disk with /data also in its
  folder is converted by its next start (the disk and its update copies go);
  one that has only the disk must be erased and set up again
  (`StartBlock.dataOnDisk`). Android's shared storage (/sdcard) of a guest
  created with it there (`Guest.sharedStorageInFiles`) is the application's
  `Documents` folder, mounted over Android's media through darwinfs with the
  host's own names (`android_host_media_path`); while the guest runs,
  `SharedStorageWatcher` tells Android what the Files app and other
  applications change there (`shared_storage_changed`) and sends it to
  Android's media index. `InstanceRules.decide` enforces the
  [guest instance contract](../android/lineage-24/README.md#guest-instance-storage),
  cloning both folders across updates until the updated Android boots
  (`StartPlan` is what Home shows of it). Erasing a virtual machine deletes all
  guest data, snapshots, ADB key, installation identity and the shared storage
  folder's contents of a guest that kept its shared storage there. Guests,
  their shared storage included, are excluded from iCloud/computer backups
  unless their record says Include in backups, which no screen offers;
  snapshots are never backed up.
  Set Up removes nothing that holds guest data: it goes on only when a folder
  listing that throws shows none of `InstanceFiles.setUpGuardedNames` (the data
  folder, an earlier data disk and first-release disks, `instance.json`, the
  key store's files, snapshots), and otherwise leaves the folder as it was.
  Home then offers Repair (writes the settings only), Erase, or Try Again for
  an unreadable folder; only a confirmed Erase removes a first-release disk.
- **Snapshots.** APFS clones of the `data` and `metadata` folders plus
  `instance.json` under `Snapshots/` in that folder (`SnapshotStore`,
  `SnapshotDriver`, `SnapshotWords`), retaining installation identity on
  restore and keeping neither the shared storage in the Files app nor the ADB
  key. Create, Restore
  and Delete run only while stopped (Create also requires clean shutdown, no
  pending update, and APFS cloning); each has a single atomic rename commit
  point with startup recovery (`TwoDiskStorage.recoverSnapshots`). Restoring an
  older Android triggers an update on next start; newer Androids or older
  layouts are refused. Rename works at any time. The Profiles sheet lists the
  snapshots of every other virtual machine from its own folder
  (`SnapshotFolder`, `ProfileSnapshots`) and deletes one there, unless that
  folder records an unfinished restore; taking and restoring belong to the one
  in use.
- **Key store records.** `GuestKeyStore` keeps a locked disk's master key
  sealed to the device's chip keys (the `ChipKeys` seam; the application's
  Secure Enclave implementation is not wired yet). `keystore.json` indexes the
  generations; the sealed, code and recovery files name their store and
  generation in both name and header; `instance.json` schema 3 records the
  lock. Lock, re-seal and Erase each write `keystore-journal.json` first
  (objects owned, referenced and retired), and launch recovery rolls an
  unfinished one forward or back by name and header, never deleting a file
  that names another store or generation. The recovery code (15 random
  bytes, typed as 24 Crockford symbols and a check symbol of the same 32; the
  entry folds width forms) is shown only after a fresh owner
  check opens the `code` key and the code opens the recovery file; a start
  never uses that key. An index whose chip keys belong to another app is not
  damaged: the code re-seals it under this app's keys and none of the other's
  is used or deleted. The macOS Android launcher and
  `tools/boot_android.py` refuse such a folder
  ([block devices](../darwin/device/block/README.md#folders-locked-with-andariums-key-store)).
- **Release notes.** Stored in `Shared/WhatsNew.json` and
  `Localization/WhatsNew.xcstrings` (`WhatsNewRules`, `WhatsNewStore`); a note
  names the application as `%@`. The files keep upstream's notes, and the
  application shows those of its own builds only
  (`WhatsNewCatalog.ownReleases`); without any, Info has no such row. Home
  shows a launch-limited ribbon for eligible device/feature entries up to the
  current build, suppressed in harness/test launches. An entry names the
  feature it is about in its `requirement`; Info's history and the ribbon leave
  out an entry about a feature the build lacks (`WhatsNewFeature.decidedByBuild`:
  the JIT, the update notice, and text to speech, which the Android release
  carries as `SystemInfo.supportsHostSpeech`). The notes about the JIT are an
  addition file, `Shared/WhatsNewJIT.json` (`WhatsNewAddition`), with its own
  table, which the AltStore configuration leaves out; its entries join a
  release or take the place of one of its entries.

## Runtime

Andarium drives the Android runtime via `GuestHost`'s loader. A clean Android
power-off releases guest RAM and returns to Home for another start in the same
process; unclean exits, host stops, or `KERNARIUM_RUNTIME_RESULT_MEMORY_REFUSED`
show the end screen and require reopening the app.

- **Screen and lock.** Android's screen never times out by itself: the run
  keeps the device awake while something keeps Android's screen on (a guest
  that names `screen` reports `screen.keep_on`; another is followed by its
  scanout, `guest_display_active`) and until Android has booted, and otherwise
  leaves sleeping to the device's auto-lock. A touch on the display while
  Android's screen is off sends Wakeup (`GuestKey.wakeup`).
- **Background.** As Andarium resigns active, a guest whose host services name
  `background` ends its cached system apps. Backgrounded guests pause
  (`PauseController`) unless set to
  **Keep media playing** (requires `android.media_bridge`; keeps Android
  running screen-off with GPU held via `hold_gpu_when_idle`, background waiters
  frozen via `HeldGPUFreezeSession`, minute write-back, Now Playing + remote
  commands via `MediaBridgeClient` over hostile-guest-bounded ADB stream, and
  `MediaCushionPlan`; disables Android background audio hardening per boot) or
  shown in **Picture in Picture**: Andarium arms a floating window of
  Android's whole display (`LiveBackground` over GuestHost's
  `GuestPictureInPicture`, fed by the runtime's display mirror,
  `set_frame_sink`), which iOS starts as Andarium leaves where the person
  allows it. Its playback audio session does not mix with other audio. At the
  edge a guest that takes `display.mirror` composes every layer itself, its
  storage is written back and its GPU is held until the window shows; while it
  shows, Android keeps drawing, its page cache is trimmed, its vCPUs run at
  background priority while no sound or playing media is reported, and its
  storage is written back every minute. The window's close, a window that does
  not show in 3 s, an audio interruption and the loss of the audio route pause
  the guest. DeviceChecker's Picture in Picture check confirms the window on a
  device. While a running guest is kept behind the edge, or is in front with
  its `GuestNowPlaying` session paused, Andarium holds the audio session active
  (`PauseController.audioSessionHold`, `set_audio_session_hold`, runtime API
  66), since an inactive one takes it out of Now Playing. Both modes close the
  microphone,
  pause on phone calls (`LiveCallProbe`), and can be disabled for testing with
  `ANDARIUM_BACKGROUND_MODES=off`; with `pause`, `media` or `pictureInPicture`
  there a launch states its run's mode over the guest's stored one. Limits: `SILENT` detection (~60 s) is
  guest-wide and counts periods discarded while output is unavailable. Opt-in
  guest coverage: `MediaBackgroundGuestTests`.
- **No Google apps, on purpose.** First-boot screen and every Send feedback
  sheet state that Android ships without Google apps; these are the sole
  strings permitted to name Google (`scripts/localization.py`).
- **Slow start.** After a patience threshold on the pause-aware `GuestRunClock`
  (`SlowStart`), the boot screen offers synced Stop (`RunStop`/`StopSettle`)
  and Send feedback with a masked start log attached. The log includes stage
  times and session-record diagnostics for the current boot, and can quote
  the app's console tail when the record has no output (`BootRecordBinding`).
- **Rescue and time zone.** The release has no recovery image: every start
  boots Android, and a request for recovery is the runtime's to clear before
  the boot that follows. After failed boots Android's RescueParty ends the run
  (`KERNARIUM_RUNTIME_RESULT_RESCUE_PROMPT`, `RunEnd.rescuePrompt`), and Home
  asks Try Again, Erase Data or Cancel; the answer goes to the runtime
  (`kernarium_runtime_loader_answer_rescue_prompt`), and Erase Data empties both
  folders but `misc` and keeps the installation's identity and the shared
  storage in the Files app. Every start passes the host time zone
  (`GuestTimeZone`, [Android README](../android/lineage-24/README.md#time-zone)).
- **Haptics.** On Taptic Engine devices, plays guest vibrator effects over
  vsock 5557 (`HapticsProtocol`) while foregrounded; controlled by the
  per-guest Haptics switch or `ANDARIUM_HAPTICS=0` (neither governs game
  controller rumble).
- **Speech.** An Android release that offers speech protocol version 1 can
  render speech with installed host voices over vsock 5564. The app sends the
  synthesized samples back to Android for playback. Speech has no app
  controls, and speech text is kept in memory for its chunk and absent from
  logs and records.
- **Captures.** Android's screenshots, screen recordings and mirroring
  displays show what the application draws in and over the guest's display:
  SurfaceFlinger asks for it over vsock 5566 while a capture shows it, and
  `GuestCapture` draws the answer from what is on screen
  ([captures](../docs/graphics.md#captures)).
- **Heat and 120 Hz.** Reports only iOS `critical` thermal state over vsock
  5559 (`ThermalProtocol`, hysteresis in `ThermalPolicy`) to cap guest frame
  rate unless Settings' "When hot" is set to Full frame rate
  (`HeatLimitPreference`, `ANDARIUM_HEAT_LIMIT`). The Resolution sheet offers
  "120 Hz" (`HighRefreshPreference`, `ANDARIUM_HIGH_REFRESH`) on `>= 100 Hz`
  screens, at the resolution ticked, where the boot size fits EDID
  ([Display refresh rate](../Kernarium/README.md#display-refresh-rate)),
  throttling to 60 Hz (`MODERATE`) in Low Power Mode or on `< 100 Hz` displays.
- **Game controllers.** Foreground-only HID relay over vsock 5558
  (`GamepadProtocol`) exposing connected controllers (DualSense, DualShock 4,
  Xbox, generic HID) with rumble/light/player LEDs; button presses wake a
  self-suspended guest. [GuestHost](../GuestHost/README.md#rules) owns the
  host controller and rumble implementation.
- **Key store wire.** The guest's key services reach the host over vsock 700
  (KeyMint), 702 (Weaver), 703 (fingerprint) and 704 (bootstrap) in KNKS
  frames (`GuestKeyStoreProtocol`, with its bounds in `GuestKeyStoreRules`
  and the Weaver record in `KeyStoreWeaverRecord`, at most 4096 bytes). The
  golden file `tests/unit/andarium/fixtures/keystore-golden.txt` is the
  contract; the Swift tests and `keystore_protocol_tests.cpp` both read it.
- **Bluetooth controller and LE switch.** `AndariumCore` implements a bounded,
  hostile-guest-safe LE controller and ATT bridge over vsock 5561
  (`HciController`, `BluetoothBridge`, `BluetoothWire`, salted static random
  peer addresses, no pairing) backed by central-only `CoreBluetoothRadio` (no
  background mode, no auto-reconnect, installation Bluetooth identity via
  `ControllerIdentity`, masked logs, `andarium/bluetooth.txt`). Currently
  gated behind `ANDARIUM_BLUETOOTH_LE=on` (`BluetoothLEAvailability`); hidden
  and inactive without it.
- **Permissions.** Location, Microphone and Camera are per-guest choices of
  Off, Ask and On (`PermissionChoice`) under Permissions on Home and in the
  session's Settings; a new guest asks. The guest has a device only while its
  choice is not Off and iOS allows it. On asks iOS at once; Ask asks it the
  first time Android uses the device (`AppModel.guestUses`: the location
  receiver powering on, a recording that begins, runtime API 51, or an app
  opening a blocked camera). A refusal, or access taken away, makes On Ask.
  The microphone and the location change at once in a run.
- **Location.** When-in-use permission only, never background/Always. Feeds the
  [GNSS device](../darwin/device/gnss/README.md) only while foregrounded and
  guest-powered, using a fresh `CLLocationManager` per reading
  (`HostLocation`, `LocationSession`): every change of access, of the choice or
  of the wall clock starts a new reading, which drops the held position and
  ignores a callback of an earlier one; positions are judged on the monotonic
  clock and passed as the class of the reading's grant. An in-session prompt
  shows once per run if the guest requests location while off.
  `andarium/location.txt` never records coordinates, accuracies, timestamps or
  app names.
- **Camera.** The guest always lists the host's cameras (layout composed
  without permission); the choice decides whether the host captures: live only
  while it is not Off and iOS allows it, otherwise blocked (black frames,
  Android's lens cover). A start states it as `android_camera_mode` (runtime
  API 37), blocked with a live session's memory held where iOS has not been
  asked (`BLOCKED_MAY_GO_LIVE`, runtime API 51); a change in a run reaches the
  runtime (`set_camera_mode`), and a release whose guest follows it switches at
  once, any other at its next boot (`CameraModeChange`). Deducts live camera
  memory from the VRAM pool
  (`plan_camera_reserve`, [camera device](../darwin/device/camera/README.md)),
  forwards host body rotation
  ([orientation](../darwin/device/camera/README.md#orientation)), stores lens
  calibration in backup-excluded Application Support, and uses
  `KERNARIUM_CAMERA_SOURCE` on Simulator (opt-in `CameraGuestTests`).
- **Root.** A per-guest switch in Home's Root section (`RootSection`,
  `RootState`), shown only when the bundled release carries root; a change
  applies at the next start, turning it on asks first, and a rooted start that
  ends before Android boots falls back to a non-rooted start using the previous
  `SessionRecord`, with a pause that offers Start in safe mode and Start
  without root (`andarium/root.txt`). A release with KernelSU
  (`KernelSURelease`: the manifest's `root` record `{"kernelsu": {}}`) states
  the switch on every start (`android_kernelsu`, runtime API 52: off, on, or
  safe), which reaches the kernel as a host-private parameter; the KernelSU
  manager and `ksud` are seeds the runtime places in the guest's data before
  its first boot ([Android seeds](../docs/android-seeds.md)), so a start with
  KernelSU has no boot step. A release with Magisk (`RootRelease`, `root/`)
  boots `root/init_boot-magisk.img`
  ([boot selection](../darwin/device/block/README.md#boot-selection)) and
  installs and launches the release's Magisk APK (`RootAppStep`).
- **Input and touch.** Touch and cancellation use
  [GuestHost](../GuestHost/README.md). Every touch that begins in Andarium's
  window passes one place, whichever view takes it (`AndariumWindow`,
  `SessionTouches`): it closes the open side keys unless it is on them, and one
  on Android's screen wakes it; Android gets every touch on its screen, the
  display's and a copy of each one on a view iOS draws there (a web page, the
  native launcher's Home), which Android's owner of that region drops; touches
  on Andarium's own controls do not reach Android. Idle side keys fade to
  Settings' opacity unless accessibility settings keep them solid
  (`SideKeysFade`). Hardware keyboards (HID usages, `CapsLockReconciler`,
  `HardwareInputPolicy`) and iPad pointer/mouse (optional "Use the pointer as
  touch", pointer capture via Game Controller) plug dynamically once booted. An
  Apple Pencil is a stylus Android sees as a pen (pressure, tilt and hover;
  squeeze and double tap where the iPad's Pencil setting leaves them to the
  application), driven by `GuestStylusState` through the runtime's
  `send_stylus` ([input](../darwin/device/input/README.md)).
- **Accessibility.** While the guest's host services offer `a11y` and
  VoiceOver or Switch Control runs, or Settings' Use Without VoiceOver is on,
  the device's assistive technologies read and drive Android through its
  accessibility tree (`GuestAccessibility`; `AndroidAccessibilityTree`,
  `AndroidAccessibilityPlan`, `AndroidAccessibilityBridgeState`): the display
  is a container of the nodes TalkBack would focus, with the device's own web
  views and launcher in their nodes' place; activation clicks, scrolls and
  escape map to Android's actions, VoiceOver's focus is Android's accessibility
  focus, and an editor brings the device's keyboard. Direct Touch makes the
  display one direct-touch element until it is stopped. A guest whose host
  services offer no tree keeps Android's screen reader instead
  ([Android operations](#android-operations)). While VoiceOver runs, Settings
  over a session has the full height only, so that the display behind takes
  none of its touches.
- **Resolution.** Home's System section has a Resolution row: the pixels the
  guest's display will have, with Change opening the Resolution sheet, which
  lists every choice with its pixels and density and, where the screen offers
  it, the 120 Hz switch. The choices (`ResolutionChoices`, `DisplayOptions`)
  are native, half and a quarter of it; the guest's density is 160 dpi a point
  of choice (`GuestDisplayLayout`), so one Android dp is one point at every
  choice. The row states what the next start gives: the scene where it covers
  its screen, else the window less the session's safe area, and a choice
  applies at the next start. The default is half where the system holds the application to 4 GiB
  of memory or less, else native; a stored value that is no choice of this
  screen is read as the nearest one. Native host allocations share the iOS
  process memory limit.
- **JIT and AOT.** On iPhone/iPad (never Simulator, Mac, or Vision Pro), Home's
  JIT status (absent from the AltStore configuration) prepares executable memory
  when StikDebug attaches (or via
  `stikdebug://enable-jit`, `Jit.swift`, `JitDebugger.swift`; Debug builds
  require `ANDARIUM_JIT_DEBUGGER=1` and Release builds honor `=0` for Xcode;
  a build whose launch counts no attached debugger offers no "Turn on JIT"),
  falling back to gadgets when unprepared; JIT cold code runs slower on
  startup/app launches than gadgets
  ([cold code](../darwin/cpu/arm64/jit/README.md#cold-code)). A start by a
  person who turned JIT on that cannot use it asks on the boot screen
  whether to start without JIT (`JitQuestionPanel.swift`); the saved root
  choices stay as the start's action found them until the start goes on, so a
  Stop, or a process that ends there, leaves the card that action answered.
  Start is greyed on Home while Home's call to StikDebug waits. A process whose
  executable is outside its main bundle runs inside a host application
  (`HostedRun`): the "Turn on JIT" call is offered without the `canOpenURL`
  check and names the host's bundle identifier. AOT
  (`UmlArm64Aot.framework`) is always active when embedded (`ANDARIUM_AOT=0`
  disables for harnesses), with per-start choices and whether the process is
  hosted recorded in `start.txt` for bug reports.
- **Motion.** Foreground on-demand accelerometer and gyroscope (plus
  magnetometer with the `compass` host feature; none on Mac/Simulator) over
  vsock 5556 using one process-lifetime `CMMotionManager` (never released
  because Core Motion crashes on deallocation), requiring the
  [motion sub-HAL](../android/lineage-24/README.md#motion-sensors).
  `ANDARIUM_COMPASS_READOUT=1` prints Core Motion diagnostics.
- **Biometrics.** While a normal boot runs, `GuestAuthentication` keeps a
  connection to the image's fingerprint sensor on vsock 5565
  (`AuthenticationStream`;
  [fingerprint sensor](../android/lineage-24/README.md#fingerprint-sensor)):
  it reports whether the device can authenticate its owner with biometrics,
  with a SHA-256 of the biometry domain state, and asks the owner, biometrics
  only, whenever an Android app authenticates.
- **AAC.** The runtime serves the image's AAC components on vsock 5563 with the
  device's AudioToolbox
  ([host audio codecs](../darwin/device/audio_codec/README.md)); the
  application takes no part.
- **Network.** The guest joins no user network. The Network row, on Home after
  Permissions and in the session's Settings, chooses its network for the next
  start (`Guest.network`, the boot request's `network_mode`): Standard, the
  default, mirrors the device's network with the device's own sockets
  (`host_sockets`) and a Wi-Fi lease of the device's address; VPN compatible
  gives Android a network stack of its own whose traffic the device's sockets
  carry, so VPN and firewall apps work; No network leaves Android only its
  loopback ([host network](../darwin/README.md#host-network),
  [Android networking](../android/lineage-24/README.md#networking)). Android's
  network is metered on cellular or Low Data Mode (`NetworkPathWatcher`). An
  Android listener on 127.0.0.1 is reachable on the device's loopback only, one
  on 0.0.0.0 or `::` from the network too
  ([host sockets](../darwin/README.md#host-sockets)).
- **Host services.** While a normal boot runs past sys.boot_completed,
  `HostServices` keeps a connection to vsock 5567, where the iDroid system
  image's `app.iemu.idroid.host` listens (`HostServicesStream`,
  `HostServicesMessage`; the capabilities are lineage
  `protocol/host-services.md`). Through it Android uses the device: the
  clipboard (Android is offered the device's text without it being read, which
  happens only when an Android app reads it); the photo library, add-only, for
  media Android saves (`PhotoExport`); the device's appearance, languages and
  text size; the share sheet as Android's chooser (`AndroidShareTarget`), and
  "Android" in other apps' share sheets (`AndariumShare`, `ShareInbox`,
  `ShareReceiver`); the photo picker and camera (`PhotoPickerBridge`,
  `CameraBridge`, lent as temporary files, `LentFiles`); Quick Look
  (`PreviewBridge`); location providers and geocoding (`LocationBridge`,
  `GeocodeBridge`); Notification Center (`GuestNotifications`); Now Playing,
  Control Center and the lock screen for the guest's media session, its remote
  commands installed only once a session is reported (`GuestNowPlaying`);
  Safari (`SFSafariViewController`) and `ASWebAuthenticationSession` for
  http(s) links and OAuth; Messages, Phone and Mail for sms:, mms:, tel: and
  mailto: links (`GuestLink`); the device's voices as Android's
  text-to-speech engine (`GuestSpeech`, `SpeechBridge`, `SpeechPacer`);
  `UITextChecker` as its only spell checker (`SpellBridge`); and the device's
  keyboard as its input method (`GuestTextInputView`, `GuestTextMirror`), a
  hardware keyboard's keys included, but for an editor that takes keys and not
  text (`GuestKeyboardEditor.takesKeys`), which gets them as key presses. An
  image without the service refuses the connection, which is tried again at
  most every 30 s.
- **WebView.** An Android WebView shows as a web view of the device
  (`GuestWebViews`) in the display-layer region its view leaves; it takes the
  region's touches (copied to the guest, which drops them where the WebView
  names `webview.edges`), and navigation, titles, progress and script results
  go back to the Android app. AndroidX WebKit scripts go into the frames their
  origin rules allow (`WebViewInjection`), and each Android app's pages keep a
  data store of their own. WebKit keeps the stores outside of the guest's
  folder, so an app names its store in its own data (`WebViewStores`): profiles
  do not share web data, cleared data starts an empty store, and one that no
  guest's data or snapshot names any more is deleted. With `webview.api` (`WebViewAPIMessage`) the Android
  app answers dialogs, file inputs and camera, microphone and location
  requests first, and a request for a device the person keeps from Android is
  refused. A client that answers requests itself (`webview.intercept`,
  `webview.proxy`) loads through a loopback CONNECT proxy (`GuestWebProxy`,
  `WebProxyServer`) that admits only the run's credential and ends TLS with
  leaves signed by a P-256 key held in memory for the run, which only such a
  data store trusts. The guest's network mode decides how every data store
  loads (`WebProxyNetworkPolicy`): directly in Standard, nowhere in No network
  or without INTERNET, and through the proxy over the app's guest sockets in
  VPN compatible ([guest sockets](../darwin/README.md#guest-sockets)), with
  names looked up at the guest's name servers (`GuestDNS`, `net.dns`).
- **Native launcher.** While iDroidLauncher holds Android's Home role and the
  host services offer `launcher`, the device draws Home and the multitasking
  cards (`NativeLauncher`, `LauncherMessage`), from the run's first visible
  Home until another app takes the role or the run ends. Home is a Today page
  of the host's own widgets (clock, search, and Open-Meteo weather for the
  location at reduced accuracy, `LauncherWeather`), pages of apps, folders and widgets above the dock, and the App
  Library (`LauncherLibrary`, `LauncherDrawer`), read from the launcher's files
  in the guest's data folder, which only the guest writes (`LauncherFiles`).
  The layout (`LauncherLayout`, `LauncherPlacement`) is a grid of the screen's
  kind (`LauncherHomeShape`: a phone's 4×6 with a dock of four, a tablet's 6×5
  with a dock of six), and every edit goes to the guest as the whole new
  layout. An app's category is its manifest's, else its activities', else the
  answer of Apple's on-device model (`LauncherCategorizer`), else Other;
  nothing about the apps leaves the device. Home moves as iOS's does: its
  search button is the search's field, which a pull down brings out under the
  finger (`LauncherSearchPull`, `LauncherHomeSearchBar`); a long press opens an
  item's menu and lifts the item itself, whose place stays empty until it
  glides into the cell it is dropped on (`LauncherHomeDrag`), and held at a
  side for a second it turns the page (`LauncherPageTurn`). A long press on an
  empty place, or an item taken along, starts the edit mode
  (`LauncherEditMode.swift`): a finger that slides on an item moves it, a
  button on it takes it off Home, and over Android's status bar
  (`LauncherEditStrip`) are the button that ends it and a menu. That opens the
  widget gallery (`LauncherWidgetCatalog`; Android's own widgets join it
  through `LauncherWidgetHosting`, which nothing implements yet), the size of
  the icons, the background (`LauncherWallpaperStore`, kept by the application)
  and every page, to leave out of Home (`LauncherLayout.hiddenPages`), put in
  order or take away. The cards are iOS's app switcher: the app in front keeps
  running under them. In gesture navigation the bottom
  gesture inset is the device's (`LauncherGesture`, `LauncherGestureTrack`,
  `LauncherProjection`), and apps open out of and close onto their icons
  (`LauncherMotionView`, `LauncherSpring`). On a large screen the device draws
  Android's navigation bar (`LauncherBarView`, `LauncherMode`): a tablet's
  dock, which comes out over an app in the place it has on Home, and Slide
  Over (`LauncherSlideOver`), or PC mode's taskbar with desktop
  windows (`LauncherTaskbarView`, `launcher.desktop`), switchable on Home or in
  a running guest's Settings.
- **Free space, statistics, graphics memory, network, notices and records.**
  Low-space resident pause uses shared [GuestHostCore](../GuestHost/README.md)
  thresholds (`HostStorage`, `RunSpace`): a write to Android's folders that the
  device cannot take fails in the guest as a full volume, so the pause is the
  guard, and a start needs room for Android's own writes
  (`RunSpace.startReserveBytes`, `firstStartReserveBytes`). Statistics follow
  [`Kernarium/README.md`](../Kernarium/README.md#statistics) on demand
  (`StatsPreference`, `ANDARIUM_STATS`). Foreground graphics-refusal banners
  and background `GraphicsReclaim` stand down when guest LMK reclaims.
  `NetworkAccessWatcher` (`NWPathMonitor`) surfaces iOS cellular/Wi-Fi denials
  and informs the runtime; system memory-pressure levels show no app notice.
  In-session notices use opaque high-contrast cards (`Shared/NoticeBacking.swift`).
  `PreviousSession`, `ExitReports` (MetricKit), `StallRecord`,
  `GraphicsWaitRecord` and `GuestProcFiles` attach bounded, identifier-masked
  records to bug reports.

## Android operations

Andarium connects to `adbd` over private vsock port 5555 (`AndariumCore/Adb`)
using a device-only, non-synchronized RSA-2048 Keychain key (`AdbKeyStore`)
authorized via `android_adb_public_key`.

- **Android's screen reader.** For a guest whose host services offer no
  accessibility tree, a screen reader is on while TalkBack is, or
  another accessibility service is bound that has asked to explore by touch
  (`ScreenReaderState.isOn`, read in the guest once Android has booted); the
  display's direct touch, the card, the Settings switch and the side keys
  follow that one answer. The guest's record (`ScreenReaderChoices`, erased with
  the guest) holds the reader last in use and the services seen to be no
  reader, so the switch turns off the reader in use and turns on that one again
  or TalkBack, and leaves a reader it cannot tell from other services to
  Android's own settings; a reader whose package is gone is never written, and
  one that does not bind is replaced by TalkBack for the rest of the session
  without being forgotten. Under VoiceOver with no reader on, a card offers to
  turn one on; declining holds for this run or for this guest. A system with
  no reader shows the switch as unavailable. For a guest whose host services
  offer the tree, Settings' Accessibility section holds Use Without VoiceOver,
  Direct Touch and Android's Accessibility page instead: the system image has
  no screen reader, and its text-to-speech is the host services'
  ([Android README](../android/lineage-24/README.md#accessibility)).
- **Create bug report and Install APK.** Bug reports append container-scrubbed
  session and MetricKit records under `andarium/` (`BugReportAttachments`).
  Single APKs stream with host/guest space and 4 GiB checks, prompting once for
  `--bypass-low-target-sdk-block` only on `INSTALL_FAILED_DEPRECATED_SDK_VERSION`.
  An install that the package manager has answered, and a batch of imports
  once its last file has its name (once for the batch, not for each file), ask
  the guest to write its storage back (`GuestWriteBack`).
  The action waits for the guest's reply and the host's flush together for five
  seconds at most; a run has one request outstanding, and one made for an
  earlier run is dropped. A request that is not confirmed is logged and never
  fails the action. A batch asks through the operations it began with, so one
  that a restart or the run's end cut short asks nothing of the guest that
  follows (the person's own cancel still asks once). The boot's Magisk app
  install asks without waiting, so that the 45 second limit of its step counts
  the install alone.
- **Split app containers.** Installs `.apks`, `.xapk` and `.apkm` (never `.zip`
  or `.aab`) in place via bounded `ZipArchive` (`ApkContainer`, `BundleTable`):
  matches bundletool `toc.pb` variants and install-time asset packs strictly to
  the guest, streams splits into one PM session (abandoning on cancel/error),
  and copies verified OBBs only to `Android/obb/<package>/` (other data paths
  ignored; partial OBB failure reports a warning).
- **Add to Home Screen.** Exposes launchable Android apps via `@available(iOS
  27.0, *)` App Intents (`OpenAndroidAppIntent`, `AndroidAppStore`) backed by
  `kernarium_apps`, caching flattened host-rendered icons and supporting
  optional Spotlight indexing (`andarium-open-intent-availability`). On Mac,
  Vision Pro, and iOS 26, no Home Screen tiles/entities are exposed.
- **File browser.** Browses, imports and exports `/storage/emulated/0/` once
  mounted (`LiveGuestFiles`, `AdbSync`, serialized with APK install and bug
  reports). Imports write to hidden `.andarium-*.part` files, atomically rename
  and trigger MediaStore indexing, with `PartialFileSweep` cleaning interrupted
  partials on later boots; transfers stop on backgrounding.
- **ADB over network.** Off on every launch, never persisted, requires guest
  USB debugging; it neither requests nor checks the iOS Local Network
  permission (its listener is a plain socket). `AdbNetworkBridge` listens on
  IPv4 TCP 5555, or the port from 1024 through 65535 the person chooses under
  the switch (`AdbNetworkPort`, kept across runs), and relays up to 8 raw
  connections (including `127.0.0.1`, not `::1`) to fresh vsock streams while
  foregrounded; guest `adbd` handles authentication. A listener iOS ended while
  the application was suspended is opened again when Andarium is active.
- **ADB Keys.** Under the switch, the page lists the lines of the guest's
  adb_keys, their authority whoever added them
  ([Android README](../android/lineage-24/README.md#debugging-and-adb)), while
  the guest runs and its host services offer `adb.keys`: without the
  application's own key, adding the keys pasted from an `adbkey.pub` and
  removing one, which ends its sessions. The keys live in the guest's /data,
  so Factory Reset removes them.
- **Port forwarding.** Settings > Developer > Port forwarding keeps up to 16
  forwards from a TCP, UDP or TCP and UDP port on this device to a port in
  Android, each optionally open to other devices. The guest record's
  `portForwards` and `portForwardingOn` (the switch for all) hold them, and
  `AppModel+PortForwarding` saves only what the runtime reports applied. A
  runtime carries the feature by supplying `RuntimeDriver.portForwarding`
  (`PortForwardingSource`); without it Settings has no entry. `LiveRuntime`
  supplies `LivePortForwarding` over runtime API 63, which keeps the runtime's
  list the guest's forwards. The Simulator preview and Debug tests play
  `ScriptedPortForwarding` instead. Forwards, TCP and UDP, need no Local
  Network permission.
- **Privacy.** Required-reason APIs added by these operations are DiskSpace
  (`E174.1`) and FileTimestamp (`3B52.1` on import, `C617.1` on export).

### Reporting a problem

Public reports go to GitHub issues with version/build, install route and Apple
ID kind, device/OS, JIT status, changed settings and reproduction steps. Never
attach a bug report to a public issue: Android's report carries accounts,
installed apps, notifications, logs, location, serial number, ADB key, time
zone and `eth0` MAC (never Bluetooth values;
[installation identity](../darwin/device/block/README.md#installation-identity)).
Send bug reports privately via Send feedback and reference the GitHub issue
number; builds without a feedback address report in the issue alone.

## Acknowledgements

The [shared acknowledgements model and views](../GuestHost/README.md#home-and-start)
use Andarium's resource and catalog.
Info covers linked libraries, including LLVM on the Simulator. The
`scripts/acknowledgements.py --verify` check compares the bundled notices
with pinned sources and accepted artifact records. The tooling test checks
the rendered digests and framework and prefix coverage. Magisk and BusyBox
appear only when the bundled release carries Magisk's root (`requires_root`,
`AppModel.rootKind`). Each seed of the release (the applications and files the
host places in `/data`) is a project of its own with the licence text the
release acknowledges it by (`seeds/notices.json`), and a copyleft one says
where its source is. AOT translated
library notices come from the AOT artifact's `licences.json` ("Translated
system libraries" under AOSP, shown only when `UmlArm64Aot.framework` is
embedded) and their digest is verified at archive time.

## Languages

Supported in English, Simplified Chinese, Traditional Chinese (Taiwan),
Japanese, Spanish (Spain) and Arabic via String Catalogs (`Localization/`,
`AndariumCore`, and conditional `JIT`, `Feedback`, `FollowX` tables excluded
when their feature is absent). The language set belongs to the application:
`scripts/localization.py` holds Andarium's catalogs and project to these six
(a seventh language, or a catalog the script does not list, fails the check), and
another application's catalogs keep their own; the shared GuestHostCore catalog
follows Andarium's six. A text that names the application takes the name as
an argument (`AppName.display`) and never writes it.
Terminology rules: "virtual machine" = 虚拟机 / 虛擬機器 / 仮想マシン /
máquina virtual / الجهاز الافتراضي; "profile" = 环境 / 環境 / プロファイル /
perfil / بيئة (not 配置文件, 設定檔 or 个人资料, which read as a settings file
or as personal data, nor ملف شخصي);
Simplified Chinese uses 存储空间 for guest storage (keeping
Apple's 储存空间 for iOS Settings), uses 你, omits spaces around Latin text, and
keeps spaces before numeric units; Spanish uses the informal tú and says ordenador
and instantánea (snapshot); Arabic is Modern Standard Arabic in the words of
Apple's own iOS, addresses no one by gender (a verbal noun or an impersonal
form, never a command), has the six plural categories and a count in words
for zero, one and two, writes Western digits and « » quotes, starts a line
that opens with Latin, a digit or an argument with a right-to-left mark and
isolates every `%@` with U+2068 and U+2069 (a Latin name with its argument,
"iOS %@", as one piece) so names, versions and paths read in order, and keeps
a number with its Latin unit by a no-break space (U+00A0, which the check
requires); Apple's capability names (Increased Memory Limit,
Extended Virtual Addressing), the unit "dpi" and the label "Root" stay English
in every language (`required` in `Localization/english-only.json`; the check
fails a value that translates them, or holds one only inside a longer word);
logs, bug reports and technical identifiers stay English.
Cards/alerts and the failure screen's headline and text pass
`String.keepingTogether` (`LineBreaksTests`).

Right-to-left languages mirror the interface (navigation, rows, chevrons,
menus, progress), but not the Android picture and its touch mapping, nor the
side keys and fold hinge, whose sides are physical edges of the device. A view
that belongs to the guest applies `physicalSides()` (`PhysicalLayout.swift`) and
sets its text back to the reading direction with `readingDirection(_:)`; a
graph with time (`Sparkline`) runs left to right, and a license text and the
details block of a feedback mail start at the left. The ruler (`GuestRuler`)
mirrors as a slider does: its values rise from right to left, and its drawing,
drag, taps and VoiceOver's adjust agree; the rail of a profile tree
(`RailCanvas`) stands where the text starts. A symbol that points the way
(`chevron.forward`, `arrow.up.forward`) follows the language; `chevron.right`
and `arrow.up.right` do not. A line the code builds from Arabic words and a
figure with its Latin unit goes through `MixedDirectionText.line`, which
isolates each piece and starts the line right to left in such a language and
changes nothing in another.
`RightToLeftUITests` compares the Android picture, the side keys, the ruler and
the profiles' rails in English and Arabic.

Validation gate: `scripts/localization.py check` and, after building `Andarium`
and `AndariumPreview` with `SWIFT_EMIT_LOC_STRINGS=YES
FEEDBACK_ADDRESS=feedback@example.com FOLLOW_X_HANDLE=example_handle`,
`scripts/localization.py sync --check --stringsdata <DerivedData>`; the
`andarium-core-localization-sync` tooling test checks `AndariumCore`'s table.
Verify new screens under Xcode's Accented Pseudolanguage.

## Automation

Harness launches (`xcrun devicectl device process launch` with `DEVICECTL_CHILD_`
variables) drive state without UI interaction. The harness controls are in
[LaunchEnvironment.swift](Andarium/Live/LaunchEnvironment.swift), and
[ConsoleReport.swift](Andarium/Shared/ConsoleReport.swift) owns console report
lines. See [Kernarium's automation runs](../Kernarium/README.md#automation-runs)
for runtime overrides specific to the Android automation build.

UI probes can open a guestless session. Harness instances isolate guest data
under `Library/TestGuests/` and support low-space pause testing; the device
runner and the JIT debugger refuse an Andarium launch that names none
(`ANDARIUM_GUEST_INSTANCE`), and so does the UI automation script's `launch`
unless it says `--ordinary-vm`. `ANDARIUM_ADB_KEY`, one line of a computer's
`adbkey.pub`, opens a named test guest to that computer once Android has booted
(its key trusted, USB debugging and ADB over network on;
[AdbKeyLaunch.swift](Andarium/Live/AdbKeyLaunch.swift)): `adb connect` then
reaches a device that is on no cable, at an address the console names, with a
release runtime and nobody at the screen. The device
[Android runner](../tests/perf/run_ios_device_android.py) pairs with the
[JIT debugger](../tests/integration/support/ios_jit_debugger.py). With
`--authorized-adb` the runner also supports release runtimes when the named
test guest already trusts the shared adb server's key.

On Apple silicon Macs, launch via `xcodebuild test -scheme Andarium -destination
'platform=macOS,variant=Designed for iPad'
-only-testing:AndariumTests/AutomationHoldTests` with `TEST_RUNNER_`-prefixed
variables and `TEST_RUNNER_ANDARIUM_HOLD_SECONDS`
([`docs/testing.md`](../docs/testing.md#andarium)).

The container's `Documents` is the harness's, beside the shared storage a guest
keeps there: Andarium deletes no file in it that it did not create, other than
an erased guest's shared storage. `Library/Guest/` and the virtual machines in
`Library/Guests/` belong to Andarium. Local network permission prompts require user interaction
(`run_ios_device_android.py --wait-active`).
