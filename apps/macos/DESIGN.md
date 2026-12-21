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
| `noche` | #0B1012 | #F1ECE3 | the thread |
| `piedra` | #12191B | #E7E1D6 | box, code, table header |
| `piedraAlta` | #1A2325 | #DDD6C9 | person's bubble, selected row |
| `veta` | #252F32 | #CBC3B4 | decorative lines |
| `hueso` / `huesoSuave` / `huesoTenue` | #ECE6DC / #B8BEC2 / #8B969F | #0B1012 / #353F43 / #4E5961 | text, secondary, meta |
| `enlace` | #78B8F0 | #1A5C96 | links, and only links |
| `error` | #FF8DB4 | #A51F55 | only what failed |
| `llama` | #EE6A2C | #EE6A2C | light for «happening now»; never text |

Rules:

- **Text contrast.** Text is at least 4.5:1 on `noche`, `piedra` and `piedraAlta` [Norma, WCAG 1.4.3].
- **Control contrast.** An outline or state indicator is at least 3:1 [Norma, WCAG 1.4.11].
- **One colour, one meaning** [Plataforma, HIG Color]:
  - blue is a link;
  - pink is a failure;
  - flame is work happening now.
- **High contrast.** HIG Color asks for a high-contrast variant of each custom colour. Today
  `dyn(…, alto:)` strengthens `veta`, `velo` and `veloAlto` under Increase Contrast, and the
  control outline token comes with PR B [Plataforma].

## State marks (`Theme/Components.swift`, the dashboard's status-marks)

- **What is fine draws nothing** [Plataforma, HIG Feedback; Sito's rule of 2026-12-09].
- **The odd thing is said in words.**
- **Only a failure has a mark:** the hearth's broken arch in `error`. Its phrase is `error`, weight 550.
- **The slot stays** where a row can turn into a failure, so it never moves. Where a phrase can
  never fail, there is no slot at all.
- **The flame dot means «happening now»:** a running conversation, a running step. A push message
  does not get it.

## Links

- **Look.** A link uses the `enlace` colour and is **always underlined** [Norma, WCAG 1.4.1 G183]. It
  is under 3:1 against the text around it, so colour alone fails. This is also how AppKit draws a link.
- **No hover needed.** A link needs no hover state: the underline already signals it [NN/g].
- **The pointing hand is for links only.** Buttons, rows and text actions keep the arrow
  [Plataforma, HIG Pointers]. On macOS 14 use `NSCursor`, because `.pointerStyle` needs macOS 15.
- **GitHub badges.** A badge is a link like any other. Words followed by their badge form one
  piece: the space between them is part of the link.

## Controls (PR B)

- **Hover.**
  - A borderless control gets a fill or outline on hover [Plataforma, WWDC20 10104].
  - The fill is the `velo` veil at 8 % [Dato, Material 3].
  - Text goes up one step on hover: tenue → suave → hueso.
- **Press.**
  - Every custom button has a pressed state [Plataforma, HIG Buttons].
  - The veil goes to 10 % **at once** when pressed [WWDC18 803; Material 3].
  - On release it goes back in 120–150 ms ease-out.
  - Scale to 0.97 only on the round discs (send, mic). Never on rows or links [Oficio; HIG].
- **Selected.** Selected differs from hover by more than its fill, with 3:1 [Norma, WCAG 1.4.11].
- **Focus.**
  - Use the system's focus where it works [Plataforma].
  - Text fields have a focus ring [Plataforma].
  - A custom focus ring is at least 2 pt and 3:1 [WCAG 2.4.7 / 2.4.13].
- **Disabled.** Dimmed with its shape kept. It says why [Plataforma].
- **Target size.** At least 24 pt; the default is 28 pt [Norma, WCAG 2.5.8; HIG].
- **Hover-only actions.** Anything that only appears on hover is also in the context menu
  [Plataforma, HIG 2026].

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
- **It never takes the focus or the clicks**, and it draws only during a take.
- **Reduce Motion.** The line does not travel: only its height and colour follow the voice.

## Thread rhythm and measure

These values are bets [Oficio]:

- **Rhythm.** A reply sits 14 pt under its question. The next question opens 36 pt below.
- **Measure.** Prose is at most 640 pt wide, about 72 characters per line. WCAG 1.4.8 AAA asks for
  no more than 80.
- **Body.** 16 pt Figtree with line spacing 6.
