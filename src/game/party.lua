-- The party beyond a single fight: a fallen player stays in the run and watches
-- the others until one of them spends a revive token, a paused player stays
-- visible, and the doors wait until everyone has taken their reward.
local P = {}
MP_Party = P

local net = MP_Net
local clock = (rom.socket or require("socket")).gettime
local function S() return MP_Sync end
local function L() return MP_Sync.own end -- sync.lua's own helpers
local FLAG = "CoopFallen"

P.RISE_FRACTION = 0.5   -- health and magick a revived player gets
P.FALL_TIME = 1.8       -- how long the fall is seen before the camera moves on
P.LOST_WAIT = 45        -- a fallen player waits this long for a dropped party to come back

local function hero() return CurrentRun and CurrentRun.Hero end
local function cost() return math.max(0, tonumber(config.ReviveTokenCost) or 200) end
local function shared() return S().route.runId ~= nil and L().online() and L().inRun() end

-- ------------------------------------------------------------ who is standing

local function sameRun(slot, r)
	return net.players[slot] and r.ir and not r.dead and r.fr == L().runTag()
end

function P.standing()
	local list = {}
	for slot, r in pairs(S().remote) do
		if sameRun(slot, r) and not P.isFallen(slot, r) and clock() - (r.t or 0) < 30 then list[#list + 1] = slot end
	end
	table.sort(list)
	return list
end

function P.fallScope()
	if P.fallRun ~= CurrentRun or P.fallTag ~= L().runTag() then
		P.fallRun, P.fallTag = CurrentRun, L().runTag()
		P.fallIds, P.risenFalls, P.fellAt = {}, {}, {}
	end
end

function P.observedFall(slot)
	P.fallScope()
	local r = S().remote[slot]
	return r and r.fall or P.fallIds[slot]
end

function P.isFallen(slot, r)
	local fall = P.observedFall(slot)
	return r.dn and (not fall or P.risenFalls[slot] ~= fall)
end

function P.fallen()
	local list = {}
	for slot, r in pairs(S().remote) do
		if sameRun(slot, r) and P.isFallen(slot, r) then list[#list + 1] = slot end
	end
	table.sort(list, function(a, b)
		local x, y = P.fellAt[a] or 0, P.fellAt[b] or 0
		if x ~= y then return x < y end
		return a < b
	end)
	return list
end
P.fellAt = {}
P.fallIds, P.risenFalls = {}, {}

-- In a text, {G}, {A2} and the like become the game's own picture of the key or
-- button bound to that control. The game draws them for the device used last:
-- keyboard and mouse, or the Xbox, PlayStation or Switch controller in use.
local PROMPT_SCALE = 1.1
P.PROMPT_SCALE = PROMPT_SCALE
P.HUD_SCALE = 0.62
P.TICK_SCALE = 0.42
local REVIVE_PROMPT = "{G}  Revive"
local prompts = {} -- the text boxes with such pictures

local function deviceInUse()
	if type(GetConfigOptionValue) ~= "function" then return "" end
	local function option(name)
		local ok, value = pcall(GetConfigOptionValue, { Name = name })
		return tostring(ok and value)
	end
	return option("UseMouse") .. "/" .. option("ControlsStyle")
end

local function addPrompt(id, text)
	if tostring(text):find("{", 1, true) then prompts[id] = true end
end

local function dropPrompts(ids)
	for _, id in ipairs(ids) do prompts[id] = nil end
end

P.addPrompt, P.dropPrompts = addPrompt, dropPrompts

-- The new pictures show by themselves, but have another width. Laying the text
-- out again keeps it centered and its box the right size.
function P.deviceTick()
	local now = deviceInUse()
	if P.device == now then return end
	P.device = now
	for id in pairs(prompts) do pcall(ModifyTextBox, { Id = id, ReReadTextImmediately = true }) end
end

-- ------------------------------------------------------------------- falling

-- Kill(hero): true when the player falls here instead of leaving the run.
-- Save the earned build on this run, independent of any spectator body.
function P.rememberRewards(h)
    local snap={hp=h.MaxHealth,mp=h.MaxMana,items={}}
    CurrentRun.MPRewards=snap
    for _,t in pairs(h.Traits or {}) do
        if t.Name and not t.RemainingUses and not t.RemainingRooms and
          (t.Name:match("^RoomReward") or t.IsHammerTrait or (IsGodTrait and IsGodTrait(t.Name))) then
            snap.items[#snap.items+1]=DeepCopyTable(t)
        end
    end
    S().logLine("Fall with Life "..tostring(snap.hp)..", Magick "..tostring(snap.mp)..", rewards "..#snap.items)
end

function P.restoreRewards(h)
    local snap=CurrentRun.MPRewards
    if not snap then return end
    local owned,slots={},{}
    for _,t in pairs(h.Traits or {}) do
        if t.Name then owned[t.Name]=(owned[t.Name] or 0)+1 end
        if t.Slot then slots[t.Slot]=t.Name end
    end
    for _,t in ipairs(snap.items) do
        if (owned[t.Name] or 0)>0 then
            owned[t.Name]=owned[t.Name]-1
        elseif not t.Slot or not slots[t.Slot] or slots[t.Slot]==t.Name then
            S().guard("recover reward",AddTraitToHero,{TraitData=t,PreProcessedForDisplay=true})
        end
    end
    local cap=HasHeroTraitValue and HasHeroTraitValue("CapMaxHealth")
    if snap.hp and (h.MaxHealth or 0)<snap.hp and not (cap and IsTraitActive(cap) and (cap.CapMaxHealth or 0)>0) then
        h.MaxHealth=snap.hp
    end
    if snap.mp and (h.MaxMana or 0)<snap.mp then h.MaxMana=snap.mp end
    S().logLine("Revive with Life "..tostring(h.MaxHealth)..", Magick "..tostring(h.MaxMana))
end

function P.waitSign(on)
    local old=P.dialogSign
    if old and old.gen~=S().gen then dropPrompts(old.ids) old=nil P.dialogSign=nil end
    if old and on and old.label~=on then P.waitSign(false) old=nil end
    if not on then
        if old then dropPrompts(old.ids) for _,id in ipairs(old.ids) do pcall(Destroy,{Id=id}) end end
        P.dialogSign=nil
        return
    end
    if old or not ScreenWidth or not ScreenHeight then return end
    -- The box behind the game's own prompts ("Proceed?"). It sizes itself to the
    -- text on the same object, and sits 80 above it, so the text does too.
    local sign={gen=S().gen,ids={},label=on}
    P.dialogSign=sign
    local id=CreateScreenObstacle({Name="BlankObstacle",Group="HUD_Main",X=ScreenWidth/2,Y=ScreenHeight*0.15+80})
    sign.ids[1]=id
    CreateTextBox({Id=id,Text=MP_Texts and MP_Texts.t(type(on)=="string" and on or "Waiting for everyone to finish dialogue") or (type(on)=="string" and on or "Waiting for everyone to finish dialogue"),OffsetY=-80,
        Font=MP_Texts and MP_Texts.font() or "P22UndergroundSCMedium",FontSize=16,TextSymbolScale=PROMPT_SCALE,Color={1,1,1,1},Justification="Center",
        OutlineThickness=2,OutlineColor={0,0,0,1},ShadowColor={0,0,0,1},ShadowOffset={0,2}})
    addPrompt(id,on)
    SetAnimation({DestinationId=id,Name="InteractBacking"})
end

function P.catchDeath(victim, args)
	if victim == hero() and MP_Trials and MP_Trials.leaves() then return false end
	if P.finishing or victim ~= hero() or (config.ReviveTokens == false and config.ReviveOnBoon ~= true) then return false end
	if P.down then return true end
	if not shared() or CurrentRun.Cleared or victim.IsDead then return false end
	-- the story's own deaths (endings) name no attacker and no damage
	if type(args) ~= "table" or not (args.Killed or args.AttackerTable or args.AttackerName or args.DamageAmount) then return false end
	if #P.standing() == 0 then return false end
	local killer = args.AttackerTable
	CurrentRun.MPFallSerial = (CurrentRun.MPFallSerial or 0) + 1
	P.down = { at = clock(), room = CurrentRun.CurrentRoom, id = CurrentRun.MPFallSerial,
		by = args.AttackerName or type(killer) == "table" and killer.Name or args.SourceWeapon }
	CurrentRun.MPDown = true
	MP_Stats.add("falls", 1)
	S().guard("remember rewards", P.rememberRewards, victim)
	victim.Health = 0
	P.hold(true)
	S().logLine("You fell; the run goes on for the others")
	S().guard("fall look", function()
		SetAnimation({ Name = "MelinoeDeathEscape", DestinationId = victim.ObjectId })
		PlaySound({ Name = "/SFX/DeathDefianceActivate", Id = victim.ObjectId })
	end)
	FrameState.RequestUpdateHealthUI = true
	L().send({ e = "down", run = L().runTag(), fall = P.down.id })
	return true
end

-- Takes the controls and keeps the body out of the fight, or gives it all back.
function P.hold(on)
	local h = hero()
	if not h or not h.ObjectId then return end
	local g = S().guard
	h.UntargetableFlags = h.UntargetableFlags or {}
	if on then
		P.down.hero = h.ObjectId
		g("fallen controls", FreezePlayerUnit, FLAG, { DisableTray = true, DisableCodex = true, DisableInventory = true,
			AllowedKeys = { "Attack1", "Attack2", "Attack3" } })
		P.disarm(true)
		g("fallen safe", SetPlayerInvulnerable, FLAG)
		g("fallen force", AddPlayerImmuneToForce, FLAG)
		g("fallen phasing", SetPlayerPhasing, FLAG)
		h.UntargetableFlags[FLAG] = true
		g("fallen walls", SetUnitProperty, { DestinationId = h.ObjectId, Property = "CollideWithObstacles", Value = false })
	else
		h.UntargetableFlags[FLAG] = nil
		g("risen controls", UnfreezePlayerUnit, FLAG)
		P.disarm(false)
		g("risen safe", SetPlayerVulnerable, FLAG)
		g("risen force", RemovePlayerImmuneToForce, FLAG)
		g("risen phasing", SetPlayerUnphasing, FLAG)
		g("risen walls", SetUnitProperty, { DestinationId = h.ObjectId, Property = "CollideWithObstacles", Value = true })
		P.show(true)
	end
end

-- The attack buttons switch the camera, so they stay on; the weapons don't.
P.armed = {}
function P.disarm(on)
	local h = hero()
	if not h or type(SetWeaponProperty) ~= "function" then return end
	if P.armedOf ~= h.ObjectId then P.armed, P.armedOf = {}, h.ObjectId end
	if on then
		for name, held in pairs(MapState.EquippedWeapons or {}) do
			if held and not P.armed[name] then
				local ok, was = pcall(GetWeaponDataValue, { Id = h.ObjectId, WeaponName = name, Property = "Enabled" })
				if not ok or was ~= false then
					P.armed[name] = true
				end
			end
		end
	end
	for name in pairs(P.armed) do
		pcall(SetWeaponProperty, { WeaponName = name, DestinationId = h.ObjectId, Property = "Enabled", Value = not on })
	end
	if not on then P.armed = {} end
end

function P.show(on)
	local h = hero()
	if not h or not h.ObjectId then return end
	-- (not told to the others: they have no body of ours to fade)
	local set = { Id = h.ObjectId, Fraction = on and 1 or 0, Duration = on and 0.2 or 0 }
	if MP_Avatar.replay then MP_Avatar.replay(SetAlpha, set) else pcall(SetAlpha, set) end
end

-- ---------------------------------------------------------------- spectating

local function watchable()
	local list = {}
	for _, slot in ipairs(P.standing()) do
		if S().ghosts[slot] then list[#list + 1] = slot end
	end
	return list
end

function P.turn(step)
	local d = P.down
	if not d or d.falling then return end
	local list = watchable()
	if #list == 0 then return end
	local at = 0
	for i, slot in ipairs(list) do if slot == d.watch then at = i end end
	if at == 0 then at = step > 0 and 0 or 1 end
	d.watch = list[(at - 1 + step) % #list + 1]
	d.shown = nil
	pcall(PlaySound, { Name = "/SFX/Menu Sounds/GeneralWhooshMENU" })
end

local function look(id, duration)
	P.camera = true
	pcall(LockCamera, { Id = id, Duration = duration, Retarget = true })
	P.camera = nil
end

local function follow(d, t)
	local h = hero()
	local g = d.watch and S().ghosts[d.watch]
	if not g or not net.players[d.watch] or (S().remote[d.watch] or {}).dn then
		local list = watchable()
		d.watch = list[1]
		g = d.watch and S().ghosts[d.watch]
		d.shown = nil
	end
	if not g then return end
	if d.shown ~= g.id then
		look(g.id, d.shown and 0.35 or 0.6)
		d.shown = g.id
	end
	-- the unseen body goes along: the game wakes and draws what is near it
	if t - (d.moved or 0) > 0.2 then
		d.moved = t
		pcall(Teleport, { Id = h.ObjectId, OffsetX = g.px or g.x, OffsetY = g.py or g.y })
	end
end

-- Presentations lock the camera on the hero again and again.
function P.cameraArgs(args)
	local d, h = P.down, hero()
	if P.camera or not d or d.falling or type(args) ~= "table" or not h then return args end
	local g = d.watch and S().ghosts[d.watch]
	if not g then return args end
	if args.Id == h.ObjectId then
		local a = {}
		for k, v in pairs(args) do a[k] = v end
		a.Id = g.id
		return a
	elseif type(args.Ids) == "table" then
		local a, ids = {}, {}
		for k, v in pairs(args) do a[k] = v end
		for i, id in pairs(args.Ids) do ids[i] = id == h.ObjectId and g.id or id end
		a.Ids = ids
		return a
	end
	return args
end

-- What the overlay shows (read on the render thread: plain values only).
function P.watching()
	local d = P.down
	return d and (d.watch or true) or nil
end

-- ------------------------------------------------------------- the room's way

-- A fallen player takes no reward, so nothing of theirs keeps the doors shut.
local function openWay(room, t)
    if room.Leaving or L().settingUp() or type(CheckRoomExitsReady) ~= "function"
        or next(RequiredKillEnemies or {}) ~= nil or not room.ActiveEncounters
        or (room.ExitsUnlocked and not next(MapState.RoomRequiredObjects or {})) then
        P.exitReadyAt = nil
        return
    end
    local keep = MapState.RoomRequiredObjects
    MapState.RoomRequiredObjects = {}
    local ok, ready = pcall(CheckRoomExitsReady, room)
    MapState.RoomRequiredObjects = keep
    if not ok or ready ~= true then P.exitReadyAt = nil return end
    if P.wayRoom ~= room then P.wayRoom, P.exitReadyAt = room, nil end
    P.exitReadyAt = P.exitReadyAt or t
    if t - P.exitReadyAt < 1.5 then return end
    P.exitReadyAt = nil
    -- Rewards can spawn after UnlockRoomExits. Don't trigger its presentation twice.
    MapState.RoomRequiredObjects = {}
    if not room.ExitsUnlocked then thread(UnlockRoomExits, CurrentRun, room) end
end

-- A scripted pickup can leave UseLoot set after the choice has closed.
-- Never override a screen, required pickup, input lock or an unopened exit.
local staleRoom, since
function P.choosing()
    if P.down or not shared() then staleRoom=nil return nil end
    local h, room = hero(), CurrentRun.CurrentRoom
    if room.Leaving or h.IsDead or L().settingUp() then staleRoom=nil return nil end
    if ActiveScreens and (ActiveScreens.UpgradeChoice or ActiveScreens.SpellScreen or ActiveScreens.TalentScreen
        or ActiveScreens.WeaponUpgradeScreen or ActiveScreens.Store or ActiveScreens.SurfaceShop) then
        staleRoom=nil return true
    end
    if type(HasRoomRequiredObject) == "function" and L().requiredLeft() == 0 then
        local ok, left = pcall(HasRoomRequiredObject)
        if ok and left then staleRoom=nil return true end
    end
    if not (h.UntargetableFlags and h.UntargetableFlags.UseLoot) then staleRoom=nil return nil end
    if not room.ExitsUnlocked or not IsInputAllowed or not IsInputAllowed({}) or (ActiveScreens and next(ActiveScreens)) then
        staleRoom=nil return true
    end
    if staleRoom ~= room then staleRoom,since=room,clock() end
    if clock()-since < 2 then return true end
end

-- -------------------------------------------------------------------- rising

function P.rise(from, whole)
	local d, h = P.down, hero()
	if not d or not h then return end
	P.hold(false)
	S().guard("restore rewards", P.restoreRewards, h)
	CurrentRun.MPRewards=nil
	P.down, CurrentRun.MPDown = nil, nil
	local g = from and S().ghosts[from] or d.watch and S().ghosts[d.watch]
	if g then pcall(Teleport, { Id = h.ObjectId, OffsetX = (g.px or g.x) + 90, OffsetY = (g.py or g.y) + 45 }) end
	local part = whole and 1 or P.RISE_FRACTION
	local most = type(GetHeroMaxAvailableHealth) == "function" and GetHeroMaxAvailableHealth() or h.MaxHealth
	h.Health = math.max(1, math.floor(most * part + 0.5))
	if h.MaxMana then h.Mana = math.floor(h.MaxMana * part + 0.5) end
	S().guard("rise look", function()
		look(h.ObjectId, 0.4)
		SetAnimation({ Name = "Melinoe_LastStand_Fire", DestinationId = h.ObjectId })
		CreateAnimation({ Name = "LastStandFxBurst", DestinationId = h.ObjectId })
		PlaySound({ Name = "/SFX/DeathDefianceActivate", Id = h.ObjectId })
		FrameState.RequestUpdateHealthUI = true
		if UpdateManaMeterUI then UpdateManaMeterUI() end
	end)
	S().guard("rise shield", SetPlayerInvulnerable, "CoopRisen")
	thread(function()
		wait(2.5)
		if hero() == h and h.ObjectId then SetPlayerVulnerable("CoopRisen") end
	end)
end

-- Nobody is left standing: the run ends the way the game ends it.
function P.finish(why)
	local d, h = P.down, hero()
	if not d or not h then return end
	S().logLine("The run ends: " .. why)
	P.hold(false)
	P.down, CurrentRun.MPDown, P.finishing = nil, nil, true
	look(h.ObjectId, 0)
	h.Health = 0
	thread(function()
		Kill(h, { AttackerName = d.by, DamageAmount = 1, Killed = true, Silent = true })
		P.finishing = nil
	end)
end

function P.tick()
	local h, t = hero(), clock()
	if P.asked and P.asked.kind ~= "boon" and (P.asked.run ~= CurrentRun or t - P.asked.t > 4) then P.asked = nil end
	S().guard("boonRevive", P.boonTick)
	S().guard("revivePicker",P.choiceTick)
	S().guard("dimmedToken",P.tokenTick)
	local d = P.down
	if not d then
		-- a save made while fallen
		if h and CurrentRun.MPDown and h.ObjectId and L().inRun() and not L().settingUp() and not h.IsDead then
			if shared() and #P.standing() > 0 then
				CurrentRun.MPFallSerial = math.max(1, CurrentRun.MPFallSerial or 0)
				P.down = { at = t - P.FALL_TIME, room = CurrentRun.CurrentRoom, id = CurrentRun.MPFallSerial }
				P.hold(true)
			elseif not S().hold and not L().online() then
				CurrentRun.MPDown = nil
				if (h.Health or 0) <= 0 then h.Health = math.max(1, math.floor(h.MaxHealth * 0.25)) FrameState.RequestUpdateHealthUI = true end
			end
		end
		return
	end
	if not h or not h.ObjectId then return end
	if not L().inRun() then P.down = nil CurrentRun.MPDown = nil return end
	-- Victorious allies leave first. Their departure is not a party wipe.
	if CurrentRun.BountyCleared or (d.trialWon and d.trialWon == CurrentRun.ActiveBounty) then
		d.alone = nil
		return
	end
	local room = CurrentRun.CurrentRoom
	if h.ObjectId ~= d.hero then P.hold(true) d.hidden, d.shown = nil, nil end
	d.falling = d.room == room and t - d.at < P.FALL_TIME or nil
	if d.falling then return end
	if not d.hidden or t - d.hidden > 1 then
		d.hidden = t
		P.show(false)
		-- the game clears these flags with each presentation
		h.UntargetableFlags[FLAG] = true
		pcall(SetPlayerInvulnerable, FLAG)
		P.disarm(true)
	end
	if P.press then
		local step = P.press
		P.press = nil
		P.turn(step)
	end
	if h.Health ~= 0 then h.Health = 0 FrameState.RequestUpdateHealthUI = true end
	if CurrentRun.Cleared then
		local fall = d.id
		P.rise(nil, true)
		CurrentRun.MPReviveOutcomes = CurrentRun.MPReviveOutcomes or {}
		CurrentRun.MPReviveOutcomes[fall] = { fall = fall }
		L().send({ e = "risen", run = L().runTag(), fall = fall })
		return
	end
	if d.revive and not room.Leaving and not L().settingUp() then
		local from, fall, rq = d.revive, d.id, d.reviveRequest
		P.rise(from)
		CurrentRun.MPReviveOutcomes = CurrentRun.MPReviveOutcomes or {}
		CurrentRun.MPReviveOutcomes[fall] = { by = from, fall = fall, rq = rq }
		L().send({ e = "risen", run = L().runTag(), by = from, fall = fall, rq = rq })
		S().notify("Revived by " .. L().playerName(from))
		return
	end
	if #P.standing() > 0 then
		d.alone = nil
	else
		d.alone = d.alone or t
		local dropped = not net.isActive() or next(S().lost) ~= nil
		if t - d.alone > (dropped and P.LOST_WAIT or 1) and not room.Leaving and not L().settingUp() then
			P.finish(dropped and "the others are gone" or "everyone has fallen")
			return
		end
	end
	S().guard("spectate", follow, d, t)
	S().guard("openWay", openWay, room, t)
end

-- ------------------------------------------------------------------- tokens

function P.tokens() return CurrentRun and tonumber(CurrentRun.MPTokens) or 0 end

function P.useToken(to)
	if config.ReviveTokens == false or P.down or not shared() or P.asked or P.tokens() < 1 or not hero() or hero().IsDead then return false end
	local valid=false
    for _,slot in ipairs(P.fallen()) do if slot==to then valid=true break end end
    if not valid then return false end
	P.asked = { slot = to, t = clock(), fall = P.observedFall(to), kind = "token", run = CurrentRun }
	L().send({ e = "revive", run = L().runTag(), to = to, fall = P.asked.fall })
	return true
end

function P.receive(from, m)
	if not shared() or m.run ~= L().runTag() or not net.players[from] then return end
	P.fallScope()
	local r = S().remote[from]
	if m.e == "down" then
		if m.fall and P.risenFalls[from] == m.fall and P.fallIds[from] == m.fall then return end
		P.fellAt[from] = clock()
		P.fallIds[from], P.risenFalls[from] = m.fall, nil
		if r then r.dn, r.fall = true, m.fall end
		S().notify(L().playerName(from) .. " has fallen" .. (P.tokens() > 0 and ". You have a revive token" or ""))
	elseif m.e == "revive" and m.to == L().me() then
		if m.reject then
			local asked = P.asked
			if asked and asked.kind == "boon" and asked.slot == from and asked.run == CurrentRun
				and asked.fall == m.fall and asked.rq == m.rq then P.cancelBoon(asked) end
			return
		end
		if m.rq and (type(m.rq) ~= "number" or m.rq < 1 or m.rq % 1 ~= 0 or type(m.fall) ~= "number") then return end
		if not P.down or (m.fall and m.fall ~= P.down.id) then
			local outcome = CurrentRun.MPReviveOutcomes and CurrentRun.MPReviveOutcomes[m.fall]
			if m.rq and outcome and outcome.fall == m.fall then
				L().send({ e = "risen", run = L().runTag(), by = outcome.by, fall = outcome.fall, rq = outcome.rq })
			elseif m.rq then
				L().send({ e = "revive", run = L().runTag(), to = from, reject = true, fall = m.fall, rq = m.rq })
			end
			return
		end
		if P.down.revive then return end
		if r and (not sameRun(from, r) or P.isFallen(from, r)) then return end
		P.down.revive, P.down.reviveRequest = from, m.rq
	elseif m.e == "risen" then
		local stale = m.fall and P.fallIds[from] and P.fallIds[from] ~= m.fall and (not r or r.fall ~= m.fall)
		if not stale then
			if m.fall then P.risenFalls[from] = m.fall end
			if r then r.dn = nil end
			P.fellAt[from] = nil
		end
		local asked = P.asked
		if asked and asked.slot == from and asked.run == CurrentRun and (not asked.fall or asked.fall == m.fall) then
			if asked.kind == "boon" then
				if m.by == L().me() and m.rq == asked.rq then
					P.confirmBoon(asked)
				else
					P.cancelBoon(asked)
				end
			elseif m.by == L().me() and not m.rq then
				CurrentRun.MPTokens = math.max(0, P.tokens() - 1)
				P.asked = nil
				MP_Stats.add("revives", 1)
				S().notify("You revived " .. L().playerName(from))
			else
				P.asked = nil
			end
		else
			S().notify(L().playerName(from) .. " is back")
		end
	end
end
function P.bought()
	CurrentRun.MPTokens = P.tokens() + 1
	S().notify("Revive token bought. It works at any time, even mid-fight")
end

-- Charon lays his wares out in one straight row. The token joins that row: the
-- others close up a little, never closer than they lie in his tightest shops, and
-- what more the row needs goes to its ends, away from whoever stands there.
P.CLOSEST, P.PERSON = 172, 235
-- spots: { X, Y } of the wares; free: his own places without a ware; people:
-- those in the room; blocked(x, y). Returns the new places in the order of
-- spots, and the token's.
function P.shopRow(spots, free, people, blocked)
	local n = #spots
	if n < 2 then
		local p = spots[1]
		if not p then return end
		for _, d in ipairs({ { 0.89, 0.46 }, { -0.89, -0.46 }, { 0.89, -0.46 }, { -0.89, 0.46 } }) do
			local x, y = p.X + d[1] * 190, p.Y + d[2] * 190
			if not blocked(x, y) then return { p }, { X = x, Y = y } end
		end
		return { p }, { X = p.X + 169, Y = p.Y + 87 }
	end
	local a, b, long = 1, 2, 0
	for i = 1, n do for j = i + 1, n do
		local d = math.sqrt((spots[i].X - spots[j].X) ^ 2 + (spots[i].Y - spots[j].Y) ^ 2)
		if d > long then a, b, long = i, j, d end
	end end
	local A, B = spots[a], spots[b]
	local ux, uy = (B.X - A.X) / long, (B.Y - A.Y) / long
	local function along(p) return (p.X - A.X) * ux + (p.Y - A.Y) * uy, math.abs((p.Y - A.Y) * ux - (p.X - A.X) * uy) end
	local row = {}
	for i, p in ipairs(spots) do
		local at, off = along(p)
		if off < 60 then row[#row + 1] = { i = i, at = at } end
	end
	table.sort(row, function(p, q) return p.at < q.at end)
	local mean = long / (#row - 1)
	for _, p in ipairs(free) do
		local at, off = along(p)
		if off < 60 and (at < 0 and at > -mean * 1.4 or at > long and at < long + mean * 1.4) then return spots, { X = p.X, Y = p.Y } end
	end
	local gap = math.max(math.min(P.CLOSEST, mean), long / #row)
	local more = gap * #row - long
	-- how far each end may go before it comes too near somebody
	local function room(from, way)
		for d = more, 0, -5 do
			local x, y = A.X + (from + way * d) * ux, A.Y + (from + way * d) * uy
			local ok = not (d > 0 and blocked(x, y))
			for _, p in ipairs(people) do
				if (p.X - x) ^ 2 + (p.Y - y) ^ 2 < P.PERSON ^ 2 and d > 0 then ok = false end
			end
			if ok then return d end
		end
		return 0
	end
	local low, high = room(0, -1), room(long, 1)
	local before = math.min(low, math.max(more / 2, more - high))
	if low + high < more then before = low >= high and more - high or low end
	local function place(k) return { X = A.X + (-before + (k - 1) * gap) * ux, Y = A.Y + (-before + (k - 1) * gap) * uy } end
	-- the token lies at the end that is farther from the shopkeeper
	local function nearest(p)
		local best = math.huge
		for _, q in ipairs(people) do best = math.min(best, (p.X - q.X) ^ 2 + (p.Y - q.Y) ^ 2) end
		return best
	end
	local first = nearest(place(1)) > nearest(place(#row + 1))
	local out = {}
	for i, p in ipairs(spots) do out[i] = p end
	for k, r in ipairs(row) do out[r.i] = place(first and k + 1 or k) end
	return out, place(first and 1 or #row + 1)
end

-- Charon's shop: one token for each player who carries none, beside his wares.
function P.stock(room, at)
	if config.ReviveTokens == false or not shared() or type(room) ~= "table"
		or not room.Store or not room.Store.SpawnedStoreItems or room.MPTokenId or not ConsumableData.LastStandDrop then return end
	local spots, items, used, free, people = {}, {}, {}, {}, {}
	local left = {} -- what is bought leaves a hole in the list
	for i in pairs(room.Store.SpawnedStoreItems) do left[#left + 1] = i end
	table.sort(left)
	for _, i in ipairs(left) do
		local item = room.Store.SpawnedStoreItems[i]
		local p = GetLocation({ Id = item.KitId })
		used[item.KitId] = true
		if p and p.X then spots[#spots + 1] = { X = p.X, Y = p.Y } items[#spots] = item end
	end
	if #spots == 0 then return end
	for _, id in pairs(GetIdsByType and GetIdsByType({ Name = "LootPoint" }) or {}) do
		local p = not used[id] and GetLocation({ Id = id })
		if p and p.X then free[#free + 1] = p end
	end
	for id, u in pairs(ActiveEnemies or {}) do
		local p = not u.IsDead and GetLocation({ Id = id })
		if p and p.X then people[#people + 1] = p end
	end
	local function blocked(x, y)
		local id = SpawnObstacle({ Name = "InvisibleTarget", LocationX = x, LocationY = y, Group = "Scripting" })
		local hit = id and IsLocationBlocked({ Id = id })
		if id then Destroy({ Id = id }) end
		return hit == true
	end
	local places = spots
	if not at then places, at = P.shopRow(spots, free, people, blocked) end
	if not at then return end
	-- his places move, so that a ware he brings anew lies right as well
	for i, p in ipairs(places) do
		if math.abs(p.X - spots[i].X) + math.abs(p.Y - spots[i].Y) > 1 then
			for _, id in ipairs({ items[i].KitId, items[i].ObjectId }) do pcall(Teleport, { Id = id, OffsetX = p.X, OffsetY = p.Y }) end
		end
	end
	local spot = SpawnObstacle({ Name = "InvisibleTarget", LocationX = at.X, LocationY = at.Y, Group = "Scripting" })
	if not spot then return end
	if P.tokens() > 0 then
		P.shownToken(SpawnObstacle({ Name = "LastStandDrop", DestinationId = spot, Group = "Standing" }), room)
		if P.dimmed then P.dimmed.at = at end
		return
	end
	local data = DeepCopyTable(ConsumableData.LastStandDrop)
	data.Name = "OnlineCoopReviveToken"
	data.GameStateRequirements, data.PurchaseRequirements, data.RoomRequiredGameStateRequirements = nil, nil, nil
	data.UseFunctionName, data.UseFunctionNames, data.UseFunctionArgs = nil, { "OnlineCoop_TokenBought" }, { {} }
	data.ExtractValues, data.GoldConversionEligible, data.UseTextTalkAndSpecial = nil, nil, nil
	data.OnPurchaseGlobalVoiceLines, data.OnConsumedGlobalVoiceLines = nil, nil
	data.UseText = MP_Texts and MP_Texts.t("{I} Buy revive token") or "{I} Buy revive token"
	data.PurchaseText = data.UseText
	data.ResourceCosts = { Money = cost() }
	local id = SpawnObstacle({ Name = "LastStandDrop", DestinationId = spot, Group = "Standing" })
	local item = CreateConsumableItemFromData(id, data)
	item.CanDuplicate, item.CanReceiveGift = false, false
	pcall(SetObstacleProperty, { Property = "MagnetismWhileBlocked", Value = 0, DestinationId = id })
	pcall(SetObstacleProperty, { Property = "Magnetism", Value = 0, DestinationId = id })
	pcall(CreateTextBox, { Id = id, Text = MP_Texts and MP_Texts.t("Revive Token") or "Revive Token", FontSize = 18, OffsetY = -112, Color = { 0.63, 1.0, 0.63, 1 },
		Font = MP_Texts and MP_Texts.font() or "P22UndergroundSCMedium", Justification = "Center", ShadowColor = { 0, 0, 0, 1 }, ShadowOffset = { 0, 2 },
		OutlineThickness = 2, OutlineColor = { 0, 0, 0, 1 } })
	room.MPTokenId = id
	S().logLine("Revive token on sale for " .. cost())
end

-- One token each: whoever carries theirs sees it lie there dimmed, with the
-- reason, instead of wondering where it went. It can be bought once theirs is gone.
function P.shownToken(id, room)
	pcall(UseableOff, { Id = id })
	pcall(SetColor, { Id = id, Color = { 0.35, 0.35, 0.35, 1 } })
	pcall(SetAlpha, { Id = id, Fraction = 0.6, Duration = 0 })
	pcall(CreateTextBox, { Id = id, Text = MP_Texts and MP_Texts.t("Revive Token") or "Revive Token", FontSize = 18, OffsetY = -112, Color = { 0.6, 0.6, 0.6, 1 },
		Font = MP_Texts and MP_Texts.font() or "P22UndergroundSCMedium", Justification = "Center", ShadowColor = { 0, 0, 0, 1 }, ShadowOffset = { 0, 2 },
		OutlineThickness = 2, OutlineColor = { 0, 0, 0, 1 } })
	pcall(CreateTextBox, { Id = id, Text = MP_Texts and MP_Texts.t("You already have one") or "You already have one", FontSize = 15, OffsetY = -88, Color = { 0.6, 0.6, 0.6, 1 },
		Font = MP_Texts and MP_Texts.font() or "P22UndergroundSCMedium", Justification = "Center", ShadowColor = { 0, 0, 0, 1 }, ShadowOffset = { 0, 2 },
		OutlineThickness = 2, OutlineColor = { 0, 0, 0, 1 } })
	P.dimmed = { id = id, room = room, gen = S().gen }
	S().logLine("Revive token not for sale: one is carried already")
end

function P.tokenTick()
	local d = P.dimmed
	if not d then return end
	if d.gen ~= S().gen or CurrentRun.CurrentRoom ~= d.room then P.dimmed = nil return end
	if P.tokens() > 0 then return end
	P.dimmed = nil
	pcall(DestroyTextBox, { Id = d.id })
	pcall(Destroy, { Id = d.id })
	P.stock(d.room, d.at)
end

-- ------------------------------------------------- hits of friends on oneself

-- A friend's attacks drawn here do no damage, but the engine still let their
-- hit stun freeze the player standing beside the same enemy. No enemy uses
-- these effects on the hero (theirs are HeroOnHitStun).
P.STUNS = { "OnHitStun", "OnHitStunHeavy", "OnSprintHitStun", "OnHitStunAxeBlock" }
function P.spareStuns(again)
    local h=hero()
    if not h or not h.ObjectId or type(AddEffectBlock)~="function" then return end
    -- The engine recreates the hero with the same ID (usually 40000).
    -- Effect blocks belong to the native unit, not to the numeric ID.
    local gen,room=S().gen,CurrentRun.CurrentRoom
    local same=h.ObjectId==P.spared and gen==P.sparedGen and room==P.sparedRoom
    if same and not again then return end
    if same and again=="shot" and clock()<(P.refreshAt or 0) then return end
    local ok=true
    for _,name in ipairs(P.STUNS) do
        if not pcall(AddEffectBlock,{Id=h.ObjectId,Name=name}) then ok=false end
    end
    if ok then
        P.spared,P.sparedGen,P.sparedRoom=h.ObjectId,gen,room
        P.refreshAt=clock()+0.2
    else
        P.spared=nil
    end
end

function P.effectOnMe(args)
	local h = hero()
	if type(args) ~= "table" or args.Victim ~= h or not h or not MP_Avatar.isGhostHit(args) then return false end
	pcall(ClearEffect, { Id = h.ObjectId, Name = args.EffectName })
	P.cleared = P.cleared or {}
	local n = (P.cleared[args.EffectName] or 0) + 1
	P.cleared[args.EffectName] = n
	if n == 1 then S().logLine("cleared a friend's effect on you: " .. tostring(args.EffectName)) end
	return true
end

-- What a stutter was, for the log the players send.
function P.watchFrames(t)
	local last = P.lastFrame
	P.lastFrame = t
	if P.slowMap ~= S().mapName then P.slowMap, P.slow = S().mapName, 0 end
	if last and t - last > 0.35 and not S().loading and L().inRun() and not L().settingUp() and (P.slow or 0) < 15 then
		P.slow = (P.slow or 0) + 1
		local open = {}
		for name in pairs(ActiveScreens or {}) do open[#open + 1] = tostring(name) end
		local act = MP_Avatar.lastFired
		S().logLine(("scripts stood still for %.2f s in %s (after %s%s; %s; %d drawings)"):format(t - last, tostring(S().mapName),
			act and act.name or "nothing", act and (" %.1f s ago"):format(t - act.t) or "",
			#open > 0 and "open: " .. table.concat(open, ",") or "no screen open", P.frames and P.frames(last) or -1))
	end
end

-- The extra choice is part of the native boon screen, not a second overlay.
-- Only a confirmed revival spends it. The recipient arbitrates concurrent token
-- and boon requests and acknowledges precisely one request for that death.
local BOON_BUTTON = "OnlineCoopReviveBoon"
local GOD_BOONS = {
	AphroditeUpgrade = true, ApolloUpgrade = true, AresUpgrade = true,
	DemeterUpgrade = true, HephaestusUpgrade = true, HeraUpgrade = true,
	HermesUpgrade = true, HestiaUpgrade = true, PoseidonUpgrade = true, ZeusUpgrade = true,
}
local function text(key, ...)
	if MP_Texts then return MP_Texts.t(key, ...) end
	return string.format(key, ...)
end

function P.boonSource(source)
	return type(source) == "table" and GOD_BOONS[source.Name] == true
		and not source.StackOnly and not source.OnPressedFunctionNameOverride
		and source.ObjectId ~= nil and source.DestroyOnPickup == true
end

local function boonScreen(screen)
	return config.ReviveOnBoon == true and shared() and net.isActive() and not P.down
		and hero() and not hero().IsDead and not S().hold and not L().settingUp()
		and CurrentRun.CurrentRoom and not CurrentRun.CurrentRoom.Leaving
		and type(screen) == "table" and screen.KeepOpen and not screen.Closing and not screen.ChoiceMade
		and ActiveScreens and ActiveScreens.UpgradeChoice == screen and screen.MPReviveBuilt
		and P.boonSource(screen.Source)
end

local function refreshInput(screen)
	-- The native input loop registers the component ids on each iteration.
	-- A button added after the menu opened needs that list refreshed.
	local name = "ScreenInput" .. (screen.Name or "UpgradeChoice")
	if NotifyResultsTable and HasWaitUntil and HasWaitUntil(name) and notifyExistingWaiters then
		NotifyResultsTable[name] = nil
		notifyExistingWaiters(name)
	end
end

function P.removeBoonButton(screen, refresh)
	local c = screen and screen.Components
	local b = c and c[BOON_BUTTON]
	if not b then return end
	c[BOON_BUTTON] = nil
	b.OnPressedFunctionName = nil
	pcall(UseableOff, { Id = b.Id, ForceHighlightOff = true })
	pcall(Destroy, { Id = b.Id })
	if refresh then
		if TeleportCursor and c.PurchaseButton1 then
			pcall(TeleportCursor, { DestinationId = c.PurchaseButton1.Id, ForceUseCheck = true })
		end
		refreshInput(screen)
	end
end

function P.boonChoice(screen)
	if not boonScreen(screen) or P.asked or not screen.Components or not screen.Components.PurchaseButton1 then return end
	for _, slot in ipairs(P.fallen()) do
		local fall = P.observedFall(slot)
		if type(fall) == "number" then return slot, fall end
	end
end

function P.refreshBoon(screen)
	if type(screen) ~= "table" or screen.Closing or screen.ChoiceMade then return end
	local slot, fall = P.boonChoice(screen)
	local existing = screen.Components and screen.Components[BOON_BUTTON]
	if existing and existing.MPReviveSlot == slot and existing.MPReviveFall == fall then return end
	if not slot then
		if existing then P.removeBoonButton(screen, true) end
		return
	end
	P.removeBoonButton(screen)
	local button = CreateScreenComponent({ Name = "ButtonDefault", Group = screen.ButtonGroupName or "Combat_Menu",
		X = ScreenCenterX - 5, Y = ScreenCenterY + 475, Scale = 1 })
	screen.Components[BOON_BUTTON] = button
	button.Screen, button.LootData = screen, screen.Source
	button.MPReviveSlot, button.MPReviveFall = slot, fall
	button.OnPressedFunctionName = "OnlineCoop_ReviveBoon"
	SetInteractProperty({ DestinationId = button.Id, Property = "FreeFormSelectable", Value = true })
	SetInteractProperty({ DestinationId = button.Id, Property = "FreeFormSelectOffsetX", Value = 0 })
	SetInteractProperty({ DestinationId = button.Id, Property = "FreeFormSelectInputMultiplierX", Value = 1 })
	AttachLua({ Id = button.Id, Table = button })
	CreateTextBox({ Id = button.Id, Text = text("Revive a friend instead of taking a boon (%s)", P.shortName(L().playerName(slot))),
		Font = MP_Texts and MP_Texts.font("P22UndergroundSCMedium") or "P22UndergroundSCMedium",
		FontSize = 18, Width = 430, Justification = "Center", OffsetY = -3, Color = { 1, 1, 1, 1 },
		OutlineThickness = 2, OutlineColor = { 0, 0, 0, 1 } })
	refreshInput(screen)
end

function P.boonPending(screen)
	local asked = P.asked
	return asked and asked.kind == "boon" and asked.screen == screen
end

function P.selectBoon(screen, button)
	local slot, fall = P.boonChoice(screen)
	if not slot or button ~= screen.Components[BOON_BUTTON] or slot ~= button.MPReviveSlot or fall ~= button.MPReviveFall then
		P.refreshBoon(screen)
		return false
	end
	CurrentRun.MPBoonReviveSerial = (CurrentRun.MPBoonReviveSerial or 0) + 1
	P.asked = { kind = "boon", t = clock(), run = CurrentRun, room = CurrentRun.CurrentRoom,
		screen = screen, slot = slot, fall = fall, rq = CurrentRun.MPBoonReviveSerial }
	P.removeBoonButton(screen, true)
	L().send({ e = "revive", run = L().runTag(), to = slot, fall = fall, rq = P.asked.rq })
	S().notify(text("Waiting to revive %s", L().playerName(slot)))
	return true
end

function P.cancelBoon(asked)
	if P.asked ~= asked then return end
	P.asked = nil
	S().notify(text("The friend is no longer fallen"))
	if ActiveScreens and ActiveScreens.UpgradeChoice == asked.screen then P.refreshBoon(asked.screen) end
end

function P.boonTick()
	local asked = P.asked
	if asked and asked.kind == "boon" then
		-- Retry the same transaction until the recipient reports the decision.
		-- A disconnect is not a rejection: the recipient may already have risen.
		if asked.run ~= CurrentRun or asked.room ~= CurrentRun.CurrentRoom
			or not ActiveScreens or ActiveScreens.UpgradeChoice ~= asked.screen then
			P.asked = nil
		elseif shared() and net.isActive() and clock() - asked.t > 2 then
			asked.t = clock()
			L().send({ e = "revive", run = L().runTag(), to = asked.slot, fall = asked.fall, rq = asked.rq })
		end
		return
	end
	local screen = ActiveScreens and ActiveScreens.UpgradeChoice
	if screen and screen.MPReviveBuilt then P.refreshBoon(screen) end
end

function P.confirmBoon(asked)
	if P.asked ~= asked then return end
	if not ActiveScreens or ActiveScreens.UpgradeChoice ~= asked.screen or asked.screen.ChoiceMade
		or asked.run ~= CurrentRun or asked.room ~= CurrentRun.CurrentRoom then
		P.cancelBoon(asked)
		return
	end
	local screen = asked.screen
	local source = screen.Source
	-- ChoiceMade is set before any presentation yields; the ordinary choice
	-- handler is also guarded against a queued mouse/controller selection.
	screen.ChoiceMade, screen.MPReviveSpent = true, true
	P.asked = nil
	P.removeBoonButton(screen)
	if MapState.RoomRequiredObjects then MapState.RoomRequiredObjects[source.ObjectId] = nil end
	if source.DestroyOnPickup then
		Destroy({ Id = source.ObjectId })
		if RemoveScreenEdgeIndicator then RemoveScreenEdgeIndicator(source) end
	end
	if source.LastRewardEligible then
		CurrentRun.LastReward = { Type = "Boon", Name = source.Name, DisplayName = source.Name }
	end
	CurrentRun.CurrentRoom.ReplacedTraitSource = nil
	MP_Stats.add("revives", 1)
	S().notify("You revived " .. L().playerName(asked.slot))
	-- The standard close path restores input, invulnerability, HUD and
	-- waiters. No trait, gold, double reward or boon achievement is granted.
	thread(function()
		if CurrentRun ~= asked.run or ActiveScreens.UpgradeChoice ~= screen then return end
		CloseUpgradeChoiceScreen(screen, { LootData = source })
		refreshInput(screen)
		CurrentLootData = nil
		if not screen.SkipUpgradePresentationAndExitUnlock and CurrentRun == asked.run
			and CurrentRun.CurrentRoom == asked.room and CheckRoomExitsReady(asked.room) then
			UnlockRoomExits(CurrentRun, asked.room)
		end
		if SetLightBarColor and hero() then SetLightBarColor({ PlayerIndex = 1, Color = hero().LightBarColor or {0, 0, 0, 0} }) end
	end)
end

function P.installBoon(hook)
	game.OnlineCoop_ReviveBoon = function(screen, button) S().guard("boonChoice", P.selectBoon, screen, button) end
	hook("CreateBoonLootButtons", function(base, screen, ...)
		local result = table.pack(base(screen, ...))
		screen.MPReviveBuilt = true
		S().guard("boonButton", P.refreshBoon, screen)
		return table.unpack(result, 1, result.n)
	end)
	hook("DestroyBoonLootButtons", function(base, screen, ...)
		screen.MPReviveBuilt = nil
		P.removeBoonButton(screen)
		return base(screen, ...)
	end)
	hook("HandleUpgradeChoiceSelection", function(base, screen, ...)
		if P.boonPending(screen) or screen.ChoiceMade and screen.MPReviveSpent then return end
		-- Hide the extra choice before ordinary selection yields.
		P.removeBoonButton(screen)
		return base(screen, ...)
	end)
	hook("CloseUpgradeChoiceScreen", function(base, screen, ...)
		P.removeBoonButton(screen)
		screen.MPReviveBuilt = nil
		return base(screen, ...)
	end)
	hook("AttemptPanelReroll", function(base, screen, ...)
		if P.boonPending(screen) then return end
		return base(screen, ...)
	end)
	hook("UpgradeChoiceScreenOpenTraitTray", function(base, screen, ...)
		if P.boonPending(screen) then return end
		return base(screen, ...)
	end)
	hook("AttemptOpenUpgradeChoiceBoonInfo", function(base, screen, ...)
		if P.boonPending(screen) then return end
		return base(screen, ...)
	end)
	hook("UpgradeMouseOverUpgradeChoice", function(base, screen, ...)
		if P.boonPending(screen) or screen.ChoiceMade and screen.MPReviveSpent then return end
		return base(screen, ...)
	end)
end
function P.install(hook)
	P.installBoon(hook)
	game.OnlineCoop_TokenBought = function() S().guard("tokenBought", P.bought) end
	hook("LockCamera", function(base, args, ...) return base(S().guard("cameraArgs", P.cameraArgs, args) or args, ...) end)
	hook("PanCamera", function(base, args, ...) return base(S().guard("cameraArgs", P.cameraArgs, args) or args, ...) end)
	hook("EffectApply", function(base, victim, args, ...)
		if S().guard("effectOnMe", P.effectOnMe, args) then return end
		return base(victim, args, ...)
	end)
	hook("SetPlayerInterruptible", function(base, ...)
		local res = table.pack(base(...))
		S().guard("spareStuns", P.spareStuns, true)
		return table.unpack(res, 1, res.n)
	end)
	hook("SpawnStoreItemsInWorld", function(base, room, ...)
		local res = table.pack(base(room, ...))
		S().guard("tokenStock", P.stock, room)
		return table.unpack(res, 1, res.n)
	end)
	if type(OnControlPressed) == "function" then
		OnControlPressed({ "Attack2", function() S().guard("nextPlayer", P.turn, 1) end })
		OnControlPressed({ "Attack3", function() S().guard("previousPlayer", P.turn, -1) end })
		OnControlPressed({ "Gift", function() P.pressToken=true end })
	end
end
-- Render on the game thread. Match HUDData's native meter scale and anchors.
local panel
function P.clearHUD()
    P.hudVisible = nil
    local old = panel
    panel = nil
    if old then dropPrompts(old.ids) end
    if old and CurrentRun and old.room == CurrentRun.CurrentRoom then
        for _, id in ipairs(old.ids) do pcall(Destroy, { Id = id }) end
    end
end

local function labelName(name)
    local out, count = {}, 0
    local clean = tostring(name or "Ally"):gsub("[%c{}]", " "):gsub("%s+", " "):gsub("^ ", ""):gsub(" $", "")
    for c in clean:gmatch("[%z\1-\127\194-\244][\128-\191]*") do
        count = count + 1
        if count > 16 then break end
        out[#out+1] = c
    end
    return table.concat(out)
end

-- The Gift event and the physical trigger can describe the same press.
-- Read them on the game thread and require a release before confirmation.
local chooser, held, lastGift, nextCheck = nil, {}, -10, 0
-- A controller's Gift button is also its Hex button: no Hex while choosing.
local BLOCKED = {"Shout"}
local function closeChoice()
    local c=chooser
    chooser=nil
    if c then
        dropPrompts(c.ids)
        if c.blocked then for _,name in ipairs(BLOCKED) do pcall(RemoveControlBlock,name,"CoopRevive") end end
    end
    if c and CurrentRun and CurrentRun.CurrentRoom==c.room and c.gen==S().gen then
        for _,id in ipairs(c.ids) do pcall(Destroy,{Id=id}) end
    end
end
P.closeChoice=closeChoice

P.shortName=labelName
local function crest(ids,x,y,size)
    local id=CreateScreenObstacle({Name="BlankObstacle",Group="HUD_Main",X=x,Y=y})
    table.insert(ids,id)
    SetAnimation({DestinationId=id,Name="LocationBackingIrisDeathIn"})
    SetScale({Id=id,Fraction=size})
end
local function paintChoice(c,list)
    local x,y=ScreenWidth/2,ScreenHeight*0.30
    local height=132+54*#list
    local function rect(dy,w,h,color,alpha)
        local id=CreateScreenObstacle({Name="rectangle01",Group="HUD_Main",X=x,Y=y+dy})
        table.insert(c.ids,id)
        SetScaleX({Id=id,Fraction=w/480})
        SetScaleY({Id=id,Fraction=h/270})
        SetColor({Id=id,Color=color})
        SetAlpha({Id=id,Fraction=alpha})
        return id
    end
    local mint,gold={0.54,1,0.84,1},{1,0.84,0.52,1}
    local function text(dy,value,size,color,dx)
        if MP_Texts then value=MP_Texts.t(value) end
        local id=CreateScreenObstacle({Name="BlankObstacle",Group="HUD_Main",X=x+(dx or 0),Y=y+dy})
        table.insert(c.ids,id)
        CreateTextBox({Id=id,Text=value,Font=MP_Texts and MP_Texts.font() or "P22UndergroundSCMedium",FontSize=size,TextSymbolScale=PROMPT_SCALE,
            Color=color,Justification="Center",OutlineColor={0.02,0.04,0.06,1},OutlineThickness=2,
            ShadowColor={0,0,0,1},ShadowOffset={0,2}})
        addPrompt(id,value)
    end
    rect(0,484,height,{0.021,0.052,0.078,1},0.94)
    for _,v in ipairs({-1,1}) do rect(v*height/2,484,2,gold,0.88) rect(v*(height/2-6),444,1,mint,0.42) end
    crest(c.ids,x,y+32-height/2,0.31)
    text(35-height/2,"CHOOSE WHOM TO REVIVE",21,gold)
    for i,slot in ipairs(list) do
        local dy=62-height/2+(i-0.5)*54
        local on=c.slot==slot
        rect(dy,436,48,on and {0.055,0.29,0.26,1} or {0.014,0.031,0.054,1},0.96)
        for _,side in ipairs({-1,1}) do
            if on then rect(dy+23*side,436,1,mint,0.8) end
            local id=CreateScreenObstacle({Name="BlankObstacle",Group="HUD_Main",X=x+side*189,Y=y+dy})
            table.insert(c.ids,id)
            SetAnimation({DestinationId=id,Name=on and "ExtraLifeStyx" or "ExtraLifeEmpty"})
            SetScale({Id=id,Fraction=0.74})
        end
        text(dy-1,"P"..slot.."   "..labelName(net.players[slot].name),19,on and mint or gold)
    end
    if #list>1 then text(height/2-34,"{SI}  Next",15,gold,-140) end
    text(height/2-34,REVIVE_PROMPT,15,mint,#list>1 and 12 or -80)
    text(height/2-34,"{A3}  Cancel",15,gold,#list>1 and 150 or 80)
end

function P.chooseAction(action)
    local h,room=hero(),CurrentRun and CurrentRun.CurrentRoom
    if not h or not room or room.Leaving or h.IsDead or P.down or not shared() or P.asked or P.tokens()<1
        or S().hold or L().settingUp() or next(ActiveScreens or {}) or action=="cancel" then
        closeChoice() return
    end
    local list=P.fallen()
    if #list==0 then closeChoice() return end
    local c=chooser
    if not c and action~="gift" then return end
    local key=table.concat(list,",")
    if c and (c.room~=room or c.gen~=S().gen or c.run~=L().runTag() or c.key~=key or clock()>c.untilAt
        or c.player~=net.players[c.slot].name) then closeChoice() return end
    if c and action=="gift" then
        closeChoice()
        return P.useToken(c.slot)
    end
    if c and action~="next" then return end
    local at=1
    if c then
        at=c.index%#list+1
        closeChoice()
    end
    chooser={room=room,gen=S().gen,run=L().runTag(),key=key,index=at,slot=list[at],
        player=net.players[list[at]].name,untilAt=clock()+12,ids={}}
    if AddControlBlock and SessionMapState and SessionMapState.PlayerControlBlocks then
        chooser.blocked=true
        for _,name in ipairs(BLOCKED) do AddControlBlock(name,"CoopRevive") end
    end
    local ok,err=pcall(paintChoice,chooser,list)
    if not ok then closeChoice() error(err) end
end

function P.reviving() return chooser~=nil end -- the choice whom to revive is open

function P.choiceTick()
    local click=P.pressToken
    P.pressToken=nil
    if not chooser and (P.down or P.tokens()<1 or not net.isActive() or not next(S().remote)) then
        held={} return
    end
    local t=clock()
    if not chooser and not click and t<nextCheck then return end
    nextCheck=t+0.035
    local function isDown(control)
        if type(IsControlDown)~="function" then return false end
        local ok,value=pcall(IsControlDown,{Name=control})
        return ok and value==true
    end
    local using=isDown("Use")
    local function edge(k,control)
        local down=isDown(control)
        local hit=down and not held[k]
        held[k]=down
        return hit
    end
    local fire=edge("G","Gift")
    -- Not Up and Down: those move the player, and the game has no picture for
    -- them on a controller.
    edge("U","Up") -- for the Use + Up hold below
    local forward,back=edge("N","SpecialInteract"),edge("B","Attack3")
    -- The same on every device, whatever Gift is bound to: hold Use + Up.
    if using and held.U and (#P.fallen()>0 or chooser) then
        P.comboAt=P.comboAt or t
        if t-P.comboAt>0.5 then fire=true P.comboAt=math.huge end
    else P.comboAt=nil end
    if using then forward=false end -- Use + Special Interact asks for a sync recovery
    if MP_Gifts.isOpen() then return end -- there, the same buttons give
    if (click or fire) and t-lastGift>0.25 then
        lastGift=t
        P.chooseAction("gift")
    elseif chooser then
        P.chooseAction(back and "cancel" or forward and "next" or nil)
    end
end

function P.hudTick()
    local room = CurrentRun and CurrentRun.CurrentRoom
    if (not P.down and not shared()) or not room or room.Leaving or (ActiveScreens and ActiveScreens.RunClear) -- the results stand in the same corner
        or config.ShowHud == false or not net.isActive()
        or S().hold or not CreateScreenObstacle or not SetAnimationFrameTarget then
        if panel then P.clearHUD() end
        return
    end
    local slots = P.standing()
    local fallen=P.fallen()
    if not P.down then for _,slot in ipairs(fallen) do slots[#slots+1]=slot end end
    if #slots == 0 then P.clearHUD() return end
    local key = { tostring(P.watching()), tostring(ScreenWidth), tostring(P.tokens()), tostring(MP_Gifts.offer), tostring(MP_Trade and MP_Trade.overlayAvailable), MP_Texts and MP_Texts.language() or "en" }
    for _,slot in ipairs(slots) do
        local r = S().remote[slot]
        key[#key+1] = slot .. ":" .. tostring(r.p or r.bz or false) .. ":" .. tostring(P.isFallen(slot,r)) .. ":" .. tostring(S().voteOf(slot) ~= nil) .. tostring(S().isReady(slot)) .. ":" .. labelName(net.players[slot].name)
    end
    key = table.concat(key,"|")
    if not panel or panel.room ~= room or panel.key ~= key or not P.hudVisible then
        P.clearHUD()
        panel = { room=room, ids={}, bars={} }
        -- Small and without a box: names, bars and the token count over the game.
        local K = P.HUD_SCALE
        local x,y = P.down and 135 or ScreenWidth-125, P.down and 122 or 92
        local function node(dx,dy,anim)
            local id = CreateScreenObstacle({ Name="BlankObstacle", Group="HUD_Main", X=x+dx*K, Y=y+dy*K })
            table.insert(panel.ids,id)
            if anim then
                SetAnimation({ DestinationId=id, Name=anim })
                SetScale({ Id=id, Fraction=0.28*K })
            end
            return id
        end
        local gold, mint = {1,0.84,0.52,1}, {0.54,1,0.84,1}
        local function text(dx,dy,str,size,color,align,number,raw)
            if MP_Texts and not raw then str=MP_Texts.t(str) end
            local id = node(dx,dy)
            CreateTextBox({ Id=id, Text=str, Font=number and "NumericP22UndergroundSCHeavy" or (MP_Texts and MP_Texts.font() or "P22UndergroundSCMedium"),
                FontSize=size, TextSymbolScale=PROMPT_SCALE*0.85, Justification=align or "Center", Color=color or {1,1,1,1},
                OutlineThickness=2, OutlineColor={0.02,0.04,0.06,1}, ShadowColor={0,0,0,1}, ShadowOffset={0,2} })
            addPrompt(id, str)
            return id
        end
        if P.down then text(-151,-52,P.watching()==true and "CATCHING UP" or "SPECTATING",13,gold,"Left") end
        for i,slot in ipairs(slots) do
            local dy = (i-1)*88+28
            local active = slot == P.watching()
            text(-151,dy-42,labelName(net.players[slot].name),13,active and mint or gold,"Left",false,true)
            -- who has voted: the game's own checkmark, in green
            if S().voteOf(slot) or S().isReady(slot) then
                local tick = node(-168,dy-42,"IncantationPurchasedCheckmark")
                SetScale({ Id=tick, Fraction=P.TICK_SCALE })
                SetColor({ Id=tick, Color={0.3,1,0.45,1}, Duration=0 })
            end
            text(150,dy-42,P.isFallen(slot,S().remote[slot]) and "FALLEN" or S().remote[slot].p and "PAUSED" or S().remote[slot].bz and "CHOOSING" or S().isReady(slot) and "READY" or active and "WATCHING" or "",10,mint,"Right")
            node(0,dy,"HPManaBacking")
            local function meter(anim,offset,field,max)
                local id = node(5.6,dy+offset,anim)
                local num = text(6,dy+offset-1.7,"0 / 0",10,nil,nil,true)
                table.insert(panel.bars,{ id=id,num=num,anim=anim,field=field,max=max,slot=slot })
            end
            meter("HPBarFill",11.76,"hp","mh")
            meter("ManaBarFill",-12.32,"mp","mm")
        end
        -- Native bindings resolve against the current input device.
        local base=88*#slots-10
        if P.down then
            text(-151,base,"{A2}  Next",12,gold,"Left")
            text(150,base,"{A3}  Previous",12,gold,"Right")
        else
            text(150,base,"Revive Tokens   "..P.tokens(),12,gold,"Right")
            local line=base+38
            if #fallen>0 and (P.tokens()>0 or not MP_Gifts.offer) then
                text(150,line,P.tokens()>0 and REVIVE_PROMPT or "Sold at Charon's shop",12,mint,"Right")
                line=line+38
            end
            if MP_Gifts.offer then text(150,line,"{SI}  Share gold or a token",12,mint,"Right"); line=line+38 end
            if MP_Trade and MP_Trade.overlayAvailable then text(150,line,"{SI} + Up  Trade",12,mint,"Right") end
        end
        panel.key = key
    end
    for _,b in ipairs(panel.bars) do
        local r = S().remote[b.slot]
        local m = math.max(0,math.floor(tonumber(r[b.max]) or 0))
        local v = math.max(0,math.min(m,math.floor(tonumber(r[b.field]) or 0)))
        if v ~= b.v or m ~= b.m then
            SetAnimationFrameTarget({ Name=b.anim, Fraction=1-v/math.max(1,m), DestinationId=b.id, Instant=true })
            ModifyTextBox({ Id=b.num, Text=m>0 and (v.." / "..m) or "-" })
            b.v,b.m = v,m
        end
    end
    P.hudVisible = true
end

return P
