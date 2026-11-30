local _, QR = ...

-- Measured drop chances in game (plan _tools/QuestRating_DROP_PLAN.md v5.1, user 2026-11-28).
--
-- The build merges measured Forever counts (EG Link, Drop Tables) with a fallback per (creature, item):
-- QR_GEN.dropm[item] = { npc, G, K, fallback (1/10000), basis, ForeverDB chance before (1/10000), ... }.
-- Here:
-- 1. Your own counts are recorded: a trial is a corpse of a creature you (or your party) killed while a quest in your
--    log still needed an item it drops, that you then looted (the item's count in the window) or that the game
--    says has no loot (CanLootUnit). Corpses you did not loot, or that others took, are dropped, not counted as
--    zeros (review 2026-11-28). Solo and party counts are kept apart; dungeons are not recorded.
-- 2. Your counts are pooled over an item's creatures whose data are the same (same counts, fallback and basis: the
--    data cannot tell them apart; user 2026-11-29, 29 Winterspring kills split over three cats proved nothing).
--    A pool changes its pairs only when it disagrees with the data beyond the errors (user 2026-11-28): an exact
--    binomial tail under 0.5 % and a gap over 2.58 binomial errors of your counts (the data's own error not counted).
--    Too few drops are tested against at most 95 % (a guaranteed drop survives a miss or two); too many need two
--    drops. Once in, they stay until the gap falls under 5 % / 1.64 errors. Then they are added to the pair's
--    counts: p = (G + g + M x fallback) / (K + k + M). Inside the errors the data stands (and the group's
--    correction, 3., unless your counts contradict the corrected value).
--    An objective's chance is re-weighted over its camp's creatures (Generated cm = { npc, spawn points, ... }).
-- 3. A check per (basis x band) whether the data still needs a correction: your drops against the expected ones
--    over the pools you recorded; with 8+ pools, 30+ expected drops and a 95 % interval (bootstrap over the pairs)
--    without 1, the shrunk ratio is applied to the group's pairs whose own counts
--    are not in (setting autoDropFix, on by default). It is switched off again after two checks in a row whose interval holds 1.

local DT = {}
QR.Drops = DT

local M = 4              -- fallback weight in kills (make_drop_measured.py)
local MIN_PAIRS, MIN_EXP, SHRINK = 8, 30, 8
local BOOT = 400         -- bootstrap resamples
local EXPIRE = 300       -- seconds a death waits for its loot window
DT.BASIS = { "measured", "emulator", "wowhead", "database" } -- dropm basis 1-4 (5, the default, counts as 4)

---------------------------------------------------------------------------------------------
-- Pairs and your counts
---------------------------------------------------------------------------------------------
local pairIndex = {} -- [item] = { [npc] = { G, K, pr, b, o } } | false
local function pairsOf(item)
    if item == nil then return nil end
    local t = pairIndex[item]
    if t == nil then
        t = false
        local flat = QR_GEN and QR_GEN.dropm and QR_GEN.dropm[item]
        if flat then
            t = {}
            for i = 1, #flat - 5, 6 do
                t[flat[i]] = { G = flat[i + 1], K = flat[i + 2], pr = flat[i + 3] / 10000, b = flat[i + 4], o = flat[i + 5] / 10000 }
            end
        end
        pairIndex[item] = t
    end
    return t or nil
end
DT.PairsOf = pairsOf

local function observations()
    local db = QuestRatingDB
    if type(db) ~= "table" then return {} end
    if type(db.dropObs) ~= "table" then db.dropObs = {} end
    return db.dropObs
end

-- creatures of one item whose data are the same share your counts (2.)
local function poolKey(r) return string.format("%d|%d|%d|%d", r.G, r.K, math.floor(r.pr * 10000 + 0.5), r.b) end
local function ownPool(item, r)
    local pt, byNpc = pairsOf(item), observations()[item]
    local g, k = 0, 0
    if not (pt and byNpc) then return g, k end
    local key = poolKey(r)
    for npc, rec in pairs(byNpc) do
        local o = pt[npc]
        if rec.s and o and poolKey(o) == key then g, k = g + (rec.s.g or 0), k + (rec.s.k or 0) end
    end
    return g, k
end
-- whether a pool's counts are in: kept per item and pool, re-decided on each kill
local function useFlags(item)
    local db = QuestRatingDB
    if type(db) ~= "table" then return {} end
    if type(db.dropUse) ~= "table" then db.dropUse = {} end
    db.dropUse[item] = db.dropUse[item] or {}
    return db.dropUse[item]
end

-- the fallback's weight: M kills, at least one expected drop for rare items (make_drop_measured.py)
local function weight(r) return r.pr > 0 and math.max(M, 1 / r.pr) or M end
local function offline(r) local m = weight(r); return math.min(1, (r.G + m * r.pr) / (r.K + m)) end
-- P(X <= g), X ~ Binomial(k, p), exact (log space: no underflow for large k)
local function cdf(g, k, p)
    if g < 0 then return 0 end
    if g >= k or p <= 0 then return 1 end
    if p >= 1 then return 0 end
    local lq, step = math.log(1 - p), math.log(p / (1 - p))
    local lp = k * lq
    local s = math.exp(lp)
    for j = 0, g - 1 do
        lp = lp + math.log((k - j) / (j + 1)) + step
        s = s + math.exp(lp)
    end
    return math.min(1, s)
end

-- Whether your g drops in k kills disagree with the chance p beyond both errors (user 2026-11-28): an exact binomial
-- tail (guards small samples) and the gap against your counts' binomial error. The data's own error is not
-- counted (user 2026-11-28).
-- Too few drops: tested against at most 95 %, so a guaranteed drop is not lowered by a miss or two (user: one
-- miss must not turn a one-run dungeon into two). Too many: two drops at least, so one lucky drop never counts.
local STRICT = { a = 0.005, z = 2.576 } -- to start using your counts
local LOOSE = { a = 0.05, z = 1.645 }   -- to keep using them (no flapping at the edge, review 2026-11-28)
local function disagrees(r, g, k, p, t)
    if not k or k <= 0 then return false end
    local pl = math.min(p, 0.95)
    if g < k * pl then
        return cdf(g, k, pl) < t.a and k * pl - g - 0.5 > t.z * math.sqrt(k * pl * (1 - pl))
    elseif g > k * p then
        return g >= 2 and 1 - cdf(g - 1, k, p) < t.a and g - k * p - 0.5 > t.z * math.sqrt(k * p * (1 - p))
    end
    return false
end

-- whether your pooled counts are in this pair
local function used(item, r)
    local g, k = ownPool(item, r)
    if k <= 0 then return false end
    local flags, key = useFlags(item), poolKey(r)
    if flags[key] == nil then flags[key] = disagrees(r, g, k, offline(r), STRICT) end
    return flags[key]
end
local function decide(item, r)
    local g, k = ownPool(item, r)
    if k > 0 then
        local flags, key = useFlags(item), poolKey(r)
        flags[key] = disagrees(r, g, k, offline(r), flags[key] and LOOSE or STRICT)
    end
end

local function band(p) return p < 0.15 and 1 or (p < 0.5 and 2 or 3) end
local function groupOf(r) -- nil: a near-certain drop (95 %+), never corrected (review 2026-11-28)
    if offline(r) >= 0.95 then return nil end
    local b = r.b
    if b == 5 then b = 4 end
    return b * 10 + band(offline(r))
end
DT.GroupOf = groupOf

-- the correction state of each group (Recompute)
local groups = {} -- [group] = { n, exp, got, ratio, lo, hi, applied, on, worst = { {item, npc, ratio}, ... } }
local function factor(g)
    if not g or not QR.Cfg().autoDropFix then return 1 end
    local st = groups[g]
    return st and st.on and st.applied or 1
end

-- The chance of one pair now: your counts added where they disagree with the data, else the group's correction.
-- Returns p, measured G, K (yours included when used), the ForeverDB chance before (0 none), whether your counts
-- are in, your drops and kills over the pool (recorded, used or not).
function DT.PairInfo(item, npc)
    local pt = pairsOf(item)
    local r = pt and pt[npc]
    if not r then return nil end
    local g, k = ownPool(item, r)
    if used(item, r) then
        local m = weight(r)
        return math.min(1, (r.G + g + m * r.pr) / (r.K + k + m)), r.G + g, r.K + k, r.o, true, g, k
    end
    -- the group's correction, unless your own counts here contradict it (review 2026-11-28)
    local p, f = offline(r), factor(groupOf(r))
    if f ~= 1 and k > 0 and disagrees(r, g, k, math.min(1, p * f), STRICT) then f = 1 end
    return math.min(1, p * f), r.G, r.K, r.o, false, g, k
end

-- An objective's chance (Data.lua BuildModel): the build's camp chance o.p scaled by the change of its creatures'
-- chances (your counts, corrections), weighted by spawn points like the build. nil = unchanged.
function DT.ObjectiveP(o)
    if o.k ~= 2 or not o.i or not o.cm or not o.p then return nil end
    local pt = pairsOf(o.i)
    if not pt then return nil end
    local sOff, sNew = 0, 0
    for i = 1, #o.cm - 1, 2 do
        local r, w = pt[o.cm[i]], o.cm[i + 1]
        if r then
            sOff = sOff + w * offline(r)
            sNew = sNew + w * (DT.PairInfo(o.i, o.cm[i]))
        end
    end
    if sOff <= 0 or math.abs(sNew - sOff) < 1e-9 then return nil end
    return math.min(1, o.p * sNew / sOff)
end

-- Measured counts behind an objective (G, K over its camp's creatures, yours included), for the reason text.
function DT.ObjectiveCounts(o)
    local pt = o and o.i and o.cm and pairsOf(o.i)
    if not pt then return nil end
    local G, K, base = 0, 0, 0
    for i = 1, #o.cm - 1, 2 do
        local p, g, k, before = DT.PairInfo(o.i, o.cm[i])
        if p then G, K = G + g, K + k; if before > base then base = before end end
    end
    return G, K, base
end

---------------------------------------------------------------------------------------------
-- The check: does the data need a correction? (bootstrap over the pairs you recorded)
---------------------------------------------------------------------------------------------
local seed = 12345
local function rand(n) -- deterministic LCG: the same counts give the same interval
    seed = (seed * 1103515245 + 12345) % 2147483648
    return 1 + seed % n
end

function DT.Recompute()
    local byGroup = {}
    for item, byNpc in pairs(observations()) do
        local pt, seenPool = pairsOf(item), {}
        for npc, rec in pairs(byNpc) do
            local s, r = rec.s, pt and pt[npc]
            local g = r and groupOf(r)
            local key = r and poolKey(r)
            if s and (s.k or 0) > 0 and g and not seenPool[key] then
                seenPool[key] = true
                local pg, pk = ownPool(item, r)
                local list = byGroup[g] or {}
                byGroup[g] = list
                list[#list + 1] = { e = pk * offline(r), g = pg, k = pk,
                                    item = item, npc = npc, off = used(item, r) }
            end
        end
    end
    local fix = QuestRatingDB and QuestRatingDB.dropFix
    if type(fix) ~= "table" then fix = {}; if QuestRatingDB then QuestRatingDB.dropFix = fix end end
    local changed = false
    local seen = {}
    for g, list in pairs(byGroup) do
        seen[g] = true
        local E, G = 0, 0
        for _, x in ipairs(list) do E, G = E + x.e, G + x.g end
        local ratio = E > 0 and G / E or 1
        local lo, hi = ratio, ratio
        if #list >= 2 and E > 0 then
            seed = 12345
            local rs = {}
            for b = 1, BOOT do
                local e, gg = 0, 0
                for _ = 1, #list do
                    local x = list[rand(#list)]
                    e, gg = e + x.e, gg + x.g
                end
                rs[b] = e > 0 and gg / e or 1
            end
            table.sort(rs)
            lo, hi = rs[math.floor(BOOT * 0.025) + 1], rs[math.ceil(BOOT * 0.975)]
        end
        local off1 = lo > 1 or hi < 1
        local f = fix[g] or {}
        local kills = 0
        for _, x in ipairs(list) do kills = kills + x.k end
        local fresh = kills ~= f.k
        f.k = kills
        local eligible = #list >= MIN_PAIRS and E >= MIN_EXP and off1
        local on
        if eligible then on, f.miss = true, 0
        elseif f.on then
            f.miss = off1 and 0 or ((f.miss or 0) + (fresh and 1 or 0))
            on = f.miss < 2
        else on = false end
        f.on = on
        fix[g] = f
        local applied = on and (1 + (ratio - 1) * #list / (#list + SHRINK)) or 1
        local old = groups[g]
        if not old or math.abs((old.applied or 1) - applied) > 0.05 * (old.applied or 1) or (old.on ~= on) then changed = true end
        -- the pairs furthest from the data, beyond the errors only (for the report's tooltip)
        local offList = {}
        for _, x in ipairs(list) do if x.off then offList[#offList + 1] = x end end
        list = offList
        table.sort(list, function(a, b)
            return math.abs(math.log((a.g + 0.5) / (a.e + 0.5))) > math.abs(math.log((b.g + 0.5) / (b.e + 0.5)))
        end)
        local worst = {}
        for i = 1, math.min(3, #list) do worst[i] = { item = list[i].item, npc = list[i].npc, ratio = (list[i].g + 0.5) / (list[i].e + 0.5) } end
        groups[g] = { n = #byGroup[g], exp = E, got = G, ratio = ratio, lo = lo, hi = hi, on = on, eligible = eligible,
                      applied = applied, worst = worst }
    end
    for g in pairs(groups) do if not seen[g] then groups[g] = nil; changed = true end end
    return changed
end

-- For the report: groups, totals, the two quests furthest from the data.
function DT.Summary()
    local out, E, G, K = {}, 0, 0, 0
    for g, st in pairs(groups) do
        out[#out + 1] = { group = g, basis = math.floor(g / 10), band = g % 10, st = st }
        E, G = E + st.exp, G + st.got
    end
    table.sort(out, function(a, b) return a.group < b.group end)
    for _, byNpc in pairs(observations()) do
        for _, rec in pairs(byNpc) do K = K + ((rec.s and rec.s.k) or 0) end
    end
    return out, { exp = E, got = G, kills = K, ratio = E > 0 and G / E or nil, empties = DT.canSeeEmpty }
end

---------------------------------------------------------------------------------------------
-- Recording
---------------------------------------------------------------------------------------------
local npcItems   -- [npc] = { item, ... } (objective items it drops, dropm)
local itemNeed   -- [item] = { { quest, count }, ... }
local function buildIndex()
    npcItems, itemNeed = {}, {}
    for item, flat in pairs(QR_GEN and QR_GEN.dropm or {}) do
        for i = 1, #flat - 5, 6 do
            local n = flat[i]
            npcItems[n] = npcItems[n] or {}
            table.insert(npcItems[n], item)
        end
    end
    for qid, rec in pairs(QR_GEN and QR_GEN.quest or {}) do
        for _, o in ipairs(rec.o or {}) do
            if o.k == 2 and o.i and not o.inc then
                itemNeed[o.i] = itemNeed[o.i] or {}
                table.insert(itemNeed[o.i], { qid, o.n or 1 })
            end
        end
    end
end

local function npcOf(guid)
    if type(guid) ~= "string" then return nil end
    local ok, kind, _, _, _, _, id = pcall(strsplit, "-", guid)
    if ok and (kind == "Creature" or kind == "Vehicle") then return tonumber(id) end
end

local function itemCount(item)
    if GetItemCount then return GetItemCount(item) or 0 end
    return C_Item and C_Item.GetItemCount and C_Item.GetItemCount(item) or 0
end

-- whether a quest in your log still needs this item
local function stillNeeded(item)
    local log = {}
    for _, q in ipairs(QR.Data.LogQuests()) do log[q] = true end
    for _, qn in ipairs(itemNeed[item] or {}) do
        if log[qn[1]] and itemCount(item) < qn[2] then return true end
    end
    return false
end

-- objective items this creature drops that a quest in your log still needs
local function wanted(npc)
    local list = npcItems and npcItems[npc]
    if not list then return nil end
    local log = {}
    for _, q in ipairs(QR.Data.LogQuests()) do log[q] = true end
    local want
    for _, item in ipairs(list) do
        for _, qn in ipairs(itemNeed[item] or {}) do
            if log[qn[1]] and itemCount(item) < qn[2] then
                want = want or {}
                want[item] = true
                break
            end
        end
    end
    return want
end

local function partySize()
    if IsInGroup and IsInGroup() then return GetNumGroupMembers and GetNumGroupMembers() or 2 end
    return 1
end

local deaths = {} -- [guid] = { npc, want, party, t, mine }
local done = {}   -- [guid] = time a corpse was counted or discarded (never twice)
local tagged = {} -- [guid] = time you or your party last hit it (combat log)
local trials = 0

local function invalidateItem(item)
    for _, qn in ipairs(itemNeed[item] or {}) do QR.InvalidateQuest(qn[1]) end
end

local function record(d, got)
    local obs = observations()
    for item in pairs(d.want) do
      local n = got and got[item] or 0
      if n > 0 or stillNeeded(item) then
        local before = d.party == 1 and (DT.PairInfo(item, d.npc)) or nil
        obs[item] = obs[item] or {}
        local r = obs[item][d.npc] or {}
        obs[item][d.npc] = r
        local key = d.party > 1 and "p" or "s"
        local t = r[key] or { k = 0, g = 0, q = 0 }
        r[key] = t
        t.k = t.k + 1
        if n > 0 then t.g, t.q = t.g + 1, t.q + n end
        if key == "s" then local pt = pairsOf(item); if pt and pt[d.npc] then decide(item, pt[d.npc]) end end
        if d.party > 1 then t.n = math.max(t.n or 0, d.party) end
        if before then
            local after = DT.PairInfo(item, d.npc)
            if after and math.abs(after - before) > 0.05 * math.max(before, 0.01) then invalidateItem(item) end
        end
      end
    end
    trials = trials + 1
    if trials % 10 == 0 and DT.Recompute() then QR.InvalidateQuest() end
end

-- mine: you or your party tapped it (checked on the target); else confirmed later where the client can say
local function yours(guid)
    local token = UnitTokenFromGUID and UnitTokenFromGUID(guid)
    if token and UnitIsTapDenied then return not UnitIsTapDenied(token) end
    return false
end

local function noteDeath(guid, mine)
    if deaths[guid] or done[guid] or (IsInInstance and select(1, IsInInstance())) then return end
    local npc = npcOf(guid)
    local want = npc and wanted(npc)
    if not want then return end
    local now = GetTime()
    for g, d in pairs(deaths) do if now - d.t > EXPIRE then deaths[g] = nil end end
    for g, t in pairs(tagged) do if now - t > EXPIRE then tagged[g] = nil end end
    for g, t in pairs(done) do if now - t > 3 * EXPIRE then done[g] = nil end end
    deaths[guid] = { npc = npc, want = want, party = partySize(), t = now, mine = mine }
    -- a corpse with nothing on it opens no loot window: the game says so (CanLootUnit, where the client has it)
    if CanLootUnit and C_Timer then
        C_Timer.After(1.5, function()
            local d = deaths[guid]
            if not d then return end
            local ok, hasLoot = pcall(CanLootUnit, guid)
            if ok and hasLoot == false then
                deaths[guid], done[guid] = nil, GetTime()
                if d.mine or yours(guid) then record(d, nil) end
            end
        end)
    end
end

local MINE_OR_PARTY = 0x00000007 -- COMBATLOG_OBJECT_AFFILIATION_MINE | PARTY | RAID
local looting = false

local function onLoot()
    if looting then return end -- LOOT_READY can come twice
    looting = true
    local got, opened = {}, {}
    for slot = 1, (GetNumLootItems and GetNumLootItems() or 0) do
        local link = GetLootSlotLink and GetLootSlotLink(slot)
        local item = link and tonumber(link:match("item:(%d+)"))
        local src = { pcall(GetLootSourceInfo, slot) }
        if src[1] then
            for j = 2, #src - 1, 2 do
                local guid, qty = src[j], src[j + 1]
                if deaths[guid] then
                    opened[guid] = true
                    if item and deaths[guid].want[item] then
                        got[guid] = got[guid] or {}
                        got[guid][item] = (got[guid][item] or 0) + (tonumber(qty) or 1)
                    end
                end
            end
        end
    end
    -- only the first window of a corpse counts (skinning comes later and is not loot of the kill)
    for guid in pairs(opened) do
        local d = deaths[guid]
        deaths[guid], done[guid] = nil, GetTime()
        record(d, got[guid])
    end
end

QR.RegisterReady(function()
    if not (QR_GEN and QR_GEN.dropm and CreateFrame) then return end
    buildIndex()
    DT.canSeeEmpty = CanLootUnit ~= nil
    DT.Recompute()
    local useCombatLog = not _G.issecretvalue and CombatLogGetCurrentEventInfo ~= nil
    local f = CreateFrame("Frame")
    for _, e in ipairs({ "LOOT_READY", "LOOT_CLOSED", "UNIT_HEALTH", "PLAYER_TARGET_CHANGED",
        useCombatLog and "COMBAT_LOG_EVENT_UNFILTERED" or nil }) do
        pcall(f.RegisterEvent, f, e)
    end
    f:SetScript("OnEvent", function(_, event, unit)
        if event == "COMBAT_LOG_EVENT_UNFILTERED" then
            local _, sub, _, src, _, srcFlags, _, dest = CombatLogGetCurrentEventInfo()
            if sub == "UNIT_DIED" then
                if tagged[dest] then tagged[dest] = nil; noteDeath(dest) end
            elseif src and srcFlags and bit.band(srcFlags, MINE_OR_PARTY) ~= 0 and type(sub) == "string"
                and (sub:find("_DAMAGE$") or sub == "SWING_DAMAGE") and npcOf(dest) and npcItems[npcOf(dest)] then
                tagged[dest] = GetTime()
            end
        elseif event == "UNIT_HEALTH" or event == "PLAYER_TARGET_CHANGED" then
            -- without the combat log: your target dying, tapped by you or your party
            if useCombatLog or (event == "UNIT_HEALTH" and unit ~= "target") then return end
            if UnitIsTapDenied and UnitExists("target") and UnitIsDead("target") and not UnitIsTapDenied("target") then
                local ok, guid = pcall(UnitGUID, "target")
                if ok and guid then noteDeath(guid, true) end
            end
        elseif event == "LOOT_READY" then
            local ok, err = pcall(onLoot)
            if not ok then QR.Print("drop record: %s", tostring(err)) end
        elseif event == "LOOT_CLOSED" then
            looting = false
        end
    end)
end)

-- The first quest that needs this item (report labels).
function DT.QuestOf(item)
    local list = itemNeed and itemNeed[item]
    return list and list[1] and list[1][1]
end

-- Clear your counts (settings page).
function DT.Clear()
    if QuestRatingDB then QuestRatingDB.dropObs, QuestRatingDB.dropFix, QuestRatingDB.dropUse = {}, {}, {} end
    wipe(groups)
    QR.InvalidateQuest()
end
