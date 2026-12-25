# JARVIS push bridge (server side)

The FastAPI service behind `https://jarvis.enriquecodes.com/bridge/*` (systemd `jarvis-ios-bridge`,
127.0.0.1:9160): VoIP pushes and scheduled calls, device registration, named secrets, in-app
feedback, and since 2026-10-22 **Bot routing** (`POST /route`).

Auth is dual on every endpoint: an agent's `x-bridge-sig` HMAC, or the app's dashboard Bearer
(the native access token `JarvisVoiceAuth` mints from the saved sign-in).

## `POST /route` (Bot routing)

Body `{"text": "<the first message of a new chat>", "profile": "default"}`. Runs the box's
`/usr/local/bin/jarvis-route` (the profile router in `~/.hermes/dispatcher/profile_router.py`)
and answers `{"profile": "ios" | "general", "confidence": 0.95, "reason": "…", "title": "iOS Builder" | null}`.
The app moves a new general chat into the named Bot when the confidence is at least 0.7
(`JarvisBotRouting`); 503 or a slow answer leaves the chat general.

When the box's session code is installed (`JARVIS_SESSION_PATH`, default `/opt/jarvis-session`) and its
`router` switch is on for the iPhone app, that router answers instead, in the same shape. It answers
`general` for every chat it does not move, so its own threshold decides and not the app's. The body may
then also carry `chat_id` (one decision per chat) and `attachments: true` (never moved). With the code
missing, broken or switched off the CLI answers as before.

Two more routes belong to that session code and have no older stand-in. Both answer 503 when it is
missing, broken or switched off:

- `POST /route/undo {"chat_id"}` marks the move of that chat as wrong: `{"undone": true | false}`,
  false when there was no move to undo.
- `POST /continue {"chat_id", "to_role", "brief"}` records a hand-over from a running chat to a
  specialist and answers `{"profile", "title", "seed_message"}`: the app opens a new chat in `profile`
  and sends `seed_message` as its first message. 422 for an unknown specialist. It follows the
  `session` switch, since that is what makes JARVIS offer the button.

## Approvals (human in the loop, since 2026-11-12)

An agent files a decision for Enrique, he answers on the app's Approvals page, the system runs the
approved action and wakes the agent. The store and every rule live in the box CLI
`/usr/local/bin/jarvis-approval` (JARVIS-V2 `services/approvals`, `docs/approvals.md`); the bridge
is only transport. These four routes are the exception to "auth is dual":

| Route | Who | What |
|---|---|---|
| `GET /approvals` | app Bearer or agent HMAC | `{count, pending[], recent[], key_fingerprint, alert_registered}` |
| `POST /approvals/{id}/decision` | **app only** | `{decision: approve\|deny\|retry, signature, exp, input?, note?}`; 403 bad signature, 409 already answered otherwise, 422 invalid input |
| `POST /approvals/register` | **app only** | `{alert_token?, signing_key?}`: the APNs alert token and the phone's Ed25519 public key |
| `POST /approvals/notify` | **agent HMAC only** | `{event: new\|outcome\|wake_failed\|badge, title?, body?, badge, id?}` sends an alert push |

The answer is signed on the phone (Ed25519 over `jarvis-approval-v1`, id, type, subject, decision,
sha256 of the input or `-`, expiry; one per line) and verified by the CLI, so an agent's HMAC can
never answer for him. Pasted input goes to the CLI on stdin. Alert pushes use the same APNs key as
the VoIP ones on the app's own topic; the token is `ALERT_DEVICE_TOKEN` in `apns.env`.
Tests: `python -m pytest server/push_bridge -q`.

## Live Activities (since 2026-12-02)

The app draws a chat's Lock Screen / Dynamic Island card while it is in front; once iOS suspends
it, only a push can change the card. The app hands each activity's push token here and one watcher
thread keeps the card true until the turn ends. Both routes take the **app's Bearer only**.

| Route | Body | What |
|---|---|---|
| `POST /activities/register` | `{owner, session_id, token, profile?, title?, started_at?}` | Upserts by `owner` (the ActivityKit activity id). `session_id` is the stored session key, `token` the activity's push token as hex. A newer activity for the same session replaces the older one. 400 on bad input. |
| `POST /activities/retire` | `{owner}` | Forgets it. Always `{"ok": true}`. |

- `profile` is normally absent: it is looked up in the session stores (`~/.hermes/state.db`, then
  each `~/.hermes/profiles/*/state.db`). A new chat no store holds yet registers anyway and is
  looked up again on every tick.
- `title` is normally absent: an alert names the session by its stored title, else "JARVIS".
- `started_at` goes into a push only when the registration carried one; the app otherwise keeps
  the start its activity began with.

Every 3 s, and only while an activity is registered, the watcher reads each session's state: the
dashboard's `session.active_list` first (one JSON-RPC socket to `127.0.0.1:9119`, opened with a
token this box mints), else the newest row of the session's messages (done = an assistant row with
no tool calls and `finish_reason` stop or length), following a compression to the session the chat
moved to. It pushes `update` when the status changes (priority 10, with a sound when it starts
waiting for him), a change of tool alone at most every 10 s (priority 5), and a refresh every 4
minutes. The `end` goes out only after two ticks in a row saw the turn over, since a goal
continuation starts the next turn within a couple of seconds. Records expire after 8 hours; a
token Apple refuses is dropped. `content-state` is what `AgentRunActivityAttributes.ContentState`
decodes: `{"v": 1, "status": running|waiting|done, "tool"?, "tool_calls"?, "started_at"?, "updated_at"}`.

State: `/opt/jarvis-ios-bridge/activities.json` (0600). `GET /health` reports `activities` and
`last_activity_push_error`. The live read needs the `websockets` package in the bridge's venv
(`/opt/jarvis-ios-bridge/venv/bin/pip install websockets`); without it the bridge still runs and
goes by the session stores alone. Env: `BRIDGE_HERMES_HOME` (default `/root/.hermes`),
`BRIDGE_DASH_URL` (default `http://127.0.0.1:9119`).

## Apple Watch (since 2026-12-20)

The Watch app (`com.enriquecodes.jarvis.watchkitapp`) rings with the phone and answers approvals;
the phone stays the relay. It registers its own PushKit token through the phone and gets every
VoIP push on its own topic; no second APNs key.

| Route | Who | Change |
|---|---|---|
| `POST /register` | app Bearer | gains an optional `watch_token` (the Watch's PushKit token, lowercase hex 64–200). Absent leaves the stored one alone; `""` clears it. Stored as `WATCH_DEVICE_TOKEN`. |
| `GET /health` | — | adds `watch_registered` and `last_watch_push_error`. |
| `POST /call/ended` | **app Bearer only** | `{call_id}` is acknowledged (`{"ok": true}`) and pushes nothing: APNs refuses an alert to the Watch's PushKit token, which belongs to its `.voip` topic (`BadDeviceToken`). The Watch stops ringing from the call state the phone mirrors over WatchConnectivity, or after its own 45-second ring. 422 without a `call_id`. |
| `POST /watch/state` | **app Bearer only** | `{state, day}`: the Watch's one word on how its owner slept last night, `rested`, `normal` or `recover`, and the day it was read for (`YYYY-MM-DD`, a day counted from four in the morning, as the Watch's `WatchReadiness.dayKey`), forwarded by the phone (Sleep-aware JARVIS, off unless the owner turns it on). The latest word is kept in `watch_state.json`; anything but the three words is a 422, and so is a word from another day or without one: a word kept on a Watch whose iPhone was out of reach is not today's context however late it arrives. Only the word and its day are sent: the sleep and HRV samples stay on the Watch. |
| `GET /watch/state` | app Bearer or agent HMAC | `{state, day, updated_at, age_s, is_today, context_line}`. `context_line` is the line an agent reads as context, and it is empty until a word arrived and once the day it was read for has passed, which `is_today` says: `day` decides, not when the word arrived. |

- Every VoIP send (`POST /call` and the scheduler tick) goes to `DEVICE_TOKEN` on `<APNS_BUNDLE_ID>.voip`
  first, then to `WATCH_DEVICE_TOKEN` on `com.enriquecodes.jarvis.watchkitapp.voip` when one is stored.
  The payload is the same for both, and a call counts as pushed when at least one device was sent to.
- The Watch has its own error key (`LAST_WATCH_PUSH_ERROR`), so a Watch failure never
  overwrites the phone's `LAST_PUSH_ERROR` and a Watch success never clears it.
- Not deployed with the patch: the live bridge runs `origin/v3`, and this lands only once that branch does.

Tests: `python -m pytest server/push_bridge -q`, or for the Watch alone without pytest,
`python3 -m unittest discover -s server/push_bridge -p 'test_watch_tokens.py'` (the sleep word:
`-p 'test_watch_state.py'`).

## Deploy (box, as root)

The service runs from its own checkout of this repo, so the app checkout can move between
branches without taking the bridge down:

```bash
cd /root/projects/jarvis-ios-bridge && git fetch -q origin && git checkout -q --detach origin/v3
systemctl restart jarvis-ios-bridge && curl -s 127.0.0.1:9160/health
```

`WorkingDirectory=/root/projects/jarvis-ios-bridge/server/push_bridge` in the unit; state stays
in `/opt/jarvis-ios-bridge/` (`apns.env`, `shared_secret`, counters, schedule). The unit file
here is the reference copy.
