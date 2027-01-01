# Mainline Linux 6.18 source policy

This directory owns the maintained stable Linux 6.18 source pin and its
identity, the kernel configuration overlays, the standalone build policy, and
the accepted artifact descriptors.

The source is the `linux` submodule, branch `iemu/linux-6.18` of the
[iemu-linux](https://github.com/iemu-app/iemu-linux) fork: Linux stable 6.18
with the Darwin UML commits on top. The x86_64 userspace slice has its own
submodule, `slices/x86_64/linux` on branch `iemu/linux-6.18-x86_64`, whose
history is this line's branch plus the slice's commits. The outer repository
pins each submodule's commit; [`source.env`](source.env) records what that pin
cannot say without the submodule: its tree, the final tree an artifact is
accepted by, the upstream release commit and tree it starts from, and the count
and digest of the commits between them, which an Android release records. The
[slice's `source.env`](slices/x86_64/source.env) records only its tree and takes
this line's upstream identity. The bridge ABI identity is
[`../common/abi/identity.env`](../common/abi/identity.env). The commit a kernel
release names and binary hashes are observations.

One tree builds two products: the Linux product (arm64 and x86_64 userspace
slices) and the [Android product](#android-product) (arm64 with
`config/android.fragment`). Every guest page is 4 KiB on a 16 KiB Darwin host
page. Shared kernel contracts live in [`../common/README.md`](../common/README.md);
Virtio video wire contracts live in [`../common/video/README.md`](../common/video/README.md).

## Source checkout and changes

Only kernel work checks the submodules out; Apple builds and the other tests
never need them. Linux must be on a case-sensitive filesystem:

```sh
git submodule update --init kernel/mainline-6.18/linux
git submodule update --init kernel/mainline-6.18/slices/x86_64/linux
```

To build from another checkout, copy `source-location.conf.example` to the
ignored `source-location.conf` and set its single absolute
`UML_KERNEL_SOURCE_DIR` value; the build still requires the slice's recorded
tree.

A kernel change is a commit on the line's branch, which stays linear on its
upstream release commit: amend, reorder, add or drop commits there, then rebase
the slice's branch onto the result. Push both branches to iemu-linux before the
outer commit that moves the gitlinks, keeping a rewritten branch's previous tip
under another ref so that every earlier pin stays fetchable, and record the new
trees and the commit digest with:

```sh
kernel/common/tooling/kernel_source.py record
kernel/common/tooling/kernel_source.py check
```

`check` proves every record against each checked-out submodule; the
`kernel-source-identity` test runs it. The slice replaces the arm64 port's
ptrace, signal, TLS, syscall, and ELF files wholesale, so a line commit that
edits them is resolved against the slice's versions when its branch is rebased,
and the slice's artifact is rebuilt. Moving to a new stable point release
rebases the line's branch onto that release's commit, updates the upstream
values of `source.env`, and records the rest as above. The commits are
iemu-specific and never submitted upstream.

A commit stays on the slice's branch rather than the line's only when the
target product does not exist on arm64; the list under [x86_64 userspace
slice](#x86_64-userspace-slice) gives each reason. A commit that only one
product exercises is gated by its configuration, as the list under
[Android product](#android-product) shows.

## Kernel configuration

Builds start from [`kernel/common/config/darwin-uml.fragment`](../common/config/darwin-uml.fragment),
apply `config/mainline.fragment` (Linux) or `config/android.fragment`
(Android), run `olddefconfig`, and verify every requested symbol resolved as
declared. Fragment comments explain individual options. Loadable modules,
hostfs, and kernel IP autoconfiguration are disabled; zswap allocates no pool
until backing swap is active; Virtio vsock is built in (CID 2 to host, CID 1
loopback). `guest-kernel-config` verifies these settings.

Every product builds in the game-controller interfaces: the shared fragment
enables `UHID`, `HIDRAW`, `INPUT_EVDEV`, `INPUT_UINPUT`, `HID_MICROSOFT`,
`HID_PLAYSTATION`, `NEW_LEDS`, `LEDS_CLASS`, `LEDS_CLASS_MULTICOLOR`, and
`INPUT_FF_MEMLESS`. The Linux overlay adds `INPUT_JOYDEV` and `NTSYNC` for both Linux
slices.

`build/build-kernel.sh --lockdep` applies `config/lockdep.fragment` for
scratch lock-checking builds selected via
`UML_MAINLINE_618_KERNEL_ARTIFACT_DIR`; never accept a lockdep build.

### Kernel self-protection

Every product builds with `CONFIG_STACKPROTECTOR_STRONG` and
`CONFIG_HARDENED_USERCOPY` (checked against the whole stack since UML arm64
lacks `HAVE_ARCH_WITHIN_STACK_FRAMES`). Three Android CTS `KernelConfigTest`
symbols do not exist on `arch/um` and remain documented deviations:

- `CONFIG_ARM64_SW_TTBR0_PAN`: guest user memory lives in a software MMU
  reached only through uaccess; stray kernel accesses fault and panic.
- `CONFIG_UNMAP_KERNEL_AT_EL0`: the software MMU maps no kernel memory into
  guest address space; `meltdown`/`spectre_v2` is not advertised because guest
  and kernel share host predictors.
- `CONFIG_RANDOMIZE_BASE`: the macOS native window uses fixed
  `DARWIN_UML_MACOS_NATIVE_ADDRESS`.

### Kernel stacks

Every product uses 64 KiB virtually mapped task stacks
(`CONFIG_KERNEL_STACK_ORDER=4`) with unmapped guard regions and
`CONFIG_SCHED_STACK_END_CHECK` so overruns panic immediately. Each vCPU carrier
uses a separate 128 KiB host signal stack.

## x86_64 userspace slice

`slices/x86_64/config/userspace.fragment` follows the Linux overlay, and the
slice's source is its own branch. The kernel remains native arm64 while running
x86_64 and i386 userspace (never arm64/AArch32, never Android), turns off
`UML_ARM64_SME`, and enables `UML_DARWIN_MM_SHARED` for the x86-64 JIT.

Signals, `RFLAGS`, exceptions, ptrace, and syscall dispatch (plus
syscall-user-dispatch for Wine) follow x86 Linux
(`run_guest_x86_64_rflags.py`, `run_guest_x86_64_exceptions.py`), with these
deliberate differences:

- `RFLAGS.IF` is always set (signal return restores only `FIX_EFLAGS`).
- Hardware breakpoints are absent: DR7 writes enabling them fail with `EINVAL`.
- `modify_ldt()` refuses 16-bit segments; guest entries pass LDT and i386 TLS
  descriptors through the bridge ([common README](../common/README.md)).
- Host execution limits follow the x86-64 gadget engine
  ([README](../../darwin/cpu/x86_64/gadgets/README.md)); distribution-wide
  compatibility requires separate guest qualification.

Slice-only reason: the slice's commits (i386 tasks, x86 `/proc/cpuinfo`,
`modify_ldt()`, CS/SS signal state, `RFLAGS.TF`, x86 ptrace, page-fault P bit,
and `flush_dcache_folio()` for x86 code writes) apply only to x86 userspace and
are not built into arm64 or Android kernels.

## Android product

The LineageOS 24 (Android 17) kernel is this line's arm64 tree with
`config/android.fragment`. It is built-in-only (`CONFIG_MODULES=n`), requires
[`config/android-required-builtins.txt`](config/android-required-builtins.txt)
(including `CONFIG_COMPAT` and `CONFIG_KUSER_HELPERS` for 4 KiB-aligned
`armeabi-v7a`) and rejects
[`config/android-forbidden-options.txt`](config/android-forbidden-options.txt).
The Android product keeps NT synchronization disabled.

What is the same at every start of Android, kernel arguments and `androidboot`
properties, is built in from
[`config/android.bootconfig`](config/android.bootconfig). The kernel puts the
former before its command line, and Android's init reads the latter from
`/proc/bootconfig`, before the command line: a property that a launch states itself
must not be in the file. The release's
[`kernel-command-line.txt`](../../android/lineage-24/support/boot/kernel-command-line.txt)
keeps what a launcher reads or replaces.

The rootfs product is independently owned by
[`../../android/lineage-24`](../../android/lineage-24/README.md).

The overlay carries Android's 6.12 base options supported by `arch/um`, plus
`PLAYSTATION_FF` for the host game-controller UHID relay,
and omits other ACK out-of-tree features (ashmem, dm-default-key, per-UID I/O
stats, Binder RT-PI, wakeup reasons): `/dev/ashmem` is absent (`sys.use_memfd`
must be set). Boot keeps RCU expedited until boot
completes ([LineageOS README](../../android/lineage-24/README.md#android-product)).

The shared `CONFIG_DRM_VIRTIO_GPU_UML_COLOR` commit (default n) is enabled only
here; the desktop product keeps the sRGB-only display.

Commits that change behavior only when the Android overlay switches them on, or
only under Android's SELinux policy, depend on the Android guest OS:
`CONFIG_UML_VNC_INPUT_TOUCHSCREEN` (desktop needs tablet buttons/wheel),
`CONFIG_DRM_VIRTIO_GPU_STANDARD_FORMATS` (Android scans out RGBA/RGBX directly),
SELinux `memfd_class`, SELinux-default PSI trigger privilege,
`CONFIG_CGROUP_V1_ATTACH_SYS_NICE`, `CONFIG_FUSE_CANONICAL_PATH`,
`CONFIG_FUSE_PASSTHROUGH_ANDROID`, `CONFIG_NETFILTER_XT_MATCH_QUOTA2`,
`CONFIG_NETFILTER_XT_TARGET_IDLETIMER_NL_MSG`, and `CONFIG_INCREMENTAL_FS`.
Commits only the Android product exercises (`XFRM_SPI_PER_DESTINATION`,
`accept_ra_rt_table`) are inert in a Linux guest. The Darwin network modes
(`darwin_net.mode=`, [network modes](../../darwin/README.md#network-modes)) are
the guest OS's choice of the host, not the product's: every product builds the
host mirrors and the proxy.

### Root variant

`build-kernel.sh --product android --kernelsu` applies
[`config/android-kernelsu.fragment`](config/android-kernelsu.fragment) last
and builds the product's root variant, with KernelSU built in: ReSukiSU's
driver in `drivers/kernelsu`, at the upstream commit its Kbuild names, serving
the official KernelSU manager and ksud unmodified. It reports their userspace
interface version (`KSU_UAPI_VERSION`, 5), which they require to equal their
own. The kernel calls the driver's manual hooks
(`include/linux/kernelsu_hooks.h`) from exec, `faccessat`, the stat calls of
both ABIs, `read`, `setresuid` and `reboot`, because arch/um has no kprobes and
its system call tables are read-only; it offers neither the run-time patching
`selinux_hide` nor the preinit runner. The driver trusts only the official manager's
signing certificate, which the fragment names, and recognises a manager only as a
package installed in `/data/app`, where an iDroid release places it as a
[seed](../../docs/android-seeds.md#package-seeds); a `base.apk` whose directory
listing reports no type, as darwinfs reports every file, is a candidate too.
The driver starts only when the host passes the host-private
parameter `hostpriv.ksu=1`, or `hostpriv.ksu=safe` for KernelSU's safe mode
([host-private boot parameters](../../darwin/README.md#host-private-boot-parameters));
otherwise it logs nothing, and each hook is one untaken branch. The overlay
names nothing but KernelSU's symbols and no other fragment names one, so the
kernel without it carries no KernelSU and every other change of these commits
is compiled out (`kernel-config-fragments`). Both kernels publish in the `android-6.18`
family; the iDroid build refuses a kernel whose KernelSU settings differ from
its Root choice, and the accepted Android kernel must be the variant the
accepted release's Root choice names.

The iOS runtime framework is `KRuntime_Android_6_18_4K`
([Kernarium](../../Kernarium/README.md#runtimes-and-runs)).

## Standalone build and publication

Build each kernel out of tree:

```sh
kernel/mainline-6.18/build/build-kernel.sh --slice arm64 --build /case-sensitive/build-arm64
kernel/mainline-6.18/build/build-kernel.sh --slice x86_64 --build /case-sensitive/build-x86_64
kernel/mainline-6.18/build/build-kernel.sh --product android --build /case-sensitive/build-android
kernel/mainline-6.18/build/build-kernel.sh --product android --kernelsu --build /case-sensitive/build-android-kernelsu
```

Publish with `build/publish-artifact.py` (`--product android` for Android; see
`--help`), which requires a clean source at the tracked final tree holding the
pinned commit, validates policy and ABI/ELF geometry, and strips DWARF
([Toolchain](#toolchain)). It never builds, fetches, or changes a checkout.

`artifacts/accepted-4k.env`, `slices/x86_64/artifacts/accepted-4k.env`, and
`artifacts/accepted-android-4k.env` independently select publications under
`.build/kernel/artifacts`; configure fails on any manifest mismatch. The Android
kernel keeps the `android-6.18` family name; advancing it must not rebuild or
invalidate the Android rootfs release. Apple products consume only
validated bundles and never inspect kernel source or Kbuild state.

On Release archive, [`scripts/check-embedded-artifacts.py`](../../scripts/check-embedded-artifacts.py)
verifies that each descriptor's final tree matches the `UML_KERNEL_FINAL_TREE`
that `source.env` of the line (and of the x86_64 slice) records, the packaged
kernel matches its descriptor and requested config symbols, and the banner
records `kernarium@kernarium`. It reads no kernel checkout. Manifests record no
config digest, so removing a symbol from a fragment is not caught
automatically.

## Toolchain

`build/toolchain/darwin.env` owns compiler defaults and Darwin host-tool shims.
Linux 6.18 requires `__counted_by` type-expression support (preflight checks
this; select a matching upstream LLVM via `UML_KERNEL_*` if Apple's compiler
lacks it). BTF generation requires pahole (v1.29+) and static libelf from
`kernel-host-tools` ([dependencies README](../../dependencies/README.md)) via
`UML_KERNEL_HOST_TOOLS_PREFIX` (or `UML_KERNEL_PAHOLE`), never from `PATH`.

Kernels link with full DWARF 5 (for pahole) and frame pointers
([common README](../common/README.md)); publication strips `.debug_*` sections
while retaining `.BTF`, `.dynsym`, function/data symbols, and `System.map`.
Ordinary checks run `kernel/common/abi/sync.sh --verify`
([`../common/abi`](../common/abi/README.md)).
