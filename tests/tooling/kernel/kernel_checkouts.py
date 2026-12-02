# SPDX-License-Identifier: GPL-2.0-or-later
"""The kernel sources the Darwin port tests read.

A test reads every line's and slice's kernel submodule that is checked out
(kernel/common/tooling/kernel_source.py names them), and skips with SKIP,
CTest's SKIP_RETURN_CODE, when none is.
"""

from __future__ import annotations

import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "kernel/common/tooling"))
import kernel_source  # noqa: E402

SKIP = 77


def checkouts() -> list[Path]:
    """Every checked-out kernel submodule; exit with SKIP when there is none."""
    found = [source.path for source in kernel_source.discover(ROOT) if source.checked_out()]
    if not found:
        print("no kernel submodule is checked out (git submodule update --init "
              "kernel/mainline-6.18/linux); skipped")
        raise SystemExit(SKIP)
    return found


def copy(checkout: Path, work: Path, names: tuple[str, ...]) -> None:
    """Copy source files to the same paths below work."""
    for name in names:
        target = work / name
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes((checkout / name).read_bytes())


def lines(checkout: Path, name: str) -> list[str]:
    return (checkout / name).read_text(encoding="utf-8").splitlines()


def declarations(text: list[str], first: str, last: str) -> str:
    """The comment that opens on the line before the one starting with `first`,
    through the line `last`."""
    start = next((index for index, line in enumerate(text) if line.startswith(first)), None)
    if start is None or last not in text[start:]:
        raise SystemExit(f"the kernel source has no declarations from {first.strip()!r}")
    end = text.index(last, start)
    return "\n".join(text[start - 1:end + 1]) + "\n"


def functions(text: list[str], first: str, last_function: str) -> str:
    """From the line starting with `first` to the end of the function that the
    line starting with `last_function` begins."""
    start = next((index for index, line in enumerate(text) if line.startswith(first)), None)
    if start is None:
        raise SystemExit(f"the kernel source has no {first.strip()!r}")
    last = next((index for index in range(start, len(text))
                 if text[index].startswith(last_function)), None)
    if last is None:
        raise SystemExit(f"the kernel source has no {last_function.strip()!r} after {first.strip()!r}")
    end = next(index for index in range(last, len(text)) if text[index] == "}")
    return "\n".join(text[start:end + 1]) + "\n"
