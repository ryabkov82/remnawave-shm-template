#!/usr/bin/env python3
"""Lifecycle tests: PROLONGATE reset is strategy-dependent."""

from __future__ import annotations

from tests.template_match import substitute_match

import json
import os
import re
import subprocess
import tempfile
import unittest
from datetime import datetime, timedelta, timezone
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple


ROOT = Path(__file__).resolve().parents[1]
TEMPLATE = ROOT / "templates" / "shm-remnawave.template.sh"

USER_ID = 77
INTERNAL_UUID = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
VFF_UUID = "11111111-1111-1111-1111-111111111111"

MOCKS = r"""
_http_get() {
  local p="$1"
  echo "GET ${p}" >> "${CALL_LOG}"
  if [[ "${p}" == /api/users/by-username/* ]]; then
    printf '%s' "${PANEL_USER}"
    return 0
  fi
  if [[ "${p}" == /api/subscriptions/by-username/* ]]; then
    printf '%s' '{"response":{"subscriptionUrl":"https://sub.test/x"}}'
    return 0
  fi
  if [[ "${p}" == /api/internal-squads ]]; then
    printf '%s' '{"response":{"internalSquads":[{"name":"Default-Squad","uuid":"aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"}]}}'
    return 0
  fi
  if [[ "${p}" == /api/external-squads ]]; then
    printf '%s' '{"response":{"externalSquads":[{"name":"VPN-for-Friends","uuid":"11111111-1111-1111-1111-111111111111"}]}}'
    return 0
  fi
  if [[ "${p}" == /api/metadata/user/* ]]; then
    if [[ -n "${META_FILE:-}" && -f "${META_FILE}" ]]; then
      cat "${META_FILE}"
    else
      printf '%s' '{"errorCode":"A226","message":"Metadata not found"}'
    fi
    return 0
  fi
  echo "unexpected GET ${p}" >&2
  return 1
}

_http_post() {
  local p="$1"
  shift
  echo "POST ${p}" >> "${CALL_LOG}"
  if [[ "${p}" == "/api/users" ]]; then
    printf '%s' '{"response":{"id":77}}'
    return 0
  fi
  if [[ "${p}" == */actions/reset-traffic ]]; then
    echo "${p}" >> "${RESET_LOG}"
    printf '%s' '{"response":{"ok":true}}'
    return 0
  fi
  if [[ "${p}" == */actions/enable || "${p}" == */actions/disable || "${p}" == */actions/revoke ]]; then
    printf '%s' '{"response":{"ok":true}}'
    return 0
  fi
  echo "unexpected POST ${p}" >&2
  return 1
}

_http_patch() {
  local p="$1"
  shift
  echo "PATCH ${p}" >> "${CALL_LOG}"
  local body=""
  while [[ $# -gt 0 ]]; do
    if [[ "$1" == "--data" ]]; then
      body="$2"
      shift 2
      continue
    fi
    shift
  done
  printf '%s' "${body}" > "${PATCH_BODY}"
  printf '%s' '{"response":{"ok":true}}'
}

_http_put() {
  local p="$1"
  shift
  echo "PUT ${p}" >> "${CALL_LOG}"
  local body=""
  while [[ $# -gt 0 ]]; do
    if [[ "$1" == "--data" ]]; then
      body="$2"
      shift 2
      continue
    fi
    shift
  done
  if [[ -n "${META_FILE:-}" ]]; then
    printf '%s' '{"response":' > "${META_FILE}"
    printf '%s' "${body}" >> "${META_FILE}"
    printf '%s' '}' >> "${META_FILE}"
  fi
  printf '%s' '{"response":{"metadata":{}}}'
}

_http_delete() {
  local p="$1"
  echo "DELETE ${p}" >> "${CALL_LOG}"
  printf '%s' '{"response":{"ok":true}}'
}

curl() {
  echo "CURL $*" >> "${CALL_LOG}"
  local outfile=""
  local data=""
  local method=""
  local prev=""
  local arg
  for arg in "$@"; do
    if [[ "${prev}" == "-o" ]]; then
      outfile="${arg}"
    elif [[ "${prev}" == "--data" || "${prev}" == "--data-binary" ]]; then
      data="${arg}"
    elif [[ "${prev}" == "-X" ]]; then
      method="${arg}"
    fi
    prev="${arg}"
  done
  local url="${@: -1}"
  if [[ "${method}" == "POST" && "${url}" == */api/users ]]; then
    echo "POST /api/users" >> "${CALL_LOG}"
    if [[ -n "${CREATE_BODY:-}" ]]; then
      printf '%s' "${data}" > "${CREATE_BODY}"
    fi
    if [[ -n "${outfile}" && "${outfile}" != "/dev/null" ]]; then
      printf '%s' "{\"response\":{\"id\":77,\"username\":\"${USERNAME}\",\"shortUuid\":\"mock-short\"}}" > "${outfile}"
    fi
    printf '%s' '201'
    return 0
  fi
  if [[ "${url}" == *"/api/subscriptions/by-username/"* && -n "${outfile}" && "${outfile}" != "/dev/null" ]]; then
    printf '%s' "{\"response\":{\"subscriptionUrl\":\"https://sub.test/x\",\"user\":{\"username\":\"${USERNAME}\",\"shortUuid\":\"mock-short\"}}}" > "${outfile}"
    printf '%s' '200'
    return 0
  fi
  if [[ "${url}" == *"/api/users/by-username/"* && -n "${outfile}" && "${outfile}" != "/dev/null" ]]; then
    if [[ "${EVENT}" == "CREATE" ]]; then
      printf '%s' '{"message":"User with specified params not found","errorCode":"A063"}' > "${outfile}"
      printf '%s' '404'
      return 0
    fi
    printf '%s' '{"response":{"id":77}}' > "${outfile}"
  fi
  if [[ "${url}" == *"/api/metadata/user/"* ]]; then
    if [[ -n "${META_FILE:-}" && -f "${META_FILE}" ]]; then
      if [[ -n "${outfile}" && "${outfile}" != "/dev/null" ]]; then cat "${META_FILE}" > "${outfile}"; fi
      printf '%s' '200'
    else
      if [[ -n "${outfile}" && "${outfile}" != "/dev/null" ]]; then printf '%s' '{"errorCode":"A226","message":"Metadata not found"}' > "${outfile}"; fi
      printf '%s' '404'
    fi
    return 0
  fi
  if [[ "${url}" == *"/api/users/"* && "${url}" != *"/by-username/"* && -n "${outfile}" && "${outfile}" != "/dev/null" ]]; then
    printf '%s' "{\"response\":{\"id\":77,\"username\":\"${USERNAME}\",\"description\":null}}" > "${outfile}"
    printf '%s' '200'
    return 0
  fi
  if [[ "${url}" == *"/shm/v1/storage/manage/"* ]]; then
    local store="${STORAGE_FILE:-}"
    if [[ "${method}" == "PUT" || "${method}" == "POST" ]]; then
      if [[ -n "${store}" && "${data}" == @* ]]; then
        cp "${data#@}" "${store}"
      fi
      if [[ -n "${outfile}" && "${outfile}" != "/dev/null" ]]; then
        printf '%s' '{"result":"successful"}' > "${outfile}"
      fi
      printf '%s' '200'
      return 0
    fi
    if [[ -n "${store}" && -s "${store}" ]]; then
      if [[ -n "${outfile}" && "${outfile}" != "/dev/null" ]]; then
        cp "${store}" "${outfile}"
      fi
      printf '%s' '200'
      return 0
    fi
    if [[ -n "${outfile}" && "${outfile}" != "/dev/null" ]]; then
      printf '%s' '{"error":"Object not found. Check the ID."}' > "${outfile}"
    fi
    printf '%s' '404'
    return 0
  fi
  printf '%s' '200'
}
"""


def _render_full(
    *,
    event: str,
    traffic_limit_bytes: str = "",
    traffic_limit_strategy: str = "",
    hwid: str = "",
    expire: str = "2026-12-31 23:59:59",
    packs: str = "",
    paid_at: str = "",
) -> str:
    text = TEMPLATE.read_text(encoding="utf-8")
    text = substitute_match(text, packs=packs, paid_at=paid_at)
    replacements = {
        "{{ event_name }}": event,
        "{{ user.gen_session.id }}": "test-session",
        "{{ config.api.url }}": "https://shm.test",
        "{{ server.settings.remnawave.api }}": "https://panel.test",
        "{{ server.settings.remnawave.token }}": "test-token",
        "{{ server.settings.remnawave.default_internal_squad_name }}": "Default-Squad",
        "{{ us.service.settings.remnawave.internal_squad_name }}": "",
        "{{ toJson(us.service.settings.remnawave.internal_squad_pool_names) }}": "",
        "{{ us.service.settings.remnawave.external_squad_name }}": "",
        "{{ us.service.settings.remnawave.traffic_limit_bytes }}": traffic_limit_bytes,
        "{{ us.service.settings.remnawave.traffic_limit_strategy }}": traffic_limit_strategy,
        "{{ us.service.settings.remnawave.hwid_device_limit }}": hwid,
        "{{ server.settings.remnawave.shm_tz }}": "UTC",
        "{{ server.settings.remnawave.expire_safety_minutes }}": "0",
        "{{ us.id }}": "42",
        "{{ server.settings.remnawave.sanitize_username }}": "false",
        "{{ us.expire }}": expire,
        "{{ toJson(user.login) }}": json.dumps("alice"),
        "{{ toJson(user.full_name) }}": json.dumps("Alice Example"),
        "{{ toJson(user.settings.telegram.login) }}": json.dumps("alice_tg"),
    }
    for needle, value in replacements.items():
        text = text.replace(needle, value)
    leftover = re.findall(r"\{\{[^}]+\}\}", text)
    if leftover:
        raise AssertionError(f"unreplaced placeholders: {leftover}")
    marker = 'log "Remnawave Template'
    cut = text.find(marker)
    if cut < 0:
        raise AssertionError("could not find template case/start marker")
    return text[:cut] + MOCKS + text[cut:]


def _run_event(
    event: str,
    *,
    traffic_limit_bytes: str = "",
    traffic_limit_strategy: str = "",
    hwid: str = "",
    packs: str = "",
    paid_at: str = "",
    expire: str = "2026-12-31 23:59:59",
    panel: Optional[Dict[str, Any]] = None,
) -> Dict[str, Any]:
    rendered = _render_full(
        event=event,
        traffic_limit_bytes=traffic_limit_bytes,
        traffic_limit_strategy=traffic_limit_strategy,
        hwid=hwid,
        packs=packs,
        paid_at=paid_at,
        expire=expire,
    )
    with tempfile.TemporaryDirectory() as tmp:
        script = os.path.join(tmp, "rendered.sh")
        call_log = os.path.join(tmp, "calls.log")
        reset_log = os.path.join(tmp, "resets.log")
        patch_body = os.path.join(tmp, "patch.json")
        meta_file = os.path.join(tmp, "meta.json")
        Path(script).write_text(rendered, encoding="utf-8")
        Path(call_log).write_text("", encoding="utf-8")
        Path(reset_log).write_text("", encoding="utf-8")
        env = os.environ.copy()
        env["PANEL_USER"] = json.dumps({"response": {"id": USER_ID, **(panel or {})}})
        env["CALL_LOG"] = call_log
        env["RESET_LOG"] = reset_log
        env["PATCH_BODY"] = patch_body
        env["META_FILE"] = meta_file
        env["STORAGE_FILE"] = os.path.join(tmp, "storage.json")
        proc = subprocess.run(
            ["bash", script],
            check=False,
            capture_output=True,
            text=True,
            env=env,
        )
        calls = Path(call_log).read_text(encoding="utf-8").splitlines()
        resets = [
            line
            for line in Path(reset_log).read_text(encoding="utf-8").splitlines()
            if line.strip()
        ]
        patch: Optional[Dict[str, Any]] = None
        if Path(patch_body).exists() and Path(patch_body).stat().st_size:
            patch = json.loads(Path(patch_body).read_text(encoding="utf-8"))
        return {
            "code": proc.returncode,
            "stdout": proc.stdout,
            "stderr": proc.stderr,
            "calls": calls,
            "resets": resets,
            "patch": patch,
        }


def _post_paths(result: Dict[str, Any]) -> List[str]:
    return [line[5:] for line in result["calls"] if line.startswith("POST ")]


class TemplateProlongateResetTests(unittest.TestCase):
    def test_no_reset_prolongate_resets_once_then_patches(self) -> None:
        result = _run_event(
            "PROLONGATE",
            traffic_limit_bytes="322122547200",
            traffic_limit_strategy="NO_RESET",
        )
        self.assertEqual(result["code"], 0, result["stderr"])
        self.assertEqual(len(result["resets"]), 1)
        self.assertTrue(result["resets"][0].endswith("/actions/reset-traffic"))
        self.assertIn(f"/api/users/{USER_ID}/actions/reset-traffic", result["resets"][0])
        self.assertIsNotNone(result["patch"])
        self.assertEqual(result["patch"]["id"], USER_ID)
        self.assertEqual(result["patch"]["trafficLimitBytes"], 322122547200)
        self.assertEqual(result["patch"]["trafficLimitStrategy"], "NO_RESET")
        self.assertRegex(
            result["patch"]["expireAt"], r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$"
        )
        self.assertIn("status", result["patch"])
        posts = _post_paths(result)
        self.assertEqual(
            [p for p in posts if p.endswith("/actions/reset-traffic")],
            [f"/api/users/{USER_ID}/actions/reset-traffic"],
        )
        patch_idx = next(
            i for i, line in enumerate(result["calls"]) if line.startswith("PATCH ")
        )
        reset_idx = next(
            i for i, line in enumerate(result["calls"]) if "reset-traffic" in line
        )
        self.assertLess(reset_idx, patch_idx)
        self.assertIn("Traffic reset on PROLONGATE: enabled (strategy=NO_RESET)", result["stdout"])
        self.assertNotIn("+ reset traffic", result["stdout"])

    def test_month_prolongate_skips_reset(self) -> None:
        result = _run_event(
            "PROLONGATE",
            traffic_limit_bytes="322122547200",
            traffic_limit_strategy="MONTH",
        )
        self.assertEqual(result["code"], 0, result["stderr"])
        self.assertEqual(result["resets"], [])
        self.assertFalse(any("reset-traffic" in line for line in result["calls"]))
        self.assertIsNotNone(result["patch"])
        self.assertEqual(result["patch"]["trafficLimitBytes"], 322122547200)
        self.assertEqual(result["patch"]["trafficLimitStrategy"], "MONTH")
        self.assertRegex(
            result["patch"]["expireAt"], r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$"
        )
        self.assertIn(
            "Traffic reset on PROLONGATE: skipped (strategy=MONTH; managed by Remnawave)",
            result["stdout"],
        )

    def test_week_prolongate_skips_reset(self) -> None:
        result = _run_event("PROLONGATE", traffic_limit_strategy="WEEK")
        self.assertEqual(result["code"], 0, result["stderr"])
        self.assertEqual(result["resets"], [])

    def test_day_prolongate_skips_reset(self) -> None:
        result = _run_event("PROLONGATE", traffic_limit_strategy="DAY")
        self.assertEqual(result["code"], 0, result["stderr"])
        self.assertEqual(result["resets"], [])

    def test_lowercase_month_normalizes_and_skips_reset(self) -> None:
        result = _run_event("PROLONGATE", traffic_limit_strategy="month")
        self.assertEqual(result["code"], 0, result["stderr"])
        self.assertEqual(result["resets"], [])
        self.assertEqual(result["patch"]["trafficLimitStrategy"], "MONTH")
        self.assertIn("strategy=MONTH", result["stdout"])

    def test_invalid_strategy_fails_without_mutations(self) -> None:
        result = _run_event("PROLONGATE", traffic_limit_strategy="YEAR")
        self.assertNotEqual(result["code"], 0)
        self.assertIn("Invalid traffic_limit_strategy", result["stderr"])
        self.assertEqual(result["resets"], [])
        self.assertFalse(any(line.startswith("PATCH ") for line in result["calls"]))
        self.assertFalse(any(line.startswith("POST ") for line in result["calls"]))

    def test_create_month_does_not_reset(self) -> None:
        result = _run_event(
            "CREATE",
            traffic_limit_bytes="107374182400",
            traffic_limit_strategy="MONTH",
        )
        self.assertEqual(result["code"], 0, result["stderr"])
        self.assertEqual(result["resets"], [])
        self.assertFalse(any("reset-traffic" in line for line in result["calls"]))
        self.assertIn("POST /api/users", result["calls"])

    def test_activate_month_does_not_reset(self) -> None:
        result = _run_event(
            "ACTIVATE",
            traffic_limit_bytes="107374182400",
            traffic_limit_strategy="MONTH",
        )
        self.assertEqual(result["code"], 0, result["stderr"])
        self.assertEqual(result["resets"], [])
        self.assertTrue(any(line.startswith("PATCH ") for line in result["calls"]))

    def test_update_does_not_reset(self) -> None:
        result = _run_event(
            "UPDATE",
            traffic_limit_bytes="100",
            traffic_limit_strategy="NO_RESET",
        )
        self.assertEqual(result["code"], 0, result["stderr"])
        self.assertEqual(result["resets"], [])
        self.assertFalse(any("reset-traffic" in line for line in result["calls"]))
        self.assertFalse(any(line.startswith("PATCH ") for line in result["calls"]))

    def test_antiblock_month_skips_manual_reset(self) -> None:
        result = _run_event(
            "PROLONGATE",
            traffic_limit_bytes="107374182400",
            traffic_limit_strategy="MONTH",
        )
        self.assertEqual(result["code"], 0, result["stderr"])
        self.assertEqual(result["resets"], [])
        self.assertEqual(result["patch"]["trafficLimitBytes"], 107374182400)
        self.assertEqual(result["patch"]["trafficLimitStrategy"], "MONTH")

    def test_future_standard_month_skips_manual_reset(self) -> None:
        result = _run_event(
            "PROLONGATE",
            traffic_limit_bytes="322122547200",
            traffic_limit_strategy="MONTH",
        )
        self.assertEqual(result["code"], 0, result["stderr"])
        self.assertEqual(result["resets"], [])
        self.assertEqual(result["patch"]["trafficLimitBytes"], 322122547200)
        self.assertEqual(result["patch"]["trafficLimitStrategy"], "MONTH")
        self.assertIn("expireAt", result["patch"])


GB = 1024**3
BASE = 300 * GB
FUTURE = "29990101000000"


def _iso(delta: timedelta) -> str:
    return (datetime.now(timezone.utc) + delta).strftime("%Y-%m-%dT%H:%M:%S.000Z")


def _end(delta: timedelta) -> str:
    return (datetime.now(timezone.utc) + delta).strftime("%Y%m%d%H%M%S")


class TemplateTrafficPacksTests(unittest.TestCase):
    def _limit(self, packs: str, strategy: str = "MONTH", event: str = "PROLONGATE", **kwargs: Any) -> int:
        base = kwargs.pop("base", BASE)
        kwargs.setdefault("panel", {"lastTrafficResetAt": _iso(timedelta(days=-10))})
        result = _run_event(
            event, traffic_limit_bytes=str(base), traffic_limit_strategy=strategy, packs=packs, **kwargs
        )
        self.assertEqual(result["code"], 0, result["stderr"])
        self.assertEqual(result["patch"]["trafficLimitStrategy"], strategy)
        return result["patch"]["trafficLimitBytes"]

    def test_open_period_adds_every_pack(self) -> None:
        packs = f"{300 * GB}:{FUTURE} {300 * GB}:{FUTURE} {100 * GB}:{FUTURE} "
        for strategy in ("MONTH", "MONTH_ROLLING"):
            for event in ("PROLONGATE", "ACTIVATE"):
                with self.subTest(strategy=strategy, event=event):
                    self.assertEqual(self._limit(packs, strategy, event), 1000 * GB)

    def test_used_cancelled_pack_adds_nothing(self) -> None:
        self.assertEqual(self._limit(f"0:{FUTURE} "), BASE)

    def test_ended_pack_counts_until_the_panel_resets_the_counter(self) -> None:
        packs = f"{300 * GB}:{_end(timedelta(hours=-1))} "
        self.assertEqual(self._limit(packs, "MONTH_ROLLING"), 600 * GB)
        self.assertEqual(self._limit(packs, "MONTH_ROLLING", panel={}), 600 * GB)
        reset = {"lastTrafficResetAt": _iso(timedelta(minutes=-10))}
        self.assertEqual(self._limit(packs, "MONTH_ROLLING", panel=reset), BASE)

    def test_no_reset_renewal_drops_packs_of_the_previous_period(self) -> None:
        packs = f"{300 * GB}:{_end(timedelta(minutes=-1))} "
        paid = datetime.now(timezone.utc).strftime("%Y-%m-%d %H:%M:%S")
        self.assertEqual(self._limit(packs, "NO_RESET", paid_at=paid), BASE)

    def test_unlimited_tariff_stays_unlimited(self) -> None:
        self.assertEqual(self._limit(f"{300 * GB}:{FUTURE} ", base=0), 0)

    def test_unreadable_pack_list_changes_nothing(self) -> None:
        for packs in (f":{FUTURE}", f"{GB}:2026", "HASH(0x1)"):
            with self.subTest(packs=packs):
                result = _run_event(
                    "ACTIVATE", traffic_limit_bytes=str(BASE), traffic_limit_strategy="MONTH", packs=packs
                )
                self.assertNotEqual(result["code"], 0)
                self.assertIsNone(result["patch"])
                self.assertEqual(_post_paths(result), [])


class TemplateRepeatedRenewalTests(unittest.TestCase):
    """NO_RESET: one renewal resets the counter once, however often the task runs."""

    def _resets(self, paid: timedelta, last: timedelta, start: Optional[timedelta] = None) -> int:
        now = datetime.now(timezone.utc)
        result = _run_event(
            "PROLONGATE",
            traffic_limit_bytes=str(BASE),
            traffic_limit_strategy="NO_RESET",
            paid_at=(now + paid).strftime("%Y-%m-%d %H:%M:%S"),
            expire=(now + (start or paid) + timedelta(days=31)).strftime("%Y-%m-%d %H:%M:%S"),
            panel={"createdAt": _iso(timedelta(days=-200)), "lastTrafficResetAt": _iso(last)},
        )
        self.assertEqual(result["code"], 0, result["stderr"])
        self.assertEqual(result["patch"]["trafficLimitBytes"], BASE)
        return len(result["resets"])

    def test_first_run_resets(self) -> None:
        self.assertEqual(self._resets(timedelta(seconds=-5), timedelta(days=-31)), 1)

    def test_repeated_task_does_not_reset_again(self) -> None:
        self.assertEqual(self._resets(timedelta(minutes=-1), timedelta(seconds=-30)), 0)
        self.assertEqual(self._resets(timedelta(days=-5), timedelta(days=-5, seconds=30)), 0)

    def test_period_paid_in_advance_still_resets(self) -> None:
        self.assertEqual(self._resets(timedelta(days=-40), timedelta(days=-20), timedelta(seconds=-5)), 1)


class TemplateActivateResetTests(unittest.TestCase):
    def _resets(self, paid: timedelta, panel: Dict[str, Any], strategy: str = "NO_RESET") -> int:
        paid_at = (datetime.now(timezone.utc) + paid).strftime("%Y-%m-%d %H:%M:%S")
        result = _run_event(
            "ACTIVATE", traffic_limit_bytes=str(BASE), traffic_limit_strategy=strategy, paid_at=paid_at, panel=panel
        )
        self.assertEqual(result["code"], 0, result["stderr"])
        self.assertEqual(result["patch"]["trafficLimitBytes"], BASE)
        return len(result["resets"])

    def test_new_payment_after_block_resets_once(self) -> None:
        old = {"createdAt": _iso(timedelta(days=-90)), "lastTrafficResetAt": _iso(timedelta(days=-40))}
        self.assertEqual(self._resets(timedelta(minutes=-1), old), 1)
        self.assertEqual(self._resets(timedelta(minutes=-1), {"createdAt": _iso(timedelta(days=-40))}), 1)
        done = {**old, "lastTrafficResetAt": _iso(timedelta())}
        self.assertEqual(self._resets(timedelta(minutes=-1), done), 0)

    def test_unblock_inside_the_paid_period_does_not_reset(self) -> None:
        panel = {"createdAt": _iso(timedelta(days=-5)), "lastTrafficResetAt": None}
        self.assertEqual(self._resets(timedelta(days=-5, minutes=-1), panel), 0)

    def test_panel_managed_strategies_are_not_reset(self) -> None:
        panel = {"createdAt": _iso(timedelta(days=-90))}
        for strategy in ("MONTH", "MONTH_ROLLING"):
            self.assertEqual(self._resets(timedelta(minutes=-1), panel, strategy), 0)

    def test_unknown_reset_date_changes_nothing(self) -> None:
        result = _run_event("ACTIVATE", traffic_limit_strategy="NO_RESET", paid_at="2026-12-01 00:00:00")
        self.assertNotEqual(result["code"], 0)
        self.assertIsNone(result["patch"])


if __name__ == "__main__":
    unittest.main()
