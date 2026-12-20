#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Only a development build of the application places the development seeds.

The release's seeds with the condition `development` (docs/android-seeds.md)
are a tool for testing the emulator. Andarium.xcconfig sets
`ANDROID_DEVELOPMENT_SEEDS = YES`, whose `ANDROID_DEVELOPMENT_SEEDS`
compilation condition has every start ask the runtime for them
(`android_development_seeds`), and Release.xcconfig sets it to NO for Release
and AltStore, the public builds. A test build of Release for a device states
`ANDROID_DEVELOPMENT_SEEDS=YES` on the xcodebuild command line and gets the
condition back. The cases ask `xcodebuild -showBuildSettings` of the tracked
project, and read the start's request in `Live/LiveRuntime.swift`.
"""

from __future__ import annotations

__import__("sys").dont_write_bytecode = True

import argparse
import re
import shutil
import subprocess
import sys
import unittest
from pathlib import Path

ROOT = Path(".")
PROJECT = "Andarium/Andarium.xcodeproj"
SETTING = "ANDROID_DEVELOPMENT_SEEDS"
CONDITION = "ANDROID_DEVELOPMENT_SEEDS"
RUNTIME = "Andarium/Andarium/Live/LiveRuntime.swift"


def settings(configuration: str, *overrides: str) -> dict[str, str]:
    done = subprocess.run(
        [
            "xcodebuild",
            "-project",
            str(ROOT / PROJECT),
            "-target",
            "Andarium",
            "-configuration",
            configuration,
            "-showBuildSettings",
            *overrides,
        ],
        check=True,
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        timeout=180,
    )
    found: dict[str, str] = {}
    for line in done.stdout.splitlines():
        name, separator, value = line.strip().partition(" = ")
        if separator or name.endswith(" ="):
            found[name.removesuffix(" =")] = value
    return found


@unittest.skipUnless(shutil.which("xcodebuild"), "needs Xcode")
class DevelopmentSeedsSetting(unittest.TestCase):
    def test_debug_places_the_development_seeds(self) -> None:
        found = settings("Debug")
        self.assertEqual(found[SETTING], "YES")
        self.assertIn(CONDITION, found["SWIFT_ACTIVE_COMPILATION_CONDITIONS"].split())

    def test_the_public_builds_leave_them_out(self) -> None:
        for configuration in ("Release", "AltStore"):
            with self.subTest(configuration=configuration):
                found = settings(configuration)
                self.assertEqual(found[SETTING], "NO")
                self.assertNotIn(CONDITION, found["SWIFT_ACTIVE_COMPILATION_CONDITIONS"].split())

    def test_a_device_test_build_states_them(self) -> None:
        found = settings("Release", f"{SETTING}=YES")
        self.assertIn(CONDITION, found["SWIFT_ACTIVE_COMPILATION_CONDITIONS"].split())


class DevelopmentSeedsRequest(unittest.TestCase):
    def test_the_start_states_the_condition_either_way(self) -> None:
        text = (ROOT / RUNTIME).read_text(encoding="utf-8")
        block = re.search(
            r"#if ANDROID_DEVELOPMENT_SEEDS\s*\n\s*request\.android_development_seeds = 1\s*\n"
            r"\s*#else\s*\n\s*request\.android_development_seeds = 0\s*\n\s*#endif",
            text,
        )
        self.assertIsNotNone(block, f"{RUNTIME} does not state android_development_seeds from {CONDITION}")
        self.assertEqual(text.count("android_development_seeds ="), 2)


def main() -> int:
    global ROOT
    parser = argparse.ArgumentParser()
    parser.add_argument("--root", type=Path, default=Path(__file__).resolve().parents[3])
    args, rest = parser.parse_known_args()
    ROOT = args.root
    return 0 if unittest.main(argv=[sys.argv[0], *rest], exit=False).result.wasSuccessful() else 1


if __name__ == "__main__":
    sys.exit(main())
