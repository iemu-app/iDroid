# SPDX-License-Identifier: GPL-2.0-or-later
"""A release's seeds: the applications and files the host places in /data.

docs/android-seeds.md is the contract. This module owns what every reader of a
release checks of its `seeds/` directory: the format of `seeds/seeds.json`, a
seed's condition and version digest, the layout and the attributes of package
and file seeds, the files under `seeds/files`, the label the image's
file_contexts gives each entry (libselinux's lookup, last match first and exact
paths before patterns), and the dex location a package seed's odex was compiled
for. The seed builder (build-seeds.py), the release verifier (release_common.py),
staging (Andarium/scripts/stage-system-image.py), scripts/check-embedded-artifacts.py
and tools/aot share it, each passing its own error type; the last two run it on
the system Python of Xcode's build phases.
"""

from __future__ import annotations

__import__("sys").dont_write_bytecode = True

import hashlib
import json
import os
import re
import stat
import struct
import zipfile
from pathlib import Path

DIRECTORY = "seeds"
MANIFEST = "seeds/seeds.json"
# What the release acknowledges each seed by: its name for people, copyright
# holders, SPDX license, license text and, for a copyleft license, where its
# source is.
NOTICES = "seeds/notices.json"
FILES = "seeds/files"
FORMAT = 1
MAX_MANIFEST = 4 << 20
# The guest's /data, which every seed path is relative to.
DATA = "/data"

# The users the attributes name (system/core's android_filesystem_config.h).
ROOT_ID = 0
SYSTEM_ID = 1000

DOCUMENT_KEYS = {"format", "seeds"}
SEED_KEYS = {"name", "kind", "path", "version", "parents", "entries"}
# A seed's optional condition: without one the host places it at every start;
# with `root`, only at a start with Root on (or in its safe mode); with
# `development`, only in a host build that places the development seeds (a
# development build of the application, never a public one).
CONDITION_KEY = "condition"
ROOT_CONDITION = "root"
DEVELOPMENT_CONDITION = "development"
CONDITIONS = (ROOT_CONDITION, DEVELOPMENT_CONDITION)
DIRECTORY_KEYS = {"path", "type", "mode", "uid", "gid", "label"}
FILE_KEYS = DIRECTORY_KEYS | {"size", "sha256"}
KINDS = ("package", "file")
TYPES = ("directory", "file")
# A path component; `.` and `..` are refused apart.
COMPONENT_RE = re.compile(r"[A-Za-z0-9._+@=~-]+")
MODE_RE = re.compile(r"0[0-7]{3}")
LABEL_RE = re.compile(r"u:object_r:[a-z][a-z0-9_]*:s0")
SHA256_RE = re.compile(r"[0-9a-f]{64}")
PACKAGE_RE = re.compile(r"[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z][A-Za-z0-9_]*)+")
NAME_RE = re.compile(r"[A-Za-z0-9._-]{1,128}")
# What the host's placement takes of a name (docs/android-seeds.md): a path
# component of at most 255 bytes, and a unit whose own name leaves room for the
# host's temporary names beside it.
MAX_COMPONENT = 255
MAX_UNIT_NAME = 240
MAX_PACKAGE = 128

# A package seed's layout (docs/android-seeds.md, "Package seeds"), as
# PackageManager, its native library helper and ART Service make an install:
# the folders in /data/app, the APK, the arm64 libraries the helper extracts,
# and the artifacts ART Service writes beside the APK. ART Service gives an
# odex the group of the application's shared GID, which the seed cannot know
# before Android adopts it; the files are readable by all, as a public
# application's are.
APP_DIRECTORY = "app"
PACKAGE_PREFIX = "~~idroid-"
PACKAGE_SUFFIX = "-idroid"
ISA = "arm64"
ABI = "arm64-v8a"
APK = "base.apk"
ODEX = "base.odex"
VDEX = "base.vdex"
LIBRARY_RE = re.compile(r"lib[A-Za-z0-9._+-]*\.so")
APP_PARENT = {"type": "directory", "mode": "0771", "uid": SYSTEM_ID, "gid": SYSTEM_ID}
PACKAGE_ATTRIBUTES = {
    "unit": ("directory", "0771"),
    "package": ("directory", "0755"),
    "apk": ("file", "0644"),
    "lib": ("directory", "0755"),
    "library": ("file", "0755"),
    "oat": ("directory", "0751"),
    "artifact": ("file", "0644"),
}
# The compiler filter of a seed's odex.
COMPILER_FILTER = "speed"


def package_unit(package: str) -> str:
    return f"{APP_DIRECTORY}/{PACKAGE_PREFIX}{package}"


def package_directory(package: str) -> str:
    return f"{package_unit(package)}/{package}{PACKAGE_SUFFIX}"


def dex_location(package: str) -> str:
    """The location ART records for a package seed's APK: its final path."""
    return f"{DATA}/{package_directory(package)}/{APK}"


def guest_path(relative: str) -> str:
    return f"{DATA}/{relative}"


def condition(seed: dict) -> str | None:
    """When the host places a seed: None for every start, ROOT_CONDITION for a
    start with Root on, DEVELOPMENT_CONDITION for a development build's start."""
    return seed.get(CONDITION_KEY)


# --------------------------------------------------------------------------
# The document and a seed's version.
# --------------------------------------------------------------------------

def canonical(seed: dict) -> bytes:
    """A seed's canonical JSON form without its version: sorted keys, no spaces."""
    body = {key: value for key, value in seed.items() if key != "version"}
    return json.dumps(body, sort_keys=True, separators=(",", ":"), ensure_ascii=True).encode("ascii")


def seed_version(seed: dict) -> str:
    return hashlib.sha256(canonical(seed)).hexdigest()


def render(document: dict) -> bytes:
    """seeds.json as the builder writes it."""
    return (json.dumps(document, indent=2, sort_keys=True) + "\n").encode("utf-8")


def read_document(path: Path, error) -> dict:
    """seeds.json, read through a regular file that is no link, refusing a key
    repeated in any object."""
    if os.path.islink(path) or not path.is_file():
        raise error(f"{MANIFEST} is missing, a link or not a regular file")
    if path.stat().st_size > MAX_MANIFEST:
        raise error(f"{MANIFEST} is larger than {MAX_MANIFEST} bytes")
    return parse_document(path.read_bytes(), error)


def parse_document(data: bytes, error) -> dict:
    def pairs(items):
        result = {}
        for key, value in items:
            if key in result:
                raise error(f"{MANIFEST} repeats the key {key!r}")
            result[key] = value
        return result

    try:
        value = json.loads(data.decode("utf-8"), object_pairs_hook=pairs)
    except (UnicodeError, ValueError) as failure:
        raise error(f"{MANIFEST} is not JSON: {failure}") from failure
    if not isinstance(value, dict):
        raise error(f"{MANIFEST} is not a JSON object")
    return value


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with open(path, "rb") as stream:
        for block in iter(lambda: stream.read(1 << 22), b""):
            digest.update(block)
    return digest.hexdigest()


# --------------------------------------------------------------------------
# Structure.
# --------------------------------------------------------------------------

def _safe_path(value: object, label: str, error) -> str:
    if not isinstance(value, str) or not value or len(value) > 1024:
        raise error(f"{label} is not a path")
    parts = value.split("/")
    if any(part in ("", ".", "..") or COMPONENT_RE.fullmatch(part) is None for part in parts):
        raise error(f"{label} is not a relative /-separated path without . or .. components: {value!r}")
    if any(len(part.encode()) > MAX_COMPONENT for part in parts):
        raise error(f"{label} has a component longer than {MAX_COMPONENT} bytes")
    return value


def _integer(value: object, label: str, error) -> int:
    if isinstance(value, bool) or not isinstance(value, int) or not 0 <= value < 1 << 32:
        raise error(f"{label} is not an integer ID")
    return value


def _entry(value: object, label: str, error, *, parent: bool = False) -> dict:
    if not isinstance(value, dict):
        raise error(f"{label} is not an object")
    kind = value.get("type")
    if kind not in TYPES or (parent and kind != "directory"):
        raise error(f"{label} has the type {kind!r}")
    keys = FILE_KEYS if kind == "file" else DIRECTORY_KEYS
    if set(value) != keys:
        raise error(f"{label} has the keys {sorted(value)}, not {sorted(keys)}")
    _safe_path(value["path"], f"{label} path", error)
    mode = value["mode"]
    if not isinstance(mode, str) or MODE_RE.fullmatch(mode) is None:
        raise error(f"{label} mode is not four octal digits")
    _integer(value["uid"], f"{label} uid", error)
    _integer(value["gid"], f"{label} gid", error)
    if not isinstance(value["label"], str) or LABEL_RE.fullmatch(value["label"]) is None:
        raise error(f"{label} label is not an SELinux file context")
    if kind == "file":
        size = value["size"]
        if isinstance(size, bool) or not isinstance(size, int) or size < 0:
            raise error(f"{label} size is not a byte count")
        if not isinstance(value["sha256"], str) or SHA256_RE.fullmatch(value["sha256"]) is None:
            raise error(f"{label} sha256 is not 64 lowercase hexadecimal digits")
    return value


def _ancestors(path: str) -> list[str]:
    """The directories above a relative path, outermost first."""
    parts = path.split("/")
    return ["/".join(parts[:index]) for index in range(1, len(parts))]


def _is_at_or_below(path: str, unit: str) -> bool:
    return path == unit or path.startswith(unit + "/")


def _check_attributes(entry: dict, kind: str, mode: str, uid: int, gid: int, label: str, error) -> None:
    if (entry["type"], entry["mode"], entry["uid"], entry["gid"]) != (kind, mode, uid, gid):
        raise error(
            f"{label} {entry['path']} is a {entry['type']} {entry['mode']} {entry['uid']}:{entry['gid']}, "
            f"not a {kind} {mode} {uid}:{gid}")


def _package_role(seed: dict, path: str) -> str | None:
    """What an entry of a package seed is (PACKAGE_ATTRIBUTES), or None."""
    name = seed["name"]
    unit, package = package_unit(name), package_directory(name)
    if path == unit:
        return "unit"
    if path == package:
        return "package"
    if not path.startswith(package + "/"):
        return None
    inner = path[len(package) + 1:]
    if inner == APK:
        return "apk"
    if inner in ("lib", f"lib/{ISA}"):
        return "lib"
    if inner.startswith(f"lib/{ISA}/") and LIBRARY_RE.fullmatch(inner[len(f"lib/{ISA}/"):]):
        return "library"
    if inner in ("oat", f"oat/{ISA}"):
        return "oat"
    if inner in (f"oat/{ISA}/{ODEX}", f"oat/{ISA}/{VDEX}"):
        return "artifact"
    return None


def _check_package(seed: dict, label: str, error) -> None:
    name = seed["name"]
    if len(name) > MAX_PACKAGE or PACKAGE_RE.fullmatch(name) is None:
        raise error(f"{label} is a package seed whose name is not a package name")
    if seed["path"] != package_unit(name):
        raise error(f"{label} unit is {seed['path']}, not {package_unit(name)}")
    if [parent["path"] for parent in seed["parents"]] != [APP_DIRECTORY]:
        raise error(f"{label} parents are not exactly [{APP_DIRECTORY!r}]")
    parent = seed["parents"][0]
    _check_attributes(parent, APP_PARENT["type"], APP_PARENT["mode"], APP_PARENT["uid"], APP_PARENT["gid"],
                      label, error)
    roles: dict[str, list[str]] = {}
    for entry in seed["entries"]:
        role = _package_role(seed, entry["path"])
        if role is None:
            raise error(f"{label} holds {entry['path']}, which is not part of a package seed's layout")
        kind, mode = PACKAGE_ATTRIBUTES[role]
        _check_attributes(entry, kind, mode, SYSTEM_ID, SYSTEM_ID, label, error)
        roles.setdefault(role, []).append(entry["path"])
    for role in ("unit", "package", "apk"):
        if role not in roles:
            raise error(f"{label} has no {role} entry")
    package = package_directory(name)
    if "library" in roles and sorted(roles.get("lib", [])) != [f"{package}/lib", f"{package}/lib/{ISA}"]:
        raise error(f"{label} has libraries outside lib/{ISA}, or without its directories")
    if "library" not in roles and "lib" in roles:
        raise error(f"{label} has a lib directory without libraries")
    artifacts = sorted(roles.get("artifact", []))
    if artifacts and artifacts != [f"{package}/oat/{ISA}/{ODEX}", f"{package}/oat/{ISA}/{VDEX}"]:
        raise error(f"{label} has one of base.odex and base.vdex without the other")
    if bool(artifacts) != bool(roles.get("oat")) or (
            artifacts and sorted(roles["oat"]) != [f"{package}/oat", f"{package}/oat/{ISA}"]):
        raise error(f"{label} has oat directories that do not hold exactly its two artifacts")


def _check_file(seed: dict, label: str, error) -> None:
    if len(seed["entries"]) != 1 or seed["entries"][0]["type"] != "file":
        raise error(f"{label} is a file seed whose entries are not exactly its one file")
    if [parent["path"] for parent in seed["parents"]] != _ancestors(seed["path"]):
        raise error(f"{label} parents are not the directories above its file, outermost first")


def validate_document(document: dict, error) -> list[dict]:
    """Check seeds.json's structure, each seed's layout and version; returns the seeds."""
    if set(document) != DOCUMENT_KEYS:
        raise error(f"{MANIFEST} has the keys {sorted(document)}, not {sorted(DOCUMENT_KEYS)}")
    if document["format"] != FORMAT or isinstance(document["format"], bool):
        raise error(f"{MANIFEST} is not format {FORMAT}")
    seeds = document["seeds"]
    if not isinstance(seeds, list):
        raise error(f"{MANIFEST} seeds is not an array")
    names: set[str] = set()
    units: list[str] = []
    parents: dict[str, dict] = {}
    for index, seed in enumerate(seeds):
        label = f"seed {index}"
        if not isinstance(seed, dict) or not SEED_KEYS <= set(seed) <= SEED_KEYS | {CONDITION_KEY}:
            raise error(f"{label} is not an object with exactly {sorted(SEED_KEYS)} and optionally "
                        f"{CONDITION_KEY!r}")
        name = seed["name"]
        if not isinstance(name, str) or NAME_RE.fullmatch(name) is None:
            raise error(f"{label} has no valid name")
        label = f"seed {name}"
        if name in names:
            raise error(f"{label} is named twice")
        names.add(name)
        if seed["kind"] not in KINDS:
            raise error(f"{label} has the kind {seed['kind']!r}")
        if CONDITION_KEY in seed and (not isinstance(seed[CONDITION_KEY], str)
                                      or seed[CONDITION_KEY] not in CONDITIONS):
            raise error(f"{label} has the condition {seed[CONDITION_KEY]!r}, not one of {', '.join(CONDITIONS)}")
        unit = _safe_path(seed["path"], f"{label} path", error)
        if len(unit.rsplit("/", 1)[-1].encode()) > MAX_UNIT_NAME:
            raise error(f"{label} unit's own name is longer than {MAX_UNIT_NAME} bytes")
        version = seed["version"]
        if not isinstance(version, str) or SHA256_RE.fullmatch(version) is None:
            raise error(f"{label} version is not 64 lowercase hexadecimal digits")
        if not isinstance(seed["parents"], list) or not isinstance(seed["entries"], list) or not seed["entries"]:
            raise error(f"{label} parents or entries are not arrays, or it has no entry")
        for position, parent in enumerate(seed["parents"]):
            _entry(parent, f"{label} parent {position}", error, parent=True)
        if [parent["path"] for parent in seed["parents"]] != _ancestors(unit):
            raise error(f"{label} parents are not every directory above its unit, outermost first")
        paths = []
        for position, entry in enumerate(seed["entries"]):
            _entry(entry, f"{label} entry {position}", error)
            if not _is_at_or_below(entry["path"], unit):
                raise error(f"{label} entry {entry['path']} is not at or below its unit {unit}")
            paths.append(entry["path"])
        if paths[0] != unit:
            raise error(f"{label} first entry is not its unit")
        if len(set(paths)) != len(paths):
            raise error(f"{label} names an entry twice")
        for path in paths:
            for above in _ancestors(path):
                if _is_at_or_below(above, unit) and above not in paths:
                    raise error(f"{label} entry {path} has no entry for its directory {above}")
                if above in paths and next(e for e in seed["entries"] if e["path"] == above)["type"] != "directory":
                    raise error(f"{label} entry {path} lies below a file")
        if paths != sorted(paths):
            raise error(f"{label} entries are not sorted by path")
        if seed_version(seed) != version:
            raise error(f"{label} version is not the digest of its canonical form")
        if seed["kind"] == "package":
            _check_package(seed, label, error)
        else:
            _check_file(seed, label, error)
        for other in units:
            if _is_at_or_below(unit, other) or _is_at_or_below(other, unit):
                raise error(f"{label} unit {unit} overlaps the unit {other} of another seed")
        units.append(unit)
        for parent in seed["parents"]:
            known = parents.setdefault(parent["path"], parent)
            if known != parent:
                raise error(f"{label} gives its parent {parent['path']} other attributes than another seed")
    for path in parents:
        for unit in units:
            if _is_at_or_below(path, unit):
                raise error(f"the parent {path} of a seed lies in the unit {unit} of another")
    return seeds


NOTICE_KEYS = {"name", "title", "copyright", "license", "text"}
NOTICE_OPTIONAL_KEYS = {"source"}
SPDX_RE = re.compile(r"[A-Za-z0-9.+-]+")
COPYLEFT_RE = re.compile(r"(A|L)?GPL-")
MAX_NOTICES = 4 << 20


def notice_text_id(text: str) -> str:
    """A license text's identifier in notices.json: its SHA-256 as UTF-8."""
    return hashlib.sha256(text.encode("utf-8")).hexdigest()


def read_notices(path: Path, error) -> dict:
    if os.path.islink(path) or not path.is_file():
        raise error(f"{NOTICES} is missing, a link or not a regular file")
    if path.stat().st_size > MAX_NOTICES:
        raise error(f"{NOTICES} is larger than {MAX_NOTICES} bytes")
    return parse_document(path.read_bytes(), error)


def validate_notices(document: dict, seed_list: list[dict], error) -> list[dict]:
    """notices.json acknowledges every seed, in the seeds' order, each with its
    license and the text it names; a copyleft license names where its source is.
    Returns the seeds' notices with their texts."""
    if set(document) != {"format", "seeds", "texts"} or document["format"] != FORMAT:
        raise error(f"{NOTICES} is not an object of format {FORMAT} with seeds and texts")
    texts = document["texts"]
    if not isinstance(texts, dict) or any(
            not isinstance(text, str) or not text.strip() or notice_text_id(text) != key
            for key, text in texts.items()):
        raise error(f"{NOTICES} texts are not nonempty texts by their SHA-256")
    notices = document["seeds"]
    if not isinstance(notices, list) or [notice.get("name") if isinstance(notice, dict) else None
                                         for notice in notices] != [seed["name"] for seed in seed_list]:
        raise error(f"{NOTICES} does not acknowledge exactly the seeds, in their order")
    used = set()
    found = []
    for notice in notices:
        label = f"{NOTICES} notice of {notice['name']}"
        if not NOTICE_KEYS <= set(notice) <= NOTICE_KEYS | NOTICE_OPTIONAL_KEYS:
            raise error(f"{label} has the keys {sorted(notice)}")
        for key in ("title", "copyright", "license"):
            if not isinstance(notice[key], str) or not notice[key].strip():
                raise error(f"{label} has no {key}")
        if SPDX_RE.fullmatch(notice["license"]) is None:
            raise error(f"{label} names no SPDX license identifier")
        if notice["text"] not in texts:
            raise error(f"{label} names a text the file does not hold")
        copyleft = COPYLEFT_RE.match(notice["license"]) is not None
        source = notice.get("source")
        if copyleft != (isinstance(source, str) and bool(source.strip())):
            raise error(f"{label}: " + ("a copyleft license names where its source is" if copyleft
                                        else "only a copyleft license names a source"))
        used.add(notice["text"])
        found.append({**notice, "text": texts[notice["text"]]})
    if used != set(texts):
        raise error(f"{NOTICES} holds a text no seed names")
    return found


def render_notices(notices: list[dict]) -> bytes:
    """notices.json for notices whose `text` is the license text itself."""
    texts = {}
    listed = []
    for notice in notices:
        key = notice_text_id(notice["text"])
        texts[key] = notice["text"]
        listed.append({**notice, "text": key})
    return render({"format": FORMAT, "seeds": listed, "texts": texts})


def file_entries(seeds: list[dict]) -> list[dict]:
    """Every regular file the seeds hold, in manifest order."""
    return [entry for seed in seeds for entry in seed["entries"] if entry["type"] == "file"]


def release_paths(seeds: list[dict]) -> list[str]:
    """The release-relative path of each seed file, below seeds/files."""
    return [f"{FILES}/{entry['path']}" for entry in file_entries(seeds)]


def check_files(seeds_root: Path, seeds: list[dict], error, *, hashes: bool = True) -> None:
    """seeds/ holds seeds.json, notices.json and, under files/, exactly the seeds'
    regular files, each its recorded size and SHA-256 (with `hashes`), in real
    directories."""
    expected = {entry["path"]: entry for entry in file_entries(seeds)}
    directories = {"."} | {above for path in expected for above in _ancestors(path)}
    top = sorted(os.listdir(seeds_root))
    wanted = (["files"] if expected else []) + ["notices.json", "seeds.json"]
    if top != wanted:
        raise error(f"{DIRECTORY}/ holds {top}, not {', '.join(wanted)}")
    files_root = seeds_root / "files"
    found_files: set[str] = set()
    found_directories: set[str] = {"."}
    if os.path.lexists(files_root):
        if os.path.islink(files_root) or not files_root.is_dir():
            raise error(f"{FILES} is a link or not a directory")
        for root, names, files in os.walk(files_root, followlinks=False):
            relative = Path(root).relative_to(files_root).as_posix()
            for name in names:
                mode = os.lstat(Path(root) / name).st_mode
                if not stat.S_ISDIR(mode):
                    raise error(f"{FILES}/{relative}/{name} is a link")
                found_directories.add(name if relative == "." else f"{relative}/{name}")
            for name in files:
                path = Path(root) / name
                if not stat.S_ISREG(os.lstat(path).st_mode):
                    raise error(f"{FILES}/{relative}/{name} is not a regular file")
                found_files.add(name if relative == "." else f"{relative}/{name}")
    if found_files != set(expected):
        raise error(
            f"{FILES} differs from the seeds' files (missing={sorted(set(expected) - found_files)}, "
            f"extra={sorted(found_files - set(expected))})")
    if found_directories != directories:
        raise error(f"{FILES} has directories that hold no seed file: {sorted(found_directories - directories)}")
    for path, entry in expected.items():
        host = files_root / path
        if host.stat().st_size != entry["size"]:
            raise error(f"{FILES}/{path} is not the size {MANIFEST} records")
        if hashes and sha256_file(host) != entry["sha256"]:
            raise error(f"{FILES}/{path} is not the file {MANIFEST} records")


# --------------------------------------------------------------------------
# Labels: the image's file_contexts, looked up as libselinux does.
# --------------------------------------------------------------------------

# The file_contexts files of the image, in the order libselinux loads them
# (libselinux/src/android/android_seapp.c), by guest path.
FILE_CONTEXTS = (
    "/system/etc/selinux/plat_file_contexts",
    "/system_ext/etc/selinux/system_ext_file_contexts",
    "/product/etc/selinux/product_file_contexts",
    "/vendor/etc/selinux/vendor_file_contexts",
    "/odm/etc/selinux/odm_file_contexts",
)
FILE_TYPES = {"--": stat.S_IFREG, "-d": stat.S_IFDIR, "-l": stat.S_IFLNK, "-c": stat.S_IFCHR,
              "-b": stat.S_IFBLK, "-s": stat.S_IFSOCK, "-p": stat.S_IFIFO}
META_CHARACTERS = set(".^$?*+|[({")


def has_meta_characters(regex: str) -> bool:
    """libselinux's spec_hasMetaChars: a backslash quotes the next character."""
    index = 0
    while index < len(regex):
        character = regex[index]
        if character in META_CHARACTERS:
            return True
        index += 2 if character == "\\" else 1
    return False


class FileContexts:
    """The specifications of the image's file_contexts files, in load order. A
    lookup takes the last specification that matches the path and its type,
    those without a regular expression's meta characters before every other,
    as libselinux sorts them (label_file.h sort_specs)."""

    def __init__(self, texts: list[str], error) -> None:
        patterns = []
        exact = []
        for number, text in enumerate(texts):
            for line_number, raw in enumerate(text.splitlines(), 1):
                line = raw.strip()
                if not line or line.startswith("#"):
                    continue
                fields = line.split()
                if len(fields) == 2:
                    regex, kind, context = fields[0], None, fields[1]
                elif len(fields) == 3 and fields[1] in FILE_TYPES:
                    regex, kind, context = fields[0], FILE_TYPES[fields[1]], fields[2]
                else:
                    raise error(f"file_contexts {number}:{line_number} is not a specification: {line!r}")
                try:
                    compiled = re.compile(regex)
                except re.error as failure:
                    raise error(f"file_contexts {number}:{line_number}: {regex!r}: {failure}") from failure
                (patterns if has_meta_characters(regex) else exact).append((compiled, kind, context))
        self.specs = patterns + exact

    def lookup(self, path: str, kind: int) -> str | None:
        """The context of a guest path of a file type (stat.S_IF*), None for
        <<none>> or no specification."""
        for compiled, spec_kind, context in reversed(self.specs):
            if spec_kind is not None and spec_kind != kind:
                continue
            if compiled.fullmatch(path):
                return None if context == "<<none>>" else context
        return None


def entry_kind(entry: dict) -> int:
    return stat.S_IFDIR if entry["type"] == "directory" else stat.S_IFREG


def label(contexts: FileContexts, path: str, kind: int, error) -> str:
    found = contexts.lookup(guest_path(path), kind)
    if found is None or LABEL_RE.fullmatch(found) is None:
        raise error(f"the image's file_contexts give {guest_path(path)} no usable label ({found})")
    return found


def check_labels(seeds: list[dict], contexts: FileContexts, error) -> None:
    """Each parent and entry carries the label the image's file_contexts give it,
    so the first boot's restorecon changes nothing."""
    for seed in seeds:
        for entry in seed["parents"] + seed["entries"]:
            expected = label(contexts, entry["path"], entry_kind(entry), error)
            if entry["label"] != expected:
                raise error(
                    f"seed {seed['name']}: {guest_path(entry['path'])} is labelled {entry['label']}, and the "
                    f"image's file_contexts give {expected}")


# --------------------------------------------------------------------------
# Compiled code: the dex locations and key-value store of an odex.
# --------------------------------------------------------------------------

ELF_MAGIC = b"\x7fELF"
OAT_MAGIC = b"oat\n"
OAT_ISA_ARM64 = 2  # art/libartbase/arch/instruction_set.h InstructionSet::kArm64
SHT_DYNSYM = 11
PT_LOAD = 1


def _elf_symbol(data: bytes, wanted: bytes, error) -> int:
    """The file offset of a dynamic symbol of an ELF64 little-endian file."""
    if data[:4] != ELF_MAGIC or data[4] != 2 or data[5] != 1:
        raise error("not an ELF64 little-endian file")
    phoff, shoff = struct.unpack_from("<QQ", data, 0x20)
    phentsize, phnum, shentsize, shnum = struct.unpack_from("<HHHH", data, 0x36)
    sections = [struct.unpack_from("<IIQQQQIIQQ", data, shoff + index * shentsize) for index in range(shnum)]
    for section in sections:
        if section[1] != SHT_DYNSYM:
            continue
        strings = sections[section[6]]
        for offset in range(section[4], section[4] + section[5], 24):
            name, _, _, _, value, _ = struct.unpack_from("<IBBHQQ", data, offset)
            start = strings[4] + name
            if data[start:data.index(b"\0", start)] != wanted:
                continue
            for index in range(phnum):
                kind, _, file_offset, vaddr, _, filesz = struct.unpack_from(
                    "<IIQQQQ", data, phoff + index * phentsize)
                if kind == PT_LOAD and vaddr <= value < vaddr + filesz:
                    return file_offset + value - vaddr
            raise error(f"the symbol {wanted.decode()} lies in no loaded segment")
    raise error(f"no dynamic symbol {wanted.decode()}")


def odex_summary(data: bytes, error) -> dict:
    """What a seed's checks need of an odex: its ISA, its dex locations and its
    key-value store (compiler-filter, classpath, bootclasspath-checksums)."""
    try:
        oatdata = _elf_symbol(data, b"oatdata", error)
        if data[oatdata:oatdata + 4] != OAT_MAGIC:
            raise error("oatdata does not start with an OAT header")
        isa, _, dex_count, dex_files_offset = struct.unpack_from("<IIII", data, oatdata + 12)
        locations = []
        position = oatdata + dex_files_offset
        for _ in range(dex_count):
            # Each OatDexFile starts with its location's length and bytes; the
            # rest of the record depends on the OAT version, so a later one is
            # found by its location.
            size = struct.unpack_from("<I", data, position)[0]
            locations.append(data[position + 4:position + 4 + size].decode("utf-8"))
            break
        keys: dict[str, str] = {}
        for key in (b"compiler-filter", b"classpath", b"bootclasspath-checksums", b"compilation-reason"):
            # The store is key, NUL, value, NUL...: a key starts after a NUL or
            # after the store's size, never inside another key (bootclasspath).
            at = data.find(key + b"\0", oatdata, oatdata + (1 << 20))
            while at >= 0 and 0x20 <= data[at - 1] < 0x7F:
                at = data.find(key + b"\0", at + 1, oatdata + (1 << 20))
            if at >= 0:
                start = at + len(key) + 1
                keys[key.decode()] = data[start:data.index(b"\0", start)].decode("utf-8")
    except (struct.error, ValueError, UnicodeError, IndexError) as failure:
        raise error(f"the odex cannot be read: {failure}") from failure
    return {"isa": isa, "dex_count": dex_count, "first_location": locations[0] if locations else None,
            "oatdata": oatdata, "dex_files_offset": dex_files_offset, "keys": keys}


def check_odex(data: bytes, package: str, dex_count: int, error) -> dict:
    """A seed's odex is arm64, compiled `speed` for every dex file of its APK at
    the seed's final path; returns odex_summary's view."""
    summary = odex_summary(data, error)
    location = dex_location(package)
    if summary["isa"] != OAT_ISA_ARM64:
        raise error(f"the odex of {package} is not for arm64 (instruction set {summary['isa']})")
    if summary["dex_count"] != dex_count:
        raise error(f"the odex of {package} holds {summary['dex_count']} dex files, and its APK {dex_count}")
    if summary["first_location"] != location:
        raise error(f"the odex of {package} is compiled for {summary['first_location']}, not {location}")
    region = data[summary["oatdata"] + summary["dex_files_offset"]:]
    for index in range(2, dex_count + 1):
        name = f"{location}!classes{index}.dex".encode()
        if struct.pack("<I", len(name)) + name not in region[:1 << 20]:
            raise error(f"the odex of {package} does not name {name.decode()}")
    if summary["keys"].get("compiler-filter") != COMPILER_FILTER:
        raise error(f"the odex of {package} is compiled {summary['keys'].get('compiler-filter')}, "
                    f"not {COMPILER_FILTER}")
    return summary


def apk_dex_count(apk: Path) -> int:
    with zipfile.ZipFile(apk) as archive:
        return sum(1 for name in archive.namelist() if re.fullmatch(r"classes\d*\.dex", name))


def check_compiled(seeds_root: Path, seeds: list[dict], error) -> None:
    """Every package seed with an odex: compiled for its final path, `speed`, arm64."""
    for seed in seeds:
        if seed["kind"] != "package":
            continue
        paths = {entry["path"] for entry in seed["entries"]}
        package = package_directory(seed["name"])
        odex = f"{package}/oat/{ISA}/{ODEX}"
        apk = seeds_root / "files" / package / APK
        count = apk_dex_count(apk)
        if odex not in paths:
            if count:
                raise error(f"seed {seed['name']} has dex code and no odex")
            continue
        check_odex((seeds_root / "files" / odex).read_bytes(), seed["name"], count, error)


# --------------------------------------------------------------------------
# APK signatures: the first certificate of the v2 block.
# --------------------------------------------------------------------------

APK_SIGNING_BLOCK_MAGIC = b"APK Sig Block 42"
APK_SIGNATURE_SCHEME_V2 = 0x7109871A


class _Unsigned(Exception):
    pass


def _length_prefixed(data: bytes, position: int) -> tuple[bytes, int]:
    if position + 4 > len(data):
        raise _Unsigned("a length-prefixed field is truncated")
    size = struct.unpack_from("<I", data, position)[0]
    end = position + 4 + size
    if end > len(data):
        raise _Unsigned("a length-prefixed field is truncated")
    return data[position + 4:end], end


def _v2_certificate(apk: bytes) -> bytes:
    end_of_central = apk.rfind(b"PK\x05\x06", max(0, len(apk) - 65557))
    if end_of_central < 0:
        raise _Unsigned("the APK has no end of central directory")
    central = struct.unpack_from("<I", apk, end_of_central + 16)[0]
    if central < 32 or apk[central - 16:central] != APK_SIGNING_BLOCK_MAGIC:
        raise _Unsigned("the APK has no signing block")
    size = struct.unpack_from("<Q", apk, central - 24)[0]
    position, stop = central - size - 8 + 8, central - 24
    while position + 12 <= stop:
        length = struct.unpack_from("<Q", apk, position)[0]
        identifier = struct.unpack_from("<I", apk, position + 8)[0]
        value = apk[position + 12:position + 8 + length]
        position += 8 + length
        if identifier != APK_SIGNATURE_SCHEME_V2:
            continue
        signers, _ = _length_prefixed(value, 0)
        signer, _ = _length_prefixed(signers, 0)
        signed, _ = _length_prefixed(signer, 0)
        _, after_digests = _length_prefixed(signed, 0)
        certificates, _ = _length_prefixed(signed, after_digests)
        certificate, _ = _length_prefixed(certificates, 0)
        return certificate
    raise _Unsigned("the APK has no v2 signature")


def v2_certificate(apk: bytes, error) -> bytes | None:
    """The DER of the first signer's first certificate in an APK's v2 block,
    which is what the KernelSU driver compares with the certificate it trusts;
    None for an APK without a v2 signature."""
    try:
        return _v2_certificate(apk)
    except _Unsigned:
        return None
    except struct.error as failure:
        raise error(f"the APK's signing block cannot be read: {failure}") from failure


def seed_relative(path: str) -> str:
    """A guest path under /data as the seeds name it."""
    if not path.startswith(DATA + "/"):
        raise ValueError(f"{path} is not under {DATA}")
    return path[len(DATA) + 1:]
