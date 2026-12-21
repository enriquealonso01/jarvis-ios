"""The Watch's sleep word in the bridge. The phone writes it with the app's Bearer alone and an
agent's HMAC is refused for that; anything but the three words is refused, and so is a word from
another day; the latest word wins; and what an agent reads is one context line that counts only on
the day the Watch read it for, so a word that arrived late never passes for today's. Run:
python3 -m unittest discover -s server/push_bridge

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


def at(year, month, day, hour, minute):
    """A local-time moment, as seconds since 1970."""
    return time.mktime((year, month, day, hour, minute, 0, 0, 0, -1))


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

    def post(self, state, headers, day="today"):
        """A POST as the phone makes it. `day` is the stamp; anything but a string sends none."""
        body = {"state": state}
        if isinstance(day, str):
            body["day"] = self.m._watch_day() if day == "today" else day
        return self.client.post("/watch/state", json=body, headers=headers)

    def test_the_phone_writes_the_word_with_its_day_and_it_is_read_back_with_a_context_line(self):
        reply = self.post("rested", bearer())
        self.assertEqual(reply.status_code, 200, reply.text)
        self.assertEqual(reply.json()["state"], "rested")
        # The word and the day it was read for are on disk: nothing else.
        on_disk = json.loads(self.m.WATCH_STATE_PATH.read_text())
        self.assertEqual(sorted(on_disk), ["day", "state", "updated_at"])
        self.assertEqual(on_disk["day"], self.m._watch_day())

        read = self.client.get("/watch/state", headers=agent(b""))
        self.assertEqual(read.status_code, 200, read.text)
        body = read.json()
        self.assertEqual(body["state"], "rested")
        self.assertEqual(body["day"], self.m._watch_day())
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
        body = json.dumps({"state": "rested", "day": self.m._watch_day()}).encode()
        for headers in (agent(body), {}, {"Authorization": "Bearer nope"}):
            reply = self.client.post("/watch/state", content=body, headers=headers)
            self.assertEqual(reply.status_code, 401, reply.text)
        self.assertFalse(self.m.WATCH_STATE_PATH.exists())

    def test_anything_but_the_three_words_is_refused(self):
        for state in ("unknown", "", "Rested!", "sleepy", None, 3):
            reply = self.post(state, bearer())
            self.assertEqual(reply.status_code, 422, f"{state!r}: {reply.text}")
        self.assertFalse(self.m.WATCH_STATE_PATH.exists())

    def test_a_word_from_another_day_is_refused_and_leaves_todays_word_alone(self):
        """Yesterday's word, kept on a Watch whose iPhone was out of reach all day, is not today's
        context: the bridge used to stamp it with the time it arrived, which made it today's."""
        self.assertEqual(self.post("rested", bearer()).status_code, 200)
        for day in (self.m._watch_day(time.time() - 26 * 3600), self.m._watch_day(time.time() + 26 * 3600),
                    "", "21/12/2026", None):
            reply = self.post("recover", bearer(), day=day)
            self.assertEqual(reply.status_code, 422, f"{day!r}: {reply.text}")
        body = self.client.get("/watch/state", headers=agent(b"")).json()
        self.assertEqual(body["state"], "rested", "A refused word replaces nothing")
        self.assertTrue(body["is_today"])

    def test_nothing_is_said_until_a_word_arrived(self):
        body = self.client.get("/watch/state", headers=agent(b"")).json()
        self.assertIsNone(body["state"])
        self.assertIsNone(body["day"])
        self.assertIsNone(body["updated_at"])
        self.assertIsNone(body["age_s"])
        self.assertFalse(body["is_today"])
        self.assertEqual(body["context_line"], "")

    def test_a_word_read_yesterday_is_not_todays_however_lately_it_arrived(self):
        yesterday = self.m._watch_day(time.time() - 26 * 3600)
        record = {"state": "normal", "day": yesterday, "updated_at": int(time.time())}
        self.m.WATCH_STATE_PATH.write_text(json.dumps(record))
        body = self.client.get("/watch/state", headers=bearer()).json()
        self.assertEqual(body["state"], "normal")
        self.assertEqual(body["day"], yesterday)
        self.assertFalse(body["is_today"], "It arrived this minute, and was read for another day")
        self.assertEqual(body["context_line"], "")

    def test_the_day_is_counted_from_four_in_the_morning_as_the_watch_counts_it(self):
        # The same moment on either side of four: a day begins there, not at midnight.
        self.assertEqual(self.m._watch_day(at(2026, 12, 21, 3, 59)), "2026-12-20")
        self.assertEqual(self.m._watch_day(at(2026, 12, 21, 4, 0)), "2026-12-21")

        # Read just before midnight and looked at twenty minutes later: still the same day.
        late = {"state": "normal", "day": "2026-12-20", "updated_at": int(at(2026, 12, 20, 23, 50))}
        self.assertNotEqual(self.m._watch_context_line(late, now=at(2026, 12, 21, 0, 10)), "")
        self.assertEqual(self.m._watch_context_line(late, now=at(2026, 12, 21, 4, 10)), "")

        # A word from before the day was stamped says nothing: it cannot be known to be today's.
        unstamped = {"state": "rested", "updated_at": int(time.time())}
        self.assertEqual(self.m._watch_context_line(unstamped), "")

    def test_a_corrupt_file_reads_as_no_word(self):
        self.m.WATCH_STATE_PATH.write_text("{not json")
        body = self.client.get("/watch/state", headers=agent(b"")).json()
        self.assertIsNone(body["state"])
        self.assertEqual(body["context_line"], "")


if __name__ == "__main__":
    unittest.main()
