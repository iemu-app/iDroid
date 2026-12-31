#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Write the names of branding.toml to the files that the builds read.

    branding.py              write the files
    branding.py --check      say which are not what branding.toml makes, and fail
    branding.py --get a.b    print one name

The files are tracked, so that no build needs this tool, and each says that it is
written by it. Everything else takes a name from one of them, or, as the tools that
check a build do, from `names()` here.
"""

from __future__ import annotations

import argparse
import json
import pathlib
import re
import sys
import tomllib

ROOT = pathlib.Path(__file__).resolve().parent.parent
SOURCE = "branding.toml"
NOTE = f"Written by scripts/branding.py from {SOURCE}: change that file, not this one."

# What each name may hold. A build property is one line; the ones that open the build
# fingerprint are words of its fields; the CPU's are what CTS' BuildTest accepts.
WORD = r"[0-9A-Za-z._-]+"
NAME = r"[^\s\"\\$#@%](?:[^\n\"\\$#@%]*[^\s\"\\$#@%])?"
NAMES = {
    "application.name": NAME,
    "application.icon": r"[0-9A-Za-z_-]+",
    "application.page": r"https://[^\s\"\\$]+",
    "android.brand": WORD,
    "android.manufacturer": NAME,
    "android.model": NAME,
    "android.device": WORD,
    "android.product": WORD,
    "cpu.manufacturer": r"[0-9A-Za-z](?:[0-9A-Za-z ]*[0-9A-Za-z])?",
    "cpu.model": r"[0-9A-Za-z._/+-](?:[0-9A-Za-z ._/+-]*[0-9A-Za-z._/+-])?",
}


class BrandingError(ValueError):
    pass


def names(root: pathlib.Path = ROOT) -> dict[str, str]:
    """The names, by section and key joined with a dot."""
    try:
        document = tomllib.loads((root / SOURCE).read_text(encoding="utf-8"))
    except (OSError, tomllib.TOMLDecodeError) as error:
        raise BrandingError(f"{SOURCE}: {error}") from None
    found = {}
    for section, entries in document.items():
        if not isinstance(entries, dict):
            raise BrandingError(f"{SOURCE}: {section} is not in a section")
        for key, value in entries.items():
            found[f"{section}.{key}"] = value
    if unknown := sorted(found.keys() - NAMES.keys()):
        raise BrandingError(f"{SOURCE}: unknown name {unknown[0]}")
    for key, pattern in NAMES.items():
        value = found.get(key)
        if value is None:
            raise BrandingError(f"{SOURCE}: {key} is missing")
        if not isinstance(value, str) or not re.fullmatch(pattern, value):
            raise BrandingError(f"{SOURCE}: {key} cannot be {value!r}")
    return found


def files(name: dict[str, str]) -> dict[str, str]:
    """Each written file's text, by its path."""
    cpu = f"{name['cpu.manufacturer']} {name['cpu.model']}"
    if len(cpu.encode()) > 47:
        raise BrandingError(f"{SOURCE}: {cpu!r} is over the 47 bytes a processor's name has")
    return {
        "Andarium/Config/Branding.xcconfig": f"""// SPDX-License-Identifier: GPL-2.0-or-later
//
// {NOTE}
APP_DISPLAY_NAME = {name["application.name"]}
APP_ICON_NAME = {name["application.icon"]}
""",
        "Andarium/AndariumCore/Sources/AndariumCore/Branding.swift": f"""// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// {NOTE}
public enum Branding {{
    /// The application's name where its bundle gives none.
    public static let applicationName = {json.dumps(name["application.name"], ensure_ascii=False)}
    /// The word for the application where a name is one.
    public static let brand = {json.dumps(name["android.brand"])}
    /// The project's page.
    public static let projectPage = URL(string: {json.dumps(name["application.page"])})!
}}
""",
        "android/lineage-24/overlay/branding.mk": f"""# SPDX-License-Identifier: Apache-2.0
# {NOTE}
# What the guest reports as its device, for lineage_andarium.mk and BoardConfig.mk.
BRANDING_BRAND := {name["android.brand"]}
BRANDING_MANUFACTURER := {name["android.manufacturer"]}
BRANDING_MODEL := {name["android.model"]}
BRANDING_DEVICE := {name["android.device"]}
BRANDING_PRODUCT := {name["android.product"]}
""",
        "android/lineage-24/overlay/config/odm.prop": f"""# SPDX-License-Identifier: Apache-2.0
# {NOTE}
# The SoC identity, which Build.SOC_MANUFACTURER and Build.SOC_MODEL report:
# the chip maker and the chip, as a vendor writes them (Qualcomm and SM8550).
# The virtual CPU has both; joined with a space, the pair is the name the host
# gives it (darwin/cpu/guest_identity.hpp) and the x86-64 guests print.
# BoardConfig.mk names this file in TARGET_ODM_PROP: a property list of the
# product cannot carry a value with a space, and the vendor values this
# replaces are dropped by PRODUCT_VENDOR_PROPERTY_BLACKLIST in
# lineage_andarium.mk. The values are what CTS' BuildTest accepts: a
# manufacturer of letters, digits and spaces, a model of those and . _ / + -,
# neither "unknown" and neither padded. Android's CDD fixes them for the life
# of the product.
ro.soc.manufacturer={name["cpu.manufacturer"]}
ro.soc.model={name["cpu.model"]}
""",
        "darwin/cpu/branding.hpp": f"""/* SPDX-License-Identifier: GPL-2.0-or-later */
#pragma once

/* {NOTE} */
#define UML_BRANDING_CPU_NAME {json.dumps(cpu)}
""",
    }


def main(arguments: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n", 1)[0])
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--check", action="store_true", help="fail when a written file is out of date")
    mode.add_argument("--get", metavar="SECTION.KEY", choices=sorted(NAMES), help="print one name")
    options = parser.parse_args(arguments)
    try:
        name = names()
        if options.get:
            print(name[options.get])
            return 0
        stale = []
        for relative, text in files(name).items():
            path = ROOT / relative
            if path.is_file() and path.read_text(encoding="utf-8") == text:
                continue
            stale.append(relative)
            if not options.check:
                path.write_text(text, encoding="utf-8")
    except BrandingError as error:
        print(f"branding: {error}", file=sys.stderr)
        return 1
    if options.check and stale:
        for relative in stale:
            print(f"branding: {relative} is not what {SOURCE} makes", file=sys.stderr)
        print("branding: run python3 scripts/branding.py", file=sys.stderr)
        return 1
    for relative in stale:
        print(relative)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
