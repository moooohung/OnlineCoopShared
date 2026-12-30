-- Shop trade. A transaction is scoped to one shared run, peer and shop depth.
-- The proposal/accept phase changes nothing. Once the proposer sends commit,
-- its debit remains in escrow until the receiver's terminal answer is known.
-- Retrying either packet cannot debit, credit, or refund twice.
local T = {}
MP_Trade = T
local net = MP_Net
local clock = (rom.socket or require("socket")).gettime
local function S() return MP_Sync end
local function L() return MP_Sync.own end
local function text(s, ...)
    if MP_Texts then return MP_Texts.t(s, ...) end
    return select("#", ...) > 0 and string.format(s, ...) or s
end
local function notice(s, ...) S().notify(text(s, ...)) end
local function room() return CurrentRun and CurrentRun.CurrentRoom end
local function hero() return CurrentRun and CurrentRun.Hero end
local function integer(v, lo, hi)
    return type(v) == "number" and v >= lo and v <= hi and v == math.floor(v)
end
local LIMIT, WAIT, RETRY = 99999, 90, 2
local NONE = "-"
local function money()
    return GetResourceAmount and GetResourceAmount("Money") or 0
end
local function maxHealth()
    local h = hero()
    if GetHeroMaxAvailableHealth then
        local ok, maximum = pcall(GetHeroMaxAvailableHealth)
        if ok and type(maximum) == "number" then return math.min(maximum, h.MaxHealth) end
    end
    return h.MaxHealth
end
local function journal()
    if not CurrentRun or not L().inRun() then return nil end
    local run = L().runTag()
    local j = CurrentRun.MPTrades
    -- A saved journal belongs to the original shared run, even if its network
    -- transport briefly disappears. Do not overwrite committed escrow.
    if j and j.run ~= run then return nil end
    if not j then
        if config.ShopTrade ~= true or not S().route.runId then return nil end
        j = { run = run, seq = 0, used = {}, outcomes = {} }
        CurrentRun.MPTrades = j
    end
    if not j.identity then j.identity = ("%d.%d"):format(L().me(), math.floor(clock() * 1000000)) end
    return j
end
local function linkedPeer(slot, name)
    local r = S().remote[slot]
    local p = net.players[slot]
    return integer(slot, 1, net.MAX_PLAYERS or 4) and slot ~= L().me()
        and p and (not name or p.name == name)
        and r and r.ir and r.fr == L().runTag()
        and clock() - (r.t or 0) < 30
end
local function peer(slot, name)
    if not linkedPeer(slot, name) then return false end
    local r = S().remote[slot]
    return not r.dead and not r.dn
end
local function safe()
    local h, r = hero(), room()
    if not h or h.IsDead or MP_Party.down or not r or r.Leaving or not L().inRun()
        or S().hold or L().settingUp() or next(ActiveScreens or {}) then return false end
    if SessionMapState and SessionMapState.ActiveUseTarget then return false end
    if MP_Party.reviving and MP_Party.reviving() then return false end
    local enc = r.Encounter
    if not enc then return true end
    local kind = enc.EncounterType or (EncounterData and EncounterData[enc.Name] and EncounterData[enc.Name].EncounterType)
    return kind == "NonCombat" or enc.Completed == true or r.ExitsUnlocked == true
end

-- Only real, persistent god boons can be reconstructed from the three fields
-- used by the build protocol. One-shot, expiring and charged boons cannot be
-- traded and regenerated with fresh uses.
local function transferable(d)
    return d and not (d.Hidden or d.MetaUpgrade or d.RemainingUses or d.Uses
        or d.Duration or d.OnExpire or d.AcquireFunctionName or d.HealOnAcquire
        or d.AddLastStand or d.StartingTime or d.ActivatedThisBiome ~= nil
        or d.LifestealUses or d.MoneyMultiplier
        or d.AddOutgoingLifestealModifiers and d.AddOutgoingLifestealModifiers.LimitedUse)
end
local function validBoon(n, r, stack)
    if type(n) ~= "string" or not n:match("^[%w_]+$") or #n > 80
        or type(r) ~= "string" or not integer(stack, 1, 1000) then return false end
    local d = TraitData and TraitData[n]
    if not transferable(d) or not d.RarityLevels or not d.RarityLevels[r] then return false end
    local ok, is = pcall(IsGodTrait, n, { ForShop = true })
    return ok and is == true
end
local function owned(n)
    local result
    for _, trait in pairs(hero() and hero().Traits or {}) do
        if trait.Name == n then
            if result then return nil end -- ambiguous individual stack
            result = trait
        end
    end
    return result
end
local function descriptor(t)
    if not transferable(t) then return nil end
    local s = tonumber(t.StackNum) or 1
    if not validBoon(t.Name, t.Rarity, s) then return nil end
    return MP_Builds.packTrait({ n = t.Name, r = t.Rarity, s = s })
end
local function unpackItem(s)
    if s == NONE then return { kind = "none" } end
    if type(s) ~= "string" or #s > 140 then return nil end
    local kind, amount = s:match("^([gh]):(%d+)$")
    if kind then
        amount = tonumber(amount)
        if not integer(amount, 1, LIMIT) or s ~= kind .. ":" .. amount then return nil end
        return { kind = kind == "g" and "gold" or "health", a = amount }
    end
    local item = MP_Builds.unpackTrait(s)
    if not item or not validBoon(item.n, item.r, item.s) then return nil end
    item.kind = "boon"
    return item
end
local function itemText(item)
    if not item or item.kind == "none" then return text("Nothing") end
    if item.kind == "gold" then return text("%d gold", item.a) end
    if item.kind == "health" then return text("%d Life", item.a) end
    local name = item.n
    if GetDisplayName then
        local ok, value = pcall(GetDisplayName, { Text = item.n })
        if ok and type(value) == "string" and value ~= "" then name = value end
    end
    return name .. " / " .. text(item.r) .. " / Lv. " .. item.s
end
local function canGive(item)
    if item.kind == "none" then return true end
    if item.kind == "gold" then return money() >= item.a and type(SpendResource) == "function" and type(AddResource) == "function" end
    if item.kind == "health" then return hero().Health - item.a >= 1 end
    local t = owned(item.n)
    return t ~= nil and descriptor(t) == MP_Builds.packTrait(item)
        and type(RemoveTraitData) == "function" and type(AddTraitToHero) == "function"
end
local function dependencies(name, ignored)
    local d = TraitRequirements and TraitRequirements[name]
    if not d then return true end
    local function has(n) return n ~= ignored and owned(n) ~= nil end
    local function count(list)
        local n = 0
        for _, trait in ipairs(list or {}) do if has(trait) then n = n + 1 end end
        return n
    end
    if d.OneOf and count(d.OneOf) >= 1 then return true end
    if d.TwoOf and count(d.TwoOf) >= 2 then return true end
    if d.OneFromEachSet then
        for _, group in ipairs(d.OneFromEachSet) do if count(group) < 1 then return false end end
        return true
    end
    return false
end
local function canTake(item, giving, restore)
    if item.kind == "none" then return true end
    if item.kind == "gold" then return type(AddResource) == "function" and type(SpendResource) == "function" end
    if item.kind == "health" then
        local after = hero().Health - (giving and giving.kind == "health" and giving.a or 0)
        return after + item.a <= maxHealth()
    end
    local d = TraitData[item.n]
    local ignored = giving and giving.kind == "boon" and giving.n
    for _, own in pairs(hero().Traits or {}) do
        if own.Name ~= ignored then
            if own.Name == item.n then return false end
            if d.Slot and (d.Slot == own.Slot or d.Slot == own.AltSlot) then return false end
            if d.AltSlot and (d.AltSlot == own.Slot or d.AltSlot == own.AltSlot) then return false end
        end
    end
    if restore then return type(AddTraitToHero) == "function" end
    if type(IsTraitEligible) ~= "function" then return false end
    local ok, eligible = pcall(IsTraitEligible, d, {})
    return ok and eligible and dependencies(item.n, ignored)
end
local function canExchange(give, take)
    -- Offering the same asset to oneself in both directions has no purpose.
    if give.kind == "boon" and take.kind == "boon" and give.n == take.n then return false end
    return (give.kind ~= "none" or take.kind ~= "none") and canGive(give) and canTake(take, give)
end
local function updateHealth()
    if FrameState then FrameState.RequestUpdateHealthUI = true end
end
local function debit(item)
    if not canGive(item) then return nil end
    local escrow = { item = item }
    if item.kind == "gold" then
        local before = money()
        pcall(SpendResource, "Money", item.a, "OnlineCoopTrade", { SkipQuestStatusCheck = true, NoLifetimeEffect = true })
        local spent = before - money()
        if spent == 0 then return nil end
        if spent ~= item.a then escrow.uncertain = true end
    elseif item.kind == "health" then
        hero().Health = hero().Health - item.a
        updateHealth()
    elseif item.kind == "boon" then
        local t = owned(item.n)
        -- Preserve the same processed boon on a local refund, not a random
        -- new roll. RemoveTraitData clears its HUD IDs before retaining it.
        local ok = pcall(RemoveTraitData, hero(), t, { Silent = true, SkipExpire = true })
        if owned(item.n) then return nil end
        escrow.trait = t
        if ValidateMaxHealth then pcall(ValidateMaxHealth, true) end
        if ValidateMaxMana then pcall(ValidateMaxMana) end
        updateHealth()
        if not ok then escrow.uncertain = true end
    end
    return escrow
end
local function credit(item, rollback)
    if item.kind == "none" then return true end
    if item.kind == "health" then
        if not rollback and not canTake(item) then return false end
        -- On cancel, full Life is already the maximum possible restoration.
        hero().Health = math.min(maxHealth(), hero().Health + item.a)
        updateHealth()
        return true
    end
    if item.kind == "gold" then
        local before = money()
        pcall(AddResource, "Money", item.a, "OnlineCoopTrade", { NoLifetimeEffect = true, Silent = true })
        local added = money() - before
        if added ~= 0 and added ~= item.a then return nil end
        return added == item.a
    end
    if not canTake(item, nil, rollback ~= nil) then return false end
    local a = { TraitName = item.n, Rarity = item.r, StackNum = item.s > 1 and item.s or nil,
        SkipQuestStatusCheck = true, SkipNewTraitHighlight = true }
    if rollback and rollback.trait then
        a.TraitData, a.PreProcessedForDisplay = rollback.trait, true
        -- These IDs are not part of the boon and must not alias old objects.
        for _, key in ipairs({ "AnchorId", "TraitInfoCardId", "TraitInfoUsesId", "TraitInfoChargeId", "TraitIconOverlay", "TraitActiveOverlay" }) do
            a.TraitData[key] = nil
        end
    end
    local ok = pcall(AddTraitToHero, a)
    local got = owned(item.n)
    if ValidateMaxHealth then pcall(ValidateMaxHealth, true) end
    if ValidateMaxMana then pcall(ValidateMaxMana) end
    updateHealth()
    -- Even if the engine failed after insertion, never retry an added boon.
    if got then
        if descriptor(got) ~= MP_Builds.packTrait(item) then return nil end -- ownership changed; never refund against a partial credit
        return true
    end
    return false
end
local function send(rec, event, more)
    if not net.isActive() or not linkedPeer(rec.peer, rec.name) then return false end
    local j = journal()
    if not j then return false end
    local m = { e = event, run = rec.run, id = rec.id, shop = rec.shop, to = rec.peer, sender = j.identity, recipient = rec.identity }
    for k, v in pairs(more or {}) do m[k] = v end
    -- The network adds the authenticated slot. Don't enqueue while reconnecting;
    -- this journal retries once its original counterpart is present again.
    L().send(m)
    rec.sent = clock()
    return true
end
local function wire(rec, event)
    return send(rec, event, { offer = rec.offer, want = rec.want })
end
local function matching(rec, from, m)
    return rec and rec.id == m.id and rec.peer == from and rec.name == net.players[from].name
        and rec.run == m.run and rec.shop == m.shop and (not rec.identity or rec.identity == m.sender)
end
local function mark(j, rec)
    j.used[rec.shop] = true
    if rec.localShop then j.used[rec.localShop] = true end
end
local function settleIncoming(j, rec, accepted)
    rec.result = accepted and "done" or "rejected"
    rec.escrow = nil
    j.outcomes[rec.id] = rec
    j.incoming = nil
    if accepted then mark(j, rec) end
    send(rec, "tradeOutcome", { result = rec.result })
end
local function cancelOffer(j, rec, yieldTo)
    if rec.phase ~= "offered" then return false end
    send(rec, "tradeCancel")
    j.outgoing = nil
    if yieldTo and j.used[rec.shop] == rec.id then j.used[rec.shop] = nil end
    notice("Trade cancelled.")
    return true
end
local function resolveOutgoing(j, rec)
    if not safe() then return false end
    if rec.phase == "received" then
        local applied = credit(unpackItem(rec.want))
        if applied == nil then rec.phase = "uncertain" notice("Trade recovery is pending.") return false end
        if not applied then return false end
        mark(j, rec)
        notice("Trade completed with %s.", L().playerName(rec.peer))
    elseif rec.phase == "refund" then
        local restored = credit(rec.escrow.item, rec.escrow)
        if restored == nil then rec.phase = "uncertain" notice("Trade recovery is pending.") return false end
        if not restored then return false end
        notice("Trade cancelled; your payment was returned.")
    else return false end
    rec.result = rec.phase == "received" and "done" or "rejected"
    rec.escrow = nil
    -- Keep a terminal record to acknowledge duplicate outcomes after reconnect.
    j.outcomes[rec.id] = rec
    j.outgoing = nil
    send(rec, "tradeAck", { result = rec.result })
    return true
end

function T.available()
    if config.ShopTrade ~= true or not net.isActive() or not MP_Gifts.inShop() or not safe() then return false end
    local j = journal()
    if not j or j.used[L().depth()] or j.outgoing or j.incoming then return false end
    for _, slot in ipairs(MP_Party.standing()) do if peer(slot) then return true end end
    return false
end
function T.propose(to, offered, requested)
    if not T.available() or not peer(to) then return false end
    local a, b = unpackItem(offered), unpackItem(requested)
    if not a or not b or not canExchange(a, b) then return false end
    local j, shop = journal(), L().depth()
    j.seq = j.seq + 1
    local id = ("%s.%d"):format(j.identity, j.seq)
    j.outgoing = { id = id, peer = to, name = net.players[to].name, run = j.run, shop = shop,
        localShop = shop, offer = offered, want = requested, phase = "offered", untilAt = clock() + WAIT }
    j.used[shop] = id
    wire(j.outgoing, "tradeOffer")
    notice("Trade offered to %s.", L().playerName(to))
    return true
end
function T.answer(accept)
    local j = journal()
    local rec = j and j.incoming
    if not rec or rec.phase ~= "offered" then return false end
    if not accept then settleIncoming(j, rec, false) return true end
    local a, b = unpackItem(rec.offer), unpackItem(rec.want)
    if config.ShopTrade ~= true or not safe() or not net.isActive() or not peer(rec.peer, rec.name) or j.used[rec.shop]
        or (rec.localShop and j.used[rec.localShop]) or not a or not b or not canExchange(b, a) then
        settleIncoming(j, rec, false)
        return false
    end
    j.used[rec.shop] = rec.id
    if rec.localShop then j.used[rec.localShop] = rec.id end
    rec.phase, rec.untilAt, rec.localDepth = "accepted", clock() + WAIT, L().depth()
    wire(rec, "tradeAccept")
    return true
end
function T.cancel()
    local j = journal()
    if not j then return false end
    if j.outgoing then return cancelOffer(j, j.outgoing) end
    if j.incoming and j.incoming.phase ~= "committed" and j.incoming.phase ~= "uncertain" then settleIncoming(j, j.incoming, false) return true end
    return false
end
function T.receive(from, m)
    if not net.isActive() or not linkedPeer(from) or not CurrentRun or m.run ~= L().runTag() or m.to ~= L().me()
        or type(m.id) ~= "string" or #m.id > 70 or not integer(m.shop, 1, 10000) then return end
    local j = journal()
    if not j or type(m.sender) ~= "string" or #m.sender > 40 or not m.sender:match("^%d+%.%d+$") or (m.recipient and m.recipient ~= j.identity) then return end
    if m.e ~= "tradeOffer" and m.e ~= "tradeCancel" and m.recipient ~= j.identity then return end
    local terminal = j.outcomes[m.id]
    if matching(terminal, from, m) then
        if m.e == "tradeAck" and terminal.result == m.result then terminal.acked = true
        elseif terminal.side == "proposer" then
            if m.e == "tradeOutcome" and terminal.result == m.result then
                send(terminal, "tradeAck", { result = terminal.result })
            end
        elseif m.e == "tradeCommit" or m.e == "tradeOffer" or m.e == "tradeCancel" then
            send(terminal, "tradeOutcome", { result = terminal.result })
        end
        return
    end
    if terminal then return end
    if m.e == "tradeOffer" then
        -- A sender cannot offer a transaction ID on somebody else's behalf.
        if config.ShopTrade ~= true or not peer(from) or m.id:match("^(%d+)%.%d+%.%d+$") ~= tostring(from) or m.id:match("^(.+)%.%d+$") ~= m.sender then return end
        local count = 0
        for _ in pairs(j.outcomes) do count = count + 1 if count >= 512 then return end end
        local a, b = unpackItem(m.offer), unpackItem(m.want)
        if not a or not b or a.kind == "none" and b.kind == "none" then return end
        local existing = j.incoming
        if matching(existing, from, m) then
            if existing.offer == m.offer and existing.want == m.want and existing.phase == "accepted" then wire(existing, "tradeAccept") end
            return
        end
        local candidate = { id = m.id, peer = from, name = net.players[from].name, run = j.run, shop = m.shop,
            phase = "offered", identity = m.sender, localShop = MP_Gifts.inShop() and L().depth() or nil,
            offer = m.offer, want = m.want, untilAt = clock() + WAIT }
        local r = S().remote[from]
        local function usedElsewhere(depth)
            local used = j.used[depth]
            return used and not (j.outgoing and j.outgoing.phase == "offered" and L().me() > from and used == j.outgoing.id)
        end
        local wantReject = not r.sh or r.dp ~= m.shop or usedElsewhere(m.shop)
            or candidate.localShop and usedElsewhere(candidate.localShop)
        if j.outgoing then
            if j.outgoing.phase ~= "offered" or L().me() < from then wantReject = true
            elseif not wantReject then cancelOffer(j, j.outgoing, true) end
        elseif j.incoming then
            if j.incoming.phase ~= "offered" or j.incoming.peer < from then wantReject = true
            elseif not wantReject then settleIncoming(j, j.incoming, false) end
        end
        if wantReject then
            candidate.result = "rejected"
            j.outcomes[candidate.id] = candidate
            send(candidate, "tradeOutcome", { result = "rejected" })
            return
        end
        j.incoming = candidate
        notice("%s offered you a trade.", L().playerName(from))
        return
    end
    local rec = j.outgoing
    if matching(rec, from, m) then
        if m.e == "tradeAccept" and m.offer == rec.offer and m.want == rec.want then
            if rec.phase == "committed" then wire(rec, "tradeCommit") return end
            if rec.phase ~= "offered" then return end
            rec.identity = m.sender
            local a, b = unpackItem(rec.offer), unpackItem(rec.want)
            if not safe() or not MP_Gifts.inShop() or L().depth() ~= rec.shop or j.used[rec.shop] ~= rec.id
                or not a or not b or not canExchange(a, b) then
                cancelOffer(j, rec)
                return
            end
            rec.escrow = debit(a)
            if not rec.escrow then cancelOffer(j, rec) return end
            if rec.escrow.uncertain then rec.phase = "uncertain" notice("Trade recovery is pending.") return end
            rec.phase, rec.side = "committed", "proposer"
            wire(rec, "tradeCommit")
        elseif m.e == "tradeOutcome" and (m.result == "done" or m.result == "rejected") then
            if rec.phase == "offered" and m.result == "rejected" then
                rec.identity = m.sender
                rec.side, rec.result = "proposer", "rejected"
                j.outcomes[rec.id], j.outgoing = rec, nil
                send(rec, "tradeAck", { result = rec.result })
                notice("Trade declined.")
            elseif rec.phase == "committed" then
                rec.phase = m.result == "done" and "received" or "refund"
                resolveOutgoing(j, rec)
            elseif rec.phase == "received" or rec.phase == "refund" then
                resolveOutgoing(j, rec)
            end
        end
        return
    end
    rec = j.incoming
    if not matching(rec, from, m) then return end
    if m.e == "tradeCancel" then
        if rec.phase ~= "committed" and rec.phase ~= "uncertain" then settleIncoming(j, rec, false) end
    elseif m.e == "tradeCommit" and m.offer == rec.offer and m.want == rec.want then
        if rec.phase == "committed" or rec.phase == "uncertain" then return end
        if rec.phase ~= "accepted" then settleIncoming(j, rec, false) return end
        local a, b = unpackItem(rec.offer), unpackItem(rec.want)
        if not safe() or L().depth() ~= rec.localDepth or j.used[rec.shop] ~= rec.id or rec.localShop and j.used[rec.localShop] ~= rec.id
            or not a or not b or not canExchange(b, a) then settleIncoming(j, rec, false) return end
        rec.escrow = debit(b)
        if not rec.escrow then settleIncoming(j, rec, false) return end
        if rec.escrow.uncertain then rec.phase = "uncertain" notice("Trade recovery is pending.") return end
        rec.phase = "committed"
        local applied = credit(a)
        if applied == nil then
            rec.phase = "uncertain"
            notice("Trade recovery is pending.")
        elseif applied then
            settleIncoming(j, rec, true)
            notice("Trade completed with %s.", L().playerName(from))
        else
            local restored = credit(rec.escrow.item, rec.escrow)
            if restored == nil then rec.phase = "uncertain" notice("Trade recovery is pending.")
            elseif restored then settleIncoming(j, rec, false) end
        end
        -- If refund itself cannot complete, it remains in committed state;
        -- the tick finishes the refund before emitting a rejected result.
    end
end

-- Game-thread panel. Never captures gameplay controls during combat.
local menu
local CONTROL = "CoopTrade"
function T.isOpen() return menu ~= nil end
function T.close()
    local m = menu
    menu = nil
    if not m then return end
    if m.blocked and RemoveControlBlock and SessionMapState and SessionMapState.PlayerControlBlocks then
        pcall(RemoveControlBlock, "Shout", CONTROL)
    end
    if m.movement and TogglePlayerMove then pcall(TogglePlayerMove, true, CONTROL) end
    if m.room == room() and m.gen == S().gen and not MP_Party.down then
        S().guard("tradeArms", MP_Party.disarm, false)
    end
    MP_Panel.close(m.panel)
end
local function show(mode)
    T.close()
    MP_Gifts.close()
    menu = { mode = mode, room = room(), gen = S().gen, field = 1 }
    if AddControlBlock and SessionMapState and SessionMapState.PlayerControlBlocks then
        AddControlBlock("Shout", CONTROL)
        menu.blocked = true
    end
    if TogglePlayerMove then
        pcall(TogglePlayerMove, false, CONTROL)
        menu.movement = true
    end
    S().guard("tradeArms", MP_Party.disarm, true)
    return menu
end
local function targets()
    local list = {}
    for _, slot in ipairs(MP_Party.standing()) do if peer(slot) then list[#list + 1] = slot end end
    return list
end
local function boons(to, mine)
    local choices = {}
    if mine then
        for _, t in pairs(hero().Traits or {}) do
            local s = descriptor(t)
            if s and owned(t.Name) then choices[#choices + 1] = s end
        end
    else
        local m = MP_Builds.mates[to]
        if m and m.run == L().runTag() and net.players[to] and m.name == net.players[to].name then
            for _, t in ipairs(m.list) do if validBoon(t.n, t.r, t.s) then choices[#choices + 1] = MP_Builds.packTrait(t) end end
        end
    end
    table.sort(choices)
    return choices
end
local function limitFor(m, mine, kind)
    local r = S().remote[m.to] or {}
    if kind == "gold" then return math.max(0, math.min(LIMIT, math.floor(mine and money() or r.gd or LIMIT))) end
    return math.max(0, math.min(LIMIT, math.floor((mine and hero().Health or r.hp or 1) - 1)))
end
local function changing(m, mine, way, kindOnly)
    local k = mine and "offer" or "want"
    local item = unpackItem(m[k]) or { kind = "none" }
    local kinds = { "none", "gold", "health", "boon" }
    if kindOnly then
        local at = 1
        for i, v in ipairs(kinds) do if item.kind == v then at = i end end
        for n = 1, #kinds do
            local kind = kinds[(at - 1 + n) % #kinds + 1]
            if kind == "none" then m[k] = NONE return end
            if kind == "boon" then
                local list = boons(m.to, mine)
                if #list > 0 then m[k] = list[1] return end
            else
                local limit = limitFor(m, mine, kind)
                if limit > 0 then m[k] = (kind == "gold" and "g:" or "h:") .. math.min(limit, kind == "gold" and 50 or 10) return end
            end
        end
    elseif item.kind == "boon" then
        local list, at = boons(m.to, mine), 0
        for i, s in ipairs(list) do if s == m[k] then at = i end end
        if #list > 0 then m[k] = list[(at - 1 + way) % #list + 1] else m[k] = NONE end
    elseif item.kind == "gold" or item.kind == "health" then
        local limit = limitFor(m, mine, item.kind)
        if limit < 1 then m[k] = NONE
        else m[k] = (item.kind == "gold" and "g:" or "h:") .. math.max(1, math.min(limit, item.a + way)) end
    end
end
function T.open()
    if not T.available() then return false end
    local list = targets()
    if #list == 0 then return false end
    local m = show("edit")
    m.to, m.offer, m.want = list[1], NONE, NONE
    changing(m, true, 1, true)
    return true
end
local function paint(m, j)
    MP_Panel.close(m.panel)
    local p = MP_Panel.open(ScreenWidth / 2, ScreenHeight * 0.45, 760, 285, text("SHOP TRADE"))
    m.panel = p
    local function row(y, label, value, on)
        p.rect(0, y, 712, 44, on and { 0.055, 0.29, 0.26, 1 } or { 0.014, 0.031, 0.054, 1 }, 0.96)
        p.text(-340, y, text(label), 17, MP_Panel.gold, "Left")
        p.text(340, y, value, 17, on and MP_Panel.mint or MP_Panel.gold, "Right", true)
    end
    if m.mode == "edit" then
        row(-48, "Friend", MP_Party.shortName(L().playerName(m.to)), m.field == 1)
        row(0, "You give", itemText(unpackItem(m.offer)), m.field == 2)
        row(48, "You receive", itemText(unpackItem(m.want)), m.field == 3)
        p.text(0, 93, text("{SI} Next field   {I} Item kind   {A1}/{A2} Change"), 15, MP_Panel.mint)
        p.text(0, 121, text("{G} Offer trade   {A3} Cancel"), 15, MP_Panel.mint)
    else
        local r = j.incoming or j.outgoing
        if not r then return end
        local incoming = j.incoming ~= nil
        row(-48, "Friend", MP_Party.shortName(L().playerName(r.peer)))
        row(0, "You give", itemText(unpackItem(incoming and r.want or r.offer)))
        row(48, "You receive", itemText(unpackItem(incoming and r.offer or r.want)))
        if incoming and r.phase == "offered" then
            p.text(0, 105, text("{G} Accept trade   {A3} Decline"), 15, MP_Panel.mint)
        else
            p.text(0, 105, text("Waiting for trade confirmation..."), 15, MP_Panel.mint)
            p.text(0, 125, text("{A3} Close"), 15, MP_Panel.mint)
        end
    end
end
function T.tick()
    local j, t = journal(), clock()
    T.overlayAvailable = T.available()
    local ask = T.requestOpen
    T.requestOpen = nil
    local next_ = MP_Panel.pressed("trade", "SpecialInteract")
    local kind = MP_Panel.pressed("trade", "Use")
    local confirm = MP_Panel.pressed("trade", "Gift")
    local back = MP_Panel.pressed("trade", "Attack3")
    local less = MP_Panel.pressed("trade", "Attack1")
    local more = MP_Panel.pressed("trade", "Attack2")
    if not j then T.recoveryPending = false T.close() return end
    local a, b = j.outgoing, j.incoming
    T.recoveryPending = (a and a.phase ~= "offered") or (b and (b.phase == "committed" or b.phase == "uncertain")) or false
    if a then
        if a.phase == "offered" and (t > a.untilAt or not safe() or not MP_Gifts.inShop()
            or L().depth() ~= a.shop or not peer(a.peer, a.name) or not net.isActive()) then
            cancelOffer(j, a)
        elseif a.phase == "offered" and t - (a.sent or 0) >= RETRY then wire(a, "tradeOffer")
        elseif a.phase == "committed" and t - (a.sent or 0) >= RETRY then wire(a, "tradeCommit")
        elseif a.phase == "received" or a.phase == "refund" then resolveOutgoing(j, a) end
    end
    if b then
        if b.phase == "committed" then
            if safe() then
                local restored = credit(b.escrow.item, b.escrow)
                if restored == nil then b.phase = "uncertain" notice("Trade recovery is pending.")
                elseif restored then settleIncoming(j, b, false) end
            end
        elseif b.phase ~= "uncertain" and (t > b.untilAt or b.phase == "accepted" and (not safe() or not net.isActive() or not peer(b.peer, b.name))) then
            settleIncoming(j, b, false)
        elseif b.phase == "accepted" and t - (b.sent or 0) >= RETRY then wire(b, "tradeAccept") end
    end
    for _, rec in pairs(j.outcomes) do
        if rec.side ~= "proposer" and not rec.acked and t - (rec.sent or 0) >= RETRY then
            send(rec, "tradeOutcome", { result = rec.result })
        end
    end
    if menu and (menu.room ~= room() or menu.gen ~= S().gen or not safe() or not net.isActive()) then T.close() end
    if menu and menu.mode ~= "edit" and not j.incoming and not j.outgoing then T.close() end
    if not menu then
        if j.incoming and j.incoming.phase == "offered" and safe() and net.isActive() then
            show("review")
        elseif ask then T.open() end
        return
    end
    local m = menu
    if back then
        T.cancel()
        T.close()
        return
    end
    if m.mode == "edit" then
        if not T.available() then T.close() return end
        if next_ then m.field = m.field % 3 + 1 end
        local way = (more and 1 or 0) - (less and 1 or 0)
        if way ~= 0 and m.field == 1 then
            local list, at = targets(), 0
            for i, slot in ipairs(list) do if slot == m.to then at = i end end
            if #list == 0 then T.close() return end
            m.to, m.want = list[(at - 1 + way) % #list + 1], NONE
        elseif m.field ~= 1 and (kind or way ~= 0) then
            changing(m, m.field == 2, way, kind)
        end
        if confirm then
            if T.propose(m.to, m.offer, m.want) then m.mode = "review"
            else notice("This trade is not available.") end
        end
    elseif confirm and j.incoming and j.incoming.phase == "offered" then
        if not T.answer(true) then notice("This trade is not available.") end
    end
    local rec = j.incoming or j.outgoing
    local key = table.concat({m.mode, m.field, tostring(m.to), m.offer or "", m.want or "",
        rec and rec.id or "", rec and rec.phase or "", MP_Texts and MP_Texts.language() or "en"}, "/")
    if m.key ~= key then m.key = key paint(m, j) end
end

T.events = {}
for _, e in ipairs({ "tradeOffer", "tradeAccept", "tradeCommit", "tradeOutcome", "tradeCancel", "tradeAck" }) do
    T.events[e] = T.receive
    MP_Gifts.events[e] = T.receive
end
return T
