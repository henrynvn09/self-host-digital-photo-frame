#!/usr/bin/env python3
"""Lightweight API_KEY-protected HTTP hook for Raspberry Pi Monitor & PIR control."""

import hashlib
import hmac
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
import os
import signal
import subprocess
import sys
import time

VCGENCMD = "/usr/bin/vcgencmd"
AUTH_WINDOW_SEC = 15 * 60
MAX_AUTH_FAILURES = 5
LOCKOUT_SEC = 15 * 60
RATE_WINDOW_SEC = 60
MAX_REQUESTS_PER_WINDOW = 30
MAX_TRACKED_IPS = 1024


def script_dir() -> str:
    return os.path.dirname(os.path.abspath(__file__))


def state_paths() -> tuple[str, str]:
    uid = os.getuid()
    return (
        f"/tmp/photoframe-override-{uid}.env",
        f"/tmp/photoframe-daemon-{uid}.pid",
    )


def load_client_config() -> dict:
    cfg = {
        "CONTROL_PORT": 8037,
        "CONTROL_BIND": "0.0.0.0",
        "API_KEY": os.environ.get("API_KEY", ""),
    }
    cfg_path = os.path.join(script_dir(), "config.conf")
    if os.path.exists(cfg_path):
        with open(cfg_path, "r", encoding="utf-8") as fh:
            for raw_line in fh:
                line = raw_line.strip()
                if not line or line.startswith("#") or "=" not in line:
                    continue
                k, v = line.split("=", 1)
                key = k.strip()
                val = v.strip().strip('"').strip("'")
                if key == "CONTROL_PORT" and val.isdigit():
                    port = int(val)
                    if 1 <= port <= 65535:
                        cfg["CONTROL_PORT"] = port
                elif key == "CONTROL_BIND" and val:
                    cfg["CONTROL_BIND"] = val
                elif key == "API_KEY" and val:
                    cfg["API_KEY"] = val
    return cfg


def read_overrides() -> dict:
    override_file, _ = state_paths()
    data = {"MONITOR_OVERRIDE": "auto", "PIR_OVERRIDE": "auto"}
    if os.path.exists(override_file):
        try:
            with open(override_file, "r", encoding="utf-8") as fh:
                for raw in fh:
                    line = raw.strip()
                    if "=" in line and not line.startswith("#"):
                        k, v = line.split("=", 1)
                        k = k.strip()
                        v = v.strip().lower()
                        if k in data and v in ("auto", "on", "off"):
                            data[k] = v
        except OSError:
            pass
    return data


def write_overrides(monitor_override: str, pir_override: str) -> None:
    override_file, _ = state_paths()
    tmp_path = f"{override_file}.tmp.{os.getpid()}"
    content = f"MONITOR_OVERRIDE={monitor_override}\nPIR_OVERRIDE={pir_override}\n"
    fd = os.open(tmp_path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        fh.write(content)
    os.replace(tmp_path, override_file)


def signal_daemon() -> None:
    _, pid_file = state_paths()
    if not os.path.exists(pid_file):
        return
    try:
        with open(pid_file, "r", encoding="utf-8") as fh:
            pid = int(fh.read().strip())
        if pid > 1:
            os.kill(pid, signal.SIGUSR1)
    except (OSError, ValueError):
        pass


def is_monitor_on() -> bool:
    display = os.environ.get("DISPLAY", ":0")
    try:
        res = subprocess.run(
            ["xset", "-display", display, "q"],
            capture_output=True,
            text=True,
            timeout=3,
            check=True,
        )
        if "Monitor is Off" in res.stdout or "Monitor is Standby" in res.stdout or "Monitor is Suspend" in res.stdout:
            return False
        if "Monitor is On" in res.stdout:
            return True
    except Exception:
        pass
    try:
        res = subprocess.run(
            [VCGENCMD, "display_power"],
            capture_output=True,
            text=True,
            timeout=3,
            check=True,
        )
        if "display_power=0" in res.stdout:
            return False
        if "display_power=1" in res.stdout:
            return True
    except Exception:
        pass
    return False


def set_display_power_immediate(turn_on: bool) -> None:
    display = os.environ.get("DISPLAY", ":0")
    mode = "on" if turn_on else "off"
    try:
        subprocess.run(
            ["xset", "-display", display, "dpms", "force", mode],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            timeout=3,
            check=False,
        )
    except Exception:
        pass
    try:
        subprocess.run(
            [VCGENCMD, "display_power", "1" if turn_on else "0"],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            timeout=3,
            check=False,
        )
    except Exception:
        pass


def is_pir_running() -> bool:
    try:
        res = subprocess.run(
            ["pgrep", "-f", os.path.join(script_dir(), "pir.py")],
            capture_output=True,
            text=True,
            timeout=2,
            check=False,
        )
        return res.returncode == 0 and bool(res.stdout.strip())
    except Exception:
        return False


def verify_key(provided: str, expected: str) -> bool:
    if not expected:
        return False
    h1 = hashlib.sha256((provided or "").encode("utf-8")).digest()
    h2 = hashlib.sha256(expected.encode("utf-8")).digest()
    return hmac.compare_digest(h1, h2)


class RateLimiter:
    def __init__(self) -> None:
        self.auth_failures: dict[str, list[float]] = {}
        self.lockouts: dict[str, float] = {}
        self.requests: dict[str, list[float]] = {}

    def _trim(self, store: dict) -> None:
        while len(store) > MAX_TRACKED_IPS:
            oldest = next(iter(store))
            store.pop(oldest, None)

    def check_lockout(self, ip: str, now: float) -> int:
        until = self.lockouts.get(ip, 0.0)
        if until > now:
            return max(1, int(until - now + 0.999))
        if ip in self.lockouts:
            self.lockouts.pop(ip, None)
        return 0

    def record_auth_failure(self, ip: str, now: float) -> int:
        arr = [t for t in self.auth_failures.get(ip, []) if now - t < AUTH_WINDOW_SEC]
        arr.append(now)
        self.auth_failures[ip] = arr
        self._trim(self.auth_failures)
        if len(arr) >= MAX_AUTH_FAILURES:
            self.lockouts[ip] = now + LOCKOUT_SEC
            self._trim(self.lockouts)
            return LOCKOUT_SEC
        return 0

    def clear_auth_failure(self, ip: str) -> None:
        self.auth_failures.pop(ip, None)

    def check_rate(self, ip: str, now: float) -> int:
        if ip in ("127.0.0.1", "::1"):
            return 0
        arr = [t for t in self.requests.get(ip, []) if now - t < RATE_WINDOW_SEC]
        arr.append(now)
        self.requests[ip] = arr
        self._trim(self.requests)
        if len(arr) > MAX_REQUESTS_PER_WINDOW:
            retry = RATE_WINDOW_SEC - (now - arr[0])
            return max(1, int(retry + 0.999))
        return 0


def build_status_payload() -> dict:
    ov = read_overrides()
    mon_ov = ov["MONITOR_OVERRIDE"]
    pir_ov = ov["PIR_OVERRIDE"]

    if mon_ov == "on":
        mon_on = True
    elif mon_ov == "off":
        mon_on = False
    else:
        mon_on = is_monitor_on()

    if pir_ov == "on":
        pir_en = True
    elif pir_ov == "off":
        pir_en = False
    else:
        pir_en = is_pir_running() or mon_ov != "off"

    return {
        "monitorOn": mon_on,
        "monitorOverride": mon_ov,
        "pirEnabled": pir_en,
        "pirOverride": pir_ov,
    }


def make_handler(limiter: RateLimiter):
    class ControlHandler(BaseHTTPRequestHandler):
        def log_message(self, _format: str, *_args) -> None:
            return

        def _client_ip(self) -> str:
            ip = self.client_address[0] if self.client_address else "unknown"
            return ip[7:] if ip.startswith("::ffff:") else ip

        def _send_json(self, code: int, payload: dict, retry_after: int = 0) -> None:
            body = json.dumps(payload).encode("utf-8")
            self.send_response(code)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-store")
            if retry_after > 0:
                self.send_header("Retry-After", str(retry_after))
            self.end_headers()
            self.wfile.write(body)

        def _authorize(self) -> bool:
            now = time.monotonic()
            ip = self._client_ip()
            locked = limiter.check_lockout(ip, now)
            if locked > 0:
                self._send_json(429, {"error": "Too many failed attempts"}, retry_after=locked)
                return False

            cfg = load_client_config()
            expected = cfg["API_KEY"]
            if not expected:
                self._send_json(503, {"error": "API_KEY not configured on Pi"})
                return False

            provided = self.headers.get("x-api-key", "")
            if not verify_key(provided, expected):
                newly_locked = limiter.record_auth_failure(ip, now)
                if newly_locked > 0:
                    self._send_json(429, {"error": "Locked out after failed attempts"}, retry_after=newly_locked)
                else:
                    self._send_json(401, {"error": "Invalid API key"})
                return False

            limiter.clear_auth_failure(ip)
            rate_wait = limiter.check_rate(ip, now)
            if rate_wait > 0:
                self._send_json(429, {"error": "Rate limit exceeded"}, retry_after=rate_wait)
                return False
            return True

        def do_GET(self) -> None:
            if not self._authorize():
                return
            if self.path.split("?", 1)[0] == "/control/status":
                self._send_json(200, build_status_payload())
                return
            self._send_json(404, {"error": "Not found"})

        def do_POST(self) -> None:
            if not self._authorize():
                return
            route = self.path.split("?", 1)[0]
            ov = read_overrides()

            if route == "/control/monitor/toggle":
                currently_on = is_monitor_on() if ov["MONITOR_OVERRIDE"] == "auto" else (ov["MONITOR_OVERRIDE"] == "on")
                next_on = not currently_on
                new_mon = "on" if next_on else "off"
                write_overrides(new_mon, ov["PIR_OVERRIDE"])
                set_display_power_immediate(next_on)
                signal_daemon()
                payload = build_status_payload()
                payload["monitorOn"] = next_on
                payload["message"] = "🟢 Monitor forced ON (resets at next schedule)" if next_on else "⚫ Monitor forced OFF (resets at next schedule)"
                self._send_json(200, payload)
                return

            if route == "/control/pir/toggle":
                currently_pir = is_pir_running() if ov["PIR_OVERRIDE"] == "auto" else (ov["PIR_OVERRIDE"] == "on")
                next_pir = not currently_pir
                new_pir = "on" if next_pir else "off"
                write_overrides(ov["MONITOR_OVERRIDE"], new_pir)
                if not next_pir and is_monitor_on():
                    set_display_power_immediate(True)
                signal_daemon()
                payload = build_status_payload()
                payload["pirEnabled"] = next_pir
                payload["message"] = "🟢 PIR motion sleep ENABLED" if next_pir else "⚪ PIR motion sleep DISABLED (screen stays awake)"
                self._send_json(200, payload)
                return

            if route == "/control/reset":
                write_overrides("auto", "auto")
                signal_daemon()
                time.sleep(0.15)
                payload = build_status_payload()
                payload["message"] = "🔄 Reset Monitor & PIR to automatic schedule"
                self._send_json(200, payload)
                return

            if route == "/control/update":
                updater = os.path.join(script_dir(), "update-client.sh")
                if not os.path.exists(updater):
                    self._send_json(404, {"error": "update-client.sh not found on Pi"})
                    return
                # Run outside digitalframe.service cgroup via systemd-run when available
                # so restarting digitalframe.service does not terminate the updater mid-flight.
                if os.path.exists("/usr/bin/systemd-run") or os.path.exists("/bin/systemd-run"):
                    cmd = ["sudo", "-n", "systemd-run", "--collect", "/bin/bash", updater]
                else:
                    cmd = ["/bin/bash", updater]
                with open("/tmp/photoframe-client-update.log", "ab") as log_fh:
                    subprocess.Popen(
                        cmd,
                        stdout=log_fh,
                        stderr=subprocess.STDOUT,
                        start_new_session=True,
                    )
                self._send_json(200, {
                    "ok": True,
                    "message": "⬆️ Pulling latest code & restarting Pi viewer...",
                })
                return

            self._send_json(404, {"error": "Not found"})

    return ControlHandler


def main() -> int:
    cfg = load_client_config()
    if not cfg["API_KEY"]:
        print("[control] API_KEY is empty in config.conf — remote control listener disabled.", flush=True)
        return 0

    port = cfg["CONTROL_PORT"]
    bind = cfg["CONTROL_BIND"]
    server = HTTPServer((bind, port), make_handler(RateLimiter()))

    def handle_stop(_sig, _frame):
        raise SystemExit(0)

    signal.signal(signal.SIGTERM, handle_stop)
    signal.signal(signal.SIGINT, handle_stop)
    print(f"[control] Listening on {bind}:{port} (API_KEY auth + rate-limit active)", flush=True)
    try:
        server.serve_forever()
    finally:
        server.server_close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
