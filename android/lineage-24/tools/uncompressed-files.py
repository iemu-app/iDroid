#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Choose the files of the system disk that a build stores uncompressed.

The guest uses the pages of an uncompressed file in place, in the host's mapping
of the system disk (darwin/device/block/README.md, "Files used in place"). That
is worth the space on the device for what every start uses. A start that reads
ahead records what it used (darwin/device/block/boot_readahead.hpp), and this
tool takes the files it used half of, in the partitions and inside the APEXes:

    python3 tools/boot_android.py --instance SETTLED ...   (a minute)
    android/lineage-24/tools/uncompressed-files.py --release DIRECTORY \\
        --recording SETTLED/identity.json.readahead

It rewrites the generated part of overlay/config/erofs_compress_hints.txt and
erofs_apex_payload_hints.txt, for the next build. The recording must be of a start
whose installation has settled: a first start also uses what no later one does.
"""

from __future__ import annotations

import argparse
import io
import json
import mmap
import re
import struct
import sys
import zipfile
from collections import defaultdict
from collections.abc import Iterable
from pathlib import Path

sys.dont_write_bytecode = True

ANDROID_ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ANDROID_ROOT / "tools"))
import erofs  # noqa: E402

CONFIG = ANDROID_ROOT / "overlay/config"
PARTITION_HINTS = CONFIG / "erofs_compress_hints.txt"
PAYLOAD_HINTS = CONFIG / "erofs_apex_payload_hints.txt"
MARKER = "# tools/uncompressed-files.py makes the rest from a recorded start.\n"
HEADING = "uml-readahead 1"
PARTITIONS = ("system", "system_ext", "product", "vendor", "odm")
PAGE = 16384
# A start uses at least this share of a chosen file, and this much of it.
SHARE = 0.5
SMALLEST = 32768
# mkfs.erofs reads a line of hints into 4196 bytes.
LINE = 3000
# As it stands in a quoted path.
BUILD_NUMBER = re.compile(r"@[A-Z0-9]{4}\\\.[0-9]{6}\\\.[0-9A-Z]{3}(?=[@/]|$)")


class ChoiceError(Exception):
    pass


def recorded_pages(text: str, disk_sha256: str) -> set[int]:
    """The pages of the system disk a recording names."""
    lines = text.split("\n")
    if len(lines) < 5 or lines[0] != HEADING or lines[-2:] != ["end", ""]:
        raise ChoiceError("this is not a whole recording")
    if lines[1] != f"system {disk_sha256}":
        raise ChoiceError("the recording is of another system disk than the release's")
    pages: set[int] = set()
    for line in lines[3:-2]:
        kind, _, rest = line.partition(" ")
        if kind == "s":
            _, first, count = (int(field) for field in rest.split())
            pages.update(range(first, first + count))
    if not pages:
        raise ChoiceError("the recording names no page of the system disk")
    return pages


def payload_offset(disk, position: int, size: int) -> int | None:
    """Where the EROFS payload of the APEX at `position` starts on the disk."""
    with zipfile.ZipFile(io.BytesIO(disk[position : position + size])) as apex:
        info = apex.getinfo("apex_payload.img")
    if info.compress_type != zipfile.ZIP_STORED:
        return None
    name, extra = struct.unpack_from("<HH", disk, position + info.header_offset + 26)
    start = position + info.header_offset + 30 + name + extra
    magic = start + erofs.SUPERBLOCK_OFFSET
    return start if disk[magic : magic + 4] == erofs.MAGIC else None


def used_share(image: erofs.Erofs, inode: erofs.Inode, pages: set[int]) -> float:
    """How much of a file's data the recorded pages hold."""
    used = 0.0
    for position, stored, length in image.extents(inode):
        overlap = sum(
            min(position + stored, (page + 1) * PAGE) - max(position, page * PAGE)
            for page in range(position // PAGE, (position + stored - 1) // PAGE + 1)
            if page in pages
        )
        used += length * overlap / stored
    return used / inode.size


def chosen(image: erofs.Erofs, pages: set[int]) -> dict[str, int]:
    """The files of an image a start uses enough of, with their sizes."""
    paths = {}
    for path, inode in image.walk():
        if inode.size < SMALLEST or path.endswith(".apex"):
            continue
        share = used_share(image, inode, pages)
        if share >= SHARE and share * inode.size >= SMALLEST:
            paths[path.lstrip("/")] = inode.size
    return paths


def choose(release: Path, recording: str) -> tuple[dict[str, int], dict[str, int]]:
    """The chosen files of the partitions, each after its partition's name, and of
    the APEX payloads, each after its APEX's path."""
    layout = json.loads((release / "guest/partition-layout.json").read_text())["system_disk"]
    pages = recorded_pages(recording, layout["sha256"])
    partitions: dict[str, int] = {}
    payloads: dict[str, int] = {}
    with (release / "guest/system.img").open("rb") as source:
        disk = mmap.mmap(source.fileno(), 0, access=mmap.ACCESS_READ)
        for partition in layout["partitions"]:
            if partition["name"] not in PARTITIONS:
                continue
            image = erofs.Erofs(disk, partition["start_bytes"], partition["name"])
            for path, size in chosen(image, pages).items():
                partitions[f"{partition['name']}:{path}"] = size
            for path, inode in image.walk():
                if not path.endswith(".apex"):
                    continue
                if inode.layout not in (erofs.LAYOUT_FLAT_PLAIN, erofs.LAYOUT_FLAT_INLINE):
                    raise ChoiceError(f"{partition['name']}{path} is stored compressed")
                position = partition["start_bytes"] + inode.block_address * image.block_size
                start = payload_offset(disk, position, inode.size)
                if start is not None:
                    for file, size in chosen(erofs.Erofs(disk, start, path), pages).items():
                        payloads[f"{path}:{file}"] = size
    return partitions, payloads


def rules(files: Iterable[str]) -> str:
    """Hints that store the files of these paths uncompressed, a line
    for each folder and name ending. An APEX's folder and the names made from it
    hold the build's number (@CP2A.260605.016), which stands for any."""
    groups: dict[tuple[str, str], set[str]] = defaultdict(set)
    for file in files:
        folder, _, name = file.partition(":")[2].rpartition("/")
        stem, dot, ending = name.rpartition(".")
        if not dot or not re.fullmatch(r"[a-z0-9]+", ending):
            stem, ending = name, ""
        groups[folder, ending].add(stem)

    def quoted(text: str) -> str:
        text = re.sub(r"([.\[\]{}()*+?^$|\\])", r"\\\1", text)
        return BUILD_NUMBER.sub("@[^@/]*", text)

    lines = []
    for (folder, ending), stems in sorted(groups.items()):
        where = quoted(folder)
        head = f"0 ^{where}/" if where else "0 ^"
        tail = f"\\.{ending}$" if ending else "$"
        names: list[str] = []
        for stem in sorted(stems):
            if names and len("|".join([*names, quoted(stem)])) + len(head + tail) + 2 > LINE:
                lines.append(f"{head}({'|'.join(names)}){tail}")
                names = []
            names.append(quoted(stem))
        lines.append(f"{head}({'|'.join(names)}){tail}")
    return "".join(f"{line}\n" for line in lines)


def rewrite(path: Path, generated: str) -> None:
    text = path.read_text()
    head, marker, _ = text.partition(MARKER)
    if not marker:
        raise ChoiceError(f"{path} has no generated part")
    path.write_text(head + marker + generated)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--release", type=Path, required=True)
    parser.add_argument("--recording", type=Path, required=True)
    arguments = parser.parse_args(argv)
    try:
        partitions, payloads = choose(arguments.release, arguments.recording.read_text())
        rewrite(PARTITION_HINTS, rules(partitions))
        rewrite(PAYLOAD_HINTS, rules(payloads))
    except (OSError, ValueError, KeyError, ChoiceError, erofs.ErofsError) as error:
        print(f"uncompressed-files: {error}", file=sys.stderr)
        return 1
    for name, files in (("partitions", partitions), ("APEX payloads", payloads)):
        print(f"{name}: {len(files)} files, {sum(files.values()) / 1e6:.0f} MB")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
