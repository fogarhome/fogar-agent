# The review room

Where the human looks, compares, comments and chooses (steps 1 and 5). One per piece; each round
adds a page and never edits an earlier one, so rounds can be compared.

## What it shows

- **Directions side by side**, with the `prototype` picker to flip between them, and a grid view
  with all of them at once.
- **Sizes**: every size the brief names (web: 390, 1440, 2560 px) in real frames, not scaled
  screenshots, so text and wrapping are true.
- **Toggles**: demo data / worst case, theme, reduced motion, and each hard state (empty,
  loading, error, full).
- **A card per direction**: its name and axis, what it means, what it sacrifices, which rule it
  bends, what it costs.
- **The judge's record** for the round: findings per direction, the gate checklist, open
  decisions with a recommendation.

## What the human does there

- Votes each direction and any detail: **like / discard / avoid**, plus a free note. The note
  outweighs the vote.
- Answers each open decision (pre-filled with the judge's recommendation, which they can change).
- Chooses a direction, asks for a synthesis of several, or asks for another round with a note.

Votes, notes and answers are **stored in the artifact** (its database, or a JSON file next to the
prototypes) so the orchestrator reads them at the start of the next step. Never ask the human to
retype them in chat. Offer a "copy summary" button for pasting into a conversation.

## After the decision

- Title each board "chosen YYYY-MM-DD" or "discarded YYYY-MM-DD", and add a short note on why.
- Link the room from the round note and the decision note.
- Keep the room. Delete the throwaway prototype code in the repo once the build is merged.

## When no artifact can be published

Build the same thing as static HTML in `design/<piece>/round-N/` (the picker from `prototype`,
frames per size, toggles), serve it locally, export captures for every frame into the notes,
and give the human a votes file to fill in (`votes.md`, one line per direction and per open
decision). Do not skip the human review because the medium is poorer.
