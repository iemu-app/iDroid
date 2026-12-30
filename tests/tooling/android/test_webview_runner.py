#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""The WebView runner without a guest: the probe application's cases, its reading of the probe's result and its
verdict.

run_android_webview.py runs the WebView probe (tests/integration/android/webview) on a running guest and judges the
verdict of each case the probe writes. The cases here are held to the probe's own list, and the verdict to results
of the shape the probe writes.
"""

from __future__ import annotations

__import__("sys").dont_write_bytecode = True

import importlib.util
import json
import re
import sys
import unittest
from pathlib import Path

TESTS = Path(__file__).resolve().parents[2]
INTEGRATION = TESTS / "integration/android"
SPEC = importlib.util.spec_from_file_location("run_android_webview", INTEGRATION / "run_android_webview.py")
assert SPEC is not None and SPEC.loader is not None
runner = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = runner
SPEC.loader.exec_module(runner)

PROBE = INTEGRATION / "webview/app"
CASES = PROBE / "src/org/example/andarium/webviewprobe/Cases.java"


def case(name: str, status: str = "pass", **fields) -> dict:
    return {"name": name, "kind": "check", "network": False, "status": status, "detail": "", "ms": 10, **fields}


class ProbeCases(unittest.TestCase):
    def test_every_case_has_a_name_of_its_own(self) -> None:
        names = re.findall(r'new Spec\("([^"]+)"', CASES.read_text())
        self.assertGreater(len(names), 40)
        self.assertEqual(len(names), len(set(names)), "a case name appears twice")
        for name in names:
            self.assertRegex(name, r"^[a-z0-9.-]+$")

    def test_the_runner_names_every_step_of_the_probe(self) -> None:
        steps = re.findall(r'new Spec\("([^"]+)"[^\n]*\)\.step\(\)', CASES.read_text())
        self.assertEqual([name for name, _ in runner.DATA_STEPS], steps)

    def test_the_pages_the_cases_load_are_the_probes_assets(self) -> None:
        source = CASES.read_text()
        assets = {path.name for path in (PROBE / "assets/www").iterdir()}
        pages = re.findall(r'(?:static final String [A-Z0-9]+|String url) = Run\.ORIGIN \+ "/([a-z0-9]+\.html)"', source)
        self.assertGreater(len(pages), 3)
        for page in pages:
            self.assertIn(page, assets)


class Result(unittest.TestCase):
    def test_a_result_being_written_is_not_read(self) -> None:
        self.assertIsNone(runner.parse_result(""))
        self.assertIsNone(runner.parse_result("{\"done\": false"))
        self.assertIsNone(runner.parse_result("[]"))
        self.assertEqual(runner.parse_result(json.dumps({"done": False, "cases": []}))["cases"], [])

    def test_passed_and_skipped_cases_hold(self) -> None:
        result = {"done": True, "queued": ["a", "b"], "cases": [case("a"), case("b", "skip")]}
        self.assertEqual(runner.verdict(result), [])

    def test_a_failed_case_and_a_case_without_a_verdict_fail(self) -> None:
        result = {"done": False, "queued": ["a", "b", "c"], "cases": [case("a"), case("b", "fail", detail="no")]}
        self.assertEqual(runner.verdict(result), ["b: no", "c: no verdict"])

    def test_the_runs_of_the_probe_are_judged_as_one(self) -> None:
        result = runner.merged([{"provider": "p", "done": True, "queued": ["a"], "cases": [case("a")]},
                                {"provider": "p", "done": False, "queued": ["b", "c"], "cases": [case("b", "fail")]}])
        self.assertEqual((result["provider"], result["done"]), ("p", False))
        self.assertEqual(runner.verdict(result), ["b: ", "c: no verdict"])

    def test_a_questions_answer_is_printed(self) -> None:
        line = runner.line(case("question.x", kind="question", answer="secure=true", detail="secure=true"))
        self.assertTrue(line.startswith("case question.x pass 10ms"))
        self.assertTrue(line.endswith("answer=secure=true"))
        self.assertNotIn("answer=", runner.line(case("features", answer="A,B")))


if __name__ == "__main__":
    unittest.main(verbosity=2)
