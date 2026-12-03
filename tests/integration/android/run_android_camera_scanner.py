#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""An application that shows the camera in part of its own screen and reads it as it goes (a QR code scanner) gets
frames on every target, through Camera2.

Such applications (CameraX's Preview with ImageAnalysis, or Camera2 directly) open the back camera, show a preview
in a view that covers part of the screen, and analyse YUV_420_888 images of 640x480 or 1280x720 from an ImageReader
beside it, both targets of one repeating request; some add a JPEG output for a still. The runner boots the release
with the launcher's synthetic camera and the layout the launcher composes from it (``--camera-layout=auto``, as the
iOS runtime does), installs the probe application (tests/integration/android/camera2, ``--probe-apk``), and runs
each case of CASES on camera 0: the probe makes a capture session for each step on one open camera, each while the
previous one still streams, and writes what each target received. For every step it checks:

- the session was configured and the camera neither failed nor disconnected;
- each target of the repeating request received frames (at least MINIMUM_FPS a second of the step), with no
  failed capture and no lost buffer;
- every analysis image is YUV_420_888 of the size asked, with three planes whose strides cover the picture, most
  of them hold a picture (not black or flat) and the pictures change;
- a step with a JPEG output delivered the still it asked for;
- the guest's composer reported no layer of the case to the host as decoded video. A camera's preview in a SurfaceView
  is an NV12 layer like a decoded video's, and a host that shows decoded video itself (the iOS application) would
  show nothing where a preview it was handed lies; the launcher's display log (``UML_GPU_DISPLAY_ACTIVITY_LOG``,
  which the runner sets) records every such report, on any host.

Every wait has a deadline. The guest's launcher is stopped through its own process on any exit, and the guest is
reached through the shared adb server, always named with ``-s``. The runner is opt-in: it needs the macos-android17
executable, an installed release, an adb client and the probe application.

usage: run_android_camera_scanner.py --emulator uml-darwin-android17 [--release DIR] --probe-apk APK
       [--camera-profile tablet|phone] [--case NAME ...]
"""

from __future__ import annotations

# Standalone runners must not leave source-adjacent bytecode caches.
__import__("sys").dont_write_bytecode = True

import argparse
import json
import os
import pathlib
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import time
from dataclasses import dataclass

import run_android_camera as rac

PACKAGE = "org.example.andarium.camera2probe"
COMPONENT = f"{PACKAGE}/.ScannerActivity"
RESULT = "files/result.json"
CAMERA = "0"
STEP_SECONDS = 6
# What a target of the repeating request receives at the least, in frames a second of the step: the camera runs at
# 30, and an emulated guest's preview and analysis keep up with a fraction of it.
MINIMUM_FPS = 3.0
# A step's analysis images hold a picture, most of them: the first ones after a start are the host's black frames.
MINIMUM_LIVE_SHARE = 0.5
# The probe's own deadline beyond its steps: opening the camera and configuring each session.
CASE_GRACE_SECONDS = 60
COMMAND_SECONDS = 120
# How long the display takes to leave the probe's window after it stops.
SETTLE_SECONDS = 2
# The launcher's display log names each layer the guest's composer reported as decoded video: a shadow record, which the
# guest composes itself, or a layer the host is to show.
DISPLAY_LOG_VARIABLE = "UML_GPU_DISPLAY_ACTIVITY_LOG"
VIDEO_RECORD = re.compile(r"^uml-display \S+ (video shadow layer=|host video layer=)")


@dataclass(frozen=True)
class Case:
    name: str
    steps: str  # the probe's "steps" extra
    preview: str = ""  # the probe's "preview" extra: a buffer size, "view", or CameraX's choice


# The combinations a scanner makes: CameraX's Preview with ImageAnalysis at its two usual sizes, with ImageCapture
# beside them, analysis alone, a SurfaceView preview, a preview whose buffer is the view's own size, and the
# reconfigurations CameraX makes while the camera streams when use cases are bound one after another.
CASES = (
    Case("preview+yuv640", "preview+yuv=640x480"),
    Case("preview+yuv720", "preview+yuv=1280x720"),
    Case("preview+yuv640+jpeg", "preview+yuv=640x480+jpeg"),
    Case("preview1080+yuv720+jpeg", "preview+yuv=1280x720+jpeg", "1920x1080"),
    Case("yuv640", "yuv=640x480"),
    Case("yuv720", "yuv=1280x720"),
    Case("surfaceview+yuv720", "surfaceview+yuv=1280x720"),
    Case("viewsized+yuv640", "preview+yuv=640x480", "view"),
    Case("rebind", "preview;preview+yuv=640x480;preview+yuv=1280x720+jpeg"),
)


class Failure(Exception):
    """A check of the run that did not hold."""


def case_by_name(name: str) -> Case:
    for case in CASES:
        if case.name == name:
            return case
    raise argparse.ArgumentTypeError(f"{name!r} is not a case ({', '.join(case.name for case in CASES)})")


def step_outputs(steps: str) -> list[list[str]]:
    """The outputs of each step, as the probe parses its "steps" extra: ``preview+yuv=640x480;yuv=1280x720``."""
    return [step.split("+") for step in steps.split(";")]


def parse_result(text: str) -> dict:
    """The probe's files/result.json."""
    try:
        result = json.loads(text)
    except json.JSONDecodeError as problem:
        raise Failure(f"the probe's result is not JSON ({problem}): {text[:200]!r}") from None
    if not isinstance(result, dict) or not isinstance(result.get("steps"), list):
        raise Failure(f"the probe's result has no steps: {text[:200]!r}")
    return result


def check_step(outputs: list[str], step: dict) -> list[str]:
    """What is wrong with one step the probe ran, one sentence each; none when it holds."""
    problems = []
    seconds = float(step.get("seconds", 0))
    minimum = max(1, int(MINIMUM_FPS * seconds))
    label = f"step {step.get('step')} ({'+'.join(outputs)})"
    if not step.get("configured"):
        return [f"{label}: the session was not configured"]
    kinds = [output.split("=", 1)[0] for output in outputs]
    repeating = [kind for kind in kinds if kind != "jpeg"]
    if repeating and step.get("results", 0) < minimum:
        problems.append(f"{label}: {step.get('results', 0)} capture results in {seconds:.1f} s, fewer than {minimum}")
    if step.get("failures", 0):
        problems.append(f"{label}: {step['failures']} captures failed")
    for name in ("lost_preview", "lost_yuv", "lost_jpeg"):
        if step.get(name, 0):
            problems.append(f"{label}: {step[name]} buffers lost ({name})")
    if "preview" in kinds and step.get("preview_frames", 0) < minimum:
        problems.append(f"{label}: the preview received {step.get('preview_frames', 0)} frames, fewer than {minimum}")
    if "yuv" in kinds:
        frames = step.get("yuv_frames", 0)
        if frames < minimum:
            problems.append(f"{label}: the analysis received {frames} images, fewer than {minimum}")
        if step.get("yuv_bad", 0):
            problems.append(f"{label}: {step['yuv_bad']} analysis images were wrong: {step.get('yuv_problem')}")
        if frames and step.get("yuv_live", 0) < MINIMUM_LIVE_SHARE * frames:
            problems.append(f"{label}: {step.get('yuv_live', 0)} of {frames} analysis images hold a picture")
        if frames > 1 and step.get("yuv_changed", 0) == 0:
            problems.append(f"{label}: the analysis images never changed")
    if "jpeg" in kinds and step.get("jpeg_bytes", 0) <= 0:
        problems.append(f"{label}: no JPEG still arrived")
    return problems


def video_records(text: str) -> list[str]:
    """The lines of the launcher's display log that name a layer the guest reported as decoded video."""
    return [line for line in text.splitlines() if VIDEO_RECORD.match(line)]


def check_result(case: Case, result: dict, video: list[str] | None = None) -> list[str]:
    """What is wrong with a case the probe ran, given the display log's video records made while it ran; none when it
    holds."""
    problems = []
    if video:
        problems.append(f"the guest's composer reported a layer of the camera's picture to the host as decoded video "
                        f"({len(video)} records), which a host that shows decoded video itself leaves empty: {video[0]!r}")
    if result.get("state") != "done":
        problems.append(f"the probe ended with {result.get('state')!r}: {result.get('error', 'no error stated')}")
    wanted = step_outputs(case.steps)
    steps = result["steps"]
    if len(steps) < len(wanted) and result.get("state") == "done":
        problems.append(f"the probe ran {len(steps)} of {len(wanted)} steps")
    for step in steps:
        index = step.get("step")
        if not isinstance(index, int) or not 0 <= index < len(wanted):
            problems.append(f"the probe reports a step {index!r} it was not asked for")
            continue
        problems += check_step(wanted[index], step)
    return problems


def summary(result: dict) -> str:
    lines = [f"  state {result.get('state')} preview {result.get('preview_size')} {result.get('error', '')}".rstrip()]
    for step in result.get("steps", []):
        lines.append(f"  step {step.get('step')} {step.get('outputs')}: results {step.get('results')} preview "
                     f"{step.get('preview_frames')} yuv {step.get('yuv_frames')} (live {step.get('yuv_live')}, "
                     f"changed {step.get('yuv_changed')}, bad {step.get('yuv_bad')}, {step.get('yuv_layout')}) "
                     f"jpeg {step.get('jpeg_bytes')} failures {step.get('failures')} lost "
                     f"{step.get('lost_preview')}/{step.get('lost_yuv')}/{step.get('lost_jpeg')} first "
                     f"{step.get('first_preview_ms')}/{step.get('first_yuv_ms')} ms in {step.get('seconds')} s")
    return "\n".join(lines)


def start_command(case: Case) -> str:
    """The guest shell's command that starts the probe on a case, each word quoted (a case of several steps holds
    the ";" that would otherwise end the command)."""
    extras = ["--es", "camera", CAMERA, "--es", "steps", case.steps, "--ei", "seconds", str(STEP_SECONDS)]
    if case.preview:
        extras += ["--es", "preview", case.preview]
    return " ".join(shlex.quote(word) for word in ["am", "start", "-W", "-n", COMPONENT, *extras])


def read_from(path: pathlib.Path, offset: int) -> tuple[str, int]:
    """What a log holds from `offset` on, and its end; nothing when there is no log yet."""
    try:
        with path.open("rb") as stream:
            stream.seek(offset)
            data = stream.read()
    except FileNotFoundError:
        return "", offset
    return data.decode(errors="replace"), offset + len(data)


def run_case(guest: rac.Guest, adb: str, case: Case, output: pathlib.Path) -> dict:
    guest.adb_run("shell", f"am force-stop {PACKAGE}")
    guest.adb_run("shell", f"run-as {PACKAGE} rm -f {RESULT} {RESULT}.tmp")
    guest.adb_run("shell", "input keyevent KEYCODE_WAKEUP")
    guest.adb_run("shell", "wm dismiss-keyguard")
    started = guest.adb_run("shell", start_command(case), timeout=COMMAND_SECONDS)
    print(f"{case.name}: {started.stdout.strip().splitlines()[-1:] or started.stdout!r}")
    deadline = time.monotonic() + len(step_outputs(case.steps)) * STEP_SECONDS + CASE_GRACE_SECONDS
    while time.monotonic() < deadline:
        guest.alive()
        if "result.json" in guest.adb_run("shell", f"run-as {PACKAGE} ls files").stdout:
            break
        time.sleep(1)
    else:
        raise Failure(f"{case.name}: the probe wrote no result within its deadline")
    text = subprocess.run([adb, "-s", guest.serial, "exec-out", "run-as", PACKAGE, "cat", RESULT],
                          stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                          timeout=COMMAND_SECONDS, check=False).stdout.decode(errors="replace")
    (output / f"{case.name}.json").write_text(text)
    guest.adb_run("shell", f"am force-stop {PACKAGE}")
    # The display shows the probe's window for a few frames after it stops: the reports of those belong to this case.
    time.sleep(SETTLE_SECONDS)
    return parse_result(text)


def save_log(guest: rac.Guest, adb: str, output: pathlib.Path) -> None:
    """The guest's whole log, the launcher's and its display log, kept in the output directory for a reading after the
    run; a guest that is gone is said, not raised."""
    try:
        text = subprocess.run([adb, "-s", guest.serial, "logcat", "-d", "-b", "all"], stdin=subprocess.DEVNULL,
                              stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=COMMAND_SECONDS,
                              check=False).stdout
        (output / "logcat.txt").write_bytes(text)
    except (subprocess.TimeoutExpired, OSError) as problem:
        print(f"(no guest log: {problem})", file=sys.stderr)
    for source, name in ((guest.log, "emulator.log"), (pathlib.Path(os.environ[DISPLAY_LOG_VARIABLE]), "display-activity.log")):
        try:
            if source.resolve() != (output / name).resolve():
                shutil.copyfile(source, output / name)
        except OSError as problem:
            print(f"(no {name}: {problem})", file=sys.stderr)


def build_parser() -> argparse.ArgumentParser:
    parser = rac.build_parser()
    parser.description = __doc__
    parser.add_argument("--probe-apk", type=pathlib.Path, required=True,
                        help="the probe application (tests/integration/android/camera2/build-apk.sh)")
    parser.add_argument("--case", dest="cases", type=case_by_name, action="append",
                        help="a case to run (default: every case); repeatable")
    parser.set_defaults(camera_profile="tablet", mode="live", layout=rac.AUTO_LAYOUT)
    return parser


def main() -> int:
    options = build_parser().parse_args()
    if options.mode != "live" or options.layout != rac.AUTO_LAYOUT:
        print("the runner runs a live session with the layout the launcher composes", file=sys.stderr)
        return 2
    if options.camera_profile not in ("tablet", "phone"):
        print("the runner needs a profile whose camera 0 is a back camera: tablet or phone", file=sys.stderr)
        return 2
    options.hardware_input = False
    plan = rac.make_plan(rac.auto_layout(options.camera_profile, False), options.camera_profile, "live",
                         options.switch_rounds, options.leave_trials)
    adb = rac.boot_android.resolve_executable(options.adb, sdk_fallback=True)
    private = pathlib.Path(tempfile.mkdtemp(prefix="uml-scanner-"))
    guest = None
    try:
        # The launcher appends to the display log it finds named here; one of the caller's own is kept.
        display_log = pathlib.Path(os.environ.setdefault(DISPLAY_LOG_VARIABLE, str(private / "display-activity.log")))
        guest = rac.start_guest(options, plan, adb, private)
        output = options.output_dir or private
        output.mkdir(parents=True, exist_ok=True)
        installed = guest.adb_run("install", "-r", "-g", str(options.probe_apk), timeout=COMMAND_SECONDS).stdout.strip()
        if "Success" not in installed:
            raise Failure(f"the probe was not installed: {installed!r}")
        guest.adb_run("shell", f"pm grant {PACKAGE} android.permission.CAMERA")
        failed = []
        _, offset = read_from(display_log, 0)
        for case in options.cases or CASES:
            result = run_case(guest, str(adb), case, output)
            text, offset = read_from(display_log, offset)
            problems = check_result(case, result, video_records(text))
            print(f"{case.name}: {'FAIL' if problems else 'pass'}\n{summary(result)}")
            for problem in problems:
                print(f"  - {problem}")
            if problems:
                failed.append(case.name)
        if failed:
            raise Failure(f"cases that failed: {', '.join(failed)}")
        print("PASS")
        return 0
    except (Failure, rac.Failure, rac.boot_android.LauncherError, subprocess.TimeoutExpired, OSError) as problem:
        print(f"FAIL: {problem}", file=sys.stderr)
        if guest is not None and not isinstance(problem, rac.boot_android.LauncherError):
            rac.print_camera_log(guest)
        return 1
    finally:
        if guest is not None and options.output_dir is not None:
            save_log(guest, str(adb), options.output_dir)
        if guest is not None:
            rac.boot_android.disconnect_adb(adb, guest.serial)
            rac.boot_android.stop_guest(guest.process)
        shutil.rmtree(private, ignore_errors=True)


if __name__ == "__main__":
    raise SystemExit(main())
