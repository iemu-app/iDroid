# SPDX-License-Identifier: GPL-2.0-or-later
"""Synthetic seeds shared by the Android tooling tests.

odex() writes the smallest file the seed checks read as an OAT file: an ELF64
whose dynamic symbol `oatdata` names an OAT header with an instruction set, a
dex count, a key-value store and the dex locations. apk() writes a zip with dex
files and native libraries and, when given a certificate, an APK signing block
with a v2 signature naming it. seeds_directory() writes a release's seeds/
(seeds.json, notices.json and files/) for a browser, the KernelSU manager and the
ksud file seed, the last two placed only at a start with Root on, labelled from
FILE_CONTEXTS, as the builder lays them out.
"""

from __future__ import annotations

__import__("sys").dont_write_bytecode = True

import io
import json
import struct
import sys
import zipfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / "android/lineage-24/tools"))

import seeds  # noqa: E402

# The /data rules of the image's plat_file_contexts that the seeds meet.
FILE_CONTEXTS = """\
/data(/.*)?                 u:object_r:system_data_file:s0
/data/adb(/.*)?             u:object_r:adb_data_file:s0
/data/app(/.*)?             u:object_r:apk_data_file:s0
/data/app/[^/]+/oat(/.*)?   u:object_r:dalvikcache_data_file:s0
/data/app/[^/]+/[^/]+/oat(/.*)?   u:object_r:dalvikcache_data_file:s0
"""
CHECKSUMS = "i;14/b2d7dfc7:i;38/94a10e5a"
CERTIFICATE = b"\x30\x82fixture certificate DER"
KSUD = b"\x7fELF" + b"\x02\x01\x01" + b"\0" * 9 + b"ksud"
APACHE = "Apache License\nVersion 2.0, January 2004\n\nThe fixture's license text.\n"
GPL = "GNU GENERAL PUBLIC LICENSE\nVersion 3, 29 June 2007\n\nThe fixture's license text.\n"
SOURCE = "the fixture's source at its pinned commit"
# The official KernelSU manager's package.
MANAGER = "me.weishu.kernelsu"


def notice(name: str) -> dict:
    """What the fixture acknowledges a seed by: the manager and ksud GPL, the rest Apache."""
    if name in (MANAGER, "ksud"):
        return {"name": name, "title": f"{name} title", "copyright": "The fixture contributors",
                "license": "GPL-3.0-or-later", "text": GPL, "source": SOURCE}
    return {"name": name, "title": f"{name} title", "copyright": "The fixture contributors",
            "license": "Apache-2.0", "text": APACHE}


def odex(location: str, dex_count: int = 1, compiler_filter: str = "speed", isa: int = seeds.OAT_ISA_ARM64,
         checksums: str = CHECKSUMS) -> bytes:
    """An OAT file of `dex_count` dex files compiled for `location`."""
    store = b"".join(key + b"\0" + value.encode() + b"\0" for key, value in (
        (b"bootclasspath-checksums", checksums), (b"classpath", "PCL[]"),
        (b"compilation-reason", "install"), (b"compiler-filter", compiler_filter)))
    names = [location] + [f"{location}!classes{index}.dex" for index in range(2, dex_count + 1)]
    records = b"".join(struct.pack("<I", len(name)) + name.encode() + b"\0" * 8 for name in names)
    header_size = 8 + 20 + 8 + 4 + len(store)
    header = (seeds.OAT_MAGIC + b"259\0" + struct.pack("<IIIII", 0, isa, 0, dex_count, header_size)
              + b"\0" * 8 + struct.pack("<I", len(store)) + store)
    assert len(header) == header_size
    oat = header + records
    # ELF: header, one program header, the OAT data, .dynstr, .dynsym, section headers.
    oatdata = 0x1000
    dynstr = b"\0oatdata\0"
    dynstr_at = oatdata + len(oat)
    dynsym_at = (dynstr_at + len(dynstr) + 7) & ~7
    dynsym = b"\0" * 24 + struct.pack("<IBBHQQ", 1, 0x11, 0, 1, oatdata, len(oat))
    sections_at = dynsym_at + len(dynsym)
    sections = b"\0" * 64
    sections += struct.pack("<IIQQQQIIQQ", 0, 3, 0, 0, dynstr_at, len(dynstr), 0, 0, 1, 0)
    sections += struct.pack("<IIQQQQIIQQ", 0, seeds.SHT_DYNSYM, 0, 0, dynsym_at, len(dynsym), 1, 1, 8, 24)
    elf = bytearray(sections_at + len(sections))
    elf[0:16] = b"\x7fELF\x02\x01\x01" + b"\0" * 9
    struct.pack_into("<HHIQQQIHHHHHH", elf, 16, 3, 0xB7, 1, 0, 64, sections_at, 0, 64, 56, 1, 64, 3, 0)
    struct.pack_into("<IIQQQQQQ", elf, 64, seeds.PT_LOAD, 5, 0, 0, 0, len(elf), len(elf), 0x1000)
    elf[oatdata:oatdata + len(oat)] = oat
    elf[dynstr_at:dynstr_at + len(dynstr)] = dynstr
    elf[dynsym_at:dynsym_at + len(dynsym)] = dynsym
    elf[sections_at:] = sections
    return bytes(elf)


def _prefixed(data: bytes) -> bytes:
    return struct.pack("<I", len(data)) + data


def signing_block(certificate: bytes) -> bytes:
    """An APK signing block whose v2 signature's first signer has `certificate`."""
    signed = _prefixed(b"") + _prefixed(_prefixed(certificate)) + _prefixed(b"")
    signer = _prefixed(signed) + _prefixed(b"") + _prefixed(b"")
    value = _prefixed(_prefixed(signer))
    pair = struct.pack("<QI", 4 + len(value), seeds.APK_SIGNATURE_SCHEME_V2) + value
    size = len(pair) + 8 + 16
    return struct.pack("<Q", size) + pair + struct.pack("<Q", size) + seeds.APK_SIGNING_BLOCK_MAGIC


def apk(dex_count: int = 1, libraries: dict[str, list[str]] | None = None, certificate: bytes | None = None,
        manifest: str = "") -> bytes:
    """An APK: dex files, libraries by ABI, a manifest text the fake aapt2 prints,
    and a v2 signing block naming `certificate`."""
    buffer = io.BytesIO()
    with zipfile.ZipFile(buffer, "w") as archive:
        archive.writestr("manifest.txt", manifest)
        for index in range(dex_count):
            archive.writestr(f"classes{index + 1 if index else ''}.dex", f"dex {index}")
        for abi, names in (libraries or {}).items():
            for name in names:
                # Compressed, as an APK that extracts its libraries keeps them.
                archive.writestr(f"lib/{abi}/{name}", b"\x7fELF" + f"{abi}/{name}".encode(),
                                 compress_type=zipfile.ZIP_DEFLATED)
    data = buffer.getvalue()
    if certificate is None:
        return data
    end = data.rfind(b"PK\x05\x06")
    central = struct.unpack_from("<I", data, end + 16)[0]
    block = signing_block(certificate)
    patched = bytearray(data[:central] + block + data[central:])
    struct.pack_into("<I", patched, end + len(block) + 16, central + len(block))
    return bytes(patched)


def package_seed(files: Path, name: str, apk_bytes: bytes, libraries: dict[str, bytes], dex_count: int,
                 contexts: seeds.FileContexts, condition: str | None = None) -> dict:
    """Write a package seed's files and return its seeds.json entry, with
    `condition` when it has one."""
    directory = files / seeds.package_directory(name)
    directory.mkdir(parents=True)
    (directory / seeds.APK).write_bytes(apk_bytes)
    for library, data in libraries.items():
        (directory / "lib/arm64").mkdir(parents=True, exist_ok=True)
        (directory / "lib/arm64" / library).write_bytes(data)
    if dex_count:
        (directory / "oat/arm64").mkdir(parents=True)
        (directory / "oat/arm64/base.odex").write_bytes(odex(seeds.dex_location(name), dex_count))
        (directory / "oat/arm64/base.vdex").write_bytes(b"vdex")
    unit = seeds.package_unit(name)
    entries = []
    for path in sorted([unit] + [p.relative_to(files).as_posix() for p in (files / unit).rglob("*")]):
        kind, mode = seeds.PACKAGE_ATTRIBUTES[seeds._package_role({"name": name}, path)]
        entries.append(entry(files, path, kind, mode, seeds.SYSTEM_ID, seeds.SYSTEM_ID, contexts))
    parent = {"path": seeds.APP_DIRECTORY, **seeds.APP_PARENT,
              "label": seeds.label(contexts, seeds.APP_DIRECTORY, seeds.entry_kind({"type": "directory"}),
                                   ValueError)}
    seed = {"name": name, "kind": "package", "path": unit, "parents": [parent], "entries": entries}
    if condition is not None:
        seed["condition"] = condition
    seed["version"] = seeds.seed_version(seed)
    return seed


def entry(files: Path, path: str, kind: str, mode: str, uid: int, gid: int, contexts: seeds.FileContexts) -> dict:
    value = {"path": path, "type": kind, "mode": mode, "uid": uid, "gid": gid,
             "label": seeds.label(contexts, path, seeds.entry_kind({"type": kind}), ValueError)}
    if kind == "file":
        value["size"] = (files / path).stat().st_size
        value["sha256"] = seeds.sha256_file(files / path)
    return value


def ksud_seed(files: Path, contexts: seeds.FileContexts, data: bytes = KSUD,
              condition: str | None = seeds.ROOT_CONDITION) -> dict:
    (files / "adb").mkdir(parents=True, exist_ok=True)
    (files / "adb/ksud").write_bytes(data)
    parent = entry(files, "adb", "directory", "0700", 0, 0, contexts)
    seed = {"name": "ksud", "kind": "file", "path": "adb/ksud", "parents": [parent],
            "entries": [entry(files, "adb/ksud", "file", "0755", 0, 0, contexts)]}
    if condition is not None:
        seed["condition"] = condition
    seed["version"] = seeds.seed_version(seed)
    return seed


def seeds_directory(directory: Path, *, manager_certificate: bytes | None = CERTIFICATE,
                    with_ksud: bool = True, condition: str | None = seeds.ROOT_CONDITION) -> Path:
    """A release's seeds/: a browser, the KernelSU manager signed with
    `manager_certificate` and, `with_ksud`, the ksud file seed, the last two
    with `condition`."""
    contexts = seeds.FileContexts([FILE_CONTEXTS], ValueError)
    files = directory / "files"
    files.mkdir(parents=True)
    listed = [
        package_seed(files, "org.example.browser", apk(2, {"arm64-v8a": ["libweb.so"]}),
                     {"libweb.so": b"\x7fELF browser"}, 2, contexts),
        package_seed(files, MANAGER, apk(1, certificate=manager_certificate), {}, 1, contexts, condition),
    ]
    if with_ksud:
        listed.append(ksud_seed(files, contexts, condition=condition))
    (directory / "seeds.json").write_bytes(seeds.render({"format": seeds.FORMAT, "seeds": listed}))
    (directory / "notices.json").write_bytes(seeds.render_notices([notice(seed["name"]) for seed in listed]))
    return directory


def record(directory: Path) -> dict:
    """The release manifest's seeds record of a seeds/ directory."""
    return {"manifest_sha256": seeds.sha256_file(directory / "seeds.json"),
            "notices_sha256": seeds.sha256_file(directory / "notices.json")}


def rewrite(directory: Path, change) -> None:
    """Apply `change` to seeds.json's document, recomputing nothing."""
    document = json.loads((directory / "seeds.json").read_text())
    change(document)
    (directory / "seeds.json").write_text(json.dumps(document, indent=2, sort_keys=True) + "\n")
