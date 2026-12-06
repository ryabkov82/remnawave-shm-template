#!/usr/bin/env python3
"""Migrate legacy Remnawave user ``description`` into ``user_meta.metadata``.

Context
-------
The SHM CREATE template used to write ``SHM: login=<login>, name=<name>,
url=https://t.me/<tg>`` into ``users.description``. Subscription naming
repurposes ``description`` as the per-user VPN profile suffix, so the legacy
content must move to ``user_meta.metadata.shm_service_info`` **verbatim** (the
full original string) before the dynamic ``profile_title: ...{{DESCRIPTION}}``
is enabled.

Safety
------
* Read-only by default. ``--apply`` performs the migration; ``--verify`` checks
  the result without writing; ``--restore`` rolls back within the migration
  window (before the feature is opened to customers).
* The initial backup is immutable: created once, mode 0600, in a dedicated
  0700 directory outside the Git repository; it is never overwritten.
* Absence of metadata is recognised **only** as HTTP 404 with errorCode A226.
  Empty bodies, unexpected statuses, other 404s, invalid JSON and unexpected
  structures are fatal.
* Before changing a user, its current description and metadata are re-read and
  compared with the backup baseline; conflicts are registered, not overwritten.
* The five ``other`` (test/rollout) descriptions are never touched.
"""

from __future__ import annotations

import argparse
import json
import os
import stat
import sys
import tempfile
import urllib.error
import urllib.request
from dataclasses import dataclass
from typing import Any, Dict, List, Optional, Tuple

SHM_PREFIX = "SHM:"
A226_NOT_FOUND = "A226"
PAGE_SIZE = 1000  # Remnawave list size max is 1000

# Пять согласованных тестовых пользователей с нестандартным description.
ALLOWED_OTHER_USERNAMES = {
    "hy2-test-a",
    "hy2-test-b",
    "vff_s02_test",
    "vff-s03-happ-test",
    "vff_split_test",
}


class MigrationError(RuntimeError):
    pass


@dataclass
class Counters:
    total: int = 0
    processed: int = 0
    skipped: int = 0
    conflict: int = 0
    error: int = 0
    missing: int = 0

    def ok(self) -> bool:
        return self.conflict == 0 and self.error == 0 and self.missing == 0


class Remnawave:
    def __init__(self, base_url: str, token: str) -> None:
        self.base = base_url.rstrip("/")
        self.token = token

    def _req(self, method: str, path: str, body: Optional[Dict[str, Any]] = None) -> Tuple[int, Any]:
        url = self.base + path
        data = json.dumps(body).encode() if body is not None else None
        req = urllib.request.Request(url, data=data, method=method)
        req.add_header("Authorization", "Bearer " + self.token)
        req.add_header("Accept", "application/json")
        if data is not None:
            req.add_header("Content-Type", "application/json")
        try:
            with urllib.request.urlopen(req, timeout=30) as resp:
                raw = resp.read().decode()
                return resp.status, json.loads(raw) if raw else {}
        except urllib.error.HTTPError as exc:
            raw = exc.read().decode()
            try:
                return exc.code, json.loads(raw) if raw else {}
            except json.JSONDecodeError:
                return exc.code, {}

    def list_users(self) -> List[Dict[str, Any]]:
        users: List[Dict[str, Any]] = []
        seen: set = set()
        start = 0
        total: Optional[int] = None
        while True:
            status, body = self._req("GET", f"/api/users?start={start}&size={PAGE_SIZE}")
            if status != 200:
                raise MigrationError(f"list users HTTP {status}: {body}")
            response = body.get("response") or {}
            page = response.get("users") or []
            total = response.get("total")
            for u in page:
                # Обязательные поля записи списка пользователей.
                uid = u.get("id")
                uname = u.get("username")
                if not isinstance(uid, int) or not isinstance(uname, str):
                    raise MigrationError(f"list users: invalid record {u!r}")
                if "description" not in u:
                    raise MigrationError(f"list users: description field missing for {uid}")
                if uid in seen:
                    raise MigrationError(f"list users: duplicate id {uid}")
                seen.add(uid)
                users.append(u)
            start += len(page)
            if total is None:
                raise MigrationError("list users: missing total")
            if start >= total or not page:
                break
        if len(users) != total:
            raise MigrationError(f"list users: incomplete inventory ({len(users)} != {total})")
        return users

    def get_user(self, user_id: int) -> Optional[Dict[str, Any]]:
        """GET /api/users/{id}. Fail-closed: проверяет id, username, присутствие
        поля description и допустимый тип его значения. Отсутствующее поле
        не считается null — это ошибка. 404 — пользователь отсутствует."""
        status, body = self._req("GET", f"/api/users/{user_id}")
        if status == 404:
            return None
        if status != 200:
            raise MigrationError(f"get user {user_id} HTTP {status}: {body}")
        response = body.get("response")
        if not isinstance(response, dict):
            raise MigrationError(f"get user {user_id}: response is not an object")
        if response.get("id") != user_id:
            raise MigrationError(f"get user {user_id}: id mismatch")
        if not isinstance(response.get("username"), str):
            raise MigrationError(f"get user {user_id}: username missing/invalid")
        if "description" not in response:
            raise MigrationError(f"get user {user_id}: description field missing")
        desc = response["description"]
        if desc is not None and not isinstance(desc, str):
            raise MigrationError(f"get user {user_id}: invalid description type")
        return response

    def get_metadata(self, user_id: int) -> Optional[Dict[str, Any]]:
        """GET /api/metadata/user/{id}. Отсутствие — только 404 A226. Пустое
        тело, неожиданный статус, иной 404 и не-объект metadata — ошибка."""
        status, body = self._req("GET", f"/api/metadata/user/{user_id}")
        if status == 404:
            if isinstance(body, dict) and body.get("errorCode") == A226_NOT_FOUND:
                return None
            raise MigrationError(f"get metadata {user_id}: 404 without A226")
        if status != 200:
            raise MigrationError(f"get metadata {user_id} HTTP {status}: {body}")
        metadata = body.get("response", {}).get("metadata")
        if not isinstance(metadata, dict):
            raise MigrationError(f"get metadata {user_id}: metadata is not an object")
        return metadata

    def put_metadata(self, user_id: int, metadata: Dict[str, Any]) -> None:
        status, body = self._req("PUT", f"/api/metadata/user/{user_id}", {"metadata": metadata})
        if status != 200:
            raise MigrationError(f"put metadata {user_id} HTTP {status}: {body}")

    def patch_description(self, user_id: int, description: Optional[str]) -> None:
        status, body = self._req("PATCH", "/api/users", {"id": user_id, "description": description})
        if status != 200:
            raise MigrationError(f"patch description {user_id} HTTP {status}: {body}")


def classify(description: Optional[str]) -> str:
    if description is None or description.strip() == "":
        return "empty"
    if description.startswith(SHM_PREFIX):
        return "shm"
    return "other"


def shm_service_info_value(description: str) -> str:
    """Исходная строка description сохраняется целиком, без разбора."""
    return description


def expected_metadata(old: Optional[Dict[str, Any]], info: str) -> Dict[str, Any]:
    base = dict(old or {})
    base["shm_service_info"] = info
    return base


def has_conflicting_shm_info(metadata: Optional[Dict[str, Any]], info: str) -> bool:
    """Существующий shm_service_info, не равный исходному description, — конфликт."""
    if not metadata or "shm_service_info" not in metadata:
        return False
    return metadata["shm_service_info"] != info


# --- backup (immutable, dedicated closed dir) ---

def default_backup_path() -> str:
    state = os.environ.get("XDG_STATE_HOME") or os.path.expanduser("~/.local/state")
    return os.path.join(state, "vff-description-migration", "backup.json")


def load_backup(path: str) -> List[Dict[str, Any]]:
    with open(path, encoding="utf-8") as fh:
        data = json.load(fh)
    if not isinstance(data, list):
        raise MigrationError(f"backup {path} is not a list")
    return data


def write_backup(path: str, rows: List[Dict[str, Any]]) -> None:
    directory = os.path.dirname(os.path.abspath(path))
    # Выделенный закрытый каталог создаётся только если его ещё нет (0700);
    # права произвольного существующего родительского каталога не изменяются.
    if not os.path.isdir(directory):
        os.makedirs(directory, mode=0o700)
    # Закрытые права проверяются только для выделенного каталога (путь по
    # умолчанию). Права произвольных каталогов не проверяются и не меняются.
    if os.path.abspath(path) == os.path.abspath(default_backup_path()):
        dirmode = stat.S_IMODE(os.stat(directory).st_mode)
        if dirmode & 0o077:
            raise MigrationError(f"dedicated backup directory {directory} is not private (mode {dirmode:o})")
    if os.path.exists(path):
        raise MigrationError(f"backup already exists: {path} (refusing to overwrite)")

    # Безопасное создание сразу с правами 0600 (mkstemp) и атомарная публикация
    # через os.link без возможности перезаписи существующего файла (TOCTOU-safe).
    fd, tmp = tempfile.mkstemp(dir=directory, prefix=".backup.", suffix=".tmp")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            json.dump(rows, fh, ensure_ascii=False, indent=2)
        os.link(tmp, path)  # FileExistsError, если path уже существует
    except FileExistsError:
        raise MigrationError(f"backup already exists: {path} (refusing to overwrite)")
    finally:
        if os.path.exists(tmp):
            os.unlink(tmp)
    os.chmod(path, 0o600)


def collect_rows(rw: Remnawave, users: List[Dict[str, Any]]) -> List[Dict[str, Any]]:
    rows: List[Dict[str, Any]] = []
    for u in users:
        user_id = u.get("id")
        username = u.get("username", "")
        description = u.get("description")
        cls = classify(description)
        if cls not in ("shm", "other"):
            continue
        rows.append(
            {
                "id": user_id,
                "username": username,
                "classification": cls,
                "old_description": description,
                "old_metadata": rw.get_metadata(user_id),
            }
        )
    return rows


# --- migration (INF-02/03/05) ---

def apply_row(rw: Remnawave, row: Dict[str, Any], counters: Counters) -> None:
    user_id = row["id"]
    counters.total += 1

    user = rw.get_user(user_id)
    if user is None:
        counters.missing += 1
        print(f"  MISSING id={user_id} us={row['username']}")
        return
    if user.get("username") != row["username"]:
        counters.conflict += 1
        print(f"  CONFLICT id={user_id}: username changed")
        return

    info = shm_service_info_value(row["old_description"])
    expected = expected_metadata(row["old_metadata"], info)
    current_description = user.get("description")
    current_metadata = rw.get_metadata(user_id)

    # INF-03: существующий shm_service_info, отличный от исходного description, — конфликт.
    if has_conflicting_shm_info(current_metadata, info):
        counters.conflict += 1
        print(f"  CONFLICT id={user_id}: shm_service_info differs from original description")
        return

    if classify(current_description) == "empty":
        # INF-05: пустое description — успешно мигрировано только при полном
        # соответствии metadata ожидаемому результату.
        if current_metadata == expected:
            counters.skipped += 1
        else:
            counters.conflict += 1
            print(f"  CONFLICT id={user_id}: description empty but metadata mismatch")
        return

    if current_description != row["old_description"]:
        counters.conflict += 1
        print(f"  CONFLICT id={user_id}: description changed")
        return

    # description совпадает с исходным.
    if current_metadata == expected:
        # Частичное выполнение: metadata записан, description ещё нет.
        rw.patch_description(user_id, None)
        after = rw.get_user(user_id)
        if after is None or after.get("username") != row["username"] or classify(after.get("description")) != "empty":
            counters.error += 1
            print(f"  ERROR id={user_id}: description not cleared")
            return
        counters.processed += 1
        print(f"  migrated id={user_id} us={row['username']}")
        return

    if current_metadata != row["old_metadata"]:
        counters.conflict += 1
        print(f"  CONFLICT id={user_id}: metadata changed")
        return

    # Полная миграция.
    rw.put_metadata(user_id, expected)
    verified = rw.get_metadata(user_id)
    if verified != expected:
        counters.error += 1
        print(f"  ERROR id={user_id}: metadata verify failed; description NOT cleared")
        return
    rw.patch_description(user_id, None)
    after = rw.get_user(user_id)
    if after is None or after.get("username") != row["username"] or classify(after.get("description")) != "empty":
        counters.error += 1
        print(f"  ERROR id={user_id}: description not cleared")
        return
    counters.processed += 1
    print(f"  migrated id={user_id} us={row['username']}")


def apply_migration(rw: Remnawave, shm_rows: List[Dict[str, Any]]) -> Counters:
    counters = Counters()
    for row in shm_rows:
        apply_row(rw, row, counters)
    return counters


# --- restore (INF-06) ---

def restore_row(rw: Remnawave, row: Dict[str, Any], counters: Counters) -> None:
    user_id = row["id"]
    counters.total += 1

    user = rw.get_user(user_id)
    if user is None:
        counters.missing += 1
        print(f"  MISSING id={user_id} us={row['username']}")
        return
    if user.get("username") != row["username"]:
        counters.conflict += 1
        print(f"  CONFLICT id={user_id}: username changed")
        return

    info = shm_service_info_value(row["old_description"])
    expected = expected_metadata(row["old_metadata"], info)
    original_metadata = row["old_metadata"] or {}  # отсутствие -> {}
    description = user.get("description")
    metadata = rw.get_metadata(user_id)

    # Исходное / уже восстановленное состояние — skip. Исходное отсутствие
    # metadata (None), восстановленное как {}, тоже считается восстановленным.
    if description == row["old_description"] and (
        metadata == row["old_metadata"] or metadata == original_metadata
    ):
        counters.skipped += 1
        return
    if description == row["old_description"] and metadata == expected:
        # частично: metadata записан, description ещё нет — восстановить metadata
        rw.put_metadata(user_id, original_metadata)
        verified = rw.get_metadata(user_id)
        if verified != original_metadata:
            counters.error += 1
            print(f"  ERROR id={user_id}: metadata restore verify failed")
            return
        counters.processed += 1
        print(f"  restored (metadata) id={user_id} us={row['username']}")
        return
    if classify(description) == "empty" and metadata == expected:
        # полностью мигрирована — восстановить description, затем metadata
        rw.patch_description(user_id, row["old_description"])
        after = rw.get_user(user_id)
        if after is None or after.get("username") != row["username"] or after.get("description") != row["old_description"]:
            counters.error += 1
            print(f"  ERROR id={user_id}: description restore verify failed")
            return
        rw.put_metadata(user_id, original_metadata)
        verified = rw.get_metadata(user_id)
        if verified != original_metadata:
            counters.error += 1
            print(f"  ERROR id={user_id}: metadata restore verify failed")
            return
        counters.processed += 1
        print(f"  restored id={user_id} us={row['username']}")
        return
    counters.conflict += 1
    print(f"  CONFLICT id={user_id}: unexpected state")


def restore(rw: Remnawave, backup: List[Dict[str, Any]]) -> Counters:
    counters = Counters()
    for row in backup:
        if row["classification"] != "shm":
            continue
        restore_row(rw, row, counters)
    return counters


# --- verify (INF-07, read-only) ---

def verify(rw: Remnawave, backup: List[Dict[str, Any]]) -> Counters:
    counters = Counters()
    backup_by_id = {r["id"]: r for r in backup}
    shm_by_id = {r["id"]: r for r in backup if r["classification"] == "shm"}
    other_by_id = {r["id"]: r for r in backup if r["classification"] == "other"}

    users = rw.list_users()
    seen_ids = set()
    for u in users:
        user_id = u["id"]
        counters.total += 1
        seen_ids.add(user_id)
        description = u.get("description")
        cls = classify(description)

        if user_id in shm_by_id:
            row = shm_by_id[user_id]
            user = rw.get_user(user_id)
            if user is None:
                counters.missing += 1
                print(f"  MISSING id={user_id} us={row['username']}")
                continue
            if user.get("username") != row["username"]:
                counters.error += 1
                print(f"  ERROR id={user_id}: username mismatch vs backup")
                continue
            if classify(user.get("description")) != "empty":
                counters.error += 1
                print(f"  ERROR id={user_id}: SHM description not cleared")
                continue
            meta = rw.get_metadata(user_id)
            expected = expected_metadata(row["old_metadata"], row["old_description"])
            if meta != expected:
                counters.error += 1
                print(f"  ERROR id={user_id}: metadata mismatch")
                continue
            counters.processed += 1
        elif user_id in other_by_id:
            row = other_by_id[user_id]
            # Разрешённые нестандартные — только пять согласованных username.
            if row["username"] not in ALLOWED_OTHER_USERNAMES:
                counters.error += 1
                print(f"  ERROR id={user_id}: non-standard description not in allowlist")
                continue
            if description != row["old_description"]:
                counters.error += 1
                print(f"  ERROR id={user_id}: 'other' description changed")
                continue
            meta = rw.get_metadata(user_id)
            if meta != row["old_metadata"]:
                counters.error += 1
                print(f"  ERROR id={user_id}: 'other' metadata changed")
                continue
            counters.processed += 1
        else:
            # Пользователи вне первоначального backup.
            if cls == "shm":
                counters.error += 1
                print(f"  ERROR id={user_id}: unexpected SHM description outside backup")
                continue
            if cls == "other" and u.get("username") not in ALLOWED_OTHER_USERNAMES:
                counters.error += 1
                print(f"  ERROR id={user_id}: unknown non-standard description")
                continue
            counters.processed += 1

    # Записи backup, исчезнувшие из актуального списка пользователей.
    for rid in backup_by_id:
        if rid not in seen_ids:
            row = backup_by_id[rid]
            counters.missing += 1
            print(f"  MISSING id={rid} us={row['username']} (absent from inventory)")

    return counters


# --- main ---

def _load_rw() -> Remnawave:
    base = os.environ.get("REMNAWAVE_URL", "")
    token = os.environ.get("REMNAWAVE_TOKEN", "")
    if not base or not token:
        print("REMNAWAVE_URL and REMNAWAVE_TOKEN are required", file=sys.stderr)
        raise SystemExit(2)
    return Remnawave(base, token)


def _report(phase: str, counters: Counters) -> None:
    print(
        f"{phase}: total={counters.total} processed={counters.processed} "
        f"skipped={counters.skipped} conflict={counters.conflict} "
        f"error={counters.error} missing={counters.missing}"
    )


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--dry-run", action="store_true", help="report only, no writes (default)")
    ap.add_argument("--apply", action="store_true", help="apply migration")
    ap.add_argument("--backup-only", action="store_true", help="write backup only")
    ap.add_argument("--verify", action="store_true", help="read-only verification")
    ap.add_argument("--restore", metavar="BACKUP", help="rollback from a backup file")
    ap.add_argument("--backup", default=default_backup_path())
    args = ap.parse_args()

    rw = _load_rw()

    if args.restore:
        counters = restore(rw, load_backup(args.restore))
        _report("restore", counters)
        return 0 if counters.ok() else 1

    if args.verify:
        counters = verify(rw, load_backup(args.backup))
        _report("verify", counters)
        return 0 if counters.ok() else 1

    users = rw.list_users()

    if args.apply:
        # Одна неизменяемая первоначальная копия на всю миграцию. Повторный
        # --apply (продолжение прерванной миграции) загружает существующий
        # backup и не перезаписывает его.
        if os.path.exists(args.backup):
            rows = load_backup(args.backup)
        else:
            rows = collect_rows(rw, users)
            write_backup(args.backup, rows)
        shm = [r for r in rows if r["classification"] == "shm"]
        counters = apply_migration(rw, shm)
        _report("apply", counters)
        return 0 if counters.ok() else 1

    rows = collect_rows(rw, users)
    shm = [r for r in rows if r["classification"] == "shm"]
    other = [r for r in rows if r["classification"] == "other"]
    print(f"users={len(users)} shm={len(shm)} other={len(other)}")
    for r in other:
        print(f"  OTHER (untouched): us={r['username']} id={r['id']}")

    if args.backup_only:
        write_backup(args.backup, rows)
        print(f"backup written to {args.backup} ({len(rows)} rows)")

    print("dry-run: no changes applied (use --apply to migrate)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
