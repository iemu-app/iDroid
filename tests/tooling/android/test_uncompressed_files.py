#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""The files of the system disk a build stores uncompressed: which ones a
recorded start makes tools/uncompressed-files.py choose, in the partitions and
inside an APEX, and that the rules it writes match them and nothing else."""

import importlib.util
import io
import json
import pathlib
import re
import sys
import tempfile
import unittest
import zipfile

REPOSITORY = pathlib.Path(__file__).resolve().parents[3]
TOOL = REPOSITORY / "android/lineage-24/tools/uncompressed-files.py"
_spec = importlib.util.spec_from_file_location("uncompressed_files", TOOL)
tool = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(tool)
sys.path.insert(0, str(REPOSITORY / "tests/tooling/android"))
import erofs_fixture  # noqa: E402

PAGE = tool.PAGE
DISK = "d" * 64


def recording(pages: set[int], disk: str = DISK) -> str:
    lines = "".join(f"s 0 {page} 1\n" for page in sorted(pages))
    return f"uml-readahead 1\nsystem {disk}\ncode 9-abc\n{lines}end\n"


def matches(rules: str, path: str) -> bool:
    return any(re.search(line.removeprefix("0 "), path) for line in rules.splitlines())


class UncompressedFilesTests(unittest.TestCase):
    def setUp(self) -> None:
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.release = pathlib.Path(folder.name)

    def image(self) -> tuple[bytes, int, int]:
        """A disk with one partition at 1 MiB, and where its payload starts."""
        payload = erofs_fixture.erofs_image(
            {"/lib64/libused.so": b"u" * 8 * PAGE, "/lib64/libidle.so": b"i" * 8 * PAGE}
        )
        apex = io.BytesIO()
        with zipfile.ZipFile(apex, "w") as archive:
            archive.writestr("apex_manifest.pb", b"m")
            # Payloads start on a page, which the padding entry sees to.
            padding = -(2 * 30 + 16 + 1 + 3 + 16) % 4096
            archive.writestr("pad", bytes(padding))
            archive.writestr("apex_payload.img", payload)
        partition = erofs_fixture.erofs_image(
            {
                "/system/lib64/libhot.so": b"h" * 8 * PAGE,
                "/system/lib64/libcold.so": b"c" * 8 * PAGE,
                "/system/etc/small": b"s" * 100,
                "/system/apex/com.example.apex": apex.getvalue(),
            }
        )
        start = 1 << 20
        disk = bytes(start) + partition
        (self.release / "guest").mkdir()
        (self.release / "guest/system.img").write_bytes(disk)
        (self.release / "guest/partition-layout.json").write_text(
            json.dumps(
                {
                    "system_disk": {
                        "sha256": DISK,
                        "partitions": [
                            {"name": "misc", "start_bytes": 0},
                            {"name": "system", "start_bytes": start},
                        ],
                    }
                }
            )
        )
        return disk, start, disk.index(payload)

    def pages_of(self, disk: bytes, byte: bytes) -> set[int]:
        first = disk.index(byte * PAGE)
        return set(range(first // PAGE, (first + 8 * PAGE - 1) // PAGE + 1))

    def test_a_start_chooses_what_it_uses(self) -> None:
        disk, _, _ = self.image()
        used = self.pages_of(disk, b"h") | self.pages_of(disk, b"u")
        partitions, payloads = tool.choose(self.release, recording(used))
        self.assertEqual(partitions, {"system:system/lib64/libhot.so": 8 * PAGE})
        self.assertEqual(payloads, {"/system/apex/com.example.apex:lib64/libused.so": 8 * PAGE})

    def test_less_than_half_of_a_file_is_not_enough(self) -> None:
        disk, _, _ = self.image()
        some = set(sorted(self.pages_of(disk, b"h"))[:3])
        partitions, _ = tool.choose(self.release, recording(some))
        self.assertEqual(partitions, {})

    def test_another_disks_recording_is_refused(self) -> None:
        self.image()
        for text in (recording({1}, "e" * 64), recording({1})[:-4], recording(set()), ""):
            with self.assertRaises(tool.ChoiceError):
                tool.choose(self.release, text)

    def test_the_rules_name_the_files_and_no_other(self) -> None:
        files = [
            "system:system/lib64/libc++.so",
            "system:system/lib64/libcutils.so",
            "system:system/bin/init",
            "vendor:lib64/hw/gralloc.a_b.so",
            "x.apex:priv-app/Some@CP2A.260605.016/Some.apk",
            "system:system/framework/oat/arm64/apex@com.a@priv-app@S@CP2A.260605.016@S.apk@classes.odex",
        ]
        rules = tool.rules(files)
        for file in files:
            self.assertTrue(matches(rules, file.partition(":")[2]), file)
        for path in (
            "priv-app/Some@BP5A.270101.001/Some.apk",
            "system/framework/oat/arm64/apex@com.a@priv-app@S@BP5A.270101.001@S.apk@classes.odex",
        ):
            self.assertTrue(matches(rules, path), path)
        for path in (
            "system/lib64/libcXX.so",
            "system/lib64/libcutils.so.1",
            "system/lib/libcutils.so",
            "xsystem/bin/init",
            "system/bin/init2",
            "lib64/hw/gralloc_a_b.so",
            "priv-app/Some@CP2A.260605.016/lib/Some.apk",
            "system/framework/oat/arm64/apex@com.a@priv-app@S@CP2A.260605.016@S.apk@classes.vdex",
        ):
            self.assertFalse(matches(rules, path), path)

    def test_a_rule_fits_a_line_of_mkfs(self) -> None:
        files = [f"system:system/lib64/lib{'n' * 60}{index}.so" for index in range(400)]
        rules = tool.rules(files)
        self.assertTrue(all(len(line) <= tool.LINE + 80 for line in rules.splitlines()))
        self.assertTrue(all(matches(rules, file.partition(":")[2]) for file in files))

    def test_the_tracked_files_have_a_generated_part(self) -> None:
        for path in (tool.PARTITION_HINTS, tool.PAYLOAD_HINTS):
            head, marker, generated = path.read_text().partition(tool.MARKER)
            self.assertTrue(marker, path)
            lines = generated.splitlines()
            self.assertTrue(lines, path)
            for line in lines:
                self.assertRegex(line, r"^0 \^.*\$$")
                self.assertLess(len(line), 4000)


if __name__ == "__main__":
    unittest.main()
