#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""scripts/memory_guard.py passes a command's status through, and stops the
command's whole process group when free memory stays below its floor (a floor
above 100% stands in for a host out of memory)."""

from __future__ import annotations

import os
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

sys.dont_write_bytecode = True
ROOT = Path(__file__).resolve().parents[3]
GUARD = ROOT / "scripts" / "memory_guard.py"
sys.path.insert(0, str(ROOT / "scripts"))

import memory_guard  # noqa: E402


def alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    return True


class MemoryGuardTests(unittest.TestCase):
    def test_passes_status_through(self) -> None:
        result = subprocess.run([sys.executable, "-B", str(GUARD), "--min-free", "0", "--",
                                 "sh", "-c", "exit 3"], timeout=60)
        self.assertEqual(result.returncode, 3)

    @unittest.skipIf(memory_guard.free_percent() is None, "the host reports no free memory figure")
    def test_stops_the_group_when_memory_is_low(self) -> None:
        with tempfile.TemporaryDirectory() as scratch:
            pids = Path(scratch) / "pids"
            started = time.monotonic()
            result = subprocess.run(
                [sys.executable, "-B", str(GUARD), "--min-free", "101", "--interval", "0.2", "--",
                 "sh", "-c", f"sleep 60 & echo $! > {pids}; sleep 60"],
                capture_output=True, text=True, timeout=60)
            self.assertEqual(result.returncode, memory_guard.STOPPED, result.stderr)
            self.assertIn("below 101%", result.stderr)
            self.assertLess(time.monotonic() - started, 30)
            grandchild = int(pids.read_text())
            for _ in range(50):
                if not alive(grandchild):
                    break
                time.sleep(0.1)
            self.assertFalse(alive(grandchild))


if __name__ == "__main__":
    unittest.main(verbosity=2)
