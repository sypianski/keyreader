# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

A [KOReader](https://github.com/koreader/koreader) plugin (`keyreader`) that makes an external physical keyboard a first-class input device. Pure Lua, no build step, no dependencies beyond KOReader's own runtime (`require`s like `ui/widget/container/inputcontainer`, `ffi/blitbuffer`, `logger` resolve against the host app, not this repo).

The umbrella plugin bundles **five independent sub-controllers** under one Settings entry:

| Sub-controller | File(s) | Role |
|---|---|---|
| keyremap | `keyremap.lua` | Colemak global shortcuts (paging, ToC, search, AI, …) |
| palette | `palette.lua` | Fuzzy command palette over the whole upper menu (key **O**) |
| wordsearch | `wordsearch.lua` | Fuzzy picker over visible page words → dictionary (key **D**) |
| visel | `visel/controller.lua` + `visel/overlay.lua` + `visel/shape.lua` | Vim-style visual sentence/word selection on EPUB (key **Space**) |
| hilite | `hilite.lua` | Keyboard-driven picker over saved highlights (key **Z**) |
| menupage | `menupage.lua` | `.`/`,` paging inside KOReader menus + focus manicule |

`main.lua` is the entry point; `_meta.lua` is the plugin manifest KOReader reads.

## No build / test / lint

There is intentionally **no** build system, test suite, `.luacheckrc`, or CI. Changes are verified by running them inside KOReader. To test a change:

1. Copy (or symlink) the repo contents into a folder named `keyreader.koplugin/` inside KOReader's `plugins/` directory. The repo root maps directly to the plugin folder — root-level `.lua` files and `visel/` are the plugin payload.
   - Linux native: `~/.config/koreader/plugins/keyreader.koplugin/`
   - Linux Flatpak: `~/.var/app/rocks.koreader.KOReader/config/koreader/plugins/keyreader.koplugin/`
2. Restart KOReader.
3. Watch `crash.log` / `stdout` — the code logs through KOReader's `logger` (`logger.warn`, `logger.dbg`).

Reference platform: KOReader 2026.03 on desktop Linux with a US-Colemak keyboard.

## Architecture — the two load-time mechanisms

Understanding almost any change requires knowing how these sub-controllers actually reach key events, because KOReader's input dispatch fights them in two ways.

**1. `active_widgets` registration.** Each sub-controller (`KeyRemap`, `Visel`, `Hilite`, `WordSearch`, `Palette`) is an `InputContainer` that appends itself to `self.ui.active_widgets` in its `init`/`new`. This is what lets its `key_events` fire even when sub-dialogs/menus sit on top of the reader. `main.lua:Keyreader:init` instantiates them (each wrapped in `pcall`/`safe_require` so one crash doesn't sink the rest). Visel, hilite and wordsearch are **reader-only** — instantiated only when `self.ui.rolling` exists (CRengine rolling documents), skipped in FileManager and PDF.

**2. Monkey-patching, because `active_widgets` isn't enough.** UIManager calls `top_widget:handleEvent()` *before* iterating `active_widgets`. So any binding registered directly on a reader module can't be suppressed or overridden from a widget — it must be edited on the module's own `key_events` table at load time. Instances of this pattern (know them before touching input behavior):
- `main.lua` nils `self.ui.highlight.key_events.StartHighlightIndicator` to kill the built-in **H** crosshair selector.
- `main.lua` strips default **Space** → next-page bindings out of `ui.rolling`/`ui.paging` `key_events` so Space can drive visel.
- `main.lua:onReaderReady` replaces `view:drawXPointerSavedHighlight` to render saved highlights as normalized spans matching visel's temporary-selection style (mirrors upstream `readerview.lua`; **update this if KOReader changes that function**).
- `main.lua:onDictButtonsReady` re-binds Tab/Shift+Tab on the dict popup's `button_table` (deferred a tick, because `DictButtonsReady` fires before `button_table` exists) so Tab cycles dictionaries.
- `menupage.lua:install()` (idempotent, per-class flags) patches `Menu`, `TouchMenu`, `MenuItem`, `TouchMenuItem`, `Button` for `.`/`,` paging and the focus manicule.

**Input-guard convention:** handlers no-op (return `false`) when a text input is focused, so keystrokes flow through to editors/search bars. See `keyremap.lua:input_is_active` / `has_focused_input` — it walks the top window-stack widget looking for `focused == true` and a `charlist` buffer.

**Menu aggregation:** sub-controllers expose entries via `getMenuItems()`; `main.lua:addToMainMenu` collects them into one "Keyreader" menu under Tools.

## `paginmapo.lua` — the CRengine text extractor

`paginmapo.lua` (`WordSource`, "page-map" in Ido) is the shared engine behind visel and wordsearch. It walks a CRengine document via `doc:getNextVisibleWordStart/End`, `getTextFromXPointers`, `getScreenBoxesFromPositions` to produce visible words with screen boxes + xpointer anchors, then groups them into sentences. The hard part is **sentence-boundary detection** (`is_sent_boundary`): `!?` and paragraph breaks always split; a period splits only when followed by whitespace *and* an uppercase next word (so `M.I.T.`, `Dr.`, `e.g.` don't split); plus structural breaks on xpointer block-ancestor change or `DocFragment` change. Lots of explicit UTF-8 byte handling for Unicode quotes/dashes.

**This file is vendored.** Identical copies live in the sibling plugins kopad, marjenoti, and the assistant, so each stays runtime-independent. If you edit `paginmapo.lua` here, keep it byte-identical to the upstream copies — do not let it drift.

## Coordination with the plugin family (pluginaro)

keyreader is the **host** of the family's integrations. Sibling repos: `kopad` (gamepad),
`marjenoti`, `textolimiti`, `kotheme`, `frontespico`; each is its own GitHub repo and carries
the same rules in its own `CLAUDE.md`.

| Extension | Provider | Direction | Where here |
|---|---|---|---|
| `visel.ext.kopad.gamepad_select` | kopad | visel `provide`s `is_active()`, `move(dir)`, `extend(dir)`, `close()`; kopad calls them from gamepad events | `visel/controller.lua` (`Pluginaro.provide`, in `init`) |
| `visel.ext.marjenoti.note_jump` | marjenoti | marjenoti's registration carries `get_targets({ui, doc})` → array of xpointers; visel reads it on **N** in picking mode | `Visel:_note_jump` |

Overlay claims (`ui._kokb_overlay`): `visel` and `hilite`; kopad claims `kopad`. Open an overlay
only after `Pluginaro.overlay_active(self.ui)` is false, claim on open, release on close.
The toggles live in the Keyreader menu → *Extensions* (`build_ext_menu`, visel rows prefixed `visel: `).

Rules (the pad side is spelled out in kopad's `CLAUDE.md`):

1. **No plugin `require`s another.** Contact goes through `pluginaro` and the overlay claim only.
2. **Opt-in and absence-tolerant.** `default_enabled = false`; a registration or `provide` without a
   counterpart must be harmless, and a missing/failed method must leave today's behaviour untouched.
3. **The pad contract is public.** `is_active` / `move` / `extend` / `close` and their arguments are
   called by kopad; do not rename them or change their meaning. Add capabilities as *new optional
   methods*; kopad routes to them in a separate commit. Keep them mapped onto the same handlers the
   keyboard path uses (`onViselMovePrev`, `onViselTrim`, `onViselEsc`, …) so RTL / word-mode / word-walk
   branching stays in one place.
4. **visel stays button-agnostic.** Name provided methods after actions (`move`, `extend`), never after
   pad buttons — which button does what is kopad's business (`padmap`), not visel's.
5. **Contract changes touch both repos** — name the other repo's commit in each commit message.
6. `pluginaro.lua`, `paginmapo.lua`, `llm.lua` are vendored: edit the canonical copy in
   `koreader-konfig` `lib/` and run `bin/sync-*.fish`, never the local file.

Working copies: develop in `~/utensili/koreader/keyreader`; `~/modi/koreader/koplugins/keyreader.koplugin`
is a submodule checkout of the same repo used for deployment — pull there after pushing, do not commit there.

## Conventions

- **Colemak assumption:** letter bindings (`T A L K E J M U P H S B` …) presume a US-Colemak layout; layout-agnostic keys (`.` `,` Space, arrows) are the exception. QWERTY remap happens in `keyremap.lua:BINDINGS`. Adding/changing a global shortcut = edit that table (handlers are generated from it via `make_handler`).
- **Fail-soft loading:** new sub-controllers should load through `safe_require` / `safe_new` and register in `active_widgets` themselves, matching the existing five.
- **Visel split:** all key handling lives in `visel/controller.lua` (it's in `active_widgets`); `visel/overlay.lua` is display-only (paints, no `key_events`, not in `active_widgets`). Keep that separation. Shared box-shaping math is in `visel/shape.lua` and is reused by the saved-highlight monkey-patch so temporary and permanent highlights look identical.

## License

AGPL-3.0 (matches KOReader).
