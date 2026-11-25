# Feature coverage — every Ghostty setting and action

Companion to `PRODUCT-SPEC.md`. Lists every config key (213) and every keybind action (89) in Ghostty today, and what the user should experience with block mode on.

- **Works as today**: same result for the user with block mode on. Named where a user might wonder.
- **Defined**: block mode needs the specific behaviour described.
- **Needed / sets the line colour**: settings that block mode depends on.

## New

| Key | Block mode | Expected behaviour | Design |
|---|---|---|---|
| `block-mode` | New | `false` (default) · `true`. Applies immediately on config reload. | 01-hero |

## Config keys

All 213 config keys in Ghostty today. Anything not named in a group must work exactly as today.

### Fonts and glyphs

| Key | Block mode | Expected behaviour | Design |
|---|---|---|---|

**Works as today (36):** `font-family`, `font-family-bold`, `font-family-italic`, `font-family-bold-italic`, `font-style`, `font-style-bold`, `font-style-italic`, `font-style-bold-italic`, `font-synthetic-style`, `font-feature`, `font-size`, `font-variation`, `font-variation-bold`, `font-variation-italic`, `font-variation-bold-italic`, `font-codepoint-map`, `clipboard-codepoint-map`, `font-thicken`, `font-thicken-strength`, `font-shaping-break`, `alpha-blending`, `adjust-cell-width`, `adjust-cell-height`, `adjust-font-baseline`, `adjust-underline-position`, `adjust-underline-thickness`, `adjust-strikethrough-position`, `adjust-strikethrough-thickness`, `adjust-overline-position`, `adjust-overline-thickness`, `adjust-cursor-thickness`, `adjust-cursor-height`, `adjust-box-thickness`, `adjust-icon-height`, `grapheme-width-method`, `freetype-load-flags`

### Surface appearance

| Key | Block mode | Expected behaviour | Design |
|---|---|---|---|
| `window-padding-color` | Works as today | “extend” never extends a prompt row, as today; the prompt row at the top isn't extended either. | F08-window |
| `custom-shader` | Works as today | Cursor-reactive shaders follow the on-screen cursor. | F08-window |

**Works as today (19):** `background-image`, `background-image-opacity`, `background-image-position`, `background-image-fit`, `background-image-repeat`, `background-opacity`, `background-opacity-cells`, `background-blur`, `unfocused-split-opacity`, `unfocused-split-fill`, `split-divider-color`, `split-preserve-zoom`, `window-padding-x`, `window-padding-y`, `window-padding-balance`, `window-vsync`, `split-inherit-working-directory`, `window-colorspace`, `custom-shader-animation`

### Theme and colour

| Key | Block mode | Expected behaviour | Design |
|---|---|---|---|
| `background` | Sets the line colour | The rule is mixed from background and foreground. | 03-anatomy |
| `foreground` | Sets the line colour | As background. | 03-anatomy |
| `theme` | Sets the line colour | The rule updates when the theme changes or reloads. | F08-window |

**Works as today (15):** `selection-foreground`, `selection-background`, `minimum-contrast`, `palette-generate`, `palette-harmonious`, `cursor-color`, `cursor-opacity`, `cursor-text`, `search-foreground`, `search-background`, `search-selected-foreground`, `search-selected-background`, `bold-color`, `faint-opacity`, `palette`

### Selection and clipboard

| Key | Block mode | Expected behaviour | Design |
|---|---|---|---|

**Works as today (10):** `selection-clear-on-typing`, `selection-clear-on-copy`, `selection-word-chars`, `clipboard-read`, `clipboard-write`, `clipboard-write-limit-bytes`, `clipboard-trim-trailing-spaces`, `clipboard-paste-protection`, `clipboard-paste-bracketed-safe`, `copy-on-select`

### Cursor

| Key | Block mode | Expected behaviour | Design |
|---|---|---|---|
| `cursor-style` | Works as today | The cursor is always on the right character of the current block. | F01-cursor |
| `cursor-style-blink` | Works as today | As cursor-style. | F01-cursor |
| `cursor-click-to-move` | Works as today | Works on the current prompt. Clicking a rule does nothing. | F01-cursor |

### Mouse and links

| Key | Block mode | Expected behaviour | Design |
|---|---|---|---|
| `mouse-reporting` | Defined | Programs get clicks on their own rows; clicks on history or a rule are not sent and don't select. Shift selects, as today. | F05-links-mouse |
| `mouse-scroll-multiplier` | Works as today | Scrolls history; direction follows the screen. | |
| `link-url` | Works as today | Links work in every block. | F05-links-mouse |
| `link-osc8` | Works as today | As link-url. | F05-links-mouse |
| `link-previews` | Works as today | Banner unchanged. | F05-links-mouse |
| `right-click-action` | Works as today | On a rule: the context menu, without changing the selection. | F05-links-mouse |
| `middle-click-action` | Works as today | As right-click-action. | F05-links-mouse |
| `link` | Works as today | Custom link patterns, as link-url. | F05-links-mouse |

**Works as today (4):** `mouse-hide-while-typing`, `mouse-shift-capture`, `focus-follows-mouse`, `click-repeat-interval`

### Scrolling and scrollback

| Key | Block mode | Expected behaviour | Design |
|---|---|---|---|
| `scroll-to-bottom` | Works as today | Always means “return to the current prompt”. | |
| `scrollback-limit-bytes` | Defined | As scrollback-limit-lines. | |
| `scrollback-limit-lines` | Defined | Oldest blocks disappear from the bottom of history. | |
| `scrollbar` | Defined | Mirrored: thumb at the top while following (spec 9.3). | |

**Works as today (1):** `scrollback-compression`

### Shell, commands and integration

| Key | Block mode | Expected behaviour | Design |
|---|---|---|---|
| `image-storage-limit` | Works as today | Images move with their block. | F06-screens |
| `shell-integration` | Needed | Provides the prompt marks. Without it the terminal is classic. | 04-states |
| `shell-integration-features` | Needed | Keep the default prompt marking on. | 04-states |

**Works as today (19):** `initial-command`, `notify-on-command-finish`, `notify-on-command-finish-action`, `notify-on-command-finish-after`, `wait-after-command`, `abnormal-command-exit-runtime`, `working-directory`, `command-palette-entry`, `osc-color-report-format`, `vt-kam-allowed`, `vt-window-resize-allowed`, `vt-xt-checksum-report`, `vt-xt-checksum-extension`, `enquiry-response`, `command`, `env`, `input`, `language`, `term`

### Windows, tabs and quick terminal

| Key | Block mode | Expected behaviour | Design |
|---|---|---|---|
| `quick-terminal-position` | Works as today | The prompt sits under the edge it slides from. | F08-window |

**Works as today (40):** `x11-instance-name`, `window-inherit-working-directory`, `tab-inherit-working-directory`, `window-inherit-font-size`, `window-decoration`, `window-title-font-family`, `window-subtitle`, `window-theme`, `window-height`, `window-width`, `window-position-x`, `window-position-y`, `window-save-state`, `window-step-resize`, `window-new-tab-position`, `window-show-tab-bar`, `window-titlebar-background`, `window-titlebar-foreground`, `drag-handle`, `resize-overlay`, `resize-overlay-position`, `resize-overlay-duration`, `title-report`, `confirm-close-surface`, `quit-after-last-window-closed`, `quit-after-last-window-closed-delay`, `initial-window`, `undo-timeout`, `quick-terminal-size`, `gtk-quick-terminal-layer`, `gtk-quick-terminal-namespace`, `quick-terminal-screen`, `quick-terminal-animation-duration`, `quick-terminal-autohide`, `quick-terminal-space-behavior`, `quick-terminal-keyboard-interactivity`, `class`, `fullscreen`, `maximize`, `title`

### Keyboard

| Key | Block mode | Expected behaviour | Design |
|---|---|---|---|

**Works as today (2):** `key-remap`, `keybind`

### Config and app

| Key | Block mode | Expected behaviour | Design |
|---|---|---|---|

**Works as today (5):** `config-file`, `config-default-files`, `async-backend`, `auto-update`, `auto-update-channel`

### Notifications and bell

| Key | Block mode | Expected behaviour | Design |
|---|---|---|---|

**Works as today (6):** `bell-features`, `bell-audio-path`, `bell-audio-volume`, `app-notifications`, `desktop-notifications`, `progress-style`

### macOS

| Key | Block mode | Expected behaviour | Design |
|---|---|---|---|

**Works as today (17):** `macos-non-native-fullscreen`, `macos-window-buttons`, `macos-titlebar-style`, `macos-titlebar-proxy-icon`, `macos-dock-drop-behavior`, `macos-option-as-alt`, `macos-window-shadow`, `macos-hidden`, `macos-auto-secure-input`, `macos-secure-input-indication`, `macos-applescript`, `macos-icon`, `macos-custom-icon`, `macos-icon-frame`, `macos-icon-ghost-color`, `macos-icon-screen-color`, `macos-shortcuts`

### GTK / Linux

| Key | Block mode | Expected behaviour | Design |
|---|---|---|---|

**Works as today (15):** `linux-cgroup`, `linux-cgroup-memory-limit`, `linux-cgroup-processes-limit`, `linux-cgroup-hard-fail`, `gtk-opengl-debug`, `gtk-single-instance`, `gtk-titlebar`, `gtk-tabs-location`, `gtk-tabs-inverted`, `gtk-titlebar-hide-when-maximized`, `gtk-toolbar-style`, `gtk-titlebar-style`, `gtk-wide-tabs`, `gtk-horizontal-tab-scroll`, `gtk-custom-css`

## Keybind actions

All 89 keybind actions in Ghostty today. Anything not named in a group must work exactly as today.

### Keys and input

| Action | Block mode | Expected behaviour | Design |
|---|---|---|---|

**Works as today (7):** `ignore`, `unbind`, `csi`, `esc`, `text`, `cursor_key`, `end_key_sequence`

### Screen

| Action | Block mode | Expected behaviour | Design |
|---|---|---|---|
| `reset` | Works as today | Classic until the next prompt. | F06-screens |
| `clear_screen` | Works as today | Only the current block remains. | F06-screens |
| `toggle_mouse_reporting` | Works as today | As mouse-reporting. | F05-links-mouse |

**Works as today (4):** `reset_font_size`, `toggle_readonly`, `reset_window_size`, `toggle_secure_input`

### Selection and clipboard

| Action | Block mode | Expected behaviour | Design |
|---|---|---|---|
| `copy_to_clipboard` | Works as today | A selection is within one block (spec 9.2); copies as today. Never a rule. | |
| `copy_url_to_clipboard` | Works as today | Link under the pointer, in any block. | F05-links-mouse |
| `select_all` | Works as today | Selects the whole history; copies in printed order. Ends a drag across blocks. | |
| `adjust_selection` | Defined | Stops at the block's first or last cell; a rectangle keeps its column (spec 9.2). | |
| `write_scrollback_file` | Works as today | Printed order, no rules. | F06-screens |
| `write_screen_file` | Works as today | Printed order, no rules. | F06-screens |
| `write_selection_file` | Works as today | Same text as copy. | |

**Works as today (3):** `paste_from_clipboard`, `paste_from_selection`, `copy_title_to_clipboard`

### Font

| Action | Block mode | Expected behaviour | Design |
|---|---|---|---|

**Works as today (3):** `increase_font_size`, `decrease_font_size`, `set_font_size`

### Search

| Action | Block mode | Expected behaviour | Design |
|---|---|---|---|
| `search` | Works as today | Highlights every visible match in every block; no match runs across two blocks. | F04-search |
| `search_selection` | Works as today | As search. | F04-search |
| `navigate_search` | Works as today | Match appears at the top of history. | F04-search |
| `start_search` | Defined | Search box opens bottom-right. | F04-search |

**Works as today (1):** `end_search`

### Scrolling and prompts

| Action | Block mode | Expected behaviour | Design |
|---|---|---|---|
| `scroll_to_top` | Defined | Goes to the top of the screen: the current prompt. | |
| `scroll_to_bottom` | Defined | Goes to the bottom of the screen: oldest history. | |
| `scroll_to_selection` | Works as today | Selection appears at the top of history. | |
| `scroll_to_row` | Works as today | Target appears at the top of history. | |
| `scroll_page_up` | Defined | Up the screen, toward the current prompt. | |
| `scroll_page_down` | Defined | Down the screen, into older history. | |
| `scroll_page_fractional` | Defined | As page up / down. | |
| `scroll_page_lines` | Defined | As page up / down. | |
| `jump_to_prompt` | Defined | Next = the block below on screen (older). | |

### Tabs and windows

| Action | Block mode | Expected behaviour | Design |
|---|---|---|---|

**Works as today (35):** `new_window`, `new_tab`, `previous_tab`, `next_tab`, `last_tab`, `goto_tab`, `move_tab`, `move_tab_to_new_window`, `toggle_tab_overview`, `prompt_surface_title`, `prompt_tab_title`, `prompt_window_title`, `set_surface_title`, `set_tab_title`, `set_window_title`, `goto_window`, `set_window_theme`, `close_surface`, `close_tab`, `close_window`, `close_all_windows`, `toggle_maximize`, `toggle_fullscreen`, `toggle_window_decorations`, `toggle_window_float_on_top`, `toggle_quick_terminal`, `toggle_visibility`, `toggle_background_opacity`, `undo`, `redo`, `activate_key_table`, `activate_key_table_once`, `deactivate_key_table`, `deactivate_all_key_tables`, `quit`

### Splits

| Action | Block mode | Expected behaviour | Design |
|---|---|---|---|

**Works as today (5):** `new_split`, `goto_split`, `toggle_split_zoom`, `resize_split`, `equalize_splits`

### App and config

| Action | Block mode | Expected behaviour | Design |
|---|---|---|---|
| `reload_config` | Works as today | Applies a new block-mode immediately. | F08-window |

**Works as today (7):** `inspector`, `show_gtk_inspector`, `show_on_screen_keyboard`, `open_config`, `toggle_command_palette`, `check_for_updates`, `crash`

