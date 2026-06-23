--[[
Colemak global shortcuts for KOReader (Reader + FileManager).

  LEFT HAND (one-hand reading)        RIGHT HAND (two-hand actions)
  T = next page                       . = next page (alt)
  A = prev page                       , = prev page (alt)
  S = toggle footer                   L = ToC
  B = toggle bookmark                 K = file manager (Home)
  + = increase font size              E = AI assistant
  - = decrease font size              J = book info
                                      M = book map
                                      U = bookmark list
                                      P = back to previous link / history
                                      H = reading history

In-selector actions (highlight, dict, copy, note, flash, vortuyo) live in the
Visel controller; the palette (O) and word-search (D) live in their own
sub-controllers.

Handlers no-op when a text input is focused, so the keystrokes flow through
to whatever editor / search bar the user is typing in.
]]

local Event          = require("ui/event")
local InfoMessage    = require("ui/widget/infomessage")
local InputContainer = require("ui/widget/container/inputcontainer")
local UIManager      = require("ui/uimanager")

local function has_focused_input(widget, seen)
    if not widget or type(widget) ~= "table" then return false end
    seen = seen or {}
    if seen[widget] then return false end
    seen[widget] = true
    if widget.focused and widget.charlist then
        -- InputText sets `focused = true` and has a `charlist` buffer
        return true
    end
    for _, child in ipairs(widget) do
        if has_focused_input(child, seen) then return true end
    end
    return false
end

local function input_is_active()
    local stack = UIManager._window_stack
    if not stack or #stack == 0 then return false end
    return has_focused_input(stack[#stack].widget)
end


local KeyRemap = InputContainer:extend{
    name = "keyreader_keyremap",
}

local BINDINGS = {
    -- Page navigation: left hand (T/A) and right hand (,/.) — both live.
    KRNextPageL       = { key = "T", event = "GotoViewRel", args =  1 },
    KRPrevPageL       = { key = "A", event = "GotoViewRel", args = -1 },
    KRNextPageR       = { key = ".", event = "GotoViewRel", args =  1 },
    KRPrevPageR       = { key = ",", event = "GotoViewRel", args = -1 },
    -- Right hand: dialog-triggering actions.
    KRShowToc         = { key = "L", event = "ShowToc" },
    KRShowFileManager = { key = "K", event = "Home" },
    KRAskAI           = { key = "E", event = "AskAIQuestion" },
    KRBookInfo        = { key = "J", event = "ShowBookInfo" },
    KRBookMap         = { key = "M", event = "ShowBookMap" },
    KRBookmarks       = { key = "U", event = "ShowBookmark" },
    KRGoBackLink      = { key = "P", event = "GoBackLink" },
    KRShowHistory     = { key = "H", event = "ShowHist" },
    KRShowMenu        = { key = "Q", event = "ShowMenu" },
    KRShowConfigMenu  = { key = "Z", event = "ShowConfigMenu" },
    -- Kept (not in new colemak map but no conflict).
    KRToggleStatus    = { key = "S", event = "ToggleFooterMode" },
    KRToggleBookmk    = { key = "B", event = "ToggleBookmark" },
    -- Screenshot — saved to ~/.config/koreader/screenshots/.
    -- F22 is the Klavari Corne base key 11 (outer top-right), see ~/utensili/revklavaro/mappings.json.
    KRScreenshot      = { key = "Print", event = "Screenshot" },
    KRScreenshotAlt   = { key = "F12",   event = "Screenshot" },
    KRScreenshotCorne = { key = "F22",   event = "Screenshot" },
}

-- Keys to silently suppress (return true without firing any event).
-- NOTE: this only works for bindings in other active_widgets, NOT for bindings
-- registered directly on reader modules (e.g. ReaderHighlight), because UIManager
-- calls top_widget:handleEvent() BEFORE iterating active_widgets.  Those bindings
-- need to be cleared from the module's key_events table at init time (see below).
local SUPPRESS = {}

function KeyRemap:init()
    self.key_events = {}
    for name, b in pairs(BINDINGS) do
        self.key_events[name] = { { b.key } }
    end
    for _, key in ipairs(SUPPRESS) do
        self.key_events["KRSuppress_" .. key] = { { key } }
    end
    self.key_events.KRFontIncrease = { { "+" } }
    self.key_events.KRFontDecrease = { { "-" } }
    self.key_events.KRShowHints    = { { "?" }, { "/" } }
    -- Receive key events even when sub-dialogs/menus are on top of the
    -- reader/file-manager widget.
    if self.ui and self.ui.active_widgets then
        table.insert(self.ui.active_widgets, self)
    end

end

local function make_handler(name)
    return function(self)
        if input_is_active() then return false end
        local b = BINDINGS[name]
        self.ui:handleEvent(Event:new(b.event, b.args))
        return true
    end
end

for name, _ in pairs(BINDINGS) do
    KeyRemap["on" .. name] = make_handler(name)
end

for _, key in ipairs(SUPPRESS) do
    KeyRemap["onKRSuppress_" .. key] = function(self)
        if input_is_active() then return false end
        return true
    end
end

function KeyRemap:onKRFontIncrease()
    if input_is_active() then return false end
    self.ui:handleEvent(Event:new("ChangeSize", 1))
    return true
end

function KeyRemap:onKRFontDecrease()
    if input_is_active() then return false end
    self.ui:handleEvent(Event:new("ChangeSize", -1))
    return true
end

local HINT_TEXT = [[
LEFT HAND          RIGHT HAND
T / A   page       . / ,   page
S       footer     L       ToC
B       bookmark   K       files
+/-     font       E       AI
Q       menu        J       book info
Z       config      M       book map
                   U       bookmarks
                   H       history
                   P       back

O   palette    D   search    Space   visel]]

function KeyRemap:onKRShowHints()
    if input_is_active() then return false end
    UIManager:show(InfoMessage:new{ text = HINT_TEXT })
    return true
end

return KeyRemap
