#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""branding.toml is the one place of the names people see (scripts/branding.py)."""

from __future__ import annotations

import importlib.util
import os
import pathlib
import plistlib
import subprocess
import sys
import tempfile
import tomllib
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[3]
sys.dont_write_bytecode = True
SPEC = importlib.util.spec_from_file_location("branding", ROOT / "scripts/branding.py")
branding = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(branding)
PERMISSION_TEXTS = ROOT / "Andarium/scripts/name-permission-texts.py"

# What may spell a name: the file of names, what is written from it, documents and artwork, and
# the upstream's own patches and records.
MAY_SPELL = (
    "branding.toml",
    "README.md",
    "docs/",
    "android/lineage-24/patches/",
    "android/lineage-24/metadata/",
    "Andarium/Andarium/Shared/iDroidEmu.icon/",
    "Andarium/Andarium/Shared/Acknowledgements.json",
)
OTHER = {
    "application.name": "Example Phone",
    "application.icon": "ExampleIcon",
    "application.page": "https://example.com/project",
    "android.brand": "Example",
    "android.manufacturer": "Example Maker",
    "android.model": "Example Phone 1",
    "android.device": "examplephone",
    "android.product": "lineage_examplephone",
    "cpu.manufacturer": "Example",
    "cpu.model": "Example CPU",
}


def document(names: dict[str, str]) -> str:
    sections: dict[str, list[str]] = {}
    for key, value in names.items():
        section, entry = key.split(".")
        sections.setdefault(section, []).append(f'{entry} = "{value}"')
    return "".join(f"[{section}]\n" + "\n".join(lines) + "\n" for section, lines in sections.items())


class BrandingTests(unittest.TestCase):
    def test_the_written_files_are_current(self) -> None:
        for relative, text in branding.files(branding.names()).items():
            with self.subTest(file=relative):
                self.assertEqual((ROOT / relative).read_text(encoding="utf-8"), text)

    def test_other_names_leave_none_of_these(self) -> None:
        names = branding.names()
        self.assertEqual(names.keys(), OTHER.keys())
        written = "".join(branding.files(OTHER).values())
        for key, value in names.items():
            if value not in "".join(OTHER.values()):
                self.assertNotIn(value, written.replace(branding.NOTE, ""), key)
        for key, value in OTHER.items():
            self.assertIn(value, written, key)

    def test_no_other_source_spells_the_name(self) -> None:
        names = branding.names()
        written = set(branding.files(names))
        for key in ("application.name", "android.device", "application.page"):
            found = subprocess.run(
                ["git", "-C", str(ROOT), "grep", "-lIF", "-e", names[key]],
                capture_output=True,
                text=True,
                check=False,
            )
            if found.returncode > 1:
                self.skipTest("this tree is not a git checkout")
            others = [
                path
                for path in found.stdout.splitlines()
                if path not in written and not path.startswith(MAY_SPELL) and not path.endswith(".md")
            ]
            self.assertEqual(others, [], f"{key} ({names[key]!r}) is spelled outside branding.toml")

    def test_the_configuration_takes_the_icon_of_the_written_file(self) -> None:
        for path in sorted((ROOT / "Andarium/Config").glob("*.xcconfig")):
            if path.name != "Branding.xcconfig":
                self.assertNotRegex(path.read_text(encoding="utf-8"), r"(?m)^\s*APP_(?:ICON|DISPLAY)_NAME\b", path.name)

    def test_a_name_a_build_cannot_carry_is_refused(self) -> None:
        for key, value in (
            ("application.name", ""),
            ("application.name", " Padded"),
            ("application.name", "$(NAME)"),
            ("application.name", 'A "name"'),
            ("application.page", "http://example.com"),
            ("android.brand", "Two words"),
            ("android.device", "a/b"),
            ("cpu.manufacturer", "Example, Inc."),
            ("cpu.model", "x" * 48),
        ):
            with self.subTest(key=key, value=value), tempfile.TemporaryDirectory() as directory:
                text = document(dict(OTHER, **{key: value.replace('"', '\\"')}))
                pathlib.Path(directory, "branding.toml").write_text(text, encoding="utf-8")
                tomllib.loads(text)
                with self.assertRaises(branding.BrandingError):
                    branding.files(branding.names(pathlib.Path(directory)))

    def test_a_missing_and_an_unknown_name_are_refused(self) -> None:
        for names in ({k: v for k, v in OTHER.items() if k != "cpu.model"}, OTHER | {"cpu.x": "y"}):
            with tempfile.TemporaryDirectory() as directory:
                pathlib.Path(directory, "branding.toml").write_text(document(names))
                with self.assertRaises(branding.BrandingError):
                    branding.names(pathlib.Path(directory))


class PermissionTextTests(unittest.TestCase):
    def run_phase(self, texts: dict[str, str] | None, name: str) -> tuple[int, dict[str, str]]:
        with tempfile.TemporaryDirectory() as directory:
            table = pathlib.Path(directory, "A.app/es.lproj/InfoPlist.strings")
            if texts is not None:
                table.parent.mkdir(parents=True)
                table.write_bytes(plistlib.dumps(texts, fmt=plistlib.FMT_BINARY))
            result = subprocess.run(
                [sys.executable, "-B", str(PERMISSION_TEXTS)],
                env=os.environ
                | {
                    "TARGET_BUILD_DIR": directory,
                    "UNLOCALIZED_RESOURCES_FOLDER_PATH": "A.app",
                    "APP_DISPLAY_NAME": name,
                },
                capture_output=True,
                check=False,
            )
            return result.returncode, plistlib.loads(table.read_bytes()) if texts else {}

    def test_every_text_gets_the_name(self) -> None:
        texts = {"CFBundleName": "$(APP_DISPLAY_NAME)", "NSUse": "¿$(APP_DISPLAY_NAME)? $(APP_DISPLAY_NAME)."}
        self.assertEqual(
            self.run_phase(texts, "Example Phone"),
            (0, {"CFBundleName": "Example Phone", "NSUse": "¿Example Phone? Example Phone."}),
        )

    def test_a_build_without_a_name_or_texts_fails(self) -> None:
        self.assertEqual(self.run_phase({"NSUse": "$(APP_DISPLAY_NAME)"}, "")[0], 1)
        self.assertEqual(self.run_phase({"NSUse": "$(OTHER)"}, "Example")[0], 1)
        self.assertEqual(self.run_phase(None, "Example")[0], 1)


if __name__ == "__main__":
    unittest.main()
