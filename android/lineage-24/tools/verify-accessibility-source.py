#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Verify the pinned source of TalkBack and an optional checkout.

The image builds TalkBack from source: a pinned upstream commit with a
maintained series under `dependencies/patches/`, which carries its Soong build.
The metadata beside this tool pins the commit, the tree it holds and where the
source is materialized, and `dependencies/manifest.tsv` pins the same commit
for the topic checkout that maintains the series. The two must agree, and the
tree the series records is the identity of the source the build sees.

With --aosp-source the materialized checkout is verified as well: the
maintained topic branch at exactly the series' tree, as a clean linear replay
over the pinned commit.
"""

from __future__ import annotations

__import__("sys").dont_write_bytecode = True

import argparse
from pathlib import Path

import pinned_source
from pinned_source import run as _run
# pinned_source puts scripts/ on sys.path.
import patch_series  # noqa: E402


class VerificationError(ValueError):
    pass


class Source:
    """One pinned source: its metadata prefix, manifest row and place."""

    def __init__(
        self,
        label: str,
        prefix: str,
        manifest_name: str,
        destination: str,
        series: str,
    ) -> None:
        self.label = label
        self.prefix = prefix
        self.manifest_name = manifest_name
        self.destination = destination
        self.series = series


SOURCES = (
    Source("TalkBack", "TALKBACK", "talkback", "external/talkback",
           "dependencies/patches/talkback"),
)
MANIFEST = "dependencies/manifest.tsv"
MANIFEST_PRODUCT = "andarium-accessibility"


def required_metadata() -> set[str]:
    keys = {"ACCESSIBILITY_SOURCE_SCHEMA"}
    for source in SOURCES:
        fields = ["UPSTREAM_REPOSITORY", "UPSTREAM_RELEASE", "UPSTREAM_COMMIT",
                  "UPSTREAM_TREE", "DESTINATION", "SERIES", "PATCH_BRANCH"]
        keys |= {f"{source.prefix}_{field}" for field in fields}
    return keys


def run(*command: str, cwd: Path | None = None) -> str:
    return _run(*command, cwd=cwd, error=VerificationError)


def parse_metadata(path: Path) -> dict[str, str]:
    return pinned_source.read_metadata(
        path, required_metadata(), "accessibility source", VerificationError
    )


def manifest_rows(repository_root: Path) -> dict[str, list[str]]:
    rows: dict[str, list[str]] = {}
    path = repository_root / MANIFEST
    for number, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
        if not line or line.startswith("#"):
            continue
        fields = line.split("\t")
        if len(fields) != 7:
            raise VerificationError(f"{path}:{number}: malformed row")
        rows[fields[0]] = fields
    return rows


def validate_metadata(
    values: dict[str, str], repository_root: Path
) -> dict[str, patch_series.Series]:
    """Check the pins; return the series each pinned source replays."""
    if values["ACCESSIBILITY_SOURCE_SCHEMA"] != "1":
        raise VerificationError("unsupported accessibility source schema")
    rows = manifest_rows(repository_root)
    series: dict[str, patch_series.Series] = {}
    for source in SOURCES:
        label, prefix = source.label, source.prefix
        if values[f"{prefix}_DESTINATION"] != source.destination:
            raise VerificationError(f"{label} destination is not {source.destination}")
        pinned_source.check_object_ids(
            values, (f"{prefix}_UPSTREAM_COMMIT", f"{prefix}_UPSTREAM_TREE"),
            VerificationError,
        )
        row = rows.get(source.manifest_name)
        if row is None:
            raise VerificationError(f"{MANIFEST} has no {source.manifest_name} row")
        _, release, product, repository, commit, subdirectory, series_row = row
        if product != MANIFEST_PRODUCT or subdirectory != ".":
            raise VerificationError(f"the {source.manifest_name} row is not a source of {MANIFEST_PRODUCT}")
        if (
            values[f"{prefix}_UPSTREAM_REPOSITORY"] != repository
            or values[f"{prefix}_UPSTREAM_RELEASE"] != release
            or values[f"{prefix}_UPSTREAM_COMMIT"] != commit
        ):
            raise VerificationError(
                f"the pinned {label} source differs from {MANIFEST}: pin one commit in both"
            )
        if values[f"{prefix}_SERIES"] != source.series or series_row != (
            f"patches/{source.manifest_name}/series.tsv"
        ):
            raise VerificationError(f"the {label} series moved")
        pinned_source.check_branch_name(
            values[f"{prefix}_PATCH_BRANCH"], label, VerificationError
        )
        try:
            replay = patch_series.read_series(repository_root / source.series)
        except patch_series.SeriesError as error:
            raise VerificationError(f"{label} series: {error}") from error
        if not replay.names or replay.tree is None:
            raise VerificationError(f"{label} series is empty or records no tree")
        series[source.prefix] = replay
    return series


def verify_checkout(
    aosp_source: Path,
    values: dict[str, str],
    source: Source,
    series: patch_series.Series,
) -> None:
    label, prefix = source.label, source.prefix
    checkout = pinned_source.open_checkout(aosp_source, values, prefix, label, VerificationError)
    commit = values[f"{prefix}_UPSTREAM_COMMIT"]
    tree = values[f"{prefix}_UPSTREAM_TREE"]
    branch = run("git", "branch", "--show-current", cwd=checkout)
    if branch != values[f"{prefix}_PATCH_BRANCH"]:
        raise VerificationError(
            f"the materialized {label} checkout is the maintained topic branch "
            f"and must be on {prefix}_PATCH_BRANCH"
        )
    if run("git", "rev-parse", "HEAD^{tree}", cwd=checkout) != series.tree:
        raise VerificationError(f"materialized {label} final tree differs from its series")
    count = len(series.names)
    base = run("git", "rev-parse", f"HEAD~{count}", cwd=checkout)
    if base != commit:
        raise VerificationError(f"the pinned upstream {label} commit is not the series base")
    if run("git", "rev-parse", f"{base}^{{tree}}", cwd=checkout) != tree:
        raise VerificationError(f"the pinned upstream {label} tree differs")
    history = run("git", "rev-list", "--parents", f"{base}..HEAD", cwd=checkout).splitlines()
    if len(history) != count or any(len(row.split()) != 2 for row in history):
        raise VerificationError(f"materialized {label} topic is not a clean linear series")


def main() -> None:
    parser = argparse.ArgumentParser(description="Verify the pinned TalkBack source")
    parser.add_argument("--android-root", type=Path, required=True)
    parser.add_argument("--aosp-source", type=Path)
    args = parser.parse_args()

    try:
        root = args.android_root.resolve()
        metadata_path = root / "third_party/accessibility/metadata.env"
        if not metadata_path.is_file():
            raise VerificationError("accessibility source metadata is missing")
        values = parse_metadata(metadata_path)
        series = validate_metadata(values, root.parents[1])
        if args.aosp_source is not None:
            for source in SOURCES:
                verify_checkout(args.aosp_source.resolve(), values, source, series[source.prefix])
    except (OSError, UnicodeError, VerificationError) as error:
        raise SystemExit(f"verify-accessibility-source.py: {error}") from error

    suffix = " and the materialized checkout" if args.aosp_source is not None else ""
    print(f"verified the pinned accessibility source{suffix}")


if __name__ == "__main__":
    main()
