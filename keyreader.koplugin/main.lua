--[[
Keyreader — physical-keyboard kit for KOReader.

Bundles four sub-controllers under one plugin:
  • keyremap   — Vim-ish global shortcuts (M=menu, .=next, ,=prev, …)
  • palette    — fuzzy command palette over the upper menu (P)
  • wordsearch — fuzzy picker over visible screen words (Shift+D)
  • visel      — vim-style visual sentence/word selection on EPUB (Shift+V)

On load, the plugin also permanently disables the built-in crosshair text
selector (H / StartHighlightIndicator in ReaderHighlight) — it conflicts with
physical-keyboard workflows and cannot be suppressed via active_widgets alone.

Each sub-controller is its own InputContainer instance: it self-registers in
self.ui.active_widgets so it receives key events even when sub-dialogs sit on
top of the reader, and it owns its own key_events table. We instantiate them
here so the user only has one entry in Settings → Plugin management.
]]

local WidgetContainer = require("ui/widget/container/widgetcontainer")
local UIManager       = require("ui/uimanager")
local logger          = require("logger")
local _               = require("gettext")

local Keyreader = WidgetContainer:extend{
    name        = "keyreader",
    is_doc_only = false,
}

local function safe_require(modname)
    local ok, mod = pcall(require, modname)
    if not ok then
        logger.warn("keyreader: failed to load " .. modname .. ": " .. tostring(mod))
        return nil
    end
    return mod
end

function Keyreader:init()
    self.subs = {}

    local KeyRemap = safe_require("keyremap")
    if KeyRemap then
        self.subs.keyremap = KeyRemap:new{ ui = self.ui }
    end

    local Palette = safe_require("palette")
    if Palette then
        self.subs.palette = Palette:new{ ui = self.ui }
    end

    -- Disable the built-in crosshair text selector (H key).  ReaderHighlight
    -- registers this on its own key_events, which UIManager processes before
    -- active_widgets, so the only reliable suppression is to nil it at load time.
    if self.ui and self.ui.highlight and self.ui.highlight.key_events then
        self.ui.highlight.key_events.StartHighlightIndicator = nil
    end

    -- Visel, Hilite and WordSearch are reader-only (CRengine rolling documents only).
    -- Skip in FileManager and PDF/MuPDF to avoid registering dead key handlers.
    -- Each :new{} is wrapped in pcall so a crash in one sub-controller doesn't
    -- prevent the rest from loading.
    if self.ui and self.ui.rolling then
        local function safe_new(mod_name)
            local Mod = safe_require(mod_name)
            if not Mod then return nil end
            local ok, inst = pcall(Mod.new, Mod, { ui = self.ui })
            if not ok then
                logger.warn("keyreader: " .. mod_name .. ":new failed: " .. tostring(inst))
                return nil
            end
            return inst
        end
        self.subs.visel      = safe_new("visel.controller")
        self.subs.hilite     = safe_new("hilite")
        self.subs.wordsearch = safe_new("wordsearch")
        if self.subs.visel and self.subs.hilite then
            self.subs.visel.hilite = self.subs.hilite
        end
    end

    -- Suppress default Space → next page (reader rolling/paging) so Space
    -- can be used as the combined selector key.
    pcall(function()
        local targets = { self.ui and self.ui.rolling, self.ui and self.ui.paging }
        for _, widget in ipairs(targets) do
            if widget and widget.key_events then
                for _, combos in pairs(widget.key_events) do
                    if type(combos) == "table" then
                        for i = #combos, 1, -1 do
                            local c = combos[i]
                            if type(c) == "table" and #c == 1 and c[1] == " " then
                                table.remove(combos, i)
                            end
                        end
                    end
                end
            end
        end
    end)

    -- Register the umbrella plugin with the main menu. Sub-controllers expose
    -- their entries through getMenuItems() so everything lives under one
    -- "Keyreader" menu in Tools.
    if self.ui and self.ui.menu then
        self.ui.menu:registerToMainMenu(self)
    end
end

function Keyreader:addToMainMenu(menu_items)
    -- Collect everything into one "Keyreader" menu: operational entries
    -- from addToMainMenu and settings from getSettingsMenuItems.
    local sub_items = {}
    for _, sub in pairs(self.subs) do
        if sub.getMenuItems then
            local ok, items = pcall(sub.getMenuItems, sub)
            if ok and items then
                for _, item in ipairs(items) do
                    table.insert(sub_items, item)
                end
            end
        end
    end
    if #sub_items > 0 then
        menu_items.keyreader = {
            text = _("Keyreader"),
            sorting_hint = "more_tools",
            sub_item_table = sub_items,
        }
    end
end

-- Tab / Shift+Tab cycle between dictionary tabs in DictQuickLookup.
--
-- Tab is bound to FocusNext on the popup's button_table (a FocusManager).
-- Events propagate children-first, so button_table consumes Tab before
-- DictQuickLookup can. We override the button_table handlers to call the
-- parent's dict-cycling methods instead. Tradeoff inside this popup: Tab
-- no longer moves focus between the popup's own buttons.
--
-- DictButtonsReady fires before button_table is constructed (the event is
-- dispatched on the line just above `self.button_table = ButtonTable:new{}`
-- in dictquicklookup.lua), so the override is deferred to the next tick.
function Keyreader:onDictButtonsReady(dict_popup, dict_buttons)
    if not dict_popup or dict_popup._keyreader_tab_hooked then return end
    dict_popup._keyreader_tab_hooked = true
    UIManager:nextTick(function()
        local bt = dict_popup.button_table
        if not bt then return end
        bt.onFocusNext = function()
            dict_popup:onChangeToNextDict()
            return true
        end
        bt.onFocusPrevious = function()
            dict_popup:onChangeToPrevDict()
            return true
        end
    end)
end

return Keyreader
