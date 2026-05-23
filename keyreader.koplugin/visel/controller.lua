--[[
All key handling lives here in Visel (which is in active_widgets and reliably
receives keys).  The overlay widget is display-only — no key_events, no
handleEvent override, not added to active_widgets.

Keys (sentence mode):
  V                    open / close overlay
  F                    page-wide flash search (standalone, works without V)
  → / ←               move whole selection forward / backward (wraps at ends)
  Shift+→ / Shift+←   extend / trim selection (min one sentence)
  Tab / Shift+Tab      move whole selection forward / backward (same as arrows)
  ↑ / ↓               first sentence of prev / next paragraph
  J / K               extend / trim (same as Shift+→/←)
  X                    dictionary lookup
  Q                    send selection to AI assistant
  Y                    copy to clipboard
  G                    highlight selection
  Shift+G              highlight + add note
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
        ViselOpen      = { { "V" } },
        ViselSpace     = { { " " } },
        ViselPageFlash = { { "F" } },
        ViselNote      = { { "Shift", "G" } },
        ViselExtend    = { { "Shift", "Right" } },
        ViselTrim      = { { "Shift", "Left" } },
        ViselMoveNext  = { { "Tab" }, { "Right" } },
        ViselMovePrev  = { { "Shift", "Tab" }, { "Left" } },
        ViselParaNext  = { { "Down" } },
        ViselParaPrev  = { { "Up" } },
        ViselConfirm   = { { "Return" }, { "Enter" } },
        ViselEsc       = { { "Esc" } },
        ViselBack      = { { "Back" } },
        ViselWord      = { { "W" } },
    }
    for d = 0, 9 do
        self.key_events["ViselDigit" .. d] = { { tostring(d) } }
    end
    -- All letters except V, W, F are handled contextually:
    -- page flash → prefix search all words; word mode → prefix search sentence;
    -- sentence mode → letter-specific action or no-op.
    for ci = 0, 25 do
        local ch = string.char(65 + ci)
        if ch ~= "V" and ch ~= "W" and ch ~= "F" then
            self.key_events["ViselFlash_" .. ch] = { { ch } }
        end
    end
    -- Insert at front so Visel gets keys before the reader's global handlers.
    if self.ui and self.ui.active_widgets then
        table.insert(self.ui.active_widgets, 1, self)
    end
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
    if self.ui._kokb_overlay then return true end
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
    self.ui._kokb_overlay = "visel"
    UIManager:show(ov)
    UIManager:setDirty("all", "ui")
    return true
end

function Visel:onViselSpace()
    if self.active_overlay then
        self:_close_overlay()
        return true
    end
    if self.ui._kokb_overlay then return false end
    return self:onViselOpen()
end

function Visel:_close_overlay()
    if self.active_overlay then
        UIManager:close(self.active_overlay)
        self.active_overlay = nil
        self.ui._kokb_overlay = nil
        UIManager:setDirty(self.ui, "ui")
    end
end

----------------------------------------------------------------------
-- Navigation
----------------------------------------------------------------------

function Visel:onViselExtend()
    if not self.active_overlay then return false end
    self.active_overlay:_nav(1)
    return true
end

function Visel:onViselTrim()
    if not self.active_overlay then return false end
    self.active_overlay:_nav(-1)
    return true
end

-- ←→ and Tab: switch focus between sentences and highlights.
function Visel:onViselMoveNext()
    if not self.active_overlay then return false end
    local ov = self.active_overlay
    if ov.word_mode then return ov:_word_move(1) or true end
    -- Switch to the other side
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
    if ov.word_mode then return ov:_word_move(-1) or true end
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
    if (ov.word_mode or ov.page_flash) and ov.flash_buf ~= "" then
        ov:_flash_clear()
        ov:_refresh()
        return true
    end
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
    if not self.active_overlay then return false end
    self.active_overlay:_toggle_word_mode()
    return true
end

function Visel:onViselPageFlash()
    if self.active_overlay then
        local ov = self.active_overlay
        if ov.page_flash then
            ov:_flash_char_page("f")
            return true
        end
        if ov.word_mode then
            ov:_flash_char("f")
            return true
        end
        -- Sentence mode: F is a label when using letter labels
        if ov.label_style == "letters" then
            local idx = ov:_label_index("f")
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
    -- No overlay → open directly in page-flash mode
    if self.ui._kokb_overlay then return true end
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
    UIManager:show(ov)
    UIManager:setDirty("all", "ui")
    return true
end

function Visel:onViselDict()
    if not self.active_overlay then return false end
    if self.active_overlay.state ~= "picking" then return false end
    self.active_overlay:_do_dict()
    self:_close_overlay()
    return true
end

function Visel:onViselAI()
    if not self.active_overlay then return false end
    if self.active_overlay.state ~= "picking" then return false end
    self.active_overlay:_do_ai()
    self:_close_overlay()
    return true
end

function Visel:onViselYank()
    if not self.active_overlay then return false end
    if self.active_overlay.state ~= "picking" then return false end
    self.active_overlay:_do_yank()
    self:_close_overlay()
    return true
end

function Visel:onViselHighlight()
    if not self.active_overlay then return false end
    if self.active_overlay.state ~= "picking" then return false end
    self.active_overlay:_do_highlight()
    self:_close_overlay()
    return true
end

function Visel:onViselNote()
    if not self.active_overlay then return false end
    if self.active_overlay.state ~= "picking" then return false end
    self.active_overlay:_do_highlight_note()
    self:_close_overlay()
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
-- Flash letter handlers (all A-Z except V/W, context-aware)
-- Word mode  → flash prefix search
-- Sentence mode → letter-specific action for J/K/X/Q/Y/G; no-op otherwise
----------------------------------------------------------------------

do
    -- Actions that fire in sentence and word mode (never trigger flash).
    -- Skipped during page_flash (no selection to act on).
    local always_actions = {
        X = "onViselDict",
        Q = "onViselAI",
        Y = "onViselYank",
        G = "onViselHighlight",
    }
    local sent_only_actions = {
        J = "onViselExtend",
        K = "onViselTrim",
    }
    for ci = 0, 25 do
        local ch    = string.char(65 + ci)
        local lower = ch:lower()
        if ch ~= "V" and ch ~= "W" and ch ~= "F" then
            Visel["onViselFlash_" .. ch] = function(self)
                if not self.active_overlay then return false end
                if self.active_overlay.page_flash then
                    self.active_overlay:_flash_char_page(lower)
                    return true
                end
                local always = always_actions[ch]
                if always then return self[always](self) end
                if self.active_overlay.word_mode then
                    self.active_overlay:_flash_char(lower)
                    return true
                end
                local ov = self.active_overlay
                -- When a highlight is focused, N/D act on it.
                if ov.hl_cur > 0 then
                    if ch == "N" then ov:_do_hl_note(self); return true end
                    if ch == "D" then ov:_do_hl_delete(self); return true end
                end
                -- Letter-label jump: select sentence and set focus.
                if ov.label_style == "letters" then
                    local idx = ov:_label_index(lower)
                    if idx then
                        ov:_focus_sent(idx); ov:_refresh()
                        return true
                    end
                end
                local sent = sent_only_actions[ch]
                if sent then return self[sent](self) end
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
                    text = _("Visual select sentence  [V]"),
                    callback = function() self:onViselOpen() end,
                },
                {
                    text = _("Page flash  [F]"),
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
                            and _("Label order: Colemak (arstneio…)")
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
