#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Time cold application launches in one Android guest boot.

The guest boots from copy-on-write clones of a source instance's data and
metadata folders, so every run starts from the same installed and optimized
state and the source is never written. Each round launches every selected application from cold (force
stopped, after an idle interval) and times it from the activity manager's
START line to the first logcat line matching the application's completion
pattern, both by the guest's own logcat timestamps. The patterns live in android_launch_apps.tsv; pick one
that marks the end of the launch's CPU work (a game's first scene, not its
splash screen). Records, one JSON object per launch, are appended to
--output; `--summary FILE...` prints each label's per-application medians.
--hold SECONDS also records, that long after the emulator started, its CPU
seconds, cycles and instructions (a "boot" record), the cost of a boot and of
what the guest does after it; with --launches 0 that is the whole run. The
boot record carries Android's boot milestones from its event log, in seconds
of the guest's monotonic clock (from its kernel's start): the zygote, the
preload, system_server, the screen turning on, the user's unlock, the home
screen's first frame (`home`: of the activity HOME resolves to once the boot
completes, which can draw before the unlock when it is direct boot aware),
and every process started before that frame, so a change to the boot's
critical path shows where it moved.

A --scenario file, one per application and repeatable, continues that
application's launch into a phase the application reports itself: after the
launch it replays taps, waits and shell commands (started in the background,
so a command's own log line can complete it), then waits for a completion line
and records named values captured from it (for a benchmark, its own loading
time and score), plus the emulator CPU time spent. Taps are in guest display
pixels, so a scenario that taps belongs to one display size.

The guest is provisioned after its boot (boot_android.py --provision), so a
source instance prepared from erased data, which the product starts in Setup
Wizard, is measured on the launcher; a provisioned source is left as it is, and
--keep-setup-wizard measures a source in the wizard.

The tool does not serialize guests: run one guest per measurement.
Each record carries the guest's vCPU count (--cpus, default 4) and execution
engine (--engine, default gadgets). Environment
for one arm of an A/B goes in with --env, and --guest-samples profiles the
whole boot with DARWIN_UML_GUEST_SAMPLES.

A run that asks for the translated libraries (an explicit DARWIN_UML_AOT=1,
here as --env or in the environment of the run) fails when any start of its
guest did not enter them (the emulator's "Darwin AOT:" line), and records no
launch from then on; once the run has ended, every start the console shows (each
restart the launcher announces, each boot of the guest's kernel) needs its own
complete line. DARWIN_UML_AOT=0 asks for none, and nothing stated only records
the state. Every launch record carries it (`aot`).

The run is judged by a console of its own: the launcher writes to a private
file the run holds open, and --console, which may hold earlier runs, receives a
copy of what the run captured, appended. Nothing another process does to
--console (rotating, truncating or appending to it) changes what the run is
judged by; a run that asked fails when --console was removed, replaced or cut
under it, since the copy it keeps is then not what was judged.
"""

from __future__ import annotations

# Standalone runners must not leave source-adjacent bytecode caches.
__import__("sys").dont_write_bytecode = True

import argparse
import contextlib
import ctypes
import dataclasses
import json
import os
import pathlib
import re
import shlex
import select
import shutil
import signal
import stat
import statistics
import subprocess
import sys
import threading
import time

REPOSITORY = pathlib.Path(__file__).resolve().parents[2]
BOOT = REPOSITORY / "tools" / "boot_android.py"
sys.path.insert(0, str(REPOSITORY / "tests" / "integration" / "support"))
import aot_start  # noqa: E402
import slot_ports  # noqa: E402

DEFAULT_ADB_PORT = 5601
MANIFEST = pathlib.Path(__file__).resolve().parent / "android_launch_apps.tsv"
# `logcat -v epoch`: seconds.fraction, then the rest of the line.
EPOCH_LINE = re.compile(r"^\s*(\d+\.\d+)\s+(.*)$")
# `logcat -b events -v monotonic`: seconds since the guest's kernel started,
# the PID, the TID, the priority, then the event's tag and value.
MONOTONIC_EVENT = re.compile(r"^\s*(\d+\.\d+)\s+\d+\s+\d+\s+\S\s+(\S+)\s*:\s?(.*)$")
# The boot's milestones by the first event of each tag: the zygote starts and
# preloads, system_server runs, the package and activity managers are ready,
# the screen turns on and the boot ends (the boot animation's end, which
# WindowManager reports once the windows it waits for have drawn), the user
# starts locked, its credential is verified and storage unlocked, and the
# user is unlocked.
BOOT_MILESTONES = (
    ("zygote", "boot_progress_start"),
    ("preload_start", "boot_progress_preload_start"),
    ("preload_end", "boot_progress_preload_end"),
    ("system_server", "boot_progress_system_run"),
    ("packages_ready", "boot_progress_pms_ready"),
    ("activities_ready", "boot_progress_ams_ready"),
    ("screen_on", "boot_progress_enable_screen"),
    ("boot_animation_done", "wm_boot_animation_done"),
    ("user_locked", "uc_finish_user_boot"),
    ("user_unlocking", "uc_unlock_user"),
    ("user_unlocked", "ssm_user_unlocked"),
)
BOOT_COMPLETED_BROADCAST = "android.intent.action.BOOT_COMPLETED]"
TOTAL_TIME = re.compile(r"^TotalTime:\s*(\d+)", re.MULTILINE)
# `ps -M`: a thread's scheduling priority precedes its two CPU time columns.
THREAD_PRIORITY = re.compile(r"\s(\d+)[A-Z]*\s+[\d:.]+\s+[\d:.]+\s*")
# Seconds power_off waits for the guest to power itself off, for the launcher
# to stop its emulator after SIGTERM, and for SIGKILLed processes to go.
POWER_OFF_SECONDS = 300
LAUNCHER_STOP_SECONDS = 60
KILL_SECONDS = 10
# The longest the copy of the capture to the console file waits for the file, at the end.
MIRROR_SECONDS = 5


@dataclasses.dataclass(frozen=True)
class App:
    name: str
    component: str
    done: re.Pattern[str]
    limit: int

    @property
    def package(self) -> str:
        return self.component.split("/", 1)[0]

    @property
    def launched(self) -> re.Pattern[str]:
        return re.compile(r"START u0 .*cmp=" + re.escape(self.package) + "/")


def read_manifest(path: pathlib.Path) -> dict[str, App]:
    lines = path.read_text().splitlines()
    if not lines or lines[0].split("\t") != ["name", "component", "done", "limit_seconds"]:
        raise ValueError(f"{path}: unexpected header")
    apps = {}
    for number, line in enumerate(lines[1:], 2):
        if not line or line.startswith("#"):
            continue
        fields = line.split("\t")
        if len(fields) != 4 or "/" not in fields[1]:
            raise ValueError(f"{path}:{number}: malformed row")
        apps[fields[0]] = App(fields[0], fields[1], re.compile(fields[2]), int(fields[3]))
    return apps


def first_match(logcat: str, pattern: re.Pattern[str], since: float) -> float | None:
    """Timestamp of the first line at or after `since` matching `pattern`."""
    for line in logcat.splitlines():
        match = EPOCH_LINE.match(line)
        if match and float(match.group(1)) >= since and pattern.search(match.group(2)):
            return float(match.group(1))
    return None


def launch_seconds(logcat: str, app: App) -> float | None:
    """Seconds from the activity manager's START of `app` to its marker.

    Both ends are the guest's own logcat timestamps, so the host and guest
    clocks never mix.
    """
    started = first_match(logcat, app.launched, 0.0)
    if started is None:
        return None
    finished = first_match(logcat, app.done, started)
    return None if finished is None else round(finished - started, 3)


def resolved_component(resolved: str) -> str | None:
    """The component `cmd package resolve-activity --brief` printed last."""
    lines = [line.strip() for line in resolved.splitlines() if "/" in line]
    return lines[-1] if lines else None


def boot_timeline(events: str, home_component: str | None = None) -> dict:
    """The boot's milestones, the home screen's first display, and the
    processes started before it, from the event log: the first display of
    `home_component`, or without it the first display of any activity after
    the user's unlock."""
    milestones: dict[str, float] = {}
    tags = dict((tag, name) for name, tag in BOOT_MILESTONES)
    home = None
    started = []
    for line in events.splitlines():
        match = MONOTONIC_EVENT.match(line)
        if match is None:
            continue
        seconds, tag, value = float(match.group(1)), match.group(2), match.group(3).strip()
        name = tags.get(tag)
        if name is not None:
            milestones.setdefault(name, seconds)
        elif tag == "uc_send_user_broadcast" and value.endswith(BOOT_COMPLETED_BROADCAST):
            milestones.setdefault("boot_completed", seconds)
        elif home is not None:
            continue
        elif tag == "wm_activity_launch_time" and (
            home_component is not None or "user_unlocked" in milestones
        ):
            fields = value.strip("[]").split(",")
            if len(fields) >= 3 and home_component in (None, fields[2]):
                home = {"seconds": seconds, "component": fields[2]}
        elif tag == "am_proc_start":
            fields = value.strip("[]").split(",", 5)
            if len(fields) >= 5:
                started.append([seconds, fields[3], fields[4]])
    return {
        "milestones": milestones,
        "home": home,
        "started_before_home": started if home is not None else None,
    }


def cycles_and_instructions(pid: int) -> tuple[int, int] | None:
    """A process's CPU cycles and retired instructions (proc_pid_rusage,
    RUSAGE_INFO_V4), which the host's load and core types skew less than its
    CPU seconds."""

    class RusageInfoV4(ctypes.Structure):
        _fields_ = [("uuid", ctypes.c_uint8 * 16)] + [
            (f"field{index}", ctypes.c_uint64) for index in range(35)
        ]

    libproc = ctypes.CDLL("/usr/lib/libproc.dylib")
    info = RusageInfoV4()
    if libproc.proc_pid_rusage(ctypes.c_int(pid), ctypes.c_int(4), ctypes.byref(info)) != 0:
        return None
    # ri_instructions and ri_cycles follow 29 counters after the UUID.
    return info.field30, info.field29


def cpu_seconds(text: str) -> float:
    """`ps -o time=` as seconds: [[dd-]hh:]mm:ss.ss."""
    days, _, clock = text.strip().rpartition("-")
    seconds = 0.0
    for part in clock.split(":"):
        seconds = seconds * 60 + float(part)
    return seconds + (int(days) * 86400 if days else 0)


def thread_priorities(ps_threads: str) -> dict[str, int]:
    """Threads per scheduling priority in `ps -M` output."""
    counts: dict[str, int] = {}
    for line in ps_threads.splitlines()[1:]:
        match = THREAD_PRIORITY.search(line)
        if match:
            counts[match.group(1)] = counts.get(match.group(1), 0) + 1
    return counts


def summarize(records: list[dict]) -> dict[str, dict[str, dict[str, float]]]:
    """Per label and application: completed launches and median seconds;
    per label, the medians of its boot records."""
    grouped: dict[str, dict[str, list[dict]]] = {}
    boots: dict[str, list[dict]] = {}
    for record in records:
        if record.get("kind") == "boot":
            boots.setdefault(record["label"], []).append(record)
            continue
        grouped.setdefault(record["label"], {}).setdefault(record["app"], []).append(record)
    summary = {}
    for label, apps in grouped.items():
        summary[label] = {}
        for app, runs in apps.items():
            done = [run for run in runs if run["seconds"] is not None]
            row = {"launches": len(runs), "completed": len(done)}
            if done:
                row["median_seconds"] = statistics.median(run["seconds"] for run in done)
                row["median_emulator_cpu"] = statistics.median(run["emulator_cpu"] for run in done)
            summary[label][app] = row
    for label, runs in boots.items():
        row = {"boots": len(runs)}
        for key in (
            "boot_seconds",
            "boot_emulator_cpu",
            "boot_cycles",
            "boot_instructions",
            "hold_emulator_cpu",
            "hold_cycles",
            "hold_instructions",
        ):
            values = [run[key] for run in runs if run.get(key) is not None]
            if values:
                row[f"median_{key}"] = statistics.median(values)
        names = [name for name, _ in BOOT_MILESTONES] + ["boot_completed"]
        for name in names:
            values = [run["milestones"][name] for run in runs if name in run.get("milestones", {})]
            if values:
                row[f"median_{name}"] = statistics.median(values)
        homes = [run["home"]["seconds"] for run in runs if run.get("home")]
        if homes:
            row["median_home"] = statistics.median(homes)
        summary.setdefault(label, {})["boot"] = row
    return summary


@dataclasses.dataclass(frozen=True)
class Scenario:
    app: str
    steps: tuple[dict, ...]
    done: re.Pattern[str]
    limit: int
    values: dict[str, re.Pattern[str]]


def read_scenario(path: pathlib.Path) -> Scenario:
    data = json.loads(path.read_text())
    steps = tuple(data["steps"])
    for step in steps:
        if (
            set(step) not in ({"sleep"}, {"tap"}, {"shell"})
            or ("tap" in step and len(step["tap"]) != 2)
            or ("shell" in step and not isinstance(step["shell"], str))
        ):
            raise ValueError(f"{path}: a step is one sleep, one tap or one shell command: {step}")
    return Scenario(
        data["app"],
        steps,
        re.compile(data["done"]),
        int(data["limit_seconds"]),
        {name: re.compile(pattern) for name, pattern in data.get("values", {}).items()},
    )


def scenario_values(logcat: str, scenario: Scenario, since: float) -> dict | None:
    """The completion line's time and captured values, once it appears."""
    for line in logcat.splitlines():
        match = EPOCH_LINE.match(line)
        if not match or float(match.group(1)) < since or not scenario.done.search(match.group(2)):
            continue
        values = {}
        for name, pattern in scenario.values.items():
            found = pattern.search(match.group(2))
            values[name] = float(found.group(1)) if found else None
        return {"done_at": float(match.group(1)), "values": values}
    return None


def process_exists(pid: int) -> bool:
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    return True


class Guest:
    def __init__(self, arguments: argparse.Namespace, environment: dict):
        self.arguments = arguments
        self.serial = f"127.0.0.1:{arguments.adb_port}"
        # The launcher writes to a private capture this run holds open, which
        # it is judged by. The console file, opened for append because it may
        # hold earlier runs, keeps a copy of what the capture holds.
        self.capture = aot_start.Capture()
        # Written without ever blocking (a full or stuck console file is a pipe
        # nobody reads, or a disk that is full): the copy waits at most
        # MIRROR_SECONDS at the end of the run, and what it could not write, or
        # could not write at all, is kept as the reason the console file is not
        # the copy of what this run captured.
        self.console = open(arguments.console, "ab", buffering=0)
        os.set_blocking(self.console.fileno(), False)
        self.console_start = os.fstat(self.console.fileno()).st_size
        self.console_lost: str | None = None
        self.mirror_error: str | None = None
        self.final: tuple[str, str | None] | None = None
        self._copied = 0
        self._captured = 0
        self._copy_lock = threading.Lock()
        self._copy_stop = threading.Event()
        command = [
            sys.executable,
            str(BOOT),
            "--display",
            arguments.display,
            "--vnc-port",
            str(arguments.vnc_port),
            "--emulator",
            str(arguments.emulator),
            "--release",
            str(arguments.release),
            "--instance",
            str(arguments.work_instance),
            "--adb-port",
            str(arguments.adb_port),
            "--adb-timeout",
            "900",
            "--cpus",
            str(arguments.cpus),
            "--memory",
            arguments.memory,
            "--engine",
            arguments.engine,
        ]
        for boot_property in arguments.boot_property:
            command += ["--boot-property", boot_property]
        if not arguments.keep_setup_wizard:
            command.append("--provision")
        self.process = subprocess.Popen(
            command,
            cwd=REPOSITORY,
            env=environment,
            stdin=subprocess.DEVNULL,
            stdout=self.capture.file,
            stderr=subprocess.STDOUT,
        )
        self._copier = threading.Thread(target=self._copy_until_stopped, daemon=True)
        self._copier.start()

    def console_text(self) -> str:
        """What this run's launcher and emulator have written to the console so
        far, from the capture the run holds: nothing an earlier run left in the
        console file, and nothing another process does to it."""
        return self.capture.text()

    def sync_console(self, give_up_at: float | None = None) -> None:
        """Appends what the capture holds beyond what the console file has, as
        far as the file takes it now, or until `give_up_at` (a monotonic time)
        when one is given. A write error is kept (`mirror_error`) and the copy
        goes no further."""
        with self._copy_lock:
            data = self.capture.read()
            while self._copied < len(data) and self.mirror_error is None:
                try:
                    self._copied += os.write(
                        self.console.fileno(), data[self._copied : self._copied + (1 << 16)]
                    )
                except BlockingIOError:
                    left = None if give_up_at is None else give_up_at - time.monotonic()
                    if left is None or left <= 0:
                        return
                    select.select([], [self.console.fileno()], [], min(0.05, left))
                except (OSError, ValueError) as error:
                    self.mirror_error = (
                        f"the console file {self.arguments.console} cannot be written: {error}"
                    )

    def _copy_until_stopped(self) -> None:
        while not self._copy_stop.wait(0.5):
            self.sync_console()

    def console_problem(self) -> str | None:
        """Why the console file is not the copy this run made of its capture:
        it could not be written, it was removed, replaced by another file, cut,
        or did not take all of it within the bound."""
        path = self.arguments.console
        if self.mirror_error is not None:
            return self.mirror_error
        try:
            named = os.stat(path)
            held = os.fstat(self.console.fileno())
        except FileNotFoundError:
            return f"the console file {path} was removed"
        except (OSError, ValueError) as error:
            return f"the console file {path} cannot be checked: {error}"
        if (named.st_dev, named.st_ino) != (held.st_dev, held.st_ino):
            return f"the console file {path} was replaced by another file"
        if stat.S_ISREG(named.st_mode) and named.st_size < self.console_start + self._copied:
            return f"the console file {path} was cut: it holds less than this run wrote"
        if self._copied < self._captured:
            return (
                f"the console file {path} holds {self._copied} of the {self._captured} bytes this run "
                f"wrote: it took no more within {MIRROR_SECONDS} seconds"
            )
        return None

    def finish_console(self) -> None:
        """Ends the capture and the copy, once the launcher has ended: the run's
        text, and why the console file is not the copy it made, if it is not.
        The copy never waits longer than MIRROR_SECONDS, and its thread ends
        here."""
        self._copy_stop.set()
        self._copier.join(timeout=MIRROR_SECONDS)
        self.sync_console(time.monotonic() + MIRROR_SECONDS)
        self._captured = len(self.capture.read())
        self.console_lost = self.console_problem()
        with contextlib.suppress(OSError):
            self.console.close()
        self.final = self.capture.finish()

    def adb(self, *command: str, timeout: int = 60) -> str:
        result = subprocess.run(
            ["adb", "-s", self.serial, *command],
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            timeout=timeout,
        )
        return result.stdout.replace("\r", "")

    def shell(self, command: str, timeout: int = 60) -> str:
        return self.adb("shell", command, timeout=timeout)

    def emulator_pid(self) -> int | None:
        """The launcher's child that runs the emulator's executable; the
        launcher also runs adb as a child while it provisions the guest."""
        result = subprocess.run(
            ["pgrep", "-P", str(self.process.pid)],
            capture_output=True,
            text=True,
            stdin=subprocess.DEVNULL,
        )
        pids = result.stdout.split()
        if not pids:
            return None
        listing = subprocess.run(
            ["ps", "-o", "pid=,comm=", "-p", ",".join(pids)],
            capture_output=True,
            text=True,
            stdin=subprocess.DEVNULL,
        )
        name = pathlib.Path(self.arguments.emulator).name
        found = [
            int(line.split(None, 1)[0])
            for line in listing.stdout.splitlines()
            if len(line.split(None, 1)) == 2
            and pathlib.Path(line.split(None, 1)[1].strip()).name == name
        ]
        return found[0] if len(found) == 1 else None

    def wait_booted(self, deadline: float) -> bool:
        while time.monotonic() < deadline and self.process.poll() is None:
            try:
                if self.shell("getprop sys.boot_completed", timeout=20).strip() == "1":
                    return True
            except subprocess.TimeoutExpired:
                pass
            time.sleep(10)
        return False

    def power_off(self) -> int:
        """Stop the guest and return the launcher's exit status.

        The launcher stops its emulator when it receives SIGTERM; one that
        does not is killed together with its children.
        """
        try:
            try:
                self.shell("reboot -p", timeout=30)
            except subprocess.TimeoutExpired:
                pass
            try:
                return self.process.wait(timeout=POWER_OFF_SECONDS)
            except subprocess.TimeoutExpired:
                pass
            self.process.terminate()
            try:
                return self.process.wait(timeout=LAUNCHER_STOP_SECONDS)
            except subprocess.TimeoutExpired:
                print(
                    f"launcher {self.process.pid} ignored SIGTERM; killing it and its emulator",
                    file=sys.stderr,
                )
                return self.kill()
        finally:
            self.finish_console()

    def kill(self) -> int:
        """SIGKILL the launcher and its children; raise unless all are gone.

        The emulator leads its own session, so killing the launcher alone
        would orphan it. Stopping the launcher first keeps it from reaping
        or starting a child, so every PID found stays its child until the
        launcher dies; after that, launchd reaps them.
        """
        launcher = self.process.pid
        self.process.send_signal(signal.SIGSTOP)
        if self.process.poll() is not None:
            return self.process.returncode
        result = subprocess.run(
            ["pgrep", "-P", str(launcher)],
            capture_output=True,
            text=True,
            stdin=subprocess.DEVNULL,
            timeout=30,
        )
        children = [int(pid) for pid in result.stdout.split()]
        for pid in children:
            try:
                os.killpg(pid, signal.SIGKILL)
            except ProcessLookupError:
                # A child that leads no group shares the launcher's.
                with contextlib.suppress(ProcessLookupError):
                    os.kill(pid, signal.SIGKILL)
            except PermissionError:
                # Darwin refuses a group whose leader is an unreaped zombie.
                pass
        self.process.kill()
        try:
            status = self.process.wait(timeout=KILL_SECONDS)
        except subprocess.TimeoutExpired:
            raise RuntimeError(f"Android launcher {launcher} survived SIGKILL") from None
        deadline = time.monotonic() + KILL_SECONDS
        while children := [pid for pid in children if process_exists(pid)]:
            if time.monotonic() >= deadline:
                raise RuntimeError(
                    f"children {children} of Android launcher {launcher} survived SIGKILL"
                )
            time.sleep(0.1)
        return status


def run_scenario(
    guest: Guest, scenario: Scenario, logcat_path: pathlib.Path, emulator_pid: int
) -> dict:
    cpu0 = cpu_seconds(
        subprocess.run(
            ["ps", "-o", "time=", "-p", str(emulator_pid)], capture_output=True, text=True
        ).stdout
    )
    for step in scenario.steps:
        if "sleep" in step:
            time.sleep(float(step["sleep"]))
        elif "shell" in step:
            guest.shell(f"nohup sh -c {shlex.quote(step['shell'])} > /dev/null 2>&1 &")
        else:
            guest.shell(f"input tap {step['tap'][0]} {step['tap'][1]}")
    # The guest's own clock marks the end of the steps, as logcat does.
    started = float(guest.shell("date +%s.%N").strip() or 0)
    deadline = time.monotonic() + scenario.limit
    result = None
    while result is None and time.monotonic() < deadline:
        time.sleep(2)
        result = scenario_values(logcat_path.read_text(errors="replace"), scenario, started)
    cpu1 = cpu_seconds(
        subprocess.run(
            ["ps", "-o", "time=", "-p", str(emulator_pid)], capture_output=True, text=True
        ).stdout
    )
    record = {
        "scenario_seconds": None,
        "scenario_values": None,
        "scenario_emulator_cpu": round(cpu1 - cpu0, 2),
    }
    if result is not None:
        record["scenario_seconds"] = round(result["done_at"] - started, 3)
        record["scenario_values"] = result["values"]
    return record


def launch(guest: Guest, app: App, emulator_pid: int, scenario: Scenario | None = None) -> dict:
    guest.shell(f"am force-stop {app.package}")
    time.sleep(3)
    guest.adb("logcat", "-c")
    logcat_path = guest.arguments.output.with_suffix(".logcat")
    with open(logcat_path, "w") as logcat_file:
        reader = subprocess.Popen(
            ["adb", "-s", guest.serial, "logcat", "-v", "epoch"],
            stdin=subprocess.DEVNULL,
            stdout=logcat_file,
            stderr=subprocess.DEVNULL,
        )
        try:
            cpu0 = cpu_seconds(
                subprocess.run(
                    ["ps", "-o", "time=", "-p", str(emulator_pid)], capture_output=True, text=True
                ).stdout
            )
            deadline = time.monotonic() + app.limit
            try:
                start = guest.shell(f"am start -W -n {app.component}", timeout=app.limit)
            except subprocess.TimeoutExpired:
                start = ""
            seconds = None
            while seconds is None and time.monotonic() < deadline:
                time.sleep(1)
                seconds = launch_seconds(logcat_path.read_text(errors="replace"), app)
            cpu1 = cpu_seconds(
                subprocess.run(
                    ["ps", "-o", "time=", "-p", str(emulator_pid)], capture_output=True, text=True
                ).stdout
            )
            followed = (
                {}
                if scenario is None or seconds is None
                else run_scenario(guest, scenario, logcat_path, emulator_pid)
            )
        finally:
            reader.terminate()
            reader.wait(timeout=30)
    total = TOTAL_TIME.search(start)
    # A napped emulator runs its threads at priority 4 instead of 31, which
    # alone makes launches several times slower.
    priorities = thread_priorities(
        subprocess.run(["ps", "-M", "-p", str(emulator_pid)], capture_output=True, text=True).stdout
    )
    time.sleep(10)
    guest.shell(f"am force-stop {app.package}")
    return {
        "seconds": seconds,
        "displayed_ms": int(total.group(1)) if total else None,
        "emulator_cpu": round(cpu1 - cpu0, 2),
        "thread_priorities": priorities,
        "load": os.getloadavg()[0],
        **followed,
    }


def run(arguments: argparse.Namespace) -> int:
    apps = read_manifest(MANIFEST)
    selected = [apps[name] for name in arguments.apps.split(",")]
    scenarios: dict[str, Scenario] = {}
    for path in arguments.scenario:
        scenario = read_scenario(path)
        if scenario.app in scenarios:
            raise SystemExit(f"two scenarios continue {scenario.app}")
        scenarios[scenario.app] = scenario
    environment = dict(os.environ)
    for item in arguments.env:
        key, _, value = item.partition("=")
        environment[key] = value
    if arguments.guest_samples:
        environment["DARWIN_UML_GUEST_SAMPLES"] = arguments.guest_samples
    # The launcher updates an instance whose recorded release differs, which
    # would silently measure an updated install.
    identity = json.loads((arguments.release / "release-manifest.json").read_text())["release_id"]
    recorded = json.loads((arguments.source_instance / "instance.json").read_text())
    if recorded["release_id"] != identity or recorded["pending_update"]:
        print(
            f"{arguments.source_instance} does not name release {identity} as a settled start",
            file=sys.stderr,
        )
        return 1
    folders = ("data", "metadata")
    if not all((arguments.source_instance / folder).is_dir() for folder in folders):
        print(
            f"{arguments.source_instance} has no data and metadata folders: "
            "prepare it again with a release that keeps them",
            file=sys.stderr,
        )
        return 1
    # Each folder is cloned file by file with its extended attributes, which
    # hold the guest's metadata. A clone shares the source's blocks until the
    # guest writes, so each run starts from the source's state without
    # copying it.
    work = arguments.work_instance
    work.mkdir(parents=True, exist_ok=True)
    (work / "instance.json").unlink(missing_ok=True)
    for folder in folders:
        shutil.rmtree(work / folder, ignore_errors=True)
        subprocess.run(
            ["cp", "-c", "-R", "-p", str(arguments.source_instance / folder), str(work / folder)],
            check=True,
            stdin=subprocess.DEVNULL,
        )
    shutil.copyfile(arguments.source_instance / "instance.json", work / "instance.json")

    guest = Guest(arguments, environment)
    asked = aot_start.asked(environment.get("DARWIN_UML_AOT"))
    status = None
    try:
        # The boot is awaited inside the scope that ends the guest and its copy
        # of the console, whatever the wait raises.
        boot_started = time.monotonic()
        booted = guest.wait_booted(boot_started + 1200)
        boot_seconds = round(time.monotonic() - boot_started, 1)
        emulator_pid = guest.emulator_pid()
        if not booted or emulator_pid is None:
            print(f"guest did not boot (pid {emulator_pid})", file=sys.stderr)
            return 1
        # A run that asked for the translated libraries and booted without them
        # measures the engine: it ends here, with the reason.
        guest.capture.mark()
        failure = aot_failure(guest, asked)
        if failure is not None:
            print(failure, file=sys.stderr)
            return 1
        # The emulator's CPU seconds at boot completion measure the boot's
        # translation and execution work whatever the host load.
        boot_cpu = cpu_seconds(
            subprocess.run(
                ["ps", "-o", "time=", "-p", str(emulator_pid)], capture_output=True, text=True
            ).stdout
        )
        # Its retired instructions then measure the same work without the
        # host's load and core types, which skew seconds and cycles.
        boot_counters = cycles_and_instructions(emulator_pid)
        if arguments.hold is not None:
            time.sleep(max(0.0, boot_started + arguments.hold - time.monotonic()))
            counters = cycles_and_instructions(emulator_pid)
            record = {
                "label": arguments.label,
                "kind": "boot",
                "cpus": arguments.cpus,
                "engine": arguments.engine,
                "boot_seconds": boot_seconds,
                "boot_emulator_cpu": boot_cpu,
                "boot_cycles": boot_counters[0] if boot_counters else None,
                "boot_instructions": boot_counters[1] if boot_counters else None,
                "hold_seconds": arguments.hold,
                "hold_emulator_cpu": cpu_seconds(
                    subprocess.run(
                        ["ps", "-o", "time=", "-p", str(emulator_pid)],
                        capture_output=True,
                        text=True,
                    ).stdout
                ),
                "hold_cycles": counters[0] if counters else None,
                "hold_instructions": counters[1] if counters else None,
            }
            home = resolved_component(
                guest.shell(
                    "cmd package resolve-activity --brief -a android.intent.action.MAIN "
                    "-c android.intent.category.HOME"
                )
            )
            record.update(
                boot_timeline(guest.shell("logcat -b events -v monotonic -d", timeout=60), home)
            )
            with arguments.output.open("a") as handle:
                handle.write(json.dumps(record) + "\n")
            print(json.dumps(record), flush=True)
        if arguments.launches > 0:
            time.sleep(arguments.settle)
        installed = guest.shell("pm list packages")
        for round_index in range(arguments.launches):
            for app in selected:
                record = {
                    "label": arguments.label,
                    "app": app.name,
                    "round": round_index,
                    "cpus": arguments.cpus,
                    "engine": arguments.engine,
                    "boot_seconds": boot_seconds,
                    "boot_emulator_cpu": boot_cpu,
                }
                if f"package:{app.package}\n" not in installed + "\n":
                    record.update(seconds=None, missing=True)
                else:
                    record.update(launch(guest, app, emulator_pid, scenarios.get(app.name)))
                # No launch of a guest that restarted without the translated
                # libraries is published as one that had them.
                failure = aot_failure(guest, asked)
                if failure is not None:
                    print(failure, file=sys.stderr)
                    return 1
                # Whether they were entered at every start up to this launch.
                record["aot"] = aot_start.record(
                    asked, guest.console_text(), False, guest.capture.booted()
                )
                with arguments.output.open("a") as handle:
                    handle.write(json.dumps(record) + "\n")
                print(json.dumps(record), flush=True)
    finally:
        status = guest.power_off()
        print(f"guest exit status {status}", flush=True)
    # The whole run is judged once more now that it has ended, from the capture
    # it held: a restart of the guest inside it has a line of its own, and every
    # start the console shows needs one.
    failure = aot_failure(guest, asked, final=True)
    if failure is not None:
        print(failure, file=sys.stderr)
        return 1
    return 0 if status == 0 else 1


def aot_failure(guest: Guest, asked: bool | None, final: bool = False) -> str | None:
    """The message of a run that asked for the translated libraries and had a
    start that did not enter them (or, once the run has ended, a start with no
    complete line of its own, or a console that is no longer what it wrote);
    None otherwise. A run that asked for none, or stated nothing, is never
    failed by it, whatever happens to its console."""
    if asked is not True:
        return None
    if final:
        text, lost = guest.final if guest.final is not None else (guest.console_text(), None)
        lost = lost or guest.console_lost
        if lost is not None:
            return (
                "DARWIN_UML_AOT=1 asked for the translated libraries, and the run cannot show it "
                f"entered the blob: {lost}"
            )
    else:
        text = guest.console_text()
    return aot_start.problem(
        aot_start.record(asked, text, final, guest.capture.booted()), "DARWIN_UML_AOT=1"
    )


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter
    )
    parser.add_argument(
        "--summary",
        nargs="+",
        type=pathlib.Path,
        help="print the medians of these record files and exit",
    )
    parser.add_argument("--emulator", type=pathlib.Path)
    parser.add_argument("--release", type=pathlib.Path)
    parser.add_argument(
        "--source-instance",
        type=pathlib.Path,
        help="a prepared instance directory (its data and "
        "metadata folders and instance.json) that is "
        "never written",
    )
    parser.add_argument(
        "--work-instance",
        type=pathlib.Path,
        help="the instance directory this run boots, recreated from the source",
    )
    parser.add_argument(
        "--adb-port",
        type=int,
        default=slot_ports.slot_port(slot_ports.ADB_OFFSET, DEFAULT_ADB_PORT),
        help="the adb forward's port (default: the guest "
        "slot's first port when GUEST_SLOT_PORT_BASE is "
        f"set, else {DEFAULT_ADB_PORT})",
    )
    parser.add_argument("--apps", default="settings,3dmark,ab2")
    parser.add_argument("--launches", type=int, default=2)
    parser.add_argument("--label", default="run")
    parser.add_argument("--output", type=pathlib.Path)
    parser.add_argument("--console", type=pathlib.Path)
    parser.add_argument(
        "--env",
        action="append",
        default=[],
        metavar="NAME=VALUE",
        help="an environment variable of the guest's launcher; "
        "DARWIN_UML_AOT=1 asks for the translated "
        "libraries and fails the run when any start of "
        "the guest did not enter them, =0 asks for none, "
        "and nothing stated only records the state in "
        "each launch record (`aot`)",
    )
    parser.add_argument(
        "--boot-property",
        action="append",
        default=[],
        metavar="NAME=VALUE",
        help="passed to boot_android.py for every guest the run starts",
    )
    parser.add_argument("--guest-samples")
    parser.add_argument("--cpus", type=int, default=4)
    parser.add_argument("--engine", choices=("gadgets", "jit"), default="gadgets")
    parser.add_argument("--memory", default="8G")
    parser.add_argument(
        "--keep-setup-wizard",
        action="store_true",
        help="do not provision the guest after its boot "
        "(boot_android.py --provision), so a source "
        "instance that never left Setup Wizard is "
        "measured in it",
    )
    parser.add_argument("--settle", type=int, default=45)
    parser.add_argument(
        "--hold",
        type=float,
        help="record the emulator's CPU seconds, cycles and "
        "instructions this many seconds after it started",
    )
    parser.add_argument("--display", choices=("native", "vnc"), default="native")
    parser.add_argument("--vnc-port", type=int, default=5900)
    parser.add_argument(
        "--scenario",
        type=pathlib.Path,
        action="append",
        default=[],
        help="continue an application's launch into a phase "
        "it reports (JSON, see android_scenarios/); "
        "repeatable, one per application",
    )
    return parser


def main() -> int:
    parser = build_parser()
    arguments = parser.parse_args()
    if arguments.summary:
        records = [
            json.loads(line)
            for path in arguments.summary
            for line in path.read_text().splitlines()
            if line
        ]
        print(json.dumps(summarize(records), indent=2))
        return 0
    for required in ("emulator", "release", "source_instance", "work_instance", "output"):
        if getattr(arguments, required) is None:
            parser.error(f"--{required.replace('_', '-')} is required")
    if arguments.work_instance.resolve() == arguments.source_instance.resolve():
        parser.error("--work-instance must differ from --source-instance")
    if arguments.console is None:
        arguments.console = arguments.output.with_suffix(".console.log")
    return run(arguments)


if __name__ == "__main__":
    raise SystemExit(main())
