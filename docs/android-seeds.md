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
version the host placed and the user has neither deleted nor updated it.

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
  components; a regular file's bytes are at `files/<path>`.
- `name` is unique; a package seed's name is its package name.
- `path` is the seed's *unit*: the one directory or file the host places,
  replaces and tracks. Every entry lies at or below it, and the first entry is
  the unit itself.
- `parents` are the directories above the unit, outermost first. The host makes
  a missing one with these attributes and never changes an existing one.
- `mode` is the octal permission bits (with the file type taken from `type`),
  `uid` and `gid` the guest's owner and group, and `label` the SELinux context
  the image's `file_contexts` gives that path, so the first boot's restorecon
  changes nothing.
- `version` is the SHA-256 of the seed's canonical JSON form without the
  `version` key (sorted keys, no spaces), so any change of a file or an
  attribute is a new version.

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
path is free and replaced only while it is still the file the host placed.

## Placing seeds (the host)

Every start, after the launcher prepares the instance's folders and acts on the
bootloader message (so after a factory reset's erase), and before the guest
mounts the folders, the host places the seeds of the release it boots. Nothing
else may use the data folder meanwhile.

The host keeps two things the guest never sees (darwinfs shows the guest only
its own extended attributes):

- the *record*, the extended attribute `com.kernarium.android.seeds` on the
  data folder: for each seed name the version the host placed or declined;
- the *mark*, the extended attribute `com.kernarium.android.seed` on each unit
  it placed: `<name> <version>`.

For each seed in manifest order, with `recorded` the record's version for its
name and the unit's mark read without following links:

| recorded | unit on the host | action |
|---|---|---|
| this version | anything | nothing |
| none | absent | place, record this version |
| none | marked with this name | replace (a start cut short after placing), record |
| none | present, otherwise | record this version, leave the unit (the guest made it) |
| an older version | marked `<name> <recorded>` | replace, record this version |
| an older version | absent, or not marked so | record this version (deleted or updated by the user) |

- *Place* builds the unit beside its final name under a name the host owns,
  sets every entry's guest metadata (`com.kernarium.guest.stat`) and label
  (`com.kernarium.guest.x.security.selinux`), marks it, then renames it into
  place. *Replace* renames the old unit aside, renames the new one in and
  removes the old one. Leftovers of a cut-short placement are removed before
  the next one.
- Regular files are cloned from the release with `copyfile(3)`'s
  `COPYFILE_CLONE`, which copies the data when the volumes or the file system
  cannot clone; only the bytes are taken, never the source's extended
  attributes. Host permissions are darwinfs's own (0600 files, 0700
  directories).
- Host names are the darwinfs host form of the guest names for the data
  folder's name form.
- Erasing the data folder (factory reset, `eraseFolders`) removes the record
  with the guest's data, so the next start places every seed again. Snapshots
  of the data folder carry the record and the marks.
- A release without `seeds/` places nothing and leaves the record alone.

## Adopting package seeds (Android)

PackageManager deletes any package under /data/app that `packages.xml` does
not know (`SCAN_REQUIRE_KNOWN`). Route p0007 lets it adopt a package whose
folder is `/data/app/~~idroid-<package>/<package>-idroid` instead: when no
package of that name is installed, it is scanned as a new installation of an
ordinary application (its own app ID, its data folders, its install-time
permissions, no installer). A package of that name already installed
elsewhere keeps its place and the seed folder is deleted, so the host records
it as declined at the next start.

A known package whose files the host replaced at the same path is rescanned as
an update by PackageManager's own code (its signature must match).

## Building seeds (the release)

The release's publish step builds `seeds/` from the signed target files
([`build-seeds.py`](../android/lineage-24/tools/build-seeds.py)): the seed list of the
iDroid product (lineage `config/seeds.toml`), which the fork writes into the
Android workspace as the seed sources, each APK at the signature it ships with
or, for an application the build makes, signed with the release key, its arm64
native libraries extracted as the package manager extracts them, its odex
compiled by the host dex2oat as above, and each entry's label taken from the
image's `file_contexts`. A package whose native code is only 32-bit is refused.
The output is a function of its inputs. The release manifest (schema 10)
records the seeds' manifest digest, the verifier checks every file against `seeds.json`, and the
AOT artifact covers the seeds' compiled code and libraries as it does the
system image's, since AOT binds by page content wherever the guest file lives.

Every seed carries its license as a preload did in the image's notice:
`notices.json` names, in the seeds' order, each seed's name for people, its
copyright holders, its SPDX license and its license text (by the text's
SHA-256, each text once) and, for a copyleft license, where its source is. The
release manifest records its digest beside the manifest's, the application's
acknowledgements list each seed with that text, and the AOT artifact's
`licences.json` gives a seed's rewritten files the same notice.

The application bundle carries the release's `seeds/` with the release, and
`check-embedded-artifacts` checks it against the release manifest.

## Root (KernelSU)

The Root switch only sets the kernel's host-private parameter: KernelSU starts
only with `hostpriv.ksu=1` or `safe`, and only then appends the lines that run
`/data/adb/ksud` to init.rc. The KernelSU manager is an ordinary package seed
and `adb/ksud` a file seed, so root works at the first start with root on, and
the launcher neither enables, disables nor opens the manager.
