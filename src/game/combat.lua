-- Host movement and weapon events for the common enemy AI path.
-- Keep the local AI coroutine for encounter transitions, summons and scripted actions.
local C = {}
MP_Combat = C
local net = MP_Net
local function leader()
    return MP_Sync and MP_Sync.roomLeader and MP_Sync.roomLeader() or 1
end
local function authority()
    if MP_Sync and MP_Sync.isRoomLeader then return MP_Sync.isRoomLeader() end
    return net.isHost()
end
local now = (rom.socket or require("socket")).gettime

local function finite(v)
    return type(v)=="number" and math.abs(v)<math.huge
end

function C.register(room, u)
    room.combatCounts = room.combatCounts or {}
    room.combatUnits = room.combatUnits or {}
    local n = (room.combatCounts[u.Name] or 0) + 1
    room.combatCounts[u.Name] = n
    u.CombatKey = u.Name .. ":" .. n
    room.combatUnits[u.CombatKey] = u
end

-- Artemis, Icarus, Nemesis and Heracles fight along in some rooms. Their place,
-- turns and attacks are the host's as well; who they are after is an enemy, and
-- that goes by its shared name. Their talk and what they give stay each player's own.
-- Their weapons are in a list of their own.
local function arms(name) return name and (WeaponDataEnemies and WeaponDataEnemies[name] or WeaponDataAllies and WeaponDataAllies[name]) end
local HELPERS = {NPC_Artemis_Field_01=true,NPC_Icarus_01=true,NPC_Nemesis_01=true,NPC_Heracles_01=true}
local function helping(u)
    if not u.MPHelper or u.HelperOver or u.MPHelper~=MP_Sync.room.key then return false end
    local e = u.MPFight or CurrentRun and CurrentRun.CurrentRoom and CurrentRun.CurrentRoom.Encounter
    if u.PostCombatTravel or e and e.InProgress==false then u.HelperOver=true return false end
    return true
end
function C.helper(u)
    if type(u)~="table" or not HELPERS[u.Name] or not u.ObjectId or config.HostAttacks==false
        or type(u.AIOptions)~="table" or u.AIOptions[1]~="AttackerAI" then return end
    local room = MP_Sync.room
    if not room or not room.key or u.MPHelper==room.key then return end
    C.register(room,u)
    u.MPHelper,u.HelperOver = room.key,nil
    u.MPFight = CurrentRun.CurrentRoom and CurrentRun.CurrentRoom.Encounter
end
-- The game looks between two attacks whether the fight is over. With the next one
-- starting at once, Icarus went on in it on one screen and had landed on the others.
function C.helperDone(u)
    if type(u)~="table" or not u.MPHelper or u.PostCombatTravel or not u.PostCombatAI or not u.MPFight
        or u.MPFight.InProgress~=false or not SetAI or MP_Sync.room.key~=u.MPHelper then return false end
    u.HelperOver=true
    SetAI(u.PostCombatAI,u)
    return true
end
-- The enemy a helper is after: its shared name, and the unit it is here.
local function prey(u,id)
    local e = u.MPHelper and id and ActiveEnemies and ActiveEnemies[id]
    if e and e.MPReg==MP_Sync.room.key then return e.MPSpawnKey or e.CombatKey end
end
local function preyHere(u,key)
    local r = MP_Sync.room
    local e = u.MPHelper and type(key)=="string" and (r.byKey and r.byKey[key] or r.combatUnits[key])
    return e and not e.IsDead and e.ObjectId or nil
end
-- With several waves, chance decides whether a helper comes with the first or
-- the second. The same chance for everyone in the room.
function C.helperChance()
    local n = 0
    for i=1,#tostring(MP_Sync.room.key) do n = (n*31+tostring(MP_Sync.room.key):byte(i))%1009 end
    return n%2
end

-- The game never marks a helper as arrived: its AI starts only when it stands.
local function awake(u) return u.ActivationFinished or u.MPHelper~=nil end
local function active(u)
    return u and not u.IsDead and u.CombatKey and MP_Sync.route.runId and net.isActive()
        and (u.MPReg == MP_Sync.room.key or helping(u)) and config.SharedCombat ~= false
        and not (u.Name == "Guard" and u.MPWave and u.MPSpawnKey and not u.IsElite and not u.IsBoss
            and MP_Guard.supported and config.SharedGuards ~= false and config.ShareEnemyDamage ~= false)
        and not u.MPKillSent and not u.MPRemoteKill
        and not u.IsAlly and not u.Charmed and not u.IsPolymorphed and not u.InTransition
end

local function fresh(u)
    return u.CombatHostAt and now() - u.CombatHostAt < 0.55
end

-- A jump the game itself carries out (see patterns.lua).
local function scripted(u)
    return u.MPScripted and now()<u.MPScripted or false
end

local function target(slot)
    if slot == net.mySlot then return CurrentRun.Hero.ObjectId end
    return MP_Guard.candidate(slot)
end

local function targetSlot(id)
    if not id then return end
    if id == CurrentRun.Hero.ObjectId then return net.mySlot end
    for slot,g in pairs(MP_Sync.ghosts) do
        if g.id == id then return slot end
    end
end

-- Whether the host is steering this enemy right now.
function C.steered(u)
    return active(u) and (authority() or fresh(u)) or false
end

-- When a boss changes stage, every game runs the change by itself, and the
-- attack that comes with it (Polyphemus' great leap, Chronos' dash) used to go
-- for each player's own hero. The host says whom it goes for; until that is
-- here, it is whoever the boss was after last.
function C.changing(u)
    return u and u.IsBoss and u.InTransition and u.CombatKey and MP_Sync.route.runId and net.isActive()
        and u.MPReg==MP_Sync.room.key and config.SharedCombat~=false and not u.IsDead and not u.MPKillSent
        and not u.MPRemoteKill and not u.Charmed or false
end

local function here() local co,main = coroutine.running() return co and not main and co or nil end
function C.stageTarget(u,data)
    if not C.changing(u) then return end
    local a=u.StageAim
    if authority() then
        if not a then
            local _,slot=MP_Guard.choose(u,{},CurrentRun.Hero.ObjectId)
            a={slot=slot or 1,used=true}
            u.StageAim=a
            net.sendEvent({e="stageAim",rk=MP_Sync.room.key,key=u.CombatKey,slot=a.slot,a=GetAngle({Id=u.ObjectId})})
        end
    else
        -- Here a moment before the host's: Polyphemus' great leap went for
        -- another player than there, and came down half an arena away.
        local till=now()+0.6
        while not a and here() and C.changing(u) and MP_Sync.hostInRoom() and now()<till do
            wait(0.02)
            a=u.StageAim
        end
        if a then
            a.used=true
            -- he turns to his target while he crouches and leaps wherever he faces by
            -- then: from another facing Polyphemus came down half an arena away
            if a.facing then SetAngle({Id=u.ObjectId,Angle=a.facing}) a.facing=nil end
        else a={slot=u.CombatPose and u.CombatPose.target} end
    end
    local id=a.slot and target(a.slot)
    if id then return id,a.slot end
end

function C.receiveStageAim(from,m)
    local r=MP_Sync.room
    local u=from==leader() and not authority() and m.rk==r.key and r.combatUnits and r.combatUnits[m.key]
    if u and u.IsBoss and finite(m.slot) then u.StageAim={slot=m.slot,at=now(),facing=finite(m.a) and m.a or nil} end
end

function C.pick(u, data, original)
    if C.changing(u) and (not original or original==CurrentRun.Hero.ObjectId or original==CurrentRun.CurrentRoom.InvisTargetId)
        and not MP_Guard.special(data or u) then
        return C.stageTarget(u,data) or original
    end
    if type(u)=="table" and u.MPHelper then return original end
    if not active(u) or (original and original ~= CurrentRun.Hero.ObjectId and original ~= CurrentRun.CurrentRoom.InvisTargetId) then return original end
    data = data or u
    if MP_Guard.special(data) then return original end
    if not authority() then
        if fresh(u) then return target(u.CombatPose.target) or original end
        return original
    end
    local id,picked=MP_Guard.choose(u,data,original)
    u.AimSlot=picked
    if id==nil then return original end
    return id
end


local function frame(u, event)
    local p = GetLocation({Id=u.ObjectId})
    if not p or not finite(p.X) or not finite(p.Y) then return end
    u.FrameSeq = (u.FrameSeq or 0) + 1
    -- everyone is put exactly here with an attack: the pace starts over from it
    if event~="pose" then u.LastPose={x=p.X,y=p.Y,a=GetAngle({Id=u.ObjectId}) or 0,t=now()} end
    return {e=event, rk=u.MPReg or u.MPHelper, sk=u.MPSpawnKey, key=u.CombatKey, n=u.Name,
        seq=u.FrameSeq, x=p.X, y=p.Y, a=GetAngle({Id=u.ObjectId}),
        target=u.AimSlot or (net.mySlot or 1), th=u.AIEndHealthThreshold, stage=u.CurrentPhase, ai=u.AIStageActive,
        boss=u.IsBoss == true, attack=u.AttackNumber or 0, w=u.SharedWeapon,
        still=IsMoving and not IsMoving({Id=u.ObjectId}) or nil, pf=not u.IsBoss and config.HostAttacks~=false or nil,
        bb=u.IsBoss and config.HostAttacks~=false or nil,
        ag=not u.IsBoss and u.CanBeAggroed and u.IsAggroed or nil}
end

function C.begin(u, data)
    if not active(u) or not authority() or not data or not data.WeaponName then return end
    u.AttackNumber = (u.AttackNumber or 0) + 1
    u.AimSlot = targetSlot(data.TargetId) or u.AimSlot
    if u.IsBoss and u.SharedWeapon then
        u.PastWeapons = u.PastWeapons or {}
        table.insert(u.PastWeapons,{name=u.SharedWeapon,time=now()})
        if #u.PastWeapons>8 then table.remove(u.PastWeapons,1) end
    end
    u.SharedWeapon = data.WeaponName
    data.MPAttackAt = now()
    if not u.IsBoss and data.PreAttackDuration==nil and finite(data.PreAttackDurationMin) and finite(data.PreAttackDurationMax) then
        data.PreAttackDuration = RandomFloat(data.PreAttackDurationMin,data.PreAttackDurationMax)
    end
    local m = frame(u,"wind")
    if not m then return end
    if not u.IsBoss then
        m.pd,m.fx = data.PreAttackDuration,true
    end
    -- it turns to its target first: how long that takes differs from screen to screen
    u.Turning = data.PreAttackAngleTowardTarget and data.WaitForAngleTowardTarget and data.PreAttackAnimation or nil
    m.tw = u.Turning and true or nil
    u.Spending = not u.IsBoss and data.WaitUntilProjectileDeath and data.PostAttackAnimation or nil
    if data.TargetId and not targetSlot(data.TargetId) then
        local spot = GetLocation({Id=data.TargetId})
        if spot and finite(spot.X) and finite(spot.Y) then m.tx,m.ty = spot.X,spot.Y end
        m.tk = prey(u,data.TargetId)
    end
    net.sendEvent(m)
end

-- The game's data writes "nil" where a variant clears an inherited list.
local function list(v)
    return type(v)=="table" and v or {}
end

-- Resolve a slot against the local weapon definition. Never copy actor IDs or
-- arbitrary overrides between games. Ambiguous slots keep local behavior.
local function pattern(data, name, index)
    if index then
        local slot = list(data.AttackSlots)[index]
        return slot and (slot.ProjectileName or data.ProjectileName) == name
    end
    local found
    for _,slot in ipairs(list(data.AttackSlots)) do
        if slot.ProjectileName == name then
            if found or slot.AIDataOverrides then return false end
            found = true
        end
    end
    return found
end
local function variant(data,name)
    if not name then return false end
    for _,p in pairs(list(data.ProjectileOptions)) do
        if p == name then return true end
    end
    for _,p in pairs(list(data.ConditionalProjectiles)) do
        if p.ProjectileName == name then
            for key in pairs(p) do
                if key ~= "ProjectileName" and key ~= "GameStateRequirements" then return false end
            end
            return true
        end
    end
end

-- Harder boss versions swap in their own attack list or projectile.
local function layers(ai)
    local out={ai}
    for _,option in pairs(list(ai.ConditionalData)) do
        local d=type(option)=="table" and option.Data
        if type(d)=="table" and (d.AttackSlots or d.ProjectileName or d.ProjectileOptions or d.ConditionalProjectiles) then
            out[#out+1]={ProjectileName=d.ProjectileName or ai.ProjectileName, AttackSlots=d.AttackSlots or ai.AttackSlots,
                ProjectileOptions=d.ProjectileOptions, ConditionalProjectiles=d.ConditionalProjectiles, Data=d}
        end
    end
    return out
end
local function listed(ai,name,index)
    for _,d in ipairs(layers(ai)) do
        if d.ProjectileName==name or variant(d,name) or pattern(d,name,index) then return true end
    end
    return false
end

-- A slot tied to a spot on the map (Typhon's skyfall) needs no player to attach to.
local function mapped(data)
    local w = data.MPSlot and arms(data.WeaponName)
    local slot = w and w.AIData and list(w.AIData.AttackSlots)[data.MPSlot]
    return slot and slot.UseMapObjectId ~= nil or false
end

function C.direct(data, projectile)
    if not data or not data.WeaponName or not data.ProjectileName then return false end
    -- Memory lanes already share a seeded sequence. Keep their native
    -- telegraphs, fuses and hits together, without a second network volley.
    if data.WeaponName=="TyphonHeadGust" then return false end
    if data.ProjectileName=="PrometheusMemory_P2" or data.ProjectileName=="PrometheusMemory_P3" then return false end
    local w = arms(data.WeaponName)
    local p = ProjectileData[data.ProjectileName] or {}
    -- Circles that turn around the boss start from their slot's spot (Cerberus).
    local orbits = p.OrbitOwner and p.Fuse and data.MPSlot
    return w and w.AIData and listed(w.AIData,data.ProjectileName,data.MPSlot)
        and not data.FireFromTargetId and not data.FireFromTargetIds and not data.FireAsPlayerProjectile
        and not data.ProjectileDataOverrides and not data.SaveProjectileId
        and (not p.AttachToTarget or data.ProjectileName=="PrometheusSkyCast" or mapped(data)) and (not p.OrbitOwner or orbits) and not p.WanderToOwner
        and not (p.Fuse and data.FireProjectileNoDestination)
        and not (projectile and ((projectile.AttachToTarget and data.ProjectileName~="PrometheusSkyCast" and not mapped(data)) or (projectile.OrbitOwner and not orbits) or projectile.WanderToOwner
            or (projectile.Fuse and projectile.Fuse ~= p.Fuse)))
end

-- PreAttack weapons fire during the warning itself: Typhon's vacuum pull,
-- Polyphemus' stomp wave, Chronos' dash burst.
-- PostAttack weapons follow the swing, like the ring after his harder dash.
local childLists={"DumbFireWeapons","RageDumbFireWeapons","MoveDumbFireWeapons",
    "PreAttackDumbFireWeapons","PreAttackRandomDumbFireWeapon","PostAttackDumbFireWeapons"}
local function lists(data,child)
    for _,list in ipairs(childLists) do
        local value=data[list]
        if type(value)=="table" then
            for _,name in pairs(value) do if name==child then return true end end
        end
    end
    return false
end

-- A single wind-up can launch several native background weapons. Keep the
-- parent attack number and only accept children listed in local weapon data.
local combos
local function comboSteps(parent)
    if not combos then
        combos={}
        for _,w in pairs(WeaponDataEnemies) do
            for _,step in pairs(type(w)=="table" and type(w.WeaponCombo)=="table" and w.WeaponCombo or {}) do
                if type(step)=="table" and step.WeaponName and type(step.DataOverrides)=="table" then
                    combos[step.WeaponName]=combos[step.WeaponName] or {}
                    table.insert(combos[step.WeaponName],step.DataOverrides)
                end
            end
        end
    end
    return combos[parent] or {}
end
local function childOf(parent,child)
    local w=arms(parent)
    if not w or not w.AIData or not child then return false end
    if lists(w.AIData,child) then return true end
    -- Difficulty and phase variants can swap in a different background weapon.
    for _,option in pairs(list(w.AIData.ConditionalData)) do
        if type(option)=="table" and type(option.Data)=="table" and lists(option.Data,child) then return true end
    end
    -- A combo step can attach its own background weapons to an attack.
    for _,step in ipairs(comboSteps(parent)) do
        if lists(step,child) then return true end
    end
    return false
end

local function sameStage(u,m)
    return u.CurrentPhase==m.stage and u.AIStageActive==m.ai
        and math.abs((u.AIEndHealthThreshold or 0)-(m.th or 0))<=0.00006
end

C.sameStage = sameStage

local function lateParent(u,child)
    for i=#(u.PastWeapons or {}),1,-1 do
        local past=u.PastWeapons[i]
        if now()-past.time>10 then return end
        if childOf(past.name,child) then return past.name end
    end
end

-- ------------------------------------------------- one attack on every screen
--
-- An enemy that isn't a boss attacks when the host's does, and only then. Its
-- copy in a friend's game runs the game's own routine for that very attack, so
-- the warning, the swing, the effects and sounds, burrowing, summoning and the
-- recovery afterwards are all there. The copy's own AI keeps walking it about,
-- but its own ideas for an attack come to nothing.
local drawing = false
local charging
local performing = setmetatable({}, {__mode="k"}) -- coroutines that carry out the host's orders
local acting = setmetatable({}, {__mode="k"})     -- host: coroutines inside an attack

function C.follows(u)
    return type(u)=="table" and not authority() and not u.IsBoss and config.HostAttacks~=false
        and C.attackBase~=nil and active(u) and fresh(u) and u.CombatPose.pf==true or false
end

function C.ordered() local co = here() return co and performing[co] or false end

-- Friend: the copy's AI wants to attack. It holds until the host's enemy has
-- done something, or for a moment, and goes on as after an attack.
function C.hold(u)
    local begun,seen = now(),u.RemoteAttack
    while C.follows(u) and (u.Ordered or now()-begun<2.5) do
        if not u.Ordered and u.RemoteAttack~=seen then break end
        wait(0.05,u.AIThreadName)
    end
end

-- Friend: a stage change ended a moment earlier here than on the host's screen
-- (Charybdis' tentacles under water). Coming up by itself, the enemy came up
-- twice. It waits for the host's.
function C.await(u)
    if authority() or type(u)~="table" or u.IsBoss or not here() or performing[here()] or config.HostAttacks==false then return end
    -- Just on its feet, nothing has been heard of the host's yet: Typhon's tail
    -- made its first strike by itself and missed the host's next attack over it.
    local heard = now()+1
    while not u.CombatPose and active(u) and now()<heard and MP_Sync.hostInRoom() do wait(0.05,u.AIThreadName) end
    if not (u.CombatPose and u.CombatPose.pf) then return end
    local until_ = now()+6
    while active(u) and not C.follows(u) and now()<until_ and MP_Sync.hostInRoom() do wait(0.05,u.AIThreadName) end
end

-- Friend: a charge that lasts until it has hit something (the Fields' shades)
-- hits at another moment here, or not at all. It is over when the host's is.
local function untilSpent(u,m,data)
    local shot,begun = data.WaitUntilProjectileDeath,now()
    data.WaitUntilProjectileDeath = nil
    data.FireDuration = math.max(data.FireDuration or 0,3)
    thread(function()
        local last = begun+(data.PreAttackDuration or 0)+3
        while now()<last and active(u) and not u.IsDead and (u.RemoteAttack or 0)<=m.attack do
            if (u.Spent or 0)>=m.attack and u.BodyName==data.FireAnimation and (u.BodyAt or 0)>=begun then
                wait(0.02)
                if SetThreadWait then pcall(SetThreadWait,u.AIThreadName,0.01) end
                break
            end
            wait(0.02)
        end
        if (u.Spent or 0)>=m.attack then pcall(ExpireProjectiles,{Id=u.ObjectId,Name=shot}) end
    end)
end

local function order(u,fn,...)
    local args = table.pack(...)
    local mine = {}
    local begun = now()
    -- The host's was over before this began: whatever is left of the last one
    -- here (its recovery lasts as long as chance has it) is hurried through
    -- unseen, instead of holding this one up or ending in the middle of it.
    if u.Ordered and u.OrderedCo then performing[u.OrderedCo]="stale" end
    while u.Ordered and now()-begun<0.12 do
        if SetThreadWait then pcall(SetThreadWait,u.AIThreadName,0.01) end
        if u.AINotifyName and notifyExistingWaiters then pcall(notifyExistingWaiters,u.AINotifyName) end
        wait(0.01)
    end
    if u.IsDead or not active(u) then return end
    local co = here()
    if not co then return end
    u.Ordered,u.OrderedCo = mine,co
    performing[co] = true
    -- (what this copy was about to do instead must not break it off)
    u.ForcedWeaponInterrupt = nil
    fn(u,table.unpack(args,1,args.n))
    performing[co] = nil
    if u.Ordered==mine then u.Ordered=nil end
end

function C.perform(u,m,data)
    if finite(m.pd) then data.PreAttackDuration = math.max(0,math.min(m.pd,20)) end
    if m.held then
        -- it began later here: the last part of the warning is cut as well, or the host's enemy is gone before this one strikes
        data.PreAttackDuration = math.max(0,(data.PreAttackDuration or 0.5)-m.held)
        for _,k in ipairs({"PreAttackEndDuration","PreAttackEndMinWaitTime"}) do
            if finite(data[k]) then data[k] = math.min(data[k],data.PreAttackDuration) end
        end
    end
    data.MPOrdered = m.attack
    -- the host's enemy did attack: a stagger that reached this copy first must not call it off
    -- (only for the start: broken off later on the host's screen, it breaks off here too)
    u.Tracks = (data.TrackTargetDuringCharge or data.TrackTargetDuringFire) and m.attack or nil
    if not data.TargetId and finite(m.tx) and finite(m.ty) then
        data.TargetId = SpawnObstacle({Name="InvisibleTarget",LocationX=m.tx,LocationY=m.ty})
        if data.TargetId then thread(DestroyOnDelay,{data.TargetId},12) end
    end
    if not data.TargetId then
        -- whom it goes for can't be seen here: straight ahead, never at a bystander
        data.MPUnseen = true
        local off = CalcOffset(math.rad(m.a),data.AttackDistance and math.min(data.AttackDistance,400) or 300)
        data.TargetId = SpawnObstacle({Name="InvisibleTarget",LocationX=m.x+off.X,LocationY=m.y+off.Y})
        if data.TargetId then thread(DestroyOnDelay,{data.TargetId},12) else data.TargetId = u.ObjectId end
    end
    -- the AI's own loop makes these lists; it may not have come that far
    for _,k in ipairs({"StopAnimationsOnHitStun","ClearEffectsOnHitStun","StopSoundsOnHitStun","WeaponHistory"}) do
        if type(u[k])~="table" then u[k] = {} end
    end
    local before = u.WeaponName
    order(u,function()
        if m.tw then
            -- it swings when the host's has turned, not when this copy has
            local begun,co = now(),here()
            if AngleTowardTarget then AngleTowardTarget({Id=u.ObjectId,DestinationId=data.TargetId,AngleMin=u.AngleMin,AngleMax=u.AngleMax}) end
            while (u.Turned or 0)<m.attack do
                if u.IsDead or performing[co]=="stale" or now()-begun>(data.WaitForAngleTowardTargetTimeOut or 9)+0.4 then
                    if u.OrderedAttack==m.attack then u.OrderedAttack=nil end
                    return
                end
                wait(0.01)
            end
            data.WaitForAngleTowardTarget=nil
        end
        local skip=data.SkipCanAttack
        data.SkipCanAttack = true
        thread(function() wait(0.02) data.SkipCanAttack=skip end)
        u.WeaponName = m.w
        if data.WaitUntilProjectileDeath then untilSpent(u,m,data) end
        -- broken off here: should the host's shot come after all, it brings its swing along
        if C.attackBase(u,data)==false and u.OrderedAttack==m.attack then u.OrderedAttack=nil end
        if u.WeaponName==m.w then u.WeaponName = before end
    end)
end

-- A boss runs its own script in every game, because its stages and scenes hang
-- on it. But what its body does is the host's to say: each animation the host's
-- boss gets, in an attack, a dash, a dive or a teleport, is shown on the
-- friends' screens, and the ones their own copy comes up with aren't. While a
-- stage changes, every game plays that scene by itself.
function C.animate(args)
    if drawing or type(args)~="table" or type(args.Name)~="string" or config.HostAttacks==false then return end
    local u = ActiveEnemies and ActiveEnemies[args.DestinationId]
    if type(u)=="table" and u.Name=="Charybdis" then
        if not args.Name:match("^Enemy_Charybdis_Spit") or not MP_Sync.route.runId or not net.isActive() or not MP_Sync.room.key or config.SharedCombat==false then return end
        if not authority() then return MP_Sync.hostInRoom() end
        net.sendEvent({e="maw",rk=MP_Sync.room.key,b=args.Name})
        return
    end
    if type(u)=="table" and not u.IsBoss and here() and performing[here()]=="stale" then return true end
    if type(u)=="table" and u.MPTail then MP_Patterns.tailStrikes(u,args.Name) end
    if type(u)=="table" and not u.IsBoss then
        u.BodyName,u.BodyAt=args.Name,now()
        if u.Charge and args.Name==u.Charge.anim and not u.Charge.gone and authority() then u.Charge.gone=true charging(u,true) end
        if u.Turning==args.Name and authority() then
            u.Turning=nil
            local m=active(u) and frame(u,"turned")
            if m then net.sendEvent(m) end
        end
        if u.Spending==args.Name and authority() then
            u.Spending=nil
            local m=active(u) and frame(u,"spent")
            if m then net.sendEvent(m) end
        end
        return
    end
    if type(u)~="table" or not u.CombatKey or not awake(u) or args.Name==u.DeathAnimation or not active(u) then return end
    -- (a jump the game itself carries out keeps its own: the host's aren't used then, see receiveBody)
    if not authority() then return not scripted(u) and fresh(u) and u.CombatPose.bb==true and sameStage(u,u.CombatPose) end
    local m = frame(u,"bossBody")
    if not m then return end
    local speed = args.SpeedMultiplier or args.PlaySpeed
    m.b,m.sp = args.Name,finite(speed) and speed~=1 and speed or nil
    if u.Turning==args.Name then u.Turning,m.tn=nil,true end
    net.sendEvent(m)
end

-- The same goes for what an attack puts on the boss: splashes, glows, and
-- fading out and back in when it dives. What the host's warnings and shots bring
-- along already (C.warn, replay) isn't sent twice.
local doing = setmetatable({},{__mode="k"})
local COVERED
function C.doing(u,data)
    local co = here()
    if not co or type(u)~="table" or not u.IsBoss or type(data)~="table" or data==u or data.MPOrdered
        or (data.WeaponName and MP_Patterns.background(u,data.WeaponName)) then return end
    local covered = {}
    if C.hostFires(u,data) then
        for _,key in ipairs(COVERED) do
            local v = data[key]
            if type(v)=="string" then covered[v]=true
            elseif type(v)=="table" then for _,name in pairs(v) do if type(name)=="string" then covered[name]=true end end end
        end
    end
    local token = {co=co,u=u,covered=covered,before=doing[co]}
    -- The line Prometheus' fire will follow is drawn as he starts to cast, 1.6
    -- seconds before the shot: brought along by the shot it warned of nothing.
    if type(data.FireFx)=="string" and (tonumber(data.FireProjectileStartDelay) or 0)>0.15 then
        covered[data.FireFx]=nil
        token.early,token.lasts=data.FireFx,math.max(data.FireProjectileStartDelay,(data.FireDuration or 0)+((data.FireTicks or 1)-1)*(data.FireInterval or 0))
    end
    doing[co] = token
    return token
end
function C.done(token) if token and doing[token.co]==token then doing[token.co]=token.before end end

function C.dress(kind,args)
    if drawing or type(args)~="table" or config.HostAttacks==false then return end
    if kind=="fx" and args.Name=="CharybdisSpitFireFx" and not authority() and MP_Sync.route.runId and net.isActive() then
        local c = ActiveEnemies and ActiveEnemies[args.DestinationId]
        if type(c)=="table" and c.Name=="Charybdis" and MP_Sync.hostInRoom() then return true end
    elseif kind=="fx" and args.Name=="TyphonHeadGustSpawner" and not authority() and MP_Sync.route.runId and net.isActive() then
        local c = ActiveEnemies and ActiveEnemies[args.DestinationId]
        if type(c)=="table" and active(c) and MP_Sync.hostInRoom() then return true end
    end
    local d = here() and doing[here()]
    local u = d and d.u
    if not u or (kind=="fx" and args.DestinationId or args.Id)~=u.ObjectId then return end
    if not u.CombatKey or not awake(u) or not active(u) then return end
    if kind=="fx" and (type(args.Name)~="string" or d.covered[args.Name]) then return end
    if kind=="al" and not finite(args.Fraction) then return end
    if not authority() then return not scripted(u) and fresh(u) and u.CombatPose.bb==true and sameStage(u,u.CombatPose) end
    local m = frame(u,"bossBody")
    if not m then return end
    if kind=="fx" then m.fxn = args.Name
        if finite(args.OffsetZ) and args.OffsetZ~=0 then m.oz=args.OffsetZ end
        if args.Name==d.early then
            m.ls=d.lasts
            if finite(args.OffsetX) and finite(args.OffsetY) then m.ox,m.oy=args.OffsetX,args.OffsetY end
        end
    else m.al,m.du = args.Fraction,finite(args.Duration) and args.Duration or nil end
    net.sendEvent(m)
end

local function receiveBody(u,m)
    if config.HostAttacks==false or scripted(u) then return end
    if m.fxn or m.al then
        drawing = true
        if type(m.fxn)=="string" and m.fxn:match("^[%w_]+$") then
            pcall(CreateAnimation,{DestinationId=u.ObjectId,Name=m.fxn,OffsetZ=finite(m.oz) and m.oz or nil,
                OffsetX=finite(m.ox) and m.ox or nil,OffsetY=finite(m.oy) and m.oy or nil})
            if finite(m.ls) and m.ls<20 then
                local mine = {name=m.fxn,at=now(),lasts=m.ls}
                u.EarlyFx = mine
                thread(function()
                    wait(CalcEnemyWait(u,m.ls) or m.ls)
                    if u.EarlyFx==mine then StopAnimation({DestinationId=u.ObjectId,Name=mine.name}) end
                end)
            end
        elseif finite(m.al) then
            pcall(SetAlpha,{Id=u.ObjectId,Fraction=math.max(0,math.min(1,m.al)),Duration=finite(m.du) and m.du or 0})
        end
        drawing = false
        return
    end
    if type(m.b)~="string" or not m.b:match("^[%w_]+$") or config.HostAttacks==false or scripted(u) then return end
    drawing = true
    pcall(SetAnimation,{DestinationId=u.ObjectId,Name=m.b,SpeedMultiplier=finite(m.sp) and m.sp or 1.0})
    drawing = false
end

-- Burrowers dig in with one attack, travel unseen and come up with another. The
-- host says all the while whether one is underground: a copy that was broken off
-- while digging would otherwise slide over the ground in plain sight.
local function under(name) return type(name)=="string" and (name:match("_Hidden$") or name:match("Burrow$") or name:match("BurrowIntoGround$")) and true or false end
function C.hidden(u)
    return not u.IsBoss and under(u.BodyName) and (u.BodyName:match("_Hidden$") or now()-(u.BodyAt or 0)>0.25) and u.BodyName or nil
end
function C.bury(u,m)
    local t=now()
    if under(m.hid) and m.hid:match("^[%w_]+$") then
        u.Buried=t
        local gone=m.hid:match("_Hidden$")
        if gone and u.BodyName==m.hid or not gone and under(u.BodyName) or t-(u.BodyAt or 0)<0.1 then return end
        SetAnimation({DestinationId=u.ObjectId,Name=m.hid})
        if m.hid:match("_Hidden$") and RemoveEnemyUI then pcall(RemoveEnemyUI,u) end
    elseif under(u.BodyName) and u.Buried and t-u.Buried>0.4 and t-(u.BodyAt or 0)>0.4 and u.OrderedAttack~=u.RemoteAttack then
        -- it came up over there, and the attack that does it was missed here
        u.Buried=nil
        local up=GetThingDataValue and GetThingDataValue({Id=u.ObjectId,Property="Graphic"})
        if up then SetAnimation({DestinationId=u.ObjectId,Name=up}) end
        if SetAlpha then SetAlpha({Id=u.ObjectId,Fraction=1,Duration=0.1}) end
        if CreateHealthBar and not u.HasHealthBar then pcall(CreateHealthBar,u) end
    end
end

-- What a friend's hit does to an enemy is seen here too, like one's own hits.
function C.struck(u,protected,fx,x,y,z)
    if config.ShareEnemyDamage==false or not awake(u) then return end
    if protected then
        if DoUnitArmorSpark then DoUnitArmorSpark(u,{}) end
        return
    end
    if DoUnitHitShake then DoUnitHitShake(u,{}) end
    -- things that stand still show a hit by an animation of their own
    if not u.IsBoss and type(u.DamagedAnimation)=="string" and (u.ToggleTrap or u.Name=="SoulPylon" or u.Name:find("^BattleStandard") or u.Name:find("^Destructible")) then
        SetAnimation({DestinationId=u.ObjectId,Name=u.DamagedAnimation})
    end
    if not u.SkipUnitHitFlash and DoUnitHitFlash then DoUnitHitFlash(u,{}) end
    local spark = type(u.DamagedFxStyles)=="table" and u.DamagedFxStyles.Default
    -- a friend's hit brings its own spark; "-" is a hit without one, like a burn
    if type(fx)=="string" then spark = #fx<=60 and fx:match("^[%w_]+$") or nil end
    if type(spark)=="string" and not u.SkipDamagedFx then
        -- (on the largest bosses at the spot that was hit, as the game does it)
        local there = u.DamagedFxAtImpactLocation and type(x)=="number" and type(y)=="number" or nil
        CreateAnimation({DestinationId=u.ObjectId,Name=spark,LocationX=there and x,LocationY=there and y,OverrideLocation=there,
            OffsetZ=(u.ImpactLocationOffsetZ or 0)+(there and tonumber(z) or 0),ManagerCap=300,ManagerFrameCap=14})
    end
end

-- What an enemy does before it walks up to attack: a wisp lights its fuse, an
-- assassin vanishes. The copy's own plans for that stay out, the host's are shown.
local LEAD = {"PreMoveAnimation","PreMoveFx","PreMoveRemoveEnemyUI","PreMoveDuration"}
-- And what it does on the way there: a boar or a brute charges, hitting whoever
-- is in its path. That runs before the attack itself starts.
local WAY = {"MoveAnimation","MoveDumbFireWeapons","EndMoveDumbFireWeapons","IsRushWeapon","ApplyEffectsOnMove"}
function C.lead(u,data)
    if type(u)~="table" or type(data)~="table" or u.IsBoss or not data.WeaponName then return end
    local rush = type(data.MoveDumbFireWeapons)=="table" and data.MoveAnimation and true or false
    if authority() then
        u.Charge = rush and active(u) and {name=data.WeaponName,anim=data.MoveAnimation} or nil
        if not active(u) or not (data.PreMoveAnimation or data.PreMoveFx) then return end
        local m = frame(u,"lead")
        if m then m.aw=data.WeaponName net.sendEvent(m) end
    elseif C.follows(u) then
        if data.PreMoveAnimation or data.PreMoveFx then for _,k in ipairs(LEAD) do data[k]=nil end end
        if rush then for _,k in ipairs(WAY) do data[k]=nil end end
    end
end
charging = function(u,go)
    local m = config.HostAttacks~=false and active(u) and frame(u,"lead")
    if m then m.aw,m.go=u.Charge.name,go net.sendEvent(m) end
end
-- Host: the walk up is over.
function C.arrived(u)
    if type(u)~="table" or not u.Charge then return end
    if u.Charge.gone then charging(u,false) end
    u.Charge=nil
end
local function chargeOver(u)
    u.Charging=nil
    if not u.DumbFireThreadName then return end
    if killWaitUntilThreads then killWaitUntilThreads(u.DumbFireThreadName) end
    if killTaggedThreads then killTaggedThreads(u.DumbFireThreadName) end
end
local function receiveLead(u,m)
    if not C.follows(u) then return end
    local w = arms(m.aw)
    if not w or not w.AIData then return end
    local data = GetWeaponAIData(u,m.aw)
    if m.go==false then
        if u.Charging then chargeOver(u) end
        return
    elseif m.go then
        if type(data.MoveDumbFireWeapons)~="table" or not data.MoveAnimation or not C.acts.DumbFireAttack then return end
        if u.Charging then chargeOver(u) end
        local mine = {}
        u.Charging = mine
        for _,name in pairs(data.MoveDumbFireWeapons) do thread(C.acts.DumbFireAttack,u,name) end
        SetAnimation({DestinationId=u.ObjectId,Name=data.MoveAnimation})
        -- in case the host's word that it is over gets lost
        thread(function()
            wait((data.MoveWithinRangeTimeout or data.MoveWithinRangeTimeoutMax or 3)+1)
            if u.Charging==mine then chargeOver(u) end
        end)
        return
    end
    if data.PreMoveAnimation then SetAnimation({DestinationId=u.ObjectId,Name=data.PreMoveAnimation}) end
    if data.PreMoveFx then CreateAnimation({DestinationId=u.ObjectId,Name=data.PreMoveFx}) end
    if data.PreMoveRemoveEnemyUI and RemoveEnemyUI then RemoveEnemyUI(u) end
    if w.Sounds and w.Sounds.PreMoveSounds and DoWeaponSounds then DoWeaponSounds(w.Sounds.PreMoveSounds,u,w) end
end

-- Leaps and teleports happen between attacks. A boss' dives (Cerberus burrowing
-- across the arena) and what an attack of his sets off in the background (the
-- closing ring after it) used to follow this copy's own script: at another
-- moment, and marked on another spot than the one he came up at.
local ACTS = {Leap=true,HandleEnemyTeleportation=true,DumbFireAttack=true}
C.acts = {}

-- Friend: is this boss told what to do by the host right now?
function C.bossFollows(u)
    return type(u)=="table" and not authority() and u.IsBoss and config.HostAttacks~=false and active(u) and fresh(u)
        and u.CombatPose.bb==true and awake(u) and not u.InTransition and sameStage(u,u.CombatPose) or false
end

-- Is the background weapon name something an attack sets off (true), or does it
-- run with a whole stage of this boss (false: every game has that by itself)?
local setOff
local function byAttack(u,name)
    if u.Name=="TyphonHead" or u.Name=="Prometheus" or MP_Patterns.background(u,name) then return false end
    if not setOff then
        setOff={}
        local function add(data)
            for _,list in ipairs(childLists) do
                for _,child in pairs(type(data)=="table" and type(data[list])=="table" and data[list] or {}) do setOff[child]=true end
            end
        end
        for key,w in pairs(WeaponDataEnemies or {}) do
            local ai=type(w)=="table" and w.AIData
            if type(ai)=="table" then
                add(ai)
                for _,option in pairs(list(ai.ConditionalData)) do if type(option)=="table" then add(option.Data) end end
                for _,step in ipairs(comboSteps(key)) do add(step) end
            end
        end
    end
    if not setOff[name] then return false end
    for _,stage in pairs(type(u.AIStages)=="table" and u.AIStages or {}) do
        if type(stage)=="table" then
            for _,data in ipairs({stage,type(stage.EMStageDataOverrides)=="table" and stage.EMStageDataOverrides or {}}) do
                for _,child in pairs(type(data.DumbFireWeapons)=="table" and data.DumbFireWeapons or {}) do if child==name then return false end end
            end
        end
    end
    return true
end

-- Returns true when this copy's own is left out, because the host's is shown.
function C.setOff(u,name)
    if type(u)~="table" or not u.IsBoss or type(name)~="string" or C.ordered() then return end
    if authority() then
        if config.HostAttacks==false or not active(u) or not awake(u) or u.InTransition or not byAttack(u,name) then return end
        local m = frame(u,"act")
        if m then m.act,m.aw="DumbFireAttack",name net.sendEvent(m) end
        return
    end
    return C.bossFollows(u) and byAttack(u,name)
end

function C.act(name,u,data,kind)
    if not ACTS[name] or not authority() or type(data)~="table" or not data.WeaponName or not active(u) then return end
    local co = here()
    if u.IsBoss then
        if name~="HandleEnemyTeleportation" or config.HostAttacks==false or not awake(u) or u.InTransition then return end
    elseif co and acting[co] then return end
    local m = frame(u,"act")
    if not m then return end
    m.act,m.aw,m.kind = name,data.WeaponName,type(kind)=="string" and kind or nil
    m.target = targetSlot(data.TargetId) or m.target
    if name=="HandleEnemyTeleportation" then
        -- not due yet: nothing happens here (EnemyAILogic.lua:1097)
        if (_worldTime or 0)-(u.LastTeleportTime or 0)<(data.TeleportationInterval or 0) then return end
        -- where to is rolled here, for everyone (EnemyAILogic.lua:1105)
        if data.TeleportToId==nil and not data.TeleportToTarget and not data.TeleportToComboPartner and SelectSpawnPoint then
            local id = SelectSpawnPoint(CurrentRun.CurrentRoom,u,{SpawnNearId=data.TargetId or CurrentRun.Hero.ObjectId,
                SpawnRadius=data.TeleportMaxDistance or 1000,SpawnRadiusMin=data.TeleportMinDistance,
                MinPlayerArc=data.TeleportMinPlayerArc,MaxPlayerArc=data.TeleportMaxPlayerArc},
                {RequiredSpawnPoint=data.TeleportToSpawnPointType,AllowNoSpawnPoint=true,SpawnAwayFromTypes=data.SpawnAwayFromTypes,
                SpawnAwayFromTypesDistance=data.SpawnAwayFromTypesDistance,RequireLoS=data.RequireTeleportTargetLoS,LoSTarget=data.TargetId,
                PreferredSpawnPoint=data.PreferredSpawnPoint,PreferredSpawnPointGroup=data.PreferredSpawnPointGroup})
            if not id then return end
            data.TeleportToId,data.MPRolled = id,true
        end
        local p = data.TeleportToId and GetLocation({Id=data.TeleportToId})
        if p and finite(p.X) and finite(p.Y) then m.to,m.tx,m.ty = data.TeleportToId,p.X,p.Y end
        -- what it puts on the boss comes with the order
        local d = u.IsBoss and co and doing[co]
        if d then for _,key in ipairs({"TeleportPreWaitFx","TeleportStartFx","TeleportEndFx"}) do if data[key] then d.covered[data[key]]=true end end end
    end
    net.sendEvent(m)
end
function C.acted(data)
    if type(data)=="table" and data.MPRolled then data.TeleportToId,data.MPRolled=nil,nil end
end

-- Friend: this boss' own dive. It is left out, and takes as long as it would.
function C.dive(u,data)
    if not C.bossFollows(u) or C.ordered() or type(data)~="table" then return false end
    local time = (data.PreTeleportWait or 0)+(data.MidTeleportWait or 0)+(data.PostTeleportWait or 0)
    if time>0 and here() then wait(CalcEnemyWait(u,time),data.AIThreadName or u.AIThreadName) end
    return true
end

local function receiveAct(u,m)
    if not (u.IsBoss and C.bossFollows(u) and m.act~="Leap" or C.follows(u)) or not ACTS[m.act] or not C.acts[m.act] then return end
    local w = arms(m.aw)
    if not w or not w.AIData then return end
    if m.act=="DumbFireAttack" then
        if not u.IsBoss or not byAttack(u,m.aw) then return end
        thread(function()
            local co = here()
            if co then performing[co]="dumb" end
            C.acts[m.act](u,m.aw)
            if co then performing[co]=nil end
        end)
        return
    end
    local data = GetWeaponAIData(u,m.aw)
    data.TargetId = target(m.target) or CurrentRun.Hero.ObjectId
    data.TeleportationInterval,data.TeleportationIntervalMin,data.TeleportationIntervalMax = 0,nil,nil
    if m.act=="HandleEnemyTeleportation" and finite(m.to) and finite(m.tx) and finite(m.ty) then
        local p = GetLocation({Id=m.to})
        if p and p.X and math.abs(p.X-m.tx)+math.abs(p.Y-m.ty)<20 then data.TeleportToId = m.to
        else
            data.TeleportToId = SpawnObstacle({Name="InvisibleTarget",LocationX=m.tx,LocationY=m.ty})
            if data.TeleportToId then thread(DestroyOnDelay,{data.TeleportToId},12) end
        end
    end
    if u.IsBoss then data.SkipCanAttack = true end
    thread(order,u,C.acts[m.act],data,m.kind)
end

function C.enter() local co = here() if co then acting[co] = (acting[co] or 0)+1 end return co end
function C.leave(co) if co then acting[co] = acting[co]>1 and acting[co]-1 or nil end end

-- An enemy's warning (its glow, flash, marks and sounds) belongs to the host's
-- attack, like the shots do. The copy of the enemy in a friend's game keeps
-- running its own AI, whose shots are left out while the host steers it; its
-- warnings used to show anyway, at moments when nothing came, and the host's
-- shots came without one. Now that copy winds up unseen (C.quiet) and the
-- host's warning is drawn when the host's enemy starts (C.warn).

local function grounded(data,p)
    return data.CreateOwnTarget or data.CreateOwnTargetFromOriginalTarget or data.FireProjectileAtTarget or data.FireFromTarget
        or p.Fuse or p.ReticleAnimation or data.ProjectileDestinationOffsetFromTarget or data.ProjectileLeadTarget or data.TargetSpawnPoints
end

-- Would the host send this very shot (see C.shot)? If in doubt, no.
local function sends(data)
    if not data.ProjectileName or not C.direct(data) then return false end
    local p = ProjectileData[data.ProjectileName] or {}
    local slot = not data.TargetId or targetSlot(data.TargetId)
    if p.AttachToTarget and not slot and not mapped(data) then return false end
    if grounded(data,p) or slot then return true end
    return (data.FireProjectileNoDestination or data.MPSlot) and not data.FireProjectileTowardTarget
        and not data.FireProjectileTowardSelf or false
end

-- Do all the shots of the weapon in data come from the host?
function C.hostFires(u,data)
    if not data or not data.WeaponName or data.NoProjectile or MP_Patterns.background(u,data.WeaponName) then return false end
    local some = false
    local function try(over,index)
        local d = ShallowCopyTable(data)
        if type(over)=="table" then
            for k,v in pairs(type(over.AIDataOverrides)=="table" and over.AIDataOverrides or {}) do d[k]=v end
            d.ProjectileName = over.ProjectileName or d.ProjectileName
        elseif over then d.ProjectileName = over end
        d.MPSlot = index
        some = true
        return sends(d)
    end
    local slots = list(data.AttackSlots)
    if #slots>0 then
        for i,slot in ipairs(slots) do
            if type(slot)~="table" or not try(slot,i) then return false end
        end
        return some
    end
    for _,name in pairs(list(data.ProjectileOptions)) do if not try(name) then return false end end
    for _,option in pairs(list(data.ConditionalProjectiles)) do
        if type(option)=="table" and option.ProjectileName and not try(option.ProjectileName) then return false end
    end
    if data.ProjectileName and not try(data.ProjectileName) then return false end
    return some
end

local UNSEEN = {"PreAttackFx","PreAttackMultiFx","PreAttackFxBetween","PreAttackFxAtTarget","PreAttackMultiFxAtTarget",
    "PreAttackFxAtProjectileStartLocation","PreAttackSound","PreAttackLoopingSound","PreAttackLoopingEndSound",
    "PreAttackFlashSound","PreAttackEndShake","PreAttackEndShakeSound","FireFx","FireFxAtTarget","AIChargeTargetMarker"}
COVERED = UNSEEN

-- Friend: the attack this world's copy of u starts by itself. data is that attack's own table.
function C.quiet(u,data)
    if authority() or type(data)~="table" or data==u or data.MPQuiet or data.MPOrdered or not active(u) or not fresh(u) then return end
    if not C.hostFires(u,data) then return end
    data.MPQuiet = true
    for _,key in ipairs(UNSEEN) do data[key]=nil end
    if not data.PreAttackWaitForAnimation then data.PreAttackAnimation=nil end
    if not data.FireWaitForAnimation and not data.FireIntervalWaitForAnimation then data.FireAnimation=nil end
end

-- Friend: the warning of the host's attack, as DoAttack gives it (EnemyAILogic.lua:2143-2217, 2371-2433).
function C.warn(u,data,targetId,spot,alive)
    local token = {}
    u.WarnToken = token
    local id = u.ObjectId
    local function on() return u.WarnToken==token and alive() end
    local marker
    if not targetId and spot and (data.PreAttackFxAtTarget or data.PreAttackMultiFxAtTarget or data.PreAttackFxBetween) then
        marker = SpawnObstacle({Name="InvisibleTarget",LocationX=spot.X,LocationY=spot.Y})
        targetId = marker
    end
    -- hit stun clears what the enemy lists here
    local function listFx(name)
        if type(u.StopAnimationsOnHitStun)=="table" then table.insert(u.StopAnimationsOnHitStun,name) end
    end
    local function fx(name,at)
        if name and at then CreateAnimation({DestinationId=at,Name=name}) listFx(name) end
    end
    local duration = data.PreAttackDuration
        or (data.PreAttackDurationMin and data.PreAttackDurationMax and (data.PreAttackDurationMin+data.PreAttackDurationMax)/2) or 0.5
    local ending = data.PreAttackEndFullDuration and duration or data.PreAttackEndDuration or math.min(0.5,duration)
    local function pause(time)
        if time and time>0 then wait(CalcEnemyWait(u,time)) end
    end
    local looping
    local function stop()
        if looping then StopSound({Id=looping,Duration=0.2}) looping=nil end
        if data.EndPreAttackFx then
            data.TargetId = targetId
            EndPreAttackFx(u,data)
        end
    end
    pause(data.PreAttackStartWait)
    if on() then
        if data.PreAttackSound then
            PlaySound({Name=data.PreAttackSound,Id=id,ManagerCap=data.SoundManagerCap or 46})
        end
        if data.PreAttackLoopingSound then looping=PlaySound({Name=data.PreAttackLoopingSound,Id=id}) end
        fx(data.PreAttackFx,id)
        for _,name in pairs(list(data.PreAttackMultiFx)) do fx(name,id) end
        if data.PreAttackFxBetween and targetId then
            CreateAnimationsBetween({Id=id,DestinationId=targetId,Animation=data.PreAttackFxBetween,Stretch=true,
                MaintainStretch=data.PreAttackFxMaintainStretch,UseZLocation=false,Group="FX_Standing_Add"})
            listFx(data.PreAttackFxBetween)
        end
        fx(data.PreAttackFxAtTarget,targetId)
        for _,name in pairs(list(data.PreAttackMultiFxAtTarget)) do fx(name,targetId) end
        local start
        if data.PreAttackFxAtProjectileStartLocation then
            local angle = targetId and GetAngleBetween({Id=id,DestinationId=targetId}) or GetAngle({Id=id})
            local offset = CalcOffset(math.rad(angle),data.BarrelLength or 0)
            start = SpawnObstacle({Name="InvisibleTarget",DestinationId=id,OffsetX=offset.X,OffsetY=offset.Y})
            fx(data.PreAttackFxAtProjectileStartLocation,start)
        end
        pause(duration-ending)
        if on() then
            if data.PreAttackFlashSound then PlaySound({Name=data.PreAttackFlashSound,Id=id,ManagerCap=data.SoundManagerCap}) end
            if data.PreAttackEndShake then
                Shake({Id=id,Speed=400,Distance=3,Duration=ending})
                Flash({Id=id,Speed=1,MinFraction=0,MaxFraction=data.PreAttackEndFlashFraction or 0.95,
                    Color=data.PreAttackEndFlashColor or Color.White,Duration=ending})
            end
            if data.PreAttackEndShakeSound then PlaySound({Name=data.PreAttackEndShakeSound,Id=id,ManagerCap=data.SoundManagerCap}) end
            pause(ending)
        end
        stop()
        if on() and data.PreAttackLoopingEndSound then PlaySound({Name=data.PreAttackLoopingEndSound,Id=id}) end
        if start then thread(DestroyOnDelay,{start},1) end
    end
    if marker then thread(DestroyOnDelay,{marker},1) end
end

-- Charybdis itself lies in the sea and has no health of its own, so it isn't one
-- of the shared enemies. What it spits is: at one player, the same on every screen.
local function maw(u) return type(u)=="table" and u.Name=="Charybdis" and config.HostAttacks~=false and config.SharedCombat~=false
    and MP_Sync.route.runId and net.isActive() and MP_Sync.room.key and true or false end
local spitFx = "CharybdisSpitFireFx"
local function mawShot(u,data)
    if not authority() then return MP_Sync.hostInRoom() end
    if not data.MPMaw then
        local ok,id = pcall(MP_Guard.choose,u,data,data.TargetId)
        data.MPMaw = ok and id or data.TargetId
    end
    local p = GetLocation({Id=data.MPMaw})
    if not p or not finite(p.X) or not finite(p.Y) then return false end
    local a = (GetAngleBetween({Id=u.ObjectId,DestinationId=data.MPMaw}) or 0)+(data.Spread and RandomFloat(-data.Spread,data.Spread) or 0)
    net.sendEvent({e="maw",rk=MP_Sync.room.key,w=data.WeaponName,p=data.ProjectileName,a=a,x=p.X,y=p.Y})
    local shown = ShallowCopyTable(data)
    shown.TargetId,shown.Spread,shown.FireProjectileAngleRelative,shown.FireProjectileAngle = data.MPMaw,nil,nil,a
    return shown
end
function C.receiveMaw(from,m)
    if from~=leader() or authority() or m.rk~=MP_Sync.room.key then return end
    local u
    for _,x in pairs(ActiveEnemies or {}) do if type(x)=="table" and x.Name=="Charybdis" and not x.IsDead then u=x end end
    if not u then return end
    if type(m.b)=="string" then
        if not m.b:match("^Enemy_Charybdis_Spit%w+$") then return end
        drawing = true
        pcall(SetAnimation,{DestinationId=u.ObjectId,Name=m.b})
        drawing = false
        return
    end
    local w = type(m.w)=="string" and arms(m.w)
    if not w or not w.AIData or not m.w:match("^CharybdisSpit") or type(m.p)~="string" or not m.p:match("^CharybdisRangedTransport%w*$")
        or not (finite(m.a) and finite(m.x) and finite(m.y)) or not C.fireBase then return end
    local data = GetWeaponAIData(u,m.w)
    data.TargetId = SpawnObstacle({Name="InvisibleTarget",LocationX=m.x,LocationY=m.y})
    if data.TargetId then thread(DestroyOnDelay,{data.TargetId},12) end
    data.ProjectileName,data.Spread,data.FireProjectileAngleRelative,data.FireProjectileAngle,data.FireProjectileStartDelay = m.p,nil,nil,m.a,nil
    drawing = true
    pcall(CreateAnimation,{DestinationId=u.ObjectId,Name=data.FireFx or spitFx})
    drawing = false
    thread(C.fireBase,u,data,{Angle=m.a})
end

function C.shot(u, data, projectile)
    if maw(u) and data and type(data.ProjectileName)=="string" and data.ProjectileName:match("^CharybdisRangedTransport") then return mawShot(u,data) end
    -- This copy's own wind-up wasn't shown: its shot never comes either.
    if data and data.MPQuiet and not authority() then return true end
    -- Gust is a concurrent stage weapon, independent of the main attack.
    if u and u.Name=="TyphonHead" and data and data.WeaponName=="TyphonHeadGust"
        and data.ProjectileName=="TyphonHeadGust" and active(u) then
        if not authority() then return fresh(u) or (u.GustUntil or 0)>now() end
        local m=frame(u,"gust")
        if m then net.sendEvent(m) end
        return false
    end
    -- A boss's background chain is seeded and runs natively in every world.
    if u and data and MP_Patterns.background(u,data.WeaponName) then return false end
    -- A local leap coroutine can outlive its warning or cross a phase
    -- boundary. With a recent host stream, only replay its ordered pulses.
    if u and u.IsBoss and u.Name=="Polyphemus" and data
        and data.WeaponName=="PolyphemusLeapKnockback" and C.direct(data,projectile)
        and not authority() and u.RemoteAttack and fresh(u)
        and (active(u) or (u.InTransition and u.MPReg==MP_Sync.room.key
            and MP_Sync.route.runId and net.isActive() and config.SharedCombat~=false)) then
        return true
    end
    if not active(u) or not C.direct(data,projectile) then return false end
    if not authority() and u.IsBoss and here() and performing[here()]=="dumb" and fresh(u) then return true end
    -- The local delayed cast can finish after the host has stopped sending
    -- poses at defeat. Allow native recovery after a bounded grace period.
    if u.IsBoss and u.Name=="Prometheus" and data.ProjectileName=="PrometheusFirePillarForward"
        and not authority() and u.RemoteAttack and u.CombatHostAt
        and (fresh(u) or (u.Health==1 and now()-u.CombatHostAt<8)) then return true end
    if not authority() and fresh(u) then
        -- A guest can still be winding up a spray while the host has
        -- advanced to grenades. Don't add another volley to the replay.
        if u.IsBoss and u.WarnWeapon and u.RemoteAttack and u.CombatPose.w~=data.WeaponName
            and not childOf(u.CombatPose.w,data.WeaponName) and sameStage(u,u.CombatPose)
            and u.WarnAI==u.AIStageActive and u.WarnPhase==u.CurrentPhase then return true end
    end
    -- It goes for a player who can't be seen here: the host's shot comes all the
    -- same, and this copy's went along with it.
    if data.MPUnseen and data.MPOrdered and not authority() and not data.PostAttackKillSelf and data.FireFunctionName~="SelfDestruct" then return true end
    local slot = targetSlot(data.TargetId)
    local marker
    local p = ProjectileData[data.ProjectileName] or {}
    local ground = data.CreateOwnTarget or data.CreateOwnTargetFromOriginalTarget or data.FireProjectileAtTarget or data.FireFromTarget or p.Fuse or p.ReticleAnimation or data.ProjectileDestinationOffsetFromTarget or data.ProjectileLeadTarget or data.TargetSpawnPoints
    if p.AttachToTarget and not slot and not mapped(data) then return false end
    -- (a slot's number is its place in the weapon's own list: the list in data may be shuffled)
    if data.TargetId and (ground or (not slot and (data.MPSlot or pattern(data,data.ProjectileName)))) then
        marker = GetLocation({Id=data.TargetId})
    end
    if marker and not (finite(marker.X) and finite(marker.Y)) then marker=nil end
    -- A leap can dispose of its zero-offset marker mid-volley. Center
    -- subsequent pulses on the moving boss on both sides.
    local center = not marker and data.WeaponName=="PolyphemusLeapKnockback"
        and data.ResetTargetPerTick and data.TargetOffsetDistanceMax==0
    if center then marker=GetLocation({Id=u.ObjectId}) end
    if marker and not (finite(marker.X) and finite(marker.Y)) then return false end
    -- A stream aims by angle and outlives its slot's marker (Cerberus' breath).
    local free = not ground and (data.FireProjectileNoDestination or data.MPSlot)
        and not data.FireProjectileTowardTarget and not data.FireProjectileTowardSelf
    if (ground and not marker) or (not slot and not marker and not free) then return false end
    if not authority() then
        if data.MPOrdered then
            if not data.PostAttackKillSelf and data.FireFunctionName~="SelfDestruct" then return true end
            -- It blows itself up with this one, and is gone before the host's
            -- shot is here. The order came in time: this copy's shot is the one.
            -- (or the host's was: whichever is first is shown, never both)
            if u.HostWord==data.MPOrdered then return true end
            u.LastWord = data.MPOrdered
            return false
        end
        if not fresh(u) then return false end
        return u.RemoteAttack == u.CombatPose.attack
            and (u.CombatPose.w == data.WeaponName or childOf(u.CombatPose.w,data.WeaponName))
    end
    local child = u.SharedWeapon ~= data.WeaponName
    -- A background weapon with a long warning can go off after its boss has moved
    -- on to other attacks (Cerberus' ring after he surfaces).
    local late = child and not childOf(u.SharedWeapon,data.WeaponName) and lateParent(u,data.WeaponName)
    -- Some shots leave a moment after their attack (the gold elemental's leap):
    -- the next attack may have begun by then.
    local after = child and not late and not u.IsBoss and data.MPAttackAt and now()-data.MPAttackAt<4
        and not childOf(u.SharedWeapon,data.WeaponName) or false
    if child and not late and not after and not childOf(u.SharedWeapon,data.WeaponName) then return false end
    local m = frame(u,"shot")
    if not m then return false end
    if late then m.w,m.late = late,true end
    if after then m.late,m.after = true,true end
    m.target, m.projectile = slot, data.ProjectileName
    if child then m.child=data.WeaponName end
    m.idx = data.MPSlot
    m.angle = (projectile and projectile.Angle) or data.Angle or m.a
    local resolved
    if data.Spread or data.FireProjectileTowardTarget or data.FireProjectileTowardSelf then
        local angle = m.angle
        if data.FireProjectileTowardTarget then
            angle = GetAngleBetween({Id=u.ObjectId,DestinationId=data.TargetId})
        elseif data.FireProjectileTowardSelf then
            angle = GetAngleBetween({Id=data.TargetId,DestinationId=u.ObjectId})
        end
        angle = data.FireProjectileAngle or angle
        if data.FireProjectileAngleRelative then angle = m.a + data.FireProjectileAngleRelative end
        if data.Spread then angle = angle + RandomFloat(-data.Spread,data.Spread) end
        m.angle,m.resolved = angle,true
        resolved = ShallowCopyTable(data)
        resolved.Spread,resolved.FireProjectileAngleRelative,resolved.FireProjectileAngle = nil,nil,angle
    end
    if marker then
        m.tx,m.ty = marker.X,marker.Y
        if data.ProjectileDestinationOffsetFromTarget or data.ProjectileLeadTarget then
            local angle, distance
            if data.ProjectileDestinationOffsetFromTarget then
                angle = data.ProjectileOffsetRandomAngle and RandomFloat(0,360)
                    or data.ProjectileOffsetAngle or (projectile and projectile.Angle) or data.Angle or m.a
                distance = data.ProjectileOffsetDistance or 0
                if data.ProjectileOffsetDistanceMin and data.ProjectileOffsetDistanceMax then
                    distance = RandomFloat(data.ProjectileOffsetDistanceMin,data.ProjectileOffsetDistanceMax)
                end
            else
                angle = GetAngle({Id=data.TargetId})
                distance = GetVelocity({Id=data.TargetId})*(data.ProjectileLeadMultiplier or 0.5)
            end
            local offset = CalcOffset(math.rad(angle),distance)
            m.tx,m.ty = m.tx+offset.X,m.ty+offset.Y*(data.ProjectileOffsetDistanceScaleY or 1)
            resolved = resolved or ShallowCopyTable(data)
            resolved.ProjectileDestinationOffsetFromTarget=true
            resolved.ProjectileOffsetAngle,resolved.ProjectileOffsetDistance=angle,distance
            resolved.ProjectileOffsetRandomAngle,resolved.ProjectileOffsetDistanceMin=nil,nil
            resolved.ProjectileLeadTarget=nil
        end
    end
    if center then
        resolved=resolved or ShallowCopyTable(data)
        resolved.TargetId=u.ObjectId
    end
    -- which of its joints it comes from (Cerberus' geyser rolls one per shot)
    if type(data.SpawnFromRandomMarker)=="table" and #data.SpawnFromRandomMarker>0 then
        m.mk = RandomInt(1,#data.SpawnFromRandomMarker)
        resolved = resolved or ShallowCopyTable(data)
        resolved.SpawnFromMarker,resolved.SpawnFromRandomMarker = data.SpawnFromRandomMarker[m.mk],nil
    end
    m.range, m.barrel = data.Range, data.BarrelLength
    -- a step of a combo can aim another way than its weapon does
    if not ground then m.fl = true end
    net.sendEvent(m)
    return resolved
end

-- An enemy that stands in the host's game (stunned, winding up) kept walking
-- here by its own AI while its place was pulled back twenty times a second:
-- it shook. Its walk waits for the host's to go on.
function C.halt(u,m)
    if m.still and not u.MPStill then
        u.MPStill=true
        pcall(Stop,{Id=u.ObjectId})
    elseif not m.still and u.MPStill then
        C.release(u)
    end
end

function C.release(u)
    local walk=u.MPWalk
    u.MPStill,u.MPWalk=nil,nil
    -- a dash in some direction (Icarus' flyover) is over by now, and a helper whose
    -- fight is over is walked by the end of it: sent off once more, he flew away for good
    if walk and (not walk.DestinationId and now()-(u.MPWalkAt or 0)>0.3 or u.MPHelper and not helping(u)) then return end
    if walk and not u.IsDead and C.moveBase and (not walk.DestinationId or not IdExists or IdExists({Id=walk.DestinationId})) then
        pcall(C.moveBase,walk)
    end
end

function C.walks(args)
    if type(args)~="table" or not args.Id or authority() then return false end
    local u=ActiveEnemies and ActiveEnemies[args.Id]
    if not u or not u.MPStill or u.IsBoss or not active(u) or not fresh(u) then return false end
    u.MPWalk,u.MPWalkAt=args,now()
    return true
end

local function turned(a,b) return (a-b+180)%360-180 end
-- Which way and how fast it's going, so that the others can keep it going
-- between two messages instead of holding it back at the last reported spot.
function C.pace(u,m,t)
    local old=u.LastPose
    u.LastPose={x=m.x,y=m.y,a=m.a,t=t}
    local dt=old and t-old.t or 0
    if dt<0.02 or dt>0.3 then return end
    local x,y,a=(m.x-old.x)/dt,(m.y-old.y)/dt,turned(m.a,old.a)
    if x*x+y*y>1960000 then x,y=0,0 end -- a leap to somewhere else isn't a pace
    if math.abs(a)>60 then a=0 end
    m.vx,m.vy,m.va=math.floor(x+0.5),math.floor(y+0.5),math.floor(a/dt+0.5)
end
-- Where it was on the way from the host's last word but one to its last: always
-- between two places it really was, so it never runs too far and jumps back.
function C.between(m,at,span)
    if not (finite(m.vx) and finite(m.vy) and finite(m.va)) then return m.x,m.y,m.a end
    local left=math.max(0,math.min(span,span-(now()-(at or 0))))
    return m.x-m.vx*left,m.y-m.vy*left,(m.a-m.va*left)%360
end
-- The game keeps turning everyone towards an angle of its own. Changing only
-- where it looks makes the two pull it back and forth, a beam it carries too.
function C.turn(u,a,exact)
    local id,t=u.ObjectId,now()
    local off=math.abs(turned(GetAngle({Id=id}) or a+180,a))
    if exact or not SetGoalAngle then
        if off>0.5 then SetAngle({Id=id,Angle=a}) end
        if SetGoalAngle then SetGoalAngle({Id=id,Angle=a}) end
        u.TurnTo,u.TurnAt,u.TurnOff=a,t,nil
        return
    end
    if off<=4 then u.TurnOff=nil if u.TurnTo and math.abs(turned(u.TurnTo,a))<=4 then return end end
    -- it follows its target by itself during this attack, as on the host's screen
    if u.Tracks and u.Tracks==u.RemoteAttack and u.OrderedAttack==u.Tracks and off<40 then return end
    if u.TurnTo and math.abs(turned(u.TurnTo,a))<=3 and t-(u.TurnAt or 0)<0.1 then return end
    u.TurnTo,u.TurnAt=a,t
    SetGoalAngle({Id=id,Angle=a})
    if off<=30 then u.TurnOff=nil return end
    u.TurnOff=u.TurnOff or t
    if t-u.TurnOff>0.35 then SetAngle({Id=id,Angle=a}) u.TurnOff=nil end -- this one can't turn by itself
end
-- Its own attack carries it along here at once, while the spot it is held to is
-- the host's from a moment ago. Being a little ahead on the same way is right:
-- pulling it back each time made it stutter through every dash.
function C.ahead(u,m,dx,dy)
    if not (finite(m.vx) and finite(m.vy)) then return dx,dy end
    local v=math.sqrt(m.vx*m.vx+m.vy*m.vy)
    if v<60 then return dx,dy end
    local ux,uy=m.vx/v,m.vy/v
    local along=dx*ux+dy*uy
    if along<0 and -along<math.min(160,v*(u.IsBoss and 0.12 or 0.2)+6) then return dx-along*ux,dy-along*uy end
    return dx,dy
end
local function place(u,m,exact)
    if scripted(u) then return end
    local id=u.ObjectId
    local p = GetLocation({Id=id})
    if not p or not finite(p.X) or not finite(p.Y) then return end
    local x,y,a=m.x,m.y,m.a
    if not exact then x,y,a=C.between(m,u.CombatHostAt,u.IsBoss and 0.07 or 0.1) end
    local dx,dy = x-p.X,y-p.Y
    if not exact and not m.hid then dx,dy=C.ahead(u,m,dx,dy) end
    local d = dx*dx+dy*dy
    if not exact and not u.IsBoss then C.halt(u,m) end
    if d > ((exact or not u.MPStill or (m.vx or 0)~=0 or (m.vy or 0)~=0) and (C.pull and 0.05 or 1) or 36) and not u.ImmuneToDisplacement and not u.IsStationary then
        -- Spread large walking corrections over several game ticks.
        -- Preserve exact wind-up positions for attack telegraphs.
        local k
        if u.IsBoss then
            k=(exact or d>90000) and 1 or C.pull or 0.45
        else
            -- underground, or gone somewhere else at once: no sliding there
            k=(m.hid or (d>90000 and m.vx==0 and m.vy==0)) and 1 or math.min(exact and 1 or C.pull or 0.45,(C.pull and 48*C.beat or 96)/math.sqrt(d))
        end
        Teleport({Id=id,OffsetX=p.X+dx*k,OffsetY=p.Y+dy*k})
    end
    C.turn(u,a,exact)
end

local function replay(u,m,data)
    if not active(u) or not fresh(u) then return end
    local marker
    local attached=m.projectile=="PrometheusSkyCast" and target(m.target)
    if m.projectile=="PrometheusSkyCast" and not attached then return end
    if m.tx and not attached then
        marker = SpawnObstacle({Name="InvisibleTarget",LocationX=m.tx,LocationY=m.ty})
        if not marker then return end
        thread(DestroyOnDelay,{marker},0.2)
        data.ProjectileDestinationOffsetFromTarget,data.ProjectileLeadTarget=nil,nil
    end
    data.TargetId = attached or marker or target(m.target)
    if not data.TargetId then data.FireProjectileNoDestination = true end
    data.Angle, data.Range, data.BarrelLength = m.angle,m.range,m.barrel
    if m.resolved then
        data.Spread,data.FireProjectileAngleRelative,data.FireProjectileAngle = nil,nil,m.angle
        if not data.TargetId then data.FireProjectileTowardTarget,data.FireProjectileTowardSelf = nil,nil end
    end
    if type(data.SpawnFromRandomMarker)=="table" and data.SpawnFromRandomMarker[m.mk or 0] then
        data.SpawnFromMarker,data.SpawnFromRandomMarker = data.SpawnFromRandomMarker[m.mk],nil
    end
    if not m.child and u.OrderedAttack~=m.attack then
        if data.FireAnimation and (u.LastFireAnimation~=m.attack or u.LastFireName~=data.FireAnimation) then
            u.LastFireAnimation,u.LastFireName=m.attack,data.FireAnimation
            SetAnimation({DestinationId=u.ObjectId,Name=data.FireAnimation})
        end
        -- once per tick: a long solo flashes with every note
        if (data.FireFx or data.FireFxAtTarget) and (u.LastFireFx~=m.attack
            or (data.FireTicks or data.FireTicksMin or 1)>1 and now()-(u.LastFireFxAt or 0)>math.max(0.02,(data.FireInterval or 0)*0.6)) then
            u.LastFireFx,u.LastFireFxAt=m.attack,now()
            local function flash(name,id,distance)
                if not name or not id then return end
                local offset=CalcOffset(math.rad(m.a),distance or 0)
                CreateAnimation({DestinationId=id,Name=name,OffsetX=offset.X,OffsetY=offset.Y})
            end
            local early=u.EarlyFx
            if early and (early.name~=data.FireFx or now()-early.at>early.lasts+1) then early=nil end
            if not early then flash(data.FireFx,u.ObjectId,data.FireFxOffset) end
            flash(data.FireFxAtTarget,data.TargetId,data.FireFxAtTargetOffset)
            if data.FireFx and not early then
                -- the game ends it with the attack (EnemyAILogic.lua:3876)
                local lasts=(data.FireDuration or 0)+((data.FireTicks or 1)-1)*(data.FireInterval or 0)
                thread(function()
                    wait(math.max(CalcEnemyWait(u,lasts),0.3))
                    if u.LastFireFx==m.attack then StopAnimation({DestinationId=u.ObjectId,Name=data.FireFx}) end
                end)
            end
        end
    end
    C.fireBase(u,data,{Angle=m.angle})
end

-- Use guest readiness only to pace the first attack, never to drive boss state.
local function stageKey(u)
    return tostring(u.CurrentPhase).."/"..tostring(u.AIStageActive).."/"..tostring(u.AIEndHealthThreshold)
end

C.stageKey=stageKey
function C.ready(from,m)
    local r=MP_Sync.room
    if not authority() or m.rk~=r.key or not net.players[from] or from==leader()
        or type(m.key)~="string" or type(m.stage)~="string" or #m.stage>96 then return end
    local u=r.combatUnits and r.combatUnits[m.key]
    if not u or not u.IsBoss then return end
    local c=u.Checkpoint
    if c then
        if m.seq==c.seq and m.scope==c.scope and m.stage==c.stage then
            c.acks[from]=true
            if c.open and not m.open then MP_Sync.publish(u,c,from) end
        elseif m.scope==c.scope and m.stage==c.stage and (not m.seq or (type(m.seq)=="number" and m.seq<c.seq)) then
            MP_Sync.publish(u,c,from)
            return
        elseif type(m.seq)=="number" and m.seq<c.seq then return end
    end
    u.StagePeers=u.StagePeers or {}
    u.StagePeers[from]=m.stage
    -- Replay only a threshold already reached here, for the exact stage the guest is on.
    local past=u.CoopPhases and u.CoopPhases[m.stage]
    if past and config.ShareBossPhases and past.rk==r.key then
        u.PhaseSentAt=u.PhaseSentAt or {}
        local t=now()
        if t >= (u.PhaseSentAt[from] or 0) then
            u.PhaseSentAt[from]=t+1
            net.sendEvent({e="phase",rk=r.key,n=past.n,th=past.th,ai=past.ai,stage=past.stage,to=from})
        end
    end
end

function C.awaitStage(u)
    if not u or not u.IsBoss or not active(u) or not config.ShareBossPhases then return end
    local co,main=coroutine.running()
    if not co or main or not wait then return end
    local k=stageKey(u)
    if (authority() and u.Checkpoint and u.Checkpoint.stage==k and u.Checkpoint.open) or u.PacedStage==k then return end
    u.PacedStage=k
    -- First-time dialogue can last several seconds longer on a guest.
    local deadline=now()+(u.AIStageActive==1 and 8 or 2.5)
    if not authority() then
        -- The independent guest AI may get through the intro first.
        -- C.tick still announces readiness while this coroutine waits.
        while active(u) and stageKey(u)==k and now()<deadline do
            if fresh(u) and sameStage(u,u.CombatPose) and u.WarnWeapon
                and u.WarnAI==u.AIStageActive and u.WarnPhase==u.CurrentPhase then return end
            local host=MP_Sync.remote[leader()]
            if not host or now()-(host.t or 0)>1 then return end
            wait(0.05,u.AIThreadName)
        end
        return
    end
    while active(u) and stageKey(u)==k and now()<deadline do
        local ready=true
        for slot in pairs(net.players) do
            -- Someone who fell or stayed in the Crossroads never gets here.
            local r=MP_Sync.remote[slot]
            local away=r and (r.dead or r.dn or r.ir==false)
            if slot~=(net.mySlot or 1) and (not MP_Sync.groupContains or MP_Sync.groupContains(slot)) and not away and (not u.StagePeers or u.StagePeers[slot]~=k) then ready=false break end
        end
        if ready then return end
        wait(0.05,u.AIThreadName)
    end
end

-- Queue a wind and its shots only while a matching boss is entering its next stage.
-- Use wall time so a paused guest cannot dump a backlog after unpausing.
local function pending(u,m)
    if not u.IsBoss or m.e=="pose" or u.IsDead or u.MPKillSent or u.MPRemoteKill then return end
    if type(m.ai)=="number" and type(u.AIStageActive)=="number" and m.ai<u.AIStageActive then return end
    if m.e=="wind" then u.NextWind={time=now(),wind=m,shots={}}
    elseif u.NextWind and u.NextWind.wind.attack==m.attack and #u.NextWind.shots<48 then
        table.insert(u.NextWind.shots,{time=now(),event=m})
    end
end

-- Typhon's gust runs beside his attacks, and each game drew its warning by its
-- own clock: the blow came up to 0.9 seconds later for a friend.
function C.showGust(u,data)
    u.GustWarning=now()
    drawing=true
    if data.PreAttackFx then pcall(CreateAnimation,{DestinationId=u.ObjectId,Name=data.PreAttackFx}) end
    drawing=false
    if C.gustBase then thread(C.gustBase,u,data) end
end
-- Returns true when this game's own warning is left out.
function C.gustWarns(u)
    if type(u)~="table" or u.Name~="TyphonHead" or not active(u) then return end
    if not authority() then return MP_Sync.hostInRoom() end
    local m=frame(u,"gust")
    if m then m.warn=true net.sendEvent(m) end
end

-- Friend: attacks of enemies that weren't on their feet here yet.
function C.early()
    local room = MP_Sync.room
    if not room.early then return end
    for key,e in pairs(room.early) do
        local u,age = room.byKey[key] or room.combatUnits[key],now()-e.at
        if age>(u and u.InTransition and 4 or 1.5) or u and u.IsDead then room.early[key]=nil
        elseif u and awake(u) and not u.InTransition then
            room.early[key]=nil
            e.m.held = age
            C.receive(leader(),e.m)
        end
    end
end

function C.receive(from,m,resuming)
    local room = MP_Sync.room
    if from ~= leader() or authority() or m.rk ~= room.key or not room.combatUnits then return end
    if not (finite(m.seq) and finite(m.attack) and finite(m.x) and finite(m.y) and finite(m.a)) then return end
    local u = m.sk and room.byKey[m.sk] or room.combatUnits[m.key]
    if m.e=="wind" and not m.boss and not m.held and (not u or u and not u.IsBoss and (not awake(u) or u.InTransition)) then
        -- its copy is still on its way in: cut short there, it never got to its feet
        -- (or not there yet: a mud man's eye is only there once his throw has landed)
        room.early = room.early or {}
        room.early[m.sk or m.key] = {m=m,at=now()}
        return
    end
    if not u or u.Name ~= m.n or (m.sk and u.MPSpawnKey ~= m.sk)
        or (u.IsBoss == true) ~= m.boss then return end
    if m.e=="gust" then
        if u.Name~="TyphonHead" or not u.IsBoss or not active(u) or not sameStage(u,m)
            or m.seq<=(u.LastGust or 0) or not C.fireBase then return end
        local data=GetWeaponAIData(u,"TyphonHeadGust")
        if not data or data.ProjectileName~="TyphonHeadGust" or not data.UseTargetId then return end
        if m.warn then u.LastGust=m.seq C.showGust(u,data) return end
        u.LastGust,u.GustUntil=m.seq,now()+2
        data.TargetId=data.UseTargetId
        thread(function()
            local age=now()-(u.GustWarning or -100)
            if age>1.5 then
                age=0
                C.showGust(u,data)
            end
            local delay=(data.PreAttackDuration or 1)-age
            if delay>0 then wait(delay) end
            if room==MP_Sync.room and active(u) and sameStage(u,m) and u.LastGust==m.seq
                and now()<=u.GustUntil and (u.Health or 0)>1 then
                C.fireBase(u,data,{Angle=data.FireProjectileAngle})
            end
        end)
        return
    end
    if m.e=="bossBody" and (u.InTransition or not sameStage(u,m)) then return end -- it plays this scene itself
    if not resuming and (u.InTransition or not sameStage(u,m)
        or (u.NextWind and m.e=="shot" and u.NextWind.wind.attack==m.attack)) then
        pending(u,m)
        return
    end
    if not active(u) or not sameStage(u,m) then return end
    if m.seq > (u.FrameReceived or 0) then
        u.CombatHostAt, u.CombatPose, u.FrameReceived = now(),m,m.seq
        -- it noticed the party over there: here too, not once it comes close
        if m.ag==true and not u.IsBoss and u.CanBeAggroed and not u.IsAggroed and awake(u) and AggroUnit
            and now()-(u.NoticedAt or 0)>1 then
            u.NoticedAt = now()
            thread(AggroUnit,u)
        end
    end
    if m.e=="act" then return receiveAct(u,m) end
    if m.e=="lead" then return receiveLead(u,m) end
    if m.e=="spent" then u.Spent=math.max(u.Spent or 0,m.attack) return end
    if m.e=="turned" then u.Turned=math.max(u.Turned or 0,m.attack) return end
    if m.e=="bossBody" then
        if m.tn==true then u.Turned=math.max(u.Turned or 0,m.attack) end
        if m.seq>(u.LastBody or 0) then u.LastBody=m.seq receiveBody(u,m) end
        return
    end
    -- Unreliable movement can overtake the ordered weapon channel.
    if m.e == "pose" or m.attack < (u.RemoteAttack or 0) or m.attack+1 < u.CombatPose.attack or not fresh(u) then return end
    if not u.IsBoss and m.attack<u.CombatPose.attack then return end
    local w = arms(m.w)
    if not w or not w.AIData then return end
    local after = m.after==true and not u.IsBoss
    if m.child and (m.e~="shot" or not (after or childOf(m.w,m.child)) or not arms(m.child)) then return end
    local data = GetWeaponAIData(u,m.child or m.w)
    if m.e == "shot" then
        -- Some slotted attacks only choose their projectile while firing, so the
        -- fresh local copy has none yet. Adopt the host's choice if it's a listed one.
        if m.idx and not data.ProjectileName and variant(data,m.projectile) then data.ProjectileName=m.projectile end
        local isPattern = pattern(data,m.projectile,m.idx)
        if not isPattern and data.ProjectileName ~= m.projectile and not variant(data,m.projectile) then
            -- The host fights another version than this world would right now: a
            -- harder one, or the plain one while this world has it changed
            -- (Polyphemus' poison). Use the host's.
            local base=(arms(m.child or m.w) or {}).AIData or {}
            local all=layers(base)
            for i,layer in ipairs(all) do
                if layer.ProjectileName==m.projectile or variant(layer,m.projectile) or pattern(layer,m.projectile,m.idx) then
                    if i==1 then
                        for n=2,#all do
                            for key in pairs(all[n].Data) do
                                local value=base[key]
                                data[key]=type(value)=="table" and DeepCopyTable(value) or value
                            end
                        end
                    else
                        OverwriteTableKeys(data,DeepCopyTable(layer.Data))
                    end
                    if data.ProjectileName ~= m.projectile and variant(layer,m.projectile) then data.ProjectileName=m.projectile end
                    isPattern = pattern(data,m.projectile,m.idx)
                    break
                end
            end
        end
        if m.idx then
            if not isPattern then return end
            local extra=data.AttackSlots[m.idx].AIDataOverrides
            if extra then OverwriteTableKeys(data,extra) end
            data.MPSlot=m.idx
        end
        local p = ProjectileData[m.projectile] or {}
        local ground = data.CreateOwnTarget or data.CreateOwnTargetFromOriginalTarget or data.FireProjectileAtTarget or data.FireFromTarget or p.Fuse or p.ReticleAnimation or data.ProjectileDestinationOffsetFromTarget or data.ProjectileLeadTarget or data.TargetSpawnPoints
        if ground and not m.tx and m.fl==true and not (p.Fuse or p.ReticleAnimation) then
            for _,key in ipairs({"CreateOwnTarget","CreateOwnTargetFromOriginalTarget","FireProjectileAtTarget","FireFromTarget",
                "ProjectileDestinationOffsetFromTarget","ProjectileLeadTarget","TargetSpawnPoints"}) do data[key]=nil end
            ground=false
        end
        if ground and not m.tx then return end
        if m.tx and ((not isPattern and not ground) or type(m.tx) ~= "number" or type(m.ty) ~= "number"
            or math.abs(m.tx)>100000 or math.abs(m.ty)>100000) then return end
        if isPattern or variant(data,m.projectile) then data.ProjectileName = m.projectile end
    end
    if m.e == "wind" and m.attack > (u.RemoteAttack or 0) then
        if u.NextWind and u.NextWind.wind.attack<=m.attack then u.NextWind=nil end
        u.WarnAI,u.WarnPhase=m.ai,m.stage
        u.RemoteAttack, u.WarnTime, u.WarnWeapon, u.ShotTime = m.attack,now(),m.w,nil
        -- An ordered attack can arrive behind movement. Preserve the attack
        -- data, but don't apply its obsolete transform.
        -- One of the pack glides into its wind-up; only what it fires needs the exact spot.
        if u.IsBoss then place(u,m,true) elseif m.seq==u.FrameReceived then place(u,m,not m.fx or not SetGoalAngle) end
        if m.fx and C.follows(u) then
            u.OrderedAttack = m.attack
            data.TargetId = preyHere(u,m.tk) or not m.tx and not u.MPHelper and target(m.target) or nil
            thread(C.perform,u,m,data)
            return
        end
        if data.PreAttackAnimation and not scripted(u) then
            SetAnimation({DestinationId=u.ObjectId,Name=data.PreAttackAnimation,PlaySpeed=data.PreAttackAnimationSpeed})
        end
        local id = not m.tx and target(m.target) or nil
        data.TargetId = id
        if C.hostFires(u,data) then
            local spot = finite(m.tx) and finite(m.ty) and {X=m.tx,Y=m.ty} or nil
            local function on() return active(u) and fresh(u) and u.RemoteAttack==m.attack end
            thread(function()
                -- A boss turns before he winds up, up to a second: Typhon's
                -- tongue glowed and hissed here while the host's was still turning.
                local begun = now()
                while m.tw and (u.Turned or 0)<m.attack do
                    if not on() or now()-begun>(data.WaitForAngleTowardTargetTimeOut or 9)+0.4 then return end
                    wait(0.02)
                end
                C.warn(u,data,id,spot,on)
            end)
        end
    elseif m.e == "shot" and m.attack ~= u.LastWord and m.attack == u.RemoteAttack and (m.w == u.WarnWeapon or (m.late and m.child)) and m.seq > (u.LastShot or 0)
        and m.projectile == data.ProjectileName and C.direct(data) and C.fireBase then
        u.LastShot = m.seq
        local age = now() - u.WarnTime
        local fuse = (ProjectileData[m.projectile] or {}).Fuse or 0
        -- Long attacks keep going as long as their shots do (Scylla's finale).
        if (not m.late and age+fuse < math.min(0.2,(data.PreAttackDuration or 0)*0.4))
            or now()-(u.ShotTime or u.WarnTime) > 15 then return end
        u.ShotTime = now()
        -- An ordered attack can arrive behind movement. Preserve the attack
        -- data, but don't apply its obsolete transform.
        if u.IsBoss or m.seq==u.FrameReceived then place(u,m,true) end
        u.HostWord = m.attack
        thread(replay,u,m,data)
    end
end

-- Friends' screens: every frame a little, instead of in the steps of the mod's own clock.
function C.glide()
    local room=MP_Sync.room
    if authority() or not net.isActive() or not room.combatUnits then return end
    -- as strong per second whatever the picture rate (0.27 at sixty a second)
    local t=now()
    local beat=math.max(0.05,math.min(3,(t-(C.glided or t-1/60))*60))
    C.glided,C.beat,C.pull=t,beat,1-0.73^beat
    for _,u in pairs(room.combatUnits) do
        if active(u) and awake(u) and u.CombatPose and fresh(u) and sameStage(u,u.CombatPose) then
            place(u,u.CombatPose,false)
            if u.CombatPose.e=="pose" and not u.IsBoss and C.follows(u) and not scripted(u) then C.bury(u,u.CombatPose) end
        end
    end
    if MP_Guard.glide then MP_Guard.glide() end
    C.pull=nil
end

function C.tick()
    local room = MP_Sync.room
    if not room.combatUnits then return end
    C.early()
    local t = now()
    for _,u in pairs(room.combatUnits) do
        if u.MPHelper and u.MPStill and not active(u) then C.release(u) end
        if authority() and not u.MPHelper and active(u) and awake(u) and t>=(u.NextGuestWake or 0) then
            u.NextGuestWake=t+0.1
            MP_Guard.wakeForGuest(u)
        end
        local aim=u.StageAim
        if aim and not u.InTransition and (aim.used or t-(aim.at or 0)>8) then u.StageAim=nil end
        local threshold=u.PendingThreshold
        if threshold then
            local m=threshold.event
            if t>threshold.expires or u.IsDead or not sameStage(u,m) or u.ReachedAIStageEnd then
                u.PendingThreshold=nil
            else
                MP_Sync.applyPhase(m)
            end
        end
        if u.IsBoss and authority() and active(u) and awake(u) then MP_Sync.checkBoss(u,stageKey(u),t) end
        if u.IsBoss and not authority() and active(u) and awake(u) and config.ShareBossPhases then
            local k=stageKey(u)
            if k~=u.AnnouncedStage or t>=(u.StageRepeat or 0) then
                u.AnnouncedStage,u.StageRepeat=k,t+1.5
                net.sendEvent({e="stageReady",rk=room.key,key=u.CombatKey,stage=k,scope=MP_Sync.checkScope(),seq=u.Checkpoint and u.Checkpoint.seq,open=u.Checkpoint and u.Checkpoint.open})
            end
        end
        local q=u.NextWind
        if q and (t-q.time>0.8 or authority() or u.IsDead) then
            u.NextWind=nil
        elseif q and sameStage(u,q.wind) and active(u) then
            u.NextWind=nil
            C.receive(leader(),q.wind,true)
            for _,shot in ipairs(q.shots) do
                if t-shot.time<0.22 then C.receive(leader(),shot.event,true) end
            end
        end
        if active(u) and awake(u) then
            if authority() and t >= (u.NextFrame or 0) then
                u.NextFrame = t + (u.IsBoss and 0.065 or 0.095)
                local m = frame(u,"pose")
                if m then
                    C.pace(u,m,t)
                    m.hid=C.hidden(u)
                    net.sendState(m)
                end
            elseif not authority() and fresh(u) and sameStage(u,u.CombatPose) then
                if t-(C.glided or -1)>0.1 then place(u,u.CombatPose,false) end
            elseif u.MPStill then
                C.release(u)
            end
        end
    end
end
return C
