"""Contract tests for POST /route. Run: python -m pytest server/push_bridge -q

The CLI and the box's session code are stubs: these tests pin which of the two answers, that a broken
session code never breaks the route, and that a chat the session router did not move reads `general`.
"""
import base64
import hashlib
import hmac
import importlib
import json
import os
import sys
import time

import pytest
from fastapi.testclient import TestClient

HERE = os.path.dirname(os.path.abspath(__file__))
DASH_SECRET = b"0123456789abcdef0123456789abcdef"
CLI = {"profile": "ios", "confidence": 0.75, "reason": "from the cli", "title": "iOS Builder"}

CLI_STUB = r'''#!{python}
import json, sys
open({log!r}, "a").write(json.dumps(sys.argv[1:]) + "\n")
print(json.dumps({answer!r}))
'''

API_STUB = r'''
import json, os
def enabled(app, name):
    return (app, name) == ("hermex", "router") and os.environ.get("STUB_ROUTER") == "on"
def route(text, app, current_profile, chat_id, *, attachments=False):
    if os.environ.get("STUB_RAISES"):
        raise RuntimeError("no")
    return {"profile": "ios", "confidence": 0.9, "title": "iOS Builder", "move": os.environ["STUB_MOVE"] == "yes",
            "reason": json.dumps([text, app, current_profile, chat_id, attachments])}
'''


@pytest.fixture
def bridge(tmp_path, monkeypatch):
    cfg = tmp_path / "config.yaml"
    cfg.write_text("dashboard:\n  basic_auth:\n    username: enrique\n    secret: {}\n".format(base64.b64encode(DASH_SECRET).decode()))
    log, cli = tmp_path / "cli.log", tmp_path / "jarvis-route"
    cli.write_text(CLI_STUB.format(python=sys.executable, log=str(log), answer=CLI))
    cli.chmod(0o755)
    monkeypatch.setenv("BRIDGE_STATE_DIR", str(tmp_path))
    monkeypatch.setenv("BRIDGE_SHARED_SECRET", "bridge-test-secret")
    monkeypatch.setenv("BRIDGE_DASH_CONFIG", str(cfg))
    monkeypatch.setenv("BRIDGE_ROUTE_BIN", str(cli))
    monkeypatch.setenv("JARVIS_SESSION_PATH", str(tmp_path / "session"))
    monkeypatch.setenv("STUB_MOVE", "yes")
    for name in ("STUB_ROUTER", "STUB_RAISES"):
        monkeypatch.delenv(name, raising=False)
    monkeypatch.setattr(sys, "path", [HERE] + sys.path)

    def forget():
        for name in [n for n in sys.modules if n.split(".")[0] == "jarvis_session"]:
            del sys.modules[name]

    forget()
    import main
    m = importlib.reload(main)

    class B:
        client = TestClient(m.app)

        @staticmethod
        def session(code):
            package = tmp_path / "session" / "jarvis_session"
            package.mkdir(parents=True)
            (package / "__init__.py").write_text("")
            (package / "api.py").write_text(code)
            importlib.invalidate_caches()

        @staticmethod
        def ask(**body):
            r = B.client.post("/route", headers=bearer(), json={"text": "the watch app", "profile": "default", **body})
            assert r.status_code == 200, r.text
            return r.json()

        @staticmethod
        def cli_calls():
            return [json.loads(x) for x in log.read_text().splitlines()] if log.exists() else []

    yield B
    forget()


def bearer():
    blob = json.dumps({"sub": "enrique", "kind": "access", "exp": int(time.time()) + 600}, separators=(",", ":")).encode()
    return {"Authorization": "Bearer " + base64.urlsafe_b64encode(blob + hmac.new(DASH_SECRET, blob, hashlib.sha256).digest()).decode()}


def test_without_session_code_the_cli_answers(bridge):
    assert bridge.ask() == CLI
    assert bridge.cli_calls() == [["--current", "default", "the watch app"]]


def test_switched_off_the_cli_answers(bridge):
    bridge.session(API_STUB)
    assert bridge.ask() == CLI


@pytest.mark.parametrize("code", ["def broken(:", "raise SystemExit(3)", "import no_such_module_here", "x = 1",
                                  "def enabled(app, name):\n    raise OSError()"])
def test_broken_session_code_leaves_the_cli(bridge, code):
    bridge.session(code)
    assert bridge.ask() == CLI


def test_session_router_moves(bridge, monkeypatch):
    monkeypatch.setenv("STUB_ROUTER", "on")
    bridge.session(API_STUB)
    got = bridge.ask(chat_id="c1", attachments=True)
    assert (got["profile"], got["confidence"], got["title"]) == ("ios", 0.9, "iOS Builder")
    assert set(got) == set(CLI)
    assert json.loads(got["reason"]) == ["the watch app", "hermex", "default", "c1", True]
    assert json.loads(bridge.ask()["reason"])[3:] == [None, False], "today's app sends no chat id"
    assert bridge.cli_calls() == []


def test_not_moved_reads_general_whatever_the_confidence(bridge, monkeypatch):
    monkeypatch.setenv("STUB_ROUTER", "on")
    monkeypatch.setenv("STUB_MOVE", "no")
    bridge.session(API_STUB)
    got = bridge.ask()
    assert (got["profile"], got["confidence"], got["title"]) == ("general", 0.9, None)


def test_failing_session_router_keeps_the_chat_general(bridge, monkeypatch):
    monkeypatch.setenv("STUB_ROUTER", "on")
    monkeypatch.setenv("STUB_RAISES", "1")
    bridge.session(API_STUB)
    assert bridge.ask()["profile"] == "general"
    assert bridge.cli_calls() == []


def test_sign_in_and_text_are_still_required(bridge):
    assert bridge.client.post("/route", json={"text": "x"}).status_code == 401
    assert bridge.client.post("/route", headers=bearer(), json={"text": " "}).status_code == 400
