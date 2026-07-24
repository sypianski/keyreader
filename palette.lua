--[[
Command palette — fuzzy-search over the upper menu (Reader & FileManager).

Default key: O. Tap an item to execute, long-press to "walk me there" (open
the menu at that path and select it). Supports searching against both the
localised text and the English msgid via the loaded gettext catalog.
]]

local Blitbuffer        = require("ffi/blitbuffer")
local CenterContainer   = require("ui/widget/container/centercontainer")
local DataStorage       = require("datastorage")
local Device            = require("device")
local FocusManager      = require("ui/widget/focusmanager")
local Font              = require("ui/font")
local FrameContainer    = require("ui/widget/container/framecontainer")
local InfoMessage       = require("ui/widget/infomessage")
local InputText         = require("ui/widget/inputtext")
local LuaSettings       = require("luasettings")
local Menu              = require("ui/widget/menu")
local Size              = require("ui/size")
local TitleBar          = require("ui/widget/titlebar")
local UIManager         = require("ui/uimanager")
local Utf8Proc          = require("ffi/utf8proc")
local VerticalGroup     = require("ui/widget/verticalgroup")
local VerticalSpan      = require("ui/widget/verticalspan")
local InputContainer    = require("ui/widget/container/inputcontainer")
local logger            = require("logger")
local Pluginaro         = require("pluginaro")
local _                 = require("gettext")
local T                 = require("ffi/util").template
local Screen            = Device.screen

local MAX_DEPTH         = 10
local FAV_PREFIX        = "★ "
local NOFAV_PREFIX      = ""
local ENGLISH_WEIGHT    = 0.5    -- score multiplier for fallback English matches
local FAVOURITE_BOOST   = 5000   -- added to score so favourites sort first

------------------------------------------------------------------
-- Persistent favourites set. Keyed by the item's English
-- breadcrumb (stable across UI language changes); falls back to
-- the localised one when no English source is known.
------------------------------------------------------------------

local Favourites = {}
Favourites.__index = Favourites

function Favourites.open()
    local self = setmetatable({}, Favourites)
    self.settings = LuaSettings:open(DataStorage:getSettingsDir() .. "/palette_favourites.lua")
    self.set = self.settings:readSetting("favourites") or {}
    return self
end

function Favourites:contains(key) return self.set[key] == true end

function Favourites:toggle(key)
    if self.set[key] then
        self.set[key] = nil
    else
        self.set[key] = true
    end
    self.settings:saveSetting("favourites", self.set)
    self.settings:flush()
    return self.set[key] == true
end

------------------------------------------------------------------
-- Reverse-translation map: built once from KOReader's loaded
-- gettext catalog, keyed by the localised string, valued by the
-- English msgid. Lets us fuzzy-search against the English source
-- even when the UI is in another language.
------------------------------------------------------------------

local _reverse_translation
local function get_reverse_translation()
    if _reverse_translation then return _reverse_translation end
    _reverse_translation = {}
    local ok, gettext = pcall(require, "gettext")
    if not ok or type(gettext) ~= "table" or type(gettext.translation) ~= "table" then
        return _reverse_translation
    end
    for msgid, msgstr in pairs(gettext.translation) do
        local val = type(msgstr) == "table" and (msgstr[0] or msgstr[1]) or msgstr
        if type(val) == "string" and val ~= "" and val ~= msgid and not _reverse_translation[val] then
            _reverse_translation[val] = msgid
        end
    end
    return _reverse_translation
end

------------------------------------------------------------------
-- Fuzzy scoring. Score query against a target string: substring
-- hits beat subsequence hits; matches at the start beat matches
-- in the middle; tight runs beat scattered ones.
------------------------------------------------------------------

local function score_subseq(q, target)
    local ti, qi = 1, 1
    local tl, ql = #target, #q
    local first, last = nil, 0
    local consecutive, score = 0, 0
    while qi <= ql and ti <= tl do
        if target:byte(ti) == q:byte(qi) then
            if not first then first = ti end
            if ti == last + 1 then
                consecutive = consecutive + 1
                score = score + 4 + consecutive
            else
                consecutive = 1
                score = score + 1
            end
            last = ti
            qi = qi + 1
        end
        ti = ti + 1
    end
    if qi <= ql then return 0 end  -- not all query chars matched
    if first == 1 then score = score + 8 end
    score = score - (last - first - ql + 1)
    return math.max(score, 1)
end

local function score_token(token, target)
    if target == "" then return 0 end
    local s = target:find(token, 1, true)
    if s then
        local bonus = s == 1 and 1500 or (1000 - math.min(s, 800))
        return bonus + #token * 10
    end
    return score_subseq(token, target)
end

local function score_item(tokens, target_translated, target_english)
    local total = 0
    for _, t in ipairs(tokens) do
        local s_tr = score_token(t, target_translated)
        local s_en = 0
        if target_english and target_english ~= target_translated then
            s_en = math.floor(score_token(t, target_english) * ENGLISH_WEIGHT)
        end
        local s = math.max(s_tr, s_en)
        if s == 0 then return 0 end  -- AND semantics: every token must match
        total = total + s
    end
    return total
end

------------------------------------------------------------------
-- Walk the upper menu and flatten leaf items.
------------------------------------------------------------------

local function safe_text(v)
    local ok, text = pcall(function()
        return v.text_func and v.text_func() or v.text
    end)
    if ok and type(text) == "string" and text ~= "" then return text end
    return nil
end

local function is_enabled(v)
    if v.enabled == false then return false end
    if v.enabled_func then
        local ok, en = pcall(v.enabled_func)
        if ok and en == false then return false end
    end
    return true
end

local function get_sub_items(v)
    if v.sub_item_table then return v.sub_item_table end
    if v.sub_item_table_func then
        local ok, t = pcall(v.sub_item_table_func)
        if ok then return t end
    end
end

local function get_checked_prefix(v)
    if v.checked_func then
        local ok, c = pcall(v.checked_func)
        if ok and c then return "☑  " end
        if ok then return "☐  " end
    elseif v.checked then
        return "☑  "
    end
    return ""
end

local function collect(item_table, path_prefix, breadcrumb, en_breadcrumb, tab_label, reverse_tr, out, depth)
    if not item_table or item_table.ignored_by_menu_search then return end
    depth = depth + 1
    if depth > MAX_DEPTH then return end
    for i, v in ipairs(item_table) do
        if type(v) == "table" and not v.ignored_by_menu_search then
            local text = safe_text(v)
            if text then
                local path = path_prefix .. "." .. i
                local en_text = reverse_tr[text] or text
                local crumb = breadcrumb and (breadcrumb .. " › " .. text) or text
                local en_crumb = en_breadcrumb and (en_breadcrumb .. " › " .. en_text) or en_text
                local sub = get_sub_items(v)
                -- Include leaf actions AND submenu containers: tap/Enter walks to
                -- the position in the upper menu, which for a container means
                -- opening it. Long-press on a leaf runs the callback directly.
                if v.callback or sub then
                    local label = get_checked_prefix(v) .. text
                    if sub and not v.callback then label = label .. " ›" end
                    table.insert(out, {
                        _crumb = crumb,
                        _en_crumb = en_crumb,
                        _crumb_lc = Utf8Proc.lowercase(crumb),
                        _en_crumb_lc = Utf8Proc.lowercase(en_crumb),
                        _fav_key = en_crumb,  -- stable across UI language
                        _enabled = is_enabled(v),
                        _path = path,
                        _action = v.callback,
                        _label = label,
                        _tab = tab_label,
                    })
                end
                if sub then
                    collect(sub, path, crumb, en_crumb, tab_label, reverse_tr, out, depth)
                end
            end
        end
    end
end

local function build_items(ui)
    local menu_mod = ui and ui.menu
    if not menu_mod then return nil, "no menu module" end
    if not menu_mod.tab_item_table then
        local ok, err = pcall(function() menu_mod:setUpdateItemTable() end)
        if not ok then
            logger.warn("palette: setUpdateItemTable failed:", err)
            return nil, "could not build menu"
        end
    end
    local tabs = menu_mod.tab_item_table
    if not tabs then return nil, "menu is empty" end
    local reverse_tr = get_reverse_translation()
    local items = {}
    for i = 1, #tabs do
        local tab = tabs[i]
        local label
        if tab.text and tab.text ~= "" then
            label = tab.text
        elseif tab.icon then
            -- extract filename stem: "res/icons/foo-bar.svg" -> "foo-bar"
            local stem = tab.icon:match("([^/]+)$") or tab.icon
            label = stem:match("^(.-)%.[^.]+$") or stem
        end
        label = label or tostring(i)
        collect(tab, tostring(i), nil, nil, label, reverse_tr, items, 0)
    end
    table.sort(items, function(a, b) return a._crumb < b._crumb end)
    return items
end

local function walk_to(ui, path)
    local menu_mod = ui.menu
    local ok, err = pcall(function()
        menu_mod:onShowMenu(nil, true)
        UIManager:show(menu_mod.menu_container)
        menu_mod.menu_container[1]:openMenu(path, true)
    end)
    if not ok then
        logger.warn("palette: walk failed:", err)
    end
end

local function split_words(query)
    local words = {}
    for w in query:gmatch("%S+") do table.insert(words, w) end
    return words
end

------------------------------------------------------------------
-- The palette widget: input bar on top, live-filtered Menu below.
------------------------------------------------------------------

local CommandPaletteWidget = FocusManager:extend{
    is_always_active = true,
    items = nil,         -- flat list of {_crumb, _enabled, _path, _action, _label, _tab}
    ui = nil,            -- parent ui (Reader / FileManager) for walk-me-there
}

function CommandPaletteWidget:init()
    self.layout = {}
    self._filtered = {}
    self._selected_idx = 1
    self._favs = Favourites.open()
    local screen_w = Screen:getWidth()
    local screen_h = Screen:getHeight()
    local w = math.floor(screen_w * 0.95)
    local h = math.floor(screen_h * 0.95)
    local inner_w = w - 2 * Size.border.window

    self.title_bar = TitleBar:new{
        width = w,
        align = "left",
        with_bottom_line = true,
        title = _("Command palette"),
        subtitle = _("↑↓ select · ↵/tap run · ⇧↵ walk · Tab star · long-press run"),
        close_callback = function() UIManager:close(self) end,
        show_parent = self,
    }

    local function on_edit()
        if not self.input_widget then return end
        local query = self.input_widget:getText() or ""
        self:_filter(query)
    end

    local function activate(item)
        if not item then return end
        UIManager:close(self)
        -- Defer by a tick so the palette's close_callback runs before we
        -- touch any global UI state.
        if item._action then
            UIManager:nextTick(function() self:_runAction(item) end)
        elseif item._path then
            UIManager:nextTick(function() walk_to(self.ui, item._path) end)
        end
    end
    self._activate = activate

    local function on_enter()
        activate(self._filtered and self._filtered[self._selected_idx])
    end

    self.input_widget = InputText:new{
        text = "",
        hint = _("Type to filter…"),
        face = Font:getFace("infont"),
        width = inner_w - 2 * Size.padding.large,
        height = nil,
        scroll = false,
        focused = true,
        parent = self,
        edit_callback = on_edit,
        enter_callback = on_enter,
    }
    table.insert(self.layout, { self.input_widget })

    local title_h = self.title_bar:getSize().h
    local input_h = self.input_widget:getSize().h
    local menu_h = h - title_h - input_h - 4 * Size.padding.default

    self.menu = Menu:new{
        title = nil,
        no_title = true,
        is_borderless = true,
        is_popout = false,
        item_table = {},
        width = inner_w,
        height = menu_h,
        single_line = true,
        items_per_page = 14,
        items_font_size = Menu.getItemFontSize(14),
        show_parent = self,
        close_callback = function() UIManager:close(self) end,
    }

    -- Tap an item -> if it's a starred action, run it; otherwise walk to
    -- its position in the upper menu (also handles submenu containers).
    self.menu.onMenuChoice = function(_menu, item)
        activate(item)
    end
    -- Long-press -> close palette and run the action directly (fast path).
    self.menu.onMenuHold = function(_menu, item)
        UIManager:close(self)
        self:_runAction(item)
        return true
    end

    local vgroup = VerticalGroup:new{
        align = "left",
        self.title_bar,
        FrameContainer:new{
            bordersize = 0,
            padding = Size.padding.large,
            padding_top = Size.padding.default,
            padding_bottom = Size.padding.default,
            self.input_widget,
        },
        VerticalSpan:new{ width = Size.padding.small },
        self.menu,
    }

    self.dialog_frame = FrameContainer:new{
        radius = Size.radius.window,
        padding = 0,
        margin = 0,
        bordersize = Size.border.window,
        background = Blitbuffer.COLOR_WHITE,
        vgroup,
    }

    self[1] = CenterContainer:new{
        dimen = Screen:getSize(),
        ignore_if_over = "height",
        self.dialog_frame,
    }

    -- ESC / Back close the palette. We deliberately do NOT bind a qwerty key
    -- to anything: typing goes into the input.
    self.key_events.ClosePalette  = { { "Back" } }
    self.key_events.ClosePaletteE = { { "Esc" } }
    self.key_events.ToggleFav     = { { "Tab" } }
    -- FocusManager only binds Up/Down on devices that report as DPad, so
    -- desktop / Pi setups otherwise have no arrow navigation. Bind directly.
    self.key_events.PaletteUp     = { { "Up" } }
    self.key_events.PaletteDown   = { { "Down" } }
    self.key_events.WalkToMenu    = { { "Shift", "Return" } }

    -- Initial render: favourites only (empty query).
    self:_filter("")
end

function CommandPaletteWidget:_filter(query)
    query = Utf8Proc.lowercase(query or "")
    local tokens = split_words(query)
    if #tokens == 0 then
        -- Empty query: favourites only, alphabetical.
        local favs = {}
        for _, it in ipairs(self.items) do
            if self._favs:contains(it._fav_key) then
                table.insert(favs, it)
            end
        end
        table.sort(favs, function(a, b) return a._crumb < b._crumb end)
        self._filtered = favs
    else
        local scored = {}
        for _, it in ipairs(self.items) do
            local s = score_item(tokens, it._crumb_lc, it._en_crumb_lc)
            if s > 0 then
                if self._favs:contains(it._fav_key) then
                    s = s + FAVOURITE_BOOST
                end
                table.insert(scored, { item = it, score = s })
            end
        end
        table.sort(scored, function(a, b)
            if a.score ~= b.score then return a.score > b.score end
            return a.item._crumb < b.item._crumb
        end)
        local out = {}
        for i, s in ipairs(scored) do out[i] = s.item end
        self._filtered = out
    end
    self._selected_idx = 1
    self:_render()
end

function CommandPaletteWidget:_render()
    local n = #self._filtered
    if n == 0 then
        local query = self.input_widget and self.input_widget:getText() or ""
        local subtitle
        if query == "" then
            subtitle = T(_("No favourites yet · Tab to star · %1 commands available"), #self.items)
        else
            subtitle = T(_("No matches for '%1'"), query)
        end
        self.menu:switchItemTable(nil, {}, nil, nil, subtitle)
        return
    end
    if self._selected_idx < 1 then self._selected_idx = 1 end
    if self._selected_idx > n then self._selected_idx = n end
    local display = {}
    for i, it in ipairs(self._filtered) do
        local d = {}
        for k, v in pairs(it) do d[k] = v end
        local fav = self._favs:contains(it._fav_key) and FAV_PREFIX or NOFAV_PREFIX
        d.text = fav .. it._label
        d.mandatory = it._tab
        if i == self._selected_idx then
            d.bold = true
            d.text_bgcolor = Blitbuffer.COLOR_LIGHT_GRAY
        end
        display[i] = d
    end
    local query = self.input_widget and self.input_widget:getText() or ""
    local subtitle
    if query == "" then
        subtitle = T(_("★ %1 favourite(s) · Tab to add/remove"), n)
    else
        subtitle = T(_("%1 matches · #%2 selected"), n, self._selected_idx)
    end
    self.menu:switchItemTable(nil, display, self._selected_idx, nil, subtitle)
    UIManager:setDirty(self.menu, "ui")
end

function CommandPaletteWidget:_moveSelection(delta)
    local n = #self._filtered
    if n == 0 then return end
    self._selected_idx = math.max(1, math.min(n, self._selected_idx + delta))
    self:_render()
end

function CommandPaletteWidget:onPaletteUp()
    self:_moveSelection(-1)
    return true
end
function CommandPaletteWidget:onPaletteDown()
    self:_moveSelection(1)
    return true
end
function CommandPaletteWidget:onWalkToMenu()
    local item = self._filtered and self._filtered[self._selected_idx]
    if not item or not item._path then return true end
    UIManager:close(self)
    UIManager:nextTick(function() walk_to(self.ui, item._path) end)
    return true
end

function CommandPaletteWidget:onToggleFav()
    local item = self._filtered and self._filtered[self._selected_idx]
    if not item then return true end
    self._favs:toggle(item._fav_key)
    local query = self.input_widget and self.input_widget:getText() or ""
    if query == "" then
        local prev_idx = self._selected_idx
        self:_filter("")
        if #self._filtered > 0 then
            self._selected_idx = math.min(prev_idx, #self._filtered)
            self:_render()
        end
    else
        self:_render()
    end
    return true
end

-- Belt-and-braces: on devices where FocusManager does bind Up/Down →
-- FocusMove, keep the override so we don't shift focus away.
function CommandPaletteWidget:onFocusMove(args)
    local _, dy = args[1], args[2]
    if dy and dy ~= 0 then self:_moveSelection(dy) end
    return true
end

-- Give our own handlers priority over child propagation.
-- WidgetContainer.handleEvent only propagates to children and never calls
-- self's own methods afterward, so any event dispatched via key_events
-- (onPaletteUp, onFocusMove, etc.) would silently disappear unless we
-- intercept it here and call _eventlistener_handleEvent on self first.
local _container_handleEvent =
    require("ui/widget/container/widgetcontainer").handleEvent
local _eventlistener_handleEvent =
    require("ui/widget/eventlistener").handleEvent
local _palette_owned = {
    onKeyPress = true, onKeyRepeat = true,
    onPaletteUp = true, onPaletteDown = true,
    onFocusMove = true,
    onToggleFav = true, onWalkToMenu = true,
    onClosePalette = true, onClosePaletteE = true,
}
function CommandPaletteWidget:handleEvent(event)
    if _palette_owned[event.handler] then
        if _eventlistener_handleEvent(self, event) then return true end
    end
    return _container_handleEvent(self, event)
end

function CommandPaletteWidget:_runAction(item)
    if not item then return end
    -- Submenu container with no direct action: fall back to walking.
    if not item._action then
        if item._path then walk_to(self.ui, item._path) end
        return
    end
    if not item._enabled then
        UIManager:show(InfoMessage:new{
            text = T(_("'%1' is currently disabled."), item._crumb),
        })
        return
    end
    local ok, err = pcall(item._action)
    if not ok then
        logger.warn("palette: action failed:", err)
        UIManager:show(InfoMessage:new{
            text = T(_("Action failed: %1"), tostring(err)),
        })
    end
end

function CommandPaletteWidget:_run(item)
    UIManager:close(self)
    self:_runAction(item)
end

function CommandPaletteWidget:onClosePalette()
    UIManager:close(self)
    return true
end
CommandPaletteWidget.onClosePaletteE = CommandPaletteWidget.onClosePalette

function CommandPaletteWidget:onCloseWidget()
    if self.input_widget and self.input_widget.onCloseWidget then
        self.input_widget:onCloseWidget()
    end
end

------------------------------------------------------------------
-- Plugin entry point.
------------------------------------------------------------------

local Palette = InputContainer:extend{
    name = "keyreader_palette",
}

-- Modal + focused-input arbitration lives in the shared pluginaro library
-- (see lib/pluginaro.lua). The O opener stands down while a modal owns the
-- keyboard or a text input is focused (so the key flows into the palette's
-- own input once it's open); the palette's internal keys stay live because
-- they only fire while the palette widget is top-of-stack.
function Palette:onShowCommandPalette()
    -- overlay_active: family overlays (visel/hilite/kopad) are plain
    -- widgets is_modal_active() can't see — don't pop the palette on top.
    if Pluginaro.is_modal_active() or Pluginaro.overlay_active(self.ui)
            or Pluginaro.input_is_active() then return false end
    if not (self.ui and self.ui.menu) then return false end

    local items, err = build_items(self.ui)
    if not items or #items == 0 then
        UIManager:show(InfoMessage:new{
            text = T(_("Command palette unavailable: %1"), err or _("no items")),
        })
        return true
    end

    UIManager:show(CommandPaletteWidget:new{
        items = items,
        ui = self.ui,
    })
    return true
end

function Palette:getMenuItems()
    return {
        {
            text = _("Command palette  [O]"),
            callback = function() self:onShowCommandPalette() end,
        },
    }
end

function Palette:init()
    -- O opens the palette. The handler returns false when an input field
    -- is focused (e.g. the palette's own InputText, or any search dialog),
    -- so the keystroke flows through as a normal character.
    self.key_events = {
        ShowCommandPalette = { { "O" } },
    }
    if self.ui and self.ui.active_widgets then
        table.insert(self.ui.active_widgets, self)
    end

    -- No insert_menu registration: the palette already lives in the
    -- Keyreader menu (getMenuItems above, collected by main.lua's
    -- addToMainMenu). A bare insert_menu.add("command_palette") without a
    -- matching menu_items.command_palette entry only produced a "menu
    -- item not found" warning in crash.log.

    -- Register a Dispatcher action so the user can bind it to any
    -- gesture / profile via KOReader's standard UI. The event itself is
    -- delivered through ReaderUI/FileManager module broadcast — see
    -- Keyreader:onShowCommandPalette in main.lua, which forwards here
    -- (this sub-controller sits in active_widgets, which Dispatcher's
    -- UIManager:sendEvent only reaches after the top widget's handleEvent).
    local ok, Dispatcher = pcall(require, "dispatcher")
    if ok and Dispatcher and Dispatcher.registerAction then
        Dispatcher:registerAction("show_command_palette", {
            category = "none",
            event = "ShowCommandPalette",
            title = _("Command palette"),
            general = true,
        })
    end
end

return Palette
