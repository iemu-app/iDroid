#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""The AOT extractor's APEX lookup: an APEX is found by its manifest's name,
in the system partition or else in the vendor partition, and its notice is
kept with its files under that name for the licence record.

Scripted images stand in for the real ones: a stand-in fsck.erofs unpacks an
"image" that is a zip archive, and the system disk is the partitions' bytes
one after another, as the release's partition layout describes them.
"""

__import__("sys").dont_write_bytecode = True

import contextlib
import gzip
import hashlib
import io
import json
import pathlib
import sys
import tempfile
import textwrap
import unittest
import zipfile

HERE = pathlib.Path(__file__).resolve()
sys.path.insert(0, str(HERE.parents[3] / "tools" / "aot"))

import extract_image as X  # noqa: E402
import licences as L  # noqa: E402

FAKE_FSCK = textwrap.dedent("""\
    #!/usr/bin/env python3
    import sys, zipfile
    out = next(a.split("=", 1)[1] for a in sys.argv if a.startswith("--extract="))
    zipfile.ZipFile(sys.argv[-1]).extractall(out)
    """)


def manifest(name: str, version: int = 1) -> bytes:
    """An apex_manifest.pb: name (field 1) after a version (field 2)."""
    encoded = name.encode()
    return bytes([0x10, version, 0x0A, len(encoded)]) + encoded


def archive(files: dict[str, bytes]) -> bytes:
    buffer = io.BytesIO()
    with zipfile.ZipFile(buffer, "w") as output:
        for name, data in files.items():
            output.writestr(name, data)
    return buffer.getvalue()


def notice(module: str, files: list[str]) -> bytes:
    """An APEX's assets/NOTICE.html.gz listing `files` under `module`."""
    items = "".join(f'<li id="id{i}"><strong>{module}/{path}</strong>'
                    f'<ul><li><a href="#lic0">{path}</a></li></ul></li>'
                    for i, path in enumerate(files))
    page = (f"<ul>{items}</ul>"
            '<a id="lic0"/><pre class="license-text">Apache 2.0</pre>')
    return gzip.compress(page.encode())


def apex(name: str, files: dict[str, bytes], module: str | None = None
         ) -> bytes:
    return archive({"apex_manifest.pb": manifest(name),
                    "apex_payload.img": archive(files),
                    "assets/NOTICE.html.gz": notice(module or name,
                                                    list(files))})


class ExtractApex(unittest.TestCase):
    def setUp(self) -> None:
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.top = pathlib.Path(self.temporary.name)
        self.fsck = self.top / "fsck.erofs"
        self.fsck.write_text(FAKE_FSCK)
        self.fsck.chmod(0o755)
        self.system_root = self.top / "system-root"
        (self.system_root / "system" / "apex").mkdir(parents=True)
        (self.system_root / "system" / "apex" / "com.android.i18n.apex"
         ).write_bytes(apex("com.android.i18n", {"lib64/libicuuc.so": b"icu"}))
        self.release = self.top / "release"
        (self.release / "guest").mkdir(parents=True)
        self.vendor = archive({
            "apex/com.android.hardware.gatekeeper.nonsecure.apex": apex(
                "com.android.hardware.gatekeeper",
                {"bin/hw/android.hardware.gatekeeper-service.nonsecure":
                 b"gatekeeper"},
                module="com.android.hardware.gatekeeper.nonsecure"),
            "apex/com.android.hardware.power.apex": apex(
                "com.android.hardware.power", {"bin/hw/power": b"power"}),
        })
        self.write_disk({"system": b"s" * 100, "vendor": self.vendor})

    def write_disk(self, partitions: dict[str, bytes]) -> None:
        entries, disk = [], b""
        for name, data in partitions.items():
            entries.append({"name": name, "start_bytes": len(disk),
                            "image_bytes": len(data),
                            "sha256": hashlib.sha256(data).hexdigest()})
            disk += data
        (self.release / "guest" / "system.img").write_bytes(disk)
        (self.release / "guest" / "partition-layout.json").write_text(
            json.dumps({"system_disk": {"partitions": entries}}))

    def extract(self, name: str, out: pathlib.Path) -> tuple[int, str]:
        errors = io.StringIO()
        with contextlib.redirect_stderr(errors):
            status = X.main(["--release", str(self.release),
                             "--fsck-erofs", str(self.fsck),
                             "--apex", name,
                             "--system-root", str(self.system_root),
                             "--out", str(out)])
        return status, errors.getvalue()

    def test_manifest_name_skips_other_fields(self) -> None:
        self.assertEqual(X.manifest_name(manifest("com.example")),
                         "com.example")
        self.assertIsNone(X.manifest_name(bytes([0x10, 0x05])))

    def test_system_apex_is_found_by_its_manifest(self) -> None:
        out = self.top / "i18n"
        self.assertEqual(self.extract("com.android.i18n", out), (0, ""))
        self.assertEqual((out / "root" / "lib64" / "libicuuc.so").read_bytes(),
                         b"icu")
        self.assertEqual(json.loads((out / "identity.json").read_text())
                         ["apex"], "com.android.i18n")

    def test_vendor_apex_is_found_by_its_manifest_not_its_file_name(
            self) -> None:
        out = self.top / "gatekeeper"
        self.assertEqual(self.extract("com.android.hardware.gatekeeper", out),
                         (0, ""))
        self.assertEqual(
            (out / "root" / "bin" / "hw" /
             "android.hardware.gatekeeper-service.nonsecure").read_bytes(),
            b"gatekeeper")
        self.assertEqual(sorted(p.name for p in out.iterdir()),
                         ["NOTICE.html.gz", "identity.json", "root"])
        identity = json.loads((out / "identity.json").read_text())
        self.assertEqual(identity["partition"], "vendor")
        self.assertEqual(identity["partition_sha256"],
                         hashlib.sha256(self.vendor).hexdigest())
        # Unchanged, it is current and not unpacked again.
        (out / "root" / "marker").write_text("kept")
        self.assertEqual(self.extract("com.android.hardware.gatekeeper", out),
                         (0, ""))
        self.assertTrue((out / "root" / "marker").exists())

    def test_vendor_apex_notice_names_its_files_where_they_are_mounted(
            self) -> None:
        out = self.top / "gatekeeper"
        self.assertEqual(self.extract("com.android.hardware.gatekeeper", out),
                         (0, ""))
        library = ("/apex/com.android.hardware.gatekeeper/bin/hw/"
                   "android.hardware.gatekeeper-service.nonsecure")
        (record,) = L.record(self.system_root, {
            "/apex/com.android.hardware.gatekeeper": out / "root"}, [library])
        self.assertEqual(record["path"], library)
        self.assertEqual(record["notices"][0]["text"], "Apache 2.0")

    def test_missing_apex_is_refused(self) -> None:
        status, errors = self.extract("com.android.missing", self.top / "m")
        self.assertEqual(status, 1)
        self.assertIn("0 APEXes named com.android.missing", errors)

    def test_changed_vendor_partition_is_refused(self) -> None:
        layout_path = self.release / "guest" / "partition-layout.json"
        layout = json.loads(layout_path.read_text())
        layout["system_disk"]["partitions"][1]["sha256"] = "00" * 32
        layout_path.write_text(json.dumps(layout))
        status, errors = self.extract("com.android.hardware.gatekeeper",
                                      self.top / "g")
        self.assertEqual(status, 1)
        self.assertIn("does not match the digest", errors)


if __name__ == "__main__":
    unittest.main()
