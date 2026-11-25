# Ghostty Block Mode — Design Handoff

Two things, nothing else:

1. **Blocks.** Each command and its output form a block, separated by a single line.
2. **Current block at the top.** The prompt you're typing at is at the top of the window, and
   history flows downward beneath it, newest first.

Everything Ghostty already does must keep working with block mode on.

## Start here

| File | What it is |
|---|---|
| `PRODUCT-SPEC.md` | The product spec: goals, non-goals, visual spec, behaviour, compatibility requirements, edge cases, QA checklist. |
| `FEATURE-COVERAGE.md` | Every Ghostty config key (213) and keybind action (89), with expected behaviour in block mode. |
| `UPDATES.md` | Performance requirements, engineering notes, and open questions for the product owner. |
| `designs/png/` | Renders of the design boards. |

## Design boards

| Board | Covers |
|---|---|
| `01-hero` | Block mode |
| `03-anatomy` | What a block is made of |
| `04-states` | Live, running, finished, failed, no integration, full-screen app |
| `05-lifecycle` | Frame by frame, from typing to the next prompt |
| `F01-cursor` | Cursor, input methods, keyboard |
| `F04-search` | Search |
| `F05-links-mouse` | Links, mouse and clicks |
| `F06-screens` | Full-screen apps, inline TUIs, images, clearing |
| `F07-overlays` | Overlays and indicators |
| `F08-window` | Splits, quick terminal, appearance |

## Notes

- The boards were drawn for an earlier design that also had a layout with the prompt at the
  bottom. That layout was dropped: ignore any "bottom" column, frame or setting value on them.
  Where a board and `PRODUCT-SPEC.md` differ, the spec is right.
- Mockups use fish's stock prompt and an example dark theme. The rule colour is always derived
  from the user's own theme.
- The mockups show behaviour and layout. Implementation approach is up to engineering.
- Designs are based on Ghostty's feature set as of November 2026.
