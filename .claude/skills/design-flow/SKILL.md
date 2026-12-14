---
name: design-flow
description: The one flow for designing any Fogar interface (web panel, TV, Mac, phone), for a new piece or a visible change to an existing one. Diverge into real prototypes, critique them with fixed lenses (taste and anti-AI look, accessibility, worst-case data, copy, motion, platform), let a judge write the record, and let the human compare, comment and choose in a review room before anything is built; then distil, build and review the real build. Use for "design X", "redesign", "new screen/component", "how should this look", or before implementing any visible UI change. Small fixes (a colour, a word) skip to build + final review.
argument-hint: "<piece> [--from <step>]"
---

# Design flow

How Fogar designs interface. It replaces designing "on the fly" inside the coding session. It
keeps what worked before (real variants side by side, critics with fixed lenses, a judge who keeps
the record, the human choosing) and drops what did not (an autonomous loop chasing a score:
it plateaus; reviewers that do not see every capture; prototypes with only demo data).

## Principles

1. **The human decides taste.** The judge recommends, scores never decide. Nothing past step 5
   happens without the human's choice. In an autonomous run, stop at step 5 and report.
2. **Diverge with real things.** Real tokens of the product, real data shapes from the API, the
   worst case next to the demo case, every hard state. No lorem ipsum, no invented features.
3. **One role per agent, one lens per role.** Each role is a subagent with only its skills
   loaded ([roles.md](roles.md)). Reviewers are independent: they see the brief and the captures,
   never another review.
4. **Every reviewer sees every capture.** The orchestrator writes a capture index; each reviewer
   lists how many it looked at. A review that skipped captures is redone.
5. **Then the smallest build.** The chosen design is distilled into a contract and built with
   the always-on Ponytail rules; the final review is on the real build, not the prototype.

## Scope

| Change | Steps |
|---|---|
| New piece (screen, component, flow) or a visible change to an existing one | all (0–9) |
| Small fix inside an existing design (a colour, a word, a spacing value) | 8–9 only |
| Pure bug with no visual change | not this skill |

## Where things live

- **Prototypes and the review room**: an artifact the human can open (claude.ai artifact) when
  the session can publish one; otherwise standalone HTML in `design/<piece>/` (never in
  production code) plus screenshots. See [review-room.md](review-room.md).
- **Round state, decisions, captures**: the team's notes, as the repo's `CLAUDE.md` says (for
  Fogar: the repo's folder in Obsidian, one note per piece, captures under
  `Referencias/Adjuntos/<piece>/`).
- **The contract for builders**: the repo's UI docs (`docs/ui/<piece>.md` plus tokens in the
  gateway; `DESIGN.md` where a repo uses that). New tokens are marked *proposed* until the human
  accepts them and they move to the brand system (fogar-brand).

## Steps

| # | Step | Output | Role (see roles.md) |
|---|---|---|---|
| 0 | **Brief** | One sentence of goal; adjectives; **what the API really exposes and what is missing**; references and anti-references (brand rules); platforms and sizes; what must not change | orchestrator + human |
| 1 | **References** | A votable board of how real products solve it (like / discard / avoid + note) | researcher |
| 2 | **Diverge** | **3 genuinely different directions** (named, each on a stated axis), each with every hard state: empty, loading, error, full, worst-case data, each platform size, reduced motion. Each carries what it means, what it sacrifices, which rule it bends, what it costs | designer |
| 3 | **Critique** | One review per lens, in parallel, each from the brief + all captures | taste, accessibility, worst case, copy, motion, platform |
| 4 | **Judge** | The record: every idea adopted / merged / discarded with its reason; the gate checklist per direction; open decisions, each with a recommendation | judge |
| 5 | **Human review** | In the review room the human compares, votes and comments per direction and per detail, answers the open decisions, and either chooses or asks for another round. **Stop here until that happens.** Rejected ideas never come back | **human** |
| 6 | **Converge** | A synthesis round of what was chosen (back to 3–5 on the new version). **At most 2 rounds**; if it does not converge, the human rewrites the brief | designer, reviewers, judge |
| 7 | **Distil** | The contract (components, states, tokens, motion, a11y notes, "differences per client"); boards titled "chosen / discarded + date"; a decision note | documenter |
| 8 | **Build** | The smallest code against the contract, with tests and the contract's shared examples | developer |
| 9 | **Final review** | On the real build: captures at every size with worst-case data, compared with the chosen prototype; the human's corrections become rules | final reviewer |

## Gates (a checklist, not a score)

A direction or a build passes or fails each one; failing ones go back with the finding.

1. **Clear**: in 3 seconds you know what it is and what to do.
2. **On brand**: follows the brand rules (for Fogar: fogar-brand's `marca/reglas.md`: ember as light
   only, type roles, no orbs, no "AI orange"; colour never alone) and the human's design rules
   (below), and does not look generated.
3. **Complete states**: empty, loading, error, full, worst-case data.
4. **Responsive**: every size the brief names (web: 390, 1440, 2560 px; TV: 1920 at 3 m;
   Mac: the window's minimum and a large one), and a real device when the brief says so.
5. **Accessible (WCAG 2.1 AA)**: contrast at the worst pixel, keyboard, screen reader, visible
   focus, target sizes, reduced motion and transparency.
6. **True**: nothing invented; only what the API gives, or what the same task adds to the API.
7. **Cost**: reasonable for the current code; anything expensive is said in its card.

## The human's design rules (Fogar)

Sito's corrections, turned into rules for every Fogar interface. The source, with his words and the
why of each, is the Obsidian note «JGW Decisión 2026-12-09 - Reglas de diseño de Sito»: read it
before step 0, and add new rules there first.

- **Work indicators go below what is being read, never above it.** «Thinking», loading, progress
  or running steps sit under content already on screen, never above it or in its place, so they
  change, end or leave without moving anything. Look for the fix that removes the jump, not an
  option that hides it.
- **Status marks must not look AI-made.** No tick inside a filled square or circle, no
  green/amber/red traffic lights, no generic library icons for «ok», «failed» or «connected».
- **A status does not always carry a word.** A mark may stand alone when its row or context says
  what it is; then it has an accessible name and differs by shape, not only by colour (WCAG 1.4.1).
- **Motion is critical.** Entrances, appearances and expansions complete, never cut, and fast;
  curve, origin and parameters chosen with the motion skills and measured in the browser.
- **Responsive everywhere** (web: 390, 1440, 2560 px).
- **Do not make the human choose what they cannot judge: recommend and go on.** The review room
  shows what will be seen, in plain words; technical calls (WCAG, wiring, data) are not asked as
  questions. If the human only says what they like, the judge's recommendations stand and the
  build starts.

## Orchestrator rules

- Read `CLAUDE.md`, `AGENTS.md`, the repo's UI docs and the brand rules first; load repo skills
  that match (`fogar-*`).
- Give each role its own subagent with only its skills. Suggested models: designer, taste
  reviewer and judge on the strongest model; the other reviewers on a mid model; mechanical
  steps (exporting captures, writing notes) on a small one.
- Prototypes never touch production code; the build (step 8) is a separate change.
- Write the capture index before step 3 (`design/<piece>/round-N/index.md` or the note):
  every file, its direction, state and size.
- After step 5, copy the human's choices and notes verbatim into the round note before acting.
- Keep token use proportional: the full panel for a new piece; for a change to one component,
  taste + accessibility + worst case are enough unless motion or copy change.
- Record every round in the notes: date, what was shown, what the human chose, what is next.
- At the end, run `learn-taste` on the human's corrections so the next design starts from them.
