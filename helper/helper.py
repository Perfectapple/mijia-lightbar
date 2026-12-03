#!/usr/bin/env python3
"""Lightbar helper: a child process of Lightbar.app.

Speaks line-delimited JSON on stdin/stdout and talks to the Xiaomi cloud through
mijiaAPI (https://github.com/Do1e/mijia-api). It only lives while the app runs.

Requests   {"id": 1, "cmd": "state", "did": "..."}
Responses  {"id": 1, "ok": true, "data": {...}}
           {"id": 1, "ok": false, "error": "...", "auth": false}
Events     {"event": "qr", "url": "..."}            login QR content
           {"event": "login", "ok": true}           login finished
"""
import json
import os
import queue
import sys
import threading
import time
from pathlib import Path

MOCK = "--mock" in sys.argv

AUTH_PATH = Path.home() / "Library" / "Application Support" / "Lightbar" / "auth.json"

# siid / piid of xiaomi.light.bar2 (https://home.miot-spec.com/spec/xiaomi.light.bar2)
PROPS = {
    "on": (2, 1),
    "brightness": (2, 2),
    "ct": (2, 3),
    "mode": (2, 4),
    "delay": (3, 1),
    "delayTime": (3, 2),
    "delayRemain": (3, 3),
}
BASIC = ("on", "brightness", "ct")
BAR2 = "xiaomi.light.bar2"

_out_lock = threading.Lock()


def emit(obj):
    with _out_lock:
        sys.stdout.write(json.dumps(obj, ensure_ascii=False) + "\n")
        sys.stdout.flush()


class AuthRequired(Exception):
    pass


# ----------------------------------------------------------------------------
# Real backend
# ----------------------------------------------------------------------------
class Cloud:
    def __init__(self):
        import requests
        from mijiaAPI import mijiaAPI
        from mijiaAPI.errors import LoginError

        self.LoginError = LoginError
        self.RequestException = requests.RequestException
        # mijiaAPI sends requests without a timeout; never let the app hang.
        _orig = requests.Session.request

        def _request(sess, method, url, **kw):
            kw.setdefault("timeout", 12)
            return _orig(sess, method, url, **kw)

        requests.Session.request = _request
        _orig_get = requests.get

        def _get(url, **kw):
            kw.setdefault("timeout", 12)
            return _orig_get(url, **kw)

        requests.get = _get

        AUTH_PATH.parent.mkdir(parents=True, exist_ok=True)
        try:
            self.api = mijiaAPI(str(AUTH_PATH))
        except Exception:
            # unreadable / incomplete auth file: start clean
            try:
                AUTH_PATH.rename(AUTH_PATH.with_suffix(".bad"))
            except OSError:
                pass
            self.api = mijiaAPI(str(AUTH_PATH))
        self._login_thread = None
        self._login_cancel = threading.Event()

    def _secure_auth(self):
        try:
            os.chmod(AUTH_PATH, 0o600)
        except OSError:
            pass

    def signed_in(self):
        if not self.api.auth_data or "serviceToken" not in self.api.auth_data:
            return False
        try:
            self.api._refresh_token()
            self._secure_auth()
            return True
        except self.LoginError:
            return False

    def _call(self, fn, *a):
        if not self.api.auth_data or "serviceToken" not in self.api.auth_data:
            raise AuthRequired()
        # A call that succeeds proves the token is valid, so skip mijiaAPI's separate validity
        # probe (an extra 1-3 s round trip every minute) and only fall back to it when a call fails.
        self.api._available_cache = True
        self.api._available_cache_time = int(time.time())
        try:
            return fn(*a)
        except self.LoginError:
            raise AuthRequired()
        except self.RequestException:
            raise
        except Exception:
            self.api._available_cache = None
            self.api._available_cache_time = 0
            try:
                result = fn(*a)
                self._secure_auth()
                return result
            except self.LoginError:
                raise AuthRequired()

    def devices(self):
        devs = self._call(self.api.get_devices_list)
        try:
            devs += self._call(self.api.get_shared_devices_list)
        except AuthRequired:
            raise
        except Exception:
            pass
        out, seen = [], set()
        for d in devs:
            model = d.get("model", "")
            did = str(d.get("did", ""))
            if ".light." not in model or did in seen:
                continue
            seen.add(did)
            out.append({
                "did": did,
                "name": d.get("name", model),
                "model": model,
                "online": bool(d.get("isOnline", True)),
                "mac": d.get("mac", ""),
                "ssid": d.get("ssid", ""),
            })
        out.sort(key=lambda d: (d["model"] != BAR2, d["name"]))
        return out

    def state(self, did, model):
        keys = list(PROPS) if model == BAR2 else list(BASIC)
        params = [{"did": did, "siid": PROPS[k][0], "piid": PROPS[k][1]} for k in keys]
        ret = self._call(self.api.get_devices_prop, params)
        st, errs = {}, {}
        for r in ret:
            for k in keys:
                if (r.get("siid"), r.get("piid")) == PROPS[k]:
                    if r.get("code", 0) == 0 and "value" in r:
                        st[k] = r["value"]
                    else:
                        errs[k] = r.get("code")
        if not st and errs:
            code = next(iter(errs.values()))
            from mijiaAPI.errors import ERROR_CODE
            raise RuntimeError(ERROR_CODE.get(str(code), f"读取失败 ({code})"))
        return st

    def set(self, did, values):
        # values is an ordered list of [name, value] pairs
        params = [{"did": did, "siid": PROPS[k][0], "piid": PROPS[k][1], "value": v}
                  for k, v in values]
        if os.environ.get("LIGHTBAR_DEBUG"):
            print(f"[set {time.strftime('%H:%M:%S')}] {values}", file=sys.stderr, flush=True)
        ret = self._call(self.api.set_devices_prop, params)
        if isinstance(ret, dict):
            ret = [ret]
        bad = [r for r in ret if r.get("code", 0) not in (0, 1)]
        if bad:
            raise RuntimeError(bad[0].get("message") or f"设置失败 ({bad[0].get('code')})")
        return True

    def toggle(self, did):
        ret = self._call(self.api.run_action, {"did": did, "siid": 2, "aiid": 1})
        if ret.get("code", 0) not in (0, 1):
            raise RuntimeError(ret.get("message") or "切换失败")
        return True

    # -- login ---------------------------------------------------------------
    def login(self):
        if self._login_thread and self._login_thread.is_alive():
            return
        self._login_cancel.clear()
        self._login_thread = threading.Thread(target=self._login_loop, daemon=True)
        self._login_thread.start()

    def cancel_login(self):
        self._login_cancel.set()

    def _login_loop(self):
        # A QR is valid for ~2 minutes; keep issuing new ones until scanned.
        for _ in range(8):
            if self._login_cancel.is_set():
                return
            try:
                data = self.api._get_qr_login_data()
                if data.get("refreshed"):
                    self._secure_auth()
                    emit({"event": "login", "ok": True})
                    return
                emit({"event": "qr", "url": data["loginUrl"]})
                self.api._complete_qr_login(data)
                self._secure_auth()
                emit({"event": "login", "ok": True})
                return
            except self.LoginError as e:
                if "超时" in str(e):
                    continue
                emit({"event": "login", "ok": False, "error": str(e)})
                return
            except Exception as e:  # network etc.
                emit({"event": "login", "ok": False, "error": f"{type(e).__name__}: {e}"})
                return
        emit({"event": "login", "ok": False, "error": "二维码已过期，请重试"})

    def logout(self):
        self.cancel_login()
        self.api.auth_data = {}
        try:
            AUTH_PATH.unlink()
        except OSError:
            pass
        return True


# ----------------------------------------------------------------------------
# Mock backend (UI tests, no network)
# ----------------------------------------------------------------------------
class Mock:
    def __init__(self):
        self.auth = "--mock-signed-out" not in sys.argv
        self.st = {"on": True, "brightness": 62, "ct": 4300, "mode": 1,
                   "delay": False, "delayTime": 30, "delayRemain": 0}

    def signed_in(self):
        return self.auth

    def devices(self):
        if not self.auth:
            raise AuthRequired()
        return [{"did": "mock-1", "name": "米家显示器挂灯2", "model": BAR2, "online": True}]

    def state(self, did, model):
        return dict(self.st)

    def set(self, did, values):
        time.sleep(0.15)
        values = dict(values)
        self.st.update(values)
        # The real lamp drops its mode to 0 whenever brightness/ct are overwritten,
        # even when a mode is set in the same request.
        if "brightness" in values or "ct" in values:
            self.st["mode"] = 0
        return True

    def toggle(self, did):
        self.st["on"] = not self.st["on"]
        return True

    def login(self):
        emit({"event": "qr", "url": "https://account.xiaomi.com/mock-login?ticket=lightbar-demo"})

    def cancel_login(self):
        pass

    def logout(self):
        self.auth = False
        return True


def main():
    try:
        backend = Mock() if MOCK else Cloud()
    except Exception as e:
        emit({"event": "fatal", "error": f"{type(e).__name__}: {e}"})
        return 1

    jobs = queue.Queue()

    def worker():
        while True:
            req = jobs.get()
            rid, cmd = req.get("id"), req.get("cmd")
            try:
                if cmd == "status":
                    data = {"signedIn": backend.signed_in()}
                elif cmd == "devices":
                    data = backend.devices()
                elif cmd == "state":
                    data = backend.state(req["did"], req.get("model", BAR2))
                elif cmd == "set":
                    data = backend.set(req["did"], req["values"])
                elif cmd == "toggle":
                    data = backend.toggle(req["did"])
                elif cmd == "logout":
                    data = backend.logout()
                else:
                    raise RuntimeError(f"unknown cmd {cmd}")
                emit({"id": rid, "ok": True, "data": data})
            except AuthRequired:
                emit({"id": rid, "ok": False, "auth": False, "error": "需要登录"})
            except Exception as e:
                msg = str(e)
                if "ConnectionError" in type(e).__name__ or "Timeout" in type(e).__name__:
                    msg = "网络连接失败"
                emit({"id": rid, "ok": False, "error": msg})

    threading.Thread(target=worker, daemon=True).start()
    emit({"event": "ready", "mock": MOCK})

    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        try:
            req = json.loads(line)
        except ValueError:
            continue
        cmd = req.get("cmd")
        if cmd == "login":
            backend.login()
        elif cmd == "cancelLogin":
            backend.cancel_login()
        elif cmd == "quit":
            break
        else:
            jobs.put(req)
    return 0


if __name__ == "__main__":
    sys.exit(main())
