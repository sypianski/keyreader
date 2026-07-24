--[[
All key handling lives here in Visel (which is in active_widgets and reliably
receives keys).  The overlay widget is display-only — no key_events, no
handleEvent override, not added to active_widgets.

Keys (sentence mode, Colemak — left hand fast, right hand for two-hand actions):
  Space                open / close overlay
  I                    page-wide flash search (standalone, works without Space)
  → / ←               move whole selection forward / backward (wraps at ends)
  Shift+→ / Shift+←   extend / trim selection (min one sentence)
  Tab / Shift+Tab      move whole selection forward / backward (same as arrows)
  ↑ / ↓               first sentence of prev / next paragraph
  F                    highlight selection                 (left hand)
  C                    copy to clipboard                   (left hand)
  T                    extend selection (= Shift+Right)    (left hand, mirrors page-next)
  A                    trim selection   (= Shift+Left)     (left hand, mirrors page-prev)
  D                    dictionary lookup                   (left hand)
  X                    delete focused saved highlight      (left hand)
  E                    send selection to AI assistant      (right hand)
  Y                    copy to clipboard                   (right hand alt)
  N                    add note to highlight / selection   (right hand)
  V                    Vortuyo lookup (save word + Polish translation to margin)
  W                    enter word mode (single sentence selected only)
  Return / Esc / Back  close overlay

Keys (word mode — entered with W):
  → / ←               move whole word selection forward / backward (wraps)
  Shift+→ / Shift+←   extend / trim word selection
  Tab / Shift+Tab      move whole word selection forward / backward
  ↑ / ↓               first word of prev / next sentence
  W                    exit word mode (back to sentence)
]]

local DataStorage    = require("datastorage")
local InfoMessage    = require("ui/widget/infomessage")
local InputContainer = require("ui/widget/container/inputcontainer")
local LuaSettings    = require("luasettings")
local UIManager      = require("ui/uimanager")
local logger         = require("logger")
local _              = require("gettext")

local Pluginaro    = require("pluginaro")
local ViselOverlay = require("visel.overlay")

local Visel = InputContainer:extend{
    name           = "keyreader_visel",
    active_overlay = nil,
}

function Visel:init()
    self.active_overlay = nil
    self.settings    = LuaSettings:open(DataStorage:getSettingsDir() .. "/keyreader.lua")
    self.label_style = self.settings:readSetting("label_style", "letters")
    self.label_order = self.settings:readSetting("label_order", "colemak")
    self.key_events = {
        ViselSpace     = { { " " } },
        ViselPageFlash = { { "I" } },
        ViselExtend    = { { "Shift", "Right" } },
        ViselTrim      = { { "Shift", "Left" } },
        ViselMoveNext  = { { "Tab" }, { "Right" } },
        ViselMovePrev  = { { "Shift", "Tab" }, { "Left" } },
        ViselParaNext  = { { "Down" } },
        ViselParaPrev  = { { "Up" } },
        ViselConfirm   = { { "Return" }, { "Enter" }, { "Press" } },
        ViselEsc       = { { "Esc" } },
        ViselBack      = { { "Back" }, { "Backspace" } },
        ViselWord      = { { "W" } },
    }
    for d = 0, 9 do
        self.key_events["ViselDigit" .. d] = { { tostring(d) } }
    end
    -- All letters except W, I are handled contextually:
    -- page flash → prefix search all words; word mode → prefix search sentence;
    -- sentence mode → letter-specific action or no-op.
    for ci = 0, 25 do
        local ch = string.char(65 + ci)
        if ch ~= "W" and ch ~= "I" then
            self.key_events["ViselFlash_" .. ch] = { { ch } }
        end
    end
    -- Insert at front so Visel gets keys before the reader's global handlers.
    if self.ui and self.ui.active_widgets then
        table.insert(self.ui.active_widgets, 1, self)
    end
    -- Integration A (pluginaro): expose visel's selection controls so kopad
    -- can steer the overlay with the gamepad, gated by the opt-in toggle
    -- `visel.ext.kopad.gamepad_select` (call_provided checks it per event).
    -- Providing without kopad installed is harmless — nobody ever calls.
    -- The mapped handlers are the exact same ones the keyboard paths use,
    -- so RTL / word-mode / word-walk branching comes for free.
    Pluginaro.provide("visel", "kopad", "gamepad_select", {
        is_active = function()
            return self.active_overlay ~= nil
        end,
        move = function(dir)                     -- d-pad / L-stick ←→
            if not self.active_overlay then return false end
            if dir and dir < 0 then return self:onViselMovePrev() end
            return self:onViselMoveNext()
        end,
        extend = function(dir)                   -- RB extend / LB trim
            if not self.active_overlay then return false end
            if dir and dir < 0 then return self:onViselTrim() end
            return self:onViselExtend()
        end,
        close = function()                       -- B
            if not self.active_overlay then return false end
            return self:onViselEsc()
        end,
    })
end

----------------------------------------------------------------------
-- Open / close
----------------------------------------------------------------------

function Visel:onViselOpen()
    if self.active_overlay then
        local ov = self.active_overlay
        if ov.label_style == "letters" and not ov.word_mode and not ov.page_flash then
            local idx = ov:_label_index("v")
            if idx then
                ov.head = idx; ov.tail = idx
                ov:_sync(); ov:_refresh()
                return true
            end
        end
        self:_close_overlay()
        return true
    end
    if Pluginaro.overlay_active(self.ui) then return true end
    if not self.ui or not self.ui.document then return true end
    if not self.ui.rolling then
        UIManager:show(InfoMessage:new{ text = _("Visel requires an EPUB.") })
        return true
    end
    local ok, ov = pcall(ViselOverlay.new, ViselOverlay, {
        doc         = self.ui.document,
        ui          = self.ui,
        mode        = "sent",
        controller  = self,
        label_style = self.label_style,
        label_order = self.label_order,
    })
    if not ok then
        logger.warn("visel: overlay init failed:", ov)
        UIManager:show(InfoMessage:new{
            text = _("Visel error: ") .. tostring(ov)
        })
        return true
    end
    self.active_overlay = ov
    Pluginaro.claim_overlay(self.ui, "visel")
    UIManager:show(ov)
    UIManager:setDirty("all", "ui")
    return true
end

function Visel:onViselSpace()
    if self.active_overlay then
        self:_close_overlay()
        return true
    end
    -- Opening guard only: stand down when a modal (Menu/dialog) or a text
    -- input owns the keyboard, so Space doesn't pop the overlay over a menu.
    -- (The overlay's own in-visel keys are untouched — they only fire while
    -- the overlay is top-of-stack.)
    if Pluginaro.is_modal_active() or Pluginaro.input_is_active() then return false end
    if Pluginaro.overlay_active(self.ui) then return false end
    return self:onViselOpen()
end

function Visel:_close_overlay()
    if self.active_overlay then
        if self.active_overlay._will_dismiss then
            self.active_overlay:_will_dismiss()
        end
        UIManager:close(self.active_overlay)
        self.active_overlay = nil
        -- Owner-checked release: never drops a claim held by another
        -- family overlay (hilite / kopad).
        Pluginaro.release_overlay(self.ui, "visel")
        UIManager:setDirty(self.ui, "ui")
    end
end

----------------------------------------------------------------------
-- Navigation
----------------------------------------------------------------------

function Visel:onViselExtend()
    if not self.active_overlay then return false end
    if self.active_overlay.word_walk then return true end
    self.active_overlay:_nav(self.active_overlay.is_rtl and -1 or 1)
    return true
end

function Visel:onViselTrim()
    if not self.active_overlay then return false end
    if self.active_overlay.word_walk then return true end
    self.active_overlay:_nav(self.active_overlay.is_rtl and 1 or -1)
    return true
end

-- ←→ and Tab: switch focus between sentences and highlights.
function Visel:onViselMoveNext()
    if not self.active_overlay then return false end
    local ov = self.active_overlay
    if ov.word_walk then return ov:_ww_move(1) or true end
    if ov.word_mode then return ov:_word_move(ov.is_rtl and -1 or 1) or true end
    if ov.focus == "sent" and #ov.hl_items > 0 then
        ov:_focus_hl(1); ov:_refresh()
    elseif ov.focus == "hl" then
        ov:_focus_sent(); ov:_refresh()
    elseif ov.focus == "none" then
        ov:_focus_sent(); ov:_refresh()
    end
    return true
end

function Visel:onViselMovePrev()
    if not self.active_overlay then return false end
    local ov = self.active_overlay
    if ov.word_walk then return ov:_ww_move(-1) or true end
    if ov.word_mode then return ov:_word_move(ov.is_rtl and 1 or -1) or true end
    if ov.focus == "sent" and #ov.hl_items > 0 then
        ov:_focus_hl(#ov.hl_items); ov:_refresh()
    elseif ov.focus == "hl" then
        ov:_focus_sent(); ov:_refresh()
    elseif ov.focus == "none" then
        if #ov.hl_items > 0 then
            ov:_focus_hl(1); ov:_refresh()
        else
            ov:_focus_sent(); ov:_refresh()
        end
    end
    return true
end

-- ↑↓: move within the focused side.
function Visel:onViselParaNext()
    if not self.active_overlay then return false end
    local ov = self.active_overlay
    if ov.word_walk then return ov:_ww_line(1) or true end
    if ov.word_mode then return ov:_word_line(1) or true end
    if ov.focus == "sent" then
        ov:_nav_para(1)
    elseif ov.focus == "hl" then
        local n = ov.hl_cur + 1
        if n > #ov.hl_items then n = 1 end
        ov:_focus_hl(n); ov:_refresh()
    else
        ov:_focus_sent(); ov:_refresh()
    end
    return true
end

function Visel:onViselParaPrev()
    if not self.active_overlay then return false end
    local ov = self.active_overlay
    if ov.word_walk then return ov:_ww_line(-1) or true end
    if ov.word_mode then return ov:_word_line(-1) or true end
    if ov.focus == "sent" then
        ov:_nav_para(-1)
    elseif ov.focus == "hl" then
        local n = ov.hl_cur - 1
        if n < 1 then n = #ov.hl_items end
        ov:_focus_hl(n); ov:_refresh()
    else
        ov:_focus_sent(); ov:_refresh()
    end
    return true
end

function Visel:onViselConfirm()
    if not self.active_overlay then return false end
    local ov = self.active_overlay
    if ov.hl_cur > 0 then
        ov:_do_hl_view()
        return true
    end
    return self:onViselEsc()
end

function Visel:onViselEsc()
    if not self.active_overlay then return false end
    local ov = self.active_overlay
    -- Escape = cancel: discard any in-flight / committed Vortuyo lookup so
    -- escaping out of the flash panel leaves no trace.
    if ov._cancel_vortuyo then ov:_cancel_vortuyo() end
    self:_close_overlay()
    return true
end

function Visel:onViselBack()
    if not self.active_overlay then return false end
    local ov = self.active_overlay
    if ov.page_flash and ov.flash_buf ~= "" then
        ov:_flash_back_page()
        return true
    end
    if ov.word_mode and ov.flash_buf ~= "" then
        ov:_flash_back()
        return true
    end
    return self:onViselEsc()
end

----------------------------------------------------------------------
-- Actions
----------------------------------------------------------------------

function Visel:onViselWord()
    if not self.active_overlay then
        -- Opening from reader context (no overlay yet) → same modal/input
        -- guard as Space. Once the overlay is up, W is an in-visel key and
        -- is handled by the branches below without a guard.
        if Pluginaro.is_modal_active() or Pluginaro.input_is_active() then return false end
        if Pluginaro.overlay_active(self.ui) then return true end
        if not self.ui or not self.ui.document then return true end
        if not self.ui.rolling then
            UIManager:show(InfoMessage:new{ text = _("Visel requires an EPUB.") })
            return true
        end
        local ok, ov = pcall(ViselOverlay.new, ViselOverlay, {
            doc         = self.ui.document,
            ui          = self.ui,
            mode        = "sent",
            controller  = self,
            word_walk   = true,
            label_style = self.label_style,
            label_order = self.label_order,
        })
        if not ok then
            logger.warn("visel: overlay init failed:", ov)
            UIManager:show(InfoMessage:new{ text = _("Visel error: ") .. tostring(ov) })
            return true
        end
        self.active_overlay = ov
        Pluginaro.claim_overlay(self.ui, "visel")
        UIManager:show(ov)
        UIManager:setDirty("all", "ui")
        return true
    end
    local ov = self.active_overlay
    -- Page flash: W is a flash-filter letter like any other (mirrors the
    -- I-key path in onViselPageFlash). Without this it falls through to
    -- _toggle_word_mode while page_flash is still true → broken state.
    if ov.page_flash then
        ov:_flash_char_page("w")
        return true
    end
    -- Post-resolve grace: absorb W if it continues the resolved word, same
    -- pattern as the always_actions keys below.
    if ov._flash_grace then
        local nx = ov._flash_grace_len + 1
        if ov._flash_grace:sub(nx, nx) == "w" then
            ov._flash_grace_len = nx
            return true
        end
        ov._flash_grace = nil
        ov._flash_grace_len = nil
    end
    if ov.word_walk then return true end
    ov:_toggle_word_mode()
    return true
end

function Visel:onViselPageFlash()
    if self.active_overlay then
        local ov = self.active_overlay
        if ov.page_flash then
            ov:_flash_char_page("i")
            return true
        end
        if ov.word_mode then
            ov:_flash_char("i")
            return true
        end
        -- Sentence mode: I is a label when using letter labels
        if ov.label_style == "letters" then
            local idx = ov:_label_index("i")
            if idx then
                ov.head = idx; ov.tail = idx
                ov:_sync(); ov:_refresh()
                return true
            end
        end
        -- Enter page flash
        ov.page_flash = true
        ov.lo = nil; ov.hi = nil
        ov:_refresh()
        return true
    end
    -- No overlay → open directly in page-flash mode. Opening guard, same
    -- as Space / W: don't pop visel over a modal or into a focused input.
    if Pluginaro.is_modal_active() or Pluginaro.input_is_active() then return false end
    if Pluginaro.overlay_active(self.ui) then return true end
    if not self.ui or not self.ui.document then return true end
    if not self.ui.rolling then
        UIManager:show(InfoMessage:new{ text = _("Visel requires an EPUB.") })
        return true
    end
    local ok, ov = pcall(ViselOverlay.new, ViselOverlay, {
        doc         = self.ui.document,
        ui          = self.ui,
        mode        = "sent",
        controller  = self,
        page_flash  = true,
        label_style = self.label_style,
        label_order = self.label_order,
    })
    if not ok then
        logger.warn("visel: overlay init failed:", ov)
        UIManager:show(InfoMessage:new{
            text = _("Visel error: ") .. tostring(ov)
        })
        return true
    end
    self.active_overlay = ov
    -- Claim like every other open path: without it the page-flash overlay
    -- was invisible to guards (kopad gamepad kept firing, hilite could
    -- open a second overlay on top).
    Pluginaro.claim_overlay(self.ui, "visel")
    UIManager:show(ov)
    UIManager:setDirty("all", "ui")
    return true
end

function Visel:onViselDict()
    if not self.active_overlay then return false end
    if self.active_overlay.state ~= "picking" then return false end
    self.active_overlay:_do_dict()
    if not self.active_overlay.word_walk then self:_close_overlay() end
    return true
end

function Visel:onViselAI()
    if not self.active_overlay then return false end
    if self.active_overlay.state ~= "picking" then return false end
    self.active_overlay:_do_ai()
    if not self.active_overlay.word_walk then self:_close_overlay() end
    return true
end

function Visel:onViselVortuyo()
    if not self.active_overlay then return false end
    if self.active_overlay.state ~= "picking" then return false end
    local ov = self.active_overlay
    ov:_do_vortuyo()
    -- Word/flash mode keeps the overlay open: the definition lands on the
    -- second hint line and the user dismisses with Space/Enter/Esc, which
    -- releases the margin gloss (see overlay._will_dismiss).
    local shows_definition = (ov.word_mode or ov.page_flash) and not ov.word_walk
    if not ov.word_walk and not shows_definition then self:_close_overlay() end
    return true
end

function Visel:onViselYank()
    if not self.active_overlay then return false end
    if self.active_overlay.state ~= "picking" then return false end
    self.active_overlay:_do_yank()
    if not self.active_overlay.word_walk then self:_close_overlay() end
    return true
end

function Visel:onViselHighlight()
    if not self.active_overlay then return false end
    if self.active_overlay.state ~= "picking" then return false end
    self.active_overlay:_do_highlight()
    if not self.active_overlay.word_walk then self:_close_overlay() end
    return true
end

function Visel:onViselNote()
    if not self.active_overlay then return false end
    if self.active_overlay.state ~= "picking" then return false end
    self.active_overlay:_do_highlight_note()
    if not self.active_overlay.word_walk then self:_close_overlay() end
    return true
end

----------------------------------------------------------------------
-- Integration C (pluginaro): jump to marjenoti margin notes (key N)
--
-- Reverse data direction vs Integration A: here the HOST (visel) owns the
-- key event and the PROVIDER (marjenoti) owns the data. The registration
-- itself carries the implementation — marjenoti stores `get_targets` in
-- its register() opts and we read it lazily from the registry, so no
-- provide/call_provided round-trip is needed.
--
-- Gating: toggle `visel.ext.marjenoti.note_jump` ON + registration present
-- + overlay in "picking" sentence mode. When active, N is repurposed: it
-- SHADOWS the default sentence-mode add-note action (a page without note
-- targets makes N a quiet no-op, not add-note). Toggle OFF or marjenoti
-- absent → returns false and N keeps its historical add-note meaning.
----------------------------------------------------------------------

function Visel:_note_jump()
    if not Pluginaro.is_enabled("visel", "marjenoti", "note_jump") then
        return false
    end
    local reg
    for _, e in ipairs(Pluginaro.list_for("visel")) do
        if e.provider == "marjenoti" and e.id == "note_jump" then
            reg = e; break
        end
    end
    if not reg or type(reg.get_targets) ~= "function" then return false end
    local ov = self.active_overlay
    if not ov or ov.state ~= "picking" then return false end
    if not ov.items or #ov.items == 0 then return true end
    local doc = self.ui and self.ui.document
    if not doc or not doc.compareXPointers then return true end

    local ok, targets = pcall(reg.get_targets, { ui = self.ui, doc = doc })
    if not ok or type(targets) ~= "table" or #targets == 0 then
        -- Toggle is ON: consume N even when there is nothing to jump to.
        return true
    end

    -- compareXPointers sign convention is not relied upon: calibrate it
    -- against two positions whose document order we already know
    -- (paginmapo returns sentences in reading order). After calibration
    -- cmp(a, b) > 0 ⇔ a precedes b, 0 ⇔ equal, < 0 ⇔ a follows b.
    local dir = 1
    if #ov.items >= 2 then
        local okc, c = pcall(doc.compareXPointers, doc,
                             ov.items[1].xp0, ov.items[#ov.items].xp0)
        if okc and type(c) == "number" and c < 0 then dir = -1 end
    end
    local function cmp(a, b)
        local okc, c = pcall(doc.compareXPointers, doc, a, b)
        if not okc or type(c) ~= "number" then return nil end
        return c * dir
    end

    -- Map each target xp to a sentence index: the first sentence whose end
    -- is at-or-after the target. That is the containing sentence for
    -- targets starting on this page, and the first visible sentence for
    -- highlights spilling over from the previous page.
    local seen, sent_idxs = {}, {}
    for _, xp in ipairs(targets) do
        for si, sent in ipairs(ov.items) do
            local c1 = cmp(xp, sent.xp1)
            if c1 and c1 >= 0 then
                if not seen[si] then
                    seen[si] = true
                    sent_idxs[#sent_idxs + 1] = si
                end
                break
            end
        end
    end
    if #sent_idxs == 0 then return true end
    table.sort(sent_idxs)

    -- Next target after the current selection; wrap-around to the first.
    local cur = 0
    if ov.focus == "sent" and ov.head > 0 then
        cur = math.max(ov.head, ov.tail)
    end
    local nxt
    for _, si in ipairs(sent_idxs) do
        if si > cur then nxt = si; break end
    end
    nxt = nxt or sent_idxs[1]
    ov:_focus_sent(nxt)
    ov:_refresh()
    return true
end

----------------------------------------------------------------------
-- Digit jump (generated handlers for 0-9)
----------------------------------------------------------------------

do
    for d = 0, 9 do
        local digit = tostring(d)
        Visel["onViselDigit" .. d] = function(self)
            if not self.active_overlay then return false end
            self.active_overlay:_num_input(digit)
            return true
        end
    end
end

----------------------------------------------------------------------
-- Flash letter handlers (all A-Z except W/I, context-aware)
-- Word mode  → flash prefix search
-- Sentence mode → letter-specific action for F/D/E/C/Y/N/V/T/A/X;
--                 no-op otherwise (label-jump if labels are letters)
----------------------------------------------------------------------

do
    -- Actions that fire in sentence and word mode (never trigger flash).
    -- Skipped during page_flash (no selection to act on).
    local always_actions = {
        F = "onViselHighlight",
        D = "onViselDict",
        E = "onViselAI",
        C = "onViselYank",
        Y = "onViselYank",
        V = "onViselVortuyo",
    }
    -- N and R both mean "add note" — context-aware (hl note vs selection note),
    -- handled inline below so the dispatch can branch on hl_cur.
    for ci = 0, 25 do
        local ch    = string.char(65 + ci)
        local lower = ch:lower()
        if ch ~= "W" and ch ~= "I" then
            Visel["onViselFlash_" .. ch] = function(self)
                if not self.active_overlay then return false end
                if self.active_overlay.page_flash then
                    self.active_overlay:_flash_char_page(lower)
                    return true
                end
                local always = always_actions[ch]
                if always then
                    -- After page-flash auto-resolve, _flash_grace absorbs
                    -- continuation letters of the resolved word.  Action
                    -- letters (D/V/F/E/C/Y) must respect grace too — else
                    -- typing past the resolve point fires an action mid-word
                    -- (e.g. "padded" → D triggers dict popup).
                    local ov = self.active_overlay
                    if ov._flash_grace then
                        local nx = ov._flash_grace_len + 1
                        if ov._flash_grace:sub(nx, nx) == lower then
                            ov._flash_grace_len = nx
                            return true
                        end
                        ov._flash_grace = nil
                        ov._flash_grace_len = nil
                    end
                    return self[always](self)
                end
                -- X on a single-word selection (word_walk, or word_mode with
                -- head==tail) that maps to a known Vortuyo form → delete its
                -- margin gloss.  Falls through otherwise (flash typing in
                -- word_mode, no-op in word_walk, hl-delete in sentence mode).
                if ch == "X" then
                    local ov = self.active_overlay
                    if ov.word_walk
                            or (ov.word_mode and ov.word_head == ov.word_tail
                                and (ov.flash_buf == nil or ov.flash_buf == "")) then
                        local vortuyo = self.ui and self.ui.vortpaf
                        if vortuyo and vortuyo.getGlossForWord and ov._selected_word_text then
                            local sw = ov:_selected_word_text()
                            if sw and vortuyo:getGlossForWord(sw) then
                                ov:_do_vortuyo_delete()
                                return true
                            end
                        end
                    end
                end
                if self.active_overlay.word_walk then return true end
                if self.active_overlay.word_mode then
                    self.active_overlay:_flash_char(lower)
                    return true
                end
                local ov = self.active_overlay
                -- T/A: extend / trim selection (mirrors page-turn direction).
                if ch == "T" then return self:onViselExtend() end
                if ch == "A" then return self:onViselTrim() end
                -- N: note on focused highlight, or highlight+note on selection.
                -- With the pluginaro toggle `visel.ext.marjenoti.note_jump`
                -- ON, N instead jumps to the next marjenoti-annotated
                -- sentence on the page (shadows add-note — see _note_jump).
                if ch == "N" then
                    if self:_note_jump() then return true end
                    if ov.hl_cur > 0 then
                        ov:_do_hl_note(self); return true
                    end
                    return self:onViselNote()
                end
                -- X: delete focused highlight.
                if ov.hl_cur > 0 and ch == "X" then
                    ov:_do_hl_delete(self); return true
                end
                -- Letter-label jump: select sentence and set focus.
                if ov.label_style == "letters" then
                    local idx = ov:_label_index(lower)
                    if idx then
                        ov:_focus_sent(idx); ov:_refresh()
                        return true
                    end
                end
                return true
            end
        end
    end
end

----------------------------------------------------------------------
-- Menu
----------------------------------------------------------------------

function Visel:onFlushSettings()
    self.settings:flush()
end

function Visel:getMenuItems()
    return {
        {
            text = _("Visel"),
            sub_item_table = {
                {
                    text = _("Visual select sentence  [Space]"),
                    callback = function() self:onViselOpen() end,
                },
                {
                    text = _("Page flash  [I]"),
                    callback = function() self:onViselPageFlash() end,
                    separator = true,
                },
                {
                    text_func = function()
                        return self.label_style == "letters"
                            and _("Sentence labels: letters")
                            or  _("Sentence labels: numbers")
                    end,
                    keep_menu_open = true,
                    callback = function()
                        self.label_style = self.label_style == "letters" and "numbers" or "letters"
                        self.settings:saveSetting("label_style", self.label_style)
                        self.settings:flush()
                    end,
                },
                {
                    text_func = function()
                        return self.label_order == "colemak"
                            and _("Label order: Colemak (rsqpgz…)")
                            or  _("Label order: QWERTY (asdfjkl…)")
                    end,
                    keep_menu_open = true,
                    enabled_func = function()
                        return self.label_style == "letters"
                    end,
                    callback = function()
                        self.label_order = self.label_order == "colemak" and "qwerty" or "colemak"
                        self.settings:saveSetting("label_order", self.label_order)
                        self.settings:flush()
                    end,
                },
            },
        },
    }
end

return Visel
