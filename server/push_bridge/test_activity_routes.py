"""Contract tests for the bridge's Live Activity routes and watcher. Run: python -m pytest server/push_bridge -q

No network and no thread: the APNs sender, the dashboard's live read and the clock are stand-ins,
the session stores are tiny sqlite files, and each test drives the watcher one tick at a time. They
pin who may register an activity, what is kept, how a session's Profile and state are found (the
dashboard first, the store's newest message row otherwise), the exact push the phone decodes, and
when it is sent: at once on a change of status, held back for a change of tool alone, and an end
only after two ticks agree the turn is over.
"""
import base64
import hashlib
import hmac
import importlib
import json
import os
import sqlite3
import sys
import time
import types

import pytest
from fastapi.testclient import TestClient

HERE = os.path.dirname(os.path.abspath(__file__))
SECRET = "bridge-test-secret"
DASH_SECRET = b"0123456789abcdef0123456789abcdef"
TOKEN = "ab" * 40
SID = "20261201_212425_1fb19f"
T0 = 1_800_000_000.0


@pytest.fixture
def bridge(tmp_path, monkeypatch):
    cfg = tmp_path / "config.yaml"
    cfg.write_text("dashboard:\n  basic_auth:\n    username: enrique\n    secret: {}\n".format(base64.b64encode(DASH_SECRET).decode()))
    hermes = tmp_path / "hermes"
    hermes.mkdir()
    monkeypatch.setenv("BRIDGE_STATE_DIR", str(tmp_path))
    monkeypatch.setenv("BRIDGE_SHARED_SECRET", SECRET)
    monkeypatch.setenv("BRIDGE_DASH_CONFIG", str(cfg))
    monkeypatch.setenv("BRIDGE_HERMES_HOME", str(hermes))
    monkeypatch.setenv("BRIDGE_NO_SCHEDULER", "1")          # no scheduler and no watcher thread
    sys.path.insert(0, HERE)
    import main
    m = importlib.reload(main)
    pushes = []

    class B:
        client = TestClient(m.app)
        module = m
        state_dir = tmp_path
        home = hermes
        sent = pushes
        outcome = "ok"          # what the stand-in sender answers
        live = None             # the dashboard's {session key: status}; None = no socket
        clock = T0
        real_send = staticmethod(m._send_activity_push)

        @classmethod
        def tick(cls, at):
            cls.clock = at
            m._activity_tick(at)
            return list(pushes)

    def send(token, aps, priority=10):
        pushes.append({"token": token, "aps": aps, "priority": priority})
        return B.outcome

    m._send_activity_push = send
    m._activity_live_statuses = lambda now: B.live
    m._activity_now = lambda: B.clock
    return B


def bearer(exp=None, kind="access", secret=DASH_SECRET):
    blob = json.dumps({"sub": "enrique", "kind": kind, "exp": exp or int(time.time()) + 600}, separators=(",", ":")).encode()
    return {"Authorization": "Bearer " + base64.urlsafe_b64encode(blob + hmac.new(secret, blob, hashlib.sha256).digest()).decode()}


def agent(body: bytes):
    return {"x-bridge-sig": hmac.new(SECRET.encode(), body, hashlib.sha256).hexdigest()}


def register(bridge, **over):
    """What the app sends: the activity's id, the stored session key and the token. `...` drops a field."""
    body = {"owner": "act-1", "session_id": SID, "token": TOKEN}
    body.update(over)
    return bridge.client.post("/activities/register", json={k: v for k, v in body.items() if v is not ...}, headers=bearer())


def store(home, profile="default"):
    path = home / "state.db" if profile == "default" else home / "profiles" / profile / "state.db"
    path.parent.mkdir(parents=True, exist_ok=True)
    db = sqlite3.connect(path)
    db.executescript(
        "create table if not exists sessions (id text primary key, parent_session_id text, started_at real, ended_at real,"
        " end_reason text, tool_call_count integer default 0, title text);"
        "create table if not exists messages (id integer primary key autoincrement, session_id text, role text,"
        " tool_calls text, finish_reason text, timestamp real);")
    return db


def session(db, sid, parent=None, started=1.0, end_reason=None, tools=0, title=None):
    db.execute("insert or replace into sessions (id, parent_session_id, started_at, end_reason, tool_call_count, title)"
               " values (?,?,?,?,?,?)", (sid, parent, started, end_reason, tools, title))
    db.commit()


def message(db, sid, role, calls=None, finish=None, ts=1.0):
    db.execute("insert into messages (session_id, role, tool_calls, finish_reason, timestamp) values (?,?,?,?,?)",
               (sid, role, calls, finish, ts))
    db.commit()


def calling(*names):
    return json.dumps([{"id": "call_%d" % i, "type": "function", "function": {"name": n, "arguments": "{}"}}
                       for i, n in enumerate(names)])


# --- routes -------------------------------------------------------------------------------------

def test_register_and_retire_take_the_apps_sign_in_only(bridge):
    raw = json.dumps({"owner": "act-1", "session_id": SID, "token": TOKEN}).encode()
    for path in ("/activities/register", "/activities/retire"):
        assert bridge.client.post(path, content=raw).status_code == 401
        assert bridge.client.post(path, content=raw, headers=agent(raw)).status_code == 401      # an agent's HMAC is refused
        assert bridge.client.post(path, content=raw, headers=bearer(exp=int(time.time()) - 5)).status_code == 401
        assert bridge.client.post(path, content=raw, headers=bearer(kind="refresh")).status_code == 401
    assert bridge.module._ACTIVITIES == {} and not (bridge.state_dir / "activities.json").exists()


@pytest.mark.parametrize("over", [
    {"owner": ""}, {"owner": "   "}, {"owner": "x" * 129}, {"owner": "a\nb"}, {"owner": 7}, {"owner": ...},
    {"session_id": ...}, {"session_id": ""}, {"session_id": "has space"}, {"session_id": "a/b"}, {"session_id": "x" * 129},
    {"session_id": 5},
    {"profile": "../default"}, {"profile": ".hidden"}, {"profile": "a b"}, {"profile": 5}, {"profile": "x" * 65},
    {"token": ...}, {"token": "nothex" * 12}, {"token": "ab" * 31}, {"token": "ab" * 201}, {"token": 5},
    {"title": 5},
    {"started_at": "soon"}, {"started_at": True}, {"started_at": -1}, {"started_at": 0},
])
def test_a_bad_registration_is_refused_and_nothing_is_kept(bridge, over):
    r = register(bridge, **over)
    assert r.status_code == 400 and r.json()["detail"]
    assert bridge.module._ACTIVITIES == {}


def test_a_body_that_is_not_a_json_object_is_refused(bridge):
    for raw in (b"[1, 2]", b"{not json", b'"text"'):
        assert bridge.client.post("/activities/register", content=raw, headers=bearer()).status_code == 400
    assert bridge.module._ACTIVITIES == {}


def test_only_the_id_the_key_and_the_token_are_needed(bridge):
    m = bridge.module
    r = register(bridge, token=("AB" * 40) + " ")
    assert r.status_code == 200 and r.json() == {"ok": True}
    rec = m._ACTIVITIES["act-1"]
    assert rec["token"] == TOKEN and rec["session_id"] == SID and rec["registered_at"] == T0
    # Nothing is made up: no store holds the session yet, no title was sent, and no start.
    assert rec["profile"] is None and rec["title"] == "" and rec["started_at"] is None

    r = register(bridge, owner="act-2", session_id="other", profile="krendora", title="  Fix   the\nlist " + "x" * 200,
                 started_at=T0 + 999)
    assert r.status_code == 200
    rec = m._ACTIVITIES["act-2"]
    assert rec["profile"] == "krendora" and rec["started_at"] == T0            # a start in the future is now
    assert rec["title"].startswith("Fix the list x") and len(rec["title"]) == 80 and "\n" not in rec["title"]
    assert register(bridge, owner="act-3", session_id="third", profile="", title="   ").status_code == 200
    assert m._ACTIVITIES["act-3"]["profile"] is None and m._ACTIVITIES["act-3"]["title"] == ""


def test_the_profile_is_found_in_the_session_stores(bridge):
    m = bridge.module
    session(store(bridge.home, "krendora"), "in-krendora")
    session(store(bridge.home, "ios"), "in-both")
    session(store(bridge.home), "in-both")
    session(store(bridge.home), "in-default")
    (bridge.home / "profiles" / "no-store-here").mkdir()
    assert m._activity_find_profile("in-krendora") == "krendora"
    assert m._activity_find_profile("in-default") == "default"
    assert m._activity_find_profile("in-both") == "default"                    # the default Profile is asked first
    assert m._activity_find_profile("nowhere") is None

    assert register(bridge, session_id="in-krendora").status_code == 200
    assert m._ACTIVITIES["act-1"]["profile"] == "krendora"
    saved = json.loads((bridge.state_dir / "activities.json").read_text())["activities"]["act-1"]
    assert saved["profile"] == "krendora"
    # A Profile the app does name is taken as sent.
    assert register(bridge, owner="act-2", session_id="in-default", profile="ios").status_code == 200
    assert m._ACTIVITIES["act-2"]["profile"] == "ios"


def test_upsert_takeover_retire_and_survival_across_a_restart(bridge):
    m = bridge.module
    path = bridge.state_dir / "activities.json"
    assert register(bridge, title="Fix the list", started_at=T0 - 30).json() == {"ok": True}
    assert os.stat(path).st_mode & 0o777 == 0o600
    assert list(json.loads(path.read_text())["activities"]) == ["act-1"]
    assert bridge.client.get("/health").json()["activities"] == 1

    # The same activity with a rotated token: one record, and what it had is kept.
    m._ACTIVITIES["act-1"].update(last_status="running", last_sent_at=T0)
    bridge.clock = T0 + 50
    assert register(bridge, token="cd" * 40).status_code == 200
    rec = m._ACTIVITIES["act-1"]
    assert list(m._ACTIVITIES) == ["act-1"] and rec["token"] == "cd" * 40
    assert rec["last_status"] == "running" and rec["registered_at"] == T0
    assert rec["title"] == "Fix the list" and rec["started_at"] == T0 - 30

    # A newer activity for the same session takes its pushes over; another session's stays, and
    # so does the same key in another Profile.
    assert register(bridge, owner="act-2").status_code == 200
    assert register(bridge, owner="act-3", session_id="another-session").status_code == 200
    assert register(bridge, owner="act-4", session_id="shared-key", profile="krendora").status_code == 200
    assert register(bridge, owner="act-5", session_id="shared-key", profile="ios").status_code == 200
    assert sorted(m._ACTIVITIES) == ["act-2", "act-3", "act-4", "act-5"]
    assert register(bridge, owner="act-6", session_id="shared-key", profile="ios").status_code == 200
    assert sorted(m._ACTIVITIES) == ["act-2", "act-3", "act-4", "act-6"]

    for body in ({"owner": "act-2"}, {"owner": "never-registered"}, {}, [1]):
        r = bridge.client.post("/activities/retire", json=body, headers=bearer())
        assert r.status_code == 200 and r.json() == {"ok": True}
    assert bridge.client.post("/activities/retire", content=b"{nope", headers=bearer()).json() == {"ok": True}
    assert sorted(m._ACTIVITIES) == ["act-3", "act-4", "act-6"]
    assert sorted(json.loads(path.read_text())["activities"]) == ["act-3", "act-4", "act-6"]

    restarted = importlib.reload(m)
    assert sorted(restarted._ACTIVITIES) == ["act-3", "act-4", "act-6"]
    assert restarted._ACTIVITIES["act-4"]["owner"] == "act-4" and restarted._ACTIVITIES["act-4"]["profile"] == "krendora"
    assert restarted._ACTIVITIES["act-3"]["profile"] is None


def test_health_names_the_last_push_error(bridge):
    health = bridge.client.get("/health").json()
    assert health["activities"] == 0 and health["last_activity_push_error"] == ""
    assert bridge.real_send(TOKEN, {"event": "update"}) == "fail"            # no APNs key in this state dir
    assert bridge.client.get("/health").json()["last_activity_push_error"] == "unconfigured"


# --- reading a session's state ------------------------------------------------------------------

@pytest.mark.parametrize("live,db_state,age,registered_age,expected", [
    ("working", "done", 5.0, 5.0, "running"),            # the dashboard wins over the store
    ("streaming", None, None, 9999.0, "running"),
    ("starting", "done", None, None, "running"),
    ("resuming", "running", 99999.0, 5.0, "running"),
    ("waiting", "done", 1.0, 5.0, "waiting"),
    ("idle", "running", 1.0, 5.0, "done"),
    ("idle", None, None, 5.0, "done"),
    (None, "done", 99999.0, 5.0, "done"),                # not listed, or no socket: the store decides
    (None, "running", 10.0, 9999.0, "running"),
    (None, "running", 1800.0, 9999.0, "running"),
    (None, "running", 1800.5, 5.0, "stale"),
    (None, "running", None, 5.0, "stale"),
    (None, None, None, 0.0, "running"),                  # no store holds it yet: a new chat's first minute
    (None, None, None, 60.0, "running"),
    (None, None, None, 60.5, "done"),
    (None, None, None, None, "stale"),
    ("a-status-from-the-future", "running", 5.0, 5.0, "running"),
    ("a-status-from-the-future", None, None, 61.0, "done"),
])
def test_status_resolution(bridge, live, db_state, age, registered_age, expected):
    assert bridge.module._resolve_activity_status(live, db_state, age, registered_age) == expected


def test_the_store_is_read_by_its_newest_row(bridge):
    m = bridge.module
    db = store(bridge.home)
    session(db, "s1", tools=7, title="  Plan the\ntrip ")
    read = lambda: m._activity_db_state("default", "s1")
    assert read() == {"tip": "s1", "state": "running", "tool": None, "ts": None, "tool_calls": 7, "title": "Plan the trip"}
    message(db, "s1", "user", ts=100.0)
    assert read()["state"] == "running" and read()["ts"] == 100.0
    message(db, "s1", "assistant", calls=calling("terminal", "read_file"), finish="tool_calls", ts=101.0)
    assert (read()["state"], read()["tool"]) == ("running", "terminal")
    message(db, "s1", "tool", ts=102.0)
    assert (read()["state"], read()["tool"]) == ("running", None)
    message(db, "s1", "assistant", finish=None, ts=103.0)                     # an interim line: no finish_reason
    assert read()["state"] == "running"
    message(db, "s1", "assistant", calls="[]", finish="stop", ts=104.0)       # the turn's end
    assert read() == {"tip": "s1", "state": "done", "tool": None, "ts": 104.0, "tool_calls": 7, "title": "Plan the trip"}
    message(db, "s1", "user", ts=105.0)                                       # a continuation starts the next turn
    assert read()["state"] == "running"
    message(db, "s1", "assistant", calls="null", finish="length", ts=106.0)
    assert read()["state"] == "done"
    message(db, "s1", "assistant", calls="not json at all", finish="stop", ts=107.0)   # unreadable calls: still calling
    assert (read()["state"], read()["tool"]) == ("running", None)

    assert m._activity_db_state("default", "no-such-session") is None
    assert m._activity_db_state("krendora", "s1") is None                     # that Profile has no store
    other = store(bridge.home, "krendora")
    session(other, "k1")
    message(other, "k1", "assistant", finish="stop", ts=5.0)
    assert m._activity_db_state("krendora", "k1")["state"] == "done" and m._activity_db_state("krendora", "k1")["title"] == ""
    assert m._activity_db_state("default", "k1") is None                      # each Profile has its own


def test_a_store_without_a_title_column_still_reads(bridge):
    path = bridge.home / "state.db"
    db = sqlite3.connect(path)
    db.executescript("create table sessions (id text primary key, parent_session_id text, started_at real, end_reason text,"
                     " tool_call_count integer); create table messages (id integer primary key, session_id text, role text,"
                     " tool_calls text, finish_reason text, timestamp real);"
                     "insert into sessions (id, tool_call_count) values ('old', 2);"
                     "insert into messages (session_id, role, finish_reason, timestamp) values ('old', 'assistant', 'stop', 9.0);")
    db.commit()
    assert bridge.module._activity_db_state("default", "old") == {"tip": "old", "state": "done", "tool": None, "ts": 9.0,
                                                                   "tool_calls": 2, "title": ""}


def test_a_compression_is_followed_to_the_session_the_chat_moved_to(bridge):
    m = bridge.module
    db = store(bridge.home)
    session(db, "root", started=10.0, end_reason="compression", tools=40, title="Audit the store")
    session(db, "subagent", parent="root", started=5.0, tools=9)             # a child it delegated to, earlier
    session(db, "mid", parent="root", started=20.0, end_reason="compression", tools=3)
    session(db, "tip", parent="mid", started=30.0, tools=2)
    message(db, "root", "assistant", finish="stop", ts=19.0)                 # the old key's last row is final...
    message(db, "tip", "assistant", calls=calling("web_search"), finish="tool_calls", ts=31.0)   # ...the chat runs on
    assert m._activity_db_state("default", "root") == {"tip": "tip", "state": "running", "tool": "web_search", "ts": 31.0,
                                                       "tool_calls": 2, "title": "Audit the store"}   # untitled tip: the key's own
    session(db, "tip", parent="mid", started=30.0, tools=2, title="Audit the store #2")
    assert m._activity_db_state("default", "root")["title"] == "Audit the store #2"
    assert m._activity_db_state("default", "mid")["tip"] == "tip"
    session(db, "lonely", end_reason="compression")                          # compressed, no continuation yet
    assert m._activity_db_state("default", "lonely")["tip"] == "lonely"
    for i in range(12):                                                      # a chain longer than the cap
        session(db, "c%d" % i, parent=("c%d" % (i - 1)) if i else None, started=100.0 + i, end_reason="compression")
    assert m._activity_db_state("default", "c0")["tip"] == "c8"


# --- the push -----------------------------------------------------------------------------------

def test_the_push_is_the_shape_the_phone_decodes(bridge):
    m = bridge.module
    state = m._activity_content_state("running", "terminal", 3, 1000.5, 1010.25)
    assert state == {"v": 1, "status": "running", "tool": "terminal", "tool_calls": 3, "started_at": 1000.5, "updated_at": 1010.25}
    # No tool, no zero count, and no start the registration did not carry: the app keeps its own.
    done = m._activity_content_state("done", None, 0, None, 1010)
    assert done == {"v": 1, "status": "done", "updated_at": 1010.0} and isinstance(done["updated_at"], float)
    assert m._activity_content_state("waiting", None, 0, 1000, 1010) == {"v": 1, "status": "waiting", "started_at": 1000.0,
                                                                         "updated_at": 1010.0}

    aps = m._activity_aps("update", state, 1010.25)
    assert aps == {"timestamp": 1010, "event": "update", "content-state": state, "stale-date": 1910}
    end = m._activity_aps("end", done, 1010.9, {"title": "Fix the list", "body": "Finished"})
    assert end == {"timestamp": 1010, "event": "end", "content-state": done, "dismissal-date": 1310,
                   "alert": {"title": "Fix the list", "body": "Finished"}}

    url, headers, body = m._activity_apns_request({"APNS_SANDBOX": "0", "APNS_BUNDLE_ID": "com.enriquecodes.jarvis"}, TOKEN, aps, 5)
    assert url == "https://api.push.apple.com/3/device/" + TOKEN
    assert headers == {"apns-topic": "com.enriquecodes.jarvis.push-type.liveactivity", "apns-push-type": "liveactivity",
                       "apns-priority": "5"}
    assert body == {"aps": aps}
    assert m._activity_apns_request({}, TOKEN, aps, 10)[0] == "https://api.sandbox.push.apple.com/3/device/" + TOKEN


def test_the_sender_maps_apples_answers(bridge, monkeypatch):
    import httpx
    m = bridge.module
    key = bridge.state_dir / "key.p8"
    key.write_text("not a real key")
    (bridge.state_dir / "apns.env").write_text(
        "APNS_KEY_ID=KEY\nAPNS_TEAM_ID=TEAM\nAPNS_P8_PATH=%s\nAPNS_BUNDLE_ID=com.enriquecodes.jarvis\nAPNS_SANDBOX=0\n"
        "DEVICE_TOKEN=keepme\n" % key)
    m._apns_provider_token = lambda key_id, team_id, p8: "provider-jwt"
    seen, answer = [], {}

    class Reply:
        def __init__(self, status, reason):
            self.status_code, self.text, self._reason = status, reason, reason

        def json(self):
            return {"reason": self._reason} if self._reason else {}

    class Client:
        def __init__(self, **kw):
            seen.append(("client", kw))

        def __enter__(self):
            return self

        def __exit__(self, *a):
            return False

        def post(self, url, headers=None, json=None):
            seen.append((url, headers, json))
            if answer.get("raise"):
                raise httpx.ConnectError("no route")
            return Reply(answer["status"], answer.get("reason", ""))

    monkeypatch.setattr(httpx, "Client", Client)
    aps = {"event": "update"}
    answer.update(status=200)
    assert bridge.real_send(TOKEN, aps, 5) == "ok"
    assert seen[0] == ("client", {"http2": True, "timeout": 10})
    url, headers, body = seen[1]
    assert url == "https://api.push.apple.com/3/device/" + TOKEN and body == {"aps": aps}
    assert headers == {"apns-topic": "com.enriquecodes.jarvis.push-type.liveactivity", "apns-push-type": "liveactivity",
                       "apns-priority": "5", "authorization": "bearer provider-jwt"}
    assert m._load_env().get("LAST_ACTIVITY_ERROR", "") == ""

    for status, reason, outcome in [(410, "Unregistered", "gone"), (410, "", "gone"), (400, "BadDeviceToken", "gone"),
                                    (400, "ExpiredToken", "gone"), (400, "Unregistered", "gone"),
                                    (400, "PayloadTooLarge", "fail"), (403, "InvalidProviderToken", "fail"),
                                    (429, "TooManyRequests", "fail"), (500, "InternalServerError", "fail")]:
        answer.update(status=status, reason=reason)
        assert bridge.real_send(TOKEN, aps) == outcome, (status, reason)
    assert m._load_env()["LAST_ACTIVITY_ERROR"].startswith("500 InternalServerError at ")
    answer["raise"] = True
    assert bridge.real_send(TOKEN, aps) == "fail"
    assert m._load_env()["LAST_ACTIVITY_ERROR"].startswith("transport ConnectError at ")
    answer.update({"raise": False, "status": 200})
    assert bridge.real_send(TOKEN, aps) == "ok"
    env = m._load_env()
    assert env["LAST_ACTIVITY_ERROR"] == "" and env["DEVICE_TOKEN"] == "keepme"       # other keys survive its writes


# --- the watcher --------------------------------------------------------------------------------

def test_changes_are_pushed_and_the_end_waits_for_two_ticks(bridge):
    m = bridge.module
    db = store(bridge.home)
    session(db, SID, tools=10, title="A title the store has")
    message(db, SID, "assistant", calls=calling("terminal"), finish="tool_calls", ts=T0 - 1)
    assert register(bridge, title="Fix the list", started_at=T0 - 30).status_code == 200
    assert m._ACTIVITIES["act-1"]["profile"] == "default"

    bridge.live = {SID: "working"}
    sent = bridge.tick(T0 + 3)
    assert len(sent) == 1 and sent[0]["token"] == TOKEN and sent[0]["priority"] == 10
    assert sent[0]["aps"] == {"timestamp": int(T0 + 3), "event": "update", "stale-date": int(T0 + 3) + 900,
                              "content-state": {"v": 1, "status": "running", "tool": "terminal",
                                                "started_at": T0 - 30, "updated_at": T0 + 3}}
    assert len(bridge.tick(T0 + 6)) == 1                                   # nothing changed: nothing sent

    # Another tool, the status unchanged: held back, then sent quietly with the count so far.
    message(db, SID, "tool", ts=T0 + 7)
    message(db, SID, "assistant", calls=calling("web_search"), finish="tool_calls", ts=T0 + 8)
    session(db, SID, tools=12)
    assert len(bridge.tick(T0 + 9)) == 1
    sent = bridge.tick(T0 + 15)
    assert len(sent) == 2 and sent[1]["priority"] == 5 and "alert" not in sent[1]["aps"]
    assert sent[1]["aps"]["content-state"] == {"v": 1, "status": "running", "tool": "web_search", "tool_calls": 2,
                                               "started_at": T0 - 30, "updated_at": T0 + 15}

    # It stops for him: at once, with a sound, under the title the app sent.
    bridge.live = {SID: "waiting"}
    sent = bridge.tick(T0 + 18)
    assert len(sent) == 3 and sent[2]["priority"] == 10
    assert sent[2]["aps"]["content-state"] == {"v": 1, "status": "waiting", "tool_calls": 2, "started_at": T0 - 30,
                                               "updated_at": T0 + 18}
    assert sent[2]["aps"]["alert"] == {"title": "Fix the list", "body": "Waiting for you", "sound": "default"}

    # One idle tick is not the end: a continuation starts the next turn a moment later.
    bridge.live = {SID: "idle"}
    assert len(bridge.tick(T0 + 21)) == 3
    bridge.live = {SID: "working"}
    sent = bridge.tick(T0 + 24)
    assert len(sent) == 4 and sent[3]["aps"]["content-state"]["status"] == "running" and "alert" not in sent[3]["aps"]

    # Two in a row are.
    bridge.live = {SID: "idle"}
    assert len(bridge.tick(T0 + 27)) == 4 and "act-1" in m._ACTIVITIES
    sent = bridge.tick(T0 + 30)
    assert len(sent) == 5 and sent[4]["priority"] == 10
    assert sent[4]["aps"] == {"timestamp": int(T0 + 30), "event": "end", "dismissal-date": int(T0 + 30) + 300,
                              "content-state": {"v": 1, "status": "done", "tool_calls": 2, "started_at": T0 - 30,
                                                "updated_at": T0 + 30},
                              "alert": {"title": "Fix the list", "body": "Finished"}}
    assert m._ACTIVITIES == {}
    assert json.loads((bridge.state_dir / "activities.json").read_text())["activities"] == {}
    assert len(bridge.tick(T0 + 33)) == 5


def test_what_the_app_did_not_send_is_read_or_left_out(bridge):
    db = store(bridge.home, "krendora")
    session(db, SID, title="Reply to Barbara,\nsend the refund")
    message(db, SID, "tool", ts=T0)
    register(bridge)                                                       # id, key and token only
    assert bridge.module._ACTIVITIES["act-1"]["profile"] == "krendora"
    bridge.live = {SID: "waiting"}
    sent = bridge.tick(T0 + 3)
    # No start is made up (the app keeps its activity's own), and the alert names the session by
    # the title its store row has now.
    assert sent[0]["aps"]["content-state"] == {"v": 1, "status": "waiting", "updated_at": T0 + 3}
    assert sent[0]["aps"]["alert"] == {"title": "Reply to Barbara, send the refund", "body": "Waiting for you", "sound": "default"}
    session(db, SID, title="Refund for Barbara")                           # renamed meanwhile
    bridge.live = {SID: "idle"}
    bridge.tick(T0 + 6)
    sent = bridge.tick(T0 + 9)
    assert sent[-1]["aps"]["content-state"] == {"v": 1, "status": "done", "updated_at": T0 + 9}
    assert sent[-1]["aps"]["alert"] == {"title": "Refund for Barbara", "body": "Finished"}


def test_a_new_chat_registers_before_any_store_holds_it(bridge):
    m = bridge.module
    store(bridge.home)                                                     # stores exist; none has the session yet
    store(bridge.home, "krendora")
    assert register(bridge).status_code == 200
    assert m._ACTIVITIES["act-1"]["profile"] is None

    # Until a store has it the dashboard's status alone decides, and a session it does not list
    # runs for the first minute.
    bridge.live = {}
    sent = bridge.tick(T0 + 3)
    assert len(sent) == 1 and sent[0]["aps"]["content-state"] == {"v": 1, "status": "running", "updated_at": T0 + 3}
    bridge.live = {SID: "waiting"}
    sent = bridge.tick(T0 + 6)
    assert sent[-1]["aps"]["content-state"]["status"] == "waiting" and sent[-1]["aps"]["alert"]["title"] == "JARVIS"
    assert m._ACTIVITIES["act-1"]["profile"] is None

    # Its first row lands: the Profile is found on the next tick and kept, and the store is read.
    db = store(bridge.home, "krendora")
    session(db, SID, title="New chat about ads")
    message(db, SID, "assistant", calls=calling("terminal"), finish="tool_calls", ts=T0 + 7)
    bridge.live = {SID: "working"}
    sent = bridge.tick(T0 + 9)
    assert sent[-1]["aps"]["content-state"] == {"v": 1, "status": "running", "tool": "terminal", "updated_at": T0 + 9}
    assert m._ACTIVITIES["act-1"]["profile"] == "krendora"
    assert json.loads((bridge.state_dir / "activities.json").read_text())["activities"]["act-1"]["profile"] == "krendora"


def test_a_session_no_store_ever_holds_ends_after_its_first_minute(bridge):
    m = bridge.module
    register(bridge)
    bridge.live = None                                                     # and no socket to ask
    sent = bridge.tick(T0 + 3)
    assert len(sent) == 1 and sent[0]["aps"]["content-state"]["status"] == "running"
    assert len(bridge.tick(T0 + 60)) == 1 and "act-1" in m._ACTIVITIES
    assert len(bridge.tick(T0 + 61)) == 1                                  # done, once
    sent = bridge.tick(T0 + 64)
    assert sent[-1]["aps"]["event"] == "end" and sent[-1]["aps"]["alert"] == {"title": "JARVIS", "body": "Finished"}
    assert sent[-1]["aps"]["content-state"] == {"v": 1, "status": "done", "updated_at": T0 + 64}
    assert m._ACTIVITIES == {}


def test_an_unchanged_state_is_refreshed_every_four_minutes(bridge):
    db = store(bridge.home)
    session(db, SID)
    message(db, SID, "tool", ts=T0)
    register(bridge)
    bridge.live = {SID: "working"}
    assert len(bridge.tick(T0 + 3)) == 1
    assert len(bridge.tick(T0 + 3 + 239)) == 1
    sent = bridge.tick(T0 + 3 + 240)
    assert len(sent) == 2 and sent[1]["priority"] == 5 and sent[1]["aps"]["event"] == "update"
    assert sent[1]["aps"]["stale-date"] == int(T0 + 243) + 900 and "alert" not in sent[1]["aps"]
    assert sent[1]["aps"]["content-state"]["status"] == "running"
    assert len(bridge.tick(T0 + 3 + 300)) == 2


def test_without_the_dashboard_the_store_decides(bridge):
    m = bridge.module
    db = store(bridge.home)
    session(db, SID)
    message(db, SID, "assistant", calls=calling("terminal"), finish="tool_calls", ts=T0 + 1)
    register(bridge)
    bridge.live = None                                                     # no socket
    sent = bridge.tick(T0 + 3)
    assert len(sent) == 1 and sent[0]["aps"]["content-state"]["tool"] == "terminal"
    message(db, SID, "assistant", finish="stop", ts=T0 + 4)
    assert len(bridge.tick(T0 + 6)) == 1
    sent = bridge.tick(T0 + 9)
    assert len(sent) == 2 and sent[1]["aps"]["event"] == "end" and sent[1]["aps"]["alert"] == {"title": "JARVIS", "body": "Finished"}
    assert m._ACTIVITIES == {}

    # The next turn, with the socket up but the session not listed (its runtime was reaped): the same.
    register(bridge, owner="act-2")                                        # at T0 + 9
    message(db, SID, "user", ts=T0 + 10)
    bridge.live = {"some-other-session": "working"}
    assert bridge.tick(T0 + 12)[-1]["aps"]["content-state"]["status"] == "running"
    message(db, SID, "assistant", finish="stop", ts=T0 + 13)
    assert len(bridge.tick(T0 + 15)) == 3
    assert bridge.tick(T0 + 18)[-1]["aps"]["event"] == "end" and m._ACTIVITIES == {}


def test_a_final_row_from_before_the_registration_is_the_previous_turn(bridge):
    m = bridge.module
    db = store(bridge.home)
    session(db, SID)
    message(db, SID, "assistant", finish="stop", ts=T0 - 60)               # last turn's end; this turn wrote nothing yet
    register(bridge)
    bridge.live = None
    sent = bridge.tick(T0 + 3)
    assert len(sent) == 1 and sent[0]["aps"]["content-state"]["status"] == "running"
    assert len(bridge.tick(T0 + 6)) == 1 and "act-1" in m._ACTIVITIES
    assert len(bridge.tick(T0 + 120)) == 1
    bridge.tick(T0 + 121)                                                  # past the wait: the store is believed
    sent = bridge.tick(T0 + 124)
    assert sent[-1]["aps"]["event"] == "end" and m._ACTIVITIES == {}


def test_nothing_is_pushed_for_a_turn_gone_silent(bridge):
    m = bridge.module
    db = store(bridge.home)
    session(db, SID)
    message(db, SID, "tool", ts=T0 - 1801)                                 # running, but silent for half an hour
    register(bridge)
    bridge.live = None
    assert bridge.tick(T0 + 3) == [] and bridge.tick(T0 + 600) == []
    assert list(m._ACTIVITIES) == ["act-1"]                                # kept: a later row brings it back
    message(db, SID, "tool", ts=T0 + 601)
    sent = bridge.tick(T0 + 603)
    assert len(sent) == 1 and sent[0]["aps"]["content-state"]["status"] == "running"


def test_a_token_apple_refuses_is_dropped_and_a_failed_push_backs_off(bridge):
    m = bridge.module
    db = store(bridge.home)
    session(db, SID)
    message(db, SID, "tool", ts=T0)
    session(db, "s2")
    message(db, "s2", "tool", ts=T0)
    register(bridge)
    register(bridge, owner="act-2", session_id="s2", token="cd" * 40)
    bridge.live = {SID: "working", "s2": "working"}
    bridge.outcome = "gone"
    assert len(bridge.tick(T0 + 3)) == 2 and m._ACTIVITIES == {}

    register(bridge)
    bridge.outcome = "fail"
    assert len(bridge.tick(T0 + 6)) == 3                                   # tried
    assert len(bridge.tick(T0 + 9)) == 3 and len(bridge.tick(T0 + 12)) == 3   # backing off (10 s)
    assert len(bridge.tick(T0 + 17)) == 4                                  # tried again (then 20 s)
    assert len(bridge.tick(T0 + 30)) == 4
    bridge.outcome = "ok"
    sent = bridge.tick(T0 + 38)
    assert len(sent) == 5 and sent[4]["priority"] == 10                    # the state it still owed, as a change
    assert m._ACTIVITIES["act-1"]["last_status"] == "running" and m._ACTIVITIES["act-1"]["fail_count"] == 0


def test_an_end_that_keeps_failing_is_given_up(bridge):
    m = bridge.module
    db = store(bridge.home)
    session(db, SID)
    message(db, SID, "assistant", finish="stop", ts=T0 + 1)
    register(bridge)
    bridge.live = {SID: "idle"}
    bridge.outcome = "fail"
    at = T0
    for _ in range(12):
        at += 200
        bridge.tick(at)
    assert [p["aps"]["event"] for p in bridge.sent] == ["end"] * 5 and m._ACTIVITIES == {}


def test_a_record_expires_after_eight_hours(bridge):
    m = bridge.module
    db = store(bridge.home)
    session(db, SID)
    message(db, SID, "tool", ts=T0)
    register(bridge)
    bridge.live = {SID: "working"}
    assert len(bridge.tick(T0 + 8 * 3600)) == 1 and "act-1" in m._ACTIVITIES
    assert len(bridge.tick(T0 + 8 * 3600 + 1)) == 1 and m._ACTIVITIES == {}
    assert json.loads((bridge.state_dir / "activities.json").read_text())["activities"] == {}


def test_tool_calls_count_from_the_registration_across_a_compression(bridge):
    db = store(bridge.home)
    session(db, "s1", started=1.0, tools=10)
    message(db, "s1", "tool", ts=T0)
    register(bridge, session_id="s1")
    bridge.live = {"s1": "working"}
    assert "tool_calls" not in bridge.tick(T0 + 3)[0]["aps"]["content-state"]      # none since it registered
    session(db, "s1", started=1.0, tools=13)
    assert bridge.tick(T0 + 3 + 240)[-1]["aps"]["content-state"]["tool_calls"] == 3
    # The chat moves to another session, whose own count starts over; the dashboard lists the new key.
    session(db, "s1", started=1.0, end_reason="compression", tools=13)
    session(db, "s2", parent="s1", started=2.0, tools=1)
    message(db, "s2", "tool", ts=T0 + 500)
    bridge.live = {"s2": "waiting"}
    sent = bridge.tick(T0 + 503)
    assert sent[-1]["aps"]["content-state"]["status"] == "waiting" and sent[-1]["aps"]["content-state"]["tool_calls"] == 3
    session(db, "s2", parent="s1", started=2.0, tools=4)
    bridge.live = {"s2": "working"}
    assert bridge.tick(T0 + 506)[-1]["aps"]["content-state"]["tool_calls"] == 6
    session(db, "s2", parent="s1", started=2.0, tools=0)                           # a count that went back: never negative
    assert bridge.tick(T0 + 506 + 240)[-1]["aps"]["content-state"]["tool_calls"] == 3


def test_with_no_activity_the_watcher_reads_and_sends_nothing(bridge):
    m = bridge.module
    closed = []

    def boom(*a, **kw):
        raise AssertionError("the watcher did I/O with nothing registered")

    m._activity_live_statuses = boom
    m._activity_db_state = boom
    m._activity_find_profile = boom
    m._activity_now = boom
    m._activity_live_close = lambda: closed.append(True)
    m._activity_tick()
    assert closed == [True] and bridge.sent == []


def test_one_bad_record_does_not_stop_the_others(bridge):
    m = bridge.module
    db = store(bridge.home)
    session(db, SID)
    message(db, SID, "tool", ts=T0)
    register(bridge, owner="act-bad", session_id="bad", profile="default")
    register(bridge)
    real = m._activity_db_state

    def flaky(profile, session_id):
        if session_id == "bad":
            raise sqlite3.OperationalError("database is locked")
        return real(profile, session_id)

    m._activity_db_state = flaky
    bridge.live = {SID: "working"}
    sent = bridge.tick(T0 + 3)
    assert len(sent) == 1 and sent[0]["aps"]["content-state"]["status"] == "running"
    assert sorted(m._ACTIVITIES) == ["act-1", "act-bad"]


# --- the dashboard socket -----------------------------------------------------------------------

class FakeSocket:
    def __init__(self, frames):
        self.frames, self.sent, self.closed = list(frames), [], False

    def send(self, text):
        self.sent.append(json.loads(text))

    def recv(self, timeout=None):
        if not self.frames:
            raise TimeoutError("nothing more")
        return json.dumps(self.frames.pop(0))

    def close(self):
        self.closed = True


def fake_websockets(monkeypatch, sockets):
    opened = []

    def connect(url, **kw):
        opened.append(url)
        return sockets.pop(0)

    client = types.ModuleType("websockets.sync.client")
    client.connect = connect
    monkeypatch.setitem(sys.modules, "websockets", types.ModuleType("websockets"))
    monkeypatch.setitem(sys.modules, "websockets.sync", types.ModuleType("websockets.sync"))
    monkeypatch.setitem(sys.modules, "websockets.sync.client", client)
    return opened


def test_the_live_read_skips_events_and_keeps_its_socket(bridge, monkeypatch):
    m = bridge.module
    first = FakeSocket([
        {"jsonrpc": "2.0", "method": "event", "params": {"type": "gateway.ready"}},
        {"jsonrpc": "2.0", "id": 99, "result": {"sessions": [{"session_key": "wrong", "status": "working"}]}},
        {"jsonrpc": "2.0", "id": 5, "method": "approval.request", "params": {}},
        {"jsonrpc": "2.0", "id": 1, "result": {"sessions": [
            {"session_key": "s1", "status": "working"}, {"session_key": "s1", "status": "waiting"},
            {"session_key": "s1", "status": "idle"}, {"session_key": "s2", "status": "idle"},
            {"session_key": "s2", "status": "streaming"}, {"status": "working"}, "junk"]}},
        {"jsonrpc": "2.0", "id": 2, "result": {"sessions": []}},
    ])
    second = FakeSocket([{"jsonrpc": "2.0", "id": 4, "error": {"code": -32000, "message": "no"}}])
    opened = fake_websockets(monkeypatch, [first, second])
    m._dash_ws_ticket = lambda: "ticket-1"
    sock = m._DashSocket()

    assert sock.statuses(100.0) == {"s1": "waiting", "s2": "streaming"}     # of several runtimes: waiting, then busy
    assert opened == ["ws://127.0.0.1:9119/api/ws?ticket=ticket-1"]
    assert first.sent[0] == {"jsonrpc": "2.0", "id": 1, "method": "session.active_list", "params": {}}
    assert first.sent[1] == {"jsonrpc": "2.0", "id": 5, "error": {"code": -32601, "message": "not handled here"}}
    assert sock.statuses(103.0) == {} and len(opened) == 1                  # the same socket, the next request id
    assert first.sent[2]["id"] == 2

    assert sock.statuses(106.0) is None and first.closed                    # no answer: closed, and a backoff
    assert sock.statuses(107.0) is None and len(opened) == 1
    assert sock.statuses(106.0 + 6.0) is None and len(opened) == 2          # reopened; the host answered an error
    assert second.closed and sock.ws is None
    sock.close()


def test_without_the_websockets_package_there_is_no_live_read(bridge, monkeypatch):
    m = bridge.module
    monkeypatch.setitem(sys.modules, "websockets.sync.client", None)        # importing it raises ImportError
    m._dash_ws_ticket = lambda: "ticket-1"
    sock = m._DashSocket()
    assert sock.statuses(100.0) is None and sock.ws is None
    assert sock.statuses(101.0) is None                                     # and it does not retry every tick
    assert sock.retry_at > 101.0


def test_the_socket_ticket_is_asked_as_a_bearer_then_as_the_cookie(bridge, monkeypatch):
    import httpx
    m = bridge.module
    asked, answers = [], []

    class Reply:
        def __init__(self, status, body):
            self.status_code, self._body = status, body

        def json(self):
            return self._body

    def post(url, headers=None, json=None, timeout=None):
        asked.append((url, headers))
        return answers.pop(0)

    monkeypatch.setattr(httpx, "post", post)
    answers[:] = [Reply(200, {"ticket": "t-bearer", "ttl_seconds": 30})]
    assert m._dash_ws_ticket() == "t-bearer"
    url, headers = asked[0]
    assert url == "http://127.0.0.1:9119/api/auth/ws-ticket" and list(headers) == ["Authorization"]
    assert m._bearer_valid(headers["Authorization"].removeprefix("Bearer "))     # a token this box minted

    asked.clear()
    answers[:] = [Reply(401, {}), Reply(200, {"ticket": "t-cookie"})]
    assert m._dash_ws_ticket() == "t-cookie"
    assert list(asked[1][1]) == ["Cookie"] and asked[1][1]["Cookie"].startswith("hermes_session_at=")

    answers[:] = [Reply(401, {}), Reply(403, {})]
    with pytest.raises(RuntimeError, match="403"):
        m._dash_ws_ticket()
