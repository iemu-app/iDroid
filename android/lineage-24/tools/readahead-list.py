#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Make a release's readahead list from a start's recording.

A guest's start reads ahead what the last one used of the host's files
(darwin/device/block/boot_readahead.hpp). The first start of an installation,
and the first one after an update, has no recording of the release yet, and
takes the list the application brings beside the system disk instead. That list
is a recording too: of the first boot of a new instance on the Mac launcher.

    python3 tools/boot_android.py --instance NEW --no-readahead ...   (a minute)
    android/lineage-24/tools/readahead-list.py --recording NEW/identity.json.readahead

keeps the pages of the system disk and of the ahead-of-time code, drops the
files of that instance's data folder, refuses a recording of another release and
writes metadata/accepted-readahead.txt, which Andarium's
stage-system-image.py puts into the application.
"""

from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

sys.dont_write_bytecode = True

ANDROID_ROOT = Path(__file__).resolve().parents[1]
ROOT = ANDROID_ROOT.parents[1]
sys.path.insert(0, str(ROOT / "kernel/common/artifacts"))
import contract_checks  # noqa: E402

ACCEPTED_LIST = ANDROID_ROOT / "metadata/accepted-readahead.txt"
ACCEPTANCE = ANDROID_ROOT / "metadata/accepted-release.env"
RELEASES = ROOT / ".build/android/releases"
HEADING = "uml-readahead 1"


class ListError(Exception):
    pass


def release_list(text: str, disk_sha256: str) -> str:
    """The lines of the recording `text` a release's list keeps; `disk_sha256` is
    the release's system disk's."""
    lines = text.split("\n")
    if len(lines) < 5 or lines[0] != HEADING or lines[-2:] != ["end", ""]:
        raise ListError("this is not a whole recording")
    if lines[1] != f"system {disk_sha256}":
        raise ListError("the recording is of another system disk than the release's")
    if not lines[2].startswith("code ") or lines[2] == "code ":
        raise ListError("the recorded start had no ahead-of-time code")
    kept = [line for line in lines[3:-2] if not line.startswith("f ")]
    for kind, name in (("s", "system disk"), ("c", "ahead-of-time code")):
        if not any(line.startswith(f"{kind} ") for line in kept):
            raise ListError(f"the recording names no page of the {name}")
    return "\n".join([*lines[:3], *kept, "end", ""])


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--recording", type=Path, required=True)
    parser.add_argument(
        "--release", type=Path, help="the release's directory (default: the accepted release)"
    )
    parser.add_argument("--output", type=Path, default=ACCEPTED_LIST)
    arguments = parser.parse_args(argv)
    try:
        release = arguments.release
        if release is None:
            accepted = contract_checks.parse_assignments(ACCEPTANCE, ListError)
            release = RELEASES / accepted["LINEAGE24_ACCEPTED_DIRECTORY_NAME"]
        layout = json.loads((release / "guest/partition-layout.json").read_text())
        text = release_list(
            arguments.recording.read_text(), layout["system_disk"]["sha256"]
        )
    except (OSError, ValueError, KeyError, ListError) as error:
        print(f"readahead-list: {error}", file=sys.stderr)
        return 1
    arguments.output.write_text(text)
    pages = sum(int(line.split()[3]) for line in text.split("\n")[3:-2])
    print(f"{arguments.output}: {pages * 16 / 1024:.0f} MiB of {release.name}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
