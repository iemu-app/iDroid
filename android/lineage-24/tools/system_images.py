# SPDX-License-Identifier: GPL-2.0-or-later
"""The EROFS images on a release's system disk: its read-only partitions, and the
payload of every APEX in them, each of which the guest mounts from its place."""

from __future__ import annotations

__import__("sys").dont_write_bytecode = True

import io
import struct
import zipfile
from collections.abc import Iterator

import erofs

PARTITIONS = ("system", "system_ext", "product", "vendor", "odm")


class ImageError(Exception):
    pass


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


def has_system_images(disk, partitions: list[dict]) -> bool:
    """Whether the read-only partitions are EROFS images, as a build's are."""
    found = [entry["start_bytes"] for entry in partitions if entry["name"] in PARTITIONS]
    return bool(found) and all(
        disk[start + erofs.SUPERBLOCK_OFFSET : start + erofs.SUPERBLOCK_OFFSET + 4] == erofs.MAGIC
        for start in found
    )


def system_images(disk, partitions: list[dict]) -> Iterator[tuple[str, str, erofs.Erofs]]:
    """(partition, path of the APEX or "", image) of each image on the disk, whose
    layout's list of partitions is `partitions`."""
    for partition in partitions:
        name = partition["name"]
        if name not in PARTITIONS:
            continue
        image = erofs.Erofs(disk, partition["start_bytes"], name)
        yield name, "", image
        for path, inode in image.walk():
            if not path.endswith(".apex"):
                continue
            if inode.layout not in (erofs.LAYOUT_FLAT_PLAIN, erofs.LAYOUT_FLAT_INLINE):
                raise ImageError(f"{name}{path} is stored compressed")
            position = partition["start_bytes"] + inode.block_address * image.block_size
            start = payload_offset(disk, position, inode.size)
            if start is not None:
                yield name, path, erofs.Erofs(disk, start, path)
