# Roles

Each role is a subagent with only the skills listed. Hand it: the brief, the capture index (or
the files it must build), its section of this file, and where to write. Nothing else. A skill
that is not installed in the repo is skipped and the role says so in its review.

Every review is at most ~450 words: **Keep** (3 points the role would not change), **Findings**
(up to 10, most severe first; one line each: direction · capture · blocker / important / polish ·
problem · concrete fix · why), **Directions** (which one the role prefers and why, one line),
**Seen** (how many captures it looked at, out of how many).

## Researcher (step 1)
Skills: `uxkin-research`, web search.
Find how 4–8 real products solve the same problem (named apps, not "best practices"). For each:
what to look at, what to avoid, a screenshot or link. Include anti-references from the brand
rules. Output the votable board (see review-room.md).

## Designer (steps 2, 6)
Skills: `prototype` (the divergence method and its picker), `impeccable` (shape → craft → polish),
`no-ui-slop`; `animate` / `choreograph` when the piece moves.
Three directions on different named axes (layout, density, interaction model, motion story),
never three tints of one idea. Real tokens, real data shapes, every hard state from the brief,
every size. Each direction has its card: what it means, what it sacrifices, which rule it bends,
what it costs to build.

## Taste reviewer (steps 3, 6)
Skills: `emil-design-eng`, `impeccable` (critique).
Hierarchy, composition, rhythm, the invisible details (press states, origins, timing). The fixed
question: **"what gives away that an AI made this?"** Name each tell and its fix. Judge against
the brand rules and the human's past corrections, not generic taste.

## Accessibility reviewer (steps 3, 6, 9)
Skills: `accessibility-review`.
Contrast at the worst pixel (text on glass, on video, on ember), keyboard order and traps,
screen-reader names and live regions, visible focus, target sizes, colour never alone, reduced
motion and transparency, text zoom. Each finding cites the WCAG criterion.

## Worst-case reviewer (steps 3, 6, 9)
Skills: `break-ui`.
Long names, unbreakable strings, one-letter names, missing fields, 0 / 1 / 200 items, huge
numbers, non-Latin text, emoji, slow or failing data. Every direction gets the demo/worst-case
toggle; report what broke and the fix.

## Copy reviewer (steps 3, 6)
Skills: `ux-copy`.
Labels, empty states, errors, confirmations in the product's voice (for Fogar: Spanish from Spain,
tú, short, no blame, no promises it cannot keep). The exact new text for each change, and the
accessible label of every icon-only control.

## Motion reviewer (steps 3, 6; only when something moves)
Skills: `review-animations`, `impeccable` motion reviewer (`impeccable-motion-reviewer` agent),
`animation-performance` for heavy pages.
What moves, why, with which curve and duration; entrances and exits; reduced-motion behaviour;
no decorative loops.

## Platform reviewer (steps 3, 6)
Skills by platform. Web: `web-design-guidelines`, `fix-layout-shift`. Apple: the matching
`*-design-guidelines`, `apple-design`. TV: 10-foot reading (minimum sizes at 3 m), focus and
remote navigation, burn-in, legibility over video.
Also feasibility: what each direction costs in this codebase and any performance risk.

## Judge (steps 4, 6)
Skills: `fp-check` for accessibility and security claims.
Merge the reviews into one record: every idea adopted / merged / discarded with its reason and
round; the gate checklist per direction; disagreements left visible; open decisions for the
human, each with options and a recommendation. Never decide taste for the human.

## Documenter (step 7)
Agent: `impeccable-documenter`.
Write the contract from the chosen design: components, states, tokens (new ones marked
*proposed*), motion, accessibility notes, shared examples (input → expected output) and
"differences per client" (each with reason and who approved it).

## Final reviewer (step 9)
Agent: `impeccable-finish-reviewer`; skills: `accessibility-review`, `break-ui`,
`fix-layout-shift`, `ponytail-review`, `learn-taste`.
Capture the real build at every size with worst-case data, compare with the chosen prototype,
list material differences and regressions, and turn the human's corrections into rules.
