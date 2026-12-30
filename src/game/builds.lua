-- Everyone's build: shown beside the game's own boon screen, and used to offer
-- boons the others don't have when a player asks for that.
local B = {}
MP_Builds = B

local net = MP_Net
local clock = (rom.socket or require("socket")).gettime
local function S() return MP_Sync end
local function L() return MP_Sync.own end

B.mates = {}   -- slot -> { name =, list = { { n =, r =, s = } }, has = { trait -> true } }
local CHUNK = 700

-- Shared wire representation for one boon. Trades require the exact canonical
-- single item, rather than accepting a partial build-list match.
function B.packTrait(t)
    return t.n .. ":" .. (t.r or "") .. ":" .. t.s
end
function B.unpackTrait(s)
    if type(s) ~= "string" then return nil end
    local n, r, raw = s:match("^([%w_]+):([%w_]+):(%d+)$")
    local count = tonumber(raw)
    if not count or count < 1 or count > 1000 or tostring(count) ~= raw then return nil end
    return { n = n, r = r, s = count }
end
-- "ZeusWeaponBoon:Rare:2,..." for everything the game would show an icon for
function B.own()
	local hero = CurrentRun and CurrentRun.Hero
	if not hero then return "" end
	local count, order = {}, {}
	for _, t in pairs(hero.Traits or {}) do
		local data = t.Name and TraitData[t.Name]
		if data and (t.Icon or data.Icon) and not t.Hidden and not t.MetaUpgrade then
			local c = count[t.Name]
			if not c then
				c = { n = t.Name, r = t.Rarity or "", s = 0, slot = t.Slot and 0 or 1 }
				count[t.Name] = c
				order[#order + 1] = c
			end
			c.s = c.s + (tonumber(t.StackNum) or 1)
		end
	end
	table.sort(order, function(a, b) if a.slot ~= b.slot then return a.slot < b.slot end return a.n < b.n end)
	local out = {}
	for i, c in ipairs(order) do if i <= 60 then out[#out + 1] = B.packTrait(c) end end
	-- the arcana cards laid out ("@": earlier versions of the mod pass over these)
	local cards = {}
	for name, state in pairs(GameState and GameState.MetaUpgradeState or {}) do
		local card = type(state) == "table" and state.Equipped and MetaUpgradeCardData and MetaUpgradeCardData[name]
		if card and card.Image and (not card.TraitName or not HeroHasTrait or HeroHasTrait(card.TraitName)) then cards[#cards + 1] = name end
	end
	table.sort(cards, function(a, b)
		local x, y = MetaUpgradeCardData[a].Image, MetaUpgradeCardData[b].Image
		if x ~= y then return x < y end
		return a < b
	end)
	for i, name in ipairs(cards) do if i <= 30 then out[#out + 1] = "@" .. name .. "::1" end end
	return table.concat(out, ",")
end

function B.parse(text)
	local list, has, cards = {}, {}, {}
	for n, r, s in tostring(text):gmatch("([^:,]+):([^:,]*):(%d+)") do
		local card = n:sub(1, 1) == "@" and MetaUpgradeCardData and MetaUpgradeCardData[n:sub(2)]
		if card and type(card.Image) == "string" then cards[#cards + 1] = card.Image
		elseif TraitData[n] then list[#list + 1] = { n = n, r = r ~= "" and r or nil, s = tonumber(s) } has[n] = true end
	end
	return list, has, cards
end

function B.publish(t)
	if t < (B.nextLook or 0) then return end
	B.nextLook = t + 2
	if not S().route.runId or not net.isActive() or not L().inRun() then B.sent = nil return end
	local who = {}
	for slot, p in pairs(net.players) do who[#who + 1] = slot .. tostring(p.name) end
	table.sort(who)
	local text = B.own()
	local key = table.concat(who, "/") .. "|" .. L().runTag() .. "|" .. text
	if key == B.sent then return end
	B.sent = key
	B.version = (B.version or math.floor(t) % 100000) + 1
	local n = math.max(1, math.ceil(#text / CHUNK))
	for i = 1, n do
		L().send({ e = "build", run = L().runTag(), v = B.version, i = i, n = n, s = text:sub((i - 1) * CHUNK + 1, i * CHUNK) })
	end
end

local parts = {}
function B.receive(from, m)
	if type(m.s) ~= "string" or type(m.i) ~= "number" or type(m.n) ~= "number" or m.n > 12 then return end
	local p = parts[from]
	if not p or p.v ~= m.v then p = { v = m.v, got = 0 } parts[from] = p end
	if p[m.i] then return end
	p[m.i], p.got = m.s, p.got + 1
	if p.got < m.n then return end
	parts[from] = nil
	local list, has, cards = B.parse(table.concat(p, "", 1, m.n))
	B.mates[from] = { name = net.players[from] and net.players[from].name, list = list, has = has, cards = cards, run = m.run }
	B.dirty = true
end

-- ----------------------------------------------------------------- the view
-- While the boon screen is open: side by side in the free space below the
-- description. (Below the party panel the game's keyword boxes covered it.)
local view
local PER_ROW, STEP = 7, 43
local CARDS, CARD_STEP, CARD_LINE = 10, 29.5, 43 -- the arcana, small
local LEFT, BOTTOM, WIDE, GAP = 506, 200, 310, 8 -- (clear of the magick bar and the spoken lines)
B.PINS = 4 -- this many pinned descriptions need the space themselves

function B.close() MP_Panel.close(view) view = nil end

function B.viewTick()
	local open = ActiveScreens and ActiveScreens.TraitTrayScreen and not ActiveScreens.TraitTrayScreen.Closing and not ActiveScreens.RunClear
	if open and #(ActiveScreens.TraitTrayScreen.Pins or {}) >= B.PINS then open = false end
	if not open or not S().route.runId or config.ShowHud == false or not net.isActive() then if view then B.close() end return end
	if view and not B.dirty and view.gen == S().gen then return end
	B.dirty = nil
	B.close()
	local rows, height = {}, 0
	for slot, m in pairs(B.mates) do
		if net.players[slot] and slot ~= L().me() and m.run == L().runTag() and #m.list > 0 then
			local lines = math.min(4, math.ceil(#m.list / PER_ROW))
			local cards = math.min(3, math.ceil(#(m.cards or {}) / CARDS))
			rows[#rows + 1] = { slot = slot, m = m, lines = lines, cards = cards }
			height = math.max(height, 58 + lines * STEP + cards * CARD_LINE)
		end
	end
	if #rows == 0 then return end
	table.sort(rows, function(a, b) return a.slot < b.slot end)
	local wide = #rows * WIDE + (#rows - 1) * GAP
	view = MP_Panel.open(LEFT + wide / 2, ScreenHeight - BOTTOM - height / 2, wide, height)
	for c, r in ipairs(rows) do
		local left, y = (c - 1) * (WIDE + GAP) - wide / 2, 24 - height / 2
		view.text(left + 14, y, MP_Party.shortName(net.players[r.slot].name), 16, MP_Panel.gold, "Left", true)
		for i, item in ipairs(r.m.list) do
			local line = math.floor((i - 1) / PER_ROW)
			if line >= r.lines then break end
			local data = TraitData[item.n]
			local dx, dy = left + 27 + ((i - 1) % PER_ROW) * STEP, y + 36 + line * STEP
			view.icon(dx, dy, data.Icon, 0.24)
			local ok, frame = pcall(GetTraitFrame, { Name = item.n, Rarity = item.r, Frame = data.Frame, NoFrame = data.NoFrame, FrameRarities = data.FrameRarities })
			if ok and frame then view.icon(dx, dy, frame, 0.24) end
			if item.s > 1 then view.text(dx + 12, dy + 13, tostring(item.s), 12) end
		end
		y = y + 34 + r.lines * STEP
		for i, image in ipairs(r.m.cards or {}) do
			local line = math.floor((i - 1) / CARDS)
			if line >= r.cards then break end
			view.icon(left + 22 + ((i - 1) % CARDS) * CARD_STEP, y + 6 + line * CARD_LINE, image, 0.068)
		end
	end
end

-- ------------------------------------------------------- a friend's own tab
-- In the game's boon screen, beside its own tabs: one for each friend, with
-- their boons drawn like the player's own. Choose a boon there and the game
-- shows its description, as strong as the friend has it.
B.TAB = "MP_Build"

local function friends()
	local list = {}
	if not S().route.runId or not net.isActive() or not L().inRun() then return list end
	for slot, m in pairs(B.mates) do
		if net.players[slot] and slot ~= L().me() and m.run == L().runTag() and #m.list > 0 then list[#list + 1] = slot end
	end
	table.sort(list)
	return list
end

-- One of their boons as the game would make it, or nil if it can't be shown.
function B.trait(item)
	local ok, trait = pcall(GetProcessedTraitData, { Unit = CurrentRun.Hero, TraitName = item.n, Rarity = item.r, StackNum = item.s > 1 and item.s or nil })
	if not ok or type(trait) ~= "table" then return nil end
	trait.Name, trait.Rarity = item.n, item.r or trait.Rarity
	if item.s > 1 then trait.StackNum = item.s end
	pcall(ExtractValues, CurrentRun.Hero, trait, trait)
	local other = trait.MergeTooltipExtractDataWithTrait
	-- (it takes a number from another boon, which this player may not have)
	if other and not (CurrentRun.Hero.TraitDictionary and CurrentRun.Hero.TraitDictionary[other]) then trait.MergeTooltipExtractDataWithTrait = nil end
	if not pcall(GetTraitIcon, trait) then return nil end
	local fine = pcall(GetTraitTooltipTitle, trait) and pcall(GetTraitTooltip, trait, { ForTraitTray = true })
	return trait, fine
end

function B.drawTab(screen, category)
	local mate = B.mates[category.MPSlot]
	if not mate then return end
	local group = screen.ComponentData.DefaultGroup
	local perColumn = screen.TraitsPerColumn
	-- more than fit in the game's four columns stand closer together
	local columns = math.ceil(#mate.list / perColumn)
	local stepX = columns > 4 and screen.TraitSpacingX * 4 / columns or screen.TraitSpacingX
	local first
	for i, item in ipairs(mate.list) do
		local trait, fine = B.trait(item)
		if trait then
			local x = screen.TraitStartX + math.floor((i - 1) / perColumn) * stepX
			local y = ScreenHeight - screen.TraitStartBottomOffset + ((i - 1) % perColumn) * screen.TraitSpacingY
			local icon = CreateScreenComponent({ Name = fine and "TraitTrayIconButton" or "BlankObstacle", X = x, Y = y, Group = group, Scale = 0.5, Alpha = 0 })
			SetAnimation({ Name = GetTraitIcon(trait), DestinationId = icon.Id })
			SetAlpha({ Id = icon.Id, Fraction = 1, Duration = 0.1 })
			if fine then
				AttachLua({ Id = icon.Id, Table = icon })
				icon.Screen, icon.TraitData, icon.OffsetX, icon.OffsetY = screen, trait, x, y
				icon.OnMouseOverFunctionName, icon.OnMouseOffFunctionName = "TraitTrayIconButtonMouseOver", "TraitTrayIconButtonMouseOff"
				icon.OnPressedFunctionName = "PinTraitDetails"
				icon.PinIconScale, icon.PinIconFrameScale, icon.HighlightAnimScale, icon.TrayHighlightAnimScale = 0.26, 0.27, 0.27, 1
				CreateTextBox({ Id = icon.Id, UseDescription = true, VariableAutoFormat = "BoldFormatGraft", Scale = 0, Hide = true })
				table.insert(screen.Components, icon)
				screen.TraitComponentDictionary[TraitTrayGetUniqueName(icon)] = icon
				first = first or icon
			end
			screen.Icons[icon.Id] = icon
			local ok, frame = pcall(GetTraitFrame, trait)
			if ok and frame then
				local id = CreateScreenObstacle({ Name = "BlankObstacle", Group = group, X = x, Y = y, Scale = 0.5, Alpha = 0 })
				Attach({ Id = id, DestinationId = icon.Id })
				SetAnimation({ Name = frame, DestinationId = id })
				SetAlpha({ Id = id, Fraction = 1, Duration = 0.1 })
				table.insert(screen.Frames, id)
			end
			if item.s > 1 then
				local id = CreateScreenObstacle({ Name = "BlankObstacle", Group = group, X = x + 24, Y = y + 26 })
				CreateTextBox({ Id = id, Text = tostring(item.s), Font = "NumericP22UndergroundSCHeavy", FontSize = 18, Color = { 1, 1, 1, 1 },
					OutlineThickness = 2, OutlineColor = { 0, 0, 0, 1 }, ShadowColor = { 0, 0, 0, 1 }, ShadowOffset = { 0, 2 }, Justification = "Center" })
				table.insert(screen.Frames, id)
			end
		end
	end
	if first then
		wait(0.02)
		SetHighlightedTraitFrame(screen, first)
	end
end

-- The tabs go into the list the game makes its tab buttons from.
function B.addTabs(args)
	local list = friends()
	if #list == 0 or args.HideCloseButton then return nil end
	local over = args.OverwriteSelf or {}
	local own = over.ItemCategories or DeepCopyTable(ScreenData.TraitTrayScreen.ItemCategories)
	local taken, count = {}, 0
	for _, c in ipairs(own) do
		taken[c.Name] = true
		if c.MPSlot then return nil end
		if c.GameStateRequirements == nil or IsGameStateEligible(c, c.GameStateRequirements) then count = count + 1 end
	end
	local added = {}
	for _, slot in ipairs(list) do
		local name = MP_Party.shortName(net.players[slot].name)
		local full = name -- the game writes a tab's name above the icons
		if taken[full] then full = name .. " (" .. slot .. ")" end
		taken[full] = true
		own[#own + 1] = { Name = full, MPSlot = slot, BackgroundAnimation = "GUI\\HUD\\TraitTrayBacking_NoHeader", GameStateRequirements = {},
			DisplayFunctionName = "MP_FriendBuild", OpenedOnce = true }
		added[#added + 1] = { full = full, name = name }
	end
	over.ItemCategories = own
	-- the game centers its four tabs; more of them go on to the right
	local screen = ScreenData.TraitTrayScreen
	local n = count + #added
	if n > 4 then over.CategoryCenterX = screen.CategoryCenterX + (n - 4) * screen.CategorySpacingX / 2 end
	args.OverwriteSelf = over
	return added
end

function B.nameTabs(screen, added)
	for _, a in ipairs(added) do
		local button = screen and not screen.Closing and screen.Components["Category" .. a.full]
		if button then
			local _, count = a.name:gsub("[%z\1-\127\194-\244]", "")
            local size = count > 10 and 13 or count > 6 and 16 or 20
			CreateTextBox({ Id = button.Id, Text = a.name, Font = MP_Texts and MP_Texts.font() or "P22UndergroundSCMedium", FontSize = size, Color = { 1, 1, 1, 1 }, Justification = "Center",
				Width = 100, OffsetX = 0, OffsetY = 0, OutlineColor = { 0.113, 0.113, 0.113, 1 }, OutlineThickness = 2, ShadowColor = { 0, 0, 0, 1 }, ShadowOffset = { 0, 2 } })
		end
	end
end

function B.install(hook)
	game.MP_FriendBuild = function(screen, category) S().guard("friendTab", B.drawTab, screen, category) end
	if type(game.TraitTrayScreenSetupTabs) ~= "function" and type(game.OpenTraitTrayScreen) ~= "function" then return end
	hook("OpenTraitTrayScreen", function(base, args, ...)
		if type(args) == "table" then B.newTabs = S().guard("addBuildTabs", B.addTabs, args) end
		return base(args, ...)
	end)
	if type(game.TraitTrayScreenSetupTabs) == "function" then
		hook("TraitTrayScreenSetupTabs", function(base, screen, ...)
			local res = table.pack(base(screen, ...))
			if B.newTabs then S().guard("nameBuildTabs", B.nameTabs, screen, B.newTabs) end
			B.newTabs = nil
			return table.unpack(res, 1, res.n)
		end)
	end
end

-- ------------------------------------------------------- different boons
-- Rolls the offer a few times, always with the game's own rules, and keeps the
-- one with the fewest boons a friend already has. The god and kind of reward
-- stay the same, and with few boons left to offer some may still overlap.
B.TRIES = 6

function B.wanted(loot)
	if config.PreferDifferentBoons ~= true or type(loot) ~= "table" or not loot.GodLoot or loot.TransformingTraits then return false end
	local room = CurrentRun and CurrentRun.CurrentRoom
	return room and not room.ForceLootTableFirstRun and true or false
end

function B.overlap(loot)
	local n = 0
	for _, o in pairs(loot.UpgradeOptions or {}) do
		for slot, m in pairs(B.mates) do
			if net.players[slot] and m.run == L().runTag() and m.has[o.ItemName] then n = n + 1 break end
		end
	end
	return n
end

function B.roll(seed, base, loot, ...)
	if not B.wanted(loot) then return S().withSeed(seed, base, loot, ...) end
	local best, least
	for i = 0, B.TRIES - 1 do
		local s = (seed + i * 7919) % 2147483647
		local res = table.pack(S().withSeed(s, base, loot, ...))
		local n = B.overlap(loot)
		if n == 0 then return table.unpack(res, 1, res.n) end
		if not least or n < least then best, least = s, n end
	end
	return S().withSeed(best, base, loot, ...)
end

function B.tick()
	S().guard("builds", B.publish, clock())
	S().guard("buildView", B.viewTick)
end

B.events = { build = B.receive }

return B
