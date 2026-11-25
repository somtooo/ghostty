# Block mode: performance, engineering and open questions

`PRODUCT-SPEC.md` and `FEATURE-COVERAGE.md` say how block mode behaves. This file holds the
product owner's requirements that aren't behaviour, and the questions still open.

## 1. Performance requirements

- `block-mode = false` costs nothing measurable: the terminal benchmarks
  (`zig build -Demit-bench`, `ghostty-bench +screen-clone`, `+terminal-stream` and others, run
  with `--block-mode=false`) must match plain Ghostty within noise, measured in instructions.
  One exception was decided by the product owner: they accepted the checks block mode adds to
  the renderer's update and to page compression. Measured: about 22 instructions on a frame
  where nothing changed (653 against 631, about 3.5%), about 100 on a frame that rebuilds rows
  (about 0.2%, the row kind each captured row carries), and about 0.1% on compressing history.
  A frame placing many Kitty images pays the same kind of check per image (about 235
  instructions, 0.4%, on the image scroll benchmark); that one was measured after the
  decision and is for the owner to confirm. Any other cost still counts.
- In block mode, each frame's work is bounded by the rows on screen: no allocation per frame, no
  scan of the whole history. This must hold with millions of rows of history, with blocks
  longer than the window, and with history pages compressed.
- One-off actions (a jump to a prompt, a scrollbar drag, a search) may cost what they move or
  cover, not the size of the history.

## 2. Engineering

- This is a fork of Ghostty, and we want to keep merging upstream Ghostty cleanly. Take that
  into account in design decisions. It isn't a hard rule.
- A bug fix rewrites the function it lands in as it would be written knowing the bug, rather
  than adding a special case.
- No fact is handled in two places, and every name says what its code does.

## 3. Open questions for the product owner

- Output arriving while the user reads history (scrolled back) makes each frame work out the
  layout again: about 10,500 to 11,100 instructions against about 1,800 in the classic view,
  bounded by the window's size, not the history's. The owner hasn't yet decided whether to
  accept this cost or ask for a shortcut.
