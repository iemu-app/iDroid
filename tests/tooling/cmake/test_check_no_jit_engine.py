#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""scripts/check-no-jit-engine.py refuses a product with the JIT engine.

Each case compiles a small arm64 library and changes one thing the check looks
for. The build phase of Andarium runs the check on an archive of the AltStore
configuration.
"""

from __future__ import annotations

__import__("sys").dont_write_bytecode = True

import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

REPOSITORY = Path(__file__).resolve().parents[3]
SCRIPT = REPOSITORY / "scripts/check-no-jit-engine.py"
PROJECT = REPOSITORY / "Andarium/Andarium.xcodeproj/project.xcproj"


@unittest.skipUnless(sys.platform == "darwin", "Mach-O binaries need the macOS toolchain")
class JitEngineTests(unittest.TestCase):
    def check(self, source: str, *link: str, name: str = "Runtime"):
        with tempfile.TemporaryDirectory() as folder:
            app = Path(folder) / "Application.app"
            app.mkdir()
            command = ["xcrun", "clang++", "-arch", "arm64", "-dynamiclib", "-x", "c++", "-"]
            subprocess.run(
                [*command, *link, "-o", str(app / name)], input=source, text=True, check=True
            )
            (app / "notes.txt").write_text("stikdebug://", encoding="utf-8")
            return subprocess.run(
                [sys.executable, "-B", str(SCRIPT), str(app)],
                capture_output=True,
                text=True,
                check=False,
            )

    def refused(self, result, words: str) -> None:
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn(words, result.stderr)

    def test_a_product_without_the_engine_passes(self):
        result = self.check(
            'extern "C" const char *bpf_jit_enable() { return "BPF JIT: not built"; }\n'
            "namespace uml::cpu { int jitter() { return 1; } }\n"
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("1 binaries carry no JIT engine", result.stdout)

    def test_the_engine_and_the_owner_of_executable_memory_are_refused(self):
        for source in (
            "namespace uml::cpu::arm64 { struct JitExecutor { int run(); }; int JitExecutor::run() { return 1; } }",
            "namespace uml::cpu::arm64::jit { int compile() { return 1; } }",
            "namespace uml::cpu::jit_memory { int allocate() { return 1; } }",
        ):
            with self.subTest(source=source):
                self.refused(self.check(source), "symbol(s) of the JIT")

    def test_the_call_that_opens_a_jit_mapping_is_refused(self):
        self.refused(
            self.check(
                "#include <pthread.h>\nint open() { pthread_jit_write_protect_np(0); return 0; }"
            ),
            "_pthread_jit_write_protect_np",
        )

    def test_a_stripped_engine_is_known_by_its_messages(self):
        for text in ("JIT block-link table is too large", "Kernarium: JIT memory: refused"):
            with self.subTest(text=text):
                self.refused(self.check(f'const char *text = "{text}";'), "holds")

    def test_the_address_of_stikdebug_is_refused_in_a_binary_alone(self):
        self.refused(self.check('const char *text = "stikdebug://enable-jit?x";'), "stikdebug://")

    def test_a_product_without_a_binary_is_refused(self):
        with tempfile.TemporaryDirectory() as folder:
            result = subprocess.run(
                [sys.executable, "-B", str(SCRIPT), folder],
                capture_output=True,
                text=True,
                check=False,
            )
        self.refused(result, "holds no Mach-O binary")

    def test_an_altstore_archive_runs_the_check(self):
        project = PROJECT.read_text(encoding="utf-8")
        line = next(row for row in project.splitlines() if "check-no-jit-engine.py" in row)
        self.assertIn('\\"$CONFIGURATION\\" != AltStore', line)


if __name__ == "__main__":
    unittest.main()
