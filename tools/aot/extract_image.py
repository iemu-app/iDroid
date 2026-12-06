#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Unpack one read-only partition, or one APEX, of an accepted Android release.

The release's system.img is a GPT disk whose partitions are Zstandard-
compressed EROFS images. The partition is copied out at the offset the
release's partition-layout.json gives, checked against the digest the layout
records, and unpacked with an EROFS tool that can decode Zstandard (the
Android build's fsck.erofs; the Homebrew build cannot). An APEX is a zip
archive whose apex_payload.img is an EROFS image. One in the system partition
is unpacked from an already unpacked system partition; one that is not, such as
a HAL's, comes from the vendor partition, which is unpacked for it. An APEX is
found by the name its manifest gives, which is the name it is mounted under in
/apex and need not be its file's; its notice is kept beside the unpacked root
with its files under that name. The release's seeds (`--seeds`), whose files
the guest finds in /data, need no unpacking: they are checked against the
release's manifest (seeds/seeds.json's digest, each file's size and SHA-256) and
read where the release keeps them, under seeds/files. Reads the release only;
writes only under --out.
"""

from __future__ import annotations

__import__("sys").dont_write_bytecode = True

import argparse
import gzip
import hashlib
import json
import os
import pathlib
import shutil
import subprocess
import sys
import zipfile


def unpack(fsck: pathlib.Path, image: pathlib.Path, root: pathlib.Path
           ) -> None:
    root.mkdir()
    subprocess.run([str(fsck), f"--extract={root}", "--overwrite",
                    str(image)], check=True, stdout=subprocess.DEVNULL)


def current(stamp: pathlib.Path, identity: dict, root: pathlib.Path) -> bool:
    if stamp.exists() and json.loads(stamp.read_text()) == identity and \
            root.is_dir():
        os.utime(stamp)  # the build system sees the output as current
        return True
    return False


# The partition an APEX not in the system partition comes from.
APEX_PARTITION = "vendor"
# An APEX's notice, and the copy kept beside its unpacked root.
NOTICE_MEMBER = "assets/NOTICE.html.gz"
NOTICE_NAME = "NOTICE.html.gz"


def mounted_notice(notice: str, module: str, name: str) -> str:
    """An APEX's notice with its files under the name the APEX is mounted
    as: the notice lists them under the module's name, its file's stem."""
    if module == name:
        return notice
    return notice.replace(f"<strong>{module}/", f"<strong>{name}/")


def _varint(data: bytes, offset: int) -> tuple[int, int]:
    value = shift = 0
    while True:
        if offset >= len(data):
            raise ValueError("truncated varint")
        byte = data[offset]
        offset += 1
        value |= (byte & 0x7F) << shift
        if not byte & 0x80:
            return value, offset
        shift += 7


def manifest_name(manifest: bytes) -> str | None:
    """The name in an apex_manifest.pb (ApexManifest's field 1)."""
    offset = 0
    while offset < len(manifest):
        key, offset = _varint(manifest, offset)
        field, wire = key >> 3, key & 7
        if wire == 0:
            _, offset = _varint(manifest, offset)
        elif wire == 1:
            offset += 8
        elif wire == 5:
            offset += 4
        elif wire == 2:
            length, offset = _varint(manifest, offset)
            if field == 1:
                return manifest[offset:offset + length].decode("utf-8")
            offset += length
        else:
            raise ValueError(f"unsupported wire type {wire}")
    return None


def find_apex(directory: pathlib.Path, name: str) -> list[pathlib.Path]:
    """The APEX files in `directory` whose manifest names `name`."""
    found = []
    for candidate in sorted(directory.glob("*.apex")):
        with zipfile.ZipFile(candidate) as archive:
            if "apex_manifest.pb" not in archive.namelist():
                continue
            if manifest_name(archive.read("apex_manifest.pb")) == name:
                found.append(candidate)
    return found


def partition_entry(release: pathlib.Path, name: str) -> dict | None:
    layout = json.loads((release / "guest" / "partition-layout.json"
                         ).read_text())
    matches = [p for p in layout["system_disk"]["partitions"]
               if p["name"] == name]
    return matches[0] if len(matches) == 1 else None


def copy_partition(release: pathlib.Path, partition: dict,
                   image: pathlib.Path) -> bool:
    """Copy a partition's image out of system.img; whether it matches the
    digest the release records."""
    digest = hashlib.sha256()
    with open(release / "guest" / "system.img", "rb") as source, \
            open(image, "wb") as sink:
        source.seek(partition["start_bytes"])
        remaining = partition["image_bytes"]
        while remaining:
            chunk = source.read(min(remaining, 8 << 20))
            if not chunk:
                print("short read of system.img", file=sys.stderr)
                return False
            sink.write(chunk)
            digest.update(chunk)
            remaining -= len(chunk)
    if digest.hexdigest() != partition["sha256"]:
        print(f"the copied {partition['name']} partition does not match "
              "the digest the release records", file=sys.stderr)
        return False
    return True


def extract_apex(arguments: argparse.Namespace) -> int:
    root = arguments.out / "root"
    stamp = arguments.out / "identity.json"
    system = find_apex(arguments.system_root / "system" / "apex",
                       arguments.apex)
    if len(system) > 1:
        print(f"more than one APEX named {arguments.apex}", file=sys.stderr)
        return 1
    vendor_root = arguments.out / "partition"
    if system:
        source = system[0]
        digest = hashlib.sha256(source.read_bytes()).hexdigest()
        identity = {"apex": arguments.apex, "apex_sha256": digest}
        if current(stamp, identity, root):
            return 0
        if arguments.out.exists():
            shutil.rmtree(arguments.out)
        arguments.out.mkdir(parents=True)
    else:
        partition = partition_entry(arguments.release, APEX_PARTITION)
        if partition is None:
            print(f"no APEX {arguments.apex} in the system partition and no "
                  f"{APEX_PARTITION} partition", file=sys.stderr)
            return 1
        identity = {"apex": arguments.apex, "partition": APEX_PARTITION,
                    "partition_sha256": partition["sha256"]}
        if current(stamp, identity, root):
            return 0
        if arguments.out.exists():
            shutil.rmtree(arguments.out)
        arguments.out.mkdir(parents=True)
        image = arguments.out / "partition.erofs"
        if not copy_partition(arguments.release, partition, image):
            return 1
        unpack(arguments.fsck_erofs, image, vendor_root)
        image.unlink()
        found = find_apex(vendor_root / "apex", arguments.apex)
        if len(found) != 1:
            print(f"{len(found)} APEXes named {arguments.apex} in the system "
                  f"and {APEX_PARTITION} partitions", file=sys.stderr)
            return 1
        source = found[0]
    with zipfile.ZipFile(source) as archive:
        image = arguments.out / "apex_payload.img"
        with archive.open("apex_payload.img") as payload, \
                open(image, "wb") as sink:
            shutil.copyfileobj(payload, sink)
        if NOTICE_MEMBER in archive.namelist():
            notice = gzip.decompress(archive.read(NOTICE_MEMBER)).decode()
            (arguments.out / NOTICE_NAME).write_bytes(gzip.compress(
                mounted_notice(notice, source.stem, arguments.apex).encode(),
                mtime=0))
    unpack(arguments.fsck_erofs, image, root)
    image.unlink()
    shutil.rmtree(vendor_root, ignore_errors=True)
    stamp.write_text(json.dumps(identity, indent=2, sort_keys=True) + "\n")
    return 0


def sha256_of(path: pathlib.Path) -> str:
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        while chunk := handle.read(8 << 20):
            digest.update(chunk)
    return digest.hexdigest()


def check_seeds(arguments: argparse.Namespace) -> int:
    """The release's seeds are the ones its manifest records."""
    manifest = json.loads((arguments.release / "release-manifest.json"
                           ).read_text())
    seeds = arguments.release / "seeds"
    record = manifest.get("seeds")
    if not isinstance(record, dict) or not (seeds / "seeds.json").is_file():
        print("the release has no seeds", file=sys.stderr)
        return 1
    digest = sha256_of(seeds / "seeds.json")
    if digest != record.get("manifest_sha256"):
        print("seeds/seeds.json is not the one the release manifest records",
              file=sys.stderr)
        return 1
    identity = {"release_id": manifest["release_id"],
                "seeds_manifest_sha256": digest}
    stamp = arguments.out / "identity.json"
    if stamp.exists() and json.loads(stamp.read_text()) == identity:
        os.utime(stamp)
        return 0
    for seed in json.loads((seeds / "seeds.json").read_text())["seeds"]:
        for entry in seed["entries"]:
            if entry["type"] != "file":
                continue
            path = seeds / "files" / entry["path"]
            if path.is_symlink() or not path.is_file() or \
                    path.stat().st_size != entry["size"] or \
                    sha256_of(path) != entry["sha256"]:
                print(f"the seed file {entry['path']} is not the one "
                      "seeds/seeds.json records", file=sys.stderr)
                return 1
    arguments.out.mkdir(parents=True, exist_ok=True)
    stamp.write_text(json.dumps(identity, indent=2, sort_keys=True) + "\n")
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--release", type=pathlib.Path, required=True,
                        help="an accepted release directory")
    parser.add_argument("--partition", default="system")
    parser.add_argument("--apex", help="unpack the APEX of this name "
                        "instead of a partition")
    parser.add_argument("--seeds", action="store_true",
                        help="check the release's seeds instead of unpacking "
                        "an image")
    parser.add_argument("--system-root", type=pathlib.Path,
                        help="the unpacked system partition (with --apex)")
    parser.add_argument("--fsck-erofs", type=pathlib.Path, required=True,
                        help="an fsck.erofs that decodes Zstandard")
    parser.add_argument("--out", type=pathlib.Path, required=True)
    arguments = parser.parse_args(argv)
    if arguments.seeds:
        return check_seeds(arguments)
    if arguments.apex:
        return extract_apex(arguments)
    partition = partition_entry(arguments.release, arguments.partition)
    if partition is None:
        print(f"no partition named {arguments.partition}", file=sys.stderr)
        return 1
    manifest = json.loads((arguments.release / "release-manifest.json"
                           ).read_text())
    identity = {
        "release_id": manifest["release_id"],
        "partition": arguments.partition,
        "partition_sha256": partition["sha256"],
    }
    root = arguments.out / "root"
    stamp = arguments.out / "identity.json"
    if current(stamp, identity, root):
        return 0
    if arguments.out.exists():
        shutil.rmtree(arguments.out)
    arguments.out.mkdir(parents=True)
    image = arguments.out / "partition.erofs"
    if not copy_partition(arguments.release, partition, image):
        return 1
    unpack(arguments.fsck_erofs, image, root)
    image.unlink()
    stamp.write_text(json.dumps(identity, indent=2, sort_keys=True) + "\n")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
