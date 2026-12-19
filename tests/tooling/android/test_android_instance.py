#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""The rules for starting a release on a guest instance.

The decision vectors in android/lineage-24/support/instance/update-decisions.json
are the contract every implementation (this tool, the Andarium app) must
reproduce; this test runs them through tools/android_instance.py and exercises
the file operations that apply a decision.
"""

from __future__ import annotations

__import__("sys").dont_write_bytecode = True

import datetime
import fcntl
import importlib.util
import json
import os
import shutil
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[3]
SPEC = importlib.util.spec_from_file_location(
    "android_instance", ROOT / "tools/android_instance.py"
)
assert SPEC is not None and SPEC.loader is not None
android_instance = importlib.util.module_from_spec(SPEC)
sys.modules["android_instance"] = android_instance
SPEC.loader.exec_module(android_instance)
sys.path.insert(0, str(ROOT / "tests/tooling/android"))
import key_store_cases  # noqa: E402

VECTORS = ROOT / "android/lineage-24/support/instance/update-decisions.json"
NOW = datetime.datetime(2026, 11, 1, 12, 0, 0, tzinfo=datetime.timezone.utc)


def release(
    release_id: str = "rel-b", build: int = 200, sha: str = "b" * 64, layout: int = 2
) -> "android_instance.Release":
    return android_instance.Release(
        release_id=release_id,
        build_fingerprint=f"fixture/{release_id}",
        build_number=build,
        security_patch="2026-10-05",
        system_disk_sha256=sha,
        data_layout=layout,
    )


def write_data(instance: Path, content: bytes) -> None:
    """The guest's /data as the emulator leaves it: one file in the folder."""
    (instance / "data").mkdir(parents=True, exist_ok=True)
    (instance / "data" / "packages.xml").write_bytes(content)


def read_data(folder: Path) -> bytes:
    return (folder / "packages.xml").read_bytes()


def state_for(
    vector: dict | None, *, snapshot: str | None = None
) -> "android_instance.State | None":
    if vector is None:
        return None
    pending = None
    if vector["pending_to_release_id"] is not None:
        pending = {
            "to_release_id": vector["pending_to_release_id"],
            "snapshot": snapshot or android_instance.snapshot_name(vector["pending_to_release_id"]),
            "from": {
                "release_id": "rel-0",
                "build_fingerprint": "fixture/rel-0",
                "build_incremental": "50",
                "system_disk_sha256": "0" * 64,
                "data_layout": vector["data_layout"],
                "last_booted": "2026-10-01T00:00:00Z",
            },
        }
    return android_instance.State(
        data_layout=vector["data_layout"],
        created_with="rel-0",
        release_id=vector["release_id"],
        build_fingerprint=f"fixture/{vector['release_id']}",
        build_incremental=str(vector["build_number"]),
        system_disk_sha256=vector["system_disk_sha256"],
        last_booted="2026-10-02T00:00:00Z",
        pending_update=pending,
    )


class DecisionVectors(unittest.TestCase):
    def test_every_vector_is_reproduced(self) -> None:
        document = json.loads(VECTORS.read_text(encoding="utf-8"))
        self.assertEqual(document["schema"], 1)
        seen = set()
        for case in document["cases"]:
            with self.subTest(case["name"]):
                flags = android_instance.Flags(**{name: True for name in case["flags"]})
                decision = android_instance.decide(
                    state_for(case["instance"]),
                    case["data"],
                    case["snapshot"],
                    release(
                        **{
                            "release_id": case["release"]["release_id"],
                            "build": case["release"]["build_number"],
                            "sha": case["release"]["system_disk_sha256"],
                            "layout": case["release"]["data_layout"],
                        }
                    ),
                    flags,
                )
                self.assertEqual(decision.action, case["expect"])
                self.assertIn(case["expect"], android_instance.ACTIONS)
                seen.add(case["expect"])
        # The vectors exercise every action there is.
        self.assertEqual(seen, set(android_instance.ACTIONS))

    def test_the_legacy_range_is_the_vectors(self) -> None:
        document = json.loads(VECTORS.read_text(encoding="utf-8"))
        self.assertEqual(
            document["legacy_build_numbers"],
            {
                "first": android_instance.LEGACY_BUILD_FIRST,
                "last": android_instance.LEGACY_BUILD_LAST,
            },
        )


class BuildOrder(unittest.TestCase):
    def test_the_old_counter_is_older_than_every_other_number(self) -> None:
        first = android_instance.LEGACY_BUILD_FIRST
        last = android_instance.LEGACY_BUILD_LAST
        order = android_instance.build_order
        ascending = [
            first,
            first + 1,
            2026110805,
            2026110817,
            last,
            1,
            26,
            27,
            10_000,
            first - 1,
            last + 1,
            9_999_999_999,
        ]
        keys = [order(number) for number in ascending]
        self.assertEqual(len(set(keys)), len(keys))
        for position, key in enumerate(keys):
            for other in keys[position + 1 :]:
                self.assertLess(key, other)

    def test_the_range_has_two_edges(self) -> None:
        order = android_instance.build_order
        self.assertEqual(
            (android_instance.LEGACY_BUILD_FIRST, android_instance.LEGACY_BUILD_LAST),
            (2026110800, 2026110899),
        )
        # Both edges are in the range; the numbers just outside it are not.
        self.assertEqual(order(2026110800)[0], order(2026110899)[0])
        self.assertNotEqual(order(2026110799)[0], order(2026110800)[0])
        self.assertNotEqual(order(2026110900)[0], order(2026110899)[0])
        self.assertLess(order(2026110800), order(2026110799))
        self.assertLess(order(2026110899), order(2026110900))
        self.assertGreater(order(2026110799), order(2026110899))


class TransitionVectors(unittest.TestCase):
    def test_every_transition_is_reproduced(self) -> None:
        document = json.loads(VECTORS.read_text(encoding="utf-8"))
        self.assertTrue(document["transitions"])
        for case in document["transitions"]:
            with (
                self.subTest(case["name"]),
                tempfile.TemporaryDirectory(prefix="android-instance-") as temporary,
            ):
                instance = Path(temporary) / "instance"
                state = state_for(case["instance"])
                if state is not None:
                    android_instance.write_state(instance, state)
                    write_data(instance, b"guest data")
                if case["snapshot"]:
                    (instance / "data.pre-rel-b").mkdir()
                target = release(
                    **{
                        "release_id": case["release"]["release_id"],
                        "build": case["release"]["build_number"],
                        "sha": case["release"]["system_disk_sha256"],
                        "layout": case["release"]["data_layout"],
                    }
                )
                expect = case["expect"]
                if case["event"] == "boot_completed" and expect == "refused":
                    with self.assertRaises(android_instance.InstanceError):
                        android_instance.booted(instance, target)
                    continue
                if case["event"] == "boot_completed":
                    android_instance.booted(instance, target)
                after = android_instance.read_state(instance)
                self.assertEqual(
                    after.pending_update["to_release_id"] if after.pending_update else None,
                    expect["pending_to_release_id"],
                )
                self.assertEqual((instance / "data.pre-rel-b").exists(), expect["snapshot"])
                self.assertEqual(read_data(instance / "data"), b"guest data")


class InstanceFiles(unittest.TestCase):
    def apply(self, instance: Path, target, **flags):
        state = android_instance.read_state(instance)
        decision = android_instance.decide(
            state,
            android_instance.has_data(instance),
            android_instance.has_snapshot(instance),
            target,
            android_instance.Flags(**flags),
        )
        return decision, android_instance.apply(instance, target, decision, now=lambda: NOW)

    def test_the_state_round_trips_and_is_strict(self) -> None:
        with tempfile.TemporaryDirectory(prefix="android-instance-") as temporary:
            instance = Path(temporary) / "instance"
            _decision, state = self.apply(instance, release("rel-a", 100, "a" * 64))
            self.assertEqual(android_instance.read_state(instance), state)
            self.assertEqual(state.data_layout, android_instance.FOLDER_DATA_LAYOUT)
            document = json.loads((instance / "instance.json").read_text())
            self.assertEqual(
                set(document),
                {
                    "schema",
                    "data_layout",
                    "release_id",
                    "build_fingerprint",
                    "build_incremental",
                    "system_disk_sha256",
                    "created_with",
                    "last_booted",
                    "last_completed",
                    "pending_update",
                },
            )
            self.assertEqual(document["last_booted"], "2026-11-01T12:00:00Z")
            self.assertEqual(document["build_incremental"], "100")
            for damage in (
                lambda value: value.pop("created_with"),
                lambda value: value.update(schema=2),
                lambda value: value.update(build_incremental="eng.x"),
                lambda value: value.update(data_layout=0),
                lambda value: value.update(last_completed={"release_id": "x"}),
                lambda value: value.update(extra=1),
            ):
                broken = json.loads(json.dumps(document))
                damage(broken)
                with self.assertRaises(android_instance.InstanceError):
                    android_instance.parse_state(broken)
            (instance / "instance.json").write_text("{", encoding="utf-8")
            with self.assertRaises(android_instance.InstanceError):
                android_instance.read_state(instance)

    def test_a_create_leaves_the_folders_to_the_emulator(self) -> None:
        with tempfile.TemporaryDirectory(prefix="android-instance-") as temporary:
            instance = Path(temporary) / "instance"
            # A metadata folder without its data belongs to no installation.
            (instance / "metadata").mkdir(parents=True)
            (instance / "metadata" / "misc").write_bytes(b"\0" * 16)
            decision, _state = self.apply(instance, release("rel-a", 100, "a" * 64))
            self.assertEqual(decision.action, "create")
            self.assertFalse((instance / "data").exists() or (instance / "metadata").exists())

    def test_an_update_snapshots_both_folders_with_clones_and_records_where_it_came_from(
        self,
    ) -> None:
        with tempfile.TemporaryDirectory(prefix="android-instance-") as temporary:
            instance = Path(temporary) / "instance"
            self.apply(instance, release("rel-a", 100, "a" * 64))
            write_data(instance, b"guest data")
            (instance / "metadata").mkdir()
            (instance / "metadata" / "misc").write_bytes(b"message")
            subprocess.run(
                ["xattr", "-w", "com.kernarium.guest.stat", "stat", str(instance / "data")],
                check=True,
            )
            decision, state = self.apply(instance, release("rel-b", 200, "b" * 64))
            self.assertEqual(decision.action, "update")
            self.assertEqual(state.release_id, "rel-b")
            self.assertEqual(state.build_incremental, "200")
            self.assertEqual(state.created_with, "rel-a")
            self.assertEqual(state.pending_update["snapshot"], "data.pre-rel-b")
            self.assertEqual(state.pending_update["from"]["release_id"], "rel-a")
            self.assertEqual(state.pending_update["from"]["build_incremental"], "100")
            self.assertEqual(read_data(instance / "data.pre-rel-b"), b"guest data")
            self.assertEqual((instance / "metadata.pre-rel-b" / "misc").read_bytes(), b"message")
            # The guest's metadata on the folder is cloned with it.
            xattr = subprocess.run(
                ["xattr", "-p", "com.kernarium.guest.stat", str(instance / "data.pre-rel-b")],
                capture_output=True,
                text=True,
                check=True,
            )
            self.assertEqual(xattr.stdout.strip(), "stat")
            # The snapshot is a clone: changing the data leaves it alone.
            write_data(instance, b"changed")
            self.assertEqual(read_data(instance / "data.pre-rel-b"), b"guest data")
            done = android_instance.complete(
                instance, release("rel-b", 200, "b" * 64), now=lambda: NOW
            )
            self.assertIsNone(done.pending_update)
            self.assertEqual(done.last_completed["release_id"], "rel-b")
            self.assertEqual(done.last_completed["at"], "2026-11-01T12:00:00Z")
            self.assertFalse((instance / "data.pre-rel-b").exists())
            self.assertFalse((instance / "metadata.pre-rel-b").exists())
            with self.assertRaises(android_instance.InstanceError):
                android_instance.complete(instance, release("rel-c", 300, "c" * 64))

    def test_an_interrupted_snapshot_is_replaced_not_trusted(self) -> None:
        with tempfile.TemporaryDirectory(prefix="android-instance-") as temporary:
            instance = Path(temporary) / "instance"
            self.apply(instance, release("rel-a", 100, "a" * 64))
            write_data(instance, b"guest data")
            write_data(instance / "x", b"")
            (instance / "data.pre-rel-b").mkdir()
            (instance / "data.pre-rel-b" / "packages.xml").write_bytes(b"stale")
            (instance / "data.pre-rel-b.tmp").mkdir()
            (instance / "metadata.pre-rel-b").mkdir()
            # No pending update is recorded, so the stale folders do not block.
            decision, _state = self.apply(instance, release("rel-b", 200, "b" * 64))
            self.assertEqual(decision.action, "update")
            self.assertEqual(read_data(instance / "data.pre-rel-b"), b"guest data")
            # The instance has no metadata folder, so neither has its snapshot.
            self.assertFalse((instance / "metadata.pre-rel-b").exists())

    def test_restore_returns_to_the_previous_identity_and_updates_again(self) -> None:
        with tempfile.TemporaryDirectory(prefix="android-instance-") as temporary:
            instance = Path(temporary) / "instance"
            self.apply(instance, release("rel-a", 100, "a" * 64))
            write_data(instance, b"guest data")
            (instance / "metadata").mkdir()
            (instance / "metadata" / "misc").write_bytes(b"message")
            self.apply(instance, release("rel-b", 200, "b" * 64))
            write_data(instance, b"damaged")
            (instance / "data" / "new").write_bytes(b"after the update")
            (instance / "metadata" / "misc").write_bytes(b"changed")
            decision, state = self.apply(
                instance, release("rel-b", 200, "b" * 64), restore_snapshot=True
            )
            self.assertEqual(decision.action, "restore")
            self.assertEqual(read_data(instance / "data"), b"guest data")
            self.assertFalse((instance / "data" / "new").exists())
            self.assertEqual((instance / "metadata" / "misc").read_bytes(), b"message")
            # The release then updates the restored data afresh.
            self.assertEqual(state.release_id, "rel-b")
            self.assertEqual(state.pending_update["from"]["release_id"], "rel-a")
            self.assertEqual(state.created_with, "rel-a")
            self.assertEqual(read_data(instance / "data.pre-rel-b"), b"guest data")

    def test_a_newer_release_restores_an_unfinished_update_before_starting(self) -> None:
        with tempfile.TemporaryDirectory(prefix="android-instance-") as temporary:
            instance = Path(temporary) / "instance"
            self.apply(instance, release("rel-a", 100, "a" * 64))
            write_data(instance, b"guest data")
            self.apply(instance, release("rel-b", 200, "b" * 64))
            write_data(instance, b"partially upgraded data")
            decision, state = self.apply(instance, release("rel-d", 10000, "d" * 64))
            self.assertEqual(decision.action, "update")
            self.assertEqual(read_data(instance / "data"), b"guest data")
            self.assertEqual(read_data(instance / "data.pre-rel-d"), b"guest data")
            self.assertFalse((instance / "data.pre-rel-b").exists())
            self.assertEqual(state.release_id, "rel-d")
            self.assertEqual(state.created_with, "rel-a")
            self.assertEqual(state.pending_update["from"]["release_id"], "rel-a")
            self.assertEqual(state.pending_update["to_release_id"], "rel-d")
            android_instance.complete(instance, release("rel-d", 10000, "d" * 64))
            self.assertFalse((instance / "data.pre-rel-d").exists())

    def test_an_update_that_booted_is_not_rolled_back_by_the_next_release(self) -> None:
        # The sequence that lost a week of user data: r13 settles, r15 updates
        # and boots, the host is killed before Android powers off, r15 starts
        # again, and r16 arrives.
        r13, r15, r16 = (
            release("r13", 13, "a" * 64),
            release("r15", 15, "b" * 64),
            release("r16", 16, "c" * 64),
        )
        with tempfile.TemporaryDirectory(prefix="android-instance-") as temporary:
            instance = Path(temporary) / "instance"
            self.assertEqual(self.apply(instance, r13)[0].action, "create")
            write_data(instance, b"data written on r13")
            android_instance.complete(instance, r13)
            self.assertEqual(self.apply(instance, r15)[0].action, "update")
            self.assertTrue((instance / "data.pre-r15").exists())
            # r15 reaches boot_completed: the update is applied.
            android_instance.booted(instance, r15)
            self.assertIsNone(android_instance.read_state(instance).pending_update)
            self.assertFalse((instance / "data.pre-r15").exists())
            write_data(instance, b"r15 upgraded data and a week of user data")
            # The host dies without a clean power-off; the next start is an
            # ordinary one, not a retry.
            self.assertEqual(self.apply(instance, r15)[0].action, "boot")
            write_data(instance, b"r15 upgraded data and a month of user data")
            decision, state = self.apply(instance, r16)
            self.assertEqual(decision.action, "update")
            self.assertEqual(
                read_data(instance / "data"), b"r15 upgraded data and a month of user data"
            )
            # r16 takes its own snapshot of the data as it is, and r15's is gone.
            self.assertEqual(
                read_data(instance / "data.pre-r16"), b"r15 upgraded data and a month of user data"
            )
            self.assertFalse((instance / "data.pre-r15").exists())
            self.assertEqual(state.pending_update["from"]["release_id"], "r15")

    def test_an_update_that_never_booted_is_still_restored_by_the_next_release(self) -> None:
        r13, r15, r16 = (
            release("r13", 13, "a" * 64),
            release("r15", 15, "b" * 64),
            release("r16", 16, "c" * 64),
        )
        with tempfile.TemporaryDirectory(prefix="android-instance-") as temporary:
            instance = Path(temporary) / "instance"
            self.apply(instance, r13)
            write_data(instance, b"data written on r13")
            android_instance.complete(instance, r13)
            self.apply(instance, r15)
            write_data(instance, b"r15 half upgraded data")
            decision, _ = self.apply(instance, r16)
            self.assertEqual(decision.action, "update")
            self.assertEqual(read_data(instance / "data"), b"data written on r13")

    def test_a_clean_shutdown_after_boot_records_the_completion(self) -> None:
        r13, r15 = release("r13", 13, "a" * 64), release("r15", 15, "b" * 64)
        with tempfile.TemporaryDirectory(prefix="android-instance-") as temporary:
            instance = Path(temporary) / "instance"
            self.apply(instance, r13)
            write_data(instance, b"data")
            self.apply(instance, r15)
            android_instance.booted(instance, r15)
            state = android_instance.complete(instance, r15, now=lambda: NOW)
            self.assertIsNone(state.pending_update)
            self.assertEqual(state.last_completed["release_id"], "r15")

    def test_a_missing_snapshot_preserves_the_unfinished_updates_data(self) -> None:
        with tempfile.TemporaryDirectory(prefix="android-instance-") as temporary:
            instance = Path(temporary) / "instance"
            self.apply(instance, release("rel-a", 100, "a" * 64))
            write_data(instance, b"guest data")
            self.apply(instance, release("rel-b", 200, "b" * 64))
            write_data(instance, b"partially upgraded data")
            shutil.rmtree(instance / "data.pre-rel-b")
            before = (instance / "instance.json").read_bytes()
            with self.assertRaises(android_instance.InstanceError):
                self.apply(instance, release("rel-d", 10000, "d" * 64))
            self.assertEqual((instance / "instance.json").read_bytes(), before)
            self.assertEqual(read_data(instance / "data"), b"partially upgraded data")

    def test_restoring_before_a_downgrade_is_refused(self) -> None:
        with tempfile.TemporaryDirectory(prefix="android-instance-") as temporary:
            instance = Path(temporary) / "instance"
            self.apply(instance, release("rel-a", 100, "a" * 64))
            write_data(instance, b"guest data")
            self.apply(instance, release("rel-b", 200, "b" * 64))
            # A release older than the restored data's: the restore happens,
            # then the release is refused as the downgrade it is.
            with self.assertRaises(android_instance.InstanceError):
                self.apply(instance, release("rel-0", 50, "0" * 64), restore_snapshot=True)

    def test_a_data_disk_instance_with_a_data_folder_migrates_to_the_folders(self) -> None:
        # An instance of data layout 1 that kept /data in its folder (iPhone
        # folder guests, macOS --host-data instances): the folder stays, the
        # data disk and its snapshots go, and the emulator makes the metadata
        # folder at the start.
        with tempfile.TemporaryDirectory(prefix="android-instance-") as temporary:
            instance = Path(temporary) / "instance"
            self.apply(instance, release("rel-a", 100, "a" * 64, layout=1))
            self.assertEqual(android_instance.read_state(instance).data_layout, 1)
            write_data(instance, b"guest data")
            (instance / "data.img").write_bytes(b"metadata and misc")
            (instance / "data.img.pre-rel-0").write_bytes(b"an old snapshot")
            decision, state = self.apply(instance, release("rel-b", 200, "b" * 64))
            self.assertEqual(decision.action, "migrate")
            self.assertEqual(state.data_layout, 2)
            self.assertEqual(state.pending_update["from"]["data_layout"], 1)
            self.assertEqual(read_data(instance / "data"), b"guest data")
            self.assertEqual(read_data(instance / "data.pre-rel-b"), b"guest data")
            self.assertFalse((instance / "data.img").exists())
            self.assertEqual(list(instance.glob("data.img.pre-*")), [])
            # Restoring the update puts the data folder back as layout 1 had
            # it, without a metadata folder, and migrates again.
            (instance / "metadata").mkdir()
            write_data(instance, b"half migrated")
            decision, state = self.apply(
                instance, release("rel-b", 200, "b" * 64), restore_snapshot=True
            )
            self.assertEqual(decision.action, "restore")
            self.assertEqual(read_data(instance / "data"), b"guest data")
            self.assertFalse((instance / "metadata").exists())
            self.assertEqual(state.data_layout, 2)
            android_instance.booted(instance, release("rel-b", 200, "b" * 64))
            self.assertEqual(list(instance.glob("*.pre-*")), [])

    def test_a_data_disk_instance_without_a_data_folder_must_be_reset(self) -> None:
        with tempfile.TemporaryDirectory(prefix="android-instance-") as temporary:
            instance = Path(temporary) / "instance"
            self.apply(instance, release("rel-a", 100, "a" * 64, layout=1))
            (instance / "data.img").write_bytes(b"all of the guest's data")
            before = (instance / "instance.json").read_bytes()
            with self.assertRaisesRegex(android_instance.InstanceError, "reset"):
                self.apply(instance, release("rel-b", 200, "b" * 64))
            # Nothing changed: no snapshot, no record of an update, the disk kept.
            self.assertEqual((instance / "instance.json").read_bytes(), before)
            self.assertEqual((instance / "data.img").read_bytes(), b"all of the guest's data")
            self.assertEqual(list(instance.glob("*.pre-*")), [])
            # A disk without instance.json is not adopted either; a reset starts over.
            decision, _state = self.apply(instance, release("rel-b", 200, "b" * 64), reset=True)
            self.assertEqual(decision.action, "reset")
            self.assertFalse((instance / "data.img").exists())
            # A pending update of a data disk cannot be restored to one.
            self.apply(instance, release("rel-a", 100, "a" * 64, layout=1))
            (instance / "data.img").write_bytes(b"disk")
            state = android_instance.read_state(instance)
            android_instance.write_state(
                instance,
                android_instance.State(
                    **{
                        **state.__dict__,
                        "pending_update": {
                            "to_release_id": "rel-a",
                            "snapshot": "data.img.pre-rel-a",
                            "from": {
                                "release_id": "rel-0",
                                "build_fingerprint": "fixture/rel-0",
                                "build_incremental": "50",
                                "system_disk_sha256": "0" * 64,
                                "data_layout": 1,
                                "last_booted": "2026-10-01T00:00:00Z",
                            },
                        },
                    }
                ),
            )
            (instance / "data.img.pre-rel-a").write_bytes(b"disk snapshot")
            with self.assertRaisesRegex(android_instance.InstanceError, "reset"):
                self.apply(instance, release("rel-b", 200, "b" * 64))

    def test_migration_needs_a_registered_step(self) -> None:
        with tempfile.TemporaryDirectory(prefix="android-instance-") as temporary:
            instance = Path(temporary) / "instance"
            self.apply(instance, release("rel-a", 100, "a" * 64))
            write_data(instance, b"guest data")
            with self.assertRaises(android_instance.InstanceError):
                self.apply(instance, release("rel-b", 200, "b" * 64, layout=3))
            self.assertIsNone(android_instance.read_state(instance).pending_update)
            steps = []
            step = android_instance.Migration(
                check=lambda folder: steps.append("check"),
                run=lambda folder: steps.append(read_data(folder / "data")),
            )
            with mock.patch.dict(android_instance.MIGRATIONS, {(2, 3): step}):
                decision, state = self.apply(instance, release("rel-b", 200, "b" * 64, layout=3))
            self.assertEqual(decision.action, "migrate")
            self.assertEqual(steps, ["check", b"guest data"])
            self.assertEqual(state.data_layout, 3)
            self.assertEqual(state.pending_update["from"]["data_layout"], 2)

    def test_reset_removes_the_instance_and_creates_it_anew(self) -> None:
        with tempfile.TemporaryDirectory(prefix="android-instance-") as temporary:
            instance = Path(temporary) / "instance"
            self.apply(instance, release("rel-b", 200, "b" * 64))
            write_data(instance, b"guest data")
            (instance / "metadata").mkdir()
            for name in ("data.pre-rel-b", "metadata.pre-rel-b"):
                (instance / name).mkdir()
            for name in ("data.img", "data.img.pre-rel-a"):
                (instance / name).write_bytes(b"left by a data disk")
            decision, state = self.apply(instance, release("rel-a", 100, "a" * 64), reset=True)
            self.assertEqual(decision.action, "reset")
            self.assertEqual(state.release_id, "rel-a")
            self.assertEqual(state.created_with, "rel-a")
            self.assertEqual(
                sorted(entry.name for entry in instance.iterdir()),
                ["identity.lock", "instance.json"],
            )

    def test_the_installation_identity_follows_the_data(self) -> None:
        # What the emulator keeps beside the data folder (synthetic here): an
        # update, a retry, a restore and a start leave it, and a reset or a new
        # data folder ends it, with what a cut-short write of it left. The
        # Bluetooth values it keeps in the file beside it (its name starts with
        # the identity file's) go the same way.
        content = (
            '{"ethernet_mac": "02:aa:bb:cc:dd:ee", "schema": 1, "serialno": "0123456789abcdef"}\n'
        )
        bluetooth_content = (
            '{"bluetooth_address": "0a:51:62:73:84:95", "bluetooth_salt": "' + "ab" * 32 + '", '
            '"schema": 1, "serialno": "0123456789abcdef"}\n'
        )
        with tempfile.TemporaryDirectory() as temporary:
            instance = Path(temporary) / "instance"
            first = release("rel-a", build=100, sha="a" * 64)
            second = release("rel-b", build=200)
            android_instance.apply(
                instance, first, android_instance.decide(None, False, False, first), now=lambda: NOW
            )
            write_data(instance, b"android data")
            identity = instance / android_instance.IDENTITY_FILE
            bluetooth = instance / (android_instance.IDENTITY_FILE + ".bluetooth")
            identity.write_text(content, encoding="utf-8")
            bluetooth.write_text(bluetooth_content, encoding="utf-8")

            def unchanged(step: str) -> None:
                self.assertEqual(identity.read_text(encoding="utf-8"), content, step)
                self.assertEqual(bluetooth.read_text(encoding="utf-8"), bluetooth_content, step)

            def decide(rel, **flags):
                state = android_instance.read_state(instance)
                return android_instance.decide(
                    state,
                    android_instance.has_data(instance),
                    android_instance.has_snapshot(instance),
                    rel,
                    android_instance.Flags(**flags),
                )

            android_instance.apply(instance, second, decide(second), now=lambda: NOW)
            unchanged("an update")
            android_instance.apply(instance, second, decide(second, retry=True), now=lambda: NOW)
            unchanged("a retry")
            # The restore puts the data back and then updates again, as the rules say.
            android_instance.apply(
                instance, second, decide(second, restore_snapshot=True), now=lambda: NOW
            )
            unchanged("a restore")
            android_instance.complete(instance, second, now=lambda: NOW)
            android_instance.apply(instance, second, decide(second), now=lambda: NOW)
            unchanged("a start")

            leftovers = [
                instance / (android_instance.IDENTITY_FILE + ".tmp-123"),
                instance / (android_instance.IDENTITY_FILE + ".bluetooth.tmp-124-0a1b2c3d"),
            ]
            for leftover in leftovers:
                leftover.write_text("half", encoding="utf-8")
            android_instance.apply(instance, second, decide(second, reset=True), now=lambda: NOW)
            self.assertFalse(
                any(path.exists() for path in [identity, bluetooth, *leftovers]), "a reset"
            )

            write_data(instance, b"android data")
            identity.write_text(content, encoding="utf-8")
            bluetooth.write_text(bluetooth_content, encoding="utf-8")
            leftovers[1].write_text("half", encoding="utf-8")
            shutil.rmtree(instance / "data")
            decision = decide(second)
            self.assertEqual(decision.action, "create")
            android_instance.apply(instance, second, decision, now=lambda: NOW)
            self.assertFalse(
                any(path.exists() for path in [identity, bluetooth, leftovers[1]]),
                "a data folder that is gone",
            )

    def test_a_reset_waits_for_a_start_that_holds_the_installation(self) -> None:
        # A start prepares the folders and makes its identity under the
        # installation's lock; a reset that interleaves would leave the identity
        # the start made after it deleted the one before. The reset runs after.
        content = (
            '{"ethernet_mac": "02:aa:bb:cc:dd:ee", "schema": 1, "serialno": "0123456789abcdef"}\n'
        )
        with tempfile.TemporaryDirectory(prefix="android-instance-") as temporary:
            instance = Path(temporary) / "instance"
            first = release("rel-a", build=100, sha="a" * 64)
            android_instance.apply(
                instance, first, android_instance.decide(None, False, False, first), now=lambda: NOW
            )
            write_data(instance, b"android data")
            identity = instance / android_instance.IDENTITY_FILE
            holding = threading.Event()

            def start() -> None:
                # The emulator's side: its own open of the lock file, as another process has.
                descriptor = os.open(
                    instance / android_instance.LOCK_FILE, os.O_RDWR | os.O_CREAT, 0o600
                )
                try:
                    fcntl.flock(descriptor, fcntl.LOCK_EX)
                    holding.set()
                    time.sleep(0.4)
                    identity.write_text(content, encoding="utf-8")
                finally:
                    os.close(descriptor)

            starter = threading.Thread(target=start)
            starter.start()
            self.assertTrue(holding.wait(10))
            state = android_instance.read_state(instance)
            reset = android_instance.decide(
                state, True, False, first, android_instance.Flags(reset=True)
            )
            began = time.monotonic()
            android_instance.apply(instance, first, reset, now=lambda: NOW)
            starter.join()
            self.assertGreaterEqual(
                time.monotonic() - began, 0.3, "the reset did not wait for the start"
            )
            self.assertFalse(
                identity.exists(), "the reset left the identity a start made meanwhile"
            )
            self.assertTrue(
                (instance / android_instance.LOCK_FILE).exists(), "the lock file was removed"
            )

    def test_an_apply_refuses_a_folder_that_became_locked_after_it_was_decided(self) -> None:
        # A restore can put a locked installation at the path between the plan
        # and the apply, or while the apply waits for the installation lock: the
        # mutation boundary checks again, so no action deletes or rewrites it.
        layouts = {
            "schema 3 record": {
                "data.img": b"locked guest data",
                "instance.json": b'{"schema": 3, "key_store": {"store": "x"}}',
                "keystore.json": b"{}",
            },
            "key files beside an ordinary record": {
                "data.img": b"locked guest data",
                "keystore.json": b"{}",
            },
        }
        for layout, locked_files in layouts.items():
            for action in ("reset", "create", "restore", "boot", "update", "retry"):
                with (
                    self.subTest(f"{action}: {layout}"),
                    tempfile.TemporaryDirectory(prefix="android-instance-") as temporary,
                ):
                    instance = Path(temporary) / "instance"
                    target = release("rel-a", 100, "a" * 64)
                    self.apply(instance, target)
                    (instance / "data.img").write_bytes(b"unlocked guest data")
                    decision = android_instance.Decision(action, "decided on the unlocked folder")
                    for name, content in locked_files.items():
                        (instance / name).write_bytes(content)
                    before = {entry.name: entry.read_bytes() for entry in instance.iterdir()}
                    with self.assertRaises(android_instance.InstanceError) as raised:
                        android_instance.apply(instance, target, decision, now=lambda: NOW)
                    self.assertEqual(str(raised.exception), android_instance.LOCKED_MESSAGE)
                    self.assertEqual(
                        {entry.name: entry.read_bytes() for entry in instance.iterdir()}, before
                    )

    def test_an_apply_waiting_for_the_lock_sees_a_folder_locked_meanwhile(self) -> None:
        with tempfile.TemporaryDirectory(prefix="android-instance-") as temporary:
            instance = Path(temporary) / "instance"
            target = release("rel-a", 100, "a" * 64)
            self.apply(instance, target)
            (instance / "data.img").write_bytes(b"unlocked guest data")
            reset = android_instance.Decision("reset", "decided before the restore")
            holding = threading.Event()

            def restore_locked_installation() -> None:
                descriptor = os.open(
                    instance / android_instance.LOCK_FILE, os.O_RDWR | os.O_CREAT, 0o600
                )
                try:
                    fcntl.flock(descriptor, fcntl.LOCK_EX)
                    holding.set()
                    time.sleep(0.3)
                    (instance / "data.img").write_bytes(b"locked guest data")
                    (instance / "keystore.json").write_bytes(b"{}")
                finally:
                    os.close(descriptor)

            restorer = threading.Thread(target=restore_locked_installation)
            restorer.start()
            self.assertTrue(holding.wait(10))
            try:
                with self.assertRaises(android_instance.InstanceError):
                    android_instance.apply(instance, target, reset, now=lambda: NOW)
            finally:
                restorer.join()
            self.assertEqual((instance / "data.img").read_bytes(), b"locked guest data")
            self.assertTrue((instance / "keystore.json").exists())

    def test_the_lock_is_waited_for_with_a_limit_and_is_reentrant(self) -> None:
        with tempfile.TemporaryDirectory(prefix="android-instance-") as temporary:
            instance = Path(temporary) / "instance"
            with android_instance.installation_lock(instance):
                # This process's own second use does not wait for itself.
                with android_instance.installation_lock(instance, limit=0.1):
                    pass
                # Another process's (here: another open file) does.
                other = os.open(instance / android_instance.LOCK_FILE, os.O_RDWR)
                try:
                    with self.assertRaises(BlockingIOError):
                        fcntl.flock(other, fcntl.LOCK_EX | fcntl.LOCK_NB)
                finally:
                    os.close(other)
            descriptor = os.open(instance / android_instance.LOCK_FILE, os.O_RDWR)
            try:
                fcntl.flock(descriptor, fcntl.LOCK_EX)
                began = time.monotonic()
                with self.assertRaises(android_instance.InstanceError):
                    with android_instance.installation_lock(instance, limit=0.2):
                        self.fail("a held installation was locked twice")
                self.assertLess(time.monotonic() - began, 5)
            finally:
                os.close(descriptor)
            # Released, it is free again.
            with android_instance.installation_lock(instance, limit=0.2):
                pass

    def test_a_create_decided_before_another_start_made_the_data_deletes_nothing(self) -> None:
        # Two launches plan "create" while the installation is absent. The first
        # applies its decision and its emulator makes the folders and the
        # identity; the second then takes the lock and must not delete what the
        # first made.
        content = (
            '{"ethernet_mac": "02:aa:bb:cc:dd:ee", "schema": 1, "serialno": "0123456789abcdef"}\n'
        )
        with tempfile.TemporaryDirectory(prefix="android-instance-") as temporary:
            instance = Path(temporary) / "instance"
            rel = release("rel-a", build=100, sha="a" * 64)
            one = android_instance.decide(None, False, False, rel)
            two = android_instance.decide(None, False, False, rel)
            self.assertEqual((one.action, two.action), ("create", "create"))
            android_instance.apply(instance, rel, one, now=lambda: NOW)
            write_data(instance, b"the first start's data")
            (instance / "metadata").mkdir()
            identity = instance / android_instance.IDENTITY_FILE
            identity.write_text(content, encoding="utf-8")
            state_before = (instance / android_instance.STATE_FILE).read_bytes()
            with self.assertRaises(android_instance.InstanceError):
                android_instance.apply(instance, rel, two, now=lambda: NOW)
            self.assertEqual(read_data(instance / "data"), b"the first start's data")
            self.assertTrue((instance / "metadata").is_dir())
            self.assertEqual(identity.read_text(encoding="utf-8"), content)
            self.assertEqual((instance / android_instance.STATE_FILE).read_bytes(), state_before)
            # What is decided afresh is a plain boot, and a person's reset still deletes.
            state = android_instance.read_state(instance)
            self.assertEqual(android_instance.decide(state, True, False, rel).action, "boot")
            reset = android_instance.decide(
                state, True, False, rel, android_instance.Flags(reset=True)
            )
            android_instance.apply(instance, rel, reset, now=lambda: NOW)
            self.assertFalse((instance / "data").exists() or identity.exists())

    def test_a_restore_decided_before_the_update_ended_changes_nothing(self) -> None:
        with tempfile.TemporaryDirectory(prefix="android-instance-") as temporary:
            instance = Path(temporary) / "instance"
            first = release("rel-a", build=100, sha="a" * 64)
            second = release("rel-b", build=200)
            android_instance.apply(
                instance, first, android_instance.decide(None, False, False, first), now=lambda: NOW
            )
            write_data(instance, b"data before the update")
            state = android_instance.read_state(instance)
            android_instance.apply(
                instance,
                second,
                android_instance.decide(state, True, False, second),
                now=lambda: NOW,
            )
            write_data(instance, b"data after the update")
            state = android_instance.read_state(instance)
            restore = android_instance.decide(
                state, True, True, second, android_instance.Flags(restore_snapshot=True)
            )
            self.assertEqual(restore.action, "restore")
            # The update boots to completion before the restore takes the lock.
            android_instance.complete(instance, second, now=lambda: NOW)
            with self.assertRaises(android_instance.InstanceError):
                android_instance.apply(instance, second, restore, now=lambda: NOW)
            self.assertEqual(read_data(instance / "data"), b"data after the update")

    def test_a_volume_without_clones_is_a_refusal(self) -> None:
        with tempfile.TemporaryDirectory(prefix="android-instance-") as temporary:
            instance = Path(temporary) / "instance"
            self.apply(instance, release("rel-a", 100, "a" * 64))
            write_data(instance, b"guest data")
            refused = android_instance.InstanceError(
                "cannot clone data (the instance needs an APFS volume)"
            )
            with mock.patch.object(android_instance, "clone_directory", side_effect=refused):
                with self.assertRaises(android_instance.InstanceError):
                    self.apply(instance, release("rel-b", 200, "b" * 64))
            # Nothing was recorded: the instance still runs the old release.
            self.assertEqual(android_instance.read_state(instance).release_id, "rel-a")

    def test_release_identity_comes_from_manifest_and_layout(self) -> None:
        with tempfile.TemporaryDirectory(prefix="android-instance-") as temporary:
            root = Path(temporary)
            (root / "guest").mkdir()
            manifest = {
                "release_id": "rel-a",
                "android": {
                    "fingerprint": "fp",
                    "build_number": 7,
                    "security_patch": "2026-10-05",
                },
            }
            layout = {"schema_version": 3, "system_disk": {"sha256": "a" * 64}}
            (root / "release-manifest.json").write_text(json.dumps(manifest))
            (root / "guest/partition-layout.json").write_text(json.dumps(layout))
            identity = android_instance.read_release(root)
            self.assertEqual(identity.identity()["build_incremental"], "7")
            self.assertEqual(identity.data_layout, android_instance.FOLDER_DATA_LAYOUT)
            for key, value in (
                ("build_number", 0),
                ("build_number", "7"),
                ("release_id", "Bad Id"),
            ):
                broken = json.loads(json.dumps(manifest))
                if key == "release_id":
                    broken[key] = value
                else:
                    broken["android"][key] = value
                (root / "release-manifest.json").write_text(json.dumps(broken))
                with self.assertRaises(android_instance.InstanceError):
                    android_instance.read_release(root)
            (root / "release-manifest.json").write_text(json.dumps(manifest))
            # A release whose layout has a data disk is older than this tool.
            for older in (
                {
                    "schema_version": 2,
                    "system_disk": {"sha256": "a" * 64},
                    "data_disk": {"layout_version": 1},
                },
                {"schema_version": 3, "system_disk": {"sha256": "a" * 64}, "data_disk": {}},
                {"schema_version": 2, "system_disk": {"sha256": "a" * 64}},
            ):
                (root / "guest/partition-layout.json").write_text(json.dumps(older))
                with self.assertRaisesRegex(android_instance.InstanceError, "older"):
                    android_instance.read_release(root)
            (root / "guest/partition-layout.json").write_text(json.dumps(layout))
            (root / "release-manifest.json").write_text("{}")
            with self.assertRaises(android_instance.InstanceError):
                android_instance.read_release(root)


class LockedFolderCases(unittest.TestCase):
    """The cases the macOS launcher's reader of a guest folder is tested against too: this
    reader refuses a key store file and a record of schema 3, and leaves any other record to the
    record's own parser."""

    def folder(self, root: Path, files: dict[str, bytes]) -> Path:
        folder = root / "guest"
        folder.mkdir()
        for name, content in files.items():
            (folder / name).write_bytes(content)
        return folder

    def test_each_file_name_is_a_key_store_file_or_not_as_the_cases_say(self) -> None:
        names, _ = key_store_cases.read()
        for case in names:
            with (
                self.subTest(case.name),
                tempfile.TemporaryDirectory(prefix="android-cases-") as temporary,
            ):
                folder = self.folder(Path(temporary), {"data.img": b"x", case.name: b"{}"})
                self.assertEqual(android_instance.locked_folder(folder) is not None, case.locked)

    def test_each_record_is_locked_or_free_as_the_cases_say(self) -> None:
        _, records = key_store_cases.read()
        for case in records:
            with (
                self.subTest(case.name),
                tempfile.TemporaryDirectory(prefix="android-cases-") as temporary,
            ):
                folder = self.folder(Path(temporary), {"data.img": b"x"})
                key_store_cases.lay_out(folder, case)
                reason = android_instance.locked_folder(folder)
                self.assertEqual(reason is not None, case.tools_locked, reason)
                if reason is not None:
                    self.assertEqual(reason, android_instance.LOCKED_MESSAGE)


if __name__ == "__main__":
    unittest.main()
