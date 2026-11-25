# Ghostty Block Mode — Product Spec

**Feature:** Block mode: each command is a block, the current block is at the top of the window
**Status:** Ready for engineering
**Designs:** `designs/png/`
**Feature coverage table:** `FEATURE-COVERAGE.md`
**Performance and engineering requirements, open questions:** `UPDATES.md`

---

## 1. Summary

Ghostty gets one new setting, `block-mode`. When it's on, the terminal groups each command and its output into a **block** and separates blocks with a single line. The current block sits at the top of the window and history flows downward beneath it, newest first.

That's the whole feature. Everything Ghostty already does has to keep working, exactly as a user expects.

## 2. Goals

1. Make long terminal sessions easier to scan by visually separating each command from the next.
2. Let users who prefer an "input at the top" layout (as in Warp) have it in Ghostty, without giving up anything that makes Ghostty a real terminal.
3. Stay invisible to programs. Shells, TUIs, editors, ssh and anything else running in the terminal behave identically whether block mode is on or off.
4. Be fully compatible with every existing Ghostty feature, setting and keybinding (sections 8 and 9).

## 3. Non-goals

These are deliberately **out of scope**. Do not build them as part of this feature.

- No command timings, durations, clocks or exit-code badges drawn by Ghostty.
- No status colours (green/red/amber), gutter bars, pills or highlighted current block.
- No folding or collapsing of long output.
- No sticky headers.
- No new keybindings or actions, such as "select block" or "copy block".
- No replacement input editor. The shell (fish, zsh, bash) keeps owning the command line, and prompt tools like Starship keep working.
- No hover buttons or menus on blocks.
- No layout with the prompt at the bottom.

If a user wants richer prompt information, that comes from their shell or prompt tool, not from Ghostty.

## 4. Principles

- **The terminal is untouched.** Block mode only changes where rows appear on screen. What programs see and write is the same as today.
- **The shell draws the header.** The user's prompt *is* the block's title. Ghostty never restyles it.
- **One line, nothing else.** The only thing Ghostty adds is the separator line between blocks.
- **Theme-derived.** The line's colour comes from the user's theme, so every theme works with no extra configuration.
- **Degrade to classic.** If Ghostty can't tell where commands begin, or a full-screen app is running, the user simply sees a normal terminal.

## 5. Terminology

| Term | Meaning |
|---|---|
| **Block** | One prompt, the command typed at it, and all output up to the next prompt. |
| **Current block** | The newest block: the prompt you're typing at, or the command currently running. |
| **Sealed block** | Any older block. It ends when the next prompt appears. |
| **Rule** | The separator line Ghostty draws between two blocks. |
| **Prompt marks** | The signals the shell sends to mark where a prompt starts and where output starts. Ghostty's shell integration already sends them for fish, zsh, bash, elvish and nushell. |
| **At a prompt** | No command runs in the current block: the cursor's row is a prompt row, or the cursor is in prompt or input text. This is Ghostty's own test (`cursorIsAtPrompt`). |
| **Following** | The view is showing the current block in its normal place, not scrolled into history. |
| **History** | All sealed blocks. |

## 6. The setting

```
block-mode = false   # the default: Ghostty exactly as today
block-mode = true    # block mode
```

- **false** (default): Ghostty exactly as today, pixel for pixel. Users opt in.
- **true**: blocks with rules, the current block at the top, history below it newest first.

Requirements:

- It is a normal Ghostty config key: settable in the config file and visible in config documentation.
- Changing it and reloading the config (`reload_config`) applies on the next frame in every open terminal, with no restart and no loss of history.
- Switching never changes the terminal's contents, the running program, or the shell. Only the presentation changes.
- Prompt marks are recorded the same way whether block mode is on or off (owner's decision), so turning it on shows every earlier prompt whole. One mark differs from Ghostty without block mode: a right prompt (`OSC 133;P;k=r`) drawn on another line of a prompt the shell is still drawing (as zsh themes do for two-line prompts) is part of that prompt, not the start of a new one. Nothing on screen changes; with block mode off, jump to prompt stops once on such a prompt instead of twice.
- It applies to every surface: windows, tabs, splits and the quick terminal. Each one lays out its own history independently.
- No other new settings. The rule colour is derived from the theme (section 7.2).
- Every acceptance item is run with block mode on and with it off.

## 7. Visual design

See `designs/png/01-hero.png`, `03-anatomy.png`, `04-states.png`.

### 7.1 Block anatomy

From top to bottom, a block contains:

1. **Prompt row(s).** Drawn by the shell, unchanged. Multi-line prompts (such as a two-line Starship prompt) all belong to the same block.
2. **Command input.** What the user typed, drawn by the shell.
3. **Output.** Everything the program printed, unchanged: colours, styles, hyperlinks and images.

Between two blocks there is one **rule**.

### 7.2 The rule

- **Height:** exactly one terminal row.
- **Line:** a single thin line, vertically centred in that row.
- **Width:** the full width of the terminal grid, edge to edge. It must never be broken, shortened, or interrupted by text or icons.
- **Colour:** a mix of the theme's background and foreground (about 10% toward the foreground). It must stay subtle but visible on light and dark themes, and update when the theme changes.
- **It is not content.** It can't be clicked, selected, copied, searched, or written to a file. It never shows up in anything the user copies or exports.
- **Placement:** only *between* blocks, including directly below the current block, separating it from history.

### 7.3 What does not change

The rule is the only addition. The cursor, selection colours, search highlight colours, fonts, padding, background opacity and blur, background images, custom shaders, the unfocused-split dimming and every overlay look exactly as they do today.

### 7.4 States

See `designs/png/04-states.png`.

| State | What the user sees |
|---|---|
| Current, idle | The prompt with the cursor, the first thing in the window. |
| Current, running | Output streams into the current block. No indicator is added. |
| Sealed | A block becomes sealed when the next prompt appears. It looks the same as before. |
| Failed command | Ghostty adds nothing. The user's shell shows the failure as it does today (for example fish's `[1]` in the next prompt). |
| No prompt marks | No rules. The terminal looks exactly like `block-mode = false`. |
| Full-screen app | The plain full terminal grid while the app runs. Blocks return when it exits. |

## 8. Behaviour

### 8.1 Forming blocks

- A new block starts each time the shell marks a new prompt.
- A block ends just before the next prompt starts. The newest block is always the current block.
- If the shell redraws its prompt in place (on resize, or with a transient prompt), it is still the same block. No duplicate blocks or extra rules may appear.
- Output with no trailing newline still ends cleanly. The next prompt starts a new block.
- If no prompt marks have ever been seen in a terminal (shell integration off, a bare ssh session, a container shell, `sudo -s`), that terminal shows as classic, with no rules.
- If prompt marks stop arriving mid-session (for example after ssh-ing into a machine without shell integration), everything from then on stays in the current block until marks resume. This is acceptable and expected.

### 8.2 Layout

See `designs/png/05-lifecycle.png`.

- The current block is the first thing in the window, followed by a rule, then the most recent sealed block, then the next older one, and so on downward.
- Inside each block, rows read top to bottom in the order they were printed. Only the order of the blocks is reversed.
- **Typing:** the cursor sits in the current block at the top of the window.
- **Running a command:** output appears below the prompt and grows downward, pushing history further down.
- **Taller than the window:** if the current block grows taller than the window, the window shows its newest output with the cursor visible, as a normal terminal does. The top of the block scrolls out of view. History is below it, one scroll away.
- **Command finishes:** when the next prompt appears, the previous block seals into history directly below the new current prompt.
- **Not following:** new output in the current block doesn't move what you're reading in history.

### 8.3 What stays at the top while scrolled

- **At a prompt** (no command runs in the current block): while the user scrolls into history, the current block stays whole at the top of the window, with a rule under it, and history scrolls under it. Typing and the cursor stay visible. This needs room for the rule and at least one history row; otherwise nothing is pinned.
- **While a command runs**, nothing is pinned. The running block is the first block of the list and scrolls like any other, so its output can never squeeze the history being read. Following shows it from its prompt, or its newest rows when it is taller than the window.
- This is how Warp's "pin to the top" mode behaves, without Warp's sticky header of the block being read.
- **A current block taller than the window:** scrolling follows the screen. Wheel up (toward the block's prompt) shows the block's earlier output; wheel down goes into history.
- Returning to the current prompt (a keystroke with `scroll-to-bottom = keystroke`, or scroll to top) restores the following view.
- Full-screen apps (alternate screen) are unaffected. They always get the whole window.

### 8.4 Full-screen and inline programs

- **Full-screen apps** (vim, nvim, htop, lazygit, less, man, tmux): whenever a program switches to the alternate screen, Ghostty shows the plain full grid, identical to today. When the program exits, the block layout and scroll position return as they were.
- **Inline TUIs on the normal screen** (fzf with `--height`, gum, progress bars, spinners, `git add -p`): they run inside the current block and behave exactly as today, including mouse support.

## 9. Compatibility requirements

Every feature below must keep working with block mode on. Where block mode needs a defined behaviour, it is stated. The complete list of every setting and action is in `FEATURE-COVERAGE.md`.

### 9.1 Cursor, typing and input methods

*Design: `designs/png/F01-cursor.png`*

- All cursor styles (block, bar, underline), blink, colours, opacity and the hollow cursor in unfocused splits look and behave as today.
- The cursor always appears on the correct character in the current block.
- **Input methods (Japanese, Chinese, Korean and so on):** the in-progress composition text appears at the cursor, and the OS candidate window opens next to the cursor at its on-screen position, near the top of the window.
- **Click to move the cursor at the prompt** (`cursor-click-to-move`) works. Clicking a rule does nothing.
- Custom shaders that react to the cursor (cursor trails, glows) follow the cursor's on-screen position.
- Keyboard input, keybindings, key tables and sequences, key remapping, read-only mode and secure input are unaffected.

### 9.2 Selection and clipboard

**A selection stays within one block.**

- Click-drag, double-click word, triple-click line and rectangle select (alt/option-drag) all work inside a block, exactly as today. Triple-click keeps today's smart behaviour of selecting only the command, or only the output line. A word or line never runs into the next block, even when the output's last row soft-wraps into the next prompt's row.
- **Dragging across blocks:** while the left button is held, the highlight runs from the end in the pressed block to the end in the pointer's block, in the order the screen shows them, rules included. Each end stays in its own block: a word or line drag that lands on a rule, a blank row or an empty cell uses the nearest cell of that block on the press's side, never a cell of a third block. A drag's units (word, line) and the cell threshold go by the order the screen shows.
- **On release**, a selection whose two ends are in different blocks is cleared. Nothing is copied, including copy-on-select. Where the press was is what counts: a drag pressed in one block and released in another is cleared, even if the cell threshold would otherwise leave both ends in one block.
- This applies to every way of making a selection with the mouse: plain drags, word and line drags, rectangle drags, drags that auto-scroll past the edge of the window, and Shift-click extending an earlier selection.
- Pressing or releasing the left button, making any other selection (Select All, a keyboard selection, a program's) or clearing the selection (Escape, typing with `selection-clear-on-typing`, clear screen, a right-click copy) ends a drag across blocks and its highlight.
- A selection within one block behaves exactly as today: every copy format (plain, with styling, HTML), copy-on-select and "write selection to file". Rules add nothing to copied text.
- **Keyboard selection** (`adjust_selection`) moves exactly as Ghostty's does, with the block it is in as the screen: it never leaves the block, and where Ghostty would stop at the screen's first or last row, or find no more text, it stops at the block's. A rectangle moved up or down keeps its column; moved left or right past its block's edge it stays where it was. Home and End keep Ghostty's meaning (the block's first cell / the end of its last row with text).
- A press on a rule or a blank row clears the selection and starts nothing; a double or triple click there selects nothing.
- **Select all** selects the whole history and copies it in the order it was printed (oldest first), the same as writing the scrollback to a file.
- Wheel scrolling clears the selection only when the wheel is reported to a program, as today.
- macOS Look Up and Quick Look on a selection appear next to the selected text.

### 9.3 Scrolling and the scrollbar

Scrolling follows what you see: moving "down" always means down the screen, which is older history.

| Input | Behaviour |
|---|---|
| Mouse wheel / trackpad | Down shows older blocks; section 8.3 says what stays at the top |
| Page up / page down / scroll by lines or fraction | Same rule as the wheel. A page moves by the content rows shown in the scrolling part of the window |
| Scroll to top | The top of the screen: the current prompt (following) |
| Scroll to bottom | The bottom of the screen: oldest history |
| Jump to previous / next prompt | Next = the block below on screen (older), previous = the block above (newer) |
| `scroll-to-bottom` on keystroke / on output | Returns to the current prompt |
| Scroll to selection, scroll to row | The target appears at the top of history, just under the current block |
| `mouse-scroll-multiplier` | As today |

**Scrollbar**

- The scrollbar is mirrored: while following, the thumb is at the **top**, and scrolling into older history moves it down. Dragging the thumb works in the same, natural direction.
- When the current block is taller than the window, the thumb shows where in the block the window is while following. Every scroll position can be reached with the thumb, and a scroll by one row moves the thumb by one position.

**Scrollback limits**

- When history is trimmed because it reached the scrollback limit, the oldest blocks disappear from the bottom of history. A partially trimmed block shows whatever rows remain.

### 9.4 Search

*Design: `designs/png/F04-search.png`*

- Starting, typing, next/previous, search for selection and closing search all work as today.
- The match counter and the order of results are unchanged.
- Every visible match is highlighted in today's colours, in every block on screen.
- Going to a match scrolls it into view, at the top of history under the current block.
- Rules are never matched. No match joins text the screen doesn't show together: a match never runs across two blocks (each prompt row starts a new search line), nor across pages shown apart. This holds whenever block mode is on, also in a window too small for the block layout.
- **Search box position:** it opens at the bottom-right of the window, out of the way of the prompt at the top, on both GTK and macOS. The user can still drag it to any corner, as today. With block mode off it opens where it does today.

### 9.5 Links and mouse

*Design: `designs/png/F05-links-mouse.png`*

- URL detection, OSC 8 hyperlinks, custom link patterns, hover highlighting, open-on-click and copy-link all work on whatever is under the pointer. Rules and empty rows are blank lines to link detection: never matched, never joined.
- The link preview banner looks and behaves as today, including swapping sides when the pointer is near it.
- **Programs that use the mouse** (fzf, htop, vim, inline TUIs) receive clicks and scrolls at the correct positions. While a program asks for mouse reports, Ghostty sends every click to the program, and Shift selects text instead, as today. A click over history or a rule can't go to the program, which doesn't own those rows, so it isn't reported, and it doesn't select either; Shift-click selects as today.
- Right-click and middle-click actions (context menu, paste, copy) work as today. Right-clicking a rule shows the context menu without changing the selection.
- Focus-follows-mouse, hide-mouse-while-typing and shift-to-override mouse capture are unaffected.

### 9.6 Images

*Design: `designs/png/F06-screens.png`*

- Images shown with the kitty graphics protocol (for example `kitten icat`) stay attached to the block they were printed in and move with it.
- Images are clipped at the window edges as today. They are never split across a rule.

### 9.7 Clearing and resetting

*Design: `designs/png/F06-screens.png`*

- **Clear screen action** (clear screen and scrollback): history is removed and only the current block remains.
- **Shell `clear` / ctrl+L:** behaves as today. Previous blocks remain in history and can be scrolled to. At an empty prompt it leaves an empty block, as Enter on an empty prompt does.
- Erasing the screen erases the rows the program owns; a reader scrolled into history stays where they are, as today.
- **Reset:** the terminal shows as classic (no rules) until the next prompt appears.

### 9.8 Overlays and indicators

*Design: `designs/png/F07-overlays.png`*

All of these look and behave exactly as today:

- progress bar (OSC 9;4)
- resize overlay
- read-only badge
- key sequence / key table indicator
- "process exited" bar
- secure input indicator
- bell (system, audio, attention, title, border)
- command-finished notifications
- command palette and title prompts
- the inspector

The progress bar sits over the top edge without hiding the prompt's text. The only overlay whose position changes is the search box (9.4).

### 9.9 Windows, splits, tabs and the quick terminal

*Design: `designs/png/F08-window.png`*

- Every split, tab and window lays out its own history independently. Splitting, resizing, zooming, equalising and moving between splits all work.
- Unfocused split dimming and divider colours are unchanged.
- The quick terminal works with block mode; the prompt sits right under the edge it slides from.
- Window and tab titles, decorations, fullscreen, maximise, undo/redo of closing, and window-state restore are unaffected. Restoring saved history keeps the reader's scroll position.

### 9.10 Appearance and fonts

- Window padding, padding colour, background opacity, blur, background images, custom shaders, themes, palette, minimum contrast, bold colour and faint opacity all work as today.
- With padding colour set to "extend", Ghostty never extends a prompt row's colours into the padding; block mode keeps that rule and doesn't extend the prompt row at the top either.
- Font family, size and features, and font size changes (including per-window font size inheritance), all work. Blocks reflow correctly when the window or font size changes.

### 9.11 Exporting

- Write screen to file and write scrollback to file produce plain text in the order it was printed, with no rules. The result is identical to `block-mode = false`.

### 9.12 Accessibility

- Anything Ghostty exposes to screen readers and OS text services reads in the order it was printed, never reversed. Rules are not read.
- The rule colour must stay distinguishable from the background on every bundled theme, but it carries no meaning on its own. No information is conveyed by colour.

### 9.13 Embedding (libghostty) and other position users

- Every API that takes or returns positions on screen uses what block mode shows: the C API (`grid_ref`, `grid_ref_track`, `point_from_grid_ref`, selection `contains`, the scrollbar, Kitty `placement_viewport_pos`), the embedded apprt, mouse reports, links, read_text and the renderer's scrollbar.
- The C API's scroll to top and bottom are the window's edges as shown, as for the app's bindings: top is the current prompt (following, scrollbar row 0), bottom the oldest history.
- History compression never compresses a page block mode shows, however many pages that is, and showing history never restores a compressed page that isn't shown.

## 10. Edge cases

| Situation | Expected |
|---|---|
| Brand-new terminal, before the first prompt | Classic, no rules |
| Shell integration disabled | Classic, no rules |
| Two-line or right-aligned prompts (Starship `right_format`) | One block. The right prompt displays as today. |
| Transient prompts | No duplicate blocks or rules |
| Command prints with no trailing newline | The next prompt still starts a new block |
| Background job prints while the user is idle at the prompt | Its output appears in the current block. The shell redraws the prompt as today. |
| Very long output (100k+ lines) | No visible slowdown compared to `block-mode = false` |
| Window resized, font size changed | Blocks reflow. No lost or duplicated rules. |
| Switching `block-mode` while a command is running | Takes effect immediately. The running command is unaffected. |
| Switching while scrolled into history | Shows the current prompt in the new layout |
| Typing while scrolled into history | Text appears in the current block, pinned at the top (section 8.3); with `scroll-to-bottom = keystroke` the view also returns to following |
| Full-screen app opened from a block, then closed | The block layout returns exactly as before |
| ssh to a machine without shell integration | Everything stays in the current block until prompt marks resume |
| Scrollback limit reached | Oldest blocks are removed (section 9.3) |

## 11. Acceptance checklist (QA)

Run every item with block mode on and off, on **macOS** and **Linux (GTK)**, with fish, zsh and bash.

- [ ] `block-mode = false` is visually identical to the current release
- [ ] Rules appear only between blocks, full width, unbroken, one row tall
- [ ] The current prompt is at the top, history below it newest first, rows inside each block in printed order
- [ ] A long-running command streams correctly; history moves down
- [ ] Wheel, page keys, scroll to top/bottom and jump to prompt follow the table in 9.3
- [ ] At a prompt and scrolled into history, the current block stays visible and updating; while a command runs, nothing is pinned
- [ ] The scrollbar thumb is at the top while following
- [ ] Copy, copy-on-select and select-all produce printed-order text with no rules
- [ ] A drag across blocks highlights from block to block while held and selects nothing on release
- [ ] Search highlights matches in every visible block, never across two blocks; the search box opens bottom-right
- [ ] Links hover and open correctly in every block
- [ ] fzf `--height`, htop and vim mouse input lands on the right rows
- [ ] vim / htop / less show the plain grid; the layout returns on exit
- [ ] `kitten icat` images move with their block
- [ ] An input method's candidate window opens at the cursor
- [ ] Splits, tabs and the quick terminal each keep their own layout
- [ ] `reload_config` switches block mode live without losing history
- [ ] Every item in `FEATURE-COVERAGE.md` behaves as described

## 12. Design index

| File | Board |
|---|---|
| `01-hero` | Block mode |
| `03-anatomy` | Block anatomy |
| `04-states` | Block states |
| `05-lifecycle` | Lifecycle, frame by frame |
| `F01-cursor` … `F08-window` | Feature coverage boards |
