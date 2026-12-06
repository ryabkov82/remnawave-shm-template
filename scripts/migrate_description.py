#!/usr/bin/env python3
"""Migrate legacy Remnawave user ``description`` into ``user_meta.metadata``.

Context
-------
The SHM CREATE template used to write ``SHM: login=<login>, name=<name>,
url=https://t.me/<tg>`` into ``users.description``. Subscription naming
repurposes ``description`` as the per-user VPN profile suffix, so the legacy
content must move to ``user_meta.metadata.shm_service_info`` **verbatim** (the
full original string, not parsed fields) before the dynamic
``profile_title: ...{{DESCRIPTION}}`` is enabled.

Safety
------
* Read-only by default (``--dry-run``). ``--apply`` performs the migration.
* The initial backup is immutable: it is created once with mode 0600 inside a
  0700 directory and is never overwritten automatically. ``--apply`` and
  ``--restore`` refuse to create a new backup if one already exists at the
  given path (use an explicit new path).
* Before changing a user, its current ``description`` and ``metadata`` are
  re-read and compared with the backup baseline; any unexpected change is a
  conflict and the user is left untouched.
* Already-migrated users are skipped idempotently. The five ``other``
  (test/rollout) descriptions are never touched.
* ``--restore`` only touches users that the migration actually changed, and
  only when their current state matches the migration result (no overwriting of
  newer data).

Usage
-----
    export REMNAWAVE_URL=https://remna.vpn-for-friends.com
    export REMNAWAVE_TOKEN=...

    python3 migrate_description.py --dry-run          # report only
    python3 migrate_description.py --backup ./backup.json --backup-only
    python3 migrate_description.py --apply --backup ./backup.json
    python3 migrate_description.py --verify --backup ./backup.json
    python3 migrate_description.py --restore ./backup.json
"""

from __future__ import annotations

import argparse
import json
import os
import sys
import urllib.error
import urllib.request
from dataclasses import dataclass, field
from typing import Any, Dict, List, Optional, Tuple

SHM_PREFIX = "SHM:"
A226_NOT_FOUND = "A226"
PAGE_SIZE = 1000  # Remnawave list limit max is 1000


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

    def merge(self, other: "Counters") -> "Counters":
        self.total += other.total
        self.processed += other.processed
        self.skipped += other.skipped
        self.conflict += other.conflict
        self.error += other.error
        self.missing += other.missing
        return self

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
        start = 0
        total: Optional[int] = None
        while True:
            status, body = self._req("GET", f"/api/users?start={start}&size={PAGE_SIZE}")
            if status != 200:
                raise MigrationError(f"list users HTTP {status}: {body}")
            response = body.get("response") or {}
            page = response.get("users") or []
            total = response.get("total")
            users.extend(page)
            start += len(page)
            if total is None:
                raise MigrationError("list users: missing total")
            if start >= total or not page:
                break
        if len(users) != total:
            raise MigrationError(f"list users: incomplete inventory ({len(users)} != {total})")
        return users

    def get_user(self, user_id: int) -> Optional[Dict[str, Any]]:
        status, body = self._req("GET", f"/api/users/{user_id}")
        if status == 404:
            return None
        if status != 200:
            raise MigrationError(f"get user {user_id} HTTP {status}: {body}")
        return body.get("response") or {}

    def get_metadata(self, user_id: int) -> Optional[Dict[str, Any]]:
        status, body = self._req("GET", f"/api/metadata/user/{user_id}")
        if status == 404:
            return None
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


def merged_metadata(old: Optional[Dict[str, Any]], info: str) -> Dict[str, Any]:
    base = dict(old or {})
    if "shm_service_info" in base:
        # Уже есть — не перезаписываем.
        return base
    merged = dict(base)
    merged["shm_service_info"] = info
    return merged


# --- backup (immutable, closed) ---

def _backup_dir(path: str) -> str:
    return os.path.dirname(os.path.abspath(path))


def load_backup(path: str) -> List[Dict[str, Any]]:
    with open(path, encoding="utf-8") as fh:
        data = json.load(fh)
    if not isinstance(data, list):
        raise MigrationError(f"backup {path} is not a list")
    return data


def write_backup(path: str, rows: List[Dict[str, Any]]) -> None:
    directory = _backup_dir(path)
    os.makedirs(directory, mode=0o700, exist_ok=True)
    os.chmod(directory, 0o700)
    if os.path.exists(path):
        raise MigrationError(f"backup already exists: {path} (refusing to overwrite)")
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as fh:
        json.dump(rows, fh, ensure_ascii=False, indent=2)
    os.chmod(tmp, 0o600)
    os.replace(tmp, path)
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


# --- migration ---

def apply_row(rw: Remnawave, row: Dict[str, Any], counters: Counters) -> None:
    user_id = row["id"]
    counters.total += 1

    # INF-05: повторно читаем фактическое состояние перед изменением.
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
    merged = merged_metadata(row["old_metadata"], info)
    current_description = user.get("description")
    current_metadata = rw.get_metadata(user_id)

    if classify(current_description) == "empty":
        # description уже очищен — миграция завершена (или частично: metadata
        # может быть записан, а может ещё нет). Идемпотентно пропускаем.
        counters.skipped += 1
        return

    if current_description != row["old_description"]:
        counters.conflict += 1
        print(f"  CONFLICT id={user_id}: description changed")
        return

    # description совпадает с исходным.
    if current_metadata == merged:
        # Частичное выполнение: metadata уже записан, description ещё нет
        # (прерванная миграция). Только очищаем description.
        rw.patch_description(user_id, None)
        after = rw.get_user(user_id)
        if after is None or classify(after.get("description")) != "empty":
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

    # Полная миграция: metadata ещё исходный.
    # 1. write metadata (merge)
    rw.put_metadata(user_id, merged)
    # 2. verify metadata before clearing description (INF-02/INF-05)
    verified = rw.get_metadata(user_id)
    if verified != merged:
        counters.error += 1
        print(f"  ERROR id={user_id}: metadata verify failed; description NOT cleared")
        return
    # 3. clear description
    rw.patch_description(user_id, None)
    # 4. verify description cleared (INF-07)
    after = rw.get_user(user_id)
    if after is None or classify(after.get("description")) != "empty":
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

    # Текущее состояние должно соответствовать результату миграции.
    expected_metadata = merged_metadata(row["old_metadata"], row["old_description"])
    current_metadata = rw.get_metadata(user_id)
    current_description = user.get("description")

    if current_metadata != expected_metadata:
        counters.conflict += 1
        print(f"  CONFLICT id={user_id}: metadata differs from migration result")
        return
    if classify(current_description) != "empty":
        counters.conflict += 1
        print(f"  CONFLICT id={user_id}: description differs from migration result")
        return

    # Восстановление: metadata — исходное значение (отсутствие -> {}), description — исходная строка.
    rw.put_metadata(user_id, row["old_metadata"] or {})
    rw.patch_description(user_id, row["old_description"])
    counters.processed += 1
    print(f"  restored id={user_id} us={row['username']}")


def restore(rw: Remnawave, backup: List[Dict[str, Any]]) -> Counters:
    counters = Counters()
    for row in backup:
        if row["classification"] != "shm":
            continue  # «прочие» (тестовые) не восстанавливаются
        restore_row(rw, row, counters)
    return counters


# --- verify (INF-07, read-only) ---

def verify(rw: Remnawave, backup: List[Dict[str, Any]]) -> Counters:
    counters = Counters()
    for row in backup:
        user_id = row["id"]
        counters.total += 1
        user = rw.get_user(user_id)
        if user is None:
            counters.missing += 1
            print(f"  MISSING id={user_id} us={row['username']}")
            continue
        if row["classification"] == "other":
            # Пять тестовых учёток должны остаться неизменными.
            if user.get("description") != row["old_description"]:
                counters.error += 1
                print(f"  ERROR id={user_id}: 'other' description changed")
            else:
                counters.processed += 1
            continue
        # SHM: description очищен, metadata мигрирован.
        if classify(user.get("description")) != "empty":
            counters.error += 1
            print(f"  ERROR id={user_id}: description not cleared")
            continue
        meta = rw.get_metadata(user_id)
        expected = merged_metadata(row["old_metadata"], row["old_description"])
        if meta != expected:
            counters.error += 1
            print(f"  ERROR id={user_id}: metadata mismatch")
            continue
        counters.processed += 1
    return counters


# --- main ---

def _load_rw() -> Remnawave:
    base = os.environ.get("REMNAWAVE_URL", "")
    token = os.environ.get("REMNAWAVE_TOKEN", "")
    if not base or not token:
        print("REMNAWAVE_URL and REMNAWAVE_TOKEN are required", file=sys.stderr)
        raise SystemExit(2)
    return Remnawave(base, token)


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--dry-run", action="store_true", help="report only, no writes (default)")
    ap.add_argument("--apply", action="store_true", help="apply migration")
    ap.add_argument("--backup-only", action="store_true", help="write backup only")
    ap.add_argument("--verify", action="store_true", help="read-only verification")
    ap.add_argument("--restore", metavar="BACKUP", help="rollback from a backup file")
    ap.add_argument("--backup", default="description-migration-backup.json")
    args = ap.parse_args()

    rw = _load_rw()

    if args.restore:
        counters = restore(rw, load_backup(args.restore))
        _report("restore", counters)
        return 0 if counters.ok() else 1

    users = rw.list_users()

    if args.verify:
        counters = verify(rw, load_backup(args.backup))
        _report("verify", counters)
        return 0 if counters.ok() else 1

    # Одна неизменяемая первоначальная копия на всю миграцию. Повторный
    # `--apply` (продолжение прерванной миграции) загружает уже существующий
    # backup и НЕ перезаписывает его.
    if args.apply:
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


def _report(phase: str, counters: Counters) -> None:
    print(
        f"{phase}: total={counters.total} processed={counters.processed} "
        f"skipped={counters.skipped} conflict={counters.conflict} "
        f"error={counters.error} missing={counters.missing}"
    )


if __name__ == "__main__":
    sys.exit(main())
