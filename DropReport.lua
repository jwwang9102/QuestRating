local _, QR = ...
local L = QR.L

-- The drop-rate report (plan v5.1 section 5.2.1, user 2026-11-28: "a chart for a rough look in the UI, not a long
-- list of details"). One row per group (basis x band): a dot at your actual / expected drops on a log axis
-- 0.25x-4x around a 1x line, a bar for its 95 % interval, a colour for its state and a short verdict. Numbers only
-- in the row's tooltip.

local R = {}
QR.DropReport = R

local W, ROW_H, TOP = 460, 20, 74
local AX_X, AX_W = 140, 160         -- chart axis inside the frame
local LO, HI = 0.25, 4

local COLOR = {
    ok = { 0.25, 0.8, 0.3 },        -- the interval holds 1: no correction
    applied = { 1.0, 0.55, 0.1 },   -- correction applied
    off = { 1.0, 0.85, 0.1 },       -- would apply, auto-correction switched off
    few = { 0.55, 0.55, 0.55 },     -- not enough counts yet
}

local frame, rows = nil, {}

local function xOf(r)
    r = math.min(HI, math.max(LO, r or 1))
    return AX_X + (math.log(r) / math.log(HI) + 1) / 2 * AX_W
end

local function state(st)
    if st.on then return QR.Cfg().autoDropFix and "applied" or "off" end
    if st.n >= 8 and st.exp >= 30 then return "ok" end -- enough counts, and the interval holds 1
    return "few"
end

local function verdict(st, s)
    if s == "applied" then return string.format(L.DROP_APPLIED, st.applied) end
    if s == "off" then return string.format(L.DROP_OFF, 1 + (st.ratio - 1) * st.n / (st.n + 8)) end
    if s == "ok" then return L.DROP_NEED_NO end
    if st.n < 8 then return string.format(L.DROP_FEW_PAIRS, st.n, 8) end
    return string.format(L.DROP_FEW_EXP, math.floor(st.exp), 30)
end

local function label(item)
    local q = QR.Drops.QuestOf(item)
    local t = q and QR.Data.Title and QR.Data.Title(q)
    if t then return t end
    return (C_Item and C_Item.GetItemNameByID and C_Item.GetItemNameByID(item)) or ("item " .. item)
end

local function tex(parent, layer)
    local t = parent:CreateTexture(nil, layer or "ARTWORK")
    t:SetColorTexture(1, 1, 1, 1)
    return t
end

local function makeFrame()
    local ok, f = pcall(CreateFrame, "Frame", "QuestRatingDropReport", UIParent, "BasicFrameTemplateWithInset")
    if not ok then f = CreateFrame("Frame", "QuestRatingDropReport", UIParent, BackdropTemplateMixin and "BackdropTemplate") end
    f:SetSize(W, 200)
    f:SetPoint("CENTER")
    f:SetFrameStrata("DIALOG")
    f:SetMovable(true)
    f:EnableMouse(true)
    f:RegisterForDrag("LeftButton")
    f:SetScript("OnDragStart", f.StartMoving)
    f:SetScript("OnDragStop", f.StopMovingOrSizing)
    if f.SetBackdrop and not f.TitleBg then
        f:SetBackdrop({ bgFile = "Interface\\DialogFrame\\UI-DialogBox-Background", edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border",
                        edgeSize = 14, insets = { left = 3, right = 3, top = 3, bottom = 3 } })
    end
    tinsert(UISpecialFrames, "QuestRatingDropReport") -- Esc closes it
    f.title = f:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
    f.title:SetPoint("TOPLEFT", 12, -6)
    f.title:SetText(L.DROP_REPORT_TITLE)
    f.head = f:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    f.head:SetPoint("TOPRIGHT", -30, -7)
    f.all = f:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
    f.all:SetPoint("TOPLEFT", 14, -32)
    f.all:SetWidth(W - 28)
    f.all:SetJustifyH("LEFT")
    -- axis: ticks at 0.5x, 1x, 2x
    f.ticks = {}
    for _, r in ipairs({ 0.5, 1, 2 }) do
        local fs = f:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
        fs:SetPoint("BOTTOM", f, "TOPLEFT", xOf(r), -TOP + 4)
        fs:SetText((r == 0.5 and "0.5" or tostring(r)) .. "×")
        local line = tex(f, "BORDER")
        line:SetWidth(r == 1 and 2 or 1)
        line:SetColorTexture(1, 1, 1, r == 1 and 0.55 or 0.15)
        f.ticks[#f.ticks + 1] = line
    end
    f.foot = f:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    f.foot:SetPoint("BOTTOMLEFT", 14, 10)
    f.foot:SetWidth(W - 28)
    f.foot:SetJustifyH("LEFT")
    f.note = f:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
    f.note:SetPoint("BOTTOMLEFT", f.foot, "TOPLEFT", 0, 4)
    return f
end

local function row(i)
    local r = rows[i]
    if r then return r end
    r = CreateFrame("Button", nil, frame)
    r:SetSize(W - 24, ROW_H)
    r:SetPoint("TOPLEFT", 12, -TOP - (i - 1) * ROW_H)
    r.name = r:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    r.name:SetPoint("LEFT", 2, 0)
    r.name:SetWidth(AX_X - 16)
    r.name:SetJustifyH("LEFT")
    r.bar = tex(r)
    r.bar:SetHeight(4)
    r.dot = tex(r, "OVERLAY")
    r.dot:SetSize(8, 8)
    r.text = r:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    r.text:SetPoint("LEFT", AX_X + AX_W + 2, 0)
    r.text:SetWidth(W - 24 - AX_X - AX_W - 4)
    r.text:SetJustifyH("LEFT")
    r:SetScript("OnEnter", function(self)
        local st = self.st
        if not st then return end
        GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
        GameTooltip:AddLine(self.name:GetText(), 1, 0.82, 0)
        GameTooltip:AddLine(string.format(L.DROP_TT_COUNTS, st.n, st.exp, st.got), 1, 1, 1)
        GameTooltip:AddLine(string.format(L.DROP_TT_CI, st.ratio, st.lo, st.hi), 1, 1, 1)
        for _, w in ipairs(st.worst or {}) do
            GameTooltip:AddLine(string.format(L.DROP_TT_WORST, label(w.item), w.ratio), 0.8, 0.8, 0.8)
        end
        GameTooltip:AddLine(L.DROP_TT_RULE, 0.6, 0.6, 0.6, true)
        GameTooltip:Show()
    end)
    r:SetScript("OnLeave", function() GameTooltip:Hide() end)
    rows[i] = r
    return r
end

function R.Refresh()
    if not frame then return end
    if QR.Drops.Recompute() then QR.InvalidateQuest() end
    local list, tot = QR.Drops.Summary()
    frame.head:SetText(string.format(L.DROP_REPORT_HEAD, tot.kills, tot.got))
    local anyFix, anyJudged = false, false
    for _, g in ipairs(list) do
        local s = state(g.st)
        if s == "applied" or s == "off" then anyFix = true end
        if s ~= "few" then anyJudged = true end
    end
    if #list == 0 then
        frame.all:SetText(L.DROP_REPORT_NONE)
    else
        frame.all:SetText(string.format(L.DROP_REPORT_ALL, tot.ratio or 1,
            anyFix and L.DROP_ALL_FIX or (anyJudged and L.DROP_ALL_OK or L.DROP_ALL_FEW)))
    end
    local n = #list
    for i, g in ipairs(list) do
        local r, st = row(i), g.st
        local s = state(st)
        local c = COLOR[s]
        r.st = st
        r.name:SetText((L.DROP_BASIS[g.basis] or "?") .. " " .. (L.DROP_BAND[g.band] or ""))
        local x0, x1 = xOf(st.lo) - 12, xOf(st.hi) - 12
        r.bar:ClearAllPoints()
        r.bar:SetPoint("LEFT", r, "LEFT", x0, 0)
        r.bar:SetWidth(math.max(2, x1 - x0))
        r.bar:SetColorTexture(c[1], c[2], c[3], s == "few" and 0.35 or 0.7)
        r.dot:ClearAllPoints()
        r.dot:SetPoint("CENTER", r, "LEFT", xOf(st.ratio) - 12, 0)
        r.dot:SetColorTexture(c[1], c[2], c[3], s == "few" and 0.5 or 1)
        r.text:SetText(verdict(st, s))
        r.text:SetTextColor(c[1], c[2], c[3])
        r:Show()
    end
    for i = n + 1, #rows do rows[i]:Hide() end
    -- the axis lines span the rows
    local h = math.max(1, n) * ROW_H
    for k, line in ipairs(frame.ticks) do
        local r = ({ 0.5, 1, 2 })[k]
        line:ClearAllPoints()
        line:SetPoint("TOP", frame, "TOPLEFT", xOf(r), -TOP + 2)
        line:SetHeight(h)
    end
    for _, t in ipairs(frame.ticks) do t:SetShown(n > 0) end
    -- the two quests furthest from the data
    local worst = {}
    for _, g in ipairs(list) do for _, w in ipairs(g.st.worst or {}) do worst[#worst + 1] = w end end
    table.sort(worst, function(a, b) return math.abs(math.log(a.ratio)) > math.abs(math.log(b.ratio)) end)
    local parts = {}
    for i = 1, math.min(2, #worst) do parts[i] = string.format(L.DROP_WORST_ITEM, label(worst[i].item), worst[i].ratio) end
    frame.foot:SetText(#parts > 0 and string.format(L.DROP_WORST, table.concat(parts, "   ")) or "")
    frame.note:SetText(tot.empties and "" or L.DROP_NO_EMPTY)
    frame:SetHeight(TOP + h + 52)
end

function R.Toggle()
    if not QR.Drops then return end
    if not frame then frame = makeFrame() end
    if frame:IsShown() then frame:Hide(); return end
    frame:Show()
    local ok, err = pcall(R.Refresh)
    if not ok then QR.Print("drop report: %s", tostring(err)) end
end
