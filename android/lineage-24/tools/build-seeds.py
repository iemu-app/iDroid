#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Build and verify a release's seeds (docs/android-seeds.md).

The publish step (publish-release.py) runs `build` on the x86_64 builder after
it signs the target files: from the product's seed sources, it writes the new
directory that becomes the release's `seeds/`. The sources are a JSON document
the product's fork writes into the Android workspace
(vendor/idroid/seeds/sources.json, made from the fork's config/seeds.toml):
each package seed names its APK and its signer, each file seed its file, its
guest path and its attributes, and a seed may name its condition, which the
manifest carries. An APK is a file beside the document or the output of a Soong
module of the document's directory, which build-aosp.sh builds without
installing it.

For each package seed the tool
  * signs the APK with the release key (signer "release", the key the target
    files' signer gives an application of the build's default certificate) or
    keeps the signature it ships with (signer "presigned"), and checks it with
    apksigner;
  * checks that the APK names the seed's package and runs in arm64: a package
    whose native code is only 32-bit, or has no arm64 libraries, is refused;
  * extracts its arm64 libraries when the APK extracts them, as the package
    manager's native library helper does (lib/arm64-v8a/lib*.so);
  * compiles its dex code with the host dex2oat, as precompile-first-boot-apps.py
    does for the image: Soong's own flags for an application of the product,
    the boot image Soong built (which must be the image's: the odex's boot class
    path checksums are compared with an odex of the image), the class loader
    context ART Service builds on the device from the shared libraries of the
    image, the filter `speed`, and the dex location at the seed's final path in
    /data/app.
Every entry takes the owner and mode of the layout (seeds.py) and the label the
image's file_contexts give it. Every seed's source names what the release
acknowledges it by (its name for people, copyright holders, SPDX license, the
file of its license text and, for a copyleft license, where its source is),
which goes into seeds/notices.json. The image is a target-files tree (--image-tree,
the publish step's signed one) or a release's own system disk (--release, its
partitions unpacked with an fsck.erofs that decodes Zstandard). The output is
a function of its inputs: the files are copies, extractions, dex2oat's
deterministic output and the signer's deterministic signature, and seeds.json
is written with sorted keys.

`verify` checks a built seeds directory against itself (structure, versions,
files) and, with an image, the labels and the odex files' boot class path.
"""

from __future__ import annotations

__import__("sys").dont_write_bytecode = True

import argparse
import concurrent.futures
import importlib.util
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import zipfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

import seeds  # noqa: E402

TOOLS = Path(__file__).resolve().parent
SOURCES_FORMAT = 1
SOURCE_PACKAGE_KEYS = {"name", "kind", "apk", "signer", "notice"}
SOURCE_FILE_KEYS = {"name", "kind", "path", "file", "mode", "uid", "gid", "parents", "notice"}
SOURCE_PARENT_KEYS = {"path", "mode", "uid", "gid"}
SOURCE_OPTIONAL_KEYS = {seeds.CONDITION_KEY}
SIGNERS = ("presigned", "release")
RELEASE_KEY = "releasekey"
COMPILATION_REASON = "install"
PARTITIONS = ("system", "system_ext", "product", "vendor", "odm")
# The application odex files of the image whose boot class path checksums a
# seed's odex must share, looked for in this order.
IMAGE_ODEX_GLOBS = ("SYSTEM_EXT/priv-app/*/oat/arm64/*.odex", "PRODUCT/app/*/oat/arm64/*.odex",
                    "SYSTEM/app/*/oat/arm64/*.odex", "SYSTEM/priv-app/*/oat/arm64/*.odex")
# Soong's own application flags carry a profile and an app image only for an
# application with a profile; a seed has neither.
PROFILE_FLAGS = ("--profile-file=", "--app-image-file=", "--image-format=", "--resolve-startup-const-strings=")


class SeedError(Exception):
    pass


def fail(message: str) -> None:
    raise SystemExit(f"build-seeds: {message}")


def load_precompile():
    """precompile-first-boot-apps.py, whose dex2oat rules a seed shares."""
    path = TOOLS / "precompile-first-boot-apps.py"
    spec = importlib.util.spec_from_file_location("precompile_first_boot_apps", path)
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    return module


precompile = load_precompile()


def run(command: list[str], **kwargs) -> subprocess.CompletedProcess:
    return subprocess.run(command, stdin=subprocess.DEVNULL, capture_output=True, text=True, **kwargs)


# --------------------------------------------------------------------------
# Sources.
# --------------------------------------------------------------------------

def read_sources(path: Path) -> list[dict]:
    document = seeds.parse_document(path.read_bytes(), SeedError)
    if set(document) != {"format", "seeds"} or document["format"] != SOURCES_FORMAT:
        raise SeedError(f"{path} is not seed sources of format {SOURCES_FORMAT}")
    sources = document["seeds"]
    if not isinstance(sources, list):
        raise SeedError(f"{path}: seeds is not an array")
    names = set()
    for index, source in enumerate(sources):
        if not isinstance(source, dict):
            raise SeedError(f"{path}: seed {index} is not an object")
        kind = source.get("kind")
        keys = SOURCE_PACKAGE_KEYS if kind == "package" else SOURCE_FILE_KEYS if kind == "file" else None
        if keys is None or not keys <= set(source) <= keys | SOURCE_OPTIONAL_KEYS:
            raise SeedError(f"{path}: seed {index} is not a package or file seed source")
        name = source["name"]
        if not isinstance(name, str) or seeds.NAME_RE.fullmatch(name) is None or name in names:
            raise SeedError(f"{path}: seed {index} has no name of its own")
        names.add(name)
        condition = source.get(seeds.CONDITION_KEY)
        if seeds.CONDITION_KEY in source and (not isinstance(condition, str) or condition not in seeds.CONDITIONS):
            raise SeedError(f"{path}: {name} has the condition {condition!r}, not one of "
                            f"{', '.join(seeds.CONDITIONS)}")
        if kind == "package":
            if source["signer"] not in SIGNERS:
                raise SeedError(f"{path}: {name} has the signer {source['signer']!r}, not one of {SIGNERS}")
            if seeds.PACKAGE_RE.fullmatch(name) is None:
                raise SeedError(f"{path}: {name} is a package seed whose name is not a package name")
        else:
            seeds._safe_path(source["path"], f"{path}: {name} path", SeedError)
            if not isinstance(source["mode"], str) or seeds.MODE_RE.fullmatch(source["mode"]) is None:
                raise SeedError(f"{path}: {name} mode is not four octal digits")
            for key in ("uid", "gid"):
                seeds._integer(source[key], f"{path}: {name} {key}", SeedError)
            parents = source["parents"]
            if not isinstance(parents, list) or [p.get("path") if isinstance(p, dict) else None
                                                 for p in parents] != seeds._ancestors(source["path"]):
                raise SeedError(f"{path}: {name} parents are not the directories above its path, outermost first")
            for parent in parents:
                if set(parent) != SOURCE_PARENT_KEYS or seeds.MODE_RE.fullmatch(str(parent["mode"])) is None:
                    raise SeedError(f"{path}: {name} parent {parent.get('path')} is not path, mode, uid and gid")
    return sources


def seed_notice(source: dict, sources: Path) -> dict:
    """What the release acknowledges a seed by, its license text read from the file
    its source names."""
    notice = source["notice"]
    keys = {"title", "copyright", "license", "text"}
    if not isinstance(notice, dict) or not keys <= set(notice) <= keys | {"source"}:
        raise SeedError(f"the seed {source['name']} names no notice of title, copyright, license and text")
    path = source_file(notice["text"], sources, None, "")
    try:
        text = path.read_text(encoding="utf-8")
    except UnicodeError as failure:
        raise SeedError(f"the license text of {source['name']} is not UTF-8: {failure}") from failure
    return {"name": source["name"], **{key: value for key, value in notice.items() if key != "text"}, "text": text}


def source_file(value: object, sources: Path, aosp: Path | None, out_dir: str) -> Path:
    """A source's file: beside the document, or a Soong module's output in its directory."""
    if isinstance(value, str):
        seeds._safe_path(value, "a seed source's file", SeedError)
        path = sources.parent / value
    elif isinstance(value, dict) and set(value) == {"module", "file"}:
        if aosp is None:
            raise SeedError("a seed built by a Soong module needs --aosp-source")
        directory = sources.parent.resolve().relative_to(aosp.resolve())
        path = aosp / out_dir / "soong/.intermediates" / directory / value["module"] / "gen" / value["file"]
    else:
        raise SeedError(f"a seed source's file is neither a path nor a module output: {value!r}")
    if path.is_symlink() or not path.is_file():
        raise SeedError(f"a seed's source file is missing or not a regular file: {path}")
    return path


# --------------------------------------------------------------------------
# The image.
# --------------------------------------------------------------------------

class Image:
    """The image's files in the target-files layout (SYSTEM/, PRODUCT/, ...)."""

    def __init__(self, root: Path) -> None:
        self.layout = precompile.Layout(root, "target-files")
        self.root = root

    def read(self, guest: str) -> bytes | None:
        path = self.layout.host_path(guest)
        return path.read_bytes() if path.is_file() else None

    def file_contexts(self) -> seeds.FileContexts:
        texts = []
        for guest in seeds.FILE_CONTEXTS:
            data = self.read(guest)
            if data is None:
                if guest == seeds.FILE_CONTEXTS[0]:
                    raise SeedError(f"the image has no {guest}")
                continue
            texts.append(data.decode("utf-8"))
        return seeds.FileContexts(texts, SeedError)

    def boot_checksums(self) -> str:
        """The boot class path checksums an application odex of the image records."""
        for pattern in IMAGE_ODEX_GLOBS:
            for odex in sorted(self.root.glob(pattern)):
                keys = seeds.odex_summary(odex.read_bytes(), SeedError)["keys"]
                if keys.get("bootclasspath-checksums"):
                    return keys["bootclasspath-checksums"]
        raise SeedError("the image has no application odex that records its boot class path checksums")


def unpack_release(release: Path, fsck: Path, scratch: Path) -> Path:
    """A release's read-only partitions, unpacked into the target-files layout."""
    layout = json.loads((release / "guest/partition-layout.json").read_text(encoding="utf-8"))
    tree = scratch / "image"
    tree.mkdir()
    with open(release / "guest/system.img", "rb") as disk:
        for partition in layout["system_disk"]["partitions"]:
            name = partition["name"]
            if name not in PARTITIONS:
                continue
            image = scratch / f"{name}.erofs"
            disk.seek(partition["start_bytes"])
            remaining = partition["image_bytes"]
            digest = __import__("hashlib").sha256()
            with open(image, "wb") as sink:
                while remaining:
                    chunk = disk.read(min(remaining, 8 << 20))
                    if not chunk:
                        raise SeedError(f"short read of the {name} partition")
                    digest.update(chunk)
                    sink.write(chunk)
                    remaining -= len(chunk)
            if digest.hexdigest() != partition["sha256"]:
                raise SeedError(f"the {name} partition does not match the digest its layout records")
            unpacked = scratch / f"{name}.root"
            result = run([str(fsck), f"--extract={unpacked}", "--overwrite", str(image)])
            image.unlink()
            if result.returncode != 0:
                raise SeedError(f"fsck.erofs cannot unpack {name}: {result.stderr.strip()}")
            # The system partition is system-as-root: /system is its system/.
            os.rename(unpacked / "system" if name == "system" else unpacked, tree / name.upper())
    return tree


# --------------------------------------------------------------------------
# One package seed.
# --------------------------------------------------------------------------

def manifest_facts(tools, apk: Path) -> dict:
    """The package, minimum and target SDK, libraries and native-library choice of an APK's manifest."""
    result = run([str(tools.bin / "aapt2"), "dump", "xmltree", "--file", "AndroidManifest.xml", str(apk)])
    if result.returncode != 0:
        raise SeedError(f"aapt2 cannot read {apk.name}: {result.stderr.strip()}")
    text = result.stdout
    target, required, optional = precompile.parse_xmltree(text)
    package = re.search(r'^\s*A: package="([^"]+)"', text, re.MULTILINE)
    minimum = re.search(r"minSdkVersion\(0x[0-9a-f]+\)=(?:\(type 0x10\))?(0x[0-9a-f]+|\d+)", text)
    extract = re.search(r"extractNativeLibs\(0x[0-9a-f]+\)=(\S+)", text)
    return {
        "package": package.group(1) if package else None,
        "min_sdk": int(minimum.group(1), 0) if minimum else 1,
        "target_sdk": target or 37,
        "required": required,
        "optional": optional,
        # A manifest without the attribute extracts its libraries.
        "extract": precompile.is_true(extract.group(1)) if extract else True,
    }


def sign(apk: Path, signed: Path, keys: Path, java: Path, host: Path, min_sdk: int) -> None:
    """Sign as the target files' signer does (releasetools common.SignFile)."""
    key = keys / RELEASE_KEY
    result = run([str(java), "-Xmx2048m", f"-Djava.library.path={host / 'lib64'}", "-jar",
                  str(host / "framework/signapk.jar"), "--min-sdk-version", str(min_sdk),
                  f"{key}.x509.pem", f"{key}.pk8", str(apk), str(signed)])
    if result.returncode != 0 or not signed.is_file():
        raise SeedError(f"signapk cannot sign {apk.name}: {result.stderr.strip()[-2000:]}")


def check_signature(apk: Path, java: Path, host: Path, min_sdk: int) -> None:
    result = run([str(java), "-jar", str(host / "framework/apksigner.jar"), "verify",
                  "--min-sdk-version", str(min_sdk), str(apk)])
    if result.returncode != 0:
        raise SeedError(f"{apk.name} does not verify: {(result.stderr or result.stdout).strip()[-2000:]}")


def native_libraries(apk: Path, name: str, extract: bool) -> list[tuple[str, bytes]]:
    """The arm64 libraries the package manager extracts, refusing a package whose native code is 32-bit."""
    abis = precompile.embedded_abis(apk)
    if abis and seeds.ABI not in abis:
        raise SeedError(f"{name} has native code for {', '.join(sorted(abis))} and none for {seeds.ABI}: it "
                        "would run 32-bit, or not at all")
    found: list[tuple[str, bytes]] = []
    with zipfile.ZipFile(apk) as archive:
        for info in archive.infolist():
            prefix = f"lib/{seeds.ABI}/"
            if not info.filename.startswith(prefix) or "/" in info.filename[len(prefix):]:
                continue
            library = info.filename[len(prefix):]
            if seeds.LIBRARY_RE.fullmatch(library) is None:
                continue
            if not extract:
                if info.compress_type != zipfile.ZIP_STORED:
                    raise SeedError(f"{name} keeps {info.filename} compressed and does not extract it")
                continue
            found.append((library, archive.read(info)))
    return sorted(found)


def compile_seed(tools, template: list[str], image: Image, libraries: dict[str, str], name: str,
                 apk: Path, facts: dict, odex: Path) -> None:
    package = precompile.Package(host_apk=apk, device_location=seeds.dex_location(name), partition="data")
    package.target_sdk = facts["target_sdk"]
    # An application of /data/app is not a system application.
    package.uses_libraries, package.uses_optional_libraries = precompile.apply_backward_compatibility(
        facts["target_sdk"], False, facts["required"], facts["optional"])
    host_clc, stored_clc = precompile.contexts(image.layout, libraries, tools.aosp, package)
    command = [token for token in template
               if not token.startswith(precompile.TEMPLATE_DROP_PREFIXES)
               and token not in precompile.TEMPLATE_DROP_FLAGS]
    command[0] = str((tools.bin / "dex2oatd64").relative_to(tools.aosp))
    odex.parent.mkdir(parents=True, exist_ok=True)
    command += [
        f"--dex-file={apk}",
        f"--dex-location={package.device_location}",
        f"--oat-file={odex}",
        f"--class-loader-context={host_clc}",
        f"--stored-class-loader-context={stored_clc}",
        f"--compiler-filter={seeds.COMPILER_FILTER}",
        f"--compilation-reason={COMPILATION_REASON}",
        "--runtime-arg", f"-Xtarget-sdk-version:{facts['target_sdk']}",
    ]
    result = run(command, cwd=tools.aosp)
    if result.returncode != 0 or not odex.is_file() or not odex.with_suffix(".vdex").is_file():
        raise SeedError(f"dex2oat failed for {name}:\n{result.stderr[-2000:]}")


def application_template(tools) -> list[str]:
    """Soong's flags for an application without a profile, as recorded for arm64."""
    for text in tools.recorded(precompile.PRIMARY_ISA, "package.invocation"):
        if (any(token.startswith("--boot-image=") for token in text)
                and any(token.startswith("-Xbootclasspath:") for token in text)
                and not any(token.startswith(PROFILE_FLAGS) for token in text)):
            return text
    raise SeedError("Soong recorded no arm64 dex2oat invocation of an application without a profile")


def build_package(source: dict, context: dict, work: Path, files: Path) -> list[dict]:
    """The entries of one package seed, with its files written under `files`."""
    name = source["name"]
    tools, java, host = context["tools"], context["java"], context["tools"].bin.parent
    apk = source_file(source["apk"], context["sources"], context["aosp"], context["out_dir"])
    facts = manifest_facts(tools, apk)
    if facts["package"] != name:
        raise SeedError(f"the seed {name} names an APK of the package {facts['package']}")
    directory = files / seeds.package_directory(name)
    directory.mkdir(parents=True)
    final = directory / seeds.APK
    if source["signer"] == "release":
        if context["keys"] is None:
            raise SeedError(f"{name} is signed with the release key: pass --signing-keys")
        sign(apk, final, context["keys"], java, host, facts["min_sdk"])
    else:
        shutil.copyfile(apk, final)
    check_signature(final, java, host, facts["min_sdk"])
    for library, data in native_libraries(final, name, facts["extract"]):
        target = directory / "lib" / seeds.ISA / library
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(data)
    if precompile.zip_has_dex(final):
        odex = directory / "oat" / seeds.ISA / seeds.ODEX
        compile_seed(tools, context["template"], context["image"], context["libraries"], name, final, facts, odex)
        summary = seeds.check_odex(odex.read_bytes(), name, seeds.apk_dex_count(final), SeedError)
        if summary["keys"].get("bootclasspath-checksums") != context["boot_checksums"]:
            raise SeedError(f"the odex of {name} was compiled against another boot image than the image's")
    return [entry_of(files, path, *attributes) for path, attributes in package_layout(files, name)]


def package_layout(files: Path, name: str) -> list[tuple[str, tuple[str, str, int, int]]]:
    """Every path of a built package seed with its type, mode and owner."""
    unit = seeds.package_unit(name)
    found = []
    for path in sorted([unit] + [p.relative_to(files).as_posix() for p in (files / unit).rglob("*")]):
        role = seeds._package_role({"name": name}, path)
        if role is None:
            raise SeedError(f"the seed {name} would hold {path}, which its layout has no place for")
        kind, mode = seeds.PACKAGE_ATTRIBUTES[role]
        found.append((path, (kind, mode, seeds.SYSTEM_ID, seeds.SYSTEM_ID)))
    return found


def entry_of(files: Path, path: str, kind: str, mode: str, uid: int, gid: int) -> dict:
    entry = {"path": path, "type": kind, "mode": mode, "uid": uid, "gid": gid, "label": ""}
    if kind == "file":
        host = files / path
        entry["size"] = host.stat().st_size
        entry["sha256"] = seeds.sha256_file(host)
    return entry


def build(args: argparse.Namespace) -> int:
    output = args.output.resolve()
    if output.exists() or output.is_symlink():
        fail(f"output exists: {output}")
    sources_path = args.sources.resolve()
    try:
        sources = read_sources(sources_path)
    except (SeedError, OSError) as error:
        fail(str(error))
    aosp = args.aosp_source.resolve()
    output.parent.mkdir(parents=True, exist_ok=True)
    work = Path(tempfile.mkdtemp(prefix=f".{output.name}.", dir=output.parent))
    try:
        image_root = args.image_tree.resolve() if args.image_tree else unpack_release(
            args.release.resolve(), args.fsck_erofs.resolve(), work)
        image = Image(image_root)
        tools = precompile.Tools(aosp, args.out_dir,
                                 config_flags=precompile.config_isa_flags(args.dexpreopt_config.resolve()))
        if not (tools.bin / "dex2oatd64").is_file():
            raise SeedError(f"missing host tool: {tools.bin / 'dex2oatd64'}")
        context = {
            "tools": tools, "aosp": aosp, "out_dir": args.out_dir, "sources": sources_path,
            "java": args.java or aosp / "prebuilts/jdk/jdk21/linux-x86/bin/java",
            "keys": args.signing_keys.resolve() if args.signing_keys else None,
            "image": image, "libraries": precompile.shared_libraries(image.layout),
            "template": application_template(tools) if any(s["kind"] == "package" for s in sources) else [],
            "boot_checksums": image.boot_checksums() if any(s["kind"] == "package" for s in sources) else None,
        }
        staging = work / "seeds"
        files = staging / "files"
        files.mkdir(parents=True)
        packages = [source for source in sources if source["kind"] == "package"]
        with concurrent.futures.ThreadPoolExecutor(max_workers=max(1, args.jobs)) as pool:
            built = dict(zip([s["name"] for s in packages],
                             pool.map(lambda source: build_package(source, context, work, files), packages)))
        contexts = image.file_contexts()
        document_seeds = []
        for source in sources:
            if source["kind"] == "package":
                entries = built[source["name"]]
                parents = [{"path": seeds.APP_DIRECTORY, **seeds.APP_PARENT, "label": ""}]
                seed = {"name": source["name"], "kind": "package", "path": seeds.package_unit(source["name"]),
                        "parents": parents, "entries": entries}
            else:
                target = files / source["path"]
                target.parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(source_file(source["file"], sources_path, aosp, args.out_dir), target)
                parents = [{"path": p["path"], "type": "directory", "mode": p["mode"], "uid": p["uid"],
                            "gid": p["gid"], "label": ""} for p in source["parents"]]
                seed = {"name": source["name"], "kind": "file", "path": source["path"], "parents": parents,
                        "entries": [entry_of(files, source["path"], "file", source["mode"], source["uid"],
                                             source["gid"])]}
            if seeds.CONDITION_KEY in source:
                seed[seeds.CONDITION_KEY] = source[seeds.CONDITION_KEY]
            for entry in seed["parents"] + seed["entries"]:
                entry["label"] = seeds.label(contexts, entry["path"], seeds.entry_kind(entry), SeedError)
            seed["version"] = seeds.seed_version(seed)
            document_seeds.append(seed)
        document = {"format": seeds.FORMAT, "seeds": document_seeds}
        (staging / "seeds.json").write_bytes(seeds.render(document))
        (staging / "notices.json").write_bytes(seeds.render_notices(
            [seed_notice(source, sources_path) for source in sources]))
        checked = seeds.validate_document(seeds.read_document(staging / "seeds.json", SeedError), SeedError)
        seeds.validate_notices(seeds.read_notices(staging / "notices.json", SeedError), checked, SeedError)
        seeds.check_files(staging, checked, SeedError)
        seeds.check_labels(checked, contexts, SeedError)
        seeds.check_compiled(staging, checked, SeedError)
        os.replace(staging, output)
    except (SeedError, OSError, zipfile.BadZipFile) as error:
        fail(str(error))
    finally:
        shutil.rmtree(work, ignore_errors=True)
    for seed in checked:
        size = sum(entry.get("size", 0) for entry in seed["entries"])
        print(f"seed {seed['name']} {seed['version'][:12]}: {len(seed['entries'])} entries, {size} bytes")
    print(f"built {len(checked)} seeds into {output}")
    return 0


def verify(args: argparse.Namespace) -> int:
    root = args.seeds.resolve()
    work = None
    try:
        checked = seeds.validate_document(seeds.read_document(root / "seeds.json", SeedError), SeedError)
        seeds.validate_notices(seeds.read_notices(root / "notices.json", SeedError), checked, SeedError)
        seeds.check_files(root, checked, SeedError)
        seeds.check_compiled(root, checked, SeedError)
        if args.image_tree or args.release:
            if args.release:
                work = Path(tempfile.mkdtemp(prefix=".verify-seeds."))
            image = Image(args.image_tree.resolve() if args.image_tree else unpack_release(
                args.release.resolve(), args.fsck_erofs.resolve(), work))
            seeds.check_labels(checked, image.file_contexts(), SeedError)
            expected = image.boot_checksums()
            for seed in checked:
                odex = root / "files" / seeds.package_directory(seed["name"]) / "oat" / seeds.ISA / seeds.ODEX
                if seed["kind"] == "package" and odex.is_file() and seeds.odex_summary(
                        odex.read_bytes(), SeedError)["keys"].get("bootclasspath-checksums") != expected:
                    raise SeedError(f"the odex of {seed['name']} was compiled against another boot image")
    except (SeedError, OSError, zipfile.BadZipFile) as error:
        fail(str(error))
    finally:
        if work is not None:
            shutil.rmtree(work, ignore_errors=True)
    print(f"verified {len(checked)} seeds in {root}")
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)
    building = commands.add_parser("build", help="build the seeds of a release")
    checking = commands.add_parser("verify", help="check built seeds")
    for sub in (building, checking):
        image = sub.add_mutually_exclusive_group(required=sub is building)
        image.add_argument("--image-tree", type=Path, help="the image's files in the target-files layout")
        image.add_argument("--release", type=Path, help="a release directory whose system disk is the image")
        sub.add_argument("--fsck-erofs", type=Path, help="an fsck.erofs that decodes Zstandard (with --release)")
    building.add_argument("--sources", type=Path, required=True, help="the product's seed sources (sources.json)")
    building.add_argument("--aosp-source", type=Path, required=True,
                          help="the Android workspace: host tools and Soong's recorded dex2oat flags")
    building.add_argument("--out-dir", default="out")
    building.add_argument("--dexpreopt-config", type=Path, required=True,
                          help="Soong's generated, checked dexpreopt configuration "
                               "(out/soong/dexpreopt-<product>.config): its ISA flags pick the recorded invocation "
                               "the seeds compile with")
    building.add_argument("--signing-keys", type=Path, help="the private key directory (signer release)")
    building.add_argument("--java", type=Path, help="the JDK's java (default: the workspace's prebuilt JDK 21)")
    building.add_argument("--output", type=Path, required=True, help="the new seeds directory")
    building.add_argument("--jobs", type=int, default=4)
    checking.add_argument("--seeds", type=Path, required=True, help="a seeds directory (seeds.json and files/)")
    args = parser.parse_args(argv)
    if args.release is not None and args.fsck_erofs is None:
        parser.error("--release needs --fsck-erofs")
    return build(args) if args.command == "build" else verify(args)


if __name__ == "__main__":
    sys.exit(main())
