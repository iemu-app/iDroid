#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""android/lineage-24/tools/erofs.py and extract-release-files.py.

The reader gives back every kind of file the product's images hold: flat and
inline files, symbolic links, and files compressed with zstd in one-block and
big physical clusters next to uncompressed clusters stored shifted and
interlaced. The extractor reads a guest path from the partition the guest
mounts it from, an APEX's files from its payload found by the name in its
manifest, and records the release and each file's digest.
"""

from __future__ import annotations

__import__("sys").dont_write_bytecode = True

import argparse
import hashlib
import io
import json
import random
import subprocess
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(Path(__file__).resolve().parent))
import erofs_fixture  # noqa: E402
from erofs_fixture import INLINE, SYMLINK, Compressed, erofs_image  # noqa: E402


def text(seed: int, length: int) -> bytes:
    """Compressible bytes: words from a small vocabulary."""
    rng = random.Random(seed)
    words = [b"alpha", b"beta", b"gamma", b"delta", b"epsilon", b"\x00\x01\x02", b"zeta\n"]
    out = bytearray()
    while len(out) < length:
        out += rng.choice(words)
    return bytes(out[:length])


def noise(seed: int, length: int) -> bytes:
    return random.Random(seed).randbytes(length)


# A file of four logical clusters: a big zstd cluster (incompressible enough
# to take two blocks) over the first two and into the third, a shifted
# uncompressed one, and a one-block zstd tail.
MIXED = noise(1, 6000) + text(7, 3 * 4096 + 700 - 6000)
MIXED_EXTENTS = ((0, "big"), (2 * 4096 + 900, "plain"), (3 * 4096, "zstd"))
# Three logical clusters: a zstd head that runs into the second, then an
# interlaced uncompressed cluster that wraps from its block's end to its start.
INTERLACED = text(2, 4096 + 1000) + noise(3, 4096)
INTERLACED_EXTENTS = ((0, "zstd"), (4096 + 1000, "interlaced"))


def sample_tree() -> dict[str, object]:
    return {
        "/bin/flat": noise(4, 5000),
        "/bin/empty": b"",
        "/etc/inline": (INLINE, b"a short inline file\n"),
        "/etc/link": (SYMLINK, "../bin/flat"),
        "/lib/absolute": (SYMLINK, "/bin/flat"),
        "/lib64/mixed.so": Compressed(MIXED, MIXED_EXTENTS),
        "/lib64/interlaced.so": Compressed(INTERLACED, INTERLACED_EXTENTS),
    }


# The reader and these fixtures take zstd from Python 3.14's standard library.
needs_zstd = unittest.skipUnless(sys.version_info >= (3, 14), "compression.zstd needs Python 3.14")


@needs_zstd
class ReaderTests(unittest.TestCase):
    def test_every_kind_of_file(self) -> None:
        image = erofs.Erofs(erofs_image(sample_tree()))
        self.assertEqual(image.read_path("/bin/flat"), noise(4, 5000))
        self.assertEqual(image.read_path("/bin/empty"), b"")
        self.assertEqual(image.read_path("/etc/inline"), b"a short inline file\n")
        self.assertEqual(image.read_path("/lib64/mixed.so"), MIXED)
        self.assertEqual(image.read_path("/lib64/interlaced.so"), INTERLACED)

    def test_paths_follow_links(self) -> None:
        image = erofs.Erofs(erofs_image(sample_tree()))
        self.assertEqual(image.read_path("/etc/link"), noise(4, 5000))
        self.assertEqual(image.read_path("/lib/absolute"), noise(4, 5000))
        self.assertEqual(image.read_path("/lib64/../bin/./flat"), noise(4, 5000))
        self.assertIsNone(image.lookup("/lib64/missing.so"))
        self.assertIsNone(image.lookup("/bin/flat/below"))
        self.assertEqual(sorted(image.directory(image.lookup("/lib64"))),
                         [".", "..", "interlaced.so", "mixed.so"])

    def test_unsupported_and_malformed_images_are_refused(self) -> None:
        with self.assertRaises(erofs.ErofsError):
            erofs.Erofs(bytes(8192))
        tail_packed = erofs_image({"/f": Compressed(MIXED, MIXED_EXTENTS, advise=0x8)})
        with self.assertRaisesRegex(erofs.ErofsError, "tail packing"):
            erofs.Erofs(tail_packed).read_path("/f")
        image = erofs.Erofs(erofs_image(sample_tree()))
        with self.assertRaisesRegex(erofs.ErofsError, "not a regular file"):
            image.read_path("/lib64")
        # The last data block is mixed.so's tail cluster.
        truncated = erofs_image(sample_tree())
        with self.assertRaises(erofs.ErofsError):
            erofs.Erofs(truncated[: len(truncated) - 4096]).read_path("/lib64/mixed.so")


def apex(name: str, files: dict[str, object]) -> bytes:
    """An APEX: its manifest (field 1, the name) and its EROFS payload, stored."""
    manifest = b"\x0a" + bytes([len(name)]) + name.encode() + b"\x10\x01"
    buffer = io.BytesIO()
    with zipfile.ZipFile(buffer, "w", zipfile.ZIP_STORED) as archive:
        archive.writestr("apex_manifest.pb", manifest)
        archive.writestr("apex_payload.img", erofs_image(files))
    return buffer.getvalue()


def write_release(directory: Path) -> None:
    payload_library = text(5, 9000)
    system = erofs_image({
        "/system/lib64/libx.so": Compressed(MIXED, MIXED_EXTENTS),
        # The file name differs from the APEX's name, as it may.
        "/system/apex/com.example.v2.apex": apex("com.example", {
            "/lib64/libz.so": Compressed(payload_library, ((0, "big"),)),
        }),
    })
    product = erofs_image({"/lib/liby.so": noise(6, 3000)})
    disk = bytearray(4096)
    partitions = []
    for name, image in (("system", system), ("product", product)):
        partitions.append({"name": name, "start_bytes": len(disk), "size_bytes": len(image)})
        disk += image
    (directory / "guest").mkdir(parents=True)
    (directory / "guest/system.img").write_bytes(bytes(disk))
    (directory / "guest/partition-layout.json").write_text(
        json.dumps({"system_disk": {"partitions": partitions}}))
    (directory / "release-manifest.json").write_text(json.dumps({"release_id": "test-r1"}))


@needs_zstd
class ExtractorTests(unittest.TestCase):
    def run_tool(self, *arguments: str) -> subprocess.CompletedProcess:
        return subprocess.run(
            [sys.executable, "-I", "-B", str(ROOT / "android/lineage-24/tools/extract-release-files.py"),
             *arguments],
            stdin=subprocess.DEVNULL, capture_output=True, text=True, check=False)

    def test_files_from_partitions_and_apexes(self) -> None:
        scratch = Path(self.enterContext(tempfile.TemporaryDirectory()))
        write_release(scratch / "release")
        ranges = scratch / "ranges.json"
        ranges.write_text(json.dumps({"/apex/com.example/lib64/libz.so": [[0, 16]]}))
        result = self.run_tool(str(scratch / "release"), str(scratch / "out"), "--ranges", str(ranges),
                               "/system/lib64/libx.so", "/product/lib/liby.so")
        self.assertEqual(result.returncode, 0, result.stderr)
        out = scratch / "out"
        expected = {
            "/system/lib64/libx.so": MIXED,
            "/product/lib/liby.so": noise(6, 3000),
            "/apex/com.example/lib64/libz.so": text(5, 9000),
        }
        for path, data in expected.items():
            self.assertEqual((out / path.lstrip("/")).read_bytes(), data, path)
        record = json.loads((out / "release-files.json").read_text())
        self.assertEqual(record["release_id"], "test-r1")
        self.assertEqual(record["files"], {
            path: hashlib.sha256(data).hexdigest() for path, data in expected.items()})

    def test_seed_files_are_read_at_their_data_paths(self) -> None:
        import seeds_fixture  # noqa: PLC0415

        scratch = Path(self.enterContext(tempfile.TemporaryDirectory()))
        release = scratch / "release"
        write_release(release)
        seeds_fixture.seeds_directory(release / "seeds")
        (release / "release-manifest.json").write_text(json.dumps({"release_id": "test-r1", "seeds": {
            "manifest_sha256": hashlib.sha256((release / "seeds/seeds.json").read_bytes()).hexdigest()}}))
        library = "/data/app/~~idroid-org.example.browser/org.example.browser-idroid/lib/arm64/libweb.so"
        result = self.run_tool(str(release), str(scratch / "out"), library, "/data/adb/ksud", "--all-code")
        self.assertEqual(result.returncode, 0, result.stderr)
        files = json.loads((scratch / "out/release-files.json").read_text())["files"]
        self.assertEqual((scratch / "out" / library.lstrip("/")).read_bytes(),
                         (release / "seeds/files" / library[len("/data/"):]).read_bytes())
        # Every ELF file of the seeds is code the guest can map.
        self.assertIn("/data/adb/ksud", files)
        self.assertIn("/data/app/~~idroid-com.resukisu.resukisu/com.resukisu.resukisu-idroid/oat/arm64/base.odex",
                      files)
        self.assertNotIn("/data/app/~~idroid-com.resukisu.resukisu/com.resukisu.resukisu-idroid/base.apk", files)

    def test_missing_files_and_bad_paths_fail(self) -> None:
        scratch = Path(self.enterContext(tempfile.TemporaryDirectory()))
        write_release(scratch / "release")
        for path in ("/system/lib64/missing.so", "/apex/com.missing/lib64/a.so",
                     "/data/app/a.so", "/system/../etc/passwd", "relative/path"):
            result = self.run_tool(str(scratch / "release"), str(scratch / "out"), path)
            self.assertEqual(result.returncode, 1, path)
            self.assertIn("extract-release-files.py:", result.stderr)


def main() -> None:
    global erofs
    parser = argparse.ArgumentParser()
    parser.add_argument("--source-root", type=Path, default=ROOT)
    arguments, rest = parser.parse_known_args()
    globals()["ROOT"] = arguments.source_root.resolve()
    sys.path.insert(0, str(ROOT / "android/lineage-24/tools"))
    import erofs as module  # noqa: PLC0415

    erofs = module
    unittest.main(argv=[sys.argv[0], *rest], verbosity=2)


if __name__ == "__main__":
    main()
