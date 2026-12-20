"""The Watch's place in the bridge: its own PushKit token, the topic each VoIP push goes out
on, and the push that stops it ringing. Run: python -m pytest server/push_bridge -q, or without
pytest: python3 -m unittest discover -s server/push_bridge -p 'test_watch_tokens.py'

Plain unittest so the bridge's own venv needs no test framework beyond what it already has;
pytest collects these classes with the rest of the folder. The APNs sends are replaced by
recorders, except where the topic header itself is under test (there `httpx.Client` is).
"""
import base64
import hashlib
import hmac
import importlib
import json
import os
import sys
import tempfile
import time
import unittest
from unittest import mock

from fastapi.testclient import TestClient

HERE = os.path.dirname(os.path.abspath(__file__))
SECRET = "bridge-test-secret"
DASH_SECRET = b"0123456789abcdef0123456789abcdef"
PHONE = "ab" * 32
WATCH = "cd" * 32
PHONE_TOPIC = "com.enriquecodes.jarvis.voip"
WATCH_VOIP_TOPIC = "com.enriquecodes.jarvis.watchkitapp.voip"
WATCH_TOPIC = "com.enriquecodes.jarvis.watchkitapp"


def bearer(exp=None):
    blob = json.dumps({"sub": "enrique", "kind": "access", "exp": exp or int(time.time()) + 600},
                      separators=(",", ":")).encode()
    token = base64.urlsafe_b64encode(blob + hmac.new(DASH_SECRET, blob, hashlib.sha256).digest()).decode()
    return {"Authorization": "Bearer " + token}


def agent(body: bytes):
    return {"x-bridge-sig": hmac.new(SECRET.encode(), body, hashlib.sha256).hexdigest()}


class _Reply:
    def __init__(self, status, reason=""):
        self.status_code = status
        self._reason = reason
        self.text = reason

    def json(self):
        return {"reason": self._reason}


class _FakeHTTP:
    """Stands in for `httpx.Client`: one recorded request per push, one scripted status."""
    sent = []
    status = 200
    reason = ""

    def __init__(self, **kwargs):
        self.kwargs = kwargs

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        return False

    def post(self, url, headers=None, json=None):
        _FakeHTTP.sent.append({"url": url, "headers": dict(headers or {}), "json": json})
        return _Reply(_FakeHTTP.status, _FakeHTTP.reason)


class WatchTokensCase(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        cfg = os.path.join(self.tmp.name, "config.yaml")
        with open(cfg, "w", encoding="utf-8") as f:
            f.write("dashboard:\n  basic_auth:\n    username: enrique\n    secret: {}\n"
                    .format(base64.b64encode(DASH_SECRET).decode()))
        env = {"BRIDGE_STATE_DIR": self.tmp.name, "BRIDGE_SHARED_SECRET": SECRET,
               "BRIDGE_DASH_CONFIG": cfg, "BRIDGE_NO_SCHEDULER": "1"}
        patcher = mock.patch.dict(os.environ, env)
        patcher.start()
        self.addCleanup(patcher.stop)
        if HERE not in sys.path:
            sys.path.insert(0, HERE)
        import main
        self.m = importlib.reload(main)
        self.client = TestClient(self.m.app)
        # Every send is recorded instead of sent; `self.outcome` decides what each VoIP topic
        # answers (True by default). The tests of the headers themselves put the real
        # senders back and stand `httpx.Client` up instead.
        self.real_voip = self.m._send_voip
        self.real_apns = self.m._apns_alert_push
        self.voip = []
        self.outcome = {}
        self.alerts = []
        self.m._send_voip = self._record_voip
        self.m._apns_alert_push = self._record_alert

    def _record_voip(self, device_token, payload, topic, error_key="LAST_PUSH_ERROR",
                     token_name="DEVICE_TOKEN"):
        self.voip.append((device_token, payload, topic, error_key))
        return self.outcome.get(topic, True)

    def _record_alert(self, payload, device_token, topic, error_key, priority="10",
                      collapse_id="", what="alert"):
        if not device_token:
            return False  # what the real sender does: skip, no request reaches Apple
        self.alerts.append((payload, device_token, topic, error_key, priority, what))
        return True

    def real_senders(self):
        """The bridge's own senders, an APNs key on disk, and `httpx.Client` answering what
        `_FakeHTTP.status` says. A context manager: `with self.real_senders(): ...`."""
        import contextlib
        import httpx
        import jwt
        p8 = os.path.join(self.tmp.name, "key.p8")
        with open(p8, "w", encoding="utf-8") as f:
            f.write("not-a-real-key")
        self.m._save_env_key("APNS_KEY_ID", "K1")
        self.m._save_env_key("APNS_TEAM_ID", "T1")
        self.m._save_env_key("APNS_P8_PATH", p8)
        self.m._send_voip = self.real_voip
        self.m._apns_alert_push = self.real_apns
        _FakeHTTP.sent = []
        _FakeHTTP.status = 200
        _FakeHTTP.reason = ""
        stack = contextlib.ExitStack()
        stack.enter_context(mock.patch.object(httpx, "Client", _FakeHTTP))
        stack.enter_context(mock.patch.object(jwt, "encode", lambda *a, **k: "provider-token"))
        return stack

    def register_watch(self, token=WATCH):
        r = self.client.post("/register", json={"device_token": PHONE, "bundle_id": "com.enriquecodes.jarvis",
                                                "watch_token": token}, headers=bearer())
        self.assertEqual(r.status_code, 200, r.text)
        return r.json()

    # ---- /register and /health ---------------------------------------------------------------

    def test_register_stores_the_watch_token_lowercased_and_health_reports_it(self):
        r = self.register_watch(WATCH.upper())
        self.assertEqual(r["registered"], True)
        self.assertTrue(r["watch_registered"])
        self.assertEqual(self.m._load_env()["WATCH_DEVICE_TOKEN"], WATCH)
        self.assertEqual(self.m._load_env()["DEVICE_TOKEN"], PHONE)
        health = self.client.get("/health").json()
        self.assertTrue(health["device_registered"])
        self.assertTrue(health["watch_registered"])
        self.assertEqual(health["last_watch_push_error"], "")

    def test_an_absent_watch_token_changes_nothing_and_an_empty_one_clears_it(self):
        self.register_watch()
        r = self.client.post("/register", json={"device_token": PHONE, "bundle_id": "x"}, headers=bearer())
        self.assertEqual(r.status_code, 200)
        self.assertTrue(r.json()["watch_registered"], "No watch_token in the body leaves the stored one")
        self.assertEqual(self.m._load_env()["WATCH_DEVICE_TOKEN"], WATCH)
        r = self.client.post("/register", json={"device_token": PHONE, "watch_token": ""}, headers=bearer())
        self.assertEqual(r.status_code, 200)
        self.assertFalse(r.json()["watch_registered"])
        self.assertEqual(self.m._load_env()["WATCH_DEVICE_TOKEN"], "")
        self.assertFalse(self.client.get("/health").json()["watch_registered"])

    def test_a_malformed_watch_token_is_refused_and_the_registration_is_kept(self):
        self.register_watch()
        for bad in ("nothex", "ab" * 10, "cd" * 32 + "gh"):
            r = self.client.post("/register", json={"device_token": PHONE, "watch_token": bad}, headers=bearer())
            self.assertEqual(r.status_code, 400, bad)
            self.assertIn("watch_token", r.json()["detail"])
            self.assertEqual(self.m._load_env()["WATCH_DEVICE_TOKEN"], WATCH, "A refused token overwrites nothing")
            self.assertEqual(self.m._load_env()["DEVICE_TOKEN"], PHONE)

    # ---- the VoIP split ----------------------------------------------------------------------

    def test_a_call_pushes_the_phone_then_the_watch_with_the_same_payload(self):
        self.register_watch()
        r = self.client.post("/call", json={"reason": "Standup time"}, headers=bearer())
        self.assertEqual(r.status_code, 200)
        self.assertEqual(r.json()["pushed"], True)
        call_id = r.json()["call_id"]
        self.assertEqual([entry[2] for entry in self.voip], [PHONE_TOPIC, WATCH_VOIP_TOPIC])
        self.assertEqual([entry[0] for entry in self.voip], [PHONE, WATCH])
        self.assertEqual([entry[3] for entry in self.voip], ["LAST_PUSH_ERROR", "LAST_WATCH_PUSH_ERROR"])
        phone, watch = self.voip[0][1], self.voip[1][1]
        self.assertEqual(phone, watch, "Both devices get the one payload")
        self.assertEqual(phone, {"reason": "Standup time", "call_id": call_id, "scheduled_by": None,
                                 "gateway_ws": "/voice-gw"})

    def test_without_a_watch_token_only_the_phone_is_pushed(self):
        self.client.post("/register", json={"device_token": PHONE}, headers=bearer())
        r = self.client.post("/call", json={"reason": "Standup time"}, headers=bearer())
        self.assertTrue(r.json()["pushed"])
        self.assertEqual([(e[0], e[2]) for e in self.voip], [(PHONE, PHONE_TOPIC)])

    def test_one_device_ringing_is_enough_for_the_call_to_count_as_sent(self):
        self.register_watch()
        self.outcome[PHONE_TOPIC] = False
        self.outcome[WATCH_VOIP_TOPIC] = True
        r = self.client.post("/call", json={"reason": "Standup time"}, headers=bearer())
        self.assertTrue(r.json()["pushed"], "The Watch rang, so the call is not a failure")
        self.outcome[WATCH_VOIP_TOPIC] = False
        r = self.client.post("/call", json={"reason": "Standup time"}, headers=bearer())
        self.assertFalse(r.json()["pushed"], "Nothing rang anywhere")

    def test_the_scheduler_retries_only_when_nothing_rang(self):
        self.register_watch()
        due = {"call_id": "aaaa1111", "at_iso": "2020-01-01T00:00:00+00:00", "reason": "Standup time",
               "scheduled_by": None, "device_token": PHONE}
        self.m._save_schedule([dict(due), dict(due, call_id="bbbb2222")])
        self.outcome[PHONE_TOPIC] = False
        self.m._run_scheduler_tick()
        self.voip.clear()
        # Both went out to the Watch alone and both count as fired: the schedule is empty.
        self.assertEqual(len(self.m._load_schedule()), 0)
        self.assertEqual(len(self.alerts), 0)

        self.m._save_schedule([dict(due)])
        self.outcome[WATCH_VOIP_TOPIC] = False
        self.m._run_scheduler_tick()
        self.assertEqual([(e[0], e[2]) for e in self.voip], [(PHONE, PHONE_TOPIC), (WATCH, WATCH_VOIP_TOPIC)],
                         "The phone and the Watch are both tried again")
        self.assertEqual(len(self.m._load_schedule()), 1, "A call nothing heard stays scheduled")
        self.assertEqual(self.m._load_drops(), [], "One failed tick is no reason to give up")

    def test_voip_sends_go_out_on_the_topic_they_are_given(self):
        with self.real_senders():
            ok = self.m._send_voip(WATCH, {"call_id": "abc", "reason": "x"}, self.m.WATCH_VOIP_TOPIC,
                                   error_key="LAST_WATCH_PUSH_ERROR", token_name="WATCH_DEVICE_TOKEN")
            self.assertTrue(ok)
            # The phone's last failure is already on record.
            self.m._save_env_key("LAST_PUSH_ERROR", "410 BadDeviceToken at 1")
            _FakeHTTP.status = 400
            _FakeHTTP.reason = "BadDeviceToken"
            ok = self.m._send_voip(WATCH, {"call_id": "abc"}, self.m.WATCH_VOIP_TOPIC,
                                   error_key="LAST_WATCH_PUSH_ERROR", token_name="WATCH_DEVICE_TOKEN")
            self.assertFalse(ok)
        self.assertEqual(_FakeHTTP.sent[0]["headers"]["apns-topic"], WATCH_VOIP_TOPIC)
        self.assertEqual(_FakeHTTP.sent[0]["headers"]["apns-push-type"], "voip")
        self.assertEqual(_FakeHTTP.sent[0]["headers"]["apns-priority"], "10")
        self.assertEqual(_FakeHTTP.sent[0]["headers"]["authorization"], "bearer provider-token")
        self.assertTrue(_FakeHTTP.sent[0]["url"].endswith("/3/device/" + WATCH))
        self.assertEqual(_FakeHTTP.sent[0]["json"], {"aps": {}, "call_id": "abc", "reason": "x"})
        self.assertEqual(_FakeHTTP.sent[1]["headers"]["apns-topic"], WATCH_VOIP_TOPIC)
        cfg = self.m._load_env()
        self.assertEqual(cfg["LAST_WATCH_PUSH_ERROR"], "400 BadDeviceToken at %d" % int(time.time()))
        self.assertEqual(cfg["LAST_PUSH_ERROR"], "410 BadDeviceToken at 1",
                         "A Watch failure never writes the phone's error key")

    def test_the_phone_topic_is_its_bundle_and_an_empty_token_sends_nothing(self):
        with self.real_senders():
            self.m._save_env_key("APNS_BUNDLE_ID", "com.enriquecodes.jarvis")
            self.assertTrue(self.m._send_call(PHONE, {"call_id": "abc"}))
            self.assertEqual([s["headers"]["apns-topic"] for s in _FakeHTTP.sent], [PHONE_TOPIC])
            # No Watch registered: the Watch leg is skipped without a request.
            self.assertFalse(self.m._send_voip("", {"call_id": "abc"}, self.m.WATCH_VOIP_TOPIC,
                                               error_key="LAST_WATCH_PUSH_ERROR", token_name="WATCH_DEVICE_TOKEN"))
        self.assertEqual(len(_FakeHTTP.sent), 1)

    # ---- /call/ended -------------------------------------------------------------------------

    def test_call_ended_reaches_the_watch_as_a_silent_push(self):
        self.register_watch()
        r = self.client.post("/call/ended", json={"call_id": "ab12cd34"}, headers=bearer())
        self.assertEqual(r.status_code, 200, r.text)
        self.assertEqual(r.json(), {"ok": True, "pushed": True})
        self.assertEqual(self.alerts, [
            ({"aps": {"content-available": 1},
              "jarvis": {"kind": "call", "event": "ended", "call_id": "ab12cd34"}},
             WATCH, WATCH_TOPIC, "LAST_WATCH_ERROR", "5", "Watch")])

    def test_call_ended_is_for_the_app_only_and_needs_a_call_id(self):
        self.register_watch()
        raw = json.dumps({"call_id": "ab12cd34"}).encode()
        self.assertEqual(self.client.post("/call/ended", content=raw, headers=agent(raw)).status_code, 401)
        self.assertEqual(self.client.post("/call/ended", content=raw).status_code, 401)
        self.assertEqual(self.client.post("/call/ended", json={"call_id": "  "}, headers=bearer()).status_code, 422)
        self.assertEqual(self.client.post("/call/ended", json={}, headers=bearer()).status_code, 422)
        self.assertEqual(self.alerts, [], "Nothing is pushed for a refused or id-less end")

    def test_call_ended_without_a_watch_is_ok_and_pushes_nothing(self):
        r = self.client.post("/call/ended", json={"call_id": "ab12cd34"}, headers=bearer())
        self.assertEqual(r.status_code, 200)
        self.assertEqual(r.json()["pushed"], False)
        self.assertEqual(self.alerts, [])

    def test_the_watch_silent_push_uses_the_watch_topic(self):
        # No Watch registered: nothing goes out, and that is not an error.
        with self.real_senders():
            self.assertFalse(self.m._send_watch_silent({"aps": {"content-available": 1}, "jarvis": {"kind": "call"}}))
            self.assertEqual(_FakeHTTP.sent, [])
        self.register_watch()
        with self.real_senders():
            self.assertTrue(self.m._send_watch_silent({"aps": {"content-available": 1}, "jarvis": {"kind": "call"}}))
        self.assertEqual(len(_FakeHTTP.sent), 1)
        sent = _FakeHTTP.sent[0]
        self.assertEqual(sent["headers"]["apns-topic"], WATCH_TOPIC)
        self.assertEqual(sent["headers"]["apns-push-type"], "alert")
        self.assertEqual(sent["headers"]["apns-priority"], "5")
        self.assertTrue(sent["url"].endswith("/3/device/" + WATCH))
        self.assertEqual(sent["json"]["aps"], {"content-available": 1})


if __name__ == "__main__":
    unittest.main()
