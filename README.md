<div align="center">
  <h1>Keyreader</h1>
  <p>Shortcuts, a command palette and selection from the keyboard.</p>
  <p>by <a href="https://sypian.ski/">Jakub Sypiański</a> · License: AGPL-3.0</p>
  <p>Version 0.1 · updated 24 July 2026</p>

  [![License: AGPL-3.0](https://img.shields.io/badge/License-AGPL--3.0-blue.svg)](LICENSE)
  ![Platform](https://img.shields.io/badge/platform-KOReader-brightgreen)
</div>

> **Part of the KOReader family.** Related apps:
> [Rosetta](https://github.com/sypianski/rosetta.koplugin), a translation under the book text;
> [Hairline](https://github.com/sypianski/hairline.koplugin), a thin progress bar at the bottom edge;
> [KoTheme](https://github.com/sypianski/kotheme.koplugin), rounded corners and thinner borders;
> and others.

A [KOReader](https://github.com/koreader/koreader) plugin that turns an external physical keyboard into a first-class input device. Five things in one plugin:

| Feature | Default key | What it does |
|---|---|---|
| **Key remap** | (always on) | Vim/Colemak-ish global shortcuts for paging, ToC, search, bookmarks, dictionary, AI assistant, book info, etc. |
| **Command palette** | **O** | Fuzzy-search over the entire upper menu — every action one keystroke away |
| **Word search** | **D** | Fuzzy picker over visible page words → dictionary lookup |
| **Visel** | **Space** | Vim-style visual sentence/word selection on EPUB, with highlight / copy / dictionary / AI |
| **Menupage** | (always on) | `.`/`,` page-turn keys inside KOReader menus + a focus manicule on the active row |

KOReader's UI is touch-first. On a desktop, laptop, or any device with a wired/Bluetooth keyboard, that means lifting your hands off the keys to mouse-click or tap menus. Keyreader makes the keyboard the primary interface — everything reachable through paging keys, fuzzy search, and visual selection without leaving the home row.

## Install

Copy the files of this repository into a folder named `keyreader.koplugin/` (the name must end in `.koplugin`) inside KOReader's `plugins/` directory:

| Platform | Path |
|---|---|
| Linux (native) | `~/.config/koreader/plugins/` |
| Linux (Flatpak) | `~/.var/app/rocks.koreader.KOReader/config/koreader/plugins/` |
| Kobo / Kindle / PocketBook | `koreader/plugins/` on the device |
| Android | `koreader/plugins/` in KOReader's storage folder |

Restart KOReader.

## What it does

The plugin has five parts: key remap, command palette, word search, Visel and Menupage. The key bindings are below.

### Global (reader + file manager)

| Key | Action | | Key | Action |
|---|---|---|---|---|
| **T** / **A** | next / prev page (left hand) | | **.** / **,** | next / prev page (right hand) |
| **L** | Table of Contents | | **K** | File Manager |
| **E** | AI assistant | | **J** | Book info |
| **M** | Book map | | **U** | Bookmark list |
| **B** | Toggle bookmark | | **S** | Toggle footer mode |
| **P** | Back to previous link | | **H** | Reading history |
| **+** / **-** | Font size up / down | | **O** | Command palette |
| **D** | Word search | | **Space** | Visel — visual selection |

The built-in **H** crosshair selector (`StartHighlightIndicator`) is permanently disabled at load time.

### Visel (after pressing Space)

| Key | Action |
|---|---|
| **Space** | open / close visel overlay |
| **F** | page-wide flash search (type to filter, pick by number) |
| **→** / **←** | move selection |
| **Shift+→** / **Shift+←** | extend / trim selection |
| **W** | toggle word mode (within selected sentence) |
| **X** | dictionary lookup |
| **Q** | AI assistant |
| **V** | Vortuyo / Vortpaf vocabulary lookup |
| **Y** | copy to clipboard |
| **G** | highlight |
| **Shift+G** | highlight + note |
| **Esc** | cancel |

## Technical notes

### How it works

Five sub-controllers in one plugin entry, each independently install-able:

- **keyremap** — `InputContainer` registered in `ui.active_widgets` so global shortcuts reach the reader even when sub-menus are on top
- **palette** — fuzzy `Menu` over the recursively walked upper-menu tree
- **wordsearch** — fuzzy `Menu` over `paginmapo.collect_words(doc, screen_h)` results
- **visel** — `controller.lua` (input) + `overlay.lua` (paint) + `shape.lua` (rect helpers); shapes its highlight boxes from CRengine xpointers via `paginmapo`
- **menupage** — runtime patches `Menu` / `TouchMenu` / `MenuItem` / `TouchMenuItem` to add `.`/`,` paging and a `☞` focus manicule with a thicker underline on the active row (a menu class can set `hide_shortcut_letters` to keep the box and the hand but drop the letter -- kopad does that in the file browser)

### Integrations with other plugins

Keyreader cooperates with sibling plugins through `pluginaro` (`pluginaro.lua`, vendored here), a small opt-in registry. Every integration is **off by default** and switched on in keyreader's menu under *Extensions*; if the other plugin is missing, nothing changes.

- **[kopad](https://github.com/sypianski/kopad.koplugin)** (gamepad) — "visel: Steer also with gamepad (kopad)". While the visel overlay is open, kopad's D-pad / L-stick move the selection, the bumpers extend / trim it and **B** closes it. Visel exposes the same actions as its keys; kopad decides which button does what.
- **[marjenoti](https://github.com/sypianski/marjenoti.koplugin)** (margin notes) — "visel: Skok do notatek marjenoti". In visel's sentence picking mode **N** jumps to the next margin note on the page instead of adding a note.

Only one overlay (visel, hilite, or kopad's selection) owns the screen at a time; the others stand down until it closes. The contracts and rules for adding an integration are in [`CLAUDE.md`](CLAUDE.md).

### Bundled `paginmapo.lua`

This plugin vendors `paginmapo.lua` (Ido for "page-map") — a 411-line CRengine helper that extracts visible words with screen positions and xpointer anchors. It is also used by the sibling plugins kopad, marjenoti, and the assistant. Each ships its own copy so they remain runtime-independent.

If you maintain a fork or copy and edit `paginmapo.lua` here, keep it identical to the upstream copies in those plugins.

### Compatibility

Tested with KOReader 2026.03 on desktop Linux with a US-Colemak external keyboard. Most bindings are layout-agnostic (`.`, `,`, Space, arrows); the letter bindings (T, A, L, K, …) presume Colemak — remap inside `keyremap.lua` for QWERTY.

## How this was made

Keyreader was written largely by Claude, working from my specifications and
under my direction ("vibe coding"). I reviewed and tested the results, but
the code has not had an independent audit. Treat it as you would any young
project and report what you find.

## Feedback

Keyreader is a young project. If something breaks, behaves oddly or is missing, tell me:

<!-- feedback-form: https://sypian.ski/uwagi/?app=keyreader -->
- [Open an issue on GitHub](https://github.com/sypianski/keyreader.koplugin/issues/new). Bug reports, ideas and questions are all fine there; include your KOReader version, your keyboard layout and the version of Keyreader (0.1).
- Or email jakub.sypianski@gmail.com.

## Support

Keyreader is free. If it is useful to you, you can [buy me a coffee on Ko-fi](https://ko-fi.com/sypianski).

## License and credits

Keyreader is licensed under the GNU Affero General Public License v3.0 (AGPL-3.0), see [LICENSE](LICENSE).

Keyreader matches KOReader's license. It vendors `paginmapo.lua`, a CRengine word-extraction helper that is shared with the sibling plugins (see Technical notes).

---

<p align="center">Keyreader · <a href="https://sypian.ski/">Jakub Sypiański</a> · AGPL-3.0</p>
