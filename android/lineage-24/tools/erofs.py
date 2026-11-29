# SPDX-License-Identifier: GPL-2.0-or-later
"""Read files out of an EROFS image, compressed ones included.

The product's read-only partitions and APEX payloads are EROFS with zstd and
LZ4 on 4 KiB blocks (android_image.py reads the parameters). This reader
follows the on-disk format of the kernel's fs/erofs (erofs_fs.h, zmap.c): flat
and inline files, compressed files with full or compact logical-cluster
indexes, big physical clusters, zero padding, and uncompressed clusters stored
shifted or interlaced. Tail packing, fragments and chunk-based files raise
ErofsError, as does any algorithm but zstd and LZ4; none of them is in the
product's images.
"""

from __future__ import annotations

__import__("sys").dont_write_bytecode = True

import stat
import struct
from dataclasses import dataclass


class ErofsError(Exception):
    pass


MAGIC = b"\xe2\xe1\xf5\xe0"
SUPERBLOCK_OFFSET = 1024
ISLOT_SIZE = 32
DIRENT_SIZE = 12

# i_format bits 1-3.
LAYOUT_FLAT_PLAIN = 0
LAYOUT_COMPRESSED_FULL = 1
LAYOUT_FLAT_INLINE = 2
LAYOUT_COMPRESSED_COMPACT = 3

# z_erofs_map_header.h_advise.
ADVISE_COMPACTED_2B = 0x1
ADVISE_BIG_PCLUSTER_1 = 0x2
ADVISE_BIG_PCLUSTER_2 = 0x4
ADVISE_INLINE_PCLUSTER = 0x8
ADVISE_INTERLACED_PCLUSTER = 0x10
ADVISE_FRAGMENT_PCLUSTER = 0x20

# Logical cluster types.
TYPE_PLAIN = 0
TYPE_HEAD1 = 1
TYPE_NONHEAD = 2
TYPE_HEAD2 = 3

INDEX_D0_CBLKCNT = 1 << 11
ALGORITHM_LZ4 = 0
ALGORITHM_ZSTD = 3


@dataclass(frozen=True)
class Inode:
    nid: int
    location: int
    inode_size: int
    xattr_size: int
    layout: int
    mode: int
    size: int
    block_address: int

    @property
    def is_directory(self) -> bool:
        return stat.S_ISDIR(self.mode)

    @property
    def is_symlink(self) -> bool:
        return stat.S_ISLNK(self.mode)


@dataclass
class _Lcluster:
    lcn: int
    type: int
    clusterofs: int = 0
    pblk: int = 0
    delta0: int = 0
    delta1: int = 0
    compressed_blocks: int = 0


class Erofs:
    """An EROFS image in a buffer (bytes, mmap or memoryview), at `offset`."""

    def __init__(self, buffer, offset: int = 0, label: str = "EROFS image"):
        self.buffer = buffer
        self.offset = offset
        self.label = label
        superblock = offset + SUPERBLOCK_OFFSET
        if bytes(buffer[superblock : superblock + 4]) != MAGIC:
            raise ErofsError(f"{label} is not an EROFS image")
        self.block_bits = buffer[superblock + 12]
        self.block_size = 1 << self.block_bits
        self.root_nid = struct.unpack_from("<H", buffer, superblock + 14)[0]
        self.meta_block = struct.unpack_from("<I", buffer, superblock + 40)[0]
        self.feature_incompat = struct.unpack_from("<I", buffer, superblock + 80)[0]
        self.algorithms = struct.unpack_from("<H", buffer, superblock + 84)[0]

    def _bytes(self, position: int, length: int) -> bytes:
        start = self.offset + position
        data = bytes(self.buffer[start : start + length])
        if len(data) != length:
            raise ErofsError(f"{self.label} ends before byte {position + length}")
        return data

    def inode(self, nid: int) -> Inode:
        location = self.meta_block * self.block_size + nid * ISLOT_SIZE
        head = self._bytes(location, 64)
        i_format, xattr_count, mode = struct.unpack_from("<HHH", head, 0)
        if i_format & 1:
            inode_size = 64
            size = struct.unpack_from("<Q", head, 8)[0]
        else:
            inode_size = 32
            size = struct.unpack_from("<I", head, 8)[0]
        xattr_size = 12 + (xattr_count - 1) * 4 if xattr_count else 0
        block_address = struct.unpack_from("<I", head, 16)[0]
        return Inode(nid, location, inode_size, xattr_size, (i_format >> 1) & 7,
                     mode, size, block_address)

    # -- paths

    def directory(self, inode: Inode) -> dict[str, int]:
        """A directory's entries by name, to node ids."""
        if not inode.is_directory:
            raise ErofsError(f"{self.label} node {inode.nid} is not a directory")
        data = self.read(inode)
        entries: dict[str, int] = {}
        for start in range(0, len(data), self.block_size):
            block = data[start : start + self.block_size]
            count = struct.unpack_from("<H", block, 8)[0] // DIRENT_SIZE
            for index in range(count):
                nid, name_offset, _ = struct.unpack_from("<QHB", block, index * DIRENT_SIZE)
                if index + 1 < count:
                    name_end = struct.unpack_from("<H", block, (index + 1) * DIRENT_SIZE + 8)[0]
                else:
                    name_end = block.find(b"\0", name_offset)
                    if name_end < 0:
                        name_end = len(block)
                if not DIRENT_SIZE * count <= name_offset <= name_end <= len(block):
                    raise ErofsError(f"{self.label} directory {inode.nid} is malformed")
                entries[block[name_offset:name_end].decode("utf-8", "surrogateescape")] = nid
        return entries

    def lookup(self, path: str) -> Inode | None:
        """The inode at an absolute path, following symbolic links inside the
        image; None when the path is not there."""
        parts = [part for part in path.split("/") if part]
        inode = self.inode(self.root_nid)
        followed = 0
        index = 0
        stack = [inode]
        while index < len(parts):
            part = parts[index]
            index += 1
            if part == ".":
                continue
            if part == "..":
                if len(stack) > 1:
                    stack.pop()
                continue
            if not stack[-1].is_directory:
                return None
            nid = self.directory(stack[-1]).get(part)
            if nid is None:
                return None
            child = self.inode(nid)
            if child.is_symlink:
                followed += 1
                if followed > 40:
                    raise ErofsError(f"{self.label} has a symbolic link loop at {path}")
                target = self.read(child).decode("utf-8", "surrogateescape")
                if target.startswith("/"):
                    stack = stack[:1]
                parts = [p for p in target.split("/") if p] + parts[index:]
                index = 0
                continue
            stack.append(child)
        return stack[-1]

    # -- file data

    def read(self, inode: Inode) -> bytes:
        if inode.layout == LAYOUT_FLAT_PLAIN:
            return self._bytes(inode.block_address * self.block_size, inode.size)
        if inode.layout == LAYOUT_FLAT_INLINE:
            blocks = -(-inode.size // self.block_size) - 1 if inode.size else 0
            head = self._bytes(inode.block_address * self.block_size, blocks * self.block_size)
            tail = self._bytes(inode.location + inode.inode_size + inode.xattr_size,
                               inode.size - blocks * self.block_size)
            return head + tail
        if inode.layout in (LAYOUT_COMPRESSED_FULL, LAYOUT_COMPRESSED_COMPACT):
            return _CompressedFile(self, inode).read()
        raise ErofsError(f"{self.label} node {inode.nid} has data layout {inode.layout}")

    def walk(self, path: str = "/"):
        """(path, inode) of every regular file under a directory, without
        following symbolic links."""
        directory = self.lookup(path)
        if directory is None or not directory.is_directory:
            return
        pending = [(path.rstrip("/"), directory)]
        while pending:
            prefix, inode = pending.pop()
            for name, nid in sorted(self.directory(inode).items()):
                if name in (".", ".."):
                    continue
                child = self.inode(nid)
                if child.is_directory:
                    pending.append((f"{prefix}/{name}", child))
                elif stat.S_ISREG(child.mode):
                    yield f"{prefix}/{name}", child

    def read_path(self, path: str) -> bytes:
        inode = self.lookup(path)
        if inode is None:
            raise ErofsError(f"{self.label} has no {path}")
        if not stat.S_ISREG(inode.mode):
            raise ErofsError(f"{self.label} {path} is not a regular file")
        return self.read(inode)


class _CompressedFile:
    """One compressed file, after the kernel's zmap.c."""

    def __init__(self, image: Erofs, inode: Inode):
        self.image = image
        self.inode = inode
        self.label = f"{image.label} node {inode.nid}"
        self.index_base = _align(inode.location + inode.inode_size + inode.xattr_size, 8)
        header = image._bytes(self.index_base, 8)
        _, self.advise, algorithm_types, cluster_bits = struct.unpack_from("<IHBB", header)
        if cluster_bits & 0x80 or self.advise & (ADVISE_INLINE_PCLUSTER | ADVISE_FRAGMENT_PCLUSTER):
            raise ErofsError(f"{self.label} uses tail packing or fragments")
        self.algorithms = (algorithm_types & 15, algorithm_types >> 4)
        self.cluster_bits = image.block_bits + (cluster_bits & 7)
        self.compact = inode.layout == LAYOUT_COMPRESSED_COMPACT
        self.lclusters = -(-inode.size // image.block_size)

    def _full(self, lcn: int) -> _Lcluster:
        position = self.index_base + 8 + lcn * 8
        advise, clusterofs, blkaddr = struct.unpack_from("<HHI", self.image._bytes(position, 8))
        cluster = _Lcluster(lcn, advise & 3)
        if cluster.type == TYPE_NONHEAD:
            cluster.clusterofs = 1 << self.cluster_bits
            cluster.delta0 = blkaddr & 0xffff
            cluster.delta1 = blkaddr >> 16
            if cluster.delta0 & INDEX_D0_CBLKCNT:
                cluster.compressed_blocks = cluster.delta0 & ~INDEX_D0_CBLKCNT
                cluster.delta0 = 1
        else:
            cluster.clusterofs = clusterofs
            cluster.pblk = blkaddr
        return cluster

    def _compact(self, lcn: int) -> _Lcluster:
        """z_erofs_load_compact_lcluster: the index packs lclusters two to a
        4-byte unit or sixteen to a 2-byte one, each pack ending in the block
        address its heads count from."""
        ebase = self.index_base + 8
        total = self.lclusters
        initial_4b = ((32 - ebase % 32) // 4) & 7
        compacted_2b = 0
        if self.advise & ADVISE_COMPACTED_2B and initial_4b < total:
            compacted_2b = (total - initial_4b) // 16 * 16
        position = ebase
        shift = 2
        rest = lcn
        if rest >= initial_4b:
            position += initial_4b * 4
            rest -= initial_4b
            if rest < compacted_2b:
                shift = 1
            else:
                position += compacted_2b * 2
                rest -= compacted_2b
        position += rest << shift
        if shift == 2 and self.cluster_bits <= 14:
            count = 2
        elif shift == 1 and self.cluster_bits <= 12:
            count = 16
        else:
            raise ErofsError(f"{self.label} has an unsupported compact index")
        pack_size = count << shift
        pack_start = position - (position & (pack_size - 1))
        pack = self.image._bytes(pack_start, pack_size)
        lobits = max(self.cluster_bits, INDEX_D0_CBLKCNT.bit_length())
        encodebits = (pack_size - 4) * 8 // count
        i = (position - pack_start) >> shift

        def decode(at: int) -> tuple[int, int]:
            bit = encodebits * at
            value = int.from_bytes(pack[bit // 8 : bit // 8 + 4].ljust(4, b"\0"), "little") >> (bit & 7)
            return value & ((1 << lobits) - 1), (value >> lobits) & 3

        lo, kind = decode(i)
        cluster = _Lcluster(lcn, kind)
        big = bool(self.advise & ADVISE_BIG_PCLUSTER_1)
        if kind == TYPE_NONHEAD:
            cluster.clusterofs = 1 << self.cluster_bits
            # delta[1]: the distance to the next head (get_compacted_la_distance).
            distance, j, last = 0, i, lo
            while j < count:
                last, other = decode(j)
                if other != TYPE_NONHEAD:
                    break
                distance += 1
                j += 1
            else:
                if not last & INDEX_D0_CBLKCNT:
                    distance += last - 1
            cluster.delta1 = distance
            if lo & INDEX_D0_CBLKCNT:
                if not big:
                    raise ErofsError(f"{self.label} has a block count without big clusters")
                cluster.compressed_blocks = lo & ~INDEX_D0_CBLKCNT
                cluster.delta0 = 1
            elif i + 1 != count:
                cluster.delta0 = lo
            else:
                # The last lcluster of a pack keeps delta[1]; delta[0] comes
                # from the one before it.
                previous, other = decode(i - 1)
                if other != TYPE_NONHEAD:
                    previous = 0
                elif previous & INDEX_D0_CBLKCNT:
                    previous = 1
                cluster.delta0 = previous + 1
            return cluster
        cluster.clusterofs = lo
        if not big:
            blocks = 1
            while i > 0:
                i -= 1
                lo, other = decode(i)
                if other == TYPE_NONHEAD:
                    i -= lo
                if i >= 0:
                    blocks += 1
        else:
            blocks = 0
            while i > 0:
                i -= 1
                lo, other = decode(i)
                if other == TYPE_NONHEAD:
                    if lo & INDEX_D0_CBLKCNT:
                        i -= 1
                        blocks += lo & ~INDEX_D0_CBLKCNT
                        continue
                    if lo <= 1:
                        raise ErofsError(f"{self.label} has a plain delta of {lo} with big clusters")
                    i -= lo - 2
                    continue
                blocks += 1
        cluster.pblk = struct.unpack_from("<I", pack, pack_size - 4)[0] + blocks
        return cluster

    def _load(self, lcn: int) -> _Lcluster:
        if lcn >= self.lclusters:
            raise ErofsError(f"{self.label} has no lcluster {lcn}")
        return self._compact(lcn) if self.compact else self._full(lcn)

    def _compressed_length(self, head: _Lcluster) -> int:
        """z_erofs_get_extent_compressedlen, in bytes."""
        single = 1 << self.cluster_bits
        big = ADVISE_BIG_PCLUSTER_1 if head.type == TYPE_HEAD1 else ADVISE_BIG_PCLUSTER_2
        if head.type == TYPE_PLAIN or not self.advise & big:
            return single
        if head.lcn + 1 >= self.lclusters:
            return single
        following = self._load(head.lcn + 1)
        if following.type != TYPE_NONHEAD:
            return single
        if following.delta0 != 1 or not following.compressed_blocks:
            raise ErofsError(f"{self.label} has no block count after lcluster {head.lcn}")
        return following.compressed_blocks << self.image.block_bits

    def read(self) -> bytes:
        size = self.inode.size
        out = bytearray(size)
        heads = []
        lcn = 0
        while lcn < self.lclusters:
            cluster = self._load(lcn)
            if cluster.type == TYPE_NONHEAD:
                lcn += max(cluster.delta1, 1)
                continue
            heads.append(cluster)
            lcn += 1
        if not heads or heads[0].lcn != 0 or heads[0].clusterofs != 0:
            raise ErofsError(f"{self.label} does not begin with a head lcluster")
        for index, head in enumerate(heads):
            start = (head.lcn << self.cluster_bits) | head.clusterofs
            end = size
            if index + 1 < len(heads):
                following = heads[index + 1]
                end = min(size, (following.lcn << self.cluster_bits) | following.clusterofs)
            if end <= start:
                continue
            physical = head.pblk << self.image.block_bits
            stored = self.image._bytes(physical, self._compressed_length(head))
            length = end - start
            if head.type == TYPE_PLAIN:
                if self.advise & ADVISE_INTERLACED_PCLUSTER:
                    first = min(self.image.block_size - (start & (self.image.block_size - 1)), length)
                    data = stored[len(stored) - first :] + stored[: length - first]
                else:
                    data = stored[:length]
            else:
                algorithm = self.algorithms[0 if head.type == TYPE_HEAD1 else 1]
                # The compressed bytes sit at the end of the physical cluster,
                # behind zeros.
                payload = stored.lstrip(b"\0")
                if algorithm == ALGORITHM_LZ4:
                    data = _lz4_block(payload, length, f"{self.label} cluster at {start}")
                elif algorithm == ALGORITHM_ZSTD:
                    try:
                        from compression import zstd  # Python 3.14
                    except ImportError:
                        raise ErofsError(
                            "reading zstd clusters needs Python 3.14 (compression.zstd)"
                        ) from None
                    try:
                        data = zstd.decompress(payload)
                    except zstd.ZstdError as error:
                        raise ErofsError(f"{self.label} cluster at {start}: {error}") from None
                else:
                    raise ErofsError(f"{self.label} uses compression algorithm {algorithm}")
            if len(data) < length:
                raise ErofsError(f"{self.label} cluster at {start} gives {len(data)} of {length} bytes")
            out[start:end] = data[:length]
        return bytes(out)


def _lz4_block(block: bytes, limit: int, label: str) -> bytes:
    """Decode an LZ4 block (no frame header) until it ends or `limit` bytes are out: a
    cluster's stream may run past the end of the extent its head starts, as the
    kernel's partial decoding allows."""
    out = bytearray()
    index = 0
    end = len(block)
    try:
        while index < end:
            token = block[index]
            index += 1
            literals = token >> 4
            if literals == 15:
                while True:
                    extra = block[index]
                    index += 1
                    literals += extra
                    if extra != 255:
                        break
            if index + literals > end:
                raise ErofsError(f"{label}: truncated LZ4 literals")
            out += block[index : index + literals]
            index += literals
            if index == end or len(out) >= limit:
                break
            offset = block[index] | (block[index + 1] << 8)
            index += 2
            if offset == 0 or offset > len(out):
                raise ErofsError(f"{label}: LZ4 match offset outside the decoded data")
            matched = token & 15
            if matched == 15:
                while True:
                    extra = block[index]
                    index += 1
                    matched += extra
                    if extra != 255:
                        break
            matched += 4
            source = out[len(out) - offset :]
            if offset >= matched:
                out += source[:matched]
            else:
                repeats, rest = divmod(matched, offset)
                out += source * repeats + source[:rest]
    except IndexError:
        raise ErofsError(f"{label}: truncated LZ4 block") from None
    return bytes(out)


def _align(value: int, alignment: int) -> int:
    return (value + alignment - 1) // alignment * alignment
