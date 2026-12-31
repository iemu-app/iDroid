#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Put the application's name into the translated permission texts of a build.

Xcode expands `$(APP_DISPLAY_NAME)` in Info.plist, not in the InfoPlist.strings that a
catalog becomes. A script phase of the application runs this after its resources are
copied; it needs the phase's environment and changes nothing that is already named.
"""

from __future__ import annotations

import os
import pathlib
import plistlib
import sys

PLACEHOLDER = "$(APP_DISPLAY_NAME)"


def main() -> int:
    name = os.environ.get("APP_DISPLAY_NAME", "")
    if not name.strip():
        print("error: APP_DISPLAY_NAME (Config/Branding.xcconfig) is not set", file=sys.stderr)
        return 1
    resources = pathlib.Path(
        os.environ["TARGET_BUILD_DIR"], os.environ["UNLOCALIZED_RESOURCES_FOLDER_PATH"]
    )
    tables = sorted(resources.glob("*.lproj/InfoPlist.strings"))
    if not tables:
        print(f"error: no InfoPlist.strings in {resources}", file=sys.stderr)
        return 1
    for path in tables:
        texts = plistlib.loads(path.read_bytes())
        named = {key: text.replace(PLACEHOLDER, name) for key, text in texts.items()}
        if left := [key for key, text in named.items() if "$(" in text]:
            print(f"error: {path.parent.name}: {left[0]} has an unknown placeholder", file=sys.stderr)
            return 1
        if named != texts:
            path.write_bytes(plistlib.dumps(named, fmt=plistlib.FMT_BINARY))
    return 0


if __name__ == "__main__":
    sys.exit(main())
