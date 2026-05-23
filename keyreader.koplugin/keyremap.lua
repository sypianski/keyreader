--[[
Vim-ish global key shortcuts for KOReader (Reader + FileManager).

  M = open upper menu             S = toggle footer
  . = next page                   B = toggle bookmark
  , = previous page               T = ToC
  R = file manager                F = full-text search
  A = AI assistant                I = book info
                                  O = book map
                                  L = bookmark list
                                  U = back to previous link

Handlers no-op when a text input is focused, so the keystrokes flow through
to whatever editor / search bar the user is typing in.
]]

local Event          = require("ui/event")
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
    KRShowMenu      = { key = "M", event = "KeyPressShowMenu" },
    KRNextPage      = { key = ".", event = "GotoViewRel", args =  1 },
    KRPrevPage      = { key = ",", event = "GotoViewRel", args = -1 },
    KRToggleStatus  = { key = "S", event = "ToggleFooterMode" },
    KRToggleBookmk  = { key = "B", event = "ToggleBookmark" },
    KRShowToc       = { key = "T", event = "ShowToc" },
    KRFullSearch    = { key = "F", event = "ShowFulltextSearchInput" },
    KRBookInfo      = { key = "I", event = "ShowBookInfo" },
    KRBookMap       = { key = "O", event = "ShowBookMap" },
    KRBookmarks     = { key = "L", event = "ShowBookmark" },
    KRGoBackLink    = { key = "U", event = "GoBackLink" },
    KRShowFileManager = { key = "R", event = "Home" },
    KRAskAI         = { key = "A", event = "AskAIQuestion" },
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

return KeyRemap
