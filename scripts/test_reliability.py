#!/usr/bin/env python3
"""Regression checks for the queue-merge, verification, and backup rules.

These mirror the Swift helpers in SharedCore so the invariants can be
verified on Linux CI hosts that cannot compile the iOS app.
"""
from __future__ import annotations

import unittest
from dataclasses import dataclass, field
from typing import Iterable
from uuid import UUID, uuid4


@dataclass
class Item:
    id: UUID
    name: str
    state: str = "queued"


def merge(disk: list[Item], incoming: list[Item], known_ids: set[UUID]) -> list[Item]:
    incoming_ids = {item.id for item in incoming}
    merged = list(incoming)
    for item in disk:
        if item.id not in incoming_ids and item.id not in known_ids:
            merged.append(item)
    return merged


def is_confirmed(
    hash_value: str | None,
    exists_on_server: bool,
    files: Iterable[tuple[str, str, int, bool]],
    item_name: str,
    item_folder: str,
    item_size: int,
) -> bool:
    if hash_value is not None and exists_on_server:
        return True
    for name, folder, size, verified in files:
        if (
            verified
            and size == item_size
            and name == item_name
            and (not item_folder or folder == item_folder)
        ):
            return True
    return False


def should_enqueue(
    asset_id: str,
    completed: set[str],
    pending: set[str],
    queued_asset_ids: set[str],
) -> bool:
    if asset_id in completed:
        return False
    if asset_id in queued_asset_ids:
        return False
    if asset_id in pending:
        return True
    return True


class QueueMergeTests(unittest.TestCase):
    def test_keeps_items_added_by_the_other_process(self) -> None:
        app_item = Item(uuid4(), "app.jpg")
        share_item = Item(uuid4(), "share.jpg")
        merged = merge(
            disk=[app_item, share_item],
            incoming=[app_item],
            known_ids={app_item.id},
        )
        self.assertEqual({item.id for item in merged}, {app_item.id, share_item.id})

    def test_does_not_resurrect_a_deletion(self) -> None:
        kept = Item(uuid4(), "kept.jpg")
        removed = Item(uuid4(), "removed.jpg")
        merged = merge(
            disk=[kept, removed],
            incoming=[kept],
            known_ids={kept.id, removed.id},
        )
        self.assertEqual([item.id for item in merged], [kept.id])

    def test_incoming_state_wins_for_owned_items(self) -> None:
        item_id = uuid4()
        disk = [Item(item_id, "a.jpg", state="queued")]
        incoming = [Item(item_id, "a.jpg", state="uploading")]
        merged = merge(disk=disk, incoming=incoming, known_ids={item_id})
        self.assertEqual(merged[0].state, "uploading")

    def test_share_extension_append_does_not_drop_app_items(self) -> None:
        app_item = Item(uuid4(), "from-app.jpg")
        share_item = Item(uuid4(), "from-share.jpg")
        # Share extension loaded only its own new item after a stale read.
        merged = merge(
            disk=[app_item],
            incoming=[share_item],
            known_ids={share_item.id},
        )
        self.assertEqual({item.name for item in merged}, {"from-app.jpg", "from-share.jpg"})


class VerificationTests(unittest.TestCase):
    def test_complete_alone_is_not_enough(self) -> None:
        self.assertFalse(
            is_confirmed(
                hash_value="abc",
                exists_on_server=False,
                files=[("photo.jpg", "cam", 12, False)],
                item_name="photo.jpg",
                item_folder="cam",
                item_size=12,
            )
        )

    def test_exists_endpoint_confirms_verified_hash(self) -> None:
        self.assertTrue(
            is_confirmed(
                hash_value="abc",
                exists_on_server=True,
                files=[],
                item_name="photo.jpg",
                item_folder="cam",
                item_size=12,
            )
        )

    def test_files_list_requires_verified_flag(self) -> None:
        self.assertTrue(
            is_confirmed(
                hash_value=None,
                exists_on_server=False,
                files=[("photo.jpg", "cam", 12, True)],
                item_name="photo.jpg",
                item_folder="cam",
                item_size=12,
            )
        )


class BackupAssetTests(unittest.TestCase):
    def test_retries_pending_asset_removed_from_queue(self) -> None:
        self.assertTrue(
            should_enqueue("asset-1", completed=set(), pending={"asset-1"}, queued_asset_ids=set())
        )

    def test_skips_asset_still_in_queue(self) -> None:
        self.assertFalse(
            should_enqueue(
                "asset-1",
                completed=set(),
                pending={"asset-1"},
                queued_asset_ids={"asset-1"},
            )
        )

    def test_skips_verified_asset(self) -> None:
        self.assertFalse(
            should_enqueue(
                "asset-1",
                completed={"asset-1"},
                pending=set(),
                queued_asset_ids=set(),
            )
        )

    def test_enqueues_new_asset(self) -> None:
        self.assertTrue(
            should_enqueue("asset-2", completed=set(), pending=set(), queued_asset_ids=set())
        )


if __name__ == "__main__":
    unittest.main()
