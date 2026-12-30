-- What everyone did in a shared run: a tab of its own on the victory screen,
-- and after a defeat a table in the Crossroads.
--
-- Each game counts only its own player: health and armor its hits really took
-- off (no overkill, nothing on invulnerable enemies, no friend's hits), and
-- sends the totals, so repeated or lost messages can't change a sum. The
-- numbers are kept with the run, also over a stop and continue.
local St = {}
MP_Stats = St

local net = MP_Net
local clock = (rom.socket or require("socket")).gettime
local function S() return MP_Sync end
local function L() return MP_Sync.own end
St.FIELDS = { "damage", "boss", "taken", "kills", "assists", "revives", "falls", "gifts" }

local function counting() return S().route.runId ~= nil and L().online() and L().inRun() end

local function mine()
	local s = CurrentRun.MPStats
	if type(s) ~= "table" then s = {} CurrentRun.MPStats = s end
	return s
end

function St.add(field, n)
	if not counting() or not n or n <= 0 then return end
	local s = mine()
	s[field] = (s[field] or 0) + n
	St.dirty = true
end

function St.dealt(victim, byParty, hp, armor)
	if not byParty or not counting() or type(victim) ~= "table" then return end
	local n = 0
	if type(hp) == "number" and hp > 0 then n = hp - math.max(0, math.min(hp, tonumber(victim.Health) or 0)) end
	if type(armor) == "number" and armor > 0 then n = n + armor - math.max(0, math.min(armor, tonumber(victim.HealthBuffer) or 0)) end
	if n <= 0 then return end
	victim.MPMine = true
	St.add("damage", n)
	if victim.IsBoss then St.add("boss", n) end
end

function St.hurt(amount, overkill)
	if type(amount) == "number" then St.add("taken", amount - math.max(0, tonumber(overkill) or 0)) end
end

function St.publish(t)
	if not counting() or not net.isActive() or not CurrentRun.MPStats then return end
	local who = net.count() .. L().runTag()
	if not St.dirty and who == St.who then return end
	if t < (St.nextSend or 0) then return end
	St.nextSend, St.dirty, St.who = t + 3, nil, who
	local m = { e = "tally", run = L().runTag() }
	for _, f in ipairs(St.FIELDS) do m[f] = math.floor(CurrentRun.MPStats[f] or 0) end
	L().send(m)
end

local function keep(book, name, m)
	local row = book[name] or {}
	for _, f in ipairs(St.FIELDS) do row[f] = math.max(row[f] or 0, tonumber(m[f]) or 0) end
	book[name] = row
end

function St.receive(from, m)
	local p = net.players[from]
	if not p or type(m.run) ~= "string" then return end
	if St.result and St.result.run == m.run then
		keep(St.result.rows, p.name, m)
		St.repaint = true
	elseif CurrentRun and m.run == (counting() and L().runTag() or St.lastRun) then
		CurrentRun.MPTally = CurrentRun.MPTally or {}
		keep(CurrentRun.MPTally, tostring(p.name), m)
		St.repaint = true
	end
end

-- The last word on a run, sent as it ends for this player.
function St.finish()
	if not CurrentRun or not CurrentRun.MPStats then return end
	St.nextSend, St.dirty = 0, true
	St.publish(clock())
end

-- Back in the Crossroads: the numbers move out of the run, so they don't stay in the save.
function St.collect()
	if not CurrentRun or not CurrentRun.MPStats then return end
	local rows = CurrentRun.MPTally or {}
	local me = net.players[net.mySlot or 0]
	local name = me and me.name or config.PlayerName or "You"
	keep(rows, name, CurrentRun.MPStats)
	St.result = { run = St.lastRun or "?", rows = rows, me = name, won = CurrentRun.Cleared and true or false,
		done = St.tabFor ~= nil and St.tabFor == St.lastRun or nil } -- the victory screen had them already
	St.tabFor = nil
	CurrentRun.MPStats, CurrentRun.MPTally = nil, nil
end

local panel
function St.close() MP_Panel.close(panel) panel = nil end

local COLUMNS = { { "damage", "Damage" }, { "boss", "To bosses" }, { "taken", "Taken" }, { "kills", "Kills" }, { "assists", "Assists" },
	{ "revives", "Revives" }, { "falls", "Falls" }, { "gifts", "Gifts" } }

local function number(n)
	local s = tostring(math.floor(n or 0))
	while true do
		local r, k = s:gsub("^(%d+)(%d%d%d)", "%1,%2")
		s = r
		if k == 0 then return s end
	end
end

local function ranked(rows)
	local list = {}
	for name, row in pairs(rows) do list[#list + 1] = { name = name, row = row } end
	table.sort(list, function(a, b) if a.row.damage ~= b.row.damage then return a.row.damage > b.row.damage end return a.name < b.name end)
	return list
end

-- result: { rows, me, won }
function St.paint(result)
	St.close()
	result = result or St.result
	local list = ranked(result.rows)
	local w, h = 900, 150 + 36 * #list
	panel = MP_Panel.open(ScreenWidth / 2, ScreenHeight * 0.26, w, h, result.won and "THE PARTY PREVAILED" or "THE PARTY'S NIGHT")
	local left, step = -w / 2 + 215, 84
	for c, col in ipairs(COLUMNS) do panel.text(left + (c - 1) * step + 30, 78 - h / 2, col[2], 13, MP_Panel.grey) end
	for i, r in ipairs(list) do
		local y = 78 - h / 2 + i * 36
		if i % 2 == 1 then panel.rect(0, y, w - 40, 32, { 0.014, 0.031, 0.054, 1 }, 0.9) end
		panel.text(-w / 2 + 34, y - 1, MP_Party.shortName(r.name), 17, r.name == result.me and MP_Panel.mint or MP_Panel.gold, "Left", true)
		for c, col in ipairs(COLUMNS) do panel.text(left + (c - 1) * step + 30, y - 1, number(r.row[col[1]]), 15) end
	end
	panel.text(0, h / 2 - 26, "{A3}  Close", 15, MP_Panel.mint)
	panel.at = panel.at or clock()
end

-- ------------------------------------------------------------ the victory screen
-- The game shows the boons there with its own tabs (boons, arcana, fears). The
-- party is one more of these tabs: the same buttons lead to it, and it uses the
-- game's own cards, so the picture and the numbers of the run stay in view.
St.TAB = "Party"

-- everyone's numbers so far, for the run that is being played: rows, my name, how many
function St.now()
	local me = net.players[net.mySlot or 0]
	local name, rows, n = me and me.name or config.PlayerName or "You", {}, 0
	for who, row in pairs(CurrentRun.MPTally or {}) do keep(rows, who, row) end
	keep(rows, name, type(CurrentRun.MPStats) == "table" and CurrentRun.MPStats or {})
	for _ in pairs(rows) do n = n + 1 end
	return rows, name, n
end

-- What a player fought with: the icon of their weapon's aspect, or else of their first boon, and its frame.
local function weapon(who, me)
	local found
	if who == me then
		for _, t in pairs(CurrentRun.Hero and CurrentRun.Hero.Traits or {}) do if t.Slot == "Aspect" then found = { n = t.Name, r = t.Rarity } end end
		found = found or MP_Builds.parse(MP_Builds.own())[1]
	else
		for slot, m in pairs(MP_Builds.mates) do
			if (net.players[slot] and net.players[slot].name or m.name) == who and m.run == L().runTag() then
				for _, t in ipairs(m.list) do if TraitData[t.n] and TraitData[t.n].Slot == "Aspect" then found = t end end
				found = found or m.list[1]
			end
		end
	end
	local data = found and TraitData[found.n]
	if not data or not data.Icon then return end
	local ok, frame = pcall(GetTraitFrame, { Name = found.n, Rarity = found.r, Frame = data.Frame, NoFrame = data.NoFrame, FrameRarities = data.FrameRarities })
	return data.Icon, ok and frame or nil
end

local shown -- what the tab has drawn: { screen, ids }
function St.drawTab(screen)
	local ids = {}
	shown = { screen = screen, ids = ids }
	local function keepId(id)
		ids[#ids + 1] = id
		screen.Frames[#screen.Frames + 1] = id -- the game clears these with the tab and with the screen
	end
	local function node(group, x, y, animation, scale)
		local id = CreateScreenObstacle({ Name = "BlankObstacle", Group = group, X = x, Y = y })
		if animation then SetAnimation({ DestinationId = id, Name = animation }) SetScale({ Id = id, Fraction = scale }) end
		keepId(id)
		return id
	end
	local function text(group, x, y, value, size, color, align, font)
		CreateTextBox({ Id = node(group, x, y), Text = MP_Texts and MP_Texts.t(value) or value, Font = MP_Texts and MP_Texts.font(font, font ~= nil) or font or "P22UndergroundSCMedium", FontSize = size, Color = color, Justification = align or "Left",
			ShadowBlur = 0, ShadowColor = { 0, 0, 0, 1 }, ShadowOffset = { 0, 2 }, OutlineThickness = 2, OutlineColor = { 0, 0, 0, 1 } })
	end
	local NUMBERS, pale, soft = "MonospaceNumericP22UndergroundSCMedium", { 1, 0.93, 0.6, 1 }, { 0.945, 0.945, 0.945, 1 }
	local rows, me = St.now()
	local list = ranked(rows)
	-- on the left, where the other tabs have their icons: the party as a whole
	local top = 165 + (ScreenCenterNativeOffsetY or 0) * 2
	text("HUD_Main", 58, top, "The Party", 26, { 0.84, 0.84, 0.84, 1 })
	for c, col in ipairs(COLUMNS) do
		local sum = 0
		for _, r in ipairs(list) do sum = sum + (r.row[col[1]] or 0) end
		text("HUD_Main", 58, top + 18 + c * 54, col[2], 20, soft)
		text("HUD_Main", 432, top + 18 + c * 54, number(sum), 21, pale, "Right", NUMBERS)
	end
	-- and a card for each player, in the place of the boon descriptions
	local scale = #list > 3 and 0.8 or 1
	for i, r in ipairs(list) do
		if i > 4 then break end
		local group = "TraitTrayHover" .. i
		local x = screen.PinOffsetX or 970
		local y = (screen.PinOffsetY or 45) + (ScreenCenterNativeOffsetY or 0) * 2 + 200 - 112 * (1 - scale) + (i - 1) * (screen.DefaultPinSpacing or 230) * scale
		local function at(dx, dy) return x + dx * scale, y + dy * scale end
		-- (without an animation this is the plain dark card, as for a common boon)
		local card = CreateScreenObstacle({ Name = "BoonSlotBase", Group = group, X = x, Y = y, Scale = scale })
		SetInteractProperty({ DestinationId = card, Property = "FreeFormSelectable", Value = false })
		UseableOff({ Id = card })
		keepId(card)
		local ix, iy = at(-447, -65)
		local icon, frame = weapon(r.name, me)
		if icon then node(group, ix, iy, icon, 0.26 * scale) end
		if frame then node(group, ix, iy, frame, 0.27 * scale) end
		local tx, ty = at(icon and -405 or -470, -66)
		text(group, tx, ty, MP_Party.shortName(r.name), 25 * scale, r.name == me and MP_Panel.mint or MP_Panel.gold)
		for c, col in ipairs(COLUMNS) do
			local cx, cy = at(-405 + ((c - 1) % 4) * 215, c > 4 and 47 or -16)
			text(group, cx, cy, col[2], 17 * scale, soft)
			text(group, cx, cy + 25 * scale, number(r.row[col[1]]), 21 * scale, pale, "Left", NUMBERS)
		end
	end
end

function St.openTab(screen)
	if not S().guard("partyTab", function() St.drawTab(screen) return true end) then shown = nil end
end

local function withTab()
	return config.ShowResults ~= false and ActiveScreens and ActiveScreens.RunClear and not ActiveScreens.RunClear.Closing and counting()
end

-- The tab goes into the list the game makes its tab buttons from.
function St.addTab(args)
	if not withTab() then return false end
	local _, _, n = St.now()
	if n < 2 then return false end
	local list = DeepCopyTable(ScreenData.TraitTrayScreen.ItemCategories)
	for _, c in ipairs(list) do if c.Name == St.TAB then return false end end
	list[#list + 1] = { Name = St.TAB, BackgroundAnimation = "GUI\\HUD\\TraitTrayBacking_NoHeader", GameStateRequirements = {}, DisplayFunctionName = "MP_PartyTab", OpenedOnce = true }
	args.OverwriteSelf = args.OverwriteSelf or {}
	args.OverwriteSelf.ItemCategories = list
	return true
end

-- The run is won: ask for everyone's last numbers, and keep an open tab up to date.
function St.victory(t)
	local screen = ActiveScreens and ActiveScreens.RunClear
	if not withTab() then St.won, shown = nil, nil return end
	if St.won ~= screen then St.won, St.nextSend, St.dirty = screen, 0, true end
	if not St.repaint then return end
	St.repaint = nil
	local tray = shown and shown.screen
	if not tray then return end
	local category = not tray.Closing and tray.ItemCategories[tray.ActiveCategoryIndex]
	if not category or category.Name ~= St.TAB or #(tray.Frames or {}) == 0 then shown = nil return end
	for _, id in ipairs(shown.ids) do pcall(Destroy, { Id = id }) end
	tray.Frames = {}
	St.openTab(tray)
end

function St.tick()
	local t = clock()
	if L().inRun() then
		if panel then St.close() end
		S().guard("victoryTab", St.victory, t)
		if counting() then
			St.lastRun = L().runTag()
			St.result = nil
			S().guard("tally", St.publish, t)
		end
		return
	end
	S().guard("collectStats", St.collect)
	local r = St.result
	if not r then return end
	local count = 0
	for _ in pairs(r.rows) do count = count + 1 end
	if r.done or count < 2 or config.ShowResults == false then if panel then St.close() end return end
	local busy = S().loading or next(ActiveScreens or {}) ~= nil or not CurrentHubRoom
		or tostring(CurrentHubRoom.Name):find("Flashback", 1, true) ~= nil -- a story scene of the past
	if busy then if panel then St.close() end return end
	r.shown = r.shown or t
	if t - r.shown < 2 then return end
	if MP_Panel.pressed("stats", "Attack3") and panel or t - r.shown > 60 then r.done = true St.close() return end
	if not panel or St.repaint or panel.gen ~= S().gen then St.repaint = nil S().guard("results", St.paint) end
end

function St.install(hook)
	hook("DamageHero", function(base, victim, args, ...)
		-- the health is already gone when the game calls this; armor that held is no loss
		if type(victim) == "table" and victim == (CurrentRun and CurrentRun.Hero) and type(args) == "table" and not args.HealthProtected then
			S().guard("countTaken", St.hurt, args.DamageAmount, args.OverkillAmount)
		end
		return base(victim, args, ...)
	end)
	game.MP_PartyTab = St.openTab
	hook("OpenTraitTrayScreen", function(base, args, ...)
		local added = type(args) == "table" and S().guard("addPartyTab", St.addTab, args)
		local screen = base(args, ...)
		if added then
			S().guard("namePartyTab", function()
				local button = screen and not screen.Closing and screen.Components["Category" .. St.TAB]
				if not button then return end
				St.tabFor = L().runTag()
				CreateTextBox({ Id = button.Id, Text = MP_Texts and MP_Texts.t("Party") or "Party", Font = MP_Texts and MP_Texts.font() or "P22UndergroundSCMedium", FontSize = 20, Color = { 1, 1, 1, 1 }, Justification = "Center",
					OffsetX = 0, OffsetY = 0, OutlineColor = { 0.113, 0.113, 0.113, 1 }, OutlineThickness = 2, ShadowColor = { 0, 0, 0, 1 }, ShadowOffset = { 0, 2 } })
			end)
		end
		return screen
	end)
end

St.events = { tally = St.receive }

return St
