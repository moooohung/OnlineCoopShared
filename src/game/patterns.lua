-- Isolate the randomness of each burst, pattern or hazard loop. They can
-- yield for seconds while unrelated loot and AI routines keep running.
local P = {}
local function finite(v) return type(v)=="number" and math.abs(v)<math.huge end
local net = MP_Net
local function leader()
    return MP_Sync and MP_Sync.roomLeader and MP_Sync.roomLeader() or 1
end
local function authority()
    if MP_Sync and MP_Sync.isRoomLeader then return MP_Sync.isRoomLeader() end
    return net.isHost()
end
MP_Patterns = P
local now = (rom.socket or require("socket")).gettime
local contexts = setmetatable({}, {__mode="k"})
local function stream(seed)
    local n = seed % 2147483646 + 1
    return {Random=function(_,a,b)
        n = (n*48271)%2147483647
        local x = (n-1)/2147483646
        if not a then return x end
        if not b then a,b=1,a end
        if b<a then return a end
        return a+math.floor(x*(b-a+1))
    end}
end

-- Only a locally requested burst may consume a host count. Preserve the
-- game's active-unit limit, location checks and all unit setup on both sides.
function P.plan(from,m)
    local r=MP_Sync.room
    if from~=leader() or authority() or config.SharedCombat==false or not MP_Sync.route.runId
        or not r.key or m.rk~=r.key or type(m.k)~="number" or type(m.count)~="number"
        or m.count%1~=0 or m.count<0 or m.count>64 or m.k%1~=0 then return end
    r.plans=r.plans or {}
    if (r.planCount or 0)>=128 then return end
    if not r.plans[m.k] then r.planCount=(r.planCount or 0)+1 end
    r.plans[m.k]={count=m.count,time=now()}
end

local function burst(r,seed,u,d)
    local max=d.SpawnsPerBurstMax or d.SpawnsPerBurst
    if not max or max>64 or not d.MaxActiveSpawns then return d end
    local count
    if authority() then
        count=d.SpawnsPerBurstMin and stream(seed):Random(d.SpawnsPerBurstMin,max) or max
        for trait in pairs(d.SpawnCountDampenTraits or {}) do
            local t=HeroHasTrait(trait) and GetHeroTrait(trait)
            if t and t.DebuffValue then count=count*t.DebuffValue end
        end
        count=math.max(0,math.min(max,math.floor(count),d.MaxActiveSpawns-NumAlive({Name="Spawner"..u.ObjectId})))
        net.sendEvent({e="burstPlan",rk=r.key,k=seed,count=count})
    else
        local co,main=coroutine.running()
        local deadline=now()+0.35
        while co and not main and now()<deadline and not (r.plans and r.plans[seed]) do
            wait(0.03,"SpawnerThreadName"..u.ObjectId)
        end
        local plan=r.plans and r.plans[seed]
        if not plan then return d end
        r.plans[seed],r.planCount=nil,r.planCount-1
        if now()-plan.time>4 or plan.count>max then return d end
        count=plan.count
    end
    local copy=ShallowCopyTable(d)
    copy.SpawnsPerBurst,copy.SpawnsPerBurstMin,copy.SpawnsPerBurstMax=count,nil,nil
    copy.SpawnCountDampenTraits=nil
    return copy
end

-- Every world runs its own copy of each enemy's mind, so another one could
-- call for help there, or the same one seconds earlier. The helpers then had
-- no counterpart elsewhere. Let the host decide who calls, and when. Calls
-- that belong to a boss's stage change come from the stage itself, which is
-- shared already.
local function caller(u,d)
    local w=type(d)=="table" and d.WeaponName and WeaponDataEnemies and WeaponDataEnemies[d.WeaponName]
    if not w or not w.AIData or config.SharedCombat==false or not MP_Sync.route.runId or not net.isActive() then return false end
    if u.IsBoss then
        -- the spines around Typhon are called up in the background by his ram
        if d.WeaponName~=u.WeaponName and not d.WeaponName:find("^TyphonHeadAddSummon") then return false end
        return authority() or MP_Combat.steered(u)
    end
    -- An ordinary enemy never calls by itself in a friend's game while the host
    -- is in the same room, even if nothing was heard of it for a moment.
    if not (u.MPSpawnKey or u.CombatKey) then return false end -- (a mini-boss that stood here all along has only the latter)
    if MP_Combat.steered(u) then return true end
    local host=not authority() and MP_Sync.remote[leader()]
    return host and host.m==MP_Sync.mapName and now()-(host.t or 0)<3 or false
end
local CALLS={HandleSpawnerBurst=function(d) return d.SpawnerOptions and d.MaxActiveSpawns end,
    UnitSplit=function(d) return d.SpawnedUnit and d.SpawnCount end}

-- Typhon's arm and tail reach for "the player" by script: everyone's game
-- would send them at its own hero. They all go for one player, whom the host
-- names, as for any other attack.
local REACH={TyphonIncursion=true,TyphonHeadTailWeapon=true,TyphonHeadArmWeapon=true}
local function reach(kind,r,n,u)
    if kind~="TyphonIncursion" then
        local _,slot=MP_Combat.stageTarget(u,{})
        return function() return slot end
    end
    r.reach=r.reach or {}
    if authority() then
        local slots={net.mySlot or 1}
        for slot=1,net.MAX_PLAYERS do if slot~=(net.mySlot or 1) and MP_Guard.aimable(slot) then slots[#slots+1]=slot end end
        r.reach[n]=slots[1+MP_Sync.hashText(r.key.."|reach|"..n)%#slots]
        net.sendEvent({e="reach",rk=r.key,n=n,slot=r.reach[n]})
    end
    return function() return r.reach[n] end
end
function P.receiveReach(from,m)
    local r=MP_Sync.room
    if from~=leader() or authority() or m.rk~=r.key or type(m.n)~="number" or type(m.slot)~="number" then return end
    r.reach=r.reach or {}
    if m.n>=1 and m.n<=64 then r.reach[m.n]=m.slot end
end
-- The hero's id in the arguments of such a script becomes that player's.
local function aimed(a,...)
    local scope=contexts[coroutine.running()]
    local h=scope and scope.reach and CurrentRun.Hero
    if not h or type(a)~="table" then return a end
    local slot=scope.reach()
    local id=slot and slot~=net.mySlot and MP_Guard.candidate(slot)
    if not id then return a end
    local copy
    for _,k in ipairs({...}) do
        if a[k]==h.ObjectId then copy=copy or ShallowCopyTable(a) copy[k]=id end
    end
    return copy or a
end

local function scoped(base,kind,owner,weapon,...)
    local s = MP_Sync
    local r = s.room
    if config.SharedCombat == false or not s.route.runId or not net.isActive()
        or not r.key or not owner then return base(...) end
    local k = kind.."|"..owner.."|"..tostring(weapon)
    r.patternCalls = r.patternCalls or {}
    r.patternCalls[k] = (r.patternCalls[k] or 0)+1
    local co = coroutine.running()
    local previous = contexts[co]
    local seed=s.hashText(r.key.."|"..k.."|"..r.patternCalls[k])
    local rng=stream(seed)
    if kind=="HandleHazardSpawns" or kind=="HandleSpawnerBurst" or kind=="SpawnChronosBanners" or kind=="TyphonHeadEggAI" or kind=="UnitSplit" or kind=="LayDrop" then
        rng.burst,rng.room,rng.count=seed,r,0
        if kind=="TyphonHeadEggAI" then rng.egg=owner end
    end
    local args=table.pack(...)
    if CALLS[kind] and authority() and caller(args[1],args[2]) then
        net.sendEvent({e="summon",rk=r.key,sk=owner,w=weapon,n=r.patternCalls[k],f=kind})
    end
    if kind=="HandleSpawnerBurst" and args[2] and (args[1].IsBoss or args[2].MPSummon or caller(args[1],args[2])) then
        args[2]=burst(r,seed,args[1],args[2])
        if s.room~=r or args[1].IsDead then return end
        rng.options,rng.types=args[2].SpawnerOptions,stream(seed+73)
    elseif kind=="ChooseAvailableN_HubDoors" then
        rng.hub=true
    end
    if REACH[kind] then rng.reach=reach(kind,r,r.patternCalls[k],args[1]) end
    contexts[co] = rng
    local result = table.pack(pcall(base,table.unpack(args,1,args.n)))
    contexts[co] = previous
    if not result[1] then error(result[2],0) end
    return table.unpack(result,2,result.n)
end

-- Reconcile matched burst members without ever creating actors from network input.
-- The guest may have spawned first. Only adjust a recently created local actor.
local function match(r,k,entry)
    r.burstPairs=r.burstPairs or {}
    local other=r.burstPairs[k]
    if not other then
        if (r.burstPending or 0)>=256 then
            for key,v in pairs(r.burstPairs) do
                if now()-v.time>2 then r.burstPairs[key]=nil; r.burstPending=r.burstPending-1 end
            end
            if r.burstPending>=256 then return end
        end
        r.burstPairs[k]=entry
        r.burstPending=(r.burstPending or 0)+1
        return
    end
    if (other.id==nil)==(entry.id==nil) then return end
    r.burstPairs[k]=nil
    r.burstPending=r.burstPending-1
    local localUnit=entry.id and entry or other
    local host=entry.id and other or entry
    if host.name~=localUnit.name or now()-localUnit.time>0.5 or now()-host.time>2 then return end
    if entry.id==nil then
        local u=ActiveEnemies and ActiveEnemies[localUnit.id]
        if not u or u.IsDead or u.Name~=host.name then return end
    end
    local pos=GetLocation({Id=localUnit.id})
    if pos and pos.X and (math.abs(pos.X-host.x)>1 or math.abs(pos.Y-host.y)>1) then
        Teleport({Id=localUnit.id,OffsetX=host.x,OffsetY=host.y})
    end
end

function P.receive(from,m)
    local r=MP_Sync.room
    if from~=leader() or authority() or m.rk~=r.key or config.SharedCombat==false
        or not MP_Sync.route.runId or type(m.k)~="string" or #m.k>28 or type(m.n)~="string"
        or type(m.x)~="number" or type(m.y)~="number" or not (math.abs(m.x)<100000 and math.abs(m.y)<100000) then return end
    local call=r.calls and r.calls[tonumber(m.k:match("^(%d+)%.") or "")]
    if call then
        if P.callerOf(r,call) then P.helper(r,call,m) return end
        -- a fight around a cage starts a moment later here than at the host's
        thread(function()
            local deadline=now()+6
            while r==MP_Sync.room and now()<deadline do
                wait(0.1)
                if P.callerOf(r,call) then P.helper(r,call,m) return end
            end
        end)
        return
    end
    match(r,m.k,{name=m.n,x=m.x,y=m.y,time=now()})
    if type(m.egg)=="string" and #m.egg<=120 and r.burstPairs[m.k] then P.hatched(r,m) end
end

-- One of Typhon's eggs, broken by a friend in the very moment it hatched. What
-- counts is whether the host's hatched: a brute the others fought was missing for
-- whoever broke it.
function P.hatched(r,m)
    local data=EnemyData[m.egg:match("^(TyphonHeadEgg%w*):") or ""] or r.byKey[m.egg] or r.combatUnits and r.combatUnits[m.egg]
    local listed=false
    for _,n in pairs(data and data.DefaultAIData and data.DefaultAIData.SpawnOptions or {}) do listed=listed or n==m.n end
    if not listed or not EnemyData[m.n] then return end
    local key,start="summon."..m.k,now()
    thread(function()
        while now()-start<4 do
            wait(0.1)
            local pair=r.burstPairs[m.k]
            if r~=MP_Sync.room or not pair or pair.id then return end
            local egg=r.byKey[m.egg] or r.combatUnits and r.combatUnits[m.egg]
            if now()-start>0.5 and (not egg or egg.IsDead) then break end
        end
        local enc=CurrentRun.CurrentRoom and CurrentRun.CurrentRoom.Encounter
        if r.byKey[key] or r.done[key] or enc and enc.Completed then return end
        r.burstPairs[m.k]=nil r.burstPending=r.burstPending-1
        local e=DeepCopyTable(EnemyData[m.n])
        e.StartAggroed,e.MPSpawnKey=true,key
        local spot=SpawnObstacle({Name="InvisibleTarget",LocationX=m.x,LocationY=m.y,Group="Scripting"})
        e.ObjectId=SpawnUnit({Name=m.n,Group="Standing",DestinationId=spot})
        Destroy({Id=spot})
        if e.ObjectId and e.ObjectId>0 then thread(SetupUnit,e,CurrentRun,{SkipPresentation=true}) end
    end)
end
-- The other way round: it hatched here, but the host's was broken first.
function P.unhatched(r,k,entry)
    if r.burstPairs[k]~=entry then return end
    thread(function()
        local start=now()
        while now()-start<2 do wait(0.1) end
        local u=ActiveEnemies[entry.id]
        if r~=MP_Sync.room or r.burstPairs[k]~=entry or not u or u.IsDead or not MP_Sync.hostInRoom() then return end
        r.burstPairs[k]=nil r.burstPending=r.burstPending-1
        MP_Sync.vanish(u)
    end)
end

-- The band's cover rises and sinks by the clock, which started when each game
-- was through with the introduction. The host's clock counts.
function P.clock(kind,args)
    local r=MP_Sync.room
    local every=type(args)=="table" and tonumber(args.CoverChangeInterval)
    if not every or not r.key or not MP_Sync.route.runId or not net.isActive() then return end
    r.clocks=r.clocks or {}
    if authority() then r.clocks[kind]={every=every} net.sendEvent({e="clock",rk=r.key,k=kind}) return end
    local c=r.clocks[kind] or {}
    r.clocks[kind]=c
    c.mine,c.every=now(),every
    thread(function() wait(0.05) P.setClock(kind) end)
end
function P.setClock(kind)
    local c=MP_Sync.room.clocks and MP_Sync.room.clocks[kind]
    if not c or not c.host or not c.mine or c.set or not SetThreadWait or now()-c.mine>c.every then return end
    c.set=true
    SetThreadWait(kind,math.max(0.01,c.every-(now()-c.host)))
end
-- Hits slow a player's game down for a moment, so the clocks part again: after a
-- minute and a half the cover rose 1.4 seconds later for a friend.
local function left(kind)
    for _,t in ipairs(_threads or {}) do
        if t.tag==kind and type(t.resumeTime)=="number" and not t.unmodifiedTime then return t.resumeTime-(_worldTime or 0) end
    end
end
-- Polyphemus' boulders fall on Ephyra after a while, counted from when each
-- game had its first enemies up: 0.8 seconds later for a friend. The time until
-- the next one counts from the host's.
function P.boulders(every)
    local r=MP_Sync.room
    if config.SharedCombat==false or not r.key or not MP_Sync.route.runId or not net.isActive() or type(every)~="number" then return every end
    r.boulders=(r.boulders or 0)+1
    if authority() then net.sendEvent({e="clock",rk=r.key,k="boulder",n=r.boulders}) return every end
    local host=r.boulderAt and r.boulderAt[r.boulders]
    return host and math.max(0.05,every-(now()-host)) or every
end
local paceAt=0
function P.pace()
    local r=MP_Sync.room
    local c=r.clocks and r.clocks.ScyllaCoverManager
    if not c or not authority() or not net.isActive() or not MP_Sync.route.runId or now()<paceAt then return end
    paceAt=now()+1
    local l=left("ScyllaCoverManager")
    if l and l>0.5 then net.sendEvent({e="clock",rk=r.key,k="ScyllaCoverManager",left=l}) end
end
local function hold(kind,mine,l,every)
    local d=l-mine
    if d>every/2 then l=0.01 -- the host's has just moved on
    elseif d<-every/2 then l=l+every -- this one moved on too early
    elseif math.abs(d)<0.05 then return end
    SetThreadWait(kind,l)
end
function P.keepClock(kind,l)
    local c=MP_Sync.room.clocks and MP_Sync.room.clocks[kind]
    local mine=left(kind)
    if not c or not c.every or not mine or type(l)~="number" or l~=l or l<0 or l>c.every+1 or not SetThreadWait then return end
    hold(kind,mine,l,c.every)
end
-- Some enemies loose a shot by the clock, whatever else they do (Typhon's
-- swarmers every ten seconds). That clock starts when each game is through with
-- the way in, so a friend's ran a second late for the whole fight.
local function beats(u)
    if type(u)~="table" or u.IsBoss or u.IsDead or u.IsAlly or u.Charmed or not u.ObjectId or type(u.DumbFireWeapons)~="table" then return end
    for _,name in pairs(u.DumbFireWeapons) do
        local w=WeaponDataEnemies and WeaponDataEnemies[name]
        local every=w and w.AIData and tonumber(w.AIData.DumbFireInterval)
        if every and every>=5 and every<=30 then return every end
    end
end
local beatAt=0
function P.beat()
    local r=MP_Sync.room
    if not authority() or not net.isActive() or not MP_Sync.route.runId or not r.key or now()<beatAt then return end
    beatAt=now()+1
    local list,n
    for _,u in ipairs(r.units or {}) do
        local k=(n or 0)<20 and beats(u) and (u.MPSpawnKey or u.CombatKey)
        local l=k and left("DumbFireThreadName"..u.ObjectId)
        if l and l>0.5 then
            list=list or {} n=(n or 0)+1
            list[n]=string.format("%s=%.2f",k,l)
        end
    end
    if list then net.sendEvent({e="clock",rk=r.key,k="beat",list=table.concat(list,";")}) end
end
local function keepBeat(r,list)
    if type(list)~="string" or #list>4000 or not SetThreadWait then return end
    for k,l in list:gmatch("([^;=]+)=([%d%.]+)") do
        local u=r.byKey[k] or r.combatUnits and r.combatUnits[k]
        local every=u and beats(u)
        local kind=every and "DumbFireThreadName"..u.ObjectId
        local mine=kind and left(kind)
        l=tonumber(l)
        if mine and l and l<=every+1 then hold(kind,mine,l,every) end
    end
end
function P.receiveClock(from,m)
    local r=MP_Sync.room
    if from==leader() and not authority() and m.rk==r.key and m.k=="beat" then return keepBeat(r,m.list) end
    if from==leader() and not authority() and m.rk==r.key and m.k=="boulder" and type(m.n)=="number" then
        r.boulderAt=r.boulderAt or {}
        r.boulderAt[m.n]=now()
        return
    end
    if from~=leader() or authority() or m.rk~=r.key or m.k~="ScyllaCoverManager" then return end
    if m.left then P.keepClock(m.k,m.left) return end
    r.clocks=r.clocks or {}
    r.clocks[m.k]=r.clocks[m.k] or {}
    r.clocks[m.k].host=now()
    P.setClock(m.k)
end

-- Athena comes down beside "the player": each game took its own, and she stood
-- somewhere else on every screen. She lands where the host's does.
function P.landing(base,room,unit,...)
    local r=MP_Sync.room
    if type(unit)~="table" or unit.Name~="NPC_Athena_01" or not r.key or not MP_Sync.route.runId or not net.isActive() then return base(room,unit,...) end
    if authority() then
        local id=base(room,unit,...)
        if id then net.sendEvent({e="landing",rk=r.key,id=id}) end
        return id
    end
    local co,main=coroutine.running()
    local deadline=now()+1
    while co and not main and not r.landing and now()<deadline and MP_Sync.hostInRoom() do wait(0.03) end
    if r.landing and IdExists({Id=r.landing}) then return r.landing end
    return base(room,unit,...)
end
function P.receiveLanding(from,m)
    local r=MP_Sync.room
    if from==leader() and not authority() and m.rk==r.key and type(m.id)=="number" and m.id<1000000 then r.landing=m.id end
end

-- Typhon's tail comes down a second time once it has caught up with its target,
-- up to 0.7 seconds later for a friend. It strikes when the host's does.
function P.tail(args)
    local r=MP_Sync.room
    if type(args)~="table" or args.Notify~="TailAttack" or not r.key or not MP_Sync.route.runId or not net.isActive() or config.SharedCombat==false then return args end
    local u=ActiveEnemies[args.Id]
    if not u then return args end
    if authority() then u.MPTail=true return args end
    if not MP_Sync.hostInRoom() then return args end
    args=ShallowCopyTable(args)
    if r.tailAt and now()-r.tailAt.t<2.5 then
        P.tailHere(u,r.tailAt)
        args.Timeout=0.01
    else
        u.MPTail,r.tail=true,u
        args.Distance,args.Timeout=1,(args.Timeout or 2)+0.6
    end
    r.tailAt=nil
    return args
end
function P.tailHere(u,m)
    local p=GetLocation({Id=u.ObjectId})
    if p and p.X and (p.X-m.x)^2+(p.Y-m.y)^2>60^2 then Teleport({Id=u.ObjectId,OffsetX=m.x,OffsetY=m.y}) end
end
function P.tailStrikes(u,name)
    if type(u)~="table" or not u.MPTail or name~="Enemy_TyphonTail_ImpalePreFire" then return end
    u.MPTail=nil
    local p=authority() and GetLocation({Id=u.ObjectId})
    if p and p.X then net.sendEvent({e="tail",rk=MP_Sync.room.key,x=p.X,y=p.Y}) end
end
function P.receiveTail(from,m)
    local r=MP_Sync.room
    if from~=leader() or authority() or m.rk~=r.key or type(m.x)~="number" or type(m.y)~="number" or not (math.abs(m.x)<100000 and math.abs(m.y)<100000) then return end
    local u=r.tail
    if u and u.MPTail and ActiveEnemies[u.ObjectId]==u then
        P.tailHere(u,m)
        if notifyExistingWaiters then notifyExistingWaiters("TailAttack") end
        r.tail=nil
    else r.tailAt={x=m.x,y=m.y,t=now()} end
end

function P.callerOf(r,call)
    call.u=call.u or r.byKey[call.k] or (r.combatUnits and r.combatUnits[call.k])
    return call.u
end

function P.summon(from,m)
    local r=MP_Sync.room
    if from~=leader() or authority() or m.rk~=r.key or type(m.sk)~="string" or type(m.w)~="string"
        or type(m.n)~="number" or m.n%1~=0 or m.n<1 or m.n>10000 or not CALLS[m.f] then return end
    local u=r.byKey[m.sk] or (r.combatUnits and r.combatUnits[m.sk])
    local w=WeaponDataEnemies and WeaponDataEnemies[m.w]
    if (u and (u.MPSpawnKey or u.CombatKey)~=m.sk) or not w or not w.AIData or #m.sk>120 or #m.w>80 then return end
    if not u and m.f~="HandleSpawnerBurst" then return end
    local k=m.f.."|"..m.sk.."|"..m.w
    if not (u and u.IsBoss) and m.f=="HandleSpawnerBurst" then
        -- each helper is announced when the host has it (P.receive)
        r.patternCalls=r.patternCalls or {}
        if m.n<=(r.patternCalls[k] or 0) or (u and (u.IsAlly or u.Charmed)) then return end
        r.patternCalls[k]=m.n
        r.calls=r.calls or {}
        r.calls[MP_Sync.hashText(r.key.."|"..k.."|"..m.n)]={u=u,k=m.sk,w=m.w}
        return
    end
    thread(function()
        -- a boss still busy with its stage change here
        local deadline=now()+3
        while u.IsBoss and not MP_Combat.steered(u) and now()<deadline do wait(0.1) end
        if r~=MP_Sync.room or u.IsDead or ActiveEnemies[u.ObjectId]~=u or u.IsAlly or u.Charmed then return end
        local d=GetWeaponAIData(u,m.w)
        r.patternCalls=r.patternCalls or {}
        if not CALLS[m.f](d) or m.n<=(r.patternCalls[k] or 0) then return end
        r.patternCalls[k]=m.n-1
        d.MPSummon=true
        game[m.f](u,d)
    end)
end

-- One helper an ordinary enemy called at the host's: the same one here, set up
-- the way HandleSpawnerBurst does it (EnemyAILogic.lua:4797). The caller may
-- have died here a moment earlier.
function P.helper(r,call,m)
    local key="summon."..m.k
    local u,d=call.u,GetWeaponAIData(call.u,call.w)
    local listed=false
    for _,n in pairs(d.SpawnerOptions or {}) do listed=listed or n==m.n end
    if not listed or not EnemyData[m.n] or r.byKey[key] or r.done[key] then return end
    local e=DeepCopyTable(EnemyData[m.n])
    if ClearLootDrops then ClearLootDrops(e) end
    e.SkipChallengeKillCounts,e.SkipActiveCount=true,true
    if d.SpawnOverrides then OverwriteTableKeys(e,d.SpawnOverrides) end
    if d.SpawnDefaultAIDataOverrides and e.DefaultAIData then OverwriteTableKeys(e.DefaultAIData,d.SpawnDefaultAIDataOverrides) end
    if d.SpawnAggroed then e.StartAggroed=true end
    if d.SpawnsSkipActivatePresentation then e.UseActivatePresentation=false end
    e.MPSpawnKey=key
    local spot=SpawnObstacle({Name="InvisibleTarget",LocationX=m.x,LocationY=m.y,Group="Scripting"})
    e.ObjectId=SpawnUnit({Name=m.n,Group="Standing",DestinationId=spot})
    Destroy({Id=spot})
    if not e.ObjectId or e.ObjectId<=0 then return end
    if type(u.Encounter)=="table" and type(u.Encounter.ActiveSpawns)=="table" then
        u.Encounter.ActiveSpawns[e.ObjectId]=true
        e.Encounter=u.Encounter
    end
    if d.SpawnedAggroTetherDistance and not u.IsDead then
        e.AggroTetherId,e.AggroTetherDistance=u.ObjectId,d.SpawnedAggroTetherDistance
    end
    if d.SpawnFx then CreateAnimation({DestinationId=e.ObjectId,Name=d.SpawnFx}) end
    thread(SetupUnit,e,CurrentRun)
    AddToGroup({Id=e.ObjectId,Name="Spawner"..u.ObjectId})
end

local function placed(scope,a,id)
    if not id or not a or not a.Name or scope.room~=MP_Sync.room or not net.isActive() then return end
    scope.count=scope.count+1
    local k=scope.burst.."."..scope.count
    local r=scope.room
    r.summonKeys=r.summonKeys or {}
    r.summonKeys[id]={name=a.Name,key="summon."..k}
    if authority() then
        local p=GetLocation({Id=id})
        if p and p.X then net.sendEvent({e="burst",rk=scope.room.key,k=k,n=a.Name,x=p.X,y=p.Y,egg=scope.egg}) end
    else
        local entry={id=id,name=a.Name,time=now()}
        match(scope.room,k,entry)
        if scope.egg then P.unhatched(r,k,entry) end
    end
end

-- Prometheus rolls the next memory lane outside SelectWeapon. Selection
-- must agree before the game draws the warning and starts the fused shot.
-- Typhon also chooses summons directly in BossStageTransition, and Cerberus
-- the wave that fights for him while he hides. Chronos picks the pair of
-- elites that comes when he shields himself at a quarter of his health. What
-- Typhon reaches in with is listed in an order that differs between games.
local function scriptedChoice(a)
    local r=MP_Sync.room
    if type(a)~="table" or type(a[1])~="string" or (not a[1]:match("^PrometheusMemory_P%d_") and not a[1]:match("^TyphonHeadCastSummon")
        and not a[1]:match("^Cerberus%a*Spawns%d") and not a[1]:match("^Chronos%a*EliteSpawn%d") and not a[1]:match("^TyphonIncursion%u"))
        or #a<2 or config.SharedCombat==false or not r.key or not MP_Sync.route.runId or not net.isActive() then return end
    local prefix=a[1]:match("^PrometheusMemory_P%d_") or a[1]:match("^Cerberus%a*Spawns") or a[1]:match("^Chronos%a*EliteSpawn") or a[1]:match("^TyphonIncursion") or "TyphonHeadCastSummon"
    local choices={}
    for i,v in ipairs(a) do
        if type(v)~="string" or v:sub(1,#prefix)~=prefix then return end
        choices[i]=v
    end
    table.sort(choices)
    local key=table.concat(choices,"|")
    r.memoryChoices=r.memoryChoices or {}
    local n=(r.memoryChoices[key] or 0)+1
    r.memoryChoices[key]=n
    local index=1+MP_Sync.hashText(r.key.."|"..n.."|"..key)%#choices
    return choices[index]
end

-- Some bosses run a second chain of attacks beside their own weapons: Chronos'
-- arena (closing ring, cross rifts, clock arms) and hard Cerberus' circles.
-- Every world plays that chain natively from one seed. Follow the game's own
-- links so difficulty variants are covered.
local roots={
    Chronos={"ChronosRadialIn","ChronosPassiveNumberSequence"},
    InfestedCerberus={"InfestedCerberusCirclesP1_EM","InfestedCerberusCirclesP2_EM"},
}
local chains={}
local function chain(boss)
    if chains[boss] or not roots[boss] then return chains[boss] end
    local out={}
    chains[boss]=out
    local function add(n)
        local w=WeaponDataEnemies and WeaponDataEnemies[n]
        if out[n] or not w or not w.AIData then return end
        out[n]=true
        local layers={w.AIData}
        if type(w.AIData.ConditionalData)=="table" then
            for _,option in pairs(w.AIData.ConditionalData) do
                if type(option)=="table" and type(option.Data)=="table" then layers[#layers+1]=option.Data end
            end
        end
        for _,ai in ipairs(layers) do
            for _,list in ipairs({"ChainedWeaponOptions","DumbFireWeapons"}) do
                local value=ai[list]
                if type(value)=="table" then for _,child in pairs(value) do add(child) end end
            end
            if type(ai.ChainedWeapon)=="string" then add(ai.ChainedWeapon) end
        end
    end
    for _,n in ipairs(roots[boss]) do add(n) end
    return out
end
function P.arena(name) return chain("Chronos")[name]==true end
function P.background(u,name)
    local c=u and chain(u.Name)
    if not c or not c[name] then return false end
    -- On normal, Cerberus' circles are among his own attacks. Those are shared as usual.
    return u.Name=="Chronos" or (IsBossDifficultyShrineUpgradeActive and IsBossDifficultyShrineUpgradeActive()) or false
end

-- A boss' next attack hangs on much that differs a little between games: whom
-- she sees, how far off she stands, whether her weapon jams. One roll that fell
-- differently, and a friend's Eris did other things than the host's, up to ten
-- seconds behind: she took off a second time while she was shooting. A boss now
-- does what the host's did, in that order, and never starts anything before it.
-- One that is still busy when the host's has moved on is hurried through the rest
-- of its attack (P.hurry), so that no step of it is left out.
local picking=false
local function picks(u)
    return u.IsBoss and u.CombatKey and config.HostAttacks~=false and config.SharedCombat~=false
        and MP_Sync.route.runId and net.isActive() and u.MPReg==MP_Sync.room.key
end
function P.receivePick(from,m)
    local r=MP_Sync.room
    if from~=leader() or authority() or m.rk~=r.key or type(m.k)~="string" or type(m.i)~="number" or type(m.w)~="string"
        or not (WeaponData and WeaponData[m.w]) then return end
    r.picks=r.picks or {}
    local q=r.picks[m.k] or {}
    r.picks[m.k]=q
    m.at=now()
    q[#q+1]=m
    if #q>24 then table.remove(q,1) end
end
-- The host's next order that counts in this stage. Those of an earlier stage are
-- done with as soon as there is one of this stage: a friend's Prometheus waited
-- for them, and most of his fire paths never showed.
local function due(u,r)
    local q=r.picks and r.picks[u.CombatKey]
    if not q then return end
    local first
    for i,m in ipairs(q) do if MP_Combat.sameStage(u,m) then first=i break end end
    if not first then return end
    for _=2,first do table.remove(q,1) end
    return q[1],q
end
-- What friends' games fire by themselves, in the same time as the host's: not to be cut short.
local function keepsTime(name)
    return type(name)~="string" or name:find("Memory",1,true)~=nil or name=="TyphonHeadGust"
end
-- The net below it all: whatever kept this copy in a stage that the host's boss
-- left three seconds ago (untouchable at the wrong moment, a word that got lost),
-- it goes on now. Without this two fights went on apart until one of them was won.
function P.behind(u)
    local pose,host=u.CombatPose,u.MPHostAt
    if host and host.ph==u.CurrentPhase and now()-host.t<5 then pose=host end
    local ahead=pose and finite(pose.ai) and finite(u.AIStageActive) and pose.ai>u.AIStageActive
        and (u.AIEndHealthThreshold or 0)>0 and not u.AIEndGroupHealthThreshold and u.ActivationFinished and config.ShareBossPhases~=false
    if not ahead then u.MPBehind=nil return end
    u.MPBehind=u.MPBehind or now()
    if now()-u.MPBehind<3 then return end
    u.MPBehind=now()
    MP_Sync.logLine(("%s was left behind in stage %s, the host's is in %s"):format(u.Name,tostring(u.AIStageActive),tostring(pose.ai)))
    local flags={}
    for f in pairs(u.InvulnerableFlags or {}) do flags[#flags+1]=f end
    for _,f in ipairs(flags) do SetUnitVulnerable(u,f) end
    u.SharedThreshold,u.PendingThreshold=nil,nil
    MP_Sync.applyPhase({rk=MP_Sync.room.key,n=u.Name,th=u.AIEndHealthThreshold,ai=u.AIStageActive,stage=u.CurrentPhase})
end
function P.hurry()
    local r=MP_Sync.room
    if authority() then return end
    for _,u in ipairs(r.units or {}) do
        if u.IsBoss and u.CombatKey and not u.IsDead and not u.InTransition and MP_Combat.steered(u) then P.behind(u) end
    end
    if not r.picks then return end
    for _,u in ipairs(r.units or {}) do
        if u.IsBoss and picks(u) and not u.IsDead and not u.InTransition and not u.MPWaits and u.AIThreadName and MP_Combat.steered(u) then
            local m=due(u,r)
            if m and now()-m.at>0.2 and not keepsTime(u.WeaponName) then
                if SetThreadWait then SetThreadWait(u.AIThreadName,0.01) end
                if notifyExistingWaiters and u.AINotifyName then notifyExistingWaiters(u.AINotifyName) end
            end
        end
    end
end
-- An attack out of a series can bring its own changes along (EnemyAILogic.lua:1277).
local function step(combo,index)
    local w=type(combo)=="string" and WeaponData[combo]
    local s=w and type(w.WeaponCombo)=="table" and w.WeaponCombo[index]
    return type(s)=="table" and s or nil
end
local function pick(u,own,series)
    if not picks(u) then return own end
    local r=MP_Sync.room
    if authority() then
        u.Picked=(u.Picked or 0)+1
        local c=u.WeaponComboData and (u.ActiveWeaponCombo or series or u.WeaponHistory and u.WeaponHistory[#u.WeaponHistory]) or nil
        net.sendEvent({e="nextAttack",rk=r.key,k=u.CombatKey,i=u.Picked,w=own,stage=u.CurrentPhase,ai=u.AIStageActive,th=u.AIEndHealthThreshold,
            c=c,ci=c and u.ActiveWeaponComboIndex or nil,ac=u.ActiveWeaponCombo,ai2=u.ActiveWeaponCombo and u.ActiveWeaponComboIndex or nil})
        return own
    end
    local co,main=coroutine.running()
    local begun,deadline=now(),now()+6
    -- Just through with a stage change here, while the host's is about to be: he
    -- hasn't been heard for a moment. Chronos swung once more for a friend then.
    local function soon()
        return now()-begun<1.5 and not u.InTransition and u.MPReg==r.key and MP_Sync.hostInRoom() and config.SharedCombat~=false
            and finite(u.CombatHostAt) and now()-u.CombatHostAt<30 and not u.MPKillSent and not u.MPRemoteKill and not u.Charmed
    end
    u.MPWaits=nil
    while true do
        local m,q=due(u,r)
        local did=u.MPOwn
        if m and did then
            -- it went ahead by itself a moment ago (a stage had just begun): the order for that very attack is carried out already
            u.MPOwn=nil
            if did.w==m.w and did.stage==m.stage and did.ai==m.ai and m.at-did.at<2.5 then table.remove(q,1) m=due(u,r) end
        end
        if m then
            table.remove(q,1)
            u.MPWaits=nil
            u.ChainedWeapon=nil
            u.ActiveWeaponCombo=type(m.ac)=="string" and WeaponData[m.ac] and WeaponData[m.ac].WeaponCombo and m.ac or nil
            if u.ActiveWeaponCombo then u.ActiveWeaponComboIndex=m.ai2 or 0 end
            local s=step(m.c,m.ci)
            u.WeaponComboData=s and DeepCopyTable(s) or nil
            if s then u.WeaponComboData.WeaponName=m.w end
            u.WeaponName=m.w
            if m.w~="PrometheusDashForsight" and u.InvulnerableFlags and u.InvulnerableFlags.PrometheusForesight then SetUnitVulnerable(u,"PrometheusForesight") end
            return m.w
        end
        if not co or main or now()>deadline or r~=MP_Sync.room or u.IsDead or not MP_Combat.steered(u) and not soon()
            or ReachedAIStageEnd and ReachedAIStageEnd(u) then
            u.MPWaits=nil
            u.MPOwn={w=own,at=now(),stage=u.CurrentPhase,ai=u.AIStageActive}
            return own
        end
        u.MPWaits=true
        wait(0.03,u.AIThreadName)
    end
end

-- What startles a boss into breaking off: an Omega Move he sees coming
-- (Prometheus dodges), or a lot of damage at once. A friend's copy did it by itself,
-- while its attacks are the host's: Prometheus stayed untouchable there, because the
-- dodge that ends it never came, and the fights went apart. The host's boss
-- decides, and now also dodges what a friend does.
local function prometheus()
    local r=MP_Sync.room
    for _,u in ipairs(r.units or {}) do
        if u.Name=="Prometheus" and u.IsBoss and not u.IsDead then return u end
    end
end
function P.omega()
    if authority() or not net.isActive() or not MP_Sync.route.runId then return end
    local u=prometheus()
    if u and MP_Combat.steered(u) then net.sendEvent({e="startle",rk=MP_Sync.room.key,k=u.CombatKey}) end
end
function P.breaker(base,u,args,context,...)
    if authority() or type(u)~="table" or not u.IsBoss or type(args)~="table" or not MP_Combat.steered(u) then return base(u,args,context,...) end
    CheckDamageInWindow(u,MergeTables(args,{TriggerOnly=true}),context)
    local need=args.Requirements or {}
    if need.HasEffect and not (u.ActiveEffects or {})[need.HasEffect] or need.HasEffectFalse and (u.ActiveEffects or {})[need.HasEffectFalse] then return false end
    if not CheckDamageInWindow(u,MergeTables(args,{NoTrigger=true}),context) or now()-(u.MPStartled or 0)<1 then return end
    u.MPStartled=now()
    net.sendEvent({e="startle",rk=MP_Sync.room.key,k=u.CombatKey,w=args.ForcedWeaponInterrupt,cd=args.ComboBreakerCooldown,max=args.MaxComboBreakers})
end
function P.receiveStartle(from,m)
    local r=MP_Sync.room
    local u=authority() and m.rk==r.key and r.combatUnits and r.combatUnits[m.k]
    if not u or not u.IsBoss or u.IsDead or u.InTransition or ActiveEnemies[u.ObjectId]~=u then return end
    if not m.w then
        if u.Name=="Prometheus" and notifyExistingWaiters then notifyExistingWaiters("ChargeManaWeaponFire") end
        return
    end
    if type(m.w)~="string" or not WeaponData[m.w] or u.ForcedWeaponInterrupt~=nil then return end
    local busy=u.WeaponName and WeaponData[u.WeaponName]
    if busy and busy.BlockInterrupt or type(m.max)=="number" and (u.ComboBreakersUsed or 0)>=m.max
        or type(m.cd)=="number" and not CheckCooldown(u.ObjectId.."ComboBreaker",m.cd) then return end
    u.ForcedWeaponInterrupt=m.w
    u.ComboBreakersUsed=(u.ComboBreakersUsed or 0)+1
    SetThreadWait(u.AIThreadName,0.01)
end

local ROLLS={OlympusEagleSpawn=true,TyphonIncursion=true,FloodManager=true,PolyphemusBoulderManager=true,
    ShadeMercManager=true,ShipsEndOilFires=true,ActivatePrePlaced=true}
function P.install(hook)
    local function wrap(name,fn)
        if type(game[name])=="function" then hook(name,fn) end
    end
    -- Prometheus jumps out of the arena for his fire trails and back onto a
    -- random spot. Each game rolled its own, while the host's place for him kept
    -- pulling him away from it: he hung in the air until the jump ran out of
    -- time, five seconds later (PresentationBiomeP.lua:610-727). Everyone gets
    -- the same spot, and nothing moves him while he jumps.
    for _,name in ipairs({"PrometheusMemoryIntroPresentation","PrometheusMemoryOutroPresentation"}) do
        wrap(name,function(base,u,data,run,args,...)
            local r=MP_Sync.room
            if type(u)~="table" or config.SharedCombat==false or not r.key or not MP_Sync.route.runId or not net.isActive() then
                return base(u,data,run,args,...)
            end
            local spots=type(args)=="table" and args.LandingIds
            if type(spots)=="table" and #spots>1 then
                args=ShallowCopyTable(args)
                local wave=CurrentRun.CurrentRoom.PrometheusFireWaves or 0
                args.LandingIds={spots[1+MP_Sync.hashText(r.key.."|landing|"..wave)%#spots]}
            end
            u.MPScripted=now()+8
            -- it waits, so no pcall; the time above ends it if this is cut short
            base(u,data,run,args,...)
            u.MPScripted=nil
        end)
    end
    wrap("notifyExistingWaiters",function(base,name,...)
        if name=="ChargeManaWeaponFire" then MP_Sync.guard("omega",P.omega) end
        return base(name,...)
    end)
    wrap("CheckComboBreakerDamageInWindow",P.breaker)
    wrap("SpawnUnit",function(base,a,...)
        local scope=contexts[coroutine.running()]
        if scope and scope.reach then a=aimed(a,"DestinationId") end
        if not scope or not scope.burst then return base(a,...) end
        local id=base(a,...)
        MP_Sync.guard("spawnPosition",placed,scope,a,id)
        return id
    end)
    for name,keys in pairs({GetClosest={"Id"},GetAngleBetween={"DestinationId"},CreateProjectileFromUnit={"DestinationId"},
        Move={"DestinationId"},NotifyWithinDistance={"DestinationId"}}) do
        wrap(name,function(base,a,...)
            if name=="NotifyWithinDistance" then a=P.tail(a) end
            return base(aimed(a,table.unpack(keys)),...)
        end)
    end
    wrap("CoinFlip",function(base,rng,...)
        return base(rng or contexts[coroutine.running()],...)
    end)
    wrap("GetAllKeys",function(base,t,...)
        local keys=base(t,...)
        local scope=contexts[coroutine.running()]
        if scope and scope.hub and keys and RoomData.N_Hub.PredeterminedDoorRooms==t then table.sort(keys) end
        return keys
    end)
    for _,name in ipairs({"RandomInt","RandomFloat"}) do
        wrap(name,function(base,a,b,rng,...)
            if P.boulder and name=="RandomFloat" and P.boulder==coroutine.running() then
                local every=base(a,b,rng or contexts[coroutine.running()],...)
                return MP_Sync.guard("boulders",P.boulders,every) or every
            end
            return base(a,b,rng or contexts[coroutine.running()],...)
        end)
    end
    for _,name in ipairs({"GetRandomValue","GetRandomArrayValue","RemoveRandomValue","RemoveRandomKey","GetRandomKey","RandomChance","RandomNumber"}) do
        wrap(name,function(base,a,rng,...)
            local scope=contexts[coroutine.running()]
            if (name=="GetRandomValue" or name=="GetRandomArrayValue") and not rng then
                local choice=scriptedChoice(a)
                if choice then return choice end
            end
            if scope and scope.types and a==scope.options and name=="GetRandomValue" then scope=scope.types end
            return base(a,rng or scope,...)
        end)
    end
    for _,kind in ipairs({"ChooseAvailableN_HubDoors","SpawnSoulPylon","HandleHazardSpawns","HandleTrapChain","RandomizeChronosClockface","ScyllaCoverManager","RespawningCoverManager",
        "PolyphemusBoulderManager","TyphonEyeEggFuser","TyphonIncursion","FloodManager","ApplyScyllaFightSpotlight"}) do
        wrap(kind,function(base,source,...)
            local room=CurrentRun and CurrentRun.CurrentRoom
            local data=kind=="HandleHazardSpawns" and source.HazardData or source
            if kind=="ScyllaCoverManager" then MP_Sync.guard("coverClock",P.clock,kind,(...)) end
            if kind=="PolyphemusBoulderManager" then P.boulder=coroutine.running() end
            return scoped(base,kind,room and room.Name,data and (data.ObstacleName or data.Name),source,...)
        end)
    end
    -- Waves a boss starts (Hecate's and Cerberus' helpers) are no room encounter,
    -- so they had no shared key: each world placed its own, and hits on them
    -- were matched by kind alone.
    wrap("StartEncounter",function(base,run,current,enc,...)
        MP_Sync.guard("bossWave",function()
            local r=MP_Sync.room
            if type(enc)~="table" or enc.MPHost or not current or enc==current.Encounter or config.SharedCombat==false
                or not r.key or not MP_Sync.route.runId or not net.isActive() then return end
            for _,u in pairs(ActiveEnemies or {}) do
                if u.SpawnedEncounter==enc and u.IsBoss and u.MPReg==r.key and u.CombatKey then
                    r.bossWaves=r.bossWaves or {}
                    local k=u.CombatKey.."|"..tostring(enc.Name)
                    local n=(r.bossWaves[k] or 0)+1
                    r.bossWaves[k]=n
                    enc.MPHost={key=r.key.."|"..k.."|"..n,prefix="boss"..n.."/"}
                    return
                end
            end
        end)
        return base(run,current,enc,...)
    end)
    -- Some rooms roll dice for an event everyone should see: the eagle of
    -- Olympus, Typhon reaching in, a flood. One roll for the whole party.
    wrap("RunEventsGeneric",function(base,events,source,context,...)
        local r=MP_Sync.room
        if type(events)~="table" or (events.Threaded and not (context and context.AlreadyThreaded)) or config.SharedCombat==false
            or not r.key or not MP_Sync.route.runId or not net.isActive() then return base(events,source,context,...) end
        local any=false
        for _,e in ipairs(events) do any=any or (type(e)=="table" and ROLLS[e.FunctionName] and e.GameStateRequirements~=nil) end
        if not any then return base(events,source,context,...) end
        local copy=ShallowCopyTable(events)
        for i=#copy,1,-1 do copy[i]=nil end
        for _,e in ipairs(events) do
            if type(e)=="table" and ROLLS[e.FunctionName] and e.GameStateRequirements~=nil then
                r.rolls=r.rolls or {}
                local n=(r.rolls[e.FunctionName] or 0)+1
                r.rolls[e.FunctionName]=n
                local co=coroutine.running()
                local previous=contexts[co]
                contexts[co]=stream(MP_Sync.hashText(r.key.."|roll|"..e.FunctionName.."|"..n))
                local ok,yes=pcall(IsGameStateEligible,e,e.GameStateRequirements,context)
                contexts[co]=previous
                if not ok then error(yes,0) end
                if yes then
                    local c=ShallowCopyTable(e)
                    c.GameStateRequirements=nil
                    copy[#copy+1]=c
                elseif e.FailedFunctionName then
                    copy[#copy+1]={FunctionName=e.FailedFunctionName,Args=e.FailedFunctionArgs}
                end
            else
                copy[#copy+1]=e
            end
        end
        return base(copy,source,context,...)
    end)
    -- Between his stages Typhon spits out eggs, a scene each game plays by
    -- itself: they flew to other spots than at the host's and jumped to the
    -- right one on landing. (Every shuffle leaves the list of spots in another order.)
    wrap("GetTargetId",function(base,u,d,...)
        if type(u)~="table" or u.Name~="TyphonHead" or type(d)~="table" or not d.TargetSpawnPoints or type(d.WeaponName)~="string"
            or not d.WeaponName:find("^TyphonHeadCastSummon") or u.MPReg~=MP_Sync.room.key then return base(u,d,...) end
        if type(MapState.SpawnPoints)=="table" then pcall(table.sort,MapState.SpawnPoints) end
        local typed=CurrentRun.CurrentRoom.SpawnPoints
        if d.TargetSpawnPointsType and type(typed)=="table" and type(typed[d.TargetSpawnPointsType])=="table" then
            pcall(table.sort,typed[d.TargetSpawnPointsType])
        end
        return scoped(base,"EggSpot",u.CombatKey,d.WeaponName,u,d,...)
    end)
    -- Who stands in a room from the start is drawn by lot too: a friend had a
    -- sheep more in Polyphemus' arena.
    wrap("ActivatePrePlaced",function(base,source,args,...)
        local r=MP_Sync.room
        if type(args)~="table" or args.Types or not r.key then return base(source,args,...) end
        return scoped(base,"ActivatePrePlaced",tostring(type(source)=="table" and source.Name),
            table.concat(type(args.LegalTypes)=="table" and args.LegalTypes or type(args.Groups)=="table" and args.Groups or {},","),source,args,...)
    end)
    wrap("DumbFireAttack",function(base,u,name,...)
        if not u or u.MPReg~=MP_Sync.room.key or not ((name=="TyphonHeadGust" and u.Name=="TyphonHead")
            or P.background(u,name)) then
            return base(u,name,...)
        end
        return scoped(base,name,u.CombatKey,u.AIStageActive,u,name,...)
    end)
    for _,kind in ipairs({"UnitSplit","LayDrop","ProcessAttackSlots","HandleSpawnerBurst","SpawnChronosBanners","FireFloodTraps","SelectWeapon",
        "HecateComboBreakerSplit","HecateStageTransition1","SelectTentacleBurrowPoints","TyphonHeadEggAI",
        "TyphonHeadSummonPresentation","TyphonHeadTailWeapon","TyphonHeadArmWeapon",
        "PrometheusPostAttackForesight","TentacleCoordinatedAttack"}) do
        wrap(kind,function(base,u,d,...)
            local owner = u and u.MPReg==MP_Sync.room.key and not u.Charmed and not u.IsAlly
                and (u.MPSpawnKey or u.CombatKey)
            if not owner or (kind=="SelectWeapon" and not u.IsBoss and u.Name~="TyphonTail"
                    and u.Name~="TyphonArm" and u.Name~="TyphonEye" and u.Name~="CharybdisTentacle") then return base(u,d,...) end
            if kind=="ProcessAttackSlots" and d and d.AttackSlots and MP_Sync.route.runId
                and net.isActive() and config.SharedCombat~=false then
                d=ShallowCopyTable(d)
                d.AttackSlots=DeepCopyTable(d.AttackSlots)
                for i,slot in ipairs(d.AttackSlots) do
                    slot.AIDataOverrides=slot.AIDataOverrides or {}
                    slot.AIDataOverrides.MPSlot=i
                end
            end
            if kind=="PrometheusPostAttackForesight" and not authority() and MP_Combat.steered(u) then return end
            local key=type(d)=="table" and d.WeaponName or u.CurrentPhase
            if CALLS[kind] and type(d)=="table" and not d.MPSummon and not authority() and caller(u,d) then
                -- the host's call comes as an event
                if kind=="UnitSplit" then u.SplitIds=u.SplitIds or {} end
                return
            end
            if kind=="TyphonHeadSummonPresentation" then MP_Combat.stageTarget(u,{}) end -- tells everyone whom he goes for
            if kind=="SelectWeapon" and u.IsBoss and not picking then
                picking=true
                local series=u.ActiveWeaponCombo
                local done,own=pcall(scoped,base,kind,owner,key,u,d,...)
                picking=false
                if not done then error(own,0) end
                return pick(u,own,series)
            end
            return scoped(base,kind,owner,key,u,d,...)
        end)
    end
end
return P
