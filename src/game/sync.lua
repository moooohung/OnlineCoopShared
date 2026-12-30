---@meta _
---@diagnostic disable: lowercase-global
-- Game-side synchronisation for Hades II Online Co-op.
--
-- Model ("mirrored worlds"):
--   * Every player runs their own copy of the game. The host's route is the
--     party route: clients follow the host through the same rooms (room name,
--     reward type and map seed are sent when the host walks through a door).
--     A client can't head out of the Crossroads before the host has, so nobody
--     ends up on a route of their own by accident.
--   * The game picks and generates a room's encounter inside LeaveRoom, after
--     the door is chosen (RoomLogic.lua:4376-4381). The host sends what it
--     generated (encounter, waves, enemy kinds and counts) and clients build
--     the same encounter from it instead of rolling their own.
--   * While waves play out, the game picks the next enemy and its spawn point
--     at random (GetNextSpawn, HandleNextSpawn) and rolls counts at each wave
--     start (CalcTotalSpawns). For synced encounters those calls run on a
--     random seed every world derives from the same facts (run, room, wave,
--     spawn number), so every world spawns the same enemies in the same order.
--   * Enemies are paired between worlds as they get hit: the first message
--     about an enemy takes the unpaired enemy of the same kind with the same
--     spawn number, else the nearest one of its kind, and its damage and death
--     follow that pairing. A kill for an enemy that hasn't spawned here yet
--     waits for it. Each room's spawns wait until the whole party has
--     arrived, and enemy health is scaled by party size.
--   * When any player's room is won, it is won for everyone: worlds still
--     fighting stop spawning and drop their last enemies, and a world that
--     gets there later skips the fight.
--   * Fields of Mourning rooms keep their rewards in cages. Every world gets
--     as many cages as the host's room has, with the same kinds of reward
--     (and gods) in them; each cage's fight is rolled in each world.
--   * The host sends what is behind each of its doors once they unlock, and a
--     friend's doors open with the same rooms behind them: the same reward
--     (and god) on the same door, the same cages, shops and extra exits in
--     the room. The map is mirrored the way the host's is.
--   * Which boons a god offers, shop stock and the like are rolled in each
--     player's own world.
--   * Other players are drawn as tinted Melinoe "ghosts" with a name tag,
--     interpolated from ~20 Hz position updates.
--   * A client that loses the host keeps its place on the route while the
--     transport reconnects it (net.lua), and the host's doors wait a while
--     for a run member whose connection dropped.

local Net = MP_Net

local Sync = {}
MP_Sync = Sync

Sync.TICK = 1 / 30
Sync.remote = {}        -- slot -> last known remote state
Sync.ghosts = {}        -- slot -> { id, x, y, anim, label }
Sync.mapName = nil
Sync.gen = 0
Sync.applyingRemote = false
Sync.encGen = 0
Sync.buffer = {}        -- room key -> enemy messages that arrived before we got there
Sync.outDmg = {}        -- shared enemy id -> damage waiting to be sent
Sync.lidSeq = 0
Sync.heard = {}         -- slot -> highest shared-id number heard from that slot
Sync.route = { runId = nil, start = nil, exits = {}, seeds = {}, encs = {}, doors = {}, doorsDone = {}, flips = {}, sentClear = {}, wonKeys = {} } -- the route this world is on
Sync.hostRoute = { runId = nil, start = nil, exits = {}, seeds = {}, encs = {}, doors = {}, doorsDone = {}, flips = {} }       -- what the host announced
Sync.choseStart = false
Sync.startingRun = false -- inside StartNewRun: ChooseStartingRoom picks a run's first room
Sync.waveSpawn = 0      -- inside HandleNextSpawn: the enemy being set up is part of a wave
Sync.waveHooked = false
Sync.seedWanted = nil   -- client: left a room before the host's map seed for it arrived
Sync.cleared = {}       -- slot -> { [runId..":"..depth] = true }
Sync.won = {}           -- room key -> { t, from }: rooms someone in the party has won
Sync.lost = {}          -- host: slot -> { name, t, run, dp } run members whose connection dropped
Sync.outbox = {}        -- client: events made while reconnecting, sent once back (Sync.afterRejoin)
Sync.slot = nil         -- this player's slot, remembered while reconnecting
Sync.leavingDoor = nil  -- inside LeaveRoom: { door, d }
Sync.spawnState = setmetatable({}, { __mode = "k" }) -- encounter -> counters behind the shared spawn seeds
Sync.spawnBatch = nil   -- inside HandleNextSpawn: enemies set up while it runs (see Sync.tagWaveSpawn)
Sync.pendingKeys = {}   -- ObjectId -> spawn key, for a wave enemy set up after HandleNextSpawn returned
Sync.log = {}
Sync.hooks, Sync.missing = {}, {}
Sync.errors = {}

-- seconds a remote kill waits for the very spawn it names, when this world is behind
Sync.SPAWN_WAIT = 10
-- how long a room's spawns wait for the rest of the party to walk in
Sync.ARRIVE_WAIT_FIRST = 45 -- first room: friends may still be leaving the Crossroads
Sync.ARRIVE_WAIT = 20
-- a room someone else won waits this long for kills still on their way before clearing itself
Sync.WON_GRACE = 2
-- host: how long its doors wait for a run member whose connection dropped
Sync.LOST_WAIT = 60
-- client: how long a door waits for the host's next encounter before using its own
Sync.ENC_WAIT = 8
-- client: how long its doors wait to open for the host's (the host may still be picking up its reward)
Sync.HOST_DOORS_WAIT = 60
-- how recently a player must have been heard from for the host's doors to wait for them
Sync.DOOR_WAIT_HEARD = 30
Sync.FORCE_AFTER = 120 -- how long someone who is there may keep the doors shut before the host can go on
-- hits on the same enemy are sent together at most this often (seconds)
local DAMAGE_FLUSH = 0.1

-- 0-1 floats: Hades II's own SetColor and CreateTextBox calls use this range
local SLOT_COLORS = {
	[1] = { 1.0, 0.88, 0.55, 1 },
	[2] = { 0.55, 0.86, 1.0, 1 },
	[3] = { 0.63, 1.0, 0.63, 1 },
	[4] = { 1.0, 0.63, 0.86, 1 },
}
-- Hero_Melinoe_Animation_*.sjson. These are 3D (Granny) animations of Melinoe_Mesh.
local GHOST_MODEL = "Melinoe_Mesh"
local GHOST_SCALE = 0.7 -- _PlayerUnit's Thing.Scale in PlayerUnits.sjson
Sync.GHOST_SCALE = GHOST_SCALE

-- ---------------------------------------------------------------- helpers

local function cfg() return config or {} end

-- Hell2Modding 1.0.112 doesn't expose rom.socket; LuaSocket is reachable through require.
local socketLib = rom.socket or require('socket')
local function now() return socketLib.gettime() end

local function logLine(text)
	local stamp = (os and os.date) and os.date("%H:%M:%S ") or ""
	table.insert(Sync.log, 1, stamp .. text)
	if #Sync.log > 30 then table.remove(Sync.log) end
	if rom.log and rom.log.info then rom.log.info("[OnlineCoop] " .. text) end
end
Sync.logLine = logLine

local guardDepth = 0
local function guard(name, fn, ...)
	local from = Sync.spent and guardDepth == 0 and now() or nil -- measuring (UI.countFrame)
	local had = from and Sync.made and collectgarbage("count")
	guardDepth = guardDepth + 1
	local ok, a, b = pcall(fn, ...)
	guardDepth = guardDepth - 1
	if from then
		local e = Sync.spent[name] or { 0, 0 }
		Sync.spent[name] = e
		e[1], e[2] = e[1] + now() - from, e[2] + 1
		if had then -- memory it asked for (KB); a clean-up in between hides it
			local more = collectgarbage("count") - had
			if more > 0 then Sync.made[name] = (Sync.made[name] or 0) + more end
		end
	end
	if not ok then
		Sync.errors[name] = (Sync.errors[name] or 0) + 1
		if Sync.errors[name] <= 3 then logLine("error in " .. name .. ": " .. tostring(a)) end
		return nil
	end
	return a, b
end
Sync.guard = guard

local lastNotice, showing = {}, {}
local function notify(text, key)
	key = key or text
	local t = now()
	if lastNotice[key] and t - lastNotice[key] < 3 then return end
	lastNotice[key] = t
	logLine(text)
	-- The game's own rising overhead text. ModUtil's PrintOverhead asks for a
	-- Hades 1 font (AlegreyaSansSCBold) that Hades II doesn't have, so it drew nothing.
	pcall(function()
		local hero = CurrentRun and CurrentRun.Hero
		if hero and hero.ObjectId and InCombatText then
			-- each one still up keeps its own line
			local line = 0
			while showing[line] and t - showing[line] < 3 do line = line + 1 end
			showing[line] = t
			-- The game's layer for such text lies behind the reward icons over the doors,
			-- which is just where a vote is cast. A layer of its own goes in front of them.
			local layer
			if InsertGroupInFront then
				if Sync.noticeLayer ~= Sync.gen then
					Sync.noticeLayer = Sync.gen
					pcall(InsertGroupInFront, { Name = "MP_Notice", DestinationName = "Combat_UI" })
				end
				layer = "MP_Notice"
			end
			text = MP_Texts and MP_Texts.t(text) or text
            thread(InCombatText, hero.ObjectId, text, 2.5, { SkipFlash = true, FontSize = 22, OffsetY = -140 - line * 44, Group = layer })
		end
	end)
end
Sync.notify = notify

local function copyMsg(t)
	local c = {}
	for k, v in pairs(t) do c[k] = v end
	return c
end

local function deepCopy(t)
	if type(t) ~= "table" then return t end
	local c = {}
	for k, v in pairs(t) do c[k] = deepCopy(v) end
	return c
end

-- In the lobby, or reconnecting to it after the connection dropped.
local function online()
	return Net.isActive() or Net.isReconnecting()
end

-- This player's slot, also while reconnecting (the transport asks for it back).
local function me()
	return Net.mySlot or Sync.slot
end

-- Sends an event. While reconnecting it's kept and sent once back in the lobby.
local function send(msg)
	if Net.isActive() then
		Net.sendEvent(msg)
	elseif Net.isReconnecting() and #Sync.outbox < 400 then
		Sync.outbox[#Sync.outbox + 1] = msg
	end
end

-- A 31-bit hash every world computes the same way for the same text.
local function hashText(s)
	local h = 5381
	for i = 1, #s do h = (h * 33 + s:byte(i)) % 2147483647 end
	return h
end
Sync.hashText = hashText

-- Texts that differ only in their last letter give numbers right next to each
-- other, and the game's dice then start out alike. This pulls them far apart.
function Sync.stir(h)
	h = h % 2147483647
	if h == 0 then h = 1 end
	for _ = 1, 3 do h = (h * 48271 + 11) % 2147483647 end
	return h
end

-- Runs fn with the game's random numbers (Randoms[1], RandomLogic.lua:38-46)
-- seeded from seed, then puts the stream back on a seed drawn from it first,
-- so this world's own randomness (loot) carries on undisturbed by the call.
local function withSeed(seed, fn, ...)
	local rng = type(GetGlobalRng) == "function" and GetGlobalRng() or nil
	if type(rng) ~= "table" or type(rng.Seed) ~= "function" then return fn(...) end
	-- the stream carries on from a seed drawn from it (positive, like GetClockSeed's)
	local carry = RandomInt(1, 2147483646)
	rng:Seed(seed)
	Sync.encGen = Sync.encGen + 1 -- no loot salt in here
	local res = table.pack(pcall(fn, ...))
	Sync.encGen = Sync.encGen - 1
	pcall(rng.Seed, rng, carry)
	if not res[1] then error(res[2], 0) end
	return table.unpack(res, 2, res.n)
end
Sync.withSeed = withSeed

-- Runs fn with the host's completed runs and SpawnMultiplier standing in for
-- this save's: they scale enemy counts at each wave start (RoomLogic.lua:3763-3772).
function Sync.withHostInputs(h, fn, ...)
	if type(h) ~= "table" or (h.cr == nil and h.sm == nil) then return fn(...) end
	local oldRuns, oldTrait = game.GetCompletedRuns, game.GetTotalHeroTraitValue
	if h.cr ~= nil and type(oldRuns) == "function" then
		game.GetCompletedRuns = function() return h.cr end
	end
	if h.sm ~= nil and type(oldTrait) == "function" then
		game.GetTotalHeroTraitValue = function(name, ...)
			if name == "SpawnMultiplier" then return h.sm end
			return oldTrait(name, ...)
		end
	end
	local res = table.pack(pcall(fn, ...))
	game.GetCompletedRuns, game.GetTotalHeroTraitValue = oldRuns, oldTrait
	if not res[1] then error(res[2], 0) end
	return table.unpack(res, 2, res.n)
end

local function playerName(slot)
	local p = Net.players[slot]
	return p and p.name or ("P" .. tostring(slot))
end

local function inRun()
	if CurrentRun == nil or CurrentRun.Hero == nil or CurrentRun.CurrentRoom == nil then return false end
	-- In the Crossroads the hub room is current; during a run it is not.
	if CurrentHubRoom ~= nil and (Sync.mapName == nil or CurrentHubRoom.Name == Sync.mapName) then return false end
	return true
end

local function depth()
	if not CurrentRun then return 0 end
	local ok, d = pcall(GetRunDepth, CurrentRun)
	if ok and type(d) == "number" then return d end
	return #(CurrentRun.RoomHistory or {}) + 1
end

local function currentMap()
	if Sync.mapName then return Sync.mapName end
	if CurrentHubRoom then return CurrentHubRoom.Name end
	if CurrentRun and CurrentRun.CurrentRoom then return CurrentRun.CurrentRoom.Name end
	return "?"
end

local function runTag()
	return Sync.route.runId and tostring(Sync.route.runId) or "solo"
end

-- Is the host playing run runId right now? While its first room loads the host
-- sends no position, so a fresh "start" from it counts too.
local function hostOnRun(runId)
	if not runId then return false end
	local hr = Sync.hostRoute
	if hr.ended == runId then return false end
	local h = Sync.remote[1]
	if h and h.ir then
        -- A reliable new start may overtake the last state of the previous run.
        if h.fr~=tostring(runId) and hr.runId==runId and hr.freshAt and now()-hr.freshAt<6 then return true end
        return not h.dead and h.fr==tostring(runId)
    end
	return hr.runId == runId and hr.start ~= nil and now() - (hr.start.at or 0) < 120
end

-- Independent routing is negotiated in the run announcement, not by a
-- client's private setting. Special rooms keep the original route protocol.
function Sync.independent()
    local route = Net.isHost() and Sync.route or Sync.hostRoute
    return Sync.route.runId and route.runId == Sync.route.runId and route.start and route.start.independent == true
        and cfg().FollowHostRoute ~= false
end

function Sync.routeKind(name, reward)
    if type(name) ~= "string" or not name:match("^[FGIPQ]_") then return "special" end
    if reward == "Devotion" or reward == "TrialUpgrade" then return "special" end
    if name:match("_Combat%d+$") or name:match("_Opening%d+$") then return "combat" end
    if name:find("_Shop",1,true) or name:find("_Store",1,true) then return "shop" end
    if name:find("_Story",1,true) then return "story" end
    return "special"
end

function Sync.independentHere()
    local room = CurrentRun and CurrentRun.CurrentRoom
    return Sync.independent() and room and Sync.routeKind(room.Name) ~= "special"
end

function Sync.groupPlan(d)
    return Sync.independent() and Sync.indPlans and Sync.indPlans[d or depth()] or nil
end

function Sync.groupContains(slot,d)
    local p = Sync.groupPlan(d)
    return not p or p.members:find(tostring(slot),1,true) ~= nil
end

function Sync.roomLeader(d)
    local p = Sync.groupPlan(d)
    if not p then return 1 end
    if p.special and p.members:find("1",1,true) then return 1 end
    if p.lead == me() or Net.players[p.lead] and not (Sync.remote[p.lead] and Sync.remote[p.lead].dead) then return p.lead end
    for slot=1,(Net.MAX_PLAYERS or 4) do
        if Sync.groupContains(slot,d) and (slot==me() or Net.players[slot]) then return slot end
    end
    return me() or 1
end

function Sync.isRoomLeader()
    return (me() or (Net.isHost() and 1)) == Sync.roomLeader()
end

local function roomKeyFor(room)
	return runTag() .. ":" .. tostring(depth()) .. ":" .. tostring(room and room.Name)
end

local function clearKey(d)
	return runTag() .. ":" .. tostring(d)
end

-- Number of players fighting in the same run right now (self included).
function Sync.partySize()
	-- players who aren't on a shared route never fight the same enemies
	if not Sync.route.runId then return 1 end
    local plan = Sync.groupPlan(Sync.indGeneratingDepth)
    if plan then
        local n = 0
        for slot=1,(Net.MAX_PLAYERS or 4) do
            if plan.members:find(tostring(slot),1,true) and (slot==me() or Net.players[slot]) then n=n+1 end
        end
        return math.max(1,n)
    end
	local n = 1
	local t = now()
	-- while reconnecting nobody is heard from, so everyone counts as last heard
	local reconnecting = Net.isReconnecting()
	for slot, r in pairs(Sync.remote) do
		if Net.players[slot] and r.ir and not r.dead and (reconnecting or t - (r.t or 0) < 15)
			and (r.fr == runTag()) then
			n = n + 1
		end
	end
	return n
end

-- ------------------------------------------------------------ encounters
--
-- The host describes the encounter it generated in a few flat fields:
--   en  encounter name          nw  number of waves
--   w<i> wave i's spawns, "Name:TotalCount:flags,..." (flags: g Generated,
--        p PrioritySpawn, f ForceFirst, i InfiniteSpawns); "*" keeps the wave
--        as it comes from the game's data
--   pg  PrioritizeGroup         pw  passive room weapons, "Name,Name"
--   cr, sm  the host's completed runs and SpawnMultiplier, which scale counts
--        at each wave start (CalcTotalSpawns, RoomLogic.lua:3759-3772)

local ENC_FIELDS = { "en", "nw", "pg", "pw", "cr", "sm" }

-- The seed key every world uses for a synced encounter's spawns.
local function encKey(runId, d, roomName, encName)
	return tostring(runId) .. ":" .. tostring(d) .. ":" .. tostring(roomName) .. ":" .. tostring(encName)
end

local function hostInputs()
	local cr, sm
	local ok, v = pcall(GetCompletedRuns)
	if ok and type(v) == "number" then cr = v end
	ok, v = pcall(GetTotalHeroTraitValue, "SpawnMultiplier", { IsMultiplier = true })
	-- messages carry 4 decimals (codec.lua), and the host counts with what it sends
	if ok and type(v) == "number" then sm = math.floor(v * 10000 + 0.5) / 10000 end
	return cr, sm
end

local function waveText(wave)
	local spawns = type(wave) == "table" and wave.Spawns
	if type(spawns) ~= "table" then return "*" end
	local n = 0
	for _ in pairs(spawns) do n = n + 1 end
	if n ~= #spawns then return "*" end -- keyed by name: straight from the game's data, the same everywhere
	local parts = {}
	for _, e in ipairs(spawns) do
		if type(e) == "table" and e.Name ~= nil then
			local flags = (e.Generated and "g" or "") .. (e.PrioritySpawn and "p" or "")
				.. (e.ForceFirst and "f" or "") .. (e.InfiniteSpawns and "i" or "")
			parts[#parts + 1] = tostring(e.Name) .. ":" .. (tonumber(e.TotalCount) and tostring(e.TotalCount) or "") .. ":" .. flags
		end
	end
	return table.concat(parts, ",")
end

-- Host: the fields describing a generated encounter.
local function encounterSpec(enc)
	local s = { en = enc.Name }
	if type(enc.SpawnWaves) == "table" and #enc.SpawnWaves > 0 then
		s.nw = #enc.SpawnWaves
		for i, wave in ipairs(enc.SpawnWaves) do s["w" .. i] = waveText(wave) end
	end
	if type(enc.PrioritizeGroup) == "string" then s.pg = enc.PrioritizeGroup end
	if type(enc.SpawnPassiveRoomWeapons) == "table" and #enc.SpawnPassiveRoomWeapons > 0 then
		local names = {}
		for _, name in ipairs(enc.SpawnPassiveRoomWeapons) do names[#names + 1] = tostring(name) end
		s.pw = table.concat(names, ",")
	end
	s.cr, s.sm = hostInputs()
    s.roster=math.max(1,math.min(4,(Sync.route.start or Sync.indGeneratingDepth) and Sync.partySize() or Net.count()))
    s.scale=cfg().ScaleEnemyHealth~=false and 1+(cfg().EnemyHealthPerExtraPlayer or 0.75)*(s.roster-1) or 1
    s.extra=cfg().PartyPressure and (s.roster-1) or 0
	return s
end
Sync.encounterSpec = encounterSpec

local function parseWave(text)
	local list = {}
	for item in tostring(text):gmatch("[^,]+") do
		local name, tc, flags = item:match("^([^:]*):([^:]*):?(.*)$")
		if name and name ~= "" then
			list[#list + 1] = {
				name = name, tc = tonumber(tc), gen = flags:find("g", 1, true) ~= nil,
				prio = flags:find("p", 1, true) ~= nil, first = flags:find("f", 1, true) ~= nil,
				inf = flags:find("i", 1, true) ~= nil,
			}
		end
	end
	return list
end

-- One line per encounter for the log: "GenericB, 2 waves: Skelly 3, Wringer 2 | Brawler 4"
local function describeEncounter(enc)
	if type(enc) ~= "table" then return "none" end
	if type(enc.SpawnWaves) ~= "table" or #enc.SpawnWaves == 0 then return tostring(enc.Name) end
	local waves = {}
	for _, wave in ipairs(enc.SpawnWaves) do
		local parts = {}
		for k, e in pairs(type(wave.Spawns) == "table" and wave.Spawns or {}) do
			if type(e) == "table" then
				parts[#parts + 1] = tostring(e.Name or k) .. (e.TotalCount and (" " .. tostring(e.TotalCount)) or "")
			end
		end
		table.sort(parts)
		waves[#waves + 1] = table.concat(parts, ", ")
	end
	return ("%s, %d wave%s: %s"):format(tostring(enc.Name), #waves, #waves == 1 and "" or "s", table.concat(waves, " | "))
end
Sync.describeEncounter = describeEncounter

-- Client: make enc's waves the host's. Entries that match keep the fields the
-- game's wave templates gave them; a generated entry of another kind is
-- renamed; anything else is made up from the host's fields.
local function applyComposition(enc, spec)
	local nw = tonumber(spec.nw)
	if nw and nw > 0 and type(enc.SpawnWaves) == "table" and #enc.SpawnWaves > 0 then
		local waves = enc.SpawnWaves
		local have = #waves
		for i = have + 1, nw do
			waves[i] = deepCopy(waves[have])
			waves[i].WaveIndex = i
		end
		for i = have, nw + 1, -1 do waves[i] = nil end
		enc.WaveCount = nw
		for i = 1, nw do
			local text = spec["w" .. i]
			local wave = waves[i]
			if type(text) == "string" and text ~= "*" and type(wave) == "table" then
				local pool = type(wave.Spawns) == "table" and wave.Spawns or {}
				local used, list = {}, {}
				for _, h in ipairs(parseWave(text)) do
					local pick
					for j, e in ipairs(pool) do
						if not used[j] and type(e) == "table" and e.Name == h.name and (e.Generated and true or false) == h.gen then pick = j break end
					end
					if not pick and h.gen then
						for j, e in ipairs(pool) do
							if not used[j] and type(e) == "table" and e.Generated then pick = j break end
						end
					end
					local entry
					if pick then
						used[pick] = true
						entry = pool[pick]
					else
						entry = { Generated = h.gen or nil }
					end
					entry.Name = h.name
					-- without a TotalCount the count is rolled from the template's CountMin/CountMax
					entry.TotalCount = h.tc
					if h.tc then entry.CountMin, entry.CountMax = nil, nil end
					entry.PrioritySpawn = h.prio or nil
					entry.ForceFirst = h.first or nil
					entry.InfiniteSpawns = h.inf or nil
					list[#list + 1] = entry
				end
				wave.Spawns = list
			end
		end
	end
	enc.PrioritizeGroup = spec.pg
	if spec.pw then
		local names = {}
		for name in tostring(spec.pw):gmatch("[^,]+") do names[#names + 1] = name end
		enc.SpawnPassiveRoomWeapons = names
	else
		enc.SpawnPassiveRoomWeapons = nil
	end
end
Sync.applyComposition = applyComposition

-- Client: the host's encounter for room, generated here from its fields.
-- d is the room's depth; spec.run names the run.
function Sync.hostEncounter(spec, room, d)
	local data = EncounterData and EncounterData[spec.en]
	if type(data) ~= "table" or type(room) ~= "table" then return nil end
	local copy = {}
	for k, v in pairs(data) do copy[k] = v end
	-- The host already decided whether an enemy needed its intro encounter
	-- (SetupEncounter, RunLogic.lua:1126-1145), so this save's progress mustn't swap it.
	copy.SkipIntroEncounterCheck = true
	local nw = tonumber(spec.nw)
	if copy.Generated and nw and nw > 0 then
		-- the same number of waves picks the same wave templates (RunLogic.lua:1224-1240)
		copy.MinWaves, copy.MaxWaves = nw, nw
	end
	local enc = SetupEncounter(copy, room)
	if type(enc) ~= "table" then return nil end
	applyComposition(enc, spec)
	enc.MPHost = { key = encKey(spec.run, d, room.Name, spec.en), cr = tonumber(spec.cr), sm = tonumber(spec.sm), extra=spec.extra,roster=spec.roster,scale=spec.scale }
	return enc
end

-- ----------------------------------------------------------- door rewards
--
-- What a door's room holds besides its name: the god behind a Boon, a Trial's
-- two gods, and what the game rolled for the room as it made it (CreateRoom,
-- RunLogic.lua:624-650): a Chaos gate, a challenge, shops, an anomaly door,
-- exits that lock behind a fight. A friend's room gets the host's. A god this
-- world's run can't offer (the run already has its most gods, or this save
-- hasn't unlocked it) stays this world's own, and so does the god a keepsake
-- picks for this world's next Boon (RewardLogic.lua:240-248).

-- the room's rolls, by the letter each is sent as
local ROOM_FLAGS = {
	{ "s", "SecretChanceSuccess" }, { "c", "ChallengeChanceSuccess" }, { "w", "WellShopChanceSuccess" },
	{ "p", "SellShopChanceSuccess" }, { "u", "SurfaceShopChanceSuccess" }, { "m", "MetaRewardStandSuccess" },
	{ "a", "AnomalyDoorChanceSuccess" }, { "l", "LockExtraExits" }, { "z", "ZagreusContractSuccess" },
}

local function flagsText(room)
	local t = {}
	for _, f in ipairs(ROOM_FLAGS) do
		if room[f[2]] then t[#t + 1] = f[1] end
	end
	return table.concat(t)
end

local function applyFlags(room, text)
	if type(room) ~= "table" or type(text) ~= "string" then return end
	for _, f in ipairs(ROOM_FLAGS) do
		if text:find(f[1], 1, true) then
			room[f[2]] = true
		elseif room[f[2]] then
			room[f[2]] = false
		end
	end
end

-- The god a keepsake gives this world's next Boon (RewardLogic.lua:241-247).
local function keepsakeGod()
	local hero = CurrentRun and CurrentRun.Hero
	local traits = type(hero) == "table" and hero.Traits
	for _, trait in ipairs(type(traits) == "table" and traits or {}) do
		if type(trait) == "table" and type(trait.ForceBoonName) == "string" and (tonumber(trait.Uses) or 0) > 0 then
			return trait.ForceBoonName
		end
	end
	return nil
end

local function chosenHas(chosen, god)
	for _, r in pairs(type(chosen) == "table" and chosen or {}) do
		if type(r) == "table" and r.RewardType == "Boon" and r.ForceLootName == god then return true end
	end
	return false
end

-- Can this world's run offer god? (GetEligibleLootNames, RewardLogic.lua:187-208)
local function godOffered(god)
	if type(god) ~= "string" or god == "" or type(LootData) ~= "table" or type(LootData[god]) ~= "table" then return false end
	if type(GetEligibleLootNames) ~= "function" then return true end
	local ok, names = pcall(GetEligibleLootNames, nil)
	if not ok or type(names) ~= "table" then return true end
	for _, name in pairs(names) do
		if name == god then return true end
	end
	return false
end
Sync.godOffered = godOffered

-- The host's god for a Boon here, or nil to let this world pick one: when its
-- run can't offer that god, when another reward here already has it, or when
-- this world's keepsake picks this Boon's god (the first Boon offered without it).
local function godFor(god, chosen)
	if not godOffered(god) or chosenHas(chosen, god) then return nil end
	local keep = keepsakeGod()
	if keep ~= nil and keep ~= god and not chosenHas(chosen, keep) then return nil end
	return god
end

-- ----------------------------------------------------------- reward cages
--
-- Fields of Mourning rooms keep their rewards in cages. The game gives the
-- room behind each door its cages while it sets up the doors
-- (DoUnlockRoomExits, RoomLogic.lua:3965-3977), LeaveRoom picks a fight for
-- each (:4384-4388) and SpawnRewardCages puts them in the room (:5683-5710).
-- A room built here to match the host's never went through DoUnlockRoomExits,
-- so in 0.1.7 it had no cages and SpawnRewardCages stopped the game, which
-- Hades II reports as corrupted save data. The host sends how many cages its
-- room has, the kind of reward in each and the god behind each Boon (cg, ct,
-- cl); a room built here gets as many, holding the same (see godFor), with
-- the boons themselves rolled in this world.

local MAX_CAGES = 8

-- The kind of reward in each of room's cages ("" when the game picks it as the
-- cage spawns, RoomLogic.lua:5699) and the god behind each Boon ("" for the
-- rest), or nil for a room without cages.
local function cageKinds(room)
	if type(room) ~= "table" or type(room.CageRewards) ~= "table" then return nil end
	local kinds, gods = {}, {}
	for i, reward in ipairs(room.CageRewards) do
		local kind = type(reward) == "table" and type(reward.RewardType) == "string" and reward.RewardType or ""
		kinds[i] = kind
		gods[i] = kind == "Boon" and type(reward.ForceLootName) == "string" and reward.ForceLootName or ""
	end
	return kinds, gods
end

local function parseKinds(text)
	local kinds = {}
	if type(text) == "string" and text ~= "" then
		for kind in (text .. ","):gmatch("([^,]*),") do kinds[#kinds + 1] = kind end
	end
	return kinds
end

-- How many cages room gets when the host didn't say: what the room before it
-- rolled for its doors (RoomLogic.lua:3941-3945), else the game's own 2
-- (:3967), and never more than the room holds.
local function cageCount(room, n, prev)
	n = tonumber(n) or (type(prev) == "table" and tonumber(prev.NumDoorCageRewards)) or 2
	local most = math.min(tonumber(room.MaxCageRewards) or MAX_CAGES, MAX_CAGES)
	return math.max(0, math.min(math.floor(n), most))
end

-- Gives room count cages the way DoUnlockRoomExits does (RoomLogic.lua:3965-3977).
-- Cage i holds kinds[i] when that's set and this world can set it up, else
-- whatever this world rolls for it, and a Boon's god is gods[i] when godFor
-- allows. chosen: rewards already offered here, which the cages don't repeat
-- (by default the room's own). Their fights come later: LeaveRoom picks them,
-- or Sync.fixCages.
local function makeCages(room, count, kinds, gods, chosen)
	local copy = type(DeepCopyTable) == "function" and DeepCopyTable or deepCopy
	if chosen == nil then
		-- rewards already in the room aren't offered again (the god behind a Boon, say)
		chosen = {}
		if room.ChosenRewardType ~= nil then
			chosen[1] = { RewardType = room.ChosenRewardType, ForceLootName = room.ForceLootName }
		end
	end
	local cages = {}
	room.CageRewards = cages
	local function cageRoomFor()
		local cageRoom = copy(room)
		cageRoom.NeedsReward = true
		cageRoom.NoReward = false
		return cageRoom
	end
	for i = 1, count do
		local cageRoom = cageRoomFor()
		local args = { IgnoreForceLootName = cageRoom.IgnoreForceLootName }
		local kind = kinds and kinds[i]
		local ok = false
		if type(kind) == "string" and kind ~= "" then
			cageRoom.ChosenRewardType = kind
			local god = kind == "Boon" and godFor(gods and gods[i], chosen) or nil
			if god then cageRoom.ForceLootName = god end
			ok = pcall(SetupRoomReward, CurrentRun, cageRoom, chosen, args)
		end
		if not ok then
			-- a kind this world can't set up: roll one, as the game does for its own doors
			cageRoom = cageRoomFor()
			local rolled, rolledKind = pcall(ChooseRoomReward, CurrentRun, cageRoom, cageRoom.RewardStoreName, chosen)
			cageRoom.ChosenRewardType = rolled and rolledKind or nil
			-- nil: the game picks one as the cage spawns (RoomLogic.lua:5699)
			if cageRoom.ChosenRewardType ~= nil then pcall(SetupRoomReward, CurrentRun, cageRoom, chosen, args) end
		end
		local reward = { RewardType = cageRoom.ChosenRewardType, ForceLootName = cageRoom.ForceLootName }
		chosen[#chosen + 1] = reward
		cages[#cages + 1] = reward
	end
	return cages
end

local function cagesText(room)
	local kinds, gods = cageKinds(room)
	kinds, gods = kinds or {}, gods or {}
	local shown = {}
	for i, kind in ipairs(kinds) do
		shown[i] = (kind ~= "" and kind or "?") .. (gods[i] ~= "" and (" " .. gods[i]) or "")
	end
	return ("%d reward cage%s (%s)"):format(#kinds, #kinds == 1 and "" or "s", table.concat(shown, ", "))
end

-- Gives room behind the host's door (spec) the host's cages: as many, with the
-- same kinds and gods. A room whose cages already match keeps them, and
-- without word from the host a room keeps its own or gets the usual number.
-- chosen: rewards already offered here (see makeCages); the cages join it.
function Sync.giveCages(room, spec, prev, chosen)
	if type(room) ~= "table" or room.MaxCageRewards == nil then return end
	local hostCount = tonumber(spec and spec.cg)
	if hostCount == nil and type(room.CageRewards) == "table" then return end
	local count = cageCount(room, hostCount, prev)
	local kinds, gods = parseKinds(spec and spec.ct), parseKinds(spec and spec.cl)
	local have, haveGods = cageKinds(room)
	if have and #have == count then
		local same = true
		for i = 1, count do
			local god = gods[i] or ""
			if ((kinds[i] or "") ~= "" and kinds[i] ~= have[i])
				or (god ~= "" and god ~= haveGods[i] and godOffered(god)) then
				same = false
				break
			end
		end
		if same then
			if type(chosen) == "table" then
				for _, c in ipairs(room.CageRewards) do
					chosen[#chosen + 1] = { RewardType = c.RewardType, ForceLootName = c.ForceLootName }
				end
			end
			return
		end
	end
	makeCages(room, count, kinds, gods, chosen)
	logLine("Room " .. tostring(room.Name) .. ": " .. cagesText(room)
		.. (hostCount and (", like " .. playerName(1) .. "'s") or ""))
end

-- Opening a cage starts the fight around it (StartFieldsEncounter,
-- EncounterLogic.lua:2890). That was each game's own affair: with two friends
-- at two cages, one fought enemies the other never saw. Now a cage opened by
-- anyone opens for everyone, one at a time, in the order the host has it.
local function cageAt(i)
	local cur = CurrentRun and CurrentRun.CurrentRoom
	local reward = cur and type(cur.CageRewards) == "table" and cur.CageRewards[i]
	if not reward or not reward.Encounter then return nil end
	for _, o in pairs(MapState and MapState.ActiveObstacles or {}) do
		if type(o) == "table" and o.RewardId and o.Encounter == reward.Encounter then return o end
	end
end
local function cageIndex(cage)
	local cur = CurrentRun and CurrentRun.CurrentRoom
	for i, reward in ipairs(cur and type(cur.CageRewards) == "table" and cur.CageRewards or {}) do
		if type(cage) == "table" and cage.Encounter and reward.Encounter == cage.Encounter then return i end
	end
end
local function cageFight()
	for _, enc in ipairs(CurrentRun.CurrentRoom.ActiveEncounters or {}) do
		if not enc.ExitsDontRequireCompleted and not enc.Completed then return true end
	end
	return false
end

-- Opens cage i here because the host says so. The reward of the last one may
-- still lie there: that only stops the player's own hand (EncounterLogic.lua:2904).
local function startCage(cage)
	local held = {}
	for _, o in pairs(MapState.RoomRequiredObjects or {}) do
		if type(o) == "table" and o.BlockFieldsEncounterStart then held[o] = o.BlockFieldsEncounterStart o.BlockFieldsEncounterStart = nil end
	end
	thread(function()
		Sync.cageOrdered = true
		thread(StartFieldsEncounter, cage, {})
		Sync.cageOrdered = nil
	end)
	for o, v in pairs(held) do o.BlockFieldsEncounterStart = v end
end

function Sync.runCageOrders()
	local room = Sync.room
	if room.cageRunning then return end
	room.cageRunning = true
	local deadline = now() + 900
	while Sync.room == room and now() < deadline and inRun() do
		local list = Sync.cageOrders and Sync.cageOrders.rk == room.key and Sync.cageOrders or nil
		local i = list and list[1]
		if not i then break end
		local cage = cageAt(i)
		if not cage or cage.OnUsedFunctionName ~= "StartFieldsEncounter" then table.remove(list, 1) -- open already
		elseif not cageFight() then
			table.remove(list, 1)
			startCage(cage)
		end
		wait(0.1)
	end
	room.cageRunning = nil
end

-- The player opens a cage here. Returns true when the fight starts by the host's word.
function Sync.openCage(cage)
	local room = Sync.room
	if not online() or not Net.isActive() or not Sync.route.runId or not room.key or cfg().SharedCombat == false or cfg().FollowHostRoute == false then return end
	local i = cageIndex(cage)
	if not i or cageFight() then return end
	for _, o in pairs(MapState.RoomRequiredObjects or {}) do if type(o) == "table" and o.BlockFieldsEncounterStart then return end end
	if Net.isHost() then
		Net.sendEvent({ e = "openCage", rk = room.key, i = i })
		return
	end
	local host = Sync.remote[1]
	if not host or not host.ir or host.fr ~= runTag() or host.dp ~= depth() or host.m ~= currentMap() or now() - (host.t or 0) > 3 then return end
	cage.MPAsked = true
	send({ e = "openCage", rk = room.key, i = i })
	thread(function()
		-- the host fights around another one, or never heard: the cage can be tried again
		wait(1.5)
		if cage.OnUsedFunctionName == "StartFieldsEncounter" then cage.MPAsked = nil end
	end)
	return true
end

function Sync.receiveOpenCage(from, m)
	local room = Sync.room
	if type(m.i) ~= "number" or m.i < 1 or m.i > MAX_CAGES or m.i % 1 ~= 0 or type(m.rk) ~= "string" or not Sync.route.runId then return end
	if Net.isHost() then
		if m.rk ~= room.key or not inRun() or cageFight() then return end
		local cage = cageAt(m.i)
		if not cage or cage.OnUsedFunctionName ~= "StartFieldsEncounter" then return end
		Net.sendEvent({ e = "openCage", rk = room.key, i = m.i })
		startCage(cage)
		return
	end
	if from ~= 1 then return end
	if not Sync.cageOrders or Sync.cageOrders.rk ~= m.rk then Sync.cageOrders = { rk = m.rk } end
	table.insert(Sync.cageOrders, m.i)
	if m.rk == room.key then thread(Sync.runCageOrders) end
end

-- SpawnRewardCages (RoomLogic.lua:5683) puts room.CageRewards in the room,
-- and PickRoomEliteAttributes (:5283-5290) reads each cage's fight. A room
-- that gets there without them (one 0.1.7 built, saved on the way in) gets
-- them here, each with a fight picked the way LeaveRoom picks them
-- (:4384-4388), instead of stopping the game.
function Sync.fixCages(room)
	if type(room) ~= "table" then return end
	local made = false
	if type(room.CageRewards) ~= "table" then
		local history = CurrentRun and CurrentRun.RoomHistory
		local prev = type(history) == "table" and history[#history] or nil
		makeCages(room, cageCount(room, nil, prev), nil, nil, nil)
		made = true
	end
	local legal = ObstacleData and ObstacleData.FieldsRewardCage and ObstacleData.FieldsRewardCage.LegalEncounters
	local fights = 0
	for _, reward in ipairs(room.CageRewards) do
		if type(reward) == "table" and reward.Encounter == nil then
			local ok, enc = pcall(ChooseEncounter, CurrentRun, room, { LegalEncounters = legal })
			if ok and type(enc) == "table" then
				reward.Encounter = enc
				pcall(RecordEncounter, CurrentRun, enc)
				-- StartRoom loads each cage fight's enemies before this runs (RoomLogic.lua:1141-1145)
				if type(LoadSpawnPackages) == "function" then pcall(LoadSpawnPackages, enc) end
				fights = fights + 1
			end
		end
	end
	if made then
		logLine("Room " .. tostring(room.Name) .. " had no reward cages (a room from Online Co-op 0.1.7 or older); gave it "
			.. cagesText(room))
	elseif fights > 0 then
		logLine(("Room %s: picked fights for %d reward cage%s that had none"):format(tostring(room.Name), fights, fights == 1 and "" or "s"))
	end
end

-- ------------------------------------------------------- room construction

-- A Trial of the Gods (Devotion): its fight and the two gods in it come with
-- the reward (SetupRoomReward, RewardLogic.lua:259-273).
local function isTrial(room)
	return type(room) == "table" and type(room.Encounter) == "table"
		and (room.ChosenRewardType == "Devotion" or room.Encounter.LootAName ~= nil)
end

-- A Trial gets the host's two gods when this world can offer both.
local function trialGods(room, spec)
	local enc = room.Encounter
	if godOffered(spec.la) and godOffered(spec.lb) and spec.la ~= spec.lb then
		enc.LootAName, enc.LootBName = spec.la, spec.lb
	end
end

-- The entry for reward kind rew in reward store storeName (LootData.lua:800-2038).
local function storeEntry(storeName, rew)
	local ok, store = false, nil
	if type(GetRewardStoreData) == "function" then ok, store = pcall(GetRewardStoreData, storeName) end
	if not ok and type(RewardStoreData) == "table" then store = RewardStoreData[storeName] end
	for _, entry in ipairs(type(store) == "table" and store or {}) do
		if type(entry) == "table" and entry.Name == rew then return entry end
	end
	return nil
end

-- Gives room the host's reward (spec.rew) the way DoUnlockRoomExits sets up a
-- door's (RoomLogic.lua:3950-3961): the host's god behind a Boon when godFor
-- allows, the rest rolled here. opts.chosen: rewards already offered here,
-- which SetupRoomReward doesn't repeat (the reward joins it); opts.door: the
-- door it goes behind; opts.old: the room it replaces. Returns false when this
-- world can't set that reward up.
local function giveReward(room, spec, opts)
	local own = MP_Trials and guard("trialReward", MP_Trials.reward, room)
	if own then spec = { rew = own, store = spec.store } end
	room.RewardStoreName = spec.store or room.RewardStoreName or "RunProgress"
	room.ChosenRewardType = spec.rew
	if spec.rew == nil then return true end
	local old = opts.old
	if type(old) == "table" and old.ChosenRewardType == spec.rew and type(old.Reward) == "table" then
		-- the store entry this world drew for that reward (ChooseRoomReward, RewardLogic.lua:177-181)
		room.Reward, room.RewardOverrides = old.Reward, old.RewardOverrides
	else
		-- SpawnRoomReward and IsEncounterForced read it (RewardLogic.lua:312, RunLogic.lua:1652)
		room.Reward = storeEntry(room.RewardStoreName, spec.rew) or { Name = spec.rew }
	end
	local chosen = opts.chosen or {}
	local god = spec.rew == "Boon" and godFor(spec.god, chosen) or nil
	if god then room.ForceLootName = god end
	local ok, err = pcall(SetupRoomReward, CurrentRun, room, chosen, { Door = opts.door, IgnoreForceLootName = room.IgnoreForceLootName })
	if not ok then
		logLine("could not set up " .. tostring(spec.rew) .. " here: " .. tostring(err))
		return false
	end
	chosen[#chosen + 1] = { RewardType = room.ChosenRewardType, ForceLootName = room.ForceLootName }
	return true
end

-- Build a room table matching the host's (spec): its room, its encounter when
-- that was sent, its reward and god (see giveReward), its rolls (shops, Chaos
-- gate, challenge) and its cages. Which boons a god offers is rolled here, so
-- every player gets their own loot. With ef ("encounter follows") the room is
-- left without one: LeaveRoom chooses it (RoomLogic.lua:4380) and the
-- ChooseEncounter hook gives it the host's. A room behind a door never gets
-- one before then (:3916).
-- overrides: the room being left's NextRoomOverrides, which the game gives
-- the rooms behind its doors (RoomLogic.lua:3916). opts: see giveReward.
-- Returns the room, and whether it got the host's reward.
local function buildRoom(spec, d, overrides, opts)
	opts = opts or {}
	if type(spec) ~= "table" or not spec.room or not RoomData or not RoomData[spec.room] then return nil end
	local withSpec = spec.en ~= nil and EncounterData ~= nil and EncounterData[spec.en] ~= nil
	local hasEnc = spec.enc ~= nil and EncounterData ~= nil and EncounterData[spec.enc] ~= nil
	local room = CreateRoom(RoomData[spec.room], {
		SkipChooseReward = true,
		SkipChooseEncounter = opts.door ~= nil or spec.ef or withSpec or hasEnc,
		RewardStoreName = spec.store,
		RoomOverrides = type(overrides) == "table" and overrides or nil,
	})
	if type(room) ~= "table" then return nil end
	if spec.ef then room.Encounter = nil end
	local rewardOk = giveReward(room, spec, opts)
	if not spec.ef then
		if withSpec then
			local enc = guard("hostEncounter", Sync.hostEncounter, spec, room, d or 1)
			if enc then
				room.Encounter = enc
				logLine("Room " .. tostring(spec.room) .. ": " .. playerName(1) .. "'s encounter " .. describeEncounter(enc))
			end
		end
		if hasEnc and (type(room.Encounter) ~= "table" or room.Encounter.Name ~= spec.enc) then
			local ok, enc = pcall(SetupEncounter, EncounterData[spec.enc], room)
			if ok and type(enc) == "table" then
				-- a Trial's gods stay with its fight
				local was = room.Encounter
				if type(was) == "table" then enc.LootAName, enc.LootBName = was.LootAName, was.LootBName end
				room.Encounter = enc
			end
		end
	end
	if isTrial(room) then trialGods(room, spec) end
	applyFlags(room, spec.fl)
	guard("giveCages", Sync.giveCages, room, spec, CurrentRun and CurrentRun.CurrentRoom, opts.chosen)
	-- the room's other version, when the host's door room took it (DoUnlockRoomExits, RoomLogic.lua:3981-3985)
	if spec.uo and type(room.OptionalOverrides) == "table" then
		room.UseOptionalOverrides = true
		for key, value in pairs(room.OptionalOverrides) do room[key] = value end
	end
	return room, rewardOk
end

local function roomSpec(room)
	if type(room) ~= "table" then return nil end
	local spec = {
		room = room.Name,
		enc = type(room.Encounter) == "table" and room.Encounter.Name or nil,
		rew = room.ChosenRewardType,
		store = room.RewardStoreName,
		fl = flagsText(room),
	}
	if room.ChosenRewardType == "Boon" and type(room.ForceLootName) == "string" then spec.god = room.ForceLootName end
	if isTrial(room) then
		if type(room.Encounter.LootAName) == "string" then spec.la = room.Encounter.LootAName end
		if type(room.Encounter.LootBName) == "string" then spec.lb = room.Encounter.LootBName end
	end
	-- the room's other version (DoUnlockRoomExits, RoomLogic.lua:3981-3985)
	if room.UseOptionalOverrides then spec.uo = true end
	local kinds, gods = cageKinds(room)
	if kinds then
		spec.cg, spec.ct = #kinds, table.concat(kinds, ",")
		local cl = table.concat(gods, ",")
		if cl:find("[^,]") then spec.cl = cl end
	end
	return spec
end

-- Does room (this world's own, behind a door) hold what the host's spec says?
local function sameRoom(room, spec)
	if type(room) ~= "table" or room.Name ~= spec.room then return false end
	if not spec.ef and spec.enc and (type(room.Encounter) ~= "table" or room.Encounter.Name ~= spec.enc) then return false end
	if spec.rew and room.ChosenRewardType ~= (MP_Trials and MP_Trials.reward(room) or spec.rew) then return false end
	if spec.god and room.ForceLootName ~= spec.god and godOffered(spec.god) then return false end
	return true
end

-- For the log: "F_Combat05 Boon ZeusUpgrade", "H_Combat02 no reward, cages Boon,MaxHealthDrop"
local function specText(spec)
	local t = tostring(spec.room) .. " " .. tostring(spec.rew or "no reward")
	if spec.god then t = t .. " " .. tostring(spec.god) end
	if spec.la then t = t .. " " .. tostring(spec.la) .. "/" .. tostring(spec.lb) end
	if spec.ct then t = t .. ", cages " .. spec.ct end
	return t
end

-- ------------------------------------------------------------------ doors
--
-- The game gives every door its room and reward as the exits unlock
-- (DoUnlockRoomExits, RoomLogic.lua:3871-4011), each world from its own run:
-- its own reward deck, priorities and gods (ChooseRoomReward,
-- RewardLogic.lua:138-183). So a friend's door could show health where the
-- host's showed magick. The host sends what's behind each of its doors once
-- they unlock ("door" for each, then "doors"). A friend's doors wait for
-- those before they open (a friend who clears the room first waits for the
-- host to pick up its reward), and each door gets the host's room just before
-- its reward is drawn (CreateDoorRewardPreview, :4004). A door whose room
-- changes after it was drawn (the host rerolled it, or its doors came after
-- this world stopped waiting) is drawn again.
-- Doors are the same objects in every world (SetupDefaultDoor, :5902), so
-- they pair by id. The Chaos gate is spawned in each world on its own
-- (HandleSecretSpawns, :4870-4888), so it pairs by kind, nearest first.

-- The doors offered here, in id order like DoUnlockRoomExits goes through them (:3882).
local function offeredDoors()
	local list = {}
	local offered = MapState and MapState.OfferedExitDoors
	if type(offered) ~= "table" then return list end
	for _, door in pairs(offered) do
		if type(door) == "table" and door.ObjectId ~= nil then list[#list + 1] = door end
	end
	table.sort(list, function(a, b) return (tonumber(a.ObjectId) or 0) < (tonumber(b.ObjectId) or 0) end)
	return list
end

local function isOffered(door)
	local offered = MapState and MapState.OfferedExitDoors
	return type(offered) == "table" and type(door) == "table" and door.ObjectId ~= nil and offered[door.ObjectId] == door
end

local function doorPlace(id)
	if id == nil or type(GetLocation) ~= "function" then return nil end
	local ok, loc = pcall(GetLocation, { Id = id })
	if ok and type(loc) == "table" and type(loc.X) == "number" and type(loc.Y) == "number" then return loc end
	return nil
end

-- What decides the room and rewards behind a door, as one string.
local SPEC_KEY = { "room", "rew", "god", "enc", "store", "fl", "ct", "cl", "la", "lb", "uo" }
local function specKey(spec)
	local parts = {}
	for i, k in ipairs(SPEC_KEY) do parts[i] = tostring(spec[k]) end
	return table.concat(parts, "|")
end

-- Host: what's behind door, in the room at depth d.
local function doorSpec(door, d)
	local spec = roomSpec(door.Room)
	spec.e, spec.run, spec.fd, spec.id = "door", Sync.route.runId, d, door.ObjectId
	spec.rn = CurrentRun.CurrentRoom.Name
	if type(door.Name) == "string" then spec.dn = door.Name end
	local pos = doorPlace(door.ObjectId)
	if pos then spec.x, spec.y = pos.X, pos.Y end
	return spec
end

-- Commit a complete set, including a zero-door set. Never expose mixed rerolls.
function Sync.stageDoors(hr,m)
    local d,rev=m.fd,m.rev
    if type(d)~="number" or type(rev)~="number" or rev<1 or rev%1~=0 or type(m.rn)~="string" then return end
    local prev=hr.doorsDone[d]
    if prev and rev<=(prev.rev or 0) then return end
    hr.pendingDoors=hr.pendingDoors or {}
    local p=hr.pendingDoors[d]
    if p and rev<p.rev then return end
    if not p or rev>p.rev then
        p={rev=rev,rn=m.rn,list={},count=0}
        hr.pendingDoors[d]=p
    end
    if p.rn~=m.rn then return end
    if m.e=="door" then
        if type(m.id)~="number" or p.list[m.id] or p.count>=64 or type(m.room)~="string" then return end
        p.list[m.id]=m
        p.count=p.count+1
    elseif m.e=="doors" and type(m.n)=="number" and m.n>=0 and m.n<=64 then
        p.mark=m
    else return end
    if not p.mark or p.mark.n~=p.count then return end
    hr.doors[d],hr.doorsDone[d],hr.pendingDoors[d]=p.list,p.mark,nil
    if inRun() and d==depth() and CurrentRun.CurrentRoom.Name==p.rn then
        Sync.voteRules=p.mark.rv==true
        if prev then Sync.voted=nil Sync.myPick=nil end
    end
    local ids={}
    for id in pairs(p.list) do ids[#ids+1]=id end
    table.sort(ids)
    for _,id in ipairs(ids) do guard("doorArrived",Sync.doorArrived,p.list[id]) end
end

-- Lua's length operator can report the final index even with a hole in the middle.
function Sync.planComplete(list,room,count,multi)
    if type(count)~="number" or count%1~=0 or count<0 or count>64 then return false end
    local last=0
    for i=1,count do
        local s=list and list[i]
        if not s or s.ci~=i or s.rn~=room or type(s.en)~="string" then return false end
        if multi then
            if s.total~=count or type(s.row)~="number" or s.row%1~=0 or s.row<=last then return false end
            last=s.row
        end
    end
    return true
end


-- Host: send what's behind its doors, or (only) behind the one door that changed.
function Sync.sendDoors(only)
	if not Net.isActive() or not Net.isHost() or not Sync.route.runId or not inRun() or Sync.independentHere() then return end
	local d = depth()
	local r = Sync.route
	local rev=((r.doorsDone[d] or {}).rev or 0)+1
    if only then
        Sync.vote=nil Sync.voted=nil
        if Sync.picked and Sync.picked.voted then Sync.picked=nil end
    end
    r.doors[d]={}
	local shown = {}
	for _, door in ipairs(offeredDoors()) do
		if type(door.Room) == "table" then
			local spec = doorSpec(door, d)
            spec.rev=rev
			r.doors[d][door.ObjectId] = spec
			local msg = copyMsg(spec)
			-- one of the room's doors: a friend drops what it had for this room's doors
			
			Net.sendEvent(msg)
			shown[#shown + 1] = specText(spec)
		end
	end
	do
		local mark = { e = "doors", rev=rev, run = r.runId, fd = d, n = #shown, rn = CurrentRun.CurrentRoom.Name,
			rv = cfg().RouteVote == true or nil }
		r.doorsDone[d] = mark
		Net.sendEvent(copyMsg(mark))
		logLine("Doors here: " .. (#shown > 0 and table.concat(shown, " | ") or "none"))
	
	end
end

-- Client: on the host's route, in a run the host is playing.
local function following()
	return online() and not Net.isHost() and Sync.route.runId ~= nil and cfg().FollowHostRoute ~= false
		and Sync.hostRoute.runId == Sync.route.runId
end

-- The host's doors in the room at depth d.
local function hostDoors(d)
	if Sync.independentHere() or not following() or type(Sync.hostRoute.doors) ~= "table" then return nil end
	local set = Sync.hostRoute.doors[d]
	return type(set) == "table" and set or nil
end

-- The host's spec for door, a door here (depth d): the host's door with its
-- id; for a door each world spawned on its own (the Chaos gate), the host's
-- door of its kind that no door here has yet, nearest first.
local function hostDoorFor(door, d)
	local set = hostDoors(d)
	if not set or not isOffered(door) then return nil end
	local here = CurrentRun.CurrentRoom
	local spec = set[door.ObjectId]
	if spec and spec.rn == here.Name and spec.dn == door.Name then return spec end
	local offered = MapState.OfferedExitDoors
	local taken = {}
	for _, other in pairs(offered) do
		if type(other) == "table" and other ~= door and other.MPHostId ~= nil then taken[other.MPHostId] = true end
	end
	local pos = doorPlace(door.ObjectId)
	local best, bestDist
	for id, s in pairs(set) do
		if (offered[id] == nil or offered[id].Name ~= s.dn) and not taken[id] and s.rn == here.Name and s.dn == door.Name then
			local dist = 0
			if pos and s.x and s.y then dist = (s.x - pos.X) ^ 2 + (s.y - pos.Y) ^ 2 end
			if best == nil or dist < bestDist then best, bestDist = s, dist end
		end
	end
	return best
end

-- The door here that is the twin of the host's door spec (depth d).
local function doorFor(spec, d)
	local offered = MapState and MapState.OfferedExitDoors
	if type(offered) ~= "table" or type(spec) ~= "table" or spec.id == nil then return nil end
	if type(offered[spec.id]) == "table" and (not spec.dn or offered[spec.id].Name == spec.dn) then return offered[spec.id] end
	for _, door in ipairs(offeredDoors()) do
		if door.MPHostId == spec.id then return door end
	end
	for _, door in ipairs(offeredDoors()) do
		local s = door.MPHostId == nil and hostDoorFor(door, d)
		if s and s.id == spec.id then return door end
	end
	return nil
end

-- Rewards behind the other doors here that have the host's rooms, which a
-- door's reward and cages don't repeat (the game keeps those in rewardsChosen,
-- RoomLogic.lua:3961, 3974).
local function matchedRewards(door)
	local chosen = {}
	for _, other in ipairs(offeredDoors()) do
		local r = other.Room
		if other ~= door and other.MPDoorKey ~= nil and type(r) == "table" then
			if r.ChosenRewardType ~= nil then
				chosen[#chosen + 1] = { RewardType = r.ChosenRewardType, ForceLootName = r.ForceLootName }
			end
			for _, c in ipairs(type(r.CageRewards) == "table" and r.CageRewards or {}) do
				if type(c) == "table" then chosen[#chosen + 1] = { RewardType = c.RewardType, ForceLootName = c.ForceLootName } end
			end
		end
	end
	return chosen
end

-- The kinds of reward on offer here (MapState.OfferedRewards, RoomLogic.lua:4013-4028).
local function recountOffered()
	if type(MapState) ~= "table" then return end
	local kinds = {}
	for _, door in pairs(type(MapState.OfferedExitDoors) == "table" and MapState.OfferedExitDoors or {}) do
		local r = type(door) == "table" and door.Room
		if type(r) == "table" then
			for _, c in pairs(type(r.CageRewards) == "table" and r.CageRewards or {}) do
				if type(c) == "table" and c.RewardType then kinds[c.RewardType] = true end
			end
			if r.ChosenRewardType then kinds[r.ChosenRewardType] = true end
		end
	end
	MapState.OfferedRewards = kinds
end

-- Which room door leads to, and what it offered (AssignRoomToExitDoor,
-- RoomLogic.lua:4102-4118): a room that brings its doors' rooms or rewards
-- back on a later visit reads them (:3907, RunLogic.lua:752-769).
local function recordDoorRoom(here, door, room)
	if type(here) ~= "table" or door.ObjectId == nil then return end
	if type(here.ExitDoorRooms) == "table" then here.ExitDoorRooms[door.ObjectId] = room.Name end
	if type(here.OfferedRewards) == "table" then
		if room.ChosenRewardType ~= nil then
			local offered = { Type = room.ChosenRewardType, ForceLootName = room.ForceLootName,
				UseOptionalOverrides = room.UseOptionalOverrides }
			if type(room.Encounter) == "table" then
				offered.LootAName, offered.LootBName = room.Encounter.LootAName, room.Encounter.LootBName
			end
			here.OfferedRewards[door.ObjectId] = offered
		else
			here.OfferedRewards[door.ObjectId] = nil
		end
	end
end

-- A room this world made for a door, which the host's room replaced: it no
-- longer counts as made (CreateRoom counts each, RunLogic.lua:744-747), so
-- the rooms this world counts are the host's.
local function forgetRoom(here, room)
	if type(room) ~= "table" or room.Name == nil then return end
	for _, counts in ipairs({ CurrentRun.RoomCreations, type(here) == "table" and here.RoomCreations or nil }) do
		if type(counts) == "table" and (tonumber(counts[room.Name]) or 0) > 0 then
			counts[room.Name] = counts[room.Name] - 1
		end
	end
end

-- Client: puts the host's room (spec, its twin door's) behind door. Returns
-- true when the room behind it changed.
local function matchDoor(door, spec, d)
	local key = specKey(spec)
	if door.MPDoorKey == key or door.MPDoorTried == key then return false end
	local here = CurrentRun.CurrentRoom
	-- doors that lead back keep the room they lead to (RoomLogic.lua:826-860, :3891-3902)
	if door.ReturnToPreviousRoom or door.ReturnToPreviousRoomName then return false end
	if here.PersistentRoomForDoors and type(here.DoorRoomHistory) == "table" and here.DoorRoomHistory[door.ObjectId] ~= nil then
		return false
	end
	local s = copyMsg(spec)
	if s.enc == nil then s.ef = true end
	local room, ok = buildRoom(s, d + 1, here.NextRoomOverrides, { door = door, chosen = matchedRewards(door), old = door.Room })
	if not room or not ok then
		forgetRoom(here, room)
		door.MPDoorTried = key
		logLine(("Door %s keeps its own room: %s's %s couldn't be set up here"):format(tostring(door.ObjectId), playerName(1), specText(spec)))
		return false
	end
	room.NeedsReward = false
	local old = door.Room
	if type(here.OfferedRewards) == "table" then here.OfferedRewards[door.ObjectId] = nil end
	AssignRoomToExitDoor(door, room)
	if old ~= room then forgetRoom(here, old) end
	door.MPDoorKey, door.MPHostId = key, spec.id
	recountOffered()
	logLine(("Door %s: %s, like %s's"):format(tostring(door.ObjectId), specText(roomSpec(room)), playerName(1)))
	return true
end

-- Takes door's reward drawing down the way the game's own teardown does
-- (DestroyDoorRewardPresenation, RoomPresentation.lua:2219-2241) and draws it
-- again. That waits between icons, so it runs in a thread of its own.
local function redrawDoor(door)
	if not isOffered(door) or door.InUse then return end
	if type(DestroyDoorRewardPresenation) == "function" then DestroyDoorRewardPresenation(door) end
	-- a new drawing must not add to the old lists (RewardPresentation.lua:41-69)
	door.AdditionalIcons, door.RewardPreviewIconIds, door.RewardPreviewBackingIds = nil, nil, nil
	CreateDoorRewardPreview(door)
	-- The icons start out glowing white; the game takes that off right after
	-- drawing them (ExitDoorUnlockedPresentation, RoomPresentation.lua:1085).
	local icons = door.RewardPreviewIconIds
	if type(icons) == "table" and next(icons) ~= nil then
		SetColor({ Ids = icons, Color = { 1, 1, 1, 0 }, Duration = 0 })
		SetColor({ Ids = icons, Color = { 0, 0, 0, 1 }, Duration = 0.2 })
	end
	if type(RefreshUseButton) == "function" then RefreshUseButton(door.ObjectId, door) end
end

local function redrawLater(door)
	if door.MPRedrawing then
		door.MPRedrawAgain = true
		return
	end
	door.MPRedrawing = true
	thread(function()
		repeat
			door.MPRedrawAgain = nil
			guard("redrawDoor", redrawDoor, door)
		until not door.MPRedrawAgain
		door.MPRedrawing = nil
	end)
end

-- Client: one of the host's doors came (spec). A door here that has its room
-- already gets the host's (drawn again if it was drawn); the others get theirs
-- as the doors unlock.
function Sync.doorArrived(spec)
	if not inRun() or type(spec) ~= "table" or spec.fd ~= depth() or not hostDoors(spec.fd) then return end
	if spec.rn ~= CurrentRun.CurrentRoom.Name then return end
	local door = doorFor(spec, spec.fd)
	if type(door) ~= "table" or type(door.Room) ~= "table" or door.InUse then return end
	if hostDoorFor(door, spec.fd) ~= spec then return end
	if matchDoor(door, spec, spec.fd) and door.RewardPreviewIconIds ~= nil then redrawLater(door) end
end

-- Client: just before a door's reward is drawn, the host's room goes behind it.
function Sync.beforeDoorPreview(door)
	if not inRun() or type(door) ~= "table" or door.InUse then return end
	local d = depth()
	local spec = hostDoorFor(door, d)
	if spec then matchDoor(door, spec, d) end
end

-- Are the host's doors for this room (depth d) still to come? Only while the
-- host is in it, playing this run, and hasn't sent them.
local function hostDoorsDue(d)
	if Sync.independentHere() or not following() then return false end
	local here = CurrentRun and CurrentRun.CurrentRoom
	local done = type(Sync.hostRoute.doorsDone) == "table" and Sync.hostRoute.doorsDone[d] or nil
	if done and here and done.rn == here.Name then return false end
	return Sync.hostHereOrComing(d)
end

-- Client: is the host alive, on this run, and in this room (depth d) or on its way in?
function Sync.hostHereOrComing(d)
	local here = CurrentRun and CurrentRun.CurrentRoom
	if not hostOnRun(Sync.route.runId) then return false end
	local h = Sync.remote[1]
	if h == nil or h.ir ~= true or h.dead or h.fr ~= runTag() then return false end
	local hd = h.dp or 0
	if hd == d then return true end
	-- still on its way in, through its door in the room before
	local ex = type(Sync.hostRoute.exits) == "table" and Sync.hostRoute.exits[d - 1] or nil
	return hd == d - 1 and type(ex) == "table" and here ~= nil and ex.room == here.Name
end

-- Client: before its doors unlock (DoUnlockRoomExits), they wait for the
-- host's, so they open with the same rooms behind them. Returns that wait, or
-- nil when there's none to do.
function Sync.hostDoorsWaitBegin(room)
	if not inRun() or room ~= CurrentRun.CurrentRoom then return nil end
	local d = depth()
	if not hostDoorsDue(d) then return nil end
	return { room = room, d = d, started = now(), noted = 0 }
end

-- One step of that wait: "go", "wait", or "abort" when the room was left meanwhile.
function Sync.hostDoorsWaitStep(w)
	if CurrentRun.CurrentRoom ~= w.room or (CurrentRun.Hero and CurrentRun.Hero.IsDead) then return "abort" end
	if not hostDoorsDue(w.d) then return "go" end
	local t = now()
	if t - w.started >= Sync.HOST_DOORS_WAIT then
		logLine(("Opened the doors without %s's after %ss"):format(playerName(1), tostring(Sync.HOST_DOORS_WAIT)))
		return "go"
	end
	if t - w.started >= 1 and t - w.noted >= 8 then
		w.noted = t
		notify("Your doors open when " .. playerName(1) .. "'s do", "hostdoors")
	end
	return "wait"
end

-- -------------------------------------------------------- ship's wheels
--
-- Rift of Thessaly fights start at the ship's wheel, where each player picks
-- the reward: one wheel, or a choice of two (ShipsEncounterSetup,
-- RoomLogic.lua:1375-1455). Each world rolled its own, so one player could be
-- offered a Boon where another only had coins. The host sends what its wheels
-- offer ("wheel"); a friend's wheels wait for that and offer the same kinds,
-- with the host's god behind a Boon when godFor allows. Everyone still picks
-- for themselves, and rolls their own boons. A kind this world's run can't
-- have (a Pom with nothing to raise, say) is rolled here instead.

-- Which of the room's fights enc is (SetupRoomMultipleEncountersData, RoomLogic.lua:4421)
local function fightIndex(enc)
	local room = CurrentRun and CurrentRun.CurrentRoom
	for i, e in ipairs(type(room) == "table" and type(room.Encounters) == "table" and room.Encounters or {}) do
		if e == enc then return i end
	end
	return 1
end

local function hasWheels(enc)
	if type(enc) ~= "table" or not online() or not inRun() or not Sync.route.runId then return false end
	local data = EncounterData and EncounterData[enc.Name]
	return type(data) == "table" and not data.SkipShipsEncounterSetup
end

local function hostWheels(d, i)
	if not following() or type(Sync.hostRoute.wheels) ~= "table" then return nil end
	local msg = type(Sync.hostRoute.wheels[d]) == "table" and Sync.hostRoute.wheels[d][i] or nil
	return msg and msg.rn == CurrentRun.CurrentRoom.Name and msg or nil
end

-- Before the wheels are set up: the wait (client) or the note of them (host), or nil.
function Sync.wheelsBegin(enc)
	Sync.wheels = nil
	if not hasWheels(enc) then return nil end
	local w = { room = CurrentRun.CurrentRoom, d = depth(), i = fightIndex(enc), started = now(), noted = 0, at = 0, chosen = 0 }
	if Net.isHost() then
		w.host = true
		Sync.wheels = w
		return nil
	end
	if not following() then return nil end
	-- the game does this first thing (:1379): the wheel can't be used while it waits
	local id = GetIdsByType({ Name = "ShipsSteeringWheel" })[1]
	if id then UseableOff({ Id = id }) end
	return w
end

-- One step of the client's wait: "go", "wait", or "abort" when the room was left.
function Sync.wheelsWaitStep(w)
	if CurrentRun.CurrentRoom ~= w.room or (CurrentRun.Hero and CurrentRun.Hero.IsDead) then return "abort" end
	w.msg = hostWheels(w.d, w.i)
	if w.msg then
		Sync.wheels = w
		return "go"
	end
	if not following() or not Sync.hostHereOrComing(w.d) then return "go" end
	local t = now()
	if t - w.started >= Sync.HOST_DOORS_WAIT then
		logLine(("Set up the wheels without %s's after %ss"):format(playerName(1), tostring(Sync.HOST_DOORS_WAIT)))
		return "go"
	end
	if t - w.started >= 1 and t - w.noted >= 8 then
		w.noted = t
		notify("The wheel opens when " .. playerName(1) .. "'s does", "hostwheel")
	end
	return "wait"
end

-- The wheels being set up right now from the host's, or nil.
local function wheelsNow(run)
	local w = Sync.wheels
	if w and w.msg and run == CurrentRun and CurrentRun.CurrentRoom == w.room then return w end
	return nil
end

-- One wheel or two, like the host's (:1391).
function Sync.wheelCount(chance)
	local w = wheelsNow(CurrentRun)
	if not w or w.counted then return nil end
	w.counted = true
	return w.msg.n == 2
end

function Sync.wheelStore(run)
	local w = wheelsNow(run)
	if not w or type(w.msg.st) ~= "string" then return nil end
	if type(run.RewardStores) ~= "table" or type(run.RewardStores[w.msg.st]) ~= "table" then return nil end
	run.NextRewardStoreName = w.msg.st
	return w.msg.st
end

-- The kind of the next wheel, drawn from this world's deck the way
-- ChooseRoomReward does (RewardLogic.lua:157-183); nil to roll it here.
function Sync.wheelReward(run, room, storeName, chosen, args)
	local w = wheelsNow(run)
	if not w or room ~= w.room or w.chosen >= w.msg.n then return nil end
	-- a refill of the deck comes back through here for the same wheel
	if type(args) == "table" and args.NumStoreRefills then return nil end
	w.chosen = w.chosen + 1
	local kind = w.msg["k" .. w.chosen]
	local deck = type(run.RewardStores) == "table" and run.RewardStores[storeName]
	if type(kind) ~= "string" or type(deck) ~= "table" then return nil end
	local entry = nil
	for i, reward in ipairs(deck) do
		if type(reward) == "table" and reward.Name == kind then
			if kind == "Boon" or IsRoomRewardEligible(run, room, reward, chosen, args or {}) then
				entry = table.remove(deck, i)
				break
			end
		end
	end
	if entry == nil then
		local fresh = storeEntry(storeName, kind)
		if fresh and (kind == "Boon" or IsRoomRewardEligible(run, room, fresh, chosen, args or {})) then entry = deepCopy(fresh) end
	end
	if entry == nil then
		logLine(("Wheel %d rolls its own: %s's %s isn't open to this run"):format(w.chosen, playerName(1), kind))
		return nil
	end
	for i, name in ipairs(type(run.RewardPriorities) == "table" and run.RewardPriorities or {}) do
		if name == kind then
			table.remove(run.RewardPriorities, i)
			break
		end
	end
	room.Reward = entry
	room.ForceLootName = entry.ForceLootName or room.ForceLootName
	room.RewardOverrides = entry.Overrides
	return kind
end

-- After SetupRoomReward gave a wheel's Boon its god: the host's, when it can be.
function Sync.wheelGod(run, room, chosen, args)
	local w = wheelsNow(run)
	if not w or room ~= w.room or type(args) ~= "table" or not args.AlwaysSetupForceLootName or args.ChosenRewardType ~= "Boon" then return end
	if w.msg["k" .. w.chosen] ~= "Boon" then return end
	local god = godFor(w.msg["g" .. w.chosen], chosen)
	if god then room.ForceLootName = god end
end

-- A wheel's reward is being drawn: after the last, the host sends them all.
function Sync.wheelDrawn(wheel)
    local pending=Sync.drawingChoice
    if pending and MP_Party.down and MapState and MapState.ShipWheels and type(wheel)=="table"
        and MapState.ShipWheels[wheel.ObjectId]==wheel then
        pending.all,pending.ready=MapState.ShipWheels,now()+1
        Sync.spectatorChoice=pending
    end
	local w = Sync.wheels
	if not w or type(wheel) ~= "table" or CurrentRun.CurrentRoom ~= w.room then return end
	local all = MapState and MapState.ShipWheels
	if type(all) ~= "table" or all[wheel.ObjectId] ~= wheel then return end
	w.at = w.at + 1
	w["k" .. w.at], w["g" .. w.at] = wheel.ChosenRewardType, wheel.ChosenRewardType == "Boon" and wheel.ForceLootName or nil
	local n = 0
	for _ in pairs(all) do n = n + 1 end
	if w.at < n then return end
	Sync.wheels = nil
	local text = tostring(w.k1) .. " " .. tostring(w.g1 or "")
	if n > 1 then text = text .. " | " .. tostring(w.k2) .. " " .. tostring(w.g2 or "") end
	logLine(("Wheels here (fight %d): %s"):format(w.i, text))
	if not w.host then return end
	local msg = { e = "wheel", run = Sync.route.runId, fd = w.d, rn = w.room.Name, i = w.i, n = n, st = wheel.RewardStoreName,
		k1 = w.k1, g1 = w.g1, k2 = w.k2, g2 = w.g2 }
	local r = Sync.route
	r.wheels = r.wheels or {}
	r.wheels[w.d] = r.wheels[w.d] or {}
	r.wheels[w.d][w.i] = msg
	Net.sendEvent(copyMsg(msg))
end

-- After DoUnlockRoomExits: the host sends what's behind its doors. A client
-- gives the host's rooms to doors whose rewards weren't drawn as they unlocked
-- (SkipUnlock doors, drawn later).
function Sync.afterUnlockExits()
	if not online() or not inRun() then return end
	if Net.isHost() then
		Sync.sendDoors()
		return
	end
	local d = depth()
	for _, door in ipairs(offeredDoors()) do
		if door.RewardPreviewIconIds == nil and type(door.Room) == "table" and not door.InUse then
			local spec = hostDoorFor(door, d)
			if spec then matchDoor(door, spec, d) end
		end
	end
end

-- Client: the host's doors are the party's, and a friend follows the host's
-- room whatever its own door shows, so a reroll here would be spent for
-- nothing. It isn't spent.
function Sync.rerollBlocked(target)
	if Sync.independentHere() then
        if Sync.indPick and Sync.indPick.ref==CurrentRun.CurrentRoom and Sync.indPick.d==depth() and isOffered(target) then
            notify("Door selected - waiting for the party","independent")
            return true
        end
        return false
    end
    if not following() or not inRun() or not isOffered(target) then return false end
	-- one AttemptReroll would make (InteractLogic.lua:1353-1363)
	if not target.CanBeRerolled or target.RerollFunctionName == nil or (tonumber(CurrentRun.NumRerolls) or 0) <= 0 then
		return false
	end
	notify("Only " .. playerName(1) .. " can reroll doors", "reroll")
	return true
end

-- Host: a rerolled door's new room goes out (AttemptRerollDoor, InteractLogic.lua:1388-1443).
function Sync.afterReroll(target)
	if Net.isHost() and isOffered(target) then Sync.sendDoors(target) end
end

-- ----------------------------------------------------------- enemy sharing
--
-- Every enemy a player hits gets a shared id ("slot.n"). Messages carry that
-- id, the enemy's kind, its spawn key and where it stands in the sender's
-- world. Each world pairs an id it hasn't seen with the enemy that spawned as
-- the same spawn (see Sync.spawnSeed), else with its nearest unpaired living
-- enemy of that kind, keeps the pairing for the rest of the room, and applies
-- the hits and the kill to it. Each enemy pairs with one id per player, so
-- every kill takes exactly one enemy out of every world. When two players hit
-- the same enemy first at the same moment, both ids stand for it (see raced).

local function newRoom(ref, key)
	return {
		ref = ref, key = key, party = 1, at = now(),
		byLid = {},    -- shared id -> local enemy it is paired with
		byKey = {},    -- spawn key -> local wave enemy (see Sync.spawnSeed)
		units = {},    -- local enemies registered in this room, in spawn order
		credits = {},  -- remote kills still waiting for a local enemy
		done = {},     -- shared ids whose enemy is already dead here
		stats = { hitsOut = 0, killsOut = 0, hitsIn = 0, killsIn = 0, waited = 0, swapped = 0, gone = 0, ignored = 0, dropped = 0 },
		ignoredWhy = {},
	}
end
Sync.room = newRoom(nil, nil)

local function summarizeRoom(r)
	if not r.key then return end
	local s = r.stats
	local unused = #r.credits + s.dropped
	if s.hitsOut + s.killsOut + s.hitsIn + s.killsIn + s.gone + s.ignored + unused == 0 then return end
	logLine(("%s: sent %d hits, %d kills; got %d hits, %d kills (%d on later spawns, %d on another kind, %d already dead here, %d unused, %d ignored)")
		:format(tostring(r.ref and r.ref.Name), s.hitsOut, s.killsOut, s.hitsIn, s.killsIn,
			s.waited, s.swapped, s.gone, unused, s.ignored))
end

function Sync.roomStatsLine()
	local r, s = Sync.room, Sync.room.stats
	if not r.key then return nil end
	return ("This room: sent %d kills, got %d (%d waiting for a spawn)"):format(s.killsOut, s.killsIn, #r.credits)
end

local applyEnemyMsg -- defined below

function Sync.onStartRoom(room)
	local key = roomKeyFor(room)
	if Sync.route.runId and Sync.room.key == key then
		-- already set up: an enemy registered before StartRoom ran
		Sync.room.ref = room
		return
	end
	summarizeRoom(Sync.room)
	Sync.waveSpawn = 0
	Sync.seedWanted = nil
	Sync.room = newRoom(room, key)
	Sync.room.party = Sync.partySize()
	Sync.outDmg = {}
	-- messages about this room that arrived before we got here
	local t = now()
	local buf = Sync.buffer[key]
	Sync.buffer[key] = nil
	for k, b in pairs(Sync.buffer) do
		if t - b.t > 90 then Sync.buffer[k] = nil end
	end
	if buf then
		for _, item in ipairs(buf.msgs) do applyEnemyMsg(item.from, item.msg, true) end
	end
end

local function ensureRoom()
	local cur = CurrentRun and CurrentRun.CurrentRoom
	local r = Sync.room
	if r.key and r.ref == cur then return r end
	local key = roomKeyFor(cur)
	if r.key == key then
		r.ref = cur
		return r
	end
	Sync.onStartRoom(cur)
	return Sync.room
end

local function roomOf(unit)
	local r = Sync.room
	if unit.MPReg ~= nil and unit.MPReg == r.key then return r end
	return nil
end

local function isEnemy(unit)
	if type(unit) ~= "table" or not unit.ObjectId or not unit.Name then return false end
	if CurrentRun and CurrentRun.Hero and (unit == CurrentRun.Hero or unit.ObjectId == CurrentRun.Hero.ObjectId) then return false end
	if type(unit.MaxHealth) ~= "number" or unit.MaxHealth <= 0 then return false end
	if not EnemyData or not EnemyData[unit.Name] then return false end
	if unit.Name=="Charybdis" or unit.Name:find("^NPC_") or unit.IsAlly or unit.AlwaysTraitor or unit.Charmed then return false end
	return true
end

local function alive(u)
	return not u.IsDead and not u.MPKillSent and not u.MPRemoteKill
end

-- Shared ids look like "<slot>.<n>": the slot that named the enemy, then its count.
local function splitLid(lid)
	if type(lid) ~= "string" then return nil, nil end
	local o, n = lid:match("^(%d+)%.(%d+)$")
	return o, tonumber(n)
end

local function originOf(lid)
	return (splitLid(lid))
end

local function noteHeard(lid)
	local o, n = splitLid(lid)
	if o and n and n > (Sync.heard[o] or -1) then Sync.heard[o] = n end
end

-- An enemy keeps the first id it got. Ids from players who hit it first at the
-- same moment, before hearing of each other, become aliases for it.
local function bind(room, unit, lid)
	if not unit.MPLid then unit.MPLid = lid end
	unit.MPLids = unit.MPLids or {}
	unit.MPLids[#unit.MPLids + 1] = lid
	room.byLid[lid] = unit
end

local remoteKill, consumeCredit -- defined below

-- Runs at the start of SetupUnit, before the spawn presentation, so hits and
-- kills during the presentation count too.
function Sync.registerUnit(unit)
	guard("trap", MP_Effects.trap, unit)
	if not online() or not inRun() or type(unit) ~= "table" or unit.MPReg or not isEnemy(unit) then return end
	local room = ensureRoom()
	unit.MPReg = room.key
    local summon=room.summonKeys and room.summonKeys[unit.ObjectId]
    if summon and summon.name==unit.Name then
        unit.MPSpawnKey=summon.key
        room.summonKeys[unit.ObjectId]=nil
    end
    MP_Combat.register(room, unit)
	local batch = Sync.waveSpawn > 0 and Sync.spawnBatch or nil
	if Sync.waveSpawn > 0 then
		unit.MPWave = true
		if Sync.spawnKey then
			-- a unit group spawns several enemies for one spawn
			Sync.spawnSub = (Sync.spawnSub or 0) + 1
			unit.MPSpawnKey = Sync.spawnSub == 1 and Sync.spawnKey or (Sync.spawnKey .. "." .. Sync.spawnSub)
		end
		if batch then batch[#batch + 1] = unit end
	end
	local pending = unit.ObjectId and Sync.pendingKeys[unit.ObjectId]
	if pending then
		Sync.pendingKeys[unit.ObjectId] = nil
		unit.MPWave = true
		unit.MPSpawnKey = unit.MPSpawnKey or pending
	end
	if unit.MPSpawnKey then room.byKey[unit.MPSpawnKey] = unit end
	room.units[#room.units + 1] = unit
	local spec=room.ref and room.ref.Encounter and room.ref.Encounter.MPHost
    if not room.mult then
        room.party=spec and tonumber(spec.roster) or Sync.partySize()
        room.mult=spec and tonumber(spec.scale) or (cfg().ScaleEnemyHealth~=false and 1+(cfg().EnemyHealthPerExtraPlayer or 0.75)*(room.party-1) or 1)
        logLine(("Room %s: party of %d, enemy HP x%.2f"):format(tostring(room.ref and room.ref.Name),room.party,room.mult))
    end
    local mult=room.mult
    if mult>1 then
        unit.MaxHealth = math.floor(unit.MaxHealth * mult + 0.5)
		unit.Health = unit.MaxHealth
	end
	if not unit.MPSpawnKey and unit.Name == "Eagle" then
		room.eagles = (room.eagles or 0) + 1
		unit.MPSpawnKey = "eagle." .. room.eagles
		room.byKey[unit.MPSpawnKey] = unit
	end
	if not unit.MPSpawnKey and not batch then guard("hatched", Sync.hatched, room, unit) end
	-- a wave enemy waits until HandleNextSpawn says which enemy it spawned (Sync.tagWaveSpawn)
	if not batch then consumeCredit(room, unit) end
end

-- A wave enemy: spawned by the room's encounter (HandleNextSpawn) to be killed.
-- Minions that enemies spawn (eggs, summons, splits) differ from world to world.
local function isWave(u)
	if Sync.waveHooked then return u.MPWave == true and u.RequiredKill ~= false end
	return u.RequiredKill == true
end

local function setSpawnKey(room, u, key)
	if u.MPSpawnKey == key then return end
	if u.MPSpawnKey and room.byKey[u.MPSpawnKey] == u then room.byKey[u.MPSpawnKey] = nil end
	u.MPSpawnKey = key
	if key then room.byKey[key] = u end
end

-- Where a wave's enemies appear depends on where the player stands, so each
-- game had them rise somewhere else, and they jumped to the host's place once
-- they woke. The host's spots count: a friend's game waits a moment for them.
Sync.SPOT_WAIT = 0.35
Sync.spots, Sync.spotRooms = {}, {}
local function toSpot(u, s)
	local p = GetLocation({ Id = u.ObjectId })
	if p and p.X and math.abs(p.X - s.x) + math.abs(p.Y - s.y) > 25 then Teleport({ Id = u.ObjectId, OffsetX = s.x, OffsetY = s.y }) end
end
function Sync.shareSpots(batch, key, id)
	if not Sync.route.runId or cfg().SharedCombat == false or not Net.isActive() then return end
	-- Friends wait for this one, so it is always told, also when its setup has
	-- not begun yet or it is a whole group.
	if key and id ~= nil and Sync.isRoomLeader() and Sync.room.key then
		local told
		for _, u in ipairs(batch or {}) do
			if u.MPSpawnKey == key and roomOf(u) and not u.IsDead then told = true end
		end
		if not told then
			local p = type(id) == "number" and id > 1 and GetLocation({ Id = id })
			local u = p and p.X and ActiveEnemies and ActiveEnemies[id]
			Net.sendEvent({ e = "spot", rk = Sync.room.key, k = key, n = type(u) == "table" and u.Name or "", x = u and math.floor(p.X + 0.5) or 0, y = u and math.floor(p.Y + 0.5) or 0 })
		end
	end
	for _, u in ipairs(batch or {}) do
		local room = u.MPSpawnKey and roomOf(u)
		if room and room.key and not u.IsDead then
			if Sync.isRoomLeader() then
				local p = GetLocation({ Id = u.ObjectId })
				if p and p.X then
					Net.sendEvent({ e = "spot", rk = room.key, k = u.MPSpawnKey, n = u.Name, x = math.floor(p.X + 0.5), y = math.floor(p.Y + 0.5),
						p = type(u.OccupyingSpawnPointId) == "number" and u.OccupyingSpawnPointId or nil })
				end
			else
				local s = Sync.spots[room.key] and Sync.spots[room.key][u.MPSpawnKey]
				if s and s.n == u.Name then toSpot(u, s) end
			end
		end
	end
end
function Sync.receiveSpot(from, m)
	local room = Sync.room
	if type(m.rk) ~= "string" or type(m.k) ~= "string" or #m.k > 120 or type(m.n) ~= "string"
		or type(m.x) ~= "number" or type(m.y) ~= "number" or not (math.abs(m.x) < 100000 and math.abs(m.y) < 100000) then return end
	-- the host is often in the next room first
	local plannedDepth=tonumber(m.rk:match("^[^:]+:(%d+):"))
    local plan=plannedDepth and Sync.groupPlan(plannedDepth)
    local expected=plan and Sync.roomLeader(plannedDepth) or Sync.roomLeader()
    if from~=expected or from==me() then return end
    if not Sync.spots[m.rk] then
		table.insert(Sync.spotRooms, m.rk)
		if #Sync.spotRooms > 3 then Sync.spots[table.remove(Sync.spotRooms, 1)] = nil end
		Sync.spots[m.rk] = {}
	end
	Sync.spots[m.rk][m.k] = { x = m.x, y = m.y, n = m.n, p = type(m.p) == "number" and m.p or nil }
	if m.rk ~= room.key then return end
    if from~=Sync.roomLeader() or Sync.isRoomLeader() then return end
	local u = room.byKey[m.k]
	if u and u.Name == m.n and alive(u) and not u.ActivationFinished then toSpot(u, m) end
end
function Sync.hostSpot(key)
	local mine = not Sync.isRoomLeader() and Sync.room.key and Sync.spots[Sync.room.key]
	local s = mine and mine[key]
	if not s or not s.p then return nil end
	local p = GetLocation({ Id = s.p })
	if p and p.X and math.abs(p.X - s.x) + math.abs(p.Y - s.y) < 120 then return s.p end
end
-- Friend: is the host in this very room, and heard from?
function Sync.hostInRoom()
	local h = Sync.remote[Sync.roomLeader()]
	return not Sync.isRoomLeader() and h and h.ir and h.fr == runTag() and h.dp == depth() and h.m == currentMap() and now() - (h.t or 0) < 1 or false
end
-- Only waits on the actual loading coroutine can keep the screen black.
-- Parallel spawn threads still need the complete host wave timing.
function Sync.entryStage(stage)
	local entry = Sync.entry
	if not entry or entry.thread ~= coroutine.running() then return end
	local prior = entry.stage
	entry.stage = stage
	return prior
end

function Sync.entryWatch(t)
	local entry = Sync.entry
	if not entry then return end
	if not CurrentRun or entry.room ~= CurrentRun.CurrentRoom then Sync.entry = nil return end
	if t < entry.report then return end
	entry.report = t + 5
	logLine(("Slow room %s after %.1fs in %s"):format(tostring(entry.room.Name), t - entry.start, entry.stage))
end

-- Pre-spawns can still be running after the room tracker resets on map load.
-- Scope the budget to this call so concurrent and later waves keep their pacing.
Sync.preSpawns = setmetatable({}, { __mode = "k" })
function Sync.awaitSpot(key, enc)
	local co, main = coroutine.running()
	if not co or main or Sync.isRoomLeader() or not Net.isActive() or not Sync.route.runId or cfg().SharedCombat == false then return end
	local room, host, until_ = Sync.room, Sync.remote[Sync.roomLeader()], now() + Sync.SPOT_WAIT
	if not host or not host.ir or host.fr ~= runTag() or host.dp ~= depth() or host.m ~= currentMap() or now() - (host.t or 0) > 1 then return end
	-- The host is on this wave already: its next one isn't out before he says so.
	-- An enemy that came by this game's shorter wait stood here alone for seconds.
	local base, wave, n = key:match("^(.*#(%d+)%.)(%d+)$")
	local spots = Sync.spots[room.key]
	-- (Its game may hold the next one back until somebody falls. After eight
	-- seconds one came here all the same, and from then on always too early.)
	if n and tonumber(n) > 1 and spots and spots[base .. "1"] then until_ = now() + 60
	elseif wave and tonumber(wave) > 1 then until_ = now() + 1.5 end
	local entry = Sync.entry
	local pre = Sync.preSpawns[co]
	if pre and pre.enc == enc then entry = pre end
	if entry and not entry.presenting and entry.thread == co and entry.room == CurrentRun.CurrentRoom then
		-- The host can be waiting for this guest to enter before spawning more.
		-- Share one short budget across inline spawns, never 60s per unit.
		entry.spotDeadline = entry.spotDeadline or now() + Sync.SPOT_WAIT
		until_ = math.min(until_, entry.spotDeadline)
	end
	local function over() return type(enc) == "table" and (enc.ForceEnd or enc.CancelSpawns or enc.InProgress == false or enc.Completed) end
	local function told()
		local at = Sync.spots[room.key]
		if not at then return false end
		if at[key] then return true end
		-- it was never told, but the ones after it were
		for i = 1, n and 3 or 0 do if at[base .. (tonumber(n) + i)] then return true end end
		return false
	end
	while Sync.room == room and now() < until_ and not told() and Sync.hostInRoom() do
		if over() then return true end
		wait(0.03)
	end
end

-- Every game waits its own random time between the arrivals of a wave. Seconds
-- apart after a few of them, an enemy's first attack was missing here. Once the
-- host has the next one out, this game's wait for it is over too.
Sync.waveSeen = setmetatable({}, { __mode = "k" })
function Sync.keepWavePace(encounter)
	if type(encounter) ~= "table" or type(encounter.MPHost) ~= "table" then return end
	Sync.waveSeen[encounter] = Sync.room
end
local wavesAt = 0
function Sync.wavePace()
	if Sync.isRoomLeader() or type(SetThreadWait) ~= "function" or now() < wavesAt or cfg().SharedCombat == false then return end
	wavesAt = now() + 0.1
	local spots = Sync.room.key and Sync.spots[Sync.room.key]
	if not spots or not inRun() or CurrentRun.CurrentRoom.Leaving then return end
	for enc, room in pairs(Sync.waveSeen) do
		if room ~= Sync.room or enc.Completed then Sync.waveSeen[enc] = nil
		elseif enc.SpawnThreadName and enc.InProgress ~= false then
			local h, wave = enc.MPHost, tonumber(enc.CurrentWaveNum) or 0
			local st = Sync.spawnState[enc]
			local base = (h.prefix or h.cage and ("cage" .. h.cage .. "/") or "") .. tostring(enc.Name) .. "#" .. wave .. "."
			if spots[base .. ((st and st.wave == wave and st.issued or 0) + 1)] then
				SetThreadWait(enc.SpawnThreadName, 0.02)
			end
		end
	end
end

-- HandleNextSpawn returns the id of the wave enemy it spawned, 1 for a unit
-- group, or nil when nothing could spawn (EncounterLogic.lua:759, 833, 841,
-- 893). batch holds the enemies set up while it ran: that enemy, or the
-- group's. Should the game ever wait inside it (SelectSpawnPoint and
-- SpawnUnitGroup get a RecursiveWait), other threads' minions set up meanwhile
-- land in batch too, and lose the wave mark and key here.
function Sync.tagWaveSpawn(id, key, batch)
	local room = Sync.room
	batch = batch or {}
	if type(id) == "number" and id > 1 then
		local found
		for _, u in ipairs(batch) do
			if u.ObjectId == id then
				found = u
			else
				u.MPWave = nil
				setSpawnKey(roomOf(u) or room, u, nil)
			end
		end
		if found then
			if key then setSpawnKey(roomOf(found) or room, found, key) end
		else
			for _, u in ipairs(room.units) do
				if u.ObjectId == id then found = u break end
			end
			if found then
				found.MPWave = true
				if key and not found.MPSpawnKey then setSpawnKey(room, found, key) end
			elseif key then
				-- not set up yet: SetupUnit's thread hasn't reached registerUnit
				local n = 0
				for _ in pairs(Sync.pendingKeys) do n = n + 1 end
				if n > 200 then Sync.pendingKeys = {} end
				Sync.pendingKeys[id] = key
			end
		end
	elseif id ~= 1 then
		-- nothing spawned, so nothing set up meanwhile was this spawn
		for _, u in ipairs(batch) do
			u.MPWave = nil
			setSpawnKey(roomOf(u) or room, u, nil)
		end
	end
	for _, u in ipairs(batch) do
		local r = roomOf(u)
		if r and alive(u) then consumeCredit(r, u) end
	end
end

-- The counters behind an encounter's shared spawn seeds: spawns issued in the
-- current wave, and calls since the last one (a failed spawn tries again).
local function spawnState(encounter)
	local st = Sync.spawnState[encounter]
	local wave = tonumber(encounter.CurrentWaveNum) or 0
	if not st or st.wave ~= wave then
		st = { wave = wave, issued = 0, picks = 0, tries = 0 }
		Sync.spawnState[encounter] = st
	end
	return st
end

-- kind "pick" (GetNextSpawn) or "spawn" (HandleNextSpawn). Returns the seed
-- for this call and, for a spawn, the key its enemy is known by everywhere.
function Sync.spawnSeed(kind, encounter, spawnInfo)
	local h = type(encounter) == "table" and encounter.MPHost
	if type(h) ~= "table" or type(h.key) ~= "string" then return nil end
	local st = spawnState(encounter)
	local base = h.key .. "|" .. st.wave .. "|" .. st.issued
	if kind == "pick" then
		st.picks = st.picks + 1
		-- A spawn that found nowhere to stand (EncounterLogic.lua:832) is picked
		-- again as before, the way worlds that placed it picked it. A few tries
		-- on, the pick changes, so a kind with no room can't hold up the wave.
		local n = st.picks <= 3 and 1 or st.picks
		return hashText(base .. "|pick|" .. n)
	end
	st.tries = st.tries + 1
	local name = type(spawnInfo) == "table" and tostring(spawnInfo.Name) or ""
	return hashText(base .. "|spawn|" .. st.tries .. "|" .. name),
		(h.prefix or h.cage and ("cage" .. h.cage .. "/") or "") .. tostring(encounter.Name) .. "#" .. st.wave .. "." .. (st.issued + 1)
end

function Sync.spawnDone(encounter, id)
	if type(encounter) ~= "table" or type(encounter.MPHost) ~= "table" or id == nil then return end
	local st = spawnState(encounter)
	st.issued, st.picks, st.tries = st.issued + 1, 0, 0
	Sync.keepWavePace(encounter)
end

local function lidOf(room, unit)
	if not unit.MPLid then
		-- counts start from the clock, so ids stay new after a game restart
		if Sync.lidSeq == 0 then Sync.lidSeq = (math.floor(now()) % 1000000) * 100 end
		Sync.lidSeq = Sync.lidSeq + 1
		-- what this world had heard of when it named the enemy (see raced)
		local knew = {}
		for o, n in pairs(Sync.heard) do knew[o] = n end
		unit.MPKnew = knew
		bind(room, unit, tostring(me() or 0) .. "." .. tostring(Sync.lidSeq))
	end
	return unit.MPLid
end

-- Messages about an enemy this world named carry what it had heard of then.
-- What stands in a room from the start (Charybdis' tentacles) comes from its map
-- and has the same id in every game, so it need not be guessed by its place.
local function mapId(unit)
	local id = unit.ObjectId
	return not unit.MPSpawnKey and type(id) == "number" and id < 1000000 and id or nil
end
local function withKnew(msg, unit)
	msg.o = mapId(unit)
	if unit.MPKnew and originOf(msg.l) == tostring(me() or 0) then
		msg.kv = true
		for o, n in pairs(unit.MPKnew) do msg["k" .. o] = n end
	end
	return msg
end

local function unitPos(unit)
	local ok, loc = pcall(GetLocation, { Id = unit.ObjectId })
	if ok and type(loc) == "table" and loc.X then return loc.X, loc.Y end
	return nil, nil
end

-- Hits and deaths the party causes are shared. Ones the world causes by itself
-- (an enemy hurting itself or another enemy) happen in every world anyway.
local function causedByParty(victim, args)
	if type(args) ~= "table" then return false end
	local a = args.AttackerTable
	if a == nil then
		if args.AttackerId ~= nil and args.AttackerId == victim.ObjectId then return false end
		return not args.PureDamage
	end
	if a == victim then return false end
	if type(a) == "table" then
		if a.MPReg and not a.Charmed and not a.IsAlly then return false end
		-- NPC companions fight in every world by themselves
		if type(a.Name) == "string" and a.Name:find("^NPC_") then return false end
	end
	return true
end

local flushDamage -- defined below

-- The game just chose the spark for a hit on this enemy (GetDamagedFx).
local function eyeKey(u)
	return not u.MPSpawnKey and type(u.Name) == "string" and u.Name:find("^MudmanEye") and u.CombatKey or nil
end

-- Two bosses are so large that the game draws it where the hit landed (Typhon,
-- the infested Cerberus). A friend's hits need that spot too, or all of them
-- spark in the middle of the head.
function Sync.sawSpark(u, name, args)
	if type(u) ~= "table" or not u.MPReg or type(name) ~= "string" then return end
	u.MPSpark, u.MPSparkAt = name, nil
	if not u.DamagedFxAtImpactLocation or type(args) ~= "table" or args.IgnoreDamagedFxAtImpactLocation then return end
	local x, y = tonumber(args.ImpactLocationX), tonumber(args.ImpactLocationY)
	if x and y then u.MPSparkAt = { math.floor(x + 0.5), math.floor(y + 0.5), math.floor((tonumber(args.ImpactLocationZ) or 0) + 0.5) } end
end

local function queueDamage(room, unit, amount)
	local fresh = not unit.MPLid
	local lid = lidOf(room, unit)
	local p = Sync.outDmg[lid]
	if not p then
		p = { unit = unit, room = room, a = 0 }
		Sync.outDmg[lid] = p
	end
	p.a = p.a + amount
	-- A new id goes out at once, so a friend hitting the same enemy is less
	-- likely to name it too before hearing of it.
	if fresh then flushDamage(true) end
end

local lastFlush = 0
flushDamage = function(force)
	-- while reconnecting, hits add up here and go out once back in the lobby
	if not Net.isActive() then return end
	local t = now()
	if not force and t - lastFlush < DAMAGE_FLUSH then return end
	lastFlush = t
	local q = Sync.outDmg
	if next(q) == nil then return end
	Sync.outDmg = {}
	for lid, p in pairs(q) do
		local u = p.unit
		if alive(u) and p.room == Sync.room then
			local x, y = unitPos(u)
			-- the spark this hit made here (see Sync.sawSpark), so friends see the same one
			local spark = u.MPSpark or not force and "-" or nil
			local at = spark and spark ~= "-" and u.MPSparkAt or {}
			u.MPSpark, u.MPSparkAt = nil, nil
			send(withKnew({ e = "dmg", rk = p.room.key, l = lid, n = u.Name, a = p.a, mh = tonumber(u.MaxHealth), x = x, y = y,
				w = isWave(u) or nil, sk = u.MPSpawnKey, ck = eyeKey(u), fx = spark, ix = at[1], iy = at[2], iz = at[3] }, u))
			p.room.stats.hitsOut = p.room.stats.hitsOut + 1
		end
	end
end

local function sendKill(room, unit, others)
	if unit.MPKillSent then return end
	if unit.MPLid and Sync.outDmg[unit.MPLid] then flushDamage(true) end
    unit.MPKillSent = true
    if not others then MP_Stats.add("kills", 1) end
    local lid = lidOf(room, unit)
	room.done[lid] = true
	Sync.outDmg[lid] = nil
	local x, y = unitPos(unit)
	-- Only a keyed wave kill can wait for an exact spawn.
	send(withKnew({ e = "kill", rk = room.key, l = lid, n = unit.Name, x = x, y = y, w = isWave(unit) or nil,
		sk = unit.MPSpawnKey, ck = eyeKey(unit) }, unit))
	room.stats.killsOut = room.stats.killsOut + 1
end

function Sync.afterLocalDamage(victim, byParty, hp, armor)
	if not byParty or cfg().ShareEnemyDamage == false or not Sync.route.runId or not alive(victim) then return end
	local room = roomOf(victim)
	if not room then return end
	if victim.ActivateFuseOnDeath and type(victim.Health) == "number" and victim.Health <= 0 and not victim.IsBoss then
		-- Out of health with its fuse lit: Damage returns without Kill and a
		-- script ends it later (CombatLogic.lua:1451). Other ways to sit at 0
		-- without dying (phases, CannotDieFromDamage) stay plain damage.
		sendKill(room, victim)
		return
	end
	-- A boss with another life to come (Chronos) went down here: that is no kill,
	-- and used to wait in the others' games for somebody's own last hit.
	if victim.IsBoss and victim.Phases ~= nil and type(victim.CurrentPhase) == "number" and victim.CurrentPhase < victim.Phases
		and type(victim.Health) == "number" and victim.Health <= 0 and victim.MPFell ~= victim.CurrentPhase then
		victim.MPFell = victim.CurrentPhase
		if not victim.MPFinishing then
			flushDamage(true)
			send({ e = "fell", rk = room.key, n = victim.Name, k = victim.CombatKey, ph = victim.CurrentPhase })
		end
	end
	local lost = 0
	if type(hp) == "number" and type(victim.Health) == "number" and hp > victim.Health then
		lost = hp - victim.Health
	end
	-- armor soaks hits without touching Health (ProcessHealthBuffer, CombatLogic.lua:1503)
	if type(armor) == "number" and type(victim.HealthBuffer) == "number" and armor > victim.HealthBuffer then
		lost = lost + (armor - victim.HealthBuffer)
	end
	if lost > 0 then queueDamage(room, victim, lost) end
end

-- A boss that waits for someone still in dialogue, or still loading, can't be
-- hurt either: nobody gets free hits in before it fights back. It opens with
-- its first attack, or a moment after the waiting ends.
function Sync.bossWaits(u)
	if type(u) ~= "table" or not u.MPReg or u.IsAlly or u.Charmed or cfg().WaitForParty == false or not Sync.route.runId or not Net.isActive() then return false end
	local r = Sync.room
	local cur = r.ref
	local enc = cur and cur.Encounter
	if not enc or (not u.IsBoss and enc.EncounterType ~= "Miniboss" and enc.EncounterType ~= "Boss" and not tostring(cur.Name):find("Boss")) then return false end
	local t = now()
	if Sync.talking() or Sync.otherTalking() or (not r.fightOn and (r.blocked or 0) > t) then
		r.waitedAt = t
		return true
	end
	return not r.fightOn and r.waitedAt ~= nil and t - r.waitedAt < 1.5
end

-- Wraps Damage and DamageEnemy. Damage hands its args table on to DamageEnemy
-- and Kill, so a mark on it tells the outermost call apart without a global
-- counter that an error could leave stuck, and without pcall, so the game may
-- still yield inside.
local function damageWrap(base, victim, triggerArgs, ...)
	if MP_Avatar.isGhostHit(triggerArgs) then return end -- a friend's shot, drawn here only to be seen
	if not Sync.applyingRemote and type(triggerArgs) == "table" and not triggerArgs.MPOuter and guard("bossWaits", Sync.bossWaits, victim) then
		local t = now()
		if t - (victim.MPShrug or 0) > 0.15 and victim.ObjectId then
			victim.MPShrug = t
			guard("shrug", CreateAnimation, { Name = "InvincibleHitSpark", DestinationId = victim.ObjectId })
		end
		return
	end
	if not Sync.applyingRemote and type(victim) == "table" and not victim.MPReg and type(triggerArgs) == "table" then guard("fixture", MP_Effects.hitFixture, victim, triggerArgs) end
	if Sync.applyingRemote or type(victim) ~= "table" or not victim.MPReg or type(triggerArgs) ~= "table"
		or triggerArgs.MPOuter or not online() then
		return base(victim, triggerArgs, ...)
	end
	if victim.Name=="CharybdisTentacle" and Sync.route.runId and Sync.room.ref and Sync.room.ref.Name=="O_MiniBoss01" and not victim.MPTentacleReady then return end
    local byParty = causedByParty(victim, triggerArgs)
	local hp, armor = victim.Health, victim.HealthBuffer
	triggerArgs.MPOuter = true
	local res = table.pack(base(victim, triggerArgs, ...))
	triggerArgs.MPOuter = nil
	guard("shareDamage", Sync.afterLocalDamage, victim, byParty, hp, armor)
	guard("countDamage", MP_Stats.dealt, victim, byParty, hp, armor)
	return table.unpack(res, 1, res.n)
end

function Sync.beforeLocalKill(victim, triggerArgs)
	if not online() or cfg().ShareEnemyDamage == false or not Sync.route.runId then return end
	-- Kill does nothing once the hero is dying (CombatLogic.lua:3842)
	if SessionMapState and SessionMapState.HandlingDeath then return end
	local room = roomOf(victim)
	if not room then return end
	-- Only kills the party dealt. Scripted kills pass no attacker (sweeps like
	-- DestroyRequiredKills, self-destructs) and happen in every world anyway.
	-- (Except where a friend's copy was staggered out of the attack it ends
	-- itself with: the host says so, and a copy still there then goes too.)
	local own = type(triggerArgs) == "table" and triggerArgs.AttackerTable == victim
	if type(triggerArgs) ~= "table" or own or (not triggerArgs.Killed and triggerArgs.AttackerTable == nil) then
		if Sync.isRoomLeader() and (victim.MPSpawnKey or victim.CombatKey) and not victim.IsBoss and victim.ActivationFinished then
			local a = type(triggerArgs) == "table" and triggerArgs or {}
			-- (one that stood here all along has only the second name: Polyphemus'
			-- sheep left the arena, but stood at its edge for a friend)
			Net.sendEvent({ e = "ended", rk = room.key, sk = victim.MPSpawnKey or victim.CombatKey, n = victim.Name,
				nd = a.SkipOnDeathFunction == true or nil, si = a.Silent == true or nil, sd = a.SkipDestroyDelay == true or nil })
		end
		return
	end
	if causedByParty(victim, triggerArgs) then sendKill(room, victim)
	-- One of their own hit it: enemies hurt each other, and every game plays
	-- that by itself. With a little more health left in one of them, it lived on
	-- there alone, and that friend's next waves never came.
	-- (The same for what an enemy brings along, like a mud man's eye: spawned here,
	-- not a part of the room's map.)
	elseif not victim.IsBoss and (victim.MPSpawnKey or victim.CombatKey and not victim.MPTrap and type(victim.ObjectId) == "number" and victim.ObjectId >= 1000000) then
		sendKill(room, victim, true)
	end
end

Sync.ENDED_WAIT = 0.5
function Sync.receiveEnded(from, m)
	local room = Sync.room
	if from ~= Sync.roomLeader() or Sync.isRoomLeader() or m.rk ~= room.key or not Sync.route.runId or cfg().ShareEnemyDamage == false
		or type(m.sk) ~= "string" then return end
	local function find() return room.byKey[m.sk] or room.combatUnits and room.combatUnits[m.sk] end
	local u = find()
	if not u or not alive(u) or u.Name ~= m.n or u.IsBoss or (u.MPSpawnKey or u.CombatKey) ~= m.sk then return end
	thread(function()
		-- its own copy usually does the same a moment later
		wait(Sync.ENDED_WAIT)
		if Sync.room ~= room or find() ~= u or not alive(u) or CurrentHubRoom ~= nil or not inRun() then return end
		if ActiveEnemies and ActiveEnemies[u.ObjectId] ~= u then return end
		room.stats.ended = (room.stats.ended or 0) + 1
		Kill(u, { SkipOnDeathFunction = m.nd or nil, Silent = m.si or nil, SkipDestroyDelay = m.sd or nil })
	end)
end

-- Native group health is normally refreshed by deferred damage UI. A
-- shared kill can remove the last tentacle without queuing any local hit.
-- Bosses that share one health bar (the Scylla band, Charybdis) advance on
-- encounter.GroupHealth, which the game only recalculates while drawing that
-- bar. Health changed by a teammate's phase, hit or kill has to update it here,
-- or this world waits forever on an invulnerable boss.
function Sync.refreshGroup(unit)
    if not unit or not unit.UseGroupHealthBar or not CurrentRun or not CurrentRun.CurrentRoom then return end
    guard("refreshGroup",Sync.refreshTentacles,Sync.room,CurrentRun.CurrentRoom.Encounter)
end

function Sync.refreshTentacles(room,encounter)
    if room~=Sync.room or not Sync.route.runId or not (cfg().ShareEnemyDamage or cfg().ShareBossPhases)
        or not encounter or not CurrentRun or not CurrentRun.CurrentRoom
        or CurrentRun.CurrentRoom.Encounter~=encounter or not encounter.GroupMaxHealth
        or not encounter.HealthBarUnitIds or not ActiveEnemies then return end
    local hp,display=0,nil
    for _,id in pairs(encounter.HealthBarUnitIds) do
        local u=ActiveEnemies[id]
        if u and not u.IsDead then
            if type(u.Health)~="number" then return end
            hp=hp+math.max(0,u.Health)
            display=u
        end
    end
    if type(encounter.GroupHealth)~="number" then return end
    if hp>=encounter.GroupHealth then return Sync.wakeGroup(encounter) end
    encounter.GroupHealth=hp
    if display and not encounter.Completed and UpdateHealthBar then
        UpdateHealthBar(display,0,{Force=true})
    end
    Sync.wakeGroup(encounter)
end

-- The game tells the group that its next step is due while handling a local hit.
-- After a friend's hit nobody did: the tentacles finished their pause first and
-- dived up to two seconds later than on the screen of whoever hit them.
function Sync.wakeGroup(encounter)
    local waiters=MapState and MapState.GroupHealthWaiters
    if not waiters or not AIHealthThresholdReached or encounter.Completed or encounter.GroupMaxHealth<=0 then return end
    local left,due=encounter.GroupHealth/encounter.GroupMaxHealth,{}
    for id,th in pairs(waiters) do
        local u=ActiveEnemies[id]
        if u and not u.IsDead and th>0 and left<=th and u.AIEndGroupHealthThreshold==th
            and not u.ReachedAIStageEnd and not u.InTransition then due[#due+1]=u end
    end
    for _,u in ipairs(due) do AIHealthThresholdReached(u) end
end

local function killWrap(base, victim, triggerArgs, ...)
	if guard("catchDeath", MP_Party.catchDeath, victim, triggerArgs) then return end
	guard("cocoon", MP_Together.beforeKill, victim)
	guard("pot", MP_Effects.shattered, victim)
	if type(victim) == "table" and victim.MPReg and not Sync.applyingRemote and alive(victim) then
		guard("shareKill", Sync.beforeLocalKill, victim, triggerArgs)
	end
    if victim and type(victim)=="table" and (victim.Name=="CharybdisTentacle" or victim.Name=="Charybdis")
        and online() and CurrentRun and CurrentRun.CurrentRoom then
        local room,encounter=Sync.room,CurrentRun.CurrentRoom.Encounter
        local results=table.pack(base(victim,triggerArgs,...))
        guard("refreshTentacles",Sync.refreshTentacles,room,encounter)
        return table.unpack(results,1,results.n)
    end
	return base(victim, triggerArgs, ...)
end

local function ignore(room, why, msg, from)
	room.stats.ignored = room.stats.ignored + 1
	local n = (room.ignoredWhy[why] or 0) + 1
	room.ignoredWhy[why] = n
	if n <= 2 then
		logLine(("ignored %s's %s on %s: %s"):format(playerName(from), tostring(msg.e), tostring(msg.n), why))
	end
end

-- Did msg's sender name its enemy before hearing of any of u's ids? Then both
-- players hit it first at the same moment, and u may be the same enemy. Had
-- the sender heard, its enemy would be paired with u's copy there already.
local function raced(u, msg)
	if not u.MPLid or not msg.kv then return false end
	local origin = originOf(msg.l)
	for _, l in ipairs(u.MPLids or { u.MPLid }) do
		local o, n = splitLid(l)
		if o == origin then return false end
		local k = tonumber(msg["k" .. tostring(o)])
		if k and n and k >= n then return false end
	end
	return true
end

-- The living enemy here nearest to x, y that passes ok(u).
local function nearest(room, x, y, ok)
	local best, bestD
	for _, u in ipairs(room.units) do
		if alive(u) and ok(u) then
			local d = 0
			if x and y then
				local ux, uy = unitPos(u)
				d = ux and ((ux - x) ^ 2 + (uy - y) ^ 2) or math.huge
			end
			if bestD == nil or d < bestD then best, bestD = u, d end
		end
	end
	return best
end

local function mismatch(room,key)
    room.keyConflicts=(room.keyConflicts or 0)+1
    if room.keyConflicts<=3 then logLine("Ignored conflicting enemy identity in "..tostring(room.key)..": "..tostring(key)) end
end

-- The enemy here for a new id: the one that spawned as the same spawn of the
-- same wave (shared spawn seeds keep those in step), whether or not it's
-- paired already (then both players hit it first at the same moment), else
-- the nearest unpaired one of its kind, a wave enemy for a wave enemy and a
-- minion for a minion. Only when none is left does one that raced (see above)
-- stand in, so worlds holding the same enemies pair them the same way.
-- Returns nil and why when there's none to take: "early" when that spawn
-- hasn't happened here yet, "gone" when it already died here.
local function pickPartner(room, msg)
	local kind, x, y, sk = msg.n, tonumber(msg.x), tonumber(msg.y), msg.sk
	if sk then
		local u = room.byKey[sk]
		if u and u.Name ~= kind then
			mismatch(room,sk) return nil,"gone"
		elseif u then
			if alive(u) then return u end
			-- Both players killed it at once, or it died here by itself. Another
			-- enemy of its kind mustn't go instead.
			return nil, "gone"
		else
			-- a kill waits for it (see processCredits) rather than taking another enemy of its kind
			return nil, "early"
		end
	end
	local own = type(msg.o) == "number" and msg.o < 1000000 and ActiveEnemies and ActiveEnemies[msg.o]
	if type(own) == "table" and own.Name == kind and own.MPReg == room.key and not own.MPSpawnKey then
		if alive(own) then return own end
		return nil, "gone"
	end
	-- A mud man's eye bounces off whoever it hits and may lie further off here;
	-- its number is the same. But two that land almost together may have swapped
	-- numbers: one on the very spot goes first.
	if type(msg.ck) == "string" then
		local here = x and y and nearest(room, x, y, function(u)
			if u.Name ~= kind or u.MPReg ~= room.key or u.MPLid or u.MPSpawnKey then return false end
			local ux, uy = unitPos(u)
			return ux and uy and (ux - x) ^ 2 + (uy - y) ^ 2 <= 60 ^ 2
		end)
		if here then return here end
		local u = room.combatUnits and room.combatUnits[msg.ck]
		if u and u.Name == kind and u.MPReg == room.key then
			if alive(u) then return u end
			return nil, "gone"
		end
	end
	local wave = msg.w == true
	local function same(u)
        if u.Name~=kind or isWave(u)~=wave or u.MPSpawnKey then return false end
        if u.IsBoss then return true end
        local ux,uy=unitPos(u)
        return ux and uy and x and y and (ux-x)^2+(uy-y)^2<=350^2
    end
	return nearest(room, x, y, function(u) return same(u) and not u.MPLid end)
		or nearest(room, x, y, function(u) return same(u) and raced(u, msg) end)
end




local function encounterDone(room)
	local enc = room.ref and room.ref.Encounter
	return type(enc) == "table" and enc.Completed == true
end

-- Remote hits never kill (the kill message does that) and never push an enemy
-- past an AI health threshold. The game's own damage stops there so a boss can
-- change phase (DamageEnemy, CombatLogic.lua:1505).
local function remoteFloor(unit)
	local floor = 1
	local th = tonumber(unit.AIEndHealthThreshold)
	local mh = tonumber(unit.MaxHealth)
	if th and mh then floor = math.max(floor, math.floor(mh * th) + 1) end
	return floor
end

local function invulnerable(unit)
	return (type(unit.InvulnerableFlags) == "table" and next(unit.InvulnerableFlags) ~= nil)
		or (type(unit.PersistentInvulnerableFlags) == "table" and next(unit.PersistentInvulnerableFlags) ~= nil)
end

local function applyRemoteDamage(room, unit, msg)
	-- (one still on its way in here is up already where it was hit)
	if not alive(unit) or type(unit.Health) ~= "number" or invulnerable(unit) and (unit.IsBoss or unit.ActivationFinished) then return end
	-- the same share of its health, in case vows or party size differ between worlds
	local amount = tonumber(msg.a) or 0
	local mh, theirs = tonumber(unit.MaxHealth), tonumber(msg.mh)
	if mh and theirs and theirs > 0 then amount = amount * mh / theirs end
	if amount <= 0 then return end
	room.stats.hitsIn = room.stats.hitsIn + 1
	if (tonumber(unit.HitShields) or 0) > 0 then return end
	Sync.applyingRemote = true
	-- armor first, the way the game's own damage does it
	local protected = false
	if (tonumber(unit.HealthBuffer) or 0) > 0 and ProcessHealthBuffer then
		local ok, p = pcall(ProcessHealthBuffer, unit, { DamageAmount = amount })
		protected = ok and p
	end
	local floor = remoteFloor(unit)
	if not protected and unit.Health > floor then
		local newHp = math.max(floor, unit.Health - amount)
		local applied = unit.Health - newHp
		unit.Health = newHp
		pcall(CreateHealthBar, unit)
		pcall(thread, UpdateHealthBar, unit, applied, { DamageAmount = applied })
	end
	Sync.applyingRemote = false
	guard("struck", MP_Combat.struck, unit, protected, msg.fx, msg.ix, msg.iy, msg.iz)
	Sync.refreshGroup(unit)
end

local function killWhenReady(unit, room, args)
	-- let the spawn presentation finish first (SetupUnit sets ActivationFinished at RoomLogic.lua:3369)
	local deadline = now() + 8
	while not unit.ActivationFinished and not unit.IsDead and now() < deadline do
		wait(0.1)
	end
	if unit.IsDead or Sync.room ~= room or CurrentHubRoom ~= nil then return end
    -- A late kill must never target a replacement object using the old ID.
    if ActiveEnemies and ActiveEnemies[unit.ObjectId] and ActiveEnemies[unit.ObjectId]~=unit then
        logLine("Ignored stale kill for reused object in "..tostring(room.key))
        return
    end
    if not args and unit.MPWave and not unit.IsBoss and unit.Health and unit.Health>0 then
        -- Show the final shared hit even if no nonlethal damage preceded it.
        local damage=unit.Health
        unit.Health=0
        pcall(Flash,{Id=unit.ObjectId,Speed=6,MinFraction=0.15,MaxFraction=0.75,Color={1,0.7,0.45,1},Duration=0.12})
        if unit.HasHealthBar then pcall(thread,UpdateHealthBar,unit,damage,{DamageAmount=damage}) end
        wait(0.10)
        if Sync.room~=room or unit.IsDead or CurrentHubRoom or (ActiveEnemies and ActiveEnemies[unit.ObjectId] and ActiveEnemies[unit.ObjectId]~=unit) then return end
    end
    Kill(unit, args)
end

-- A friend's last hit felled a boss in his last stage. He used to fight on here
-- until that friend was through with the whole ending, 16 seconds in one case.
-- He falls here too, as soon as he can be hurt, by the game's own damage.
local function fell(unit)
	if not alive(unit) or ActiveEnemies[unit.ObjectId] ~= unit or not unit.ActivationFinished or unit.InTransition
		or invulnerable(unit) or unit.ReachedAIStageEnd or unit.IsAlly or unit.Charmed
		or type(unit.Health) ~= "number" or unit.Health > 1 then return false end
	local h = CurrentRun.Hero
	if not unit.finishLogged then unit.finishLogged = true logLine("Confirmed final hit " .. unit.Name) end
	thread(Damage, unit, { AttackerTable = h, AttackerId = h.ObjectId, DamageAmount = 2, PureDamage = true, Silent = true, CoopFinal = true })
	return true
end
function Sync.finishSoon(room, unit)
	local deadline, phase = now() + 30, unit.CurrentPhase
	while Sync.room == room and alive(unit) and unit.CurrentPhase == phase and now() < deadline and cfg().ShareBossPhases
        and (not MP_Party.down or (MP_Contract and MP_Contract.zag(room,unit))) do
		if remoteFloor(unit) == 1 then
			if type(unit.Health) == "number" and unit.Health > 1 and not unit.InTransition and not invulnerable(unit) then unit.Health = 1 end
			if type(unit.Health) == "number" and unit.Health <= 0 then break end
			fell(unit)
		end
		wait(0.25)
	end
	unit.MPFinishing = nil
end
function Sync.receiveFell(from, m)
	local room = Sync.room
	if not Sync.route.runId or m.rk ~= room.key or not cfg().ShareBossPhases or type(m.ph) ~= "number" then return end
	for _, u in ipairs(room.units) do
		if u.IsBoss and u.Name == m.n and u.CombatKey == m.k and alive(u) and ActiveEnemies[u.ObjectId] == u then
			if u.Phases and u.CurrentPhase == m.ph and m.ph < u.Phases and not u.MPFinishing and (u.Health or 0) > 0 then
				u.MPFinishing = true
				logLine(playerName(from) .. " brought " .. tostring(u.Name) .. " down")
				thread(Sync.finishSoon, room, u)
			end
			return
		end
	end
end

remoteKill = function(room, unit)
	if not alive(unit) then return end
	-- back in the Crossroads already: Kill counts it in a room that keeps no count
	if not inRun() or CurrentHubRoom ~= nil then return end
	room.stats.killsIn = room.stats.killsIn + 1
	if unit.IsBoss then
		-- Bosses run scripted phases, so they're never killed from here. They're
		-- left low so the next local hit ends the fight the normal way.
		local floor = remoteFloor(unit)
		if type(unit.Health) == "number" and unit.Health > floor then
			unit.Health = floor
			pcall(CreateHealthBar, unit)
			Sync.refreshGroup(unit)
		end
		if floor == 1 and unit.MPReg == room.key and not unit.MPFinishing then
			unit.MPFinishing = true
			thread(Sync.finishSoon, room, unit)
		end
		return
	end
	if unit.MPWave and (not unit.ActivationFinished or (unit.MaxHealth and unit.Health and unit.Health>=unit.MaxHealth*0.8)) then
        room.abruptKills=(room.abruptKills or 0)+1
        if room.abruptKills<=5 then
            logLine(("Remote kill %s %s in %s at %s/%s HP, active=%s"):format(tostring(unit.Name),
                tostring(unit.MPSpawnKey),tostring(room.key),tostring(unit.Health),tostring(unit.MaxHealth),tostring(unit.ActivationFinished)))
        end
    end
    unit.MPRemoteKill = true
    if unit.MPMine then MP_Stats.add("assists", 1) end
    if unit.MPLid then room.done[unit.MPLid] = true end
	-- the way the game kills from its own scripts (DestroyRequiredKills: thread(Kill, enemy))
	thread(killWhenReady, unit, room)
end

-- Ephyra's spawners throw a lump that becomes a zombie where it lands. The
-- engine makes that zombie, unless the spot is blocked or too far from this
-- player, so each world had its own. The host's zombies count: a friend's
-- world pairs its own with them, makes the missing ones, drops the others.
local HATCH = { Zombie = true, Zombie_Elite = true }
Sync.HATCH_WAIT = 1.5

local function pairHatch(room, u, h)
	setSpawnKey(room, u, h.k)
	local p = GetLocation({ Id = u.ObjectId })
	if p and p.X and (math.abs(p.X - h.x) > 40 or math.abs(p.Y - h.y) > 40) then
		Teleport({ Id = u.ObjectId, OffsetX = h.x, OffsetY = h.y })
	end
end

local function matchHatch(room)
	local mine, theirs = room.hatched or {}, room.hatches or {}
	for i = #theirs, 1, -1 do
		local h, best, bestD = theirs[i], nil, 500 * 500
		for j, x in ipairs(mine) do
			local d = x.u.Name == h.n and (x.x - h.x) ^ 2 + (x.y - h.y) ^ 2
			if d and d < bestD then best, bestD = j, d end
		end
		if best then
			local x = table.remove(mine, best)
			table.remove(theirs, i)
			-- killed here already: the friend's kill went out by kind and place
			if alive(x.u) then pairHatch(room, x.u, h) end
		end
	end
end

function Sync.hatched(room, unit)
	if not HATCH[unit.Name] or unit.SpawnedById == nil or not Sync.route.runId or cfg().SharedCombat == false then return end
	local p = GetLocation({ Id = unit.ObjectId })
	if not p or not p.X then return end
	if Sync.isRoomLeader() then
		room.hatchN = (room.hatchN or 0) + 1
		local k = "hatch." .. room.hatchN
		setSpawnKey(room, unit, k)
		Net.sendEvent({ e = "hatch", rk = room.key, k = k, n = unit.Name, x = p.X, y = p.Y })
		return
	end
	room.hatched = room.hatched or {}
	table.insert(room.hatched, { u = unit, t = now(), x = p.X, y = p.Y })
	matchHatch(room)
end

function Sync.receiveHatch(from, m)
	local room = Sync.room
	if from ~= Sync.roomLeader() or Sync.isRoomLeader() or m.rk ~= room.key or not Sync.route.runId or cfg().SharedCombat == false or not HATCH[m.n]
		or type(m.k) ~= "string" or not m.k:match("^hatch%.%d+$") or room.byKey[m.k] or room.done[m.k] or type(m.x) ~= "number" or type(m.y) ~= "number"
		or not (math.abs(m.x) < 100000 and math.abs(m.y) < 100000) then return end
	room.hatches = room.hatches or {}
	if #room.hatches >= 40 then return end
	table.insert(room.hatches, { k = m.k, n = m.n, x = m.x, y = m.y, t = now() })
	matchHatch(room)
end

function Sync.vanish(u)
	u.MPRemoteKill = true
	thread(killWhenReady, u, Sync.room, { BlockRespawns = true, SkipDeathWeapons = true })
end

function Sync.tickHatch()
	local room, t = Sync.room, now()
	if Sync.isRoomLeader() or not Sync.route.runId or not room.key or not inRun() then return end
	local over = room.wonSent or (room.ref and room.ref.Encounter and room.ref.Encounter.Completed)
	for i = #(room.hatches or {}), 1, -1 do
		local h = room.hatches[i]
		if t - h.t > Sync.HATCH_WAIT then
			table.remove(room.hatches, i)
			if not over and EnemyData[h.n] then
				local spot = SpawnObstacle({ Name = "InvisibleTarget", LocationX = h.x, LocationY = h.y, Group = "Scripting" })
				local u = DeepCopyTable(EnemyData[h.n])
				u.MPSpawnKey = h.k
				u.ObjectId = SpawnUnit({ Name = h.n, Group = "Standing", DestinationId = spot, ForceToValidLocation = true })
				Destroy({ Id = spot })
				if u.ObjectId and u.ObjectId > 0 then thread(SetupUnit, u, CurrentRun) end
			end
		end
	end
	for i = #(room.hatched or {}), 1, -1 do
		local x = room.hatched[i]
		if t - x.t > Sync.HATCH_WAIT * 2 then
			table.remove(room.hatched, i)
			-- only while the host is in this room and would have told of it
			if alive(x.u) and not x.u.MPLid and Sync.ghosts[Sync.roomLeader()] then
				Sync.vanish(x.u)
			end
		end
	end
end

-- May wave enemy unit, just set up, take remote kill c? A kill naming a spawn
-- takes that very spawn. Another one of its kind only goes instead once this
-- room pairs by kind and place, or when that spawn never showed up here and
-- isn't on its way. (When one world starts its waves a moment early, its first
-- kills land before the other world's first enemies of that kind.)
local function creditFits(room,c,unit)
    return c.n==unit.Name and isWave(unit) and c.sk~=nil and c.sk==unit.MPSpawnKey and now()-c.t<=Sync.SPAWN_WAIT
end

consumeCredit = function(room, unit)
	local best
	for i, c in ipairs(room.credits) do
		if creditFits(room, c, unit) then
			if c.sk and c.sk == unit.MPSpawnKey then best = i break end
			best = best or i
		end
	end
	if not best then return false end
	local c = table.remove(room.credits, best)
	bind(room, unit, c.l)
	room.stats.waited = room.stats.waited + 1
	remoteKill(room, unit)
	return true
end

local function bufferMsg(from, msg)
	if type(msg.rk) ~= "string" then return end
	local t = now()
	local b = Sync.buffer[msg.rk]
	if not b then
		local count, oldest = 0, nil
		for k, v in pairs(Sync.buffer) do
			count = count + 1
			if oldest == nil or v.t < Sync.buffer[oldest].t then oldest = k end
		end
		if count >= 6 then Sync.buffer[oldest] = nil end
		b = { t = t, msgs = {} }
		Sync.buffer[msg.rk] = b
	end
	b.t = t
	if #b.msgs < 400 then b.msgs[#b.msgs + 1] = { from = from, msg = msg } end
end

applyEnemyMsg = function(from, msg, replay)
	if cfg().ShareEnemyDamage == false then return end
	local room = Sync.room
	if not room.key or msg.rk ~= room.key or not Sync.route.runId then
		-- a room we haven't reached yet, or one we already left
		bufferMsg(from, msg)
		return
	end
	if not Sync.groupContains(from) then return end
    if msg.n=="CharybdisTentacle" and room.ref and room.ref.Name=="O_MiniBoss01" and not room.tentaclesReady then
        room.tentacleHits=room.tentacleHits or {}
        if #room.tentacleHits<512 then table.insert(room.tentacleHits,{from,msg}) end
        return
    end
    local lid = msg.l
    if type(lid) ~= "string" then return end
	noteHeard(lid)
	if room.done[lid] then return end
	local unit = room.byLid[lid]
    if unit and (unit.Name~=msg.n or (msg.sk and unit.MPSpawnKey~=msg.sk)) then
        mismatch(room,msg.sk or lid)
        return
    end
    if unit and type(msg.o) == "number" and unit.ObjectId ~= msg.o and not msg.sk then
		-- paired with the wrong one before (an older hit, or one from an older version)
		local own = pickPartner(room, msg)
		if own and own ~= unit then unit = own bind(room, own, lid) end
	end
    if unit and not alive(unit) then
		room.done[lid] = true -- it already died here
		return
	end
	for i, h in ipairs(room.hatches or {}) do
		-- it died before this world made its own
		if h.k == msg.sk then
			if msg.e == "kill" then room.done[h.k], room.done[lid] = true, true table.remove(room.hatches, i) end
			return
		end
	end
	local why
	if not unit then
		unit, why = pickPartner(room, msg)
		if why == "gone" then
			-- its spawn already died here: nothing else goes instead
			if msg.e == "kill" then
				room.done[lid] = true
				room.stats.gone = room.stats.gone + 1
			end
			return
		end
		if unit then bind(room, unit, lid) end
	end
	-- A mud man's eye hatches where his throw lands, a frame or two apart on each
	-- screen. A hit in that very moment used to be lost to everyone else.
	if not unit and not replay and not msg.sk and not msg.w and type(msg.n) == "string" and EnemyData[msg.n]
		and not encounterDone(room) then
		room.unborn = room.unborn or {}
		if #room.unborn < 60 then
			room.unborn[#room.unborn + 1] = { from = from, msg = msg, t = now() }
			return
		end
	end
	if msg.e == "dmg" then
		if unit then
			applyRemoteDamage(room, unit, msg)
		elseif not replay then
			ignore(room, why == "early" and "not spawned here yet" or ("no unpaired " .. tostring(msg.n) .. " alive here"), msg, from)
		end
		return
	end
	room.done[lid] = true
	if unit then
		remoteKill(room, unit)
	elseif msg.w and msg.sk and not encounterDone(room) then
		-- not spawned here yet: the next one of its kind dies when it spawns
		room.credits[#room.credits + 1] = {
			l = lid, n = msg.n, x = tonumber(msg.x), y = tonumber(msg.y), t = now(), from = from, sk = msg.sk,
		}
	elseif not replay then
		if type(msg.sk) == "string" then room.done[msg.sk] = true end -- (it isn't made late any more: P.hatched)
		ignore(room, "no " .. tostring(msg.n) .. " here", msg, from)
	end
end

-- Hits on enemies that weren't there yet, in the order they came. A pair takes
-- all that wait for it; what finds nobody in time is dropped, as before.
Sync.UNBORN_WAIT = 0.6
function Sync.tickUnborn()
	local room = Sync.room
	local list = room.unborn
	if not list or #list == 0 or not inRun() then return end
	room.unborn = {}
	for _, h in ipairs(list) do
		local lid = h.msg.l
		if not room.done[lid] then
			local unit = room.byLid[lid] or (pickPartner(room, h.msg))
			if unit or now() - h.t > Sync.UNBORN_WAIT then
				if not unit then ignore(room, "no " .. tostring(h.msg.n) .. " here in time", h.msg, h.from) end
				applyEnemyMsg(h.from, h.msg, true)
			else
				room.unborn[#room.unborn + 1] = h
			end
		end
	end
end

-- A delayed kill belongs only to the original spawn, never to a replacement.
local function processCredits()
	local room = Sync.room
	if #room.credits == 0 or not inRun() then return end
	if encounterDone(room) then
		room.stats.dropped = room.stats.dropped + #room.credits
		room.credits = {}
		return
	end
	local t = now()
	local i = 1
	while i <= #room.credits do
		local c = room.credits[i]
		local unit = c.sk and room.byKey[c.sk]
        if t-c.t>Sync.SPAWN_WAIT or (unit and unit.Name~=c.n) then
            table.remove(room.credits,i)
            room.stats.dropped=room.stats.dropped+1
            mismatch(room,c.sk)
        elseif unit and not alive(unit) then
            table.remove(room.credits,i)
            room.stats.gone=room.stats.gone+1
        elseif unit then
            table.remove(room.credits,i)
            bind(room,unit,c.l)
            room.stats.waited=room.stats.waited+1
            remoteKill(room, unit)
		else
			i = i + 1
		end
	end
end

-- ---------------------------------------------------------------- room won
--
-- A room is won when its encounter is over, or when its spawns are done and
-- every enemy it had to kill is dead (what CheckForAllEnemiesDead waits for).
-- The first world to win a room tells the others. One still fighting gives
-- kills on their way a moment, then stops spawning (CheckCancelSpawns,
-- ForceEnd: EncounterLogic.lua:620-711) and removes its last enemies the way
-- the game's own sweep does (DestroyRequiredKills, RoomLogic.lua:5216). One
-- that gets there later skips the fight (HandleEnemySpawns' SpawnsSkipped).

local function requiredLeft()
	local n = 0
	if type(RequiredKillEnemies) == "table" then
		for _, u in pairs(RequiredKillEnemies) do
			if type(u) == "table" and not u.IsDead then n = n + 1 end
		end
	end
	return n
end

local function rememberWon(rk, from, en)
	if Sync.won[rk] then return false end
	local t = now()
	for k, w in pairs(Sync.won) do
		if t - w.t > 1800 then Sync.won[k] = nil end
	end
	Sync.won[rk] = { t = t, from = from, en = en }
	local keys = Sync.route.wonKeys
	keys[#keys + 1] = rk
	if #keys > 8 then table.remove(keys, 1) end
	return true
end

-- Fights a win elsewhere may end here: ordinary combat. Boss and miniboss
-- fights run scripted phases and events (StartEncounter, RoomLogic.lua:1923),
-- and a challenge fight belongs to whoever started it, so those always play
-- out in every world; a remote kill still leaves a boss low for the next hit.
local function bossIn(spawns)
	if type(spawns) ~= "table" or type(EnemyData) ~= "table" then return false end
	for k, e in pairs(spawns) do
		local name = type(e) == "table" and (e.Name or (type(k) == "string" and k)) or nil
		local data = name and EnemyData[name]
		if type(data) == "table" and data.IsBoss then return true end
	end
	return false
end

local function forceable(enc, cur)
	-- a room of several fights is over with its last one
	if cur and cur.MultipleEncountersData and not (type(enc) == "table" and enc.LastEncounter) then return false end
	if type(enc) ~= "table" or (cur and enc == cur.ChallengeEncounter) then return false end
	-- A room of reward cages is quiet until a cage is opened. A friend who was
	-- in first counted that as the room won, and the fight just starting around
	-- a cage was swept away in the others' games, waves ahead of that friend's.
	if cur and type(cur.CageRewards) == "table" and next(cur.CageRewards) ~= nil then return false end
	local kind = enc.EncounterType
	if kind == nil then
		local data = EncounterData and EncounterData[enc.Name]
		kind = type(data) == "table" and data.EncounterType or nil
	end
	if kind == "Boss" or kind == "Miniboss" or kind == "NonCombat" then return false end
	if tostring(enc.Name or ""):find("^Boss") or bossIn(enc.Spawns) then return false end
	for _, wave in ipairs(type(enc.SpawnWaves) == "table" and enc.SpawnWaves or {}) do
		if type(wave) == "table" and bossIn(wave.Spawns) then return false end
	end
	return true
end
Sync.forceable = forceable

-- The win another player sent for this room's fight enc, if any.
local function wonElsewhere(room, enc)
	local w = room.key and Sync.won[room.key]
	if not w or w.from == me() then return nil end
	-- a win names its fight: another one in the same room (a challenge) isn't it
	if w.en and type(enc) == "table" and w.en ~= tostring(enc.Name) then return nil end
	return w
end

function Sync.checkRoomWon()
	if not online() or not Sync.route.runId or not inRun() then return end
	local room = Sync.room
	local cur = CurrentRun.CurrentRoom
	if not room.key or room.wonSent or not cur or room.ref ~= cur then return end
	local enc = cur.Encounter
	if type(enc) ~= "table" or (CurrentRun.Hero and CurrentRun.Hero.IsDead) or not forceable(enc, cur) then return end
	local done = enc.Completed == true
	if not done and enc.InProgress == true and enc.SpawnsComplete == true and requiredLeft() == 0 then
		-- seen twice, half a second apart: the last spawn may still be setting up
		local t = now()
		room.wonSeen = room.wonSeen or t
		done = t - room.wonSeen >= 0.5
	elseif not done then
		room.wonSeen = nil
	end
	if not done then return end
	room.wonSent = true
	if rememberWon(room.key, me(), tostring(enc.Name)) then
		send({ e = "won", rk = room.key, en = tostring(enc.Name) })
	end
end

-- Takes out this room's last enemies the way the game's own sweep does
-- (DestroyRequiredKills, RoomLogic.lua:5205). Returns how many went, and how
-- many bosses were left low instead.
local function clearRequired(room)
	local list = {}
	if type(RequiredKillEnemies) == "table" then
		for _, u in pairs(RequiredKillEnemies) do list[#list + 1] = u end
	end
	local killed, bosses = 0, 0
	for _, u in ipairs(list) do
		if type(u) == "table" and not u.IsDead and not u.MPRemoteKill and u.Name~="Charybdis" then
			if u.IsBoss then
				-- bosses run scripted phases: left low for the next hit, as with remote kills
				bosses = bosses + 1
				local floor = remoteFloor(u)
				if type(u.Health) == "number" and u.Health > floor then
					u.Health = floor
					pcall(CreateHealthBar, u)
					Sync.refreshGroup(u)
				end
			else
				killed = killed + 1
				u.MPRemoteKill = true
				if u.MPLid then room.done[u.MPLid] = true end
				thread(killWhenReady, u, room, { BlockRespawns = true, SkipDeathWeapons = true })
			end
		end
	end
	return killed, bosses
end

function Sync.forceWin(room, enc, from)
	enc.CancelSpawns = true -- GetRemainingSpawns is 0 from now on (RoomLogic.lua:3143)
	enc.ForceEnd = true     -- and no further waves (EncounterLogic.lua:701, :709)
	if type(SetThreadWait) == "function" and enc.SpawnThreadName then
		pcall(SetThreadWait, enc.SpawnThreadName, 0.05)
	end
	-- the fight waits for the eagle's first dive, which may never come now
	if type(notifyExistingWaiters) == "function" then notifyExistingWaiters("EagleEntranceAttackEnded") end
	if enc.SpawnsSkipped then return end
	local killed, bosses = clearRequired(room)
	room.stats.cleared = killed
	logLine(("%s won %s first: its spawns stopped here and its last %d enem%s went"):format(
		playerName(from), tostring(room.ref and room.ref.Name), killed, killed == 1 and "y" or "ies"))
	if bosses > 0 then
		notify(playerName(from) .. " won this fight. One more hit finishes it")
	else
		notify(playerName(from) .. " cleared this room")
	end
end

-- Chronos' Asphodel rift (RoomDataAnomaly.lua): a room ExitToAnomalyPresentation
-- drags the party into, left through a door that uses itself.
local function riftRoom(room)
	if type(room) ~= "table" then return false end
	if room.ExitFunctionName == "AnomalyExitPresentation" then return true end
	local set = type(RoomSetData) == "table" and RoomSetData.Anomaly or nil
	return type(set) == "table" and room.Name ~= "BaseAnomaly" and set[room.Name] ~= nil
end
Sync.riftRoom = riftRoom

-- The rift's fight hasn't begun: its first event waits for its switch
-- (HandleManualCapturePointStart, EncounterLogic.lua:2533-2541), and using the
-- switch gives the fight its capture point (StartCapturePointEncounter, :2543-2552).
local function riftWaiting(enc)
	return type(enc) == "table" and not enc.Completed and enc.CapturePointId == nil and not enc.MPRiftSkipped
end

local function removeRiftDoor()
	local r = Sync.riftDoor
	Sync.riftDoor = nil
	if r and r.id then
		pcall(UseableOff, { Id = r.id })
		pcall(Destroy, { Id = r.id })
	end
end
Sync.removeRiftDoor = removeRiftDoor

-- Skips the rift's fight in this world before it begins (from: whose choice),
-- the way a skipped encounter goes (EncounterLogic.lua:464-477). Its other
-- events still run, so it ends and the exits unlock as after a fight: the
-- rift's door then takes the player back. Returns false once the fight began.
function Sync.skipRift(from)
	if not inRun() then return false end
	local cur = CurrentRun.CurrentRoom
	local enc = cur and cur.Encounter
	if not riftRoom(cur) or not riftWaiting(enc) then return false end
	enc.MPRiftSkipped = true
	enc.SpawnsSkipped = true
	enc.MultiEncounterSpawnSkip = true -- no "encounter skipped" presentation (EncounterLogic.lua:465)
	enc.EndedEarly = true -- EndCapturePointChallengeEncounter has nothing to mark (:2151)
	enc.CapturePointProgress = enc.CapturePointProgress or 100
	removeRiftDoor()
	if type(GetIdsByType) == "function" then
		for _, id in ipairs(GetIdsByType({ Name = "CapturePointSwitch" }) or {}) do
			pcall(UseableOff, { Id = id })
			pcall(Destroy, { Id = id })
		end
	end
	-- the switch's wait, if it has begun (see the HandleManualCapturePointStart hook otherwise)
	if type(notifyExistingWaiters) == "function" then notifyExistingWaiters("StartCapturePoint") end
	if type(MarkObjectiveComplete) == "function" then pcall(thread, MarkObjectiveComplete, "AnomalyStart") end
	if from == me() then
		logLine("Skipped Asphodel (" .. tostring(cur.Name) .. ")")
		notify("Skipping Asphodel")
	else
		logLine(playerName(from) .. " is done with Asphodel, so it's skipped here (" .. tostring(cur.Name) .. ")")
		notify(playerName(from) .. " skipped Asphodel")
	end
	return true
end

-- In the rift before its fight begins: a door beside the player that skips it,
-- for the whole party (the others skip it when this world's win reaches them,
-- see Sync.processWon). It looks like the rift's own switch.
function Sync.offerRiftSkip(room)
	if cfg().SkipAsphodelDoor == false or not inRun() then return end
	if CurrentRun.CurrentRoom ~= room or not riftRoom(room) or not riftWaiting(room.Encounter) then return end
	if Sync.riftDoor and Sync.riftDoor.room == room then return end
	local hero = CurrentRun.Hero
	if not hero or not hero.ObjectId then return end
	local id = SpawnObstacle({ Name = "CapturePointSwitch", Group = "Standing", DestinationId = hero.ObjectId, OffsetX = 220, OffsetY = 80 })
	if not id then return end
	local door = { ObjectId = id, Name = "OnlineCoopSkipRift", UseText = "UseLeaveRoom", OnUsedFunctionName = "OnlineCoop_SkipRift" }
	Sync.riftDoor = { id = id, room = room, door = door }
	-- what using it runs (OnUsed, InteractLogic.lua:303-343)
	AttachLua({ Id = id, Table = door })
	pcall(UseableOn, { Id = id })
	pcall(CreateTextBox, {
		Id = id, Text = MP_Texts and MP_Texts.t("Skip Asphodel") or "Skip Asphodel", OffsetX = 0, OffsetY = -150, FontSize = 18,
		Color = { 1, 1, 1, 1 }, Font = MP_Texts and MP_Texts.font() or "P22UndergroundSCMedium", Justification = "Center",
		ShadowColor = { 0, 0, 0, 1 }, ShadowOffset = { 0, 2 }, ShadowBlur = 0,
		OutlineThickness = 2, OutlineColor = { 0, 0, 0, 1 },
	})
	logLine("Asphodel: a door to skip it is beside you")
	notify("Not up for Asphodel? Use the rift beside you to skip it")
end

-- Using that door.
function Sync.useRiftDoor(usee)
	if Sync.skipRift(me()) then return end
	removeRiftDoor()
	notify("Asphodel's fight has begun here, so it can't be skipped now")
end

-- A room someone else won, while this world is still fighting it.
function Sync.processWon()
	local room = Sync.room
	if not room.key or room.forced or cfg().ShareEnemyDamage == false or not Sync.route.runId or not inRun() then return end
	local cur = CurrentRun.CurrentRoom
	local enc = cur and cur.Encounter
	if cur ~= room.ref or type(enc) ~= "table" then return end
	local w = wonElsewhere(room, enc)
	if not w or not forceable(enc, cur) then return end
	if enc.Completed then
		room.forced = true
		return
	end
	-- Asphodel's rift, its switch not used here yet: it would wait for it for
	-- good, so it's skipped
	if riftRoom(cur) and riftWaiting(enc) then
		room.forced = true
		Sync.skipRift(w.from)
		return
	end
	-- not started yet: HandleEnemySpawns skips it (Sync.skipWonFight)
	if enc.InProgress ~= true or now() - w.t < Sync.WON_GRACE then return end
	room.forced = true
	Sync.forceWin(room, enc, w.from)
end

-- Called before a room's spawns start: true when someone already won it.
function Sync.skipWonFight(encounter)
	if not online() or not Sync.route.runId or not inRun() or cfg().ShareEnemyDamage == false then return false end
	local cur = CurrentRun.CurrentRoom
	if type(encounter) ~= "table" or not cur or encounter ~= cur.Encounter or encounter.SpawnsSkipped then return false end
	local room = ensureRoom()
	local w = wonElsewhere(room, encounter)
	if not w or not forceable(encounter, cur) then return false end
	encounter.SpawnsSkipped = true
	encounter.MultiEncounterSpawnSkip = true -- no "encounter skipped" presentation (EncounterLogic.lua:465)
	room.forced, room.wonSent = true, true
	-- enemies placed before the fight starts (PreSpawnEnemies) go too
	local killed = clearRequired(room)
	logLine(playerName(w.from) .. " already won " .. tostring(cur.Name) .. ", so its fight is skipped here"
		.. (killed > 0 and (" (" .. killed .. " waiting enem" .. (killed == 1 and "y" or "ies") .. " went)") or ""))
	notify(playerName(w.from) .. " already cleared this room")
	return true
end

-- Players on their way into this room (depth d): in this run, not fallen, one
-- room behind or loading in, plus, in a run's first room, friends still in the
-- Crossroads. Someone further behind (joined late) isn't waited for.
function Sync.missingFromRoom(d)
	local names = {}
	local t = now()
	local map = currentMap()
	for slot, r in pairs(Sync.remote) do
		if Net.players[slot] and Sync.groupContains(slot,d) and t - (r.t or 0) < 15 then
			if r.ir then
				local dp = r.dp or 0
				if not r.dead and not r.dn and r.fr == runTag() and (dp == d - 1 or (dp == d and (r.m ~= map or r.nr))) then
					names[#names + 1] = playerName(slot)
				end
			elseif d <= 1 then
				names[#names + 1] = playerName(slot)
			end
		end
	end
	table.sort(names)
	return names
end

-- Everyone starts a room at the same moment. Games load at different speeds, and
-- the host, first through the door, used to be fighting while friends still
-- looked at a dark screen. StartRoom sets the room up, then
-- StartRoomPresentation brings the picture in and hands over the controls
-- (RoomLogic.lua:1272-1275): nobody goes on to that before everyone in this run
-- who is on the way has loaded the room too.
Sync.START_WAIT = 15
Sync.SCENE_WAIT = 90

function Sync.settingUpNow()
	return Sync.settingUp ~= nil and now() - Sync.settingUp < Sync.START_WAIT
end

local function stillLoading(d)
	local names, t, map = {}, now(), currentMap()
	local key = roomKeyFor(CurrentRun.CurrentRoom)
	for slot, r in pairs(Sync.remote) do
		-- positions aren't sent before the hero stands in the room: "inRoom" says who is ready
		if Net.players[slot] and Sync.groupContains(slot,d) and not r.dn and Sync.readyIn[slot] ~= key and t - (r.t or 0) < Sync.START_WAIT and r.ir and not r.dead and r.fr == runTag()
			and (r.dp == d - 1 or (r.dp == d and (r.m ~= map or r.nr))) then
			names[#names + 1] = playerName(slot)
		end
	end
	table.sort(names)
	return names
end

Sync.readyIn = {} -- slot -> the last room that player had ready
function Sync.startTogetherBegin(room)
	Sync.settingUp = now()
	if not Net.isActive() or not inRun() or not Sync.route.runId or cfg().WaitForParty == false or room ~= CurrentRun.CurrentRoom then return nil end
	Net.sendEvent({ e = "inRoom", rk = roomKeyFor(room) })
	return { room = room, d = depth(), started = now(), noted = now() }
end

-- One step of that wait: true while someone is still loading.
function Sync.startTogetherStep(w)
	if CurrentRun.CurrentRoom ~= w.room then return false end
	local names, t = stillLoading(w.d), now()
	local limit = Sync.START_WAIT
	for slot, r in pairs(Sync.remote) do
		-- still in a conversation on the way here: that takes as long as they read
		if Net.players[slot] and r.ir and r.dp == w.d - 1 and (r.sn or r.talk) and t - (r.t or 0) < Sync.START_WAIT then limit = Sync.SCENE_WAIT end
	end
	Sync.settingUp = t
	if #names == 0 or t - w.started >= limit then
		logLine(("Room %s starts after %.1fs%s"):format(tostring(w.room.Name), t - w.started,
			#names > 0 and " without " .. table.concat(names, ", ") or ""))
		return false
	end
	if t - w.noted >= 3 then
		w.noted = t
		notify("Waiting for " .. table.concat(names, ", ") .. " to load", "arrive")
	end
	return true
end

-- Before a room's encounter starts spawning (HandleEnemySpawns runs inline in
-- StartRoom's thread) its spawns wait until everyone on the route has walked
-- in. partyWaitBegin returns that wait, or nil when there's none to do.
function Sync.talking()
    return (PlayingTextLines or (Sync.bossIntroGen and Sync.bossIntroGen==Sync.gen) or (Sync.talkGen==Sync.gen and (Sync.talkCount or 0)>0)) and true or false
end

function Sync.otherTalking()
    if not Net.isActive() or not Sync.route.runId or not inRun() then return false end
    for slot,r in pairs(Sync.remote) do
        if r.talk and Net.players[slot] and Sync.groupContains(slot) and r.ir and not r.dead and not r.dn and r.fr==runTag()
            and r.dp==depth() and r.m==currentMap() and now()-(r.t or 0)<15 then return true end
    end
    return false
end

function Sync.waitConversation(u)
    if not u or not u.MPReg or not Sync.route.runId then return true end
    local gen=Sync.gen
    while Net.isActive() and (Sync.talking() or Sync.otherTalking()) do
        if u.IsDead or Sync.gen~=gen or not inRun() or CurrentRun.CurrentRoom.Leaving then return false end
        Sync.showWaitUntil=now()+0.35
        if u.IsBoss then Sync.room.blocked=now()+0.25 end
        wait(0.1)
    end
    return not u.IsDead and gen==Sync.gen
end

function Sync.offerSet(loot)
    local names={}
    for _,o in pairs(loot.UpgradeOptions or {}) do names[#names+1]=tostring(o.ItemName) end
    table.sort(names)
    return table.concat(names,",")
end

function Sync.logOffer(loot)
    local names={}
    for _,o in ipairs(loot.UpgradeOptions or {}) do names[#names+1]=tostring(o.ItemName).."/"..tostring(o.Rarity) end
    logLine("Offered by "..tostring(loot.Name)..": "..table.concat(names,", "))
end

function Sync.offerRoll(base,loot,...)
    if not online() or not Sync.route.runId or cfg().IndependentLoot==false or type(loot)~="table"
        or not CurrentRun or not CurrentRun.CurrentRoom then return base(loot,...) end
    local room=CurrentRun.CurrentRoom
    room.MPOffers=(room.MPOffers or 0)+1
    -- the seats' numbers are stirred: neighbours gave everyone the same three boons
    local what=roomKeyFor(room).."|offer|"..tostring(loot.Name).."|"..room.MPOffers.."|P"
    local function seed(seat,try) return Sync.stir(hashText(what..tostring(seat)..(try>0 and "."..try or ""))) end
    local res
    if loot.GodLoot and not MP_Builds.wanted(loot) and type(me())=="number" then
        -- by chance two could still get the same three: the seats before mine choose
        -- first, played through here, and nobody takes a set that is gone
        local gone={}
        for seat=1,me() do
            if seat==me() or Net.players[seat] then
                for try=0,15 do
                    res=table.pack(Sync.withSeed(seed(seat,try),base,loot,...))
                    local set=Sync.offerSet(loot)
                    if not gone[set] or try==15 then gone[set]=true break end
                end
            end
        end
    else
        res=table.pack(MP_Builds.roll(seed(me(),0),base,loot,...))
    end
    guard("logOffer",Sync.logOffer,loot)
    return table.unpack(res,1,res.n)
end

function Sync.pressure(enc,room)
    if not enc or not room or room.IsBossRoom or room.IsMiniBossRoom or enc.IsBoss or enc.IsMiniBoss
        or enc.EncounterType=="Boss" or enc.EncounterType=="MiniBoss" or enc.EncounterType=="Miniboss" or enc.BlockSpawnMultipliers then return 0 end
    return math.max(0,math.min(3,math.floor(tonumber(enc.MPHost and enc.MPHost.extra) or 0)))
end

function Sync.pressureCount(count,enc,room,info)
    local n=Sync.pressure(enc,room)
    if n==0 or not info or info.InfiniteSpawns or info.RequiredMiniBossShrine~=nil or not count or count<2 then return count end
    return count+math.min(4,math.floor(count*0.15*n+0.5))
end

function Sync.pressureAttack(base,u,...)
    local data=base(u,...)
    local room=CurrentRun and CurrentRun.CurrentRoom
    -- Prometheus calls his eagle. Here it goes by the host's orders, and the call
    -- came in the middle of the dive it was already making: it hung in the air.
    if type(data)=="table" and data.PartnerForceWeaponInterrupt and u and u.IsBoss and not Net.isHost()
        and ActiveEnemies and MP_Combat.follows(ActiveEnemies[u.ComboPartnerId]) then data.PartnerForceWeaponInterrupt=nil end
    if not u or not u.MPWave or u.IsBoss or u.IsMiniBoss or not room or type(data)~="table" then return data end
    local n=Sync.pressure(room.Encounter,room)
    if n>0 then
        for _,k in ipairs({"PostAttackCooldown","PostAttackDuration","PostAttackCooldownMin","PostAttackCooldownMax","PostAttackDurationMin","PostAttackDurationMax"}) do
            if type(data[k])=="number" and data[k]>0 then data[k]=data[k]*(1-0.06*n) end
        end
    end
    return data
end


function Sync.partyWaitBegin(encounter)
	if not Net.isActive() or not inRun() or not Sync.route.runId or cfg().WaitForParty == false then return nil end
	local cur = CurrentRun.CurrentRoom
	if type(encounter) ~= "table" or not cur or encounter ~= cur.Encounter or encounter.SpawnsSkipped then return nil end
	local room = ensureRoom()
	if room.arrivalWaited then return nil end
	room.arrivalWaited = true
	local d = depth()
	return { room = cur, encounter = encounter, d = d, started = now(), lastNote = 0,
		limit = d <= 1 and Sync.ARRIVE_WAIT_FIRST or Sync.ARRIVE_WAIT }
end

-- One step of that wait: "go", "wait", or "abort" when the room was left meanwhile.
function Sync.partyWaitStep(w)
	if CurrentRun.CurrentRoom ~= w.room or w.encounter.Completed or (CurrentRun.Hero and CurrentRun.Hero.IsDead) then
		return "abort"
	end
	if Sync.open() or now()-w.started>4 then w.room.MPReadyFight=true end
	if Sync.talking() or Sync.otherTalking() then
        Sync.showWaitUntil=now()+0.4
        return "wait"
    end
    -- Give slower entrances time to reach their own conversation.
    if now()-w.started<w.limit then
        for slot,r in pairs(Sync.remote) do
            if Net.players[slot] and r.ir and not r.dead and not r.dn and r.fr==runTag()
                and r.dp==w.d and r.m==currentMap() and not r.fightReady and now()-(r.t or 0)<15 then
                    if now()-w.started>1 then Sync.showWaitUntil=now()+0.4 end
                    return "wait"
                end
        end
    end
    local missing = Sync.missingFromRoom(w.d)
	if #missing == 0 and (w.room.MPReadyFight or now()-w.started>=w.limit) then return "go" end
	if #missing == 0 then return "wait" end
	local t = now()
	if t - w.started >= w.limit then
		logLine(("Started the room without %s after %ds"):format(table.concat(missing, ", "), w.limit))
		return "go"
	end
	if t - w.lastNote >= 4 then
		w.lastNote = t
		notify("Waiting for " .. table.concat(missing, ", ") .. " to arrive", "arrive")
	end
	return "wait"
end

-- ---------------------------------------------------------- route following

local function newRoute(runId)
	Sync.route = { runId = runId, start = nil, exits = {}, seeds = {}, encs = {}, doors = {}, doorsDone = {}, flips = {},
		sentClear = {}, wonKeys = {} }
	Sync.mates = {}
    Sync.indPlans, Sync.indRounds, Sync.indPick = {}, {}, nil
end

-- Client: what the host announces for run runId, starting with its first room.
local function newHostRoute(runId, start)
	Sync.hostRoute = { runId = runId, start = start, exits = {}, seeds = {}, encs = {}, doors = {}, doorsDone = {}, flips = {} }
	return Sync.hostRoute
end

local function exitFor(d)
	local hr = Sync.hostRoute
	if Sync.route.runId and hr.runId == Sync.route.runId then return hr.exits[d] end
	return nil
end
Sync.exitFor = exitFor

-- The host's encounter for the room behind its door at depth d.
local function encFor(d)
	local hr = Sync.hostRoute
	if Sync.route.runId and hr.runId == Sync.route.runId and hr.encs then return hr.encs[d] end
	return nil
end

-- Client: the room behind the host's door at depth d (room, about to load) is
-- mirrored the way the host's is. LeaveRoom flips a map at random, or by
-- which side the door was on (RoomLogic.lua:4362-4370), so a friend's could
-- come out mirrored, with ghosts walking through walls.
local function followFlip(d, room)
	local hr = Sync.hostRoute
	if type(room) ~= "table" or not Sync.route.runId or hr.runId ~= Sync.route.runId or type(hr.flips) ~= "table" then return end
	local fp = hr.flips[d]
	local ex = exitFor(d)
	if type(fp) ~= "boolean" or type(ex) ~= "table" or ex.room ~= room.Name then return end
	if room.Flipped ~= fp then
		if room.Flipped ~= nil then
			logLine("Room " .. tostring(room.Name) .. (fp and " mirrored" or " not mirrored") .. ", like " .. playerName(1) .. "'s")
		end
		room.Flipped = fp
	end
end

-- Client: a Trial of the Gods behind the host's door (room, depth d) brings
-- its fight with it (SetupRoomReward, RewardLogic.lua:259-273), so LeaveRoom
-- doesn't choose one. It gets the host's waves, keeping its two gods.
local function hostTrialFight(room, d)
	local spec = encFor(d)
	local was = room.Encounter
	if type(spec) ~= "table" or spec.rn ~= room.Name or spec.en ~= was.Name then return end
	local enc = guard("hostEncounter", Sync.hostEncounter, spec, room, d + 1)
	if not enc then return end
	enc.LootAName, enc.LootBName = was.LootAName, was.LootBName
	room.Encounter = enc
	logLine("Room " .. tostring(room.Name) .. ": " .. playerName(1) .. "'s encounter " .. describeEncounter(enc))
end

local lastNeed = 0
local function requestRoute()
	local t = now()
	if t - lastNeed < 2 then return end
	lastNeed = t
	Net.sendEvent({ e = "need" })
end

-- Host: send the current run's start, exits and seeds again, for a friend who
-- joined after the run started or missed them. Asking for it ("need") is
-- limited to once a second; force, for a friend who just joined, isn't.
local lastResend = 0
function Sync.resendRoute(force)
	local r = Sync.route
	if not Net.isHost() or not r.runId or not r.start or not inRun() then return end
	local t = now()
	if not force and t - lastResend < 1 then return end
	lastResend = t
	local s = copyMsg(r.start)
	s.again = true
	Net.sendEvent(s)
	for d,round in pairs(Sync.indRounds or {}) do
        if d>=depth()-1 then for _,plan in ipairs(round.plans or {}) do Net.sendEvent(copyMsg(plan)) end end
    end
	local ds = {}
	for d in pairs(r.exits) do ds[#ds + 1] = d end
	table.sort(ds)
	for _, d in ipairs(ds) do
		Net.sendEvent(copyMsg(r.exits[d]))
		if r.encs[d] then Net.sendEvent(copyMsg(r.encs[d])) end
        for _, spec in ipairs(r.cages and r.cages[d] or {}) do Net.sendEvent(copyMsg(spec)) end
	end
	for d, seed in pairs(r.seeds) do
		local m = { e = "seed", run = r.runId, fd = d, s = seed }
		if type(r.flips[d]) == "boolean" then m.fp = r.flips[d] end
		Net.sendEvent(m)
	end
	if Sync.lastExtras then Net.sendEvent(copyMsg(Sync.lastExtras)) end
	if MP_Contract then MP_Contract.resend() end
	-- the doors of the room the host is in, and of the one before for a friend still there
	local here, dds = depth(), {}
	for d in pairs(r.doors) do
		if d >= here - 1 then dds[#dds + 1] = d end
	end
	table.sort(dds)
	for _, d in ipairs(dds) do
		local ids = {}
		for id in pairs(r.doors[d]) do ids[#ids + 1] = id end
		table.sort(ids)
		for _, id in ipairs(ids) do
			local m = copyMsg(r.doors[d][id])
			m.b = true
			Net.sendEvent(m)
		end
		if r.doorsDone[d] then Net.sendEvent(copyMsg(r.doorsDone[d])) end
	end
	for d, list in pairs(type(r.wheels) == "table" and r.wheels or {}) do
		if d >= here - 1 then
			for _, m in pairs(list) do Net.sendEvent(copyMsg(m)) end
		end
	end
	-- rooms already won, for a friend who missed it while reconnecting
	for _, rk in ipairs(r.wonKeys) do
		local w = Sync.won[rk]
		if w then Net.sendEvent({ e = "won", rk = rk, en = w.en }) end
	end
end

-- Returns a message when the door must stay shut, nil to let the player through.
-- peek: only asks, without counting toward the host's "use the door 3x".
local blockedTries = { t = 0, n = 0 }
function Sync.doorBlockReason(peek)
	if not online() or not inRun() or Sync.independentHere() then return nil end
	local d = depth()
	if Net.isHost() then
		if cfg().WaitForParty == false or not Sync.route.runId then return nil end
		local waiting, dropped, choosing, present = {}, {}, 0, 0
		local t = now()
		for slot, r in pairs(Sync.remote) do
			-- a friend two or more rooms behind (joined late) catches up on their own
			if Net.players[slot] and r.ir and not r.dead and r.fr == runTag() and t - (r.t or 0) < Sync.DOOR_WAIT_HEARD
				and (r.dp or 0) >= d - 1 then
				local c = Sync.cleared[slot]
				local cleared = c and c[clearKey(d)]
				if not r.dn and (not cleared or r.bz) then
					waiting[#waiting + 1] = playerName(slot)
					if cleared then choosing = choosing + 1 end
					if not r.p then present = present + 1 end
				end
			end
		end
		for slot, l in pairs(Sync.lost) do
			-- back in its slot, or gone for good (someone new may have the slot by now)
			local p = Net.players[slot]
			if (p and p.name == l.name) or t - l.t >= Sync.LOST_WAIT then
				Sync.lost[slot] = nil
			elseif l.run == runTag() and (l.dp or 0) >= d - 1 then
				dropped[#dropped + 1] = tostring(l.name)
			end
		end
		for _, name in ipairs(Sync.joiningNames(d)) do dropped[#dropped + 1] = name .. " (joining)" end
		if #waiting == 0 and #dropped == 0 then blockedTries.since = nil return nil end
		local what = choosing == #waiting and " to choose their reward" or " to clear the room"
		if peek then
			if #dropped > 0 then return "Waiting for " .. table.concat(dropped, ", ") .. " to get here" end
			return "Waiting for " .. table.concat(waiting, ", ") .. what
		end
		-- Everyone gets to take their reward: nobody who is there and playing can
		-- be left behind, unless they have kept the others waiting for long.
		if blockedTries.room ~= CurrentRun.CurrentRoom then blockedTries.room, blockedTries.since = CurrentRun.CurrentRoom, nil end
		blockedTries.since = blockedTries.since or t
		if present > 0 and t - blockedTries.since < Sync.FORCE_AFTER then
			return "Waiting for " .. table.concat(waiting, ", ") .. what
		end
		-- Only the host can force a door. Everyone follows the host, so nobody is left on another route.
		if t - blockedTries.t > 8 then blockedTries.n = 0 end
		blockedTries.t = t
		blockedTries.n = blockedTries.n + 1
		if blockedTries.n >= 3 then
			blockedTries.n = 0
			for _, name in ipairs(dropped) do waiting[#waiting + 1] = name end
			notify("Going ahead without " .. table.concat(waiting, ", "))
			return nil
		end
		if #dropped > 0 then
			return "Waiting for " .. table.concat(dropped, ", ") .. " to get here (use the door 3x to go anyway)"
		end
		return "Waiting for " .. table.concat(waiting, ", ") .. what .. " (use the door 3x to go anyway)"
	end
	if cfg().FollowHostRoute == false or not Sync.route.runId then return nil end
	local ex = exitFor(d)
	if ex then
		-- the host's encounter for that room follows its door by about a second
		local cages = Sync.hostRoute.cages and Sync.hostRoute.cages[d] or {}
        local missing = (ex.multi and not Sync.planComplete(cages,ex.room,cages[1] and cages[1].total,true))
            or (ex.ef and not encFor(d)) or (ex.nc and not Sync.planComplete(cages,ex.room,ex.nc,false))
        if missing and not ex.tg and now() - (ex.at or 0) < Sync.ENC_WAIT then
			return "Waiting for " .. playerName(1) .. "'s next room"
		end
		return nil
	end
	if Net.isReconnecting() then return "Reconnecting to " .. playerName(1) .. "..." end
	-- No forcing here: a friend who mashed the door used to drop off the route.
	-- Only the host leaving the run (or falling) frees the door.
	local h = Sync.remote[1]
	local lost = h and h.ir and h.fr == runTag() and (h.dp or 0) > d + 1
	if (h and not hostOnRun(Sync.route.runId)) or lost then
		Sync.route.runId = nil
		-- when the whole party fell there is no route left to be on
		if not (CurrentRun.Hero and CurrentRun.Hero.IsDead or MP_Party.finishing) then
			notify(playerName(1) .. " isn't on this run any more, so you're on your own route now")
		end
		return nil
	end
	return "Waiting for " .. playerName(1) .. " to choose a door"
end

-- A door that uses itself as it unlocks, once (AttemptUseAutoExitDoor,
-- RoomLogic.lua:742-747, run from DoUnlockRoomExits at :4007-4009): Chronos'
-- rift out of Asphodel (AnomalyAutoExitDoor, ObstacleData.lua:257-263).
function Sync.isAutoDoor(door)
	return type(door) == "table" and (door.OnUnlockThreadedFunctionName == "AttemptUseAutoExitDoor"
		or door.Name == "AnomalyAutoExitDoor")
end

-- An auto door that was kept shut keeps trying while this is true: still in
-- the room it was tried in, on a run, not yet used.
function Sync.autoDoorWaiting(door, room)
	return online() and inRun() and CurrentRun.CurrentRoom == room and not door.InUse
end

-- Client: the Crossroads exit stays shut until the host has headed out, so a
-- friend can't start a run of their own by accident.
function Sync.escapeBlockReason()
	if not online() or Net.isHost() or cfg().FollowHostRoute == false then return nil end
	if Net.isReconnecting() then return "Reconnecting to " .. playerName(1) .. "..." end
	local h = Sync.remote[1]
	if not h then return nil end -- can't see the host yet: start alone
	local hr = Sync.hostRoute
	if MP_Vows and hr.start and hostOnRun(hr.runId) then
		local reason = MP_Vows.block(hr.start)
		if reason then return reason end
	end
	if h.ir and not h.dead and h.fr == tostring(hr.runId) and ((h.dp or 0) > 1 or (hr.start and hr.start.mid)) then
		-- under way already: straight into the host's room, once it's won
		if Sync.freshBring() then return nil end
		return playerName(1) .. " is in a fight. The way opens when that room is cleared"
	end
	if hr.start and hostOnRun(hr.runId) then return nil end
	if h.ir and not h.dead and h.fr ~= "" and h.fr ~= "solo" then
		-- the host is in a run this world never heard about
		requestRoute()
		return "Getting " .. playerName(1) .. "'s route, try again in a moment"
	end
	if h.ir and h.fr == "solo" and not h.dead then
		return playerName(1) .. " is in a fight. The way opens when that room is cleared"
	end
	return "Wait for " .. playerName(1) .. " to start the run first"
end

local leaving = { t = 0, d = nil }

-- Host: tell the party the encounter generated for the room behind its door
-- at depth d. Its spawns use the shared seeds from here on.
function Sync.sendEncounter(d, room, enc)
	if not Net.isActive() or not Net.isHost() or not Sync.route.runId or type(enc) ~= "table" or type(room) ~= "table" then return end
	local spec = encounterSpec(enc)
	spec.e, spec.run, spec.fd, spec.rn = "enc", Sync.route.runId, d, room.Name
	-- mirrored or not (LeaveRoom decides just before it chooses the encounter, RoomLogic.lua:4362-4380)
	if type(room.Flipped) == "boolean" then
		spec.fp = room.Flipped
		Sync.route.flips[d] = room.Flipped
	end
	-- counts use what was sent, here as everywhere (see Sync.withHostInputs)
	enc.MPHost = { key = encKey(Sync.route.runId, d + 1, room.Name, enc.Name), cr = spec.cr, sm = spec.sm, extra=spec.extra,roster=spec.roster,scale=spec.scale }
	Sync.route.encs[d] = spec
	Net.sendEvent(copyMsg(spec))
	logLine("Next room " .. tostring(room.Name) .. ": " .. describeEncounter(enc))
end

-- Rooms whose encounter LeaveRoom chooses (RoomLogic.lua:4376-4383)
local function choosesEncounter(room)
	return room.Encounters == nil and room.MultipleEncountersData == nil
end

-- Leaving a SkipLoadNextMap room, LeaveRoom returns before it chooses one (RoomLogic.lua:4356)
local function skipsLoad(currentRun)
	local cur = type(currentRun) == "table" and currentRun.CurrentRoom or nil
	return type(cur) == "table" and cur.SkipLoadNextMap and true or false
end

-- A fight already won stays won: a door back to a room (RoomLogic.lua:826-860)
-- leads to it as it was left.
local function wonFight(room)
	return type(room.Encounter) == "table" and room.Encounter.Completed and true or false
end

-- Ephyra tracks closed doors by physical ID across visits. Swapping only
-- the destination in LeaveRoom can consume the return door on a side trip.
function Sync.ephyraExit(door)
    local here = CurrentRun and CurrentRun.CurrentRoom
    if not here or not here.Name or not here.Name:match("^N_") or not following() then return door end
    local d = depth()
    local spec = exitFor(d)
    local twin = spec and doorFor(spec,d)
    if twin and twin.ReadyToUse and not twin.InUse and twin.Room and twin.Name == spec.dn then
        return twin
    end
    return door
end

-- Client: through door goes the host's room (spec, its exit at depth d): the
-- room behind this world's twin of the host's door when that has it (see
-- matchDoor), else this door's own room when it's the same, else one built
-- like the host's.
local function followExit(currentRun, door, spec, d)
	local here = type(currentRun) == "table" and currentRun.CurrentRoom or nil
	local cur = door.Room
	local key = specKey(spec)
	if (door.ReturnToPreviousRoom or door.ReturnToPreviousRoomName) and type(cur) == "table" and cur.Name == spec.room then
		-- the same room to go back to
	elseif door.MPDoorKey == key and type(cur) == "table" then
		-- the host's room is behind it already
	else
		local twin = doorFor(spec, d)
		if type(twin) == "table" and twin ~= door and twin.MPDoorKey == key and type(twin.Room) == "table" then
			door.Room = twin.Room
			if type(here) == "table" then recordDoorRoom(here, door, twin.Room) end
			logLine("Took the room behind the door " .. playerName(1) .. " took: " .. specText(spec))
		elseif sameRoom(cur, spec) then
			-- this world's own room behind the door: the host's rolls and cages
			applyFlags(cur, spec.fl)
			guard("giveCages", Sync.giveCages, cur, spec, here)
		else
			local room = buildRoom(spec, d + 1, type(here) == "table" and here.NextRoomOverrides or nil, { old = cur })
			if room then
				door.Room = room
				if type(here) == "table" then recordDoorRoom(here, door, room) end
			else
				logLine("could not build host room " .. tostring(spec.room) .. "; using your own door")
			end
		end
	end
	cur = door.Room
	if type(cur) ~= "table" then return end
	if spec.ef and cur.Encounter ~= nil and not wonFight(cur) and choosesEncounter(cur) then
		if isTrial(cur) then
			hostTrialFight(cur, d)
		else
			-- let LeaveRoom choose it, which gives it the host's
			cur.Encounter = nil
		end
	end
	followFlip(d, cur)
	if spec.ef and not spec.tg and not encFor(d) then
		logLine(playerName(1) .. "'s encounter for " .. tostring(spec.room) .. " didn't arrive; this room rolls its own")
	end
end

function Sync.onLeaveRoom(currentRun, door)
	if not online() or not inRun() then return end
	local d = depth()
	leaving.t, leaving.d = now(), d
	flushDamage(true)
    local plan = Sync.groupPlan(d+1)
    if plan and not plan.special and plan.room == (door and door.Room and door.Room.Name) then
        if Sync.roomLeader(d+1) == me() and door.Room.Encounter then Sync.sendIndependentEncounter(plan,d,door.Room,door.Room.Encounter) end
        return
    end
	if Net.isHost() and Sync.route.runId and Sync.route.exits[d] and Sync.route.exits[d].at0 and now() - Sync.route.exits[d].at0 < 30 then
		-- announced as the door was used (Sync.announceExit), or a second door
		-- while the first is still taking everyone out: the first counts
		if not (door and Sync.route.exits[d].tg and Sync.route.exits[d].id == door.ObjectId) then logLine("ignored a second door here") end
		return
	end
	if Net.isHost() then
		Sync.sendExit(currentRun, door, d, plan and plan.special and true or nil)
	elseif Sync.route.runId and cfg().FollowHostRoute ~= false and door then
		local spec = exitFor(d)
		if spec then guard("followExit", followExit, currentRun, door, spec, d) end
	end
end

function Sync.sendExit(currentRun, door, d, together)
		if Net.isActive() and Sync.route.runId and door and door.Room then
			local spec = roomSpec(door.Room)
			if spec then
				spec.e = "exit"
				spec.tg = together
                if door.Room.MultipleEncountersData and door.Room.Name:match("^[OP]_") then spec.multi=true end
                if type(door.Room.CageRewards) == "table" then spec.nc = #door.Room.CageRewards end
				spec.run = Sync.route.runId
				spec.fd = d
				-- which door: a friend's twin of it may have this room already (see followExit)
				if door.ObjectId ~= nil then
					spec.id = door.ObjectId
					if type(door.Name) == "string" then spec.dn = door.Name end
					local pos = doorPlace(door.ObjectId)
					if pos then spec.x, spec.y = pos.X, pos.Y end
				end
				-- the encounter follows: chosen in LeaveRoom (see Sync.chooseEncounter), or sent right below
				if choosesEncounter(door.Room) and not skipsLoad(currentRun) and not wonFight(door.Room) then spec.ef = true end
				spec.at0 = now()
				Sync.route.exits[d] = spec
				Net.sendEvent(copyMsg(spec))
				if spec.ef and door.Room.Encounter ~= nil then
					guard("sendEncounter", Sync.sendEncounter, d, door.Room, door.Room.Encounter)
				end
				return true
			end
		end
end

-- Host: the door is about to open. Everyone hears of it now and not only when
-- the host's own way out is over, so all go through at the same moment. Returns
-- how long the host holds back for the word to arrive.
Sync.LEAD_MOST = 0.2
function Sync.announceExit(door)
	if Sync.independentHere() or not Net.isHost() or not Net.isActive() or Net.count() < 2 or not Sync.route.runId or not inRun() or type(door) ~= "table" then return nil end
	local room, d = CurrentRun.CurrentRoom, depth()
	-- the same questions AttemptUseDoor asks (RoomLogic.lua:749-806); a door that
	-- leads back gets its room only then
	if door.InUse or not (door.ReadyToUse or Sync.isAutoDoor(door)) or type(door.Room) ~= "table" or door.EncounterCost ~= nil
		or door.ReturnToPreviousRoom or door.ReturnToPreviousRoomName or room.Leaving
		or not (type(CheckRoomExitsReady) ~= "function" or CheckRoomExitsReady(room) == true)
		or type(CheckSpecialDoorRequirement) == "function" and CheckSpecialDoorRequirement(door) ~= nil then return nil end
	if Sync.route.exits[d] and Sync.route.exits[d].at0 and now() - Sync.route.exits[d].at0 < 30 then return nil end
	if not Sync.sendExit(CurrentRun, door, d, true) then return nil end
	local slowest = 0
	for slot, r in pairs(Sync.remote) do
		local p = Net.players[slot]
		if p and r.ir and r.dp == d then slowest = math.max(slowest, tonumber(p.ping) or 0) end
	end
	return math.min(Sync.LEAD_MOST, slowest / 2000 + 0.02)
end

-- Friend: what the host has to say about the room behind its door comes while
-- this player is on the way out. (Waits: never call it through guard.)
function Sync.awaitPlan(seed)
	local L = Sync.leavingDoor
	local plan = L and Sync.groupPlan(L.d+1)
    if plan and not plan.special then
        if Sync.roomLeader(L.d+1)==me() then return end
        local co, main=coroutine.running()
        if not co or main then return end
        local t=now()
        while Net.isActive() and Sync.roomLeader(L.d+1)~=me() and now()-t < (seed and 8 or Sync.ENC_WAIT) do
            if seed and plan.seed or not seed and plan.encSpec then break end
            wait(0.03)
        end
        if L.door and L.door.Room and plan.flip ~= nil then L.door.Room.Flipped = plan.flip end
        return
    end
    if not L or Net.isHost() or not online() or not Sync.route.runId or cfg().FollowHostRoute == false then return end
	local ex = exitFor(L.d)
	if not ex or not ex.tg then return end
	local co, main = coroutine.running()
	if not co or main then return end
	local from = now()
	while Net.isActive() and now() - from < (seed and 3 or Sync.ENC_WAIT) do
		local missing
		if seed then
			missing = Sync.hostRoute.runId == Sync.route.runId and Sync.hostRoute.seeds[L.d] == nil
		else
			local cages = Sync.hostRoute.cages and Sync.hostRoute.cages[L.d] or {}
			missing = (ex.multi and not Sync.planComplete(cages, ex.room, cages[1] and cages[1].total, true))
				or (ex.ef and not encFor(L.d)) or (ex.nc and not Sync.planComplete(cages, ex.room, ex.nc, false))
		end
		if not missing then break end
		wait(0.03)
	end
end

-- ChooseEncounter (RunLogic.lua:1022) for the room behind the door being
-- used: the host sends what it chose, a client takes the host's. A room with
-- several encounters (MultipleEncountersData) rolls its own in every world.
function Sync.chooseEncounter(base, currentRun, room, args, ...)
	local L = Sync.leavingDoor
    local plan = L and Sync.groupPlan(L.d+1)
    if plan and not plan.special and L.door and L.door.Room==room and args==nil then
        if Sync.roomLeader(L.d+1)~=me() and plan.encSpec then
            local enc=guard("independentEncounter",Sync.hostEncounter,plan.encSpec,room,L.d+1)
            if enc then return enc end
        end
        Sync.encGen=Sync.encGen+1
        local result=table.pack(pcall(base,currentRun,room,args,...))
        Sync.encGen=Sync.encGen-1
        if not result[1] then error(result[2],0) end
        if Sync.roomLeader(L.d+1)==me() and type(result[2])=="table" then Sync.sendIndependentEncounter(plan,L.d,room,result[2]) end
        return table.unpack(result,2,result.n)
    end
	local cage = L and L.door and L.door.Room == room and args and args.LegalEncounters
        and ObstacleData and ObstacleData.FieldsRewardCage
        and args.LegalEncounters == ObstacleData.FieldsRewardCage.LegalEncounters
        and online() and Sync.route.runId and cfg().FollowHostRoute ~= false
    local multi=L and L.multi and L.door.Room==room and args and room.MultipleEncountersData and online() and Sync.route.runId and cfg().FollowHostRoute~=false
    cage=cage or multi
    if cage then
        L.cage = (L.cage or 0) + 1
        local hr = Sync.hostRoute
        local list = hr.runId == Sync.route.runId and hr.cages and hr.cages[L.d]
        local spec = list and list[L.cage]
        if not Net.isHost() and spec and spec.rn == room.Name and (multi or not room.CageRewards or Sync.planComplete(list,room.Name,#room.CageRewards,false)) then
            local enc = guard("hostCage", Sync.hostEncounter, spec, room, L.d + 1)
            if enc then
                enc.MPHost.cage = L.cage
                enc.MPHost.key = enc.MPHost.key .. "|cage" .. L.cage
                return enc
            end
        end
    end
    local mine = L ~= nil and args == nil and type(room) == "table" and L.door ~= nil and room == L.door.Room
		and choosesEncounter(room)
	if mine and not Net.isHost() and online() and Sync.route.runId and cfg().FollowHostRoute ~= false then
		local spec = encFor(L.d)
		if spec and spec.rn == room.Name then
			local enc = guard("hostEncounter", Sync.hostEncounter, spec, room, L.d + 1)
			if enc then
				logLine("Room " .. tostring(room.Name) .. ": " .. playerName(1) .. "'s encounter " .. describeEncounter(enc))
				return enc
			end
			logLine("could not set up " .. playerName(1) .. "'s encounter " .. tostring(spec.en) .. "; this room rolls its own")
		end
	end
	Sync.encGen = Sync.encGen + 1
	local res = table.pack(pcall(base, currentRun, room, args, ...))
	Sync.encGen = Sync.encGen - 1
	if not res[1] then error(res[2], 0) end
	if cage and Net.isHost() and type(res[2]) == "table" then
        local enc = res[2]
        local spec = encounterSpec(enc)
        spec.e, spec.fd, spec.rn, spec.run, spec.ci = "cage", L.d, room.Name, Sync.route.runId, L.cage
        if multi then
            for i,row in ipairs(room.MultipleEncountersData) do if row==args then spec.row=i break end end
        end
        local key = encKey(spec.run, L.d + 1, room.Name, enc.Name) .. "|cage" .. L.cage
        enc.MPHost = {key=key, cage=L.cage, cr=spec.cr, sm=spec.sm, extra=spec.extra,roster=spec.roster,scale=spec.scale}
        local route = Sync.route
        route.cages = route.cages or {}
        route.cages[L.d] = route.cages[L.d] or {}
        route.cages[L.d][L.cage] = spec
        if not multi then Net.sendEvent(copyMsg(spec)) end
    end
    if mine and Net.isHost() then guard("sendEncounter", Sync.sendEncounter, L.d, room, res[2]) end
	return table.unpack(res, 2, res.n)
end

function Sync.afterNextSeed()
	if not online() or not NextSeeds or now() - leaving.t > 30 or not leaving.d then return end
    local plan=Sync.groupPlan(leaving.d+1)
    if plan and not plan.special then
        local room=CurrentRun and CurrentRun.CurrentRoom
        if Sync.roomLeader(leaving.d+1)==me() then
            plan.seed,plan.flip=NextSeeds[1],room and room.Flipped
            Net.sendEvent({e="idseed",run=Sync.route.runId,fd=leaving.d,room=plan.room,s=plan.seed,fp=plan.flip})
        elseif plan.seed then
            NextSeeds[1]=plan.seed
            if room and plan.flip~=nil then room.Flipped=plan.flip end
        end
        return
    end
	if Net.isHost() then
		if Sync.route.runId then
			local msg = { e = "seed", run = Sync.route.runId, fd = leaving.d, s = NextSeeds[1] }
			-- mirrored or not (RoomLogic.lua:4362-4370; the room is the current one by now, :4392)
			local room = CurrentRun and CurrentRun.CurrentRoom
			if type(room) == "table" and type(room.Flipped) == "boolean" then
				msg.fp = room.Flipped
				Sync.route.flips[leaving.d] = room.Flipped
			end
			Sync.route.seeds[leaving.d] = NextSeeds[1]
			Net.sendEvent(msg)
		end
	elseif Sync.route.runId and cfg().FollowHostRoute ~= false then
		local hr = Sync.hostRoute
		local s = hr.runId == Sync.route.runId and hr.seeds[leaving.d]
		if s then
			NextSeeds[1] = s
			Sync.seedWanted = nil
		else
			-- the host's seed may land a moment later, while this map loads
			Sync.seedWanted = { d = leaving.d, room = Sync.room, t = now(), gen = Sync.gen }
		end
		-- the map loads right after this (RoomLogic.lua:4417) and is mirrored by the room's Flipped (:173-174)
		guard("followFlip", followFlip, leaving.d, CurrentRun and CurrentRun.CurrentRoom)
	end
end

function Sync.saltRng(offset, rngId)
	if not online() or (cfg().IndependentLoot == false and not (MP_Trials and MP_Trials.rolling())) then return end
	if Sync.encGen > 0 or (rngId ~= nil and rngId ~= 1) then return end
	local slot = me() or 1
	if slot <= 1 then return end
	for _ = 1, slot * 3 do RandomInt(0, 1) end
end

local function startHostRoute(room)
	local runId = math.floor(now() * 10) % 100000000
	newRoute(runId)
	local spec = roomSpec(room) or {}
	local enc = type(room) == "table" and room.Encounter
	if type(enc) == "table" and enc.Name then
		for k, v in pairs(encounterSpec(enc)) do spec[k] = v end
		enc.MPHost = { key = encKey(runId, 1, room.Name, enc.Name), cr = spec.cr, sm = spec.sm, extra=spec.extra,roster=spec.roster,scale=spec.scale }
		logLine("First room " .. tostring(room.Name) .. ": " .. describeEncounter(enc))
	end
	-- Vow of Rivals decides which version of each boss everyone fights
	local vows = GameState and GameState.ShrineUpgrades
	if MP_Vows then MP_Vows.send(spec) end
	spec.bd = type(vows) == "table" and tonumber(vows.BossDifficultyShrineUpgrade) or 0
	spec.e = "start"
    spec.independent = cfg().IndependentDoorRewards == true and cfg().FollowHostRoute ~= false and not (CurrentRun and (CurrentRun.ActiveBounty or CurrentRun.IsDreamRun))
	spec.tb = MP_Trials and MP_Trials.current() or nil
	spec.run = runId
	Sync.route.start = spec
	Net.sendEvent(copyMsg(spec))
	notify("Run started - your party will follow your route")
end

local function followHostStart()
	local hr = Sync.hostRoute
	return cfg().FollowHostRoute ~= false and hr.start ~= nil and hostOnRun(hr.runId)
end

function Sync.chooseStartingRoom(base, ...)
	-- Called elsewhere too (DreamRunLogic.lua:57). Only a new run gets a new route.
	if not Sync.startingRun then return base(...) end
	Sync.choseStart = true
	if not Net.isActive() or Sync.dreamBlock() then
		newRoute(nil)
		return base(...)
	end
	if Net.isHost() then
		local room = base(...)
		startHostRoute(room)
		return room
	end
	local hr = Sync.hostRoute
	local b = Sync.freshBring()
	local alike = not MP_Trials or MP_Trials.same(hr.start)
	if b and alike and ((b.d or 1) > 1 or (hr.start and hr.start.mid)) then
		local room = guard("bringRoom", Sync.bringRoom, b)
		if room then
			Sync.enterRun(b)
			Sync.startDepth = b
			logLine(("Heading out into %s's run %s: %s room %d"):format(playerName(1), tostring(b.run), tostring(b.room), b.d))
			notify("Joining " .. playerName(1) .. "'s run")
			return room
		end
	end
	if followHostStart() and alike and not hr.start.mid then
		newRoute(hr.runId)
		local room
        if hr.start.independent and hr.start.room and Sync.routeKind(hr.start.room)~="special" then
            local own=base(...)
            local spec=copyMsg(hr.start)
            local reward=roomSpec(own)
            if reward then spec.rew,spec.god,spec.store=reward.rew,reward.god,reward.store end
            room=guard("buildStartRoom",buildRoom,spec,1,nil,{old=own})
            if room and own then
                for _,k in ipairs({"ChosenRewardType","ForceLootName","Reward","RewardStoreName","RewardOverrides","ForcedBoonNames","ForceBoonChosenTrait","IgnoreForceLootName","ForcedReward","RewardPreviewOverride"}) do room[k]=own[k] end
            end
        else room = hr.start.room and guard("buildStartRoom", buildRoom, hr.start, 1) end
		if room then
			notify("Following " .. playerName(1) .. "'s route")
			return room
		end
		logLine("could not build " .. playerName(1) .. "'s first room " .. tostring(hr.start.room) .. "; starting alone")
	end
	newRoute(nil)
	if cfg().FollowHostRoute ~= false then notify("Not synced: " .. playerName(1) .. " should start the run first") end
	return base(...)
end

-- Runs that skip ChooseStartingRoom (StartOver with a StartingRoomName, like bounties).
function Sync.afterStartNewRun()
	local b = Sync.startDepth
	Sync.startDepth = nil
	if b and CurrentRun then
		CurrentRun.MPDepth = b.d - 1
		CurrentRun.RunDepthCache = b.d
		CurrentRun.BiomeDepthCache = b.bdc or CurrentRun.BiomeDepthCache
		CurrentRun.EnteredBiomes = b.eb or CurrentRun.EnteredBiomes
		CurrentRun.ClearedBiomes = b.cb or CurrentRun.ClearedBiomes
	end
	if Sync.choseStart then return end
	if not Net.isActive() or Sync.dreamBlock() then
		newRoute(nil)
		return
	end
	local room = CurrentRun and CurrentRun.CurrentRoom
	if Net.isHost() then
		startHostRoute(room)
		return
	end
	local hr = Sync.hostRoute
	if followHostStart() and room and room.Name == hr.start.room then
		newRoute(hr.runId)
		if hr.start.en then
			local enc = guard("hostEncounter", Sync.hostEncounter, hr.start, room, 1)
			if enc then room.Encounter = enc end
		end
		-- a Trial's first room rolls its reward in every world: everyone gets the host's kind
		if hr.start.rew and (room.ChosenRewardType ~= hr.start.rew or (hr.start.god and room.ForceLootName ~= hr.start.god)) then
			guard("startReward", giveReward, room, hr.start, {})
		end
		notify("Following " .. playerName(1) .. "'s route")
	else
		newRoute(nil)
		if cfg().FollowHostRoute ~= false then notify("Not synced: " .. playerName(1) .. " should start the run first") end
	end
end

function Sync.onRoomCleared()
	if not online() or not inRun() then return end
	local d = depth()
	if Sync.route.sentClear[d] then return end
	Sync.route.sentClear[d] = true
    local scope=Sync.checkScope()
    if scope and not MP_Party.down and Sync.room.completedScope~=scope then Sync.room.completedScope=scope send({e="finishedRoom",scope=scope}) end
    guard("clean room effects",MP_Avatar.clearRoomFx)
	send({ e = "clear", run = runTag(), d = d })
end

function Sync.onHeroDeath()
	if not online() then return end
	-- the death that ends the run is a fall too; earlier ones were counted as they happened
	if CurrentRun and not CurrentRun.MPDown and not CurrentRun.BountyCleared and not MP_Party.finishing then MP_Stats.add("falls", 1) end
	guard("lastTally", MP_Stats.finish)
	send({ e = "dead" })
end

-- ---------------------------------------------------------------- ghosts

local function destroyGhost(slot)
	local g = Sync.ghosts[slot]
	if g then
		MP_Avatar.farewell(g)
		if g.labelId then pcall(Destroy, { Id = g.labelId }) end
		MP_Avatar.unaim(g)
		MP_Avatar.unmark(g)
		MP_Avatar.unbeam(g, true)
		Sync.ghosts[slot] = nil
	end
end

function Sync.destroyAllGhosts()
	for slot in pairs(Sync.ghosts) do destroyGhost(slot) end
end

-- Only the name: the party panel shows Life and Magick.
local function ghostLabel(slot, r)
	local label = playerName(slot)
	if inRun() and r.ir and not (Sync.route.runId and r.fr == runTag()) then label = label .. "  (own run)" end
	if r.p then label = label .. "  (paused)" end
    return label
end

local function placeGhost(g, x, y)
	Teleport({ Id = g.id, OffsetX = x, OffsetY = y })
	if g.labelId then Teleport({ Id = g.labelId, OffsetX = x, OffsetY = y }) end
	g.px, g.py = x, y
end

-- The body is drawn the way the game draws Mel on its biome map
-- (BiomeMapPresentation.lua): a 3D blank obstacle given her mesh, then her
-- animations. The plain BlankObstacle is a 2D sprite that can't play them,
-- which is why 0.1.3 showed only the name. The name sits on its own 2D blank
-- so it shows even if the body doesn't.
local function spawnGhost(slot, r, t)
	local hero = CurrentRun and CurrentRun.Hero
	if not hero or not hero.ObjectId then return nil end
	local id = SpawnObstacle({ Name = "BlankObstacle3D", Group = "Standing", DestinationId = hero.ObjectId })
	if not id then return nil end
	-- registered before anything that could fail, so a failing call can't leak an obstacle every tick
	local g = { id = id, x = r.x, y = r.y, label = ghostLabel(slot, r) }
	Sync.ghosts[slot] = g
	local color = SLOT_COLORS[slot] or SLOT_COLORS[2]
	g.labelId = guard("ghost label", SpawnObstacle, { Name = "BlankObstacle", Group = "Standing", DestinationId = hero.ObjectId })
	placeGhost(g, r.x, r.y)
	guard("ghost model", SetThingProperty, { Property = "GrannyModel", Value = GHOST_MODEL, DestinationId = id })
	pcall(SetScale, { Id = id, Fraction = GHOST_SCALE })
	if r.a then
		g.a = r.a
		pcall(SetAngle, { Id = id, Angle = r.a })
	end
	g.wp = r.wp
	if r.wp ~= "none" then g.hand = r.wp end
	MP_Avatar.load(r.wp)
	g.anim, g.animAt = "idle", t
	guard("ghost animation", SetAnimation, { Name = MP_Avatar.locomotion("idle", r.wp), DestinationId = id })
	-- drawn as in their own game; only the name above them has their color
	pcall(SetAlpha, { Id = id, Fraction = cfg().PlayerOpacity or 1, Duration = 0 })
	guard("ghost looks", MP_Avatar.dress, slot, g)
	if g.labelId then
		pcall(CreateTextBox, {
			Id = g.labelId, Text = g.label, OffsetX = 0, OffsetY = -166, FontSize = 16,
			Font = MP_Texts and MP_Texts.font() or "P22UndergroundSCMedium", Color = color, Justification = "Center",
			ShadowColor = { 0, 0, 0, 1 }, ShadowOffset = { 0, 2 }, OutlineThickness = 2, OutlineColor = { 0, 0, 0, 1 } })
	end
	return g
end

-- Friends move with every picture: from where they're drawn to their last word,
-- evenly, over about the time until the next one. Stepping towards it a few
-- times a second made them judder on every screen but their own.
function Sync.glideGhosts()
	local t = now()
	Sync.ghostsGlided = t
	for slot, g in pairs(Sync.ghosts) do
		local r = Sync.remote[slot]
		if r and r.x and r.y and r.m == currentMap() and g.x and (not Sync.independent() or not inRun() or Sync.groupContains(slot) and r.dp==depth() and r.fr==runTag()) then
			if r.t ~= g.heard then
				local gap = g.heard and r.t and r.t - g.heard or 0.05
				g.gap = math.max(0.035, math.min(0.12, (g.gap or 0.05) * 0.7 + math.min(gap, 0.2) * 0.3))
				g.heard = r.t
				local dx, dy = r.x - g.x, r.y - g.y
				if dx * dx + dy * dy > 700 * 700 then
					g.x, g.y, g.way = r.x, r.y, nil
				else
					g.way = { x = g.x, y = g.y, dx = dx, dy = dy, t = t, span = g.gap * 1.2 }
				end
			end
			local w = g.way
			if w then
				local k = math.min(1, (t - w.t) / w.span)
				g.x, g.y = w.x + w.dx * k, w.y + w.dy * k
				if k >= 1 then g.way = nil end
			end
			if g.x ~= g.px or g.y ~= g.py then placeGhost(g, g.x, g.y) end
		end
	end
end

local function updateGhosts(dt)
	local map = currentMap()
	local t = now()
	for slot, r in pairs(Sync.remote) do
		local visible = cfg().ShowOtherPlayers ~= false and Net.players[slot] and r.m == map
			and (not Sync.independent() or not inRun() or (Sync.groupContains(slot) and r.fr==runTag() and r.dp==depth()))
			and not r.dead and r.x and t - (r.t or 0) < 3 and not (r.dn and t - (MP_Party.fellAt[slot] or 0) > MP_Party.FALL_TIME)
		if not visible then
			destroyGhost(slot)
		else
			-- A new weapon in hand means a new body: the glow the old one kept in
			-- her hand belongs to its animations and can't be taken away alone.
			local worn = Sync.ghosts[slot]
			-- (Empty hands during the Dark Side hex are the same body.)
			if worn and worn.hand and r.wp and r.wp ~= "none" and worn.hand ~= r.wp then destroyGhost(slot) end
			local g = Sync.ghosts[slot] or spawnGhost(slot, r, t)
			if g then
				local dx, dy = r.x - g.x, r.y - g.y
				local d2 = dx * dx + dy * dy
				if t - (Sync.ghostsGlided or -1) < 0.1 then
					-- moved with every picture already (Sync.glideGhosts)
				elseif d2 > 700 * 700 or d2 < 1 then
					g.x, g.y = r.x, r.y
				else
					local k = math.min(1, dt * 14)
					g.x, g.y = g.x + dx * k, g.y + dy * k
				end
				-- Move only when the spot changed: MelinoeIdle is CancelOnOwnerMove.
				if g.x ~= g.px or g.y ~= g.py then placeGhost(g, g.x, g.y) end
				if r.a and r.a ~= g.a then
					g.a = r.a
					pcall(SetAngle, { Id = g.id, Angle = r.a })
				end
				guard("ghostPose", MP_Avatar.pose, g, r, g.x ~= r.x or g.y ~= r.y, t)
				local label = ghostLabel(slot, r)
				if label ~= g.label and g.labelId then
					g.label = label
					pcall(ModifyTextBox, { Id = g.labelId, Text = label })
				end
			end
		end
	end
	for slot in pairs(Sync.ghosts) do
		if not Sync.remote[slot] then destroyGhost(slot) end
	end
end

-- ---------------------------------------------------------------- state

local lastSend, lastPos, smoothSpeed = 0, nil, 0
local function sendLocalState()
	local t = now()
	if t - lastSend < 1 / (cfg().SendRate or 20) then return end
	local hero = CurrentRun and CurrentRun.Hero
	if not hero or not hero.ObjectId then return end
	local loc = GetLocation({ Id = hero.ObjectId })
	if not loc or not loc.X then return end
	local dt = t - lastSend
	lastSend = t
	local speed = 0
	if lastPos and dt > 0 and dt < 0.5 then
		local dx, dy = loc.X - lastPos.X, loc.Y - lastPos.Y
		speed = math.sqrt(dx * dx + dy * dy) / dt
		if speed > 5000 then speed = 0 end -- moved in an instant (the skulls' leap, a teleport), not on foot
		-- smooth so a single still frame doesn't flicker run -> idle
		smoothSpeed = smoothSpeed * 0.4 + speed * 0.6
	else
		smoothSpeed = 0
	end
	lastPos = { X = loc.X, Y = loc.Y }
	local ok, ang = pcall(GetAngle, { Id = hero.ObjectId })
	local running = inRun()
	local an = MP_Avatar.state(speed, smoothSpeed)
	local state = {action = MP_Guard.activeAction(),
		x = loc.X, y = loc.Y, a = ok and ang or 0, an = an, wp = MP_Avatar.weapon(),
		sc = MP_Avatar.scale, lg = MP_Avatar.moving(an), sf = MP_Avatar.sprintFx(an), ut = not MP_Guard.canTarget(hero) or nil,
		m = currentMap(), hp = hero.Health or 0, gc = running and guard("gateCost", Sync.gateCost) or nil, mh = hero.MaxHealth or 0,
		-- In the Crossroads CurrentRun is still the last run, whose hero stays
		-- IsDead after a death, so only a death during a run counts.
		dead = (running and hero.IsDead) and true or false,
		nr = running and Sync.settingUpNow() or nil, -- still loading this room (Sync.startTogether)
		ir = running, fr = running and runTag() or "", dp = running and depth() or 0,
		mp = hero.Mana and math.floor(hero.Mana) or nil, mm = hero.MaxMana,
		talk=running and Sync.talking() or nil, fightReady=running and CurrentRun.CurrentRoom.MPReadyFight or nil,
        sn = running and Sync.scene or nil, op = running and Sync.open() or nil,
        er = Net.isHost() and running and CurrentRun.CurrentRoom and Sync.erisRoom(CurrentRun.CurrentRoom) and CurrentRun.CurrentRoom.MPErisSeen or nil,
        dn = MP_Party.down and true or nil, fall=MP_Party.down and MP_Party.down.id or nil, imode=Net.isHost() and cfg().IndependentDoorRewards==true or nil, bz = guard("choosing", MP_Party.choosing) or nil,
	}
	guard("companion", MP_Pet.state, state)
	guard("raised", MP_Raised.state, state)
	if MP_Contract then guard("contractState", MP_Contract.state, state, t) end
	guard("shopState", MP_Gifts.state, state)
	Sync.lastState, Sync.lastStateAt = state, t
	Net.sendState(state)
end

-- The modules that keep their own events: event name -> function(from, msg).
local EVENTS = {}
for _, module in ipairs({ MP_Together, MP_Effects, MP_Builds, MP_Gifts, MP_Stats, MP_Signal, MP_Ring, MP_Trials, MP_Contract }) do
	for name, fn in pairs(module.events) do EVENTS[name] = fn end
end

local function handleEvent(from, msg)
	local e = msg.e
    if e=="idpick" or e=="idplan" or e=="idenc" or e=="idseed" or e=="idready" then Sync.independentEvent(from,msg) return end
    if msg.rk==Sync.room.key and msg.rk~=nil and not Sync.groupContains(from) then return end
	if e == "dreamBlocked" then Sync.dreamNotice() return end
	if EVENTS[e] then EVENTS[e](from, msg) return end
	if e=="bossGate" or e=="bossSnapshot" or e=="roomSnapshot" or e=="retryRoom" or e=="finishedRoom" or e=="bossHp" then Sync.checkEvent(from,msg)
    elseif e == "anim" then
		MP_Avatar.receive(from, msg)
	elseif e == "extras" then
		if from == Sync.roomLeader() and type(msg.rk) == "string" then Sync.extras = Sync.extras or {} Sync.extras[from] = msg end
	elseif e == "inRoom" then
		Sync.readyIn[from] = msg.rk
	elseif e == "shot2" then
		MP_Avatar.receiveShot(from, msg)
	elseif e == "aim" then
		MP_Avatar.receiveAim(from, msg)
	elseif e == "mark" then
		MP_Avatar.receiveMark(from, msg)
	elseif e == "pet" then
		MP_Pet.receive(from, msg)
	elseif e == "raised" then
		MP_Raised.receive(from, msg)
	elseif e == "drop" then
		MP_Avatar.receiveDrop(from, msg)
	elseif e == "lasting" then
		MP_Avatar.receiveLasting(from, msg)
	elseif e == "shotEnd" then
		MP_Avatar.receiveEnd(from, msg)
	elseif e == "fx" then
		MP_Avatar.receiveEffect(from, msg)
	elseif e == "body" then
		MP_Avatar.receiveBody(from, msg)
	elseif e == "look" then
		MP_Avatar.receiveLook(from, msg)
	elseif e == "art" then
		MP_Avatar.receiveArt(from, msg)
	elseif e == "bring" and from == 1 and not Net.isHost() then
		msg.at = now()
		msg.stray = nil
		if msg.run == Sync.route.runId then
			-- for someone who isn't in the host's room (Sync.STRAY_WAIT)
			local here = inRun() and CurrentRun.CurrentRoom
			if here and not here.Leaving and msg.d >= depth() and (here.Name ~= msg.room or msg.d ~= depth())
				and msg["s" .. tostring(me())] then
				msg.stray = true
			end
		end
		Sync.bring = msg
	elseif e == "burst" then
        MP_Patterns.receive(from,msg)
    elseif e == "ambush" and msg.rk == Sync.room.key then
        Sync.ambush()
    elseif e == "onFeet" and Sync.isRoomLeader() and msg.rk == Sync.room.key and type(msg.k) == "string" and #msg.k <= 120 then
        local r = Sync.room
        r.gate = r.gate or {}
        r.gate[msg.k] = r.gate[msg.k] or {}
        r.gate[msg.k][from] = true
    elseif e == "begun" and from == Sync.roomLeader() and not Sync.isRoomLeader() and msg.rk == Sync.room.key and type(msg.k) == "string" then
        Sync.room.begun = Sync.room.begun or {}
        Sync.room.begun[msg.k] = true
    elseif e == "maw" then
        MP_Combat.receiveMaw(from,msg)
    elseif e == "wind" or e == "shot" or e == "gust" or e == "act" or e == "turned" or e == "spent" or e == "lead" or e == "bossBody" then
        MP_Combat.receive(from,msg)
    elseif e == "recover" and from == Sync.roomLeader() and not Sync.isRoomLeader() then
        Sync.recoverEnemy(msg)
    elseif e == "cage" and from == 1 and not Net.isHost() and msg.run == Sync.hostRoute.runId then
        local hr = Sync.hostRoute
        if type(msg.fd)~="number" or type(msg.rn)~="string" or type(msg.en)~="string" then return end
        hr.cages = hr.cages or {}
        hr.cages[msg.fd] = hr.cages[msg.fd] or {}
        if type(msg.ci)=="number" and msg.ci>=1 and msg.ci<=64 and msg.ci%1==0 and not hr.cages[msg.fd][msg.ci] then
            hr.cages[msg.fd][msg.ci] = msg
        end
    elseif e == "hatch" then
        Sync.receiveHatch(from,msg)
    elseif e == "clock" then
        MP_Patterns.receiveClock(from,msg)
    elseif e == "ended" then
        Sync.receiveEnded(from, msg)
    elseif e == "fell" then
        Sync.receiveFell(from, msg)
    elseif e == "spot" then
        Sync.receiveSpot(from, msg)
    elseif e == "openCage" then
        Sync.receiveOpenCage(from, msg)
    elseif e == "startle" then MP_Patterns.receiveStartle(from,msg)
    elseif e == "tail" then MP_Patterns.receiveTail(from,msg)
    elseif e == "summon" then
        MP_Patterns.summon(from,msg)
    elseif e == "landing" then
        MP_Patterns.receiveLanding(from,msg)
    elseif e == "nextAttack" then
        MP_Patterns.receivePick(from,msg)
    elseif e == "burstPlan" then
        MP_Patterns.plan(from,msg)
    elseif e == "reach" then
		MP_Patterns.receiveReach(from, msg)
	elseif e == "stageAim" then
        MP_Combat.receiveStageAim(from,msg)
    elseif e == "stageReady" then
        MP_Combat.ready(from,msg)
    elseif e == "phase" then
        if not msg.to or msg.to==me() then Sync.applyPhase(msg) end
    elseif e == "guard" then
        MP_Guard.receive(from, msg, true)
    elseif e == "dmg" or e == "kill" then
		applyEnemyMsg(from, msg)
	elseif e == "start" and from == 1 and not Net.isHost() then
		msg.at = now()
		local hr = Sync.hostRoute
        if not msg.again and not msg.mid and hr.runId==msg.run and not hr.start then hr.freshAt=now() end
        if hr.runId ~= msg.run then
            newHostRoute(msg.run, msg)
            if not msg.again and not msg.mid then Sync.hostRoute.freshAt=now() end
			if not msg.again and not msg.mid then
				notify(msg.tb and MP_Trials and playerName(1) .. " started " .. MP_Trials.title(msg.tb) .. " - head out to join"
					or playerName(1) .. " started a run - head out to follow")
			end
		else
			hr.start = msg
		end
	elseif (e == "exit" or e == "seed" or e == "enc" or e == "door" or e == "doors" or e == "wheel") and from == 1 and not Net.isHost() then
		local hr = Sync.hostRoute
		if hr.runId ~= msg.run then hr = newHostRoute(msg.run, nil) end
		for _, k in ipairs({ "exits", "seeds", "encs", "doors", "doorsDone", "flips" }) do
			if type(hr[k]) ~= "table" then hr[k] = {} end
		end
		if e=="door" or e=="doors" then
            Sync.stageDoors(hr,msg)
        elseif e == "wheel" then
			if msg.fd ~= nil and msg.i ~= nil then
				hr.wheels = hr.wheels or {}
				hr.wheels[msg.fd] = hr.wheels[msg.fd] or {}
				hr.wheels[msg.fd][msg.i] = msg
			end
		elseif e == "enc" then
			hr.encs[msg.fd] = msg
			if type(msg.fp) == "boolean" then hr.flips[msg.fd] = msg.fp end
		elseif e == "exit" then
			msg.at = now()
			hr.exits[msg.fd] = msg
			if msg.run == Sync.route.runId and inRun() and msg.fd == depth() then
				-- not when it is the one picked here
				local mine = Sync.myPick
				if Sync.chosenFor ~= msg.run .. "|" .. msg.fd and not (mine and mine.d == msg.fd and now() - mine.t < 40) then
					notify("Room selected", "chosen")
				end
			end
		else
			hr.seeds[msg.fd] = msg.s
			if type(msg.fp) == "boolean" then hr.flips[msg.fd] = msg.fp end
			local w = Sync.seedWanted
			if w and w.d == msg.fd and Sync.room == w.room and msg.run == Sync.route.runId
				and NextSeeds and now() - w.t < 15 then
				NextSeeds[1] = msg.s
				Sync.seedWanted = nil
				logLine("used " .. playerName(1) .. "'s map seed, which arrived after the door")
				-- no map has loaded since (Sync.onMapLoad), so it can still be mirrored like the host's
				if w.gen == Sync.gen then guard("followFlip", followFlip, msg.fd, CurrentRun and CurrentRun.CurrentRoom) end
			end
		end
	elseif e == "pick" then
		Sync.onPick(from, msg)
	elseif e == "pickNo" and from == 1 then
		if msg.to == me() and type(msg.why) == "string" then
			Sync.myPick = nil
			notify(msg.why, "door")
		end
	elseif e == "chosen" and from == 1 and not Net.isHost() then
		if msg.run == Sync.route.runId and inRun() and msg.fd == depth() then
			Sync.setChosen(msg.run, msg.fd, msg.lb)
		end
	elseif e == "votes" and from == 1 and not Net.isHost() then
		Sync.voteRules = true
		Sync.onVotes(msg)
	elseif e == "need" and Net.isHost() then
		Sync.resendRoute()
	elseif e == "clear" then
		Sync.cleared[from] = Sync.cleared[from] or {}
		Sync.cleared[from][tostring(msg.run) .. ":" .. tostring(msg.d)] = true
	elseif e == "won" then
		if type(msg.rk) == "string" and rememberWon(msg.rk, from, type(msg.en) == "string" and msg.en or nil) and msg.rk == Sync.room.key then
			logLine(playerName(from) .. " won " .. tostring(Sync.room.ref and Sync.room.ref.Name))
		end
	elseif e == "resume" then
		Sync.onResume(from, msg)
	elseif e == "resumeGo" then
		Sync.onResumeGo(from, msg)
	elseif e == "down" or e == "revive" or e == "risen" then
		MP_Party.receive(from, msg)
	elseif e == "dead" then
		Sync.mates[from] = nil
		local r = Sync.remote[from]
		if r then r.dead = true end
		if from == 1 and not Net.isHost() then Sync.hostRoute.ended = Sync.hostRoute.runId end
		notify(playerName(from) .. " has fallen")
	end
end

function Sync.processInbox()
	for _, item in ipairs(Net.drain()) do
		if item.kind == "st" and item.msg.e == "pose" then
            guard("combatPose", MP_Combat.receive, item.from, item.msg)
        elseif item.kind == "st" and item.msg.e == "guardPose" then
            guard("guardPose", MP_Guard.receive, item.from, item.msg, false)
        elseif item.kind == "st" then
			local r = Sync.remote[item.from] or {}
			local m = item.msg
			r.action = m.action
            r.x, r.y, r.a, r.an, r.m, r.wp = m.x, m.y, m.a, m.an, m.m, m.wp
			r.lg, r.sf, r.ut, r.nr, r.sc = m.lg, m.sf, m.ut, m.nr, m.sc
			MP_Pet.receiveState(r, m)
			MP_Raised.receiveState(r, m)
			r.hp, r.gc, r.mh, r.ir, r.fr, r.dp = m.hp, m.gc, m.mh, m.ir, m.fr, m.dp
			-- 0.1.3 and older sent the last run's death flag from the Crossroads too.
			r.dead = (m.dead and m.ir) and true or false
			r.mp, r.mm, r.dn, r.bz, r.p = m.mp, m.mm, m.dn, m.bz, m.p
			r.fall,r.imode=m.fall,m.imode==true
            r.zag = m.zag==true
			r.er = m.er==true
			r.sn, r.op = m.sn, m.op==true
			r.sh, r.gd, r.tk = m.sh==true, tonumber(m.gd), tonumber(m.tk) -- in a shop, with this much gold and these tokens
            r.talk,r.fightReady=m.talk==true,m.fightReady==true
            r.t = now()
			Sync.remote[item.from] = r
		elseif item.kind == "join" then
			local m = item.msg
			if m.self then
                if not m.again and not Net.isHost() and Sync.route.runId and inRun() then
                    send({e="retryRoom",tag=runTag()})
                end
                if m.again then
					notify("Reconnected to " .. playerName(1))
					guard("afterRejoin", Sync.afterRejoin)
				end
			else
				local back = m.again
				-- back from a drop: in its old slot, else in another one under its name.
				-- Someone new who gets a dropped friend's slot doesn't count.
				local s = Sync.lost[item.from] and Sync.lost[item.from].name == m.name and item.from or nil
				if not s then
					for ls, l in pairs(Sync.lost) do
						if l.name == m.name then s = ls break end
					end
				end
				if s then
					Sync.lost[s] = nil
					back = true
				end
				notify(tostring(m.name) .. (back and " reconnected" or " joined"))
				-- a friend joining mid-run, or back after a drop, gets the route so far
				if Net.isHost() then
                    guard("resendRoute", Sync.resendRoute, true)
                    if back then guard("sendRecovery", Sync.sendRecovery, item.from) end
                end
			end
		elseif item.kind == "leave" then
			local m = item.msg
			local r = Sync.remote[item.from]
			if Net.isHost() then
                for _,u in pairs(Sync.room.combatUnits or {}) do
                    local c=u.Checkpoint
                    if c and c.acks then c.acks[item.from]=nil end
                end
            end
            if Sync.room.proof then Sync.room.proof[item.from]=nil end
            if Net.isHost() and m.why == "timed out" and Sync.route.runId and r and r.ir and not r.dead and r.fr == runTag() then
				-- the transport lets them back in, into the same slot if it can (net.lua pickSlot)
				Sync.lost[item.from] = { name = m.name, t = now(), run = runTag(), dp = r.dp }
				notify(tostring(m.name) .. " lost connection. Waiting for them to reconnect")
			else
				notify(tostring(m.name) .. " left (" .. tostring(m.why) .. ")")
			end
			destroyGhost(item.from)
			MP_Avatar.forget(item.from)
			Sync.remote[item.from] = nil
		elseif item.kind == "lost" then
			-- the transport is already saying hello again (net.lua startRejoin)
			Sync.destroyAllGhosts()
			logLine("lost the connection to " .. playerName(1) .. " (" .. tostring(item.msg.why) .. "); reconnecting")
			notify("Lost connection to " .. playerName(1) .. ". Reconnecting...", "lost")
		elseif item.kind == "ev" then
			guard("event:" .. tostring(item.msg.e), handleEvent, item.from, item.msg)
		end
	end
end

local lastTick = 0
-- Client, back in the lobby after a drop: what it did meanwhile (kills, its
-- room cleared or won), and what the host may have missed before that.
-- Snapshot only previously spawned ordinary enemies, keyed by wave. Ordered
-- delivery keeps damage sent before this snapshot ahead of it on the same link.
function Sync.sendRecovery(slot)
    if not Sync.isRoomLeader() or not Sync.groupContains(slot) or not Sync.route.runId or not Sync.room.key then return end
    local scope=Sync.checkScope()
    if scope then
        send({e="roomSnapshot",scope=scope,to=slot,n=Sync.room.party,mult=Sync.room.mult})
        if (Sync.route.sentClear[depth()] or Sync.room.completedScope==scope) and not MP_Party.down then send({e="finishedRoom",scope=scope,to=slot}) end
        for _,u in pairs(Sync.room.combatUnits or {}) do
            if u.Checkpoint then
                Sync.publish(u,u.Checkpoint,slot)
                if alive(u) and u.Health and u.MaxHealth then
                    send({e="bossSnapshot",scope=scope,to=slot,key=u.CombatKey,stage=MP_Combat.stageKey(u),seq=u.Checkpoint.seq,hp=u.Health,mh=u.MaxHealth})
                end
            end
        end
    end
    for sk, u in pairs(Sync.room.byKey) do
        if u.MPWave and not u.IsBoss and not u.IsAlly and not u.Charmed then
            Net.sendEvent({ e="recover", to=slot, rk=Sync.room.key, sk=sk, n=u.Name,
                hp=u.Health, mh=u.MaxHealth, dead=not alive(u) })
        end
    end
end

function Sync.recoverEnemy(m)
    if m.to ~= me() or m.rk ~= Sync.room.key or not Sync.route.runId or not cfg().ShareEnemyDamage then return end
    local u = Sync.room.byKey[m.sk]
    if not u or u.Name ~= m.n or u.IsBoss or not alive(u) or u.Charmed or u.IsAlly then return end
    if m.dead then
        remoteKill(Sync.room,u)
    elseif u.ActivationFinished and m.mh and m.mh > 0 and m.hp and m.hp > 0 and u.Health then
        u.Health = math.min(u.Health, math.max(1, m.hp * u.MaxHealth / m.mh))
        pcall(CreateHealthBar,u)
    end
end

function Sync.afterRejoin()
    if Sync.independent() and Sync.indPick and Sync.indPick.msg then Net.sendEvent(copyMsg(Sync.indPick.msg)) end
    if Sync.route.runId and not Net.isHost() then send({e="retryRoom",tag=runTag()}) end
	local queued = Sync.outbox
	Sync.outbox = {}
	for _, msg in ipairs(queued) do Net.sendEvent(msg) end
	if not Sync.route.runId or not inRun() then return end
	local d = depth()
	if Sync.route.sentClear[d] then Net.sendEvent({ e = "clear", run = runTag(), d = d }) end
	local room = Sync.room
	local w = room.key and Sync.won[room.key]
	if w and w.from == me() then Net.sendEvent({ e = "won", rk = room.key, en = w.en }) end
end


-- ------------------------------------------------- coming back to a saved run
--
-- The game saves the whole CurrentRun, extra fields too (SaveLogic.lua). Each
-- save made during a shared run carries a record of it: which run, who was in
-- it, and the host's last few rooms. Loading such a save holds the room until
-- the party is back in a lobby. Then the route goes on where it stopped: same
-- run, so the same seeds and enemy keys, which the saved room still has.

Sync.RESUME_KEEP = 3   -- rooms back the record keeps, for a friend saved a little behind
Sync.mates = {}        -- slot -> { name, dp }: who has been in this run lately

function Sync.noteMates()
	if not Sync.route.runId then return end
	for slot, r in pairs(Sync.remote) do
		if Net.players[slot] and r.ir and r.fr == runTag() then
			Sync.mates[slot] = not r.dead and { name = playerName(slot), dp = r.dp or 0 } or nil
		end
	end
end

function Sync.runRecord()
	local run = Sync.route.runId
	if not run then return nil end
	local src = Net.isHost() and Sync.route or Sync.hostRoute
	if src.runId ~= run or type(src.start) ~= "table" then return nil end
	Sync.noteMates()
	local d, names = depth(), {}
	for _, m in pairs(Sync.mates) do
		-- someone who quit a room or two ago is still expected back
		if m.dp >= d - 2 then names[#names + 1] = m.name end
	end
	if #names == 0 then return nil end
	table.sort(names)
	local rec = { v = 1, run = run, start = deepCopy(src.start), mates = names }
	for _, k in ipairs({ "exits", "encs", "seeds", "flips", "doors", "doorsDone", "cages" }) do
		rec[k] = {}
		for at, v in pairs(src[k] or {}) do
			if at >= d - Sync.RESUME_KEEP then rec[k][at] = deepCopy(v) end
		end
	end
	return rec
end

-- Before the game saves (RequestSave, RunLogic.lua:2717).
function Sync.beforeSave(args)
	if MP_Trials then MP_Trials.checkpoint() end
	if type(CurrentRun) ~= "table" then return end
	if CurrentRun.Hero and CurrentRun.Hero.IsDead then
		-- the run is over: nothing of the mod's goes into the save after it
		guard("collectStats", MP_Stats.collect)
		CurrentRun.MPGate, CurrentRun.MPGateMine, CurrentRun.MPGateSeen, CurrentRun.MPGifts, CurrentRun.MPGiftsSeen = nil, nil, nil, nil, nil
		CurrentRun.MPRun, CurrentRun.MPRewards, CurrentRun.MPDown, CurrentRun.MPTokens = nil, nil, nil, nil
		return
	end
	local rec = online() and Sync.runRecord() or nil
	if rec then
		CurrentRun.MPRun = rec
	elseif type(args) == "table" and args.StartNextMap then
		-- went on alone from here. A save in the same room keeps the record:
		-- friends usually leave the lobby just before quitting.
		CurrentRun.MPRun = nil
	end
end

-- Before a loaded room starts: the hold, or nil when there's nothing to wait for.
function Sync.holdBegin(room)
	local rec = CurrentRun and CurrentRun.MPRun
	if type(rec) ~= "table" or type(room) ~= "table" or rec.run == Sync.route.runId then return nil end
	if rec.v ~= 1 or type(rec.start) ~= "table" or type(rec.mates) ~= "table" or #rec.mates == 0 then
		CurrentRun.MPRun = nil
		return nil
	end
	local enc = room.Encounter
	Sync.hold = { rec = rec, d = depth(), room = room.Name, peers = {}, started = now(), sent = 0,
		won = (room.ExitsUnlocked or (type(enc) == "table" and enc.Completed)) and true or false,
		en = type(enc) == "table" and enc.Name or nil }
	logLine(("Saved co-op run %s: %s, room %d, with %s"):format(tostring(rec.run), tostring(room.Name),
		Sync.hold.d, table.concat(rec.mates, ", ")))
	return Sync.hold
end

-- Who of the saved party isn't here yet, and who is saved further on than this world.
function Sync.holdParty()
	local h = Sync.hold
	if not h then return {}, 0, nil end
	local missing, ready, ahead = {}, 0, nil
	for _, n in ipairs(h.rec.mates) do missing[#missing + 1] = n end
	for slot, p in pairs(h.peers) do
		if p.run == h.rec.run and Net.players[slot] then
			ready = ready + 1
			if p.d > h.d then ahead = playerName(slot) end
			for i, n in ipairs(missing) do
				if n == playerName(slot) then table.remove(missing, i) break end
			end
		end
	end
	return missing, ready, ahead
end

function Sync.holdLines()
	local h = Sync.hold
	if not h then return nil end
	local lines = { "Saved co-op run with " .. table.concat(h.rec.mates, ", ") .. " (room " .. h.d .. ")" }
	if not Net.isActive() then
		lines[2] = "Get the party back: open the mod menu (Insert, unless you changed it), then one of you hosts and the others join."
		lines[3] = "The run goes on when everyone is here. The menu can also start it alone."
		return lines
	end
	local missing, ready, ahead = Sync.holdParty()
	local host = Sync.remote[1]
	if ahead and Net.isHost() then
		lines[2] = ahead .. "'s save is one room further. Close the lobby and let " .. ahead .. " host."
	elseif not Net.isHost() and host and host.t and not h.peers[1] then
		lines[2] = playerName(1) .. " hasn't loaded this run."
	elseif ready >= #h.rec.mates then
		lines[2] = "Everyone is here."
	else
		lines[2] = "Waiting for " .. (#missing > 0 and table.concat(missing, ", ") or "the party") .. " to load the same run."
	end
	return lines
end

-- Everyone goes on: what the others said about their saves counts until their
-- first positions arrive, so enemy health and waiting are right from the start.
local function holdEnd(h)
	if MP_Vows and h.rec.start and h.rec.start.vows then MP_Vows.enter(h.rec.start) end
	for slot, p in pairs(h.peers) do
		if p.run == h.rec.run then
			Sync.remote[slot] = { ir = true, fr = runTag(), dp = p.d, t = now(), dead = false }
			if p.won and p.d == h.d and p.rn == h.room then
				rememberWon(runTag() .. ":" .. h.d .. ":" .. h.room, slot, p.en)
			end
		end
	end
	Sync.noteMates()
	Sync.resumedRoom = h.room
	Sync.hold = nil
	notify("The co-op run goes on")
end

local function resumeAsHost(h)
	newRoute(h.rec.run)
	local r = Sync.route
	r.start = deepCopy(h.rec.start)
	for _, k in ipairs({ "exits", "encs", "seeds", "flips", "doors", "doorsDone", "cages" }) do
		r[k] = {}
		-- this room's doors open anew
		for at, v in pairs(h.rec[k] or {}) do
			if at < h.d then r[k][at] = deepCopy(v) end
		end
	end
	Sync.resendRoute(true)
	-- who comes along: someone who joined last may not have heard the others
	local go = { e = "resumeGo", run = h.rec.run, d = h.d, d1 = h.d, r1 = h.room, w1 = h.won, n1 = h.en }
	for slot, p in pairs(h.peers) do
		if p.run == h.rec.run and Net.players[slot] then
			go["d" .. slot], go["r" .. slot], go["w" .. slot], go["n" .. slot] = p.d, p.rn, p.won, p.en
		end
	end
	Net.sendEvent(go)
	holdEnd(h)
end

-- One step of the hold: true while the room must wait.
function Sync.holdStep(h)
	if Sync.hold ~= h then return false end
	if h.choice == "alone" or (cfg().EnableOverlayUI == false and now() - h.started > 120) then
		CurrentRun.MPRun = nil
		Sync.hold = nil
		logLine("Playing the saved co-op run alone")
		return false
	end
	if not Net.isActive() then
		h.peers, h.sent = {}, 0
		if h.choice == "start" then h.choice = nil end
		return true
	end
	local t = now()
	if t - h.sent > 1.5 then
		h.sent = t
		Net.sendEvent({ e = "resume", run = h.rec.run, d = h.d, rn = h.room, won = h.won, en = h.en })
	end
	if not Net.isHost() then return true end
	local _, ready, ahead = Sync.holdParty()
	if ahead then h.choice = nil return true end
	if ready >= #h.rec.mates or h.choice == "start" then
		resumeAsHost(h)
		return false
	end
	return true
end

-- Someone loaded a save of a shared run.
function Sync.onResume(from, msg)
	local h = Sync.hold
	if type(msg.d) ~= "number" or msg.run == nil then return end
	if h then
		h.peers[from] = { run = msg.run, d = msg.d, rn = msg.rn, won = msg.won == true, en = msg.en }
		return
	end
	-- back in a run that's being played (their game closed, or they came later)
	if not Net.isHost() or msg.run ~= Sync.route.runId or not inRun() or CurrentRun.Hero.IsDead or msg.d > depth() then return end
	Sync.resumeSent = Sync.resumeSent or {}
	if now() - (Sync.resumeSent[from] or 0) < 5 then return end
	Sync.resumeSent[from] = now()
	Sync.lost[from] = nil
	Sync.resendRoute(true)
	local go = { e = "resumeGo", run = msg.run, d = depth(), to = from }
	for slot, r in pairs(Sync.remote) do
		if slot ~= from and Net.players[slot] and r.ir and not r.dead and r.fr == runTag() then go["d" .. slot] = r.dp end
	end
	Net.sendEvent(go)
	notify(playerName(from) .. " is back in the run")
end

function Sync.onResumeGo(from, msg)
	local h = Sync.hold
	if from ~= 1 or Net.isHost() or not h or msg.run ~= h.rec.run or (msg.to and msg.to ~= me()) then return end
	newRoute(h.rec.run)
	for slot = 1, Net.MAX_PLAYERS do
		if slot ~= me() and msg["d" .. slot] then
			h.peers[slot] = { run = msg.run, d = msg["d" .. slot], rn = msg["r" .. slot], won = msg["w" .. slot] == true, en = msg["n" .. slot] }
		end
	end
	h.peers[1] = h.peers[1] or { run = msg.run, d = msg.d or h.d }
	holdEnd(h)
end

local function holdRoom(room)
	local h = guard("holdBegin", Sync.holdBegin, room)
	if not h then return end
	guard("holdScreen", function()
		FadeOut({ Color = Color.Black, Duration = 0 })
		AddInputBlock({ Name = "OnlineCoopHold" })
		AddTimerBlock(CurrentRun, "OnlineCoopHold")
	end)
	-- wait() stays outside pcall
	while guard("holdStep", Sync.holdStep, h) do wait(0.1, "OnlineCoopHold") end
	guard("holdScreen", function()
		RemoveInputBlock({ Name = "OnlineCoopHold" })
		RemoveTimerBlock(CurrentRun, "OnlineCoopHold")
	end)
end

-- ------------------------------------------------------- one door for everyone
--
-- Any player picks the next room. A friend who uses a door asks the host for
-- it ("pick"); the host's world goes through its own copy of that door as soon
-- as everyone is ready, which is what announces the room to the party. When
-- the host has gone, everyone else's world takes them through the same door.

local function usableDoor(door)
	return type(door) == "table" and door.ReadyToUse and type(door.Room) == "table" and not door.InUse
end

local function doorInUse()
	for _, door in ipairs(offeredDoors()) do
		if door.InUse then return true end
	end
	return false
end

local function exitsReady(room)
	return type(CheckRoomExitsReady) ~= "function" or CheckRoomExitsReady(room) == true
end

local function goThrough(door)
	local hero = CurrentRun.Hero
	pcall(Teleport, { Id = hero.ObjectId, DestinationId = door.ObjectId })
	thread(function()
		Sync.goingThrough = door
		AttemptUseDoor(door, {})
		if Sync.goingThrough == door then Sync.goingThrough = nil end
	end)
end

-- All choices are coordinated by the lobby host, including when that player
-- is in a shop and a different player leads the fighting group.
Sync.INDEPENDENT_WAIT=120

function Sync.routePlans(picks, members, reunion)
    local slots={}
    for slot,pick in pairs(picks) do if members[slot] then slots[#slots+1]=slot end end
    table.sort(slots,function(a,b)
        local ad,bd=picks[a].fd or 0,picks[b].fd or 0
        return ad==bd and a<b or ad>bd
    end)
    if #slots==0 then return {} end
    local special,combat,other=false,nil,false
    for _,slot in ipairs(slots) do
        local kind=Sync.routeKind(picks[slot].room,picks[slot].rew)
        if kind=="special" then special=true
        elseif kind=="combat" then combat=combat or slot
        else other=true end
    end
    local incompatible=reunion and combat and other
    if not combat then
        local first=Sync.routeKind(picks[slots[1]].room,picks[slots[1]].rew)
        for _,slot in ipairs(slots) do if Sync.routeKind(picks[slot].room,picks[slot].rew)~=first then special=true end end
    end
    if incompatible then special=true end
    local groups,order={},{}
    local function group(k,slot)
        if not groups[k] then groups[k]={lead=slot,members=""} order[#order+1]=k end
        groups[k].members=groups[k].members..tostring(slot)
    end
    if reunion or special then
        local lead=incompatible and combat or special and members[1] and picks[1] and 1 or slots[1]
        groups.all={lead=lead,members=""}
        order={"all"}
        for _,slot in ipairs(slots) do group("all",slot) end
    else
        local hasCombat=false
        for _,slot in ipairs(slots) do
            if Sync.routeKind(picks[slot].room,picks[slot].rew)=="combat" then hasCombat=true end
        end
        for _,slot in ipairs(slots) do
            group(hasCombat and Sync.routeKind(picks[slot].room,picks[slot].rew) or "all",slot)
        end
    end
    local plans={}
    for _,k in ipairs(order) do
        local g=groups[k]
        local p=copyMsg(picks[g.lead])
        p.e,p.members,p.lead,p.split,p.special="idplan",g.members,g.lead,#order>1,special
        if special and members[1] then p.lead=1 end
        plans[#plans+1]=p
    end
    return plans
end

function Sync.sendIndependentEncounter(plan,d,room,enc)
    if not enc or not enc.Name then return end
    Sync.indGeneratingDepth=d+1
    local spec=encounterSpec(enc)
    Sync.indGeneratingDepth=nil
    spec.e,spec.run,spec.fd,spec.rn="idenc",Sync.route.runId,d,room.Name
    spec.fp=room.Flipped
    enc.MPHost={key=encKey(spec.run,d+1,room.Name,enc.Name),cr=spec.cr,sm=spec.sm,extra=spec.extra,roster=spec.roster,scale=spec.scale}
    plan.encSpec=spec
    Net.sendEvent(copyMsg(spec))
end

function Sync.validPick(msg)
    return type(msg.fd)=="number" and msg.fd>=1 and msg.fd<=200 and msg.fd%1==0
        and type(msg.room)=="string" and RoomData and type(RoomData[msg.room])=="table"
end

function Sync.independentEvent(from,msg)
    if msg.e=="idready" then
        if Net.isHost() and cfg().IndependentDoorRewards==true and Net.players[from] then
            Sync.indReady=Sync.indReady or {}
            Sync.indReady[from]=now()
        end
        return
    end
    if not Sync.independent() or msg.run~=Sync.route.runId or not Net.players[from] and from~=me()
        or type(msg.fd)~="number" or msg.fd%1~=0 or msg.fd<1 or msg.fd>200 then return end
    local d=msg.fd
    if msg.e=="idpick" then
        if not Net.isHost() or not Sync.validPick(msg) then return end
        local r=Sync.remote[from]
        if from~=me() and (not r or r.fr~=runTag() or (r.dp~=d and r.dp~=d-1) or r.dead or r.dn) then return end
        Sync.indRounds=Sync.indRounds or {}
        local round=Sync.indRounds[d] or {picks={},at=now()}
        Sync.indRounds[d]=round
        if round.plans then return end
        round.picks[from]=copyMsg(msg)
    elseif msg.e=="idplan" then
        if from~=1 or not Sync.validPick(msg) or type(msg.members)~="string" or not msg.members:match("^[1-4]+$")
            or type(msg.lead)~="number" or not msg.members:find(tostring(msg.lead),1,true) then return end
        if not msg.members:find(tostring(me()),1,true) then return end
        Sync.indPlans=Sync.indPlans or {}
        if Sync.indPlans[d+1] then return end
        Sync.indPlans[d+1]=copyMsg(msg)
        -- The legacy exceptional-room path reads the ordinary host exit.
        if msg.special and not Net.isHost() then
            local ex=copyMsg(msg)
            ex.e,ex.tg,ex.ef="exit",true,true
            Sync.hostRoute.exits[d]=ex
        end
    else
        local p=Sync.groupPlan(d+1)
        if not p or Sync.roomLeader(d+1)~=from then return end
        if msg.e=="idenc" and msg.rn==p.room and type(msg.en)=="string" and EncounterData and EncounterData[msg.en] then
            p.encSpec=copyMsg(msg)
            p.flip=msg.fp
        elseif msg.e=="idseed" and msg.room==p.room and type(msg.s)=="number" then
            p.seed,p.flip=msg.s,msg.fp
        end
    end
end

function Sync.independentDoor(door)
    return usableDoor(door) and not door.ReturnToPreviousRoom and not door.ReturnToPreviousRoomName
        and not door.EncounterCost and not (not MP_Party.down and door.HealthCost and door.HealthCost >= (CurrentRun.Hero.Health or 0)) and not (type(CheckSpecialDoorRequirement)=="function" and CheckSpecialDoorRequirement(door)~=nil)
        and door.Room.Name and not CurrentRun.CurrentRoom.SkipLoadNextMap
end

function Sync.independentPick(door)
    if not Sync.independentHere() or not Net.isActive() or not Sync.independentDoor(door)
        or not exitsReady(CurrentRun.CurrentRoom) then return false end
    local d=depth()
    if Sync.groupPlan(d+1) or Sync.indPick and Sync.indPick.d==d and Sync.indPick.ref==CurrentRun.CurrentRoom then return true end
    local msg=roomSpec(door.Room)
    msg.e,msg.run,msg.fd="idpick",Sync.route.runId,d
    Sync.indPick={d=d,door=door,ref=CurrentRun.CurrentRoom,msg=msg,sentAt=now()}
    if Net.isHost() then Sync.independentEvent(me(),msg) else Net.sendEvent(copyMsg(msg)) end
    notify("Door selected - waiting for the party","independent")
    return true
end

-- Retain all reward fields chosen on this world, without running a second god
-- selection (which could consume a keepsake or pick a different deity).
function Sync.independentRoom(door,plan)
    local old,here=door.Room,CurrentRun.CurrentRoom
    if plan.special then
        if sameRoom(old,plan) then return true end
        local s=copyMsg(plan)
        s.ef=true
        local r,ok=buildRoom(s,depth()+1,here.NextRoomOverrides,{door=door,old=old,chosen=matchedRewards(door)})
        if not r or not ok then return false end
        door.Room=r
        forgetRoom(here,old)
        recordDoorRoom(here,door,r)
        return true
    end
    if old.Name==plan.room and (old.UseOptionalOverrides==true)==(plan.uo==true) then
        applyFlags(old,plan.fl)
        return true
    end
    local r=CreateRoom(RoomData[plan.room],{SkipChooseReward=true,SkipChooseEncounter=true,
        RewardStoreName=old.RewardStoreName,RoomOverrides=here.NextRoomOverrides})
    if type(r)~="table" then return false end
    applyFlags(r,plan.fl)
    if plan.uo and type(r.OptionalOverrides)=="table" then
        r.UseOptionalOverrides=true
        for k,v in pairs(r.OptionalOverrides) do r[k]=v end
    end
    -- The canonical map must not inherit the other room's no-reward flag,
    -- shop stock, encounters, or scripts. Only the chosen reward moves.
    local source=old
    if Sync.routeKind(old.Name,old.ChosenRewardType)~=Sync.routeKind(plan.room,plan.rew) then
        -- An unready player assigned on timeout may have only a shop or
        -- story door here; those rewards cannot spawn in a combat room.
        local spec=copyMsg(plan)
        spec.ef=true
        local ok=giveReward(r,spec,{door=door,old=old,chosen=matchedRewards(door)})
        if not ok then forgetRoom(here,r) return false end
        source=nil
    end
    if source then
        for _,k in ipairs({"ChosenRewardType","ForceLootName","Reward","RewardStoreName","RewardOverrides",
            "ForcedBoonNames","ForceBoonChosenTrait","IgnoreForceLootName","ForcedReward","RewardPreviewOverride"}) do r[k]=source[k] end
    end
    if r.ChosenRewardType and r.ChosenRewardType~="Shop" and r.ChosenRewardType~="Story" then r.NoReward=nil end
    door.Room=r
    forgetRoom(here,old)
    recordDoorRoom(here,door,r)
    return true
end

function Sync.localDoor(plan)
    if not CurrentRun or not CurrentRun.CurrentRoom or not exitsReady(CurrentRun.CurrentRoom) then return end
    local fallback
    for _,door in ipairs(offeredDoors()) do
        if Sync.independentDoor(door) then
            if not plan or Sync.routeKind(door.Room.Name,door.Room.ChosenRewardType)==Sync.routeKind(plan.room,plan.rew) then return door end
            fallback=fallback or door
        end
    end
    return fallback
end

function Sync.independentTick()
    if not Net.isActive() and not Net.isReconnecting() then Sync.indStart=nil Sync.indReady=nil end
    if Net.isActive() and Sync.indStart then
        local start=Sync.indStart
        if start.done or not CurrentHubRoom or now()-start.at>Sync.INDEPENDENT_WAIT+15 then
            Sync.indStart=nil
        elseif Net.isHost() then
            local all=true
            for slot,r in pairs(Net.players) do
                if slot~=me() and not (Sync.indReady and Sync.indReady[slot] and now()-Sync.indReady[slot]<Sync.INDEPENDENT_WAIT+15) then all=false end
            end
            if all or now()-start.at>=Sync.INDEPENDENT_WAIT then
                start.done=true
                Sync.indReady={}
                thread(function() start.base(start.usee,table.unpack(start.args,1,start.args.n)) end)
            end
        elseif Sync.hostRoute.start and Sync.hostRoute.runId~=start.oldRun and hostOnRun(Sync.hostRoute.runId) then
            local biome=Sync.hostRoute.start.room and Sync.hostRoute.start.room:match("^(%a)_")
            local own=start.args[1] and start.args[1].StartingBiome or "F"
            start.done=true
            if biome and biome~=own then
                notify("The party chose the other route - select its entrance","independent")
            else thread(function() start.base(start.usee,table.unpack(start.args,1,start.args.n)) end) end
        end
    end
    if not Sync.independent() or not Net.isActive() or not inRun() or not CurrentRun or CurrentRun.Hero.IsDead then return end
    local d=depth()
    if Net.isHost() and Sync.indRounds then
        -- All live members at this barrier participate, not only those in
        -- the host's current room. The previous plan identifies reunion.
        for fd,round in pairs(Sync.indRounds) do
            if not round.plans then
                local members,all={},true
                for slot=1,(Net.MAX_PLAYERS or 4) do
                    local r=Sync.remote[slot]
                    if slot==me() and d==fd or Net.players[slot] and round.picks[slot] or Net.players[slot] and r and r.ir and not r.dead
                        and r.fr==runTag() and (r.dp==fd or r.dp==fd-1) and now()-(r.t or 0)<15 then
                        members[slot]=true
                        if not round.picks[slot] and not (slot==me() and MP_Party.down or r and r.dn) then all=false end
                    end
                end
                if now()-round.at>=Sync.INDEPENDENT_WAIT and d==fd and not round.picks[me()] and not MP_Party.down then
                    local door=Sync.localDoor()
                    if door and Sync.safeToMove() then Sync.independentPick(door) end
                end
                -- Keep a late room participant in this barrier; only allow
                -- timed-out players to leave on a default door when one exists.
                if all or now()-round.at>=Sync.INDEPENDENT_WAIT then
                    local old=Sync.groupPlan(fd)
                    local plans=Sync.routePlans(round.picks,members,old and old.split)
                    if #plans>0 then
                        for slot in pairs(members) do
                            if not round.picks[slot] then
                                local chosen
                                for _,p in ipairs(plans) do
                                    if Sync.routeKind(p.room,p.rew)=="combat" then chosen=p break end
                                end
                                chosen=chosen or plans[1]
                                chosen.members=chosen.members..tostring(slot)
                            end
                        end
                        round.plans=plans
                        for _,p in ipairs(plans) do Sync.independentEvent(1,p) Net.sendEvent(copyMsg(p)) end
                    end
                end
            end
        end
    end
    if Sync.indPlans then for fd in pairs(Sync.indPlans) do if fd<d-2 then Sync.indPlans[fd]=nil end end end
    if Sync.indRounds then for fd in pairs(Sync.indRounds) do if fd<d-2 then Sync.indRounds[fd]=nil end end end
    local plan=Sync.groupPlan(d+1)
    local pick=Sync.indPick
    if not plan and pick and pick.d==d and pick.ref==CurrentRun.CurrentRoom and pick.msg
        and not Net.isHost() and now()-(pick.sentAt or 0)>2 then
        pick.sentAt=now()
        Net.sendEvent(copyMsg(pick.msg))
    end
    if plan and not pick and not Sync.goingThrough and (MP_Party.down or Sync.safeToMove()) then
        local door=Sync.localDoor(plan)
        if door then pick={d=d,door=door,ref=CurrentRun.CurrentRoom} Sync.indPick=pick end
    end
    if pick and (pick.ref~=CurrentRun.CurrentRoom or pick.d~=d) then Sync.indPick=nil return end
    if not plan or not pick or Sync.goingThrough then return end
    if not (MP_Party.down or Sync.safeToMove()) or not exitsReady(CurrentRun.CurrentRoom) or not Sync.independentDoor(pick.door) then return end
    if Sync.roomLeader(d+1)~=me() and (plan.special and not encFor(d) or not plan.special and not plan.encSpec) then
        -- Entrance generation is leader-first. Its encounter is sent during
        -- LeaveRoom before map load; then the other worlds use it.
        plan.waitAt=plan.waitAt or now()
        if now()-plan.waitAt<Sync.INDEPENDENT_WAIT then return end
    end
    if MP_Party.down and pick.door.HealthCost then pick.door.HealthCost=nil end
    if not Sync.independentRoom(pick.door,plan) then return end
    if Sync.roomLeader(d+1)~=me() and plan.encSpec then
        pick.door.Room.Encounter=nil
        pick.door.Room.Flipped=plan.flip
    end
    Sync.indPick=nil
    goThrough(pick.door)
end

function Sync.independentStart(base,usee,...)
    if not CurrentHubRoom or not Net.isActive() or Net.count()<2 or cfg().FollowHostRoute==false then return false end
    local h=Sync.remote[1]
    local enabled=Net.isHost() and cfg().IndependentDoorRewards==true or not Net.isHost() and h and h.imode
    if not enabled or not Net.isHost() and h and h.ir then return false end
    Sync.indStart={base=base,usee=usee,args=table.pack(...),at=now(),oldRun=Sync.hostRoute.runId}
    if not Net.isHost() then Net.sendEvent({e="idready"}) end
    if type(usee)=="table" and usee.ObjectId then pcall(UseableOn,{Id=usee.ObjectId}) end
    notify("Ready to depart - waiting for the party","independent")
    return true
end

-- ------------------------------------------------------- voting on the route
--
-- Optional (the host's RouteVote setting). Using a door is a vote for it, and
-- using another door changes the vote. Friends' votes travel as the same
-- "pick" event as before, so nothing else is needed from them; the host counts
-- and tells everyone who has voted ("votes"). The party leaves once every
-- standing player in the room has voted: the door with the most votes wins,
-- and a tie is drawn by lot. A single door waits for everyone in the same way.
-- Whoever has used a door is ready. The party goes as soon as all are ready. Only after a while can the host go ahead without the missing
-- ones, by using a door three times. Nothing is charged or opened before that.
Sync.VOTE_READY = 0.5
Sync.VOTE_DRAW = 1.6    -- how long a tie is announced
Sync.VOTE_INSIST = 30   -- no going ahead without the others before this
-- A player who never votes can hold up a party that has a majority this long.
Sync.VOTE_LAST = 120

local REWARDS = { MaxHealthDrop="Life", MaxManaDrop="Magick", RoomMoneyDrop="Gold", StackUpgrade="Pom of Power",
	WeaponUpgrade="Daedalus Hammer", HermesUpgrade="Hermes", SpellDrop="Selene", TalentDrop="Path of Stars",
	Devotion="Trial", Shop="Charon's shop", MetaCurrencyDrop="Bones", MetaCardPointsCommonDrop="Ashes",
	GiftDrop="Nectar", MemPointsCommonDrop="Psyche", Story="Someone to meet", TrialUpgrade="Chaos",
	MetaCardPointsCommonBigDrop="Ashes", MetaCurrencyBigDrop="Bones", MemPointsCommonBigDrop="Psyche", RoomMoneyBigDrop="Gold",
	MaxHealthDropBig="Life", MaxManaDropBig="Magick" }
function Sync.doorLabel(room)
	if type(room)=="table" and room.Name=="C_Boss01" then return "Zagreus Contract" end
	if type(room) ~= "table" then return "a door" end
	local kind, god = room.ChosenRewardType, room.ForceLootName
	if kind == "Boon" and type(god) == "string" then return (god:gsub("Upgrade$", "")) end
	if REWARDS[kind] then return REWARDS[kind] end
	if type(kind) == "string" then
		return (kind:gsub("Drop$", ""):gsub("(%l)(%u)", "%1 %2"))
	end
	return "a door"
end

-- Who has to vote: standing, in this very room, and heard from lately.
local function voters()
	local list, d, map, t = {}, depth(), currentMap(), now()
	if not MP_Party.down then list[1] = 1 end
	for slot, r in pairs(Sync.remote) do
		if Net.players[slot] and r.ir and not r.dead and not r.dn and r.fr == runTag() and r.dp == d and r.m == map
			and t - (r.t or 0) < Sync.DOOR_WAIT_HEARD then list[#list + 1] = slot end
	end
	table.sort(list)
	return list
end

-- A Chaos gate that costs health takes it from everyone who goes in, and only
-- then. Whoever has more than it costs can vote for it; that alone takes nothing.
-- The party can go there only while everyone standing could pay, so votes for it
-- never win while one of them can't.
function Sync.canPay(slot, door)
	local cost = tonumber(door.HealthCost) or 0
	local r = Sync.remote[slot]
	-- each world has a price of its own
	if slot ~= 1 and r and cost > 0 and tonumber(r.gc) then cost = tonumber(r.gc) end
	if cost <= 0 then return true end
	local hp = slot == 1 and CurrentRun.Hero.Health or r and r.hp
	return hp ~= nil and hp > cost
end
function Sync.cantPay(door)
	local list = {}
	if (tonumber(door.HealthCost) or 0) > 0 then
		for _, slot in ipairs(voters()) do if not Sync.canPay(slot, door) then list[#list + 1] = slot end end
	end
	return list
end
local function allCanPay(door) return #Sync.cantPay(door) == 0 end
function Sync.cantPayText(door)
	local names = {}
	for _, slot in ipairs(Sync.cantPay(door)) do names[#names + 1] = playerName(slot) end
	return #names > 0 and table.concat(names, ", ") .. " can't pay for the gate" or nil
end
-- What this player's own gate here costs (it goes out with the health).
function Sync.gateCost()
	for _, door in ipairs(offeredDoors()) do
		if tonumber(door.HealthCost) then return tonumber(door.HealthCost) end
	end
end

-- Too little health for a gate: her own game says so by itself (it won't let her
-- through either). For a friend's too little health the host is told.
function Sync.tooDear(door)
	return type(door) == "table" and door.ReadyToUse and (tonumber(door.HealthCost) or 0) > 0 and exitsReady(CurrentRun.CurrentRoom)
		and type(CheckSpecialDoorRequirement) == "function" and CheckSpecialDoorRequirement(door) ~= nil
end
function Sync.friendCantPay(door)
	return Net.isHost() and Sync.route.runId and usableDoor(door) and exitsReady(CurrentRun.CurrentRoom) and Sync.cantPayText(door) or nil
end

-- a door one can vote for
local function votable(door)
	return usableDoor(door) and door.EncounterCost == nil and not Sync.isAutoDoor(door) and not (MP_Contract and MP_Contract.block(door))
end

function Sync.votingHere()
	if Sync.independentHere() or not Net.isHost() or not Net.isActive() or cfg().RouteVote ~= true or not Sync.route.runId or not inRun() then return false end
	if #voters() < 2 then return false end
	local n = 0
	for _, door in ipairs(offeredDoors()) do if votable(door) then n = n + 1 end end
	return n > 0, n == 1
end

-- What settles a vote (the host's RouteVoteRule): the "most" votes, with a tie
-- drawn by lot; "all" must want the same door; or the "host" has the say.
Sync.VOTE_RULES = { most = true, all = true, host = true }
local function voteRule()
	local r = cfg().RouteVoteRule
	return Sync.VOTE_RULES[r] and r or "most"
end

local function tellVotes(v)
	local m = { e = "votes", run = Sync.route.runId, fd = v.d, n = v.count, of = v.of, st = v.state, cp = v.cant, one = v.one }
	-- whoever has voted is ready
	local ready = {}
	for slot, x in pairs(v.by) do m["p" .. slot], ready[slot] = Sync.doorLabel(x.room), true end
	for slot in pairs(ready) do m["r" .. slot] = true end
	Sync.voted = { d = v.d, run = m.run, by = {}, ready = ready, n = v.count, of = v.of, state = v.state, cant = v.cant, one = v.one }
	for slot, x in pairs(v.by) do Sync.voted.by[slot] = Sync.doorLabel(x.room) end
	Net.sendEvent(m)
end

function Sync.onVotes(m)
	if m.run ~= Sync.route.runId or m.fd ~= depth() then return end
	local v = { d = m.fd, run = m.run, by = {}, ready = {}, n = tonumber(m.n) or 0, of = tonumber(m.of) or 0,
		state = type(m.st) == "string" and m.st:sub(1, 80) or nil, cant = type(m.cp) == "string" and m.cp:sub(1, 120) or nil, one = m.one == true or nil }
	for slot = 1, Net.MAX_PLAYERS do
		local s = m["p" .. slot]
		if type(s) == "string" then v.by[slot] = s:sub(1, 40) end
		if m["r" .. slot] == true then v.ready[slot] = true end
	end
	Sync.voted = v
end

-- What slot voted for in this room, for the party panel.
function Sync.voteOf(slot)
	local v = Sync.voted
	return v and v.run == Sync.route.runId and inRun() and v.d == depth() and v.by[slot] or nil
end

function Sync.isReady(slot)
	local v = Sync.voted
	return v and v.run == Sync.route.runId and inRun() and v.d == depth() and v.ready ~= nil and v.ready[slot] == true
end

local function ballot()
	local room = CurrentRun.CurrentRoom
	local v = Sync.vote
	if not v or v.here ~= room then
		v = { here = room, d = depth(), by = {}, count = 0, of = 0, first = now() }
		Sync.vote = v
	end
	local _, one = Sync.votingHere()
	v.one = one or nil
	return v
end

-- those who voted
local function said(v)
	local n = 0
	for slot = 1, Net.MAX_PLAYERS do if v.by[slot] then n = n + 1 end end
	return n
end

function Sync.castVote(slot, door)
	local v = ballot()
	local t = now()
	local old = v.by[slot]
	if old and old.door == door and old.room == door.Room then
		old.times = t - old.last < 8 and old.times + 1 or 1
		old.last = t
		if slot == 1 and old.times >= 3 and t - v.first > Sync.VOTE_INSIST then v.force = true end
		return
	end
	v.by[slot] = { door = door, room = door.Room, times = 1, last = t }
	v.since, v.force, v.draw, v.state = nil, nil, nil, nil
	v.count, v.of = said(v), #voters()
	logLine(("%s voted for %s, %s (%d of %d)"):format(playerName(slot), Sync.doorLabel(door.Room), tostring(door.Room.Name), v.count, v.of))
	tellVotes(v)
end

-- One of n, by lot (not with the game's own dice, which every world throws alike).
function Sync.lot(n) return math.floor(now() * 1000) % n + 1 end

-- The gate was voted for, but someone can't pay: that vote has failed. Everyone
-- reads who it was and votes again, and the gate takes no votes until all could pay.
function Sync.gateFails(v, need)
	local gate, votes, best = nil, {}, 0
	for _, x in pairs(v.by) do
		votes[x.door] = (votes[x.door] or 0) + 1
		best = math.max(best, votes[x.door])
		if not allCanPay(x.door) then gate = x.door end
	end
	if not gate or votes[gate] < best then return false end
	local alone = true
	for door, n in pairs(votes) do if door ~= gate and n == best then alone = false end end
	for _, slot in ipairs(need) do
		-- still to come: only from who can't vote for it anyway
		if not v.by[slot] and (Sync.canPay(slot, gate) or not alone) then return false end
	end
	local why = Sync.cantPayText(gate) .. " - vote again"
	Sync.vote, Sync.gateShut = nil, v.here
	logLine(why)
	return why
end
function Sync.gateIsShut(door)
	return Sync.gateShut ~= nil and CurrentRun and Sync.gateShut == CurrentRun.CurrentRoom and Sync.cantPayText(door) or nil
end

-- The winning door: the most votes. Several that are level are drawn by lot.
function Sync.voteWinner(v)
	local tally, best, level = {}, 0, {}
	for _, x in pairs(v.by) do
		if allCanPay(x.door) then
			tally[x.door] = (tally[x.door] or 0) + 1
			best = math.max(best, tally[x.door])
		end
	end
	local seen = {}
	for slot = 1, Net.MAX_PLAYERS do
		local x = v.by[slot]
		if x and best > 0 and tally[x.door] == best and not seen[x.door] then seen[x.door] = true level[#level + 1] = x.door end
	end
	if #level == 0 then return nil end
	return level[#level > 1 and Sync.lot(#level) or 1], #level > 1
end

-- Everyone has voted. True while the rule keeps the party here.
local function undecided(v)
	local rule, kinds = voteRule(), {}
	if v.force then return false end
	if rule == "all" then
		local n = 0
		for _, x in pairs(v.by) do if not kinds[x.door] then kinds[x.door], n = true, n + 1 end end
		if n > 1 then
			if v.state ~= "No agreement yet" then v.state = "No agreement yet" tellVotes(v) end
			return true
		end
	end
	if v.state and not v.draw then v.state = nil tellVotes(v) end
	return false
end

-- The whole party chose, so nobody is named: everyone reads the same line.
function Sync.chosenText(label)
	return type(label) == "string" and #label > 0 and #label < 60 and "Room selected - " .. label or "Room selected"
end

-- It takes the place of "Everyone has voted" at the top of the screen.
Sync.CHOSEN_SHOWN = 6
Sync.CHOSEN_PAUSE = 0.3 -- it stays up while the party leaves
function Sync.setChosen(run, d, label)
	Sync.chosenFor = run .. "|" .. d
	Sync.chosen = { run = run, d = d, t = now(), text = Sync.chosenText(label) }
	logLine(Sync.chosen.text)
end

local function announce(door)
	local _, one = Sync.votingHere()
	local label = not one and guard("doorLabel", Sync.doorLabel, door.Room) or nil
	Net.sendEvent({ e = "chosen", run = Sync.route.runId, fd = depth(), lb = label })
	Sync.setChosen(Sync.route.runId, depth(), label)
end

function Sync.voteTick()
	local v = Sync.vote
	if not v then return end
	local room = inRun() and CurrentRun.CurrentRoom or nil
	if room ~= v.here or room.Leaving or doorInUse() then Sync.vote = nil return end
	if not Sync.votingHere() then
		-- switched off, or only one player or door left: the vote on record decides
		local door = Sync.voteWinner(v)
		Sync.vote = nil
		if door and votable(door) and allCanPay(door) then
			Sync.picked = { door = door, room = room, from = 1, t = now(), voted = true }
			announce(door)
		end
		tellVotes({ d = depth(), by = {}, count = 0, of = 0 })
		return
	end
	-- a reroll changes what was voted for, and those who fell or left have no say
	local need, may, changed = voters(), {}, false
	-- another way out opened (a Chaos gate): now there is something to vote on
	local _, one = Sync.votingHere()
	if (one or nil) ~= v.one then v.one, changed = one or nil, true end
	for _, slot in ipairs(need) do may[slot] = true end
	for slot, x in pairs(v.by) do
		if not may[slot] or x.door.Room ~= x.room or not votable(x.door) or not Sync.canPay(slot, x.door) then v.by[slot], changed = nil, true end
	end
	if v.draw and not (votable(v.draw.door) and allCanPay(v.draw.door)) then v.draw, v.state, changed = nil, nil, true end
	-- everyone reads why a gate that was voted for can't win
	local cant
	for slot = 1, Net.MAX_PLAYERS do if v.by[slot] then cant = cant or Sync.cantPayText(v.by[slot].door) end end
	if cant ~= v.cant then v.cant, changed = cant, true end
	local n = said(v)
	if changed or n ~= v.count or #need ~= v.of then
		v.count, v.of, v.since, v.force = n, #need, nil, nil
		tellVotes(v)
	end
	if not next(v.by) or Sync.doorBlockReason(true) or not exitsReady(room) then v.since, v.most = nil, nil return end
	local t = now()
	local failed = Sync.gateFails(v, need)
	if failed then
		v = ballot()
		v.of, v.state = #need, failed
		tellVotes(v)
		return
	end
	if n < #need and not v.force then
		v.most = voteRule() ~= "all" and n * 2 > #need and (v.most or t) or nil
		if not v.most or t - v.most < Sync.VOTE_LAST then v.since = nil return end
	end
	local door, tie = Sync.voteWinner(v)
	if voteRule() == "host" and v.by[1] and may[1] and allCanPay(v.by[1].door) then door, tie = v.by[1].door, false end
	if undecided(v) or not door then v.since = nil return end
	if tie then
		if not v.draw then
			v.draw = { door = door, t = t }
			v.state = "A tie - Door selected at random"
			tellVotes(v)
		end
		if t - v.draw.t < Sync.VOTE_DRAW then return end
		door = v.draw.door
	else
		v.since = v.since or t
		if t - v.since < (v.force and 0 or Sync.VOTE_READY) then return end
	end
	Sync.vote = nil
	logLine("The party chose " .. Sync.doorLabel(door.Room) .. (tie and " (tie)" or ""))
	Sync.picked = { door = door, room = room, from = 1, t = t, voted = true }
	announce(door)
end

-- One line for the notice at the top of the screen.
function Sync.voteText()
	local c = Sync.chosen
	if c and c.run == Sync.route.runId and inRun() and c.d == depth() and now() - c.t < Sync.CHOSEN_SHOWN then return c.text end
	local v = Sync.voted
	if not v or v.n < 1 and not v.state or v.run ~= Sync.route.runId or not inRun() or v.d ~= depth() or CurrentRun.CurrentRoom.Leaving then return nil end
	if v.state then return v.state end
	if v.cant then return ("Route vote - %d of %d. %s"):format(v.n, v.of, v.cant) end
	if v.one then return v.n >= v.of and "Everyone is ready" or ("Ready - %d of %d"):format(v.n, v.of) end
	if v.n >= v.of then return "Everyone has voted" end
	return ("Route vote - %d of %d"):format(v.n, v.of)
end

-- Host: its own door use is a vote too. True when the door isn't used now.
function Sync.hostVotes(door)
	if Sync.goingThrough == door or not Sync.votingHere() or not votable(door) or not exitsReady(CurrentRun.CurrentRoom) then return false end
	if type(CheckSpecialDoorRequirement) == "function" and CheckSpecialDoorRequirement(door) ~= nil then return false end
	local shut = Sync.gateIsShut(door)
	if shut then notify(shut, "door") return true end
	Sync.castVote(1, door)
	return true
end

-- Friend: true when the door was passed on to the host instead of used here.
local lastPick = 0
function Sync.pickDoor(door)
	if Sync.independentHere() or Net.isHost() or not Net.isActive() or not following() or not inRun() or cfg().AnyonePicksDoor == false then return false end
	if guard("isAutoDoor", Sync.isAutoDoor, door) then return false end
	local d = depth()
	local room = CurrentRun.CurrentRoom
	local h = Sync.remote[1]
	if exitFor(d) or not hostOnRun(Sync.route.runId) or not h or h.dp ~= d or h.m ~= currentMap() then return false end
	-- a door that can't be used says so itself
	if not usableDoor(door) or not exitsReady(room) then return false end
	if type(CheckSpecialDoorRequirement) == "function" and CheckSpecialDoorRequirement(door) ~= nil then return false end
	local t = now()
	if t - lastPick < 1 then return true end
	lastPick = t
	Net.sendEvent({ e = "pick", run = Sync.route.runId, fd = d, rev = ((Sync.hostRoute.doorsDone or {})[d] or {}).rev, id = door.MPHostId or door.ObjectId,
		rn = door.Room.Name, rew = door.Room.ChosenRewardType, god = door.Room.ForceLootName })
	Sync.myPick = { d = d, t = t }
	if not Sync.voteRules then notify("Room selected", "door")
	elseif #offeredDoors() > 1 then notify("You voted for " .. Sync.doorLabel(door.Room), "door") end
	return true
end

-- Host: the door here a friend means.
local function pickedDoor(msg)
	local offered = MapState and MapState.OfferedExitDoors
	local door = type(offered) == "table" and offered[msg.id] or nil
	if type(door) == "table" and type(door.Room) == "table" and door.Room.Name == msg.rn then return door end
	local same = type(door) == "table" and type(door.Room) == "table" and door or nil
	for _, other in ipairs(offeredDoors()) do
		local r = other.Room
		if type(r) == "table" and r.Name == msg.rn and r.ChosenRewardType == msg.rew
			and (msg.god == nil or r.ForceLootName == msg.god) then return other end
	end
	-- the same door, though it reads differently on the friend's screen
	return same
end

function Sync.onPick(from, msg)
	if not Net.isHost() or msg.run ~= Sync.route.runId or not inRun() or CurrentRun.Hero.IsDead or msg.fd ~= depth() then return end
	local mark=Sync.route.doorsDone[depth()]
    if mark and mark.rev and msg.rev~=mark.rev then
        Net.sendEvent({e="pickNo",to=from,why="The exits changed. Choose again"})
        return
    end
    local why
    local door = pickedDoor(msg)
    if MP_Contract then why = MP_Contract.block(door) end
	if cfg().AnyonePicksDoor == false and cfg().RouteVote ~= true then
		why = "Only " .. playerName(1) .. " picks doors in this lobby"
	elseif not door or door.EncounterCost ~= nil then
		why = "Only " .. playerName(1) .. " can open that door"
	end
	if why then
		Net.sendEvent({ e = "pickNo", to = from, why = why })
		return
	end
	if Sync.votingHere() then
		local shut = Sync.gateIsShut(door)
		if votable(door) and Sync.canPay(from, door) and not shut then Sync.castVote(from, door)
		else
			Net.sendEvent({ e = "pickNo", to = from, why = shut or not Sync.canPay(from, door) and "You don't have the health for that gate"
				or "Only " .. playerName(1) .. " can open that door" })
		end
		return
	end
	local poor = Sync.cantPayText(door)
	if poor then
		Net.sendEvent({ e = "pickNo", to = from, why = poor })
		return
	end
	-- the first to pick decides
	if Sync.picked and Sync.picked.room == CurrentRun.CurrentRoom and now() - Sync.picked.t < Sync.PICK_KEEP then return end
	Sync.picked = { door = door, room = CurrentRun.CurrentRoom, from = from, t = now() }
	logLine(playerName(from) .. " picked the door to " .. tostring(door.Room.Name))
end

Sync.PICK_KEEP = 30
function Sync.hostFollowsPick()
    if Sync.independentHere() then return end
	local p = Sync.picked
	if not p then return end
	local room = inRun() and CurrentRun.CurrentRoom or nil
	if not Net.isHost() or room ~= p.room or room.Leaving or CurrentRun.Hero.IsDead or now() - p.t > Sync.PICK_KEEP then
		Sync.picked = nil
		return
	end
	if doorInUse() or p.voted and now() - p.t < Sync.CHOSEN_PAUSE then return end
	if not exitsReady(room) or not usableDoor(p.door) then
		if not p.told then
			p.told = true
			notify("Room selected. Finish here to go on", "door")
			if not p.voted then Net.sendEvent({ e = "pickNo", to = p.from, why = "Waiting for " .. playerName(1) .. " to finish here" }) end
		end
		return
	end
	local reason = Sync.doorBlockReason(true)
	if reason then
		if not p.waits then
			p.waits = true
			Net.sendEvent({ e = "pickNo", to = p.from, why = reason })
		end
		return
	end
	if not Sync.safeToMove() then return end
	Sync.picked = nil
	if not p.voted then notify("Room selected", "door") end -- a vote said so when it ended
	goThrough(p.door)
end

-- Friend: the host has gone through a door, so this world follows.
Sync.FOLLOW_AFTER = 0.4
function Sync.followThrough()
	if Sync.independentHere() or Net.isHost() or not Net.isActive() or cfg().MoveTogether == false or not following() or not inRun() then return end
	local room = CurrentRun.CurrentRoom
	if room.Leaving or CurrentRun.Hero.IsDead then return end
	local d = depth()
	local ex = exitFor(d)
	if not ex then return end
	local t = now()
	if t - (ex.at or 0) < (ex.tg and 0 or Sync.FOLLOW_AFTER) or t - (room.MPFollowed or 0) < 6 or doorInUse() then return end
	if not exitsReady(room) then
		if t - (ex.at or 0) > 4 and not ex.told then
			ex.told = true
			notify("The party went on. Finish here to follow", "door")
		end
		return
	end
	if Sync.doorBlockReason(true) or not Sync.safeToMove() then return end
	local door = doorFor(ex, d)
	if not usableDoor(door) then
		door = nil
		for _, other in ipairs(offeredDoors()) do
			if usableDoor(other) and other.EncounterCost == nil then door = other break end
		end
	end
	if not door then return end
	room.MPFollowed = t
	-- too little health for the gate the others went through: this player isn't
	-- left behind for it
	if door.HealthCost ~= nil and door.HealthCost >= (CurrentRun.Hero.Health or 0) then door.HealthCost = nil end -- (a cost of 0 bars a fallen player, too)
	goThrough(door)
end

-- --------------------------------------------------- joining a run in progress
--
-- A run that began before its player opened a lobby used to stay unshared for
-- good: friends saw each other, but everyone fought their own enemies and
-- took their own doors. Now, once the host's room is won (or has no fight):
--   * the host's run becomes a shared one from this room on (Sync.adoptRun);
--   * the host tells everyone who isn't in it what its room is ("bring");
--   * a friend in a run of their own is moved into that room, with their own
--     boons and health; a friend in the Crossroads heads out straight into it.
-- Rooms count from the host's, whatever a friend played before: a run's
-- MPDepth is added to the game's own count (GetRunDepth, RunLogic.lua:1883).

Sync.BRING_EVERY = 1.5
Sync.BRING_FRESH = 5
Sync.STRAY_WAIT = 35 -- a friend of the same run who's still elsewhere after this long is brought along
Sync.JOIN_WAIT = 12 -- how long the host's doors wait for a friend on their way in

-- The host's room is won, or never had a fight.
function Sync.roomSettled(room)
	if type(room) ~= "table" or room.Leaving or requiredLeft() > 0 then return false end
	-- rooms whose fights can't be skipped by someone who comes in later
	if room.MultipleEncountersData or room.CageRewards then return false end
	local enc = room.Encounter
	if type(enc) ~= "table" then return true end
	local data = EncounterData and EncounterData[enc.Name]
	local kind = enc.EncounterType or (type(data) == "table" and data.EncounterType) or nil
	if kind == "NonCombat" then return true end
	if not Sync.forceable(enc, room) then return false end
	return (room.ExitsUnlocked or enc.Completed) and true or false
end

-- Host: friends in the lobby who aren't in this run.
-- Keep the usual grace period for living players finishing rewards.
-- A downed player cannot land the last hit and can miss the boss exit.
function Sync.strayDelay(r,here,d)
    if r.dn and not r.nr and r.dp==d-1 and type(r.m)=="string" and type(here)=="string" then
        local biome=r.m:match("^([A-Z])_Boss%d+$")
        if biome and here:match("^"..biome.."_PostBoss%d+$") then return 3 end
    end
    return Sync.STRAY_WAIT
end

function Sync.outsiders()
	local list, t = {}, now()
	for slot, r in pairs(Sync.remote) do
		if Net.players[slot] and not r.dead and t - (r.t or 0) < 5 then
			local with = r.ir and Sync.route.runId and r.fr == runTag()
			-- in this run, but stuck in another room while the host has been here a while
			local lost = with and (not Sync.independent() or Sync.groupContains(slot)) and (r.dp or 0) <= depth() and r.m ~= currentMap()
				and Sync.room.at and t - Sync.room.at > Sync.strayDelay(r,currentMap(),depth())
			if not with or lost then list[#list + 1] = slot end
		end
	end
	return list
end

function Sync.adoptRun()
	local room = CurrentRun.CurrentRoom
	local d = depth()
	local runId = math.floor(now() * 10) % 100000000
	newRoute(runId)
	local spec = roomSpec(room) or {}
	local vows = GameState and GameState.ShrineUpgrades
	if MP_Vows then MP_Vows.send(spec) end
	spec.bd = type(vows) == "table" and tonumber(vows.BossDifficultyShrineUpgrade) or 0
	spec.e, spec.run, spec.d, spec.mid = "start", runId, d, true
	spec.tb = MP_Trials and MP_Trials.current() or nil
	Sync.route.start = spec
	Sync.onStartRoom(room)
	Sync.room.wonSent = true
	rememberWon(Sync.room.key, me(), type(room.Encounter) == "table" and tostring(room.Encounter.Name) or nil)
	Net.sendEvent(copyMsg(spec))
	logLine(("This run is shared from here on: %s, room %d, run %d"):format(tostring(room.Name), d, runId))
	notify("Your run is shared now. Friends join you here")
	if room.ExitsUnlocked then guard("sendDoors", Sync.sendDoors) end
end

local lastBring, joinNote = 0, 0
function Sync.bringFriends()
	if Sync.dreamBlock() or (Sync.groupPlan() and Sync.groupPlan().split) then return end
	if not Net.isHost() or not Net.isActive() or Sync.hold or not inRun() or CurrentRun.Hero.IsDead then return end
	local out = Sync.outsiders()
	if #out == 0 then Sync.joiningSince = nil return end
	local t = now()
	local room = CurrentRun.CurrentRoom
	if not Sync.roomSettled(room) then
		Sync.joiningSince = nil
		if t - joinNote > 20 then
			joinNote = t
			local r = Sync.remote[out[1]]
			if not (r.ir and Sync.route.runId and r.fr == runTag()) then
				notify(playerName(out[1]) .. (r.ir and " joins you when this room is cleared"
					or " can head out to join you when this room is cleared"), "joinlater")
			end
		end
		return
	end
	if t - lastBring < Sync.BRING_EVERY then return end
	lastBring = t
	if not Sync.route.runId then Sync.adoptRun() end
	local d = depth()
	for _, slot in ipairs(out) do
		if Sync.remote[slot].ir then Sync.joiningSince = Sync.joiningSince or { t = t, d = d } end
	end
	local msg = roomSpec(room)
	if not msg then return end
	msg.e, msg.run, msg.d = "bring", Sync.route.runId, d
	msg.tb = MP_Trials and MP_Trials.current() or nil
	msg.en = type(room.Encounter) == "table" and tostring(room.Encounter.Name) or nil
	-- A run's first room has no Flipped of its own (StartOver only sets the
	-- option), and a friend coming from a mirrored room would keep theirs.
	if type(room.Flipped) == "boolean" then msg.fp = room.Flipped
	else
		local ok, mirrored = pcall(GetConfigOptionValue, { Name = "FlipMapThings" })
		if ok and type(mirrored) == "boolean" then msg.fp = mirrored end
	end
	for _, slot in ipairs(out) do msg["s" .. slot] = true end
	msg.bdc, msg.eb, msg.cb = CurrentRun.BiomeDepthCache, CurrentRun.EnteredBiomes, CurrentRun.ClearedBiomes
	Sync.resendRoute()
	Net.sendEvent(msg)
end

-- Host: friends on their way in, for its doors (only for a while).
function Sync.joiningNames(d)
	local j = Sync.joiningSince
	if not j or j.d ~= d or now() - j.t > Sync.JOIN_WAIT then return {} end
	local names = {}
	for _, slot in ipairs(Sync.outsiders()) do
		if Sync.remote[slot].ir then names[#names + 1] = playerName(slot) end
	end
	return names
end

function Sync.freshBring()
	local b = Sync.bring
	if b and now() - (b.at or 0) < Sync.BRING_FRESH and cfg().FollowHostRoute ~= false
		and (b.run ~= Sync.route.runId or b.stray)
		and Sync.hostRoute.runId == b.run and RoomData and RoomData[b.room] then
		return b
	end
	return nil
end

-- Friend: the host's room, built here. Its fight is won already.
function Sync.bringRoom(b)
	local spec = copyMsg(b)
	spec.enc, spec.en = b.en or b.enc, nil
	local room = buildRoom(spec, b.d)
	if room and type(b.fp) == "boolean" then room.Flipped = b.fp end
	return room
end

-- Friend: this world is on the host's run from room b.d on.
function Sync.enterRun(b)
	if MP_Vows and not Sync.startingRun then MP_Vows.enter(Sync.hostRoute.start) end
	if Sync.route.runId ~= b.run then newRoute(b.run) end
	if b.en then rememberWon(runTag() .. ":" .. b.d .. ":" .. b.room, 1, b.en) end
	Sync.bring = nil
end

function Sync.safeToMove()
	local room = CurrentRun.CurrentRoom
	if room.Leaving or CurrentRun.Hero.IsDead or not CurrentRun.Hero.ObjectId then return false end
	if next(ActiveScreens or {}) ~= nil or PlayingTextLines then return false end
	if type(IsInputAllowed) == "function" and not IsInputAllowed({}) then return false end
	return true
end

-- Friend in a run of their own: into the host's room, the way LeaveRoom ends
-- (RoomLogic.lua:4341-4417), without a door.
function Sync.moveToHost(b)
	local room = guard("bringRoom", Sync.bringRoom, b)
	if not room then
		logLine("could not build " .. playerName(1) .. "'s room " .. tostring(b.room))
		Sync.bring = nil
		return false
	end
	local run = CurrentRun
	local from = run.CurrentRoom
	from.Leaving = true
	logLine(("Joining %s's run %s: %s room %d"):format(playerName(1), tostring(b.run), tostring(b.room), b.d))
	notify("Joining " .. playerName(1) .. "'s run")
	AddInputBlock({ Name = "OnlineCoopJoin" })
	thread(function()
		SetPlayerInvulnerable("OnlineCoopJoin")
		FadeOut({ Color = Color.Black, Duration = 0.4 })
		wait(0.5)
		if CurrentRun ~= run or run.CurrentRoom ~= from or run.Hero.IsDead then
			from.Leaving = nil
			RemoveInputBlock({ Name = "OnlineCoopJoin" })
			SetPlayerVulnerable("OnlineCoopJoin")
			FadeIn({ Duration = 0.3 })
			return
		end
		guard("leaveOwnRoom", function()
			if EndSpellTransform then EndSpellTransform() end
			if ResetObjectives then ResetObjectives() end
			CleanupEnemies()
			MapState.OfferedExitDoors = {}
		end)
		Sync.enterRun(b)
		from.EndingHealth = run.Hero.Health
		table.insert(run.RoomHistory, from)
		run.MPDepth = b.d - (#run.RoomHistory + 1)
		guard("historyCache", UpdateRunHistoryCache, run, from)
		run.CurrentRoom = room
		guard("biome", function()
			run.BiomeDepthCache = b.bdc or run.BiomeDepthCache
			run.EnteredBiomes = b.eb or run.EnteredBiomes
			run.ClearedBiomes = b.cb or run.ClearedBiomes
		end)
		guard("shop", RunShopGeneration, room)
		if room.SaveProfileLocationText then GameState.LocationName = room.SaveProfileLocationText end
		RandomSetNextInitSeed()
		if not room.SkipSave then
			RequestSave({ StartNextMap = room.Name, SaveName = "_Temp", DevSaveName = CreateDevSaveName(run) })
			ValidateCheckpoint({ Value = true })
		end
		SetPlayerVulnerable("OnlineCoopJoin")
		RemoveInputBlock({ Name = "OnlineCoopJoin" })
		AddInputBlock({ Name = "MapLoad" })
		AddTimerBlock(run, "MapLoad")
		room.TimesVisited = (room.TimesVisited or 0) + 1
		LoadMap({ Name = room.Name, ResetBinks = from.ResetBinksOnExit or room.ResetBinksOnEnter, LoadBackgroundColor = room.LoadBackgroundColor })
	end)
	return true
end

local bringNote = 0
function Sync.followBring()
	if Net.isHost() or Sync.hold or not online() then return end
	local b = Sync.freshBring()
	if not b then return end
	local t = now()
	if not inRun() then
		if t - bringNote > 15 then
			bringNote = t
			notify(playerName(1) .. " is in a run. Head out to join them there", "joinhub")
		end
		return
	end
	-- a Trial comes with a weapon and boons of its own, given out at its start
	if MP_Trials and not MP_Trials.same(b) then
		if t - bringNote > 15 then
			bringNote = t
			notify(b.tb and playerName(1) .. " is in a Chaos Trial. Go back to the Crossroads to join"
				or playerName(1) .. " is on another run. Go back to the Crossroads to join", "joinhub")
		end
		return
	end
	if MP_Vows then
		local reason = MP_Vows.block(Sync.hostRoute.start)
		if reason then notify(reason, "vowJoin") return end
	end
	if not Sync.safeToMove() then b.safeSince = nil Sync.safeSince = nil return end
	Sync.safeSince = Sync.safeSince or t
	if t - Sync.safeSince < 1.5 then return end
	Sync.safeSince = nil
	Sync.moveToHost(b)
end

-- A late spectator can miss the threshold events during Polyphemus' intro.
-- Only the host leaving this exact fight proves that every stage was won.
function Sync.catchUpTentacles()
    local cur=CurrentRun.CurrentRoom
    if not MP_Party.down or cur.Name~="O_MiniBoss01" or cur.Leaving or Net.isHost() or not online()
        or not inRun() or not cfg().ShareBossPhases or cfg().ShareEnemyDamage==false or cfg().FollowHostRoute==false
        or not Sync.safeToMove() or Sync.room.ref~=cur or not cur.Encounter or cur.Encounter.Completed then return end
    local ex=exitFor(depth())
    if not ex or ex.from~=1 or ex.run~=Sync.route.runId or type(ex.room)~="string" or not ex.room:match("^O_") then return end
    local t=now()
    if t < (Sync.room.nextCatchUp or 0) then return end
    Sync.room.nextCatchUp=t+0.5
    for _,u in pairs(ActiveEnemies or {}) do
        if u.Name=="CharybdisTentacle" and u.MPReg==Sync.room.key and alive(u) and u.ActivationFinished
            and not u.InTransition and not invulnerable(u) and u.Health and u.Health>0 then
            local h=CurrentRun.Hero
            thread(Damage,u,{AttackerTable=h,AttackerId=h.ObjectId,DamageAmount=u.Health+1,PureDamage=true,Silent=true})
        end
    end
end

function Sync.catchUpCyclops()
    if not MP_Party.down or Net.isHost() or not online() or not inRun() or not cfg().ShareBossPhases
        or cfg().ShareEnemyDamage == false or cfg().FollowHostRoute == false then return end
    local cur, room = CurrentRun.CurrentRoom, Sync.room
    if cur.Name ~= "N_Boss01" or cur ~= room.ref or cur.Leaving or not Sync.safeToMove()
        or not cur.Encounter or cur.Encounter.Completed then return end
    local ex = exitFor(depth())
    if not ex or ex.from ~= 1 or ex.room ~= "N_PostBoss01" or ex.run ~= Sync.route.runId then return end
    local t=now()
    if t < (room.nextCatchUp or 0) then return end
    for _,u in ipairs(room.units) do
        if u.Name=="Polyphemus" and u.IsBoss and alive(u) and u.MPReg==room.key and u.ActivationFinished
            and u.AIStageActive and not u.InTransition and not u.ReachedAIStageEnd and not invulnerable(u) then
            room.nextCatchUp=t+2
            local th=u.AIEndHealthThreshold
            if th and th>0 then
                Sync.applyPhase({rk=room.key,n=u.Name,th=th,ai=u.AIStageActive,stage=u.CurrentPhase})
            elseif th==0 and u.AIStageActive==3 and u.Health and u.Health>0 then
                local h=CurrentRun.Hero
                thread(Damage,u,{AttackerTable=h,AttackerId=h.ObjectId,DamageAmount=u.Health+1,PureDamage=true,Silent=true})
            end
            return
        end
    end
end

-- A spectator cannot collect the previous reward or interact with a ship wheel.
-- Arm only after the native choices have been drawn for this encounter.
function Sync.spectatorWheel()
    local w = Sync.spectatorChoice
    if not w or not MP_Party.down or not online() or not inRun() then return end
    local room = CurrentRun.CurrentRoom
    if w.room ~= room or room.Leaving or w.enc ~= room.Encounter or w.enc.Completed
        or w.all ~= MapState.ShipWheels then Sync.spectatorChoice=nil return end
    if now() < w.ready or not Sync.safeToMove() or next(RequiredKillEnemies or {}) then return end
    for _, wheel in pairs(w.all) do
        if wheel.ReadyToUse and wheel.ChosenRewardType and wheel.Name ~= "ShipsSteeringWheelRight" then
            local use = wheel.Name=="ShipsSteeringWheelLeft" and UseShipWheelLeft or UseShipWheel
            if not use then return end
            Sync.spectatorChoice=nil
            MapState.RoomRequiredObjects={}
            thread(use,wheel)
            return
        end
    end
end

-- She comes to the first rooms of Oceanus, the Fields and Tartarus.
function Sync.erisRoom(room)
    if type(room)~="table" then return false end
    local data=RoomData and RoomData[room.Name] or room
    for _,event in ipairs(data.StartUnthreadedEvents or room.StartUnthreadedEvents or {}) do
        if type(event)=="table" and event.FunctionName=="SpawnErisForCurse" then return true end
    end
    return false
end

-- The game gates Eris independently by health and run history. Mirror the
-- host's actual encounter, never copy story flags or network-supplied unit data.
function Sync.entranceEris(base,source,args,...)
    local room=CurrentRun and CurrentRun.CurrentRoom
    if not Sync.erisRoom(room) or not args or args.UnitName~="NPC_Eris_01"
        or not Sync.route.runId or not online() then return base(source,args,...) end
    if room.MPErisSeen then return end
    if not Net.isHost() and not room.MPErisRequested then return end
    room.MPErisSeen=true
    logLine(room.Name.." Eris encounter: "..(Net.isHost() and "host" or "guest"))
    local result=table.pack(base(source,args,...))
    -- A late arrival missed CheckConversations during the map's initial setup.
    if (room.MPErisRequested or room.ExitsUnlocked) and CurrentRun.CurrentRoom==room and MapState then
        for _,npc in pairs(MapState.RoomRequiredObjects or {}) do
            if npc.Name=="NPC_Eris_01" and not npc.InUse and not npc.NextInteractLines then
                CheckAvailableTextLines(npc)
                SetAvailableUseText(npc)
                logLine("Eris interaction "..tostring(npc.NextInteractLines and npc.NextInteractLines.Name))
            end
        end
    end
    return table.unpack(result,1,result.n)
end

function Sync.followEris()
    local room=CurrentRun and CurrentRun.CurrentRoom
    if not Sync.erisRoom(room) or room.Leaving or room.MPErisSeen or room.MPErisRequested
        or Net.isHost() or not Sync.route.runId or not online() or not inRun() or Sync.hold or Sync.loading
        or Sync.settingUpNow() or MP_Party.down then return end
    local r=Sync.remote[1]
    if not r or not r.er or r.fr~=runTag() or r.m~=room.Name or r.dp~=depth() or not r.ir then return end
    if not MapState or not MapState.RoomRequiredObjects or type(SpawnErisForCurse)~="function" then return end
    for _,unit in pairs(MapState.RoomRequiredObjects) do
        if unit.Name=="NPC_Eris_01" then room.MPErisSeen=true return end
    end
    local data=RoomData and RoomData[room.Name]
    for _,event in ipairs((data and data.StartUnthreadedEvents) or room.StartUnthreadedEvents or {}) do
        if event.FunctionName=="SpawnErisForCurse" and event.Args and event.Args.UnitName=="NPC_Eris_01" then
            room.MPErisRequested=true
            thread(SpawnErisForCurse,room,DeepCopyTable(event.Args))
            return
        end
    end
end

function Sync.tick()
	local t = now()
	if Sync.entry then Sync.entryWatch(t) end
	local dt = lastTick > 0 and math.min(0.25, t - lastTick) or Sync.TICK
	lastTick = t
	if MP_FreshConfig and t > (Sync.configAt or 0) then
		Sync.configAt = t + 5
		MP_FreshConfig()
        if MP_Texts and MP_Texts.refresh then MP_Texts.refresh() end
	end
	Net.pump()
	if Net.mySlot then Sync.slot = Net.mySlot end
	Sync.processInbox()
	if Net.isActive() then
		-- held rooms have no hero yet
		if not Sync.hold then guard("sendState", sendLocalState) end
		guard("mates", Sync.noteMates)
        if Sync.interstitialRoom and ActiveScreens and ActiveScreens.RunClear then guard("clearInput",Sync.releaseOldInterstitial) end
		guard("ghosts", updateGhosts, dt)
		guard("spareStuns", MP_Party.spareStuns)
		guard("frames", MP_Party.watchFrames, t)
		if not Sync.hold then guard("avatar", MP_Avatar.tick) end
		guard("companions", MP_Pet.tick, dt)
		guard("raisedTick", MP_Raised.tick, dt)
        guard("sharedGuards", MP_Guard.tick)
		guard("sendDamage", flushDamage)
	elseif next(Sync.ghosts) then
		-- reconnecting keeps the route and what we knew of everyone; just stop drawing them
		Sync.destroyAllGhosts()
		guard("companions", MP_Pet.tick, dt)
		guard("raisedTick", MP_Raised.tick, dt)
	end
	guard("party", MP_Party.tick)
    guard("followEris", Sync.followEris)
    guard("checkpoints",Sync.checkTick,t)
    guard("bossHealth",Sync.healthWatch,t)
    guard("wait sign",MP_Party.waitSign,Sync.waitText(t))
	guard("party HUD", MP_Party.hudTick)
	guard("input device", MP_Party.deviceTick)
	guard("together", MP_Together.tick)
	guard("buildsTick", MP_Builds.tick)
	guard("giftsTick", MP_Gifts.tick)
	guard("trapsTick", MP_Effects.tick)
	guard("statsTick", MP_Stats.tick)
	if MP_Trials then guard("trialsTick", MP_Trials.tick, t) end
	guard("signalTick", MP_Signal.tick)
    if MP_Party.down then
        guard("spectatorWheel", Sync.spectatorWheel)
        guard("cyclopsCatchUp", Sync.catchUpCyclops)
        guard("tentacleCatchUp", Sync.catchUpTentacles)
    end
	if online() then
		-- the room plays on while reconnecting: its kills, clear and win go out once back
		guard("pendingKills", processCredits)
		guard("hatches", Sync.tickHatch)
		guard("unborn", Sync.tickUnborn)
		guard("wavePace", Sync.wavePace)
		guard("clockPace", MP_Patterns.pace)
		guard("bossHurry", MP_Patterns.hurry)
		guard("beat", MP_Patterns.beat)
		guard("roomWon", Sync.checkRoomWon)
		guard("wonElsewhere", Sync.processWon)
		guard("bringFriends", Sync.bringFriends)
		guard("followBring", Sync.followBring)
		guard("independentRoute",Sync.independentTick)
        guard("routeVote", Sync.voteTick)
		guard("hostFollowsPick", Sync.hostFollowsPick)
		guard("followThrough", Sync.followThrough)
	else
		Sync.remote = {}
		Sync.outbox = {}
	end
end

-- By the real clock: wait() goes by the game's own time, which its slow motion
-- brings to a near stop. Nobody heard of this player for that long.
local function rest(time, tag)
	return (waitUnmodified or wait)(time, tag)
end

-- Host: enemies held asleep (the SetupAI hook) wake once everyone can move.
Sync.sleepers = {}
function Sync.wake()
	if #Sync.sleepers == 0 then return end
	local list, still = Sync.sleepers, {}
	Sync.sleepers = {}
	for _, e in ipairs(list) do
		if CurrentRun and e.room == CurrentRun.CurrentRoom and not e.u.IsDead then
			if now() - e.from < Sync.ARRIVE_WAIT and Sync.asleep(e.u) then
				still[#still + 1] = e
			else
				thread(function() return e.base(e.u, table.unpack(e.args, 1, e.args.n)) end)
			end
		end
	end
	for _, e in ipairs(Sync.sleepers) do still[#still + 1] = e end
	Sync.sleepers = still
end

function Sync.loop(gen)
	while Sync.gen == gen do
		guard("tick", Sync.tick)
		guard("wake", Sync.wake)
		rest(Sync.TICK, "OnlineCoopTick")
	end
end

function Sync.glide(gen)
	while Sync.gen == gen do
		guard("glide", MP_Combat.glide)
		guard("glideGhosts", Sync.glideGhosts)
		rest(0.004, "OnlineCoopGlide") -- with every picture, up to 240 a second
	end
end

-- One player's moment (armour breaking, defying death, a frozen enemy shattering)
-- stops the time of their world for up to 1.7 s. With friends in the same fight
-- it goes on: the host's enemies stood still for everybody, and a guest's screen
-- fell behind. The presentation itself stays; short jolts of a hit stay as well.
Sync.TIME_STOPS = { LastStand = true, PlayerArmorBreak = true, ChillKill = true, Polymorph = true }
function Sync.keepsTime(name)
	if not Sync.TIME_STOPS[name] or not online() or not Sync.route.runId or not inRun() then return false end
	return #MP_Party.standing() > 0
end

function Sync.onMapLoad(name)
	if MP_Trials then MP_Trials.recover() end
	if MP_Vows then MP_Vows.resume() end
	Sync.enteringDream = nil
	if Sync.dreamBlock() and (Net.role == "client" or (Net.isHost() and Net.count() > 1)) then
		Net.stop()
		Sync.dreamNotice()
	end
	Sync.entry = nil
	Sync.loading, Sync.scene = nil, nil
	Sync.mapName = name
    Sync.showWaitUntil=nil
	Sync.settingUp = now()
	Sync.startingRun = false
	Sync.leavingDoor = nil
	Sync.ghosts = {}  -- objects from the previous map are gone
	MP_Avatar.newMap()
	MP_Pet.newMap()
	MP_Raised.newMap()
	Sync.gen = Sync.gen + 1
	-- another room loaded while this player was joining: that ended the join's own
	-- thread, and its input block would have stayed for good
	guard("joinBlock", function()
		if type(RemoveInputBlock) == "function" then RemoveInputBlock({ Name = "OnlineCoopJoin" }) end
		if CurrentRun and CurrentRun.Hero and type(SetPlayerVulnerable) == "function" then SetPlayerVulnerable("OnlineCoopJoin") end
	end)
	thread(Sync.loop, Sync.gen)
	thread(Sync.glide, Sync.gen)
end

-- ---------------------------------------------------------------- hooks

-- Does this reward really offer the named boon?
function Sync.lootOffers(loot, name)
	if loot.StackOnly then return false end
	for _, list in ipairs({ "WeaponUpgrades", "Traits", "PriorityUpgrades" }) do
		if type(loot[list]) == "table" then
			for _, trait in pairs(loot[list]) do if trait == name then return true end end
		end
	end
	return false
end

local function hook(name, wrapper)
	if type(game[name]) ~= "function" then
		Sync.missing[#Sync.missing + 1] = name
		return
	end
	modutil.mod.Path.Wrap(name, wrapper)
	Sync.hooks[#Sync.hooks + 1] = name
end

-- ------------------------------------------------ the same things in the same places
--
-- RandomSynchronize gives every world the same numbers, but each player's are
-- moved on a little (saltRng) so that boons differ, and what is offered draws
-- from the same stream. Where things stand is therefore thrown with dice of its
-- own, made from the room alone: every world throws the same.
function Sync.sameDice(room, what)
	if not online() or not Sync.route.runId or type(room) ~= "table" or not coroutine.running() then return nil end
	Sync.dice = { key = roomKeyFor(room) .. "|" .. what, n = {}, off = 0, co = coroutine.running(), what = what, room = room }
	return Sync.dice
end

local function throwDice(kind)
	local d = Sync.dice
	if not d or d.off > 0 or d.co ~= coroutine.running() then return nil end
	d.n[kind] = (d.n[kind] or 0) + 1
	-- short texts that differ in one letter hash alike: stir the result
	local h = hashText(d.key .. "|" .. kind .. "|" .. d.n[kind])
	for _ = 1, 3 do h = (h * 48271) % 2147483647 end
	return h
end

-- A draw from a list: which of its n values (UtilityLogic.lua:1094-1119 sorts them first).
function Sync.dicePick(kind)
	local h = throwDice(kind)
	return h and { Random = function(_, n) return (type(n) == "number" and n > 1) and h % n + 1 or 1 end } or nil
end

-- How many bonus rewards lie in the Fields (RoomLogic.lua:5724-5730).
function Sync.diceChance(chance)
	local d = Sync.dice
	if not d or d.what ~= "cages" or type(d.room.OptionalRewardChances) ~= "table" then return nil end
	local listed = false
	for _, c in pairs(d.room.OptionalRewardChances) do if c == chance then listed = true end end
	local h = listed and throwDice("bonus") or nil
	return h and { Random = function() return (h % 100000) / 100000 end } or nil
end

-- What else stands in a room besides its doors: a Chaos gate, wells and pools,
-- challenges. The host's world decides, by its own save and keepsakes, and the
-- others put out the same (HandleSecretSpawns, RoomLogic.lua:4858).
Sync.EXTRAS = { s = "IsSecretDoorEligible", w = "IsWellShopEligible", p = "IsSellTraitShopEligible",
	u = "IsSurfaceShopEligible", m = "IsMetaRewardStandEligible" }
Sync.EXTRAS_WAIT = 10

-- Friend: the host's list for this room, or nil while it's still to come.
function Sync.hostExtras(room)
	local x = Sync.extras and Sync.extras[Sync.roomLeader()]
	return x and x.rk == roomKeyFor(room) and x or nil
end

function Sync.extrasDue(room)
	return online() and not Sync.isRoomLeader() and Sync.route.runId and cfg().FollowHostRoute ~= false and inRun()
		and CurrentRun.CurrentRoom == room and not Sync.hostExtras(room) and (Sync.independentHere() and Sync.hostInRoom() or not Sync.independentHere() and Sync.hostHereOrComing(depth()))
end

function Sync.eligibleExtra(letter, base, ...)
	local e = Sync.extrasNow
	if not e or e.co ~= coroutine.running() then return base(...) end
	-- (a gate somebody bought for the party stands in any case, see together.lua)
	if e.host then
		return MP_Together.chose(Sync.EXTRAS[letter], e.host[letter] == true or letter == "s" and CurrentRun.CurrentRoom.ForceSecretDoor == true)
	end
	local yes = base(...)
	e.mine[letter] = yes and true or nil
	return yes
end

-- This player stands in the room and has the controls.
function Sync.open()
	if Sync.openedGen == Sync.gen then return true end
	local h = CurrentRun and CurrentRun.Hero
	if not h or not h.ObjectId or Sync.loading or Sync.settingUpNow() then return false end
	if type(IsInputAllowed) == "function" and not IsInputAllowed({}) then return false end
	Sync.openedGen = Sync.gen
	return true
end

-- Everyone who is on the way is in the room and can move.
function Sync.everyoneOpen()
	if not Sync.open() then return false end
	local d, map, t = depth(), currentMap(), now()
	for slot, r in pairs(Sync.remote) do
		if Net.players[slot] and Sync.groupContains(slot,d) and r.ir and not r.dead and not r.dn and r.fr == runTag() and t - (r.t or 0) < 15
			and (r.dp == d - 1 or r.dp == d and (r.m ~= map or not r.op)) then return false end
	end
	return true
end

-- Host: enemies that stand in the room from the start don't stir before that.
-- (Those that come in waves wait in HandleEnemySpawns.)
function Sync.asleep(u)
	return Sync.isRoomLeader() and Net.isActive() and Sync.partySize() > 1 and Sync.route.runId and inRun() and cfg().WaitForParty ~= false
		and type(u) == "table" and not u.IsBoss and not u.IsAlly and not u.AlwaysTraitor and not u.Charmed
		and type(u.Name) == "string" and not u.Name:find("^NPC_") and not CurrentRun.CurrentRoom.Leaving
		and not Sync.everyoneOpen() or false
end

-- Chronos drags the party into Asphodel. Whoever hasn't met him there yet gets
-- a long scene, the others a short one and then a dark screen until the rest
-- have read theirs. They wait before the lights go out instead.
function Sync.sceneOpen()
	local d, map, t = depth(), currentMap(), now()
	local names = {}
	for slot, r in pairs(Sync.remote) do
		if Net.players[slot] and r.ir and not r.dead and not r.dn and r.fr == runTag() and r.dp == d and r.m == map
			and t - (r.t or 0) < 5 and r.sn ~= 2 then names[#names + 1] = playerName(slot) end
	end
	table.sort(names)
	return names
end

function Sync.installPlaces(hook)
	local function quiet(name)
		if type(game[name]) ~= "function" then return end
		hook(name, function(base, ...)
			local d = Sync.dice
			if not d or d.co ~= coroutine.running() then return base(...) end
			d.off = d.off + 1
			local res = table.pack(base(...))
			d.off = d.off - 1
			return table.unpack(res, 1, res.n)
		end)
	end
	for _, name in ipairs({ "SpawnRoomReward", "ChooseRoomReward", "SetupObstacle" }) do quiet(name) end
	for _, name in ipairs({ "RemoveRandomValue" }) do
		if type(game[name]) == "function" then
			hook(name, function(base, list, rng, ...)
				if Sync.dice and rng == nil and type(list) == "table" then
					local throw = Sync.dicePick(name)
					if throw then return base(list, throw, ...) end
				end
				return base(list, rng, ...)
			end)
		end
	end
	for letter, name in pairs(Sync.EXTRAS) do
		if type(game[name]) == "function" then
			hook(name, function(base, ...) return Sync.eligibleExtra(letter, base, ...) end)
		end
	end
	if type(game.HandleSecretSpawns) == "function" then
		hook("HandleSecretSpawns", function(base, run, ...)
			local room = run and run.CurrentRoom
			if not online() or not Sync.route.runId or type(room) ~= "table" then return base(run, ...) end
			local co, main = coroutine.running()
			if co and not main and not Sync.hold then
				local from = now()
				local prior = Sync.entryStage("room extras")
				while now() - from < Sync.EXTRAS_WAIT and guard("extrasDue", Sync.extrasDue, room) do rest(0.03, "OnlineCoopExtras") end
				if prior then Sync.entryStage(prior) end
			end
			local host = not Sync.isRoomLeader() and guard("hostExtras", Sync.hostExtras, room) or nil
			local e = { co = co, host = host, mine = {} }
			Sync.extrasNow = e
			if host then
				room.ChallengeChanceSuccess = host.c ~= nil
			end
			-- (where they stand is the same for all already: see together.lua)
			local res = table.pack(base(run, ...))
			if Sync.extrasNow == e then Sync.extrasNow = nil end
			if Sync.isRoomLeader() then
				local m = { e = "extras", rk = roomKeyFor(room) }
				for letter in pairs(Sync.EXTRAS) do m[letter] = e.mine[letter] end
				m.c = room.ChallengeSwitch and room.ChallengeSwitch.Name or nil
				Sync.lastExtras = m
				Net.sendEvent(copyMsg(m))
			end
			local t = {}
			for letter in pairs(Sync.EXTRAS) do if (host or e.mine)[letter] then t[#t + 1] = letter end end
			table.sort(t)
			if #t > 0 or room.ChallengeSwitch then
				logLine("Extras in " .. tostring(room.Name) .. ": " .. table.concat(t, "") .. (room.ChallengeSwitch and " challenge" or "")
					.. (host and " like " .. playerName(1) .. "'s" or ""))
			end
			return table.unpack(res, 1, res.n)
		end)
	end
	if type(game.SetupAI) == "function" then
		hook("SetupAI", function(base, u, ...)
			if not guard("asleep", Sync.asleep, u) then return base(u, ...) end
			-- never block the thread that sets the enemy up, and no thread of one's own
			-- either: with the room's first frame the game ends all that have no name
			-- (KillNonPersistentThreads, Main.lua), and they'd have slept for good
			table.insert(Sync.sleepers, { room = CurrentRun.CurrentRoom, from = now(), u = u, base = base, args = table.pack(...) })
		end)
	end
	if type(game.ExitToAnomalyPresentation) == "function" and type(game.LeaveRoomAudio) == "function" then
		hook("ExitToAnomalyPresentation", function(base, ...)
			Sync.scene = 1
			-- (over with the next map: until then the others may still look)
			return base(...)
		end)
		-- what the presentation calls once Chronos has had his say, just before the dark
		hook("LeaveRoomAudio", function(base, ...)
			if Sync.scene == 1 then
				Sync.scene = 2
				local gen, from, told = Sync.gen, now(), 0
				while online() and Sync.route.runId and Sync.gen == gen and now() - from < Sync.SCENE_WAIT do
					local names = guard("sceneOpen", Sync.sceneOpen) or {}
					if #names == 0 then break end
					if now() - from > 1.5 and now() - told > 4 then
						told = now()
						notify("Waiting for " .. table.concat(names, ", "), "arrive")
					end
					wait(0.1)
				end
			end
			return base(...)
		end)
	end
end

local function counted(name)
	hook(name, function(base, ...)
		Sync.encGen = Sync.encGen + 1
		local res = table.pack(pcall(base, ...))
		Sync.encGen = Sync.encGen - 1
		if not res[1] then error(res[2], 0) end
		return table.unpack(res, 2, res.n)
	end)
end

-- A Dream chooses each region locally. Keep solo Dreams out of the shared
-- route, including invites that finish while the entrance animation runs.
function Sync.dreamBlock()
	if Sync.enteringDream or (CurrentRun and CurrentRun.IsDreamRun and not CurrentHubRoom) then
		return "Dream runs aren't available in co-op yet"
	end
end

function Sync.dreamNotice()
	notify("Dream runs aren't available in co-op yet", "dream")
end

function Sync.dreamDoor(base, usee, ...)
	if Net.isReconnecting() or (Net.isActive() and (not Net.isHost() or Net.count() > 1)) then
		Sync.dreamNotice()
		Net.sendEvent({ e = "dreamBlocked" })
		if type(usee) == "table" and usee.ObjectId then pcall(UseableOn, { Id = usee.ObjectId }) end
		return
	end
	-- A join in progress has no assigned slot yet. Cancel it before the
	-- transition, otherwise its welcome can arrive after the door opens.
	if Net.role == "client" then Net.stop() end
	Sync.enteringDream = true
	local result = table.pack(base(usee, ...))
	Sync.enteringDream = nil
	return table.unpack(result, 1, result.n)
end

local function gateRunStart(base, usee, ...)
	if Sync.independentStart(base,usee,...) then return end
    local reason = guard("escapeBlock", Sync.escapeBlockReason)
	if reason then
		notify(reason, "escape")
		-- in case using it switched the exit off
		if type(usee) == "table" and usee.ObjectId then pcall(UseableOn, { Id = usee.ObjectId }) end
		return
	end
	-- the host is on a Chaos Trial: into that, with what it gives
	if MP_Trials and guard("joinTrial", MP_Trials.join) then
		if type(usee) == "table" and usee.ObjectId then pcall(UseableOn, { Id = usee.ObjectId }) end
		return
	end
	return base(usee, ...)
end

-- A boss's hard version follows the Vow of Rivals the host set out with, in
-- every world and for the whole run (ShrineLogic.lua:939-964). The save's own
-- vows are put straight back.
function Sync.bossDifficulty(base, source, args)
	local r, hr = Sync.route, Sync.hostRoute
	local start
	if Sync.startingRun then
		-- Sync.route is still the last run's: a new one takes its own vows, or the host's
		start = online() and not Net.isHost() and followHostStart() and hr.start or nil
	elseif r.runId and inRun() then
		start = r.start or (r.runId == hr.runId and hr.start) or nil
	end
	local rank = start and tonumber(start.bd)
	local vows = GameState and GameState.ShrineUpgrades
	if not rank or type(vows) ~= "table" or (args and args.UseShrineUpgradesCache)
		or cfg().FollowHostRoute == false then return base(source, args) end
	local mine = vows.BossDifficultyShrineUpgrade
	vows.BossDifficultyShrineUpgrade = rank
	local ok, res = pcall(base, source, args)
	vows.BossDifficultyShrineUpgrade = mine
	if not ok then error(res, 0) end
	return res
end

local function thresholdKey(u,th)
    return tostring(u.CurrentPhase).."/"..tostring(u.AIStageActive).."/"..tostring(th)
end

-- Match only a unique active boss in this exact phase. Leave its own AI to run the transition.
function Sync.applyPhase(msg)
    if not Sync.route.runId or msg.rk ~= Sync.room.key or not cfg().ShareBossPhases
        or type(AIHealthThresholdReached) ~= "function" or type(msg.th) ~= "number" then return end
    local boss
    for _, u in ipairs(Sync.room.units) do
        if u.IsBoss and u.Name == msg.n and alive(u) and u.AIEndHealthThreshold
            and math.abs(u.AIEndHealthThreshold - msg.th) < 0.00006 and u.AIEndHealthThreshold > 0 then
            if boss then return end
            boss = u
        end
    end
    if not boss or boss.ReachedAIStageEnd or boss.AIEndGroupHealthThreshold or boss.SharedThreshold == thresholdKey(boss,msg.th)
        or boss.AIStageActive~=msg.ai or boss.CurrentPhase~=msg.stage then return end
    if not boss.ActivationFinished or invulnerable(boss) or boss.InTransition then
        boss.PendingThreshold=boss.PendingThreshold or {event=msg,expires=now()+5}
        return
    end
    boss.PendingThreshold=nil
    boss.SharedThreshold = thresholdKey(boss,msg.th)
    boss.Health = math.min(boss.Health, math.max(1, math.floor(boss.MaxHealth * boss.AIEndHealthThreshold)))
    Sync.refreshGroup(boss)
    AIHealthThresholdReached(boss)
    -- That ends one wait. Struck while taking aim, a friend's Eris went on to the
    -- next one and changed stage two seconds after the host's.
    local stage,phase=boss.AIStageActive,boss.CurrentPhase
    thread(function()
        for _=1,40 do
            wait(0.06)
            if not alive(boss) or boss.InTransition or not boss.ReachedAIStageEnd or boss.AIStageActive~=stage or boss.CurrentPhase~=phase then return end
            if SetThreadWait and boss.AIThreadName then SetThreadWait(boss.AIThreadName,0.01) end
            if notifyExistingWaiters and boss.AINotifyName then notifyExistingWaiters(boss.AINotifyName) end
        end
    end)
end

function Sync.multiple(base,room,...)
    local L=Sync.leavingDoor
    if not L or not L.door or L.door.Room~=room or not room.Name:match("^[OP]_")
        or not online() or not Sync.route.runId or cfg().FollowHostRoute==false then return base(room,...) end
    local data=room.MultipleEncountersData
    local hr=Sync.hostRoute
    local list=hr.runId==Sync.route.runId and hr.cages and hr.cages[L.d]
    if not Net.isHost() then
        local total=list and list[1] and list[1].total
        if not Sync.planComplete(list,room.Name,total,true) or total<1 or total>#data then
            logLine("Incomplete regional encounter plan in "..tostring(room.Name)..", using local encounters")
            return base(room,...)
        end
        local filtered={}
        for i=1,total do
            local spec=list[i]
            local row=data[spec.row]
            if not row or spec.rn~=room.Name or not EncounterData[spec.en] then return base(room,...) end
            filtered[i]=ShallowCopyTable(row)
            filtered[i].GameStateRequirements=nil
        end
        room.MultipleEncountersData=filtered
    end
    L.multi=true
    local result=table.pack(pcall(base,room,...))
    room.MultipleEncountersData=data
    L.multi=nil
    if not result[1] then error(result[2],0) end
    if Net.isHost() then
        local plans=Sync.route.cages and Sync.route.cages[L.d] or {}
        for _,spec in ipairs(plans) do
            spec.total=#plans
            Net.sendEvent(copyMsg(spec))
        end
    end
    return table.unpack(result,2,result.n)
end

-- A map change can cancel the presentation before its paired unblock.
-- Only release the specific block from an earlier map at run results.
function Sync.releaseOldInterstitial()
    local room=CurrentRun and CurrentRun.CurrentRoom
    if not Sync.interstitialRoom or not room or room==Sync.interstitialRoom or not CurrentRun.Cleared
        or not Sync.route.runId or not online() or not (ActiveScreens and ActiveScreens.RunClear)
        or (SessionMapState and SessionMapState.PlayingInterstitial)
        or (ScreenAnchors and ScreenAnchors.Interstitial) then return end
    RemoveInputBlock({Name="ShowingInterstitial"})
    Sync.interstitialRoom=nil
    logLine("Released earlier room interstitial at results")
end

-- Room-local barriers. The network pump runs independently of attack coroutines.
function Sync.checkScope()
    local r=Sync.room
    local cur=r.ref
    if not Net.isActive() or not Sync.route.runId or not inRun() or not r.key or
        cur~=CurrentRun.CurrentRoom or cur.Leaving or r.key~=roomKeyFor(cur) then return end
    local enc=cur.Encounter
    if not enc then return end
    return r.key.."|"..tostring(enc.Name).."|"..tostring(enc.MPHost and enc.MPHost.cage or 0)
end

function Sync.banner(text,duration)
    Sync.notice={gen=Sync.gen,text=text,untilTime=now()+duration}
end

function Sync.checkEvent(from,m)
    if not Net.players[from] or (m.to and m.to~=me()) or not Sync.route.runId then return end
    local r=Sync.room
    if m.e=="retryRoom" then
        if (not Net.isHost() and not Sync.isRoomLeader()) or from==me() or m.tag~=runTag() then return end
        r.retried=r.retried or {}
        if now()<(r.retried[from] or 0) then return end
        r.retried[from]=now()+3
        Sync.resendRoute(true)
        Sync.sendRecovery(from)
        return
    end
    if not Sync.groupContains(from) or not m.scope or m.scope~=Sync.checkScope() then return end
    if m.e=="finishedRoom" then
        r.proof=r.proof or {}
        r.proof[from]=m.scope
        return
    end
    if m.e=="bossHp" then Sync.compareHealth(from,m) return end
    if from~=Sync.roomLeader() or Sync.isRoomLeader() then return end
    if m.e=="roomSnapshot" then
        if type(m.n)=="number" and m.n>=1 and m.n<=4 and type(m.mult)=="number" and m.mult>=1 and m.mult<=20 then
            r.party,r.mult=m.n,m.mult
        end
        logLine("Room state received "..m.scope)
        if r.requested then Sync.banner("Party state received",2) r.requested=nil end
        return
    end
    local u=r.combatUnits and r.combatUnits[m.key]
    if not u or not u.IsBoss or u.IsDead or type(m.seq)~="number" or type(m.stage)~="string" then return end
    local c=u.Checkpoint
    if m.e=="bossSnapshot" then
        if c and m.seq==c.seq and c.stage==m.stage and MP_Combat.stageKey(u)==m.stage and cfg().ShareEnemyDamage
            and not invulnerable(u) and not u.InTransition and not u.ReachedAIStageEnd and alive(u)
            and type(m.hp)=="number" and type(m.mh)=="number" and m.hp>0 and m.hp<=m.mh and u.Health and u.MaxHealth then
            local floor=math.max(1,math.ceil((u.AIEndHealthThreshold or 0)*u.MaxHealth)+1)
            u.Health=math.min(u.Health,math.max(floor,math.ceil(u.MaxHealth*m.hp/m.mh)))
            Sync.refreshGroup(u)
            pcall(CreateHealthBar,u)
        end
        return
    end
    if c and (m.seq<c.seq or (m.seq==c.seq and (c.stage~=m.stage or c.open or not m.open))) then return end
    u.Checkpoint={seq=m.seq,stage=m.stage,open=m.open,at=now(),scope=m.scope}
    u.StageRepeat=0
end

-- Every hit is shared, so a boss has the same health everywhere. Should a hit get
-- lost all the same, the fights would part for good: every two seconds host and
-- friends compare, and a boss that has clearly more here, twice in a row and in
-- the same stage, goes down to the other's. (Hits on their way explain a little.)
Sync.HEALTH_EVERY,Sync.HEALTH_GAP=2,0.03
function Sync.healthWatch(t)
    local r=Sync.room
    if (r.healthAt or 0)>t or cfg().ShareEnemyDamage==false or cfg().ShareBossPhases==false then return end
    local scope=Sync.checkScope()
    if not scope then return end
    r.healthAt=t+Sync.HEALTH_EVERY
    for key,u in pairs(r.combatUnits or {}) do
        local c=u.IsBoss and u.Checkpoint
        if c and alive(u) and u.MPReg==r.key and type(u.Health)=="number" and type(u.MaxHealth)=="number" and u.MaxHealth>0 then
            send({e="bossHp",scope=scope,to=not Sync.isRoomLeader() and Sync.roomLeader() or nil,key=key,stage=MP_Combat.stageKey(u),seq=c.seq,hp=u.Health,mh=u.MaxHealth,
                ai=u.AIStageActive,ph=u.CurrentPhase})
        end
    end
end

function Sync.compareHealth(from,m)
    if from~=Sync.roomLeader() and not Sync.isRoomLeader() then return end
    local r=Sync.room
    local u=r.combatUnits and r.combatUnits[m.key]
    local c=u and u.Checkpoint
    -- which stage the host's is in, for one left behind here (P.behind)
    if u and from==Sync.roomLeader() and type(m.ai)=="number" then u.MPHostAt={ai=m.ai,ph=m.ph,t=now()} end
    if c and from==Sync.roomLeader() and not Sync.isRoomLeader() and MP_Contract and cfg().ShareBossPhases and cfg().ShareEnemyDamage~=false
        and alive(u) and m.ai==2 and m.ph==2 and type(m.hp)=="number" and m.hp>0 then
        MP_Contract.follow(r,u,m.ph,false)
    end
    if not c or not u.IsBoss or not alive(u) or MP_Combat.stageKey(u)~=m.stage
        or invulnerable(u) or u.InTransition or u.ReachedAIStageEnd or cfg().ShareEnemyDamage==false
        or type(m.hp)~="number" or type(m.mh)~="number" or m.hp<=0 or m.mh<=0 or m.hp>m.mh or not u.Health or not u.MaxHealth then return end
    u.MPGap=u.MPGap or {}
    local th=not u.AIEndGroupHealthThreshold and u.AIEndHealthThreshold or 0
    -- theirs is through with this stage
    local ended=th>0 and m.hp/m.mh<=th+0.0001 and u.Health/u.MaxHealth>th
    if not ended and u.Health/u.MaxHealth-m.hp/m.mh<=Sync.HEALTH_GAP then u.MPGap[from]=nil return end
    u.MPGap[from]=(u.MPGap[from] or 0)+1
    if u.MPGap[from]<2 then return end
    u.MPGap[from]=nil
    if ended then
        logLine(("%s was at %d here, but %s's ended stage %s: follows"):format(tostring(u.Name),u.Health,playerName(from),tostring(u.AIStageActive)))
        Sync.applyPhase({rk=r.key,n=u.Name,th=th,ai=u.AIStageActive,stage=u.CurrentPhase})
        return
    end
    local floor=math.max(1,math.ceil((u.AIEndHealthThreshold or 0)*u.MaxHealth)+1)
    local to=math.min(u.Health,math.max(floor,math.ceil(u.MaxHealth*m.hp/m.mh)))
    if to>=u.Health then return end
    logLine(("%s had %d health here, %d at %s's: corrected"):format(tostring(u.Name),u.Health,to,playerName(from)))
    u.Health=to
    Sync.refreshGroup(u)
    pcall(CreateHealthBar,u)
end

function Sync.publish(u,c,to)
    send({e="bossGate",scope=c.scope,key=u.CombatKey,seq=c.seq,stage=c.stage,open=c.open,to=to})
    c.sent=now()
end

function Sync.checkBoss(u,stage,t)
    if not Sync.isRoomLeader() or not cfg().ShareBossPhases or not u.CombatKey then return end
    local scope=Sync.checkScope()
    if not scope then return end
    local r=Sync.room
    local c=u.Checkpoint
    if not c or c.stage~=stage or c.scope~=scope then
        r.serial=(r.serial or 0)+1
        c={seq=r.serial,stage=stage,scope=scope,at=t,acks={}}
        u.Checkpoint=c
        Sync.publish(u,c)
    end
    if c.open then return end
    local missing
    for slot,p in pairs(Sync.remote) do
        if Net.players[slot] and not p.dead and not p.dn and p.ir and p.fr==runTag()
            and t-(p.t or 0)<15 and p.dp==depth() and p.m==currentMap()
            and (p.talk or not c.acks[slot]) then missing=slot break end
    end
    if (not missing or t-c.at>8) and not Sync.otherTalking() and not Sync.talking() then
        c.open=true
        if missing then r.grace=t+1 end
        logLine("Boss checkpoint "..u.CombatKey.." #"..c.seq.." "..stage..(missing and " timeout" or " ready"))
        Sync.publish(u,c)
    else
        if missing then r.pending=missing r.pendingUntil=t+0.25 end
        if t-c.sent>1 then Sync.publish(u,c) end
    end
end

-- A miniboss whose way in ended a second later for a friend began its first
-- attack a second later there. The first attack of such a fight waits until the
-- others' copies are ready for it as well.
function Sync.atGate(u)
    local r=Sync.room
    if type(u)~="table" or u.IsBoss or not u.CombatKey or not u.MPReg or not r.key or r.begun or (r.gate and r.gate[u.CombatKey]) then return end
    r.gate=r.gate or {}
    r.gate[u.CombatKey]=true
    Net.sendEvent({e="onFeet",rk=r.key,k=u.CombatKey,to=Sync.roomLeader()})
end
local function gated(r,u)
    if not Sync.isRoomLeader() or u.IsBoss or not u.CombatKey or r.begun then return false end
    local there=r.gate and r.gate[u.CombatKey] or {}
    for slot in pairs(Net.players) do
        local o=Sync.remote[slot]
        if slot~=me() and Sync.groupContains(slot) and not there[slot] and not (o and (o.dead or o.dn or o.ir==false)) then return true end
    end
    return false
end

-- Someone else came near the tail first.
function Sync.ambush()
    local r,room=Sync.room,CurrentRun and CurrentRun.CurrentRoom
    if r.ambushed or r.ambushDue or not room or not TyphonTailIntro then return end
    local args
    for _,trigger in ipairs(type(room.DistanceTriggers)=="table" and room.DistanceTriggers or {}) do
        if trigger.FunctionName=="TyphonTailIntro" and type(trigger.Args)=="table" then args=trigger.Args end
    end
    if not args then return end
    r.ambushDue=true
    thread(function()
        local till=now()+3
        while Sync.settingUpNow() and now()<till do wait(0.05) end
        local tail=ActiveEnemies[args.TailId]
        if Sync.room~=r or r.ambushed or not tail or tail.IsDead then return end
        TyphonTailIntro(room,args)
    end)
end

function Sync.barrier(u,activation)
    if not u or (not u.MPReg and u.Name~="Charybdis") or u.IsAlly or u.Charmed or cfg().WaitForParty==false then return true end
    local co,main=coroutine.running()
    if not co or main or not wait then return true end
    local r=Sync.room
    local cur=r.ref
    local enc=cur and cur.Encounter
    if not enc or (not u.IsBoss and enc.EncounterType~="Miniboss" and enc.EncounterType~="Boss"
        and not cur.Name:find("Boss")) then return true end
    local start=now()
    local stage=MP_Combat.stageKey(u)
    while Net.isActive() and Sync.route.runId and not MP_Party.down do
        if r~=Sync.room or cur~=CurrentRun.CurrentRoom or cur.Leaving or u.IsDead then return false end
        local t=now()
        local c=u.Checkpoint
        local loading=Sync.missingFromRoom(depth())[1]
        local dialogue=Sync.talking() or Sync.otherTalking()
        -- the host's has started: no use in waiting for what it waited for
        if not activation and not u.IsBoss and u.CombatKey and r.begun and r.begun[u.CombatKey] and not Sync.talking() then break end
        local gate=not activation and u.IsBoss and cfg().ShareBossPhases and cfg().SharedCombat~=false
            and u.CombatKey and u.ActivationFinished and not u.InTransition and not u.ReachedAIStageEnd
            and stage==MP_Combat.stageKey(u) and not (c and c.open and c.stage==stage)
            and Net.count()>1 and (Sync.isRoomLeader() or Net.players[Sync.roomLeader()])
        local gateOpen=true
        if not activation and not dialogue and not loading and not gate and gated(r,u) then
            r.gateAt=r.gateAt or t
            gateOpen=t-r.gateAt>2
        end
        if not dialogue and not loading and not gate and gateOpen and (r.pendingUntil or 0)<t then
            if t-start>1 then r.grace=t+1 end
            break
        end
        if not dialogue and t-start>(loading and 35 or 9) then
            r.grace=t+1
            logLine("Bounded checkpoint released "..tostring(u.Name))
            break
        end
        r.blocked=t+0.25
        if t-start>0.45 then
            Sync.showWaitUntil=t+0.35
            r.waitName=loading or (r.pending and playerName(r.pending))
        end
        wait(0.08)
    end
    if not activation and not u.IsBoss and u.CombatKey and Sync.isRoomLeader() and Net.isActive() and Sync.route.runId and not (r.begun and r.begun[u.CombatKey]) then
        r.begun=r.begun or {}
        r.begun[u.CombatKey]=true
        Net.sendEvent({e="begun",rk=r.key,k=u.CombatKey})
    end
    return r==Sync.room and not u.IsDead
end

function Sync.checkTick(t)
    local r=Sync.room
    local scope=Sync.checkScope()
    local protect=scope and not MP_Party.down and ((r.blocked or 0)>t or (r.grace or 0)>t)
    if Sync.shield and (not protect or Sync.shield~=r) then
        SetPlayerVulnerable("OnlineCoopCheckpoint")
        Sync.shield=nil
    end
    if not scope then
        if Sync.requestRecovery and Net.isActive() and Sync.route.runId and not Sync.talking() and not Sync.hold and not Sync.loading and inRun() and not CurrentRun.CurrentRoom.Leaving then
            if Sync.isRoomLeader() then Sync.resendRoute(true) else send({e="retryRoom",tag=runTag()}) end
            Sync.banner("Checking the party route",2)
        end
        Sync.requestRecovery=nil
        return
    end
    if protect and not Sync.shield then
        SetPlayerInvulnerable("OnlineCoopCheckpoint")
        Sync.shield=r
    end
    if r.ref.Name=="O_MiniBoss01" and not r.tentaclesReady then
        local count=0
        for _,u in ipairs(r.units) do if u.Name=="CharybdisTentacle" and u.MPTentacleReady then count=count+1 end end
        if count>=5 then
            r.tentaclesReady=true
            logLine("Charybdis entrance ready")
            for _,hit in ipairs(r.tentacleHits or {}) do applyEnemyMsg(hit[1],hit[2],true) end
            r.tentacleHits=nil
        end
    end
    if IsControlDown and IsControlDown({Name="Use"}) and (IsControlDown({Name="SpecialInteract"}) or IsControlDown({Name="Down"})) then
        r.holdSince=r.holdSince or t
        if t-r.holdSince>1.5 then Sync.requestRecovery=true r.holdSince=math.huge
        elseif t-r.holdSince>0.35 then Sync.banner("Hold {I} + {SI}  Recover sync",0.3) end
    else r.holdSince=nil end
    if Sync.requestRecovery then
        Sync.requestRecovery=nil
        if (r.nextRetry or 0)<=t and not Sync.hold and not Sync.loading and not Sync.talking()
            and not next(ActiveScreens or {}) then
            r.nextRetry=t+5
            RemoveInputBlock({Name="OnlineCoopHold"})
            RemoveInputBlock({Name="OnlineCoopJoin"})
            logLine("Recover sync requested "..scope)
            if Sync.isRoomLeader() then
                Sync.resendRoute(true)
                for slot in pairs(Net.players) do if slot~=me() and Sync.groupContains(slot) then Sync.sendRecovery(slot) end end
                Sync.banner("Party state sent",2)
            else
                r.requested=t
                send({e="retryRoom",tag=runTag()})
                Sync.banner("Requesting party state",3)
            end
        else Sync.banner("Recovery unavailable - Try again shortly",2) end
    end
    if r.requested and t-r.requested>5 then r.requested=nil Sync.banner("No matching room reply",2) end
    local enc=r.ref.Encounter
    if enc.Completed and not MP_Party.down and r.completedScope~=scope then
        r.completedScope=scope
        send({e="finishedRoom",scope=scope})
    end
    if enc.Completed or not r.proof or (enc.Name~="ArachneCombatF" and not cfg().ShareBossPhases) or cfg().ShareEnemyDamage==false
        or (r.nextFinish or 0)>t or Sync.talking() or Sync.otherTalking() then return end
    r.nextFinish=t+0.6
    for slot,key in pairs(r.proof) do
        local p=Sync.remote[slot]
        if key==scope and Net.players[slot] and p and p.ir and not p.dead and not p.dn and p.fr==runTag()
            and t-(p.t or 0)<15 and (p.dp==depth() or p.dp==depth()+1) then
            if enc.Name=="ArachneCombatF" then Sync.tryCocoon(r) return end
            for _,u in ipairs(r.units) do
                if u.IsBoss and u.MPReg==r.key then
                    if MP_Contract and MP_Contract.zag(r,u) then MP_Contract.follow(r,u,nil,true)
                    else fell(u) end
                end
            end
            return
        end
    end
end

function Sync.waitText(t)
    if Sync.hold then return "Saved party run - See the mod menu" end
    local link=Sync.connectionNotice
    if link and t-link.at<6 and not Net.isActive() and not Sync.talking() then
        if Net.isReconnecting() then return "Reconnecting to the party" end
        return "Co-op connection - See the mod menu"
    end
    local m=Sync.notice
    if m and m.gen==Sync.gen and t<m.untilTime then return m.text end
    if not Net.isActive() or Sync.talking() then return end
    local vote=Sync.voteText()
    if vote then return vote end
    if Sync.independentHere() and Sync.indPick and Sync.indPick.d==depth() then return "Door selected - waiting for the party" end
    if MP_Party.down or t>=(Sync.showWaitUntil or 0) then return end
    for slot,p in pairs(Sync.remote) do
        if p.talk and not p.dn and Net.players[slot] then return "In dialogue - "..MP_Party.shortName(playerName(slot)) end
    end
    return "Waiting for "..(Sync.room.waitName and MP_Party.shortName(Sync.room.waitName) or "the party")
end


-- The reward obstacle is chosen independently on each machine.
function Sync.tryCocoon(r)
    local room=r.ref
    local enc=room.Encounter
    if not enc or enc.Name~="ArachneCombatF" or enc.Completed or r.waitCocoon~=enc or r.openedCocoon then return end
    local id=room.SpawnRewardOnId
    local o=MapState.ActiveObstacles and MapState.ActiveObstacles[id]
    if not o or o.IsDead or o.ObjectId~=id or o.OnDeathFunctionName~="SpawnRoomReward"
        or not o.OnDeathFunctionArgs or o.OnDeathFunctionArgs.NofifyWaitersName~="ArachneRewardFound" then return end
    for _,v in ipairs(room.CoocoonIds or {}) do
        if id==v then
            r.openedCocoon=id
            local h=CurrentRun.Hero
            logLine("Party found Arachne's reward")
            thread(Kill,o,{AttackerTable=h,AttackerId=h.ObjectId,SourceWeapon="WeaponStaffSwing"})
            return
        end
    end
end

function Sync.installHooks()
	Net.partyBlock = Sync.dreamBlock
    if type(game.WaitForArachneRewardFound)=="function" then
        hook("WaitForArachneRewardFound",function(base,enc,...)
            local r=Sync.room
            r.waitCocoon=r.ref and r.ref.Encounter
            local res=table.pack(base(enc,...))
            r.waitCocoon=nil
            return table.unpack(res,1,res.n)
        end)
    end

    if type(game.GetWeaponAIData)=="function" then hook("GetWeaponAIData",Sync.pressureAttack) end
    if type(game.SetupBoss)=="function" then
        hook("SetupBoss",function(base,enemy,...)
            if not enemy and Sync.route.runId and Net.isActive() and Sync.mapName=="O_MiniBoss01" then
                logLine("Charybdis entrance missing a preplaced unit")
                return
            end
            if Sync.waitConversation(enemy) and Sync.barrier(enemy,true) then
                if enemy and enemy.Name=="CharybdisTentacle" then enemy.MPTentacleReady=true end
                return base(enemy,...)
            end
        end)
    end
    if type(game.BossIntro)=="function" then
        hook("BossIntro",function(base,...)
            if not Sync.route.runId or not inRun() or not Net.isActive() then return base(...) end
            local gen=Sync.gen
            Sync.bossIntroGen=gen
            local res=table.pack(base(...))
            if gen==Sync.gen then Sync.bossIntroGen=nil end
            return table.unpack(res,1,res.n)
        end)
    end
    if type(game.PlayTextLines)=="function" then
        hook("PlayTextLines",function(base,...)
            if not Sync.route.runId or not inRun() or not Net.isActive() then return base(...) end
            local gen=Sync.gen
            if Sync.talkGen~=gen then Sync.talkGen,Sync.talkCount=gen,0 end
            Sync.talkCount=Sync.talkCount+1
            if Sync.lastState then Sync.lastState.talk=true end
            local res=table.pack(base(...))
            if gen==Sync.gen then
                Sync.talkCount=math.max(0,Sync.talkCount-1)
                if Sync.lastState then Sync.lastState.talk=Sync.talking() or nil end
            end
            return table.unpack(res,1,res.n)
        end)
    end
    if type(game.SpawnErisForCurse)=="function" then hook("SpawnErisForCurse",Sync.entranceEris) end
    if type(game.AddInputBlock)=="function" and type(game.RemoveInputBlock)=="function" then
        hook("AddInputBlock",function(base,args,...)
            if args and args.Name=="ShowingInterstitial" then Sync.interstitialRoom=CurrentRun and CurrentRun.CurrentRoom end
            return base(args,...)
        end)
        hook("RemoveInputBlock",function(base,args,...)
            if args and args.Name=="ShowingInterstitial" then Sync.interstitialRoom=nil end
            return base(args,...)
        end)
    end
    if type(game.SetupRoomMultipleEncountersData)=="function" then hook("SetupRoomMultipleEncountersData",function(...) Sync.awaitPlan() return Sync.multiple(...) end) end
    if type(game.TyphonHeadGustPresentation)=="function" then
        MP_Combat.gustBase=game.TyphonHeadGustPresentation
        hook("TyphonHeadGustPresentation",function(base,u,...)
            MP_Combat.gustBase=base
            if guard("gustWarns",MP_Combat.gustWarns,u) then return end
            if u and u.Name=="TyphonHead" then u.GustWarning=now() end
            return base(u,...)
        end)
    end
    MP_Patterns.install(hook)
    hook("AIHealthThresholdReached", function(base, u, ...)
        if cfg().ShareBossPhases and u.IsBoss and u.MPReg == Sync.room.key and online()
            and Sync.route.runId and u.AIEndHealthThreshold and u.AIEndHealthThreshold > 0
            and not u.AIEndGroupHealthThreshold then
            local th = math.floor(u.AIEndHealthThreshold * 10000 + 0.5) / 10000
            local k=thresholdKey(u,th)
            if u.SharedThreshold ~= k then
                u.SharedThreshold = k
                local msg={e="phase", rk=u.MPReg, n=u.Name, th=th, ai=u.AIStageActive, stage=u.CurrentPhase}
                if Net.isHost() then
                    u.CoopPhases=u.CoopPhases or {}
                    u.CoopPhases[thresholdKey(u,u.AIEndHealthThreshold)]=copyMsg(msg)
                end
                send(msg)
            end
        end
        return base(u, ...)
    end)
    hook("CheckLastStand", function(base, victim, args, ...)
        if cfg().PartyRescue and victim == (CurrentRun and CurrentRun.Hero) and inRun() and args
            and Net.isActive() and Sync.route.runId and not Sync.route.rescueUsed
            and not SessionMapState.InfiniteDeathDefiance and not HasLastStand(victim)
            and not args.IgnoreLastStand then
            for slot, r in pairs(Sync.remote) do
                if Net.players[slot] and r.fr == runTag() and r.dp == depth() and r.m == currentMap()
                    and r.ir and not r.dead and (r.hp or 0) > 0 and now() - r.t < 1 then
                    Sync.route.rescueUsed = true
                    victim.LastStands = victim.LastStands or {}
                    table.insert(victim.LastStands,{Name="Default",HealFraction=0.25,ManaFraction=0.25})
                    guard("rescueNotice",notify,"Party rescue from " .. playerName(slot))
                    break
                end
            end
        end
        return base(victim, args, ...)
    end)
    MP_Guard.install(hook)
	MP_Party.install(hook)
	MP_Together.install(hook)
	MP_Signal.install(hook)
	MP_Effects.install(hook)
	MP_Builds.install(hook) -- before the numbers: their tab makes the list this one adds to
	MP_Stats.install(hook)
	-- a hit still waiting to be drawn when its fight is already over (a friend's
	-- late blow while the room is being left) has no shared bar to update any more;
	-- the game would end itself over that
	hook("GetDamagedFx", function(base, victim, projectile, args, ...)
		local name = base(victim, projectile, args, ...)
		Sync.sawSpark(victim, name, args)
		return name
	end)
	hook("UpdateGroupHealthBarReal", function(base, args)
		local room = CurrentRun and CurrentRun.CurrentRoom
		local enc = room and room.Encounter
		if not enc or not enc.HealthBarUnitIds or not enc.GroupMaxHealth then return end
		return base(args)
	end)
	hook("LoadMap", function(base, ...)
		Sync.loading = true
		return base(...)
	end)
	MP_Avatar.install(hook)
	MP_Pet.install(hook)
	MP_Raised.install(hook)
    hook("CheckPlayerOnFirePowers", function(base, args, ...)
		guard("avatarFire", MP_Avatar.fired, args)
        guard("playerAction", MP_Guard.action, args)
        return base(args, ...)
    end)
	hook("StartRoom", function(base, run, room, ...)
		holdRoom(room)
		guard("onStartRoom", Sync.onStartRoom, room)
		if room and Net.isActive() and Sync.route.runId then
			local t = now()
			Sync.entry = { room = room, thread = coroutine.running(), start = t, report = t + 4, stage = "StartRoom" }
		end
		if guard("riftRoom", riftRoom, room) then
			-- the skip door shows once the entrance has played (AnomalyEntrancePresentation)
			thread(function()
				wait(2.5)
				guard("offerRiftSkip", Sync.offerRiftSkip, room)
			end)
		end
		local entry = Sync.entry
		local result = table.pack(base(run, room, ...))
		if Sync.entry == entry then Sync.entry = nil end
		return table.unpack(result, 1, result.n)
	end)
	-- testing: every room rolls Chronos' rift (RunLogic.lua:642-646); whether it
	-- may happen there is still the game's call (AnomalyDoorRequirements, RoomData.lua:609-645)
	hook("CreateRoom", function(base, ...)
		local room = base(...)
		if cfg().ForceAsphodelRift == true and type(room) == "table" then room.AnomalyDoorChanceSuccess = true end
		return room
	end)
	-- Asphodel's rift: a skipped fight doesn't wait for its switch, nor set one out
	hook("HandleManualCapturePointStart", function(base, encounter, ...)
		if type(encounter) == "table" and encounter.MPRiftSkipped then return end
		return base(encounter, ...)
	end)
	-- the rift's fight begun here: too late to skip it
	hook("StartCapturePointEncounter", function(base, ...)
		guard("removeRiftDoor", removeRiftDoor)
		return base(...)
	end)
	hook("AddSimSpeedChange", function(base, name, ...)
		if guard("keepsTime", Sync.keepsTime, name) then return end
		return base(name, ...)
	end)
	if MP_Ring then MP_Ring.install(hook) end
	if MP_Trials then MP_Trials.install(hook) end
	if MP_Vows then MP_Vows.install(hook) end
	if MP_Contract and type(game.SpawnZagContract)=="function" then hook("SpawnZagContract", MP_Contract.spawn) end
	-- what the skip door runs (Sync.offerRiftSkip), by name as the game calls it
	game.OnlineCoop_SkipRift = function(usee)
		guard("useRiftDoor", Sync.useRiftDoor, usee)
	end
	hook("SetupUnit", function(base, unit, ...)
		if Net.isHost() and unit and unit.Name=="NPC_Eris_01" and CurrentRun and CurrentRun.CurrentRoom
            and Sync.erisRoom(CurrentRun.CurrentRoom) then CurrentRun.CurrentRoom.MPErisSeen=true end
        guard("registerUnit", Sync.registerUnit, unit)
		return base(unit, ...)
	end)
	hook("DamageEnemy", damageWrap)
	hook("Damage", damageWrap)
	hook("Kill", killWrap)
    -- Typhon's tail lies in wait and strikes when a player comes near. Each
    -- game watched its own player only, so it came down at another moment for
    -- everyone. Whoever is first sets it off for the party.
    if type(TyphonTailIntro)=="function" then
        hook("TyphonTailIntro", function(base, source, args, ...)
            local r=Sync.room
            if not r.key or not online() or not Sync.route.runId or cfg().SharedCombat==false then return base(source,args,...) end
            if r.ambushed then return end
            r.ambushed=true
            Net.sendEvent({e="ambush",rk=r.key})
            return base(source,args,...)
        end)
    end
	hook("SelectSpawnPoint", function(base, ...)
		local spot = Sync.spawnKey and guard("hostSpot", Sync.hostSpot, Sync.spawnKey)
		if spot then return spot end
		return MP_Patterns.landing(base, ...)
	end)
	if type(game.HandleEncounterPreSpawns) == "function" then
		hook("HandleEncounterPreSpawns", function(base, enc, ...)
			local co, main = coroutine.running()
			if not co or main or not CurrentRun or not Net.isActive() or Sync.isRoomLeader() then return base(enc, ...) end
			local prior = Sync.preSpawns[co]
			Sync.preSpawns[co] = { thread = co, room = CurrentRun.CurrentRoom, enc = enc }
			local result = table.pack(base(enc, ...))
			Sync.preSpawns[co] = prior
			return table.unpack(result, 1, result.n)
		end)
	end
	hook("HandleNextSpawn", function(base, encounter, ...)
		-- (encounter, ignoreSpawnPreferences, spawnInfo, overrides, args) at EncounterLogic.lua:752
		local seed, key = guard("spawnSeed", Sync.spawnSeed, "spawn", encounter, (select(2, ...)))
		if key and Sync.awaitSpot(key, encounter) then
			-- the fight was won meanwhile: nobody comes any more, and the game's
			-- wait for the next kill is over as well
			thread(function() wait(0.05) notifyExistingWaiters("RequiredEnemyKilled") end)
			return nil
		end
		-- the wave enemy it spawns is set up inside (thread(SetupUnit) at EncounterLogic.lua:882)
		Sync.waveSpawn = Sync.waveSpawn + 1
		local outerKey, outerSub, outerBatch = Sync.spawnKey, Sync.spawnSub, Sync.spawnBatch
		Sync.spawnKey, Sync.spawnSub, Sync.spawnBatch = key, 0, {}
		-- HandleNextSpawn has no waits of its own (EncounterLogic.lua:752-894).
		-- Should SelectSpawnPoint or SpawnUnitGroup wait, Lua 5.2 yields across
		-- this pcall, and Sync.tagWaveSpawn sorts out what other threads set up.
		local res
		if seed then
			res = table.pack(pcall(withSeed, seed, base, encounter, ...))
		else
			res = table.pack(pcall(base, encounter, ...))
		end
		local batch = Sync.spawnBatch
		Sync.spawnKey, Sync.spawnSub, Sync.spawnBatch = outerKey, outerSub, outerBatch
		Sync.waveSpawn = math.max(0, Sync.waveSpawn - 1)
		if not res[1] then error(res[2], 0) end
		guard("spawnDone", Sync.spawnDone, encounter, res[2])
		guard("tagWaveSpawn", Sync.tagWaveSpawn, res[2], key, batch)
		guard("spots", Sync.shareSpots, batch, key, res[2])
		return table.unpack(res, 2, res.n)
	end)
	Sync.waveHooked = type(game.HandleNextSpawn) == "function"
	-- which enemy spawns next (EncounterLogic.lua:940)
	hook("GetNextSpawn", function(base, encounter, ...)
		local seed = guard("spawnSeed", Sync.spawnSeed, "pick", encounter)
		if not seed then return base(encounter, ...) end
		return withSeed(seed, base, encounter, ...)
	end)
	-- each kind's count at a wave's start (RoomLogic.lua:3744-3776)
	hook("CalcTotalSpawns", function(base, currentRun, currentRoom, currentEncounter, spawnInfo, ...)
		local h = type(currentEncounter) == "table" and currentEncounter.MPHost
		if type(h) ~= "table" or type(h.key) ~= "string" then
			return base(currentRun, currentRoom, currentEncounter, spawnInfo, ...)
		end
		local seed = hashText(h.key .. "|count|" .. tostring(currentEncounter.CurrentWaveNum) .. "|"
			.. tostring(type(spawnInfo) == "table" and spawnInfo.Name))
		local count=Sync.withHostInputs(h, withSeed, seed, base, currentRun, currentRoom, currentEncounter, spawnInfo, ...)
        return Sync.pressureCount(count,currentEncounter,currentRoom,spawnInfo)
	end)
	hook("HandleEnemySpawns", function(base, encounter, ...)
		if guard("skipWonFight", Sync.skipWonFight, encounter) then return base(encounter, ...) end
		-- wait() stays outside pcall, so this thread never yields across it
		local prior = Sync.entryStage("encounter readiness")
		local w = guard("waitForParty", Sync.partyWaitBegin, encounter)
		while w do
			local step = guard("waitForParty", Sync.partyWaitStep, w)
			if step == "abort" then if prior then Sync.entryStage(prior) end return end
			if step ~= "wait" then break end
			rest(0.25)
		end
		if prior then Sync.entryStage(prior) end
		guard("wavePace", Sync.keepWavePace, encounter)
		return base(encounter, ...)
	end)
	hook("AttemptUseDoor", function(base, door, ...)
		local blocked = MP_Contract and MP_Contract.block(door)
		if blocked then notify(blocked, "contract") return end
		if online() and Sync.route.runId and inRun() and guard("doorInUse", doorInUse) then return end
		-- a lock that is fought open: no vote and no going through yet
		if guard("tryLock", MP_Together.tryLock, door) then return base(door, ...) end
        if Sync.independentHere() then
            if Sync.goingThrough~=door and guard("independentPick",Sync.independentPick,door) then return end
            if Sync.goingThrough==door and Sync.groupPlan(depth()+1) then return base(door,...) end
        end
		if guard("hostVotes", Sync.hostVotes, door) or guard("pickDoor", Sync.pickDoor, door) then return end
		if online() and inRun() and guard("tooDear", Sync.tooDear, door) then return base(door, ...) end
		local poor = Sync.goingThrough ~= door and online() and inRun() and guard("friendCantPay", Sync.friendCantPay, door)
		if poor then notify(poor, "door") return end
		local reason = guard("doorBlock", Sync.doorBlockReason)
		if reason and guard("isAutoDoor", Sync.isAutoDoor, door) then
			-- Nobody can use an auto door again, so it tries until it may go
			-- (it runs in a thread of its own; wait() stays outside pcall).
			-- Otherwise a friend whose rift out of Asphodel opened before the
			-- host had gone through stayed there for good.
			local room = CurrentRun.CurrentRoom
			logLine("Auto exit door waits: " .. reason)
			while reason do
				notify(reason, "door")
				wait(0.05) -- the host's word starts everybody's way out
				if not guard("autoDoorWaiting", Sync.autoDoorWaiting, door, room) then return end
				reason = guard("doorBlock", Sync.doorBlockReason, true)
			end
			while PlayingTextLines do wait(0.1) end
			logLine("Auto exit door goes")
		elseif reason then
			notify(reason, "door")
			return
		end
		door = guard("ephyraExit",Sync.ephyraExit,door) or door
		local lead = guard("announceExit", Sync.announceExit, door)
		if lead and not select(2, coroutine.running()) then wait(lead) end
		return base(door, ...)
	end)
	hook("UseEscapeDoor", gateRunStart)
	hook("UseDreamRunDoor", Sync.dreamDoor)
	hook("LeaveRoom", function(base, currentRun, door, ...)
		guard("onLeaveRoom", Sync.onLeaveRoom, currentRun, door)
		-- LeaveRoom yields in its exit presentation, then chooses the next
		-- room's encounter (RoomLogic.lua:4334, 4380); see Sync.chooseEncounter
		-- (no pcall around it: the game's waits must not cross one)
		Sync.leavingDoor = type(door) == "table" and { door = door, d = depth() } or nil
		local res = table.pack(base(currentRun, door, ...))
		Sync.leavingDoor = nil
		return table.unpack(res, 1, res.n)
	end)
	hook("RandomSetNextInitSeed", function(base, ...)
		Sync.awaitPlan(true)
		local res = table.pack(base(...))
		guard("afterNextSeed", Sync.afterNextSeed)
		return table.unpack(res, 1, res.n)
	end)
	hook("RandomSynchronize", function(base, offset, rngId, ...)
		local res = table.pack(base(offset, rngId, ...))
		guard("saltRng", Sync.saltRng, offset, rngId)
		return table.unpack(res, 1, res.n)
	end)
	hook("ChooseEncounter", function(base, ...)
		Sync.awaitPlan()
		return Sync.chooseEncounter(base, ...)
	end)
	-- a Fields room without its reward cages gets them instead of stopping the game
	hook("SpawnRewardCages", function(base, room, ...)
		guard("fixCages", Sync.fixCages, room)
		local same = guard("sameDice", Sync.sameDice, room, "cages")
		local res = table.pack(base(room, ...))
		if Sync.dice == same then Sync.dice = nil end
		thread(Sync.runCageOrders)
		return table.unpack(res, 1, res.n)
	end)
	hook("PlayInteractAnimation", function(base, ...)
		-- a friend opened that cage, not this player
		if Sync.cageOrdered then return end
		return base(...)
	end)
	hook("StartFieldsEncounter", function(base, cage, args, ...)
		if Sync.cageOrdered or guard("openCage", Sync.openCage, cage) ~= true then return base(cage, args, ...) end
		-- the fight comes with the host's word; this stays with it, as the game's own does
		local ref, deadline = CurrentRun.CurrentRoom, now() + 600
		while CurrentRun.CurrentRoom == ref and now() < deadline and cage.MPAsked and cage.Encounter and not cage.Encounter.Completed do wait(0.2) end
	end)
	for _, name in ipairs({ "SetupEncounter", "GenerateEncounter", "FillEnemyTypes", "FillEnemyCounts" }) do
		counted(name)
	end
	-- The game swaps in three Apollo boons for the second room of a save's very
	-- first run, whatever the reward is, because it also forces an Apollo boon
	-- there. A newcomer following the host can get another reward instead: a Pom
	-- then offers boons they don't own, which is a fatal script error.
	hook("IsBossDifficultyShrineUpgradeActive", function(base, source, args)
		return Sync.bossDifficulty(base, source, args)
	end)
	hook("SetTraitsOnLoot", function(base, loot, ...)
		local room = CurrentRun and CurrentRun.CurrentRoom
		local forced = type(room) == "table" and room.ForceLootTableFirstRun
		if not forced or type(loot) ~= "table" or not online() or Sync.lootOffers(loot, forced[1]) then
			return Sync.offerRoll(base,loot,...)
		end
		room.ForceLootTableFirstRun = nil
		local res = table.pack(Sync.offerRoll(base,loot,...))
		room.ForceLootTableFirstRun = forced
		return table.unpack(res, 1, res.n)
	end)
	hook("StartNewRun", function(base, ...)
		Sync.choseStart = false
		if MP_Vows then
			local spec = Net.isActive() and not Net.isHost() and followHostStart() and Sync.hostRoute.start or nil
			MP_Vows.begin(spec)
		end
		Sync.startingRun = true
		local res = table.pack(base(...))
		Sync.startingRun = false
		if MP_Vows then MP_Vows.bind() end
		guard("afterStartNewRun", Sync.afterStartNewRun)
		return table.unpack(res, 1, res.n)
	end)
	hook("ChooseStartingRoom", function(base, ...)
		return Sync.chooseStartingRoom(base, ...)
	end)
	-- The exits unlock: UnlockRoomExits ends by calling DoUnlockRoomExits
	-- (RoomLogic.lua:3843), which gives each door its room and draws its reward.
	-- A friend's doors wait there for the host's (see Sync.hostDoorsWaitBegin),
	-- in a thread of their own since nothing runs after it. Loading a save
	-- (RestoreUnlockRoomExits, :1577) doesn't wait, unless a shared run goes on.
	local unlocking = setmetatable({}, { __mode = "k" })
	hook("UnlockRoomExits", function(base, ...)
		local co = coroutine.running()
		if co then unlocking[co] = true end
		local res = table.pack(base(...))
		if co then unlocking[co] = nil end
		guard("onRoomCleared", Sync.onRoomCleared)
		return table.unpack(res, 1, res.n)
	end)
	hook("DoUnlockRoomExits", function(base, run, room, ...)
		local co = coroutine.running()
		local loaded = type(room) == "table" and Sync.resumedRoom == room.Name
		if loaded then Sync.resumedRoom = nil end
		local w = co and (unlocking[co] or loaded) and guard("hostDoorsWait", Sync.hostDoorsWaitBegin, room) or nil
		if w then
			guard("onRoomCleared", Sync.onRoomCleared)
			local args = table.pack(run, room, ...)
			thread(function()
				-- wait() stays outside pcall
				while true do
					local step = guard("hostDoorsWait", Sync.hostDoorsWaitStep, w)
					if step == "abort" then return end
					if step ~= "wait" then break end
					wait(0.1)
				end
				base(table.unpack(args, 1, args.n))
				guard("afterUnlockExits", Sync.afterUnlockExits)
			end)
			return
		end
		local res = table.pack(base(run, room, ...))
		guard("afterUnlockExits", Sync.afterUnlockExits)
		guard("onRoomCleared", Sync.onRoomCleared)
		return table.unpack(res, 1, res.n)
	end)
	-- a friend's door gets the host's room just before its reward is drawn
	-- (RoomLogic.lua:4004); rerolls redraw with ReUseIds and keep the room
	hook("ShipsEncounterSetup", function(base, enc, ...)
		local w = guard("wheelsBegin", Sync.wheelsBegin, enc)
		Sync.wheelsWait = w and CurrentRun.CurrentRoom or nil -- the wheel here is still the last fight's
		while w do
			-- wait() stays outside pcall
			local step = guard("wheelsWait", Sync.wheelsWaitStep, w)
			if step == "abort" then Sync.wheelsWait = nil return end
			if step ~= "wait" then break end
			wait(0.1)
		end
		Sync.wheelsWait = nil
		-- without a wheel the game's own function stops the whole game (RoomLogic.lua:1380)
		if GetIdsByType({ Name = "ShipsSteeringWheel" })[1] == nil then
			logLine("No wheel for " .. tostring(type(enc) == "table" and enc.Name) .. ": the fight starts by itself")
			Sync.wheels = nil
			return
		end
		local pending={room=CurrentRun.CurrentRoom,enc=enc}
        Sync.drawingChoice=pending
        local result=table.pack(base(enc,...))
        if Sync.drawingChoice==pending then Sync.drawingChoice=nil end
        if Sync.spectatorChoice==pending then Sync.spectatorChoice=nil end
        return table.unpack(result,1,result.n)
    end)
    hook("RandomChance", function(base, chance, rng, ...)
		if Sync.dice and rng == nil then
			local throw = Sync.diceChance(chance)
			if throw then return base(chance, throw, ...) end
		end
		if rng ~= nil then return base(chance, rng, ...) end
		if Sync.wheels == nil then return base(chance, ...) end
		local two = guard("wheelCount", Sync.wheelCount, chance)
		local rolled = base(chance, ...)
		if two ~= nil then return two end
		return rolled
	end)
	hook("ChooseNextRewardStore", function(base, run, ...)
		local store = base(run, ...)
		return Sync.wheels and guard("wheelStore", Sync.wheelStore, run) or store
	end)
	hook("ChooseRoomReward", function(base, run, room, storeName, chosen, args, ...)
		local kind = Sync.wheels and guard("wheelReward", Sync.wheelReward, run, room, storeName, chosen, args)
		if kind then return kind end
		return base(run, room, storeName, chosen, args, ...)
	end)
	hook("SetupRoomReward", function(base, run, room, chosen, args, ...)
		local res = table.pack(base(run, room, chosen, args, ...))
		if Sync.wheels then guard("wheelGod", Sync.wheelGod, run, room, chosen, args) end
		return table.unpack(res, 1, res.n)
	end)
	hook("CreateDoorRewardPreview", function(base, door, chosenRewardType, chosenLootName, index, args, ...)
		if Sync.wheels or Sync.drawingChoice then guard("wheelDrawn", Sync.wheelDrawn, door) end
		if chosenRewardType == nil and not (type(args) == "table" and args.ReUseIds) then
			guard("beforeDoorPreview", Sync.beforeDoorPreview, door)
		end
		return base(door, chosenRewardType, chosenLootName, index, args, ...)
	end)
	-- door rerolls (InteractLogic.lua:1351-1386): a friend's would be spent for
	-- nothing, so it isn't; the host's new room goes out
	hook("AttemptReroll", function(base, run, target, ...)
		if guard("rerollBlocked", Sync.rerollBlocked, target) then return end
		local res = table.pack(base(run, target, ...))
		guard("afterReroll", Sync.afterReroll, target)
		return table.unpack(res, 1, res.n)
	end)
	-- rooms count from the host's for a friend who joined its run on the way
	hook("GetRunDepth", function(base, run, ...)
		local d = base(run, ...)
		local more = type(run) == "table" and run.MPDepth
		return type(d) == "number" and type(more) == "number" and d + more or d
	end)
	hook("RequestSave", function(base, args, ...)
		guard("beforeSave", Sync.beforeSave, args)
		-- nothing of the mod's stays in the save
		guard("avatarSave", MP_Avatar.listen, false)
		return base(args, ...)
	end)
	hook("StartRoomPresentation", function(base, run, room, ...)
		if Sync.entry and Sync.entry.room == room then Sync.entry.presenting = true end
		Sync.entryStage("party arrival")
		local w = guard("startTogether", Sync.startTogetherBegin, room)
		-- wait() stays outside pcall
		while w and guard("startTogether", Sync.startTogetherStep, w) do rest(0.05) end
		Sync.entryStage("presentation")
		-- a run's first room can't open for all at once (friends may still be in the
		-- Crossroads), so its enemies wait until everyone has the controls
		Sync.settingUp = now()
		base(run, room, ...)
		Sync.settingUp = nil
	end)
	hook("RestoreUnlockRoomExits", function(base, run, room, ...)
		Sync.settingUp = nil
		holdRoom(room)
		return base(run, room, ...)
	end)
	hook("KillHero", function(base, ...)
		guard("onHeroDeath", Sync.onHeroDeath)
		return base(...)
	end)

	OnAnyLoad({ function(triggerArgs)
		guard("onMapLoad", Sync.onMapLoad, triggerArgs and triggerArgs.name)
	end })

	logLine("hooks installed: " .. table.concat(Sync.hooks, ", "))
	if #Sync.missing > 0 then logLine("not found in this game version: " .. table.concat(Sync.missing, ", ")) end

	Sync.installPlaces(hook)

	-- Start ticking right away only if a map is already loaded (e.g. a hot
	-- reload). At early mod load the game's thread scheduler isn't ready
	-- (SessionMapState is nil) and OnAnyLoad starts the loop instead.
	if game.SessionMapState ~= nil then
		Sync.gen = Sync.gen + 1
		guard("startLoop", thread, Sync.loop, Sync.gen)
	end
end

Sync.own = { online = online, me = me, send = send, inRun = inRun, depth = depth, runTag = runTag, playerName = playerName,
	requiredLeft = requiredLeft, alive = alive, roomOf = roomOf, lidOf = lidOf, roomKey = roomKeyFor, offeredDoors = offeredDoors, currentMap = currentMap, fightIndex = fightIndex, settingUp = function() return Sync.loading or Sync.settingUpNow() end }

return Sync
