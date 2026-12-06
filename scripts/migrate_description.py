#!/usr/bin/env python3
"""Migrate legacy Remnawave user ``description`` into ``user_meta.metadata``.

Context
-------
The SHM CREATE template used to write the service info
``SHM: login=<login>, name=<name>, url=https://t.me/<tg>`` into the Remnawave
``users.description`` field. Subscription naming repurposes ``description`` as
the per-user VPN profile suffix (`` (name)``), so that legacy content must move
to ``user_meta.metadata.shm_service_info`` before the dynamic
``profile_title: ...{{DESCRIPTION}}`` is enabled.

Safety
------
* Read-only by default (``--dry-run``). Nothing is changed without ``--apply``.
* A closed backup (0600) of every migrated row's old ``description`` and
  ``metadata`` is written before any change.
* Existing ``metadata`` is merged by key; the ``shm_service_info`` key is the
  only one added. Unknown/ambiguous descriptions are **never** overwritten:
  they are reported and left as-is (classification ``other``).
* ``--apply`` verifies the metadata write before clearing ``description``.

Usage
-----
    export REMNAWAVE_URL=https://remna.vpn-for-friends.com
    export REMNAWAVE_TOKEN=...

    # 1. dry-run + classification report
    python3 migrate_description.py --dry-run

    # 2. backup only (no writes to Remnawave)
    python3 migrate_description.py --backup-only --backup ./backup.json

    # 3. apply (writes backup, then migrates)
    python3 migrate_description.py --apply --backup ./backup.json

    # 4. restore (rollback) from a backup
    python3 migrate_description.py --restore ./backup.json
"""

from __future__ import annotations

import argparse
import json
import os
import sys
import time
import urllib.error
import urllib.request
from typing import Any, Dict, List, Optional, Tuple

SHM_PREFIX = "SHM:"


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
            return exc.code, json.loads(raw) if raw else {}

    def list_users(self, limit: int = 100) -> List[Dict[str, Any]]:
        users: List[Dict[str, Any]] = []
        offset = 0
        while True:
            status, body = self._req("GET", f"/api/users?limit={limit}&offset={offset}")
            if status != 200:
                raise RuntimeError(f"list users HTTP {status}: {body}")
            response = body.get("response", {})
            page = response.get("users") or response.get("items") or []
            if not page:
                break
            users.extend(page)
            offset += len(page)
            if offset >= (response.get("total") or 0) > 0:
                break
        return users

    def get_metadata(self, user_id: int) -> Optional[Dict[str, Any]]:
        status, body = self._req("GET", f"/api/metadata/user/{user_id}")
        if status == 404:
            return None
        if status != 200:
            raise RuntimeError(f"get metadata {user_id} HTTP {status}: {body}")
        return body.get("response", {}).get("metadata") or {}

    def put_metadata(self, user_id: int, metadata: Dict[str, Any]) -> None:
        status, body = self._req("PUT", f"/api/metadata/user/{user_id}", {"metadata": metadata})
        if status != 200:
            raise RuntimeError(f"put metadata {user_id} HTTP {status}: {body}")

    def patch_description(self, user_id: int, description: Optional[str]) -> None:
        status, body = self._req("PATCH", "/api/users", {"id": user_id, "description": description})
        if status != 200:
            raise RuntimeError(f"patch description {user_id} HTTP {200 if status==200 else status}: {body}")


def classify(description: Optional[str]) -> str:
    if description is None or description.strip() == "":
        return "empty"
    if description.startswith(SHM_PREFIX):
        return "shm"
    return "other"


def parse_shm(description: str) -> Dict[str, str]:
    """Parse 'SHM: login=X, name=Y, url=Z' into a structured object."""
    payload = description[len(SHM_PREFIX):]
    fields: Dict[str, str] = {}
    for part in payload.split(","):
        if "=" not in part:
            continue
        key, value = part.split("=", 1)
        fields[key.strip()] = value.strip()
    return {
        "login": fields.get("login", ""),
        "name": fields.get("name", ""),
        "url": fields.get("url", ""),
    }


def load_backup(path: str) -> Dict[str, Any]:
    with open(path, encoding="utf-8") as fh:
        return json.load(fh)


def write_backup(path: str, rows: List[Dict[str, Any]]) -> None:
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as fh:
        json.dump(rows, fh, ensure_ascii=False, indent=2)
    os.chmod(tmp, 0o600)
    os.replace(tmp, path)


def collect_rows(rw: Remnawave, users: List[Dict[str, Any]]) -> List[Dict[str, Any]]:
    rows: List[Dict[str, Any]] = []
    for u in users:
        user_id = u.get("id")
        username = u.get("username", "")
        description = u.get("description")
        cls = classify(description)
        if cls not in ("shm", "other"):
            continue
        metadata = rw.get_metadata(user_id)
        rows.append(
            {
                "id": user_id,
                "username": username,
                "classification": cls,
                "old_description": description,
                "old_metadata": metadata,
            }
        )
    return rows


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--dry-run", action="store_true", help="report only, no writes (default)")
    ap.add_argument("--apply", action="store_true", help="apply migration")
    ap.add_argument("--backup-only", action="store_true", help="write backup, no Remnawave changes")
    ap.add_argument("--restore", metavar="BACKUP", help="rollback from a backup file")
    ap.add_argument("--backup", default="description-migration-backup.json")
    args = ap.parse_args()

    base = os.environ.get("REMNAWAVE_URL", "")
    token = os.environ.get("REMNAWAVE_TOKEN", "")
    if not base or not token:
        print("REMNAWAVE_URL and REMNAWAVE_TOKEN are required", file=sys.stderr)
        return 2
    rw = Remnawave(base, token)

    if args.restore:
        return restore(rw, args.restore)

    users = rw.list_users()
    rows = collect_rows(rw, users)

    shm = [r for r in rows if r["classification"] == "shm"]
    other = [r for r in rows if r["classification"] == "other"]
    print(f"users={len(users)} shm={len(shm)} other={len(other)}")

    for r in other:
        print(f"  OTHER (left unchanged): us={r['username']} id={r['id']} desc={r['old_description']!r}")

    if args.backup_only or args.apply:
        write_backup(args.backup, rows)
        print(f"backup written to {args.backup} ({len(rows)} rows)")

    if args.apply:
        apply_migration(rw, shm)
    else:
        print("dry-run: no changes applied (use --apply to migrate)")

    return 0


def apply_migration(rw: Remnawave, shm_rows: List[Dict[str, Any]]) -> None:
    for r in shm_rows:
        user_id = r["id"]
        info = parse_shm(r["old_description"])
        existing = r["old_metadata"] or {}
        merged = dict(existing)
        merged["shm_service_info"] = info
        # 1. write metadata (merge)
        rw.put_metadata(user_id, merged)
        # 2. verify metadata before clearing description
        current = rw.get_metadata(user_id) or {}
        if current.get("shm_service_info") != info:
            print(f"  ERROR: metadata verify failed for id={user_id}; description NOT cleared")
            continue
        # 3. clear description
        rw.patch_description(user_id, None)
        print(f"  migrated id={user_id} us={r['username']}")


def restore(rw: Remnawave, backup_path: str) -> int:
    rows = load_backup(backup_path)
    for r in rows:
        user_id = r["id"]
        # restore metadata
        if r.get("old_metadata") is not None:
            rw.put_metadata(user_id, r["old_metadata"])
        # restore description
        rw.patch_description(user_id, r.get("old_description"))
        print(f"  restored id={user_id} us={r['username']}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
