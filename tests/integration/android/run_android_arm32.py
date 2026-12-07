#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""32-bit ARM code on a running guest: a static AArch32 program, and 32-bit (armeabi-v7a) applications where the
image has them (tests/integration/android/arm32).

The runner reads ``ro.product.cpu.abilist32``. On every guest it runs the static program (``--exec-binary``) from
``adb shell``, then installs the exec probe (``--exec-apk``), whose 64-bit process runs the same program from its
native library directory; each must exit 0 with every check passed. On a guest without 32-bit applications the
32-bit probe (``--probe-apk``) must be refused with INSTALL_FAILED_NO_MATCHING_ABIS. On a guest with them, the
system server of the boot must have started within ``SYSTEM_SERVER_START_SECONDS`` of it (it must not wait for the
secondary zygote, which does not run), the
secondary zygote must not run before the first 32-bit launch, nor after the exec probe; the 32-bit probe must pass
its cases (abi, jni, gles, vulkan, webview) in a process that the secondary zygote forked; after a force stop of
the probe, the zygote must stop within ``--grace`` seconds (KILL_APP_ZYGOTE_DELAY_MS) plus a margin. A second launch
(the jni case) must start the zygote again, and its end must stop it again.

The probes report through the log (tags Arm32Probe and Arm32Exec), one JSON line per event with the token of the
run, which needs no run-as. The runner prints one line per check and per probe case, writes everything with
``--json``, and fails when a check or case fails. Every wait has a deadline. The guest is reached through the shared
adb server, always named with ``-s``. The probes and the pushed program are removed at the end unless ``--keep``.

usage: run_android_arm32.py --serial HOST:PORT --probe-apk APK --exec-apk APK [--exec-binary FILE] [--grace SECONDS]
                            [--json FILE] [--keep]
"""

from __future__ import annotations

# Standalone runners must not leave source-adjacent bytecode caches.
__import__("sys").dont_write_bytecode = True

import argparse
import json
import pathlib
import re
import subprocess
import sys
import time
import uuid
from dataclasses import dataclass

PROBE = "org.example.andarium.arm32probe"
PROBE_COMPONENT = f"{PROBE}/.ProbeActivity"
PROBE_TAG = "Arm32Probe"
PROBE_CASES = ("abi", "jni", "gles", "vulkan", "webview")
EXEC = "org.example.andarium.arm32exec"
EXEC_COMPONENT = f"{EXEC}/.ExecActivity"
EXEC_TAG = "Arm32Exec"
DEVICE_BINARY = "/data/local/tmp/arm32exec"
COMMAND_SECONDS = 120
# The probe gives each case at most 30 s; a run gets this much a case, after the start (which may start a zygote).
START_SECONDS = 90
CASE_SECONDS = 35
EXEC_SECONDS = 90
# How much longer than the grace period the secondary zygote may take to stop.
STOP_MARGIN_SECONDS = 30
# How soon after the kernel starts the boot's system server must start. It starts in a few seconds; one that waits
# for a secondary zygote that does not run starts only when ZygoteProcess's 60 s connect timeout ends that wait.
SYSTEM_SERVER_START_SECONDS = 30
POLL_SECONDS = 1.0


class Failure(Exception):
    """A step of the run that did not work."""


@dataclass
class Proc:
    pid: int
    ppid: int
    name: str
    args: str


class Guest:
    """A running guest named by its adb serial."""

    def __init__(self, adb: str, serial: str) -> None:
        self.adb, self.serial = adb, serial

    def call(self, *arguments: str, timeout: int = COMMAND_SECONDS) -> tuple[int, str, str]:
        try:
            done = subprocess.run([self.adb, "-s", self.serial, *arguments], stdin=subprocess.DEVNULL,
                                  stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=timeout)
        except subprocess.TimeoutExpired:
            raise Failure(f"adb {' '.join(arguments)} took more than {timeout} s") from None
        return done.returncode, done.stdout.decode(errors="replace"), done.stderr.decode(errors="replace")

    def run(self, *arguments: str, check: bool = True, timeout: int = COMMAND_SECONDS) -> str:
        code, out, err = self.call(*arguments, timeout=timeout)
        if check and code != 0:
            raise Failure(f"adb {' '.join(arguments)} failed ({code}): {(err or out).strip()}")
        return out

    def shell(self, command: str, check: bool = True, timeout: int = COMMAND_SECONDS) -> str:
        return self.run("shell", command, check=check, timeout=timeout)

    def prop(self, name: str) -> str:
        return self.shell(f"getprop {name}").strip()

    def processes(self) -> list[Proc]:
        rows = self.shell("ps -A -o PID,PPID,NAME,ARGS").splitlines()[1:]
        found = []
        for row in rows:
            fields = row.split(None, 3)
            if len(fields) >= 3 and fields[0].isdigit() and fields[1].isdigit():
                found.append(Proc(int(fields[0]), int(fields[1]), fields[2], fields[3] if len(fields) > 3 else ""))
        return found

    def events(self, tag: str, token: str) -> list[dict]:
        """The JSON lines a probe logged under ``tag`` for the run ``token``, oldest first."""
        found = []
        for row in self.shell(f"logcat -d -v raw -s {tag}:I").splitlines():
            row = row.strip()
            if not row.startswith("{"):
                continue
            try:
                event = json.loads(row)
            except json.JSONDecodeError:
                continue
            if isinstance(event, dict) and event.get("run") == token:
                found.append(event)
        return found


def secondary_zygotes(processes: list[Proc]) -> list[Proc]:
    """The 32-bit zygote: app_process32, which names itself "zygote" (the 64-bit one is "zygote64")."""
    return [p for p in processes if p.name == "zygote" or "app_process32" in f"{p.name} {p.args}"]


def wait_for(probe, seconds: float):
    """Polls ``probe`` until it answers something true or the deadline passes; returns (answer, seconds taken)."""
    start = time.monotonic()
    while True:
        answer = probe()
        elapsed = time.monotonic() - start
        if answer or elapsed >= seconds:
            return answer, elapsed
        time.sleep(POLL_SECONDS)


def judge_program(output: list[str], exit_status: int) -> tuple[bool, str]:
    """Whether the static program passed: exit 0, no FAIL line, and a final count of its checks with none failed."""
    lines = [line for line in output if line.strip() and not line.startswith("#")]
    failed = [line.split(None, 2)[1] for line in lines if line.startswith("FAIL") and len(line.split()) > 1]
    passed = sum(1 for line in lines if line.startswith("ok "))
    summary = re.fullmatch(r"done (\d+) checks, (\d+) failed", lines[-1].strip()) if lines else None
    ok = (exit_status == 0 and not failed and summary is not None and int(summary.group(2)) == 0
          and int(summary.group(1)) == passed and passed > 0)
    detail = f"exit={exit_status} passed={passed}"
    if failed:
        detail += f" failed={','.join(failed)}"
    if summary is None:
        detail += " (no final count)"
    return ok, detail


class Session:
    """The checks of one run and what the runner prints and writes."""

    def __init__(self, guest: Guest, grace: float) -> None:
        self.guest, self.grace = guest, grace
        self.checks: list[dict] = []
        self.record: dict = {"serial": guest.serial}

    def check(self, name: str, ok: bool, detail: str) -> bool:
        self.checks.append({"name": name, "status": "pass" if ok else "fail", "detail": detail})
        print(f"check {name} {'pass' if ok else 'fail'} {detail}", flush=True)
        return ok

    # --- The static program -------------------------------------------------------------------------------------

    def shell_program(self, binary: pathlib.Path) -> None:
        self.guest.run("push", str(binary), DEVICE_BINARY, timeout=COMMAND_SECONDS)
        self.guest.shell(f"chmod 755 {DEVICE_BINARY}")
        text = self.guest.shell(f"{DEVICE_BINARY} 2>&1; echo exit=$?", check=False, timeout=60)
        output = text.splitlines()
        status = output.pop() if output and output[-1].startswith("exit=") else "exit=-1"
        exit_status = int(status.split("=", 1)[1]) if status[5:].lstrip("-").isdigit() else -1
        for line in output:
            print(f"  shell: {line}", flush=True)
        self.record["exec_shell"] = {"exit": exit_status, "output": output}
        self.check("exec-shell", *judge_program(output, exit_status))

    def app_program(self, apk: pathlib.Path) -> None:
        self.guest.run("install", "-r", str(apk), timeout=300)
        token = uuid.uuid4().hex
        self.guest.shell(f"am force-stop {EXEC}")
        self.guest.shell(f"am start -W -n {EXEC_COMPONENT} --es run {token}")

        def done():
            events = self.guest.events(EXEC_TAG, token)
            return events if any(event.get("event") == "done" for event in events) else None

        events, _ = wait_for(done, EXEC_SECONDS)
        self.guest.shell(f"am force-stop {EXEC}", check=False)
        if not events:
            self.check("exec-app", False, f"no result within {EXEC_SECONDS} s")
            return
        result = next(event for event in events if event.get("event") == "done")
        output = [str(event.get("text", "")) for event in events if event.get("event") == "line"]
        for line in output:
            print(f"  app: {line}", flush=True)
        self.record["exec_app"] = {**result, "output": output}
        ok, detail = judge_program(output, int(result.get("exit", -1)))
        if len(output) != result.get("lines"):
            ok, detail = False, f"{detail} (logged {len(output)} of {result.get('lines')} lines)"
        if result.get("error"):
            ok, detail = False, f"{detail} error={result['error']}"
        self.check("exec-app", ok, f"{detail} is64Bit={result.get('is64Bit')} program={result.get('program')}")

    # --- 32-bit applications ------------------------------------------------------------------------------------

    def system_server_start(self, name: str) -> None:
        """Checks that the boot's system server started without waiting for the secondary zygote. A system server
        that restarted since the boot starts later by nature, so only the first one is judged."""
        count = self.guest.prop("sys.system_server.start_count")
        uptime = self.guest.prop("sys.system_server.start_uptime")
        if count != "1":
            self.check(name, True, f"skipped: the system server started {count or '(unset)'} times")
            return
        try:
            seconds = int(uptime) / 1000
        except ValueError:
            self.check(name, False, f"sys.system_server.start_uptime={uptime or '(unset)'}")
            return
        self.check(name, seconds < SYSTEM_SERVER_START_SECONDS,
                   f"started {seconds:.1f} s after the kernel (limit {SYSTEM_SERVER_START_SECONDS} s)")

    def zygote(self) -> tuple[str, list[Proc]]:
        return self.guest.prop("init.svc.zygote_secondary"), secondary_zygotes(self.guest.processes())

    def zygote_idle(self, name: str, wait: float) -> bool:
        def idle():
            state, running = self.zygote()
            return state != "running" and not running

        ok, elapsed = wait_for(idle, wait)
        state, running = self.zygote()
        detail = f"init.svc.zygote_secondary={state or '(unset)'} processes={[p.pid for p in running]}"
        if ok and elapsed >= POLL_SECONDS:
            detail += f" (idle after {elapsed:.1f} s)"
        return self.check(name, bool(ok), detail)

    def probe(self, label: str, cases: tuple[str, ...]) -> int:
        """Starts the 32-bit probe with ``cases`` and waits for its verdicts; returns its pid, 0 if it logged none."""
        token = uuid.uuid4().hex
        self.guest.shell(f"am force-stop {PROBE}")
        start = ["am", "start", "-W", "-n", PROBE_COMPONENT, "--es", "run", token]
        if cases != PROBE_CASES:
            start += ["--es", "cases", ",".join(cases)]
        self.guest.shell(" ".join(start))
        printed: set[str] = set()
        verdicts: dict[str, dict] = {}

        def finished():
            events = self.guest.events(PROBE_TAG, token)
            for event in events:
                if event.get("event") == "case":
                    verdicts[str(event.get("name"))] = event
                    if event.get("name") not in printed:
                        printed.add(str(event.get("name")))
                        print(f"case {event.get('name')} {event.get('status')} {event.get('ms', 0)}ms "
                              f"{event.get('detail', '')}", flush=True)
            return events if any(event.get("event") == "done" for event in events) else None

        events, _ = wait_for(finished, START_SECONDS + CASE_SECONDS * len(cases))
        if not events:
            finished()
            events = self.guest.events(PROBE_TAG, token)
        started = next((event for event in events if event.get("event") == "start"), {})
        self.record[label] = [verdicts[name] for name in cases if name in verdicts]
        ok = True
        for name in cases:
            verdict = verdicts.get(name)
            if verdict is None:
                ok = self.check(f"{label}-{name}", False, "no verdict") and ok
            elif verdict.get("status") != "pass":
                ok = self.check(f"{label}-{name}", False, str(verdict.get("detail", ""))) and ok
        if ok:
            self.check(label, True, f"{len(cases)} cases passed")
        return int(started.get("pid", 0))

    def zygote_forked(self, name: str, pid: int) -> None:
        """Checks that the secondary zygote runs and is the parent of the probe."""
        state, running = self.zygote()
        parent = next((p.ppid for p in self.guest.processes() if p.pid == pid), None)
        zygotes = [p.pid for p in running]
        ok = state == "running" and len(zygotes) == 1 and parent in zygotes
        self.check(name, ok, f"init.svc.zygote_secondary={state or '(unset)'} zygote={zygotes} probe={pid} "
                             f"parent={parent}")

    def zygote_stops(self, name: str) -> bool:
        """Force-stops the probe; the secondary zygote must be stopped within the grace period plus the margin."""
        self.guest.shell(f"am force-stop {PROBE}")
        start = time.monotonic()
        gone, _ = wait_for(lambda: not any(p.name == PROBE for p in self.guest.processes()), 10)

        def stopped():
            state, running = self.zygote()
            return state == "stopped" and not running

        ok, _ = wait_for(stopped, self.grace + STOP_MARGIN_SECONDS)
        state, running = self.zygote()
        return self.check(name, bool(gone and ok),
                          f"init.svc.zygote_secondary={state or '(unset)'} processes={[p.pid for p in running]} "
                          f"after {time.monotonic() - start:.1f} s (grace {self.grace:g} s)"
                          + ("" if gone else "; the probe still runs"))

    def applications(self, apk: pathlib.Path) -> None:
        self.guest.run("install", "-r", str(apk), timeout=300)
        pid = self.probe("probe", PROBE_CASES)
        if not pid:
            self.check("zygote-started", False, "the probe logged no start")
            return
        self.zygote_forked("zygote-started", pid)
        if not self.zygote_stops("zygote-stopped"):
            return
        pid = self.probe("relaunch", ("jni",))
        if not pid:
            self.check("zygote-restarted", False, "the probe logged no start")
            return
        self.zygote_forked("zygote-restarted", pid)
        self.zygote_stops("zygote-stopped-again")


def run(options: argparse.Namespace) -> int:
    guest = Guest(options.adb, options.serial)
    if guest.prop("sys.boot_completed") != "1":
        raise Failure(f"{options.serial} has not completed its boot")
    abilist, abilist32 = guest.prop("ro.product.cpu.abilist"), guest.prop("ro.product.cpu.abilist32")
    print(f"guest {options.serial}: abilist={abilist} abilist32={abilist32 or '(none)'} "
          f"ro.zygote={guest.prop('ro.zygote')} "
          f"secondary_on_demand={guest.prop('ro.zygote.secondary_on_demand') or '(unset)'}", flush=True)
    state = Session(guest, options.grace)
    state.record.update(abilist=abilist, abilist32=abilist32)
    try:
        if abilist32:
            state.system_server_start("system-server-start")
            state.zygote_idle("zygote-idle-before", options.grace + STOP_MARGIN_SECONDS)
        if options.exec_binary:
            state.shell_program(options.exec_binary)
        state.app_program(options.exec_apk)
        if abilist32:
            state.zygote_idle("zygote-idle-after-exec", 0)
            state.applications(options.probe_apk)
        else:
            code, out, err = guest.call("install", "-r", str(options.probe_apk), timeout=300)
            answer = (err + out).strip().splitlines()
            refused = code != 0 and "INSTALL_FAILED_NO_MATCHING_ABIS" in err + out
            detail = "INSTALL_FAILED_NO_MATCHING_ABIS" if refused else f"exit {code}: {answer[-1] if answer else ''}"
            state.check("install-refused", refused, detail)
    except Failure as problem:
        state.check("run", False, str(problem))
    finally:
        guest.shell(f"am force-stop {PROBE}", check=False)
        guest.shell(f"am force-stop {EXEC}", check=False)
        if not options.keep:
            guest.run("uninstall", PROBE, check=False)
            guest.run("uninstall", EXEC, check=False)
            if options.exec_binary:
                guest.shell(f"rm -f {DEVICE_BINARY}", check=False)
    failed = [check for check in state.checks if check["status"] != "pass"]
    print(f"{len(state.checks)} checks, {len(failed)} failed", flush=True)
    if options.json:
        options.json.write_text(json.dumps({**state.record, "checks": state.checks}, indent=2) + "\n")
    return 1 if failed else 0


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--serial", required=True, help="a running guest (host:port)")
    parser.add_argument("--probe-apk", type=pathlib.Path, required=True,
                        help="AndariumArm32Probe.apk (tests/integration/android/arm32/build-apk.sh)")
    parser.add_argument("--exec-apk", type=pathlib.Path, required=True, help="AndariumArm32ExecProbe.apk")
    parser.add_argument("--exec-binary", type=pathlib.Path, help="arm32exec, to run from adb shell as well")
    parser.add_argument("--grace", type=float, default=5.0,
                        help="seconds after its last process ends that the secondary zygote stops (default 5)")
    parser.add_argument("--adb", default="adb", help="adb client to use")
    parser.add_argument("--json", type=pathlib.Path, help="write every check and probe result here")
    parser.add_argument("--keep", action="store_true", help="leave the probes and the program installed")
    options = parser.parse_args()
    for path in (options.probe_apk, options.exec_apk, options.exec_binary):
        if path is not None and not path.is_file():
            parser.error(f"{path} is not a file")
    try:
        return run(options)
    except Failure as problem:
        print(f"FAIL {problem}", file=sys.stderr, flush=True)
        return 1


if __name__ == "__main__":
    sys.exit(main())
