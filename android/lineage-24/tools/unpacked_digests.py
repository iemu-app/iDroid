#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Make the digests of the pieces of a system disk's compressed files.

The host keeps what guests decompress of the system disk and gives it to the next
guest (darwin/device/block/unpacked_files.hpp). It keeps a piece only if its
SHA-256 is the one the release states, in unpacked-digests.bin, which this tool
makes:

    unpacked_digests.py --disk system.img --layout partition-layout.json \\
        --output unpacked-digests.bin [--fsck-erofs PATH]

The files' data is read here, which needs Python 3.14 for its Zstandard, or from
what the named fsck.erofs extracts. make_digests() serves a program that runs under
an older Python: it looks for a newer one.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import mmap
import os
import shutil
import struct
import subprocess
import sys
import tempfile
from collections.abc import Callable, Iterator
from concurrent.futures import ProcessPoolExecutor
from pathlib import Path

sys.dont_write_bytecode = True

sys.path.insert(0, str(Path(__file__).resolve().parent))
import erofs  # noqa: E402
from system_images import ImageError, has_system_images, system_images  # noqa: E402

MAGIC = b"umlunpd1"
PIECE = 65536
DIGEST = 16
# The guest's kernel offers no smaller file (fs/erofs/unpacked.c).
SMALLEST = 16384


class DigestError(Exception):
    pass


ERRORS = (subprocess.CalledProcessError, DigestError, ImageError, erofs.ErofsError)


def compressed_files(image: erofs.Erofs) -> Iterator[tuple[str, erofs.Inode]]:
    """The files of an image whose pieces a guest may offer."""
    for path, inode in image.walk():
        if (
            inode.layout in (erofs.LAYOUT_COMPRESSED_FULL, erofs.LAYOUT_COMPRESSED_COMPACT)
            and inode.size >= SMALLEST
        ):
            yield path, inode


def piece_digests(data: bytes) -> bytes:
    return b"".join(
        hashlib.sha256(data[start : start + PIECE]).digest()[:DIGEST]
        for start in range(0, len(data), PIECE)
    )


def image_digests(disk_path: str, start: int, fsck: str | None) -> list[tuple[int, int, bytes]]:
    """(where its inode lies on the disk, size, digests) of each of the compressed
    files of the image at `start`."""
    with open(disk_path, "rb") as source:
        disk = mmap.mmap(source.fileno(), 0, access=mmap.ACCESS_READ)
    image = erofs.Erofs(disk, start, f"image at {start}")

    def digests(read: Callable[[str, erofs.Inode], bytes]) -> list[tuple[int, int, bytes]]:
        found = []
        for path, inode in compressed_files(image):
            data = read(path, inode)
            if len(data) != inode.size:
                raise DigestError(f"{image.label} {path} gives {len(data)} bytes")
            found.append((start + inode.location, inode.size, piece_digests(data)))
        return found

    if fsck is None:
        return digests(lambda _, inode: image.read(inode))
    with tempfile.TemporaryDirectory(dir=os.path.dirname(disk_path)) as folder:
        root = Path(folder) / "root"
        subprocess.run(
            [fsck, f"--extract={root}", "--no-xattrs", "--no-preserve", f"--offset={start}", disk_path],
            check=True,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        return digests(lambda path, _: (root / path.lstrip("/")).read_bytes())


def digest_table(disk_path: Path, layout: dict, fsck: Path | None, jobs: int) -> bytes | None:
    """The table of the system disk that `layout` describes, or None where its
    partitions are no EROFS images."""
    with disk_path.open("rb") as source:
        disk = mmap.mmap(source.fileno(), 0, access=mmap.ACCESS_READ)
        if not has_system_images(disk, layout.get("partitions", [])):
            return None
        starts = [image.offset for _, _, image in system_images(disk, layout["partitions"])]
    files: list[tuple[int, int, bytes]] = []
    with ProcessPoolExecutor(jobs) as pool:
        for found in pool.map(
            image_digests,
            [str(disk_path)] * len(starts),
            starts,
            [str(fsck) if fsck else None] * len(starts),
        ):
            files += found
    files.sort()
    if len({position for position, _, _ in files}) != len(files):
        raise DigestError("two files have their inodes at one place")
    records = bytearray()
    pieces = bytearray()
    for position, size, digests in files:
        records += struct.pack("<QQII", position, size, len(pieces) // DIGEST, 0)
        pieces += digests
    header = struct.pack(
        "<8sIIII32s8x",
        MAGIC,
        PIECE,
        len(files),
        len(pieces) // DIGEST,
        0,
        bytes.fromhex(layout["sha256"]),
    )
    return header + bytes(records) + bytes(pieces)


def has_zstd(python: str) -> bool:
    command = [python, "-I", "-c", "import compression.zstd"]
    try:
        return subprocess.run(command, capture_output=True, check=False).returncode == 0
    except OSError:
        return False


def make_digests(disk_path: Path, layout_path: Path) -> bytes | None:
    """The table of a release's system disk, whatever Python this is, or None where
    the disk's partitions are no EROFS images."""
    layout = json.loads(layout_path.read_text(encoding="utf-8"))["system_disk"]
    with disk_path.open("rb") as source:
        if os.fstat(source.fileno()).st_size == 0:
            return None
        disk = mmap.mmap(source.fileno(), 0, access=mmap.ACCESS_READ)
        if not has_system_images(disk, layout.get("partitions", [])):
            return None
    if sys.version_info >= (3, 14):
        return digest_table(disk_path.resolve(), layout, None, min(8, os.cpu_count() or 1))
    names = [f"python3.{minor}" for minor in range(20, 13, -1)]
    found = [shutil.which(name) for name in names]
    found += ["/opt/homebrew/bin/python3", "/usr/local/bin/python3"]
    for python in found:
        if python is None or not has_zstd(python):
            continue
        with tempfile.TemporaryDirectory() as folder:
            output = Path(folder) / "digests"
            subprocess.run(
                [python, "-B", __file__, "--disk", str(disk_path.resolve())]
                + ["--layout", str(layout_path), "--output", str(output)],
                check=True,
                stdout=subprocess.DEVNULL,
            )
            return output.read_bytes()
    raise DigestError("the system disk's files are Zstandard, which needs Python 3.14 or later")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--disk", type=Path, required=True)
    parser.add_argument("--layout", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--fsck-erofs", type=Path)
    parser.add_argument("--jobs", type=int, default=min(8, os.cpu_count() or 1))
    arguments = parser.parse_args(argv)
    try:
        layout = json.loads(arguments.layout.read_text())["system_disk"]
        table = digest_table(
            arguments.disk.resolve(), layout, arguments.fsck_erofs, arguments.jobs
        )
        if table is None:
            raise DigestError("the disk's partitions are no EROFS images")
        arguments.output.write_bytes(table)
    except (OSError, ValueError, KeyError, *ERRORS) as error:
        print(f"unpacked-digests: {error}", file=sys.stderr)
        return 1
    print(f"{arguments.output}: {len(table) / 1024:.0f} KiB")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
