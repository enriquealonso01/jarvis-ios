"""
JARVIS iOS push bridge — places calls to Enrique's iPhone via APNs VoIP pushes.

Endpoints (LAN-only via systemd socket binding + HMAC auth header):
  POST /call        {reason, scheduled_by?}  -> fires VoIP push now; returns call_id
  POST /schedule    {at_iso, reason}         -> registers a future call (in-proc + json persistence)
  GET  /health                               -> ok, incl. dropped_calls (1k scheduler drop log)

The VoIP push payload carries {reason, gateway_ws, call_id}; the app wakes,
shows CallKit UI, and connects its WebRTC view to the voice gateway using
the same flow as the Control Center orb.

The Apple Watch app rings with the phone: the phone forwards the Watch's own PushKit
token as `watch_token` on POST /register, and every VoIP push goes to both devices (the
Watch on its own topic). The Watch's token belongs to that topic alone, so it is never
sent an alert: POST /call/ended (app Bearer) is acknowledged and pushes nothing, and the
Watch stops ringing from the call state the phone mirrors to it, or after its own timeout.

APNs auth: .p8 key + key id + team id are read from the gateway secret scope
at runtime (file /opt/jarvis-ios-bridge/apns.env, root-only). NEVER in git.
"""
from __future__ import annotations
import asyncio, base64, json, os, subprocess, sys, time, uuid, hmac, hashlib, threading
from datetime import datetime, timezone
from pathlib import Path
from fastapi import FastAPI, Header, HTTPException, Request
from pydantic import BaseModel

STATE_DIR = Path(os.environ.get("BRIDGE_STATE_DIR", "/opt/jarvis-ios-bridge"))
ENV_PATH = STATE_DIR / "apns.env"
SCHEDULE_PATH = STATE_DIR / "scheduled_calls.json"
DROPS_PATH = STATE_DIR / "dropped_calls.json"      # scheduler drop log (1k): calls the bridge gave up on
SECRETS_PATH = STATE_DIR / "secrets.json"          # values live here, root-only, never served back
COUNTERS_PATH = STATE_DIR / "push_counters.json"   # push success/failure counters (dev-observability)
DASH_CONFIG_PATH = Path(os.environ.get("BRIDGE_DASH_CONFIG", "/root/.hermes/config.yaml"))
# Profile router (JARVIS specialists / Bots): the box's `jarvis-route` CLI, which answers
# {"profile", "confidence", "reason", "title"} for a message. The app asks it on the first
# message of a new default-profile chat (docs/agents/bots.md, "Opened in <Bot>").
ROUTE_BIN = os.environ.get("BRIDGE_ROUTE_BIN", "/usr/local/bin/jarvis-route")
ROUTE_TIMEOUT_S = float(os.environ.get("BRIDGE_ROUTE_TIMEOUT_S", "12"))
# The box's session code. When it is installed and its router is switched on for the app, it answers
# POST /route instead of the CLI above. Missing, broken or switched off: the CLI answers.
SESSION_PATH = os.environ.get("JARVIS_SESSION_PATH", "/opt/jarvis-session")


_ENV_WRITE_LOCK = threading.Lock()


def _save_env_key(key: str, value: str) -> None:
    """Persist KEY=value into apns.env (EnvironmentFile + runtime config). One writer at a time:
    the scheduler, the Live Activity watcher and the routes all rewrite this file, and two
    read-modify-writes that interleave would drop a key (a device token, say)."""
    with _ENV_WRITE_LOCK:
        ENV_PATH.parent.mkdir(parents=True, exist_ok=True)
        lines = []
        if ENV_PATH.exists():
            for line in ENV_PATH.read_text().splitlines():
                if line.split("=", 1)[0].strip() != key:
                    lines.append(line)
        lines.append(f"{key}={value}")
        ENV_PATH.write_text("\n".join(lines) + "\n")
        os.chmod(ENV_PATH, 0o600)
def _shared_secret() -> str:
    env = os.environ.get("BRIDGE_SHARED_SECRET", "")
    if env:
        return env
    f = Path(os.environ.get("BRIDGE_SHARED_SECRET_FILE", ""))
    # Guard: BRIDGE_SHARED_SECRET_FILE pointing at a directory (or cwd when
    # the var is unset-and-empty → Path('')) must not crash import.
    if f and f != Path(".") and f.is_file():
        return f.read_text().strip()
    return ""


SECRET = _shared_secret()

app = FastAPI(title="jarvis-ios-push-bridge", version="0.1.0")


def _load_env() -> dict:
    cfg = {}
    if ENV_PATH.exists():
        for line in ENV_PATH.read_text().splitlines():
            if "=" in line and not line.strip().startswith("#"):
                k, v = line.split("=", 1)
                cfg[k.strip()] = v.strip()
    return cfg


def _auth(x_bridge_sig: str, body: bytes) -> None:
    if not SECRET:
        raise HTTPException(503, "bridge not configured (no shared secret)")
    expected = hmac.new(SECRET.encode(), body, hashlib.sha256).hexdigest()
    if not hmac.compare_digest(expected, x_bridge_sig or ""):
        raise HTTPException(401, "bad signature")


def _bump_push_counters(ok: bool) -> None:
    """Persist push success/failure counters to push_counters.json.

    Dev-observability (dev-success-counter contract, PROGRESS 2026-09-19):
    /health exposes the totals so the device-watch's MISSION-COMPLETE message
    (and any later audit) can verify that a real delivery actually happened
    after the key flip — `last_push_error` alone cannot ("" means only
    'nothing failed YET', never 'a push succeeded').
    Best-effort: a counter write failure must never affect the push result.
    """
    try:
        data = {}
        if COUNTERS_PATH.exists():
            try:
                data = json.loads(COUNTERS_PATH.read_text() or "{}")
            except Exception:
                data = {}
        key = "push_ok" if ok else "push_fail"
        data[key] = int(data.get(key, 0)) + 1
        data["last_at"] = int(time.time())
        COUNTERS_PATH.write_text(json.dumps(data))
        os.chmod(COUNTERS_PATH, 0o600)
    except Exception as e:
        print(f"[bridge] push-counter write failed (non-fatal): {e}")


# The Apple Watch app (JarvisWatchApp) rings through the same bridge: the phone forwards the
# Watch's own PushKit token as `watch_token` on /register, and every VoIP send goes to both.
WATCH_BUNDLE_ID = "com.enriquecodes.jarvis.watchkitapp"
WATCH_VOIP_TOPIC = WATCH_BUNDLE_ID + ".voip"


def _phone_voip_topic(cfg: dict) -> str:
    return cfg.get("APNS_BUNDLE_ID", "com.enriquecodes.jarvis") + ".voip"


def _send_voip(device_token: str, payload: dict, topic: str, error_key: str = "LAST_PUSH_ERROR",
               token_name: str = "DEVICE_TOKEN") -> bool:
    """Send one VoIP push via APNs over HTTP/2 (httpx + h2) with provider-token
    JWT auth (pyjwt ES256, kid header), on `topic` (the phone's `<bundle>.voip` or the
    Watch's own). Config/token read per call.

    `error_key` names the env key a failure is recorded under, so a Watch send can never
    clear the phone's LAST_PUSH_ERROR by succeeding (and the other way round).

    Failure must be LOUD: a silent False here is indistinguishable from "no
    phone registered" for every caller (scheduler, /call, call_enrique.py).
    On any non-200, log status + Apple's `reason` string. Found the first
    InvalidProviderToken (p8 without APNs capability) exactly this way —
    see scripts/probe_apns_delivery.py + PROGRESS 2026-09-18 22:20.
    TRANSPORT failures (h2 handshake, timeout, connection reset) are caught
    and recorded the same way (LAST_PUSH_ERROR=`transport <Error>`, loud log)
    — never raised into POST /call, which has no handler of its own
    (transport-guard contract, PROGRESS 2026-09-18 23:40).
    """
    cfg = _load_env()
    key_id, team_id = cfg.get("APNS_KEY_ID"), cfg.get("APNS_TEAM_ID")
    p8 = Path(cfg.get("APNS_P8_PATH", ""))
    if not (key_id and team_id and p8.exists()):
        _save_env_key(error_key, "unconfigured")
        # Not yet configured: log-and-ack so the loop agent can still develop.
        # NOT counted in push counters — nothing reached Apple (attempt-only
        # semantics: push_ok/push_fail count real Apple round-trips).
        print(f"[bridge] APNs not configured yet; would push {payload}")
        return False
    if not device_token:
        # No registered device (or snapshot empty): nothing to push to.
        # Distinct log line so "no device" never masquerades as "APNs broken".
        # NOT counted (see above — no Apple round-trip happened).
        print(f"[bridge] push skipped: no {token_name} registered yet")
        return False
    import jwt  # pyjwt
    from httpx import Client
    token = jwt.encode({"iss": team_id, "iat": int(time.time())}, p8.read_text(), algorithm="ES256", headers={"kid": key_id})
    headers = {
        "authorization": f"bearer {token}",
        "apns-topic": topic,
        "apns-push-type": "voip",
        "apns-priority": "10",
    }
    url = f"https://api.sandbox.push.apple.com/3/device/{device_token}" if cfg.get("APNS_SANDBOX", "1") == "1" else f"https://api.push.apple.com/3/device/{device_token}"
    # Transport guard: the POST itself is wrapped — an h2 handshake failure /
    # timeout / connection reset must surface as a LOUD, recorded False, never
    # as an unhandled exception escaping into POST /call. (httpx+h2 to Apple
    # re-proven live 2026-09-18 23:40: proto=HTTP/2 on BOTH hosts — the old
    # "egress mangles python h2" note was a urllib-era artifact; see the
    # probe's BRIDGE-STACK leg, which exercises this exact stack.)
    try:
        with Client(http2=True, timeout=10) as c:
            r = c.post(url, headers=headers, json={"aps": {}, **payload})
    except Exception as e:
        print(f"[bridge] APNs push TRANSPORT ERROR: {type(e).__name__}: {e} "
              f"(topic={topic}, host={'sandbox' if cfg.get('APNS_SANDBOX') == '1' else 'production'})")
        _save_env_key(error_key, f"transport {type(e).__name__} at {int(time.time())}")
        _bump_push_counters(False)
        return False
    if r.status_code == 200:
        _save_env_key(error_key, "")
        _bump_push_counters(True)
        return True
    try:
        reason = r.json().get("reason", "")
    except Exception:
        reason = (r.text or "")[:120]
    print(f"[bridge] APNs push REJECTED: HTTP {r.status_code} {reason} "
          f"(topic={topic}, host={'sandbox' if cfg.get('APNS_SANDBOX') == '1' else 'production'})")
    _save_env_key(error_key, f"{r.status_code} {reason} at {int(time.time())}")
    _bump_push_counters(False)
    return False


def _send_call(device_token: str, payload: dict) -> bool:
    """One call's VoIP push to every device that rings: the phone first (its `<bundle>.voip`
    topic), then the Watch when one registered a token. The payload is the same for both.
    True when at least one went out, so a phone-less Watch setup is neither retried ten
    times nor dropped; the scheduler retries only when nothing rang."""
    cfg = _load_env()
    phone_ok = _send_voip(device_token, payload, _phone_voip_topic(cfg))
    watch_token = cfg.get("WATCH_DEVICE_TOKEN", "")
    watch_ok = watch_token and _send_voip(watch_token, payload, WATCH_VOIP_TOPIC,
                                          error_key="LAST_WATCH_PUSH_ERROR", token_name="WATCH_DEVICE_TOKEN")
    return phone_ok or bool(watch_ok)


class CallReq(BaseModel):
    reason: str = "JARVIS call"
    scheduled_by: str | None = None


# Reason/text-size guards (1g, 2026-09-19): `reason` rides INSIDE the APNs
# push payload ({"aps": {}, **payload} in _send_voip), and Apple rejects any
# notification over 4096 bytes with HTTP 413. POST /schedule persists the
# reason for the scheduler to fire later, so an oversized reason meant:
# persisted fine -> fire time -> APNs 413 -> retry 10x -> silently dropped —
# the exact silent-never class the at_iso guard (1f-bis) closed, via the
# payload-SIZE seam. Both write surfaces (/call, /schedule) therefore validate
# BEFORE anything fires or persists. 3500 bytes leaves >500 bytes of envelope
# headroom under the 4096 hard limit.
MAX_REASON_BYTES = 3500
MAX_SCHEDULED_BY_CHARS = 200


def _validate_push_text(reason: str, scheduled_by: str | None) -> str:
    """Return the cleaned reason; 400 with a pinned detail on violation.
    Pinned offline + live by scripts/check_bridge_contract.py
    (guard probes /call#empty /call#huge /schedule#huge)."""
    r = (reason or "").strip()
    if not r:
        raise HTTPException(status_code=400,
                            detail="reason must not be empty — it is what the call screen shows")
    rbytes = len(r.encode("utf-8"))
    if rbytes > MAX_REASON_BYTES:
        raise HTTPException(status_code=400,
                            detail=f"reason too long ({rbytes} bytes UTF-8 > {MAX_REASON_BYTES} limit) — APNs rejects any notification payload over 4096 bytes, so this would burn 10 scheduler retries then silently drop the call")
    if scheduled_by and len(scheduled_by) > MAX_SCHEDULED_BY_CHARS:
        raise HTTPException(status_code=400,
                            detail=f"scheduled_by too long ({len(scheduled_by)} > {MAX_SCHEDULED_BY_CHARS} chars) — it also rides the APNs payload")
    return r


class ScheduleReq(CallReq):
    at_iso: str


@app.get("/health")
def health():
    cfg = _load_env()
    # device_registered (backlog #4 close-out): lets the CC/app/watch crons see
    # WHEN the phone has completed its /register handshake without exposing any
    # token material (boolean presence only — never the token or its length).
    # push_ok/push_fail (dev-success-counter contract): real Apple round-trip
    # totals — prove (or disprove) that a delivery actually happened.
    # last_push_error == "" only means "nothing failed recently"; only
    # push_ok >= 1 is evidence of a delivered push.
    counters = {}
    if COUNTERS_PATH.exists():
        try:
            counters = json.loads(COUNTERS_PATH.read_text() or "{}")
        except Exception:
            counters = {}
    return {"ok": True, "apns_configured": bool(cfg.get("APNS_KEY_ID")),
            "device_registered": bool(cfg.get("DEVICE_TOKEN")),
            "watch_registered": bool(cfg.get("WATCH_DEVICE_TOKEN")),
            "last_push_error": cfg.get("LAST_PUSH_ERROR", ""),
            "last_watch_push_error": cfg.get("LAST_WATCH_PUSH_ERROR", ""),
            "push_ok": int(counters.get("push_ok", 0)),
            "push_fail": int(counters.get("push_fail", 0)),
            "scheduled": len(_load_schedule()),
            # Live Activities the watcher is driving by push, and its last APNs failure
            # ("" only means nothing failed since the last success).
            "activities": _activity_count(),
            "last_activity_push_error": cfg.get("LAST_ACTIVITY_ERROR", ""),
            # Scheduler drop log (1k): how many scheduled calls the bridge has
            # GIVEN UP on are still in the log (ring buffer, capped). 0 means
            # nothing dropped SINCE the log was last cleared — never proof a
            # call fired (push_ok >= 1 remains the only delivery evidence).
            "dropped_calls": len(_load_drops())}


def _load_schedule() -> list:
    if SCHEDULE_PATH.exists():
        try:
            return json.loads(SCHEDULE_PATH.read_text() or "[]")
        except Exception as e:
            # Corrupt state file must not kill the scheduler loop — back it up
            # once and start fresh (PROGRESS 2026-09-18 09:50).
            try:
                SCHEDULE_PATH.rename(SCHEDULE_PATH.with_suffix(".corrupt"))
                print(f"[bridge] schedule file corrupt (backed up as .corrupt): {e}")
            except Exception:
                pass
            return []
    return []


def _save_schedule(items: list) -> None:
    SCHEDULE_PATH.parent.mkdir(parents=True, exist_ok=True)
    SCHEDULE_PATH.write_text(json.dumps(items, indent=1))


# ------------------------------------------------- scheduler drop log (1k) ---
# A scheduled call the bridge gives up on used to vanish with ONLY a container
# log line: after 10 failed push attempts (dead token, broken key, transport
# outage) the entry was removed and /health kept reporting scheduled:N with no
# trace, so "call me at 10am" could silently never happen and nobody could
# tell. Every drop is now appended to dropped_calls.json (capped ring buffer)
# and surfaced by GET /health as dropped_calls + GET /schedule/list as
# dropped: [...]. Best-effort writes: observability must never kill the tick.
DROPS_MAX = 50


def _record_drop(item: dict, why: str) -> None:
    """Append one drop entry (best-effort; never raises into the tick)."""
    try:
        try:
            drops = json.loads(DROPS_PATH.read_text() or "[]")
        except Exception:
            drops = []
        drops.append({
            "call_id": str(item.get("call_id", "?")),
            "reason": str(item.get("reason", "")),
            "at_iso": str(item.get("at_iso", "")),
            "scheduled_by": item.get("scheduled_by"),
            "dropped_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
            "why": why,
        })
        DROPS_PATH.write_text(json.dumps(drops[-DROPS_MAX:], indent=1))
    except Exception as e:
        print(f"[bridge] drop-log write failed (non-fatal): {e}")


def _load_drops() -> list:
    try:
        drops = json.loads(DROPS_PATH.read_text() or "[]")
        return drops if isinstance(drops, list) else []
    except Exception:
        return []


def _run_scheduler_tick() -> None:
    """One scheduler pass. Robustness contract (PROGRESS 2026-09-18 09:50):
    a malformed entry is dropped, a failed push retries up to 10 ticks then
    drops, and no per-item error may escape to kill the loop."""
    from datetime import datetime, timezone
    now = datetime.now(timezone.utc)
    items = _load_schedule()
    remaining = []
    for item in items:
        try:
            due = datetime.fromisoformat(item["at_iso"])
            if due.tzinfo is None:
                due = due.replace(tzinfo=timezone.utc)
            if due > now:
                remaining.append(item)
                continue
            payload = {"reason": item["reason"], "call_id": item["call_id"],
                       "scheduled_by": item.get("scheduled_by"), "gateway_ws": "/voice-gw"}
        except Exception as e:
            # Malformed entry (bad/missing at_iso etc.) — never fixable, drop
            # it — and LOG it (1k): a silent drop is indistinguishable from
            # "the call happened" everywhere else.
            print(f"[bridge] scheduler: dropping malformed entry {item.get('call_id', '?')}: {e}")
            _record_drop(item, f"malformed entry: {e}")
            continue
        try:
            # Fire-time token: ALWAYS prefer the bridge's CURRENT registered
            # DEVICE_TOKEN; the /schedule snapshot can be EMPTY (device not
            # yet registered when the call was scheduled — fresh install)
            # or STALE (app reinstall mints a new APNs token). Falling back
            # to the snapshot only when nothing is registered keeps old
            # state working but never pushes at a dead token.
            live_token = _load_env().get("DEVICE_TOKEN", "")
            ok = _send_call(live_token or item.get("device_token", ""), payload)
        except Exception as e:
            print(f"[bridge] scheduler: push error for {item.get('call_id', '?')}: {e}")
            ok = False
        if ok:
            print(f"[bridge] scheduler: fired {item.get('call_id')} ({str(item.get('reason', ''))[:60]})")
        else:
            # Unconfigured APNs or transient push failure: retry, capped.
            item["failures"] = item.get("failures", 0) + 1
            if item["failures"] < 10:
                remaining.append(item)
                print(f"[bridge] scheduler: {item.get('call_id')} push failed (attempt {item['failures']}/10, retrying)")
            else:
                # Gave up for good (1k): record it in the drop log — removal
                # from the schedule must never be silent again.
                _record_drop(item, f"push failed {item['failures']} times — gave up")
                print(f"[bridge] scheduler: {item.get('call_id')} dropped after 10 failed push attempts")
    if len(remaining) != len(items):
        _save_schedule(remaining)


def _scheduler_loop() -> None:
    while True:
        try:
            _run_scheduler_tick()
        except Exception as e:
            # Never let one bad tick kill the scheduler thread — a dead loop
            # means every future scheduled call silently never fires.
            print(f"[bridge] scheduler tick error (loop survives): {e}")
        time.sleep(20)


class RegisterReq(BaseModel):
    device_token: str
    bundle_id: str | None = None
    # The Watch's own PushKit token, forwarded by the phone. Absent leaves the stored one
    # alone; "" clears it.
    watch_token: str | None = None


class CancelReq(BaseModel):
    call_id: str | None = None  # None/empty cancels all


# ---------------------------------------------------------------- secrets ---
# Named-secret store (backlog #3). Values persist server-side only
# (secrets.json, 0600) and are NEVER returned by any endpoint — only names,
# masked previews (first 2 chars + length) and timestamps. Auth is dual:
#   - agents: x-bridge-sig HMAC (same as every other endpoint)
#   - iOS app: `Authorization: Bearer <access>` where the token is the same
#     stateless HMAC access token the dashboard `basic` provider mints
#     (identical verify ladder to the voice gateway's bearer gate — sig +
#     kind=access + exp — verified locally, no dashboard round-trip).

def _dash_secret_bytes() -> bytes:
    import yaml
    try:
        cfg = yaml.safe_load(open(DASH_CONFIG_PATH))
    except Exception:
        return b""
    raw = (cfg.get("dashboard") or {}).get("basic_auth", {}).get("secret", "")
    for decoder in (base64.b64decode, bytes.fromhex):
        try:
            cand = decoder(raw)
            if len(cand) >= 16:
                return cand
        except Exception:
            continue
    return raw.encode() if raw else b""


def _bearer_valid(token: str) -> bool:
    secret = _dash_secret_bytes()
    if not secret:
        return False
    try:
        blob = base64.urlsafe_b64decode(token.encode())
        payload, sig = blob[:-32], blob[-32:]
        if not hmac.compare_digest(hmac.new(secret, payload, hashlib.sha256).digest(), sig):
            return False
        data = json.loads(payload)
        return data.get("kind") == "access" and data.get("exp", 0) > int(time.time())
    except Exception:
        return False


def _auth_dual(request: Request, x_bridge_sig: str, body: bytes) -> None:
    """HMAC sig if present, else dashboard Bearer. Never both required."""
    bearer = (request.headers.get("authorization") or "").removeprefix("Bearer ").strip()
    if bearer:
        if _bearer_valid(bearer):
            return
        raise HTTPException(401, "bad bearer token")
    _auth(x_bridge_sig, body)


def _load_secrets() -> dict:
    if SECRETS_PATH.exists():
        try:
            return json.loads(SECRETS_PATH.read_text() or "{}")
        except Exception:
            return {}
    return {}


def _save_secrets(data: dict) -> None:
    SECRETS_PATH.parent.mkdir(parents=True, exist_ok=True)
    SECRETS_PATH.write_text(json.dumps(data, indent=1))
    os.chmod(SECRETS_PATH, 0o600)


def _secret_meta(data: dict) -> list:
    out = []
    for name, entry in sorted(data.items()):
        val = str(entry.get("value", ""))
        out.append({
            "name": name,
            "masked": (val[:2] + "…" if len(val) > 6 else "••••••"),
            "length": len(val),
            "updated_at": entry.get("updated_at", ""),
            "updated_by": entry.get("updated_by", ""),
        })
    return out


class SecretReq(BaseModel):
    name: str
    value: str = "x"
    updated_by: str | None = "ios-app"


NAMING_CACHE_PATH = Path("/root/.hermes/cache/session_naming.json")


def _load_naming_cache() -> dict:
    """Session titles + project tags written by server/session_naming.py."""
    try:
        return json.loads(NAMING_CACHE_PATH.read_text() or "{}")
    except Exception:
        return {}


@app.get("/projects/meta")
async def projects_meta(request: Request, x_bridge_sig: str = Header(default="")):
    """Per-session project tags + human titles for the iOS Sessions view.

    Auth: same dual scheme as the other GETs (dashboard Bearer or HMAC sig).
    Served from the naming agent's cache (root-only file) — never exposes
    transcript content.
    """
    _auth_dual(request, x_bridge_sig, b"")
    cache = _load_naming_cache()
    return {
        "projects": cache.get("projects") or {},
        "titles": {k.split(":", 1)[0]: v for k, v in (cache.get("titles") or {}).items()},
        "updated_at": cache.get("projects_updated_at"),
    }


@app.get("/secrets")
async def secrets_list(request: Request, x_bridge_sig: str = Header(default="")):
    """List stored secret NAMES with masked previews. Values never leave the box."""
    _auth_dual(request, x_bridge_sig, b"")
    return {"secrets": _secret_meta(_load_secrets())}


@app.post("/secrets/set")
async def secrets_set(request: Request, x_bridge_sig: str = Header(default="")):
    """Create/update a named secret. Stored 0600 server-side; never echoed back."""
    raw = await request.body()
    _auth_dual(request, x_bridge_sig, raw)
    req = SecretReq(**json.loads(raw))
    name = req.name.strip()
    if not name or "=" in name or len(name) > 128:
        raise HTTPException(422, "invalid secret name")
    if not req.value:
        raise HTTPException(422, "value required")
    data = _load_secrets()
    existed = name in data
    data[name] = {"value": req.value,
                  "updated_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
                  "updated_by": req.updated_by or "ios-app"}
    _save_secrets(data)
    return {"ok": True, "name": name, "created": not existed, "stored": True}


@app.post("/secrets/delete")
async def secrets_delete(request: Request, x_bridge_sig: str = Header(default="")):
    raw = await request.body()
    _auth_dual(request, x_bridge_sig, raw)
    body = json.loads(raw or b"{}")
    name = str(body.get("name", "")).strip()
    if not name:
        raise HTTPException(422, "name required")
    data = _load_secrets()
    existed = data.pop(name, None) is not None
    if existed:
        _save_secrets(data)
    return {"ok": True, "deleted": existed}


@app.post("/register")
async def register(request: Request, x_bridge_sig: str = Header(default="")):
    """App calls this on launch with its APNs token; persisted to apns.env
    (DEVICE_TOKEN=...) and auto-injected into every /call + /schedule payload."""
    raw = await request.body()
    _auth_dual(request, x_bridge_sig, raw)   # agents: HMAC sig; app: dashboard Bearer
    req = RegisterReq(**json.loads(raw))
    # Token-format guard (1f-ter, 2026-09-19): DEVICE_TOKEN is the bridge's
    # ONLY push address. Persisting a malformed value doesn't error anywhere —
    # device_registered stays true, every future /call + /schedule fires at the
    # dead token, push_fail climbs, and "ring this phone" is dead until an
    # agent notices. PushKit tokens are lowercase hex (the app converts the
    # raw bytes with String(format: "%02x")) and 32 bytes = 64 chars, so pin
    # format+length BEFORE anything is persisted — same seam class as the
    # /schedule at_iso guard (1f-bis). Pinned offline + live by
    # scripts/check_bridge_contract.py (guard probes /register#short / #nonhex).
    token = (req.device_token or "").strip()
    if len(token) < 64:
        raise HTTPException(status_code=400,
                            detail="device_token too short — PushKit tokens are 64 hex chars (32 bytes); refusing to overwrite a working registration")
    if any(c not in "0123456789abcdef" for c in token):
        raise HTTPException(status_code=400,
                            detail="device_token must be lowercase hex (0-9a-f); refusing to overwrite a working registration")
    _save_env_key("DEVICE_TOKEN", token)
    # The Watch's own PushKit token (the phone forwards it over WatchConnectivity): the same
    # shape, its own key, so every VoIP send rings both. "" clears it; absent changes nothing.
    watch = (req.watch_token or "").strip().lower()
    if watch:
        # Same rule as /approvals/register's alert_token: a PushKit token is lowercase hex,
        # and a malformed one would ring nothing while watch_registered reads true.
        if not 64 <= len(watch) <= 200 or any(c not in "0123456789abcdef" for c in watch):
            raise HTTPException(status_code=400,
                                detail="watch_token must be the Watch's PushKit device token as lowercase hex")
        _save_env_key("WATCH_DEVICE_TOKEN", watch)
    elif req.watch_token is not None:
        _save_env_key("WATCH_DEVICE_TOKEN", "")
    return {"registered": True, "token_len": len(token),
            "watch_registered": bool(_load_env().get("WATCH_DEVICE_TOKEN"))}


@app.get("/schedule/list")
async def schedule_list(request: Request, x_bridge_sig: str = Header(default="")):
    """List pending scheduled calls. GETs authenticate via HMAC over an empty
    body: sig = HMAC-SHA256(secret, b'') — or the app's dashboard Bearer.

    device_token (the snapshotted APNs token) and the internal `failures`
    counter are STRIPPED from the response — the device token is a secret
    that identifies the phone for pushes; only the scheduler fire path needs
    it, never a client. The app's Decodable model has no such field anyway.
    """
    _auth_dual(request, x_bridge_sig, b"")
    public = []
    for item in _load_schedule():
        entry = {k: v for k, v in item.items() if k not in ("device_token", "failures")}
        public.append(entry)
    # 1k: the scheduler drop log rides along — a call the bridge gave up on
    # (10 failed pushes, malformed entry) is visible here instead of only in
    # container logs. Same auth, same response; the pending list is untouched.
    return {"scheduled": public, "dropped": _load_drops()}


@app.post("/schedule/cancel")
async def schedule_cancel(request: Request, x_bridge_sig: str = Header(default="")):
    """Cancel one scheduled call by call_id, or all if call_id omitted.

    Guard (1j, 2026-09-19): cancel-ALL requires an EXPLICIT {"confirm": true}.
    The empty body is a valid-but-dangerous shape — the scheduler has no undo,
    so one buggy agent probe / test body / confused voice call wiped every
    pending reminder silently and permanently. A WHITESPACE-ONLY call_id (e.g.
    --id " ") no longer masquerades as cancel-all either: truthy → it targets
    a call_id that can never exist, so it 404s loudly instead of no-op wiping
    the whole schedule (cancelled:0 with everything still gone is the lie that
    shape told before). A malformed NON-STRING call_id 400s BEFORE model
    construction: pydantic v2 does not coerce — it raises a raw
    ValidationError that uvicorn surfaces as an opaque 500 Internal Server
    Error (the v1-era coercion-to-"" hazard is gone, but an unexplained 500
    is its own silent-failure class for the client).
    Cancel-ONE is confirm-free: it targets exactly one visible id.
    """
    raw = await request.body()
    _auth_dual(request, x_bridge_sig, raw)   # agents: HMAC sig; app: dashboard Bearer
    body = json.loads(raw or b"{}")
    # call_id must be a string if present — checked BEFORE CancelReq(**body)
    # (see the docstring: pydantic v2 would 500, not coerce).
    if "call_id" in body and body["call_id"] is not None and not isinstance(body["call_id"], str):
        raise HTTPException(status_code=400, detail="call_id must be a string")
    req = CancelReq(**body)
    items = _load_schedule()
    if req.call_id:
        # Strip before matching: a whitespace-padded id matched NOTHING above,
        # but truthy req.call_id also skipped the cancel-all branch — the old
        # code returned cancelled:0 while implying "one id targeted". Now it
        # says plainly that no such call exists (404), never silently wiping.
        cid = req.call_id.strip()
        if not cid:
            raise HTTPException(status_code=404, detail="call_id is empty (whitespace-only) — send {\"confirm\": true} to cancel ALL, or a real call_id from /schedule/list")
        kept = [i for i in items if i["call_id"] != cid]
        cancelled = len(items) - len(kept)
        if cancelled == 0:
            raise HTTPException(status_code=404, detail=f"no scheduled call with call_id {cid!r} — see /schedule/list (nothing was cancelled)")
        if cancelled:
            _save_schedule(kept)
        return {"cancelled": cancelled}
    else:
        # Cancel-all keeps working (the documented contract) but only when the
        # caller MEANT it: an explicit confirm flag. Anything else 400s with
        # the exact remedy — before the 1j fix, {"call_id": ""} (pydantic
        # coercion of a non-string 0/False lands here too) wiped everything.
        if body.get("confirm") is not True:
            raise HTTPException(status_code=400,
                                detail="cancel-all requires {\"confirm\": true} — it wipes EVERY pending call and cannot be undone; to cancel one call send {\"call_id\": \"<id from /schedule/list>\"}")
        _save_schedule([])
        return {"cancelled": len(items)}




@app.post("/call")
async def call(request: Request, x_bridge_sig: str = Header(default="")):
    raw = await request.body()
    _auth_dual(request, x_bridge_sig, raw)   # agents: HMAC sig; app: dashboard Bearer
    req = CallReq(**json.loads(raw or b"{}"))
    # Text guards (1g): reason rides the APNs payload — empty or oversized
    # text 400s here instead of burning push attempts at Apple (see
    # _validate_push_text for the full why).
    req.reason = _validate_push_text(req.reason, req.scheduled_by)
    call_id = str(uuid.uuid4())[:8]
    device_token = _load_env().get("DEVICE_TOKEN", "")
    ok = _send_call(device_token, {"reason": req.reason, "call_id": call_id, "scheduled_by": req.scheduled_by, "gateway_ws": "/voice-gw"})
    return {"call_id": call_id, "pushed": ok}


@app.post("/call/ended")
async def call_ended(request: Request):
    """The phone says a push-originated call is over (answered or declined there, or hung up).
    App Bearer only: an agent never ends a call. Acknowledged, and nothing is pushed: the
    Watch's token is a PushKit one, bound to its `.voip` topic, and APNs refuses it an alert
    (BadDeviceToken). The Watch stops ringing from the call state the phone mirrors to it over
    WatchConnectivity, or when its own ring times out."""
    _require_bearer(request)
    body = json.loads(await request.body() or b"{}")
    call_id = str(body.get("call_id") or "").strip()[:64]
    if not call_id:
        raise HTTPException(status_code=422, detail="call_id required")
    return {"ok": True}


# ---------------------------------------------------------------------------
# Sleep-aware JARVIS (2026-12-21). With it on, the Watch reads last night's sleep and heart-rate
# variability from HealthKit each morning, turns them into one word, and says it to the phone
# over WatchConnectivity; the phone forwards the word here. Only the word crosses, with the day
# it was read for: no sample leaves the Watch, the phone keeps nothing, and this file stores the
# one word and its day.
WATCH_STATE_PATH = STATE_DIR / "watch_state.json"
WATCH_STATES = ("rested", "normal", "recover")
# A readiness day begins at four in the morning, on the Watch (`WatchReadiness.dayKey`), so a
# glance before it does not spend the morning's read. The phone counts with the same function;
# the bridge keeps the same rule so all three agree on which day a word is today's for.
WATCH_DAY_STARTS_AT = 4 * 3600


def _load_watch_state() -> dict:
    try:
        return json.loads(WATCH_STATE_PATH.read_text() or "{}")
    except Exception:  # noqa: BLE001
        return {}


def _watch_day(now: float | None = None) -> str:
    """The current readiness day as the Watch stamps it (`YYYY-MM-DD`)."""
    moment = time.time() if now is None else now
    return time.strftime("%Y-%m-%d", time.localtime(moment - WATCH_DAY_STARTS_AT))


def _watch_context_line(record: dict, now: float | None = None) -> str:
    """The line an agent reads as context. Only today's word counts, by the day the Watch read
    it for, not by when it arrived: a word from an earlier day says nothing about today however
    late it was delivered, and nothing at all is said until a word arrived."""
    state = str(record.get("state") or "")
    day = str(record.get("day") or "")
    if state not in WATCH_STATES or not day or day != _watch_day(now):
        return ""
    if state == "recover":
        return "The owner woke up low on sleep today (Apple Watch: recover). Keep asks light and few."
    return f"The owner slept {state} last night (Apple Watch)."


@app.post("/watch/state")
async def watch_state(request: Request):
    """The phone forwards the Watch's word on how its owner slept, with the day the Watch read
    it for (`day`, as `WatchReadiness.dayKey` writes it). App Bearer only: an agent never writes
    it. The latest word is kept; 422 for anything but the three words, and for a word from
    another day, which is not today's context however late it arrived."""
    _require_bearer(request)
    body = json.loads(await request.body() or b"{}")
    state = str(body.get("state") or "").strip().lower()
    if state not in WATCH_STATES:
        raise HTTPException(status_code=422, detail="state must be rested, normal or recover")
    day = str(body.get("day") or "").strip()
    if day != _watch_day():
        raise HTTPException(status_code=422, detail="day must be today's, as the Watch read it (YYYY-MM-DD)")
    WATCH_STATE_PATH.parent.mkdir(parents=True, exist_ok=True)
    record = {"state": state, "day": day, "updated_at": int(time.time())}
    WATCH_STATE_PATH.write_text(json.dumps(record, indent=1))
    os.chmod(WATCH_STATE_PATH, 0o600)
    return {"ok": True, "state": state, "day": day, "updated_at": record["updated_at"]}


@app.get("/watch/state")
async def watch_state_get(request: Request, x_bridge_sig: str = Header(default="")):
    """The latest word and the line an agent reads, for the app (Bearer) or an agent (HMAC).
    `is_today` is false once the day it was read for has passed."""
    _auth_dual(request, x_bridge_sig, b"")
    record = _load_watch_state()
    updated_at = int(record.get("updated_at") or 0)
    line = _watch_context_line(record)
    return {"state": str(record.get("state") or "") or None,
            "day": str(record.get("day") or "") or None,
            "updated_at": updated_at or None,
            "age_s": int(time.time()) - updated_at if updated_at else None,
            "is_today": bool(line),
            "context_line": line}


@app.post("/schedule")
async def schedule(request: Request, x_bridge_sig: str = Header(default="")):
    raw = await request.body()
    _auth_dual(request, x_bridge_sig, raw)   # agents: HMAC sig; app: dashboard Bearer
    req = ScheduleReq(**json.loads(raw or b"{}"))
    # Validation guards (1f-bis, 2026-09-19): the scheduler fires any persisted
    # entry whose at_iso <= now on its next 20s tick, so an unvalidated body
    # meant a garbage timestamp persisted silently (dropped as malformed at
    # fire time — the call never happens, no error anywhere) and a past
    # timestamp rang Enrique INSTANTLY. Both must fail here, loudly, before
    # anything is persisted. Pinned offline + live by
    # scripts/check_bridge_contract.py (guard probes /schedule#bad / #past).
    try:
        due = datetime.fromisoformat(req.at_iso.strip())
    except ValueError:
        raise HTTPException(status_code=400,
                            detail="at_iso is not a valid ISO-8601 timestamp")
    if due.tzinfo is None:
        due = due.replace(tzinfo=timezone.utc)
    if due <= datetime.now(timezone.utc):
        raise HTTPException(status_code=400,
                            detail="at_iso is in the past (UTC) — refusing to schedule an instant call")
    # Text guards (1g, same seam as /call): an oversized reason persists fine
    # but can NEVER be delivered — at fire time APNs rejects the >4KB payload,
    # the scheduler burns its 10 retries, and the call silently drops. Guarded
    # BEFORE anything is persisted.
    req.reason = _validate_push_text(req.reason, req.scheduled_by)
    item = {"call_id": str(uuid.uuid4())[:8], "at_iso": req.at_iso, "reason": req.reason,
            "scheduled_by": req.scheduled_by, "device_token": _load_env().get("DEVICE_TOKEN", "")}
    items = _load_schedule() + [item]
    _save_schedule(items)
    return {"call_id": item["call_id"], "scheduled": True, "at": req.at_iso}


if not os.environ.get("BRIDGE_NO_SCHEDULER"):
    threading.Thread(target=_scheduler_loop, daemon=True).start()


# ------------------------------------------------------------- feedback -----
# In-app "something is not going correctly" reports from the redesigned iOS
# app. Stored durably (feedback.json), then JARVIS is notified in the
# background via the dashboard's project-task turn engine so the report
# actually LANDS with him (requirement #3), not just with a file.

FEEDBACK_PATH = STATE_DIR / "feedback.json"


def _load_feedback() -> list:
    try:
        return json.loads(FEEDBACK_PATH.read_text())
    except Exception:  # noqa: BLE001
        return []


def _save_feedback(items: list) -> None:
    tmp = FEEDBACK_PATH.with_suffix(".tmp")
    tmp.write_text(json.dumps(items[-500:], indent=1))
    tmp.replace(FEEDBACK_PATH)


def _notify_jarvis_feedback(report: dict) -> None:
    """Fire-and-forget: hand the report to JARVIS via the dashboard turn
    engine (same path the CC project-task button uses). Never raises."""
    import httpx
    try:
        headers = {"Cookie": f"hermes_session_at={_mint_dash_token()}"}
        text = (f'[iOS app feedback — session {report.get("session_id", "?")}]\n'
                f'Category: {report.get("category", "unspecified")}\n'
                f'{report.get("text") or "(no details written)"}')
        httpx.post("http://127.0.0.1:9119/api/control/project/task",
                   json={"project": "jarvis-ios", "text": text},
                   headers=headers, timeout=30.0)
    except Exception as exc:  # noqa: BLE001
        print(f"[bridge] feedback notify failed: {exc}", flush=True)


def _mint_dash_token() -> str:
    """Mint the dashboard basic-provider HMAC access token (same scheme the
    voice gateway uses to call the dashboard over loopback)."""
    import yaml
    try:
        cfg = yaml.safe_load(open(DASH_CONFIG_PATH))
    except Exception:  # noqa: BLE001
        return ""
    ba = (cfg.get("dashboard") or {}).get("basic_auth") or {}
    raw = ba.get("secret", "")
    secret = None
    for decoder in (base64.b64decode, bytes.fromhex):
        try:
            cand = decoder(raw)
            if len(cand) >= 16:
                secret = cand
                break
        except Exception:  # noqa: BLE001
            continue
    if secret is None:
        secret = raw.encode()
    payload = {"sub": ba.get("username", "ios-bridge"),
               "kind": "access", "exp": int(time.time()) + 3600}
    blob = json.dumps(payload, separators=(",", ":")).encode()
    sig = hmac.new(secret, blob, hashlib.sha256).digest()
    return base64.urlsafe_b64encode(blob + sig).decode()


@app.post("/feedback")
async def feedback(request: Request, x_bridge_sig: str = Header(default="")):
    raw = await request.body()
    _auth_dual(request, x_bridge_sig, raw)   # app: dashboard Bearer; agents: HMAC
    body = json.loads(raw or b"{}")
    session_id = str(body.get("session_id") or "")[:120]
    category = str(body.get("category") or "something went wrong")[:80]
    text = str(body.get("text") or "")[:4000]
    message_id = body.get("message_id")
    if not session_id and not text:
        raise HTTPException(status_code=400,
                            detail="feedback needs a session_id and/or text")
    report = {
        "id": str(uuid.uuid4())[:8],
        "ts": time.time(),
        "session_id": session_id,
        "message_id": message_id if isinstance(message_id, int) else None,
        "category": category,
        "text": text,
    }
    items = _load_feedback()
    items.append(report)
    _save_feedback(items)
    threading.Thread(target=_notify_jarvis_feedback, args=(report,), daemon=True).start()
    return {"ok": True, "id": report["id"], "notified": True}


@app.get("/feedback/list")
async def feedback_list(request: Request, x_bridge_sig: str = Header(default="")):
    raw = await request.body()
    _auth_dual(request, x_bridge_sig, raw)
    items = _load_feedback()
    return {"items": items[-100:], "total": len(items)}


# ---------------------------------------------------------------------------
# Bot routing (the JARVIS profiles rollout, 2026-10-22). The app's first message in a
# new default-profile chat comes here; the reply names the specialist profile that should
# own the chat, or "general". Auth: the app's dashboard Bearer or an agent's HMAC sig.
def _session_api(switch: str = "router"):
    """The session code's `api` module when `switch` is on for the iPhone app, else None. Never raises."""
    try:
        if not os.path.isdir(os.path.join(SESSION_PATH, "jarvis_session")):
            return None
        if SESSION_PATH not in sys.path:
            sys.path.append(SESSION_PATH)
        from jarvis_session import api
        return api if api.enabled("hermex", switch) is True else None
    except (Exception, SystemExit) as exc:  # noqa: BLE001
        print(f"[bridge] session code ({switch}) not usable: {type(exc).__name__}", flush=True)
        return None


def _session_route(text: str, current: str, body: dict) -> dict | None:
    """The session router's answer in this route's reply shape, or None when the CLI should answer.
    A chat it does not move is `general`, whatever the confidence: the app moves at 0.7, the router
    decides at its own, higher threshold."""
    api = _session_api()
    if api is None:
        return None
    chat_id = str(body.get("chat_id") or "")[:120] or None
    try:
        data = api.route(text, "hermex", current or "default", chat_id,
                         attachments=body.get("attachments") is True)
        moves = data["move"] is True and bool(data["profile"])
        return {"profile": str(data["profile"]) if moves else "general", "confidence": float(data["confidence"]),
                "reason": str(data["reason"] or "")[:120], "title": (data["title"] or None) if moves else None}
    except (Exception, SystemExit) as exc:  # noqa: BLE001
        print(f"[bridge] session router failed: {type(exc).__name__}", flush=True)
        return {"profile": "general", "confidence": 0.0, "reason": "router failed", "title": None}


@app.post("/route")
async def route(request: Request, x_bridge_sig: str = Header(default="")):
    raw = await request.body()
    _auth_dual(request, x_bridge_sig, raw)   # app: dashboard Bearer; agents: HMAC
    body = json.loads(raw or b"{}")
    text = str(body.get("text") or "").strip()[:2000]
    if not text:
        raise HTTPException(status_code=400, detail="route needs text")
    current = str(body.get("profile") or "").strip()[:64]
    answer = await asyncio.to_thread(_session_route, text, current, body)
    if answer is not None:
        return answer
    args = [ROUTE_BIN] + (["--current", current] if current else []) + [text]
    # The router hedges Z.AI and Fireworks and falls back to keywords; a short per-call cap
    # keeps the whole answer inside the app's wait.
    env = dict(os.environ, HOME=os.environ.get("HOME") or "/root", JARVIS_CLASSIFY_TIMEOUT="5")

    def run() -> subprocess.CompletedProcess:
        return subprocess.run(args, capture_output=True, text=True, timeout=ROUTE_TIMEOUT_S, env=env)

    try:
        proc = await asyncio.to_thread(run)
        line = (proc.stdout or "").strip().splitlines()[-1]
        data = json.loads(line)
    except (subprocess.TimeoutExpired, FileNotFoundError, IndexError, ValueError, OSError) as exc:
        raise HTTPException(status_code=503, detail=f"router unavailable: {type(exc).__name__}")
    profile = str(data.get("profile") or "general")
    try:
        confidence = float(data.get("confidence", 0.0))
    except (TypeError, ValueError):
        confidence = 0.0
    return {"profile": profile, "confidence": confidence,
            "reason": str(data.get("reason") or "")[:120], "title": data.get("title")}


def _session_undo(chat_id: str) -> bool | None:
    """Tells the session router that its move of this chat was wrong. None: not available."""
    api = _session_api()
    if api is None:
        return None
    try:
        return bool(api.route_undo(chat_id))
    except (Exception, SystemExit) as exc:  # noqa: BLE001
        print(f"[bridge] route undo failed: {type(exc).__name__}", flush=True)
        return None


@app.post("/route/undo")
async def route_undo(request: Request, x_bridge_sig: str = Header(default="")):
    raw = await request.body()
    _auth_dual(request, x_bridge_sig, raw)
    chat_id = str(json.loads(raw or b"{}").get("chat_id") or "").strip()[:120]
    if not chat_id:
        raise HTTPException(status_code=400, detail="undo needs chat_id")
    undone = await asyncio.to_thread(_session_undo, chat_id)
    if undone is None:
        raise HTTPException(status_code=503, detail="undo is not available")
    return {"undone": undone}


def _session_continue(chat_id: str, to_role: str, brief: str) -> tuple[int, dict | str]:
    """(200, the reply), or the status and words of a refusal."""
    api = _session_api("session")   # the switch that makes JARVIS offer the button
    if api is None:
        return 503, "continue is not available"
    try:
        data = api.continue_in(chat_id, to_role, brief)
        if data is None:
            return 422, "unknown specialist, or nothing to hand over"
        roles = (api.current_release() or {}).get("roles") or {}
        title = str((roles.get(data["role"]) or {}).get("title") or data["role"])
        return 200, {"profile": str(data["profile"]), "title": title, "seed_message": str(data["seed_message"])}
    except (Exception, SystemExit) as exc:  # noqa: BLE001
        print(f"[bridge] continue failed: {type(exc).__name__}", flush=True)
        return 503, "continue is not available"


@app.post("/continue")
async def continue_in(request: Request, x_bridge_sig: str = Header(default="")):
    raw = await request.body()
    _auth_dual(request, x_bridge_sig, raw)
    body = json.loads(raw or b"{}")
    chat_id, to_role, brief = (str(body.get(k) or "").strip() for k in ("chat_id", "to_role", "brief"))
    if not (chat_id and to_role and brief):
        raise HTTPException(status_code=400, detail="continue needs chat_id, to_role and brief")
    status, answer = await asyncio.to_thread(_session_continue, chat_id, to_role, brief)
    if status != 200:
        raise HTTPException(status_code=status, detail=answer)
    return answer


# ---------------------------------------------------------------------------
# Approvals: human in the loop (2026-11-12). An agent files a decision for Enrique, he answers on
# the app's Approvals page, the system runs the approved action and wakes the agent. The store and
# every rule live in the box CLI `jarvis-approval` (JARVIS-V2 services/approvals); these routes are
# only transport:
#   GET  /approvals                  app Bearer or agent HMAC: what is waiting, what was answered
#   POST /approvals/{id}/decision    APP ONLY: {decision, signature, exp, input?, note?}. The answer is
#                                    signed on the phone and verified by the CLI. An agent's HMAC is
#                                    refused here on purpose: an agent must never answer for him.
#   POST /approvals/register         APP ONLY: {alert_token?, signing_key?}
#   POST /approvals/notify           AGENT ONLY (HMAC): {event, title?, body?, badge, id?} -> alert push
import re as _re

APPROVAL_ARGV = [os.environ.get("BRIDGE_APPROVAL_BIN", "/usr/local/bin/jarvis-approval")]
APPROVAL_TIMEOUT_S = float(os.environ.get("BRIDGE_APPROVAL_TIMEOUT_S", "20"))
_APPROVAL_STATUS = {"invalid": 422, "limit": 422, "not_found": 404, "conflict": 409, "signature": 403}


def _require_bearer(request: Request) -> None:
    bearer = (request.headers.get("authorization") or "").removeprefix("Bearer ").strip()
    if not bearer or not _bearer_valid(bearer):
        raise HTTPException(401, "this route takes the app's sign-in only")


def _approval_cli(args: list, stdin: str | None = None) -> dict:
    """Run `jarvis-approval <args>` and return its JSON line ({"ok": bool, ...})."""
    try:
        proc = subprocess.run(APPROVAL_ARGV + args, input=stdin, capture_output=True, text=True,
                              timeout=APPROVAL_TIMEOUT_S, env=dict(os.environ, HOME=os.environ.get("HOME") or "/root"))
        data = json.loads((proc.stdout or "").strip().splitlines()[-1])
    except (subprocess.TimeoutExpired, FileNotFoundError, IndexError, ValueError, OSError) as exc:
        raise HTTPException(status_code=503, detail=f"approvals unavailable: {type(exc).__name__}")
    if not isinstance(data, dict):
        raise HTTPException(status_code=503, detail="approvals unavailable: bad answer")
    return data


def _approval_result(data: dict) -> dict:
    if not data.get("ok"):
        raise HTTPException(status_code=_APPROVAL_STATUS.get(str(data.get("code")), 422),
                            detail=str(data.get("message") or "refused")[:300])
    return data


def _send_alert(payload: dict, collapse_id: str = "") -> bool:
    """Send an ordinary (alert) push: banner, sound and/or app-icon badge. Same APNs key as the
    VoIP pushes, the app's own topic. Loud on failure like _send_voip, never raises."""
    cfg = _load_env()
    return _apns_alert_push(payload, cfg.get("ALERT_DEVICE_TOKEN", ""),
                            cfg.get("APNS_BUNDLE_ID", "com.enriquecodes.jarvis"), "LAST_ALERT_ERROR",
                            collapse_id=collapse_id)


def _apns_alert_push(payload: dict, device_token: str, topic: str, error_key: str,
                     priority: str = "10", collapse_id: str = "", what: str = "alert") -> bool:
    """One non-VoIP push to `device_token` on `topic`, through the same APNs key as the VoIP
    pushes. A failure is logged and recorded under `error_key`; never raises."""
    cfg = _load_env()
    key_id, team_id = cfg.get("APNS_KEY_ID"), cfg.get("APNS_TEAM_ID")
    p8 = Path(cfg.get("APNS_P8_PATH", ""))
    if not (key_id and team_id and p8.exists()):
        print(f"[bridge] APNs not configured yet; would {what} {payload.get('aps')}")
        return False
    if not device_token:
        print(f"[bridge] {what} push skipped: no token registered yet for {topic}")
        return False
    import jwt  # pyjwt
    from httpx import Client
    provider = jwt.encode({"iss": team_id, "iat": int(time.time())}, p8.read_text(), algorithm="ES256", headers={"kid": key_id})
    headers = {"authorization": f"bearer {provider}", "apns-topic": topic,
               "apns-push-type": "alert", "apns-priority": priority}
    if collapse_id:
        headers["apns-collapse-id"] = collapse_id
    host = "api.sandbox.push.apple.com" if cfg.get("APNS_SANDBOX", "1") == "1" else "api.push.apple.com"
    try:
        with Client(http2=True, timeout=10) as c:
            r = c.post(f"https://{host}/3/device/{device_token}", headers=headers, json=payload)
    except Exception as e:  # noqa: BLE001
        print(f"[bridge] APNs {what} TRANSPORT ERROR: {type(e).__name__}: {e} (host={host})")
        _save_env_key(error_key, f"transport {type(e).__name__} at {int(time.time())}")
        return False
    if r.status_code == 200:
        _save_env_key(error_key, "")
        return True
    try:
        reason = r.json().get("reason", "")
    except Exception:  # noqa: BLE001
        reason = (r.text or "")[:120]
    print(f"[bridge] APNs {what} REJECTED: HTTP {r.status_code} {reason} (topic={topic}, host={host})")
    _save_env_key(error_key, f"{r.status_code} {reason} at {int(time.time())}")
    return False


@app.get("/approvals")
async def approvals_list(request: Request, x_bridge_sig: str = Header(default="")):
    raw = await request.body()
    _auth_dual(request, x_bridge_sig, raw)
    data = _approval_result(await asyncio.to_thread(_approval_cli, ["list", "--json"]))
    data["alert_registered"] = bool(_load_env().get("ALERT_DEVICE_TOKEN"))
    return data


@app.post("/approvals/{approval_id}/decision")
async def approvals_decision(approval_id: str, request: Request):
    raw = await request.body()
    _require_bearer(request)          # the app only; an agent signature is not accepted here
    if not _re.fullmatch(r"(?:[Aa]-)?\d{1,9}", approval_id):
        raise HTTPException(status_code=404, detail="no such approval")
    body = json.loads(raw or b"{}")
    decision = str(body.get("decision") or "")
    if decision not in ("approve", "deny", "retry"):
        raise HTTPException(status_code=422, detail="decision must be approve, deny or retry")
    try:
        exp = int(body.get("exp") or 0)
    except (TypeError, ValueError):
        exp = 0
    args = ["decide", approval_id, decision, "--sig=" + str(body.get("signature") or ""), "--exp=" + str(exp),
            "--via=app", "--json"]
    note = " ".join(str(body.get("note") or "").split())[:240]
    if note:
        args.append("--note=" + note)
    text = body.get("input")
    stdin = None
    if isinstance(text, str) and text.strip():
        args.append("--input-stdin")     # the pasted text travels on stdin, never on a command line
        stdin = text.strip()[:4000]
    return _approval_result(await asyncio.to_thread(_approval_cli, args, stdin))


@app.post("/approvals/register")
async def approvals_register(request: Request):
    raw = await request.body()
    _require_bearer(request)
    body = json.loads(raw or b"{}")
    out: dict = {"ok": True}
    token = str(body.get("alert_token") or "").strip().lower()
    if token:
        if not _re.fullmatch(r"[0-9a-f]{64,200}", token):
            raise HTTPException(status_code=400, detail="alert_token must be the APNs device token as lowercase hex")
        _save_env_key("ALERT_DEVICE_TOKEN", token)
        out["alert_registered"] = True
    key = str(body.get("signing_key") or "").strip()
    if key:
        before = (await asyncio.to_thread(_approval_cli, ["key", "show", "--json"])).get("keys", {}).get("phone")
        data = _approval_result(await asyncio.to_thread(_approval_cli, ["key", "set", "--name=phone", "--pub=" + key, "--json"]))
        out["key_fingerprint"] = data.get("fingerprint")
        if before and before != out["key_fingerprint"]:
            # A changed signing key is never silent: he is told on the phone that holds the new one.
            note = {"aps": {"alert": {"title": "JARVIS approvals",
                                      "body": f"The signing key changed ({out['key_fingerprint']}). "
                                              "If that was not you reinstalling the app, tell JARVIS."},
                            "sound": "default"}}
            threading.Thread(target=_send_alert, args=(note,), daemon=True).start()
    return out


@app.post("/approvals/notify")
async def approvals_notify(request: Request, x_bridge_sig: str = Header(default="")):
    raw = await request.body()
    _auth(x_bridge_sig, raw)          # the box's own scripts only
    body = json.loads(raw or b"{}")
    event = str(body.get("event") or "badge")[:24]
    try:
        badge = max(0, int(body.get("badge") or 0))
    except (TypeError, ValueError):
        badge = 0
    aps: dict = {"badge": badge}
    if event != "badge":
        aps.update({"alert": {"title": str(body.get("title") or "JARVIS")[:60], "body": str(body.get("body") or "")[:200]},
                    "sound": "default", "thread-id": "jarvis-approvals"})
    payload = {"aps": aps, "jarvis": {"kind": "approval", "event": event, "id": str(body.get("id") or "")[:16]}}
    pushed = await asyncio.to_thread(_send_alert, payload, "jarvis-approvals-badge" if event == "badge" else "")
    return {"ok": True, "pushed": pushed}


# ---------------------------------------------------------------------------
# Live Activities (2026-12-02). The app draws a chat's Lock Screen / Dynamic Island card itself
# while it is in front. Once iOS suspends it only a push can change the card, and without one it
# froze on its last state ("Thinking", forever). The app now hands each activity's push token
# here, and one watcher thread keeps the card true until the turn ends:
#   POST /activities/register   APP ONLY: {owner, session_id, token, profile?, title?, started_at?}
#   POST /activities/retire     APP ONLY: {owner}
# The app sends the activity's id, the stored session key and the token; the Profile is looked up
# in the session stores, and an alert names the session by its stored title.
# What a session is doing comes from the dashboard's own `session.active_list` (the same read the
# app's Sessions list shows) and, when the session is not listed or the socket is down, from the
# newest row of the session's messages in the profile's state.db. The pushed `content-state` is the
# wire shape the app already decodes (`AgentRunActivityAttributes.ContentState`):
#   {"v": 1, "status": running|waiting|done|failed, "tool"?, "tool_calls"?, "started_at"?, "updated_at"}
# (`started_at` only when the registration carried one: the app otherwise keeps its own.)
import math as _math
import sqlite3 as _sqlite3

ACTIVITIES_PATH = STATE_DIR / "activities.json"
HERMES_HOME = Path(os.environ.get("BRIDGE_HERMES_HOME", "/root/.hermes"))
DASH_URL = os.environ.get("BRIDGE_DASH_URL", "http://127.0.0.1:9119").rstrip("/")
ACTIVITY_TICK_S = 3.0
# A turn the session store still shows as running, with no row for this long and no live runtime
# to ask, is unknown: nothing more is pushed and the card's own stale date takes over.
ACTIVITY_DB_STALE_S = 1800.0
# Without a live runtime to ask, how long a just-registered activity whose session's newest row
# is still the PREVIOUS turn's final one counts as running, before the store is believed.
ACTIVITY_FIRST_ROW_WAIT_S = 120.0
# A session no store holds yet (a new chat's first row is still to be written) and no live
# runtime lists: it counts as running this long after its activity registered, then as done.
ACTIVITY_NO_ROW_WAIT_S = 60.0
ACTIVITY_HEARTBEAT_S = 240.0
# A change of tool alone (the status did not move) is pushed at low priority and at most this
# often: Apple budgets priority-10 Live Activity pushes, and an agent can run a tool a second.
ACTIVITY_TOOL_GAP_S = 10.0
ACTIVITY_MAX_AGE_S = 8 * 3600.0     # ActivityKit ends an activity after eight hours
ACTIVITY_STALE_DATE_S = 900
ACTIVITY_DISMISS_S = 300
# A goal continuation or a background job's notice starts the next turn within about two
# seconds of a turn's end, so the end is pushed only once two ticks in a row saw it.
ACTIVITY_DONE_TICKS = 2
ACTIVITY_END_ATTEMPTS = 5
ACTIVITY_MAX_RECORDS = 32
ACTIVITY_LINEAGE_HOPS = 8

_ACT_LOCK = threading.RLock()
_ACT_SESSION_RE = _re.compile(r"[A-Za-z0-9_.:-]{1,128}")
_ACT_PROFILE_RE = _re.compile(r"[A-Za-z0-9_][A-Za-z0-9_.-]{0,63}")
_ACT_TOKEN_RE = _re.compile(r"[0-9a-f]{64,400}")


def _activity_now() -> float:
    return time.time()


def _activities_load() -> dict:
    try:
        data = json.loads(ACTIVITIES_PATH.read_text() or "{}")
    except Exception:  # noqa: BLE001  (no file yet, or an unreadable one: start empty)
        return {}
    items = data.get("activities") if isinstance(data, dict) else None
    out: dict = {}
    for owner, rec in (items.items() if isinstance(items, dict) else []):
        if isinstance(rec, dict) and rec.get("token") and rec.get("session_id"):
            rec["owner"] = owner
            rec.setdefault("profile", None)
            out[owner] = rec
    return out


def _activities_save() -> None:
    """Mirror the records to activities.json (0600, atomic). Best-effort: a failed write costs
    only the records' survival across a restart. The caller holds `_ACT_LOCK`."""
    try:
        ACTIVITIES_PATH.parent.mkdir(parents=True, exist_ok=True)
        tmp = ACTIVITIES_PATH.with_suffix(".tmp")
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "w") as f:
            f.write(json.dumps({"version": 1, "activities": _ACTIVITIES}, indent=1))
        os.chmod(tmp, 0o600)
        tmp.replace(ACTIVITIES_PATH)
    except Exception as e:  # noqa: BLE001
        print(f"[bridge] activities: state write failed (non-fatal): {type(e).__name__}: {e}", flush=True)


_ACTIVITIES: dict = _activities_load()


def _activity_count() -> int:
    with _ACT_LOCK:
        return len(_ACTIVITIES)


def _activity_body(raw: bytes) -> dict:
    try:
        body = json.loads(raw or b"{}")
    except ValueError:
        raise HTTPException(status_code=400, detail="the body must be JSON")
    if not isinstance(body, dict):
        raise HTTPException(status_code=400, detail="the body must be a JSON object")
    return body


def _activity_owner(value) -> str:
    owner = value.strip() if isinstance(value, str) else ""
    if not (1 <= len(owner) <= 128) or any(ord(c) < 32 or ord(c) == 127 for c in owner):
        raise HTTPException(status_code=400, detail="owner must be the activity's id (1 to 128 characters)")
    return owner


def _activity_fields(body: dict, now: float) -> dict:
    """The validated fields of a registration; 400 with what is wrong otherwise."""
    owner = _activity_owner(body.get("owner"))
    session_id = body.get("session_id")
    if not isinstance(session_id, str) or not _ACT_SESSION_RE.fullmatch(session_id):
        raise HTTPException(status_code=400, detail="session_id must be the stored session key")
    # The app's registrar knows the session, not its Profile: absent or empty, it is looked up.
    profile = body.get("profile")
    if profile is None or profile == "":
        profile = None
    elif not isinstance(profile, str) or not _ACT_PROFILE_RE.fullmatch(profile):
        raise HTTPException(status_code=400, detail="profile must be a Profile name")
    token = body.get("token")
    token = token.strip().lower() if isinstance(token, str) else ""
    if not _ACT_TOKEN_RE.fullmatch(token):
        raise HTTPException(status_code=400, detail="token must be the activity's push token as hex")
    fields = {"owner": owner, "session_id": session_id, "profile": profile, "token": token}
    # Both optional, and kept only when sent: an alert otherwise names the session by its stored
    # title, and a start the bridge made up would make the Lock Screen timer jump.
    title = body.get("title")
    if title is not None:
        if not isinstance(title, str):
            raise HTTPException(status_code=400, detail="title must be text")
        if title.strip():
            fields["title"] = _one_line(title)
    started = body.get("started_at")
    if started is not None:
        if isinstance(started, bool) or not isinstance(started, (int, float)) or not _math.isfinite(started) or started <= 0:
            raise HTTPException(status_code=400, detail="started_at must be unix seconds")
        fields["started_at"] = min(float(started), now)
    return fields


def _one_line(text, limit: int = 80) -> str:
    return " ".join(str(text or "").split())[:limit]


@app.post("/activities/register")
async def activities_register(request: Request):
    raw = await request.body()
    _require_bearer(request)          # the app only: an activity's token comes from the phone
    now = _activity_now()
    fields = _activity_fields(_activity_body(raw), now)
    owner = fields["owner"]
    if fields["profile"] is None:
        with _ACT_LOCK:
            known = _ACTIVITIES.get(owner) or {}
        if known.get("session_id") == fields["session_id"] and known.get("profile"):
            fields["profile"] = known["profile"]
        else:
            # None when no store holds the session yet (a new chat's first row is still to be
            # written): the registration stands, and the watcher looks again on its ticks.
            fields["profile"] = await asyncio.to_thread(_activity_find_profile, fields["session_id"])
    with _ACT_LOCK:
        previous = _ACTIVITIES.get(owner)
        # One activity per session: a newer one for the same session takes over its pushes.
        for other in [o for o, r in _ACTIVITIES.items() if o != owner and r.get("session_id") == fields["session_id"]
                      and (not r.get("profile") or not fields["profile"] or r.get("profile") == fields["profile"])]:
            del _ACTIVITIES[other]
        # A re-registration (a rotated token, a key a compression moved) keeps what was sent.
        rec = dict(previous) if previous else {"registered_at": now, "title": "", "started_at": None}
        rec.update(fields)
        rec.update({"fail_count": 0, "retry_at": 0.0})
        _ACTIVITIES[owner] = rec
        while len(_ACTIVITIES) > ACTIVITY_MAX_RECORDS:
            oldest = min(_ACTIVITIES, key=lambda o: float(_ACTIVITIES[o].get("registered_at") or 0))
            del _ACTIVITIES[oldest]
        _activities_save()
    return {"ok": True}


@app.post("/activities/retire")
async def activities_retire(request: Request):
    raw = await request.body()
    _require_bearer(request)
    try:
        owner = json.loads(raw or b"{}").get("owner")
    except (ValueError, AttributeError):
        owner = None
    with _ACT_LOCK:
        if isinstance(owner, str) and _ACTIVITIES.pop(owner.strip(), None) is not None:
            _activities_save()
    return {"ok": True}


# --- what the session is doing ------------------------------------------------------------------

def _activity_db_path(profile: str) -> Path:
    return HERMES_HOME / "state.db" if profile == "default" else HERMES_HOME / "profiles" / profile / "state.db"


def _activity_find_profile(session_id: str) -> str | None:
    """The Profile whose session store holds `session_id`: the default one first, then each
    `profiles/<name>/state.db` by name. None when none has it (yet), or none can be read."""
    stores = [("default", HERMES_HOME / "state.db")]
    try:
        stores += [(p.parent.name, p) for p in sorted((HERMES_HOME / "profiles").glob("*/state.db"))
                   if _ACT_PROFILE_RE.fullmatch(p.parent.name) and p.parent.name != "default"]
    except OSError:
        pass
    for name, path in stores:
        try:
            if not path.is_file():
                continue
            db = _sqlite3.connect(path.resolve().as_uri() + "?mode=ro", uri=True, timeout=2)
            try:
                found = db.execute("select 1 from sessions where id = ?", (session_id,)).fetchone()
            finally:
                db.close()
        except (_sqlite3.Error, OSError):
            continue
        if found:
            return name
    return None


def _first_tool_name(raw) -> str | None:
    """The first call's function name in an assistant row's `tool_calls`; None when it has none."""
    try:
        calls = json.loads(raw) if isinstance(raw, (str, bytes)) else raw
    except ValueError:
        return None
    if isinstance(calls, dict):
        calls = [calls]
    for call in calls if isinstance(calls, list) else []:
        if not isinstance(call, dict):
            continue
        function = call.get("function")
        name = (function.get("name") if isinstance(function, dict) else None) or call.get("name")
        if isinstance(name, str) and name.strip():
            return name.strip()[:64]
    return None


def _has_tool_calls(raw) -> bool:
    if raw is None or (isinstance(raw, (str, bytes)) and raw.strip() in ("", "[]", "null", b"", b"[]", b"null")):
        return False
    try:
        return bool(json.loads(raw) if isinstance(raw, (str, bytes)) else raw)
    except ValueError:
        return True        # unreadable, but something was called


def _activity_db_state(profile: str, session_id: str) -> dict | None:
    """What the profile's session store says about `session_id`, read-only:
    {"tip", "state": running|done, "tool", "ts", "tool_calls", "title"}. `tip` is the session a
    legacy compression moved the chat to (followed through `end_reason == 'compression'`). The
    turn is done when the newest message row is an assistant's with no tool calls and a
    `finish_reason` of stop or length; an interim assistant row has none. `title` is the
    session's stored title on one line ("" without one). None when the store or the session
    can't be read."""
    path = _activity_db_path(profile)
    if not path.is_file():
        return None
    db = _sqlite3.connect(path.resolve().as_uri() + "?mode=ro", uri=True, timeout=2)
    try:
        tip, hops = session_id, 0
        while True:
            row = db.execute("select end_reason from sessions where id = ?", (tip,)).fetchone()
            if row is None:
                if hops == 0:
                    return None
                break
            if row[0] != "compression" or hops >= ACTIVITY_LINEAGE_HOPS:
                break
            child = db.execute("select id from sessions where parent_session_id = ? order by started_at desc, id desc limit 1",
                               (tip,)).fetchone()
            if child is None:
                break
            tip, hops = child[0], hops + 1
        count = db.execute("select tool_call_count from sessions where id = ?", (tip,)).fetchone()
        newest = db.execute("select role, tool_calls, finish_reason, timestamp from messages where session_id = ? "
                            "order by id desc limit 1", (tip,)).fetchone()
        title = ""
        try:
            for key in dict.fromkeys((tip, session_id)):
                named = db.execute("select title from sessions where id = ?", (key,)).fetchone()
                if named and isinstance(named[0], str) and named[0].strip():
                    title = _one_line(named[0])
                    break
        except _sqlite3.Error:
            pass                    # a store without the column: the alert says JARVIS
    finally:
        db.close()
    state, tool, ts = "running", None, None
    if newest is not None:
        role, calls, finish, ts = newest
        if role == "assistant":
            if _has_tool_calls(calls):
                tool = _first_tool_name(calls)
            elif finish in ("stop", "length"):
                state = "done"
        ts = float(ts) if isinstance(ts, (int, float)) else None
    return {"tip": tip, "state": state, "tool": tool, "ts": ts,
            "tool_calls": int(count[0]) if count and isinstance(count[0], (int, float)) else 0, "title": title}


_LIVE_RANK = {"waiting": 3, "working": 2, "streaming": 2, "starting": 2, "resuming": 2, "idle": 1}


def _activity_live_map(items) -> dict:
    """`session.active_list`'s items as {stored session key: status}. Of several runtimes on one
    session a waiting one wins, then a busy one."""
    out: dict = {}
    for item in items if isinstance(items, list) else []:
        if not isinstance(item, dict):
            continue
        key, status = str(item.get("session_key") or ""), str(item.get("status") or "")
        if key and (key not in out or _LIVE_RANK.get(status, 0) > _LIVE_RANK.get(out[key], 0)):
            out[key] = status
    return out


def _dash_ws_ticket() -> str:
    """A one-use ticket for the dashboard socket, asked for with a token this box mints
    (`_mint_dash_token`): as a Bearer, else as the access cookie the feedback notifier sends."""
    import httpx
    token = _mint_dash_token()
    if not token:
        raise RuntimeError("no dashboard secret")
    status = 0
    for headers in ({"Authorization": f"Bearer {token}"}, {"Cookie": f"hermes_session_at={token}"}):
        r = httpx.post(DASH_URL + "/api/auth/ws-ticket", headers=headers, json={}, timeout=5.0)
        status = r.status_code
        if status == 200:
            ticket = (r.json() or {}).get("ticket")
            if ticket:
                return str(ticket)
    raise RuntimeError(f"ws-ticket refused (HTTP {status})")


class _DashSocket:
    """The watcher thread's one JSON-RPC socket to the dashboard: kept across ticks, reopened
    with a backoff, closed when no activity is registered. Not thread-safe. Every failure, a
    missing `websockets` package included, is "no live read": the watcher then goes by the
    session store alone."""

    def __init__(self):
        self.ws = None
        self.rid = 0
        self.fails = 0
        self.retry_at = 0.0
        self.why = ""

    def close(self) -> None:
        ws, self.ws = self.ws, None
        if ws is not None:
            try:
                ws.close()
            except Exception:  # noqa: BLE001
                pass

    def statuses(self, now: float) -> dict | None:
        """{stored session key: status} for every live session, or None when it can't be read."""
        if self.ws is None:
            if now < self.retry_at:
                return None
            try:
                self._open()
            except Exception as e:  # noqa: BLE001  (ImportError included)
                self._failed(now, e)
                return None
        try:
            result = self._call("session.active_list", {})
        except Exception as e:  # noqa: BLE001
            self.close()
            self._failed(now, e)
            return None
        if self.fails:
            print("[bridge] activities: dashboard socket is back", flush=True)
        self.fails, self.retry_at, self.why = 0, 0.0, ""
        return _activity_live_map(result.get("sessions"))

    def _failed(self, now: float, error: Exception) -> None:
        self.fails += 1
        self.retry_at = now + min(60.0, ACTIVITY_TICK_S * 2 ** min(self.fails, 5))
        why = f"{type(error).__name__}: {error}"[:160]
        if why != self.why:        # said once per cause, not once per tick
            self.why = why
            print(f"[bridge] activities: no live read from the dashboard ({why}); going by the session store", flush=True)

    def _open(self) -> None:
        from websockets.sync.client import connect      # lazy: the bridge runs without the package
        ticket = _dash_ws_ticket()
        scheme, _, rest = DASH_URL.partition("://")
        url = ("wss" if scheme == "https" else "ws") + "://" + rest + "/api/ws?ticket=" + ticket
        self.ws = connect(url, open_timeout=5, close_timeout=2, max_size=16 << 20)

    def _call(self, method: str, params: dict, timeout: float = 5.0) -> dict:
        """One request's result. Events, which arrive interleaved, are read past: that also drains
        whatever the dashboard sent since the last tick."""
        self.rid += 1
        rid = self.rid
        self.ws.send(json.dumps({"jsonrpc": "2.0", "id": rid, "method": method, "params": params}))
        deadline = time.monotonic() + timeout
        while True:
            left = deadline - time.monotonic()
            if left <= 0:
                raise TimeoutError(f"{method} timed out")
            frame = json.loads(self.ws.recv(timeout=left))
            if not isinstance(frame, dict):
                continue
            if frame.get("id") == rid and "method" not in frame:
                if frame.get("error"):
                    raise RuntimeError(f"{method}: {str(frame['error'])[:120]}")
                result = frame.get("result")
                return result if isinstance(result, dict) else {}
            if "id" in frame and frame.get("method") not in (None, "event"):
                # A question from the host (an approval, say): this client answers none.
                self.ws.send(json.dumps({"jsonrpc": "2.0", "id": frame["id"],
                                         "error": {"code": -32601, "message": "not handled here"}}))


_DASH = _DashSocket()


def _activity_live_statuses(now: float) -> dict | None:
    return _DASH.statuses(now)


def _activity_live_close() -> None:
    _DASH.close()


def _resolve_activity_status(live: str | None, db_state: str | None, db_age_s: float | None,
                             registered_age_s: float | None = None) -> str:
    """running | waiting | done | stale for one activity. `live` is the dashboard's status for
    the session (None when it is not listed or the socket is down), which wins. Without it the
    session store decides: a turn it shows running with no row for `ACTIVITY_DB_STALE_S` is
    `stale` (nothing is known, so nothing is pushed). A session no store holds (`db_state` None:
    a new chat's first row is still to be written, or its Profile is not found yet) runs for
    the first `ACTIVITY_NO_ROW_WAIT_S` after the activity registered, and is done after that."""
    if live in ("working", "streaming", "starting", "resuming"):
        return "running"
    if live == "waiting":
        return "waiting"
    if live == "idle":
        return "done"
    if db_state == "done":
        return "done"
    if db_state == "running":
        return "running" if db_age_s is not None and db_age_s <= ACTIVITY_DB_STALE_S else "stale"
    if registered_age_s is None:
        return "stale"
    return "running" if registered_age_s <= ACTIVITY_NO_ROW_WAIT_S else "done"


# --- the push -----------------------------------------------------------------------------------

def _activity_content_state(status: str, tool: str | None, tool_calls: int, started_at: float | None, now: float) -> dict:
    """The state as the phone decodes it. `started_at` only when the registration carried one:
    without it the app keeps the start its activity began with, and a start made up here would
    make the Lock Screen timer jump."""
    state: dict = {"v": 1, "status": status}
    if tool:
        state["tool"] = tool
    if tool_calls > 0:
        state["tool_calls"] = int(tool_calls)
    if started_at:
        state["started_at"] = float(started_at)
    state["updated_at"] = float(now)
    return state


def _activity_aps(event: str, content_state: dict, now: float, alert: dict | None = None) -> dict:
    aps: dict = {"timestamp": int(now), "event": event, "content-state": content_state}
    if event == "end":
        aps["dismissal-date"] = int(now) + ACTIVITY_DISMISS_S
    else:
        aps["stale-date"] = int(now) + ACTIVITY_STALE_DATE_S
    if alert:
        aps["alert"] = alert
    return aps


def _activity_apns_request(cfg: dict, token: str, aps: dict, priority: int) -> tuple[str, dict, dict]:
    """(url, headers without the provider token, body) of one Live Activity push."""
    host = "api.sandbox.push.apple.com" if cfg.get("APNS_SANDBOX", "1") == "1" else "api.push.apple.com"
    headers = {"apns-topic": cfg.get("APNS_BUNDLE_ID", "com.enriquecodes.jarvis") + ".push-type.liveactivity",
               "apns-push-type": "liveactivity", "apns-priority": str(int(priority))}
    return f"https://{host}/3/device/{token}", headers, {"aps": aps}


_APNS_PROVIDER: dict = {"token": "", "at": 0.0, "for": ""}
_ACTIVITY_ERROR: dict = {"last": None}
_ACTIVITY_GONE = ("BadDeviceToken", "Unregistered", "ExpiredToken")


def _apns_provider_token(key_id: str, team_id: str, p8: Path) -> str:
    """The provider JWT, reused for half an hour: Apple refuses tokens minted too often."""
    now, ident = time.time(), f"{key_id}:{team_id}:{p8}"
    if not _APNS_PROVIDER["token"] or _APNS_PROVIDER["for"] != ident or now - _APNS_PROVIDER["at"] > 1800:
        import jwt  # pyjwt
        _APNS_PROVIDER.update(token=jwt.encode({"iss": team_id, "iat": int(now)}, p8.read_text(), algorithm="ES256",
                                               headers={"kid": key_id}), at=now)
        _APNS_PROVIDER["for"] = ident
    return _APNS_PROVIDER["token"]


def _note_activity_error(value: str) -> None:
    """LAST_ACTIVITY_ERROR in apns.env, written only when it changes."""
    if _ACTIVITY_ERROR["last"] == value:
        return
    _ACTIVITY_ERROR["last"] = value
    try:
        _save_env_key("LAST_ACTIVITY_ERROR", value)
    except Exception as e:  # noqa: BLE001
        print(f"[bridge] activities: could not record the push error (non-fatal): {e}", flush=True)


def _send_activity_push(token: str, aps: dict, priority: int = 10) -> str:
    """One Live Activity push: "ok", "gone" (Apple no longer takes this token: 410, or 400 with
    BadDeviceToken / Unregistered / ExpiredToken) or "fail". Loud on failure, never raises."""
    cfg = _load_env()
    key_id, team_id = cfg.get("APNS_KEY_ID"), cfg.get("APNS_TEAM_ID")
    p8 = Path(cfg.get("APNS_P8_PATH", ""))
    if not (key_id and team_id and p8.is_file()):
        print("[bridge] APNs not configured yet; a Live Activity push was not sent", flush=True)
        _note_activity_error("unconfigured")
        return "fail"
    url, headers, body = _activity_apns_request(cfg, token, aps, priority)
    host = url.split("/")[2]
    try:
        from httpx import Client
        headers["authorization"] = f"bearer {_apns_provider_token(key_id, team_id, p8)}"
        with Client(http2=True, timeout=10) as c:
            r = c.post(url, headers=headers, json=body)
    except Exception as e:  # noqa: BLE001
        print(f"[bridge] APNs activity TRANSPORT ERROR: {type(e).__name__}: {e} (host={host})", flush=True)
        _note_activity_error(f"transport {type(e).__name__} at {int(time.time())}")
        return "fail"
    if r.status_code == 200:
        _note_activity_error("")
        return "ok"
    try:
        reason = r.json().get("reason", "")
    except Exception:  # noqa: BLE001
        reason = (r.text or "")[:120]
    print(f"[bridge] APNs activity REJECTED: HTTP {r.status_code} {reason} (topic={headers['apns-topic']}, host={host})", flush=True)
    _note_activity_error(f"{r.status_code} {reason} at {int(time.time())}")
    if r.status_code == 403:
        _APNS_PROVIDER["token"] = ""          # a refused provider token is minted again
    return "gone" if r.status_code == 410 or (r.status_code == 400 and reason in _ACTIVITY_GONE) else "fail"


# --- the watcher --------------------------------------------------------------------------------

def _activity_drop(rec: dict, why: str) -> bool:
    with _ACT_LOCK:
        if _ACTIVITIES.get(rec.get("owner")) is rec:
            del _ACTIVITIES[rec["owner"]]
    print(f"[bridge] activities: {str(rec.get('owner'))[:12]} dropped ({why})", flush=True)
    return True


def _activity_push(rec: dict, event: str, status: str, tool: str | None, calls: int, now: float,
                   priority: int, alert: dict | None) -> str:
    """Sends one state and records it on `rec`: what was sent on "ok", a backoff on "fail"."""
    aps = _activity_aps(event, _activity_content_state(status, tool, calls, rec.get("started_at"), now), now, alert)
    outcome = _send_activity_push(rec["token"], aps, priority)
    if outcome == "ok":
        rec.update(last_status=status, last_tool=tool, last_sent_at=now, fail_count=0, retry_at=0.0)
    elif outcome == "fail":
        rec["fail_count"] = int(rec.get("fail_count") or 0) + 1
        rec["retry_at"] = now + min(120.0, 5.0 * 2 ** min(rec["fail_count"], 5))
    return outcome


def _activity_step(rec: dict, live: dict | None, now: float) -> bool:
    """One record's part of a tick. True when the record changed in a way worth saving."""
    registered = float(rec.get("registered_at") or 0)
    if now - registered > ACTIVITY_MAX_AGE_S:
        return _activity_drop(rec, "expired")
    dirty = False
    profile = rec.get("profile")
    if not profile:
        # Registered before any store held the session (a new chat): looked up again each tick.
        profile = _activity_find_profile(rec["session_id"])
        if profile:
            rec["profile"], dirty = profile, True
    db = _activity_db_state(profile, rec["session_id"]) if profile else None
    tip = db["tip"] if db else rec["session_id"]
    live_status = (live.get(tip) or live.get(rec["session_id"])) if live is not None else None
    db_state = db["state"] if db else None
    # A session with no message row yet has been silent since the activity registered.
    age = (now - db["ts"] if db["ts"] is not None else now - registered) if db else None
    if (live_status is None and db_state == "done" and db["ts"] is not None and db["ts"] < registered
            and now - registered <= ACTIVITY_FIRST_ROW_WAIT_S):
        # With no live runtime to ask, a final row from BEFORE the activity registered is the
        # previous turn's: this turn's rows are still to come, so it runs, for a while.
        db_state, age = "running", now - registered
    status = _resolve_activity_status(live_status, db_state, age, now - registered)

    # Tool calls since the activity registered, across a compression's move to another session.
    if db:
        if rec.get("count_tip") != tip:
            if rec.get("count_tip") is not None:
                rec["count_carried"] = int(rec.get("count_carried") or 0) + max(
                    0, int(rec.get("count_last") or 0) - int(rec.get("count_base") or 0))
            rec["count_tip"], rec["count_base"] = tip, db["tool_calls"]
            dirty = True
        rec["count_last"] = db["tool_calls"]
    calls = int(rec.get("count_carried") or 0) + max(0, int(rec.get("count_last") or 0) - int(rec.get("count_base") or 0))
    # An alert names the session: by the title the app sent, else by the one its store row has now.
    title = rec.get("title") or (db["title"] if db else "") or "JARVIS"
    waits = now < float(rec.get("retry_at") or 0)

    if status == "stale":
        rec["done_ticks"] = 0
        return dirty
    if status == "done":
        rec["done_ticks"] = int(rec.get("done_ticks") or 0) + 1
        if rec["done_ticks"] < ACTIVITY_DONE_TICKS or waits:
            return dirty
        outcome = _activity_push(rec, "end", "done", None, calls, now, 10, {"title": title, "body": "Finished"})
        if outcome == "fail" and int(rec.get("fail_count") or 0) < ACTIVITY_END_ATTEMPTS:
            return True                # the end is owed: tried again after the backoff
        return _activity_drop(rec, {"ok": "ended", "gone": "token no longer valid"}.get(outcome, "end push kept failing"))
    rec["done_ticks"] = 0
    tool = db["tool"] if db and status == "running" else None
    since = now - float(rec.get("last_sent_at") or 0)
    if status != rec.get("last_status"):
        priority = 10
        alert = {"title": title, "body": "Waiting for you", "sound": "default"} if status == "waiting" else None
    elif (tool != rec.get("last_tool") and since >= ACTIVITY_TOOL_GAP_S) or since >= ACTIVITY_HEARTBEAT_S:
        priority, alert = 5, None
    else:
        return dirty
    if waits:
        return dirty
    if _activity_push(rec, "update", status, tool, calls, now, priority, alert) == "gone":
        return _activity_drop(rec, "token no longer valid")
    return True


def _activity_tick(now: float | None = None) -> None:
    """One watcher pass. With no activity registered it reads and sends nothing."""
    with _ACT_LOCK:
        records = list(_ACTIVITIES.values())
    if not records:
        _activity_live_close()
        return
    now = _activity_now() if now is None else now
    live = _activity_live_statuses(now)
    dirty = False
    for rec in records:
        try:
            dirty = _activity_step(rec, live, now) or dirty
        except Exception as e:  # noqa: BLE001  (one bad record must not stop the others)
            print(f"[bridge] activities: {str(rec.get('owner'))[:12]} tick error (loop survives): "
                  f"{type(e).__name__}: {e}", flush=True)
    if dirty:
        with _ACT_LOCK:
            _activities_save()


# A reload (the tests) starts a new generation; a loop from an older one ends itself.
_ACTIVITY_GEN = globals().get("_ACTIVITY_GEN", 0) + 1


def _activity_loop(generation: int) -> None:
    while generation == _ACTIVITY_GEN:
        try:
            _activity_tick()
        except Exception as e:  # noqa: BLE001
            print(f"[bridge] activities tick error (loop survives): {type(e).__name__}: {e}", flush=True)
        time.sleep(ACTIVITY_TICK_S)


if not os.environ.get("BRIDGE_NO_SCHEDULER"):
    threading.Thread(target=_activity_loop, args=(_ACTIVITY_GEN,), daemon=True).start()
