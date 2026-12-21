#!/usr/bin/env python3
"""herdr-notify: push notifications for Herdr for iOS, sent from your box.

Follows `hc events` and sends an Apple push to every registered phone when an
agent starts needing you (blocked) or finishes a turn. It talks to Apple
directly over HTTP/2 (curl); nothing goes through a third-party relay.

Files (all under ~/.config/herdr-ios):
  apns.json      {"key_id", "team_id", "bundle_id", "key_path"}  (the app writes it)
  AuthKey.p8     your APNs auth key (chmod 600)
  devices/*.json {"token", "env": "sandbox"|"production", "name"}  (one per phone)
  notify.json    optional: {"on": ["blocked", "done"], "subagents": false}

Usage: herdr-notify.py            run (as a launchd agent or systemd user service)
       herdr-notify.py --test     send a test notification to every phone
"""
import base64, glob, json, os, re, shutil, subprocess, sys, threading, time

HOME = os.path.expanduser("~")
DIR = os.path.join(HOME, ".config", "herdr-ios")
HC = next((p for p in [os.path.join(HOME, ".local/bin/hc"), "/usr/local/bin/hc", "/usr/bin/hc"] if os.path.exists(p)), "hc")
BUSY = {"working", "blocked"}


def log(*a):
    print(time.strftime("%H:%M:%S"), *a, flush=True)


# What Apple's refusals mean, in words someone can act on.
HINTS = {
    "BadEnvironmentKeyInToken": "the APNs key isn't allowed for this environment. This build of the app gets {env} "
                                "tokens, so the key must be created with Environment set to \"Sandbox & Production\" "
                                "(or {env}) at developer.apple.com, Keys",
    "InvalidProviderToken": "Apple rejected the key: check the Key ID and Team ID, and that the .p8 is the one for that Key ID",
    "BadDeviceToken": "the device's push token doesn't match the environment; open Herdr on the device while connected to register it again",
    "Unregistered": "that device no longer has Herdr installed, or notifications were reset; open Herdr on it to register again",
    "DeviceTokenNotForTopic": "the bundle ID in apns.json isn't the app's bundle ID",
    "TopicDisallowed": "the APNs key isn't allowed to send to this app's bundle ID",
}


def load(path, default):
    try:
        with open(path) as f:
            return json.load(f)
    except Exception:
        return default


# ---------------------------------------------------------------- APNs

def b64url(b):
    return base64.urlsafe_b64encode(b).rstrip(b"=").decode()


def der_to_raw(sig):
    """ECDSA DER signature -> raw r||s (64 bytes) as JWT ES256 wants."""
    i = 2 + (1 if sig[1] & 0x80 else 0)  # skip SEQUENCE header
    rl = sig[i + 1]; r = sig[i + 2:i + 2 + rl]; i += 2 + rl
    sl = sig[i + 1]; s = sig[i + 2:i + 2 + sl]
    return r.lstrip(b"\0").rjust(32, b"\0") + s.lstrip(b"\0").rjust(32, b"\0")


class APNs:
    def __init__(self):
        self.cfg = load(os.path.join(DIR, "apns.json"), None)
        self.jwt, self.jwt_at = None, 0

    def ready(self):
        return bool(self.cfg and all(self.cfg.get(k) for k in ("key_id", "team_id", "bundle_id")))

    def token(self):
        if self.jwt and time.time() - self.jwt_at < 50 * 60:
            return self.jwt
        key_path = os.path.expanduser(self.cfg.get("key_path") or os.path.join(DIR, "AuthKey.p8"))
        head = b64url(json.dumps({"alg": "ES256", "kid": self.cfg["key_id"]}).encode())
        body = b64url(json.dumps({"iss": self.cfg["team_id"], "iat": int(time.time())}).encode())
        msg = f"{head}.{body}".encode()
        try:
            from cryptography.hazmat.primitives import hashes, serialization
            from cryptography.hazmat.primitives.asymmetric import ec
            with open(key_path, "rb") as f:
                key = serialization.load_pem_private_key(f.read(), password=None)
            der = key.sign(msg, ec.ECDSA(hashes.SHA256()))
        except ImportError:
            der = subprocess.run(["openssl", "dgst", "-sha256", "-sign", key_path], input=msg,
                                 capture_output=True, check=True).stdout
        self.jwt, self.jwt_at = f"{head}.{body}.{b64url(der_to_raw(der))}", time.time()
        return self.jwt

    def send(self, payload, collapse=None, thread=None, only=None):
        """Push to every registered device, or just the one whose id is `only`.
        Returns (sent, problems)."""
        paths = sorted(glob.glob(os.path.join(DIR, "devices", "*.json")))
        if only:
            paths = [p for p in paths if os.path.basename(p) == only + ".json"]
            if not paths:
                log(f"device {only[:8]} is not registered here; nothing sent")
                return 0, []
        devices = [load(p, {}) for p in paths]
        devices = [d for d in devices if d.get("token")]
        if not devices:
            log("no phones registered yet (open Herdr on the phone while connected)")
            return 0, ["no device is registered on this machine yet: open Herdr on the device while connected"]
        if not shutil.which("curl"):
            log("curl is not installed; pushes need it")
            return 0, ["curl is not installed on this machine (on Ubuntu or Debian: sudo apt install curl)"]
        sent, problems = 0, []
        for d in devices:
            host = "api.sandbox.push.apple.com" if d.get("env") != "production" else "api.push.apple.com"
            cmd = ["curl", "-sS", "--http2", "-o", "-", "-w", "\n%{http_code}", "--max-time", "15",
                   "-H", f"authorization: bearer {self.token()}",
                   "-H", f"apns-topic: {self.cfg['bundle_id']}",
                   "-H", "apns-push-type: alert",
                   "-H", f"apns-priority: 10",
                   "--data-binary", "@-", f"https://{host}/3/device/{d['token']}"]
            if collapse:
                cmd[1:1] = ["-H", f"apns-collapse-id: {collapse[:64]}"]
            r = subprocess.run(cmd, input=json.dumps(payload).encode(), capture_output=True)
            out = r.stdout.decode(errors="replace").strip().rsplit("\n", 1)
            code = out[-1] if out else "?"
            if code == "200":
                sent += 1
                continue
            name = d.get("name") or d["token"][:8]
            detail = out[0] if len(out) > 1 else r.stderr.decode(errors="replace")[:200].strip()
            log(f"push to {name} failed: {code} {detail}")
            reason = load_reason(detail)
            env = "Production" if d.get("env") == "production" else "Sandbox"
            problems.append(f"{name}: " + (HINTS[reason].format(env=env) if reason in HINTS else f"{code} {detail}"))
        return sent, problems


DESK = os.path.join(DIR, "at-desk")


def mac_active(limit=120):
    """Someone used this Mac's keyboard or mouse in the last `limit` seconds
    while the Herdr desktop app is open: they can see their agents there."""
    if sys.platform != "darwin":
        return False
    try:
        out = subprocess.run(["ioreg", "-c", "IOHIDSystem"], capture_output=True, text=True, timeout=5).stdout
        m = re.search(r'"HIDIdleTime" = (\d+)', out)
        if not m or int(m.group(1)) / 1e9 > limit:
            return False
        return subprocess.run(["pgrep", "-qx", "Herdr"], timeout=5).returncode == 0
    except Exception:
        return False


def desktop_show(addr, path):
    """Opens a shown file in the Herdr desktop app's viewer mod (a tab), when
    the person is at this Mac. True when the app took it."""
    app = os.path.join(HOME, ".local/bin/herdr-app")
    if not (mac_active() and os.path.exists(app)
            and os.path.exists(os.path.join(HOME, ".config/herdr-app/mods/viewer/main.js"))):
        return False
    machine = addr.split("/", 1)[0] if "/" in addr else None
    args = {"name": os.path.basename(path), "mod": "viewer", "props": {"path": path, "machine": machine, "line": None}}
    try:
        # The tab goes in the space the agent's terminal is in, not the one in
        # front. When that is another space the person is left where they are.
        spaces = json.loads(subprocess.run([app, "ls"], capture_output=True, timeout=10).stdout or b"{}").get("spaces") or []
        for space in spaces:
            for tab in space.get("tabs") or []:
                for t in tab.get("terminals") or []:
                    if addr == t.get("terminal") or addr in (t.get("sub_agents") or []) or any(
                            isinstance(c, dict) and c.get("terminal") == addr for c in t.get("sub_agents") or []):
                        args["space"] = space.get("id")
                        if not space.get("active"):
                            args["focus"] = False
    except Exception:
        pass
    try:
        r = subprocess.run([app, "do", "tab.new", json.dumps(args)], capture_output=True, timeout=15)
        return r.returncode == 0
    except Exception:
        return False


def banner(title, subtitle, body):
    """A macOS notification for an alert held back from the phone, when the
    Herdr window is not the one in front (in front, its own toast is enough).
    Turn off with {"desk_banner": false} once the desktop app posts its own."""
    if sys.platform != "darwin":
        return
    # The desktop app posts its own once Settings > Alerts is set to system
    # notifications, and a click on those goes to the agent. Don't double them.
    app = load(os.path.join(HOME, ".config", "herdr-app", "settings.json"), {})
    if isinstance(app, dict) and app.get("notifications") == "system":
        return
    try:
        front = subprocess.run("lsappinfo info -only name \"$(lsappinfo front)\"", shell=True,
                               capture_output=True, text=True, timeout=5).stdout
        if '"Herdr"' in front:
            return
        script = ('on run argv\n display notification (item 3 of argv) with title (item 1 of argv) '
                  'subtitle (item 2 of argv)\nend run')
        # Lead with the app's name: the alert's own title is the agent's name, which says nothing about where it came from.
        subprocess.run(["osascript", "-e", script, "Herdr" + (f" · {subtitle}" if subtitle else ""), title, body or ""],
                       capture_output=True, timeout=10)
    except Exception:
        pass


def at_desk(cfg):
    """No pushes while the person is at a desktop Herdr. On that Mac this is
    checked directly; other machines are told by its heartbeat (see below).
    Turn off with {"quiet_at_desk": false} in notify.json."""
    if cfg.get("quiet_at_desk", True) is False:
        return False
    if mac_active():
        return True
    try:
        return time.time() - os.path.getmtime(DESK) < 240
    except OSError:
        return False


def heartbeat():
    """On a Mac in use, tell the machines its core is connected to that the
    person is at the desk, so their notifiers stay quiet too."""
    mark = 'mkdir -p "$HOME/.config/herdr-ios" && touch "$HOME/.config/herdr-ios/at-desk"'
    while True:
        try:
            if mac_active():
                out = subprocess.run([HC, "ls", "--json"], capture_output=True, timeout=10).stdout
                for m in json.loads(out or b"{}").get("machines") or []:
                    if m.get("state") == "connected" and m.get("name"):
                        subprocess.run([HC, "exec", "--on", m["name"], "sh", "-c", mark], capture_output=True, timeout=20)
        except Exception:
            pass
        time.sleep(90)


def load_reason(text):
    try:
        return json.loads(text).get("reason", "")
    except Exception:
        return ""


# ---------------------------------------------------------------- herdr

def label(rec):
    """("Tab name", "space") from herdr's `where` label, else the title."""
    where = (rec.get("labels") or {}).get("where") or ""
    if " / " in where:
        space, tab = where.split(" / ", 1)
        if not tab.isdigit():
            return tab, space
        return (rec.get("title") or tab), space
    return (rec.get("title") or rec.get("address") or "Agent"), None


def dialog(address):
    """The question and options an agent's screen shows while it waits."""
    try:
        screen = subprocess.run([HC, "read", address, "--lines", "0"], capture_output=True, timeout=8).stdout.decode(errors="replace")
    except Exception:
        return None
    lines = [l.strip().strip("│┃|").strip() for l in screen.splitlines()]
    opts, first = [], -1
    for i in range(len(lines) - 1, -1, -1):
        m = re.match(r"^(?:[❯›>]\s*)?(\d)[.)]\s+(.+)$", lines[i])
        if m:
            opts.insert(0, m.group(2)); first = i
        elif opts and lines[i]:
            break
    if not opts:
        return None
    q = []
    i = first - 1
    while i >= 0 and len(q) < 3:
        l = lines[i]
        if not l or set(l) <= set("─━═-╭╮╰╯"):
            if q:
                break
        else:
            q.insert(0, l)
        i -= 1
    return " ".join(q), opts


class Watcher:
    def __init__(self, apns, cfg):
        self.apns, self.cfg = apns, cfg
        self.recs = {}
        self.core = None

    def snapshot(self, terminals):
        self.recs = {t["address"]: t for t in terminals if t.get("address")}

    def word(self, rec):
        return ((rec or {}).get("status") or {}).get("state")

    def apply(self, ev):
        addr, typ, data = ev.get("terminal"), ev.get("type"), ev.get("data") or {}
        if typ in ("created", "restarted") and isinstance(data, dict) and data.get("address"):
            self.recs[data["address"]] = data
            return
        rec = self.recs.get(addr)
        if typ == "removed":
            self.recs.pop(addr, None); return
        if rec is None:
            return
        if typ == "status":
            before = self.word(rec)
            rec["status"] = data.get("status")
            self.changed(rec, before, self.word(rec))
        elif typ == "title":
            rec["title"] = data.get("title", rec.get("title"))
        elif typ == "labels":
            before = (rec.get("labels") or {}).get("herdr.show")
            rec["labels"] = data.get("labels") or (data.get("record") or {}).get("labels") or rec.get("labels")
            now = (rec.get("labels") or {}).get("herdr.show")
            if now and now != before:
                self.shown(rec, now)
        elif typ in ("finished", "lost"):
            rec["state"] = "finished" if typ == "finished" else rec.get("state")

    def changed(self, rec, before, now):
        if before == now or rec.get("state") != "live":
            return
        if rec.get("parent") and not self.cfg.get("subagents", False):
            return
        on = set(self.cfg.get("on", ["blocked", "done"]))
        title, space = label(rec)
        addr = rec["address"]
        info = {"t": addr}
        if now in ("blocked", "error") and before not in ("blocked", "error") and "blocked" in on:
            d = dialog(addr)
            body = (d[0] or "Waiting for your answer") if d else "Waiting for your answer"
            if d and d[1]:
                body += "\n" + "  ·  ".join(f"{i + 1}. {o}" for i, o in enumerate(d[1][:3]))
            self.push(f"{title} needs you", space, body, info, addr, level="time-sensitive")
        elif before in BUSY and now not in BUSY and now is not None and "done" in on:
            self.push(f"{title} finished", space, rec.get("title") or "Ready for you", info, addr)

    def shown(self, rec, stamp):
        """An agent asked the app to show a file: the terminal's "herdr.show"
        label was set to <seconds>:<pid>:<path>. The app opens it by itself
        while it is connected; this push is for when it is closed. It goes
        only to the device last used on that terminal ("herdr.client" label),
        or to all of them when no device has claimed it."""
        addr = rec["address"]
        parts = stamp.split(":", 2)
        if len(parts) != 3 or not parts[2]:
            return
        # Off unless {"show_files": true} is in notify.json: a file that opens
        # by itself lands at the wrong moment. Links in the text are opened
        # when the person wants them.
        if not self.cfg.get("show_files", False):
            return
        if desktop_show(addr, parts[2]):
            log(f"shown {addr}: {parts[2]} (in the desktop app)")
            return
        if "/" in addr or at_desk(self.cfg):      # machine/t7 lives on another machine: its own notifier pushes
            return
        if self.core is None:
            try:
                status = json.loads(subprocess.run([HC, "server", "status", "--json"], capture_output=True, timeout=8).stdout or b"{}")
                self.core = (status.get("core") or {}).get("id", "")
            except Exception:
                self.core = ""
        path = parts[2]
        log(f"push {addr}: show {path}")
        title, space = label(rec)
        alert = {"title": os.path.basename(path), "body": f"{title} has a file for you. Tap to view it."}
        if space:
            alert["subtitle"] = space
        self.apns.send({"aps": {"alert": alert, "sound": "default", "thread-id": addr},
                        "herdr": {"t": addr, "show": path, "m": self.core}}, collapse="show-" + addr,
                       only=(rec.get("labels") or {}).get("herdr.client") or None)

    def push(self, title, subtitle, body, info, addr, level="active"):
        if at_desk(self.cfg):
            log(f"held {addr}: {title} (you are at the desktop app)")
            if self.cfg.get("desk_banner", True) is not False and mac_active():
                banner(title, subtitle, body)
            return
        log(f"push {addr}: {title}")
        alert = {"title": title, "body": body}
        if subtitle:
            alert["subtitle"] = subtitle
        payload = {"aps": {"alert": alert, "sound": "default", "thread-id": addr,
                           "interruption-level": level, "relevance-score": 1.0 if level != "active" else 0.5},
                   "herdr": info}
        self.apns.send(payload, collapse=addr, thread=addr)


def run():
    cfg = load(os.path.join(DIR, "notify.json"), {})
    if sys.platform == "darwin" and cfg.get("quiet_at_desk", True) is not False:
        threading.Thread(target=heartbeat, daemon=True).start()
    while True:
        apns = APNs()
        if not apns.ready():
            log("waiting for ~/.config/herdr-ios/apns.json (set up from the app's Settings)")
            time.sleep(30); continue
        w = Watcher(apns, cfg)
        log("following hc events")
        p = subprocess.Popen([HC, "events", "--json"], stdout=subprocess.PIPE, text=True, bufsize=1)
        first = True
        for line in p.stdout:
            try:
                o = json.loads(line)
            except Exception:
                continue
            if first or o.get("method") == "missed" or ("terminals" in o and "seq" in o and "type" not in o):
                first = False
                w.snapshot((o.get("params") or o).get("terminals") or [])
                continue
            ev = o.get("params") if "params" in o else o
            if isinstance(ev, dict) and ev.get("type"):
                try:
                    w.apply(ev)
                except Exception as e:
                    log("event error:", e)
        p.wait()
        log(f"hc events ended ({p.returncode}); restarting in 5s")
        time.sleep(5)


if __name__ == "__main__":
    if "--test" in sys.argv:
        a = APNs()
        if not a.ready():
            sys.exit("not set up: ~/.config/herdr-ios/apns.json missing")
        try:
            sent, problems = a.send({"aps": {"alert": {"title": "Herdr", "body": "Notifications from this box work."}, "sound": "default"}})
        except Exception as e:      # a key that won't load, openssl missing, and the like
            sys.exit(f"couldn't sign or send the push: {e}")
        if problems:
            sys.exit("; ".join(problems))
        print(f"sent to {sent} device(s)")
    else:
        run()
