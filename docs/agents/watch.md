# Apple Watch app

`JarvisWatchApp` is a watchOS 11 SwiftUI app embedded in `HermesMobile`
(bundle id `com.enriquecodes.jarvis.watchkitapp`, its own App ID), with its
widget extension `JarvisWatchWidgets` (`…watchkitapp.widgets`) embedded in the
Watch app: the Smart Stack widget and the Action button's controls. The iPhone is
the relay: it holds the JARVIS sign-in and the approvals signing key, so the
Watch holds no credential and links no package (WebRTC and LiveKit ship no
watchOS slice). The Watch never places a call: it has no dial pad and no
start-call button, and only ever answers one.

**Audio plays on iPhone.** The Watch answers, mutes and ends; the phone carries
the call on its speaker. The call screen says so the first time.

## What the Watch does

- **Home** leads with the last thing JARVIS said in the marked chat, then a
  big round microphone button (the double tap gesture's target) with **Ask
  JARVIS** under it, the requests, what waits for the iPhone, the
  phone's sessions (title, profile, opening words: the host's `preview` is a
  session's first prompt, never JARVIS's last line) and the settings. With no
  data it says "Open JARVIS on iPhone."
- **A chat.** Tapping one marks it (the chat Home's card shows) and opens it
  (`ChatView`): its last messages, at most 10 of at most 1,500 characters, a
  cut one marked; Reply, which records for that chat, and four one-tap replies, sent as plain text
  without the voice note's marker (`WatchVoiceNote.isSpoken`). The model reads
  it (`readChat`) while the screen is the stack's last: every 4 seconds while
  the owner waits for an answer, else every 30. Home reads the marked chat on
  its own 30-second tick, for its card and the widget. The last reading is
  kept, so the chat opens at once.
- **The answer.** An Ask, a recorded reply and a quick reply start a
  `WatchAnswerWait` in their chat (a plain voice note does not: its new chat is
  the iPhone's to show): the answer is what JARVIS says after the owner's own
  message once the host is no longer on a turn there. Anything said on the way
  is shown with a haptic, but is not the answer. After two minutes the screen
  says the answer will be in the chat and goes back to the slow read. Each
  message of JARVIS's has a button that reads it aloud (`WatchSpeaker`,
  `AVSpeechSynthesizer`), never over a JARVIS call.
- **Voice note.** Recorded audio, never the system dictation: no path in the
  app presents a text input. The mic button, the Action button and a widget tap
  open the note screen (`NoteView`), which records from the moment it shows
  (`WatchRecorder`: AAC `.m4a`, mono, 16 kHz, at most five minutes; the
  `audio` background mode keeps it going when the wrist comes down). Send (the
  double tap's target) stops the clip and hands it to `WCSession.transferFile`
  with a `WatchClip` as its metadata; the system queues it, wakes an iPhone app
  that is not running, and keeps it if the Watch app is closed. Send waits for
  nothing: the clip and what it is are on disk first (`WatchClipShelf`), and
  whatever the link could not take is handed over when it activates (so at each
  launch) or the phone comes into reach; a transfer the system gives up on
  waits there again. The phone
  sends it to a **new chat**, as its own Quick Voice does, and answers with a
  `WatchClipResult`. The screen says **Sending…** until then, **Sent to a new
  chat.** and closes; out of reach, that the note goes when the iPhone is in
  reach; after a minute without an answer, that the iPhone will finish it; a
  refusal, the phone's reason, with Try again only when the note surely went
  nowhere. A clip under a second is dropped with a word. A microphone that does
  not open (permission, a refused session, tried four times because a cold
  launch can ask too early) is a line on the screen. A back swipe while
  recording is Cancel; a JARVIS call that covers the screen, or an
  interruption, ends the recording and leaves the clip waiting for Send. An ask
  that comes while one records changes nothing; one already handed over needs no
  screen, so the next note can start at once. `WatchNoteFlow` is the pure
  state machine, tested on the phone.
- **Ask JARVIS.** The same recording and the same new chat; when the phone
  answers with the chat, the Watch marks it, opens it, waits for the answer and
  reads it aloud unless Settings > Read answers aloud is off. The transcript
  comes back in the result because it is how `WatchAnswerWait` finds the
  owner's message.
- **Reply** on a chat's screen records the same way for that chat (the clip
  names it), and waits there for the answer.
- **Text that waits.** Quick replies sent out of reach wait in
  `WatchVoiceNoteOutbox` (oldest first, at most 20) and go when the iPhone is
  back. One the phone refused stays on Home with its reason: a tap offers Try
  again and Delete. Notes an older build dictated and kept go out the same way.
- **Control Center, Action button, Siri, Shortcuts.** Four places open from
  outside: Ask JARVIS, Voice note, What's waiting (the requests) and Last reply
  (the marked chat). They are offered twice. As App Shortcuts (`WatchShortcuts`,
  the app's alone, English phrases only), each has a small `AppIntent` that
  opens the app. On watchOS 26 they are controls too (`DictateNoteControl`,
  `JarvisControls`; the bundle lists them under `if #available(watchOS 26.0, *)`),
  for Control Center, the Smart Stack and the Action button. Each control has an
  intent of its own in `WatchControlIntent.swift`, compiled into both the app
  and the extension, as a control that opens its app requires. Every one reaches
  the model through `WatchControlOpener` (a closure the app wires at launch; a
  tap that arrives first is held; one the system ran in the extension leaves its
  place in the App Group for 20 s, `WatchPendingEntry`). A fifth App Shortcut,
  Say what's waiting, speaks the count the app last wrote for the widget and
  opens nothing. Every tap follows `WatchDeepLink`'s rule: nothing opens while a
  JARVIS call holds the wrist, ringing or live.

  What the owner's Watch (an Ultra on watchOS 27.0) has shown, 2026-12-25:
  - A shortcut run from the Shortcuts list reaches the app and records.
  - The Action button's Shortcut list shows no app shortcuts at all (cause not
    looked into). A control is therefore the only way to put Voice note on the
    Action button: Watch Settings, Action Button, Controls.
  - Build 129's controls, which all ran one `OpenIntent`, answered a tap in
    Control Center with "Voice Note failed"; nothing reached the app. Its
    metadata was as Apple documents, the same flags as the shortcuts' intents.
  - Build 131 tries two shapes: Voice note, Ask JARVIS and What's waiting are
    plain intents (`supportedModes` foreground, no parameter), Last reply is an
    `OpenIntent`. Not yet known which one watchOS takes: a simulator cannot tap
    a placed control, so only the owner's wrist and the Watch's trace
    (`entry control=…` / `entry control(open)=…`, `app:` or `ext:`) can say.
- **Smart Stack widget.** `JarvisStatusWidget` in `JarvisWatchWidgets`. The
  wide and inline ones show how many requests wait for the owner and how many
  notes wait for the iPhone; when neither does, JARVIS's last line in the
  marked chat, or "Nothing is waiting." before one was read. The circular one
  shows the count, else JARVIS's microphone. The Watch app writes it all into
  the App Group it shares with the extension (`WatchWidgetStatus`,
  `UserDefaults(suiteName:)` from the `WatchAppGroupIdentifier` Info.plist key)
  and calls `WidgetCenter.shared.reloadAllTimelines()` on a change; the
  extension reads nothing else, no phone, no HealthKit, no network. So the line
  is as fresh as the Watch app's last read. A tap opens the requests when some
  wait, else the quick note when notes wait for the iPhone, else the chat, else
  Home (`jarvis-watch://requests`, `note`, `chat`, `home`; the circular one's
  is `requests` or `note`; `.onOpenURL` in `RootView`). During a JARVIS call a tap opens
  nothing and is not kept for after it (`WatchDeepLink.opening(onCall:)`):
  kept, it would write the note screen under the call and open the microphone by
  itself when the call ended. Without the App Group attached to both App IDs
  (a manual portal step; `beta` drops it and says so) the widget reads zeros
  and stays calm.
- **Settings. Sleep-aware JARVIS.** Off by default, and while it is off
  nothing is read from HealthKit. Turning it on asks to read sleep analysis
  and heart-rate variability once (`NSHealthShareUsageDescription`; the
  entitlement is on the Watch app only, not the extension). Once a day,
  the first time the app is active once the night is plausibly over,
  `WatchSleepReader` sums last night's sleep stages (six the evening
  before until one in the afternoon) and the night's mean HRV (SDNN, ms)
  on the wrist, and `WatchReadiness.derive` turns them into one word:
  `recover` under 6 hours, HRV under 40 or little deep and REM sleep;
  `rested` from 7.5 hours with a good share of it and HRV of 60 or more;
  `normal` between; under 3 hours `unknown`, and nothing changes.
  The HRV is the sleep's alone, read from the first sleep's start to the
  last one's end (`WatchSleepNight.sleepWindow`): a reading taken while
  winding down in the evening or awake in the morning is not the night's.
  Averaged in, such readings would pull a good night under the 40 that
  says `recover`.
  "Plausibly over" is `WatchReadiness.nightIsFinished`: at least four
  in the morning (asked of the clock before anything is asked of
  HealthKit), and either nothing was recorded or five hours have passed
  since the night's first sleep and its last sleep ended a quarter of an
  hour ago. Until then the read is not spent, so a glance at five after
  four hours asleep does not fix the day's word as `recover`; the next
  open after a finished night reads it. The word goes to the phone as
  `readiness`, stamped with the day it was read for, pending until the
  phone acknowledges it; Settings shows "Today: <word>". No sample leaves
  the Watch and the phone keeps nothing.
- **Requests.** One list, newest first, of the JARVIS box's approvals and of
  agent-runtime requests (command, link, security finding) from every session,
  with the choices the phone's card shows. An arrival is a local notification
  with the choices as actions; an action answers in place. The request stays
  pending until the server confirmed.
- **Calls.** The Watch's own PushKit token rings its own CallKit call for 45
  seconds. Answer, Mute and End steer the phone; the screen mirrors the
  phone's transcript and mute state.

## The wire

`HermesMobile/Features/Watch/WatchWire.swift` is compiled into both targets.
`WatchMessage` is one Codable enum carried as JSON in a `WCSession` message:
`hello`, `fetch`, `voiceNote`, `answer`, `call`, `readiness` and `readChat` go
Watch → phone; `snapshot`, `voiceNoteResult`, `answerResult`, `callState`,
`readinessResult`, `chat` and `clipResult` come back. A recorded note is not a
message but a file, with a `WatchClip` as its metadata: metadata the phone
cannot read is still a note for a new chat. A message the receiver does not know decodes to
nil and is dropped, so either side can be updated first (a known `readiness`
with an unknown word decodes as `unknown`). `readiness` carries the word
(`state`) and the day it was read for (`day`, as `WatchReadiness.dayKey`
writes it: a calendar date counted from four in the morning); a word from
a Watch on an older build has no `day` and reads without one.
`WatchRequestsStore`, `WatchVoiceNoteOutbox`, `WatchNoteFlow`,
`WatchReadiness`, `WatchChat`, `WatchAnswerWait` and `WatchWidgetStatus` are shared pure types with tests on
the phone.

## The relay on the phone

`PhoneWatchLink` (`HermesMobile/Features/Watch/`), started from
`PushAppDelegate`. It reads a snapshot every 15 seconds for as long as iOS
runs the app, the background included, once a Watch is known: the session
reports one paired with the app installed, or one has sent a message. Until
then the relay only answers; a phone without a Watch reads nothing, not
even for a ring or an approval push. It sends the Watch what changed: in
reach at once; otherwise queued (`transferUserInfo`) when the snapshot holds
a request the Watch has not been told of, which wakes a Watch that is not
showing; otherwise as the application context, which the Watch reads when it
comes back. Two more reads exist outside the cadence: a ring (the VoIP push
that wakes the app also triggers a read at once) and an approval push that
banners over the open app (`PushAppDelegate` refreshes the store, then the
snapshot).

- **Snapshot.** `AllSessionsRequestWatcher` reads the whole host
  (`session.active_list`, then `approval.pending` for each session with a turn
  in flight, whatever the host calls its state; one it calls idle is not
  asked), whether or not a chat has it open. The box is read alongside it
  (`JarvisApprovalsStore.refresh(force: false)`: joins a read under way, skips
  one taken in the last 10 seconds), whether or not the Approvals page is
  open, and its approvals are merged in. `approval.pending` carries no time,
  so a request is dated when it was first seen. A request is keyed by its
  listed session's `id`, the runtime id; the stored key is the separate
  `session_key` beside it (`HermesRunSettlement.states` reads that one). At
  the pin (`ca678285`, `HERMES_AGENT_TESTED_SHA`) `approval.pending` resolves
  `session_id` as a live runtime only, so a stored key is a 4001, and
  `approval.respond` takes the same id and falls back to durable identity on a
  4001. A read resumes no chat: resuming would attach this phone to each
  session it listed.
- **Answer.** A box approval goes through `JarvisApprovalsStore.decide` and is
  signed on the phone; a runtime request goes through `approval.respond`. The
  Watch hears `sent` only when the server said so. A refusal (401, 403, a
  method the host does not know) comes back as `failed` with the card's own
  sentence; anything else is `uncertain`, with the chat card's wording for it,
  so the Watch does not invite a second answer.
- **Chat.** `readChat` reads the stored session's transcript pages
  (`BotTransport.sessionMessages`, the phone chat's own history read) through
  `HermesTranscriptProjection`, back at most three pages, and hands over the
  owner's and JARVIS's messages as plain words: no Markdown marks, no `MEDIA:`
  paths, a `jarvis-rich` block as its `fallbackText`. Whether a turn is under
  way is asked first (`session.active_list`), so a turn it calls over has every
  row it saved in the pages read after. It resumes no session. A read that
  failed says why (`failure`) and carries no messages.
- **Recorded note.** `session(_:didReceive:)` reads the file before it returns
  (the system deletes it then) and works in background time. A clip that names
  no chat goes through `QuickVoiceSender.deliverAndTell`: transcribe, ask which
  Bot owns it, new chat, submit. A reply is transcribed the same way on its
  chat's Profile and submitted into that chat, its clip kept in
  `VoiceNoteLocalStore` so the bubble plays. `WatchClipLedger` remembers the
  ids taken, across launches, so no clip is sent twice; only one that surely
  never reached JARVIS may come again. The result goes back at once when the
  Watch is in reach, else queued. Each step is in the client log under `watch`.
- **Text.** A quick reply (or an older Watch's dictated note, as
  `VoiceNoteText.message(transcript:)`) goes through `session.resume` and
  `prompt.submit` into the chat it names.
- **Call.** `CallManager.watchCallState` mirrors the call; the Watch's answer
  drives the same CallKit action as the phone's button, with the speaker on.
  The Watch's PushKit token rides on its `hello`, and is said again on each
  tick until the phone answers one carrying it, so a token that arrives out of
  reach does not wait for the next launch. The phone forwards it in
  `POST /bridge/register` as `watch_token`.
- **Readiness.** A word is today's context only on the day it was read
  for, and all three sides keep it so: the Watch keeps a pending word only
  on its own day and drops it on the next; `PhoneWatchLink` forwards a word
  as `POST /bridge/watch/state` (`JarvisCallEndpoints.bridgeRequest`, so
  Debug builds use the QA bridge) only when its `day` is today's by the
  same `WatchReadiness.dayKey`, and the bridge refuses any other day.
  One that is not today's is acknowledged all the same
  (`readinessResult(sent: true)`, as `unknown` is) so the Watch stops
  asking: retrying could never make an old word today's. The word is sent
  again when the iPhone is back in reach until it was taken, while its day
  lasts.

## The bridge

`server/push_bridge/`: `POST /bridge/register` takes an optional `watch_token`,
every VoIP push also goes to the Watch (topic `com.enriquecodes.jarvis.watchkitapp.voip`),
`POST /bridge/call/ended` is acknowledged and pushes nothing (tokens are
topic-bound, below), and `POST /bridge/watch/state` (app Bearer only) keeps
the Watch's latest sleep word with the day it was read for, refusing a word
from another day or without one (422), which `GET /bridge/watch/state` hands
an agent as `context_line`, empty once that day has passed. The README's
deploy step is the maintainer's to run.

## Limits

- **A request reaches the Watch as late as the phone's next read.** With the
  phone app in the foreground that is at most 15 seconds. With the phone
  locked and idle the app is suspended and reads nothing: an alert push (the
  bridge's own for a box approval) shows a banner on the phone but does not
  wake the app's code, the app registers no background fetch, and at the pin
  the dashboard has no REST route for approvals (they are gateway RPCs,
  `session.active_list` and `approval.pending`, read over a socket opened
  for the wake and closed again). So a request filed while the phone is dark
  reaches the Watch at the next moment iOS runs the app: a JARVIS call (its
  push wakes the app, the ring reads at once, and the call's audio keeps the
  app reading every 15 seconds), the grace after the app leaves the
  foreground (about 30 seconds), or the owner opening the app. Worst case is
  unbounded. A reliable path needs a server-side wake for runtime requests (a
  silent push) or background fetch; both are out of this change.
- **The Watch hears a queued snapshot in the background.** watchOS resumes
  the Watch app for a `WKWatchConnectivityRefreshBackgroundTask`; the app
  holds the task for 5 seconds while the message arrives, then posts the
  notification and marks the task done. When the system delivers is its call.
- watchOS suspends an app it has backgrounded, so a plain snapshot or a mirrored
  call state reaches the Watch only while its app is active or ringing. The
  30-second fetch runs while the Watch is showing.
- APNs tokens are topic-bound: the Watch's PushKit token belongs to its `.voip`
  topic, so the bridge sends it VoIP pushes only and `call/ended` pushes nothing
  (an alert to that token is a `BadDeviceToken`). The Watch's ring stops on the
  call state the phone mirrors (`idle` or `failed` for its call, or a call
  already up: answered on iPhone), and on its own after 45 seconds. A background
  end while the Watch app is suspended would need the Watch to register for
  remote notifications as well and report a second token; that is not built.
- A real ring, the microphone, wrist haptics and the file transfer between a
  real Watch and iPhone are verified on hardware, not by the test suite.
- An iPhone on a build from before recorded notes takes no file: the note is
  lost, and the Watch says only that it is on its way. Update the iPhone first.
- The sleep word is read only while the Watch app is active: there is no
  background refresh, so a Watch that is never opened says nothing.
  Whether the night is over is a clock rule
  (`WatchReadiness.nightIsFinished`), not a sign that the owner is awake:
  five hours in, a long stage can leave the last sample more than a quarter
  of an hour behind and the night so far is read. The bridge takes a word
  for today's by its own clock, so a Watch in another time zone than the
  box's has its word refused for the hours the two disagree, and dropped
  when its day ends.
- The controls need watchOS 26 or later: the owner's Watch (an Ultra 4 on
  watchOS 27) has them. On watchOS 11 through 25 only the App Shortcuts exist,
  and whether the Action button lists them is not known: on the owner's Watch
  its Shortcut list shows none.
- An answer is waited for only while the Watch app runs. With the wrist down
  the system may suspend it, and it reads again when it is next up.
- The App Group `group.com.enriquecodes.jarvis$(APP_IDENTIFIER_SUFFIX)` is
  shared with the phone. It must be attached to both Watch App IDs in the
  developer portal by hand (`portal` enables HealthKit and Push; App Groups
  have no API), or `UserDefaults(suiteName:)` in the widget reads a suite of
  its own. The extension's own App ID (`…watchkitapp.widgets`) needs no hand
  step: `TARGETS` in the Fastfile has it, so `portal` registers it and `beta`
  profiles it with the rest.

## Testing

Phone side, in `HermesMobileTests`: `WatchWireTests`,
`WatchRequestsStoreTests`, `AllSessionsRequestWatcherTests`,
`CallManagerWatchTests`, `PhoneWatchLinkTests`, `WatchNoteFlowTests` (the
recording's states, what may be sent again, an ask while one records),
`WatchChatTests` (what crosses, and the wait for an answer), `WatchReadinessTests` (the rule from a night's
stages, that only the sleep window's HRV readings are the night's, and
when the day's read is spent) and `WatchWidgetStatusTests`
(what the widget shows, where a tap lands, and that a call holds the wrist). They
stand in for `WCSession` and never reach the bridge or CallKit. Do not send
a `hello(watchToken:)` or call `registerWatchToken` in a test: both write
the token to `UserDefaults` and can POST to the production bridge. A test
that calls `PhoneWatchLink.start()` ends with `await link.stop()` before it
returns: the loop `start()` begins otherwise outlives an async test, which
crashed the run when a test left it running. The bridge's own routes have
unittests beside `main.py` (`test_watch_state.py`).

The Watch app and its widget extension bundle the Watch's own String Catalog,
guarded like the phone's ([Localization](i18n.md)); `ci/check_string_catalog.py`
reads both targets' extracted keys against that one catalog.
