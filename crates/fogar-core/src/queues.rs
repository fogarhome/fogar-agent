//! Every queue in the agent, its capacity and its full-policy (fogar-longrun-reliability rule 2).
//! Changing a capacity or a policy is a reviewed change: update this table and the tests that
//! prove it (`queues::tests`, `link::tests`, `tests/events_link.rs`, `tests/soak.rs`).
//!
//! | Queue | Producer -> consumer | Capacity | When full |
//! |---|---|---|---|
//! | mic chunks (`EventStream<AudioChunk>`) | audio adapter -> capture gate | `MIC_CHUNKS` (~1 s of 20 ms chunks) | adapter drops NEWEST, counts (`EventStream::dropped`); never blocks the audio thread. Only open while a take is open (`capture.rs`, the consent gate) |
//! | capture device jobs (async `AudioSource::open` / `ActiveCapture::close`, issues #24, #31) | capture gate -> its own tasks, one owned `JoinSet` | `CAPTURE_JOBS` opens in flight, plus the closes | admission control: a `CaptureStart` while an open runs (also a late one past its deadline) is refused `Busy` at once, and so is one whose open meets the adapter's `DeviceBusy` (an abandoned open still stopping; no backoff); a close is never refused (one per take); a start arriving while the previous take's close runs waits for it (still under `capture::OPEN_DEADLINE` from the request) so the device is never opened while closing; each job is bounded by the adapter (`OPEN_MAX` / `CLOSE_MAX`) and on the core side by `capture::OPEN_DEADLINE` / `capture::CLOSE_DEADLINE` (past it the task is aborted: the adapter abandons the open, the dropped handle stops by itself; a late open result is released); on stop the gate waits `capture::RELEASE_WAIT_ON_STOP`, then aborts what is left |
//! | permission request waiters | IPC `RequestMicPermission` -> capture gate | `IPC_MAX_CONNS` on one pending prompt | an extra waiter is answered at once with the current status; each waiter's IPC side gives up after `Config::mic_permission_wait` and gets the current status |
//! | dictation audio (S4 PR 5b) | engine (each capture chunk, f32le) -> the take's `/speech/dictation` task | `DICTATION_AUDIO` (3 s of 20 ms chunks) | the engine `try_send`s; FULL cuts the take to Review (counted `dictation_audio_cuts`), never a silent drop; after `end` the task sends what is queued, each write under `write_timeout` and all of it (with the wait for the close) within `dictation_end_wait` |
//! | dictation partials | dictation task -> engine (the live line) | `DICTATION_PARTIALS` | shed NEWEST and count (`dictation_partials_shed`): the next partial replaces it anyway. Finals never go through a queue: the task joins them (capped at `SEND_TEXT_MAX_BYTES`) and returns them when it ends |
//! | dictation tasks | engine -> one owned `JoinSet` drained in its `select!` | `DICTATIONS` (one at a time) | admission control: a `CaptureStart` while a dictation is still open (recording, waiting for its final, or closing after a discard) is refused `Busy`, so a new connect never closes the old one with 4901; each task is bounded by its deadlines (`connect_timeout`, `write_timeout`, `dictation_end_wait`, `close_timeout`); never reconnects; the engine's handle holds a cancel guard, so a discard, the link down, a sign-out or the agent stopping make the task close its socket (under `close_timeout`) and end in any phase, `end` sent or not; on stop it gets `dictation::CLOSE_ON_STOP`, then it is aborted |
//! | listened reply (or alert) audio (S4 PR 6, «Escuchar») | the listen's `/speech` task -> engine -> playback gate | `LISTEN_AUDIO` pieces (a live reply's history id once found, then chunks, each ≤ `MAX_CHUNK_BYTES`, ~0.33 s), tagged with the listen's sequence | backpressure, never a drop: the task awaits room (`send`), and the engine reads the queue only while the gate holds less than `listen::AHEAD` of audio (polling every `listen::POLL` while it holds more), so the HTTP stream is read at the speaker's pace; chunks of a replaced listen are dropped on arrival; the task's every `chunk()` is under `listen::IDLE` |
//! | listen tasks | engine -> one owned `JoinSet` drained in its `select!` | `LISTENS` (one at a time) | a new `Listen` or `ListenAlert` aborts the running one (its connection closes), an alert's own voice (`AlertShown`) never does; an alert dealt with anywhere, `StopListening`, an accepted take, a sign-out (or revoked credential), a fresh link of another account, the asking connection going away and the agent stopping end it too (opening or leaving the conversation, `CancelTurn`, the link down and a fresh link of the same account do not); each step under `http_timeout`, the body under `listen::IDLE` per chunk |
//! | `/events` reader (`SseReader`) | stream body -> link | `fogar_proto::sse::MAX_EVENT_BYTES` (128 KiB, GUESSED) per event, one chunk (`MAX_CHUNK_BYTES`) of parsed items at a time | an oversize event is skipped without buffering, counted (`events_oversize`) and turned into a must-deliver `Inbound::Resync` (re-fetch) |
//! | inbound events (`Inbound`) | link -> engine | `INBOUND` messages AND `INBOUND_BYTES` bytes (each `Event` charged by its data length) | must-deliver: byte charge + `reserve()`, each under `inbound_deadline`; the resume id (`Last-Event-ID`) advances only after the engine accepted the event. On deadline the stream is dropped and resumed after a backoff from the last accepted id (the gateway replays, nothing is lost) |
//! | push `audio` events | link | none | dropped in the link and counted (`events_audio_dropped`), also on the `?audio=1` stream of the notification device: nothing plays until S4b, and no path feeds the playback gate |
//! | push audio choice (`/events?audio=1`, the notification device's `client_id`) | engine -> link | `watch` (1) | coalesce: the latest choice wins; only the named device's stream asks for audio; a change reopens the stream once as a planned reconnect (`Last-Event-ID`, no `Down`), counted `stream_audio_switches`; the link keeps a sender so the branch never sees a closed channel |
//! | unseen TTS buffer (one turn's audio waiting to be confirmed visible, or for the output to open; idle in 4a: nothing feeds the gate and IPC v6 has no `TurnVisible`, PR 5 decides how a turn is confirmed) | engine -> playback gate (`playback.rs`) | `playback::UNSEEN_MAX_SAMPLES` (3 s at 24 kHz, ~144 KB) | unconfirmed: the turn is MUTED, its audio discarded and counted (`tts_turns_muted`, `tts_samples_muted`); also when `playback::VISIBLE_DEADLINE` (2 s from `turn_start`) passes. Confirmed but the device is not ready: drop NEWEST, count `tts_samples_dropped`; a failed or late open drops what waited (counted) |
//! | playback device jobs (async `AudioSink::open` / `ActivePlayback::close`, issues #24/#25/#31) | playback gate -> its own tasks, one owned `JoinSet` | one open in flight, plus the closes | no second open while one runs (also a late one past `playback::OPEN_DEADLINE`, aborted; a result that already arrived is released) or while a close runs (each aborted past `capture::CLOSE_DEADLINE`); opens only for confirmed audio and after the backoff (500 ms doubling to 8 s) of a failed open or a dead output (a `DeviceBusy` open backs off too, keeping the confirmed audio that waits); a close is never refused (one per opened output); on stop the gate waits 500 ms, then aborts what is left |
//! | playback buffer | playback gate -> audio sink adapter | adapter-owned, bounded | `ActivePlayback::write` accepts what fits; the gate counts the rest in `tts_samples_dropped`; a dead output (`is_alive` false) gets nothing and is released |
//! | engine commands (typed text, cancel, open, new, withdraw, older page, notification device (also what the relay's `me_update` answered), vocabulary list/add/delete, group create/move/rename/delete, GitHub link state, alert shown/listen/seen/snooze, timer cancel, capture start/mode/end, permission request) | IPC connections -> engine | `ENGINE_COMMANDS` | the IPC answers "busy" at once (`try_send`, never waits) and counts `engine_commands_busy`; each command carries a `oneshot` the IPC awaits under `write_timeout` (`write_timeout + http_timeout` for withdraw, older page, notification device, the alert actions, the vocabulary, the group and the link-state requests, answered after their gateway call), and a command whose reply was abandoned is skipped, not executed late |
//! | voice level (S10) | engine -> the connection that owns the open take | `watch` (1) | coalesce: latest level wins, at most `CAPTURE_LEVEL_HZ` a second, none when it did not change; it goes with the open take (an unsent last level is dropped) |
//! | `Dictated` (S10) | engine -> the connection that opened the take | one `oneshot` per take | never full; the engine dropping it = the take failed (the IPC delivers an empty one); the connection gone = the words are dropped |
//! | conversation view | engine -> each conversation-subscribed connection | `watch` (1) | coalesce: latest view wins, never a backlog; each push runs under `write_timeout` and a miss closes the connection; the view itself is bounded (`CONVERSATION_MAX_TURNS`, `CONVERSATION_MAX_TEXT_BYTES`) |
//! | link state / health | many -> readers | `watch` (1) | coalesce: latest value wins |
//! | IPC connections | IPC adapter -> service | `IPC_MAX_CONNS` concurrent (subscribers included) | further accepts wait (the accept branch is disabled while full); a connection idle for `Config::ipc_idle_timeout` (30 s) is closed, so silent clients cannot hold the slots; a SUBSCRIBED connection is exempt from the idle close but each push runs under `write_timeout` and a miss closes it |
//! | status subscription | link view -> each subscribed connection | `watch` (1) | coalesce: latest value wins, a push is skipped when the status did not change; never a backlog |
//! | engine REST calls (S4 PR 4a) | engine -> gateway over `GatewayHttp`, one owned `JoinSet` drained in the engine's `select!` | writes (send, create, cancel, withdraw, `PATCH /auth/me`, `POST /approvals/{id}`, an alert seen or snoozed, a timer cancelled) and the app's vocabulary and group writes (add, delete; create, move, rename, delete): `REST_IN_FLIGHT`; reads: at most one vocabulary list and one link preview (`/links/preview`, IPC v17; another asked meanwhile is answered "no state") (outside that cap), one list, one group catalogue (folded like the list), one `/auth/me`, one agents list, one `GET /approvals`, one `GET /notices`, one `GET /automations` and one open step (state or history) at a time (a newer open aborts the older step), and one older page | admission control: a write beyond `REST_IN_FLIGHT` is refused at once (the IPC answers busy, counted `rest_busy`; a withdraw is answered `ActionRefused(Busy)`); a list, `/auth/me` or agents refresh asked while one runs is folded into one more after it; a failed `/auth/me` or agents list gets ONE delayed retry (`FETCH_RETRY_AFTER`, 5 s) per fresh link, reset by a fresh link or a sign-out, folded like any refresh; a failed list is asked again until it comes while online (after `FETCH_RETRY_AFTER`, then every `UNKNOWN_REFRESH_EVERY`, 30 s; never after a refusal or a body over the cap), and the list and the catalogue on every `Up`; one older page in flight: a `LoadOlder` for that same `(conversation, before)` waits for it (at most `IPC_MAX_CONNS` waiters), any other is refused `ActionRefused(Busy)` at once, and the page itself is cut to `conversation::OLDER_PAGE_BYTES` (stateless: the agent keeps no pages and no cursor, the app sends `before`); one `PATCH /auth/me` at a time: the same choice asked meanwhile waits for it (≤ `IPC_MAX_CONNS`), the opposite one is refused `Busy` at once; every call runs under `Config::http_timeout` and its body is capped by the port (`HttpCall::max_body`); signing out aborts the set |
//! | open-conversation buffer | link events of the conversation being opened (or of conversations not listed when a create started, while it is in flight) -> store | `conversation::BUFFER_EVENTS` (256) and `BUFFER_BYTES` (64 KiB, each event charged its SSE data length) | overflow: everything buffered is dropped (memory freed), counted `open_overflows`, and the conversation is opened again (state + history) |
//! | conversation list | engine -> each list-subscribed connection (`ListConversations`) | `watch` (1) | coalesce: latest list wins, published only when it changed (compared before it is built), never a backlog; it says whether it came (`ListState`); ≤ `conversation::LIST_MAX` items; each push under `write_timeout`, a miss closes the connection |
//! | group catalogue (IPC v15) | engine -> each list-subscribed connection (`ConversationGroups`) | `watch` (1) | coalesce: latest catalogue wins, published only when it changed, never a backlog; ≤ `GROUPS_MAX` names of ≤ `GROUP_NAME_MAX_BYTES`; each push under `write_timeout`, a miss closes the connection |
//! | conversation store (`Chat`) | engine -> tests | `watch` (1) | coalesce: latest value wins; bounded inside (`LIST_MAX` items, `MAX_ENTRIES` and `CONVERSATION_MAX_TEXT_BYTES` for the open one, plus the entries of the last `conversation::RECENT_MAX` left, each within the same bounds: the oldest goes) |
//! | the person changed and the engine was not told (`Account::me_owed`) | the relay -> engine | `Notify` (1) | coalesce: the engine reads `/auth/me` again |
//! | account generation | IPC login/logout -> link; the link (what it read, or a revocation) -> relay | `watch` (1), with the address and token in memory | coalesce: the link only needs "the account changed", then re-reads it; the relay drops what is in flight |
//! | reconnect request | IPC reconnect -> parked link | `watch` (1) | coalesce: many clicks are one new attempt; a request seen before the link parked is discarded |
//! | discovery probes | IPC `Discover` -> gateway `/.well-known` | the saved address and this machine (2 probes, at once), then at most `MAX_TAILNET_PEERS` tailnet peers of 9 addresses each (name over `https` on each of `discovery::TAILNET_HTTPS_PORTS`, IP over `http`) taken from one queue by `discovery::MAX_PROBES_AT_ONCE` (64) workers | a FIFO queue in start order (every peer's 8444 and IP first, then the older ports); a peer that already answered better is skipped; the workers stop after `probe_timeout` (after the tailnet query under `tailnet_timeout`) and what is left is not probed; a cancelled request drops the sets and aborts them |
//! | relay calls (IPC v24, `GatewayCall`, `ipc/relay.rs`) | IPC connections -> gateway, each in its connection's own task (never the engine, nor `REST_IN_FLIGHT`) | `RELAY_IN_FLIGHT`, the house stream included; `UPLOADS` and `DOWNLOADS` apart for files; one per connection | admission control: one more is answered `GatewayFailed(Busy)` at once (`try_acquire`, counted `rest_busy`). A body is capped by the port (`HttpCall::max_body`, ≤ 1 MiB; a message's file is never whole here, ≤ `MAX_FILE_BYTES`) and goes to the app in parts of ≤ `GATEWAY_PART_MAX_BYTES`, each push under `write_timeout`; the stream keeps no more than one chunk and reads the next only after the app took it. Each call has its deadline (`HttpCall::deadline` or `Config::http_timeout`), the stream `Config::events_read_timeout` without a byte. The app leaving, the account changing or being revoked, or the agent stopping drops it; never repeated. A message with files (v27) comes up in parts, each asked for with `GatewayNext`, before anything is asked of the gateway, ≤ `GATEWAY_FILES_BODY_MAX_BYTES`, each under `Limits::idle_timeout`. A request sent meanwhile waits its turn (one; a second, or any during the stream, closes the connection) |
//! | home's state watchers (IPC v9, `WatchSystemState`) | IPC connections -> engine | one owner per connection, so at most `IPC_MAX_CONNS` | no queue: the engine keeps the owners and drops the closed ones before each read; with none left the reads stop. Accepted only for an administrator |
//! | a reply's file on its way (`GET /conversations/{id}/messages`) | engine -> gateway, in the REST `JoinSet` | ONE timer and one read at a time, only for the open conversation | read `FILES_AFTER` (12 s) after it was shown and the same after each answer, at most `FILES_TRIES` (5) times since the last turn that ended with one (any other turn that ends leaves room for one more); each is one read, or up to three in a row when the page is too large (50, 10, 1 messages), each under `Config::http_timeout`, or a whole opening if a file does not say its message; never more than `FILES_READS` (50) reads since the person opened the conversation or since a read left no file on its way (giving up does not count). Then the file says it did not come (or, if the last read failed or did not reach its message, that nobody could look). Another opening or account drops the timer and ignores the answer |
//! | home's state reads (`GET /system/state`) | engine -> gateway, in the REST `JoinSet` | ONE at a time, shared by every watcher | never overlapping: the next read is due `SYSTEM_STATE_EVERY` (2.5 s) after the previous one ended; each under `Config::http_timeout`, body ≤ `SYSTEM_STATE_MAX_BODY_BYTES` (what fits one IPC frame once escaped: (`MAX_FRAME_BYTES` − 1 KiB) / 2 = 31 KiB), a larger one is pushed `Failed(TooLarge)` and the next read waits `SYSTEM_STATE_TOO_LARGE_EVERY` (30 s); 401/403, a sign-out, another account or losing admin stop them (pushed `Failed(Forbidden)`); offline the read waits for the link |
//! | home's state and account/orchestrator status | engine -> each watching / subscribed connection | `watch` (1) each | coalesce: latest value wins, never a backlog; each read is pushed once (a sequence number marks it new); each push under `write_timeout`, a miss closes the connection; a read that does not fit one frame goes as `too_large` |
//! | approvals tray (IPC v10, gateway §20, `approvals.rs`) | `/events` `approval_*` and `GET /approvals` -> engine | `APPROVALS` items | the gateway never sends more than 64; on a 65th, drop a closed (held) one first, otherwise refuse the newest (`approvals_refused_full`) and re-read with `GET /approvals` on the next resync. Every `GET /approvals` read (one at a time, on each fresh link and resync) REPLACES the pending set (ids are the gateway's in-memory UUIDs: all change after a gateway restart); events arriving while the read is in flight are kept (`APPROVALS_REPLAY`, past it the read is done once more) and replayed after it; a 404 is a gateway older than 5.16: live events only until the next fresh link. A closed one stays `approvals::RESOLVED_HOLD` (8 s): the only timer, so an empty tray never wakes |
//! | alerts, timers and reminders (IPC v20, `alerts.rs`) | `GET /notices` and `GET /automations` -> engine | `fogar_proto::automations::NOTICES_MAX` and `AUTOMATIONS_MAX` (200) rows, each text ≤ 500 characters; the ids already announced: only those still listed | the reader keeps the latest notices and the first automations; the view carries `ALERTS_MAX` (64) alerts, what rings first. Each read REPLACES its list; an event is only a hint to read. One read at a time per list; one asked meanwhile runs once after it; the reply of a read during which a row was taken out is dropped and read again. A failed read is asked again until it comes while online (5 s, then every 30 s; never after a refusal or a body over the cap); at rest there is no timer |
//! | alerts and timers views | engine -> each `WatchAlerts` connection | `watch` (1) each | coalesce: latest view wins, pushed only when it changed; each push under `write_timeout`, a miss closes the connection; the wire encoder cuts texts to fit one frame |
//! | app opens (`AppOpener`) | engine -> the system | 1 in flight, under `engine::OPEN_APP_TIMEOUT` (then dropped) | one per alert that rings and that no app ever showed, several at once share one; asked after `engine::OPEN_APP_GRACE` with no `WatchAlerts` connection (their count is a `watch` (1), coalescing), and at most `engine::OPEN_APP_MAX` (3) in any `engine::OPEN_APP_WINDOW` (30 min; past it the alerts that still ring wait for their turn); never retried; the ids already served: only those still listed |
//! | turn steps (IPC v13, gateway §5 `turn_step`, the history's `steps`, `steps.rs`) | `/events` and the open conversation's state and history -> the conversation store | `TURN_STEPS` per turn; their texts (`detail`, `input`, `output`, each cut at ingest to `STEP_DETAIL_MAX_BYTES` / `STEP_IO_MAX_BYTES`, decision D2) within `STEPS_TEXT_BYTES` for the whole open conversation | a further NEW step of a full turn is dropped (the gateway itself sends at most 200; updates of a kept step still apply); past the byte budget the OLDEST steps lose their texts (the header stays, `StepView::io` false, `StepIo` answers `None`); the view carries headers only (`detail` cut to `STEP_DETAIL_VIEW_MAX_BYTES`, each header charged to `CONVERSATION_MAX_TEXT_BYTES`; a turn's headers within `STEPS_VIEW_BYTES`, past it the OLDEST headers are left out of the view, never the reply) and the texts go to the app only on `StepIo`. Never logged, never on disk |
//! | running turns (IPC v24, `activity.rs`) | `/events` of every conversation -> the conversation store | `ACTIVITY_TURNS` turns (one per conversation), `ACTIVITY_STEPS` step headers each (never an input, an output or the reply) | one turn more: the one that started first is forgotten until its next event; one step more: the oldest finished one goes (then the oldest), counted in `steps_left_out`, its later updates ignored. A sign-out or another account empties them at once |
//! | running turns view | engine -> each `WatchActivity` connection | `watch` (1) | coalesce: the latest whole set wins, pushed only when it changed and at most every `engine::ACTIVITY_EVERY` (250 ms; an account change at once); no copy and no timer unless a change waits and a connection watches (an empty set is always told); each push under `write_timeout`, a miss closes the connection; the wire encoder leaves out the oldest steps to fit one frame |
//! | running turns checked after a resync (`GET /conversations/{id}`, without its messages) | engine -> gateway, in the REST `JoinSet` | ONE at a time, over the turns that were running (≤ `ACTIVITY_TURNS`) | a newer resync starts the round again and the replies of the old one are ignored; no answer, or one that cannot be read, keeps what was last known and asks again after the others (15 s later, doubling up to 5 min, or on the next `Up`), a refusal forgets that turn until its next event, a body over the cap keeps it (only a running turn makes it that long) |
//! | approvals view | engine -> each `WatchApprovals` connection | `watch` (1) | coalesce: latest view wins, never a backlog; each push under `write_timeout`, a miss closes the connection; the wire encoder cuts texts to fit one frame |
//! | account operations | IPC connections -> gateway `/auth/login`, `/auth/logout` | `ACCOUNT` in flight | admission control: a second `Login` gets `LoginFailure::Busy` at once (`try_acquire`); `Logout` waits for the running one, which is bounded by its deadlines (tailnet check, probe, both again plus a second check when the typed address does not serve, `account_timeout`) |

use std::{num::NonZeroUsize, sync::Arc};
use tokio::sync::{OwnedSemaphorePermit, Semaphore};

const fn nz(n: usize) -> NonZeroUsize {
    match NonZeroUsize::new(n) {
        Some(v) => v,
        None => NonZeroUsize::MIN,
    }
}

/// 50 x 20 ms = 1 s of capture.
pub const MIC_CHUNKS: NonZeroUsize = nz(50);
/// Blocking capture opens in flight at once (`capture.rs`); releases are never refused.
pub const CAPTURE_JOBS: usize = 1;
/// Link -> engine.
pub const INBOUND: usize = 128;
/// IPC -> engine commands. With `IPC_MAX_CONNS` connections answering one request at a time it
/// fills only while the engine is stalled (abandoned commands wait to be skipped).
pub const ENGINE_COMMANDS: usize = 8;
/// Concurrent local UI connections: the app keeps three (status, conversation and the next
/// dictation's), up to `RELAY_IN_FLIGHT` for its screens and one for files each way, which leaves
/// two for the microphone's prompt and the rest. An idle one costs its task and buffers.
pub const IPC_MAX_CONNS: usize = 10;
/// Relay calls at once, files apart: House's stream and two calls of the app's screens.
pub const RELAY_IN_FLIGHT: usize = 3;
/// Messages with files on their way up at once: each holds its whole body in memory
/// (`ipc::GATEWAY_FILES_BODY_MAX_BYTES`).
pub const UPLOADS: usize = 1;
/// Files of a message on their way down at once.
pub const DOWNLOADS: usize = 1;
/// A part of a relayed body once escaped as JSON: with its envelope it fits one IPC frame.
pub const GATEWAY_PART_JSON_BYTES: usize = 2 * fogar_ports::ipc::GATEWAY_PART_MAX_BYTES;
/// Conversation writes (send, create, cancel) in flight at once; more are refused busy.
pub const REST_IN_FLIGHT: usize = 4;
/// Engine -> dictation audio: 150 x 20 ms = 3 s (a slow connect fits). GUESSED.
pub const DICTATION_AUDIO: usize = 150;
/// Dictation -> engine partials (the live line).
pub const DICTATION_PARTIALS: usize = 8;
/// Dictation tasks at once (recording, waiting for the final, or closing).
pub const DICTATIONS: usize = 1;
/// Listened-reply audio chunks queued task -> engine (backpressure, `listen.rs`).
pub const LISTEN_AUDIO: usize = 8;
/// Listens at once.
pub const LISTENS: usize = 1;
/// Approvals kept for the tray: the gateway's own limit (`MAX_PENDING`, §20). Full-policy: the
/// gateway never sends more than 64; on a 65th, drop resolved/expired entries first, otherwise
/// refuse the newest (counted in Stats) and re-read with `GET /approvals` on the next resync.
pub const APPROVALS: usize = 64;
/// `approval_*` events kept while a `GET /approvals` is in flight, replayed on top of it; past
/// this the read is simply done once more.
pub const APPROVALS_REPLAY: usize = 2 * APPROVALS;
/// Steps kept per turn: the gateway's own limit (§5, `fogar_proto::events::STEPS_MAX`).
/// Full-policy: a further new step is dropped; a kept one still updates.
pub const TURN_STEPS: usize = fogar_proto::events::STEPS_MAX;
const _: () = assert!(TURN_STEPS == fogar_ports::ipc::TURN_STEPS_MAX);
/// Running turns kept for «Actividad» and the list's marks. Full-policy: the first one goes.
pub const ACTIVITY_TURNS: usize = fogar_ports::ipc::ACTIVITY_TURNS_MAX;
const _: () = assert!(ACTIVITY_TURNS == crate::conversation::LIST_MAX);
/// Step headers kept of each. Full-policy: the oldest finished one goes, counted.
pub const ACTIVITY_STEPS: usize = fogar_ports::ipc::ACTIVITY_STEPS_MAX;
/// Bytes of step texts (`detail`, `input`, `output`) kept for the open conversation. Full-policy:
/// the oldest steps lose their texts first (their header stays, with its short detail: at most
/// `STEP_DETAIL_VIEW_MAX_BYTES` each over this budget, bounded by the view's headers).
pub const STEPS_TEXT_BYTES: usize = 512 * 1024;
/// Bytes of one turn's step headers in the view (half its text budget, so the reply always has
/// the other half). Full-policy: the oldest headers are left out of the view (kept in the store).
pub const STEPS_VIEW_BYTES: usize = fogar_ports::ipc::CONVERSATION_MAX_TEXT_BYTES / 2;
/// Account operations (sign-in / sign-out) in flight: one, so two sign-ins cannot race to store.
pub const ACCOUNT: usize = 1;
/// Bytes of inbound frames (JSON text length / binary length) queued link -> engine at once
/// (review sec#4): with 1 MiB frames, `INBOUND` messages alone would allow 128 MiB.
pub const INBOUND_BYTES: usize = 4 << 20;

/// Byte budget shared by the link (charges) and the engine (releases by dropping the [`Charge`]
/// carried inside each queued message).
#[derive(Debug, Clone)]
pub(crate) struct ByteBudget {
    sem: Arc<Semaphore>,
    total: u32,
}

/// Bytes held by one queued message; released on drop.
#[derive(Debug)]
pub(crate) struct Charge(#[allow(dead_code)] OwnedSemaphorePermit);

impl ByteBudget {
    pub(crate) fn new(bytes: usize) -> Self {
        let total = u32::try_from(bytes.min(Semaphore::MAX_PERMITS)).unwrap_or(u32::MAX);
        Self {
            sem: Arc::new(Semaphore::new(total as usize)),
            total,
        }
    }

    /// A frame larger than the whole budget is charged the whole budget (it then waits for an
    /// empty queue instead of never fitting). Zero-length frames still cost 1.
    fn cost(&self, bytes: usize) -> u32 {
        u32::try_from(bytes)
            .unwrap_or(u32::MAX)
            .clamp(1, self.total.max(1))
    }

    /// Tests: non-blocking charge (PR 5's voice link may shed audio with it again).
    #[cfg(test)]
    pub(crate) fn try_charge(&self, bytes: usize) -> Option<Charge> {
        self.sem
            .clone()
            .try_acquire_many_owned(self.cost(bytes))
            .ok()
            .map(Charge)
    }

    /// Waits for room (must-deliver JSON). Cancel-safe; callers bound it with a deadline.
    pub(crate) async fn charge(&self, bytes: usize) -> Option<Charge> {
        self.sem
            .clone()
            .acquire_many_owned(self.cost(bytes))
            .await
            .ok()
            .map(Charge)
    }

    /// Bytes currently charged.
    #[cfg(test)]
    pub(crate) fn in_use(&self) -> usize {
        (self.total as usize).saturating_sub(self.sem.available_permits())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn byte_budget_bounds_queued_bytes_and_releases_on_drop() {
        let b = ByteBudget::new(INBOUND_BYTES);
        let mib = 1 << 20;
        let held: Vec<_> = (0..4).map(|_| b.try_charge(mib).unwrap()).collect();
        assert_eq!(b.in_use(), INBOUND_BYTES);
        assert!(
            b.try_charge(1).is_none(),
            "4 x 1 MiB fills the 4 MiB budget"
        );
        drop(held);
        assert_eq!(b.in_use(), 0);
        // Oversize frames are clamped to the whole budget rather than never fitting.
        let big = b.try_charge(64 * mib).unwrap();
        assert_eq!(b.in_use(), INBOUND_BYTES);
        drop(big);
        assert!(b.try_charge(0).is_some());
    }

    #[tokio::test]
    async fn must_deliver_charge_waits_for_room() {
        let b = ByteBudget::new(1000);
        let first = b.try_charge(800).unwrap();
        let waiter = b.charge(500);
        tokio::pin!(waiter);
        assert!(futures_poll_once(waiter.as_mut()).is_none());
        drop(first);
        assert!(waiter.await.is_some());
    }

    fn futures_poll_once<F: std::future::Future + Unpin>(f: F) -> Option<F::Output> {
        let waker = std::task::Waker::noop();
        let mut cx = std::task::Context::from_waker(waker);
        let mut f = f;
        match std::pin::Pin::new(&mut f).poll(&mut cx) {
            std::task::Poll::Ready(v) => Some(v),
            std::task::Poll::Pending => None,
        }
    }
}
