# Fogar Desktop: design rules

The visual and interaction rules of the Mac app. Each rule has a weight:

- **[Norma]**: WCAG 2.2 AA or an explicit Apple rule. It is always kept.
- **[Plataforma]**: Apple guidance (HIG, WWDC). Deviate only with a written reason.
- **[Dato]**: a value a design system measured. No study is behind it.
- **[Oficio]**: craft from serious authors. It is our bet and can change.

The research behind each rule, with links, is in the Obsidian vault:
«Producto Jota/fogar-agent/Specs y planes/FGA Fundamentos 2026-12-21 - Reglas de UX del chat con
fuentes». The diagnosis and the PR plan are in «FGA Plan 2026-12-21 - UX del chat del Mac».

The Mac app may do better than the web dashboard. Whatever works here goes to the dashboard
afterwards (Sito, 2026-12-21).

## Colour (`Theme/Palette.swift`)

These are the fogar-brand tokens. Dark is the brand. Light is a derived variant: it is proposed and
not yet voted in fogar-brand.

| Token | Dark | Light | Use |
|---|---|---|---|
| `noche` | #0B1012 | #F1ECE3 | the strip, popovers, the bottom of the room |
| `piedra` | #12191B | #E7E1D6 | box, code, table header |
| `piedraAlta` | #1A2325 | #DDD6C9 | keys and samples in Ajustes |
| `burbuja` | #34403D | #DDD6C9 | person's bubble |
| `salaAlta` / `salaMedia` / `salaBaja` | #20332C / #16231F / #0F1818 | #DFE8D9 / #E8EADD / #EEEBE0 | the room's green behind every section (`FondoSala`), still |
| `columna` | #0D1314 | #EAE5DA | the chat list |
| `veta` | #2F3B3A | #CBC3B4 | decorative lines |
| `bordeControl` | #6E7B81 | #7D776C | outline of a control whose outline identifies it (≥3:1) |
| `hueso` / `huesoSuave` / `huesoTenue` | #ECE6DC / #C2C9C8 / #A3AEB1 | #0B1012 / #353F43 / #4E5961 | text, secondary, meta |
| `enlace` | #78B8F0 | #1A5C96 | links, and only links |
| `error` | #FF8DB4 | #A51F55 | only what failed |
| `llama` | #EE6A2C | #EE6A2C | light for «happening now»; never text |

Rules:

- **Text contrast.** Text is at least 4.5:1 on `noche`, `piedra`, `piedraAlta` and `salaAlta` [Norma, WCAG 1.4.3].
- **Control contrast.** An outline or state indicator is at least 3:1 [Norma, WCAG 1.4.11].
- **One colour, one meaning** [Plataforma, HIG Color]:
  - blue is a link;
  - pink is a failure;
  - flame is work happening now.
- **High contrast.** HIG Color asks for a high-contrast variant of each custom colour. Today
  `dyn(…, alto:)` strengthens `veta`, the veils and `bordeControl` under Increase Contrast
  [Plataforma].

## The window (Sito, 2026-12-27, from the approved prototype)

- **Two levels.** The main strip (76 pt, icon over its name) is always in sight. The chat list
  beside it (260 pt) hides from its header or with ⌃⌘S, and the app remembers it.
- **Only what works is in the strip.** No place is announced before it exists.
- **The strip is buttons, not a sidebar list** [Plataforma, deviation]: a native list has no compact
  form with names. Each one says its name, whether it is selected and what waits.
- **The top band** (52 pt) holds the open chat's name, small beside it who sees it, its group, device and agent, and what waits in the whole window. There is
  no toolbar: its height would come and go with the pills.

## The chat and Fogar's line (Sito, 2026-12-27, from the approved prototype)

- **The line is the box's edge** (`LineaViva/LineaChat.swift`). Under it all is one piece, box and
  floor, down to the window's edge (Sito, 2026-12-29). It runs along the floor, climbs
  around the box and goes on. Its shape says the state, never only its colour [WCAG 1.4.1]:
  - a door for each permission this chat waits for (five at most), beside its card, one card at a time
    (answered, one quiet line under its turn says what and by whom, while the app is open; closed
    with its chat not on screen, its turn is not known and the line goes at the thread's end);
  - a cut and dashes with no connection;
  - in a new chat, the F's loop, and then all around the box.
- **Flame only while Fogar works.** Then a light travels along it and embers show under the box.
  Waiting for a permission, it is bone: it is the person's turn. Core Animation moves it, so it
  costs next to nothing, and nothing at all when still, out of sight or under Reduce Motion.
- **The queue and the permission** rise from the box in one panel (`Views/PanelCaja.swift`).
- **Files** (`Views/AdjuntosView.swift`): a paperclip beside the microphone, dropping on the chat or
  ⌘V. Each is a card over the text, seen before it is sent, with its size or, in pink, why it cannot
  go. In the message an image takes up to 220 × 140 pt; anything else is a row (330 pt at most): its
  name cut in the middle, what it is, its size and a way to save it. All of them open in the viewer,
  those in the box too; the one open is marked with an outline.
  **Fogar's** go under the text of its reply, in its order and in the same cards, larger: images up to
  320 × 220 pt, rows of 420. A reply may be only its files: then there is nothing to copy nor to hear.
  One that cannot be had is an outlined row, with nothing to press, that says what happens and what can
  be done; the mark is only for what went wrong. One on its way is as tall as the row it will be. When it
  comes, what is being read stays where it was and the viewer goes on with what it has open.
  «Guardar todos…», with two or more: one folder, never over a file that is there («informe 2.pdf»), and
  the pill says how many it has done; only what failed is said, together by reason.
  Only the chat whose files go up waits. A take with files in the box leaves its words there.
- **The list** (`Model/SeccionesChats.swift`): «Te espera», «En marcha», then the groups. A chat is
  in one place only; an empty section is not there; offline there are only groups.
- **Archived chats** are not in the list: «Archivados», its last row, puts them in its place, with the
  way back in the header. «Archivar» and «Desarchivar» are in each row's menu. Writing in an archived
  chat brings it back by itself.
- **«Eliminar…»**, last in that menu, asks first and says what goes and what stays. The row says
  «Eliminándose…» until it is gone.
- **An open chat stands at its last message** (`Views/SitioHilo.swift`). Only the person's own
  scrolling takes it off the end; then neither older pages nor new messages move it. A page of older
  messages is asked for once a climb, not one after another.

## The viewer (`Views/VisorView.swift`, `Views/LienzosVisor.swift`; Sito, 2026-12-31, from the approved prototype)

- **A document goes on the right, beside the chat,** which goes on: reading, writing and sending.
  Half and half; its edge is dragged as any sidebar's (a double click gives the half back, the arrows
  move it with the keyboard) and the width is remembered. 420 pt at least for it and 400 for the chat.
- **Short of room, the list of chats goes for now.** It is not the preference: closed, it is back.
  ⌃⌘S brings it over the chat meanwhile.
- **An image goes over the whole window,** on the dark in both themes, whole and never larger than
  itself. The document that was open waits under it, on its page and at its size. The pills of
  permissions, alerts and the voice stay on it; what they open has a 1 pt line there (`FondoPanel`),
  or it could not be told from the dark behind it.
- **Another section does not close a document:** back in Chats it is on its page (a long text, on its line), at its size
  and with its search.
- **The file that is open is outlined** in `archivoAbierto` in the chat and in the box: 3:1 over its
  own row, also in the person's bubble and under the pointer.
- **A result is shown a third of the way down,** with its lines around it, and moves sideways only if
  it is out of sight. The same two colours in a PDF and in a text; the one on show, orange.
- **What was pressed does not move** (`SitioHilo.sujetar`). The chat takes its last width at once, so
  its text wraps once; only the list, the chat and the panel slide. Under Reduce Motion they fade.
- **Never an empty screen.** What happens in a title, what can be done under it, and one way out:
  «Reintentar» only for what may come, «Guardar…» for what is here and cannot be seen. The gateway's
  `detail` decides it (`FalloVisor`), in words anyone knows (never «UTF-8»); an unknown one is said
  as a general failure. Only a failure has the mark.
- **Nothing in a file is followed or run:** no links, no addresses found in it, no actions. Text is
  drawn letter by letter, never as HTML or Markdown.
- **A CSV is seen in columns** (`TablaCSV`): a row in a line, moved sideways, the first one in bold.
  It is still text, lined up with spaces: it is searched, enlarged and copied as any other, and saved
  as it came. One that does not read as a CSV, or is too large in columns, is seen as it is.
- **A file that goes while it is open** (Fogar's reply no longer has it, or it can no longer be had)
  closes, and it is said over the box: never a screen of something that is not there.
- **Keys:** ← → from file to file of its message or reply, unless it is enlarged or something is being written; ⌘F, ⌘G and
  ⇧⌘G, ⌘S (one question at a time), ⌘+, ⌘− and ⌘0. Esc takes one thing at a time: the take, the
  search, the list on top, the image, the document. Closed, the keyboard goes back to the file that was pressed, or to the box
  when the Mac's keyboard navigation is off (a button cannot take it then).
- **Closed for good** with another chat, another account or on signing out: nothing is left in
  memory, and nothing was ever on disk.

## Casa (`Views/CasaView.swift`, `Views/Casa/`; Sito, 2026-12-27, from the approved prototype)

- **One line** runs through the cards of a row and becomes each thing: lamp, blind, television. The
  drawing is also its control. Fogar picks it from the kind, the class and the name; what it does not
  know gets the plain box (`Dibujo.de`), never a wrong thing.
- **A lit lamp fills its card** with its real colour and brightness; off, the card is the room's.
- **What was asked shows at once** and gives way to what the home says. Orders to one thing go in
  turn, and only the same order replaces one that waits. Silence is a doubt («no se sabe»), not a failure.
- **Old is not live.** Without Home Assistant, or back after a while, the cards are dimmed and
  without controls until the home answers.
- **What opens, disarms or makes noise asks first.** A whole room or home off can be undone for 8 s.

## Actividad (`Model/Trabajos.swift`, `Views/ActividadView.swift`; Sito, 2026-12-27)

- **It is for watching.** One row per conversation Fogar works in. Nothing is answered here and no
  chat is shown: a button goes to the job's own.
- **Sections:** «Te espera», «En marcha», «Espera a otra persona» (only an administrator can answer).
  An empty one is not there.
- **Only what is known.** What runs, its steps and since when come from the agent's running turns
  alone, also for the open chat (two sources would contradict each other); they are asked for only
  while the screen is in sight. A turn that was already running when the agent learned of it has no
  «desde hace». The minutes move once a minute.
- **Its steps are the chat's** (`PasosTurno`, on a wider line through `\.hilo`), down to a big sign:
  a lock (your permission), the ember (working), a pause (someone else), dashes (offline).
- The strip's icon has the ember while something runs, never offline or stopped at a permission.

## State marks (`Theme/Components.swift`, the dashboard's status-marks)

- **What is fine draws nothing** [Plataforma, HIG Feedback; Sito's rule of 2026-12-09].
- **The odd thing is said in words.**
- **Only a failure has a mark:** the hearth's broken arch in `error`. Its phrase is `error`, weight 550.
- **The slot stays** where a row can turn into a failure, so it never moves. Where a phrase can
  never fail, there is no slot at all.
- **The flame dot means «happening now»:** a running conversation, a running step. A push message
  does not get it.

## Loading a conversation

- **Never empty while it loads** (Sito, 2026-12-23). The greeting of a new conversation is only for
  one that has nothing.
- One seen a moment ago shows at once and is brought up to date behind.
- The line on its way and its words wait 200 ms, so a quick load does not blink.
- A history that lands does not animate: only what arrives while the person looks on moves.

## Links

- **Look.** A link uses the `enlace` colour and is **always underlined** [Norma, WCAG 1.4.1 G183]. It
  is under 3:1 against the text around it, so colour alone fails. This is also how AppKit draws a link.
- **No hover needed.** A link needs no hover state: the underline already signals it [NN/g].
- **GitHub pull requests show their state** (Sito, 2026-12-22, an exception to the state marks).
  - The badge's glyph takes GitHub's colour for the state, from Primer: open `fg.success`,
    draft `fg.muted`, merged `fg.done` (with the merge glyph), closed `fg.danger`. Each is
    ≥ 4.2:1 on `noche`.
  - The state follows in words, quiet (13 pt, `huesoTenue`), so colour is never alone
    [WCAG 1.4.1].
  - It comes from the gateway's `/links/preview` through the agent (IPC v17), only once the reply is
    finished. All but the merged ones are asked again when the conversation is reopened or the
    window or the app comes back, and once some 6 min later while in sight (the gateway keeps
    each answer 5 min). At most 45 asks an hour: GitHub gives the home 60.
  - No state known (private, missing, an older gateway): the badge stays as it was. Issues stay
    neutral, because the gateway does not say why one was closed.
- **The pointing hand is for links only.** Buttons, rows and text actions keep the arrow
  [Plataforma, HIG Pointers]. On macOS 14 use `NSCursor`, because `.pointerStyle` needs macOS 15.
- **GitHub badges.** A badge is a link like any other. Words followed by their badge form one
  piece: the space between them is part of the link.

## Controls (`Theme/Components.swift`)

Three kinds, one look each:

- **Discs** (send, cancel, mic, «Parar y revisar»): `Pulsable`.
- **Icons alone** (copy, listen, stop beside what sounds, take away): `BotonIcono`, `BotonQuitar`. What everyone
  knows by its icon and repeats on a screen carries no word (Sito, 2026-12-29): the name is in the tooltip and
  for VoiceOver. A word stays where the icon would leave a doubt (Enviar ya, Posponer), where it cannot be
  undone, or where what it acts on is not beside it («Parar la voz», at the top of the window).
- **Text actions** (Enviar ya, Deshacer, Posponer): `AccionTexto`.
- **Buttons that go somewhere**, inside a sentence (Abrir Mi vocabulario): `EnlaceBoton`, drawn as a link.

| State | Text action | Disc |
|---|---|---|
| Rest | `velo` pill (8 % dark / 6 % light), `huesoSuave` text | `accion` or `velo`; the mic has no fill at rest |
| Hover | `veloAlto` (12 / 10 %), text to `hueso` | `accionAlta` or `veloAlto` |
| Pressed | `veloPulsado` (18 / 15 %) **at once** | scale 0.97 **at once** |
| Disabled | its shape at 42 %, no reaction | at 42 % |

- **Hover.** A borderless control gets a fill or outline on hover [Plataforma, WWDC20 10104]. The
  steps of the M3 state layers (8 → 10–12 %) are the reference [Dato, Material 3].
- **Press.**
  - Every custom button has a pressed state [Plataforma, HIG Buttons].
  - It shows the moment the button goes down [Plataforma, WWDC18 803] and goes back in 120 ms
    ease-out.
  - Scale only on discs and pills (`Pildora`), to 0.97, and not under Reduce Motion. Never on rows,
    text actions or links [Oficio; HIG].
- **Selected.** Selected differs from hover by more than its fill, with 3:1 [Norma, WCAG 1.4.11].
  The chat list is a native `List(selection:)`: the selection, the arrows, focus and VoiceOver are
  the system's [Plataforma, HIG Sidebars]. Only its highlight is ours (`veloAlto`, as in every list
  of the app): the system's came tinted with the accent. With the keyboard in the list, the chosen
  row also gets a `bordeControl` outline [WCAG 2.4.7].
- **Accent.** `AccentColor` (Resources/Assets.xcassets, `NSAccentColorName`): fogar-brand has no
  colour accent, so it is a slate from the tokens, with white text ≥4.5:1 on it and ≥3:1 against
  `noche` — dark #5E6A70 (5.6 / 3.4), light #4E5961 (7.2 / 6.1), high contrast #66737A (4.9 / 3.9)
  and #353F43 (10.8 / 9.2). Provisional until fogar-brand
  decides a palette. It shows under the «Multicolour» system accent; a person who picks another
  accent gets theirs [Plataforma, HIG Color].
- **Focus.**
  - Use the system's focus where it works [Plataforma].
  - The text box: its line goes from 1.6 to 2.4 pt, not animated, besides the cursor [WCAG 2.4.7].
- **Disabled.** Dimmed to 42 % with its shape kept (`Medida.apagado`). It says why [Plataforma].
- **Target size.** At least 24 pt [Norma, WCAG 2.5.8]: text actions have a 24 pt
  minimum height, step rows 28; discs are 34 pt.
- **Icons.** One meaning per glyph: `stop.fill` cancels Fogar's answer, `checkmark` ends a take and
  keeps the text, `square.on.square` copies, and `speaker.wave.2` under a reply turns into `stop.fill`
  while its voice plays.
- **Steps.** They hang from Fogar's line: a loop for one done, a pink cut for one that failed,
  dashes for one left halfway, the ember for the one running. More than five done in a row fold
  into one; a failure never does. The chevron sits on the right in a slot every row keeps, so durations line up. A row
  that unfolds gets the `velo` hover and a tooltip.
- **Cursor.** The hand only on `EnlaceBoton`. Links inside Fogar's text get what SwiftUI's `Text`
  gives them; a per-link hand needs the C1 renderer.
- **Hover-only actions.** Anything that only appears on hover is also in the context menu
  [Plataforma, HIG 2026]. None today; the list rows (PR B2) will have one.

## Motion

- **Frequent or keyboard actions are not animated.** This covers switching conversation, sending and
  moving focus [Plataforma, HIG Motion].
- **Hover and focus** are a colour change only, not animated [Oficio].
- **Moving or resizing.** Anything that moves or resizes uses a spring with no bounce, and can be
  interrupted [Plataforma, WWDC23 10158]:
  - small elements: about 0.25 s;
  - panels: 0.35–0.45 s.
  - Bounce only follows a gesture with momentum.
- **Durations.** Normally 100–400 ms. An exit is shorter than its entry [NN/g].
- **Reduce Motion.**
  - Removed: scale, offsets, rotation and loops.
  - Kept: colour and opacity [Norma, HIG Accessibility].

## The dictation panel (`Views/PanelDictado.swift`)

- **One line says it all.** Fogar's own line, not bars and spinners: flat while the microphone
  opens, moving with the voice, with the flame running along it while the words come [Oficio].
- **Words only when needed.** Hands-free shows the key that ends it, as nothing else would
  [Plataforma, HIG Feedback]. What went well shows nothing; a failure has its mark and its phrase.
- **The words, if nobody knows they were written.** When no text field says it has the keyboard, the
  panel shows what was said (five lines at most, for the time it takes to read) over how to paste
  it. Never for a password field or a take cut by a locked screen.
- **Words missing, never pasted.** When the gateway loses or cuts part of a dictation, what is left
  is copied and shown under the failure mark, with what happened and «repite el dictado»; with nothing
  left, only the phrase. The chat says the same over the box [NN/g, error messages: what happened
  and what to do].
- **It never takes the focus or the clicks**, and it draws only during a take. The one exception is
  a notice's ✕: the panel takes the click only while the pointer is on it.
- **Reduce Motion.** The line does not travel: only its height and colour follow the voice.

## The floating alert (`Views/PanelAviso.swift`, `Views/AvisosView.swift`)

- **A timer or reminder that rings on this Mac**, or an order that ended or waits, top right of the screen with the pointer, where
  macOS shows its notifications; over full screen too, and it never takes the focus. The window is
  exactly the card, so clicks beside it reach the app below.
- **It looks like the system's** (Sito, 2026-12-29), which cannot be restyled and hides its actions in
  a menu: macOS 26's glass, the app's icon and the words, but with listen, done, put off and close
  always in sight as icons. Before macOS 26, the dictation panel's background.
- **One at a time**, the one due first, with how many more wait. Never the same one twice.
- **Its voice starts only once the panel can really be seen.** It closes 8 s after its voice (or as
  long as a long silent text takes to read), never under the pointer, the keyboard or VoiceOver.
  Closing is not «seen»: it stays in the list.
- **An order's** (what the agent did by itself) says how it ended under its name: words, never only
  a colour [WCAG 1.4.1]. It comes in silence too, only on the Mac with «Recibir avisos en este Mac» on,
  and does not come back when the app opens again. One that waits for a permission offers «Continuar», the
  one highlighted button here, and «No continuar» instead of «Visto» and «Posponer», which would give it
  up without saying so [NN/g, error prevention]. «Visto», not «Hecho»: it may have failed. «Continuar» opens its chat, where the permission is asked.
- **It can always be put out of the way**, unseen, as a system notification: the ✕ at the top right, two
  fingers to the right, Esc, or a click on it, which opens its chat (Sito, 2026-12-29). No chevron: it was
  read as «take it away».
- **Closed or ignored, it waits in Notification Center** (`CentroSistema`; Sito, 2026-12-29), `passive`:
  no banner or sound a second time. The same actions there; one that fails comes back saying why. Seen
  anywhere, it goes. macOS asks for permission the first time; without it, the app's list is enough.
- **One that stays** (the person chose so for that order) waits until one of those or a button takes it
  away, still unseen. It gives way to any alert that does not stay, or that has yet to ring, and comes back.
- **The pointer holds an alert**, except a silent one, or one that stays, when another rings.
- **What rings goes first**, then the silent ones, then the ones that stay.
- **The flame dot** is «happening now» and breathes while it speaks. The other buttons weigh the
  same. A fade only, so Reduce Motion takes nothing away.
- **It takes clicks and keys half a second after it is in**, so what was meant for the alert before
  it, or for the app below, never answers it.
- **With the app closed**, the agent opens it in the background for an alert that rings, once: only
  the alert shows, without the window, the Dock icon or the focus. It then lives in the menu bar as
  usual, and the window opens as always.
- ⌃⌘A gives it the keyboard (Return is «Hecho», Esc closes it), only with Fogar in front: there is
  no global shortcut. From another app, the menu bar list has the same actions.
- **The list** (`ListaAvisos`) is the same in the menu bar panel and in the window (the top band's pill
  while there is something, or ⌘⇧A): pending alerts, timers, reminders. A gateway without
  timers: none of it shows.

## The menu bar panel (`Views/MenuBarView.swift`)

- **A panel that reads like a menu** (Sito, 2026-12-23): full-width rows of one shape, no
  highlighted button. A native menu cannot hold an approval with its whole command.
- **Fixed order**: pending approvals if any, alerts and timers, the state, dictation, the latest dictations, and
  Abrir Fogar, Ajustes… and Salir [Plataforma, HIG Menus: what matters or is used most, first].
- **One line when all is well.** The state's second sentence only comes when something is off
  [Plataforma, HIG Menu bar extras: keep it brief]. The row opens Ajustes › Conexión.
- **Dictation starts and ends in the same row**: «Dictar», «Terminar y pegar», «Transcribiendo…»
  (off, not hidden) [NN/g, visibility of system status]. The name says where the words go: pasted,
  copied (no Accessibility) or left in the chat. The switch and the shortcuts live in Ajustes › Dictado.
- **With approvals pending**, only the last dictation shows, so the panel fits a small screen.
- **The latest dictations** (five) live in memory only, never include one that began or ended in a
  password field, and go when the app quits or the account changes.

## Thread rhythm and measure

These values are bets [Oficio]:

- **Rhythm.** A reply sits 14 pt under its question. The next question opens 36 pt below.
- **Width.** The thread and the box fill the window, with 28 pt margins: no fixed column, so a
  wider window shows more (Sito, 2026-12-22).
- **Measure.** Fogar's prose grows with the window up to 880 pt, about 105 characters a line; the
  person's bubble up to 680 pt. WCAG 1.4.8 AAA asks for no more than 80; we trade some of that for
  less empty margin, and stop where the eye starts losing the next line.
- **Body.** 16 pt Figtree with line spacing 6.

## Replies (`Views/RespuestaBloques.swift`)

A reply is read as blocks (`Model/BloquesMarkdown.swift`, like the dashboard) and never as HTML:

- **Headings.** 20, 18 and 16 pt; 20 pt above and 6 below. Small on purpose: it is a chat, not a page.
- **Lists.** Hanging indent, 22 pt a level (four at most), numbers aligned on their right edge.
- **Quotes.** A 2 pt bar and `huesoSuave`; no box.
- **Code and tables.** `piedra`, a `veta` border, radius 12. What is wider than the thread scrolls
  sideways inside; the window never grows. A cell is up to 260 pt wide, then it wraps.
- **VoiceOver.** Headings are headings, and a table is read row by row, each value after its
  column's name.
- **Copying.** A selection stays inside one block, so the copy button takes the whole reply as written.

## Ajustes (`Theme/Ajustes.swift`)

- **Three groups** of pages in the list beside them («Tú», «Este Mac», «Fogar»), always in sight
  (HIG Settings); «Fogar» only shows what the account may manage.
- **`Grupo`** holds rows on `vidrioFino`, never a group inside another (HIG Boxes). **`FilaAjuste`**:
  what it is, what it does, its control on the right; what failed goes under it, in its own row.
- **`Interruptor`**: ours, because the system's tinted bone looks nearly the same on and off. Fill,
  outline and side change (HIG Toggles: not by colour alone).
- **`Renglon`** (`Theme/FormaTrazo.swift`): cells side by side whose drawings stand on one line, from the
  prototype's own SVG paths (`Trazo`): the three appearances, the three shortcuts, Fogar–plugin–OpenClaw.
- **Shortcuts** are solid keys standing on that line, and the keys are the button that changes them.
  Their line is the flame's only while the keyboard is being read.
- **Conexión** answers «does it work?» first and only promises what is known to work. One line goes
  gateway – this Mac – home: bone, alive; `error`, dashed and with its cut mark, what failed; grey and
  dashed, what is not connected or not known. The rest is folded in «Detalles técnicos».
- **Conexión is alive.** Under that line, every connected device stands on another, in `llama` only while
  Fogar works for it, and again as a table with its numbers; opening one shows its turns stage by
  stage. The state is read every few seconds: say so, never «en vivo». Services show only when they fail
  («Qué falla»), and then OpenClaw takes the speaker's place in the drawing. «Últimos cortes» tells
  only the ones that are over and lasted a minute.
- **A correction is written on one line**: what it hears waves, what it writes comes out straight.
- **Personas** is the dashboard's page: each role with its people under it, on a hairline, and beside
  them the page of the one chosen (one's own at first). Each column scrolls by itself, at 940 too; no
  list → enter → back. What a role gives is always in sight, never only a sentence.
- **Moving someone** has one rule (`Alcance.destinos`) and one question with «Gana / Pierde», by
  dropping them on a role, from their menu or from the role. Only a role that can take them lights up.
- **A device's page** opens with its drawing, whose it is, since when and its key's fingerprint; its
  tools, families and profiles are in sight, and a family leads to the device that offers it.
- **What only the owner may change** (where the voice goes, an owner's device) shows its value, switched
  off, with one sentence at the top that says why; never only the refusal on saving.
- **In a narrow column** a form's label goes over its control (`formaApilada`).
- **What saving changes** is said in the bar before it is pressed (`aviso`), not in another question.
- **Changes to the whole home** wait for «Guardar» in a bar at the foot (`barraGuardar`), and what cuts
  or turns something off for everybody asks first and says what is lost.
- A missing permission is a row with its button, right under the switch that needs it.
