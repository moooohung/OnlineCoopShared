-- Giving gold or a Revive Token to a friend in Charon's shop.
--
-- A gift leaves the giver when it is sent and waits in their save until the
-- friend's game confirms it. It is sent again until then, and the friend's
-- game takes each one once. If the friend is gone, it comes back.
local G = {}
MP_Gifts = G

local net = MP_Net
local clock = (rom.socket or require("socket")).gettime
local function S() return MP_Sync end
local function L() return MP_Sync.own end
G.GOLD = 50   -- what the choice starts at
G.MOST = 99999
G.GIVE_UP = 25

local function gold() return GetResourceAmount and GetResourceAmount("Money") or 0 end

-- What is bought leaves the game's list (StoreLogic.lua:379): once wares were
-- out, it stays a shop, also when everything is sold.
function G.inShop()
	local room = CurrentRun and CurrentRun.CurrentRoom
	local wares = room and room.Store and room.Store.SpawnedStoreItems
	if wares and next(wares) ~= nil then room.MPShop = true end
	return S().route.runId and L().inRun() and net.isActive() and room and not room.Leaving and wares
		and room.MPShop and (MP_Party.down or not CurrentRun.Hero.IsDead) and not L().settingUp() or false
end

-- Friends in the same shop, fallen or not. (Who has fallen gives nothing away.)
function G.friends()
	local list = {}
	for _, all in ipairs({ MP_Party.standing(), MP_Party.fallen() }) do
		for _, slot in ipairs(all) do
			local r = S().remote[slot]
			if r and r.sh and r.dp == L().depth() then list[#list + 1] = slot end
		end
	end
	return list
end

function G.state(state)
	if MP_Party.tokens() > 0 then state.tk = MP_Party.tokens() end
	if G.inShop() then state.sh, state.gd = true, gold() end
end

-- As much as you like, from one coin to all you have.
function G.amount()
	return math.max(math.min(1, gold()), math.min(math.floor(G.chosen or G.GOLD), gold(), G.MOST))
end
-- A tap is one coin. Held, it goes on by itself, faster and faster.
function G.step(way, heldFor)
	local by = 1
	if heldFor then by = heldFor < 1 and 1 or heldFor < 2.2 and 5 or heldFor < 4 and 25 or 100 end
	local n = G.amount()
	-- in bigger steps it lands on round numbers
	if by > 1 then n = way > 0 and (math.floor(n / by) + 1) * by or (math.ceil(n / by) - 1) * by else n = n + way end
	G.chosen = math.max(1, math.min(n, gold(), G.MOST))
end

function G.give(to, kind)
	local n = kind == "token" and 1 or G.amount()
	if MP_Party.down or n < 1 or (kind == "token" and MP_Party.tokens() < 1) then return false end
	local ok = false
	for _, slot in ipairs(G.friends()) do if slot == to then ok = true end end
	if not ok or not G.inShop() then return false end
	if kind == "token" then
		if S().remote[to].dn then S().notify(L().playerName(to) .. " has fallen: use the token to revive them") return false end
		if (S().remote[to].tk or 0) > 0 then S().notify(L().playerName(to) .. " already has a Revive Token") return false end
		CurrentRun.MPTokens = MP_Party.tokens() - 1
	elseif not SpendResource("Money", n, "OnlineCoopGift") then
		return false
	end
	G.seq = (G.seq or math.floor(clock()) % 1000000) + 1
	local gift = { id = L().me() .. "." .. G.seq, to = to, name = net.players[to].name, k = kind, a = n }
	CurrentRun.MPGifts = CurrentRun.MPGifts or {}
	table.insert(CurrentRun.MPGifts, gift)
	G.at[gift.id] = clock()
	G.send(gift)
	return true
end

G.at, G.last = {}, {}
function G.send(g)
	G.last[g.id] = clock()
	L().send({ e = "gift", run = L().runTag(), id = g.id, to = g.to, k = g.k, a = g.a })
end

function G.receive(from, m)
	if m.run ~= L().runTag() or m.to ~= L().me() or not L().inRun() or type(m.id) ~= "string" then return end
	local seen = CurrentRun.MPGiftsSeen or {}
	CurrentRun.MPGiftsSeen = seen
	if not seen[m.id] then
		local n = tonumber(m.a) or 0
		if m.k == "token" then
			CurrentRun.MPTokens = MP_Party.tokens() + 1
			S().notify(L().playerName(from) .. " gave you a Revive Token")
		elseif m.k == "gold" and n >= 1 and n <= G.MOST then
			AddResource("Money", math.floor(n), "OnlineCoopGift")
			S().notify(L().playerName(from) .. " gave you " .. math.floor(n) .. " gold")
		else
			return
		end
		seen[m.id] = true
	end
	L().send({ e = "giftOk", run = L().runTag(), id = m.id, to = from })
end

function G.confirmed(from, m)
	if m.to ~= L().me() or not CurrentRun then return end
	for i, g in ipairs(CurrentRun.MPGifts or {}) do
		if g.id == m.id and g.to == from then
			table.remove(CurrentRun.MPGifts, i)
			MP_Stats.add("gifts", 1)
			S().notify("You gave " .. L().playerName(from) .. (g.k == "token" and " a Revive Token" or " " .. g.a .. " gold"))
			G.redraw = true
			return
		end
	end
end

function G.pending(t)
	if not L().inRun() or not CurrentRun.MPGifts or #CurrentRun.MPGifts == 0 or not L().online() then return end
	for i = #CurrentRun.MPGifts, 1, -1 do
		local g = CurrentRun.MPGifts[i]
		G.at[g.id] = G.at[g.id] or t
		local p = net.players[g.to]
		local there = net.isActive() and p and p.name == g.name
		if there and t - (G.last[g.id] or 0) > 3 and t - G.at[g.id] < G.GIVE_UP then
			G.send(g)
		elseif t - G.at[g.id] >= G.GIVE_UP and not net.isReconnecting() then
			table.remove(CurrentRun.MPGifts, i)
			if g.k == "token" then CurrentRun.MPTokens = MP_Party.tokens() + 1 else AddResource("Money", g.a, "OnlineCoopGift") end
			S().notify("Your gift to " .. tostring(g.name) .. " came back")
		end
	end
end

-- ---------------------------------------------------------------- the menu

local menu
local function block(on)
	if on and AddControlBlock and SessionMapState and SessionMapState.PlayerControlBlocks then
		menu.blocked = true
		AddControlBlock("Shout", "CoopGift")
	elseif not on and menu.blocked then
		pcall(RemoveControlBlock, "Shout", "CoopGift")
	end
end
function G.close()
	if not menu then return end
	block(false)
	if not MP_Party.down then S().guard("giftArms", MP_Party.disarm, false) end
	MP_Panel.close(menu.panel)
	menu = nil
end
function G.isOpen() return menu ~= nil or (MP_Trade and MP_Trade.isOpen()) or false end

function G.paint(list)
	MP_Panel.close(menu.panel)
	local h = 236 + 50 * #list
	local p = MP_Panel.open(ScreenWidth / 2, ScreenHeight * 0.47, 700, h, "SHARE WITH A FRIEND")
	menu.panel = p
	for i, slot in ipairs(list) do
		local dy, on = 64 - h / 2 + (i - 0.5) * 50, slot == menu.slot
		p.rect(0, dy, 652, 44, on and { 0.055, 0.29, 0.26, 1 } or { 0.014, 0.031, 0.054, 1 }, 0.96)
		p.text(-306, dy - 1, MP_Party.shortName(net.players[slot].name), 18, on and MP_Panel.mint or MP_Panel.gold, "Left", true)
		p.text(306, dy - 1, math.floor(S().remote[slot].gd or 0) .. " {!Icons.Currency}", 16, nil, "Right")
	end
	local n, have = G.amount(), gold()
	if have > 0 then
		p.text(0, h / 2 - 148, n .. " {!Icons.Currency}", 26, MP_Panel.gold)
		p.text(-306, h / 2 - 147, "{A1}  Less", 15, n > 1 and MP_Panel.mint or MP_Panel.grey, "Left")
		p.text(306, h / 2 - 147, "More  {A2}", 15, n < math.min(have, G.MOST) and MP_Panel.mint or MP_Panel.grey, "Right")
		-- how much of your purse that is
		p.rect(0, h / 2 - 114, 612, 6, { 0.014, 0.031, 0.054, 1 }, 0.96)
		local w = math.max(4, 612 * n / have)
		p.rect(-306 + w / 2, h / 2 - 114, w, 4, MP_Panel.gold, 0.95)
	end
	p.text(0, h / 2 - 78, "You have " .. have .. " {!Icons.Currency}" .. (MP_Party.tokens() > 0 and "   and a Revive Token" or ""), 15)
	local parts = {}
	if #list > 1 then parts[#parts + 1] = "{SI}  Next" end
	if have > 0 then parts[#parts + 1] = "{G}  Give " .. n .. " gold" end
	if MP_Party.tokens() > 0 then parts[#parts + 1] = "{I}  Give token" end
	if MP_Trade and MP_Trade.overlayAvailable then parts[#parts + 1] = "{SI} + Up  Trade" end
    parts[#parts + 1] = "{A3}  Close"
	if MP_Texts then for i, part in ipairs(parts) do parts[i] = MP_Texts.t(part) end end
	p.text(0, h / 2 - 28, table.concat(parts, "      "), 15, MP_Panel.mint)
end

-- Why there is nothing to trade in a shop with friends, for the log.
function G.explain(t)
	local room = CurrentRun and CurrentRun.CurrentRoom
	if G.offer or not room or not room.Store or not L().inRun() or L().settingUp() then G.whyAt = nil return end
	G.whyAt = G.whyAt or t
	if t - G.whyAt < 4 or G.whyRoom == room then return end
	G.whyRoom = room
	local parts = {}
	if not G.inShop() then parts[1] = "not in the shop here (wares " .. tostring(room.Store.SpawnedStoreItems and #room.Store.SpawnedStoreItems) .. ")" end
	for name in pairs(ActiveScreens or {}) do parts[#parts + 1] = "screen " .. tostring(name) end
	for slot, r in pairs(S().remote) do
		if net.players[slot] then
			parts[#parts + 1] = ("%s: shop %s, room %s of %s, run %s"):format(L().playerName(slot), tostring(r.sh), tostring(r.dp), tostring(L().depth()), tostring(r.fr == L().runTag()))
		end
	end
	S().logLine("No trading in " .. tostring(room.Name) .. ": " .. table.concat(parts, "; "))
end

function G.tick()
	local t = clock()
	S().guard("gifts", G.pending, t)
	local next_, give, token, back = MP_Panel.pressed("gift", "SpecialInteract"), MP_Panel.pressed("gift", "Gift"), MP_Panel.pressed("gift", "Use"), MP_Panel.pressed("gift", "Attack3")
	local list = not MP_Party.down and G.inShop() and not next(ActiveScreens or {}) and G.friends() or {}
	G.offer = #list > 0
	if MP_Trade then
		local was = MP_Trade.isOpen()
		S().guard("tradeTick", MP_Trade.tick)
		if was or MP_Trade.isOpen() then G.close() return end
		if next_ and MP_Trade.overlayAvailable then
			local ok, up = pcall(IsControlDown, { Name = "Up" })
			if not G.offer or (ok and up == true) then
				S().guard("openTrade", MP_Trade.open)
				if MP_Trade.isOpen() then return end
			end
		end
	end
	S().guard("whyNoTrade", G.explain, t)
	if not G.offer then G.close() return end
	if not menu then
		-- not while the button means something else to whoever stands there
		if next_ and not MP_Party.reviving() and not (SessionMapState and SessionMapState.ActiveUseTarget) then
			menu = { slot = list[1] }
			block(true)
			S().guard("giftArms", MP_Party.disarm, true) -- the attack buttons choose the amount
			S().guard("giftMenu", G.paint, list)
		end
		return
	end
	local at = 0
	for i, slot in ipairs(list) do if slot == menu.slot then at = i end end
	-- something in reach: the buttons are for that
	if back or (SessionMapState and SessionMapState.ActiveUseTarget) then G.close() return end
	local way = 0
	for control, dir in pairs({ Attack1 = -1, Attack2 = 1 }) do
		local ok, down = pcall(IsControlDown, { Name = control })
		if ok and down == true then way = way + dir end
	end
	if way == 0 then
		menu.since = nil
	elseif gold() > 0 then
		if menu.way ~= way or not menu.since then
			menu.since, menu.stepAt = t, t + 0.4
			G.step(way)
		elseif t >= menu.stepAt then
			menu.stepAt = t + 0.06
			G.step(way, t - menu.since)
		end
	end
	menu.way = way
	if next_ or at == 0 then menu.slot = list[at % #list + 1] G.redraw = true end
	if give and gold() > 0 then G.give(menu.slot, "gold") G.redraw = true end
	if token and MP_Party.tokens() > 0 then G.give(menu.slot, "token") G.redraw = true end
	local key = gold() .. "/" .. MP_Party.tokens() .. "/" .. G.amount() .. "/" .. tostring(MP_Trade and MP_Trade.overlayAvailable) .. "/" .. (MP_Texts and MP_Texts.language() or "en")
	for _, slot in ipairs(list) do key = key .. "/" .. slot .. ":" .. tostring(S().remote[slot].gd) end
	if G.redraw or key ~= menu.key then
		G.redraw, menu.key = nil, key
		S().guard("giftMenu", G.paint, list)
	end
end

G.events = { gift = G.receive, giftOk = G.confirmed }

return G
