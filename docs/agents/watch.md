# Apple Watch app

`JarvisWatchApp` is a watchOS 11 SwiftUI app embedded in `HermesMobile`
(bundle id `com.enriquecodes.jarvis.watchkitapp`, its own App ID). The iPhone is
the relay: it holds the JARVIS sign-in and the approvals signing key, so the
Watch holds no credential and links no package (WebRTC and LiveKit ship no
watchOS slice). The Watch never places a call: it has no dial pad and no
start-call button, and only ever answers one.

**Audio plays on iPhone.** The Watch answers, mutes and ends; the phone carries
the call on its speaker. The call screen says so the first time.

## What the Watch does

- **Home** lists the phone's sessions (title, profile, last line) under a
  big round microphone button. With no data it says "Open JARVIS on iPhone."
- **Voice note.** Dictated on the Watch with the system keyboard and sent as
  the user's own message to the chat the home list marks; no new chat is
  started. Out of reach it is kept in `WatchVoiceNoteOutbox` (oldest first, at
  most 20) and sent when the iPhone is reachable again. A note the phone
  refuses stays in the outbox with the phone's one-line reason, and is not
  sent again on its own; tapping it on the note screen takes it back into the
  draft, where it can be changed, sent again or dropped.

  **It is the system dictation, the only voice input watchOS offers.** The
  watchOS SDK has no Speech module to import: a Watch target that tries fails
  to resolve it. Apple lists `SFSpeechRecognizer`, and the newer
  `SpeechAnalyzer`, for every platform but watchOS, and the watchOS 26
  release notes say the Speech framework is not in the watchOS SDK, so no app
  recognizes speech on the wrist. The keyboard's dictation does, on the
  device, on Apple Watch Series 9 and later; the owner starts it from the
  keyboard, since WatchKit's text-input controller only offers dictation as
  one option beside plain text and emoji. JARVIS records nothing there: the
  Watch's `Info.plist` carries neither `NSMicrophoneUsageDescription` nor
  `NSSpeechRecognitionUsageDescription`, and only text crosses to the iPhone.
  A recorder that sends audio to the iPhone to transcribe was considered and
  is not the design: it would make audio leave the Watch.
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
`hello`, `fetch`, `voiceNote`, `answer` and `call` go Watch → phone; `snapshot`,
`voiceNoteResult`, `answerResult` and `callState` come back. A message the
receiver does not know decodes to nil and is dropped, so either side can be
updated first. `WatchRequestsStore` and `WatchVoiceNoteOutbox` are shared pure
types with tests on the phone.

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
- **Note.** Submitted as `VoiceNoteText.message(transcript:)` through
  `prompt.submit` into the chat the Watch was showing.
- **Call.** `CallManager.watchCallState` mirrors the call; the Watch's answer
  drives the same CallKit action as the phone's button, with the speaker on.
  The Watch's PushKit token rides on its `hello`, and is said again on each
  tick until the phone answers one carrying it, so a token that arrives out of
  reach does not wait for the next launch. The phone forwards it in
  `POST /bridge/register` as `watch_token`.

## The bridge

`server/push_bridge/`: `POST /bridge/register` takes an optional `watch_token`,
every VoIP push also goes to the Watch (topic `com.enriquecodes.jarvis.watchkitapp.voip`),
and `POST /bridge/call/ended` is acknowledged and pushes nothing (tokens are
topic-bound, below). The README's deploy step is the maintainer's to run.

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
- A real ring, audio, wrist haptics and the dictation keyboard's focus are
  verified on hardware, not by the test suite.

## Testing

Phone side, in `HermesMobileTests`: `WatchWireTests`,
`WatchRequestsStoreTests`, `AllSessionsRequestWatcherTests`,
`CallManagerWatchTests` and `PhoneWatchLinkTests`. They stand in for
`WCSession` and never reach the bridge or CallKit. Do not send a
`hello(watchToken:)` or call `registerWatchToken` in a test: both write the
token to `UserDefaults` and can POST to the production bridge. A test that
calls `PhoneWatchLink.start()` ends with `await link.stop()` before it
returns: the loop `start()` begins otherwise outlives an async test, which
crashed the run when a test left it running.

The Watch bundles its own String Catalog, guarded like the phone's
([Localization](i18n.md)).
