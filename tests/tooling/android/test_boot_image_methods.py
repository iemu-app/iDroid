#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Check the boot image method tool: the dex reader (methods with code, their
signatures, the first definition of a class in a multidex jar), the OAT symbol
names it maps to a class, the overloads a covered name lists, the check of a
written profile, and the form of the tracked profile."""

from __future__ import annotations

__import__("sys").dont_write_bytecode = True

import argparse
import importlib.util
import re
import struct
import sys
import tempfile
import zipfile
from pathlib import Path


def fail(message: str) -> None:
    raise SystemExit(f"boot image method fixture: {message}")


def load(source_root: Path):
    path = source_root / "android/lineage-24/tools/boot-image-methods.py"
    spec = importlib.util.spec_from_file_location("boot_image_methods", path)
    if spec is None or spec.loader is None:
        fail("cannot load the boot image method tool")
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    return module


def uleb(value: int) -> bytes:
    out = bytearray()
    while True:
        byte = value & 0x7F
        value >>= 7
        out.append(byte | (0x80 if value else 0))
        if not value:
            return bytes(out)


def dex(classes: list[tuple[str, list[tuple[str, tuple[str, ...], str, bool]]]]) -> bytes:
    """A dex file of the classes, each with its methods as (name, parameter types, return type,
    has code)."""
    strings: list[str] = []
    types: list[str] = []
    protos: list[tuple[str, tuple[str, ...]]] = []
    methods: list[tuple[str, str, tuple[str, ...], str]] = []

    def index(table: list, value) -> int:
        if value not in table:
            table.append(value)
        return table.index(value)

    for descriptor, members in classes:
        index(strings, descriptor)
        index(types, descriptor)
        for name, parameters, result, _code in members:
            index(strings, name)
            for type_name in (*parameters, result):
                index(strings, type_name)
                index(types, type_name)
            index(protos, (result, parameters))
            index(methods, (descriptor, name, parameters, result))
    index(strings, "V")
    header_size = 0x70
    string_ids = header_size
    type_ids = string_ids + 4 * len(strings)
    proto_ids = type_ids + 4 * len(types)
    method_ids = proto_ids + 12 * len(protos)
    class_defs = method_ids + 8 * len(methods)
    data = bytearray(class_defs + 32 * len(classes))
    data[0:8] = b"dex\n039\0"

    def append(blob: bytes, align: int = 1) -> int:
        while len(data) % align:
            data.append(0)
        at = len(data)
        data.extend(blob)
        return at

    for i, text in enumerate(strings):
        encoded = text.encode("utf-8")
        struct.pack_into("<I", data, string_ids + 4 * i, append(uleb(len(text)) + encoded + b"\0"))
    for i, type_name in enumerate(types):
        struct.pack_into("<I", data, type_ids + 4 * i, strings.index(type_name))
    for i, (result, parameters) in enumerate(protos):
        offset = 0
        if parameters:
            offset = append(struct.pack("<I", len(parameters))
                            + b"".join(struct.pack("<H", types.index(p)) for p in parameters), 4)
        struct.pack_into("<III", data, proto_ids + 12 * i, strings.index("V"), types.index(result),
                         offset)
    for i, (descriptor, name, parameters, result) in enumerate(methods):
        struct.pack_into("<HHI", data, method_ids + 8 * i, types.index(descriptor),
                         protos.index((result, parameters)), strings.index(name))
    code = append(b"\0" * 16, 4)
    for i, (descriptor, members) in enumerate(classes):
        indices = sorted((methods.index((descriptor, name, parameters, result)), has_code)
                         for name, parameters, result, has_code in members)
        blob = uleb(0) + uleb(0) + uleb(len(indices)) + uleb(0)
        previous = 0
        for method, has_code in indices:
            blob += uleb(method - previous) + uleb(1) + uleb(code if has_code else 0)
            previous = method
        struct.pack_into("<8I", data, class_defs + 32 * i, types.index(descriptor), 1, 0xFFFFFFFF,
                         0, 0xFFFFFFFF, 0, append(blob) if members else 0, 0)
    struct.pack_into("<12I", data, 0x38, len(strings), string_ids, len(types), type_ids,
                     len(protos), proto_ids, 0, 0, len(methods), method_ids, len(classes), class_defs)
    return bytes(data)


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--source-root", type=Path, required=True)
    source_root = parser.parse_args().source_root
    tool = load(source_root)

    first = dex([
        ("Lcom/android/internal/telephony/Phone;", [
            ("dial", ("Ljava/lang/String;",), "V", True),
            ("dial", ("Ljava/lang/String;", "I"), "Z", True),
            ("abstractOne", (), "V", False),
            ("<init>", (), "V", True),
        ]),
        ("Lcom/android/internal/telephony/Phone$Inner;", [("run", (), "V", True)]),
        ("Lcom/android/internal/telephony/Empty;", []),
    ])
    second = dex([
        ("Lcom/android/internal/telephony/Phone;", [("shadowed", (), "V", True)]),
        ("Lcom/android/ims/Ims;", [("dial", ("[B",), "J", True)]),
    ])
    with tempfile.TemporaryDirectory(prefix="boot-image-methods-") as temporary:
        tree = Path(temporary)
        jar = tree / "system/framework/telephony-common.jar"
        jar.parent.mkdir(parents=True)
        with zipfile.ZipFile(jar, "w") as archive:
            archive.writestr("classes2.dex", second)
            archive.writestr("classes.dex", first)
        classes = tool.jar_methods(jar)
        phone = classes.get("Lcom/android/internal/telephony/Phone;")
        if phone != [("dial", "(Ljava/lang/String;)V"), ("dial", "(Ljava/lang/String;I)Z"),
                     ("<init>", "()V")]:
            fail(f"the methods with code of a class are wrong, or its later definition won: {phone}")
        if classes.get("Lcom/android/internal/telephony/Empty;") != []:
            fail("a class without methods is missing")
        if classes.get("Lcom/android/ims/Ims;") != [("dial", "([B)J")]:
            fail("the second dex file was not read")

        for name, expected in (
            ("com.android.internal.telephony.Phone.dial",
             ("Lcom/android/internal/telephony/Phone;", "dial")),
            ("com.android.internal.telephony.Phone$Inner.run",
             ("Lcom/android/internal/telephony/Phone$Inner;", "run")),
            ("[DEDUPED] ?.<init>", None),
            ("[DEDUPED]", None),
            ("?.run", None),
            ("EntrypointCallThunk_1256", None),
        ):
            if tool.symbol_method(name) != expected:
                fail(f"the symbol {name!r} maps to {tool.symbol_method(name)}, not {expected}")

        lines = tool.covered_methods(classes, {
            "com.android.internal.telephony.Phone.dial",
            "com.android.internal.telephony.Phone.abstractOne",
            "com.android.ims.Ims.dial",
            "com.android.wifi.Other.dial",
            "[DEDUPED] ?.run",
        })
        expected_lines = {
            "HSLcom/android/internal/telephony/Phone;->dial(Ljava/lang/String;)V",
            "HSLcom/android/internal/telephony/Phone;->dial(Ljava/lang/String;I)Z",
            "HSLcom/android/ims/Ims;->dial([B)J",
        }
        if lines != expected_lines:
            fail(f"the covered names list the wrong methods: {sorted(lines)}")

        for location, _oat in tool.PROFILE_ONLY:
            target = tree / location.lstrip("/")
            if not target.exists():
                target.parent.mkdir(parents=True, exist_ok=True)
                with zipfile.ZipFile(target, "w") as archive:
                    archive.writestr("classes.dex", dex([("Lx/Y;", [("z", (), "V", True)])]))
        good = (tool.HEADER
                + "".join(f"{tool.ONLY_LINE}{location}\n" for location, _ in tool.PROFILE_ONLY)
                + "".join(f"{line}\n" for line in sorted(expected_lines)))
        if tool.check(tree, good) != 3:
            fail("the check does not count the profile's methods")
        for label, text in (
            ("a method the jars lack", good + "HSLcom/android/ims/Ims;->gone()V\n"),
            ("a method without code", good + "HSLcom/android/internal/telephony/Phone;->abstractOne()V\n"),
            ("a line given twice", good + "HSLcom/android/ims/Ims;->dial([B)J\n"),
            ("other flags", good.replace("HSLcom/android/ims/Ims;", "PLcom/android/ims/Ims;")),
            ("no header", good[len(tool.HEADER):]),
            ("a missing profile-only line", good.replace(tool.ONLY_LINE, "# other: ", 1)),
        ):
            try:
                tool.check(tree, text)
            except tool.MethodsError:
                continue
            fail(f"the check accepts {label}")

    # The tracked profile is what the tool writes: its header, the profile-only jars in order, and
    # sorted method lines of those jars' classes.
    tracked = tool.OUTPUT.read_text(encoding="utf-8")
    prefix = tool.HEADER + "".join(f"{tool.ONLY_LINE}{location}\n" for location, _ in tool.PROFILE_ONLY)
    if not tracked.startswith(prefix):
        fail(f"{tool.OUTPUT} does not start with the header and the profile-only jars")
    body = tracked[len(prefix):].splitlines()
    if not body or body != sorted(set(body)):
        fail(f"{tool.OUTPUT} has no method lines, or they are not sorted and distinct")
    method_line = re.compile(r"HSL[^;\s]+;->[^(\s]+\([^)\s]*\)\S+")
    for line in body:
        if not method_line.fullmatch(line):
            fail(f"{tool.OUTPUT} holds a line that is not a method: {line!r}")
    print("boot image method tool checks passed")


if __name__ == "__main__":
    main()
