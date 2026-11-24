#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Run a heavy command so that it cannot exhaust the host's memory.

usage: memory_guard.py [--min-free PERCENT] [--interval SECONDS] -- COMMAND...

The command runs in a process group of its own. While it runs, the guard reads
the host's free memory every --interval seconds (macOS's
kern.memorystatus_level, the figure memory_pressure prints); when two readings
in a row fall below --min-free, it ends the whole group, SIGTERM and then
SIGKILL, and exits 125. Otherwise it exits with the command's status. On a host
without that figure it only runs the command.

It is for builds of thousands of large translation units, such as a unit pack:
a step that needs far more memory than expected stops there, instead of
stalling the host until its watchdog restarts it.
"""

import argparse
import os
import signal
import subprocess
import sys

STOPPED = 125


def free_percent():
    """The host's free memory in percent, or None where it cannot be read."""
    try:
        result = subprocess.run(["sysctl", "-n", "kern.memorystatus_level"],
                                capture_output=True, text=True, stdin=subprocess.DEVNULL,
                                timeout=10)
        return int(result.stdout.strip())
    except (OSError, ValueError, subprocess.TimeoutExpired):
        return None


def stop(child):
    """Ends the child's process group: SIGTERM, then SIGKILL for what is left."""
    for sig, grace in ((signal.SIGTERM, 15), (signal.SIGKILL, 5)):
        try:
            os.killpg(child.pid, sig)
        except (ProcessLookupError, PermissionError):
            # Gone, or only zombies left, which macOS answers with EPERM.
            break
        try:
            child.wait(timeout=grace)
        except subprocess.TimeoutExpired:
            pass


def main():
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--min-free", type=int, default=25)
    parser.add_argument("--interval", type=float, default=5.0)
    parser.add_argument("command", nargs=argparse.REMAINDER)
    args = parser.parse_args()
    command = args.command[1:] if args.command[:1] == ["--"] else args.command
    if not command:
        parser.error("no command to run")
    child = subprocess.Popen(command, start_new_session=True)
    low = 0
    while True:
        try:
            return child.wait(timeout=args.interval)
        except subprocess.TimeoutExpired:
            pass
        level = free_percent()
        low = low + 1 if level is not None and level < args.min_free else 0
        if low >= 2:
            print(f"memory_guard: free memory {level}% is below {args.min_free}%; "
                  f"stopping {command[0]}", file=sys.stderr, flush=True)
            stop(child)
            return STOPPED


if __name__ == "__main__":
    sys.exit(main())
