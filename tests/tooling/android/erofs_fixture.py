# SPDX-License-Identifier: GPL-2.0-or-later
"""Synthetic EROFS images shared by the Android tooling tests.

An image carries the superblock mkfs.erofs writes for compressed EROFS on 4 KiB blocks
and, when asked, the metadata of a tree of empty regular files: enough for the
verifiers' superblock and directory reads, with no file data. erofs_image()
writes a whole image with file data, compressed files included, for the
reader in android/lineage-24/tools/erofs.py.
"""

from __future__ import annotations

__import__("sys").dont_write_bytecode = True

import struct
from dataclasses import dataclass


def synthetic_erofs_tree(files: tuple[str, ...]) -> bytes:
    """The metadata block of an EROFS image holding empty regular files at these paths.

    Every inode is a compact one and every directory keeps its entries behind its inode,
    as mkfs.erofs lays out a small tree. The inodes start at node id 0, the root.
    """
    children: list[dict[str, int]] = [{}]
    parents = [0]
    for path in files:
        node = 0
        for part in path.split("/"):
            if part not in children[node]:
                children.append({})
                parents.append(node)
                children[node][part] = len(children) - 1
            node = children[node][part]
    # Each directory lists "." and ".." and then its names in order, as the 12-byte
    # entries (node id, name offset, file type) followed by the names.
    listings = []
    for index, names in enumerate(children):
        listing = [(".", index, 2), ("..", parents[index], 2)]
        for name, child in sorted(names.items()):
            listing.append((name, child, 2 if children[child] else 1))
        listings.append(listing)
    sizes = [
        12 * len(listing) + sum(len(name.encode()) for name, _, _ in listing)
        for listing in listings
    ]
    # A directory takes its inode slot and the slots of its entries; a file one slot.
    slots = [1 + (size + 31) // 32 if children[index] else 1 for index, size in enumerate(sizes)]
    nids = [sum(slots[:index]) for index in range(len(slots))]
    block = bytearray(4096)
    for index, listing in enumerate(listings):
        inode = nids[index] * 32
        if not children[index]:
            struct.pack_into("<HHHHI", block, inode, 0, 0, 0o100644, 1, 0)
            continue
        struct.pack_into("<HHHHI", block, inode, 2 << 1, 0, 0o040755, 2, sizes[index])
        name_offset = 12 * len(listing)
        for position, (name, target, file_type) in enumerate(listing):
            struct.pack_into("<QHB", block, inode + 32 + 12 * position,
                             nids[target], name_offset, file_type)
            block[inode + 32 + name_offset : inode + 32 + name_offset + len(name)] = name.encode()
            name_offset += len(name.encode())
    return bytes(block)


def synthetic_erofs_image(*, algorithms: int = (1 << 0) | (1 << 3), features: int = 0x3,
                          block_bits: int = 12, sparse: bool = False,
                          files: tuple[str, ...] = ()) -> bytes:
    """The head of an EROFS image: the superblock at 1024, then the metadata of `files`.

    The defaults are what mkfs.erofs writes for zstd and LZ4HC and 16 KiB clusters on
    4 KiB blocks (ZERO_PADDING and BIG_PCLUSTER, the LZ4 and zstd bits of the algorithm
    mask). A
    sparse image carries the first block as a RAW chunk and a hole behind it.
    """
    block = bytearray(4096)
    block[1024 : 1024 + 4] = b"\xe2\xe1\xf5\xe0"
    block[1024 + 12] = block_bits
    struct.pack_into("<IH", block, 1024 + 80, features, algorithms)
    if files:
        struct.pack_into("<I", block, 1024 + 40, 1)
        return bytes(block) + synthetic_erofs_tree(files)
    if not sparse:
        return bytes(block)
    header = struct.pack("<IHHHHIIII", 0xED26FF3A, 1, 0, 28, 12, 4096, 4, 2, 0)
    return (
        header
        + struct.pack("<HHII", 0xCAC1, 0, 1, 12 + 4096) + bytes(block)
        + struct.pack("<HHII", 0xCAC3, 0, 3, 12)
    )


# What erofs_image() stores a file as.
PLAIN = "plain"
INLINE = "inline"
SYMLINK = "symlink"


@dataclass(frozen=True)
class Compressed:
    """A file compressed with full logical-cluster indexes, as mkfs.erofs
    writes one: `extents` are (start, kind) in file order, kind "zstd" for a
    zstd cluster, "big" for one spanning several blocks (BIG_PCLUSTER_1 with
    the block count in the next index), "lz4" for a one-block LZ4 cluster (the
    file's second algorithm, HEAD2, as a block of literals), or "plain" and
    "interlaced" for an uncompressed one-block cluster. Each extent runs to the next one's start,
    and no two start in the same 4 KiB logical cluster."""

    data: bytes
    extents: tuple[tuple[int, str], ...]
    advise: int = 0


def lz4_literal_block(data: bytes) -> bytes:
    """An LZ4 block of one sequence that holds `data` as literals, which every
    decoder reads back."""
    length = len(data)
    if length < 15:
        return bytes([length << 4]) + data
    extra = length - 15
    return bytes([0xF0]) + b"\xff" * (extra // 255) + bytes([extra % 255]) + data


def erofs_image(tree: dict[str, object]) -> bytes:
    """A whole EROFS image on 4 KiB blocks holding `tree`: each absolute path
    maps to bytes (a flat file), (INLINE, bytes), (SYMLINK, target) or a
    Compressed file; directories are implied. Inodes are compact, directories
    inline, and the superblock is what mkfs.erofs writes for zstd and LZ4HC."""
    block = 4096
    nodes: list[dict] = [{"kind": "dir", "children": {}, "parent": 0}]
    for path, value in sorted(tree.items()):
        node = 0
        parts = path.strip("/").split("/")
        for part in parts[:-1]:
            children = nodes[node]["children"]
            if part not in children:
                nodes.append({"kind": "dir", "children": {}, "parent": node})
                children[part] = len(nodes) - 1
            node = children[part]
        nodes.append({"kind": "leaf", "value": value, "parent": node})
        nodes[node]["children"][parts[-1]] = len(nodes) - 1

    def directory_bytes(index: int, nids: list[int]) -> bytes:
        children = nodes[index]["children"]
        listing = [(".", index), ("..", nodes[index]["parent"])] + sorted(children.items())
        header = bytearray()
        names = bytearray()
        name_offset = 12 * len(listing)
        for name, child in listing:
            kind = nodes[child]["kind"]
            value = nodes[child].get("value")
            file_type = 2 if kind == "dir" else 7 if isinstance(value, tuple) and value[0] == SYMLINK else 1
            header += struct.pack("<QHBB", nids[child] if nids else 0, name_offset + len(names), file_type, 0)
            names += name.encode()
        return bytes(header + names)

    def inline_bytes(index: int, nids: list[int]) -> bytes:
        node = nodes[index]
        if node["kind"] == "dir":
            return directory_bytes(index, nids)
        value = node["value"]
        if isinstance(value, tuple):
            return value[1].encode() if value[0] == SYMLINK else value[1]
        if isinstance(value, Compressed):
            lclusters = -(-len(value.data) // block)
            return bytes(8 + 8 * lclusters)
        return b""

    slots = [1 + -(-len(inline_bytes(index, [])) // 32) for index in range(len(nodes))]
    nids = [sum(slots[:index]) for index in range(len(nodes))]
    meta_blocks = -(-sum(slots) * 32 // block)
    meta = bytearray(meta_blocks * block)
    data = bytearray()
    first_data_block = 1 + meta_blocks

    def put_data(payload: bytes) -> int:
        address = first_data_block + len(data) // block
        data.extend(payload + bytes(-len(payload) % block))
        return address

    for index, node in enumerate(nodes):
        at = nids[index] * 32
        if node["kind"] == "dir":
            payload = directory_bytes(index, nids)
            struct.pack_into("<HHHHIII", meta, at, 2 << 1, 0, 0o040755, 2, len(payload), 0, 0)
            meta[at + 32 : at + 32 + len(payload)] = payload
            continue
        value = node["value"]
        if isinstance(value, Compressed):
            size = len(value.data)
            lclusters = -(-size // block)
            starts = [start for start, _ in value.extents]
            indexes = [None] * lclusters
            advise = value.advise
            # With big clusters every compressed head that has a next index
            # records its block count there.
            big = any(kind == "big" for _, kind in value.extents)
            if big:
                advise |= 0x2
            for position, (start, kind) in enumerate(value.extents):
                end = starts[position + 1] if position + 1 < len(starts) else size
                chunk = value.data[start:end]
                if kind in ("zstd", "big"):
                    from compression import zstd  # Python 3.14
                    frame = zstd.compress(chunk)
                    blocks = 1 if kind == "zstd" else -(-len(frame) // block)
                    stored = bytes(blocks * block - len(frame)) + frame
                    head_type = 1
                elif kind == "lz4":
                    frame = lz4_literal_block(chunk)
                    blocks = 1
                    stored = bytes(block - len(frame)) + frame
                    head_type = 3
                else:
                    blocks = 1
                    stored = bytearray(block)
                    if kind == "interlaced":
                        advise |= 0x10
                        first = min(block - start % block, len(chunk))
                        stored[block - first :] = chunk[:first]
                        stored[: len(chunk) - first] = chunk[first:]
                    else:
                        stored[: len(chunk)] = chunk
                    head_type = 0
                address = put_data(bytes(stored))
                lcn = start // block
                indexes[lcn] = struct.pack("<HHI", head_type, start % block, address)
                following = [s // block for s in starts[position + 1 :]]
                next_head = following[0] if following else lclusters
                for nonhead in range(lcn + 1, min(next_head, lclusters)):
                    delta0 = nonhead - lcn
                    if big and head_type == 1 and nonhead == lcn + 1:
                        delta0 = 0x800 | blocks
                    indexes[nonhead] = struct.pack("<HHHH", 2, 0, delta0, next_head - nonhead)
            struct.pack_into("<HHHHIII", meta, at, 1 << 1, 0, 0o100644, 1, size, 0, 0)
            second = 0 if any(kind == "lz4" for _, kind in value.extents) else 3
            header = struct.pack("<IHBB", 0, advise, 3 | second << 4, 0)
            meta[at + 32 : at + 40] = header
            for lcn, entry in enumerate(indexes):
                meta[at + 40 + 8 * lcn : at + 48 + 8 * lcn] = entry
            continue
        if isinstance(value, tuple):
            payload = value[1].encode() if value[0] == SYMLINK else value[1]
            mode = 0o120777 if value[0] == SYMLINK else 0o100644
            struct.pack_into("<HHHHIII", meta, at, 2 << 1, 0, mode, 1, len(payload), 0, 0)
            meta[at + 32 : at + 32 + len(payload)] = payload
            continue
        address = put_data(value) if value else 0
        struct.pack_into("<HHHHIII", meta, at, 0, 0, 0o100644, 1, len(value), 0, address)
    superblock = bytearray(block)
    superblock[1024:1028] = b"\xe2\xe1\xf5\xe0"
    superblock[1024 + 12] = 12
    struct.pack_into("<H", superblock, 1024 + 14, nids[0])
    struct.pack_into("<I", superblock, 1024 + 40, 1)
    struct.pack_into("<IH", superblock, 1024 + 80, 0x3, (1 << 0) | (1 << 3))
    return bytes(superblock + meta + data)
