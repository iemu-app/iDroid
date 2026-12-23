# Android seeds: applications the host places in /data

A release can carry *seeds*: files the host places in a new guest's data
folder before Android first boots it, so that ordinary applications (a browser,
the KernelSU manager, a test tool) are installed, compiled and removable like
any application the user installs, without a copy in the system image and
without an install at first boot.

A seed is placed once per data folder. The user can delete or update the
application afterwards like any other, and a deleted seed stays deleted until
the guest's data is erased (Android's factory reset, or the launcher's own
erase), after which the next start places it again. A later release with a new
version of a seed replaces the files only while the guest still holds the
version the host placed and the user has neither deleted nor updated it. A seed
with a condition is placed only at a start that meets it, such as KernelSU's
userspace at a start with Root on.

## The release's seeds

A release with seeds has a `seeds/` directory beside its system disk:

```
seeds/
  seeds.json                 the manifest below
  notices.json               what the release acknowledges each seed by
  files/<guest path>         each regular file, at its path under /data
```

`seeds.json` (format 1) lists every seed in the order the host places them:

```json
{
  "format": 1,
  "seeds": [
    {
      "name": "com.duckduckgo.mobile.android",
      "kind": "package",
      "path": "app/~~idroid-com.duckduckgo.mobile.android",
      "version": "<64 hex digits>",
      "parents": [
        {"path": "app", "type": "directory", "mode": "0771", "uid": 1000, "gid": 1000,
         "label": "u:object_r:apk_data_file:s0"}
      ],
      "entries": [
        {"path": "app/~~idroid-com.duckduckgo.mobile.android", "type": "directory",
         "mode": "0771", "uid": 1000, "gid": 1000, "label": "u:object_r:apk_data_file:s0"},
        {"path": "app/~~idroid-com.duckduckgo.mobile.android/com.duckduckgo.mobile.android-idroid/base.apk",
         "type": "file", "mode": "0644", "uid": 1000, "gid": 1000,
         "label": "u:object_r:apk_data_file:s0", "size": 123, "sha256": "<64 hex digits>"}
      ]
    }
  ]
}
```

- Paths are guest paths relative to /data, `/`-separated, without `.` or `..`
  components, each name at most 255 bytes and a unit's own name at most 240;
  a regular file's bytes are at `files/<path>`.
- `name` is unique, of letters, digits, `.`, `_` and `-`; a package seed's name
  is its package name.
- `condition` is optional and, when present, `root` or `development`: the
  host places the seed only at a start with Root on, or only in a development
  build of the application ([Placing seeds](#placing-seeds-the-host)).
  Any other value is refused.
- `path` is the seed's *unit*: the one directory or file the host places,
  replaces and tracks. Every entry lies at or below it, and the first entry is
  the unit itself.
- `parents` are the directories above the unit, outermost first. The host makes
  a missing one with these attributes and never changes an existing one.
- `type` is `directory` or `file`. `mode` is the permission bits as four octal
  digits (with the file type taken from `type`), `uid` and `gid` the guest's
  owner and group, and `label` the SELinux context the image's `file_contexts`
  gives that path, so the first boot's restorecon changes nothing.
- `version` is the SHA-256 of the seed's canonical JSON form without the
  `version` key (sorted keys, no spaces), so any change of a file, an
  attribute or the condition is a new version.

### Package seeds

A package seed is one application in the layout PackageManager uses for an
install, with names the host chose:

```
app/                                    0771 system system
app/~~idroid-<package>/                 0771 system system
app/~~idroid-<package>/<package>-idroid/  0755 system system
    base.apk                            0644 system system
    lib/, lib/arm64/                    0755 system system, when the APK extracts its libraries
    lib/arm64/lib*.so                   0755 system system
    oat/, oat/arm64/                    0751 system system, when the APK has dex code
    oat/arm64/base.odex, base.vdex      0644 system system, compiled with the filter `speed`
```

- One `~~` folder per package: PackageManager deletes the `~~` parent with the
  package's folder.
- The package folder's name holds a `-`: KernelSU takes the package name from
  the text before it.
- The odex is compiled for the dex location
  `/data/app/~~idroid-<package>/<package>-idroid/base.apk`, with the flags and
  class loader context ART Service uses on the device and the release's boot
  image, so ART uses it as it is.

### File seeds

A file seed is one file, such as KernelSU's `adb/ksud`, placed only when the
path is free and replaced only while it is still the file the host placed:
unchanged since its placement, with the modification time and size its mark
records. A file the guest rewrote in place keeps its extended attributes, so
the mark alone cannot tell.

## Placing seeds (the host)

Every start, after the launcher prepares the instance's folders and acts on the
bootloader message (so after a factory reset's erase), and before the guest
mounts the folders, the host places the seeds of the release it boots. Nothing
else may use the data folder meanwhile.

A seed with the condition `root` takes part only in a start with Root on (Root
on, or KernelSU's safe mode). At any other start the host skips it as if the
release did not carry it: it neither places, replaces nor records it, and
leaves its unit and its record entry as they are, so the first start with Root
on places it.

A seed with the condition `development`, a tool for testing the emulator such
as DeviceChecker, takes part only in a start of a host build that places the
development seeds: a development build of the application (Andarium's Debug
configuration, or a test build that states `ANDROID_DEVELOPMENT_SEEDS=YES`),
which sets the boot request's `android_development_seeds`, and the macOS
launcher. A public build (Release, AltStore) skips it the same way, so its
guests never get it, and a guest a development build seeded keeps the
application until its user deletes it.

The host keeps two things the guest never sees (darwinfs shows the guest only
its own extended attributes):

- the *record*, the extended attribute `com.kernarium.android.seeds` on the
  data folder: for each seed name the version the host placed or declined, as
  `{"format":1,"seeds":{"<name>":"<version>",...}}` (names sorted, no spaces).
  A record that does not parse counts as none and is written anew, and the
  names of seeds a release no longer carries stay in it;
- the *mark*, the extended attribute `com.kernarium.android.seed` on each unit
  it placed: `<name> <version>` for a directory, and `<name> <version>
  <mtime_ns> <size>` for a file, its host modification time in nanoseconds and
  its size as placed. The guest's own writes inside a directory unit (ART's
  files beside an APK) leave it the host's: PackageManager moves a real update
  to another folder.

For each seed in manifest order that takes part in this start, with `recorded`
the record's version for its name and the unit's mark read without following
links:

| recorded | unit on the host | action |
|---|---|---|
| this version | anything | nothing |
| none | absent | place, record this version |
| none | marked with this name | replace (a start cut short after placing), record |
| none | present, otherwise | record this version, leave the unit (the guest made it) |
| an older version | marked `<name> <recorded>`, and a file still of the marked time and size | replace, record this version |
| an older version | absent, or not marked so | record this version (deleted or updated by the user) |

An older version is any other recorded version. A unit below something on the
host that is not a directory (a file the guest made in a parent's place) is not
placed, and this version is recorded.

- *Place* builds the unit beside its final name under a name the host owns
  (one no guest name maps to in the data folder's name form),
  sets every entry's guest metadata (`com.kernarium.guest.stat`) and label
  (`com.kernarium.guest.x.security.selinux`, with the terminating NUL the
  guest's kernel and restorecon write), marks it, then renames it into
  place. *Replace* renames the old unit aside, renames the new one in and
  removes the old one. Leftovers of a cut-short placement are removed before
  the next one, and a unit renamed aside whose successor never arrived is put
  back first.
- Regular files are cloned from the release with `copyfile(3)`'s
  `COPYFILE_CLONE`, which copies the data when the volumes or the file system
  cannot clone; only the bytes are taken, never the source's extended
  attributes, flags or times (a placed file is as new as its placement, so
  PackageManager sees a replaced APK change). Host permissions are darwinfs's
  own (0600 files, 0700 directories).
- Host names are the darwinfs host form of the guest names for the data
  folder's name form.
- Erasing the data folder (factory reset, `eraseFolders`) removes the record
  with the guest's data, so the next start places every seed again, a seed
  with the condition `root` the next start with Root on, and one with the
  condition `development` the next start of a development build. Snapshots of the data
  folder carry the record and the marks.
- A release without `seeds/` places nothing and leaves the record alone.

## Adopting package seeds (Android)

PackageManager deletes any package under /data/app that `packages.xml` does
not know (`SCAN_REQUIRE_KNOWN`). Route p0007 lets it adopt, at any start, a
package whose folder is `/data/app/~~idroid-<package>/<package>-idroid` and
whose manifest names that package, when PackageManager knows no package of
that name: none on a system partition or in an APEX, and no setting it keeps
for one disabled or uninstalled for some or every user. The package is scanned
as a new installation of an ordinary application for every user, as
`pm install` without `--user` makes one (its own app ID, its data folders, its
install-time permissions, no installer). Any other folder PackageManager does
not know is deleted as before, and so is the seed folder of a package already
known; the host has recorded the seed's version, so it does not place it
again.

A known package whose files the host replaced at the same path is rescanned as
an update by PackageManager's own code (its signature must match).

## Building seeds (the release)

The release's publish step builds `seeds/` from the signed target files
([`build-seeds.py`](../android/lineage-24/tools/build-seeds.py)): the seed list of the
iDroid product (lineage `config/seeds.toml`), which the fork writes into the
Android workspace as the seed sources, each with its condition, each APK at the
signature it ships with or, for an application the build makes, signed with the
release key, its arm64 native libraries extracted as the package manager
extracts them, its odex compiled by the host dex2oat as above, each file seed's
file as the sources hold it, and each entry's label taken from the image's
`file_contexts`. A package whose native code is only 32-bit is refused.
The output is a function of its inputs. The release manifest (schema 10)
records the seeds' manifest digest, the verifier checks every file against
`seeds.json`, and the AOT artifact covers the seed files its library list names
(their native libraries) as it does the system image's, since AOT binds by page
content wherever the guest file lives.

Every seed carries its license as a preload did in the image's notice:
`notices.json` names, in the seeds' order, each seed's name for people, its
copyright holders, its SPDX license and its license text (by the text's
SHA-256, each text once) and, for a copyleft license, where its source is. The
release manifest records its digest beside the manifest's, the application's
acknowledgements list each seed but the project's own with that text, and the AOT artifact's
`licences.json` gives a seed's rewritten files the same notice.

The application bundle carries the release's `seeds/` with the release, and
`check-embedded-artifacts` checks it against the release manifest.

## Root (KernelSU)

Root is on only when the kernel's host-private parameter says so: KernelSU
starts only with `hostpriv.ksu=1` or `safe`, and only then appends the lines
that run `/data/adb/ksud` to init.rc. The release manifest's `root` record is
`{"kernelsu": {}}`: it says only that the release's kernel has KernelSU, which
is what gives the launcher its switch.

KernelSU's userspace is seeds with the condition `root`, so a guest that never
turns Root on never gets it, and the first start with Root on has root:

- the manager, the package seed `me.weishu.kernelsu`: the official KernelSU
  manager, unmodified, so the kernel trusts the official manager certificate
  and reports the interface version the official userspace needs;
- ksud, the file seed `adb/ksud`: the manager's own `lib/arm64-v8a/libksud.so`,
  the file its `ksud install` writes;
- KernelSU's allowlist, the file seed `adb/ksu/.allowlist`, which grants root
  to adb's shell;
- a preset, a script in `adb/boot-completed.d/` that ksud runs once at
  boot-completed: it turns the manager's update check off when the manager has
  no settings yet, and deletes itself.

After the first start with Root on the user owns them: deleting the manager
removes it for good until the guest's data is erased, and the official manager
from KernelSU's website works in its place. The launcher neither enables,
disables nor opens the manager.
