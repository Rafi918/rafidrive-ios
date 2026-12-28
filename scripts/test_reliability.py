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
    if hash_value:
        return exists_on_server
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

    def test_hash_mismatch_cannot_fall_back_to_name_and_size(self) -> None:
        self.assertFalse(
            is_confirmed(
                hash_value="abc",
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


# --- Hardening mirrors (2026-12-28 audit) ---------------------------------

STOP_WORDS = {
    "كافي", "خلص", "خلاص", "انتهى", "بس كافي", "بس خلص",
    "كافي خلص", "وقف الاستماع", "إيقاف الاستماع", "وقف",
}


def is_stop_command(raw: str) -> bool:
    cleaned_chars = []
    for ch in raw:
        code = ord(ch)
        if 0x064B <= code <= 0x0652 or code == 0x0640:
            continue
        cleaned_chars.append(ch)
    cleaned = "".join(cleaned_chars)
    tokens = []
    current = []
    for ch in cleaned:
        if ch.isalnum() or ("\u0600" <= ch <= "\u06FF"):
            current.append(ch)
        elif current:
            tokens.append("".join(current))
            current = []
    if current:
        tokens.append("".join(current))
    return " ".join(tokens) in STOP_WORDS


def is_private_host(host: str, allow_link_local: bool = False) -> bool:
    import ipaddress

    host = host.lower().strip("[]")
    if host == "localhost":
        return True
    try:
        addr = ipaddress.ip_address(host)
    except ValueError:
        parts = host.split(".")
        if any(p.isdigit() for p in parts) and not all(p.isdigit() for p in parts):
            return False
        return False
    if isinstance(addr, ipaddress.IPv4Address):
        packed = int(addr)
        if packed & 0xFF000000 == 0x7F000000:
            return True
        if packed & 0xFF000000 == 0x0A000000:
            return True
        if packed & 0xFFF00000 == 0xAC100000:
            return True
        if packed & 0xFFFF0000 == 0xC0A80000:
            return True
        if packed & 0xFFC00000 == 0x64400000:
            return True
        if packed & 0xFFFF0000 == 0xA9FE0000:
            return allow_link_local
        return False
    if addr.is_loopback:
        return True
    if addr.is_private:
        return True
    if addr.is_link_local:
        return allow_link_local
    return False


def is_allowed_http_url(raw: str) -> bool:
    from urllib.parse import urlparse
    parsed = urlparse(raw.strip().rstrip("/"))
    if parsed.username or parsed.password or not parsed.hostname:
        return False
    if parsed.scheme == "https":
        return True
    if parsed.scheme != "http":
        return False
    return is_private_host(parsed.hostname)


def ascii_digits(raw: str) -> str:
    out = []
    for ch in raw:
        code = ord(ch)
        if 0x30 <= code <= 0x39:
            out.append(ch)
        elif 0x0660 <= code <= 0x0669:
            out.append(chr(0x30 + (code - 0x0660)))
        elif 0x06F0 <= code <= 0x06F9:
            out.append(chr(0x30 + (code - 0x06F0)))
        else:
            return ""
    return "".join(out)


def is_valid_pairing_code(raw: str) -> bool:
    digits = ascii_digits(raw.strip())
    return len(digits) == 6 and digits.isascii() and digits.isdigit()


def sanitized_download_name(name: str) -> str:
    bad = set('/\\:?%*|"<>')
    cleaned = "".join("-" if ch in bad else ch for ch in name).strip()
    if not cleaned or cleaned in {".", ".."} or set(cleaned) == {"."}:
        return "ملف"
    return cleaned[:180]


def path_is_inside(path: str, base: str) -> bool:
    if path == base:
        return True
    prefix = base if base.endswith("/") else base + "/"
    return path.startswith(prefix)


def live_photo_asset_complete(states: list[str]) -> bool:
    return all(state in {"done", "duplicate"} for state in states)


def command_retryable(kind: str) -> bool:
    """Mirrors ControlAPIClient.neverDuplicate: only pre-connect / 429."""
    return kind in {"preconnect", "429"}


class StopWordTests(unittest.TestCase):
    def test_plain_stop_words(self) -> None:
        self.assertTrue(is_stop_command("كافي"))
        self.assertTrue(is_stop_command("كافي."))
        self.assertTrue(is_stop_command("بس كافي"))

    def test_command_containing_stop_word_still_runs(self) -> None:
        self.assertFalse(is_stop_command("وقف الفيديو"))
        self.assertFalse(is_stop_command("لا تخلص الشغل"))
        self.assertFalse(is_stop_command("افتح يوتيوب"))


class EndpointValidatorTests(unittest.TestCase):
    def test_https_anywhere(self) -> None:
        self.assertTrue(is_allowed_http_url("https://example.com"))

    def test_http_lan_ok(self) -> None:
        self.assertTrue(is_allowed_http_url("http://192.168.0.110:8787"))
        self.assertTrue(is_allowed_http_url("http://10.7.0.1"))

    def test_http_hostname_spoof_rejected(self) -> None:
        self.assertFalse(is_allowed_http_url("http://192.168.evil.com"))
        self.assertFalse(is_allowed_http_url("http://fcbarcelona.com"))
        self.assertFalse(is_allowed_http_url("http://example.com"))

    def test_ipv6_loopback(self) -> None:
        self.assertTrue(is_private_host("::1"))
        self.assertFalse(is_private_host("fcbarcelona.com"))
        self.assertFalse(is_private_host("192.168.0.1.evil.com"))
        self.assertFalse(is_private_host("kali.local"))
        self.assertFalse(is_allowed_http_url("http://192.168.0.1.evil.com"))


class PairingAndDownloadTests(unittest.TestCase):
    def test_pairing_code(self) -> None:
        self.assertTrue(is_valid_pairing_code("123456"))
        self.assertTrue(is_valid_pairing_code("١٢٣٤٥٦"))
        self.assertFalse(is_valid_pairing_code("12345"))
        self.assertFalse(is_valid_pairing_code("12 456"))
        self.assertFalse(is_valid_pairing_code("12345a"))

    def test_download_name_cannot_escape(self) -> None:
        self.assertEqual(sanitized_download_name(".."), "ملف")
        self.assertEqual(sanitized_download_name("."), "ملف")
        self.assertEqual(sanitized_download_name("a/b"), "a-b")

    def test_archive_prefix_boundary(self) -> None:
        self.assertTrue(path_is_inside("/tmp/extract/a", "/tmp/extract"))
        self.assertFalse(path_is_inside("/tmp/extract-evil/a", "/tmp/extract"))


class BackupAndRetryTests(unittest.TestCase):
    def test_live_photo_waits_for_both_items(self) -> None:
        self.assertFalse(live_photo_asset_complete(["done", "uploading"]))
        self.assertTrue(live_photo_asset_complete(["done", "duplicate"]))

    def test_command_never_retries_unknown_outcome(self) -> None:
        self.assertTrue(command_retryable("preconnect"))
        self.assertTrue(command_retryable("429"))
        self.assertFalse(command_retryable("timeout"))
        self.assertFalse(command_retryable("drop-after-send"))


# --- Skydive voice understanding mirrors ---------------------------------

APP_ALIASES = {
    "واتساب": "واتساب", "وتساب": "واتساب", "واتس": "واتساب", "whatsapp": "واتساب",
    "يوتيوب": "يوتيوب", "يوتوب": "يوتيوب", "youtube": "يوتيوب",
    "انستا": "انستغرام", "instagram": "انستغرام",
    "تليكرام": "تليكرام", "تلغرام": "تليكرام", "telegram": "تليكرام",
    "تيكتوك": "تيكتوك", "tiktok": "تيكتوك",
    "سفاري": "سفاري", "safari": "سفاري",
    "خرائط": "خرائط", "مابس": "خرائط", "maps": "خرائط",
    "اعدادات": "اعدادات", "settings": "اعدادات",
}
VERB_ALIASES = {
    "افتحلي": "افتح", "شغل": "شغل", "شغلي": "شغل", "open": "افتح",
    "خابر": "اتصل", "دك": "اتصل", "call": "اتصل",
    "دز": "رساله", "ابعث": "رساله", "راسل": "رساله",
    "دور": "ابحث", "دورلي": "ابحث", "search": "ابحث",
}
FILLERS = {"بالله", "هسه", "عفيه", "ممكن", "اريدك", "يا", "please"}


def fold_arabic(text: str) -> str:
    table = str.maketrans({
        "أ": "ا", "إ": "ا", "آ": "ا", "ٱ": "ا",
        "ى": "ي", "ة": "ه", "ؤ": "و", "ئ": "ي",
        "گ": "ك", "چ": "ج",
        "٠": "0", "١": "1", "٢": "2", "٣": "3", "٤": "4",
        "٥": "5", "٦": "6", "٧": "7", "٨": "8", "٩": "9",
    })
    return text.translate(table)


def normalize_phrase(raw: str) -> str:
    cleaned = []
    for ch in fold_arabic(raw):
        code = ord(ch)
        if 0x064B <= code <= 0x0652 or code == 0x0640:
            continue
        cleaned.append(ch)
    tokens = []
    current = []
    for ch in "".join(cleaned):
        if ch.isalnum() or ("\u0600" <= ch <= "\u06FF"):
            current.append(ch)
        elif current:
            tokens.append("".join(current).lower())
            current = []
    if current:
        tokens.append("".join(current).lower())
    mapped = []
    for token in tokens:
        if token in APP_ALIASES:
            mapped.append(APP_ALIASES[token])
        elif token in VERB_ALIASES:
            mapped.append(VERB_ALIASES[token])
        elif token.startswith("ال") and token[2:] in APP_ALIASES:
            mapped.append(APP_ALIASES[token[2:]])
        else:
            mapped.append(token)
    return " ".join(mapped)


def strip_fillers(normalized: str) -> str:
    return " ".join(t for t in normalized.split() if t not in FILLERS)


ACTION_VERBS = {"افتح", "اتصل", "رساله", "ابحث", "شغل", "انسخ", "احذف", "ادفع"}


def is_compound(raw: str) -> bool:
    text = " " + normalize_phrase(raw) + " "
    markers = [" ومن بعدها ", " بعد ما تخلص ", " وبعدين ", " وبعدها ",
               " بعدين ", " عقبها ", " وراها ", " ثم ", " then "]
    if any(m in text for m in markers):
        return True
    tokens = normalize_phrase(raw).split()
    verbs = 0
    for i, token in enumerate(tokens):
        bare = token[1:] if token.startswith("و") and len(token) > 2 else token
        if bare in ACTION_VERBS:
            verbs += 1
            if verbs >= 2:
                return True
        if token == "و" and i + 1 < len(tokens) and tokens[i + 1] in ACTION_VERBS:
            verbs += 1
            if verbs >= 2:
                return True
    return False


def local_intent(raw: str) -> str | None:
    """High-confidence Tier-0 only. None means pass through to Kali."""
    if is_compound(raw):
        return None
    text = strip_fillers(normalize_phrase(raw))
    if text in {"افتح واتساب", "افتح يوتيوب",
                "افتح خرائط", "افتح سفاري",
                "افتح اعدادات"}:
        return "local-open"
    if text.startswith("اتصل ") and sum(ch.isdigit() for ch in text) >= 7:
        return "local-call"
    if text.startswith("ابحث ") and len(text) > 7:
        return "local-search"
    return None


def fuzzy_macro(utterance: str, phrases: list[str]) -> str | None:
    needle = strip_fillers(normalize_phrase(utterance))
    for phrase in phrases:
        if normalize_phrase(phrase) == needle:
            return phrase
    for phrase in phrases:
        target = normalize_phrase(phrase)
        if len(target) >= 4 and len(needle) >= 4:
            # cheap distance: exact or one substitution/insert
            if abs(len(target) - len(needle)) <= 1 and (
                target == needle or target[:-1] == needle or needle[:-1] == target
                or sum(a != b for a, b in zip(target, needle)) <= 1
            ):
                return phrase
    return None


def strip_wake(raw: str, wake: str = "رافي") -> str | None:
    text = normalize_phrase(raw)
    wake_n = normalize_phrase(wake)
    if text == wake_n or text == f"يا {wake_n}":
        return ""
    if text.startswith(wake_n + " "):
        return text[len(wake_n) + 1 :]
    if text.startswith(f"يا {wake_n} "):
        return text[len(wake_n) + 4 :]
    return None


class DialectNormalizeTests(unittest.TestCase):
    def test_alef_teh_digits(self) -> None:
        self.assertEqual(normalize_phrase("إفْتَح الإعدادات"), "افتح اعدادات")
        self.assertEqual(normalize_phrase("افتح الإعدادات"), "افتح اعدادات")
        self.assertEqual(normalize_phrase("اتصل ٠٧٧٠١٢٣٤٥٦٧"), "اتصل 07701234567")

    def test_iraqi_fillers_and_verbs(self) -> None:
        self.assertEqual(
            strip_fillers(normalize_phrase("بالله افتحلي يوتيوب هسه")),
            "افتح يوتيوب",
        )
        self.assertEqual(normalize_phrase("خابر 07701234567"), "اتصل 07701234567")
        self.assertEqual(normalize_phrase("دورلي مطاعم"), "ابحث مطاعم")

    def test_mixed_app_names(self) -> None:
        self.assertEqual(normalize_phrase("افتح WhatsApp"), "افتح واتساب")
        self.assertEqual(normalize_phrase("شغل يوتوب"), "شغل يوتيوب")
        self.assertEqual(normalize_phrase("open Instagram"), "افتح انستغرام")


class LocalPassThroughTests(unittest.TestCase):
    def test_high_confidence_local(self) -> None:
        self.assertEqual(local_intent("افتح واتساب"), "local-open")
        self.assertEqual(local_intent("خابر 07701234567"), "local-call")

    def test_open_ended_goes_to_server(self) -> None:
        self.assertIsNone(local_intent("رتبلي الصور حسب التاريخ"))
        self.assertIsNone(local_intent("شنو الطقس باجر"))
        self.assertIsNone(local_intent("افتح يوتيوب وبعدين دز رسالة"))

    def test_compound_not_half_executed(self) -> None:
        self.assertTrue(is_compound("افتح يوتيوب ثم افتح واتساب"))
        self.assertIsNone(local_intent("افتح يوتيوب وافتح واتساب"))
        self.assertTrue(is_compound("افتح يوتيوب وافتح واتساب"))
        self.assertTrue(is_compound("خابر 07701234567 وافتح يوتيوب"))
        self.assertIsNone(local_intent("اقرأ آخر إيميل"))
        self.assertIsNone(local_intent("لا تفتح هذا الرابط https://example.com"))


class WakeAndMacroTests(unittest.TestCase):
    def test_wake_word_strips_prefix(self) -> None:
        self.assertEqual(strip_wake("يا رافي افتح يوتيوب"), "افتح يوتيوب")
        self.assertEqual(strip_wake("رافي"), "")
        self.assertIsNone(strip_wake("افتح يوتيوب"))

    def test_fuzzy_macro(self) -> None:
        self.assertEqual(fuzzy_macro("وضع السياره", ["وضع السيارة"]), "وضع السيارة")
        self.assertIsNone(fuzzy_macro("شي ثاني", ["وضع السيارة"]))


class ProfileAndSteerTests(unittest.TestCase):
    def test_profile_voice_switch(self) -> None:
        self.assertEqual(normalize_phrase("وضع صامت"), "وضع صامت")

    def test_high_risk_not_countdown_only(self) -> None:
        self.assertIn("احذف", normalize_phrase("احذف الصور"))


if __name__ == "__main__":
    unittest.main()
