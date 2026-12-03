# Android guest storage

`uml_android_boot` (`UML::AndroidBoot`) is the host side of an Android guest's
storage: the release's read-only **system disk**, the guest's one block device,
attached as `ubd0r`, and the instance's **data and metadata folders**, which
the guest mounts at /data and /metadata through darwinfs. The producer's side of
the contract, the disk policy, the layout file and the fstab, is in the
[Android README](../../../android/lineage-24/README.md#static-disk-and-boot-contract)
and its [guest storage](../../../android/lineage-24/README.md#guest-storage);
this README is what the host guarantees about them. The macOS launcher
(`darwin/app/macos/android17_main.cpp`) and the Kernarium runtime
(`Kernarium/Runtime`) call the library and nothing else touches a guest's
storage. The library also owns the launcher-set display density and the
hardware timeout multiplier rule (3 from six vCPUs, 5 below), and it refuses a
release argument that sets either, apart from the legacy multiplier `=5`,
which it drops.

## The layout file

`readLayout` and `parseLayout` read a release's `guest/partition-layout.json`
(schema 3: the system disk alone) with a strict parser that applies the same
rules as `tools/ubd-disk.py`, which writes the file. The host reads the layout
and nothing else about it, so a release changes a size or an offset without a
host change, and a layout the host cannot parse is a release it cannot boot. A
layout that describes a data disk is an older release's, and is refused as
such.

## Partition table

`buildGpt` builds all of the system disk's metadata from a size and a
partition list, and `verifyGpt` compares the disk's metadata byte for byte with
what the layout implies, so a disk another tool touched is not a disk of this
layout. Payload bytes are never read at boot; the installer verified them.

## Instance folders

`android_folders.hpp` owns the instance's two folders and the bootloader
message file in the metadata folder, `misc`, which the release's fstab names as
/misc.

- `prepareFolders` makes each folder that is absent, in a parent that exists,
  and a `misc` of 1 MiB of zeros when it is absent, of another size or a link;
  a link is replaced, never written through. The host gives neither folder nor
  file a label; the guest's init does.
- `validateFolders` requires two directories that are not links, neither the
  other or inside it once resolved, and a `misc` that is a regular file of
  1 MiB.
- The folders are shared under the tags `hostmeta` and `hostdata`, the names
  the release's fstab mounts; the guest mounts both in data mode. A shared
  storage folder, when a launch names one, is shared as `media` with the
  host's own names.

## Bootloader message

Before every boot and every restart a launcher calls `takeBootloaderRequest`,
which acts on AOSP's bootloader message in `misc` as a bootloader would. There
is no bootloader and no recovery, so:

- `bootonce-bootloader` has its 32-byte command cleared;
- `boot-recovery` with a recovery argument line `--wipe_data` (Android's
  factory reset) empties the data folder and every entry of the metadata
  folder but `misc`, with the guest's attributes darwinfs keeps on the folders
  themselves, then zeroes the 2 KiB message; the folders and the installation's
  identity stay. A launcher that erases the instance itself asks for
  `FactoryReset::leave`: the request is then left in place and reported, and
  the launcher does not boot until the instance is erased (the Kernarium
  runtime);
- `boot-recovery` with `--prompt_and_wipe_data` and no `--wipe_data`
  (RescueParty, after repeated failed boots) is left in place and reported, and
  the launcher does not boot until `answerRescuePrompt` has cleared it (try
  again) or erased the folders as for a factory reset;
- any other `boot-recovery` has the message zeroed.

Anything else in the message is left alone. A message the host cannot clear is
an error, not a silent boot.

## Installation identity

`android_identity.hpp` gives each installation of the guest its own serial
number and its own eth0 address, in place of the release's `umlandroid17` and
the user network's default. `resolveIdentity` keeps them in `identity.json`
in the data folder's parent: it is made at random when it is absent or invalid
and when a start made the data folder, is private to its owner, and is never
rewritten while valid, so the values follow the data through updates, snapshot
restores and the guest's own factory reset and go with it when the instance is
erased. A start holds the installation's lock (`identity.lock`, an exclusive
flock beside the file that is never removed) from preparing the folders to
resolving the identity, as the tools' reset, restore and create do (a create
or restore decided before the lock is checked again under it and refused when
another start has since made the data), so the first start to find no
identity makes it and every other reads that one; the file is read as one
opened, regular file of at most 4096 bytes, and an address of the user
network's router (`52:55:0a:00:02:xx`) is never an eth0 address. A launcher
that states a value uses it and touches no file. `readKernelCommandLine` drops
the release's `androidboot.serialno=` argument when the launcher sets its own,
a quoted word included, so exactly one serial number reaches Android; it
refuses a release command line whose `"` group spans words or never closes,
because the launcher's arguments follow the release's. The host's own messages
never contain the values (the session record masks the serial number, the adb
key and the time zone the kernel echoes); what the guest itself reports, such
as an Android bug report, carries them as on any Android device.

## Exactly the release's storage

`Storage` validates a release root and the folders and is the only source of a
guest's storage arguments (`launchArguments`). First-stage init takes a
partition by name from any Android GPT disk it finds, so a second disk must
never be attached. The library therefore refuses:

- an argument from the host's command line or from the release's
  `kernel-command-line.txt` that names a block device or a ramdisk (`ubd*`,
  `initrd*`, `root=`, `rootfstype=`), a share of the folders' or the shared
  storage's tags, or `androidboot.kernarium.host_media=`;
- a host argument that sets the boot devices or the fstab suffix: the
  release's own fstab is the guest's;
- a release command line without exactly
  `androidboot.boot_devices=uml-blkdev.0`; and
- a system disk that is not exactly the layout's, or a path a UBD argument
  cannot carry.

The disk and the folders are checked again at each boot, because a guest that
restarts boots on whatever they are by then.

## Boot selection

The boot ramdisk is read in place from the system disk's `init_boot`
partition. A release that carries root has `root/init_boot-magisk.img` beside
its system disk: its own `init_boot` with Magisk patched in. A launch that
asks for root (`RootMode::on`) takes the ramdisk, on every boot and restart,
from that file and nowhere else; no caller names a path. `root/` must be a
real directory and the file a regular file in it, reached without following a
link and checked on the descriptor it was opened on. It is at most 256 MiB with
the same kernel-less v4 header as the partition and a ramdisk in a format the
kernel unpacks, and its kernel and command line are never read. A release
without the file refuses the request.
