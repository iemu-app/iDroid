#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""A release's readahead list made from a start's recording: what it keeps and
what it refuses, and the tracked one against the accepted release's artifact."""

import importlib.util
import json
import pathlib
import re
import tempfile
import unittest

REPOSITORY = pathlib.Path(__file__).resolve().parents[3]
TOOL = REPOSITORY / "android/lineage-24/tools/readahead-list.py"
_spec = importlib.util.spec_from_file_location("readahead_list", TOOL)
readahead_list = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(readahead_list)

DISK = "d" * 64
HEAD = f"uml-readahead 1\nsystem {DISK}\ncode 9-abc\n"
PAGES = "s 0 0 2\ns 3 9 1\nc 0 4 8\n"


class ReadaheadListTests(unittest.TestCase):
    def test_the_disk_and_the_code_stay_and_the_data_folders_files_go(self):
        recording = HEAD + PAGES + "f 2 0 1 app/some.app/base.apk\nend\n"
        self.assertEqual(readahead_list.release_list(recording, DISK), HEAD + PAGES + "end\n")

    def test_what_is_no_recording_of_the_release_is_refused(self):
        whole = HEAD + PAGES + "end\n"
        for text, disk in (
            (whole, "e" * 64),
            (whole.removesuffix("end\n"), DISK),
            ("", DISK),
            (whole.replace("uml-readahead 1", "uml-readahead 2"), DISK),
            (whole.replace("code 9-abc", "code "), DISK),
            (HEAD + "s 0 0 2\nend\n", DISK),
            (HEAD + "c 0 0 2\nend\n", DISK),
        ):
            with self.assertRaises(readahead_list.ListError):
                readahead_list.release_list(text, disk)

    def test_the_tool_reads_the_releases_disk_and_writes_the_list(self):
        with tempfile.TemporaryDirectory() as scratch:
            root = pathlib.Path(scratch)
            (root / "release/guest").mkdir(parents=True)
            (root / "release/guest/partition-layout.json").write_text(
                json.dumps({"system_disk": {"sha256": DISK}})
            )
            (root / "recording").write_text(HEAD + PAGES + "end\n")
            arguments = [
                "--recording", str(root / "recording"),
                "--release", str(root / "release"),
                "--output", str(root / "list"),
            ]  # fmt: skip
            self.assertEqual(readahead_list.main(arguments), 0)
            self.assertEqual((root / "list").read_text(), HEAD + PAGES + "end\n")

    def test_the_tracked_list_names_no_file_and_nothing_twice(self):
        lines = readahead_list.ACCEPTED_LIST.read_text().split("\n")
        self.assertEqual((lines[0], lines[-2:]), ("uml-readahead 1", ["end", ""]))
        self.assertRegex(lines[1], r"^system [0-9a-f]{64}$")
        self.assertRegex(lines[2], r"^code [0-9]+-[0-9a-f]{64}$")
        seen = {"s": -1, "c": -1}
        for line in lines[3:-2]:
            match = re.fullmatch(r"([sc]) [0-6] ([0-9]+) ([1-9][0-9]*)", line)
            self.assertIsNotNone(match, line)
            kind, first, count = match[1], int(match[2]), int(match[3])
            self.assertGreater(first, seen[kind], line)
            seen[kind] = first + count - 1


if __name__ == "__main__":
    unittest.main()
