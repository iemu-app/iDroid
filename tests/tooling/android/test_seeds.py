#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Check a release's seeds (docs/android-seeds.md): the manifest's form, a seed's
version, the package and file layouts, the labels libselinux would give, the odex
checks, and the seed builder (build-seeds.py) with stand-ins for aapt2, dex2oat
and the JDK's signer: what it signs, extracts and compiles, what it refuses, and
that its output is a function of its inputs."""

from __future__ import annotations

__import__("sys").dont_write_bytecode = True

import argparse
import contextlib
import copy
import importlib.util
import io
import json
import os
import shutil
import stat
import sys
import tempfile
import unittest
from pathlib import Path

import seeds_fixture

ROOT = Path(__file__).resolve().parents[3]
TOOLS = ROOT / "android/lineage-24/tools"
seeds = seeds_fixture.seeds


class Refused(Exception):
    pass


def document_of(directory: Path) -> dict:
    return json.loads((directory / "seeds.json").read_text())


def revalidate(document: dict) -> list[dict]:
    return seeds.validate_document(copy.deepcopy(document), Refused)


def reversion(document: dict) -> dict:
    """The document with every seed's version made its digest again."""
    for seed in document["seeds"]:
        seed["version"] = seeds.seed_version(seed)
    return document


class ManifestTests(unittest.TestCase):
    def setUp(self) -> None:
        self.directory = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.seeds = seeds_fixture.seeds_directory(self.directory / "seeds")
        self.document = document_of(self.seeds)

    def test_the_fixture_is_valid_and_its_files_check(self) -> None:
        listed = revalidate(self.document)
        seeds.check_files(self.seeds, listed, Refused)
        seeds.check_compiled(self.seeds, listed, Refused)
        seeds.check_labels(listed, seeds.FileContexts([seeds_fixture.FILE_CONTEXTS], Refused), Refused)
        self.assertEqual([seed["name"] for seed in listed], ["org.example.browser", seeds_fixture.MANAGER, "ksud"])
        self.assertEqual([seeds.condition(seed) for seed in listed], [None, "root", "root"])
        browser = listed[0]
        self.assertEqual(browser["path"], "app/~~idroid-org.example.browser")
        self.assertEqual(browser["entries"][1]["path"],
                         "app/~~idroid-org.example.browser/org.example.browser-idroid")
        self.assertEqual(seeds.dex_location("org.example.browser"),
                         "/data/app/~~idroid-org.example.browser/org.example.browser-idroid/base.apk")

    def test_a_version_is_the_digest_of_the_canonical_form(self) -> None:
        seed = self.document["seeds"][0]
        self.assertEqual(seed["version"], seeds.seed_version(seed))
        self.assertNotIn(b" ", seeds.canonical(seed))
        self.assertNotIn(b'"version"', seeds.canonical(seed))
        changed = copy.deepcopy(self.document)
        changed["seeds"][0]["entries"][0]["mode"] = "0775"
        self.assertNotEqual(seeds.seed_version(changed["seeds"][0]), seed["version"])
        with self.assertRaisesRegex(Refused, "version is not the digest"):
            revalidate(changed)

    def refuses(self, change, message: str, *, keep_version: bool = False) -> None:
        document = copy.deepcopy(self.document)
        change(document)
        if not keep_version:
            reversion(document)
        with self.assertRaisesRegex(Refused, message):
            revalidate(document)

    def test_the_structure_is_refused_by_name(self) -> None:
        browser, manager = 0, 1
        package = "app/~~idroid-org.example.browser/org.example.browser-idroid"
        cases = (
            (lambda d: d.update(format=2), "not format 1"),
            (lambda d: d.update(extra=1), "has the keys"),
            (lambda d: d["seeds"][manager].update(name="org.example.browser"), "named twice"),
            (lambda d: d["seeds"][2].update(name="adb/ksud"), "no valid name"),
            (lambda d: d["seeds"][browser].update(kind="archive"), "has the kind"),
            (lambda d: d["seeds"][browser]["entries"].reverse(), "first entry is not its unit"),
            (lambda d: (d["seeds"][browser]["entries"].append({
                **d["seeds"][browser]["entries"][1], "path": "app/~~idroid-org.example.browser/stray"}),
                d["seeds"][browser]["entries"].sort(key=lambda e: e["path"])),
             "not part of a package seed's layout"),
            (lambda d: d["seeds"][browser]["entries"].append(
                {**d["seeds"][browser]["entries"][0], "path": "adb"}), "is not at or below its unit"),
            (lambda d: d["seeds"][browser]["entries"][2].update(mode="0600"), "not a file 0644"),
            (lambda d: d["seeds"][browser]["entries"][2].update(uid=0), "not a file 0644 1000:1000"),
            (lambda d: d["seeds"][browser]["entries"][2].update(mode="644"), "mode is not four octal digits"),
            (lambda d: d["seeds"][browser]["entries"][2].update(label="apk_data_file"), "label is not"),
            (lambda d: d["seeds"][browser]["entries"][2].update(sha256="A" * 64), "sha256 is not"),
            (lambda d: d["seeds"][browser]["entries"].pop(), "one of base.odex and base.vdex"),
            (lambda d: d["seeds"][browser]["parents"][0].update(mode="0775"), "not a directory 0771"),
            (lambda d: d["seeds"][browser].update(parents=[]), "parents are not every directory"),
            (lambda d: (d["seeds"][2]["entries"][0].update(type="directory", mode="0755"),
                        d["seeds"][2]["entries"][0].pop("size"), d["seeds"][2]["entries"][0].pop("sha256")),
             "entries are not exactly its one file"),
            (lambda d: d["seeds"][browser]["entries"].sort(key=lambda e: e["path"].replace("lib", "zz")),
             "not sorted"),
            (lambda d: d["seeds"][browser]["entries"].remove(
                next(e for e in d["seeds"][browser]["entries"] if e["path"] == f"{package}/lib")),
             "has no entry for its directory"),
            (lambda d: d["seeds"][2]["parents"][0].update(path="app", mode="0771", uid=1000, gid=1000),
             "parents are not every directory"),
        )
        for change, message in cases:
            with self.subTest(message):
                self.refuses(change, message)
        with self.subTest("a stale version"):
            self.refuses(lambda d: d["seeds"][browser].update(version="0" * 64), "version is not the digest",
                         keep_version=True)

    def test_a_condition_is_root_or_development_and_part_of_the_version(self) -> None:
        ksud = self.document["seeds"][2]
        self.assertEqual(ksud["condition"], "root")
        self.assertIn(b'"condition":"root"', seeds.canonical(ksud))
        # Without the condition the seed is another version: placed at every start.
        unconditional = {key: value for key, value in ksud.items() if key != "condition"}
        self.assertNotEqual(seeds.seed_version(unconditional), ksud["version"])
        self.assertIsNone(seeds.condition(unconditional))
        for condition in (seeds.ROOT_CONDITION, seeds.DEVELOPMENT_CONDITION):
            with self.subTest(condition):
                fine = copy.deepcopy(self.document)
                fine["seeds"][0]["condition"] = condition
                revalidate(reversion(fine))
        # Each condition is a version of its own.
        development = dict(unconditional, condition=seeds.DEVELOPMENT_CONDITION)
        self.assertNotEqual(seeds.seed_version(development), ksud["version"])
        self.assertNotEqual(seeds.seed_version(development), seeds.seed_version(unconditional))
        for value in ("always", "Root", "", ["root"], None, True, "develop", "Development",
                      "root development"):
            with self.subTest(value):
                self.refuses(lambda d: d["seeds"][2].update(condition=value), "has the condition")
        self.refuses(lambda d: d["seeds"][2].update(conditions="root"), "optionally 'condition'")

    def test_a_name_may_start_with_a_dot(self) -> None:
        def hidden(document: dict) -> None:
            document["seeds"][2]["path"] = document["seeds"][2]["entries"][0]["path"] = "adb/.ksud"
        changed = copy.deepcopy(self.document)
        hidden(changed)
        revalidate(reversion(changed))
        for path in ("adb/.", "adb/..", "./ksud", "adb//ksud"):
            with self.subTest(path):
                self.refuses(lambda d: d["seeds"][2].update(path=path), "not a relative")

    def test_the_host_limits_names_and_lengths(self) -> None:
        long_package = "org." + "a" * 240
        self.refuses(lambda d: d["seeds"][0].update(name=long_package), "valid name")
        self.refuses(lambda d: d["seeds"][2].update(path="adb/" + "k" * 256), "longer than 255 bytes")
        self.refuses(lambda d: d["seeds"][2].update(path="adb/" + "k" * 241), "longer than 240 bytes")

    def test_two_seeds_share_a_parent_only_with_its_attributes(self) -> None:
        def give_other_attributes(document: dict) -> None:
            document["seeds"][1]["parents"][0]["label"] = "u:object_r:system_data_file:s0"
        self.refuses(give_other_attributes, "other attributes than another seed")

    def test_the_files_are_the_ones_listed(self) -> None:
        listed = revalidate(self.document)
        apk = next((self.seeds / "files").rglob("base.apk"))
        data = apk.read_bytes()
        for label, change, message in (
            ("extra", lambda: (self.seeds / "files/app/stray").write_bytes(b"x"), "extra=\\['app/stray'\\]"),
            ("missing", lambda: apk.unlink(), "missing="),
            ("size", lambda: apk.write_bytes(data + b"x"), "not the size"),
            ("bytes", lambda: apk.write_bytes(bytes([data[0] ^ 1]) + data[1:]), "not the file"),
            ("link", lambda: (apk.unlink(), apk.symlink_to("/etc/hosts")), "not a regular file"),
            ("empty directory", lambda: (self.seeds / "files/app/empty").mkdir(), "hold no seed file"),
            ("another top-level file", lambda: (self.seeds / "notes").write_text("x"), "not files, notices.json"),
        ):
            with self.subTest(label):
                change()
                with self.assertRaisesRegex(Refused, message):
                    seeds.check_files(self.seeds, listed, Refused)
                shutil.rmtree(self.seeds)
                seeds_fixture.seeds_directory(self.seeds)
                apk = next((self.seeds / "files").rglob("base.apk"))

    def test_an_odex_is_compiled_speed_for_its_seeds_final_path(self) -> None:
        name = "org.example.browser"
        location = seeds.dex_location(name)
        seeds.check_odex(seeds_fixture.odex(location, 3), name, 3, Refused)
        for data, count, message in (
            (seeds_fixture.odex("/product/app/Web/Web.apk"), 1, "compiled for /product/app/Web/Web.apk"),
            (seeds_fixture.odex(location, compiler_filter="verify"), 1, "compiled verify, not speed"),
            (seeds_fixture.odex(location, isa=1), 1, "not for arm64"),
            (seeds_fixture.odex(location, 2), 3, "holds 2 dex files, and its APK 3"),
            (b"not an elf", 1, "cannot be read|not an ELF64"),
        ):
            with self.subTest(message), self.assertRaisesRegex(Refused, message):
                seeds.check_odex(data, name, count, Refused)

    def test_the_notices_acknowledge_every_seed_with_its_text(self) -> None:
        listed = revalidate(self.document)
        notices = json.loads((self.seeds / "notices.json").read_text())
        found = seeds.validate_notices(copy.deepcopy(notices), listed, Refused)
        self.assertEqual([(notice["name"], notice["license"]) for notice in found], [
            ("org.example.browser", "Apache-2.0"), (seeds_fixture.MANAGER, "GPL-3.0-or-later"),
            ("ksud", "GPL-3.0-or-later")])
        self.assertEqual(found[1]["text"], seeds_fixture.GPL)
        self.assertEqual(len(notices["texts"]), 2)
        gpl = seeds.notice_text_id(seeds_fixture.GPL)
        for change, message in (
            (lambda d: d["seeds"].pop(), "exactly the seeds"),
            (lambda d: d["seeds"].reverse(), "exactly the seeds"),
            (lambda d: d["seeds"][1].pop("source"), "names where its source is"),
            (lambda d: d["seeds"][0].update(source="x"), "only a copyleft license"),
            (lambda d: d["seeds"][0].update(license="Apache 2.0"), "no SPDX"),
            (lambda d: d["seeds"][0].update(title=""), "has no title"),
            (lambda d: d["seeds"][0].update(text="0" * 64), "names a text the file does not hold"),
            (lambda d: d["texts"].update({gpl: "another text"}), "texts are not"),
            (lambda d: d["texts"].update({seeds.notice_text_id("unused"): "unused"}), "holds a text no seed names"),
            (lambda d: d.update(format=2), "format 1"),
        ):
            with self.subTest(message):
                broken = copy.deepcopy(notices)
                change(broken)
                with self.assertRaisesRegex(Refused, message):
                    seeds.validate_notices(broken, listed, Refused)

    def test_the_v2_certificate_is_the_first_signers(self) -> None:
        self.assertEqual(seeds.v2_certificate(seeds_fixture.apk(certificate=b"der"), Refused), b"der")
        self.assertIsNone(seeds.v2_certificate(seeds_fixture.apk(), Refused))


class LabelTests(unittest.TestCase):
    def test_the_lookup_is_libselinuxs(self) -> None:
        contexts = seeds.FileContexts([
            "/data(/.*)?  u:object_r:system_data_file:s0\n"
            "/data/app(/.*)?  u:object_r:apk_data_file:s0\n"
            "/data/app/[^/]+/oat(/.*)?  u:object_r:dalvikcache_data_file:s0\n"
            "/data/app/x  u:object_r:exact_file:s0\n"
            "/data/app/y(/.*)?  -d  u:object_r:directory_only:s0\n"
            "/data/app/none  <<none>>\n",
            # A later file's patterns come after the earlier file's.
            "/data/app/z(/.*)?  u:object_r:vendor_file:s0\n",
        ], Refused)
        lookup = contexts.lookup
        self.assertEqual(lookup("/data/app/a/b", stat.S_IFREG), "u:object_r:apk_data_file:s0")
        self.assertEqual(lookup("/data/app/a/oat/arm64", stat.S_IFDIR), "u:object_r:dalvikcache_data_file:s0")
        # An exact path wins over every pattern, a later pattern over an earlier one.
        self.assertEqual(lookup("/data/app/x", stat.S_IFREG), "u:object_r:exact_file:s0")
        self.assertEqual(lookup("/data/app/z", stat.S_IFREG), "u:object_r:vendor_file:s0")
        # A typed specification matches its type only.
        self.assertEqual(lookup("/data/app/y", stat.S_IFDIR), "u:object_r:directory_only:s0")
        self.assertEqual(lookup("/data/app/y", stat.S_IFREG), "u:object_r:apk_data_file:s0")
        self.assertIsNone(lookup("/data/app/none", stat.S_IFREG))
        self.assertIsNone(lookup("/system/bin/sh", stat.S_IFREG))
        with self.assertRaisesRegex(Refused, "no usable label"):
            seeds.label(contexts, "app/none", stat.S_IFREG, Refused)
        self.assertTrue(seeds.has_meta_characters("/data/app(/.*)?"))
        self.assertFalse(seeds.has_meta_characters("/data/adb"))
        self.assertFalse(seeds.has_meta_characters("/data/a\\.b"))

    def test_a_label_the_image_does_not_give_is_refused(self) -> None:
        directory = Path(self.enterContext(tempfile.TemporaryDirectory()))
        listed = revalidate(document_of(seeds_fixture.seeds_directory(directory / "seeds")))
        other = seeds.FileContexts([seeds_fixture.FILE_CONTEXTS.replace("dalvikcache_data_file", "other_file")],
                                   Refused)
        with self.assertRaisesRegex(Refused, "labelled u:object_r:dalvikcache_data_file:s0, and the image's "
                                             "file_contexts give u:object_r:other_file:s0"):
            seeds.check_labels(listed, other, Refused)


# ---------------------------------------------------------------------------
# The builder, with stand-ins for the Android build's tools.
# ---------------------------------------------------------------------------

FAKE_AAPT2 = r'''#!/usr/bin/env python3
import sys, zipfile
with zipfile.ZipFile(sys.argv[-1]) as archive:
    sys.stdout.write(archive.read("manifest.txt").decode())
'''

FAKE_DEX2OAT = r'''#!/usr/bin/env python3
import json, os, re, sys, zipfile
sys.path.insert(0, os.environ["SEEDS_FIXTURE"])
import seeds_fixture
args = sys.argv[1:]
value = lambda name: next(a.split("=", 1)[1] for a in args if a.startswith(name + "="))
with zipfile.ZipFile(value("--dex-file")) as archive:
    count = sum(1 for n in archive.namelist() if re.fullmatch(r"classes\d*\.dex", n))
odex = value("--oat-file")
with open(odex, "wb") as stream:
    stream.write(seeds_fixture.odex(value("--dex-location"), count,
                                    os.environ.get("FIXTURE_FILTER", "speed")))
with open(odex[:-4] + "vdex", "wb") as stream:
    stream.write(b"vdex " + value("--dex-location").encode())
with open(os.environ["FIXTURE_LOG"], "a") as log:
    log.write(json.dumps(["dex2oat", *args]) + "\n")
'''

FAKE_JAVA = r'''#!/usr/bin/env python3
import json, os, shutil, sys
args = sys.argv[1:]
with open(os.environ["FIXTURE_LOG"], "a") as log:
    log.write(json.dumps(["java", *args]) + "\n")
jar = args[args.index("-jar") + 1]
if jar.endswith("signapk.jar"):
    with open(args[-2], "rb") as source, open(args[-1], "wb") as sink:
        sink.write(source.read() + b"signed")
elif jar.endswith("apksigner.jar"):
    sys.exit(int(os.environ.get("FIXTURE_UNSIGNED", "0")))
'''


def manifest_text(package: str, extract: str | None = None) -> str:
    text = (f'N: android=http://schemas.android.com/apk/res/android (line=2)\n'
            f'  E: manifest (line=2)\n    A: package="{package}" (Raw: "{package}")\n'
            '      E: uses-sdk (line=7)\n'
            '        A: http://schemas.android.com/apk/res/android:minSdkVersion(0x0101020c)=26\n'
            '        A: http://schemas.android.com/apk/res/android:targetSdkVersion(0x01010270)=36\n'
            '      E: application (line=14)\n')
    if extract is not None:
        text += f'        A: http://schemas.android.com/apk/res/android:extractNativeLibs(0x010104ea)={extract}\n'
    text += ('        E: uses-library (line=16)\n'
             '          A: http://schemas.android.com/apk/res/android:name(0x01010003)="libopt" (Raw: "libopt")\n'
             '          A: http://schemas.android.com/apk/res/android:required(0x0101028e)=false\n')
    return text


def write_executable(path: Path, text: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text)
    path.chmod(0o755)


def load_builder():
    spec = importlib.util.spec_from_file_location("build_seeds", TOOLS / "build-seeds.py")
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    return module


class BuilderTests(unittest.TestCase):
    def setUp(self) -> None:
        self.directory = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.log = self.directory / "tools.log"
        os.environ.update(FIXTURE_LOG=str(self.log), SEEDS_FIXTURE=str(Path(__file__).resolve().parent))
        os.environ.pop("FIXTURE_FILTER", None)
        os.environ.pop("FIXTURE_UNSIGNED", None)
        self.builder = load_builder()
        self.aosp = self.directory / "aosp"
        bin_dir = self.aosp / "out/host/linux-x86/bin"
        write_executable(bin_dir / "aapt2", FAKE_AAPT2)
        write_executable(bin_dir / "dex2oatd64", FAKE_DEX2OAT)
        for tool in ("debugfs", "fsck.erofs"):
            write_executable(bin_dir / tool, "#!/bin/sh\nexit 1\n")
        for jar in ("signapk.jar", "apksigner.jar"):
            (self.aosp / "out/host/linux-x86/framework").mkdir(parents=True, exist_ok=True)
            (self.aosp / "out/host/linux-x86/framework" / jar).write_bytes(b"jar")
        self.java = self.directory / "java"
        write_executable(self.java, FAKE_JAVA)
        # Soong's recorded application flags: one with a profile, which a seed
        # never takes, one without, and a leftover of an earlier build whose ISA
        # flags the checked dexpreopt config no longer gives (it sorts first).
        self.dexpreopt_config = self.aosp / "out/soong/dexpreopt-fixture.config"
        self.dexpreopt_config.parent.mkdir(parents=True)
        self.dexpreopt_config.write_text(json.dumps(
            {"CpuVariant": {"arm64": "generic"}, "InstructionSetFeatures": {"arm64": "default"}}))
        for module, extra, variant in (
                ("Profiled", ["--profile-file=out/x.prof", "--app-image-file=out/x.art"], "generic"),
                ("Plain", [], "generic"), ("AStale", [], "cortex-a53")):
            invocation = self.aosp / f"out/soong/.intermediates/a/{module}/dexpreopt/{module}/oat/arm64/package.invocation"
            invocation.parent.mkdir(parents=True)
            invocation.write_text("\n".join([
                "out/host/linux-x86/bin/dex2oatd", "--boot-image=out/boot.art", "--runtime-arg",
                "-Xbootclasspath:out/core-oj.jar", f"--dex-location=/product/app/{module}/{module}.apk",
                "--dex-file=out/x.apk", "--oat-file=out/x.odex", "--compiler-filter=speed-profile",
                "--compilation-reason=prebuilt", "--class-loader-context=PCL[]", "--instruction-set=arm64",
                f"--instruction-set-variant={variant}", "--instruction-set-features=default",
                "--force-determinism", *extra]) + "\n")
        # The image: its file_contexts, a shared library and an odex of its own.
        self.image = self.directory / "image"
        (self.image / "SYSTEM/etc/selinux").mkdir(parents=True)
        (self.image / "SYSTEM/etc/selinux/plat_file_contexts").write_text(seeds_fixture.FILE_CONTEXTS)
        (self.image / "SYSTEM/etc/permissions").mkdir(parents=True)
        (self.image / "SYSTEM/etc/permissions/libs.xml").write_text(
            '<permissions><library name="libopt" file="/system/framework/libopt.jar"/></permissions>\n')
        (self.image / "SYSTEM/framework").mkdir(parents=True)
        (self.image / "SYSTEM/framework/libopt.jar").write_bytes(b"jar")
        (self.image / "PRODUCT/app/Img/oat/arm64").mkdir(parents=True)
        (self.image / "PRODUCT/app/Img/oat/arm64/Img.odex").write_bytes(
            seeds_fixture.odex("/product/app/Img/Img.apk"))
        # The sources, in the workspace's seed directory: a presigned browser with
        # 64- and 32-bit libraries, an application the build makes and the release
        # key signs, and ksud.
        self.sources = self.aosp / "vendor/idroid/seeds"
        self.sources.mkdir(parents=True)
        (self.sources / "Browser.apk").write_bytes(seeds_fixture.apk(
            2, {"arm64-v8a": ["libweb.so", "crashpad_handler", "libweb.txt"], "armeabi-v7a": ["libweb.so"]},
            manifest=manifest_text("org.example.browser")))
        built = self.aosp / "out/soong/.intermediates/vendor/idroid/seeds/idroid-seed-Checker/gen/Checker.apk"
        built.parent.mkdir(parents=True)
        built.write_bytes(seeds_fixture.apk(1, manifest=manifest_text("org.example.checker")))
        (self.sources / "ksud").write_bytes(seeds_fixture.KSUD)
        (self.sources / "apache.txt").write_text(seeds_fixture.APACHE)
        (self.sources / "gpl.txt").write_text(seeds_fixture.GPL)
        self.write_sources()
        self.keys = self.directory / "keys"
        self.keys.mkdir(mode=0o700)

    def write_sources(self, **changes) -> None:
        apache = {"title": "Browser", "copyright": "C", "license": "Apache-2.0", "text": "apache.txt"}
        listed = [
            {"name": "org.example.browser", "kind": "package", "apk": "Browser.apk", "signer": "presigned",
             "notice": apache},
            {"name": "org.example.checker", "kind": "package",
             "apk": {"module": "idroid-seed-Checker", "file": "Checker.apk"}, "signer": "release",
             "notice": {**apache, "title": "Checker"}},
            {"name": "ksud", "kind": "file", "path": "adb/ksud", "file": "ksud", "mode": "0755", "uid": 0,
             "gid": 0, "parents": [{"path": "adb", "mode": "0700", "uid": 0, "gid": 0}], "condition": "root",
             "notice": {"title": "ksud", "copyright": "C", "license": "GPL-3.0-or-later", "text": "gpl.txt",
                        "source": "the pinned commit"}},
        ]
        for name, change in changes.items():
            change(next(seed for seed in listed if seed["name"] == name))
        (self.sources / "sources.json").write_text(json.dumps({"format": 1, "seeds": listed}))

    def build(self, output: Path, *extra: str) -> str:
        arguments = ["build", "--sources", str(self.sources / "sources.json"), "--aosp-source", str(self.aosp),
                     "--dexpreopt-config", str(self.dexpreopt_config),
                     "--image-tree", str(self.image), "--signing-keys", str(self.keys), "--java", str(self.java),
                     "--output", str(output), *extra]
        printed = io.StringIO()
        with contextlib.redirect_stdout(printed):
            self.builder.main(arguments)
        return printed.getvalue()

    def refused(self, message: str) -> None:
        with self.assertRaisesRegex(SystemExit, message):
            self.build(self.directory / "refused")
        self.assertFalse((self.directory / "refused").exists())

    def test_the_seeds_are_built_as_the_contract_lays_them_out(self) -> None:
        output = self.directory / "seeds"
        self.build(output)
        listed = revalidate(document_of(output))
        seeds.check_files(output, listed, Refused)
        self.assertEqual([seed["name"] for seed in listed], ["org.example.browser", "org.example.checker", "ksud"])
        notices = seeds.validate_notices(json.loads((output / "notices.json").read_text()), listed, Refused)
        self.assertEqual([(n["title"], n["license"], n["text"], n.get("source")) for n in notices], [
            ("Browser", "Apache-2.0", seeds_fixture.APACHE, None),
            ("Checker", "Apache-2.0", seeds_fixture.APACHE, None),
            ("ksud", "GPL-3.0-or-later", seeds_fixture.GPL, "the pinned commit")])
        browser = {entry["path"]: entry for entry in listed[0]["entries"]}
        package = seeds.package_directory("org.example.browser")
        # The arm64 libraries the package manager extracts, and nothing else.
        self.assertEqual(sorted(path for path in browser if "/lib/" in path or path.endswith("/lib")), [
            f"{package}/lib", f"{package}/lib/arm64", f"{package}/lib/arm64/libweb.so"])
        self.assertEqual(browser[f"{package}/oat/arm64/base.odex"]["label"], "u:object_r:dalvikcache_data_file:s0")
        self.assertEqual(browser[f"{package}/base.apk"]["label"], "u:object_r:apk_data_file:s0")
        self.assertEqual((output / "files" / package / "base.apk").read_bytes(),
                         (self.sources / "Browser.apk").read_bytes())
        ksud = listed[2]
        self.assertEqual((ksud["entries"][0]["mode"], ksud["entries"][0]["uid"], ksud["entries"][0]["label"]),
                         ("0755", 0, "u:object_r:adb_data_file:s0"))
        # The condition the sources name, and none where they name none.
        self.assertEqual([seeds.condition(seed) for seed in listed], [None, None, "root"])
        self.assertEqual((ksud["parents"][0]["mode"], ksud["parents"][0]["label"]),
                         ("0700", "u:object_r:adb_data_file:s0"))
        calls = [json.loads(line) for line in self.log.read_text().splitlines()]
        # Only the application signed with the release key is signed, with that key.
        signings = [call for call in calls if call[0] == "java" and call[call.index("-jar") + 1].endswith("signapk.jar")]
        self.assertEqual(len(signings), 1)
        keys = self.keys.resolve()
        self.assertEqual(signings[0][-4:-2], [f"{keys}/releasekey.x509.pem", f"{keys}/releasekey.pk8"])
        self.assertIn("--min-sdk-version", signings[0])
        checker = seeds.package_directory("org.example.checker")
        self.assertTrue((output / "files" / checker / "base.apk").read_bytes().endswith(b"signed"))
        # dex2oat runs Soong's flags without a profile, speed, at the final path,
        # with the class loader context of the image's libraries.
        compiles = {next(a.split("=", 1)[1] for a in call if a.startswith("--dex-location=")): call
                    for call in calls if call[0] == "dex2oat"}
        compile_ = compiles[seeds.dex_location("org.example.browser")]
        self.assertIn("--compiler-filter=speed", compile_)
        self.assertIn("--compilation-reason=install", compile_)
        self.assertIn("--stored-class-loader-context=PCL[]{PCL[/system/framework/libopt.jar]}", compile_)
        self.assertFalse(any(a.startswith(("--profile-file=", "--app-image-file=")) for a in compile_))
        self.assertIn("-Xtarget-sdk-version:36", compile_)
        self.assertIn("--instruction-set-variant=generic", compile_)
        self.assertNotIn("--instruction-set-variant=cortex-a53", compile_)

    def test_the_output_is_a_function_of_the_inputs(self) -> None:
        self.build(self.directory / "one")
        self.build(self.directory / "two", "--jobs", "1")
        for path in sorted((self.directory / "one").rglob("*")):
            twin = self.directory / "two" / path.relative_to(self.directory / "one")
            self.assertTrue(twin.exists(), path)
            if path.is_file():
                self.assertEqual(path.read_bytes(), twin.read_bytes(), path)
        self.assertEqual(len(list((self.directory / "one").rglob("*"))),
                         len(list((self.directory / "two").rglob("*"))))

    def test_what_the_builder_refuses(self) -> None:
        (self.directory / "exists").mkdir()
        with self.assertRaisesRegex(SystemExit, "output exists"):
            self.build(self.directory / "exists")
        # A package whose native code is only 32-bit would run 32-bit.
        (self.sources / "Browser.apk").write_bytes(seeds_fixture.apk(
            1, {"armeabi-v7a": ["libweb.so"]}, manifest=manifest_text("org.example.browser")))
        self.refused("would run 32-bit")
        # An APK of another package than the seed's name.
        (self.sources / "Browser.apk").write_bytes(seeds_fixture.apk(1, manifest=manifest_text("org.other")))
        self.refused("names an APK of the package org.other")
        # Compressed libraries an APK does not extract cannot be loaded.
        (self.sources / "Browser.apk").write_bytes(seeds_fixture.apk(
            1, {"arm64-v8a": ["libweb.so"]}, manifest=manifest_text("org.example.browser", "false")))
        self.refused("keeps lib/arm64-v8a/libweb.so compressed")
        (self.sources / "Browser.apk").write_bytes(seeds_fixture.apk(1, manifest=manifest_text("org.example.browser")))
        # A signature apksigner refuses.
        os.environ["FIXTURE_UNSIGNED"] = "1"
        self.refused("does not verify")
        os.environ.pop("FIXTURE_UNSIGNED")
        # dex2oat compiled against another boot image than the image's.
        (self.image / "PRODUCT/app/Img/oat/arm64/Img.odex").write_bytes(
            seeds_fixture.odex("/product/app/Img/Img.apk", checksums="i;1/0"))
        self.refused("against another boot image")
        (self.image / "PRODUCT/app/Img/oat/arm64/Img.odex").write_bytes(
            seeds_fixture.odex("/product/app/Img/Img.apk"))
        os.environ["FIXTURE_FILTER"] = "verify"
        self.refused("compiled verify, not speed")
        os.environ.pop("FIXTURE_FILTER")
        # A label the image's file_contexts do not give.
        (self.image / "SYSTEM/etc/selinux/plat_file_contexts").write_text("/system(/.*)? u:object_r:system_file:s0\n")
        self.refused("give /data/app no usable label")
        (self.image / "SYSTEM/etc/selinux/plat_file_contexts").write_text(seeds_fixture.FILE_CONTEXTS)
        # A seed the release could not acknowledge, or a copyleft one without its source.
        self.write_sources(**{"ksud": lambda seed: seed.pop("notice")})
        self.refused("not a package or file seed source")
        self.write_sources(**{"ksud": lambda seed: seed["notice"].pop("source")})
        self.refused("names where its source is")
        # A condition the host does not know.
        self.write_sources(**{"ksud": lambda seed: seed.update(condition="sometimes")})
        self.refused("condition 'sometimes', not one of root")
        # A signer the sources do not know, and the release key without the keys.
        self.write_sources(**{"org.example.checker": lambda seed: seed.update(signer="mine")})
        self.refused("signer 'mine'")
        self.write_sources()
        with self.assertRaisesRegex(SystemExit, "pass --signing-keys"):
            with contextlib.redirect_stdout(io.StringIO()):
                self.builder.main(["build", "--sources", str(self.sources / "sources.json"), "--aosp-source",
                                   str(self.aosp), "--dexpreopt-config", str(self.dexpreopt_config),
                                   "--image-tree", str(self.image), "--java", str(self.java),
                                   "--output", str(self.directory / "keyless")])
        self.build(self.directory / "fine")

    def test_verify_checks_built_seeds_against_the_image(self) -> None:
        output = self.directory / "seeds"
        self.build(output)
        with contextlib.redirect_stdout(io.StringIO()):
            self.builder.main(["verify", "--seeds", str(output), "--image-tree", str(self.image)])
        (self.image / "PRODUCT/app/Img/oat/arm64/Img.odex").write_bytes(
            seeds_fixture.odex("/product/app/Img/Img.apk", checksums="i;1/0"))
        with self.assertRaisesRegex(SystemExit, "another boot image"):
            self.builder.main(["verify", "--seeds", str(output), "--image-tree", str(self.image)])


def main() -> None:
    global ROOT, TOOLS
    parser = argparse.ArgumentParser()
    parser.add_argument("--source-root", type=Path, default=ROOT)
    arguments, rest = parser.parse_known_args()
    ROOT = arguments.source_root.resolve()
    TOOLS = ROOT / "android/lineage-24/tools"
    unittest.main(argv=[sys.argv[0], *rest], verbosity=2)


if __name__ == "__main__":
    main()
