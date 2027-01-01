# Fogar Desktop (macOS)

The companion app for `fogar-agent`: a SwiftUI app with a main window and a menu bar quick view. The window
has a strip of icons that never hides: Chats ⌘1, Casa ⌘2, Actividad ⌘3, and at its foot Ajustes ⌘, (shown in the
window; there is no separate Settings window) and the account, with «Cerrar sesión…», or «Entrar» without a session.
The list beside it hides with ⌃⌘S. Closing the window takes the app out of the Dock; it goes on in the menu bar.
Casa is the home live, through the gateway; Actividad, what every conversation's agent is doing now (watched only while
it shows). Ajustes has the account, this Mac and, for who may manage them, people, roles, devices, voice, the
orchestrator and the time zone; its page Conexión draws the way from the gateway to the home and says what fails.
Those pages go through `gateway_call`, a closed list of operations: the app never holds the credential.
It talks to the agent over the agent's Unix socket
(ADR-0002) using the wire types generated from `crates/fogar-host/src/ipc_wire.rs` (ADR-0004).
macOS 14+. Bundle id `com.fogar.desktop` (GUESSED: the agent's peer check requires exactly this).

## Build and run

```sh
scripts/build-app.sh            # build/Fogar Desktop.app, release, signed
open "build/Fogar Desktop.app"
```

Signing uses the first "Apple Development" identity in the keychain (free Personal Team), with the
hardened runtime the agent's "same signer" check needs. Without one the app is signed ad hoc and the
agent treats it as `uid_only`: status works, login/logout are refused.

## The agent inside the app (S2 PR 6)

The release build carries the Rust agent:

```
Fogar Desktop.app/Contents/
  MacOS/FogarDesktop                         the app
  MacOS/fogar-agentd                         the agent (Info.plist embedded in __TEXT,__info_plist)
  Library/LaunchAgents/com.fogar.agent.plist LaunchAgent, BundleProgram = Contents/MacOS/fogar-agentd
```

`scripts/build-app.sh` builds the agent (`cargo rustc --release -p fogar-agentd`), signs it first
(identifier `com.fogar.agent`, hardened runtime, `Packaging/Agent/fogar-agentd.entitlements`: only
the microphone, never `get-task-allow`), then the app (`Packaging/FogarDesktop.entitlements`:
the microphone too, because macOS attributes the agent's microphone to the app), same identity,
inside out, no `--deep`; then it checks what it signed and fails on any mismatch.

**Runbook (on the Mac)**

- Install: build, copy `build/Fogar Desktop.app` to `/Applications`, open it. The first launch
  registers the agent (`SMAppService.agent(plistName: "com.fogar.agent.plist")`); launchd starts it
  at once and at every login. Ajustes → Agente shows the state: active, waiting for approval
  (button to System Settings → General → Login Items), or not registered (button to register).
- Update: `scripts/update-app.sh` (needs `gh`, signed in). It installs the latest
  release, or the one you name (`scripts/update-app.sh v1.10.0`, also to go back). Releases do not
  carry the app: the script compiles that tag here, in a temporary clone (needs Xcode 26 and
  rustup). Only some older releases have `fogar-desktop-<version>-arm64-macos.zip` from
  `.github/workflows/macos-app.yml`, signed ad hoc: then the script uses it after checking its
  provenance attestation. Either way it signs the app with this
  Mac's Apple Development certificate (same Team as the installed app), swaps the app and restarts
  the agent. It quits Fogar Desktop, so finish any dictation first. That certificate lasts one
  year: when the script says there is none, renew it in Xcode → Settings → Accounts → Manage
  Certificates. **NOT verified yet:** the whole path against a real release.
- State from Terminal: `launchctl print gui/$(id -u)/com.fogar.agent` (state, pid, last exit) and
  `sfltool dumpbtm | grep -B2 -A8 com.fogar.agent` (the login item record).
- Remove the registration: Ajustes → Agente → «Quitar el registro» (launchd stops it and will not
  start it again); or switch it off in Login Items. The app never re-registers by itself after the
  first launch.
- From the S1 hand-run agent to the bundled one: stop the hand-run agent first (Ctrl-C, or
  `launchctl bootout gui/$(id -u)/<label>` if you loaded a plist of your own, then delete that
  plist); otherwise the bundled agent finds the socket in use and exits. The state directory
  (`~/Library/Application Support/com.fogar.agent`) and the Keychain service (`com.fogar.agent`)
  are the same. The session is ONE item, `gateway_account` (`installation_id` is not a credential
  and outlives a sign-out: it keeps this Mac the same device in the gateway); a 4.x `gateway_pairing` item is never
  read and is deleted at the next sign-in. **GUESSED:** that the bundled agent reads the item
  without a dialog (it may have been created by another binary); if macOS asks, «Permitir
  siempre» once, or sign out and in again from the app.
- After rebuilding: macOS keeps the microphone permission while the signer stays the same (spike,
  step 0). If the plist changes, remove the registration and register again.
- Agents started by hand with `--state-dir` other than the default use their own Keychain service
  (`com.fogar.agent.dir-<hash of the path>`), so measurement runs never touch the real session.

`build-app.sh` is **for development only**: Apple Development identity (Personal Team), no
secure timestamp (`--timestamp=none`), no notarization. A build to give to anyone else needs
Developer ID, timestamp and notarization: S8. Out of scope here: all of that and an installer.

## Without the Rust agent: the stand-in

`fogar-standin` speaks the same frames and plays scripted states (synthetic data). It listens on
`/tmp/fogar-standin/agent.sock` by default and refuses the real agent's socket path.

```sh
swift run fogar-standin --phase ready --gateways 2
scripts/build-app.sh --debug
FOGAR_AGENT_SOCKET=/tmp/fogar-standin/agent.sock FOGAR_AGENT_UNSIGNED=1 \
  "build/Fogar Desktop (debug).app/Contents/MacOS/FogarDesktop"
```

The app authenticates the server behind the socket before sending anything (ADR-0002, mirrored).
Always: the socket and its directory are the user's (directory 0700, no symlinks) and the server
runs as the same user. That is enough for the read-only status (`hello`, `status`, `subscribe`,
`discover`), so an agent not yet packaged and signed still shows its state. The conversation and
`login` (it carries the password), `logout`, `reconnect` also need the agent's code signed by the app's own Team with the
identifier `com.fogar.agent` (GUESSED until PR 6 packages the agent), the hardened runtime, no
`get-task-allow` and no debugger attached. The unsigned stand-in passes those only in a debug build
started with `FOGAR_AGENT_UNSIGNED=1`; a release build has no such switch (CI checks the release
binary does not even contain the name).

Only debug builds honour `FOGAR_AGENT_SOCKET`. Phases: `not_paired`, `connecting`, `ready`,
`reconnecting`, `parked_repair`, `parked_agent_refused`, `parked_missing_scope`, `parked_upgrade_client`, `parked_client_error`, `stopping` (also typed
on the stand-in's stdin to change the live state). `--version 6` plays a newer agent, `--refuse-login`
an agent that refuses this app, `--boot safe` the crash-loop safe mode, `--peer uid_only` an unverified
app (login/logout refused, like the core), `--old` a pre-S1 core (no live status),
`--logout-offline` a logout the gateway did not hear.

`--archivos` adds a chat with files of every kind to open: images (one of 39 Mpx, one too large), PDFs (one
broken, one with a password), texts (one longer than what is shown, one not in UTF-8, one empty) and a Word
document. Typed on stdin, `archivos <how>` says how they come: `lento` (8 s late), `offline`, `timeout`, `busy`,
`grande` (over what the agent brings), `roto` (half of it), a status with or without the gateway's `detail`
(`404`, `409`, `410 attachment_expired`, `422`, `429`, `502`, `503`), and `ok`.

It adds «Archivos de Fogar» too: replies with files, one for each case, and older pages with more. In any chat,
writing «archivo <caso>» leaves them live: `imagen`, `pdf`, `varios`, `solo` (no text), `pendiente` (two come 4 s
later), `falla` (it never comes), `errores` (each reason), `ruta` (odd names), `muchos` (more than are shown).

Sign in as `sito` / `fogar` (fixed test credentials, synthetic). Other passwords script the
failures: `inseguro` insecure_transport, `muchos` too_many_attempts, `lejos` unreachable, `otro`
not_a_gateway, `roto` gateway_error, `llavero` storage_failed, `ocupado` busy, `mal` bad_address;
anything else invalid_credentials. Like the agent, an address that is not `https://`, a `.ts.net`
name, a `100.x` tailnet address or this Mac is needs_secure_address (the password would cross the
home network in clear text), and signing in while signed in is already_signed_in.

The sign-in screen keeps the password only in its own state and empties it after every attempt
and when it goes away. The app never prints or logs a `WireRequest`: `login` carries the password
and the generated `WireLogin` has no redaction.

Conversations (IPC v7, only with `--peer same_signer`, the default): three example conversations in
the list, the oldest started on the web and not titled yet (`title: null`): it is named by the day of
its last turn and, once opened, by its first message (the gateway's list has nothing better); «Nueva» (the pencil at the top of the list, «Nueva conversación» for VoiceOver) leaves nothing open and the next text creates one (its menu offers the agents
`main`, the default, and `cocina`). Typed text gets a scripted
reply (preparing → thinking → «Usando ha_call_service…» → text); the conversation shows «en marcha»
and goes to the top meanwhile. A text sent while a reply runs waits and is answered next: the
waiting texts stay over the box («En cola», like a chat's queue), each with «Quitar» and, for your
own, «Enviar ya» (withdrawn and sent again cutting the reply; never twice if it had started; after a
cancel, a dropped connection or the conversation read again it goes back to the box instead, as
whether it went cannot be told); once delivered it takes its place in the thread. Tab reaches the
queue's buttons only with System Settings → Keyboard → «Navegación con teclado» on; VoiceOver always
has them as actions of the row. «Enviar ya» next to the box cuts the reply (`interrupted`)
for the text in the box; «Cancelar» withdraws what waits (it disappears). Replies read Markdown
(bold, italic, code, web links, headings, nested lists, quotes, tables and code blocks with
«Copiar»; what does not parse stays plain text): text with «markdown» gets such a reply, and «largo» the same,
slow (time to queue texts); `pendientes` on stdin starts one and queues a text of yours and
one of «Cocina» behind it. «Lista de la compra» has older history that loads when you scroll to the top (pages of 20),
and Ajustes → General switches this Mac as the notification device. Text with «error» or «lento» ends in an error or a
timeout. Nothing plays. Dictation works like the agent's: a scripted take gives partials of a
phrase, then 5 s later the agent cuts it to review; one from any app (Ajustes → Voz) gives the voice
levels and its text to the app alone, and is not cut by a pause; `--transcriber down` shows the microphone
without a transcriber. `--mic not_determined|granted|denied|restricted` (default
`not_determined`), `--mic-deny` (the permission prompt says no), `--mic-prompt-secs N` (how long the
prompt takes), `--no-mic`, `--transcriber up|down`, `--tts up|down` (status only).
On stdin: `push` (Fogar writes on its own), `otro <texto>` (another device, «Cocina», writes in the
open conversation), `solo_lectura` / `escritura` (the account loses / gets `conversations:write`),
`mic <state>`, `transcriber <state>`, `tts <state>`, `silencio` / `seguridad` (cut the open take),
`incompleto <motivo>` (the open take, of the chat or of any app, loses words: `phrase_lost`, `phrase_truncated`,
`no_final`, `speech_off`, `replaced`, `stt_failed`, `other`; said before the first word, it is left empty). Ajustes → Mi vocabulario (IPC v10) works on an in-memory list; on stdin `aprende <palabra>` or
`aprende <oído> <escrito>` makes the gateway learn a word or a rule (the «Aprendido · Deshacer» notice for 30 s;
a second one joins it) and `vocabulario <motivo>` (`unsupported`, `person_required`, `too_many_writes`, `full`,
`conflict`, `invalid`, `missing_scope`, `not_ready`, `busy`) refuses every vocabulary request with that reason
(`vocabulario ok` stops it). Launch arguments `-seccion iniciarSesion` and `-apariencia clara|oscura|sistema` pick the
screen and appearance.

The account and the home's state (IPC v9): signed in, the account is «Sito» in «Casa de Sito», owner and
administrator; `--cuenta miembro` plays a member (no OpenClaw, no home's state). While Conexión shows, an
administrator's app watches the home's state and gets a synthetic `/system/state` every 2.5 s.
`--openclaw up|reconnecting|down`, `--casa ok|grande|caida|prohibido` (too_large, unavailable, forbidden). On stdin:
`cuenta admin|miembro` (losing admin stops the watch with forbidden), `openclaw <state>`, `casa <modo>`. Everything at
once: `swift run fogar-standin --phase ready --tts up` and type `tts down` or `openclaw down` to see the headline
change.

Timers, reminders and alerts (IPC v20): a timer goes off 30 s after start; with it, a longer one and
three reminders. Their voice is only its states. On stdin: `aviso [texto]` (rings now),
`aviso_callado <texto>` (only waits in the list), `aviso_tarde [texto]` (from yesterday), `aviso_visto`
(another device sees the first one), `encargo done|failed|unconfirmed|waiting|paused|limit [nombre]` (how
an order of the agent's ended; `encargo_fijo`, on a card that stays), `avisos no|si` (a gateway without them), `avisos lleno|sitio`
(snoozing refused with limit_reached) and `voz_avisos unavailable|no_voice|failed|ok`.

## Wire types

`Sources/FogarWire/Wire.swift` is generated; never edit it.

```sh
scripts/gen-wire.sh          # regenerate (typeshare-cli 1.13.4)
scripts/gen-wire.sh --check  # fails if the committed file is stale
```

## Tests

```sh
swift test
```

Golden JSON from the Rust tests, framing, the app's links to the agent
(status and conversation) against a scripted agent on a real Unix socket, the conversation model
(take gestures, visible-turn rule, microphone states), the agent's registration (`ServicioAgente`
against a fake registry), and the stand-in's conversation rules. In CI (`macos` job),
`scripts/ci-signed-agents.sh` first signs a small test server six ways with a temporary
self-signed certificate, and `SignedAgentTests` runs the app's real peer check against each:
`com.fogar.agent` with the hardened runtime is accepted; another identifier, no hardened runtime,
`get-task-allow`, `allow-dyld-environment-variables` or `disable-library-validation` are refused (the certificate's hash stands in for Apple's anchor, and the real
anchor is checked to refuse it). Without those variables that suite is skipped.
