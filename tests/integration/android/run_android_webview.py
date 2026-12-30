#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""The WebView API that applications use answers as Android's WebView does, on a running guest whose WebViews are
the host's web views (iDroid's WebView provider and a host that offers the ``webview`` service: Andarium on iOS).

The runner installs the probe application (tests/integration/android/webview, ``--probe-apk``) with its runtime
permissions granted, starts it with the cases asked for and reads its ``files/result.json`` until every case has a
verdict. Each case is one WebView API or callback with the result an application expects; a question case records
what the device's web view answers (a secure context, service workers, a Tauri-style application). The probe serves
its own pages (an https origin through ``shouldInterceptRequest``, and the base URL of ``loadDataWithBaseURL``);
network cases reach the Internet and run only with ``--network``. Without ``--case``, or with ``--case data``, the
probe then runs once more for each step of what happens to the pages' data: it is there after the application was
stopped, and gone after Android cleared the application's data. It prints one line per case, writes the whole
result with ``--json``, and fails when a case fails. A skipped case (a device without a camera, a feature the
provider does not offer) does not fail the run.

Every wait has a deadline. The guest is reached through the shared adb server, always named with ``-s``. The probe is
uninstalled at the end unless ``--keep`` is given.

usage: run_android_webview.py --serial HOST:PORT --probe-apk APK [--case NAME ...] [--network] [--json FILE]
"""

from __future__ import annotations

# Standalone runners must not leave source-adjacent bytecode caches.
__import__("sys").dont_write_bytecode = True

import argparse
import json
import pathlib
import subprocess
import sys
import time

PACKAGE = "org.example.andarium.webviewprobe"
COMPONENT = f"{PACKAGE}/.ProbeActivity"
RESULT = "files/result.json"
COMMAND_SECONDS = 120
# The probe's deadline for a case is at most 30 s; the run as a whole gets this much a case, plus the start.
CASE_SECONDS = 35
START_SECONDS = 60
POLL_SECONDS = 2
# The data cases, and what happens to the application before each.
DATA_STEPS = (("data.keep", None), ("data.kept", "am force-stop"), ("data.cleared", "pm clear"))


class Failure(Exception):
    """A step of the run that did not work."""


class Guest:
    """A running guest named by its adb serial."""

    def __init__(self, adb: str, serial: str) -> None:
        self.adb, self.serial = adb, serial

    def run(self, *arguments: str, check: bool = True, timeout: int = COMMAND_SECONDS) -> str:
        try:
            done = subprocess.run([self.adb, "-s", self.serial, *arguments], stdin=subprocess.DEVNULL,
                                  stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=timeout)
        except subprocess.TimeoutExpired:
            raise Failure(f"adb {' '.join(arguments)} took more than {timeout} s") from None
        if check and done.returncode != 0:
            raise Failure(f"adb {' '.join(arguments)} failed ({done.returncode}): "
                          f"{done.stderr.decode(errors='replace').strip()}")
        return done.stdout.decode(errors="replace")

    def shell(self, command: str, check: bool = True) -> str:
        return self.run("shell", command, check=check)


def parse_result(text: str) -> dict | None:
    """The probe's result.json; None while it is missing or being replaced."""
    try:
        result = json.loads(text)
    except json.JSONDecodeError:
        return None
    if not isinstance(result, dict) or not isinstance(result.get("cases"), list):
        return None
    return result


def line(case: dict) -> str:
    """One case as the runner prints it."""
    answer = f" answer={case['answer']}" if "answer" in case and case.get("kind") == "question" else ""
    return f"case {case.get('name')} {case.get('status')} {case.get('ms', 0)}ms {case.get('detail', '')}{answer}"


def verdict(result: dict) -> list[str]:
    """What failed, one sentence each; none when the run holds."""
    problems = [f"{case.get('name')}: {case.get('detail')}" for case in result.get("cases", [])
                if case.get("status") == "fail"]
    named = {case.get("name") for case in result.get("cases", [])}
    problems += [f"{name}: no verdict" for name in result.get("queued", []) if name not in named]
    return problems


def merged(results: list[dict]) -> dict:
    """The results of the probe's runs as one."""
    return {**results[0], "done": all(result.get("done") for result in results),
            "queued": [name for result in results for name in result.get("queued", [])],
            "cases": [case for result in results for case in result["cases"]]}


def probe(guest: Guest, cases: list[str], network: bool) -> dict:
    """The result of one run of the probe, its cases printed as they end."""
    guest.shell(f"am force-stop {PACKAGE}")
    guest.shell(f"run-as {PACKAGE} rm -f {RESULT}", check=False)
    start = ["am", "start", "-W", "-n", COMPONENT]
    if cases:
        start += ["--es", "cases", ",".join(cases)]
    if network:
        start += ["--ez", "network", "true"]
    guest.shell(" ".join(start))
    deadline = time.monotonic() + START_SECONDS
    result: dict | None = None
    printed = 0
    while time.monotonic() < deadline:
        text = guest.run("exec-out", "run-as", PACKAGE, "cat", RESULT, check=False)
        latest = parse_result(text)
        if latest is not None:
            result = latest
            if printed == 0 and not result["cases"]:
                deadline = time.monotonic() + START_SECONDS + CASE_SECONDS * len(result.get("queued", []))
            for case in result["cases"][printed:]:
                print(line(case), flush=True)
            if len(result["cases"]) > printed:
                # Each verdict moves the deadline: a case has its own.
                deadline = max(deadline, time.monotonic() + CASE_SECONDS)
            printed = len(result["cases"])
            if result.get("done"):
                break
        time.sleep(POLL_SECONDS)
    if result is None:
        raise Failure("the probe wrote no result")
    if not result.get("done"):
        print(f"the probe did not finish: {printed} of {len(result.get('queued', []))} cases", flush=True)
    return result


def run(options: argparse.Namespace) -> int:
    guest = Guest(options.adb, options.serial)
    if guest.shell("getprop sys.boot_completed").strip() != "1":
        raise Failure(f"{options.serial} has not completed its boot")
    provider = guest.shell("dumpsys webviewupdate", check=False)
    current = next((row.strip() for row in provider.splitlines() if "Current WebView package" in row), "")
    print(f"guest {options.serial}: {current or 'no WebView package reported'}", flush=True)
    guest.run("install", "-r", "-g", str(options.probe_apk), timeout=300)
    try:
        named = [case for case in options.case if case != "data"]
        results = [probe(guest, named, options.network)] if named or not options.case else []
        for name, before in DATA_STEPS if len(named) < len(options.case) or not options.case else ():
            if before:
                guest.shell(f"{before} {PACKAGE}")
            results.append(probe(guest, [name], False))
        result = merged(results)
        if options.json:
            options.json.write_text(json.dumps(result, indent=2) + "\n")
        problems = verdict(result)
        counts = {status: sum(1 for case in result["cases"] if case.get("status") == status)
                  for status in ("pass", "fail", "skip")}
        print(f"provider {result.get('provider')}: {counts['pass']} passed, {counts['fail']} failed, "
              f"{counts['skip']} skipped", flush=True)
        for problem in problems:
            print(f"FAIL {problem}", flush=True)
        return 1 if problems else 0
    finally:
        guest.shell(f"am force-stop {PACKAGE}", check=False)
        if not options.keep:
            guest.run("uninstall", PACKAGE, check=False)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--serial", required=True, help="a running guest whose WebViews the host shows (host:port)")
    parser.add_argument("--probe-apk", type=pathlib.Path, required=True,
                        help="the probe application (tests/integration/android/webview/build-apk.sh)")
    parser.add_argument("--adb", default="adb", help="adb client to use")
    parser.add_argument("--case", action="append", default=[], help="a case to run (repeatable), or data for the data steps; all by default")
    parser.add_argument("--network", action="store_true", help="also run the cases that reach the Internet")
    parser.add_argument("--json", type=pathlib.Path, help="write the probe's whole result here")
    parser.add_argument("--keep", action="store_true", help="leave the probe installed")
    options = parser.parse_args()
    if not options.probe_apk.is_file():
        parser.error(f"{options.probe_apk} is not a file")
    try:
        return run(options)
    except Failure as problem:
        print(f"FAIL {problem}", file=sys.stderr, flush=True)
        return 1


if __name__ == "__main__":
    sys.exit(main())
