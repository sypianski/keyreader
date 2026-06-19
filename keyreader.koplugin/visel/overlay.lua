--[[
ViselOverlay — visual sentence/word picker (display-only widget).

All key handling is in controller.lua (Visel), which is in active_widgets and
calls this overlay's methods directly.  This widget only paints itself.

States:
  "picking"  — sentence highlighted, waiting for confirmation
  "acting"   — confirmed, waiting for action (highlight/copy/dict)
  "empty"    — no sentences found on screen
]]

local Blitbuffer     = require("ffi/blitbuffer")
local Device         = require("device")
local Event          = require("ui/event")
local Geom           = require("ui/geometry")
local InfoMessage    = require("ui/widget/infomessage")
local InputContainer = require("ui/widget/container/inputcontainer")
local TextWidget     = require("ui/widget/textwidget")
local UIManager      = require("ui/uimanager")
local util           = require("util")
local _              = require("gettext")
local Screen         = Device.screen

local WordSource = require("visel.wordsource")
local shape      = require("visel.shape")

local STATUS_FACE    = require("ui/font"):getFace("infofont", 14)
local LABEL_FACE     = require("ui/font"):getFace("infofont", 12)
local FLASH_NUM_FACE = require("ui/font"):getFace("infofont", 9)
local FLASH_BUF_FACE = require("ui/font"):getFace("infofont", 20)

-- Label letters MUST exclude any key bound to a Visel sentence-mode action,
-- else the action fires before the label-jump dispatch.  Currently in Visel:
--   F=highlight  D=dict  E=AI  C=yank  Y=yank  V=vortuyo  N=note
--   T=extend    A=trim   X=delete-hl  W=word-mode  I=page-flash
-- Colemak order leads with the left hand (one-hand reading) — safe left
-- letters first, then safe right letters.  R is free (note moved to N-only);
-- J is free (book info via keyremap fires only outside Visel).
local LABEL_ORDERS = {
    colemak = "rsqpgzbhjlukmo",
    qwerty  = "asdfhjklertuiopzcvbnm",
}

local ViselOverlay = InputContainer:extend{
    name    = "visel_overlay",
    doc     = nil,
    ui      = nil,
    mode    = "word",  -- "word" | "sent"
}

----------------------------------------------------------------------
-- Init
----------------------------------------------------------------------

function ViselOverlay:init()
    self.dimen = Geom:new{ x = 0, y = 0,
                           w = Screen:getWidth(), h = Screen:getHeight() }
    self.covers_fullscreen = false

    -- The overlay sits on top of the UIManager window stack, so its
    -- key_events are consulted before the controller's active_widgets
    -- handlers.  We bind Return/Enter/Space ONLY to dismiss the resolved
    -- (post-flash / post-Vortuyo) panel; in every other state these
    -- handlers return false so the controller keeps its normal behaviour.
    -- NOTE: on the SDL build the Enter key (keycode 13) emits the key name
    -- "Press", NOT "Return"/"Enter" (see device/sdl/event_map_sdl2.lua) —
    -- that's why Enter never dismissed before.  Bind all three.
    self.key_events = {
        OvResolvedConfirm = { { "Return" }, { "Enter" }, { "Press" } },
        OvResolvedSpace   = { { " " } },
    }

    self.state      = "picking"
    self.focus      = "none"  -- "none" | "sent" | "hl"
    self.head       = 0      -- sentence anchor (0 = none)
    self.tail       = 0      -- sentence tail
    self.lo         = nil
    self.hi         = nil
    self.num_buf        = ""   -- digit buffer for jump-by-number / flash label
    -- settings
    self.label_style    = self.label_style or "letters"
    self.label_order    = self.label_order or "colemak"
    -- word mode
    self.word_mode      = false
    self.page_flash     = self.page_flash or false  -- page-wide flash (F binding)
    self.word_walk      = self.word_walk or false
    self.ww_word        = nil
    self.flash_buf      = ""   -- typed prefix for flash search
    self.flash_candidates = nil -- indices into word_items (word flash) or raw_words (page flash)
    self.resolved_word        = nil -- original-case text of the just-resolved word, shown centred on the 2nd line
    self.resolved_definition  = nil -- definition/gloss for resolved word; takes over the 2nd line when set
    self._vortuyo_token       = nil  -- per-lookup cancel/rollback record (Escape discards, Enter/Space keeps)
    self.resolved_loading     = false -- true while a Vortuyo gloss is being generated (animated dots next to word)
    self._loading_frame       = 0    -- 0..3, current dot count for the loading animation
    self._loading_anim_running = false
    self.sent_idx   = nil    -- sentence index currently browsed in word mode
    self.word_items = nil    -- word_list of that sentence
    self.word_head  = nil    -- word anchor
    self.word_tail  = nil    -- word tail
    -- on-page highlights (right margin labels)
    self.hl_items   = {}     -- { ann, boxes, sbox } sorted by y
    self.hl_cur     = 0      -- 0 = none focused
    -- RTL: reverse ↔ direction for right-to-left scripts
    local rtl_langs = { ar=true, he=true, fa=true, ur=true }
    local ok_p, props = pcall(function() return self.ui.document:getProps() end)
    local lang_raw = (ok_p and props and props.language) or ""
    local lang_base = lang_raw:lower():match("^([a-z]+)") or ""
    self.is_rtl = rtl_langs[lang_base] or false

    local screen_h = Screen:getHeight()
    local ok_w, words = pcall(WordSource.collect_words, self.doc, screen_h)
    local raw_words = (ok_w and words) or {}
    self.raw_words = raw_words

    if self.mode == "sent" then
        local ok_s, sents = pcall(WordSource.collect_sentences_from_words, raw_words)
        self.items = (ok_s and sents) or {}
    else
        self.items = raw_words
    end

    if #self.items == 0 then
        self.state = "empty"
    else
        -- Complete first sentence if the page starts mid-sentence.
        self._first_complete = 1
        if self.mode == "sent" and #self.items > 0 and #raw_words > 0 then
            local ok_clean, page_clean = pcall(
                WordSource.page_starts_at_boundary, self.doc)
            if ok_clean and not page_clean then
                local ok_start, start_xp = pcall(
                    WordSource.find_sentence_start, self.doc, raw_words[1].xp0)
                if ok_start and start_xp then
                    self.items[1].xp0 = start_xp
                    self.items[1]._extends_before = true
                elseif #self.items > 1 then
                    for wi = 1, #raw_words - 1 do
                        if raw_words[wi].sent_end then
                            local bxp = raw_words[wi + 1].xp0
                            for si, sent in ipairs(self.items) do
                                if sent.xp0 == bxp then
                                    self._first_complete = si; break
                                end
                            end
                            if self._first_complete > 1 then break end
                        end
                    end
                end
            end
        end
        -- Extend last sentence if it continues off-screen.
        if self.mode == "sent" and #self.items > 0 and #raw_words > 0 then
            local lw    = raw_words[#raw_words]
            local inter = lw.inter or ""
            local has_end = inter:find("[%.!%?]")
                         or inter:find("\xD8\x9F")  -- ؟
                         or inter:find("\xDB\x94")  -- ۔
                         or inter:find("\n")
            if not has_end and lw.next_xp0 then
                local ok, end_xp1 = pcall(
                    WordSource.find_sentence_end, self.doc, lw.next_xp0, lw.xp0)
                if ok and end_xp1 then
                    self.items[#self.items].xp1 = end_xp1
                    self.items[#self.items]._extends_after = true
                end
            end
        end
        -- Start neutral: no sentence selected, no highlight.
    end
    self:_collect_highlights()
    if self.word_walk and self.raw_words and #self.raw_words > 0 then
        local w = self.raw_words[1]
        self.ww_word = self:_ww_word_from_xp(w.xp0)
        self:_ww_sync()
    end
end

function ViselOverlay:_collect_highlights()
    local anns = self.ui and self.ui.annotation and self.ui.annotation.annotations
    if not anns then return end
    local sh = Screen:getHeight()
    for _, ann in ipairs(anns) do
        if ann.pos0 and ann.pos1 then
            local ok, boxes = pcall(function()
                return self.doc:getScreenBoxesFromPositions(ann.pos0, ann.pos1, true)
            end)
            if ok and boxes and #boxes > 0 then
                local on_screen, min_y, sbox = false, math.huge, nil
                for _, b in ipairs(boxes) do
                    if b.y < sh and b.y + b.h > 0 then
                        on_screen = true
                        if b.y < min_y then min_y = b.y; sbox = b end
                    end
                end
                if on_screen and sbox then
                    table.insert(self.hl_items, { ann = ann, boxes = boxes, sbox = sbox })
                end
            end
        end
    end
    table.sort(self.hl_items, function(a, b) return a.sbox.y < b.sbox.y end)
end

function ViselOverlay:_sync()
    if self.head == 0 or self.tail == 0 then
        self.lo = nil; self.hi = nil; return
    end
    local h = self.items[self.head]
    local t = self.items[self.tail]
    if h and t then self.lo = h.xp0; self.hi = t.xp1 end
end

function ViselOverlay:_focus_sent(idx)
    idx = idx or self._first_complete or 1
    if idx < 1 then idx = 1 end
    if idx > #self.items then idx = #self.items end
    self.focus  = "sent"
    self.head   = idx
    self.tail   = idx
    self.hl_cur = 0
    self:_sync()
end

function ViselOverlay:_focus_hl(idx)
    if #self.hl_items == 0 then return end
    if idx < 1 then idx = 1 end
    if idx > #self.hl_items then idx = #self.hl_items end
    self.focus  = "hl"
    self.hl_cur = idx
    self.lo     = nil; self.hi = nil
    self.head   = 0; self.tail = 0
end

function ViselOverlay:_refresh()
    -- Dirty everything so the reader repaints clean text before we apply
    -- our invertRect on top.  Without this, consecutive inverts accumulate.
    UIManager:setDirty("all", "ui")
end


----------------------------------------------------------------------
-- Drawing
----------------------------------------------------------------------

local SEL_RADIUS = shape.SEL_RADIUS
local SEL_BOW    = shape.SEL_BOW
local SEL_PAD    = shape.SEL_PAD

local draw_shaped_box = shape.draw_shaped_box
local draw_boxes      = shape.draw_boxes

function ViselOverlay:paintTo(bb, x, y)
    if self.word_walk and self.ww_word then
        local s = self:_ww_fragment_sbox()
        if s then self:_draw_word_underline(bb, x, y, { s }) end
    elseif self.lo and self.hi then
        local ok, boxes = pcall(function()
            return self.doc:getScreenBoxesFromPositions(self.lo, self.hi, true)
        end)
        if ok and boxes and #boxes > 0 then
            if self:_is_single_word_selection() then
                self:_draw_word_underline(bb, x, y, boxes)
            else
                draw_boxes(bb, x, y, boxes)
            end
        end
    end
    self:_draw_labels(bb, x, y)
    self:_draw_hl_labels(bb, x, y)
    self:_draw_word_flash(bb, x, y)
    self:_draw_status(bb, x, y)
end

-- True when the active selection is a single word (word_walk, or word_mode
-- with head == tail, including the just-resolved flash state).
function ViselOverlay:_is_single_word_selection()
    if self.word_walk then return true end
    if self.word_mode and self.word_head and self.word_tail
            and self.word_head == self.word_tail then
        return true
    end
    return false
end

-- Underline a single word (one or two boxes, e.g. hyphenated split).
function ViselOverlay:_draw_word_underline(bb, ox, oy, boxes)
    for _, b in ipairs(boxes) do
        if b.w > 0 and b.h > 0 then
            local thickness = 3
            local ul_y = oy + b.y + b.h - thickness
            bb:paintRect(ox + b.x, ul_y, b.w, thickness, Blitbuffer.COLOR_BLACK)
        end
    end
end

function ViselOverlay:_draw_labels(bb, ox, oy)
    if self.mode ~= "sent" or self.word_mode or self.page_flash or self.word_walk then return end
    if self.state == "empty" then return end
    local sh = Screen:getHeight()

    -- Consistent page left margin: smallest sbox.x across all sentences.
    -- Labels are centred inside the strip [ox, ox+page_left].
    local page_left = nil
    for _, sent in ipairs(self.items) do
        if sent.sbox and (not page_left or sent.sbox.x < page_left) then
            page_left = sent.sbox.x
        end
    end
    if not page_left or page_left < 8 then return end

    local letters = LABEL_ORDERS[self.label_order] or LABEL_ORDERS.colemak
    -- Pre-compute cy for each label so we can detect same-line pairs.
    local entries = {}
    for i, sent in ipairs(self.items) do
        local sbox = sent.sbox
        if sbox and sbox.y >= 0 and sbox.y < sh then
            local lbl
            if self.label_style == "letters" then
                lbl = (letters:sub(i, i) or ""):upper()
                if lbl == "" then lbl = tostring(i) end
            else
                lbl = (#self.items > 9 and i < 10) and ("0" .. i) or tostring(i)
            end
            table.insert(entries, {
                idx = i, sbox = sbox, lbl = lbl,
                cy  = oy + sbox.y + math.floor(sbox.h / 2),
            })
        end
    end
    -- Offset labels that share the same line (within half line-height).
    for ei = 2, #entries do
        local prev, cur = entries[ei - 1], entries[ei]
        if math.abs(cur.cy - prev.cy) < prev.sbox.h * 0.6 then
            local off = math.floor(prev.sbox.h * 0.35)
            prev.cy = prev.cy - off
            cur.cy  = cur.cy  + off
        end
    end
    for _, e in ipairs(entries) do
        local active = (e.idx >= self.head and e.idx <= self.tail)
        local tw = TextWidget:new{
            text    = e.lbl,
            face    = LABEL_FACE,
            fgcolor = active and Blitbuffer.COLOR_WHITE or Blitbuffer.COLOR_BLACK,
        }
        local sz  = tw:getSize()
        local pad = 4
        local r   = math.min(
            math.floor(math.max(sz.w, sz.h) / 2) + pad,
            math.floor(page_left / 2) - 2)
        if r >= 4 then
            local cx = ox + math.floor(page_left / 2)
            if active then
                bb:paintCircle(cx, e.cy, r, Blitbuffer.COLOR_BLACK, r)
            else
                bb:paintCircle(cx, e.cy, r,     Blitbuffer.COLOR_BLACK, r)
                bb:paintCircle(cx, e.cy, r - 2, Blitbuffer.COLOR_WHITE, r - 2)
            end
            tw:paintTo(bb, cx - math.floor(sz.w / 2), e.cy - math.floor(sz.h / 2))
        end
        tw:free()
    end
end

function ViselOverlay:_draw_hl_labels(bb, ox, oy)
    if #self.hl_items == 0 then return end
    if self.word_mode or self.page_flash or self.word_walk then return end
    local sh = Screen:getHeight()
    local sw = Screen:getWidth()
    local page_right = 0
    for _, item in ipairs(self.hl_items) do
        for _, b in ipairs(item.boxes) do
            local edge = b.x + b.w
            if edge > page_right then page_right = edge end
        end
    end
    local margin = sw - page_right
    if margin < 8 then return end

    for i, item in ipairs(self.hl_items) do
        local sbox = item.sbox
        if sbox.y >= 0 and sbox.y < sh then
            local active = (i == self.hl_cur)
            local lbl = (#self.hl_items > 9 and i < 10) and ("0"..i) or tostring(i)
            local tw = TextWidget:new{
                text    = lbl,
                face    = LABEL_FACE,
                fgcolor = active and Blitbuffer.COLOR_WHITE or Blitbuffer.COLOR_BLACK,
            }
            local sz = tw:getSize()
            local r  = math.min(
                math.floor(math.max(sz.w, sz.h) / 2) + 4,
                math.floor(margin / 2) - 2)
            if r >= 4 then
                local cx = ox + page_right + math.floor(margin / 2)
                local cy = oy + sbox.y + math.floor(sbox.h / 2)
                bb:paintCircle(cx, cy, r, Blitbuffer.COLOR_BLACK, r)
                if not active then
                    bb:paintCircle(cx, cy, r - 2, Blitbuffer.COLOR_WHITE, r - 2)
                end
                tw:paintTo(bb, cx - math.floor(sz.w / 2), cy - math.floor(sz.h / 2))
            end
            tw:free()
            if active then
                draw_boxes(bb, ox, oy, item.boxes)
            end
        end
    end
end

function ViselOverlay:_draw_word_flash(bb, ox, oy)
    if not self.flash_candidates then return end
    if not self.word_mode and not self.page_flash then return end
    local pool  = self.page_flash and self.raw_words or self.word_items
    local total = #self.flash_candidates
    if total == 0 then return end
    for rank, wi in ipairs(self.flash_candidates) do
        local w = pool and pool[wi]
        if w and w.sbox then
            local sbox = w.sbox
            -- Underline the candidate word (2px bar at baseline)
            local ul_y = oy + sbox.y + sbox.h - 2
            bb:paintRect(ox + sbox.x, ul_y, sbox.w, 2, Blitbuffer.COLOR_BLACK)
            -- Black circle with white digit, centred on the underline
            local lbl = (total > 9 and rank < 10) and ("0" .. rank) or tostring(rank)
            local tw  = TextWidget:new{
                text    = lbl,
                face    = FLASH_NUM_FACE,
                bold    = true,
                fgcolor = Blitbuffer.COLOR_WHITE,
            }
            local sz = tw:getSize()
            local r  = math.floor(math.max(sz.w, sz.h) / 2) + 2
            local cx = ox + sbox.x + math.floor(sbox.w / 2)
            local cy = ul_y + 1  -- circle straddles the underline
            bb:paintCircle(cx, cy, r, Blitbuffer.COLOR_BLACK, r)
            tw:paintTo(bb, cx - math.floor(sz.w / 2), cy - math.floor(sz.h / 2))
            tw:free()
        end
    end
end

function ViselOverlay:_draw_status(bb, ox, oy)
    local txt
    if self.state == "empty" then
        txt = "SENT \xC2\xB7 no sentences \xC2\xB7 Esc quit"
    elseif self.state == "picking" then
        if self.page_flash then
            if self.flash_buf ~= "" then
                txt = "FLASH \xC2\xB7 BS undo \xC2\xB7 Esc cancel"
            else
                txt = ("FLASH \xC2\xB7 type to search %d words \xC2\xB7 Esc quit"):format(
                    #self.raw_words)
            end
        elseif self.word_walk then
            txt = "WALK \xC2\xB7 D dict \xC2\xB7 V vortuyo \xC2\xB7 E ai \xC2\xB7 F hl \xC2\xB7 Y cp \xC2\xB7 Esc quit"
        elseif self.word_mode then
            local range = (self.word_head == self.word_tail)
                and tostring(self.word_head)
                or  (self.word_head .. "-" .. self.word_tail)
            if self.flash_buf ~= "" then
                txt = ("WORD %s/%d \xC2\xB7 BS undo \xC2\xB7 Esc cancel"):format(
                    range, #self.word_items)
            elseif self.resolved_word then
                txt = ("WORD %s/%d \xC2\xB7 D dict \xC2\xB7 V vortuyo \xC2\xB7 E ai \xC2\xB7 X del \xC2\xB7 Enter/Space/Esc done"):format(
                    range, #self.word_items)
            else
                txt = ("WORD %s/%d \xC2\xB7 type flash \xC2\xB7 D dict \xC2\xB7 V vortuyo \xC2\xB7 E ai \xC2\xB7 F hl \xC2\xB7 Y cp \xC2\xB7 W sent"):format(
                    range, #self.word_items)
            end
        else
            local buf = (self.num_buf ~= "") and (" #" .. self.num_buf .. "_") or ""
            local hl_n = #self.hl_items
            if self.focus == "hl" and self.hl_cur > 0 and self.hl_items[self.hl_cur] then
                local ann = self.hl_items[self.hl_cur].ann
                local note = (ann.note and ann.note ~= "") and " [note]" or ""
                txt = ("HL %d/%d%s \xC2\xB7 Ret view \xC2\xB7 N note \xC2\xB7 X del \xC2\xB7 \xE2\x86\x94 sent \xC2\xB7 0 clear"):format(
                    self.hl_cur, hl_n, note)
            elseif self.focus == "sent" then
                local ext = ""
                local h = self.items[self.head]
                local t = self.items[self.tail]
                if h and h._extends_before then ext = "\xE2\x86\x91" end
                if t and t._extends_after  then ext = ext .. "\xE2\x86\x93" end
                if ext ~= "" then ext = " " .. ext end
                local hl_hint = hl_n > 0 and (" \xC2\xB7 \xE2\x86\x94 " .. hl_n .. " hl") or ""
                txt = ("SENT %d/%d%s%s \xC2\xB7 F hl \xC2\xB7 E ai \xC2\xB7 Y cp \xC2\xB7 W word%s"):format(
                    self.head, #self.items, ext, buf, hl_hint)
            else
                local hints = {}
                table.insert(hints, #self.items .. " sent")
                if hl_n > 0 then table.insert(hints, hl_n .. " hl") end
                txt = "SELECT \xC2\xB7 letter=sent \xC2\xB7 #=hl \xC2\xB7 \xE2\x86\x95 move \xC2\xB7 \xE2\x86\x94 switch \xC2\xB7 " .. table.concat(hints, " \xC2\xB7 ")
            end
        end
    end
    local sw      = Screen:getWidth()
    local TOP_PAD = 18
    local BOT_PAD = 7
    local LINE_GAP = 4

    -- Segment txt into styled tokens:
    --   first word = mode         → bold + italic
    --   isolated uppercase letter = key shortcut → bold + lowercase
    --   everything else           → normal
    local mode_txt = (txt or ""):match("^(%S+)") or ""
    local rest_txt = (txt or ""):match("^%S+(.*)") or ""
    local segs = { {t=mode_txt, bold=true, italic=true} }
    local buf  = ""
    for i = 1, #rest_txt do
        local c    = rest_txt:sub(i, i)
        local prev = i > 1           and rest_txt:sub(i-1, i-1) or ""
        local nxt  = i < #rest_txt   and rest_txt:sub(i+1, i+1) or ""
        if c:match("[A-Z]") and not prev:match("[a-zA-Z]") and not nxt:match("[a-zA-Z]") then
            if buf ~= "" then table.insert(segs, {t=buf,      bold=false, italic=false}); buf="" end
            table.insert(segs,                   {t=c:lower(), bold=true,  italic=false})
        else
            buf = buf .. c
        end
    end
    if buf ~= "" then table.insert(segs, {t=buf, bold=false, italic=false}) end

    local widgets = {}
    local total_w, total_h = 0, 0
    for _, seg in ipairs(segs) do
        local tw = TextWidget:new{
            text=seg.t, face=STATUS_FACE, bold=seg.bold, italic=seg.italic,
            fgcolor=Blitbuffer.COLOR_BLACK,
        }
        local sz = tw:getSize()
        table.insert(widgets, {tw=tw, w=sz.w, h=sz.h})
        total_w = total_w + sz.w
        if sz.h > total_h then total_h = sz.h end
    end

    local bar_h  = TOP_PAD + total_h + LINE_GAP + 2 + BOT_PAD

    -- Second-line flash pane. Three sub-modes:
    --   typing   (flash_buf ≠ "")          : [N words] | [typed letters]
    --   resolved (resolved_word, buf == "") : centred resolved word
    --   idle     (nothing typed yet)        : pane hidden (sec_h = 0)
    local SEC_TOP_PAD = 6
    local SEC_BOT_PAD = 8
    local in_flash_mode = (self.page_flash or self.word_mode) and not self.word_walk
    local show_typing   = in_flash_mode and self.flash_buf ~= ""
    local show_resolved = in_flash_mode and self.flash_buf == "" and self.resolved_word
    local sec_h, letter_h = 0, 0
    if show_typing or show_resolved then
        local probe = TextWidget:new{
            text="M", face=FLASH_BUF_FACE, bold=true,
            fgcolor=Blitbuffer.COLOR_BLACK,
        }
        letter_h = probe:getSize().h
        probe:free()
        sec_h = SEC_TOP_PAD + letter_h + SEC_BOT_PAD
    end

    bb:paintRect(ox, oy, sw, bar_h + sec_h, Blitbuffer.COLOR_WHITE)

    -- Panel band = the centred middle 70% of the body-text column.  Content
    -- (mode line, separator rule, second line) aligns to this band, not to
    -- the screen edge.
    local text_left  = ox
    local text_right = ox + sw
    do
        local minx, maxr = nil, nil
        if self.raw_words then
            for _, w in ipairs(self.raw_words) do
                if w.sbox then
                    if not minx or w.sbox.x < minx then minx = w.sbox.x end
                    local r = w.sbox.x + w.sbox.w
                    if not maxr or r > maxr then maxr = r end
                end
            end
        end
        if minx and minx > 0 then text_left  = ox + minx end
        if maxr then text_right = ox + maxr end
    end
    local text_w     = text_right - text_left
    local panel_w    = math.floor(text_w * 0.7)
    local panel_left = text_left + math.floor((text_w - panel_w) / 2)
    local panel_right = panel_left + panel_w

    -- First line is ALWAYS centred on the band's centre and may extend past
    -- the 70% band when long.  The separator rule grows with it (whichever
    -- is wider, the band or the mode text), so the line always underlines
    -- the full first line.  The lower line still obeys the 70% band.
    local band_center = math.floor((panel_left + panel_right) / 2)
    local cx = band_center - math.floor(total_w / 2)
    for _, entry in ipairs(widgets) do
        entry.tw:paintTo(bb, cx, oy + TOP_PAD)
        cx = cx + entry.w
        entry.tw:free()
    end

    local rule_w = math.max(panel_w, total_w)
    local rule_x = band_center - math.floor(rule_w / 2)
    bb:paintRect(rule_x, oy + TOP_PAD + total_h + LINE_GAP, rule_w, 2, Blitbuffer.COLOR_BLACK)

    if show_typing or show_resolved then
        -- Lower line: searched word on the LEFT of the band; on the RIGHT,
        -- right-aligned to panel_right, the match count (typing) / animated
        -- dots (generating) / definition (resolved).
        local text_y = oy + bar_h + SEC_TOP_PAD
        local GAP    = 12

        local left_str = show_typing and self.flash_buf or self.resolved_word
        local wd = TextWidget:new{
            text=left_str, face=FLASH_BUF_FACE, bold=true,
            fgcolor=Blitbuffer.COLOR_BLACK,
            max_width=math.max(math.floor(panel_w * 0.6), 40),
            truncate_with_ellipsis=true,
        }
        local word_w = wd:getSize().w
        wd:paintTo(bb, panel_left, text_y)
        wd:free()
        local right_min = panel_left + word_w + GAP  -- right content starts after here

        if show_typing then
            local count = self.flash_candidates and #self.flash_candidates or 0
            local rw = TextWidget:new{
                text=("%d words"):format(count), face=FLASH_BUF_FACE, bold=false,
                fgcolor=Blitbuffer.COLOR_BLACK,
            }
            local rcw = rw:getSize().w
            rw:paintTo(bb, panel_right - rcw, text_y)
            rw:free()
        elseif self.resolved_loading then
            -- Dots are right-aligned at panel_right and grow LEFTWARD as the
            -- frame count increases, so the rightmost dot stays fixed and the
            -- animation runs to the left.
            local n  = self._loading_frame or 0
            local dw = TextWidget:new{
                text=("."):rep(n), face=FLASH_BUF_FACE, bold=true,
                fgcolor=Blitbuffer.COLOR_BLACK,
            }
            local dww = dw:getSize().w
            dw:paintTo(bb, panel_right - dww, text_y)
            dw:free()
        elseif self.resolved_definition then
            local avail = math.max(panel_right - right_min, 24)
            local df = TextWidget:new{
                text=self.resolved_definition, face=FLASH_BUF_FACE, bold=false,
                fgcolor=Blitbuffer.COLOR_BLACK,
                max_width=avail, truncate_with_ellipsis=true,
            }
            local dfw = df:getSize().w
            df:paintTo(bb, panel_right - dfw, text_y)
            df:free()
        end
    end
end

----------------------------------------------------------------------
-- Word mode
----------------------------------------------------------------------

function ViselOverlay:_word_sync()
    local h = self.word_items[self.word_head]
    local t = self.word_items[self.word_tail]
    if h and t then self.lo = h.xp0; self.hi = t.xp1 end
end

function ViselOverlay:_ww_sync()
    if self.ww_word then
        self.lo = self.ww_word.pos0
        self.hi = self.ww_word.pos1
    end
end

function ViselOverlay:_is_split_word(word)
    if not word or not word.pos0 or not word.pos1 then return false end
    if word.segments then
        return #word.segments > 1 and word.segments[1].y ~= word.segments[#word.segments].y
    end
    local ok, segs = pcall(function()
        return self.doc:getScreenBoxesFromPositions(word.pos0, word.pos1, true)
    end)
    if not ok or not segs or #segs == 0 then return false end
    word.segments = segs
    return #segs > 1 and segs[1].y ~= segs[#segs].y
end

-- Determine correct fragment (head/tail) of a split hyphenated word from probe x position.
-- LTR: right side = head (end of line). RTL: right side = tail (start of next line).
-- Returns: word (with is_split_fragment set), eval_y for Y-clamp check.
function ViselOverlay:_resolve_split_fragment(word, x_pos)
    if not self:_is_split_word(word) then
        return word, word.sbox.y + word.sbox.h * 0.5
    end
    local right_half = x_pos > (word.sbox.x + word.sbox.w * 0.5)
    local is_head = self.is_rtl ~= right_half
    word.is_split_fragment = is_head and "head" or "tail"
    local fbox = is_head and word.segments[1] or word.segments[#word.segments]
    return word, fbox.y + fbox.h * 0.5
end

function ViselOverlay:_ww_fragment_sbox()
    local w = self.ww_word
    if not w then return nil end
    if w.is_split_fragment and w.segments and #w.segments > 0 then
        if w.is_split_fragment == "head" then return w.segments[1] end
        return w.segments[#w.segments]
    end
    return w.sbox
end

function ViselOverlay:_ww_word_from_xp(xp)
    local doc = self.doc
    local end_xp = doc:getNextVisibleWordEnd(xp)
    if not end_xp then return nil end
    local ok, boxes = pcall(function()
        return doc:getScreenBoxesFromPositions(xp, end_xp, true)
    end)
    if not ok or not boxes or #boxes == 0 then return nil end
    local sbox = Geom.boundingBox(boxes)
    if not sbox then return nil end
    local ok2, text = pcall(function()
        return doc:getTextFromXPointers(xp, end_xp)
    end)
    local word = {
        pos0 = xp, pos1 = end_xp, sbox = sbox,
        word = (ok2 and text) or "", segments = boxes,
    }
    return word
end

function ViselOverlay:_ww_snap_first()
    local screen_h = Screen:getHeight()
    local ok_w, words = pcall(WordSource.collect_words, self.doc, screen_h)
    self.raw_words = (ok_w and words) or {}
    self.items     = {}
    self.hl_items  = {}
    if #self.raw_words > 0 then
        self.ww_word = self:_ww_word_from_xp(self.raw_words[1].xp0)
    else
        self.ww_word = nil
    end
end

function ViselOverlay:_ww_move(delta)
    if self.state ~= "picking" then return end
    if not self.ww_word then return end

    if self:_is_split_word(self.ww_word) and self.ww_word.is_split_fragment then
        if delta > 0 and self.ww_word.is_split_fragment == "head" then
            self.ww_word.is_split_fragment = "tail"
            self:_ww_sync(); self:_refresh(); return
        elseif delta < 0 and self.ww_word.is_split_fragment == "tail" then
            self.ww_word.is_split_fragment = "head"
            self:_ww_sync(); self:_refresh(); return
        end
    end

    local doc = self.doc
    local cur_xp = self.ww_word.pos0
    if delta > 0 then
        local next_xp = doc:getNextVisibleWordStart(cur_xp)
        if not next_xp or next_xp == cur_xp
            or not doc:isXPointerInCurrentPage(next_xp) then
            self.ui:handleEvent(Event:new("GotoViewRel", 1))
            self:_ww_snap_first()
        else
            self.ww_word = self:_ww_word_from_xp(next_xp)
            if self.ww_word and self:_is_split_word(self.ww_word) then
                self.ww_word.is_split_fragment = "head"
            end
        end
    else
        local prev_xp = doc:getPrevVisibleWordStart(cur_xp)
        if not prev_xp or prev_xp == cur_xp
            or not doc:isXPointerInCurrentPage(prev_xp) then
            return
        end
        self.ww_word = self:_ww_word_from_xp(prev_xp)
        if self.ww_word and self:_is_split_word(self.ww_word) then
            self.ww_word.is_split_fragment = "tail"
        end
    end
    self:_ww_sync(); self:_refresh()
end

function ViselOverlay:_ww_line(delta)
    if not self.ww_word or not self.ww_word.sbox then return end
    local doc    = self.doc
    local fsbox  = self:_ww_fragment_sbox() or self.ww_word.sbox
    local target_x = fsbox.x
    local start_y  = fsbox.y + fsbox.h * 0.5
    local line_h   = fsbox.h
    local line_tol = line_h * 0.3

    local current_xp    = self.ww_word.pos0
    local target_line_y = nil
    local fallback_xp   = nil
    for _ = 1, 80 do
        local next_xp = delta > 0
            and doc:getNextVisibleWordStart(current_xp)
            or  doc:getPrevVisibleWordStart(current_xp)
        if not next_xp or next_xp == current_xp then break end
        if not doc:isXPointerInCurrentPage(next_xp) then break end
        current_xp = next_xp
        local sy = doc:getScreenPositionFromXPointer(next_xp)
        if not sy then break end
        if (delta > 0 and sy > start_y + line_tol)
            or (delta < 0 and sy < start_y - line_tol) then
            target_line_y = sy
            fallback_xp   = next_xp
            break
        end
    end
    if not target_line_y then return end

    local ok, probe = pcall(function()
        return doc:getWordFromPosition({x = target_x, y = target_line_y}, true)
    end)
    if ok and probe and probe.pos0 and probe.pos0 ~= self.ww_word.pos0 then
        local ok2, boxes = pcall(function()
            return doc:getScreenBoxesFromPositions(probe.pos0, probe.pos1, true)
        end)
        if ok2 and boxes and #boxes > 0 then
            local sbox = Geom.boundingBox(boxes)
            if sbox then
                probe.sbox = sbox; probe.segments = boxes
                local resolved, eval_y = self:_resolve_split_fragment(probe, target_x)
                if math.abs(eval_y - target_line_y) <= line_tol then
                    self.ww_word = {
                        pos0 = resolved.pos0, pos1 = resolved.pos1,
                        sbox = sbox, word = resolved.word or "",
                        segments = boxes,
                        is_split_fragment = resolved.is_split_fragment,
                    }
                    self:_ww_sync(); self:_refresh()
                    return
                end
            end
        end
    end

    if fallback_xp then
        local word = self:_ww_word_from_xp(fallback_xp)
        if word then
            self.ww_word = word
            self:_ww_sync(); self:_refresh()
        end
    end
end

function ViselOverlay:_toggle_word_mode()
    if self.state ~= "picking" then return end
    self.num_buf = ""
    if self.word_mode then
        self.word_mode = false
        self:_sync()
        self:_refresh()
    else
        if self.head ~= self.tail then return end  -- single sentence required
        if self.head == 0 then self:_focus_sent() end  -- auto-select first sentence if none chosen
        local sent = self.items[self.head]
        if not sent or not sent.word_list or #sent.word_list == 0 then return end
        self.word_mode  = true
        self.sent_idx   = self.head
        self.word_items = sent.word_list
        self.word_head  = 1
        self.word_tail  = 1
        self:_word_sync()
        self:_refresh()
    end
end

-- Tab/Shift+Tab in word mode: move the whole word selection (span preserved), wrapping at ends
function ViselOverlay:_word_move(delta)
    self:_flash_clear()
    local span = self.word_tail - self.word_head
    local n    = #self.word_items
    local new_head
    if delta > 0 and self.word_head + span >= n then
        new_head = 1                        -- last → wrap to first
    elseif delta < 0 and self.word_head <= 1 then
        new_head = math.max(1, n - span)    -- first → wrap to last
    else
        new_head = self.word_head + delta
        if new_head < 1 then new_head = 1 end
        if new_head + span > n then new_head = n - span end
        if new_head < 1 then new_head = 1 end
    end
    if new_head ~= self.word_head then
        self.word_head = new_head
        self.word_tail = new_head + span
        self:_word_sync()
        self:_refresh()
    end
end

-- →/← in word mode: extend/trim word tail (minimum one word)
function ViselOverlay:_word_extend(delta)
    self:_flash_clear()
    local new_tail = self.word_tail + delta
    if new_tail < self.word_head then new_tail = self.word_head end
    if new_tail > #self.word_items then new_tail = #self.word_items end
    if new_tail ~= self.word_tail then
        self.word_tail = new_tail
        self:_word_sync()
        self:_refresh()
    end
end

-- ↑/↓ in word mode: move to the word on the line above/below, closest in x
function ViselOverlay:_word_line(delta)
    if not self.raw_words then return end
    local cur = self.word_items[self.word_head]
    if not cur or not cur.sbox then return end
    local cy   = cur.sbox.y + cur.sbox.h / 2
    local cx   = cur.sbox.x
    local lh   = cur.sbox.h
    local target = nil

    if delta > 0 then
        -- next line: smallest center-y strictly below current
        local next_cy = nil
        for i = 1, #self.raw_words do
            local w = self.raw_words[i]
            if w.sbox then
                local wy = w.sbox.y + w.sbox.h / 2
                if wy > cy + lh / 2 then
                    if not next_cy then next_cy = wy end
                    if math.abs(wy - next_cy) < lh / 2 then
                        if not target or math.abs(w.sbox.x - cx) < math.abs(target.sbox.x - cx) then
                            target = w
                        end
                    end
                end
            end
        end
    else
        -- prev line: largest center-y strictly above current
        local prev_cy = nil
        for i = 1, #self.raw_words do
            local w = self.raw_words[i]
            if w.sbox then
                local wy = w.sbox.y + w.sbox.h / 2
                if wy < cy - lh / 2 then
                    if not prev_cy or wy > prev_cy then prev_cy = wy end
                end
            end
        end
        if prev_cy then
            for i = 1, #self.raw_words do
                local w = self.raw_words[i]
                if w.sbox then
                    local wy = w.sbox.y + w.sbox.h / 2
                    if math.abs(wy - prev_cy) < lh / 2 then
                        if not target or math.abs(w.sbox.x - cx) < math.abs(target.sbox.x - cx) then
                            target = w
                        end
                    end
                end
            end
        end
    end

    if not target then return end
    -- find the sentence and word index for the target raw word
    for si, sent in ipairs(self.items) do
        for wi, witem in ipairs(sent.word_list) do
            if witem.xp0 == target.xp0 then
                self.sent_idx   = si
                self.head       = si
                self.tail       = si
                self.word_items = sent.word_list
                self.word_head  = wi
                self.word_tail  = wi
                self:_word_sync()
                self:_refresh()
                return
            end
        end
    end
end

----------------------------------------------------------------------
-- Navigation (sentence mode)
----------------------------------------------------------------------

-- Shift+→ extends selection; Shift+← trims (minimum: one sentence)
function ViselOverlay:_nav(delta)
    if self.state ~= "picking" then return true end
    self.num_buf = ""
    if self.word_mode then return self:_word_extend(delta) end
    if self.head == 0 then
        self:_focus_sent(); self:_refresh(); return true
    end
    local new_tail = self.tail + delta
    if new_tail < self.head then new_tail = self.head end
    if new_tail > #self.items then
        if delta > 0 then
            self:_extend_view()  -- scroll forward and collect more sentences
            new_tail = math.min(self.tail + delta, #self.items)
        else
            new_tail = #self.items
        end
    end
    if new_tail ~= self.tail then
        self.tail = new_tail
        self:_sync()
        self:_refresh()
    end
    return true
end

-- Scroll the document forward one page and append newly visible sentences.
-- The head xp0 (self.lo) stays fixed; getScreenBoxesFromPositions clips the
-- off-screen portion of the selection automatically.
function ViselOverlay:_extend_view()
    self.ui:handleEvent(Event:new("GotoViewRel", 1))
    local screen_h = Screen:getHeight()
    local ok_w, words = pcall(WordSource.collect_words, self.doc, screen_h)
    local raw        = (ok_w and words) or {}
    local ok_s, sents = pcall(WordSource.collect_sentences_from_words, raw)
    local new_sents  = (ok_s and sents) or {}
    -- Append only sentences not already collected (deduplicate by xp0 string)
    local seen = {}
    for _, s in ipairs(self.items) do seen[s.xp0] = true end
    for _, s in ipairs(new_sents) do
        if not seen[s.xp0] then
            table.insert(self.items, s)
        end
    end
end

function ViselOverlay:_nav_move(delta)
    if self.state ~= "picking" then return true end
    self.num_buf = ""
    if self.word_mode then return self:_word_move(delta) end
    if self.head == 0 then
        self:_focus_sent(); self:_refresh(); return true
    end
    local span = self.tail - self.head
    local n    = #self.items
    local new_head
    if delta > 0 and self.head + span >= n then
        new_head = 1                     -- past last → wrap to first
    elseif delta < 0 and self.head <= 1 then
        new_head = math.max(1, n - span) -- past first → wrap to last
    else
        new_head = self.head + delta
        if new_head < 1 then new_head = 1 end
        if new_head + span > n then new_head = n - span end
        if new_head < 1 then new_head = 1 end
    end
    if new_head ~= self.head then
        self.head = new_head
        self.tail = new_head + span
        self:_sync()
        self:_refresh()
    end
    return true
end

function ViselOverlay:_nav_para(delta)
    if self.state ~= "picking" then return true end
    self.num_buf = ""
    if self.word_mode then return self:_word_line(delta) end
    if self.head == 0 then
        self:_focus_sent(); self:_refresh(); return true
    end
    local cur_para = self.items[self.head] and self.items[self.head].para
    if delta > 0 then
        -- Jump to first sentence of next paragraph
        for j = self.head + 1, #self.items do
            if self.items[j].para ~= cur_para then
                self.head = j; self.tail = j
                self:_sync(); self:_refresh()
                return true
            end
        end
    else
        -- Jump to first sentence of previous paragraph
        local j = self.head - 1
        while j >= 1 and self.items[j].para == cur_para do j = j - 1 end
        if j >= 1 then
            local prev_para = self.items[j].para
            while j > 1 and self.items[j - 1].para == prev_para do j = j - 1 end
            self.head = j; self.tail = j
            self:_sync(); self:_refresh()
        end
    end
    return true
end

----------------------------------------------------------------------
-- Flash search (word mode)
----------------------------------------------------------------------

function ViselOverlay:_flash_clear()
    self.flash_buf        = ""
    self.flash_candidates = nil
    self.num_buf          = ""
    self._flash_grace     = nil
    self._flash_grace_len = nil
    -- Restore selection highlight after flash exits.
    if self.word_mode and self.word_items then
        self:_word_sync()
    end
end

function ViselOverlay:_flash_char(ch)
    if not self.word_mode or not self.word_items then return end
    -- Absorb letters that continue the just-resolved word's text.
    if self._flash_grace then
        local nx = self._flash_grace_len + 1
        if self._flash_grace:sub(nx, nx) == ch then
            self._flash_grace_len = nx
            return
        end
        self._flash_grace = nil
        self._flash_grace_len = nil
    end
    local new_buf    = self.flash_buf .. ch
    local candidates = {}
    for i, w in ipairs(self.word_items) do
        if (w.text or ""):lower():sub(1, #new_buf) == new_buf then
            table.insert(candidates, i)
        end
    end
    if #candidates == 0 then return end
    if self.flash_buf == "" then
        self.lo = nil
        self.hi = nil
        self.resolved_word       = nil  -- new flash → forget any prior resolution
        self.resolved_definition = nil
        self._vortuyo_token      = nil  -- navigating away commits the prior lookup
    end
    self.flash_buf        = new_buf
    self.flash_candidates = candidates
    if #candidates == 1 then
        local resolved_orig = self.word_items[candidates[1]].text or ""
        local resolved_text = resolved_orig:lower()
        self.word_head = candidates[1]; self.word_tail = candidates[1]
        self:_word_sync()
        self:_flash_clear()
        self._flash_grace     = resolved_text
        self._flash_grace_len = #new_buf
        self.resolved_word    = resolved_orig
    end
    self:_refresh()
end

function ViselOverlay:_flash_back()
    if self.flash_buf == "" then return end
    self.flash_buf = self.flash_buf:sub(1, -2)
    if self.flash_buf == "" then
        self.flash_candidates = nil
    else
        local candidates = {}
        for i, w in ipairs(self.word_items or {}) do
            if (w.text or ""):lower():sub(1, #self.flash_buf) == self.flash_buf then
                table.insert(candidates, i)
            end
        end
        self.flash_candidates = #candidates > 0 and candidates or nil
    end
    self.num_buf = ""
    self:_refresh()
end

-- Map a label letter to a sentence index (1-based), or nil if out of range.
function ViselOverlay:_label_index(ch)
    if self.label_style ~= "letters" then return nil end
    local letters = LABEL_ORDERS[self.label_order] or LABEL_ORDERS.colemak
    local pos = letters:find(ch, 1, true)
    if pos and pos <= #self.items then return pos end
    return nil
end

----------------------------------------------------------------------
-- Page-wide flash search (F binding)
----------------------------------------------------------------------

function ViselOverlay:_flash_char_page(ch)
    if not self.raw_words then return end
    -- Absorb letters that continue the just-resolved word's text.
    if self._flash_grace then
        local nx = self._flash_grace_len + 1
        if self._flash_grace:sub(nx, nx) == ch then
            self._flash_grace_len = nx
            return
        end
        self._flash_grace = nil
        self._flash_grace_len = nil
    end
    local new_buf    = self.flash_buf .. ch
    local candidates = {}
    for i, w in ipairs(self.raw_words) do
        if (w.text or ""):lower():sub(1, #new_buf) == new_buf then
            table.insert(candidates, i)
        end
    end
    if #candidates == 0 then return end
    if self.flash_buf == "" then
        self.resolved_word       = nil  -- new flash → forget any prior resolution
        self.resolved_definition = nil
        self._vortuyo_token      = nil  -- navigating away commits the prior lookup
    end
    self.flash_buf        = new_buf
    self.flash_candidates = candidates
    -- Auto-resolve when only one logical word matches — either a single
    -- occurrence, or several occurrences of the same word (e.g. three
    -- "the"s on the page).  Picking by digit is pointless when every
    -- candidate has the same text; just take the first occurrence.
    local same_text = true
    if #candidates > 1 then
        local first_text = (self.raw_words[candidates[1]].text or ""):lower()
        for k = 2, #candidates do
            if (self.raw_words[candidates[k]].text or ""):lower() ~= first_text then
                same_text = false; break
            end
        end
    end
    if #candidates == 1 or same_text then
        local resolved_orig = self.raw_words[candidates[1]].text or ""
        local resolved_text = resolved_orig:lower()
        local resolved_len  = #new_buf
        self:_resolve_page_flash(candidates[1])
        self._flash_grace     = resolved_text
        self._flash_grace_len = resolved_len
        self.resolved_word    = resolved_orig
        return
    end
    self:_refresh()
end

function ViselOverlay:_flash_back_page()
    if self.flash_buf == "" then return end
    self.flash_buf = self.flash_buf:sub(1, -2)
    if self.flash_buf == "" then
        self.flash_candidates = nil
    else
        local candidates = {}
        for i, w in ipairs(self.raw_words or {}) do
            if (w.text or ""):lower():sub(1, #self.flash_buf) == self.flash_buf then
                table.insert(candidates, i)
            end
        end
        self.flash_candidates = #candidates > 0 and candidates or nil
    end
    self.num_buf = ""
    self:_refresh()
end

-- Resolve page-flash hit: find the parent sentence and enter word mode.
function ViselOverlay:_resolve_page_flash(raw_idx)
    local target = self.raw_words[raw_idx]
    if not target then return end
    for si, sent in ipairs(self.items) do
        for wi, witem in ipairs(sent.word_list) do
            if witem.xp0 == target.xp0 then
                self.page_flash = false
                self.word_mode  = true
                self.sent_idx   = si
                self.head       = si
                self.tail       = si
                self.word_items = sent.word_list
                self.word_head  = wi
                self.word_tail  = wi
                self:_word_sync()
                self:_flash_clear()
                self:_refresh()
                return
            end
        end
    end
end

----------------------------------------------------------------------
-- Jump-by-number
----------------------------------------------------------------------

-- Called by digit key handlers in controller.lua.
-- Page flash / word flash: selects a flash candidate label.
-- Sentence mode: jump-by-number to a sentence label.
function ViselOverlay:_num_input(digit)
    if self.state ~= "picking" then return end
    if self.word_walk then return end

    if self.page_flash then
        if not self.flash_candidates or #self.flash_candidates == 0 then return end
        self.num_buf = self.num_buf .. digit
        local n     = tonumber(self.num_buf)
        local total = #self.flash_candidates
        local matches, exact_only = 0, true
        for j = 1, total do
            local s = tostring(j)
            if s:sub(1, #self.num_buf) == self.num_buf then
                matches = matches + 1
                if s ~= self.num_buf then exact_only = false end
            end
        end
        if matches == 0 then
            self.num_buf = ""
        elseif matches == 1 or (n and n >= 1 and n <= total and exact_only) then
            if n and n >= 1 and n <= total then
                self:_resolve_page_flash(self.flash_candidates[n])
            end
        end
        self:_refresh()
        return
    end

    if self.word_mode then
        -- Only active when flash has narrowed down to multiple candidates.
        if not self.flash_candidates or #self.flash_candidates == 0 then return end
        self.num_buf = self.num_buf .. digit
        local n     = tonumber(self.num_buf)
        local total = #self.flash_candidates
        local matches, exact_only = 0, true
        for j = 1, total do
            local s = tostring(j)
            if s:sub(1, #self.num_buf) == self.num_buf then
                matches = matches + 1
                if s ~= self.num_buf then exact_only = false end
            end
        end
        if matches == 0 then
            self.num_buf = ""
        elseif matches == 1 or (n and n >= 1 and n <= total and exact_only) then
            if n and n >= 1 and n <= total then
                self.word_head = self.flash_candidates[n]
                self.word_tail = self.word_head
                self:_word_sync()
                self:_flash_clear()
            end
        end
        self:_refresh()
        return
    end

    -- With letter labels, digits select highlights on the right margin.
    if self.label_style == "letters" then
        if digit == "0" and self.hl_cur > 0 then
            self.focus = "none"; self.hl_cur = 0
            self.head = 0; self.tail = 0
            self.lo = nil; self.hi = nil
            self:_refresh(); return
        end
        if #self.hl_items == 0 then return end
        self.num_buf = self.num_buf .. digit
        local n     = tonumber(self.num_buf)
        local total = #self.hl_items
        local matches, exact_only = 0, true
        for j = 1, total do
            local s = tostring(j)
            if s:sub(1, #self.num_buf) == self.num_buf then
                matches = matches + 1
                if s ~= self.num_buf then exact_only = false end
            end
        end
        if matches == 0 then
            self.num_buf = ""
        elseif matches == 1 or (n and n >= 1 and n <= total and exact_only) then
            if n and n >= 1 and n <= total then
                self:_focus_hl(n)
            end
            self.num_buf = ""
        end
        self:_refresh()
        return
    end
    self.num_buf = self.num_buf .. digit
    local n     = tonumber(self.num_buf)
    local total = #self.items
    local matches, exact_only = 0, true
    for i = 1, total do
        local s = tostring(i)
        if s:sub(1, #self.num_buf) == self.num_buf then
            matches = matches + 1
            if s ~= self.num_buf then exact_only = false end
        end
    end
    if matches == 0 then
        self.num_buf = ""
    elseif matches == 1 or (n and n >= 1 and n <= total and exact_only) then
        if n and n >= 1 and n <= total then
            self.head = n; self.tail = n; self:_sync()
        end
        self.num_buf = ""
    end
    self:_refresh()
end

----------------------------------------------------------------------
-- Action implementations (called by Visel; Visel closes overlay after)
----------------------------------------------------------------------

function ViselOverlay:_sel()
    if not self.lo or not self.hi then return nil end
    local ok, text = pcall(function()
        return self.doc:getTextFromXPointers(self.lo, self.hi)
    end)
    if not ok or not text or text == "" then return nil end
    local ok2, boxes = pcall(function()
        return self.doc:getScreenBoxesFromPositions(self.lo, self.hi, true)
    end)
    return { text = text, pos0 = self.lo, pos1 = self.hi,
             sboxes = ok2 and boxes or nil }
end

function ViselOverlay:_do_highlight()
    local s = self:_sel()
    if not s then self:_msg("nothing selected"); return end
    local rh = self.ui.highlight
    if not rh then self:_msg("highlight unavailable"); return end
    rh.selected_text = s
    rh:saveHighlight(false)
    rh.selected_text = nil
end

function ViselOverlay:_do_highlight_note()
    local s = self:_sel()
    if not s then self:_msg("nothing selected"); return end
    local rh = self.ui.highlight
    if not rh then self:_msg("highlight unavailable"); return end
    rh.selected_text = s
    local ok, index = pcall(rh.saveHighlight, rh, true)
    rh.selected_text = nil
    if not ok or not index then self:_msg("highlight failed"); return end
    local ui = self.ui
    local InputDialog = require("ui/widget/inputdialog")
    local dlg
    dlg = InputDialog:new{
        title = _("Note"),
        input = "",
        buttons = {{
            {
                text = _("Cancel"),
                id = "close",
                callback = function() UIManager:close(dlg) end,
            },
            {
                text = _("Save"),
                is_enter_default = true,
                callback = function()
                    local note = dlg:getInputText()
                    UIManager:close(dlg)
                    if note == "" then return end
                    local a = ui.annotation.annotations[index]
                    if a then
                        a.note = note
                        ui:handleEvent(Event:new("AnnotationsModified",
                            { a, nb_highlights_added = -1, nb_notes_added = 1 }))
                    end
                end,
            },
        }},
    }
    UIManager:show(dlg)
end

function ViselOverlay:_do_yank()
    local s = self:_sel()
    if not s then self:_msg("nothing selected"); return end
    if Device.input and Device.input.setClipboardText then
        Device.input.setClipboardText(util.cleanupSelectedText(s.text))
        self:_msg("copied")
    else
        self:_msg("clipboard unavailable")
    end
end


function ViselOverlay:_do_dict()
    local s = self:_sel()
    if not s then self:_msg("nothing selected"); return end
    local word = util.cleanupSelectedText(s.text)
    if word == "" then self:_msg("nothing selected"); return end
    local dict = self.ui.dictionary
    if not dict then self:_msg("dictionary unavailable"); return end
    dict:onLookupWord(word, false, s.sboxes, self.ui.highlight)
end

-- Dismiss the resolved panel (after flash-resolve or a Vortuyo lookup)
-- on Return/Enter/Space — this KEEPS whatever the lookup saved.  Returns
-- false when not in a resolved state so the controller's own Space/Confirm
-- handling runs unchanged.
function ViselOverlay:_dismiss_resolved()
    if not self.resolved_word then return false end
    -- KEEP: clear the cancel token so closing commits the lookup.
    self._vortuyo_token = nil
    if self.controller and self.controller._close_overlay then
        self.controller:_close_overlay()
        return true
    end
    return false
end

-- Enter on a resolved word: if Vortuyo hasn't been triggered yet for this
-- word, LAUNCH it (same as V).  Once a lookup is in flight or done, Enter
-- dismisses (keeps the result).  Space always dismisses.
function ViselOverlay:onOvResolvedConfirm()
    if not self.resolved_word then return false end
    if self.state == "picking"
            and not self.resolved_loading
            and not self.resolved_definition
            and not self._vortuyo_token then
        self:_do_vortuyo()
        return true
    end
    return self:_dismiss_resolved()
end

function ViselOverlay:onOvResolvedSpace() return self:_dismiss_resolved() end

-- Escape/Back out of the flash panel: discard the current Vortuyo lookup
-- entirely (in-flight generation is dropped, an already-committed result is
-- rolled back) so escaping leaves no trace in the DB or margin.
function ViselOverlay:_cancel_vortuyo()
    local token = self._vortuyo_token
    self._vortuyo_token = nil
    self.resolved_loading = false
    if not token then return end
    local vortuyo = self.ui and self.ui.vortuyo
    if vortuyo and vortuyo.cancelLookup then
        pcall(function() vortuyo:cancelLookup(token) end)
    end
end

-- Animated "generating" dots shown next to the resolved word while a
-- Vortuyo gloss is being produced.  Self-rescheduling timer; stops as soon
-- as resolved_loading is cleared (by the lookup callback or on dismiss).
function ViselOverlay:_start_loading_anim()
    self._loading_frame = 0
    if self._loading_anim_running then return end
    self._loading_anim_running = true
    self:_loading_anim_tick()
end

function ViselOverlay:_loading_anim_tick()
    if not self.resolved_loading then
        self._loading_anim_running = false
        self._loading_frame = 0
        return
    end
    self._loading_frame = ((self._loading_frame or 0) % 3) + 1
    require("logger").info("[tr] anim tick frame=", self._loading_frame)
    pcall(function() self:_refresh() end)
    require("logger").info("[tr] anim tick after _refresh")
    local self_ref = self
    UIManager:scheduleIn(0.35, function() self_ref:_loading_anim_tick() end)
end

function ViselOverlay:_do_vortuyo()
    local s = self:_sel()
    if not s then self:_msg("nothing selected"); return end
    local word = util.cleanupSelectedText(s.text)
    if word == "" then self:_msg("nothing selected"); return end
    local vortuyo = self.ui and self.ui.vortuyo
    if not vortuyo then self:_msg("Vortuyo not available"); return end
    -- xpointer of the word as it sits in the document.  Passed through so
    -- Vortuyo can anchor the margin gloss at THIS occurrence only.
    local xpointer = s.pos0
    -- Context for contextual disambiguation: prefer the containing sentence,
    -- fall back to the full visible page.  "aspidi" in a list of cannon must
    -- reach the AI as a weapon, not a snake.
    local context = nil
    do
        local sidx = self.sent_idx or self.head
        local sent = (self.items and sidx) and self.items[sidx] or nil
        if sent and sent.xp0 and sent.xp1 then
            local ok_c, c = pcall(function()
                return self.doc:getTextFromXPointers(sent.xp0, sent.xp1)
            end)
            if ok_c and c and c ~= "" then context = c end
        end
        if not context and self.raw_words and #self.raw_words > 0 then
            local rw = self.raw_words
            local ok_p, p = pcall(function()
                return self.doc:getTextFromXPointers(rw[1].xp0, rw[#rw].xp1)
            end)
            if ok_p and p and p ~= "" then context = p end
        end
    end
    -- Only word/flash mode has the second-line slot for the definition.
    -- Elsewhere (walk, sentence mode) keep the old behaviour: straight to margin.
    local shows_definition = (self.word_mode or self.page_flash) and not self.word_walk
    if not shows_definition then
        vortuyo:_vortuyoLookup(word, nil, xpointer, nil, context)
        return
    end
    -- Always (re)pin the headword in the hint bar's second-line slot so the
    -- user sees feedback the instant V fires — even before the cache check
    -- callback returns, even if the same word had been resolved earlier.
    self.resolved_word       = word
    self.resolved_definition = nil
    -- Show animated "generating" dots next to the word until the gloss
    -- lands (cache hits clear it immediately; AI generation animates while
    -- the subprocess request is in flight).
    self.resolved_loading    = true
    -- Hide the margin gloss for this word until the overlay is dismissed —
    -- the second line is its temporary home while the user is still inside Visel.
    self._suppressed_vortuyo_words = self._suppressed_vortuyo_words or {}
    table.insert(self._suppressed_vortuyo_words, word)
    -- Every Vortuyo-side call is pcalled.  suppress() and the lookup chain
    -- touch the DB, run a margin scan, and (on cache miss) schedule an HTTP
    -- call.  A single failure anywhere there must NOT crash the reader;
    -- the overlay stays open and the user can dismiss with Esc.
    require("logger").info("[tr] V handler entered _do_vortuyo")
    pcall(function() vortuyo:suppress(word) end)
    require("logger").info("[tr] V after suppress")
    self:_start_loading_anim()
    require("logger").info("[tr] V after start_loading_anim")
    pcall(function() self:_refresh() end)
    require("logger").info("[tr] V after _refresh, before _vortuyoLookup")
    -- Per-lookup cancel/rollback record.  Escape calls _cancel_vortuyo,
    -- which flips token.cancelled and rolls back via vortuyo:cancelLookup.
    local token = { cancelled = false }
    self._vortuyo_token = token
    local self_ref = self
    local ok_call, call_err = pcall(function()
        vortuyo:_vortuyoLookup(word, function(gloss)
            -- pcalled because the AI callback can fire from a scheduled
            -- task long after the overlay was dismissed; mutating a stale
            -- widget or calling _refresh on a closed UIManager must never
            -- bring down the reader.
            pcall(function()
                self_ref.resolved_loading = false   -- stop the dots animation
                if gloss and gloss ~= "" then
                    self_ref.resolved_definition = gloss
                end
                self_ref:_refresh()
            end)
        end, xpointer, token, context)
    end)
    if not ok_call then
        self.resolved_loading = false
        require("logger").warn("[visel] vortuyo lookup raised: ", tostring(call_err))
    end
end

-- Return the text of the single currently-selected word (word_walk or
-- single-word word_mode), or nil if no single-word selection is active.
function ViselOverlay:_selected_word_text()
    if self.word_walk and self.ww_word then
        return self.ww_word.word
    end
    if self.word_mode and self.word_items and self.word_head and self.word_tail
            and self.word_head == self.word_tail then
        local w = self.word_items[self.word_head]
        return w and w.text or nil
    end
    return nil
end

function ViselOverlay:_do_vortuyo_delete()
    local word = self:_selected_word_text()
    if not word or word == "" then self:_msg("nothing selected"); return end
    local vortuyo = self.ui and self.ui.vortuyo
    if not (vortuyo and vortuyo.getGlossForWord) then
        self:_msg("Vortuyo not available"); return
    end
    local entry = vortuyo:getGlossForWord(word)
    if not entry then self:_msg("no gloss to delete"); return end
    local headword = entry.headword or word
    local meaning  = entry.meaning or "?"
    local ConfirmBox = require("ui/widget/confirmbox")
    UIManager:show(ConfirmBox:new{
        text = string.format(
            _("Delete Vortuyo gloss for %s (%s)?\n\nAll inflected forms of this headword will lose their margin definition."),
            headword, meaning),
        ok_text = _("Delete"),
        ok_callback = function()
            local deleted = vortuyo:deleteGloss(word)
            if deleted then
                local rw = (self.resolved_word or ""):lower()
                if rw == (word or ""):lower() or rw == headword:lower() then
                    self.resolved_word       = nil
                    self.resolved_definition = nil
                end
                self:_refresh()
                self:_msg("deleted: " .. deleted)
            else
                self:_msg("delete failed")
            end
        end,
    })
end

-- Called by the controller just before the overlay closes, so the margin
-- glosses reappear in their usual spot.
function ViselOverlay:_will_dismiss()
    -- Stop any in-flight loading animation so its timer doesn't keep
    -- refreshing after the overlay is gone.
    self.resolved_loading = false
    if self._suppressed_vortuyo_words then
        local vortuyo = self.ui and self.ui.vortuyo
        if vortuyo and vortuyo.unsuppress then
            for _, w in ipairs(self._suppressed_vortuyo_words) do
                vortuyo:unsuppress(w)
            end
        end
        self._suppressed_vortuyo_words = nil
    end
end

function ViselOverlay:_do_ai()
    local s = self:_sel()
    if not s then self:_msg("nothing selected"); return end
    local text = util.cleanupSelectedText(s.text)
    if text == "" then self:_msg("nothing selected"); return end
    local assistant = self.ui and self.ui.assistant
    if not assistant or not assistant.querier then self:_msg("AI assistant not available"); return end
    local ok_v, ChatGPTViewer = pcall(require, "assistant_viewer")
    if not ok_v then self:_msg("AI assistant not available"); return end

    -- Use raw_words (word-boundary xpointers, already collected at overlay init)
    -- to get the full visible page text.
    local passage = s.text
    local raw = self.raw_words
    if raw and #raw > 0 then
        local ok_p, p = pcall(function()
            return self.doc:getTextFromXPointers(raw[1].xp0, raw[#raw].xp1)
        end)
        if ok_p and p and p ~= "" then passage = p end
    end

    local lang = assistant.ui_language or "English"
    local messages = {
        {
            role    = "system",
            content = "You are a concise literary assistant. Be brief and direct. No headers, no bullet lists.",
        },
        {
            role    = "user",
            content = "Briefly explain this passage from the book. Note any difficult words or phrases. "
                   .. "Answer in " .. lang .. ". 2-4 sentences.\n\nPassage:\n" .. passage,
        },
    }

    -- querier:query uses coroutine.yield internally (streaming mode) so it must
    -- run inside a Trapper:wrap coroutine — same pattern as every other AI call
    -- in assistant/main.lua.  Capture ui before the overlay is closed.
    local ui = self.ui
    local NetworkMgr = require("ui/network/manager")
    local Trapper    = require("ui/trapper")
    NetworkMgr:runWhenOnline(function()
        Trapper:wrap(function()
            local ret, err = assistant.querier:query(messages, _("Looking up…"))
            if err then assistant.querier:showError(err); return end
            UIManager:show(ChatGPTViewer:new{
                assistant = assistant,
                ui        = ui,
                title     = _("AI"),
                text      = (ret or ""),
            })
        end)
    end)
end

function ViselOverlay:_msg(text)
    UIManager:show(InfoMessage:new{ text = text, timeout = 2 })
end

----------------------------------------------------------------------
-- Highlight actions (right-margin labels, digit-selected)
----------------------------------------------------------------------

function ViselOverlay:_hl_item()
    return (self.hl_cur > 0) and self.hl_items[self.hl_cur] or nil
end

function ViselOverlay:_do_hl_view()
    local item = self:_hl_item()
    if not item then return end
    local ann, parts = item.ann, {}
    if ann.note and ann.note ~= "" then
        table.insert(parts, "Note: " .. ann.note)
    end
    local txt = ann.text or ""
    if txt ~= "" then
        local excerpt = txt:sub(1, 300)
        table.insert(parts, "Text: " .. (txt:len() > 300 and excerpt .. "\xE2\x80\xA6" or excerpt))
    end
    if ann.datetime then table.insert(parts, "Added: " .. ann.datetime) end
    UIManager:show(InfoMessage:new{
        text = #parts > 0 and table.concat(parts, "\n\n") or "(no details)"
    })
end

function ViselOverlay:_do_hl_note(controller)
    local item = self:_hl_item()
    if not item then return end
    local ann, ui = item.ann, self.ui
    local InputDialog = require("ui/widget/inputdialog")
    local dlg
    dlg = InputDialog:new{
        title = _("Edit note"),
        input = ann.note or "",
        buttons = {{
            {
                text     = _("Cancel"),
                id       = "close",
                callback = function() UIManager:close(dlg) end,
            },
            {
                text             = _("Save"),
                is_enter_default = true,
                callback         = function()
                    local note = dlg:getInputText()
                    UIManager:close(dlg)
                    ann.note = note
                    pcall(function()
                        ui:handleEvent(Event:new("AnnotationsModified",
                            { ann, nb_highlights_added = 0,
                              nb_notes_added = note ~= "" and 1 or -1 }))
                    end)
                    controller:_close_overlay()
                end,
            },
        }},
    }
    UIManager:show(dlg)
end

function ViselOverlay:_do_hl_delete(controller)
    local item = self:_hl_item()
    if not item then return end
    local anns = self.ui.annotation and self.ui.annotation.annotations
    if anns then
        for i = #anns, 1, -1 do
            if anns[i] == item.ann then table.remove(anns, i); break end
        end
        pcall(function()
            self.ui:handleEvent(Event:new("AnnotationsModified",
                { item.ann, nb_highlights_added = -1 }))
        end)
    end
    table.remove(self.hl_items, self.hl_cur)
    self.hl_cur = 0
    self:_refresh()
end

return ViselOverlay
