#!/usr/bin/env python3
"""The main template and the traffic addon share one local flock per subscription."""

from __future__ import annotations

import json
import os
import signal
import subprocess
import tempfile
import threading
import time
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any, Dict, List, Optional
from unittest import TestCase
from urllib.parse import parse_qs, urlsplit

from tests.test_template_parent_addon import PARENT, USER, _render as render_parent
from tests.test_template_parent_addon import _row, _withdraw as parent_withdraw
from tests.test_template_traffic_addon import (
    ADDON,
    BASE,
    TARGET,
    _catalog,
    _render as render_addon,
    _settings,
    _withdraw,
)
from tests.proxy_env import PROXY_ENV_KEYS, DisableEnvProxiesMixin


ROOT = Path(__file__).resolve().parents[1]
ADDON_TEMPLATE = ROOT / "templates" / "shm-remnawave-traffic-addon.template.sh"
MAIN_TEMPLATE = ROOT / "templates" / "shm-remnawave.template.sh"
EARLY_EXPIRE = "2026-11-30 15:53:36"
CLOCK_ISO = "2026-11-30T13:00:00Z"
OTHER_PARENT = "18433"


def _epoch(stamp: str) -> int:
    return int(datetime.strptime(stamp, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc).timestamp())


class PanelState:
    def __init__(self) -> None:
        self.lock = threading.Lock()
        self.users: Dict[str, Dict[str, Any]] = {}
        self.parents: Dict[int, Dict[str, Any]] = {}
        self.events: List[Any] = []
        self.hold_user = ""
        self.hold_armed = False
        self.hold_patch = False
        self.blocked = threading.Event()
        self.release = threading.Event()
        self.fail_patch = False
        self.history_rows: List[Dict[str, Any]] = []
        self.history_withdraws: List[Dict[str, Any]] = []
        self.history_status = 200
        self.force_page_size = 0
        self.omit_withdraw_items = False
        self.withdraw_items: Optional[List[int]] = None
        self.repeat_withdraw_page = False

    def add(self, event: Any) -> None:
        with self.lock:
            self.events.append(event)

    def snapshot(self) -> List[Any]:
        with self.lock:
            return list(self.events)


def _user(parent: str, limit: int) -> Dict[str, Any]:
    return {
        "id": 15632 if parent == PARENT else 15633,
        "username": f"us_{parent}",
        "status": "ACTIVE",
        "trafficLimitStrategy": "MONTH",
        "trafficLimitBytes": limit,
        "expireAt": "2026-12-23T08:10:25.000Z",
        "hwidDeviceLimit": 3,
        "createdAt": "2026-11-23T08:10:27.000Z",
        "lastTrafficResetAt": None,
        "userTraffic": {"usedTrafficBytes": 1024, "lifetimeUsedTrafficBytes": 2048},
        "vlessUuid": "00000000-0000-0000-0000-000000000001",
    }


def _parent_body(parent: str) -> Dict[str, Any]:
    return {
        "data": [
            {
                "user_service_id": int(parent),
                "user_id": int(USER),
                "service_id": 3,
                "status": "ACTIVE",
                "service": {"category": "vpn-mz-test", "name": "tariff"},
            }
        ]
    }


class Handler(BaseHTTPRequestHandler):
    state: PanelState

    def log_message(self, fmt: str, *args: Any) -> None:
        return

    def _read_json(self) -> Dict[str, Any]:
        length = int(self.headers.get("Content-Length", "0") or 0)
        raw = self.rfile.read(length) if length else b""
        if not raw:
            return {}
        loaded = json.loads(raw.decode())
        return loaded if isinstance(loaded, dict) else {}

    def _send(self, status: int, payload: Dict[str, Any]) -> None:
        body = json.dumps(payload).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self) -> None:  # noqa: N802
        parsed = urlsplit(self.path)
        state = self.state
        if parsed.path == "/shm/v1/user/service":
            filt = json.loads(parse_qs(parsed.query)["filter"][0])
            wanted = int(filt["user_service_id"])
            state.add(("shm", wanted))
            if state.history_status != 200:
                self._send(state.history_status, {"error": "history"})
                return
            for row in state.history_rows:
                if int(row["user_service_id"]) == wanted:
                    public = {key: value for key, value in row.items() if key != "settings"}
                    self._send(200, {"items": 1, "limit": 1, "offset": 0, "data": [public]})
                    return
            self._send(200, state.parents[wanted])
            return
        if parsed.path == "/shm/v1/user/withdraw":
            params = parse_qs(parsed.query)
            offset = int(params.get("offset", ["0"])[0])
            limit = int(params.get("limit", ["100"])[0])
            state.add(("withdraw", offset, limit))
            if state.history_status != 200:
                self._send(state.history_status, {"error": "history"})
                return
            rows = state.history_withdraws
            size = state.force_page_size if state.force_page_size else limit
            page_no = sum(1 for event in state.snapshot() if event[0] == "withdraw") - 1
            data = rows[:size] if state.repeat_withdraw_page else rows[offset:offset + size]
            payload: Dict[str, Any] = {"limit": limit, "offset": offset, "data": data}
            if not state.omit_withdraw_items:
                if state.withdraw_items is None:
                    payload["items"] = len(rows)
                else:
                    payload["items"] = state.withdraw_items[min(page_no, len(state.withdraw_items) - 1)]
            self._send(200, payload)
            return
        if parsed.path.startswith("/api/users/by-username/"):
            username = parsed.path.rsplit("/", 1)[-1]
            state.add(("get", username))
            hold = False
            with state.lock:
                if state.hold_armed and username == state.hold_user:
                    state.hold_armed = False
                    hold = True
            if hold:
                state.blocked.set()
                if not state.release.wait(20):
                    self._send(503, {"error": "hold timeout"})
                    return
            with state.lock:
                user = json.loads(json.dumps(state.users[username]))
            self._send(200, {"response": user})
            return
        self._send(404, {"error": "not found"})

    def do_POST(self) -> None:  # noqa: N802
        self.state.add(("post", urlsplit(self.path).path))
        self._send(200, {"response": {"ok": True}})

    def do_PATCH(self) -> None:  # noqa: N802
        body = self._read_json()
        state = self.state
        username = body.get("username")
        if not username and "id" in body:
            for candidate in state.users.values():
                if candidate["id"] == body["id"]:
                    username = candidate["username"]
                    break
        limit = body.get("trafficLimitBytes")
        state.add(("patch", username, limit))
        if state.hold_patch:
            state.blocked.set()
            if not state.release.wait(20):
                self._send(503, {"error": "hold timeout"})
                return
        if state.fail_patch:
            self._send(500, {"error": "patch failed"})
            return
        with state.lock:
            state.users[username]["trafficLimitBytes"] = limit
            user = json.loads(json.dumps(state.users[username]))
        self._send(200, {"response": user})


class Running:
    def __init__(self, script: str, env: Dict[str, str]) -> None:
        self.stdout: List[str] = []
        self.stderr: List[str] = []
        self.proc = subprocess.Popen(
            ["bash", script],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            env=env,
        )
        self._out = threading.Thread(target=self._drain, args=(self.proc.stdout, self.stdout), daemon=True)
        self._err = threading.Thread(target=self._drain, args=(self.proc.stderr, self.stderr), daemon=True)
        self._out.start()
        self._err.start()

    @staticmethod
    def _drain(pipe: Any, bucket: List[str]) -> None:
        if pipe is None:
            return
        try:
            for line in pipe:
                bucket.append(line)
        except ValueError:
            return

    def wait(self, timeout: float = 20) -> int:
        code = self.proc.wait(timeout=timeout)
        self._out.join(timeout=2)
        self._err.join(timeout=2)
        if self.proc.stdout is not None:
            self.proc.stdout.close()
        if self.proc.stderr is not None:
            self.proc.stderr.close()
        return code

    def text(self) -> str:
        return "".join(self.stdout) + "".join(self.stderr)

    def kill(self) -> None:
        if self.proc.poll() is None:
            self.proc.kill()
            self.proc.wait(timeout=5)
        if self.proc.stdout is not None:
            self.proc.stdout.close()
        if self.proc.stderr is not None:
            self.proc.stderr.close()


class TrafficLockTests(DisableEnvProxiesMixin, TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory(prefix="vff-lock-")
        self.lock_dir = self._tmp.name
        self.server: Optional[ThreadingHTTPServer] = None

    def tearDown(self) -> None:
        if self.server is not None:
            self.server.shutdown()
            self.server.server_close()
        self._tmp.cleanup()

    def _base(self) -> str:
        assert self.server is not None
        host, port = self.server.server_address
        return f"http://{host}:{port}"

    def _serve(self, limits: Dict[str, int]) -> PanelState:
        state = PanelState()
        for parent, limit in limits.items():
            state.users[f"us_{parent}"] = _user(parent, limit)
            state.parents[int(parent)] = _parent_body(parent)
        Handler.state = state
        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        return state

    def _env(self, clock_iso: str, *, wait: Optional[str] = None) -> Dict[str, str]:
        env = os.environ.copy()
        for key in PROXY_ENV_KEYS:
            env.pop(key, None)
        clock = Path(self.lock_dir) / "clock"
        clock.write_text(clock_iso + "\n", encoding="utf-8")
        epoch = Path(self.lock_dir) / "epoch"
        epoch.write_text(str(_epoch(clock_iso)), encoding="utf-8")
        env["TRAFFIC_LOCK_DIR"] = self.lock_dir
        env["TRAFFIC_ADDON_CLOCK_FILE"] = str(epoch)
        env["PARENT_CLOCK_FILE"] = str(clock)
        if wait is not None:
            env["TRAFFIC_LOCK_WAIT"] = wait
        return env

    def _write(self, name: str, script: str) -> str:
        path = Path(self.lock_dir) / name
        path.write_text(script, encoding="utf-8")
        return str(path)

    def _addon(
        self,
        event: str,
        parent: str = PARENT,
        *,
        us_id: str = str(ADDON),
        expire: str = EARLY_EXPIRE,
    ) -> str:
        settings = _settings("2026-11")
        settings["parent_user_service_id"] = int(parent)
        return render_addon(
            self._base(),
            settings,
            _catalog(),
            _withdraw(True, user_service_id=int(us_id)),
            [],
            [],
            event=event,
            expire=expire,
            shm_tz="Europe/Moscow",
            us_id=us_id,
            user_id=USER,
        )

    def _parent_script(
        self,
        event: str,
        parent: str = PARENT,
        *,
        status: str = "REMOVED",
        expire: str = EARLY_EXPIRE,
    ) -> str:
        text = render_parent(
            event=event,
            rows=[_row(status=status, expire=expire, parent=parent)],
            withdraws=[parent_withdraw()],
            shm_tz="Europe/Moscow",
            api_url=self._base(),
            panel_url=self._base(),
            us_id=parent,
            inject_mocks=False,
        )
        # The parent clock parser expects an ISO timestamp. The addon parser
        # expects an epoch. Both environment variables are set.
        needle = 'date -u -d "$(<"${TRAFFIC_ADDON_CLOCK_FILE}")" +%s'
        if needle not in text:
            raise AssertionError("parent clock read was not found")
        return text.replace(needle, 'date -u -d "$(<"${PARENT_CLOCK_FILE}")" +%s', 1)

    def _start(self, script: str, env: Dict[str, str]) -> Running:
        return Running(script, env)

    def _overlap(self, first: str, second: str, hold_user: str, env: Dict[str, str]) -> tuple[PanelState, Running, Running, List[Any]]:
        state = Handler.state
        state.hold_user = hold_user
        state.hold_armed = True
        state.blocked.clear()
        state.release.clear()
        left = self._start(first, env)
        self.assertTrue(state.blocked.wait(10), left.text())
        right = self._start(second, env)
        time.sleep(0.6)
        during = state.snapshot()
        state.release.set()
        return state, left, right, during

    def _reason(self, text: str) -> str:
        for line in text.splitlines():
            if "reason=" in line and "RESULT" in line:
                return line.split("reason=", 1)[-1].strip()
            if line.startswith("ERROR:"):
                return line.split("ERROR:", 1)[-1].strip()
        return ""

    def _arm_parent_history(self, state: PanelState) -> None:
        state.history_rows = [{
            "user_service_id": 99001,
            "service_id": 17,
            "status": "REMOVED",
            "expire": EARLY_EXPIRE,
        }]
        state.history_withdraws = [parent_withdraw()]

    def test_stale_history_keeps_the_base_after_early_remove(self) -> None:
        state = self._serve({PARENT: TARGET})
        self._arm_parent_history(state)
        env = self._env(CLOCK_ISO)
        remove = self._start(self._write("remove.sh", self._addon("REMOVE")), env)
        self.assertEqual(remove.wait(), 0, remove.text())
        self.assertEqual(self._reason(remove.text()), "restored")
        self.assertEqual(state.users[f"us_{PARENT}"]["trafficLimitBytes"], BASE)
        # The ordered expire is exactly period_ends_at, so this snapshot is not
        # an early removal. It is what SHM would have rendered before REMOVE.
        ordered_expire = "2026-12-01 03:20:00"
        for event in ("ACTIVATE", "PROLONGATE"):
            with self.subTest(event=event):
                state.users[f"us_{PARENT}"]["trafficLimitBytes"] = BASE
                script = self._write(
                    f"{event.lower()}-stale.sh",
                    self._parent_script(event, status="ACTIVE", expire=ordered_expire),
                )
                running = self._start(script, env)
                self.assertEqual(running.wait(), 0, running.text())
                patches = [item for item in state.snapshot() if item[0] == "patch"]
                self.assertEqual(patches[-1][2], BASE)
                self.assertEqual(state.users[f"us_{PARENT}"]["trafficLimitBytes"], BASE)

    def _lock_held(self, parent: str = PARENT) -> bool:
        path = Path(self.lock_dir) / f"vff-traffic-{parent}.lock"
        probe = subprocess.run(["flock", "-n", str(path), "true"], check=False)
        return probe.returncode != 0

    def _wait_until_lock_free(self, parent: str = PARENT, timeout: float = 10) -> None:
        deadline = time.time() + timeout
        while time.time() < deadline:
            if not self._lock_held(parent):
                return
            time.sleep(0.05)
        self.fail("traffic lock stayed held after the HTTP request ended")

    def test_shell_death_during_patch_keeps_the_lock_until_curl_finishes(self) -> None:
        state = self._serve({PARENT: TARGET})
        state.hold_patch = True
        env = self._env(CLOCK_ISO)
        running = self._start(self._write("remove.sh", self._addon("REMOVE")), env)
        self.assertTrue(state.blocked.wait(10), running.text())
        # Signal only the shell. Closing its captured stderr would deliver
        # SIGPIPE to the inherited curl and hide the lock it still holds.
        os.kill(running.proc.pid, signal.SIGKILL)
        running.proc.wait(timeout=5)
        self.assertTrue(self._lock_held(), running.text())
        alive = any(
            self._base() in line and "curl" in line
            for line in subprocess.check_output(["ps", "-eo", "args"], text=True).splitlines()
        )
        self.assertTrue(alive)
        state.release.set()
        self._wait_until_lock_free()
        running.proc.stdout.close()
        running.proc.stderr.close()
        self.assertEqual(state.users[f"us_{PARENT}"]["trafficLimitBytes"], BASE)
        patches = [item for item in state.snapshot() if item[0] == "patch"]
        self.assertEqual(patches[-1][2], BASE)

    def test_http_timeout_releases_the_lock(self) -> None:
        for name, event, key in (
            ("addon", "REMOVE", "TRAFFIC_ADDON_HTTP_MAX_TIME"),
            ("main", "ACTIVATE", "REMNAWAVE_HTTP_MAX_TIME"),
        ):
            with self.subTest(template=name):
                if self.server is not None:
                    self.server.shutdown()
                    self.server.server_close()
                    self.server = None
                state = self._serve({PARENT: TARGET})
                if event != "REMOVE":
                    self._arm_parent_history(state)
                state.hold_user = f"us_{PARENT}"
                state.hold_armed = True
                env = self._env(CLOCK_ISO)
                env[key] = "1"
                script = self._addon("REMOVE") if event == "REMOVE" else self._parent_script("ACTIVATE")
                running = self._start(self._write(f"{name}.sh", script), env)
                try:
                    self.assertTrue(state.blocked.wait(10), running.text())
                    self.assertNotEqual(running.wait(timeout=10), 0, running.text())
                finally:
                    state.release.set()
                self._wait_until_lock_free()
                self.assertEqual(state.users[f"us_{PARENT}"]["trafficLimitBytes"], TARGET)
                self.assertEqual([item for item in state.snapshot() if item[0] == "patch"], [])

    def test_recorded_http_timeouts(self) -> None:
        addon = ADDON_TEMPLATE.read_text(encoding="utf-8")
        main = MAIN_TEMPLATE.read_text(encoding="utf-8")
        self.assertNotIn("200>&-", addon)
        self.assertNotIn("200>&-", main)
        self.assertIn("${TRAFFIC_ADDON_HTTP_MAX_TIME:-20}", addon)
        self.assertIn("${REMNAWAVE_HTTP_MAX_TIME:-20}", main)
        self.assertIn("${REMNAWAVE_STORAGE_MAX_TIME:-15}", main)
        panel_patch = next(line for line in main.splitlines() if line.startswith("_http_patch()"))
        self.assertIn('--max-time "$(_panel_max_time)"', panel_patch)
        for line in main.splitlines():
            if "curl " in line and "PANEL_URL" in line:
                self.assertIn("--max-time", line, line)

    def test_templates_take_one_lock_and_do_not_remove_the_file(self) -> None:
        addon = ADDON_TEMPLATE.read_text(encoding="utf-8")
        main = MAIN_TEMPLATE.read_text(encoding="utf-8")
        self.assertEqual(addon.count('_traffic_lock_acquire "${PARENT_US_ID}"'), 1)
        self.assertEqual(main.count('_traffic_lock_acquire "${PARENT_US_ID}"'), 3)
        for text, follower in ((addon, "\n_scalar("), (main, "\n_auth_header(")):
            body = text.split("_traffic_lock_acquire()", 1)[1].split(follower, 1)[0]
            self.assertLess(body.find("TRAFFIC_LOCK_HELD"), body.find("exec 200"))
            self.assertNotIn("rm ", body)
            self.assertIn("/run/lock", body)
            self.assertIn("vff-traffic-", body)

    def test_activate_then_early_remove_finishes_at_the_base(self) -> None:
        state = self._serve({PARENT: TARGET})
        self._arm_parent_history(state)
        env = self._env(CLOCK_ISO)
        activate = self._write("activate.sh", self._parent_script("ACTIVATE"))
        remove = self._write("remove.sh", self._addon("REMOVE"))
        state, left, right, during = self._overlap(activate, remove, f"us_{PARENT}", env)
        self.assertEqual([item for item in during if item[0] == "patch"], [])
        self.assertEqual(during.count(("get", f"us_{PARENT}")), 1)
        self.assertEqual(left.wait(), 0, left.text())
        self.assertEqual(right.wait(), 0, right.text())
        self.assertEqual(self._reason(right.text()), "restored")
        self.assertEqual(state.users[f"us_{PARENT}"]["trafficLimitBytes"], BASE)
        self.assertTrue((Path(self.lock_dir) / f"vff-traffic-{PARENT}.lock").exists())

    def test_early_remove_then_activate_does_not_raise_the_limit(self) -> None:
        state = self._serve({PARENT: TARGET})
        self._arm_parent_history(state)
        env = self._env(CLOCK_ISO)
        remove = self._write("remove.sh", self._addon("REMOVE"))
        activate = self._write("activate.sh", self._parent_script("ACTIVATE"))
        state, left, right, during = self._overlap(remove, activate, f"us_{PARENT}", env)
        self.assertEqual([item for item in during if item[0] == "patch"], [])
        self.assertEqual(left.wait(), 0, left.text())
        self.assertEqual(right.wait(), 0, right.text())
        patches = [item for item in state.snapshot() if item[0] == "patch"]
        self.assertEqual([item[2] for item in patches], [BASE, BASE])
        self.assertEqual(state.users[f"us_{PARENT}"]["trafficLimitBytes"], BASE)

    def test_prolongate_is_serialized_with_early_remove(self) -> None:
        for first_name, second_name in (("PROLONGATE", "REMOVE"), ("REMOVE", "PROLONGATE")):
            with self.subTest(first=first_name):
                if self.server is not None:
                    self.server.shutdown()
                    self.server.server_close()
                    self.server = None
                state = self._serve({PARENT: TARGET})
                self._arm_parent_history(state)
                env = self._env(CLOCK_ISO)
                first = self._parent_script("PROLONGATE") if first_name == "PROLONGATE" else self._addon("REMOVE")
                second = self._addon("REMOVE") if second_name == "REMOVE" else self._parent_script("PROLONGATE")
                left_path = self._write(f"{first_name}.sh", first)
                right_path = self._write(f"{second_name}.sh", second)
                state, left, right, during = self._overlap(left_path, right_path, f"us_{PARENT}", env)
                self.assertEqual([item for item in during if item[0] == "patch"], [], during)
                self.assertEqual(left.wait(), 0, left.text())
                self.assertEqual(right.wait(), 0, right.text())
                self.assertEqual(state.users[f"us_{PARENT}"]["trafficLimitBytes"], BASE)

    def test_create_and_remove_do_not_interleave(self) -> None:
        cases = (
            ("CREATE", BASE, [TARGET, BASE], BASE),
            ("REMOVE", TARGET, [BASE, TARGET], TARGET),
        )
        for first_name, initial, expected, final in cases:
            with self.subTest(first=first_name):
                if self.server is not None:
                    self.server.shutdown()
                    self.server.server_close()
                    self.server = None
                state = self._serve({PARENT: initial})
                env = self._env(CLOCK_ISO)
                create = self._write("create.sh", self._addon("CREATE"))
                remove = self._write("remove.sh", self._addon("REMOVE"))
                first, second = (create, remove) if first_name == "CREATE" else (remove, create)
                state, left, right, during = self._overlap(first, second, f"us_{PARENT}", env)
                self.assertEqual([item for item in during if item[0] == "patch"], [], during)
                self.assertEqual(left.wait(), 0, left.text())
                self.assertEqual(right.wait(), 0, right.text())
                patches = [item[2] for item in state.snapshot() if item[0] == "patch"]
                self.assertEqual(patches, expected)
                self.assertEqual(state.users[f"us_{PARENT}"]["trafficLimitBytes"], final)

    def test_repeat_remove_patches_once(self) -> None:
        state = self._serve({PARENT: TARGET})
        env = self._env(CLOCK_ISO)
        first = self._write("remove-a.sh", self._addon("REMOVE", us_id=str(ADDON)))
        second = self._write("remove-b.sh", self._addon("REMOVE", us_id="99002"))
        state, left, right, during = self._overlap(first, second, f"us_{PARENT}", env)
        self.assertEqual([item for item in during if item[0] == "patch"], [])
        self.assertEqual(left.wait(), 0, left.text())
        self.assertEqual(right.wait(), 0, right.text())
        self.assertEqual(self._reason(left.text()), "restored")
        self.assertEqual(self._reason(right.text()), "already_base")
        patches = [item for item in state.snapshot() if item[0] == "patch"]
        self.assertEqual(len(patches), 1)
        self.assertEqual(state.users[f"us_{PARENT}"]["trafficLimitBytes"], BASE)

    def test_different_subscriptions_are_not_blocked(self) -> None:
        state = self._serve({PARENT: TARGET, OTHER_PARENT: TARGET})
        env = self._env(CLOCK_ISO)
        held = self._write("held.sh", self._addon("REMOVE", PARENT, us_id=str(ADDON)))
        other = self._write("other.sh", self._addon("REMOVE", OTHER_PARENT, us_id="99002"))
        state.hold_user = f"us_{PARENT}"
        state.hold_armed = True
        left = self._start(held, env)
        self.assertTrue(state.blocked.wait(10), left.text())
        right = self._start(other, env)
        try:
            self.assertEqual(right.wait(), 0, right.text())
        finally:
            state.release.set()
        self.assertEqual(state.users[f"us_{OTHER_PARENT}"]["trafficLimitBytes"], BASE)
        self.assertEqual(state.users[f"us_{PARENT}"]["trafficLimitBytes"], TARGET)
        self.assertEqual(left.wait(), 0, left.text())
        self.assertEqual(state.users[f"us_{PARENT}"]["trafficLimitBytes"], BASE)

    def test_lock_wait_timeout_is_temporary_and_keeps_the_file(self) -> None:
        self._serve({PARENT: TARGET})
        path = Path(self.lock_dir) / f"vff-traffic-{PARENT}.lock"
        path.touch()
        holder = subprocess.Popen(
            ["bash", "-c", 'exec 200>>"$1"; flock 200; sleep 30 200>&-', "lock", str(path)]
        )
        try:
            deadline = time.time() + 5
            while time.time() < deadline:
                probe = subprocess.run(["flock", "-n", str(path), "true"], check=False)
                if probe.returncode != 0:
                    break
                time.sleep(0.02)
            else:
                self.fail("holder did not acquire the lock")
            env = self._env(CLOCK_ISO, wait="1")
            script = self._write("remove.sh", self._addon("REMOVE"))
            started = time.time()
            running = self._start(script, env)
            code = running.wait()
            self.assertLess(time.time() - started, 10)
        finally:
            holder.kill()
            holder.wait(timeout=5)
        self.assertEqual(code, 1, running.text())
        self.assertEqual(self._reason(running.text()), "lock_timeout")
        self.assertIn("level=temporary", running.text())
        self.assertTrue(path.exists())
        released = subprocess.run(["flock", "-n", str(path), "true"], check=False)
        self.assertEqual(released.returncode, 0)

    def test_patch_error_releases_the_lock(self) -> None:
        state = self._serve({PARENT: TARGET})
        state.fail_patch = True
        env = self._env(CLOCK_ISO)
        running = self._start(self._write("remove.sh", self._addon("REMOVE")), env)
        self.assertEqual(running.wait(), 1, running.text())
        self.assertEqual(self._reason(running.text()), "panel_unavailable")
        path = Path(self.lock_dir) / f"vff-traffic-{PARENT}.lock"
        self.assertTrue(path.exists())
        released = subprocess.run(["flock", "-n", str(path), "true"], check=False)
        self.assertEqual(released.returncode, 0)
        self.assertEqual(state.users[f"us_{PARENT}"]["trafficLimitBytes"], TARGET)

    def test_killed_process_keeps_the_lock_until_the_panel_read_ends(self) -> None:
        state = self._serve({PARENT: TARGET})
        env = self._env(CLOCK_ISO)
        state.hold_user = f"us_{PARENT}"
        state.hold_armed = True
        running = self._start(self._write("remove.sh", self._addon("REMOVE")), env)
        self.assertTrue(state.blocked.wait(10), running.text())
        path = Path(self.lock_dir) / f"vff-traffic-{PARENT}.lock"
        os.kill(running.proc.pid, signal.SIGKILL)
        running.proc.wait(timeout=5)
        self.assertTrue(path.exists())
        self.assertTrue(self._lock_held())
        state.release.set()
        self._wait_until_lock_free()
        running.proc.stdout.close()
        running.proc.stderr.close()
        self.assertEqual(state.users[f"us_{PARENT}"]["trafficLimitBytes"], TARGET)

    def test_scheduled_remove_still_waits_for_the_reset(self) -> None:
        state = self._serve({PARENT: TARGET})
        state.users[f"us_{PARENT}"]["lastTrafficResetAt"] = "2026-11-01T00:20:00.000Z"
        env = self._env("2026-12-01T00:30:00Z")
        running = self._start(
            self._write("remove.sh", self._addon("REMOVE", expire="2026-12-01 03:20:00")),
            env,
        )
        self.assertEqual(running.wait(), 1, running.text())
        self.assertEqual(self._reason(running.text()), "reset_not_confirmed")
        self.assertEqual([item for item in state.snapshot() if item[0] == "patch"], [])
        self.assertEqual(state.users[f"us_{PARENT}"]["trafficLimitBytes"], TARGET)
        path = Path(self.lock_dir) / f"vff-traffic-{PARENT}.lock"
        self.assertTrue(path.exists())
        released = subprocess.run(["flock", "-n", str(path), "true"], check=False)
        self.assertEqual(released.returncode, 0)

    def test_unknown_paid_pack_does_not_change_the_limit(self) -> None:
        state = self._serve({PARENT: TARGET})
        self._arm_parent_history(state)
        state.history_withdraws.append(parent_withdraw(99009))
        env = self._env(CLOCK_ISO)
        running = self._start(self._write("activate.sh", self._parent_script("ACTIVATE")), env)
        self.assertEqual(running.wait(), 1, running.text())
        self.assertIn("addon history refresh failed", running.text())
        self.assertEqual([item for item in state.snapshot() if item[0] == "patch"], [])
        self.assertEqual(state.users[f"us_{PARENT}"]["trafficLimitBytes"], TARGET)

    def test_history_refresh_failure_does_not_change_the_limit(self) -> None:
        state = self._serve({PARENT: TARGET})
        self._arm_parent_history(state)
        state.history_status = 500
        env = self._env(CLOCK_ISO)
        running = self._start(self._write("prolongate.sh", self._parent_script("PROLONGATE")), env)
        self.assertEqual(running.wait(), 1, running.text())
        self.assertEqual([item for item in state.snapshot() if item[0] == "patch"], [])
        self.assertEqual(state.users[f"us_{PARENT}"]["trafficLimitBytes"], TARGET)

    def test_withdrawals_are_read_across_pages(self) -> None:
        state = self._serve({PARENT: BASE})
        state.users[f"us_{PARENT}"]["lastTrafficResetAt"] = "2026-11-01T00:20:00.000Z"
        first = parent_withdraw(99002)
        second = parent_withdraw()
        first["withdraw_id"] = 775502
        second["withdraw_id"] = 775501
        state.history_rows = [
            {"user_service_id": 99002, "service_id": 17, "status": "REMOVED", "expire": EARLY_EXPIRE},
            {"user_service_id": 99001, "service_id": 17, "status": "ACTIVE", "expire": "2026-12-01 03:20:00"},
        ]
        state.history_withdraws = [first, second]
        script = render_parent(
            event="ACTIVATE",
            rows=[
                _row(period="2026-10", status="REMOVED", service_id=99002, expire=EARLY_EXPIRE),
                _row(status="ACTIVE", expire="2026-12-01 03:20:00"),
            ],
            withdraws=[first, second],
            shm_tz="Europe/Moscow",
            api_url=self._base(),
            panel_url=self._base(),
            inject_mocks=False,
        )
        needle = 'date -u -d "$(<"${TRAFFIC_ADDON_CLOCK_FILE}")" +%s'
        script = script.replace(needle, 'date -u -d "$(<"${PARENT_CLOCK_FILE}")" +%s', 1)
        env = self._env(CLOCK_ISO)
        env["SHM_LIST_LIMIT"] = "1"
        running = self._start(self._write("pages.sh", script), env)
        self.assertEqual(running.wait(), 0, running.text())
        self.assertGreaterEqual(sum(1 for item in state.snapshot() if item[0] == "withdraw"), 2)
        self.assertEqual(state.users[f"us_{PARENT}"]["trafficLimitBytes"], TARGET)

    def _paid_parent(self, state: PanelState) -> None:
        state.users[f"us_{PARENT}"]["lastTrafficResetAt"] = "2026-11-01T00:20:00.000Z"
        state.history_rows = [{
            "user_service_id": 99001,
            "service_id": 17,
            "status": "ACTIVE",
            "expire": "2026-12-01 03:20:00",
        }]
        state.history_withdraws = [parent_withdraw()]

    def _activate_paid(self, name: str, state: PanelState) -> Running:
        env = self._env(CLOCK_ISO)
        env["SHM_LIST_LIMIT"] = "1"
        script = self._parent_script("ACTIVATE", status="ACTIVE", expire="2026-12-01 03:20:00")
        return self._start(self._write(name, script), env)

    def test_repeated_withdraw_page_does_not_change_the_limit(self) -> None:
        state = self._serve({PARENT: BASE})
        self._paid_parent(state)
        extra = parent_withdraw(99009)
        extra["withdraw_id"] = 775509
        state.history_withdraws.append(extra)
        state.repeat_withdraw_page = True
        running = self._activate_paid("repeat.sh", state)
        self.assertEqual(running.wait(), 1, running.text())
        self.assertIn("addon history refresh failed", running.text())
        self.assertEqual([item for item in state.snapshot() if item[0] == "patch"], [])
        self.assertEqual(state.users[f"us_{PARENT}"]["trafficLimitBytes"], BASE)

    def test_withdraw_total_must_stay_the_same_across_pages(self) -> None:
        state = self._serve({PARENT: BASE})
        self._paid_parent(state)
        extra = parent_withdraw(99009)
        extra["withdraw_id"] = 775509
        state.history_withdraws.append(extra)
        state.withdraw_items = [2, 3]
        running = self._activate_paid("shift.sh", state)
        self.assertEqual(running.wait(), 1, running.text())
        self.assertEqual([item for item in state.snapshot() if item[0] == "patch"], [])
        self.assertEqual(state.users[f"us_{PARENT}"]["trafficLimitBytes"], BASE)

    def test_withdraw_page_cap_does_not_change_the_limit(self) -> None:
        state = self._serve({PARENT: BASE})
        self._paid_parent(state)
        state.history_withdraws = []
        for number in range(21):
            row = parent_withdraw()
            row["withdraw_id"] = 880000 + number
            state.history_withdraws.append(row)
        running = self._activate_paid("cap.sh", state)
        self.assertEqual(running.wait(), 1, running.text())
        self.assertEqual([item for item in state.snapshot() if item[0] == "patch"], [])
        self.assertEqual(state.users[f"us_{PARENT}"]["trafficLimitBytes"], BASE)

    def test_withdraw_page_without_items_does_not_change_the_limit(self) -> None:
        state = self._serve({PARENT: BASE})
        self._paid_parent(state)
        state.omit_withdraw_items = True
        running = self._activate_paid("omit.sh", state)
        self.assertEqual(running.wait(), 1, running.text())
        self.assertEqual([item for item in state.snapshot() if item[0] == "patch"], [])
        self.assertEqual(state.users[f"us_{PARENT}"]["trafficLimitBytes"], BASE)

    def test_missing_expire_does_not_change_the_limit(self) -> None:
        state = self._serve({PARENT: BASE})
        self._paid_parent(state)
        del state.history_rows[0]["expire"]
        running = self._activate_paid("expire.sh", state)
        self.assertEqual(running.wait(), 1, running.text())
        self.assertEqual([item for item in state.snapshot() if item[0] == "patch"], [])
        self.assertEqual(state.users[f"us_{PARENT}"]["trafficLimitBytes"], BASE)

    def test_null_or_empty_expire_is_not_an_early_removal(self) -> None:
        for raw in (None, ""):
            state = self._serve({PARENT: BASE})
            self._paid_parent(state)
            state.history_rows[0]["expire"] = raw
            running = self._activate_paid(f"blank-{raw!r}.sh", state)
            self.assertEqual(running.wait(), 0, running.text())
            self.assertEqual(state.users[f"us_{PARENT}"]["trafficLimitBytes"], TARGET)

    def test_malformed_withdrawal_is_not_skipped(self) -> None:
        state = self._serve({PARENT: BASE})
        self._paid_parent(state)
        bad = parent_withdraw(99009)
        bad["withdraw_id"] = 775509
        bad["total"] = "150.00 RUB"
        state.history_withdraws.append(bad)
        running = self._activate_paid("bad-money.sh", state)
        self.assertEqual(running.wait(), 1, running.text())
        self.assertEqual([item for item in state.snapshot() if item[0] == "patch"], [])
        self.assertEqual(state.users[f"us_{PARENT}"]["trafficLimitBytes"], BASE)
