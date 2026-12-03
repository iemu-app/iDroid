#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""The guest's composer reports to the host as decoded video only a buffer the video decoder wrote.

Route p0017's composer topics name the layers that show decoded video to the host: on a host of version 2 as
shadow records the guest still composes, on a host of version 3 (the iOS application, which shows decoded video
itself) as layers the composer leaves to the host, clearing its own frame where they lie. The camera's frames are
NV12 as well, so a rule on the format alone hands a camera preview in a SurfaceView to a host that has no picture
for it, and the preview shows nothing there. The rule is a buffer of NV12 or P010 allocated with the decoder's
gralloc usage (VIDEO_DECODER), which the buffer information carries from the mapper's metadata; the shadow
records and the layers left to the host both follow it. run_android_camera_scanner.py checks the outcome on a
guest (no camera layer reaches the launcher's display log as video).

The stock source is not in this repository, so this row is a structural check of what the series' patches add;
nothing here builds or boots anything.
"""

from __future__ import annotations

__import__("sys").dont_write_bytecode = True

import os
from pathlib import Path
import re
import unittest

REPOSITORY = Path(__file__).resolve().parents[3]
SERIES = Path(os.environ.get("UML_COMPOSER_SERIES") or REPOSITORY / "android/lineage-24/patches/projects/p0017/series")
DISPLAY = "hwc/HwcDisplay.cpp"
BUFFER_INFO = "bufferinfo/BufferInfo.h"
MAPPER = "bufferinfo/BufferInfoMapperMetadata.cpp"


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


def function_body(lines: list[str], signature: str) -> str:
    """The added lines of a function, from its signature to the closing brace at the start of a line."""
    start = next((index for index, line in enumerate(lines) if line.startswith(signature)), None)
    if start is None:
        raise AssertionError(f"the series adds no {signature!r}")
    end = next(index for index in range(start, len(lines)) if lines[index] == "}")
    return "\n".join(lines[start:end + 1])


class ComposerVideoLayerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.display = added_lines(DISPLAY)

    def test_a_decoded_picture_is_a_buffer_the_decoder_wrote(self) -> None:
        rule = function_body(self.display, "bool IsDecodedVideoBuffer(const BufferInfo &bi)")
        self.assertRegex(rule, r"bi\.format == DRM_FORMAT_NV12 \|\| bi\.format == DRM_FORMAT_P010")
        self.assertRegex(rule, r"kDecoderUsage = static_cast<uint64_t>\(\s*"
                               r"aidl::android::hardware::graphics::common::BufferUsage::VIDEO_DECODER\)")
        self.assertRegex(rule, r"\(bi\.usage & kDecoderUsage\) != 0")
        self.assertIn("#include <aidl/android/hardware/graphics/common/BufferUsage.h>", self.display)

    def test_the_shadow_records_and_the_host_video_follow_the_rule(self) -> None:
        shadow = function_body(self.display, "bool IsDecodedVideoLayer(const HwcLayer &layer)")
        self.assertIn("IsDecodedVideoBuffer(*bi)", shadow)
        host = function_body(self.display, "bool IsHostVideoCandidate(const HwcLayer &layer)")
        self.assertIn("IsDecodedVideoBuffer(*bi)", host)

    def test_no_layer_is_video_by_its_format_alone(self) -> None:
        rule = function_body(self.display, "bool IsDecodedVideoBuffer(const BufferInfo &bi)").splitlines()
        by_format = [line for line in self.display if re.search(r"DRM_FORMAT_(NV12|P010)", line) and line not in rule]
        self.assertEqual(by_format, [], "a format test outside the decoder's rule")

    def test_the_buffer_information_carries_the_usage(self) -> None:
        self.assertTrue(any(re.fullmatch(r"\s*uint64_t usage;", line) for line in added_lines(BUFFER_INFO)))
        self.assertIn("  bi.usage = usage;", added_lines(MAPPER))


if __name__ == "__main__":
    unittest.main()
