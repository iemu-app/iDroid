#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""SurfaceFlinger draws the host's pictures into captures and mirrors, and only there.

Route p0022's capture topic has SurfaceFlinger ask the host, over vsock, for its pictures of the regions sideband
streams name and of what it draws over the display, and composite them into screenshots, layer captures and
mirroring virtual displays. The topic's wire format and decisions live in one header with no Android dependency
(HostCaptureProtocol.h): this row extracts it from the series, compiles a driver against it with the host's C++
compiler and runs it, checks that its constants are the ones Andarium's end of the stream (CaptureProtocol.swift)
uses, and checks the wiring the rest of the topic adds: only an output that holds host pictures asks, region
sampling never does, and a physical display's composition is unchanged.

The stock source is not in this repository; nothing here builds the Android tree or boots anything.
"""

from __future__ import annotations

__import__("sys").dont_write_bytecode = True

import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import unittest

REPOSITORY = Path(__file__).resolve().parents[3]
SERIES = Path(os.environ.get("UML_SURFACEFLINGER_SERIES")
              or REPOSITORY / "android/lineage-24/patches/projects/p0022/series")
DRIVER = Path(__file__).resolve().parent / "host_capture/protocol_tests.cpp"
SWIFT = REPOSITORY / "Andarium/AndariumCore/Sources/AndariumCore/CaptureProtocol.swift"
HEADER = "services/surfaceflinger/HostCaptureProtocol.h"


def patch_names() -> list[str]:
    return [line.split("\t", 1)[1] for line in (SERIES / "series.tsv").read_text(encoding="utf-8").splitlines()
            if line.startswith("patch\t")]


def added_lines(path: str) -> list[str]:
    """The lines the series' patches add to one file, in series order."""
    found: list[str] = []
    for name in patch_names():
        inside = False
        for line in (SERIES / name).read_text(encoding="utf-8").splitlines():
            if line.startswith("diff --git "):
                inside = line.startswith(f"diff --git a/{path} ")
            elif inside and line.startswith("+") and not line.startswith("+++"):
                found.append(line[1:])
    return found


def header_constant(text: str, name: str) -> int:
    match = re.search(rf"constexpr (?:uint32_t|uint64_t|int64_t) {name} = ([0-9a-fA-Fx'ULul]+)(?: << (\d+))?", text)
    if match is None:
        raise AssertionError(f"HostCaptureProtocol.h defines no {name}")
    value = int(match.group(1).replace("'", "").rstrip("ULL").rstrip("U"), 0)
    return value << int(match.group(2)) if match.group(2) else value


def swift_constant(text: str, name: str) -> int:
    match = re.search(rf"public static let {name}(?:: UInt32)? = ([0-9a-fA-Fx_]+)(?: << (\d+))?", text)
    if match is None:
        raise AssertionError(f"CaptureProtocol.swift defines no {name}")
    value = int(match.group(1).replace("_", ""), 0)
    return value << int(match.group(2)) if match.group(2) else value


class HostCaptureProtocolTests(unittest.TestCase):
    def setUp(self) -> None:
        lines = added_lines(HEADER)
        self.assertTrue(lines, f"the series adds {HEADER}")
        self.header = "\n".join(lines) + "\n"

    def test_the_decisions_hold(self) -> None:
        compiler = shutil.which("c++") or shutil.which("clang++")
        if compiler is None:
            self.skipTest("no host C++ compiler")
        with tempfile.TemporaryDirectory() as directory:
            work = Path(directory)
            (work / "HostCaptureProtocol.h").write_text(self.header, encoding="utf-8")
            binary = work / "protocol_tests"
            subprocess.run([compiler, "-std=c++20", "-Wall", "-Wextra", "-Werror", "-I", str(work), str(DRIVER),
                            "-o", str(binary)], check=True, timeout=120)
            result = subprocess.run([str(binary)], capture_output=True, text=True, timeout=30)
            self.assertEqual(result.returncode, 0, result.stderr)

    def test_both_ends_share_the_wire(self) -> None:
        swift = SWIFT.read_text(encoding="utf-8")
        pairs = {
            "kPort": "port", "kVersion": "version", "kGuestHelloMagic": "guestHelloMagic",
            "kHostHelloMagic": "hostHelloMagic", "kRequestMagic": "requestMagic", "kReplyMagic": "replyMagic",
            "kMaxSide": "maximumSide", "kMaxTiles": "maximumTiles", "kMaxReplyBytes": "maximumReplyBytes",
        }
        for native, swift_name in pairs.items():
            self.assertEqual(header_constant(self.header, native), swift_constant(swift, swift_name),
                             f"{native} and CaptureProtocol.{swift_name}")
        self.assertEqual(header_constant(self.header, "kSidebandMagic"), 0x4C4F484B, "the composer's KHOL magic")

    def test_waits_are_bounded(self) -> None:
        self.assertEqual(header_constant(self.header, "kDisplayCaptureBudgetNs"), 500_000_000)
        self.assertEqual(header_constant(self.header, "kLayerCaptureBudgetNs"), 250_000_000)
        self.assertEqual(header_constant(self.header, "kMirrorGiveUpNs"), 1_000_000_000)


class HostCaptureWiringTests(unittest.TestCase):
    def test_only_an_output_with_host_pictures_asks(self) -> None:
        output = "\n".join(added_lines("services/surfaceflinger/CompositionEngine/src/Output.cpp"))
        self.assertIn(".hostPictures = outputState.hostPictures.get()", output)
        self.assertIn("if (outputState.hostPictures && outputState.hostTop)", output)
        layer = "\n".join(added_lines("services/surfaceflinger/LayerFE.cpp"))
        self.assertIn("if (targetSettings.hostPictures != nullptr)", layer,
                      "a layer asks for its region only when the output holds pictures")

    def test_region_sampling_and_physical_displays_never_ask(self) -> None:
        flinger = "\n".join(added_lines("services/surfaceflinger/SurfaceFlinger.cpp"))
        self.assertIn("std::holds_alternative<std::monostate>(args.captureTypeVariant)", flinger,
                      "region sampling never asks")
        self.assertIn("if (!display->isVirtual()) continue;", flinger, "only virtual displays mirror")
        self.assertIn('base::GetBoolProperty("sys.idroid.drawing"s, true)', flinger,
                      "a capture fails at once while the host holds the display")

    def test_only_the_host_is_accepted(self) -> None:
        stream = "\n".join(added_lines("services/surfaceflinger/HostCapture.cpp"))
        self.assertIn("peer.svm_cid != VMADDR_CID_HOST", stream)

    def test_surfaceflinger_may_listen_on_vsock(self) -> None:
        policy = REPOSITORY / "android/lineage-24/overlay/sepolicy/system_ext/private/surfaceflinger_host_capture.te"
        text = policy.read_text(encoding="utf-8")
        self.assertIn("typeattribute surfaceflinger unconstrained_vsock_violators;", text)
        self.assertRegex(text, r"allow surfaceflinger self:vsock_socket \{[^}]*\blisten\b[^}]*\}")


if __name__ == "__main__":
    unittest.main()
