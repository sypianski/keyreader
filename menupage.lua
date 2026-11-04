--[[
menupage — keyboard page navigation (./,) for Menu and TouchMenu,
plus an across-the-board polish of the keyboard-shortcut lists:

  * Menu shortcut hint boxes are shrunk to ~60% of the reserved
    square and given a circular border with a smaller font.
  * A menu with `hide_shortcut_letters` (set by kopad on BookList) gets
    the same box without the letter or its white backdrop: the hand
    below keeps its slot, the covers stay clean. `Menu.shortcut_box_manicule`
    tells that plugin this mode is available.
  * MenuItem focus: instead of the upstream barely-visible underline
    swap, we paint a manicule (☞) IN-PLACE of the hint letter inside
    the shortcut box.
  * TouchMenuItem gains an always-visible empty circle on its left
    edge (matching the Menu hint-box size); on focus, the same
    manicule is painted into that circle.
  * ReaderToc collapse / expand Buttons are shrunk from icon_size*2
    width down to icon_size (the original ratio just buys tap-zone
    real-estate, which keyboard users don't need).

Monkey-patches:
  * Menu.getItemShortCutIcon            — eager, factory rewrite
  * Menu.init / TouchMenu.init          — eager: . / , page keys
  * Menu.updateItems / TouchMenu.updateItems — lazy hook for the
    item-class patches (the item classes are local to their files)
  * MenuItem / TouchMenuItem (lazy via getmetatable(item).__index)
  * TouchMenuItem.init                  — prepend the focus circle
  * Button.init                         — shrink ToC arrows

install() is idempotent (per-class flags).
]]

local logger          = require("logger")
local Size            = require("ui/size")
local Font            = require("ui/font")
local Geom            = require("ui/geometry")
local Blitbuffer      = require("ffi/blitbuffer")
local TextWidget      = require("ui/widget/textwidget")
local FrameContainer  = require("ui/widget/container/framecontainer")
local CenterContainer = require("ui/widget/container/centercontainer")
local HorizontalSpan  = require("ui/widget/horizontalspan")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local FocusManager    = require("ui/widget/focusmanager")
local Screen          = require("device").screen

-- Sizing: derive everything from the row's natural reserved square
-- (the caller of getItemShortCutIcon passes the row-height-derived
-- dimen). A tight circle with a small letter sits unobtrusively
-- against the leading edge of the row.
local BOX_RATIO          = 0.45
local SCFONT_SIZE        = 11    -- single-char shortcut
local FFONT_SIZE         = 9     -- multi-char shortcut
-- The focus manicule is painted in the OUTER reserved square (the
-- full row-height square at the row's leading edge), not the small
-- letter circle — so we can size it generously.
local MANICLE_FONT_SIZE  = 28

local MANICLE_CHAR = "\u{261E}"  -- ☞ right-pointing index

-- Marker fields planted on widgets we want to find later. The shortcut
-- "box" tag is on the small inner FrameContainer (cleared so the
-- letter disappears under the manicule); the "slot" tag is on the
-- OUTER CenterContainer whose dimen covers the full reserved square
-- and is where the manicule itself is painted.
local SHORTCUT_BOX_TAG  = "_kr_is_shortcut_box"
local SHORTCUT_SLOT_TAG = "_kr_is_shortcut_slot"
local TOUCH_FOCUS_TAG   = "_kr_is_touch_focus_box"

-- Cached manicule widget — sized once per font height. paintTo will
-- centre it inside the shortcut box's dimen at render time.
local manicle_widget
local function get_manicle()
    if not manicle_widget then
        manicle_widget = TextWidget:new{
            text = MANICLE_CHAR,
            face = Font:getFace("NotoSans-Regular", MANICLE_FONT_SIZE),
        }
    end
    return manicle_widget
end

-- Walk a widget tree to find the first child carrying `tag`. Used by
-- the item-paint hooks to locate the shortcut box reference.
local function find_tagged(node, tag)
    if type(node) ~= "table" then return nil end
    if node[tag] then return node end
    for i = 1, #node do
        local r = find_tagged(node[i], tag)
        if r then return r end
    end
    return nil
end

-- Build the bare shortcut letter. The inner FrameContainer is retained
-- (bordersize/radius zeroed) so the focus paint hook can still find
-- it via the SHORTCUT_BOX_TAG and overdraw with the manicule.
-- `hidden` (a menu's `hide_shortcut_letters`, set by a pad plugin that
-- has no use for the letters) keeps the box but paints neither the
-- letter nor the white backdrop: the manicule still has its slot on
-- focus, a cover in the mosaic is not covered by a white square.
local function build_shortcut_box(outer_dimen, key, hidden)
    if hidden then key = "" end
    local outer_h = outer_dimen.h
    local box_size = math.floor(outer_h * BOX_RATIO)
    local box_dimen = Geom:new{ w = box_size, h = box_size }

    local sc_face
    if key and #key > 1 then
        sc_face = Font:getFace("ffont", FFONT_SIZE)
    else
        sc_face = Font:getFace("scfont", SCFONT_SIZE)
    end

    local frame = FrameContainer:new{
        padding = 0,
        bordersize = 0,
        background = (not hidden) and Blitbuffer.COLOR_WHITE or nil,
        dimen = box_dimen,
        CenterContainer:new{
            dimen = box_dimen,
            TextWidget:new{
                text = key or "",
                face = sc_face,
            },
        },
    }
    frame[SHORTCUT_BOX_TAG] = true

    local slot = CenterContainer:new{
        dimen = outer_dimen,
        frame,
    }
    slot[SHORTCUT_SLOT_TAG] = true
    -- CoverBrowser's ListMenuItem:paintTo reads `.bordersize` on the widget
    -- returned by getItemShortCutIcon to position the icon at the row's
    -- bottom edge (listmenu.lua:748: `target.dimen.h - icon.dimen.h - icon.bordersize`).
    -- Upstream ItemShortCutIcon carries `bordersize = Size.border.default`
    -- as a class field; our CenterContainer wrapper doesn't, and the
    -- arithmetic crashes on nil. Our inner frame paints no border, so 0
    -- is the correct value here.
    slot.bordersize = 0
    return slot
end

-- Build the TouchMenu hint letter. Two TextWidgets: the letter at
-- HINT_FONT_SIZE (subdued, matches item-text face for baseline
-- consistency) and the manicule at MANICLE_FONT_SIZE (big enough to
-- read as a focus indicator). On focus the CenterContainer swaps
-- its single child to the manicule widget; on unfocus, back to the
-- letter. The wrapping FrameContainer has background = WHITE so each
-- paint clears its area before redrawing — that's what stops the
-- ghosting we'd otherwise see when the smaller letter can't cover
-- all of the manicule's pixels (and vice versa).
--
-- The frame's dimen is the per-axis max of both widget sizes, so the
-- row layout doesn't shift when we swap the child.
local HINT_FONT_SIZE = 14
local function build_touch_focus_box(row_h, key)
    local letter_face = Font:getFace("smallinfofont", HINT_FONT_SIZE)
    local manicle_face = Font:getFace("NotoSans-Regular", MANICLE_FONT_SIZE)
    local letter_tw = TextWidget:new{
        text = key or "",
        face = letter_face,
    }
    local manicle_tw = TextWidget:new{
        text = MANICLE_CHAR,
        face = manicle_face,
    }
    local letter_size  = letter_tw:getSize()
    local manicle_size = manicle_tw:getSize()
    local box_w = math.max(letter_size.w, manicle_size.w)
    local box_h = math.max(letter_size.h, manicle_size.h)

    local center = CenterContainer:new{
        dimen = Geom:new{ w = box_w, h = box_h },
        letter_tw,
    }
    local frame = FrameContainer:new{
        padding = 0,
        bordersize = 0,
        background = Blitbuffer.COLOR_WHITE,
        dimen = Geom:new{ w = box_w, h = box_h },
        center,
    }
    frame[TOUCH_FOCUS_TAG]   = true
    frame._kr_letter_widget  = letter_tw
    frame._kr_manicle_widget = manicle_tw
    frame._kr_center         = center
    return frame
end

-- Paint ☞ over a rectangle after clearing it. For MenuItem the
-- visible rectangle is the OUTER reserved square (so the manicule
-- can sit at MANICLE_FONT_SIZE without crowding the small letter
-- circle) — but CenterContainer doesn't update its own dimen on
-- paint, so the slot's `dimen.x/y` are stale. The inner box's
-- FrameContainer does update its dimen, so we reconstruct the outer
-- square: same dimensions as the slot (stored at construction in
-- slot.dimen.w/h) but centred on the inner box's painted position.
-- For TouchMenuItem the box itself IS the visible square, so pass
-- the same widget for both args.
local function paint_manicle_in(box, slot, bb)
    if not box or not box.dimen then return end
    local out_w = (slot and slot.dimen and slot.dimen.w) or box.dimen.w
    local out_h = (slot and slot.dimen and slot.dimen.h) or box.dimen.h
    local out_x = box.dimen.x - math.floor((out_w - box.dimen.w) / 2)
    local out_y = box.dimen.y - math.floor((out_h - box.dimen.h) / 2)
    -- For TouchMenu, box == slot (no outer row-height wrapper) so the
    -- clear rect equals the small circle. The letter inside is drawn
    -- by a TextWidget centred in box_dimen, but font glyph metrics
    -- can extend ascenders/descenders past the nominal dimen and the
    -- circle's border pixels also sit one row inside the rect — both
    -- cases leave a sliver of the letter visible after the clear.
    -- Pad the rect by ~15% of its height in every direction.
    local pad = math.max(2, math.floor(out_h * 0.15))
    bb:paintRect(out_x - pad, out_y - pad,
                 out_w + 2 * pad, out_h + 2 * pad,
                 Blitbuffer.COLOR_WHITE)
    local m = get_manicle()
    local msize = m:getSize()
    local px = out_x + math.floor((out_w - msize.w) / 2)
    local py = out_y + math.floor((out_h - msize.h) / 2)
    m:paintTo(bb, px, py)
end

----------------------------------------------------------------------
-- MenuItem (local to ui/widget/menu.lua) — lazy patch via metatable.
----------------------------------------------------------------------
local menuitem_patched = false

local function patch_menuitem_class(item)
    if menuitem_patched then return end
    local mt = getmetatable(item)
    local cls = mt and mt.__index
    if type(cls) ~= "table" or type(cls.onFocus) ~= "function" then return end
    if type(cls.onUnfocus) ~= "function" then return end

    -- Pin collapse/expand triangles to the leading edge of the text
    -- column regardless of chapter depth. Upstream nests the triangle
    -- inside a HorizontalGroup{ HorizontalSpan(state_indent),
    -- state_button } where state_indent grows with depth, so deeper
    -- chapters get their triangle visually shifted right. We zero out
    -- that leading span on the triangle's row only — text_container
    -- still uses state_width (= state_indent + state_w) for the text
    -- itself, so the chapter title keeps its hierarchical indent.
    local function find_in_tree(node, target)
        if type(node) ~= "table" then return nil end
        for i = 1, #node do
            if node[i] == target then return node, i end
            local p, pi = find_in_tree(node[i], target)
            if p then return p, pi end
        end
        return nil
    end

    local orig_init = cls.init
    cls.init = function(self, ...)
        orig_init(self, ...)
        if not (self.entry and self.entry.state) then return end
        local parent, idx = find_in_tree(self[1], self.entry.state)
        if parent and idx and idx > 1 then
            local prev = parent[idx - 1]
            if type(prev) == "table" and prev.width then
                prev.width = 0
            end
        end
    end

    -- Upstream onFocus sets _underline_container.color = BLACK to draw
    -- a horizontal line under the row. We mark the row as focused for
    -- the paint hook but immediately revert the color so no line shows
    -- — the manicule alone signals focus.
    local orig_focus = cls.onFocus
    cls.onFocus = function(self)
        local r = orig_focus(self)
        if self._underline_container then
            self._underline_container.color = self.line_color or Blitbuffer.COLOR_WHITE
        end
        self._kr_focused = true
        return r
    end

    local orig_unfocus = cls.onUnfocus
    cls.onUnfocus = function(self)
        local r = orig_unfocus(self)
        self._kr_focused = false
        return r
    end

    local orig_paint = cls.paintTo
    cls.paintTo = function(self, bb, x, y)
        orig_paint(self, bb, x, y)
        if not self._kr_focused then return end
        if not self._kr_shortcut_box then
            self._kr_shortcut_box  = find_tagged(self[1], SHORTCUT_BOX_TAG)
            self._kr_shortcut_slot = find_tagged(self[1], SHORTCUT_SLOT_TAG)
        end
        if self._kr_shortcut_box then
            paint_manicle_in(self._kr_shortcut_box, self._kr_shortcut_slot, bb)
        end
    end

    menuitem_patched = true
    logger.info("menupage: MenuItem class patched")
end

----------------------------------------------------------------------
-- TouchMenuItem (local to ui/widget/touchmenu.lua) — lazy patch.
----------------------------------------------------------------------
local touchmenuitem_patched = false

local function patch_touchmenuitem_class(item)
    if touchmenuitem_patched then return end
    local mt = getmetatable(item)
    local cls = mt and mt.__index
    if type(cls) ~= "table" or type(cls.onFocus) ~= "function" then return end
    if type(cls.onUnfocus) ~= "function" then return end

    -- NB: the focus-circle insertion is NOT done from a cls.init
    -- wrapper. It runs once per item from inside TouchMenu.updateItems
    -- (see install() below) so each item can be assigned a sequential
    -- letter (A, B, C…) by its position in self.item_group. Patching
    -- the class init is the natural place but here the index is not
    -- knowable yet (init runs one item at a time without a counter).

    local orig_focus = cls.onFocus
    cls.onFocus = function(self)
        local r = orig_focus(self)
        -- Upstream onFocus sets _underline_container.color = BLACK to
        -- draw a black underline below the row. Revert it to the
        -- inactive colour so no line shows — the manicule alone is
        -- the focus indicator (matching MenuItem behaviour above).
        if self._underline_container then
            self._underline_container.color = self.line_color
                                                or Blitbuffer.COLOR_WHITE
        end
        -- Swap the CenterContainer's child from the letter widget to
        -- the larger manicule widget. The frame's background = WHITE
        -- clears its area on each paint, so the smaller letter's
        -- pixels can't leak through under the manicule's bigger glyph
        -- (and vice versa on unfocus).
        local box = self._kr_focus_box
        if box and box._kr_center and box._kr_manicle_widget then
            box._kr_center[1] = box._kr_manicle_widget
        end
        self._kr_focused = true
        return r
    end

    local orig_unfocus = cls.onUnfocus
    cls.onUnfocus = function(self)
        local r = orig_unfocus(self)
        local box = self._kr_focus_box
        if box and box._kr_center and box._kr_letter_widget then
            box._kr_center[1] = box._kr_letter_widget
        end
        self._kr_focused = false
        return r
    end

    -- paintTo is left unwrapped now that focus and unfocus mutate the
    -- TextWidget directly; the upstream paint chain renders the swapped
    -- glyph on its own.

    touchmenuitem_patched = true
    logger.info("menupage: TouchMenuItem class patched")
end

----------------------------------------------------------------------
-- Install hooks.
----------------------------------------------------------------------
local M = {}
local installed = false

function M.install()
    if installed then return end
    installed = true

    ------------------------------------------------------------------
    -- Menu: . / , page keys + shortcut-icon factory + lazy MenuItem.
    ------------------------------------------------------------------
    local Menu = require("ui/widget/menu")

    -- Alphabetical shortcut letters instead of the upstream QWERTY-
    -- row order. With circular hint boxes there's no visual cue tying
    -- the letter to a keyboard row anyway, so A B C … reads more
    -- naturally and lets the user predict the n-th item's key.
    Menu.item_shortcuts = {
        "A","B","C","D","E","F","G","H","I","J",
        "K","L","M","N","O","P","Q","R","S","T",
        "U","V","W","X","Y","Z",
    }

    -- Replace the factory wholesale. Upstream's ItemShortCutIcon is
    -- local to menu.lua so we can't subclass it; building our own
    -- CenterContainer-wrapped circle keeps the row layout identical
    -- (the outer dimen matches the caller's reserved square).
    Menu.getItemShortCutIcon = function(self, dimen, key, style)
        return build_shortcut_box(dimen, key, self.hide_shortcut_letters)
    end
    -- Contract with kopad's keyhints.lua: this flag says the focus
    -- manicule lives in the shortcut box, so letters can be hidden by
    -- `hide_shortcut_letters` (a field of a Menu class or instance)
    -- without turning the shortcuts off -- which would take the
    -- manicule away with them. Absent flag = a stock KOReader.
    rawset(Menu, "shortcut_box_manicule", true)

    -- Upstream onSelectByShortCut opens the matching row immediately.
    -- We want shortcut keys to be a focus jump only — the user can
    -- then verify the highlight and confirm with Enter (FocusManager
    -- maps Enter → Press → sendTapEventToFocusedWidget). FORCED_FOCUS
    -- ensures the Unfocus/Focus event pair fires even on non-DPad
    -- devices, so the manicule visibly moves.
    -- Walk item_group → set _kr_focused on the MenuItem whose entry
    -- matches `target_entry`, clear it on everyone else, sync
    -- FocusManager.selected to that row, redraw. Deferred via
    -- nextTick so it runs AFTER the Focus/Unfocus cascade that
    -- updateItems → updatePageInfo fires reaches its end (the cascade
    -- always lands FocusManager on row 1 of the visible page).
    local function kr_refocus_on_entry(menu, target_entry)
        if not (target_entry and menu) then return end
        local UIManager = require("ui/uimanager")
        UIManager:nextTick(function()
            if not (menu.item_group and menu.layout and menu.selected) then
                return
            end
            local target_mi
            for _, mi in ipairs(menu.item_group) do
                mi._kr_focused = false
                if mi.entry == target_entry then target_mi = mi end
            end
            if not target_mi then return end
            target_mi._kr_focused = true
            for y = 1, #menu.layout do
                local row = menu.layout[y]
                for x = 1, #row do
                    if row[x] == target_mi then
                        menu.selected.x = x
                        menu.selected.y = y
                        UIManager:setDirty(menu.show_parent or menu, "ui")
                        return
                    end
                end
            end
        end)
    end

    -- Toggle the focused row's collapse state and keep the manicule
    -- on the same chapter afterwards. Upstream's expandToc /
    -- collapseToc end with switchItemTable(-1) → updateItems(1)
    -- which slams focus back to row 1 of the page; kr_refocus_on_entry
    -- nudges it back to where it was.
    local function kr_toggle_focused_state(menu)
        local focused = menu:getFocusItem()
        local entry = focused and focused.entry
        if not (entry and entry.state and type(entry.state.callback) == "function") then
            return false
        end
        entry.state.callback(entry.index or focused.idx)
        kr_refocus_on_entry(menu, entry)
        return true
    end

    -- Shift+Press / Hold / Left|Right should toggle the focused row's
    -- collapse state when it has one. Three paths to cover:
    --
    --   1. FocusManager.key_events.Press matches first ({ "Press" })
    --      → onPress → sendTapEventToFocusedWidget. We check the
    --      Shift modifier and short-circuit.
    --   2. FocusManager.key_events.HoldShift matches first
    --      ({ "Shift", "Press" }) → onHold → sendHoldEventToFocusedWidget
    --      → MenuItem.onHoldSelect → toc_menu.onMenuHold → on SDL
    --      (isTouchDevice=true), shows a popup with the chapter name
    --      instead of toggling. We short-circuit at onHold.
    --   3. Left/Right arrows → onFocusMove({±1, 0}). Single-column
    --      Menus have no horizontal navigation, so we repurpose
    --      these as alt toggles.
    --
    -- pairs() iteration over key_events picks 1 or 2 non-deterministically,
    -- so we cover both entry points.
    local orig_menu_press = Menu.onPress
    Menu.onPress = function(self, args, keyevent)
        if keyevent and keyevent.Shift and kr_toggle_focused_state(self) then
            return true
        end
        if orig_menu_press then
            return orig_menu_press(self, args, keyevent)
        end
        return FocusManager.onPress(self, args, keyevent)
    end

    local orig_menu_hold = Menu.onHold
    Menu.onHold = function(self, ...)
        if kr_toggle_focused_state(self) then return true end
        if orig_menu_hold then
            return orig_menu_hold(self, ...)
        end
        return FocusManager.onHold(self, ...)
    end

    local orig_menu_focus_move = Menu.onFocusMove
    Menu.onFocusMove = function(self, args, ...)
        if args and args[1] and args[1] ~= 0 and args[2] == 0 then
            if kr_toggle_focused_state(self) then return true end
        end
        if orig_menu_focus_move then
            return orig_menu_focus_move(self, args, ...)
        end
        return FocusManager.onFocusMove(self, args, ...)
    end

    Menu.onSelectByShortCut = function(self, _, keyevent)
        if not (self.item_shortcuts and self.item_group and self.layout and keyevent) then
            return true
        end
        local k_target
        for k, v in ipairs(self.item_shortcuts) do
            if k > self.perpage then break end
            if v == keyevent.key then
                k_target = k
                break
            end
        end
        if not k_target then return true end
        local target = self.item_group[k_target]
        if not target then return true end
        for y = 1, #self.layout do
            local row = self.layout[y]
            for x = 1, #row do
                if row[x] == target then
                    self:moveFocusTo(x, y, FocusManager.FORCED_FOCUS)
                    return true
                end
            end
        end
        return true
    end

    local orig_menu_init = Menu.init
    Menu.init = function(self, ...)
        orig_menu_init(self, ...)
        if self.key_events and self.key_events.NextPage then
            table.insert(self.key_events.NextPage, { "." })
        end
        if self.key_events and self.key_events.PrevPage then
            table.insert(self.key_events.PrevPage, { "," })
        end
    end

    local orig_menu_update = Menu.updateItems
    Menu.updateItems = function(self, ...)
        local r = orig_menu_update(self, ...)
        local newly_patched = false
        if not menuitem_patched and self.item_group then
            for _, child in ipairs(self.item_group) do
                if child and child._underline_container and type(child.onFocus) == "function" then
                    patch_menuitem_class(child)
                    newly_patched = true
                    break
                end
            end
        end
        -- updatePageInfo (inside orig) already ran moveFocusTo and
        -- fired Focus on the current row, but if MenuItem hadn't
        -- been patched yet the upstream onFocus ran instead of ours
        -- — so _kr_focused is unset and the initial paint shows no
        -- manicule on the auto-selected row. Mark it ourselves so
        -- the very first frame already carries the indicator. Also
        -- runs on every subsequent updateItems (cheap) to recover
        -- from any future race we haven't anticipated.
        if (newly_patched or menuitem_patched) and self.layout and self.selected then
            local row = self.layout[self.selected.y]
            local focused_item = row and row[self.selected.x]
            if focused_item and focused_item._underline_container then
                focused_item._kr_focused = true
            end
        end
        return r
    end

    ------------------------------------------------------------------
    -- TouchMenu: . / , page keys + lazy TouchMenuItem hook.
    ------------------------------------------------------------------
    local TouchMenu = require("ui/widget/touchmenu")
    local orig_touchmenu_init = TouchMenu.init
    TouchMenu.init = function(self, ...)
        orig_touchmenu_init(self, ...)
        self.key_events = self.key_events or {}
        if self.key_events.NextPage then
            table.insert(self.key_events.NextPage, { "." })
        end
        if self.key_events.PrevPage then
            table.insert(self.key_events.PrevPage, { "," })
        end
        -- Tab / Shift+Tab cycle the top tabs. FocusManager registers
        -- FocusNext/FocusPrevious for these keys only when hasDPad()
        -- is true (focusmanager.lua: populateEventMappings), so on
        -- SDL/Linux Tab arrives at TouchMenu unbound. Register the
        -- key combos directly so onKRTabNext/Prev fires regardless.
        self.key_events.KRTabNext = { { "Tab" } }
        self.key_events.KRTabPrev = { { "Shift", "Tab" } }
        -- Bind every shortcut letter (A–Z) to KRTouchShortCut. We do
        -- this on TouchMenu rather than the keyremap because TouchMenu
        -- sits on top of the window stack while it's open: events
        -- dispatch to it FIRST, so the letter is consumed here before
        -- propagating down to the reader/file-manager active_widgets
        -- where keyremap would otherwise grab it (e.g. A → PrevPage).
        for _, letter in ipairs(Menu.item_shortcuts) do
            self.key_events["KRTouchShortCut_" .. letter] = { { letter } }
        end
    end

    -- Tab / Shift+Tab cycle the top tabs (Search / Settings / Tools /
    -- etc) instead of nudging FocusManager column-by-column. Two
    -- caveats:
    --   * FocusManager only binds Tab → FocusNext when Device:hasDPad()
    --     is true (see populateEventMappings in focusmanager.lua), so
    --     overriding onFocusNext alone misses non-DPad builds. The
    --     keyremap-style binding below registers them unconditionally.
    --   * self:switchMenuTab(N) changes the items but does NOT touch
    --     the bar's visual reverse-video — that lives in
    --     bar:switchToTab(N), which then cascades into the icon
    --     callback (= menu:switchMenuTab). Calling bar:switchToTab is
    --     therefore the right one-stop entry point and avoids the
    --     "menu moves but indicator stays" mismatch.
    local function tab_cycle(self, delta)
        if not (self.bar and self.bar.icon_widgets) then return end
        local n = #self.bar.icon_widgets
        if n < 1 then return end
        local cur = self.cur_tab
        if type(cur) ~= "number" or cur < 1 or cur > n then cur = 1 end
        local nxt = ((cur - 1 + delta) % n) + 1
        -- Guard against malformed tab tables: if the matching entry
        -- isn't there (a downstream fork or partial init can leave a
        -- gap), don't switch — better a silent no-op than a crash on
        -- the next Tab press.
        if not (self.tab_item_table and self.tab_item_table[nxt]) then
            return
        end
        local ok, err = pcall(self.bar.switchToTab, self.bar, nxt)
        if not ok then
            logger.warn("menupage: bar:switchToTab failed:", err)
        end
    end

    TouchMenu.onFocusNext     = function(self) tab_cycle(self,  1); return true end
    TouchMenu.onFocusPrevious = function(self) tab_cycle(self, -1); return true end
    TouchMenu.onKRTabNext     = function(self) tab_cycle(self,  1); return true end
    TouchMenu.onKRTabPrev     = function(self) tab_cycle(self, -1); return true end

    -- Map each letter to a handler that focuses the item at that
    -- position in self.item_group. We don't activate the row (no
    -- moveFocusTo + Press); the user can then press Enter / Press
    -- to open it, or another letter to land somewhere else.
    --
    -- Layout walk note: TouchMenu places each item row as
    -- `self.layout[y] = { [self.cur_tab] = item_tmp }` (touchmenu.lua
    -- ~line 693) — sparsely indexed at the active tab column. That
    -- means `#row` is 0 when cur_tab > 1 and a `for x = 1, #row`
    -- iteration silently skips the row. Use pairs() so the lookup
    -- works on every tab, not just the first.
    local function jump_to_letter(self, letter)
        if not (self.item_group and self.layout) then return false end
        local target_idx
        for k, v in ipairs(Menu.item_shortcuts) do
            if v == letter then target_idx = k; break end
        end
        if not target_idx then return false end
        local seen, target = 0, nil
        for _, child in ipairs(self.item_group) do
            if child and child.item_frame and child.item_frame[1]
                    and child._underline_container then
                seen = seen + 1
                if seen == target_idx then target = child; break end
            end
        end
        if not target then return false end
        for y = 1, #self.layout do
            local row = self.layout[y]
            if type(row) == "table" then
                for x, cell in pairs(row) do
                    if cell == target then
                        self:moveFocusTo(x, y, FocusManager.FORCED_FOCUS)
                        return true
                    end
                end
            end
        end
        return false
    end

    for _, letter in ipairs({
        "A","B","C","D","E","F","G","H","I","J",
        "K","L","M","N","O","P","Q","R","S","T",
        "U","V","W","X","Y","Z",
    }) do
        TouchMenu["onKRTouchShortCut_" .. letter] = function(self)
            jump_to_letter(self, letter)
            return true
        end
    end

    local orig_touchmenu_update = TouchMenu.updateItems
    TouchMenu.updateItems = function(self, ...)
        local r = orig_touchmenu_update(self, ...)
        if not touchmenuitem_patched and self.item_group then
            for _, child in ipairs(self.item_group) do
                if child and child._underline_container and type(child.onFocus) == "function" then
                    patch_touchmenuitem_class(child)
                    break
                end
            end
        end
        -- Insert a lettered focus circle at the head of every
        -- TouchMenuItem's inner HorizontalGroup. Done here, not in
        -- cls.init, so each row gets a sequential letter (A, B, C…)
        -- based on its position in item_group.
        --
        -- resetLayout() drops the HorizontalGroup's cached
        -- _size/_offsets that orig_init populated when it called
        -- `line_width = self.item_frame:getSize().w`. Without that
        -- reset the next paint iterates 3 children but reads
        -- _offsets[3] = nil and crashes at horizontalgroup.lua:51.
        if self.item_group then
            local idx = 0
            for _, child in ipairs(self.item_group) do
                if child and child.item_frame and child.item_frame[1]
                        and child._underline_container
                        and child.dimen and child.dimen.h then
                    idx = idx + 1
                    if not child._kr_focus_box then
                        local letter = Menu.item_shortcuts[idx] or ""
                        local box = build_touch_focus_box(child.dimen.h, letter)
                        -- Gap between hint and the item's checkmark/text.
                        -- Width scales with row height so it grows in
                        -- step with the hint letter.
                        local gap = HorizontalSpan:new{
                            width = math.floor(child.dimen.h * 0.3),
                        }
                        table.insert(child.item_frame[1], 1, box)
                        table.insert(child.item_frame[1], 2, gap)
                        child._kr_focus_box = box
                        child._kr_focus_letter = letter
                        if child.item_frame[1].resetLayout then
                            child.item_frame[1]:resetLayout()
                        end
                    end
                end
            end
        end
        return r
    end

    ------------------------------------------------------------------
    -- Button: shrink ToC collapse/expand arrows.
    ------------------------------------------------------------------
    -- ReaderToc creates these with icon_width/icon_height = icon_size
    -- and a button frame width = icon_size * 2. icon_size itself is
    -- Screen:getHeight() / items_per_page * 2/5 — already chunky on
    -- the Pi's portrait display. Halve both the icon and the frame.
    --
    -- Idempotency: we plant `_kr_shrunk = true` on the prototype after
    -- the first shrink. Cloned `expand_button:new{}` instances inherit
    -- the flag (and the already-halved dimensions) via the metatable,
    -- so the body skips on subsequent inits without re-shrinking.
    -- FrameContainer paint-time hardening: if any frame is tagged
    -- with `_kr_no_decoration`, zero out the visible decoration
    -- fields before the upstream paintTo runs. Other plugins (notably
    -- kotheme) that wrap Button.init AFTER us and set `radius` on the
    -- frame post-orig can't be defeated at init time, but every paint
    -- pass funnels through here.
    local FrameContainer = require("ui/widget/container/framecontainer")
    local orig_frame_paint = FrameContainer.paintTo
    FrameContainer.paintTo = function(self, bb, x, y)
        if self._kr_no_decoration then
            self.background = nil
            self.radius     = nil
            self.bordersize = 0
            self.invert     = nil
        end
        return orig_frame_paint(self, bb, x, y)
    end

    local Button = require("ui/widget/button")
    -- Just the bare triangle: icon at 45% of upstream icon_size, no
    -- padding, no surrounding margin. The button frame's width equals
    -- the icon width — no padded "box" around it.
    --
    -- `no_focus = true` is CRITICAL: ReaderToc embeds these as the
    -- `state` widget on each ToC row. FocusManager fires Focus events
    -- on the MenuItem; MenuItem.handleEvent propagates Focus to its
    -- children. Without no_focus, Button:onFocus is hit first, flips
    -- `frame.invert = true` (painting a BLACK background around the
    -- triangle on every focused parent chapter — that's the "box"),
    -- and returns true — which STOPS the propagation, so MenuItem's
    -- own onFocus never runs and our manicule code never sees a
    -- focused row that has a state button. no_focus fixes both at
    -- once.
    --
    -- Idempotency: we check `self._kr_shrunk` via the regular
    -- metatable lookup (NOT rawget) so cloned `expand_button:new{}`
    -- instances see the prototype's flag and skip re-shrinking.
    local KR_ARROW_RATIO   = 0.45
    local orig_button_init = Button.init
    Button.init = function(self, ...)
        local is_toc_arrow = (self.icon == "control.expand"
                                or self.icon == "control.collapse")
        if is_toc_arrow and self.icon_width and not self._kr_shrunk then
            local s = math.floor(self.icon_width * KR_ARROW_RATIO)
            self.icon_width  = s
            self.icon_height = s
            -- Frame width = 4× icon. With a s/2 leading span the
            -- triangle sits left-of-centre inside the column; the
            -- rest of the 4s width is right-side breathing room
            -- between the triangle and the chapter title. ReaderToc
            -- reads state_w from `expand_button:getSize().w` (= 4s)
            -- and MenuItem's text_container leading span uses state_w,
            -- so the title indents by the full column.
            self.width       = s * 4
            self.padding     = 0
            self.no_focus    = true
            self._kr_shrunk  = true
        end
        local r = orig_button_init(self, ...)
        if is_toc_arrow and self.frame then
            -- Tag the frame so FrameContainer:paintTo (wrapped below)
            -- nukes any decoration before drawing. Setting fields here
            -- isn't enough on its own: when plugin load order puts
            -- KoTheme's Button.init wrapper outside ours, kotheme's
            -- post-orig step assigns `self.frame.radius = 2` AFTER we
            -- null it. The paint-time wrap is the bulletproof shutoff.
            self.frame._kr_no_decoration = true
            self.frame.background        = nil
            self.frame.radius            = nil
            -- Replace the SVG IconWidget with a Unicode triangle. The
            -- bundled control.expand/control.collapse SVGs sit inside
            -- a 16x16 viewBox where the triangle only spans columns
            -- 3..13 — the leading and trailing 19% of the icon area
            -- renders as visible whitespace against the menu, which
            -- the user perceives as a frame around the triangle.
            -- A TextWidget on ▶ / ▼ has the glyph's natural tight
            -- metrics with no padding.
            --
            -- The new label is placed inside a LeftContainer wide
            -- enough (3s) to keep state_w unchanged for text indent,
            -- with a s/2 leading span so the triangle sits slightly
            -- LEFT of centre — leaving more breathing room on the
            -- chapter-title side than on the hint-letter side.
            if self.label_widget and self.label_container then
                local LeftContainer   = require("ui/widget/container/leftcontainer")
                local CenterContainer = require("ui/widget/container/centercontainer")
                local HorizontalGroup = require("ui/widget/horizontalgroup")
                local HorizontalSpan  = require("ui/widget/horizontalspan")
                if self.label_widget.free then self.label_widget:free() end
                local glyph = (self.icon == "control.expand")
                                and "\u{25B6}" or "\u{25BC}"
                local s = self.icon_width
                -- Slightly smaller font (~85% of icon width). The
                -- triangle still reads clearly but no longer competes
                -- with the chapter title for visual weight.
                local font_pt = math.max(5, math.floor(s * 0.85))
                self.label_widget = TextWidget:new{
                    text = glyph,
                    face = Font:getFace("NotoSans-Regular", font_pt),
                }
                local glyph_w = self.label_widget:getSize().w
                -- Wrap the glyph in a fixed-height CenterContainer so
                -- ▶ and ▼ (which have slightly different natural
                -- bounding boxes due to baseline/descent metrics)
                -- both anchor at the same y mid-line. The outer
                -- LeftContainer's vertical centring then drops the
                -- whole pack into the row's vertical centre.
                local centred = CenterContainer:new{
                    dimen = Geom:new{ w = glyph_w, h = s },
                    self.label_widget,
                }
                local new_container = LeftContainer:new{
                    dimen = Geom:new{ w = s * 4, h = s },
                    HorizontalGroup:new{
                        HorizontalSpan:new{ width = math.floor(s * 0.5) },
                        centred,
                    },
                }
                self.label_container = new_container
                self.frame[1] = new_container
            end
        end
        return r
    end

    ------------------------------------------------------------------
    -- ReaderToc: add the Chapter-indicator setting and apply it.
    ------------------------------------------------------------------
    -- Tri-state radio under navi_settings → "Chapter indicator":
    --   * page    (default) — upstream page-number behaviour
    --   * hidden            — no mandatory text, no dot leaders
    --   * time              — chapter reading time via ReaderStatistics
    --
    -- onShowToc is wrapped so changing the mode triggers a rebuild of
    -- self.toc and a post-pass that rewrites each entry's `mandatory`
    -- / `post_text` from a cached original. The Menu is reconstructed
    -- inside the original onShowToc, so we patch the freshly-built
    -- self.toc_menu after orig returns and call updateItems(1, true)
    -- to repaint with the new values before the first frame lands.
    local ReaderToc = require("apps/reader/modules/readertoc")
    local _gettext  = require("gettext")

    -- Upstream's 14-rows-per-page default leaves a lot of empty
    -- vertical real-estate. 18 packs the rows more densely without
    -- shrinking the font. Class-field override only: non-persistent
    -- (gone on uninstall) and an explicit user choice saved in
    -- G_reader_settings ("toc_items_per_page", ToC → items per page)
    -- always wins over the default.
    --
    -- Older keyreader builds also migrated a saved 14 → 18 by writing
    -- directly into G_reader_settings (guarded by a
    -- "_kr_toc_per_page_migrated" flag). That silently and permanently
    -- rewrote a user preference, so the migration is gone; anyone it
    -- touched can restore their value via ToC settings → items per page.
    -- Drop our stale guard flag from the user's settings while at it.
    ReaderToc.toc_items_per_page_default = 18
    G_reader_settings:delSetting("_kr_toc_per_page_migrated")

    -- Default mode is "hidden": dot leaders and page numbers add
    -- visual clutter to the chapter list without earning their keep
    -- for keyboard navigation. Users who want them back can switch
    -- via Navi → Settings → Chapter indicator.
    local function read_mode()
        return G_reader_settings:readSetting("toc_items_mandatory_mode") or "hidden"
    end

    local orig_addToMainMenu = ReaderToc.addToMainMenu
    ReaderToc.addToMainMenu = function(self, menu_items)
        orig_addToMainMenu(self, menu_items)
        local function mk(value, text)
            return {
                text = text,
                radio = true,
                checked_func = function() return read_mode() == value end,
                callback = function()
                    -- Save explicitly (no nil shortcut) so the saved
                    -- value always reflects the picked radio button,
                    -- independent of what the current default is.
                    G_reader_settings:saveSetting("toc_items_mandatory_mode", value)
                    self.toc_menu_items_built = false
                end,
            }
        end
        menu_items.toc_items_mandatory_mode = {
            text = _gettext("Chapter indicator"),
            sub_item_table = {
                mk("page",   _gettext("Page number")),
                mk("hidden", _gettext("Hidden")),
                mk("time",   _gettext("Reading time")),
            },
        }
    end

    -- Insert the new entry into navi_settings right after the existing
    -- Dot-leaders toggle so it sits with the related controls.
    local order = require("ui/elements/reader_menu_order")
    if order.navi_settings then
        local already = false
        for _, k in ipairs(order.navi_settings) do
            if k == "toc_items_mandatory_mode" then already = true; break end
        end
        if not already then
            for i, k in ipairs(order.navi_settings) do
                if k == "toc_items_with_dots" then
                    table.insert(order.navi_settings, i + 1, "toc_items_mandatory_mode")
                    break
                end
            end
        end
    end

    local orig_onShowToc = ReaderToc.onShowToc
    ReaderToc.onShowToc = function(self, ...)
        local mode = read_mode()
        -- Mode change forces a fresh build so v.mandatory / v.post_text
        -- come back from upstream's build step in their unmolested form,
        -- letting our post-pass apply the new mode cleanly.
        if self._kr_last_mode ~= mode then
            self.toc_menu_items_built = false
            self._kr_last_mode = mode
            for _, v in ipairs(self.toc or {}) do
                v._kr_orig_mandatory = nil
                v._kr_orig_post_text = nil
            end
        end
        local r = orig_onShowToc(self, ...)
        for _, v in ipairs(self.toc or {}) do
            if v._kr_orig_mandatory == nil then
                v._kr_orig_mandatory = (v.mandatory == nil) and false or v.mandatory
            end
            if v._kr_orig_post_text == nil then
                v._kr_orig_post_text = (v.post_text == nil) and false or v.post_text
            end
            if mode == "hidden" then
                v.mandatory = nil
                v.post_text = nil
            elseif mode == "time" then
                if self.ui.statistics and type(v.chapter_length) == "number" then
                    local t = self.ui.statistics:getTimeForPages(v.chapter_length)
                    v.mandatory = t or "\u{2014}"  -- em dash if stats not ready
                else
                    v.mandatory = "\u{2014}"
                end
            else
                v.mandatory = (v._kr_orig_mandatory == false) and nil or v._kr_orig_mandatory
                v.post_text = (v._kr_orig_post_text == false) and nil or v._kr_orig_post_text
            end
        end
        if self.toc_menu then
            if mode == "hidden" then
                self.toc_menu.with_dots = false
            else
                self.toc_menu.with_dots = G_reader_settings:nilOrTrue("toc_items_with_dots")
            end
            self.toc_menu:updateItems(1, true)
            -- Initial focus on the chapter being read. Reuses the same
            -- deferred-update helper that toggle-state recovery uses
            -- (see kr_refocus_on_entry above) — it defers via
            -- UIManager:nextTick so we land after the cascade of
            -- Focus/Unfocus events fired during ToC init
            -- (expandParentNode → updateCurrentNode → switchItemTable
            -- → updateItems) has fully settled.
            local cur = self.collapsed_toc and self.collapsed_toc.current
            if cur and cur > 0 then
                kr_refocus_on_entry(self.toc_menu, self.collapsed_toc[cur])
            end
        end
        return r
    end

    ------------------------------------------------------------------
    -- CoverBrowser ListMenuItem — left gutter for shortcut + manicule.
    ------------------------------------------------------------------
    -- CoverMenu replaces Menu.updateItems wholesale (covermenu.lua:33),
    -- so our Menu.updateItems wrapper never runs for the FileManager
    -- list view and ListMenuItem never gets the MenuItem-style manicule
    -- treatment above. ListMenuItem also paints its shortcut letter at
    -- the row's bottom-left corner (listmenu.lua:749, ix=0), where it
    -- overlaps the cover.
    --
    -- Push the cover and the main text column to the right by a gutter
    -- (~0.45× row_h) so the shortcut letter / focus manicule sit in
    -- empty space at the row's leading edge.
    --
    -- We can't just wrap the inner widget in a HorizontalGroup — that
    -- (a) breaks `target.dimen` reads in ListMenuItem:paintTo because
    -- HorizontalGroup doesn't set self.dimen on paint, and (b) breaks
    -- coverbrowser's structural walk `target[1][1][1]` (listmenu.lua
    -- :770) which expects the cover's FrameContainer at a fixed path.
    -- Instead, set `overlap_offset = { gutter_w, 0 }` on every non-
    -- RightContainer child of the OverlapGroup; OverlapGroup's paintTo
    -- (overlapgroup.lua:81) honors that and shifts those children at
    -- paint time without changing the structure. The trailing
    -- RightContainer is left untouched so file-size / progress stay
    -- flush right.
    --
    -- For the bookinfo-not-found path (listmenu.lua:690) the root is a
    -- bare LeftContainer with no OverlapGroup; there we prepend a
    -- leading HorizontalSpan to its inner HG instead.
    local listmenuitem_patched = false
    local OverlapGroupCls   = require("ui/widget/overlapgroup")
    local RightContainerCls = require("ui/widget/container/rightcontainer")
    local LeftContainerCls  = require("ui/widget/container/leftcontainer")
    local function is_instance(w, cls)
        local mt = getmetatable(w)
        return mt and mt.__index == cls
    end

    -- Two-column leading gutter, always the same width regardless of
    -- whether a given row carries a percentage. Covers therefore line
    -- up vertically across rows that have progress and rows that don't.
    --
    --   [0 ............... HINT_GUTTER_W) — hint letter + focus manicule
    --   [HINT_GUTTER_W .. +PCT_COLUMN_W)  — right-aligned "X%" (or empty)
    --   [..PCT_TAIL_GAP)                   — breathing room before cover
    --   [COVER_OFFSET .....)               — cover, title, etc.
    --
    -- The percentage is positioned via an OverlapGroup child carrying
    -- `overlap_offset = { HINT_GUTTER_W, 0 }`; the cover / wmain LC /
    -- everything else gets `overlap_offset = { COVER_OFFSET, 0 }`. The
    -- trailing RightContainer (file size etc.) is dropped — only the
    -- percent_finished value survives, and it lives on the left now.
    local PCT_COLUMN_W = Screen:scaleBySize(48)  -- fits "100%" with margin
    local PCT_TAIL_GAP = Screen:scaleBySize(6)
    local HINT_GUTTER_RATIO = 0.45

    local function build_pct_widget(item)
        if item.is_directory then return nil end
        if not (item.menu and item.menu.getBookInfo and item.filepath) then return nil end
        local ok_bi, book_info = pcall(item.menu.getBookInfo, item.filepath)
        if not ok_bi or type(book_info) ~= "table" then return nil end
        local pct = book_info.percent_finished
        if type(pct) ~= "number" then return nil end
        local pct_text = tostring(math.floor(pct * 100 + 0.5)) .. "%"

        -- Match coverbrowser's body-text scaling (listmenu.lua:139).
        local scale_one = Screen:scaleBySize(1000000) * (1/1000000)
        local font_size = math.floor(14 * item.dimen.h * (1/64) / scale_one)
        if font_size > 18 then font_size = 18 end
        if font_size < 10 then font_size = 10 end

        return TextWidget:new{
            text = pct_text,
            face = Font:getFace("cfont", font_size),
        }
    end

    local function apply_layout(item)
        if not (item._underline_container and item.dimen) then return end
        local vg = item._underline_container[1]
        if not (vg and vg[2]) then return end
        local widget = vg[2]
        if widget._kr_layout_applied then return end

        local hint_w     = math.floor(item.dimen.h * HINT_GUTTER_RATIO)
        local cover_off  = hint_w + PCT_COLUMN_W + PCT_TAIL_GAP

        if is_instance(widget, OverlapGroupCls) then
            -- Drop the original right column (it only carried the
            -- progress/file info, which now live on the left).
            for i = #widget, 1, -1 do
                if is_instance(widget[i], RightContainerCls) then
                    table.remove(widget, i)
                end
            end
            -- Shift everything else right past the hint + pct columns.
            for _, child in ipairs(widget) do
                child.overlap_offset = { cover_off, 0 }
            end
            -- Insert the per-row percentage label in the reserved
            -- pct column. RightContainer right-aligns its child within
            -- PCT_COLUMN_W and vertically centres it on row_h, so all
            -- "5%", "20%", "100%" labels right-align flush against the
            -- pre-cover gap.
            local pct_widget = build_pct_widget(item)
            if pct_widget then
                local pct_rc = RightContainerCls:new{
                    dimen = Geom:new{ w = PCT_COLUMN_W, h = item.dimen.h },
                    pct_widget,
                }
                pct_rc.overlap_offset = { hint_w, 0 }
                table.insert(widget, pct_rc)
            end
            widget._size    = nil
            widget._offsets = nil
        elseif is_instance(widget, LeftContainerCls) then
            -- Bookinfo-not-found path: bare LeftContainer{ HG{Span,text} }.
            -- No cover yet, so just shift the text via a leading span.
            local hg = widget[1]
            if hg and type(hg) == "table" then
                table.insert(hg, 1, HorizontalSpan:new{ width = cover_off })
                if hg.resetLayout then hg:resetLayout() end
            end
        end

        widget._kr_layout_applied = true
    end

    local function patch_listmenuitem_class(item)
        if listmenuitem_patched then return end
        local mt = getmetatable(item)
        local cls = mt and mt.__index
        if type(cls) ~= "table" or type(cls.update) ~= "function" then return end
        local orig_update = cls.update
        cls.update = function(self, ...)
            local r = orig_update(self, ...)
            apply_layout(self)
            -- Suppress the dogear "been opened" mark coverbrowser
            -- paints in the bottom-right corner (listmenu.lua:753
            -- gates on self.do_hint_opened). The progress percentage
            -- on the left already encodes the same information without
            -- the visual noise.
            self.do_hint_opened = false
            -- Vertically centre the alphabet hint letter on the row,
            -- on the SAME mid-line as the percentage label so the two
            -- columns read as one row.
            --
            -- Coverbrowser bottom-aligns the slot at
            --   iy = target.dimen.h - icon.dimen.h - icon.bordersize
            -- where `target` is the inner OverlapGroup whose dimen.h
            -- is item_h - 2*underline_h (listmenu.lua:134). The pct
            -- RightContainer that we inject into that OverlapGroup
            -- also uses that same inner height. To put the letter on
            -- the inner-group's mid-line, the slot must report the
            -- same dimen.h — using the full item_h would push the
            -- letter slightly above the pct by 2*underline_h pixels.
            if self.shortcut_icon and self.shortcut_icon.dimen and self.dimen then
                local inner_h = self.dimen.h - 2 * (self.underline_h or 0)
                self.shortcut_icon.dimen.h = inner_h
            end
            return r
        end

        -- Suppress the black focus underline: it competes with the
        -- gutter-area focus indicator. Same trick as the MenuItem patch
        -- above — leave the upstream onFocus to run, then reset the
        -- color it just flipped to black back to white. Mark focus
        -- state on the item itself so paintTo knows when to draw the
        -- manicule.
        if type(cls.onFocus) == "function" and type(cls.onUnfocus) == "function" then
            local orig_focus = cls.onFocus
            cls.onFocus = function(self)
                local r = orig_focus(self)
                if self._underline_container then
                    self._underline_container.color =
                        self.line_color or Blitbuffer.COLOR_WHITE
                end
                self._kr_focused = true
                return r
            end
            local orig_unfocus = cls.onUnfocus
            cls.onUnfocus = function(self)
                local r = orig_unfocus(self)
                self._kr_focused = false
                return r
            end
        end

        -- Take full control of the leading gutter at paint time:
        --   * Temporarily detach `self.shortcut_icon` so coverbrowser
        --     skips its bottom-aligned hint-letter paint
        --     (listmenu.lua:739-750). We re-paint it ourselves at the
        --     same vertical mid-line the pct RightContainer uses, so
        --     the alphabet letter and the percentage label sit on the
        --     same y across columns.
        --   * On focused rows, skip the letter paint entirely and draw
        --     ☞ centred in the hint gutter instead.
        if type(cls.paintTo) == "function" then
            local orig_paint = cls.paintTo
            cls.paintTo = function(self, bb, x, y)
                local saved_icon = self.shortcut_icon
                self.shortcut_icon = nil
                orig_paint(self, bb, x, y)
                self.shortcut_icon = saved_icon

                if not (self.dimen and self.dimen.h) then return end
                local row_h    = self.dimen.h
                local ul_h     = self.underline_h or 0
                local gutter_w = math.floor(row_h * 0.45)

                -- Brute-force wipe of the bottom-right dogear area:
                -- coverbrowser still paints `corner_mark` when
                -- `self.do_hint_opened` and `self.been_opened` are
                -- truthy (listmenu.lua:753). Setting `do_hint_opened`
                -- false from update() doesn't always stick (the menu
                -- mixes ListMenu over its own state), so wipe the
                -- bottom-right slot unconditionally — there's nothing
                -- left to display in that area after we moved the
                -- percentage to the left.
                local wipe_corner = math.floor(row_h / 5) + Screen:scaleBySize(4)
                local row_w = self.width or self.dimen.w
                bb:paintRect(
                    x + row_w - wipe_corner,
                    y + row_h - wipe_corner,
                    wipe_corner, wipe_corner,
                    Blitbuffer.COLOR_WHITE)

                if self._kr_focused then
                    -- No letter on focused rows — just the manicule.
                    local m     = get_manicle()
                    local msize = m:getSize()
                    local mx = x + math.floor((gutter_w - msize.w) / 2)
                    local my = y + math.floor((row_h - msize.h) / 2)
                    m:paintTo(bb, mx, my)
                elseif saved_icon then
                    -- Same vertical-centring math the pct column uses:
                    -- the OverlapGroup that hosts the pct RightContainer
                    -- is painted at y + underline_h, and the RC centres
                    -- its content at y + ul + (row_h - content_h)/2.
                    local size = saved_icon:getSize()
                    local sy = y + ul_h + math.floor((row_h - size.h) / 2)
                    saved_icon:paintTo(bb, x, sy)
                end
            end
        end

        listmenuitem_patched = true
        logger.info("menupage: ListMenuItem class patched")
    end

    -- NOTE (removed behaviour): older keyreader builds silently flipped
    -- CoverBrowser's persistent `hide_file_info` setting (BookInfoManager)
    -- to strip the "epub · 5.2 MB" line from each row. That was a pure
    -- cosmetic-preference write into another plugin's settings that
    -- survived keyreader's uninstall, so it is gone — menupage's own row
    -- layout below does not depend on it. Installs it already touched can
    -- restore the line via the file browser menu → CoverBrowser →
    -- "Show file properties" (which toggles hide_file_info back off).
    local ok_listmenu, ListMenuMod = pcall(require, "listmenu")
    if ok_listmenu and type(ListMenuMod) == "table"
            and type(ListMenuMod._updateItemsBuildUI) == "function" then
        -- Replace the dark-gray 1-px LineWidget separator (listmenu.lua
        -- :908) with a taller transparent spacer to give the rows
        -- breathing room. Compensate by trimming item_height inside
        -- _recalculateDimen so the total (N items + (N+1) spacers)
        -- still fits available_height.
        --
        -- Upstream item_height = floor(available/N) - Size.line.thin
        -- (listmenu.lua:873). The amount we have to shave off each item
        -- so the budget rebalances is:
        --   ((N + 1) * (ROW_GAP - Size.line.thin)) / N
        local ROW_GAP = Screen:scaleBySize(8)

        if type(ListMenuMod._recalculateDimen) == "function" then
            local orig_recalc = ListMenuMod._recalculateDimen
            ListMenuMod._recalculateDimen = function(self, ...)
                local r = orig_recalc(self, ...)
                if self.item_height and self.perpage and self.perpage > 0 then
                    local extra = ROW_GAP - Size.line.thin
                    if extra > 0 then
                        local trim = math.floor((self.perpage + 1) * extra / self.perpage)
                        self.item_height = math.max(1, self.item_height - trim)
                        if self.item_dimen then
                            self.item_dimen.h = self.item_height
                        end
                    end
                end
                return r
            end
        end

        local orig_build = ListMenuMod._updateItemsBuildUI
        ListMenuMod._updateItemsBuildUI = function(self, ...)
            local r = orig_build(self, ...)
            if not listmenuitem_patched and self.item_group then
                for _, child in ipairs(self.item_group) do
                    if child and child._underline_container and child.update then
                        patch_listmenuitem_class(child)
                        break
                    end
                end
            end
            -- Items in this first batch were already built before our
            -- class patch took effect; apply the layout to them too.
            -- Subsequent updates() will re-apply via the wrapped update.
            if self.item_group then
                for _, child in ipairs(self.item_group) do
                    apply_layout(child)
                end
                -- Convert the shared LineWidget separator (a single
                -- instance reused N+1 times in item_group) into a
                -- transparent vertical spacer. Mutating once is enough
                -- because every separator slot points at the same
                -- object.
                for _, child in ipairs(self.item_group) do
                    if child and child.background == Blitbuffer.COLOR_DARK_GRAY
                            and child.dimen and child.dimen.h
                                    and child.dimen.h <= Size.line.thin * 2 then
                        child.background = Blitbuffer.COLOR_WHITE
                        child.dimen.h = ROW_GAP
                        break
                    end
                end
            end
            return r
        end
    end

    logger.info("menupage: install() ran")
end

return M
