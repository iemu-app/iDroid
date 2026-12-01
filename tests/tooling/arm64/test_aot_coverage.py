#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""The method lists of the partially rewritten OAT files (tools/aot/coverage.py):
a method any covered range overlaps is listed by its name's digest, the lists
read back exactly, a malformed list is refused, and a list carried across a
rename (tools/aot/carry_coverage.py) names the renamed methods. The OAT-like
fixture (tools/aot/fixture.py) stands in for a release's file."""

__import__("sys").dont_write_bytecode = True

import contextlib
import io
import json
import pathlib
import sys
import tempfile
import unittest
from unittest import mock

HERE = pathlib.Path(__file__).resolve()
sys.path.insert(0, str(HERE.parents[3] / "tools" / "aot"))

import carry_coverage  # noqa: E402
import coverage  # noqa: E402
import elf64  # noqa: E402
import fixture  # noqa: E402


class Lists(unittest.TestCase):
    def setUp(self) -> None:
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.top = pathlib.Path(self.temporary.name)
        self.elf = elf64.Elf(fixture.build_oat())
        self.methods = fixture.oat_functions()

    def test_the_digest_is_the_name_s_sha256_prefix(self) -> None:
        self.assertEqual(coverage.name_digest("method0"),
                         "7d4512cfd37599d6")
        self.assertEqual(len(coverage.name_digest("x")), 16)

    def test_a_method_any_range_overlaps_is_listed(self) -> None:
        names = self.elf.debug_function_names()
        start, size = self.methods[2]
        # A range inside the method, one that ends where the next starts, and
        # one that ends where a method starts, which does not overlap it.
        ranges = [[start + 4, start + 8],
                  [self.methods[0][0], self.methods[1][0]],
                  [self.methods[7][0] - 8, self.methods[7][0]]]
        self.assertEqual(
            coverage.covered_names(self.elf.functions(), names, ranges),
            {"method0", "method2"})

    def test_the_tool_writes_the_list_the_rewriter_reads(self) -> None:
        tree = self.top / "tree"
        oat = tree / "system/framework/arm64/boot-fixture.oat"
        oat.parent.mkdir(parents=True)
        oat.write_bytes(fixture.build_oat())
        start, size = self.methods[3]
        ranges = self.top / "ranges.json"
        ranges.write_text(json.dumps({str(oat): [[start, start + size]]}))
        out = self.top / "coverage"
        with mock.patch.object(coverage, "COVERAGE_DIR", out), \
                contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(coverage.main([
                str(ranges), str(tree),
                "/system/framework/arm64/boot-fixture.oat"]), 0)
            listed = coverage.coverage_file(
                "/system/framework/arm64/boot-fixture.oat")
        self.assertEqual(listed, out / "boot-fixture.oat.txt")
        self.assertEqual(coverage.read_coverage(listed),
                         {coverage.name_digest("method3")})
        self.assertTrue(listed.read_text().startswith("# "))

    def test_a_file_the_recording_does_not_cover_is_refused(self) -> None:
        tree = self.top / "tree"
        (tree / "system").mkdir(parents=True)
        ranges = self.top / "ranges.json"
        ranges.write_text("{}")
        with mock.patch.object(coverage, "COVERAGE_DIR", self.top / "c"), \
                contextlib.redirect_stderr(io.StringIO()) as errors:
            self.assertEqual(coverage.main([str(ranges), str(tree),
                                            "/system/x.oat"]), 1)
        self.assertIn("covers none of it", errors.getvalue())

    def test_a_carried_list_names_the_renamed_methods(self) -> None:
        tree = self.top / "tree"
        oat = tree / "system/app/Fixture/oat/arm64/Fixture.odex"
        oat.parent.mkdir(parents=True)
        oat.write_bytes(fixture.build_oat())
        out = self.top / "coverage"
        out.mkdir()
        guest = "/system/app/Fixture/oat/arm64/Fixture.odex"
        with mock.patch.object(coverage, "COVERAGE_DIR", out):
            listed = coverage.coverage_file(guest)
            listed.write_text(coverage.HEADER + "".join(
                coverage.name_digest(name) + "\n" for name in ("method1", "method3")))
            with contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(carry_coverage.main(
                    [str(tree), guest, "--rename", "method=entry"]), 0)
            self.assertEqual(coverage.read_coverage(listed),
                             {coverage.name_digest("entry1"), coverage.name_digest("entry3")})
            # A digest the file has no name for: the list was made from another file.
            listed.write_text(coverage.name_digest("elsewhere") + "\n")
            with contextlib.redirect_stderr(io.StringIO()) as errors:
                self.assertEqual(carry_coverage.main(
                    [str(tree), guest, "--rename", "method=entry"]), 1)
            self.assertIn("name no method of the file", errors.getvalue())

    def test_a_line_that_is_not_a_digest_is_refused(self) -> None:
        listed = self.top / "bad.txt"
        listed.write_text("# header\n0123456789abcdef\nmethod0\n")
        with self.assertRaises(ValueError):
            coverage.read_coverage(listed)


if __name__ == "__main__":
    unittest.main()
