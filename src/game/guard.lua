-- Host-driven standard Guards. All object IDs stay local to their game.
local G = {}
MP_Guard = G
local net = MP_Net
local function leader()
    return MP_Sync and MP_Sync.roomLeader and MP_Sync.roomLeader() or 1
end
local function authority()
    if MP_Sync and MP_Sync.isRoomLeader then return MP_Sync.isRoomLeader() end
    return net.isHost()
end
local clock = (rom.socket or require("socket")).gettime
local function sync() return MP_Sync end
local function available()
    return G.supported and config.SharedGuards ~= false and config.ShareEnemyDamage ~= false
        and net.isActive() and sync().route.runId and sync().room.key
end

local function standard(u)
    return u and u.Name == "Guard" and u.MPWave and u.MPSpawnKey
        and u.MPReg == sync().room.key and not u.IsBoss and not u.IsElite
        and not u.Charmed and not u.IsAlly and not u.IsDead and not u.MPRemoteKill
        and not u.MPKillSent and not u.IsPolymorphed and not u.LocalGuard
        and sync().room.byKey[u.MPSpawnKey] == u
end

local function candidate(slot)
    local r = sync().remote[slot]
    local g = sync().ghosts[slot]
    if r and g and net.players[slot] and r.ir and not r.dead and not r.dn and r.hp and r.hp > 0
        and r.fr == tostring(sync().route.runId) and r.m == CurrentRun.CurrentRoom.Name
        and r.dp == (GetRunDepth and GetRunDepth(CurrentRun) or #(CurrentRun.RoomHistory or {}) + 1)
        and clock() - r.t < 0.5 then return g.id end
end

G.candidate = candidate

-- The game's own rule: while someone can't be targeted (choosing a boon, a
-- cutscene, unseen), enemies leave them alone (GetTargetId, EnemyAILogic.lua:5372).
function G.canTarget(h)
    return h and not h.IsDead and not h.Invisible and (not h.UntargetableFlags or next(h.UntargetableFlags)==nil)
        and not (ActiveScreens and (ActiveScreens.UpgradeChoice or ActiveScreens.BoonInfo))
end

-- A friend an enemy may go after now.
function G.aimable(slot)
    local r = sync().remote[slot]
    return r and not r.ut and candidate(slot) or nil
end

-- Ways of choosing a target that aren't about players.
local ELSEWHERE = {"UseTargetId","TargetSelf","TargetFromGroup","UseRandomTargetId","TargetComboPartner","CreateOwnTarget",
    "TargetRequiredKillEnemy","TargetClosestOfType","TargetClosestOfTypes","TargetClosestOfTypeToPlayer",
    "TargetClosestOfTypesToPlayer","TargetSpawnPoints","TargetName","CreateOwnTargetFromOriginalTarget"}
function G.special(d)
    if not d then return false end
    for _, k in ipairs(ELSEWHERE) do if d[k] then return true end end
    return false
end

-- The game chooses one hero. Extend only that choice. Prefer visible heroes
-- for weapons which request line of sight; keep a pathfinding fallback.
function G.choose(u,d,original)
    local h=CurrentRun.Hero
    if original and original==CurrentRun.CurrentRoom.InvisTargetId then original=nil end
    if G.special(d) or (original and original~=h.ObjectId) or (not original and G.canTarget(h)) then return original end
    local best,visible,id,chosen
    for slot=1,net.MAX_PLAYERS do
        local other
        if slot==(net.mySlot or 1) then
            if G.canTarget(h) then other=h.ObjectId end
        else other=G.aimable(slot) end
        if other then
            local dist=GetDistance({Id=u.ObjectId,DestinationId=other})
            local los=true
            if d and (d.RequireUnitLoS or d.RequireProjectileLoS) and HasLineOfSight then
                los=not not HasLineOfSight({Id=u.ObjectId,DestinationId=other,
                    StopsUnits=d.RequireUnitLoS,StopsProjectiles=d.RequireProjectileLoS,CheckUnits=d.CheckUnits,
                    LineOfSightBuffer=d.LoSBuffer,LineOfSightEndBuffer=d.LoSEndBuffer})
            end
            if not best or (los and not visible) or (los==visible and dist<best) then
                best,visible,id,chosen=dist,los,other,slot
            end
        end
    end
    return id,chosen
end

-- Runs a piece of the game's own code that measures from "the player" as if
-- that were a friend. Only for code that never waits.
function G.asPlayer(id, base, ...)
    local h=CurrentRun.Hero
    local own,flags,unseen=h.ObjectId,h.UntargetableFlags,h.Invisible
    h.ObjectId,h.UntargetableFlags,h.Invisible=id,{},nil
    local res=table.pack(pcall(base,...))
    h.ObjectId,h.UntargetableFlags,h.Invisible=own,flags,unseen
    if not res[1] then error(res[2],0) end
    return table.unpack(res,2,res.n)
end

-- Many attacks aim at a spot near the player instead of at the player: leaps,
-- throws, the gods' strikes. The game works that spot out from its one hero.
function G.nearPlayer(d)
    if not d or d.AnchorTargetId then return false end
    local around=d.CreateOwnTargetFromOriginalTarget or (d.CreateOwnTarget and d.UseAngleBetweenPlayer)
        or (d.TargetSpawnPoints and not d.TargetSpawnPointsNearSelf)
    if not around then return false end
    for _, k in ipairs(ELSEWHERE) do
        if d[k] and k~="CreateOwnTargetFromOriginalTarget" and not (k=="CreateOwnTarget" and d.UseAngleBetweenPlayer)
            and not (k=="TargetSpawnPoints" and not d.TargetSpawnPointsNearSelf) then return false end
    end
    return true
end

-- The friend this enemy goes by right now, if it isn't this player.
function G.friendFor(u,d)
    if not net.isActive() or not CurrentRun.Hero then return end
    if MP_Combat.changing(u) then
        local id,slot=MP_Combat.stageTarget(u,d)
        if not id or id==CurrentRun.Hero.ObjectId then return end
        return id,slot
    end
    if not MP_Combat.steered(u) then return end
    if not authority() then
        local slot=u.CombatPose.target
        if slot==net.mySlot then return end
        return candidate(slot),slot
    end
    local h=CurrentRun.Hero
    local p=GetLocation({Id=u.ObjectId})
    if not p or not p.X then return end
    local id,slot=G.choose(u,d and {RequireUnitLoS=d.RequireUnitLoS,RequireProjectileLoS=d.RequireProjectileLoS,CheckUnits=d.CheckUnits,
        LoSBuffer=d.LoSBuffer,LoSEndBuffer=d.LoSEndBuffer} or {},h.ObjectId)
    if not id or id==h.ObjectId then return nil,slot end
    return id,slot
end

local function nearest(u, original, data)
    if not available() or not authority() or not standard(u) then return original end
    local id,chosen=G.choose(u,data or u,original)
    u.SharedTarget,u.TargetSlot=id,chosen
    if chosen and chosen~=(net.mySlot or 1) then u.LastGhostTarget=id end
    return id
end

local function wakeForGuest(u)
    if not u.CanBeAggroed or u.IsAggroed or not u.AIAggroRange or CurrentRun.CurrentRoom.BlockAggro then return end
    for slot = 1, net.MAX_PLAYERS do
        local id = G.aimable(slot)
        if id and GetDistance({Id=u.ObjectId, DestinationId=id}) <= u.AIAggroRange then
            thread(AggroUnit, u)
            return
        end
    end
end

G.wakeForGuest=wakeForGuest
local function pose(u, event)
    local p = GetLocation({Id=u.ObjectId})
    if not p or not p.X then return end -- gone, as when the run ends
    u.PoseSeq = (u.PoseSeq or 0) + 1
    return {e=event, rk=u.MPReg, sk=u.MPSpawnKey, seq=u.PoseSeq,
        x=p.X, y=p.Y, a=GetAngle({Id=u.ObjectId}), attack=u.Swing or 0,
        phase=u.SwingPhase or "idle", target=u.SwingTarget or u.TargetSlot or (net.mySlot or 1)}
end

local function phase(u, value)
    u.SwingPhase = value
    local m = pose(u, "guard")
    if m then net.sendEvent(m) end
end

local function position(u, m)
    Teleport({Id=u.ObjectId, OffsetX=m.x, OffsetY=m.y})
    SetAngle({Id=u.ObjectId, Angle=m.a})
end

local function follow(u, m)
    local p = GetLocation({Id=u.ObjectId})
    if not p or not p.X then return end -- gone, as when the run ends
    local x, y, a = m.x, m.y, m.a
    if m.phase ~= "strike" then x, y, a = MP_Combat.between(m, u.LastHostAt, 0.07) end
    local dx, dy = x - p.X, y - p.Y
    local error2 = dx*dx + dy*dy
    if error2 > (MP_Combat.pull and 0.05 or 1) then
        -- Avoid instantly crossing the room when an idle pose arrives late.
        local blend = math.min(m.phase == "strike" and 1 or MP_Combat.pull and 1-0.67^MP_Combat.beat or 0.55, (MP_Combat.pull and 96*MP_Combat.beat or 96)/math.sqrt(error2))
        if error2 > 300*300 and not u.MPLoggedCorrection then
            u.MPLoggedCorrection=true
            sync().logLine(("Guard %s in %s corrected by %.0f units"):format(tostring(u.MPSpawnKey),tostring(u.MPReg),math.sqrt(error2)))
        end
        Teleport({Id=u.ObjectId, OffsetX=p.X + dx*blend, OffsetY=p.Y + dy*blend})
    end
    MP_Combat.turn(u, a, m.phase == "strike")
end

local function animate(u, name, speed)
    SetAnimation({DestinationId=u.ObjectId, Name=name, PlaySpeed=speed})
end

local function replay(u, m)
    if not standard(u) or not u.FollowGuard or not available() then return end
    local p=GetLocation({Id=u.ObjectId})
    if not p or not p.X or (p.X-m.x)^2+(p.Y-m.y)^2 > 96*96 then return end
    position(u, m)
    local data = GetWeaponAIData(u, "GuardMelee")
    -- A disappeared target must never redirect a committed blow to the local hero.
    data.TargetId = m.target == net.mySlot and CurrentRun.Hero.ObjectId or candidate(m.target)
    if not data.TargetId then data.FireProjectileNoDestination = true end
    data.Angle = m.a
    u.WeaponName = "GuardMelee"
    DoWeaponFire(u, data)
    -- It lowers its blade right after the blow, not when its pause is over: for
    -- friends it stood there with the blade out for two seconds.
    wait(data.FireDuration or 0.3, u.AIThreadName)
    if standard(u) and u.FollowGuard and u.SeenSwing == m.attack and not u.Ended then
        u.Lowered = m.attack
        animate(u, data.PostAttackAnimation or "Enemy_Guard_MeleeReturnToIdle")
    end
end

function G.receive(from, m, reliable)
    if from ~= leader() or authority() or not available() or m.rk ~= sync().room.key then return end
    local u = sync().room.byKey[m.sk]
    if not standard(u) or type(m.seq) ~= "number" or type(m.attack) ~= "number"
        or type(m.x) ~= "number" or type(m.y) ~= "number" or type(m.a) ~= "number" then return end
    local t = clock()
    if m.seq <= (u.LastPose or 0) then
        local newer=u.HostPose
        if not reliable or not newer or m.attack~=newer.attack then return end
        -- Ordered swing events can arrive after a newer pose. Keep a delayed
        -- strike only during the same strike and never rewind its position.
        if m.phase~=newer.phase then
            if not u.MPLoggedStale then
                u.MPLoggedStale=true
                sync().logLine("Ignored obsolete Guard "..tostring(m.phase).." in "..tostring(u.MPReg))
            end
            return
        end
        m=newer
    end
    if m.seq > (u.LastPose or 0) then
        u.LastPose, u.LastHostAt, u.HostPose = m.seq, t, m
    end
    if not u.FollowGuard or m.attack < (u.SeenSwing or 0) then return end
    if m.attack > (u.SeenSwing or 0) then
        u.SeenSwing, u.WarnAt, u.Fired, u.Ended = m.attack, nil, false, false
    end
    if m.phase == "windup" and not u.WarnAt and not u.Ended then
        u.WarnAt = t
        follow(u, m)
        animate(u, "Enemy_Guard_MeleePreAttack", 0.45)
        -- the glow and flash that go with it
        local swing = m.attack
        thread(MP_Combat.warn, u, GetWeaponAIData(u, "GuardMelee"), nil, nil, function()
            return standard(u) and u.FollowGuard and u.SeenSwing == swing and not u.Ended
        end)
    elseif m.phase == "strike" and reliable and not u.Fired and not u.Ended then
        u.Fired = true
        -- Never land an attack for which the guest had no warning.
        if u.WarnAt and t - u.WarnAt >= 0.35 and t - u.WarnAt < 3 then
            thread(replay, u, m)
        end
    elseif m.phase == "idle" and reliable and not u.Ended then
        u.Ended = true
        -- (staggered out of it, it stays with the stagger, as at the host's)
        if u.Fired and u.Lowered ~= m.attack then animate(u, "Enemy_Guard_MeleeReturnToIdle") end
    end
end

function G.glide()
    if not available() then return end
    local t = clock()
    for _, u in pairs(sync().room.byKey) do
        if standard(u) and u.ActivationFinished and u.FollowGuard and u.HostPose and t - u.LastHostAt < 0.35 then follow(u, u.HostPose) end
    end
end

function G.tick()
    sync().guard("combatTick", MP_Combat.tick)
    if not available() then return end
    local t = clock()
    for _, u in pairs(sync().room.byKey) do
        if standard(u) and u.ActivationFinished then
            if authority() then
                if t >= (u.NextPose or 0) then
                    wakeForGuest(u)
                    u.NextPose = t + 0.065
                    local m = pose(u, "guardPose")
                    if m then
                        MP_Combat.pace(u, m, t)
                        net.sendState(m)
                    end
                end
            elseif u.FollowGuard and u.HostPose and t - u.LastHostAt < 0.35 and t - (MP_Combat.glided or -1) > 0.1 then
                follow(u, u.HostPose)
            end
        end
    end
end

function G.install(hook)
    G.supported = true
    for _, name in ipairs({"SetupAI","GetTargetId","DoAttack","AIFireProjectile","GetWeaponAIData","DoWeaponFire"}) do
        if type(game[name]) ~= "function" then
            G.supported = false
            sync().logLine("Guard sync disabled, missing " .. name)
            return
        end
    end
    hook("SetupAI", function(base, u, ...)
        if not authority() and available() and standard(u) then
            if u.FollowGuard then return end
            -- SetupAI is also called on the activation thread. Never block that thread.
            local args = table.pack(...)
            u.FollowGuard = true
            u.LastHostAt = u.LastHostAt or clock()
            thread(function()
                while available() and standard(u) and clock() - u.LastHostAt < 1.5 do wait(0.1) end
                u.FollowGuard = false
                if u.MPReg == sync().room.key and not u.IsDead and not u.MPRemoteKill
                    and not u.Charmed and not u.IsAlly and not u.MPKillSent then
                    u.LocalGuard = true
                    base(u, table.unpack(args, 1, args.n))
                end
            end)
            return
        end
        return base(u, ...)
    end)
    if type(game.IsEnemyWeaponEligible)=="function" then
        -- which attacks fit depends on how far away the player is
        hook("IsEnemyWeaponEligible", function(base,u,...)
            local id=sync().guard("eligibleFor",G.friendFor,u)
            if id then return G.asPlayer(id,base,u,...) end
            return base(u,...)
        end)
    end
    hook("GetTargetId", function(base, u, data, ...)
        if G.nearPlayer(data or u) then
            local friend,slot=nil,nil
            sync().guard("nearPlayer",function() friend,slot=G.friendFor(u,data) end)
            if authority() and slot then u.AimSlot=slot end
            if friend then return G.asPlayer(friend,base,u,data,...) end
            return base(u,data,...)
        end
        local id = base(u, data, ...)
        if G.special(data or u) then return id end
        local selected = sync().guard("combatTarget", MP_Combat.pick, u, data, id)
        return nearest(u, selected or id, data)
    end)
    if type(game.MoveWithinRange)=="function" then
        hook("MoveWithinRange", function(base,u,id,data,...)
            -- Movement weapons start before DoAttack gives the normal warning.
            if u and u.IsBoss and data and data.MoveDumbFireWeapons then
                if not sync().barrier(u) then return end
                sync().guard("stageWait", MP_Combat.awaitStage,u)
                sync().guard("moveWind", MP_Combat.begin,u,data)
            end
            return base(u,id,data,...)
        end)
    end
    for _,name in ipairs({"Leap","HandleEnemyTeleportation"}) do
        if type(game[name])=="function" then
            MP_Combat.acts[name] = game[name]
            hook(name, function(base,u,data,kind,...)
                if MP_Combat.follows(u) and not MP_Combat.ordered() then return end
                if name=="HandleEnemyTeleportation" and MP_Combat.dive(u,data) then return end
                sync().guard("act", MP_Combat.act, name, u, data, kind)
                local values = table.pack(base(u,data,kind,...))
                MP_Combat.acted(data)
                return table.unpack(values,1,values.n)
            end)
        end
    end
    if type(game.DumbFireAttack)=="function" then
        MP_Combat.acts.DumbFireAttack = game.DumbFireAttack
        hook("DumbFireAttack", function(base,u,name,...)
            if sync().guard("setOff", MP_Combat.setOff, u, name) then return end
            return base(u,name,...)
        end)
    end
    if type(game.SetAnimation)=="function" then
        hook("SetAnimation", function(base,args,...)
            if sync().guard("bossBody", MP_Combat.animate, args) then return end
            return base(args,...)
        end)
    end
    for name,kind in pairs({CreateAnimation="fx",SetAlpha="al"}) do
        if type(game[name])=="function" then
            hook(name, function(base,args,...)
                if sync().guard("bossDress", MP_Combat.dress, kind, args) then return end
                return base(args,...)
            end)
        end
    end
    if type(game.SetupAI)=="function" then
        hook("SetupAI", function(base,u,...)
            sync().guard("helper", MP_Combat.helper, u)
            return base(u,...)
        end)
    end
    for name,field in pairs({CheckArtemisSpawn="FirstWaveArtemisChance",CheckIcarusSpawn="FirstWaveIcarusChance"}) do
        if type(game[name])=="function" then
            hook(name, function(base,encounter,args,...)
                if net.isActive() and sync().route.runId and sync().room and sync().room.key then
                    local mine={}
                    for k,v in pairs(args or {}) do mine[k]=v end
                    mine[field]=sync().guard("helperChance", MP_Combat.helperChance) or mine[field]
                    args=mine
                end
                return base(encounter,args,...)
            end)
        end
    end
    MP_Combat.attackBase = game.DoAttack
    hook("DoAttack", function(base, u, data, ...)
        if not authority() then
            sync().guard("atGate", sync().atGate, u)
            sync().guard("await", MP_Combat.await, u)
        end
        if MP_Combat.follows(u) and type(data)=="table" and data~=u then
            if MP_Combat.ordered() then return base(u,data,...) end
            MP_Combat.hold(u)
            data.PostAttackCooldown,data.PostAttackCooldownMin,data.PostAttackCooldownMax = 0,nil,nil
            return true
        end
        if not sync().waitConversation(u) or not sync().barrier(u) then return end
        if sync().room and type(u)=="table" and u.MPReg and not sync().talking() and not sync().otherTalking() then sync().room.fightOn=true end
        sync().guard("stageWait", MP_Combat.awaitStage, u)
        sync().guard("combatWind", MP_Combat.begin, u, data)
        sync().guard("combatQuiet", MP_Combat.quiet, u, data)
        if not (available() and authority() and standard(u) and data and data.WeaponName == "GuardMelee") then
            local co = MP_Combat.enter()
            local token = sync().guard("doing", MP_Combat.doing, u, data)
            local values = table.pack(base(u, data, ...))
            MP_Combat.done(token)
            MP_Combat.leave(co)
            return table.unpack(values, 1, values.n)
        end
        if not G.special(data)
            and (data.TargetId == u.SharedTarget or data.TargetId == u.LastGhostTarget or data.TargetId == CurrentRun.Hero.ObjectId) then
            data.TargetId = nearest(u, CurrentRun.Hero.ObjectId,data) or data.TargetId
        end
        u.SwingTarget = u.TargetSlot or (net.mySlot or 1)
        u.Swing = (u.Swing or 0) + 1
        sync().guard("guardStart", phase, u, "windup")
        local values = table.pack(base(u, data, ...))
        if available() and standard(u) then sync().guard("guardEnd", phase, u, "idle") end
        return table.unpack(values, 1, values.n)
    end)
    if type(game.MoveWithinRange)=="function" then
        hook("MoveWithinRange", function(base,u,target,data,...)
            sync().guard("lead", MP_Combat.lead, u, data)
            local values = table.pack(base(u,target,data,...))
            sync().guard("arrived", MP_Combat.arrived, u)
            return table.unpack(values,1,values.n)
        end)
    end
    MP_Combat.fireBase = game.AIFireProjectile
    if type(game.Move)=="function" then
        MP_Combat.moveBase = game.Move
        hook("Move", function(base,args,...)
            if sync().guard("walks", MP_Combat.walks, args) then return end
            return base(args,...)
        end)
    end
    hook("AIFireProjectile", function(base, u, data, ...)
        local result = sync().guard("combatShot", MP_Combat.shot, u, data, ...)
        if result == true then return end
        if type(result) == "table" then data = result end
        if authority() and available() and standard(u) and data.WeaponName == "GuardMelee" and u.SwingPhase == "windup" then
            sync().guard("guardFire", phase, u, "strike")
        end
        return base(u, data, ...)
    end)
end

local actions = {attack="Attack", special="Special", cast="Cast", omega="Omega"}
function G.action(args)
    if not net.isActive() or not CurrentRun or args.OwnerTable ~= CurrentRun.Hero then return end
    local name = args.name
    if type(name) ~= "string" then return end
    local sets = WeaponSetLookups or {}
    local kind
    if name:match("^WeaponCast") or (sets.HeroRangedWeapons or {})[name] then kind = "cast"
    elseif (sets.HeroPrimaryWeapons or {})[name] then kind = "attack"
    elseif (sets.HeroSecondaryWeapons or {})[name] then kind = "special" end
    if not kind then return end
    if args.IsEx or (IsExWeapon and IsExWeapon(name, {Combat=true}, args)) then kind = "omega" end
    G.current, G.untilTime = kind, clock() + 0.38
end
function G.activeAction()
    if G.untilTime and clock() < G.untilTime then return G.current end
end
function G.label(kind) return actions[kind] end
return G
