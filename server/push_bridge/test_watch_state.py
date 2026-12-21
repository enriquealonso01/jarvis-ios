"""The Watch's sleep word in the bridge. The phone writes it with the app's Bearer alone and an
agent's HMAC is refused for that; anything but the three words is refused; the latest word wins;
and what an agent reads is one context line that counts only on the morning it was read, so
yesterday's word never passes for today's. Run: python3 -m unittest discover -s server/push_bridge

Plain unittest like the rest of the folder; the senders are never reached, as these routes push
nothing.
"""
import base64
import importlib
import json
import os
import sys
import tempfile
import time
import unittest
from unittest import mock

from fastapi.testclient import TestClient

from test_watch_tokens import DASH_SECRET, SECRET, agent, bearer

HERE = os.path.dirname(os.path.abspath(__file__))


class WatchStateCase(unittest.TestCase):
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

    def post(self, state, headers):
        return self.client.post("/watch/state", json={"state": state}, headers=headers)

    def test_the_phone_writes_the_word_and_it_is_read_back_with_a_context_line(self):
        reply = self.post("rested", bearer())
        self.assertEqual(reply.status_code, 200, reply.text)
        self.assertEqual(reply.json()["state"], "rested")
        # The word alone is on disk.
        on_disk = json.loads(self.m.WATCH_STATE_PATH.read_text())
        self.assertEqual(sorted(on_disk), ["state", "updated_at"])

        read = self.client.get("/watch/state", headers=agent(b""))
        self.assertEqual(read.status_code, 200, read.text)
        body = read.json()
        self.assertEqual(body["state"], "rested")
        self.assertTrue(body["is_today"])
        self.assertEqual(body["context_line"], "The owner slept rested last night (Apple Watch).")
        self.assertIsInstance(body["age_s"], int)

    def test_the_latest_word_wins(self):
        self.assertEqual(self.post("rested", bearer()).status_code, 200)
        self.assertEqual(self.post("recover", bearer()).status_code, 200)
        body = self.client.get("/watch/state", headers=agent(b"")).json()
        self.assertEqual(body["state"], "recover")
        self.assertEqual(body["context_line"],
                         "The owner woke up low on sleep today (Apple Watch: recover). Keep asks light and few.")

    def test_an_agent_cannot_write_the_word(self):
        body = json.dumps({"state": "rested"}).encode()
        for headers in (agent(body), {}, {"Authorization": "Bearer nope"}):
            reply = self.client.post("/watch/state", content=body, headers=headers)
            self.assertEqual(reply.status_code, 401, reply.text)
        self.assertFalse(self.m.WATCH_STATE_PATH.exists())

    def test_anything_but_the_three_words_is_refused(self):
        for state in ("unknown", "", "Rested!", "sleepy", None, 3):
            reply = self.post(state, bearer())
            self.assertEqual(reply.status_code, 422, f"{state!r}: {reply.text}")
        self.assertFalse(self.m.WATCH_STATE_PATH.exists())

    def test_nothing_is_said_until_a_word_arrived(self):
        body = self.client.get("/watch/state", headers=agent(b"")).json()
        self.assertIsNone(body["state"])
        self.assertIsNone(body["updated_at"])
        self.assertIsNone(body["age_s"])
        self.assertFalse(body["is_today"])
        self.assertEqual(body["context_line"], "")

    def test_yesterdays_word_is_not_todays(self):
        self.post("normal", bearer())
        record = {"state": "normal", "updated_at": int(time.time() - 26 * 3600)}
        self.m.WATCH_STATE_PATH.write_text(json.dumps(record))
        body = self.client.get("/watch/state", headers=bearer()).json()
        self.assertEqual(body["state"], "normal")
        self.assertFalse(body["is_today"])
        self.assertEqual(body["context_line"], "")

    def test_the_rule_is_the_calendar_day_not_the_hour_count(self):
        def at(year, month, day, hour, minute):
            return time.mktime((year, month, day, hour, minute, 0, 0, 0, -1))

        # Read at 23:50 and looked at 20 minutes later: a new day began, so it is not today's.
        late = {"state": "normal", "updated_at": at(2026, 12, 20, 23, 50)}
        self.assertEqual(self.m._watch_context_line(late, now=at(2026, 12, 21, 0, 10)), "")
        self.assertNotEqual(self.m._watch_context_line(late, now=at(2026, 12, 20, 23, 59)), "")
        # Read just after midnight and looked at that evening: nearly a day old, still today's.
        early = {"state": "rested", "updated_at": at(2026, 12, 21, 0, 10)}
        self.assertNotEqual(self.m._watch_context_line(early, now=at(2026, 12, 21, 23, 50)), "")
        # No time at all is no word.
        self.assertEqual(self.m._watch_context_line({"state": "normal", "updated_at": 0}), "")

    def test_a_corrupt_file_reads_as_no_word(self):
        self.m.WATCH_STATE_PATH.write_text("{not json")
        body = self.client.get("/watch/state", headers=agent(b"")).json()
        self.assertIsNone(body["state"])
        self.assertEqual(body["context_line"], "")


if __name__ == "__main__":
    unittest.main()
