#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Check the class listing tool: the class-load log it reads, the jars a boot
image holds, where each dex file's classes go, the --minimum threshold, the
listings' dex lines, and the removal of a stale generated listing beside a
hand-written file it leaves alone."""

from __future__ import annotations

__import__("sys").dont_write_bytecode = True

import argparse
import importlib.util
import sys
import tempfile
from pathlib import Path


def fail(message: str) -> None:
    raise SystemExit(f"class listing fixture: {message}")


def load(source_root: Path):
    path = source_root / "android/lineage-24/tools/class-profiles.py"
    spec = importlib.util.spec_from_file_location("class_profiles", path)
    if spec is None or spec.loader is None:
        fail("cannot load the class listing tool")
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    return module


LOG = """\
12-01 10:18:07.190   389   458 I zygote64: Loaded class Lcom/android/server/Watchdog; from /system/framework/services.jar
12-01 10:18:07.191   389   458 I zygote64: Loaded class [Ljava/lang/String; from /apex/com.android.art/javalib/core-oj.jar
12-01 10:18:07.192   389   458 I zygote64: Loaded class Landroid/app/Foo; from /system/framework/framework.jar
12-01 10:18:07.193   389   458 I zygote64: Loaded class Landroid/app/Foo; from /system/framework/framework.jar
12-01 10:18:07.194   389   458 I zygote64: Loaded class L$Proxy0; from /system/framework/framework.jar
12-01 10:18:07.195   389   458 I zygote64: Loaded class Ljava/lang/Bar; from /apex/com.android.art/javalib/core-oj.jar
12-01 10:18:07.196   389   458 I zygote64: Loaded class Landroid/net/wifi/W; from /apex/com.android.wifi/javalib/framework-wifi.jar
12-01 10:18:07.197   389   458 I zygote64: Loaded class Lcom/android/server/wifi/A; from /apex/com.android.wifi/javalib/service-wifi.jar
12-01 10:18:07.198   389   458 I zygote64: Loaded class Lcom/android/server/wifi/B; from /apex/com.android.wifi/javalib/service-wifi.jar
12-01 10:18:07.199   900   900 I zygote64: Loaded class Lcom/android/systemui/A; from /system_ext/priv-app/SystemUI/SystemUI.apk
12-01 10:18:07.200   900   900 I zygote64: Loaded class Lcom/android/systemui/B; from /system_ext/priv-app/SystemUI/SystemUI.apk!classes2.dex
12-01 10:18:07.201   950   950 I zygote64: Loaded class Lcom/android/providers/media/M; from /apex/com.android.mediaprovider/priv-app/MediaProvider@1/MediaProvider.apk
12-01 10:18:07.202   951   951 I zygote64: Loaded class Lcom/example/App; from /data/app/~~x/com.example-1/base.apk
12-01 10:18:07.203   952   952 I zygote64: Loaded class Lcom/android/tiny/T; from /system/priv-app/Tiny/Tiny.apk
12-01 10:18:07.204   389   458 I zygote64: Loaded class I
12-01 10:18:07.205   389   458 I zygote64: Started something else
"""

BOOTCLASSPATH = [
    "/apex/com.android.art/javalib/core-oj.jar",
    "/system/framework/framework.jar",
    "/apex/com.android.wifi/javalib/framework-wifi.jar",
]


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--source-root", type=Path, required=True)
    tool = load(parser.parse_args().source_root)

    classes = tool.loaded_classes(LOG.splitlines())
    if classes["/system/framework/framework.jar"] != ["Landroid/app/Foo;", "L$Proxy0;"]:
        fail(f"a repeated load or the load order is wrong: {classes['/system/framework/framework.jar']}")
    if classes["/apex/com.android.art/javalib/core-oj.jar"] != ["Ljava/lang/Bar;"]:
        fail("an array class was taken for a class of its component's dex file")
    if classes["/system_ext/priv-app/SystemUI/SystemUI.apk"] != [
            "Lcom/android/systemui/A;", "Lcom/android/systemui/B;"]:
        fail("a multidex entry was not taken for its archive")

    images = ["boot.art", "boot.oat", "boot-framework.art", "boot-framework-wifi-other.art"]
    held = tool.boot_image_jars(BOOTCLASSPATH, images)
    if held != BOOTCLASSPATH[:2]:
        fail(f"the boot image's jars are wrong: {held}")
    if tool.boot_image_jars(BOOTCLASSPATH, ["boot-framework.art"]) != [BOOTCLASSPATH[1]]:
        fail("the first jar was taken for imaged without boot.art")

    capture = {"bootclasspath": BOOTCLASSPATH, "boot_image_jars": held, "classes": classes}
    with tempfile.TemporaryDirectory(prefix="class-profiles-") as temporary:
        profiles = Path(temporary)
        (profiles / "Gone.txt").write_text(tool.HEADER + "# dex: /system/app/Gone/Gone.apk\nLg/G;\n")
        (profiles / "notes.txt").write_text("hand-written\n")
        report = tool.write(capture, profiles, 2)
        names = sorted(path.name for path in profiles.iterdir())
        if names != ["SystemUI.txt", "boot-image-profile.txt", "notes.txt", "service-wifi.txt"]:
            fail(f"unexpected listings: {names}")
        boot = (profiles / "boot-image-profile.txt").read_text()
        if not boot.startswith(tool.HEADER) or "# dex:" in boot:
            fail("the boot image listing's header is wrong")
        if boot[len(tool.HEADER):] != "Landroid/app/Foo;\nLjava/lang/Bar;\n":
            fail(f"the boot image listing holds the wrong classes: {boot!r}")
        wifi = (profiles / "service-wifi.txt").read_text()
        if wifi != (tool.HEADER + "# dex: /apex/com.android.wifi/javalib/service-wifi.jar\n"
                    "Lcom/android/server/wifi/A;\nLcom/android/server/wifi/B;\n"):
            fail(f"the system server jar's listing is wrong: {wifi!r}")
        if "# dex: /system_ext/priv-app/SystemUI/SystemUI.apk\n" not in (profiles / "SystemUI.txt").read_text():
            fail("the application's listing does not name its dex file")
        expected = [
            "no listing: /apex/com.android.mediaprovider/priv-app/MediaProvider@1/MediaProvider.apk: 1 classes",
            "no listing: /apex/com.android.wifi/javalib/framework-wifi.jar: 1 classes",
            "no listing: /data/app/~~x/com.example-1/base.apk: 1 classes",
            "no listing: Tiny.txt (below --minimum): 1 classes",
            "no listing: services.txt (below --minimum): 1 classes",
        ]
        for line in expected:
            if line not in report:
                fail(f"the report lacks {line!r}: {report}")
        if (profiles / "notes.txt").read_text() != "hand-written\n":
            fail("a file the tool did not write was changed")
    print("class listing tool checks passed")


if __name__ == "__main__":
    main()
