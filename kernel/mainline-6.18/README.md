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

The line builds two products from one tree. The Linux product is the desktop
kernel: the arm64 kernel and the x86_64 userspace slice. The
[Android product](#android-product) is the arm64 kernel of the LineageOS 24
(Android 17) guest, which differs from the Linux product only in its
configuration overlay. Every guest page is 4 KiB; the Darwin host page is
16 KiB. The Virtio video decoder and encoder are built into every product
([wire contract](../common/video/README.md)).

The contracts every product shares are in the
[shared kernel README](../common/README.md). This README keeps the line's
policy, its overlays, the x86_64 slice, and the build.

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

The shipped policy is the shared
[`kernel/common/config/darwin-uml.fragment`](../common/config/darwin-uml.fragment)
plus the product overlay, `config/mainline.fragment` for Linux or
`config/android.fragment` for [Android](#android-product). The build copies the
shared policy as the starting `.config`, applies the overlay, runs
`olddefconfig`, and verifies that every requested symbol resolved as declared.
Each fragment's comments give the reason for its settings; the Linux overlay
holds only what differs from Android. Loadable modules and hostfs are disabled,
kernel IP autoconfiguration is disabled (guest images start their own DHCP
client), and zswap allocates no pool until the guest activates backing swap, so
launchers must not count it as guest memory. Every product builds the Virtio
vsock transport in, so a stream to CID 2 goes to the host while CID 1 still
loops back. `guest-kernel-config` checks these settings in Linux and Android
guests.

`build/build-kernel.sh --lockdep` also applies `config/lockdep.fragment` last
for a lock-checking probe. Publish such a kernel only to a scratch output root
and select it through `UML_MAINLINE_618_KERNEL_ARTIFACT_DIR`; it is never an
accepted artifact.

### Kernel self-protection

Every product builds with `CONFIG_STACKPROTECTOR_STRONG` and
`CONFIG_HARDENED_USERCOPY`, as Debian and the Android GKI do. UML arm64 has no
`HAVE_ARCH_WITHIN_STACK_FRAMES`, so a stack copy is checked against the whole
stack, not the frame; LKDTM confirms the canary and bounds checks.

The Android CTS `KernelConfigTest` also asks for three symbols arch/um does not
have. The product keeps the three tests as documented deviations:

- `CONFIG_ARM64_SW_TTBR0_PAN`: the kernel is native host code, and guest user
  memory is a software MMU reached only through uaccess; a kernel access to a
  guest user address outside uaccess faults and `segv()` panics.
- `CONFIG_UNMAP_KERNEL_AT_EL0`: the software MMU maps no kernel memory into any
  guest address, so EL0 cannot name one. The `meltdown`/`spectre_v2` alternative
  is not offered, because guest and kernel share the host core's predictors.
- `CONFIG_RANDOMIZE_BASE`: the macOS native window starts at the fixed
  `DARWIN_UML_MACOS_NATIVE_ADDRESS`. Randomising it is a change to the host's
  `prepare_native_kernel_layout()`, not a kernel option, and is not done.

### Kernel stacks

Every product uses 64 KiB task stacks (`CONFIG_KERNEL_STACK_ORDER=4` with 4 KiB
pages), virtually mapped with an unmapped guard region around each, and
`CONFIG_SCHED_STACK_END_CHECK`. The deepest use measured under each product's
heaviest workload was about 26 KiB, a margin of 2.5x or more. An overrun faults
on the guard region or trips the end check and panics; it never corrupts
silently. The signal stack the host gives each vCPU carrier is separate: 128 KiB
from `malloc`.

## x86_64 userspace slice

The slice's `slices/x86_64/config/userspace.fragment` follows the shared policy
and the Linux overlay, and the slice's source is its own branch. The kernel
still runs UML kernel mode as native arm64, but its userspace ABI is the x86
family: it accepts x86_64 and i386 tasks and never arm64 userspace or AArch32.
Android does not consume the slice's commits. The slice turns off `UML_ARM64_SME`, since
x86 tasks have no SME state, and keeps the shared mm-shared mark for the x86-64
JIT.

Signals, `RFLAGS`, exceptions, ptrace registers, and debug registers follow x86
Linux for both ABIs; `tests/integration/x86_64/run_guest_x86_64_rflags.py` and
`run_guest_x86_64_exceptions.py` compare them with native values. The
deliberate differences are:

- A task always runs with `RFLAGS.IF` set: `execve()` starts it with 0x202, the
  host sets IF on every entry, and a signal return restores only `FIX_EFLAGS`.
- There are no hardware breakpoints: a DR7 write that enables one fails with
  `EINVAL`, so gdb's hardware watchpoints and `hbreak` fail while software
  watchpoints, breakpoints, and single steps work.
- `modify_ldt()` refuses 16-bit segments, as an x86-64 kernel without
  `CONFIG_X86_16BIT` does, because the host runs no 16-bit code. Every guest
  entry hands the LDT and the i386 TLS descriptors to the host (bridge ABI 20,
  see the [common README](../common/README.md)), whose segment model raises the
  selector and limit faults.
- Host instruction execution is qualified against the pinned FEX handwritten
  x86-64 corpus; distribution and complete Linux syscall compatibility need
  separate guest qualification. The host's limits on exceptions are the gadget
  engine's ([README](../../darwin/cpu/x86_64/gadgets/README.md)).

The x86-family syscall dispatch is generated from the pinned Linux 6.18
`syscall_64.tbl` and `syscall_32.tbl`, retaining every slot through 469, and the
entry path provides syscall-user-dispatch so Wine can interpose its NT syscall
range. The slice's commits (the dedicated slice, i386 tasks, `/proc/cpuinfo`
for the emulated CPU, `modify_ldt()`, CS/SS through signals, `RFLAGS.TF`
single-step, x86 ptrace layouts, the page-fault P bit, and the
`flush_dcache_folio()` hook) live only on its branch because only x86 tasks
have an LDT, selectors, or those layouts, and only an x86 core runs the new
bytes of a page-cache or anonymous frame after a kernel write, where arm64 needs the
program's own cache maintenance; the arm64 kernels and Android build none of
them.

## Android product

The kernel of the LineageOS 24 (Android 17) guest is this line's arm64 tree with
`config/android.fragment` in place of `config/mainline.fragment`. It is
built-in-only (`CONFIG_MODULES=n`, no `.ko` or DLKM payloads), and Android's
32-bit libraries are 4 KiB aligned. The product is owned by
[`../../android/lineage-24`](../../android/lineage-24/README.md); the kernel and
the rootfs release are selected independently.

The kernel build (`--product android`) and the release verifier require every
symbol of [`config/android-required-builtins.txt`](config/android-required-builtins.txt)
to be `y` and every symbol of
[`config/android-forbidden-options.txt`](config/android-forbidden-options.txt)
to be absent. `CONFIG_COMPAT` and `CONFIG_KUSER_HELPERS` are required builtins,
so an armeabi-v7a process runs once the host's engine implements AArch32. The
overlay carries every option of Android's 6.12 base list that arch/um can
provide, and `android.fragment`'s comments give each setting that differs from
the Linux overlay. The product carries none of ACK's other out-of-tree features
(ashmem, dm-default-key, per-UID I/O statistics, Binder real-time priority
inheritance, wakeup reasons): native code that opens `/dev/ashmem` fails, since
the product sets `sys.use_memfd`, and the recovery image must set it itself.
Boot keeps RCU grace periods expedited until it completes, as the
[LineageOS README](../../android/lineage-24/README.md#android-product) states.

Ten of this line's commits change behavior only when the Android overlay
switches them on, or only under Android's SELinux policy, because each depends
on the guest OS:

- `CONFIG_UML_VNC_INPUT_TOUCHSCREEN`: Android and its recovery treat an absolute
  pointer that reports mouse buttons as a mouse; a desktop guest needs the
  tablet's buttons, hover, and wheel.
- `CONFIG_DRM_VIRTIO_GPU_STANDARD_FORMATS`: Android's composer scans out RGBA
  and RGBX buffers directly; a Linux compositor chooses its scanout format from
  the plane's list, so Linux keeps XRGB8888 and ARGB8888.
- The SELinux `memfd_class` policy capability: Android 17's policy needs it and
  only SELinux implements the hook.
- The PSI trigger privilege: system_server registers triggers without
  `CAP_SYS_RESOURCE`; the commit counts every writer as privileged when SELinux
  is the default module, and Linux keeps the capability check.
- `CONFIG_CGROUP_V1_ATTACH_SYS_NICE`: system_server moves apps between v1
  groups without being root; Linux keeps upstream's check.
- `CONFIG_FUSE_CANONICAL_PATH`: an app's `FileObserver` on shared storage needs
  FUSE to name the underlying file; desktop FUSE servers do not implement it.
- `CONFIG_FUSE_PASSTHROUGH_ANDROID`: MediaProvider serves shared storage with
  FUSE passthrough, the writeback cache and no `CAP_SYS_ADMIN`, and opens one
  file both ways at once, each of which upstream refuses; a desktop FUSE server
  keeps upstream's rules, and the option compiles the change out.
- `CONFIG_NETFILTER_XT_MATCH_QUOTA2` and its alert option: netd's bandwidth
  controller; Linux has the per-CPU `quota` match.
- `CONFIG_NETFILTER_XT_TARGET_IDLETIMER_NL_MSG`: netd passes `--send_nl_msg`,
  which upstream refuses.
- `CONFIG_INCREMENTAL_FS`: the Android common kernel's Incremental file system
  that the package manager mounts; upstream Linux has none.

A game controller of the host reaches the Android guest as a uhid device, which
the kernel's own driver binds and drives for force feedback: the Android overlay
builds `HID_PLAYSTATION` for a DualSense or DualShock 4 and `HID_MICROSOFT` for
an Xbox controller. Only this configuration has UHID and a relay to feed it, so
the Linux overlay builds neither.

The cgroup, FUSE, `quota2`, `IDLETIMER`, and Incremental file system commits
come from the Android common kernel. The line also carries commits only the
Android product exercises, each inert in a Linux guest: the `XFRM_SPI_PER_DESTINATION`
option and the per-device autoconf route table (`accept_ra_rt_table`). The
Darwin network modes (`darwin_net.mode=`, [network modes](../../darwin/README.md#network-modes))
are the guest OS's choice of the host, not the product's: every product
builds the host mirrors and the proxy.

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

The iOS runtime framework for this product is `KRuntime_Android_6_18_4K`;
[Kernarium](../../Kernarium/README.md#runtimes-and-runs) owns its packaging.

## Standalone build and publication

Build each kernel outside the source tree:

```sh
kernel/mainline-6.18/build/build-kernel.sh \
  --slice arm64 --build /case-sensitive/build-arm64
kernel/mainline-6.18/build/build-kernel.sh \
  --slice x86_64 --build /case-sensitive/build-x86_64
kernel/mainline-6.18/build/build-kernel.sh \
  --product android --build /case-sensitive/build-android
kernel/mainline-6.18/build/build-kernel.sh \
  --product android --kernelsu --build /case-sensitive/build-android-kernelsu
```

Publish each completed build with `build/publish-artifact.py` (the Android build
takes `--product android`; see `--help`). The publisher requires a clean source
at the tracked final tree that holds the pinned commit with that tree, validates
the resolved policy and ELF/ABI geometry, and copies only the compact
runtime/support bundle, with the kernel image's DWARF stripped (see
[Toolchain](#toolchain)). It never builds, fetches, or changes a source
checkout.

`artifacts/accepted-4k.env`, `slices/x86_64/artifacts/accepted-4k.env`, and
`artifacts/accepted-android-4k.env` independently select the arm64, x86_64, and
Android publications below `.build/kernel/artifacts`. A descriptor records its
bundle's identity (schema, release ID, family, slice, release, page size, final
tree, bridge ABI), and configure fails when the manifest differs in any field,
so no kernel can satisfy another family or slice's selection. The Android
kernel keeps the `android-6.18` family name, which the Apple CMake graph and
Kernarium key Android mode on; they validate the bridge ABI, the 4 KiB page
profile, the family, and the `6.18` series, while patch releases and commit
identities are provenance, not runtime gates. Advancing the accepted Android
kernel must not rebuild or rename the rootfs release or invalidate its
persistent disk. Apple products validate the whole selected bundle and derive
paths from its manifest; they do not inspect source or Kbuild state.

A release build of an application also checks the descriptor against the commit
it archives
([`scripts/check-embedded-artifacts.py`](../../scripts/check-embedded-artifacts.py)):
the `UML_KERNEL_FINAL_TREE` that `source.env` of the line (and of the x86_64
slice) records must equal the descriptor's final tree, and the kernel in the
packaged runtime must be the descriptor's release and hold every symbol the
configuration fragments request. The check reads no kernel checkout; the
records are proven against the submodules wherever they are checked out. The
manifest records no identity for the configuration, so a symbol removed from a
fragment is not caught. Every kernel is built as `kernarium@kernarium`
(`KBUILD_BUILD_USER` and `KBUILD_BUILD_HOST` in `build-kernel.sh`), and the
check refuses a packaged kernel whose banner names another build user or host.

## Toolchain

`build/toolchain/darwin.env` owns the portable compiler and linker defaults and
the compatibility headers Darwin host tools use. Linux 6.18 requires a compiler
with `__counted_by` type-expression support, which the preflight checks before
Kbuild; select a compatible upstream LLVM through the documented `UML_KERNEL_*`
variables when Apple's compiler lacks it (companion LLVM tools must match its
family).

Every kernel generates BTF, so the build needs pahole (v1.29 or newer) and a
static libelf from the `kernel-host-tools` dependency product
([dependencies README](../../dependencies/README.md)). The build never searches
`PATH` for either: `UML_KERNEL_HOST_TOOLS_PREFIX` selects the prefix and
`UML_KERNEL_PAHOLE` may select a different pahole, and the preflight fails
before Kbuild when either is missing.

The kernel links with full DWARF 5, which is only pahole's input, and with frame
pointers for the stack walker ([common README](../common/README.md)). The
publisher strips every `.debug_*` section from the published `vmlinux`; the
artifact verifier rejects DWARF and requires an allocated `.BTF` section. Every
function and data symbol, `.dynsym`, and `System.map` stay, so crash
symbolization is unchanged.

The canonical bridge lives under [`../common/abi`](../common/abi/). Ordinary
build verification uses `kernel/common/abi/sync.sh --verify`; only an
intentional ABI change regenerates copies and commits them to the kernel
branch.
