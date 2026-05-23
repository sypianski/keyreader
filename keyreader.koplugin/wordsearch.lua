--[[
WordSearch — fuzzy picker for words visible on the current screen.

Press Shift+D to open. All unique words from the current page are listed
alphabetically. Type to fuzzy-filter, ↑/↓ to move the selection, Enter to look
up the selected word in the KOReader dictionary, Esc/Back to close.

Right-column markers:
  ✗  — definitely not a dictionary headword (single char, pure digits, pure punct)
  ?  — possibly not a headword (two Unicode codepoints — short function word)
  (none) — normal word, lookup likely to succeed
]]

local Blitbuffer      = require("ffi/blitbuffer")
local CenterContainer = require("ui/widget/container/centercontainer")
local Device          = require("device")
local FocusManager    = require("ui/widget/focusmanager")
local Font            = require("ui/font")
local FrameContainer  = require("ui/widget/container/framecontainer")
local InfoMessage     = require("ui/widget/infomessage")
local InputContainer  = require("ui/widget/container/inputcontainer")
local InputText       = require("ui/widget/inputtext")
local Menu            = require("ui/widget/menu")
local Size            = require("ui/size")
local TitleBar        = require("ui/widget/titlebar")
local UIManager       = require("ui/uimanager")
local Utf8Proc        = require("ffi/utf8proc")
local VerticalGroup   = require("ui/widget/verticalgroup")
local VerticalSpan    = require("ui/widget/verticalspan")
local _               = require("gettext")
local T               = require("ffi/util").template
local Screen          = Device.screen

local WordSource      = require("visel.wordsource")

local SELECTED_PREFIX   = "▶ "
local UNSELECTED_PREFIX = "  "

----------------------------------------------------------------------
-- Helpers
----------------------------------------------------------------------

-- Count Unicode codepoints in a UTF-8 string by skipping continuation bytes.
local function utf8_len(s)
    local n = 0
    for i = 1, #s do
        local b = s:byte(i)
        -- Count start bytes: 0x00-0x7F and 0xC0-0xFF (not 0x80-0xBF)
        if b < 0x80 or b >= 0xC0 then n = n + 1 end
    end
    return n
end

-- Strip leading/trailing ASCII punctuation and whitespace from a word string.
local function strip_punct(s)
    return (s:gsub("^[%p%s]+", ""):gsub("[%p%s]+$", ""))
end

-- Return true if this token should be excluded from the word list entirely.
local function skip_word(w)
    if #w == 0            then return true end
    if w:match("^%d")     then return true end  -- starts with digit (numbers, years, …)
    if w:match("^[%p]+$") then return true end  -- pure ASCII punctuation
    return false
end

-- Return a hint marker for words unlikely to be found in a dictionary, or nil.
local function word_hint(w)
    local cp = utf8_len(w)
    if cp <= 1 then return "✗" end  -- single codepoint
    if cp <= 2 then return "?" end  -- two codepoints
    return nil
end

----------------------------------------------------------------------
-- Fuzzy scoring  (same algorithm as palette.lua)
----------------------------------------------------------------------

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
    if qi <= ql then return 0 end
    if first == 1 then score = score + 8 end
    score = score - (last - first - ql + 1)
    return math.max(score, 1)
end

local function score_word(q_lc, word_lc)
    if q_lc == ""      then return 1 end
    if word_lc == q_lc then return 2000 end
    local s = word_lc:find(q_lc, 1, true)
    if s then
        return (s == 1 and 1500 or (1000 - math.min(s, 800))) + #q_lc * 10
    end
    return score_subseq(q_lc, word_lc)
end

----------------------------------------------------------------------
-- Word collection
----------------------------------------------------------------------

local function collect_screen_words(doc, screen_h)
    local ok, raw = pcall(WordSource.collect_words, doc, screen_h)
    if not ok or not raw then return {} end

    local seen, out = {}, {}
    for _, w in ipairs(raw) do
        local text = strip_punct(w.text)
        if not skip_word(text) then
            local key = Utf8Proc.lowercase(text)
            if not seen[key] then
                seen[key] = true
                table.insert(out, {
                    text = text,
                    lc   = key,
                    hint = word_hint(text),
                    xp0  = w.xp0,
                    xp1  = w.xp1,
                    sbox = w.sbox,
                })
            end
        end
    end
    table.sort(out, function(a, b) return a.lc < b.lc end)
    return out
end

----------------------------------------------------------------------
-- Dialog widget
----------------------------------------------------------------------

local WordSearchWidget = FocusManager:extend{
    is_always_active = true,
    words = nil,   -- list of word items from collect_screen_words
    ui    = nil,
}

function WordSearchWidget:init()
    self.layout    = {}
    self._filtered = {}
    self._selected = 1

    local screen_w = Screen:getWidth()
    local screen_h = Screen:getHeight()
    local w        = math.floor(screen_w * 0.60)
    local inner_w  = w - 2 * Size.border.window

    self.title_bar = TitleBar:new{
        width            = w,
        align            = "left",
        with_bottom_line = true,
        title            = _("Look up word on screen"),
        subtitle         = T(_("%1 words  |  up/dn select  |  Enter=dict  |  hold=AI  |  ✗/?=rare"), #self.words),
        close_callback   = function() UIManager:close(self) end,
        show_parent      = self,
    }

    local function on_edit()
        if not self.input_widget then return end
        self:_filter(self.input_widget:getText() or "")
    end

    local function on_enter()
        local item = self._filtered[self._selected]
        if item then self:_lookup(item) end
    end

    self.input_widget = InputText:new{
        text           = "",
        hint           = _("Type to filter…"),
        face           = Font:getFace("infont"),
        width          = inner_w - 2 * Size.padding.large,
        height         = nil,
        scroll         = false,
        focused        = true,
        parent         = self,
        edit_callback  = on_edit,
        enter_callback = on_enter,
    }
    table.insert(self.layout, { self.input_widget })

    local menu_h  = math.floor(screen_h * 0.35)

    self.menu = Menu:new{
        title           = nil,
        no_title        = true,
        is_borderless   = true,
        is_popout       = false,
        item_table      = {},
        width           = inner_w,
        height          = menu_h,
        single_line     = true,
        items_per_page  = 14,
        items_font_size = Menu.getItemFontSize(14),
        show_parent     = self,
        close_callback  = function() UIManager:close(self) end,
    }

    self.menu.onMenuChoice = function(_menu, item)
        if item._word then self:_lookup(item._word) end
    end

    self.menu.onMenuHoldChoice = function(_menu, item)
        if item._word then self:_lookup_ai(item._word) end
    end

    local vgroup = VerticalGroup:new{
        align = "left",
        self.title_bar,
        FrameContainer:new{
            bordersize     = 0,
            padding        = Size.padding.large,
            padding_top    = Size.padding.default,
            padding_bottom = Size.padding.default,
            self.input_widget,
        },
        VerticalSpan:new{ width = Size.padding.small },
        self.menu,
    }

    self.dialog_frame = FrameContainer:new{
        radius     = Size.radius.window,
        padding    = 0,
        margin     = 0,
        bordersize = Size.border.window,
        background = Blitbuffer.COLOR_WHITE,
        vgroup,
    }

    local top_pad = math.floor(screen_h * 0.20)
    self[1] = CenterContainer:new{
        dimen          = Screen:getSize(),
        ignore_if_over = "height",
        VerticalGroup:new{
            align = "center",
            VerticalSpan:new{ width = top_pad },
            self.dialog_frame,
        },
    }

    self.key_events.CloseWordSearch = { { "Back" } }
    self.key_events.CloseWordSearchE = { { "Esc" } }
    -- Bind Up/Down directly, same pattern as CommandPaletteWidget.
    -- FocusManager only routes arrows via onFocusMove on DPad devices;
    -- direct key_events works on keyboard devices too.
    self.key_events.WordSearchUp   = { { "Up" } }
    self.key_events.WordSearchDown = { { "Down" } }

    -- Start empty; list populates on first keystroke.
    self:_render()
end

function WordSearchWidget:onWordSearchUp()
    self:_moveSelection(-1)
    return true
end

function WordSearchWidget:onWordSearchDown()
    self:_moveSelection(1)
    return true
end

function WordSearchWidget:_filter(query)
    local q = Utf8Proc.lowercase(query or "")
    if q == "" then
        self._filtered = {}
        -- empty query → show nothing, wait for typing
    else
        local scored = {}
        for _, w in ipairs(self.words) do
            local s = score_word(q, w.lc)
            if s > 0 then
                table.insert(scored, { word = w, score = s })
            end
        end
        table.sort(scored, function(a, b)
            if a.score ~= b.score then return a.score > b.score end
            return a.word.lc < b.word.lc
        end)
        self._filtered = {}
        for _, s in ipairs(scored) do
            table.insert(self._filtered, s.word)
        end
    end
    self._selected = 1
    self:_render()
end

function WordSearchWidget:_render()
    local n = #self._filtered
    if n == 0 then
        local query = self.input_widget and self.input_widget:getText() or ""
        local sub = query == ""
            and T(_("%1 words — type to search"), #self.words)
            or  T(_("No matches for '%1'"), query)
        self.menu:switchItemTable(nil, {}, nil, nil, sub)
        return
    end
    if self._selected < 1 then self._selected = 1 end
    if self._selected > n then self._selected = n end
    local display = {}
    for i, w in ipairs(self._filtered) do
        local prefix = (i == self._selected) and SELECTED_PREFIX or UNSELECTED_PREFIX
        display[i] = {
            text      = prefix .. w.text,
            mandatory = w.hint or "",
            bold      = (i == self._selected) or nil,
            _word     = w,
        }
    end
    local sub = T(_("%1/%2  #%3"), n, #self.words, self._selected)
    self.menu:switchItemTable(nil, display, self._selected, nil, sub)
end

function WordSearchWidget:_moveSelection(delta)
    local n = #self._filtered
    if n == 0 then return end
    self._selected = math.max(1, math.min(n, self._selected + delta))
    self:_render()
end

function WordSearchWidget:_lookup(w)
    UIManager:close(self)
    local dict = self.ui and self.ui.dictionary
    if not dict then
        UIManager:show(InfoMessage:new{ text = _("Dictionary not available.") })
        return
    end
    local sboxes = w.sbox and { w.sbox } or nil
    dict:onLookupWord(w.text, false, sboxes, self.ui.highlight)
end

function WordSearchWidget:_lookup_ai(w)
    UIManager:close(self)
    local assistant = self.ui and self.ui.assistant
    if not assistant or not assistant.querier then
        UIManager:show(InfoMessage:new{ text = _("AI assistant not available.") })
        return
    end
    local ok_v, ChatGPTViewer = pcall(require, "assistant_viewer")
    if not ok_v then
        UIManager:show(InfoMessage:new{ text = _("AI assistant not available.") })
        return
    end

    -- Collect word-boundary xpointers for all visible page words.
    -- Both endpoints come from the same CRengine word-navigation API so
    -- getTextFromXPointers accepts them. Never mix with getXPointer() which
    -- returns a scroll-marker xpointer of a different internal type.
    local doc = self.ui and self.ui.document
    local passage = w.text
    if doc and not doc.info.has_pages then
        local ok_raw, raw = pcall(WordSource.collect_words, doc, Screen:getHeight())
        if ok_raw and raw and #raw > 0 then
            local ok_p, p = pcall(function()
                return doc:getTextFromXPointers(raw[1].xp0, raw[#raw].xp1)
            end)
            if ok_p and p and p ~= "" then passage = p end
        end
    end

    local lang = assistant.ui_language or "English"
    local messages = {
        {
            role    = "system",
            content = "You are a concise dictionary. Give the definition or translation of the word. No literary analysis, no thematic interpretation, no commentary on character or style.",
        },
        {
            role    = "user",
            content = 'Define "' .. w.text .. '" as used in the passage below. '
                   .. 'Answer in ' .. lang .. '. '
                   .. 'Definition first. Only add one short sentence of context if the word is used in an unusual or non-standard way — otherwise omit context entirely.'
                   .. '\n\nPassage: ' .. passage,
        },
    }

    local ret, err = assistant.querier:query(messages, _("Looking up…"))
    if err then assistant.querier:showError(err); return end

    UIManager:show(ChatGPTViewer:new{
        assistant = assistant,
        ui        = self.ui,
        title     = _("Dictionary (AI)"),
        text      = "**" .. w.text .. "**\n\n" .. (ret or ""),
    })
end

function WordSearchWidget:onCloseWordSearch()
    UIManager:close(self)
    return true
end
WordSearchWidget.onCloseWordSearchE = WordSearchWidget.onCloseWordSearch

function WordSearchWidget:onCloseWidget()
    if self.input_widget and self.input_widget.onCloseWidget then
        self.input_widget:onCloseWidget()
    end
end

----------------------------------------------------------------------
-- Sub-controller (InputContainer in active_widgets)
----------------------------------------------------------------------

local WordSearch = InputContainer:extend{
    name = "keyreader_wordsearch",
}

local function input_is_active()
    local stack = UIManager._window_stack
    if not stack or #stack == 0 then return false end
    local function has_input(widget, seen)
        if not widget or type(widget) ~= "table" then return false end
        seen = seen or {}
        if seen[widget] then return false end
        seen[widget] = true
        if widget.focused and widget.charlist then return true end
        for _, c in ipairs(widget) do
            if has_input(c, seen) then return true end
        end
        return false
    end
    return has_input(stack[#stack].widget)
end

function WordSearch:onShowWordSearch()
    if input_is_active() then return false end
    if not (self.ui and self.ui.document and self.ui.rolling) then return false end

    local screen_h = Screen:getHeight()
    local words    = collect_screen_words(self.ui.document, screen_h)

    if #words == 0 then
        UIManager:show(InfoMessage:new{ text = _("No words found on this page.") })
        return true
    end

    UIManager:show(WordSearchWidget:new{
        words = words,
        ui    = self.ui,
    })
    return true
end

function WordSearch:getMenuItems()
    return {
        {
            text = _("Word search  [Shift+D]"),
            callback = function() self:onShowWordSearch() end,
        },
    }
end

function WordSearch:init()
    self.key_events = {
        ShowWordSearch = { { "D" } },
    }
    if self.ui and self.ui.active_widgets then
        table.insert(self.ui.active_widgets, self)
    end
end

return WordSearch
