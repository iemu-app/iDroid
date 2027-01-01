# Android guest storage

`uml_android_boot` (`UML::AndroidBoot`) is the host side of an Android guest's
storage: the release's read-only **system disk**, the guest's one block device,
attached as `ubd0r`, and the instance's **data and metadata folders**, which
the guest mounts at /data and /metadata through darwinfs. The producer's side of
the contract, the disk policy, the layout file and the fstab, is in the
[Android README](../../../android/lineage-24/README.md#static-disk-and-boot-contract)
and its [guest storage](../../../android/lineage-24/README.md#guest-storage);
this README is what the host guarantees about them. The macOS launcher
(`darwin/app/macos/android17_main.cpp`) and the
[Kernarium runtime](../../../Kernarium/README.md) call the library and nothing
else touches a guest's storage. `UML::ImageBoot` makes the persistent data disk
of an image boot (below).

The library also owns launcher-set display density, the hardware timeout
multiplier (3 from six vCPUs, 5 below), the safe start and the display cutout
argument (`androidboot.kernarium.display_cutout=`, all in `android_boot.hpp`).
A release's
command line may not carry those prefixes, except legacy
`androidboot.hw_timeout_multiplier=5` and `androidboot.serialno=umlandroid17`,
which `readKernelCommandLine` drops.

`readLayout` and `parseLayout` read a release's `guest/partition-layout.json`
(schema 3: the system disk alone) with a strict parser that applies the same
rules as `tools/ubd-disk.py`, which writes the file. The host reads the layout
and nothing else about it, so a release changes a size or an offset without a
host change, and a layout the host cannot parse is a release it cannot boot. A
layout that describes a data disk is an older release's, and is refused as
such.

## Partition table

`buildGpt` builds all of the system disk's metadata from a size and a
partition list, and the tables of the disks the host makes (below);
`verifyGpt` compares the disk's metadata byte for byte with what the layout
implies, so a disk another tool touched is not a disk of this layout. Payload
bytes are never read at boot; the installer verified them.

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
  themselves and the seeds' record, then zeroes the 2 KiB message; the folders and the installation's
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

## Seeds

`android_seeds.hpp` places a release's seeds, the applications and files it
puts in a new guest's data folder, as [Android seeds](../../../docs/android-seeds.md)
specifies. After `takeBootloaderRequest` lets a boot go on, both launchers call
`Storage::placeSeeds` before every boot and restart, so a factory reset's erase
is followed by a placement and the guest never has the folder mounted
meanwhile.

- `parseSeedManifest` reads `seeds/seeds.json` strictly and refuses a manifest
  it cannot hold to the contract; a release without `seeds/` places nothing and
  leaves the record alone.
- The record (`com.kernarium.android.seeds` on the data folder, a JSON object of
  each seed name's version) and the mark (`com.kernarium.android.seed`,
  `<name> <version>` on each unit placed, and a file unit's modification time
  and size as placed) are host attributes darwinfs never shows the guest. A record that does not parse counts as none and is written
  anew.
- Placement writes what darwinfs would have written for the guest: host names
  in the data folder's escaping form (`uml::files::host_form` with
  `share_name_form`, as the share is added), host modes 0600 and 0700, the
  guest's metadata in `com.kernarium.guest.stat`, and the label in
  `com.kernarium.guest.x.security.selinux` with its terminating NUL, as the
  guest's kernel and restorecon write it.
- A unit is built under a staging name no guest name maps to and renamed in;
  a start first removes what one cut short left, and puts back a unit it had
  renamed aside.
- A regular file is cloned (`COPYFILE_CLONE`, which copies where the volume
  cannot clone; a plain copy of the bytes when copyfile fails), keeps none of
  the source's extended attributes, user flags, mode or times, and is checked against
  its size and SHA-256 when it is placed, never at a start that places nothing.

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

A companion `identity.json.bluetooth` (`<identity>.bluetooth`, schema 1) keeps
the Bluetooth controller's address and the peers' address salt for the host
application alone; the guest never receives them. It is bound to `serialno` and
made again when it is absent, invalid or another serial number's, without
changing `identity.json`. A link, a file past the bound or another
installation's identity file at that name is never overwritten; a start that
cannot keep its values uses values for that run only. `prepareInstallation`
refuses a start whose identity or Bluetooth file is one of the start's folders,
disks or boot images, the other file or the lock (`rejectIdentityNameClash`),
before it touches anything.

## Reading ahead

A start uses about 850 MB of the host's files: some 500 MB of ahead-of-time
code, 350 MB of the system disk and a few files of the data folder. In the
host's file cache they cost nothing. After a while of other use, or after an
update, they are not there, and a guest that waits for them a few pages at a
time needs about two seconds more on a Mac. `BootReadahead`
(`boot_readahead.hpp`) gets them ahead of the guest, in two halves that work
without each other. A start does both; `--android-readahead=off` and
`--android-readahead-record=off` (the runtime: `KERNARIUM_READAHEAD=0` and
`KERNARIUM_READAHEAD_RECORD=0`) turn one off for a measurement.

- **Recording** notes the pages the start uses and replaces the list
  `identity.json.readahead` beside the identity file with them, 20 s and 60 s
  into the start, once the guest is up. So an application a person opens at once is in it, and what
  the start did not use is not: an application that was replaced or removed is
  gone after one start. The kernel's block device and the shared directories
  report each read, whether or not the host had the page in memory, and the kernel
  names what it uses in place, of the disk and of the kept pieces. The
  ahead-of-time code is mapped, not read; there a page counts when the system
  has checked its signature, which it does as the page is first run and not as
  it is read ahead. That mark lasts as long as the page stays in memory, so the
  list can name code that only an earlier start ran. An iPhone marks only about
  one in eight of the pages that ran.
- **Reading ahead** asks for the list's pages with `F_RDADVISE` as soon as the
  folders are known, before the kernel starts, and then reads a byte of each
  page. The host reads into its file cache, without a copy. The byte marks the
  page as used: a page that was only asked for is the first the host gives up,
  and on a device whose memory other applications fill it does so before the
  guest gets there, which then reads the same page again by itself. About 10 MiB
  are asked for at a time, so that the guest's own reads do not wait for all of
  the list. The byte is read, not touched in a mapping: a file of the data folder
  can get shorter meanwhile, and the code's own mapping would mark the page as
  run.

A list names at most an eighth of the device's memory; a recording that reaches
it ends there, which keeps what the start used first. A file of the data folder
that a start uses more than 32 MB of is left out. Pages of the system disk and of
the code count only for the release they were recorded with. Where the
installation has none for the release it boots, on the first start and the first
one after an update, the release's own list stands in. Of the code, which starts
of one release use nearly alike, the release's list is read ahead every time,
beside what the last start recorded, since a recording made on an iPhone lacks
most of it. That list is `readahead.txt` in the release root, which Andarium's staging puts there from
`android/lineage-24/metadata/accepted-readahead.txt`
(`android/lineage-24/tools/readahead-list.py` makes it from a recorded first
boot, once for each accepted release).

The file's name starts with the identity file's, so an erase and a new data
folder remove it with the identity. Nothing here can fail a start.

## Folders locked with Andarium's key store

A guest locked with Andarium's key store is Andarium's alone to start.
`inspectGuestFolder` (`android_identity.hpp`) reports what the directory that
holds a data folder holds: a `keystore.json` or `keystore-` file in any letter
case, and whether `instance.json` is absent (no entry at all), a record of the
tools' own schemas (1 or 2), or anything else (a link to nothing included). The
policy is the launcher's: the macOS Android launcher refuses the directories of
the data folder and of the identity file the launch names, as named and where
their links lead, unless they hold no key store file and no record or a record
of the tools, before it validates the release or prepares, reads or writes
anything. `tests/support/android/key_store_refusal_cases.txt` holds the cases
it is tested against.

## Sparse GPT disks and the image data disk

`sparse_gpt_disk.hpp` is the one writer of a persistent disk the host makes:
create, grow, validate and prepare a sparse GPT file of whole GiB, parametrised
by what the disk is. The data disk of an image boot (`image_data_disk.hpp`,
`UML::ImageBoot`) is such a disk.

An image data disk has one data partition with the marker that tells
the guest's init to format it. The GPT partition name is `kernarium-data` for
layout 2 and `kernarium-data-v<number>` for other layouts. The host checks the
layout before any writes. The host never formats such a disk:
one that is not exactly this layout is an error, a larger request grows the
disk and its partition on a volume that supports file cloning, and a smaller
one keeps the disk as it is. A volume without cloning refuses growth with the
disk unchanged. While a guest runs, a full host volume holds its disk I/O until
space returns
([kernel contract](../../../kernel/common/README.md#block-devices-and-filesystems)).
Layout 2 is byte-compatible with the disks
`tools/rootfs/steam-x86_64/boot.py` makes
(`tests/unit/block/data-disk-golden`).

## Exactly the release's storage

`Storage` validates a release root and the folders and is the only source of a
guest's storage arguments (`launchArguments`). First-stage init takes a
partition by name from any Android GPT disk it finds, so a second disk must
never be attached. The library therefore refuses:

- an argument from the host's command line or from the release's
  `kernel-command-line.txt` that names a block device or a ramdisk (`ubd*`,
  `initrd*`, `root=`, `rootfstype=`), the disk's mappings (`image_window=`,
  `unpacked_window=`), a share of the folders' or the shared storage's tags, or
  `androidboot.kernarium.host_media=`;
- a host argument that sets the boot devices or the fstab suffix: the
  release's own fstab is the guest's;
- a release command line without exactly
  `androidboot.boot_devices=uml-blkdev.0`; and
- a system disk that is not exactly the layout's, or a path a UBD argument
  cannot carry.

The disk and the folders are checked again at each boot, because a guest that
restarts boots on whatever they are by then.

## Files used in place

The system disk is attached as `ubd0` and, with `image_window=SIZE,PATH`, its
file is also mapped once more, shared and read-only, behind the guest's memory.
The kernel makes those pages look like memory of its own that is reserved
(`arch/um/kernel/physmem.c`), and EROFS gives the pages of an uncompressed file
to user space and reads from them, without its page cache
(`fs/erofs/window.c`). So such a file costs the guest neither memory nor a copy,
the host may drop its pages at any time, and every guest of the release shares
them. Compressed files, directories and the last part of a file that EROFS keeps
beside its inode are read through `ubd0` as before.

`SIZE` is the file's, in whole 4 MiB, the largest block of the guest's page
allocator. It is an addition to `mem=`: the layout of the guest's addresses holds
both, and no budget and nothing the guest sees counts it as memory. The release
decides which files are uncompressed (`config/erofs_compress_hints.txt`).

There is no read for the host to see where a file is used in place, so the
kernel names the parts it uses, 64 KiB at a time, for the recording below.

## Files of the data folder used in place

`files_window=512M` sets addresses aside behind the guest's memory in which the
kernel shows files of the data folder, an installed application's code above all
(`arch/um/drivers/darwin_fs_window.c`). A mapping that cannot write to a file takes
1 MiB there for each part of the file it touches, and the host puts the file's own
pages in it (`darwin_uml_hfs_map()`). What the guest reads that way is no copy of its
own: the host's file cache holds it, for all guests, and can take it back.

Only the guest changes its data folder, so it knows when a file stops being one that
is only read: a writer's open and a truncation take the pages out of every process
first, and the file goes through the guest's page cache until the writer has closed
it. A share that the host's applications also change is never used in place.

A caller's own `files_window=` takes the place of this one, and `files_window=0` turns
it off.

## Files kept unpacked

Of the compressed files each person uses a part: an application, a service only
some of them need. `UnpackedFiles` (`unpacked_files.hpp`) keeps what guests have
decompressed of them, in pieces of 64 KiB, and the next start uses a kept piece in
place like an uncompressed file's pages (`fs/erofs/unpacked.c`).

- Ten seconds after a guest first decompresses a piece of a file of 16 KiB or
  more, its kernel offers the piece to the host, with the position of the file's
  inode on the system disk and the piece's place in the file.
- The host copies it and keeps the copy only if its SHA-256 begins as the release
  says (`unpacked-digests.bin` in the release root, which Andarium's staging and
  `tools/boot_android.py` make with `android/lineage-24/tools/unpacked_digests.py`).
  So all instances can share one store: a guest whose kernel an attacker controls
  cannot change what another one runs.
- The store is a folder for each release's system disk, with `data`, the pieces one
  behind the other, and `index`, which names them and is written last. The launch
  maps `data` behind `image_window=` with `unpacked_window=SIZE,FOLDER`, and the
  kernel reads `index`. What a guest adds serves the next start.
- It holds 1 GiB at most, and adds nothing on a volume with less than 2 GiB left. A
  start that finds it full begins anew, in new files: a guest may still use the
  old. One guest at a time adds to it. The folder of another release goes at once in
  Andarium, which has one release, and after a week without use on a Mac.

Andarium keeps it in the application's caches folder, which iOS may empty while the
application does not run. `tools/boot_android.py` keeps it in
`.build/android/unpacked-files` (`--unpacked-folder`, `--no-unpacked-files`); in the
runtime `KERNARIUM_UNPACKED_FILES=0` turns it off for a measurement.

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
