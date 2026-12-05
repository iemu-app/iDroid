# SPDX-License-Identifier: GPL-2.0-or-later
"""The KernelSU root record of an Android release.

A release of schema 9 can declare KernelSU as its root instead of carrying the
Magisk root files (magisk_image.py). KernelSU is part of the release's kernel, the
Android kernel's root variant (kernel/mainline-6.18/config/android-kernelsu.fragment),
and the image preloads its manager app, so the record names no file of the release:
it names the manager's package and the path of its preloaded APK, which the kernel
recognises it by (CONFIG_KSU_MANAGER_PRELOAD_PACKAGE and _PATH). This module owns
that record, which of the two forms a `root` record is, the tie between a record
and a kernel configuration, and the image's record of its root choice. The release
verifier (release_common.py), the publisher, staging
(Andarium/scripts/stage-system-image.py) and scripts/check-embedded-artifacts.py
share it, each passing its own error type; the last runs it on the system Python of
Xcode's build phases.
"""

from __future__ import annotations

__import__("sys").dont_write_bytecode = True

import re

import magisk_image

# The release manifest schema that may carry a KernelSU root record. Schema 8 carries
# only the Magisk form (magisk_image.ROOT_SCHEMA).
KERNELSU_SCHEMA = 9
KERNELSU_KEY = "kernelsu"
ENTRY_KEYS = {"manager_package", "manager_path"}

# A Java package name of two or more identifiers, as Android accepts one, and an app
# of the product partition: one directory and one APK below /product/app.
MAX_PACKAGE = 128
PACKAGE_RE = re.compile(r"[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z][A-Za-z0-9_]*)+")
PATH_RE = re.compile(r"/product/app/[A-Za-z0-9_][A-Za-z0-9._-]*/[A-Za-z0-9_][A-Za-z0-9._-]*\.apk")

# The kernel configuration that carries KernelSU and names the manager it preloads.
ENABLED = "CONFIG_KSU"
PRELOAD_PACKAGE = "CONFIG_KSU_MANAGER_PRELOAD_PACKAGE"
PRELOAD_PATH = "CONFIG_KSU_MANAGER_PRELOAD_PATH"
PRELOAD_SYMBOLS = (("manager_package", PRELOAD_PACKAGE), ("manager_path", PRELOAD_PATH))
FRAGMENT = "kernel/mainline-6.18/config/android-kernelsu.fragment"

# The image's record of its iDroid build configuration (the lineage build's
# config/idroid.config): its Root choice, and whether KernelSU comes with its manager
# (KERNELSU_KERNEL_AND_MANAGER) or without (KERNELSU_KERNEL_ONLY). An image without
# the record, which an upstream build makes, has no root.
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


def validate_kernelsu_record(value: object, error) -> dict:
    """Check the KernelSU form of a `root` record; returns it."""
    if not isinstance(value, dict) or set(value) != {KERNELSU_KEY}:
        raise error(f"the KernelSU root record must be an object with exactly ['{KERNELSU_KEY}']")
    entry = value[KERNELSU_KEY]
    if not isinstance(entry, dict) or set(entry) != ENTRY_KEYS:
        raise error(f"the root record's {KERNELSU_KEY} must be an object with exactly {sorted(ENTRY_KEYS)}")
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
        return validate_kernelsu_record(value, error)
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
    set) implies: None without CONFIG_KSU=y, else the manager it preloads, not
    validated."""
    if config.get(ENABLED) != "y":
        return None
    return {KERNELSU_KEY: {key: config_string(config.get(symbol)) for key, symbol in PRELOAD_SYMBOLS}}


def kernel_mismatches(record: object, config: dict[str, str]) -> list[str]:
    """How a release's root record (None, Magisk's or KernelSU's) and a kernel
    configuration disagree, each line naming both sides; empty when they agree. A
    KernelSU record needs CONFIG_KSU=y and the manager the kernel preloads; any other
    record needs a kernel without KernelSU."""
    enabled = config.get(ENABLED, "absent")
    if not is_kernelsu(record):
        if enabled == "y":
            return [f"the release declares {describe(record)}, and the kernel carries KernelSU ({ENABLED}=y)"]
        return []
    if enabled != "y":
        return [f"the release's root record is KernelSU's, and the kernel has {ENABLED}={enabled}"]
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
