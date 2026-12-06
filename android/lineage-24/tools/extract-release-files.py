#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Extract guest files from a release's system disk, as the guest sees them.

usage: extract-release-files.py RELEASE OUTDIR
       (--ranges RANGES.json | --all-code | PATH...)

RELEASE is a release directory (release-manifest.json, guest/system.img and
guest/partition-layout.json). Each guest path is read from the partition the
guest mounts it from: /system from the system partition (system as root),
/system_ext, /product, /vendor and /odm from their own, and /apex/NAME from
the EROFS payload of the APEX named NAME in one of those partitions' apex
directories, and /data from the release's seeds (seeds/files, which the host
places in /data). A path RANGES.json names (tests/perf/locate_guest_coverage.py
--ranges) or the command line names, or with --all-code every ELF file the
guest can map from the release, is written under OUTDIR at that path, and
OUTDIR/release-files.json records the release and each file's SHA-256, and
any APEX --all-code skipped because its payload is not EROFS.
"""

from __future__ import annotations

__import__("sys").dont_write_bytecode = True

import argparse
import hashlib
import io
import itertools
import json
import mmap
import sys
import zipfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import erofs  # noqa: E402
import seeds  # noqa: E402

MOUNTED_PARTITIONS = ("system_ext", "product", "vendor", "odm")
APEX_DIRECTORIES = ("/system/apex", "/system_ext/apex", "/product/apex", "/vendor/apex")
APEX_PAYLOAD = "apex_payload.img"
APEX_MANIFEST = "apex_manifest.pb"


class ReleaseFilesError(Exception):
    pass


def apex_manifest_name(manifest: bytes) -> str | None:
    """Field 1 of ApexManifest, the APEX's name."""
    position = 0
    while position < len(manifest):
        key, position = _varint(manifest, position)
        field, wire = key >> 3, key & 7
        if wire == 0:
            _, position = _varint(manifest, position)
        elif wire == 2:
            length, position = _varint(manifest, position)
            if field == 1:
                return manifest[position : position + length].decode("utf-8", "replace")
            position += length
        elif wire == 1:
            position += 8
        elif wire == 5:
            position += 4
        else:
            return None
    return None


def _varint(data: bytes, position: int) -> tuple[int, int]:
    value = shift = 0
    while True:
        if position >= len(data):
            raise ReleaseFilesError("truncated APEX manifest")
        byte = data[position]
        position += 1
        value |= (byte & 0x7F) << shift
        if byte < 0x80:
            return value, position
        shift += 7


class Release:
    """A release's system disk, its partitions and APEX payloads."""

    def __init__(self, directory: Path):
        self.directory = directory
        manifest = json.loads((directory / "release-manifest.json").read_text())
        self.release_id = manifest["release_id"]
        layout = json.loads((directory / "guest/partition-layout.json").read_text())
        self._file = open(directory / "guest/system.img", "rb")
        self._map = mmap.mmap(self._file.fileno(), 0, access=mmap.ACCESS_READ)
        self.partitions: dict[str, erofs.Erofs] = {}
        for partition in layout["system_disk"]["partitions"]:
            name = partition["name"]
            if name == "system" or name in MOUNTED_PARTITIONS:
                self.partitions[name] = erofs.Erofs(self._map, partition["start_bytes"], name)
        if "system" not in self.partitions:
            raise ReleaseFilesError(f"{directory} has no system partition")
        self._apexes: dict[str, erofs.Erofs] = {}
        # What code_files() could not read, and why.
        self.skipped: list[str] = []
        self._apex_files: dict[str, str] | None = None
        # The seeds' files by guest path, when the release has seeds.
        self.seed_files: dict[str, Path] = {}
        if "seeds" in manifest:
            document = seeds.read_document(directory / seeds.MANIFEST, ReleaseFilesError)
            for entry in seeds.file_entries(seeds.validate_document(document, ReleaseFilesError)):
                self.seed_files[seeds.guest_path(entry["path"])] = directory / seeds.FILES / entry["path"]

    def _partition_path(self, path: str) -> tuple[erofs.Erofs, str] | None:
        for name in MOUNTED_PARTITIONS:
            prefix = f"/{name}/"
            if path.startswith(prefix) and name in self.partitions:
                return self.partitions[name], "/" + path[len(prefix) :]
        if path.startswith("/system/"):
            return self.partitions["system"], path
        return None

    def _read_partition_file(self, path: str) -> bytes | None:
        located = self._partition_path(path)
        if located is None:
            return None
        image, inner = located
        inode = image.lookup(inner)
        if inode is None:
            return None
        return image.read(inode)

    def _apex_file_names(self) -> dict[str, str]:
        """Every APEX in the partitions, by the name in its manifest, to its path."""
        if self._apex_files is None:
            self._apex_files = {}
            for directory in APEX_DIRECTORIES:
                located = self._partition_path(directory + "/")
                if located is None:
                    continue
                image, inner = located
                inode = image.lookup(inner)
                if inode is None or not inode.is_directory:
                    continue
                for entry in sorted(image.directory(inode)):
                    if not entry.endswith(".apex"):
                        continue
                    path = f"{directory}/{entry}"
                    with zipfile.ZipFile(io.BytesIO(self._read_partition_file(path))) as apex:
                        name = apex_manifest_name(apex.read(APEX_MANIFEST))
                    if name is not None:
                        self._apex_files.setdefault(name, path)
        return self._apex_files

    def apex(self, name: str) -> erofs.Erofs:
        if name not in self._apexes:
            path = self._apex_file_names().get(name)
            if path is None:
                raise ReleaseFilesError(f"the release has no APEX named {name}")
            with zipfile.ZipFile(io.BytesIO(self._read_partition_file(path))) as apex:
                payload = apex.read(APEX_PAYLOAD)
            self._apexes[name] = erofs.Erofs(payload, 0, f"{name} payload")
        return self._apexes[name]

    def code_files(self):
        """(guest path, bytes) of every ELF file the guest can map: the
        libraries, executables and oat files of the partitions, of every
        APEX's payload and of the seeds."""
        roots = [(self.partitions["system"], "/system", "")]
        roots += [(self.partitions[name], "/", f"/{name}") for name in MOUNTED_PARTITIONS
                  if name in self.partitions]
        for name in sorted(self._apex_file_names()):
            try:
                roots.append((self.apex(name), "/", f"/apex/{name}"))
            except erofs.ErofsError as error:
                # A prebuilt APEX may carry another payload format; the
                # product's own carry EROFS.
                self.skipped.append(str(error))
        for image, inner, prefix in roots:
            for path, inode in image.walk(inner):
                data = image.read(inode)
                if data[:4] == b"\x7fELF":
                    yield prefix + path, data
        for path, host in sorted(self.seed_files.items()):
            data = host.read_bytes()
            if data[:4] == b"\x7fELF":
                yield path, data

    def read(self, path: str) -> bytes:
        """A guest file's bytes."""
        if path.startswith(seeds.DATA + "/"):
            if path not in self.seed_files:
                raise ReleaseFilesError(f"the release has no seed file {path}")
            return self.seed_files[path].read_bytes()
        if path.startswith("/apex/"):
            name, _, rest = path[len("/apex/") :].partition("/")
            name = name.split("@", 1)[0]
            return self.apex(name).read_path("/" + rest)
        data = self._read_partition_file(path)
        if data is None:
            raise ReleaseFilesError(f"the release has no {path}")
        return data


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("release", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--ranges", type=Path)
    parser.add_argument("--all-code", action="store_true")
    parser.add_argument("paths", nargs="*")
    args = parser.parse_args()
    paths = list(args.paths)
    if args.ranges is not None:
        paths += sorted(json.loads(args.ranges.read_text()))
    if not paths and not args.all_code:
        parser.error("name the files, or --ranges, or --all-code")
    try:
        release = Release(args.release)
        for path in paths:
            if not path.startswith("/") or ".." in path.split("/"):
                raise ReleaseFilesError(f"{path} is not an absolute guest path")
        wanted = ((path, release.read(path)) for path in paths)
        if args.all_code:
            wanted = itertools.chain(wanted, release.code_files())
        files = {}
        for path, data in wanted:
            target = args.output / path.lstrip("/")
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_bytes(data)
            files[path] = hashlib.sha256(data).hexdigest()
    except (ReleaseFilesError, erofs.ErofsError, OSError, KeyError, zipfile.BadZipFile) as error:
        print(f"extract-release-files.py: {error}", file=sys.stderr)
        return 1
    record = {"release_id": release.release_id, "files": files}
    if release.skipped:
        record["skipped"] = release.skipped
    (args.output / "release-files.json").write_text(json.dumps(record, indent=1, sort_keys=True) + "\n")
    print(f"{len(files)} files of {release.release_id} under {args.output}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
