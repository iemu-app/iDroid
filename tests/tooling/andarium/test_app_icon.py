#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Andarium's app icon is the generator's output, and the project uses it.

The Icon Composer document must equal what `Andarium/scripts/app-icon.py`
writes, `--verify` must refuse an edited or extra file, every target that sets
an app icon must name that document, and it must be the only icon document of
the application.
"""

from __future__ import annotations

__import__("sys").dont_write_bytecode = True

import pathlib
import re
import shutil
import subprocess
import sys
import tempfile
import unittest

REPOSITORY = pathlib.Path(__file__).resolve().parents[3]
SCRIPT = REPOSITORY / "Andarium" / "scripts" / "app-icon.py"
DOCUMENT = REPOSITORY / "Andarium" / "Andarium" / "Shared" / "iDroidEmu.icon"
PROJECT = REPOSITORY / "Andarium" / "Andarium.xcodeproj" / "project.xcproj"


def verify(document: pathlib.Path) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        [sys.executable, "-B", str(SCRIPT), "--verify", "--document", str(document)],
        capture_output=True, text=True, check=False)


class AppIconTests(unittest.TestCase):
    def test_document_is_the_generator_output(self) -> None:
        result = verify(DOCUMENT)
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_verify_refuses_an_edit_and_a_stray_file(self) -> None:
        with tempfile.TemporaryDirectory() as scratch:
            copy = pathlib.Path(scratch) / DOCUMENT.name
            shutil.copytree(DOCUMENT, copy)
            mark = copy / "Assets" / "mark.svg"
            original = mark.read_text()
            mark.write_text(original.replace('stroke-width="64"', 'stroke-width="60"'))
            result = verify(copy)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("differs: Assets/mark.svg", result.stderr)

            mark.write_text(original)
            (copy / "Assets" / "extra.svg").write_text("<svg/>")
            result = verify(copy)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("not generated: Assets/extra.svg", result.stderr)

    def test_project_uses_the_document(self) -> None:
        names = re.findall(r'"ASSETCATALOG_COMPILER_APPICON_NAME":\s*"([^"]+)"',
                           PROJECT.read_text(encoding="utf-8"))
        self.assertTrue(names)
        self.assertEqual(set(names), {DOCUMENT.stem})
        documents = sorted(p.name for p in (REPOSITORY / "Andarium").rglob("*.icon"))
        self.assertEqual(documents, [DOCUMENT.name])


if __name__ == "__main__":
    unittest.main()
