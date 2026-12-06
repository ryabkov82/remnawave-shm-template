#!/usr/bin/env python3
"""Unit tests for the description migration tool (INF-03..INF-07)."""

from __future__ import annotations

import importlib.util
import json
import os
import stat
import sys
import tempfile
import threading
import unittest
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from typing import Any, Dict, List, Optional, Tuple

from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("migrate_description", ROOT / "scripts" / "migrate_description.py")
mod = importlib.util.module_from_spec(SPEC)
sys.modules["migrate_description"] = mod
SPEC.loader.exec_module(mod)  # type: ignore


class TestClassify(unittest.TestCase):
    def test_classify(self) -> None:
        self.assertEqual(mod.classify(None), "empty")
        self.assertEqual(mod.classify(""), "empty")
        self.assertEqual(mod.classify("SHM: login=@1, name=A, url=https://t.me/x"), "shm")
        self.assertEqual(mod.classify("HY2 per-user auth test account"), "other")


class TestShmValueVerbatim(unittest.TestCase):
    def test_verbatim_preserves_text(self) -> None:
        # INF-03: исходная строка сохраняется целиком, без разбора.
        cases = [
            "SHM: login=@1, name=Иван, Петров, url=https://t.me/ivan",
            'SHM: login=a"b, name=O\'Brien, url=https://t.me/x',
            "SHM: login=line1\nline2, name=multi\nline, url=https://t.me/x",
            "SHM: login=😀, name=Юлия 🏠, url=https://t.me/julia",
        ]
        for desc in cases:
            self.assertEqual(mod.shm_service_info_value(desc), desc)


class TestMergedMetadata(unittest.TestCase):
    def test_merge_preserves_existing_keys(self) -> None:
        merged = mod.merged_metadata({"keep": 1}, "SHM: login=@1, name=A, url=https://t.me/x")
        self.assertEqual(
            merged,
            {"keep": 1, "shm_service_info": "SHM: login=@1, name=A, url=https://t.me/x"},
        )

    def test_merge_does_not_overwrite_existing(self) -> None:
        # INF-03: существующее несовпадающее значение не перезаписывается.
        merged = mod.merged_metadata({"shm_service_info": "other"}, "SHM: login=@1, name=A, url=https://t.me/x")
        self.assertEqual(merged, {"shm_service_info": "other"})


class State:
    def __init__(self) -> None:
        self.lock = threading.Lock()
        self.users: Dict[int, Dict[str, Any]] = {}
        self.metadata: Dict[int, Dict[str, Any]] = {}
        self.patch_calls: List[int] = []
        self.put_calls: List[int] = []

    def snapshot_calls(self) -> Tuple[List[int], List[int]]:
        with self.lock:
            return list(self.patch_calls), list(self.put_calls)


STATE = State()


class Handler(BaseHTTPRequestHandler):
    def log_message(self, fmt: str, *args: Any) -> None:  # noqa: A003
        return

    def _json(self, status: int, body: Any) -> None:
        raw = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def do_GET(self) -> None:  # noqa: N802
        parsed = urllib.parse.urlparse(self.path)
        if parsed.path == "/api/users":
            with STATE.lock:
                users = list(STATE.users.values())
            total = len(users)
            self._json(200, {"response": {"users": users, "total": total}})
            return
        if parsed.path.startswith("/api/users/"):
            user_id = int(parsed.path.rsplit("/", 1)[1])
            with STATE.lock:
                user = STATE.users.get(user_id)
            if user is None:
                self._json(404, {"errorCode": "A063", "message": "User with specified params not found"})
                return
            self._json(200, {"response": user})
            return
        if parsed.path.startswith("/api/metadata/user/"):
            user_id = int(parsed.path.rsplit("/", 1)[1])
            with STATE.lock:
                meta = STATE.metadata.get(user_id)
            if meta is None:
                self._json(404, {"errorCode": "A226", "message": "Metadata not found"})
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
                STATE.put_calls.append(user_id)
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
                if user_id in STATE.users:
                    STATE.users[user_id]["description"] = body.get("description")
                    STATE.patch_calls.append(user_id)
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

    def _rw(self) -> mod.Remnawave:
        return mod.Remnawave(f"http://127.0.0.1:{self.port}", "tok")

    def setUp(self) -> None:
        with STATE.lock:
            STATE.users.clear()
            STATE.metadata.clear()
            STATE.patch_calls.clear()
            STATE.put_calls.clear()

    def _seed(self, user_id: int, username: str, description: Optional[str]) -> None:
        with STATE.lock:
            STATE.users[user_id] = {"id": user_id, "username": username, "description": description}

    def _shm_row(self, user_id: int, username: str, description: str) -> Dict[str, Any]:
        return {
            "id": user_id,
            "username": username,
            "classification": "shm",
            "old_description": description,
            "old_metadata": None,
        }

    def test_apply_migrates_and_clears(self) -> None:
        desc = "SHM: login=@1, name=A, url=https://t.me/a"
        self._seed(7, "us_7", desc)
        row = self._shm_row(7, "us_7", desc)
        counters = mod.apply_migration(self._rw(), [row])
        self.assertTrue(counters.ok())
        self.assertEqual(counters.processed, 1)
        with STATE.lock:
            self.assertEqual(STATE.users[7]["description"], None)
            self.assertEqual(
                STATE.metadata[7],
                {"shm_service_info": desc},
            )

    def test_apply_idempotent_skip_already_migrated(self) -> None:
        self._seed(7, "us_7", None)
        row = self._shm_row(7, "us_7", "SHM: login=@1, name=A, url=https://t.me/a")
        counters = mod.apply_migration(self._rw(), [row])
        self.assertTrue(counters.ok())
        self.assertEqual(counters.skipped, 1)
        with STATE.lock:
            self.assertEqual(STATE.patch_calls.count(7), 0)

    def test_apply_conflict_on_description_change(self) -> None:
        # INF-05: неожиданное изменение description — конфликт, не перезаписываем.
        self._seed(7, "us_7", "SHM: login=@NEW, name=New, url=https://t.me/new")
        row = self._shm_row(7, "us_7", "SHM: login=@1, name=A, url=https://t.me/a")
        counters = mod.apply_migration(self._rw(), [row])
        self.assertEqual(counters.conflict, 1)
        with STATE.lock:
            self.assertEqual(STATE.put_calls.count(7), 0)
            self.assertEqual(STATE.users[7]["description"], "SHM: login=@NEW, name=New, url=https://t.me/new")

    def test_apply_conflict_on_metadata_change(self) -> None:
        # INF-05: metadata изменился с момента backup — конфликт.
        desc = "SHM: login=@1, name=A, url=https://t.me/a"
        self._seed(7, "us_7", desc)
        with STATE.lock:
            STATE.metadata[7] = {"shm_service_info": "someone else wrote this"}
        row = self._shm_row(7, "us_7", desc)
        counters = mod.apply_migration(self._rw(), [row])
        self.assertEqual(counters.conflict, 1)

    def test_apply_does_not_overwrite_existing_shm_service_info(self) -> None:
        # INF-03: существующее несовпадающее значение не перезаписывается.
        desc = "SHM: login=@1, name=A, url=https://t.me/a"
        self._seed(7, "us_7", desc)
        with STATE.lock:
            STATE.metadata[7] = {"shm_service_info": "legacy custom value"}
        row = self._shm_row(7, "us_7", desc)
        row["old_metadata"] = {"shm_service_info": "legacy custom value"}
        counters = mod.apply_migration(self._rw(), [row])
        # shm_service_info не перезаписывается; description очищается.
        self.assertEqual(counters.processed, 1)
        with STATE.lock:
            self.assertEqual(STATE.metadata[7]["shm_service_info"], "legacy custom value")
            self.assertEqual(STATE.users[7]["description"], None)

    def test_restore_only_migrated_and_restores_absence(self) -> None:
        # INF-06: restore только затронутых; исходное отсутствие metadata -> {}.
        desc = "SHM: login=@1, name=A, url=https://t.me/a"
        self._seed(7, "us_7", None)
        with STATE.lock:
            STATE.metadata[7] = {"shm_service_info": desc}
        row = self._shm_row(7, "us_7", desc)
        counters = mod.restore(self._rw(), [row])
        self.assertTrue(counters.ok())
        with STATE.lock:
            self.assertEqual(STATE.users[7]["description"], desc)
            self.assertEqual(STATE.metadata[7], {})

    def test_restore_conflict_on_newer_data(self) -> None:
        # INF-06: более свежие данные не перезаписываются.
        self._seed(7, "us_7", " (Пользовательское имя)")
        row = self._shm_row(7, "us_7", "SHM: login=@1, name=A, url=https://t.me/a")
        counters = mod.restore(self._rw(), [row])
        self.assertEqual(counters.conflict, 1)
        with STATE.lock:
            self.assertEqual(STATE.users[7]["description"], " (Пользовательское имя)")

    def test_restore_skips_other(self) -> None:
        # INF-06: «прочие» (тестовые) не восстанавливаются.
        self._seed(8, "hy2-test-a", "HY2 test; not a customer")
        row = {
            "id": 8,
            "username": "hy2-test-a",
            "classification": "other",
            "old_description": "HY2 test; not a customer",
            "old_metadata": None,
        }
        counters = mod.restore(self._rw(), [row])
        self.assertEqual(counters.total, 0)
        with STATE.lock:
            self.assertEqual(STATE.patch_calls.count(8), 0)

    def test_verify_reports_errors_and_other_unchanged(self) -> None:
        desc = "SHM: login=@1, name=A, url=https://t.me/a"
        # правильно мигрированная SHM-строка
        self._seed(7, "us_7", None)
        with STATE.lock:
            STATE.metadata[7] = {"shm_service_info": desc}
        # не мигрированная SHM-строка (description не очищен)
        self._seed(9, "us_9", "SHM: login=@9, name=B, url=https://t.me/b")
        # тестовая «прочая» строка — должна остаться неизменной
        self._seed(8, "hy2-test-a", "HY2 test; not a customer")

        backup = [
            self._shm_row(7, "us_7", desc),
            self._shm_row(9, "us_9", "SHM: login=@9, name=B, url=https://t.me/b"),
            {
                "id": 8,
                "username": "hy2-test-a",
                "classification": "other",
                "old_description": "HY2 test; not a customer",
                "old_metadata": None,
            },
        ]
        counters = mod.verify(self._rw(), backup)
        self.assertFalse(counters.ok())
        self.assertEqual(counters.error, 1, "строка 9 не очищена — error")
        with STATE.lock:
            self.assertEqual(STATE.users[8]["description"], "HY2 test; not a customer")

    def test_apply_resumes_partial_metadata(self) -> None:
        # INF-04/05: прерванная миграция (metadata записан, description не очищен)
        # при повторном --apply завершается, а не регистрирует конфликт.
        desc = "SHM: login=@1, name=A, url=https://t.me/a"
        self._seed(7, "us_7", desc)
        with STATE.lock:
            STATE.metadata[7] = {"shm_service_info": desc}  # metadata уже записан
        row = self._shm_row(7, "us_7", desc)
        counters = mod.apply_migration(self._rw(), [row])
        self.assertTrue(counters.ok())
        self.assertEqual(counters.processed, 1)
        with STATE.lock:
            self.assertEqual(STATE.users[7]["description"], None)
            self.assertEqual(STATE.metadata[7], {"shm_service_info": desc})

    def test_apply_resume_idempotent_when_done(self) -> None:
        # Повторный запуск после полной миграции — skip.
        desc = "SHM: login=@1, name=A, url=https://t.me/a"
        self._seed(7, "us_7", None)
        with STATE.lock:
            STATE.metadata[7] = {"shm_service_info": desc}
        row = self._shm_row(7, "us_7", desc)
        counters = mod.apply_migration(self._rw(), [row])
        self.assertTrue(counters.ok())
        self.assertEqual(counters.skipped, 1)

    def test_verify_other_changed_is_error(self) -> None:
        # INF-07: изменение «прочей» учётки — error.
        self._seed(8, "hy2-test-a", "CHANGED")
        backup = [{
            "id": 8,
            "username": "hy2-test-a",
            "classification": "other",
            "old_description": "HY2 test; not a customer",
            "old_metadata": None,
        }]
        counters = mod.verify(self._rw(), backup)
        self.assertEqual(counters.error, 1)


class TestBackupImmutability(unittest.TestCase):
    def test_backup_refuses_overwrite(self) -> None:
        # INF-04: первоначальная копия не перезаписывается автоматически.
        with self.assertRaises(mod.MigrationError):
            mod.write_backup("/tmp/nonexistent-dir-should-fail/backup.json", [])
        # Используем временный каталог.
        with tempfile.TemporaryDirectory() as tmp:
            path = os.path.join(tmp, "sub", "backup.json")
            mod.write_backup(path, [{"a": 1}])
            mode = stat.S_IMODE(os.stat(path).st_mode)
            self.assertEqual(mode, 0o600)
            dirmode = stat.S_IMODE(os.stat(os.path.dirname(path)).st_mode)
            self.assertEqual(dirmode, 0o700)
            with self.assertRaises(mod.MigrationError):
                mod.write_backup(path, [{"a": 2}])
            # Первоначальная копия не изменилась.
            self.assertEqual(mod.load_backup(path), [{"a": 1}])


if __name__ == "__main__":
    unittest.main()
