#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Run the stream relay's framing and options suites on the host, and their mutants.

The relay (android/lineage-24/overlay/stream_relay) is header-only apart from its main; each suite
compiles one header with the host's clang++ and runs it under a time and memory bound. With
--mutants every mutant must fail its suite at its named assertion. Without clang++ the test skips
(77)."""

from __future__ import annotations

import argparse
import shutil
import subprocess
import tempfile
import time
from pathlib import Path
from typing import TextIO

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
RELAY = ROOT / "android/lineage-24/overlay/stream_relay"
HARNESS = HERE / "stream_relay"
SKIP = 77
SUITES = ("frame", "options")
MUTANTS = {
    "length": ("frame", " || length > profile_.maximum - 4", "", "reject oversized length"),
    "hangup": (
        "frame",
        "if (monitorClosed != hostClosed)",
        "if (!monitorClosed && !hostClosed)",
        "complete final frame lost at hang-up",
    ),
    "app-start": (
        "options",
        "appId >= kAppStart",
        "appId >= kAppStart - 1",
        "UID outside the application range",
    ),
    "app-end": (
        "options",
        "appId <= kAppEnd",
        "appId <= kAppEnd + 1",
        "UID outside the application range",
    ),
    "app-without-type": (
        "options",
        "options.peerApp && options.peerType.empty()",
        "false",
        "app requires a type",
    ),
    "secondary-user": (
        "options",
        " && (!options.peerUserZero || uid < kUserOffset)",
        "",
        "user-zero speech denies other users and other domains",
    ),
    "repeat-option": (
        "options",
        'option == "--hold-host" && !options.holdHost',
        'option == "--hold-host"',
        "repeated hold",
    ),
    "held-deadline": (
        "options",
        "arrival == HostArrival::resetWithDeadline ?",
        "(arrival == HostArrival::resetWithDeadline || arrival == HostArrival::resetAndHold) ?",
        "a held host has no replacement deadline",
    ),
    "unrequested-hold": (
        "options",
        "return HostArrival::drop;",
        "return HostArrival::adopt;",
        "ordinary host arrival",
    ),
    "type-only-default": (
        "options",
        'context == "u:r:system_server:s0"',
        'contextType(context) == "system_server"',
        "the default requires the exact SELinux context",
    ),
    "guest-first": (
        "options",
        "return arrival == HostArrival::adopt || arrival == HostArrival::replaceHeld;",
        "return arrival == HostArrival::replaceHeld;",
        "adopt the first queued host before accepting the guest",
    ),
}


def mutate(code: str, before: str, after: str) -> str:
    if code.count(before) != 1:
        raise RuntimeError(f"stream relay mutant is missing its unique site: {before!r}")
    return code.replace(before, after)


def run_bounded(command: list[str], work: Path, stderr: TextIO | None = None) -> int:
    # A hostile length mutant must also stay within the RSS bound.
    deadline = time.monotonic() + 15
    peak = 0
    with subprocess.Popen(command, cwd=work, stdin=subprocess.DEVNULL, stderr=stderr) as child:
        while child.poll() is None:
            rss = subprocess.run(
                ["ps", "-o", "rss=", "-p", str(child.pid)],
                stdin=subprocess.DEVNULL,
                capture_output=True,
                text=True,
                timeout=2,
                check=False,
            ).stdout.strip()
            if rss:
                peak = max(peak, int(rss))
            if peak > 512 * 1024 or time.monotonic() > deadline:
                child.kill()
                raise RuntimeError("stream relay test exceeded its time or memory limit")
            time.sleep(0.2)
    print(f"stream relay test peak sampled RSS: {peak} KiB", flush=True)
    return child.returncode


def run_suites(clang: str, work: Path, mutant: str | None, stderr: TextIO | None = None) -> int:
    headers = RELAY
    suites = SUITES
    if mutant:
        suite, before, after, _ = MUTANTS[mutant]
        suites = (suite,)
        headers = work
        header = f"{suite}.hpp"
        (work / header).write_text(mutate((RELAY / header).read_text(), before, after))

    for suite in suites:
        name = f"relay_{suite}_test"
        executable = work / name
        subprocess.run(
            [
                clang,
                "-std=c++20",
                "-Wall",
                "-Wextra",
                "-Werror",
                "-I",
                str(headers),
                "-I",
                str(RELAY),
                str(HARNESS / f"{name}.cpp"),
                "-o",
                str(executable),
            ],
            cwd=work,
            stdin=subprocess.DEVNULL,
            check=True,
            timeout=45,
        )
        outcome = run_bounded([str(executable)], work, stderr)
        if outcome:
            return outcome
    return 0


def check_mutants(clang: str, work: Path) -> None:
    for mutant, (suite, _, _, assertion) in MUTANTS.items():
        directory = work / mutant
        directory.mkdir()
        with tempfile.TemporaryFile(mode="w+") as errors:
            outcome = run_suites(clang, directory, mutant, errors)
            errors.seek(0)
            diagnostic = errors.read().strip()
        label = " options" if suite == "options" else ""
        if outcome != 1 or diagnostic != f"FAIL stream relay{label}: {assertion}":
            raise RuntimeError(
                f"{mutant}: expected failure at {assertion!r}, got exit {outcome}: {diagnostic!r}"
            )
        print(f"PASS {mutant} killed by {assertion}", flush=True)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    selection = parser.add_mutually_exclusive_group()
    selection.add_argument("--mutant", choices=MUTANTS)
    selection.add_argument("--mutants", action="store_true")
    args = parser.parse_args()

    clang = shutil.which("clang++")
    if clang is None:
        print("SKIP the stream relay suites require clang++")
        return SKIP
    with tempfile.TemporaryDirectory(prefix="stream-relay-") as directory:
        work = Path(directory)
        if args.mutants:
            check_mutants(clang, work)
            return 0
        return run_suites(clang, work, args.mutant)


if __name__ == "__main__":
    raise SystemExit(main())
