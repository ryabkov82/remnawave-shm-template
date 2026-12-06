#!/usr/bin/env python3
"""Unit tests for the description migration tool (INF-02..INF-07)."""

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
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple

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


class TestExpectedMetadata(unittest.TestCase):
    def test_expected_preserves_existing_keys(self) -> None:
        expected = mod.expected_metadata({"keep": 1}, "SHM: login=@1, name=A, url=https://t.me/x")
        self.assertEqual(
            expected,
            {"keep": 1, "shm_service_info": "SHM: login=@1, name=A, url=https://t.me/x"},
        )

    def test_conflicting_shm_info_detected(self) -> None:
        # INF-03: существующее значение, отличное от исходного, — конфликт.
        self.assertTrue(mod.has_conflicting_shm_info({"shm_service_info": "other"}, "SHM: login=@1, name=A, url=https://t.me/x"))
        self.assertFalse(mod.has_conflicting_shm_info({"shm_service_info": "SHM: login=@1, name=A, url=https://t.me/x"}, "SHM: login=@1, name=A, url=https://t.me/x"))
        self.assertFalse(mod.has_conflicting_shm_info({}, "SHM: login=@1, name=A, url=https://t.me/x"))
        self.assertFalse(mod.has_conflicting_shm_info(None, "SHM: login=@1, name=A, url=https://t.me/x"))


class State:
    def __init__(self) -> None:
        self.lock = threading.Lock()
        self.users: Dict[int, Dict[str, Any]] = {}
        self.metadata: Dict[int, Dict[str, Any]] = {}
        self.patch_calls: List[int] = []
        self.put_calls: List[int] = []
        self.metadata_raw: Optional[str] = None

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
                raw = STATE.metadata_raw
            if raw is not None:
                self._json(404, raw)  # используется для проверки fail-closed
                return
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
            STATE.metadata_raw = None

    def _seed(self, user_id: int, username: str, description: Optional[str]) -> None:
        with STATE.lock:
            STATE.users[user_id] = {"id": user_id, "username": username, "description": description}

    def _shm_row(self, user_id: int, username: str, description: str, old_metadata: Optional[Dict[str, Any]] = None) -> Dict[str, Any]:
        return {
            "id": user_id,
            "username": username,
            "classification": "shm",
            "old_description": description,
            "old_metadata": old_metadata,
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
            self.assertEqual(STATE.metadata[7], {"shm_service_info": desc})

    def test_apply_idempotent_skip_already_migrated(self) -> None:
        # INF-05: пустое description — успешно только при корректной metadata.
        desc = "SHM: login=@1, name=A, url=https://t.me/a"
        self._seed(7, "us_7", None)
        with STATE.lock:
            STATE.metadata[7] = {"shm_service_info": desc}
        row = self._shm_row(7, "us_7", desc)
        counters = mod.apply_migration(self._rw(), [row])
        self.assertTrue(counters.ok())
        self.assertEqual(counters.skipped, 1)

    def test_apply_empty_description_without_metadata_is_conflict(self) -> None:
        # INF-05: пустое description без корректной metadata — conflict.
        desc = "SHM: login=@1, name=A, url=https://t.me/a"
        self._seed(7, "us_7", None)  # description пуст, metadata отсутствует
        row = self._shm_row(7, "us_7", desc)
        counters = mod.apply_migration(self._rw(), [row])
        self.assertEqual(counters.conflict, 1)

    def test_apply_conflict_on_description_change(self) -> None:
        self._seed(7, "us_7", "SHM: login=@NEW, name=New, url=https://t.me/new")
        row = self._shm_row(7, "us_7", "SHM: login=@1, name=A, url=https://t.me/a")
        counters = mod.apply_migration(self._rw(), [row])
        self.assertEqual(counters.conflict, 1)
        with STATE.lock:
            self.assertEqual(STATE.put_calls.count(7), 0)

    def test_apply_conflict_on_metadata_change(self) -> None:
        desc = "SHM: login=@1, name=A, url=https://t.me/a"
        self._seed(7, "us_7", desc)
        with STATE.lock:
            STATE.metadata[7] = {"other": "someone wrote this"}
        row = self._shm_row(7, "us_7", desc)
        counters = mod.apply_migration(self._rw(), [row])
        self.assertEqual(counters.conflict, 1)

    def test_apply_conflict_when_shm_service_info_differs(self) -> None:
        # INF-03: существующий shm_service_info != исходному description — conflict.
        desc = "SHM: login=@1, name=A, url=https://t.me/a"
        self._seed(7, "us_7", desc)
        with STATE.lock:
            STATE.metadata[7] = {"shm_service_info": "legacy custom value"}
        row = self._shm_row(7, "us_7", desc, old_metadata={"shm_service_info": "legacy custom value"})
        counters = mod.apply_migration(self._rw(), [row])
        self.assertEqual(counters.conflict, 1)
        with STATE.lock:
            self.assertEqual(STATE.users[7]["description"], desc)  # исходный description сохранён
            self.assertEqual(STATE.metadata[7]["shm_service_info"], "legacy custom value")

    def test_apply_resumes_partial_metadata(self) -> None:
        # INF-04/05: metadata записан, description не очищен — повторный запуск
        # завершает миграцию (очищает description).
        desc = "SHM: login=@1, name=A, url=https://t.me/a"
        self._seed(7, "us_7", desc)
        with STATE.lock:
            STATE.metadata[7] = {"shm_service_info": desc}
        row = self._shm_row(7, "us_7", desc)
        counters = mod.apply_migration(self._rw(), [row])
        self.assertTrue(counters.ok())
        self.assertEqual(counters.processed, 1)
        with STATE.lock:
            self.assertEqual(STATE.users[7]["description"], None)

    def test_apply_missing_user(self) -> None:
        desc = "SHM: login=@1, name=A, url=https://t.me/a"
        row = self._shm_row(99, "us_99", desc)
        counters = mod.apply_migration(self._rw(), [row])
        self.assertEqual(counters.missing, 1)

    def test_restore_four_states(self) -> None:
        # INF-06: четыре состояния.
        desc = "SHM: login=@1, name=A, url=https://t.me/a"
        # (a) исходная, ещё не мигрированная — skip.
        self._seed(1, "us_1", desc)
        with STATE.lock:
            STATE.metadata[1] = None if False else {}
            STATE.metadata.pop(1, None)  # отсутствует
        # (b) частично: metadata записан, description не очищен — восстановить metadata.
        self._seed(2, "us_2", desc)
        with STATE.lock:
            STATE.metadata[2] = {"shm_service_info": desc}
        # (c) полностью мигрирована — восстановить description и metadata.
        self._seed(3, "us_3", None)
        with STATE.lock:
            STATE.metadata[3] = {"shm_service_info": desc}
        # (d) уже восстановленная — skip.
        self._seed(4, "us_4", desc)
        with STATE.lock:
            STATE.metadata.pop(4, None)

        backup = [
            self._shm_row(1, "us_1", desc),
            self._shm_row(2, "us_2", desc),
            self._shm_row(3, "us_3", desc),
            self._shm_row(4, "us_4", desc),
        ]
        counters = mod.restore(self._rw(), backup)
        self.assertTrue(counters.ok())
        self.assertEqual(counters.skipped, 2)  # (a) и (d)
        self.assertEqual(counters.processed, 2)  # (b) и (c)
        with STATE.lock:
            self.assertEqual(STATE.users[1]["description"], desc)
            self.assertEqual(STATE.users[2]["description"], desc)
            self.assertEqual(STATE.metadata[2], {})  # восстановлено отсутствие -> {}
            self.assertEqual(STATE.users[3]["description"], desc)
            self.assertEqual(STATE.metadata[3], {})
            self.assertEqual(STATE.users[4]["description"], desc)

    def test_restore_conflict_on_newer_data(self) -> None:
        desc = "SHM: login=@1, name=A, url=https://t.me/a"
        self._seed(7, "us_7", " (Пользовательское имя)")
        row = self._shm_row(7, "us_7", desc)
        counters = mod.restore(self._rw(), [row])
        self.assertEqual(counters.conflict, 1)
        with STATE.lock:
            self.assertEqual(STATE.users[7]["description"], " (Пользовательское имя)")

    def test_restore_skips_other(self) -> None:
        self._seed(8, "hy2-test-a", "HY2 test; not a customer")
        row = {
            "id": 8, "username": "hy2-test-a", "classification": "other",
            "old_description": "HY2 test; not a customer", "old_metadata": None,
        }
        counters = mod.restore(self._rw(), [row])
        self.assertEqual(counters.total, 0)

    def test_restore_missing_user(self) -> None:
        desc = "SHM: login=@1, name=A, url=https://t.me/a"
        row = self._shm_row(99, "us_99", desc)
        counters = mod.restore(self._rw(), [row])
        self.assertEqual(counters.missing, 1)

    def test_restore_absence_becomes_empty_and_second_restore_skips(self) -> None:
        # final #2: исходное отсутствие metadata (None) восстанавливается как {};
        # повторный restore той же записи успешен (skip) без PUT/PATCH.
        desc = "SHM: login=@1, name=A, url=https://t.me/a"
        self._seed(7, "us_7", None)  # полностью мигрирована: description пуст
        with STATE.lock:
            STATE.metadata[7] = {"shm_service_info": desc}
        row = self._shm_row(7, "us_7", desc, old_metadata=None)

        rw = self._rw()
        counters = mod.restore(rw, [row])
        self.assertTrue(counters.ok())
        self.assertEqual(counters.processed, 1)
        with STATE.lock:
            self.assertEqual(STATE.users[7]["description"], desc)
            self.assertEqual(STATE.metadata[7], {})  # отсутствие -> {}

        put_before = len(STATE.put_calls)
        patch_before = len(STATE.patch_calls)
        counters2 = mod.restore(rw, [row])
        self.assertTrue(counters2.ok())
        self.assertEqual(counters2.skipped, 1)
        with STATE.lock:
            self.assertEqual(len(STATE.put_calls), put_before)  # без PUT
            self.assertEqual(len(STATE.patch_calls), patch_before)  # без PATCH

    def test_verify_full_inventory(self) -> None:
        # INF-07: проверка по полному списку, включая пользователей вне backup.
        desc = "SHM: login=@1, name=A, url=https://t.me/a"
        self._seed(7, "us_7", None)
        with STATE.lock:
            STATE.metadata[7] = {"shm_service_info": desc}
        # тестовая «прочая» — неизменна.
        self._seed(8, "hy2-test-a", "HY2 test; not a customer")
        with STATE.lock:
            STATE.metadata[8] = None
        # пустой пользователь вне backup — ок.
        self._seed(9, "us_9", None)

        backup = [
            self._shm_row(7, "us_7", desc),
            {"id": 8, "username": "hy2-test-a", "classification": "other",
             "old_description": "HY2 test; not a customer", "old_metadata": None},
        ]
        counters = mod.verify(self._rw(), backup)
        self.assertTrue(counters.ok())
        self.assertEqual(counters.processed, 3)

    def test_verify_unknown_shm_description_is_error(self) -> None:
        # INF-07: служебный SHM-description вне backup — error.
        self._seed(10, "us_10", "SHM: login=@10, name=X, url=https://t.me/x")
        counters = mod.verify(self._rw(), [])
        self.assertFalse(counters.ok())
        self.assertEqual(counters.error, 1)

    def test_verify_unknown_other_description_is_error(self) -> None:
        # INF-07: неизвестное нестандартное description вне согласованных пяти — error.
        self._seed(11, "us_11", "Some unknown description")
        counters = mod.verify(self._rw(), [])
        self.assertFalse(counters.ok())
        self.assertEqual(counters.error, 1)

    def test_verify_other_changed_is_error(self) -> None:
        self._seed(8, "hy2-test-a", "CHANGED")
        backup = [{"id": 8, "username": "hy2-test-a", "classification": "other",
                   "old_description": "HY2 test; not a customer", "old_metadata": None}]
        counters = mod.verify(self._rw(), backup)
        self.assertEqual(counters.error, 1)

    def test_verify_other_not_in_allowlist_is_error(self) -> None:
        # final #3: разрешённые нестандартные description — только пять username;
        # прочие other-записи из backup не разрешаются автоматически.
        self._seed(12, "some_other_user", "Custom description")
        backup = [{"id": 12, "username": "some_other_user", "classification": "other",
                   "old_description": "Custom description", "old_metadata": None}]
        counters = mod.verify(self._rw(), backup)
        self.assertEqual(counters.error, 1)

    def test_verify_missing_record_from_inventory(self) -> None:
        # final #3: запись из backup, исчезнувшая из актуального списка, — missing.
        desc = "SHM: login=@1, name=A, url=https://t.me/a"
        self._seed(7, "us_7", None)
        with STATE.lock:
            STATE.metadata[7] = {"shm_service_info": desc}
        backup = [
            self._shm_row(7, "us_7", desc),
            self._shm_row(99, "us_99", "SHM: login=@99, name=X, url=https://t.me/x"),
        ]
        counters = mod.verify(self._rw(), backup)
        self.assertEqual(counters.missing, 1)  # us_99 отсутствует в инвентаризации


class TestBackupImmutability(unittest.TestCase):
    def test_backup_refuses_overwrite_and_modes(self) -> None:
        # INF-04: 0600, без перезаписи; выделенный каталог создаётся 0700,
        # существующий произвольный каталог не изменяет права.
        with tempfile.TemporaryDirectory() as tmp:
            path = os.path.join(tmp, "sub", "backup.json")
            mod.write_backup(path, [{"a": 1}])
            self.assertEqual(stat.S_IMODE(os.stat(path).st_mode), 0o600)
            self.assertEqual(stat.S_IMODE(os.stat(os.path.dirname(path)).st_mode), 0o700)
            with self.assertRaises(mod.MigrationError):
                mod.write_backup(path, [{"a": 2}])
            self.assertEqual(mod.load_backup(path), [{"a": 1}])

    def test_backup_does_not_chmod_existing_parent(self) -> None:
        # INF-04: существующий родительский каталог с произвольными правами
        # не изменяется.
        with tempfile.TemporaryDirectory() as tmp:
            existing = os.path.join(tmp, "existing")
            os.makedirs(existing, mode=0o755)
            os.chmod(existing, 0o755)
            path = os.path.join(existing, "backup.json")
            mod.write_backup(path, [])
            self.assertEqual(stat.S_IMODE(os.stat(existing).st_mode), 0o755)

    def test_backup_rejects_non_private_dedicated_directory(self) -> None:
        # final #1: выделенный каталог (путь по умолчанию) должен быть закрыт (0700);
        # открытый выделенный каталог — ошибка.
        with tempfile.TemporaryDirectory() as tmp:
            old = os.environ.get("XDG_STATE_HOME")
            os.environ["XDG_STATE_HOME"] = tmp
            try:
                dedicated = os.path.join(tmp, "vff-description-migration")
                os.makedirs(dedicated, mode=0o755)
                os.chmod(dedicated, 0o755)
                with self.assertRaises(mod.MigrationError):
                    mod.write_backup(mod.default_backup_path(), [])
            finally:
                if old is None:
                    os.environ.pop("XDG_STATE_HOME", None)
                else:
                    os.environ["XDG_STATE_HOME"] = old


if __name__ == "__main__":
    unittest.main()
