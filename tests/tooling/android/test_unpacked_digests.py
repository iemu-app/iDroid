#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""The digests of the pieces of a system disk's compressed files
(tools/unpacked_digests.py): which files are in the table, where it says their
inodes lie, and that each digest is the piece's."""

import hashlib
import json
import pathlib
import struct
import sys
import tempfile
import unittest
from unittest import mock

REPOSITORY = pathlib.Path(__file__).resolve().parents[3]
sys.path.insert(0, str(REPOSITORY / "android/lineage-24/tools"))
sys.path.insert(0, str(REPOSITORY / "tests/tooling/android"))
import erofs  # noqa: E402
import erofs_fixture  # noqa: E402
import unpacked_digests  # noqa: E402

try:
    from compression import zstd  # noqa: F401
except ImportError:
    zstd = None

BLOCK = 4096


def compressed(data: bytes) -> erofs_fixture.Compressed:
    return erofs_fixture.Compressed(
        data, tuple((start, "zstd") for start in range(0, len(data), 2 * BLOCK))
    )


@unittest.skipIf(zstd is None, "needs Python 3.14's compression.zstd")
class UnpackedDigestsTests(unittest.TestCase):
    def setUp(self) -> None:
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.disk = pathlib.Path(folder.name) / "system.img"
        self.large = b"".join(struct.pack("<I", value // 64) for value in range(40000))
        self.start = 1 << 20
        self.image = erofs_fixture.erofs_image(
            {
                "/lib64/large.so": compressed(self.large),
                "/lib64/plain.so": b"p" * 50000,
                "/etc/small": compressed(b"s" * 9000),
            }
        )
        self.disk.write_bytes(bytes(self.start) + self.image)
        self.layout = {
            "sha256": "ab" * 32,
            "partitions": [
                {"name": "misc", "start_bytes": 0},
                {"name": "vendor", "start_bytes": self.start},
            ],
        }

    def test_the_table_holds_the_pieces_of_the_compressed_files(self) -> None:
        table = unpacked_digests.digest_table(self.disk, self.layout, None, 2)
        magic, piece, files, pieces, _, disk = struct.unpack_from("<8sIIII32s", table)
        self.assertEqual(
            (magic, piece, files, pieces, disk),
            (b"umlunpd1", 65536, 1, 3, bytes.fromhex("ab" * 32)),
        )
        position, size, first, _ = struct.unpack_from("<QQII", table, 64)
        inode = erofs.Erofs(self.image).lookup("/lib64/large.so")
        self.assertEqual(
            (position, size, first), (self.start + inode.location, len(self.large), 0)
        )
        digests = table[64 + 24 :]
        self.assertEqual(
            digests,
            b"".join(
                hashlib.sha256(self.large[at : at + 65536]).digest()[:16]
                for at in range(0, len(self.large), 65536)
            ),
        )

    def test_a_disk_without_images_has_no_table(self) -> None:
        self.layout["partitions"][1]["start_bytes"] = 0
        self.assertIsNone(unpacked_digests.digest_table(self.disk, self.layout, None, 1))
        self.layout["partitions"].pop()
        self.assertIsNone(unpacked_digests.digest_table(self.disk, self.layout, None, 1))

    def test_the_command_writes_the_table(self) -> None:
        layout = self.disk.with_name("partition-layout.json")
        layout.write_text(json.dumps({"system_disk": self.layout}))
        output = self.disk.with_name("digests.bin")
        arguments = ["--disk", str(self.disk), "--layout", str(layout), "--output", str(output)]
        self.assertEqual(unpacked_digests.main(arguments), 0)
        table = unpacked_digests.digest_table(self.disk, self.layout, None, 1)
        self.assertEqual(output.read_bytes(), table)
        # What an older Python does: it has another one make the same.
        self.assertEqual(unpacked_digests.make_digests(self.disk, layout), table)
        with (
            mock.patch.object(unpacked_digests.sys, "version_info", (3, 12)),
            mock.patch.object(unpacked_digests.shutil, "which", return_value=sys.executable),
        ):
            self.assertEqual(unpacked_digests.make_digests(self.disk, layout), table)
        with (
            mock.patch.object(unpacked_digests.sys, "version_info", (3, 12)),
            mock.patch.object(unpacked_digests, "has_zstd", return_value=False),
            self.assertRaises(unpacked_digests.DigestError),
        ):
            unpacked_digests.make_digests(self.disk, layout)


if __name__ == "__main__":
    unittest.main()
