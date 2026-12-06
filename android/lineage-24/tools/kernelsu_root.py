# SPDX-License-Identifier: GPL-2.0-or-later
"""The KernelSU root record of an Android release.

A release of schema 9 or later can declare KernelSU as its root instead of carrying
the Magisk root files (magisk_image.py). KernelSU is part of the release's kernel,
the Android kernel's root variant (kernel/mainline-6.18/config/android-kernelsu.fragment),
so the record names no root file. In schema 9 the image preloads the manager and the
record names its package and the path of its APK, which the kernel recognises it by
(CONFIG_KSU_MANAGER_PRELOAD_PACKAGE and _PATH). From schema 10 the record is the
empty object `{"kernelsu": {}}`, which says only that the kernel carries KernelSU,
a kernel that preloads no manager: the manager is a package seed of the release
(seeds.py, docs/android-seeds.md), signed with the certificate the kernel trusts
(CONFIG_KSU_MANAGER_CERT_SIZE and _SHA256), beside the file seed of KernelSU's
daemon, adb/ksud, both placed only at a start with Root on, and the image carries
neither. A kernel that trusts the official KernelSU manager reports the interface
version of the official userspace (CONFIG_KSU_UAPI_VERSION). This module owns that record,
which of the two forms a `root` record is, the tie between a record, the release's
seeds and a kernel configuration, and the image's record of its root choice. The release
verifier (release_common.py), the publisher, staging
(Andarium/scripts/stage-system-image.py) and scripts/check-embedded-artifacts.py
share it, each passing its own error type; the last runs it on the system Python of
Xcode's build phases.
"""

from __future__ import annotations

__import__("sys").dont_write_bytecode = True

import hashlib
import re

import magisk_image
import seeds

# The release manifest schema that may carry a KernelSU root record. Schema 8 carries
# only the Magisk form (magisk_image.ROOT_SCHEMA).
KERNELSU_SCHEMA = 9
# The release manifest schema whose KernelSU record names the manager seed.
SEEDS_SCHEMA = 10
KERNELSU_KEY = "kernelsu"
ENTRY_KEYS = {"manager_package", "manager_path"}

# A Java package name of two or more identifiers, as Android accepts one, and an app
# of the product partition: one directory and one APK below /product/app.
MAX_PACKAGE = 128
PACKAGE_RE = re.compile(r"[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z][A-Za-z0-9_]*)+")
PATH_RE = re.compile(r"/product/app/[A-Za-z0-9_][A-Za-z0-9._-]*/[A-Za-z0-9_][A-Za-z0-9._-]*\.apk")
# KernelSU's daemon, the path under /data of the file seed init runs when
# KernelSU starts.
KSUD_SEED = "adb/ksud"

# The kernel configuration that carries KernelSU and names the manager it preloads.
ENABLED = "CONFIG_KSU"
PRELOAD_PACKAGE = "CONFIG_KSU_MANAGER_PRELOAD_PACKAGE"
PRELOAD_PATH = "CONFIG_KSU_MANAGER_PRELOAD_PATH"
PRELOAD_SYMBOLS = (("manager_package", PRELOAD_PACKAGE), ("manager_path", PRELOAD_PATH))
# The manager certificate the kernel trusts: the DER's size and SHA-256.
CERT_SIZE = "CONFIG_KSU_MANAGER_CERT_SIZE"
CERT_SHA256 = "CONFIG_KSU_MANAGER_CERT_SHA256"
# The interface version the driver reports to the manager and ksud.
UAPI_VERSION = "CONFIG_KSU_UAPI_VERSION"
# The certificate every official KernelSU manager release is signed with, and the
# interface version the official userspace a release carries (KernelSU 3.x: the
# manager and its ksud) needs the driver to report.
OFFICIAL_CERTIFICATE = (827, "c371061b19d8c7d7d6133c6a9bafe198fa944e50c1b31c9d8daa8d7f1fc2d2d6")
OFFICIAL_UAPI_VERSION = "5"
FRAGMENT = "kernel/mainline-6.18/config/android-kernelsu.fragment"

# The image's record of its iDroid build configuration (the lineage build's
# config/idroid.config): its Root choice, and, in an image built before the manager
# became a seed, whether KernelSU came with its preloaded manager
# (KERNELSU_KERNEL_AND_MANAGER). An image without the record, which an upstream
# build makes, has no root.
BUILD_CONFIG_MEMBER = "PRODUCT/etc/idroid/build-config.txt"
ROOT_OPTION = "CONFIG_ROOT_KERNELSU"
MANAGER_OPTION = "CONFIG_KERNELSU_KERNEL_AND_MANAGER"


def is_kernelsu(record: object) -> bool:
    """Whether a `root` record is the KernelSU form rather than the Magisk one."""
    return isinstance(record, dict) and KERNELSU_KEY in record


def describe(record: object) -> str:
    """What a release with this root record (None for none) carries, in words."""
    if record is None:
        return "no root"
    return "a KernelSU root record" if is_kernelsu(record) else "Magisk root files"


def is_kernel_only(record: object) -> bool:
    """Whether a `root` record is KernelSU's empty form (schema 10): the kernel
    carries KernelSU and preloads no manager."""
    return is_kernelsu(record) and record[KERNELSU_KEY] == {}


def kernel_only_record() -> dict:
    return {KERNELSU_KEY: {}}


def validate_kernelsu_record(value: object, error, schema: int | None = None) -> dict:
    """Check the KernelSU form of a `root` record; returns it. With `schema`, the
    manifest's, the record names the preloaded manager in schema 9 and is empty
    from schema 10."""
    if not isinstance(value, dict) or set(value) != {KERNELSU_KEY}:
        raise error(f"the KernelSU root record must be an object with exactly ['{KERNELSU_KEY}']")
    entry = value[KERNELSU_KEY]
    if entry == {}:
        if schema is not None and schema < SEEDS_SCHEMA:
            raise error(f"a schema {schema} release's KernelSU root record names its preloaded manager")
        return value
    if schema is not None and schema >= SEEDS_SCHEMA:
        raise error(f"a schema {schema} release's KernelSU root record is the empty object, and it names "
                    "a preloaded manager")
    if not isinstance(entry, dict) or set(entry) != ENTRY_KEYS:
        raise error(f"the root record's {KERNELSU_KEY} must be an object with exactly {sorted(ENTRY_KEYS)}, "
                    "or empty")
    package = entry["manager_package"]
    if not isinstance(package, str) or len(package) > MAX_PACKAGE or PACKAGE_RE.fullmatch(package) is None:
        raise error(
            "the root record's KernelSU manager_package is not a Java package name of two or "
            f"more identifiers and at most {MAX_PACKAGE} characters"
        )
    path = entry["manager_path"]
    if not isinstance(path, str) or PATH_RE.fullmatch(path) is None:
        raise error("the root record's KernelSU manager_path is not /product/app/<directory>/<name>.apk")
    return value


def validate_root_record(value: object, error, schema: int | None = None) -> dict:
    """Check a `root` record of either form; returns it. With `schema`, the
    manifest's schema version, the KernelSU form needs schema 9 or later."""
    if is_kernelsu(value):
        if schema is not None and schema < KERNELSU_SCHEMA:
            raise error(
                f"a schema {schema} release manifest cannot carry a KernelSU root record "
                f"(schema {KERNELSU_SCHEMA} and later can)"
            )
        return validate_kernelsu_record(value, error, schema)
    return magisk_image.validate_root_record(value, error)


def root_payload_specs(record: dict) -> dict[str, tuple[str, str]]:
    """The inventory role and format of each root file, by path: none for KernelSU."""
    return {} if is_kernelsu(record) else magisk_image.root_payload_specs(record)


def archive_member(path: str) -> str:
    """The target-files member of a validated manager path: /product/x is PRODUCT/x."""
    return "PRODUCT/" + path[len("/product/"):]


def config_string(value: str | None) -> str | None:
    """The text of a string symbol as a kernel .config writes it ("...", with a
    backslash before a quote or a backslash); None for any other value."""
    if value is None or len(value) < 2 or value[0] != '"' or value[-1] != '"':
        return None
    return re.sub(r"\\(.)", r"\1", value[1:-1])


def kernel_record(config: dict[str, str]) -> dict | None:
    """The KernelSU record a kernel configuration (symbol -> value, "n" for one not
    set) implies: None without CONFIG_KSU=y, the empty record for a kernel that
    preloads no manager, else the manager it preloads (schema 9), not validated."""
    if config.get(ENABLED) != "y":
        return None
    if all(config.get(symbol) is None for _, symbol in PRELOAD_SYMBOLS):
        return kernel_only_record()
    return {KERNELSU_KEY: {key: config_string(config.get(symbol)) for key, symbol in PRELOAD_SYMBOLS}}


def kernel_mismatches(record: object, config: dict[str, str]) -> list[str]:
    """How a release's root record (None, Magisk's or KernelSU's) and a kernel
    configuration disagree, each line naming both sides; empty when they agree. A
    KernelSU record needs CONFIG_KSU=y: the empty one (schema 10) a kernel that
    preloads no manager, a schema 9 one the manager the kernel preloads; any other
    record needs a kernel without KernelSU."""
    enabled = config.get(ENABLED, "absent")
    if not is_kernelsu(record):
        if enabled == "y":
            return [f"the release declares {describe(record)}, and the kernel carries KernelSU ({ENABLED}=y)"]
        return []
    if enabled != "y":
        return [f"the release's root record is KernelSU's, and the kernel has {ENABLED}={enabled}"]
    if is_kernel_only(record):
        return [
            f"the release's KernelSU root record names no preloaded manager, and the kernel has {symbol}="
            f"{config[symbol]}"
            for _, symbol in PRELOAD_SYMBOLS if config.get(symbol) is not None
        ]
    problems = []
    # A record is compared as it was read, which may be before it is validated.
    entry = record[KERNELSU_KEY] if isinstance(record[KERNELSU_KEY], dict) else {}
    for key, symbol in PRELOAD_SYMBOLS:
        value = config.get(symbol)
        if config_string(value) != entry.get(key):
            problems.append(
                f"the root record's KernelSU {key} is {entry.get(key)}, and the kernel's {symbol} is "
                f"{value if value is not None else 'absent'}"
            )
    return problems


def build_root(data: bytes | None, error) -> tuple[bool, bool]:
    """(KernelSU chosen, its manager preloaded) by an image's build configuration
    record (the bytes of BUILD_CONFIG_MEMBER, None when the image has none)."""
    if data is None:
        return False, False
    try:
        lines = data.decode("utf-8", errors="strict").splitlines()
    except UnicodeError as failure:
        raise error(f"{BUILD_CONFIG_MEMBER} is not UTF-8 text: {failure}") from failure

    def chosen(option: str) -> bool:
        on, off = f"{option}=y", f"# {option} is not set"
        if on in lines and off in lines:
            raise error(f"{BUILD_CONFIG_MEMBER} both sets and leaves out {option}")
        return on in lines

    return chosen(ROOT_OPTION), chosen(MANAGER_OPTION)


def trusted_certificate(config: dict[str, str]) -> tuple[int, str] | None:
    """The size and SHA-256 of the manager certificate a kernel trusts, or None."""
    size, digest = config.get(CERT_SIZE), config_string(config.get(CERT_SHA256))
    if size is None or not size.isdigit() or digest is None or re.fullmatch(r"[0-9a-f]{64}", digest) is None:
        return None
    return int(size), digest


def manager_certificate(apk: bytes, error) -> tuple[int, str] | None:
    """The size and SHA-256 of the certificate the KernelSU driver checks an APK by,
    None for an APK without a v2 signature."""
    der = seeds.v2_certificate(apk, error)
    return None if der is None else (len(der), hashlib.sha256(der).hexdigest())


def seed_record(seed_list: list[dict], files, config: dict[str, str], error) -> dict:
    """The KernelSU record of a release whose seeds are `seed_list` (their files
    below `files`) and whose kernel has `config`, once check_seeds holds."""
    check_seeds(seed_list, files, config, error)
    return kernel_only_record()


def check_seeds(seed_list: list[dict], files, config: dict[str, str], error) -> str:
    """A KernelSU release's seeds hold its manager, the one package seed signed
    with the certificate the kernel trusts, and its daemon, the file seed adb/ksud,
    each placed at a start with Root on (the `root` condition), so root works at
    the first such start; a kernel that trusts the official manager reports the
    official userspace's interface version. Returns the manager's package."""
    trusted = trusted_certificate(config)
    if trusted is None:
        raise error(f"the kernel names no manager certificate ({CERT_SIZE} and {CERT_SHA256})")
    if trusted == OFFICIAL_CERTIFICATE and config.get(UAPI_VERSION) != OFFICIAL_UAPI_VERSION:
        raise error(f"the kernel trusts the official KernelSU manager and has {UAPI_VERSION}="
                    f"{config.get(UAPI_VERSION, 'absent')}: the official userspace needs interface version "
                    f"{OFFICIAL_UAPI_VERSION}")
    managers = []
    for seed in seed_list:
        if seed["kind"] != "package":
            continue
        apk = files / seeds.package_directory(seed["name"]) / seeds.APK
        if manager_certificate(apk.read_bytes(), error) == trusted:
            managers.append(seed)
    if len(managers) != 1:
        raise error(f"the seeds hold {len(managers)} packages signed with the manager certificate the kernel "
                    f"trusts ({trusted[0]} bytes, SHA-256 {trusted[1]}), not one: "
                    f"{[seed['name'] for seed in managers] or 'none'}")
    ksud = [seed for seed in seed_list if seed["path"] == KSUD_SEED]
    if len(ksud) != 1 or ksud[0]["kind"] != "file":
        raise error(f"the seeds hold no file seed {KSUD_SEED}, KernelSU's daemon, beside its manager")
    for seed in (managers[0], ksud[0]):
        if seeds.condition(seed) != seeds.ROOT_CONDITION:
            raise error(f"the seed {seed['name']} is placed at every start, and KernelSU's seeds only at a start "
                        f"with Root on (the condition {seeds.ROOT_CONDITION!r})")
    return managers[0]["name"]
