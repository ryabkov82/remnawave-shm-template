#!/usr/bin/env python3
"""Unit tests for the description migration tool (pure helpers + mocked API)."""

from __future__ import annotations

import importlib.util
import json
import threading
import unittest
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from typing import Any, Dict, List, Optional, Tuple

ROOT = __import__("pathlib").Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("migrate_description", ROOT / "scripts" / "migrate_description.py")
mod = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(mod)  # type: ignore


class TestClassify(unittest.TestCase):
    def test_classify(self) -> None:
        self.assertEqual(mod.classify(None), "empty")
        self.assertEqual(mod.classify(""), "empty")
        self.assertEqual(mod.classify("  "), "empty")
        self.assertEqual(mod.classify("SHM: login=@1, name=A, url=https://t.me/x"), "shm")
        self.assertEqual(mod.classify("HY2 per-user auth test account"), "other")


class TestParseShm(unittest.TestCase):
    def test_parse_shm(self) -> None:
        got = mod.parse_shm("SHM: login=@4205, name=Юлия, url=https://t.me/Julia")
        self.assertEqual(
            got,
            {"login": "@4205", "name": "Юлия", "url": "https://t.me/Julia"},
        )

    def test_parse_shm_missing_fields(self) -> None:
        got = mod.parse_shm("SHM: login=web_x, name=, url=")
        self.assertEqual(got, {"login": "web_x", "name": "", "url": ""})


class State:
    def __init__(self) -> None:
        self.lock = threading.Lock()
        self.metadata: Dict[int, Dict[str, Any]] = {}
        self.descriptions: Dict[int, Optional[str]] = {}
        self.metadata_puts: List[int] = []
        self.description_patches: List[int] = []

    def snapshot(self) -> Tuple[Dict[int, Optional[str]], Dict[int, Dict[str, Any]]]:
        with self.lock:
            return dict(self.descriptions), {k: dict(v) for k, v in self.metadata.items()}


STATE = State()


class Handler(BaseHTTPRequestHandler):
    def log_message(self, fmt: str, *args: Any) -> None:  # noqa: A003
        return

    def _json(self, status: int, body: Dict[str, Any]) -> None:
        raw = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def do_GET(self) -> None:  # noqa: N802
        parsed = urllib.parse.urlparse(self.path)
        if parsed.path.startswith("/api/metadata/user/"):
            user_id = int(parsed.path.rsplit("/", 1)[1])
            with STATE.lock:
                meta = STATE.metadata.get(user_id)
            if meta is None:
                self._json(404, {"message": "not found"})
                return
            self._json(200, {"response": {"metadata": meta}})
            return
        self._json(500, {"message": "unexpected get"})

    def do_PUT(self) -> None:  # noqa: N802
        parsed = urllib.parse.urlparse(self.path)
        length = int(self.headers.get("Content-Length") or "0")
        raw = self.rfile.read(length) if length else b"{}"
        body = json.loads(raw)
        if parsed.path.startswith("/api/metadata/user/"):
            user_id = int(parsed.path.rsplit("/", 1)[1])
            with STATE.lock:
                STATE.metadata[user_id] = body.get("metadata", {})
                STATE.metadata_puts.append(user_id)
            self._json(200, {"response": {"metadata": body.get("metadata", {})}})
            return
        self._json(500, {"message": "unexpected put"})

    def do_PATCH(self) -> None:  # noqa: N802
        parsed = urllib.parse.urlparse(self.path)
        length = int(self.headers.get("Content-Length") or "0")
        raw = self.rfile.read(length) if length else b"{}"
        body = json.loads(raw)
        if parsed.path == "/api/users":
            user_id = body.get("id")
            with STATE.lock:
                STATE.descriptions[user_id] = body.get("description")
                STATE.description_patches.append(user_id)
            self._json(200, {"response": {"id": user_id}})
            return
        self._json(500, {"message": "unexpected patch"})


class TestMigrationFlow(unittest.TestCase):
    httpd: ThreadingHTTPServer
    port: int

    @classmethod
    def setUpClass(cls) -> None:
        cls.httpd = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        cls.port = int(cls.httpd.server_address[1])
        threading.Thread(target=cls.httpd.serve_forever, daemon=True).start()

    @classmethod
    def tearDownClass(cls) -> None:
        cls.httpd.shutdown()
        cls.httpd.server_close()

    def setUp(self) -> None:
        with STATE.lock:
            STATE.metadata.clear()
            STATE.descriptions.clear()
            STATE.metadata_puts.clear()
            STATE.description_patches.clear()
            STATE.metadata[7] = {"existing_key": "keep-me"}
            STATE.descriptions[7] = "SHM: login=@1, name=Test, url=https://t.me/test"
            STATE.descriptions[8] = "HY2 test; not a customer"

    def _rw(self) -> mod.Remnawave:
        return mod.Remnawave(f"http://127.0.0.1:{self.port}", "tok")

    def test_apply_migrates_shm_and_merges_metadata(self) -> None:
        rw = self._rw()
        shm_rows = [
            {
                "id": 7,
                "username": "us_7",
                "classification": "shm",
                "old_description": "SHM: login=@1, name=Test, url=https://t.me/test",
                "old_metadata": {"existing_key": "keep-me"},
            }
        ]
        mod.apply_migration(rw, shm_rows)
        _, meta = STATE.snapshot()
        self.assertEqual(meta[7]["existing_key"], "keep-me", "existing metadata must be preserved")
        self.assertEqual(
            meta[7]["shm_service_info"],
            {"login": "@1", "name": "Test", "url": "https://t.me/test"},
        )
        desc, _ = STATE.snapshot()
        self.assertIsNone(desc[7], "description must be cleared after metadata verify")

    def test_verify_failure_does_not_clear_description(self) -> None:
        # Metadata write succeeds but a following GET is forced to fail: we
        # simulate by pre-clearing the metadata after the put via a subclass.
        rw = self._rw()
        shm_rows = [
            {
                "id": 9,
                "username": "us_9",
                "classification": "shm",
                "old_description": "SHM: login=@2, name=X, url=https://t.me/x",
                "old_metadata": None,
            }
        ]
        # Patch get_metadata to always return None after write (simulate a
        # backend that lost the row), so verification fails.
        orig_get = rw.get_metadata
        rw.get_metadata = lambda uid: None  # type: ignore[assignment]
        try:
            mod.apply_migration(rw, shm_rows)
        finally:
            rw.get_metadata = orig_get  # type: ignore[assignment]
        desc, _ = STATE.snapshot()
        self.assertNotIn(9, STATE.description_patches, "description must NOT be cleared when metadata verify fails")


if __name__ == "__main__":
    unittest.main()
