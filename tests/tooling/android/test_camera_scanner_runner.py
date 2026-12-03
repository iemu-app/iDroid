#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""The scanner camera runner without a guest: its cases against the probe application's own parsing of them, its
reading of the probe's result and its verdict for each step.

run_android_camera_scanner.py boots a release, runs the Camera2 probe (tests/integration/android/camera2) through
the combinations a QR code scanner makes and judges what each target received. The cases here are held to the
outputs the probe's activity accepts, and the verdict to results of the shape the probe writes.
"""

from __future__ import annotations

__import__("sys").dont_write_bytecode = True

import importlib.util
import json
import re
import shlex
import sys
import unittest
from pathlib import Path

TESTS = Path(__file__).resolve().parents[2]
INTEGRATION = TESTS / "integration/android"
sys.path.insert(0, str(INTEGRATION))
SPEC = importlib.util.spec_from_file_location("run_android_camera_scanner", INTEGRATION / "run_android_camera_scanner.py")
assert SPEC is not None and SPEC.loader is not None
runner = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = runner
SPEC.loader.exec_module(runner)

PROBE = INTEGRATION / "camera2"
ACTIVITY = PROBE / "app/src/org/example/andarium/camera2probe/ScannerActivity.java"


def good_step(index: int, outputs: str, seconds: float = 6.0) -> dict:
    kinds = [output.split("=", 1)[0] for output in outputs.split("+")]
    return {
        "step": index, "outputs": f"[{outputs}]", "configured": True, "seconds": seconds,
        "preview_frames": 150 if "preview" in kinds else 0,
        "yuv_frames": 120 if "yuv" in kinds else 0, "yuv_bad": 0,
        "yuv_live": 115 if "yuv" in kinds else 0, "yuv_changed": 110 if "yuv" in kinds else 0,
        "yuv_layout": "y 640/1 u 640/2 v 640/2", "yuv_problem": "",
        "results": 170, "failures": 0, "lost_preview": 0, "lost_yuv": 0, "lost_jpeg": 0,
        "jpeg_bytes": 812345 if "jpeg" in kinds else 0, "first_preview_ms": 400, "first_yuv_ms": 380,
    }


def good_result(case) -> dict:
    steps = [good_step(index, "+".join(outputs)) for index, outputs in enumerate(runner.step_outputs(case.steps))]
    return {"state": "done", "camera": "0", "level": 0, "preview_size": "1440x1080", "steps": steps}


class Cases(unittest.TestCase):
    def test_cases_are_outputs_the_probe_accepts(self) -> None:
        source = ACTIVITY.read_text()
        kinds = re.search(r'Arrays\.asList\(("[a-z]+"(?:, "[a-z]+")*)\)\.contains\(kind\)', source)
        self.assertIsNotNone(kinds, "the probe lists the output kinds it accepts")
        accepted = set(re.findall(r'"([a-z]+)"', kinds.group(1)))
        names = set()
        for case in runner.CASES:
            self.assertNotIn(case.name, names)
            names.add(case.name)
            for outputs in runner.step_outputs(case.steps):
                for output in outputs:
                    kind, _, size = output.partition("=")
                    self.assertIn(kind, accepted, case.name)
                    if kind == "yuv":
                        self.assertRegex(size, r"^\d+x\d+$", case.name)
            self.assertRegex(case.preview, r"^(|view|\d+x\d+)$", case.name)

    def test_cases_cover_what_a_scanner_makes(self) -> None:
        combinations = {frozenset(output.split("=", 1)[0] for output in outputs)
                        for case in runner.CASES for outputs in runner.step_outputs(case.steps)}
        for wanted in ({"preview", "yuv"}, {"preview", "yuv", "jpeg"}, {"yuv"}, {"surfaceview", "yuv"}):
            self.assertIn(frozenset(wanted), combinations)
        sizes = {output for case in runner.CASES for outputs in runner.step_outputs(case.steps) for output in outputs}
        self.assertTrue({"yuv=640x480", "yuv=1280x720"} <= sizes)
        self.assertTrue(any(len(runner.step_outputs(case.steps)) > 1 for case in runner.CASES))

    def test_case_names_parse(self) -> None:
        self.assertEqual(runner.case_by_name("yuv640").steps, "yuv=640x480")
        with self.assertRaises(Exception):
            runner.case_by_name("nothing")

    def test_probe_writes_the_keys_the_verdict_reads(self) -> None:
        source = ACTIVITY.read_text()
        written = set(re.findall(r'step\.put\("([a-z_]+)"', source)) | set(re.findall(r'result\.put\("([a-z_]+)"', source))
        for key in good_step(0, "preview+yuv=640x480+jpeg"):
            self.assertIn(key, written)
        for key in ("state", "steps", "error", "preview_size"):
            self.assertIn(key, written)


class Verdict(unittest.TestCase):
    def test_good_results_pass(self) -> None:
        for case in runner.CASES:
            result = runner.parse_result(json.dumps(good_result(case)))
            self.assertEqual(runner.check_result(case, result), [], case.name)

    def test_a_session_that_was_not_configured_fails(self) -> None:
        case = runner.case_by_name("preview+yuv640")
        result = {"state": "error", "error": "configure: step 0 [preview, yuv=640x480] was not configured",
                  "failed_step": 0, "steps": []}
        problems = runner.check_result(case, result)
        self.assertEqual(len(problems), 1)
        self.assertIn("not configured", problems[0])

    def test_a_target_without_frames_fails(self) -> None:
        case = runner.case_by_name("preview+yuv720")
        result = good_result(case)
        result["steps"][0]["yuv_frames"] = 0
        result["steps"][0]["yuv_live"] = 0
        result["steps"][0]["yuv_changed"] = 0
        problems = runner.check_result(case, result)
        self.assertTrue(any("analysis received 0 images" in problem for problem in problems), problems)
        result = good_result(case)
        result["steps"][0]["preview_frames"] = 3
        self.assertTrue(any("preview received 3 frames" in problem for problem in runner.check_result(case, result)))

    def test_failed_captures_and_lost_buffers_fail(self) -> None:
        case = runner.case_by_name("preview+yuv640")
        for key in ("failures", "lost_preview", "lost_yuv"):
            result = good_result(case)
            result["steps"][0][key] = 4
            self.assertEqual(len(runner.check_result(case, result)), 1, key)

    def test_black_still_or_wrong_images_fail(self) -> None:
        case = runner.case_by_name("yuv640")
        result = good_result(case)
        result["steps"][0]["yuv_live"] = 10
        self.assertTrue(any("hold a picture" in problem for problem in runner.check_result(case, result)))
        result = good_result(case)
        result["steps"][0]["yuv_changed"] = 0
        self.assertTrue(any("never changed" in problem for problem in runner.check_result(case, result)))
        result = good_result(case)
        result["steps"][0]["yuv_bad"] = 2
        result["steps"][0]["yuv_problem"] = "size 1280x720"
        self.assertTrue(any("size 1280x720" in problem for problem in runner.check_result(case, result)))

    def test_a_missing_still_fails(self) -> None:
        case = runner.case_by_name("preview+yuv640+jpeg")
        result = good_result(case)
        result["steps"][0]["jpeg_bytes"] = 0
        self.assertEqual(runner.check_result(case, result), ["step 0 (preview+yuv=640x480+jpeg): no JPEG still arrived"])

    def test_a_camera_error_midway_names_the_steps(self) -> None:
        case = runner.case_by_name("rebind")
        result = good_result(case)
        result["state"] = "error"
        result["error"] = "camera: error 4"
        result["steps"] = result["steps"][:1]
        problems = runner.check_result(case, result)
        self.assertEqual(problems, ["the probe ended with 'error': camera: error 4"])

    def test_a_rate_below_the_floor_fails(self) -> None:
        case = runner.case_by_name("yuv720")
        result = good_result(case)
        result["steps"][0]["results"] = int(runner.MINIMUM_FPS * 6) - 1
        self.assertTrue(any("capture results" in problem for problem in runner.check_result(case, result)))

    def test_a_camera_layer_reported_as_decoded_video_fails(self) -> None:
        # The launcher's display log of a SurfaceView preview on an image whose composer took every NV12 layer for decoded
        # video: shadow records on a host that composes nothing itself, a layer to show on one that shows video.
        log = "\n".join([
            "uml-display 95.001 display layers scanout=0 count=0 shadow=1",
            "uml-display 95.011 video shadow layer=2147483698 resource=247 address=0x2ff16000 miss=not-decoded",
            "uml-display 95.012 flush kind=2d resource=2 damage=720x1280+0+0 path=cpu",
            "uml-display 95.024 host video layer=2147483698 resource=249 miss",
        ])
        records = runner.video_records(log)
        self.assertEqual(len(records), 2)
        case = runner.case_by_name("surfaceview+yuv720")
        problems = runner.check_result(case, good_result(case), records)
        self.assertEqual(len(problems), 1)
        self.assertIn("decoded video (2 records)", problems[0])
        self.assertEqual(runner.check_result(case, good_result(case), runner.video_records(log.splitlines()[0])), [])

    def test_the_steps_reach_the_shell_as_one_word(self) -> None:
        # The guest's shell would end the command at the first ";" of a case of several steps.
        for case in runner.CASES:
            words = shlex.split(runner.start_command(case))
            self.assertEqual(words[:5], ["am", "start", "-W", "-n", runner.COMPONENT])
            self.assertEqual(words[words.index("steps") + 1], case.steps, case.name)
            if case.preview:
                self.assertEqual(words[words.index("preview") + 1], case.preview, case.name)
            else:
                self.assertNotIn("preview", words)

    def test_results_that_are_not_the_probes_are_refused(self) -> None:
        with self.assertRaises(runner.Failure):
            runner.parse_result("not json")
        with self.assertRaises(runner.Failure):
            runner.parse_result(json.dumps({"state": "done"}))


class Package(unittest.TestCase):
    def test_the_build_script_names_the_probe(self) -> None:
        script = (PROBE / "build-apk.sh").read_text()
        self.assertIn(f"package: name='{runner.PACKAGE}'", script)
        manifest = (PROBE / "app/AndroidManifest.xml").read_text()
        self.assertIn(f'package="{runner.PACKAGE}"', manifest)
        self.assertIn('android:name=".ScannerActivity"', manifest)
        self.assertEqual(runner.COMPONENT, f"{runner.PACKAGE}/.ScannerActivity")


if __name__ == "__main__":
    unittest.main()
