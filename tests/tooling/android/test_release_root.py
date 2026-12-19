#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""The root of a release in the release manifest, installer and publisher.

Schema 8 lets a release carry the Magisk root files of its own init_boot: a `root`
record in the manifest and two files under root/. Schema 9 also lets the record be
KernelSU's, which names the manager the release's kernel preloads and no file;
schema 10's KernelSU record is empty, and the release's seeds hold the manager,
signed with the certificate the kernel trusts, and ksud. A release without root
stays valid, as does every release of schema 6 and 7. The release tooling refuses
a release whose root/ is partial, whose patched image does not verify against its
own stock init_boot, or whose APK is not the pinned one, and a KernelSU record its
kernel/config or its seeds do not carry, each by name. The files are the synthetic
ones of magisk_fixture.py and seeds_fixture.py: no Magisk file is in the repository.
"""

from __future__ import annotations

__import__("sys").dont_write_bytecode = True

import argparse
import contextlib
import copy
import hashlib
import importlib.util
import io
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
import zipfile
from unittest import mock
from pathlib import Path

import magisk_fixture
import seeds_fixture
from magisk_fixture import TEST_VERSION, Fixture, make_apk_bytes, patch_script

ROOT = Path(__file__).resolve().parents[3]


# What the semantic checks read of a release besides the disk: the fixed partitions
# of the fstab and well-formed XML; the rest of a payload is a byte.
PAYLOADS = {
    "support/fstab.uml": "".join(
        f"/dev/block/by-name/{name} /{name} ext4 ro 0 0\n"
        for name in ("system", "system_ext", "product", "vendor", "odm")
    ).encode(),
    "support/vintf-manifest.xml": b"<manifest/>",
    "support/compatibility-matrix.xml": b"<compatibility-matrix/>",
    "provenance/source-repo-manifest.xml": b"<manifest/>",
}


KSU_PACKAGE = seeds_fixture.MANAGER
KSU_PATH = "/product/app/KernelSUManager/KernelSUManager.apk"
KSU_RECORD = {"kernelsu": {"manager_package": KSU_PACKAGE, "manager_path": KSU_PATH}}
# Schema 10's: the kernel carries KernelSU, the seeds its manager and ksud.
KSU_SEEDS_RECORD = {"kernelsu": {}}
KSU_CERTIFICATE = seeds_fixture.CERTIFICATE


def kernel_config(
    kernelsu: bool = True,
    package: str = KSU_PACKAGE,
    path: str = KSU_PATH,
    *,
    preload: bool = True,
    certificate: bytes = KSU_CERTIFICATE,
    uapi: int | None = None,
) -> bytes:
    """A kernel/config, with KernelSU and, with `preload`, the manager it preloads (a
    schema 9 kernel), or without KernelSU. It trusts `certificate`, and reports the
    interface version `uapi` when given one."""
    lines = ["CONFIG_UML=y", "CONFIG_MODULES=n"]
    if kernelsu:
        lines += [
            "CONFIG_KSU=y",
            "CONFIG_KSU_MANUAL_HOOK=y",
            f"CONFIG_KSU_MANAGER_CERT_SIZE={len(certificate)}",
            f'CONFIG_KSU_MANAGER_CERT_SHA256="{hashlib.sha256(certificate).hexdigest()}"',
        ]
        if uapi is not None:
            lines.append(f"CONFIG_KSU_UAPI_VERSION={uapi}")
        if preload:
            lines += [
                f'CONFIG_KSU_MANAGER_PRELOAD_PATH="{path}"',
                f'CONFIG_KSU_MANAGER_PRELOAD_PACKAGE="{package}"',
            ]
    else:
        lines.append("# CONFIG_KSU is not set")
    return ("\n".join(lines) + "\n").encode()


@contextlib.contextmanager
def tools_stubbed():
    """The semantic checks that need a kernel, a disk and their tools do nothing: what
    runs is the rest of verify_semantics, the root check among it."""
    with (
        mock.patch.object(release_common, "run_checked", lambda *a, **k: None),
        mock.patch.object(release_common, "verify_kernel_config", lambda *a, **k: None),
        mock.patch.object(release_common, "verify_disk_boot_payloads", lambda *a, **k: None),
        mock.patch.object(
            release_common, "image_file_contexts", lambda *a: [seeds_fixture.FILE_CONTEXTS]
        ),
    ):
        yield


def load_installer():
    spec = importlib.util.spec_from_file_location(
        "install_release_tool", TOOLS / "install-release.py"
    )
    installer = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(installer)
    return installer


class ReleaseFixture:
    """A release directory of the newest schema with the Magisk root files (or, with
    `kernelsu`, a KernelSU root record and a kernel/config that carries it: in schema
    10 the empty record and the seeds of the manager and ksud, `seeds`), and the means
    to change it."""

    def __init__(
        self,
        directory: Path,
        *,
        root: bool = True,
        schema: int | None = None,
        kernelsu: bool = False,
        seeds: bool | None = None,
    ) -> None:
        self.directory = directory
        self.android_root = ROOT / "android/lineage-24"
        self.schema = schema or release_common.SCHEMA_VERSION
        self.name = release_common.DIRECTORY_PREFIX + "fixture-1"
        self.release = directory / self.name
        (directory / "synthetic").mkdir()
        self.synthetic = Fixture(directory / "synthetic")
        self.apk = self.synthetic.apk(script=patch_script())
        self.pin = self.synthetic.pin(self.apk)
        self.release.mkdir()
        for relative in release_common.PAYLOAD_SPECS:
            path = self.release / relative
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(PAYLOADS.get(relative, b"x"))
        shutil.copyfile(self.synthetic.disk, self.release / "guest/system.img")
        shutil.copyfile(self.synthetic.layout, self.release / "guest/partition-layout.json")
        self.kernelsu = kernelsu
        self.seeds = (
            seeds
            if seeds is not None
            else (kernelsu and self.schema >= release_common.SEEDS_SCHEMA)
        )
        if self.seeds:
            seeds_fixture.seeds_directory(self.release / "seeds")
        if kernelsu:
            (self.release / "kernel/config").write_bytes(
                kernel_config(preload=self.schema < release_common.SEEDS_SCHEMA)
            )
            root = False
        self.root = root
        if root:
            root_dir = self.release / "root"
            root_dir.mkdir()
            (root_dir / "init_boot-magisk.img").write_bytes(self.synthetic.patched_reference())
            shutil.copyfile(self.apk, root_dir / f"Magisk-{TEST_VERSION}.apk")
        self.manifest = self.build_manifest()
        self.write()

    def build_manifest(self) -> dict:
        tracked = release_common.tracked_identity(self.android_root)
        aosp = release_common.parse_env(self.android_root / "metadata/lineage.env")
        manifest = {
            "schema_version": self.schema,
            "release_id": "fixture-1",
            "directory_name": self.name,
            "product_family": release_common.PRODUCT_FAMILY,
            "acceptance": "accepted",
            "published_at_utc": "2026-11-22T00:00:00Z",
            "android": {
                "major": 17,
                "sdk": 37,
                "build_id": "FIXTURE",
                "build_number": 7,
                "security_patch": "2026-10-05",
                "build_variant": tracked["android"]["build_variant"],
                "fingerprint": "fixture/fingerprint",
                "vendor_api_level": 202704,
                "product": aosp["LINEAGE24_PRODUCT"],
                "release_config": aosp["LINEAGE24_RELEASE_CONFIG"],
                "abi_list": ["arm64-v8a"],
            },
            "source": {
                **tracked["source"],
                "routes": release_common.read_routes(
                    self.android_root / "patches/projects.tsv", self.android_root, "source"
                ),
            },
            "kernel": {
                **tracked["kernel"],
                "release": "6.18.21-fixture",
                "page_size": 4096,
                "elf_role": "darwin-uml",
            },
            "outer": {"revision": "a" * 40, "dirty": False, **tracked["outer"]},
            "producer": {
                "entry_point": "android/lineage-24/build/publish-release.sh",
                "functional_options": ["fixture"],
                "builder": {
                    "os": "Linux fixture",
                    "architecture": "x86_64",
                    "jdk": "fixture",
                    "clang": "fixture",
                    "linker": "fixture",
                    "darwin_sdk": "fixture",
                    "android_build_tools": "fixture",
                },
            },
            "inventory": [],
        }
        if self.schema < release_common.INPUT_TREES_SCHEMA:
            del manifest["outer"]["input_trees"]
        if self.kernelsu:
            manifest["root"] = copy.deepcopy(
                KSU_SEEDS_RECORD if self.schema >= release_common.SEEDS_SCHEMA else KSU_RECORD
            )
        if self.seeds:
            manifest["seeds"] = seeds_fixture.record(self.release / "seeds")
        if self.root and self.schema >= release_common.ROOT_SCHEMA:
            manifest["root"] = release_common.root_record(
                self.release / "root",
                self.release / "guest/system.img",
                self.release / "guest/partition-layout.json",
                self.pin,
            )
        return manifest

    def write(self, manifest: dict | None = None) -> None:
        """Write the manifest, with an inventory that matches the files, and its descriptor."""
        manifest = manifest if manifest is not None else self.manifest
        manifest["inventory"] = []
        try:
            specs = release_common.payload_specs(manifest)
        except (KeyError, TypeError):  # a malformed record: the verifier is what must refuse it
            specs = dict(release_common.PAYLOAD_SPECS)
        for relative, (role, file_format) in sorted(specs.items()):
            path = self.release / relative
            manifest["inventory"].append(
                {
                    "path": relative,
                    "role": role,
                    "format": file_format,
                    "size": path.stat().st_size if path.is_file() else 1,
                }
            )
        (self.release / "release-manifest.json").write_text(
            json.dumps(manifest, indent=2, sort_keys=True) + "\n"
        )
        self.acceptance = self.directory / "accepted-release.env"
        self.acceptance.write_text(release_common.render_acceptance(manifest))

    def verify(self, *, semantic: bool = False) -> dict:
        with tools_stubbed() if semantic else contextlib.nullcontext():
            return release_common.verify_release(
                self.release, self.android_root, acceptance_path=self.acceptance, semantic=semantic
            )

    def refuses(self, test: unittest.TestCase, pattern: str) -> None:
        with test.assertRaisesRegex(SystemExit, pattern):
            self.verify()


class AcceptanceTests(unittest.TestCase):
    """The accepted descriptor binds the reviewed root record, and the accepting side
    checks it: the pin where a candidate is accepted, the descriptor where it is installed."""

    def setUp(self) -> None:
        self.directory = Path(self.enterContext(tempfile.TemporaryDirectory()))

    def make(self, **options) -> ReleaseFixture:
        return ReleaseFixture(Path(tempfile.mkdtemp(dir=self.directory)), **options)

    def test_the_descriptor_binds_the_root_record_including_its_absence(self) -> None:
        rooted, plain = self.make(), self.make(root=False)
        key = release_common.ROOT_RECORD_KEY
        self.assertRegex(release_common.parse_env(rooted.acceptance)[key], "^[0-9a-f]{64}$")
        self.assertEqual(release_common.parse_env(plain.acceptance)[key], "none")
        self.assertNotEqual(rooted.acceptance.read_text(), plain.acceptance.read_text())
        # Nothing else of the two descriptors differs: one release identity, two roots.
        keep = lambda fixture: [  # noqa: E731
            line
            for line in fixture.acceptance.read_text().splitlines()
            if not line.startswith(key) and "INPUT_TREES" not in line
        ]
        self.assertEqual(keep(rooted), keep(plain))

    def test_a_release_installs_only_against_the_descriptor_that_binds_its_root(self) -> None:
        rooted, plain = self.make(), self.make(root=False)
        for release, descriptor, label in (
            (rooted, plain, "a rooted release against the rootless descriptor"),
            (plain, rooted, "a rootless release against the rooted descriptor"),
        ):
            with (
                self.subTest(label),
                self.assertRaisesRegex(
                    SystemExit,
                    "differs from accepted descriptor field LINEAGE24_ACCEPTED_ROOT_RECORD_SHA256",
                ),
            ):
                release_common.verify_release(
                    release.release,
                    release.android_root,
                    acceptance_path=descriptor.acceptance,
                    semantic=False,
                )
        # Another root that is consistent with its own record is not the reviewed one.
        other = self.make()
        apk = other.release / f"root/Magisk-{TEST_VERSION}.apk"
        payload = apk.read_bytes() + b"\0"
        apk.write_bytes(payload)
        manifest = copy.deepcopy(other.manifest)
        manifest["root"]["apk"].update(
            sha256=hashlib.sha256(payload).hexdigest(), size=len(payload)
        )
        other.write(manifest)
        other.verify()
        with self.assertRaisesRegex(SystemExit, "LINEAGE24_ACCEPTED_ROOT_RECORD_SHA256"):
            release_common.verify_release(
                other.release, other.android_root, acceptance_path=rooted.acceptance, semantic=False
            )

    def test_a_schema_7_release_keeps_its_descriptor(self) -> None:
        older = self.make(root=False, schema=7)
        text = older.acceptance.read_text()
        self.assertEqual(
            set(release_common.parse_env(older.acceptance)),
            release_common.INPUT_TREES_ACCEPTANCE_KEYS,
        )
        self.assertNotIn("ROOT", text)
        self.assertTrue(text.splitlines()[-1].startswith("LINEAGE24_ACCEPTED_INPUT_TREES='"))

    def run_installer(self, *arguments: str) -> None:
        installer = load_installer()
        with tools_stubbed(), mock.patch.object(sys, "argv", ["install-release.py", *arguments]):
            installer.main()

    def test_printing_the_acceptance_of_a_candidate_checks_the_tracked_pin(self) -> None:
        # The candidate's APK is the synthetic one, not the pin the tracked tree names.
        rooted = self.make()
        with self.assertRaisesRegex(SystemExit, "not the pinned Magisk version"):
            self.run_installer("--source", str(rooted.release), "--print-acceptance")
        # A release without root files has no pin to check.
        plain = self.make(root=False)
        with contextlib.redirect_stdout(io.StringIO()) as printed:
            self.run_installer("--source", str(plain.release), "--print-acceptance")
        self.assertEqual(printed.getvalue(), plain.acceptance.read_text())

    def test_the_record_that_is_checked_is_the_record_that_was_read(self) -> None:
        # The descriptor a candidate prints names the record that was read, and the pin
        # and the deep check apply to that record, not to whatever the manifest path
        # holds when the deep check comes: the manifest is replaced between the two.
        rooted = self.make()
        later = copy.deepcopy(rooted.manifest)
        later["root"]["magisk"]["version_name"] = "v98.0"
        later["root"]["apk"]["path"] = "root/Magisk-v98.0.apk"
        text = json.dumps(later, indent=2, sort_keys=True) + "\n"
        real = release_common.verify_inventory

        def swapping(*arguments, **keywords):
            real(*arguments, **keywords)
            (rooted.release / "release-manifest.json").write_text(text)

        with tools_stubbed(), mock.patch.object(release_common, "verify_inventory", swapping):
            manifest = release_common.verify_release(
                rooted.release,
                rooted.android_root,
                acceptance_path=rooted.acceptance,
                semantic=True,
                pin=rooted.pin,
            )
        self.assertEqual(manifest["root"], rooted.manifest["root"])

    def test_installing_an_accepted_release_is_checked_against_its_descriptor_alone(self) -> None:
        # History is not held to a pin that has moved: the descriptor binds the record.
        rooted = self.make()
        destination = self.directory / "releases"
        self.run_installer(
            "--source",
            str(rooted.release),
            "--destination-root",
            str(destination),
            "--acceptance",
            str(rooted.acceptance),
        )
        self.assertTrue((destination / rooted.name / "root/init_boot-magisk.img").is_file())
        other = self.make(root=False)
        with self.assertRaisesRegex(SystemExit, "LINEAGE24_ACCEPTED_ROOT_RECORD_SHA256"):
            self.run_installer(
                "--source",
                str(rooted.release),
                "--destination-root",
                str(self.directory / "again"),
                "--acceptance",
                str(other.acceptance),
            )


class InstallerPathTests(unittest.TestCase):
    """The installer's own path, with a descriptor that matches the manifest: only the
    deep check of the patched image can refuse these releases, and it must."""

    def setUp(self) -> None:
        self.directory = Path(self.enterContext(tempfile.TemporaryDirectory()))

    def refuses(self, fixture: ReleaseFixture, pattern: str) -> None:
        destination = self.directory / f"releases-{len(list(self.directory.iterdir()))}"
        installer = load_installer()
        arguments = [
            "install-release.py",
            "--source",
            str(fixture.release),
            "--destination-root",
            str(destination),
            "--acceptance",
            str(fixture.acceptance),
        ]
        with (
            tools_stubbed(),
            mock.patch.object(sys, "argv", arguments),
            self.assertRaisesRegex(SystemExit, pattern),
        ):
            installer.main()
        self.assertEqual(
            [path for path in destination.glob("*") if not path.name.startswith(".")], []
        )

    @staticmethod
    def replace(fixture: ReleaseFixture, name: str, payload: bytes) -> None:
        """Change a root file and keep the record and the descriptor in step with it."""
        (fixture.release / "root" / name).write_bytes(payload)
        manifest = copy.deepcopy(fixture.manifest)
        entry = manifest["root"]["apk" if name.endswith(".apk") else "boot_image"]
        entry.update(sha256=hashlib.sha256(payload).hexdigest(), size=len(payload))
        fixture.write(manifest)

    def test_a_good_release_installs(self) -> None:
        fixture = ReleaseFixture(Path(tempfile.mkdtemp(dir=self.directory)))
        destination = self.directory / "good"
        arguments = [
            "install-release.py",
            "--source",
            str(fixture.release),
            "--destination-root",
            str(destination),
            "--acceptance",
            str(fixture.acceptance),
        ]
        with tools_stubbed(), mock.patch.object(sys, "argv", arguments):
            load_installer().main()
        self.assertTrue((destination / fixture.name / "root/init_boot-magisk.img").is_file())

    def test_a_patched_image_that_does_not_verify_is_not_installed(self) -> None:
        fixture = ReleaseFixture(Path(tempfile.mkdtemp(dir=self.directory)))
        self.replace(fixture, "init_boot-magisk.img", fixture.synthetic.stock_image)
        self.refuses(fixture, "lz4 legacy")

    def test_an_apk_whose_binaries_are_not_in_the_image_is_not_installed(self) -> None:
        fixture = ReleaseFixture(Path(tempfile.mkdtemp(dir=self.directory)))
        other = fixture.directory / "other.apk"
        make_apk_bytes(
            other,
            magisk_fixture.apk_members(patch_script())
            | {"lib/arm64-v8a/libmagiskinit.so": b"another build"},
        )
        self.replace(fixture, f"Magisk-{TEST_VERSION}.apk", other.read_bytes())
        self.refuses(fixture, "not the APK's arm64 magiskinit")

    def test_a_manifest_that_repeats_a_key_is_not_installed(self) -> None:
        # The installer, the standalone verifier and staging read a manifest by one
        # rule. A key repeated with the same value collapses to the same object, so the
        # descriptor still matches it: only the parse can tell.
        fixture = ReleaseFixture(Path(tempfile.mkdtemp(dir=self.directory)))
        path = fixture.release / "release-manifest.json"
        text = path.read_text()
        start = text.index('"apk": {')
        end = text.index("}", start)
        repeated = re.sub(r'"size": (\d+)', r'"size": \1,\n      "size": \1', text[start:end])
        self.assertNotEqual(repeated, text[start:end])
        path.write_text(text[:start] + repeated + text[end:])
        self.assertEqual(json.loads(path.read_text()), fixture.manifest)
        self.refuses(fixture, "repeats the key")
        with self.assertRaisesRegex(SystemExit, "repeats the key"):
            magisk_image.verify_release_root(fixture.release, SystemExit)

    def test_stock_digests_that_are_not_the_disks_are_not_installed(self) -> None:
        fixture = ReleaseFixture(Path(tempfile.mkdtemp(dir=self.directory)))
        manifest = copy.deepcopy(fixture.manifest)
        manifest["root"]["boot_image"]["stock_init_boot_sha256"] = "0" * 64
        fixture.write(manifest)
        self.refuses(fixture, "stock digests are not those of the release's init_boot")


class ManifestTests(unittest.TestCase):
    def setUp(self) -> None:
        self.directory = Path(self.enterContext(tempfile.TemporaryDirectory()))

    def fixture(self, **options) -> ReleaseFixture:
        return ReleaseFixture(self.directory, **options)

    def test_a_release_with_root_files_verifies(self) -> None:
        fixture = self.fixture()
        manifest = fixture.verify()
        self.assertEqual(manifest["schema_version"], 10)
        self.assertEqual(
            sorted(entry["path"] for entry in manifest["inventory"]),
            sorted(
                [
                    *release_common.PAYLOAD_SPECS,
                    "root/init_boot-magisk.img",
                    f"root/Magisk-{TEST_VERSION}.apk",
                ]
            ),
        )
        self.assertEqual(
            release_common.parse_env(fixture.acceptance)["LINEAGE24_ACCEPTED_SCHEMA"], "10"
        )
        # A schema 8 release with them stays valid, under its own descriptor.
        older = copy.deepcopy(fixture.manifest)
        older["schema_version"] = 8
        fixture.write(older)
        self.assertEqual(fixture.verify()["schema_version"], 8)
        specs = release_common.payload_specs(manifest)
        self.assertEqual(specs["root/init_boot-magisk.img"][0], "magisk-init-boot")
        self.assertEqual(specs[f"root/Magisk-{TEST_VERSION}.apk"][0], "magisk-apk")

    def test_a_release_without_root_files_verifies_in_every_schema(self) -> None:
        for schema in (6, 7, 8, 9):
            with self.subTest(schema=schema):
                directory = Path(tempfile.mkdtemp(dir=self.directory))
                fixture = ReleaseFixture(directory, root=False, schema=schema)
                manifest = fixture.verify()
                self.assertNotIn("root", manifest)
                self.assertEqual(
                    release_common.payload_specs(manifest), release_common.PAYLOAD_SPECS
                )

    def test_only_schema_8_and_later_carry_a_root_record(self) -> None:
        fixture = self.fixture()
        for schema in (6, 7):
            with self.subTest(schema=schema):
                older = copy.deepcopy(fixture.manifest)
                older["schema_version"] = schema
                if schema == 6:
                    del older["outer"]["input_trees"]
                fixture.write(older)
                fixture.refuses(self, "cannot carry a root record")

    def test_a_partial_root_directory_is_refused_by_name(self) -> None:
        fixture = self.fixture()
        patched = fixture.release / "root/init_boot-magisk.img"
        apk = fixture.release / f"root/Magisk-{TEST_VERSION}.apk"
        saved = patched.read_bytes()
        patched.unlink()
        fixture.refuses(self, r"release root/ is partial: missing \['root/init_boot-magisk.img'\]")
        patched.write_bytes(saved)
        apk.unlink()
        fixture.refuses(self, r"release root/ is partial: missing \['root/Magisk-v99.1.apk'\]")

    def test_root_files_without_a_record_are_refused_by_name(self) -> None:
        fixture = self.fixture()
        without = copy.deepcopy(fixture.manifest)
        del without["root"]
        fixture.write(without)
        fixture.refuses(self, "root/ holds files its manifest's root record does not declare")
        fixture.write()
        (fixture.release / "root/extra").write_bytes(b"x")
        fixture.refuses(self, "root/ holds files its manifest's root record does not declare")

    def test_a_root_file_that_is_not_the_recorded_one_is_refused(self) -> None:
        fixture = self.fixture()
        apk = fixture.release / f"root/Magisk-{TEST_VERSION}.apk"
        original = apk.read_bytes()
        flipped = bytearray(original)
        flipped[100] ^= 1
        apk.write_bytes(bytes(flipped))
        fixture.write()
        fixture.refuses(self, "differs from its recorded size or SHA-256")
        apk.write_bytes(original + b"x")
        fixture.write()
        fixture.refuses(self, "differs from its recorded size or SHA-256")
        # The inventory's size of a file is checked by its own rule.
        apk.write_bytes(original)
        fixture.write()
        fixture.verify()
        entries = json.loads((fixture.release / "release-manifest.json").read_text())
        for entry in entries["inventory"]:
            if entry["path"] == f"root/Magisk-{TEST_VERSION}.apk":
                entry["size"] += 1
        (fixture.release / "release-manifest.json").write_text(json.dumps(entries))
        fixture.refuses(self, "release payload size differs for root/Magisk-v99.1.apk")

    def test_a_record_the_inventory_does_not_list_is_refused(self) -> None:
        fixture = self.fixture()
        entries = json.loads((fixture.release / "release-manifest.json").read_text())
        entries["inventory"] = [
            entry for entry in entries["inventory"] if not entry["path"].startswith("root/")
        ]
        (fixture.release / "release-manifest.json").write_text(json.dumps(entries))
        fixture.refuses(self, "differs from its fixed contract")

    def test_a_malformed_root_record_is_refused(self) -> None:
        fixture = self.fixture()
        for label, edit in (
            ("an extra field", lambda r: r["apk"].update(extra=1)),
            ("a missing section", lambda r: r.pop("magisk")),
            ("another name", lambda r: r["magisk"].update(name="Other")),
            ("a version without a v", lambda r: r["magisk"].update(version="99.1")),
            ("a zero version code", lambda r: r["magisk"].update(version_code=0)),
            ("a boolean size", lambda r: r["apk"].update(size=True)),
            (
                "an APK path that is not its version's",
                lambda r: r["apk"].update(path="root/Magisk.apk"),
            ),
            ("another patched image path", lambda r: r["boot_image"].update(path="root/boot.img")),
            ("a short digest", lambda r: r["apk"].update(sha256="abc")),
            ("a capital digest", lambda r: r["apk"].update(sha256="A" * 64)),
            ("a short SHA-1", lambda r: r["boot_image"].update(stock_init_boot_sha1="a" * 39)),
            ("a path that climbs out", lambda r: r["apk"].update(path="../Magisk-v99.1.apk")),
        ):
            with self.subTest(label):
                broken = copy.deepcopy(fixture.manifest)
                edit(broken["root"])
                fixture.write(broken)
                with self.assertRaises(SystemExit):
                    fixture.verify()
        broken = copy.deepcopy(fixture.manifest)
        broken["root"] = "root/"
        fixture.write(broken)
        with self.assertRaises(SystemExit):
            fixture.verify()

    def test_a_schema_9_manifest_is_the_tracked_trees_own_and_older_ones_are_not(self) -> None:
        fixture = self.fixture()
        for schema in (6, 7, 8):
            older = copy.deepcopy(fixture.manifest)
            older["schema_version"] = schema
            del older["root"]
            if schema == 6:
                del older["outer"]["input_trees"]
            with (
                self.subTest(schema=schema),
                self.assertRaisesRegex(SystemExit, "tracked tree's own release"),
            ):
                release_common.verify_tracked_identity(older, fixture.android_root)

    def test_the_json_schema_names_the_record_the_verifier_checks(self) -> None:
        schema = json.loads(
            (ROOT / "android/lineage-24/support/release/release-manifest.schema.json").read_text()
        )
        self.assertEqual(
            schema["properties"]["schema_version"]["enum"], list(release_common.SCHEMA_VERSIONS)
        )
        # The record is one of two forms.
        forms = [entry["$ref"] for entry in schema["properties"]["root"]["oneOf"]]
        self.assertEqual(forms, ["#/$defs/magisk_root", "#/$defs/kernelsu_root"])
        kernelsu = schema["$defs"]["kernelsu_root"]
        self.assertFalse(kernelsu["additionalProperties"])
        self.assertEqual(kernelsu["required"], ["kernelsu"])
        entry = kernelsu["properties"]["kernelsu"]
        self.assertFalse(entry["additionalProperties"])
        self.assertEqual(
            entry["oneOf"], [{"maxProperties": 0}, {"required": sorted(kernelsu_root.ENTRY_KEYS)}]
        )
        self.assertEqual(
            entry["properties"]["manager_package"]["maxLength"], kernelsu_root.MAX_PACKAGE
        )
        for key, pattern in (
            ("manager_package", kernelsu_root.PACKAGE_RE),
            ("manager_path", kernelsu_root.PATH_RE),
        ):
            self.assertEqual(entry["properties"][key]["pattern"], f"^{pattern.pattern}$")
        record = schema["$defs"]["magisk_root"]
        self.assertFalse(record["additionalProperties"])
        self.assertEqual(set(record["required"]), {"magisk", "apk", "boot_image"})
        self.assertEqual(
            set(record["properties"]["magisk"]["required"]),
            {"name", "version_name", "version_code"},
        )
        self.assertEqual(set(record["properties"]["apk"]["required"]), {"path", "sha256", "size"})
        self.assertEqual(
            set(record["properties"]["boot_image"]["required"]),
            {"path", "sha256", "size", "stock_init_boot_sha256", "stock_init_boot_sha1"},
        )
        self.assertEqual(
            record["properties"]["boot_image"]["properties"]["path"]["const"],
            magisk_image.PATCHED_PATH,
        )
        # A root record needs schema 8 or later, a KernelSU one schema 9 or later, its
        # empty form and the seeds schema 10, and the input trees schema 7 or later.
        conditions = {
            json.dumps(rule["if"], sort_keys=True): rule["then"] for rule in schema["allOf"]
        }
        self.assertEqual(
            conditions[json.dumps({"required": ["root"]}, sort_keys=True)],
            {"properties": {"schema_version": {"enum": [8, 9, 10]}}},
        )
        self.assertEqual(
            conditions[
                json.dumps(
                    {"required": ["root"], "properties": {"root": {"required": ["kernelsu"]}}},
                    sort_keys=True,
                )
            ],
            {"properties": {"schema_version": {"enum": [9, 10]}}},
        )
        self.assertEqual(
            conditions[
                json.dumps(
                    {
                        "required": ["root"],
                        "properties": {
                            "root": {
                                "required": ["kernelsu"],
                                "properties": {"kernelsu": {"maxProperties": 0}},
                            }
                        },
                    },
                    sort_keys=True,
                )
            ],
            {"properties": {"schema_version": {"const": 10}}},
        )
        self.assertEqual(
            conditions[json.dumps({"required": ["seeds"]}, sort_keys=True)],
            {"properties": {"schema_version": {"const": 10}}},
        )
        self.assertEqual(
            conditions[
                json.dumps(
                    {"properties": {"schema_version": {"enum": [7, 8, 9, 10]}}}, sort_keys=True
                )
            ],
            {"properties": {"outer": {"required": ["input_trees"]}}},
        )


class RootVerificationTests(unittest.TestCase):
    """The deep check: the patched image against its own stock init_boot, the APK and the pin."""

    def setUp(self) -> None:
        self.directory = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.fixture = ReleaseFixture(self.directory)
        self.release = self.fixture.release

    def verify_root(self, *, pin: Path | None = None) -> None:
        manifest = json.loads((self.release / "release-manifest.json").read_text())
        release_common.verify_root(self.release, manifest, pin=pin)

    def replace_root_file(self, name: str, payload: bytes) -> None:
        """Change a root file and keep the manifest's record in step, so only the deep check can object."""
        (self.release / "root" / name).write_bytes(payload)
        manifest = copy.deepcopy(self.fixture.manifest)
        record = manifest["root"]
        entry = record["apk"] if name.endswith(".apk") else record["boot_image"]
        entry["sha256"] = hashlib.sha256(payload).hexdigest()
        entry["size"] = len(payload)
        self.fixture.write(manifest)

    def test_the_synthetic_release_verifies_without_and_with_its_pin(self) -> None:
        self.verify_root()
        self.verify_root(pin=self.fixture.pin)
        self.assertEqual(self.fixture.verify()["root"], self.fixture.manifest["root"])

    def test_an_apk_that_is_not_the_pin_is_refused_by_name(self) -> None:
        other_version = self.directory / "other-version.env"
        other_version.write_text(self.fixture.pin.read_text().replace(TEST_VERSION, "v98.0"))
        with self.assertRaisesRegex(SystemExit, "not the pinned Magisk version"):
            self.verify_root(pin=other_version)
        other_digest = self.directory / "other-digest.env"
        other_digest.write_text(
            self.fixture.pin.read_text().replace(
                hashlib.sha256(self.fixture.apk.read_bytes()).hexdigest(), "0" * 64
            )
        )
        with self.assertRaisesRegex(SystemExit, "Magisk APK digest is not the pinned one"):
            self.verify_root(pin=other_digest)
        # The tracked tree's own pin is not the synthetic release's.
        with self.assertRaisesRegex(SystemExit, "not the pinned Magisk version"):
            self.verify_root(pin=ROOT / "android/lineage-24/metadata/magisk.env")

    def test_a_patched_image_that_is_not_its_stock_images_is_refused(self) -> None:
        self.replace_root_file("init_boot-magisk.img", self.fixture.synthetic.stock_image)
        with self.assertRaisesRegex(SystemExit, "lz4 legacy"):
            self.verify_root()

    def test_a_patch_of_another_stock_image_is_refused(self) -> None:
        # A release whose disk carries another init_boot than the one the image was patched from.
        disk = self.release / "guest/system.img"
        size = len(self.fixture.synthetic.stock_image)
        data = bytearray(disk.read_bytes())
        data[8192 + 5000] ^= 1
        disk.write_bytes(bytes(data))
        with self.assertRaisesRegex(
            SystemExit, "stock digests are not those of the release's init_boot"
        ):
            self.verify_root()
        # The record's stock digests agreeing with the disk is not enough: the image
        # must be the patch of that stock image.
        data = bytearray(self.fixture.synthetic.disk.read_bytes())
        stock = data[8192 : 8192 + size]
        stock[bytes(stock).rfind(b"toolbox") + 6] ^= 1
        data[8192 : 8192 + size] = stock
        disk.write_bytes(bytes(data))
        manifest = copy.deepcopy(self.fixture.manifest)
        manifest["root"]["boot_image"]["stock_init_boot_sha256"] = hashlib.sha256(stock).hexdigest()
        manifest["root"]["boot_image"]["stock_init_boot_sha1"] = hashlib.sha1(stock).hexdigest()
        self.fixture.write(manifest)
        with self.assertRaisesRegex(SystemExit, "changed the stock entry system/bin/toolbox"):
            self.verify_root()

    def test_root_files_are_real_files_and_the_only_ones(self) -> None:
        # The standalone verifier (staging runs it) follows no link on any component
        # it opens and holds root/ to its two declared children, as the installer does.
        def link_root(release):
            (release / "root").rename(release / "root.real")
            (release / "root").symlink_to("root.real")

        def link_file(release):
            apk = release / f"root/Magisk-{TEST_VERSION}.apk"
            (release / "elsewhere.apk").write_bytes(apk.read_bytes())
            apk.unlink()
            apk.symlink_to("../elsewhere.apk")

        def link_guest(release):
            (release / "guest").rename(release / "guest.real")
            (release / "guest").symlink_to("guest.real")

        def link_disk(release):
            (release / "guest/system.img").rename(release / "guest/disk.real")
            (release / "guest/system.img").symlink_to("disk.real")

        def link_layout(release):
            (release / "guest/partition-layout.json").rename(release / "guest/layout.real")
            (release / "guest/partition-layout.json").symlink_to("layout.real")

        def link_manifest(release):
            (release / "release-manifest.json").rename(release / "manifest.real")
            (release / "release-manifest.json").symlink_to("manifest.real")

        cases = {
            "a file beside the two": (
                lambda r: (r / "root/extra.bin").write_bytes(b"x"),
                "does not declare",
            ),
            "an empty directory beside the two": (
                lambda r: (r / "root/empty").mkdir(),
                "does not declare",
            ),
            "a pipe beside the two": (lambda r: os.mkfifo(r / "root/pipe"), "does not declare"),
            "a link beside the two": (
                lambda r: (r / "root/link").symlink_to("init_boot-magisk.img"),
                "does not declare",
            ),
            "root/ as a link to a directory with the files": (link_root, "real directory"),
            "an APK that is a link": (link_file, "partial|unsafe"),
            "guest/ as a link": (link_guest, "must be a real"),
            "a disk that is a link": (link_disk, "must be a real"),
            "a layout that is a link": (link_layout, "must be a real"),
            "a manifest that is a link": (link_manifest, "must be a real"),
        }
        for label, (change, pattern) in cases.items():
            with self.subTest(label):
                directory = Path(tempfile.mkdtemp(dir=self.directory))
                fixture = ReleaseFixture(directory)
                change(fixture.release)
                manifest = (
                    json.loads((fixture.release / "release-manifest.json").read_text())
                    if not (fixture.release / "release-manifest.json").is_symlink()
                    else fixture.manifest
                )
                with self.assertRaisesRegex(SystemExit, pattern):
                    if label == "a manifest that is a link":
                        # The manifest read by path is the standalone verifier's: the
                        # release tooling is handed the manifest it has already read.
                        magisk_image.verify_release_root(fixture.release, SystemExit)
                    else:
                        release_common.verify_root(fixture.release, manifest, pin=None)
                refused = subprocess.run(
                    [
                        sys.executable,
                        "-B",
                        str(TOOLS / "verify-magisk-boot.py"),
                        "--release",
                        str(fixture.release),
                    ],
                    capture_output=True,
                    text=True,
                    check=False,
                )
                self.assertNotEqual(refused.returncode, 0, label)

    def test_a_patched_image_larger_than_the_stock_partition_is_refused_before_it_is_read(
        self,
    ) -> None:
        # The image is bounded by the partition it replaces, and the bound is checked
        # on the file's size, not on what was read.
        payload = self.fixture.synthetic.patched_reference() + bytes(1 << 20)
        self.replace_root_file("init_boot-magisk.img", payload)
        with self.assertRaisesRegex(SystemExit, "larger than the stock init_boot"):
            self.verify_root()

    def test_the_standalone_reads_are_bounded_before_they_are_read(self) -> None:
        # Each file that the verifier takes from a path is read with a bound that is
        # checked on its size: 16 MiB for a manifest, 1 MiB for a layout, 128 MiB for an
        # APK. A sparse file past the bound costs nothing to make, and what it holds is
        # never read: the refusal is the bound's, by name.
        def grow(path: Path, size: int) -> None:
            with path.open("r+b") as handle:
                handle.truncate(size)

        def verify_release() -> None:
            magisk_image.verify_release_root(self.release, SystemExit)

        grow(self.release / "release-manifest.json", (16 << 20) + 1)
        with self.assertRaisesRegex(SystemExit, "release manifest is larger than"):
            verify_release()
        self.fixture.write()
        grow(self.release / "guest/partition-layout.json", (1 << 20) + 1)
        with self.assertRaisesRegex(SystemExit, "partition layout is larger than"):
            verify_release()
        shutil.copyfile(self.fixture.synthetic.layout, self.release / "guest/partition-layout.json")
        verify_release()

        big = self.directory / "big.apk"
        big.write_bytes(b"")
        grow(big, (128 << 20) + 1)
        stock = self.directory / "stock.img"
        stock.write_bytes(self.fixture.synthetic.stock_image)
        refused = subprocess.run(
            [
                sys.executable,
                "-B",
                str(TOOLS / "verify-magisk-boot.py"),
                "--image",
                str(stock),
                "--apk",
                str(big),
                "--stock-image",
                str(stock),
            ],
            capture_output=True,
            text=True,
            check=False,
            timeout=60,
        )
        self.assertNotEqual(refused.returncode, 0)
        self.assertRegex(refused.stderr, "Magisk APK is larger than")

    def test_the_standalone_verifier_checks_one_snapshot_of_the_apk(self) -> None:
        # The APK is read once. What is checked against the pin and what the image is
        # verified against are those same bytes, whatever happens to the path after.
        spec = importlib.util.spec_from_file_location(
            "verify_magisk_boot_tool", TOOLS / "verify-magisk-boot.py"
        )
        tool = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(tool)
        synthetic = self.fixture.synthetic
        apk = self.directory / "swapped.apk"
        shutil.copyfile(self.fixture.apk, apk)
        other = self.directory / "other.apk"
        make_apk_bytes(
            other,
            magisk_fixture.apk_members(patch_script())
            | {"lib/arm64-v8a/libmagiskinit.so": b"another build"},
        )
        stock = self.directory / "stock.img"
        stock.write_bytes(synthetic.stock_image)
        patched = self.directory / "patched.img"
        patched.write_bytes(synthetic.patched_reference())
        real_read_file = magisk_image.read_file

        def swapping(path, *rest):
            data = real_read_file(path, *rest)
            if Path(path) == stock:
                shutil.copyfile(other, apk)
            return data

        arguments = [
            "verify-magisk-boot.py",
            "--image",
            str(patched),
            "--apk",
            str(apk),
            "--stock-image",
            str(stock),
            "--pin",
            str(self.fixture.pin),
        ]
        with (
            mock.patch.object(magisk_image, "read_file", swapping),
            mock.patch.object(sys, "argv", arguments),
            contextlib.redirect_stdout(io.StringIO()) as output,
        ):
            tool.main()
        self.assertIn("verified Magisk-patched init_boot", output.getvalue())
        self.assertEqual(apk.read_bytes(), other.read_bytes())

    def test_an_apk_whose_binaries_are_not_the_ones_in_the_image_is_refused(self) -> None:
        other = self.directory / "other.apk"
        make_apk_bytes(
            other,
            magisk_fixture.apk_members(patch_script())
            | {"lib/arm64-v8a/libmagiskinit.so": b"another build"},
        )
        self.replace_root_file(f"Magisk-{TEST_VERSION}.apk", other.read_bytes())
        with self.assertRaisesRegex(SystemExit, "not the APK's arm64 magiskinit"):
            self.verify_root()

    def test_the_verifier_command_line_checks_a_release_directory(self) -> None:
        verified = subprocess.run(
            [
                sys.executable,
                "-B",
                str(TOOLS / "verify-magisk-boot.py"),
                "--release",
                str(self.release),
                "--pin",
                str(self.fixture.pin),
            ],
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(verified.returncode, 0, verified.stderr)
        self.assertIn("verified Magisk root files", verified.stdout)
        (self.release / f"root/Magisk-{TEST_VERSION}.apk").unlink()
        refused = subprocess.run(
            [
                sys.executable,
                "-B",
                str(TOOLS / "verify-magisk-boot.py"),
                "--release",
                str(self.release),
            ],
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertNotEqual(refused.returncode, 0)
        self.assertIn("root/ is partial", refused.stderr)
        without = ReleaseFixture(Path(tempfile.mkdtemp(dir=self.directory)), root=False)
        none = subprocess.run(
            [
                sys.executable,
                "-B",
                str(TOOLS / "verify-magisk-boot.py"),
                "--release",
                str(without.release),
            ],
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertNotEqual(none.returncode, 0)
        self.assertIn("no root record", none.stderr)


class ProducerTests(unittest.TestCase):
    def setUp(self) -> None:
        self.directory = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.fixture = ReleaseFixture(self.directory)
        self.release = self.fixture.release

    def test_the_record_a_producer_writes_is_the_one_the_verifier_checks(self) -> None:
        record = release_common.root_record(
            self.release / "root",
            self.release / "guest/system.img",
            self.release / "guest/partition-layout.json",
            self.fixture.pin,
        )
        self.assertEqual(record, self.fixture.manifest["root"])
        stock = self.fixture.synthetic.stock_image
        self.assertEqual(
            record["boot_image"]["stock_init_boot_sha1"], hashlib.sha1(stock).hexdigest()
        )
        self.assertEqual(
            record["boot_image"]["stock_init_boot_sha256"], hashlib.sha256(stock).hexdigest()
        )
        self.assertEqual(record["magisk"]["version_name"], TEST_VERSION)

    def test_a_producer_refuses_a_root_directory_that_is_not_the_two_real_files(self) -> None:
        arguments = (
            self.release / "guest/system.img",
            self.release / "guest/partition-layout.json",
            self.fixture.pin,
        )
        (self.release / "root/extra.bin").write_bytes(b"x")
        with self.assertRaisesRegex(SystemExit, "does not declare"):
            release_common.root_record(self.release / "root", *arguments)
        (self.release / "root/extra.bin").unlink()
        patched = self.release / "root/init_boot-magisk.img"
        data = patched.read_bytes()
        patched.unlink()
        (self.directory / "elsewhere.img").write_bytes(data)
        patched.symlink_to(self.directory / "elsewhere.img")
        with self.assertRaisesRegex(SystemExit, "missing, a link or not a regular file"):
            release_common.root_record(self.release / "root", *arguments)

    def test_a_producer_refuses_an_apk_that_is_not_the_pin(self) -> None:
        apk = self.release / f"root/Magisk-{TEST_VERSION}.apk"
        apk.write_bytes(apk.read_bytes() + b"x")
        with self.assertRaisesRegex(SystemExit, "is not the pinned Magisk"):
            release_common.root_record(
                self.release / "root",
                self.release / "guest/system.img",
                self.release / "guest/partition-layout.json",
                self.fixture.pin,
            )
        apk.unlink()
        with self.assertRaises(SystemExit):
            release_common.root_record(
                self.release / "root",
                self.release / "guest/system.img",
                self.release / "guest/partition-layout.json",
                self.fixture.pin,
            )

    def test_the_installer_copies_the_root_files_it_verified(self) -> None:
        installer = load_installer()
        manifest = json.loads((self.release / "release-manifest.json").read_text())
        staging = self.directory / "staging"
        staging.mkdir()
        installer.copy_declared(self.release, staging, manifest)
        copied = sorted(
            str(path.relative_to(staging)) for path in staging.rglob("*") if path.is_file()
        )
        self.assertEqual(
            copied, sorted(["release-manifest.json", *release_common.payload_specs(manifest)])
        )
        for relative in release_common.payload_specs(manifest):
            self.assertEqual(
                (staging / relative).read_bytes(), (self.release / relative).read_bytes()
            )
        # Without a record the installer copies exactly the release it always did.
        plain = ReleaseFixture(Path(tempfile.mkdtemp(dir=self.directory)), root=False)
        plain_staging = self.directory / "plain"
        plain_staging.mkdir()
        installer.copy_declared(
            plain.release,
            plain_staging,
            json.loads((plain.release / "release-manifest.json").read_text()),
        )
        self.assertFalse((plain_staging / "root").exists())

    def test_the_manifest_names_a_boot_option_only_where_the_image_takes_it(self) -> None:
        carried = ["SYSTEM/build.prop", "SYSTEM_EXT/etc/init/kernarium_safe_mode.rc"]
        self.assertEqual(release_common.boot_options_of(carried), ["safe_mode"])
        self.assertEqual(release_common.boot_options_of(iter(carried)), ["safe_mode"])
        # The Bluetooth HAL's binary is what makes an image take the "bluetooth" option, on its own or
        # beside the other.
        hal = "VENDOR/bin/hw/android.hardware.bluetooth-service.andarium"
        self.assertEqual(release_common.boot_options_of(["SYSTEM/build.prop", hal]), ["bluetooth"])
        self.assertEqual(
            release_common.boot_options_of([*carried, hal]), ["safe_mode", "bluetooth"]
        )
        # An image without the file claims nothing, whatever else it holds: the key is then left out.
        for entries in (
            [],
            ["SYSTEM/build.prop"],
            ["SYSTEM/etc/init/kernarium_safe_mode.rc"],
            [
                "VENDOR/etc/init/kernarium_safe_mode.rc",
                "SYSTEM_EXT/etc/init/kernarium_safe_mode.rc/",
            ],
            [
                "VENDOR/etc/init/android.hardware.bluetooth-service.andarium.rc",
                "VENDOR/bin/android.hardware.bluetooth-service.andarium",
                "VENDOR/bin/hw/android.hardware.bluetooth-service.andarium/",
            ],
        ):
            self.assertEqual(release_common.boot_options_of(entries), [], entries)
        self.assertEqual(
            release_common.BOOT_OPTION_ENTRIES,
            {
                "safe_mode": "SYSTEM_EXT/etc/init/kernarium_safe_mode.rc",
                "bluetooth": "VENDOR/bin/hw/android.hardware.bluetooth-service.andarium",
                "clipboard": "SYSTEM_EXT/etc/init/kernarium_clipboard.rc",
            },
        )
        # "edges" is code of the framework with no file of its own: the product property marks it.
        self.assertEqual(
            release_common.BOOT_OPTION_PROPERTIES, {"edges": "ro.kernarium.display_edges_boot"}
        )
        self.assertEqual(
            release_common.BOOT_OPTIONS, ("safe_mode", "bluetooth", "clipboard", "edges")
        )
        marked = {"ro.kernarium.display_edges_boot": "1"}
        self.assertEqual(release_common.boot_options_of(["SYSTEM/build.prop"], marked), ["edges"])
        self.assertEqual(
            release_common.boot_options_of([*carried, hal], marked),
            ["safe_mode", "bluetooth", "edges"],
        )
        for value in ("0", "2", "", "true", "1 "):
            self.assertEqual(
                release_common.boot_options_of(carried, {"ro.kernarium.display_edges_boot": value}),
                ["safe_mode"],
                value,
            )
        self.assertEqual(release_common.boot_options_of(carried, {}), ["safe_mode"])

    def test_clipboard_option_is_derived_from_the_system_ext_init_entry(self) -> None:
        rc = "SYSTEM_EXT/etc/init/kernarium_clipboard.rc"
        self.assertEqual(release_common.boot_options_of([rc]), ["clipboard"])
        for entry in (
            "SYSTEM/etc/init/kernarium_clipboard.rc",
            "SYSTEM_EXT/bin/kernarium_stream_relay",
            rc + "/",
        ):
            self.assertEqual(release_common.boot_options_of([entry]), [])

    def test_the_publisher_needs_root_files_or_an_explicit_choice_not_to(self) -> None:
        base = [
            "--aosp-source",
            "/a",
            "--kernel-artifact",
            "/k",
            "--target-files",
            "/t",
            "--disk-dir",
            "/d",
            "--darwin-sdk",
            "/s",
            "--clang",
            "/c",
            "--linker",
            "/l",
            "--vintf-checker",
            "/v",
            "--release-root",
            "/r",
            "--release-id",
            "x",
            "--signing-keys",
            "/s",
            "--first-boot-artifacts",
            "/f",
            "--mkbootfs",
            "/m",
            "--mkbootimg",
            "/i",
        ]

        def publish(*extra: str) -> subprocess.CompletedProcess:
            return subprocess.run(
                [sys.executable, "-B", str(TOOLS / "publish-release.py"), *base, *extra],
                stdin=subprocess.DEVNULL,
                capture_output=True,
                text=True,
                check=False,
            )

        neither = publish()
        self.assertNotEqual(neither.returncode, 0)
        self.assertRegex(
            neither.stderr,
            r"one of the arguments --magisk-apk --without-root --kernelsu is required",
        )
        for pair in (
            ("--magisk-apk", "/apk", "--without-root"),
            ("--magisk-apk", "/apk", "--kernelsu"),
            ("--without-root", "--kernelsu"),
        ):
            with self.subTest(pair):
                both = publish(*pair)
                self.assertNotEqual(both.returncode, 0)
                self.assertRegex(both.stderr, "not allowed with argument")


class KernelSUTests(unittest.TestCase):
    """Schema 9's KernelSU root record: the manager the release's kernel preloads, and
    no file of the release."""

    def setUp(self) -> None:
        self.directory = Path(self.enterContext(tempfile.TemporaryDirectory()))

    def make(self, **options) -> ReleaseFixture:
        return ReleaseFixture(Path(tempfile.mkdtemp(dir=self.directory)), **options)

    def test_a_kernelsu_release_verifies_with_its_kernel_and_carries_no_files(self) -> None:
        fixture = self.make(kernelsu=True, schema=9)
        manifest = fixture.verify(semantic=True)
        self.assertEqual(manifest["schema_version"], 9)
        self.assertEqual(manifest["root"], KSU_RECORD)
        self.assertEqual(release_common.payload_specs(manifest), release_common.PAYLOAD_SPECS)
        self.assertFalse(any(entry["path"].startswith("root/") for entry in manifest["inventory"]))
        self.assertFalse((fixture.release / "root").exists())

    def test_a_schema_10_kernelsu_release_has_its_manager_and_ksud_as_seeds(self) -> None:
        fixture = self.make(kernelsu=True)
        manifest = fixture.verify(semantic=True)
        self.assertEqual(manifest["schema_version"], 10)
        self.assertEqual(manifest["root"], KSU_SEEDS_RECORD)
        self.assertEqual(
            set(release_common.payload_specs(manifest)) - set(release_common.PAYLOAD_SPECS),
            {"seeds/seeds.json", "seeds/notices.json"},
        )
        self.assertFalse((fixture.release / "root").exists())
        # The kernel trusts another certificate than the manager seed's.
        (fixture.release / "kernel/config").write_bytes(
            kernel_config(preload=False, certificate=b"other")
        )
        fixture.write()
        with self.assertRaisesRegex(
            SystemExit, "packages signed with the manager certificate the kernel trusts"
        ):
            fixture.verify(semantic=True)
        # A kernel that preloads a manager is a schema 9 release's.
        (fixture.release / "kernel/config").write_bytes(kernel_config())
        fixture.write()
        with self.assertRaisesRegex(
            SystemExit,
            "names no preloaded manager, and the kernel has CONFIG_KSU_MANAGER_PRELOAD_PATH",
        ):
            fixture.verify(semantic=True)
        # Without the ksud seed, root would not work at the first start.
        bare = self.make(kernelsu=True, seeds=False)
        seeds_fixture.seeds_directory(bare.release / "seeds", with_ksud=False)
        bare.manifest["seeds"] = seeds_fixture.record(bare.release / "seeds")
        bare.write()
        with self.assertRaisesRegex(SystemExit, "no file seed adb/ksud"):
            bare.verify(semantic=True)
        # Without seeds at all, there is no manager.
        empty = self.make(kernelsu=True, seeds=False)
        with self.assertRaisesRegex(
            SystemExit, "hold 0 packages signed with the manager certificate"
        ):
            empty.verify(semantic=True)
        # A manager or ksud placed at every start would reach a guest that never turns Root on.
        always = self.make(kernelsu=True, seeds=False)
        seeds_fixture.seeds_directory(always.release / "seeds", condition=None)
        always.manifest["seeds"] = seeds_fixture.record(always.release / "seeds")
        always.write()
        with self.assertRaisesRegex(SystemExit, f"the seed {KSU_PACKAGE} is placed at every start"):
            always.verify(semantic=True)

    def test_the_record_has_exactly_its_keys(self) -> None:
        fixture = self.make(kernelsu=True, schema=9)
        for label, edit in (
            ("a key beside kernelsu", lambda r: r.update(magisk={"name": "Magisk"})),
            ("an extra entry key", lambda r: r["kernelsu"].update(version="v1")),
            ("no manager path", lambda r: r["kernelsu"].pop("manager_path")),
            ("no manager package", lambda r: r["kernelsu"].pop("manager_package")),
            ("an entry that is not an object", lambda r: r.update(kernelsu=KSU_PACKAGE)),
        ):
            with self.subTest(label):
                broken = copy.deepcopy(fixture.manifest)
                edit(broken["root"])
                fixture.write(broken)
                with self.assertRaisesRegex(SystemExit, "exactly"):
                    fixture.verify()

    def test_a_manager_package_or_path_that_is_not_one_is_refused(self) -> None:
        fixture = self.make(kernelsu=True, schema=9)
        for key, value in (
            ("manager_package", "kernelsu"),
            ("manager_package", "me..kernelsu"),
            ("manager_package", "1me.kernelsu"),
            ("manager_package", "me.kernel-su"),
            ("manager_package", "me.kernelsu."),
            ("manager_package", "a." + "b" * 127),
            ("manager_package", 7),
            ("manager_path", "/system/app/KernelSUManager/KernelSUManager.apk"),
            ("manager_path", "/product/app/KernelSUManager.apk"),
            ("manager_path", "/product/app/KernelSUManager/sub/KernelSUManager.apk"),
            ("manager_path", "/product/app/../app/KernelSUManager.apk"),
            ("manager_path", "/product/app/.hidden/KernelSUManager.apk"),
            ("manager_path", "/product/app/KernelSUManager/KernelSUManager.zip"),
            ("manager_path", "product/app/KernelSUManager/KernelSUManager.apk"),
            ("manager_path", "/product/app/Kernel SU/KernelSUManager.apk"),
        ):
            with self.subTest(key=key, value=value):
                broken = copy.deepcopy(fixture.manifest)
                broken["root"]["kernelsu"][key] = value
                fixture.write(broken)
                with self.assertRaisesRegex(SystemExit, f"KernelSU {key} is not"):
                    fixture.verify()
        # The longest package name that is one.
        longest = copy.deepcopy(fixture.manifest)
        longest["root"]["kernelsu"]["manager_package"] = "a." + "b" * 126
        fixture.write(longest)
        fixture.verify()

    def test_only_schema_9_and_later_carry_a_kernelsu_record(self) -> None:
        # Schema 9 names the preloaded manager and schema 10 does not.
        named, empty = self.make(kernelsu=True, schema=9), self.make(kernelsu=True)
        for fixture, schema, message in (
            (named, 10, "is the empty object, and it names a preloaded manager"),
            (empty, 9, "schema 9 release's KernelSU root record names its preloaded"),
        ):
            with self.subTest(schema=schema):
                other = copy.deepcopy(fixture.manifest)
                other["schema_version"] = schema
                other.pop("seeds", None)
                fixture.write(other)
                fixture.refuses(self, message)
        fixture = self.make(kernelsu=True, schema=9)
        for schema, message in (
            (8, "schema 8 release manifest cannot carry a KernelSU root record"),
            (7, "cannot carry a root record"),
            (6, "cannot carry a root record"),
        ):
            with self.subTest(schema=schema):
                older = copy.deepcopy(fixture.manifest)
                older["schema_version"] = schema
                if schema == 6:
                    del older["outer"]["input_trees"]
                fixture.write(older)
                fixture.refuses(self, message)

    def test_a_root_directory_beside_the_record_is_refused(self) -> None:
        fixture = self.make(kernelsu=True, schema=9)
        (fixture.release / "root").mkdir()
        fixture.refuses(self, "root/ beside its KernelSU root record")
        (fixture.release / "root/init_boot-magisk.img").write_bytes(
            fixture.synthetic.patched_reference()
        )
        fixture.refuses(self, "root/ beside its KernelSU root record")

    def test_the_kernel_config_carries_the_record_and_nothing_else_carries_kernelsu(self) -> None:
        cases = (
            (
                "a KernelSU record over a kernel without it",
                dict(kernelsu=True, schema=9),
                kernel_config(False),
                "root record is KernelSU's, and the kernel has CONFIG_KSU=n",
            ),
            (
                "a KernelSU record over a kernel that leaves CONFIG_KSU out",
                dict(kernelsu=True, schema=9),
                b"CONFIG_UML=y\n",
                "and the kernel has CONFIG_KSU=absent",
            ),
            (
                "an empty KernelSU record over a kernel without it",
                dict(kernelsu=True),
                kernel_config(False),
                "root record is KernelSU's, and the kernel has CONFIG_KSU=n",
            ),
            (
                "another manager package",
                dict(kernelsu=True, schema=9),
                kernel_config(package="org.example.other"),
                f"manager_package is {KSU_PACKAGE}, and the kernel's CONFIG_KSU_MANAGER_PRELOAD_PACKAGE "
                'is "org.example.other"',
            ),
            (
                "another manager path",
                dict(kernelsu=True, schema=9),
                kernel_config(path="/product/app/Other/Other.apk"),
                "CONFIG_KSU_MANAGER_PRELOAD_PATH is",
            ),
            (
                "a Magisk release over a KernelSU kernel",
                dict(),
                kernel_config(),
                "declares Magisk root files, and the kernel carries KernelSU",
            ),
            (
                "a release without root over a KernelSU kernel",
                dict(root=False),
                kernel_config(),
                "declares no root, and the kernel carries KernelSU",
            ),
        )
        for label, options, config, message in cases:
            with self.subTest(label):
                fixture = self.make(**options)
                (fixture.release / "kernel/config").write_bytes(config)
                fixture.write()
                with self.assertRaisesRegex(SystemExit, re.escape(message)):
                    fixture.verify(semantic=True)
        # Without KernelSU, a kernel that says so, or says nothing, is any other release's.
        for options in (dict(), dict(root=False)):
            fixture = self.make(**options)
            (fixture.release / "kernel/config").write_bytes(kernel_config(False))
            fixture.write()
            fixture.verify(semantic=True)

    def test_the_descriptor_binds_the_kernelsu_record(self) -> None:
        kernelsu = self.make(kernelsu=True, schema=9)
        plain, magisk = self.make(root=False, schema=9), self.make(schema=9)
        key = release_common.ROOT_RECORD_KEY
        self.assertEqual(
            release_common.parse_env(kernelsu.acceptance)[key],
            magisk_image.root_record_digest(KSU_RECORD),
        )
        self.assertEqual(
            len({fixture.acceptance.read_text() for fixture in (kernelsu, plain, magisk)}), 3
        )
        self.assertEqual(
            release_common.parse_env(kernelsu.acceptance)["LINEAGE24_ACCEPTED_SCHEMA"], "9"
        )
        seeded = self.make(kernelsu=True)
        self.assertEqual(
            release_common.parse_env(seeded.acceptance)[key],
            magisk_image.root_record_digest(KSU_SEEDS_RECORD),
        )
        for descriptor in (plain, magisk):
            with (
                self.subTest(descriptor=descriptor.manifest.get("root", {}).keys()),
                self.assertRaisesRegex(SystemExit, key),
            ):
                release_common.verify_release(
                    kernelsu.release,
                    kernelsu.android_root,
                    acceptance_path=descriptor.acceptance,
                    semantic=False,
                )
        # Another manager is another record.
        other = self.make(kernelsu=True, schema=9)
        manifest = copy.deepcopy(other.manifest)
        manifest["root"]["kernelsu"]["manager_package"] = "org.example.other"
        other.write(manifest)
        with self.assertRaisesRegex(SystemExit, key):
            release_common.verify_release(
                other.release,
                other.android_root,
                acceptance_path=kernelsu.acceptance,
                semantic=False,
            )

    def test_the_installer_installs_a_kernelsu_release_without_root_files(self) -> None:
        fixture = self.make(kernelsu=True)
        destination = self.directory / "releases"
        arguments = [
            "install-release.py",
            "--source",
            str(fixture.release),
            "--destination-root",
            str(destination),
            "--acceptance",
            str(fixture.acceptance),
        ]
        with (
            tools_stubbed(),
            mock.patch.object(sys, "argv", arguments),
            contextlib.redirect_stdout(io.StringIO()),
        ):
            load_installer().main()
        installed = destination / fixture.name
        self.assertEqual(
            json.loads((installed / "release-manifest.json").read_text())["root"], KSU_SEEDS_RECORD
        )
        self.assertFalse((installed / "root").exists())
        # The seeds are installed with the release, file for file.
        self.assertEqual(
            (installed / "seeds/seeds.json").read_bytes(),
            (fixture.release / "seeds/seeds.json").read_bytes(),
        )
        self.assertEqual(
            sorted(p.relative_to(installed).as_posix() for p in (installed / "seeds").rglob("*")),
            sorted(
                p.relative_to(fixture.release).as_posix()
                for p in (fixture.release / "seeds").rglob("*")
            ),
        )
        # A candidate prints its descriptor; there is no Magisk pin to check it against.
        with (
            tools_stubbed(),
            mock.patch.object(
                sys,
                "argv",
                ["install-release.py", "--source", str(fixture.release), "--print-acceptance"],
            ),
            contextlib.redirect_stdout(io.StringIO()) as printed,
        ):
            load_installer().main()
        self.assertEqual(printed.getvalue(), fixture.acceptance.read_text())
        # A root/ beside the record is not installed.
        (fixture.release / "root").mkdir()
        with (
            tools_stubbed(),
            mock.patch.object(
                sys,
                "argv",
                [
                    "install-release.py",
                    "--source",
                    str(fixture.release),
                    "--destination-root",
                    str(self.directory / "again"),
                    "--acceptance",
                    str(fixture.acceptance),
                ],
            ),
            self.assertRaisesRegex(SystemExit, "root/ beside its KernelSU root record"),
        ):
            load_installer().main()

    def test_the_magisk_verifier_names_a_kernelsu_record(self) -> None:
        fixture = self.make(kernelsu=True, schema=9)
        refused = subprocess.run(
            [
                sys.executable,
                "-B",
                str(TOOLS / "verify-magisk-boot.py"),
                "--release",
                str(fixture.release),
            ],
            capture_output=True,
            text=True,
            check=False,
            stdin=subprocess.DEVNULL,
            timeout=60,
        )
        self.assertNotEqual(refused.returncode, 0)
        self.assertIn("root record is KernelSU's", refused.stderr)


def load_publisher():
    spec = importlib.util.spec_from_file_location(
        "publish_release_tool", TOOLS / "publish-release.py"
    )
    publisher = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(publisher)
    return publisher


class PublisherRootChoiceTests(unittest.TestCase):
    """The publisher's root choice is the root its kernel artifact, image and seeds
    carry: --kernelsu needs the KernelSU kernel, which preloads no manager, an image
    built with KernelSU and without its manager, and seeds that hold the manager the
    kernel trusts and ksud; --magisk-apk and --without-root need none of them."""

    def setUp(self) -> None:
        self.directory = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.publisher = load_publisher()

    def config(self, text: bytes) -> dict[str, str]:
        """A kernel/config as the publisher reads it."""
        path = Path(tempfile.mkdtemp(dir=self.directory)) / "config"
        path.write_bytes(text)
        return release_common.parse_config(path)

    def archive(self, members: dict[str, bytes]) -> zipfile.ZipFile:
        path = Path(tempfile.mkdtemp(dir=self.directory)) / "target-files.zip"
        with zipfile.ZipFile(path, "w") as archive:
            archive.writestr("SYSTEM/build.prop", "ro.build.id=FIXTURE\n")
            for name, payload in members.items():
                archive.writestr(name, payload)
        return self.enterContext(zipfile.ZipFile(path))

    def test_the_kernel_carries_kernelsu_exactly_when_the_choice_is_kernelsu(self) -> None:
        check = self.publisher.check_kernel_root
        check(True, self.config(kernel_config(preload=False)))
        check(False, self.config(kernel_config(False)))
        check(False, self.config(b"CONFIG_UML=y\n"))
        with self.assertRaisesRegex(
            SystemExit, r"kernel artifact carries KernelSU \(CONFIG_KSU=y\)"
        ):
            check(False, self.config(kernel_config(preload=False)))
        for config, value in ((kernel_config(False), "n"), (b"CONFIG_UML=y\n", "absent")):
            with (
                self.subTest(value),
                self.assertRaisesRegex(
                    SystemExit, f"--kernelsu publishes the KernelSU kernel.*CONFIG_KSU={value}"
                ),
            ):
                check(True, self.config(config))
        # A kernel that preloads a manager predates the seeds.
        with self.assertRaisesRegex(SystemExit, "preloads a KernelSU manager"):
            check(True, self.config(kernel_config()))

    def test_the_record_names_the_manager_seed_the_kernel_trusts(self) -> None:
        seeds_dir = seeds_fixture.seeds_directory(
            Path(tempfile.mkdtemp(dir=self.directory)) / "seeds"
        )
        record = self.publisher.kernel_root_record(
            True, self.config(kernel_config(preload=False)), seeds_dir
        )
        self.assertEqual(record, (KSU_SEEDS_RECORD, KSU_PACKAGE))
        self.assertIsNone(
            self.publisher.kernel_root_record(False, self.config(kernel_config(False)), seeds_dir)
        )
        with self.assertRaisesRegex(SystemExit, "workspace has no seed sources"):
            self.publisher.kernel_root_record(True, self.config(kernel_config(preload=False)), None)
        with self.assertRaisesRegex(
            SystemExit, "hold 0 packages signed with the manager certificate"
        ):
            self.publisher.kernel_root_record(
                True, self.config(kernel_config(preload=False, certificate=b"other")), seeds_dir
            )
        unsigned = seeds_fixture.seeds_directory(
            Path(tempfile.mkdtemp(dir=self.directory)) / "seeds", manager_certificate=None
        )
        with self.assertRaisesRegex(SystemExit, "hold 0 packages signed"):
            self.publisher.kernel_root_record(
                True, self.config(kernel_config(preload=False)), unsigned
            )
        always = seeds_fixture.seeds_directory(
            Path(tempfile.mkdtemp(dir=self.directory)) / "seeds", condition=None
        )
        with self.assertRaisesRegex(SystemExit, f"the seed {KSU_PACKAGE} is placed at every start"):
            self.publisher.kernel_root_record(
                True, self.config(kernel_config(preload=False)), always
            )

    def test_a_kernel_that_trusts_the_official_manager_reports_its_interface_version(self) -> None:
        seeds_dir = seeds_fixture.seeds_directory(
            Path(tempfile.mkdtemp(dir=self.directory)) / "seeds"
        )
        official = (len(KSU_CERTIFICATE), hashlib.sha256(KSU_CERTIFICATE).hexdigest())
        record = self.publisher.kernel_root_record
        # Another manager's kernel reports what its own userspace needs.
        self.assertEqual(
            record(True, self.config(kernel_config(preload=False)), seeds_dir)[1], KSU_PACKAGE
        )
        with mock.patch.object(kernelsu_root, "OFFICIAL_CERTIFICATE", official):
            self.assertEqual(
                record(True, self.config(kernel_config(preload=False, uapi=5)), seeds_dir)[1],
                KSU_PACKAGE,
            )
            for uapi, shown in ((None, "absent"), (6, "6"), (4, "4")):
                with (
                    self.subTest(uapi),
                    self.assertRaisesRegex(
                        SystemExit,
                        f"trusts the official KernelSU manager and has CONFIG_KSU_UAPI_VERSION={shown}",
                    ),
                ):
                    record(True, self.config(kernel_config(preload=False, uapi=uapi)), seeds_dir)

    def test_a_fragment_that_trusts_the_official_manager_reports_its_interface_version(
        self,
    ) -> None:
        values = release_common.parse_config(ROOT / kernelsu_root.FRAGMENT)
        if kernelsu_root.trusted_certificate(values) == kernelsu_root.OFFICIAL_CERTIFICATE:
            self.assertEqual(
                values.get(kernelsu_root.UAPI_VERSION), kernelsu_root.OFFICIAL_UAPI_VERSION
            )

    def test_the_image_is_built_with_the_root_the_publisher_was_given(self) -> None:
        member = kernelsu_root.BUILD_CONFIG_MEMBER
        kernelsu = b"CONFIG_ROOT_KERNELSU=y\n# CONFIG_ABI_32BIT_APPS is not set\n"
        with_manager = b"CONFIG_ROOT_KERNELSU=y\nCONFIG_KERNELSU_KERNEL_AND_MANAGER=y\n"
        no_root = b"CONFIG_ROOT_NONE=y\n# CONFIG_ROOT_KERNELSU is not set\n"
        check = self.publisher.check_build_root
        # Accepted: an upstream image without the record, and one built without root,
        # without root; a KernelSU image, whose manager is a seed, with KernelSU.
        check(self.archive({}), None)
        check(self.archive({member: no_root}), None)
        check(self.archive({member: kernelsu}), KSU_SEEDS_RECORD)
        for label, members, record, message in (
            (
                "a KernelSU image without --kernelsu",
                {member: kernelsu},
                None,
                "built with KernelSU.*publish it with --kernelsu",
            ),
            (
                "an image that preloads the manager",
                {member: with_manager},
                KSU_SEEDS_RECORD,
                "built with the KernelSU manager preloaded",
            ),
            (
                "an image without root published as KernelSU",
                {member: no_root},
                KSU_SEEDS_RECORD,
                "does not set CONFIG_ROOT_KERNELSU=y",
            ),
            ("an upstream image published as KernelSU", {}, KSU_SEEDS_RECORD, "is missing"),
            (
                "a record that both sets and leaves out the choice",
                {member: kernelsu + b"# CONFIG_ROOT_KERNELSU is not set\n"},
                KSU_SEEDS_RECORD,
                "both sets and leaves out CONFIG_ROOT_KERNELSU",
            ),
        ):
            with self.subTest(label), self.assertRaisesRegex(SystemExit, message):
                check(self.archive(members), record)


def main() -> None:
    global ROOT, TOOLS, release_common, magisk_image, kernelsu_root
    parser = argparse.ArgumentParser()
    parser.add_argument("--source-root", type=Path, default=ROOT)
    arguments, rest = parser.parse_known_args()
    ROOT = arguments.source_root.resolve()
    TOOLS = ROOT / "android/lineage-24/tools"
    magisk_fixture.configure(ROOT)
    import kernelsu_root as kernelsu  # noqa: PLC0415
    import release_common as common  # noqa: PLC0415

    release_common, magisk_image, kernelsu_root = common, magisk_fixture.magisk_image, kernelsu
    unittest.main(argv=[sys.argv[0], *rest], verbosity=2)


if __name__ == "__main__":
    main()
