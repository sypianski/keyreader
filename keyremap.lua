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
                                      Q = open menu
                                      Z = open config menu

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
local Pluginaro      = require("pluginaro")

-- Modal + focused-input arbitration now lives in the shared pluginaro
-- library (see lib/pluginaro.lua). `input_is_active` keeps the local name
-- for readability at the call sites below.
local input_is_active = Pluginaro.input_is_active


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

function KeyRemap:init()
    self.key_events = {}
    for name, b in pairs(BINDINGS) do
        self.key_events[name] = { { b.key } }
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
        -- Stand down while a modal (Menu/dialog), a family overlay
        -- (visel/hilite/kopad — plain widgets invisible to
        -- is_modal_active, tracked via ui._kokb_overlay) or a focused
        -- text input owns the keyboard — the keystroke flows on to the
        -- modal/overlay/editor.
        -- The page-turn bindings (T/A/.//,) still page menus: menupage
        -- adds ./, to the Menu's own key_events, which UIManager consults
        -- on the top-of-stack widget BEFORE reaching active_widgets, so
        -- the menu consumes them first and this guard only silences the
        -- duplicate reader-level page turn underneath. Keys an overlay
        -- handles itself (its controller sits at the FRONT of
        -- active_widgets) are likewise consumed before ever reaching us.
        if Pluginaro.is_modal_active() or Pluginaro.overlay_active(self.ui)
                or input_is_active() then return false end
        local b = BINDINGS[name]
        self.ui:handleEvent(Event:new(b.event, b.args))
        return true
    end
end

for name, _ in pairs(BINDINGS) do
    KeyRemap["on" .. name] = make_handler(name)
end

-- Q (ShowMenu) must work even when a menu/history/file-browser is on top,
-- so it bypasses the is_modal_active() guard (only text-input focus blocks
-- it). Family overlays (visel/hilite/kopad) are NOT bypassed: popping the
-- menu over an overlay would leave stale geometry underneath, so Q stands
-- down while ui._kokb_overlay is claimed.
function KeyRemap:onKRShowMenu()
    if input_is_active() or Pluginaro.overlay_active(self.ui) then return false end
    self.ui:handleEvent(Event:new("ShowMenu"))
    return true
end

function KeyRemap:onKRFontIncrease()
    if Pluginaro.is_modal_active() or Pluginaro.overlay_active(self.ui)
            or input_is_active() then return false end
    self.ui:handleEvent(Event:new("ChangeSize", 1))
    return true
end

function KeyRemap:onKRFontDecrease()
    if Pluginaro.is_modal_active() or Pluginaro.overlay_active(self.ui)
            or input_is_active() then return false end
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
    if Pluginaro.is_modal_active() or Pluginaro.overlay_active(self.ui)
            or input_is_active() then return false end
    UIManager:show(InfoMessage:new{ text = HINT_TEXT })
    return true
end

return KeyRemap
