-- Two simulated people exercising the exact trade event handlers (no game assets).
local now, wire, peers = 100, {}, {}
local function copy(t)
    if type(t) ~= "table" then return t end
    local x = {} for k,v in pairs(t) do x[k] = copy(v) end return x
end
local function peer(slot, shop)
    local e = setmetatable({}, {__index = _G})
    local function loadFile(name) assert(load(files[name], "@" .. name, "t", e))() end
    e.rom = {socket={gettime=function() return now end}}
    e.config = { ShopTrade = true }
    e.CurrentRun = { Hero={Health=70,MaxHealth=100,Traits={}}, CurrentRoom={Name=shop and "F_Shop01" or "F_Combat01",ExitsUnlocked=true} }
    e.gold = 100
    e.GetResourceAmount = function() return e.gold end
    e.SpendResource = function(_,n) if e.gold < n then return false end e.gold=e.gold-n return true end
    e.AddResource = function(_,n) e.gold=e.gold+n end
    e.TraitData = {
        ZeusWeaponBoon={Name="ZeusWeaponBoon",Icon="Z",Slot="Melee",RarityLevels={Rare={}}},
        PoseidonWeaponBoon={Name="PoseidonWeaponBoon",Icon="P",Slot="Melee",RarityLevels={Common={}}},
        HermesSpeedBoon={Name="HermesSpeedBoon",Icon="H",RarityLevels={Common={}}},
        HermesOneShot={Name="HermesOneShot",Icon="H",RarityLevels={Common={}},AcquireFunctionName="GiveRandomConsumables"},
        Arcana={Name="Arcana",Icon="A",RarityLevels={Rare={}},MetaUpgrade=true},
    }
    e.IsGodTrait = function(n) return n ~= "Arcana" end
    e.IsTraitEligible = function() return true end
    e.RemoveTraitData = function(h,t)
        for i,x in ipairs(h.Traits) do if x==t then table.remove(h.Traits,i) return end end
    end
    e.AddTraitToHero = function(a)
        local t = copy(a.TraitData or e.TraitData[a.TraitName])
        t.Rarity = a.Rarity or t.Rarity
        t.StackNum = a.StackNum or t.StackNum
        table.insert(e.CurrentRun.Hero.Traits,t)
        return t
    end
    e.MP_Net = {MAX_PLAYERS=4, players={[1]={name="P1"},[2]={name="P2"}}, isActive=function() return e.connected~=false end}
    e.MP_Sync = { route={runId="run"}, remote={}, gen=1, notify=function() end, guard=function(_,f,...) return f(...) end,
        own={me=function() return slot end, runTag=function() return "run" end,inRun=function() return true end,
            settingUp=function() return false end, depth=function() return e.dp or 5 end,playerName=function(s) return "P"..s end,
            send=function(m) wire[#wire+1]={from=slot, m=copy(m)} end}}
    e.MP_Party = {standing=function() return {slot==1 and 2 or 1} end, reviving=function() return false end,
        shortName=function(n) return n end, disarm=function() end}
    e.MP_Gifts = {inShop=function() return e.shop end,events={},close=function() end}
    e.MP_Panel = {pressed=function(_,name) return e.pressed == name end,close=function() end,open=function()
        return {rect=function() end,text=function() end}
    end}
    e.ScreenWidth,e.ScreenHeight=1920,1080
    e.shop=shop
    loadFile("game/builds.lua")
    loadFile("game/trade.lua")
    return e
end
local function refresh()
    for slot,p in pairs(peers) do
        local o=slot==1 and 2 or 1
        local q=peers[o]
        p.MP_Sync.remote[o]={ir=true,fr="run",dp=q.dp or 5,sh=q.shop,hp=q.CurrentRun.Hero.Health,t=now}
        p.MP_Sync.remote[o].gd=q.gold
    end
end
local function reset(both)
    now,wire=100,{}
    peers={peer(1,true),peer(2,both==true)}
    refresh()
    return peers[1],peers[2]
end
local function pump(kind, twice, drop)
    local i=1
    while i<=#wire do
        local p=wire[i]
        if kind==nil or p.m.e==kind then
            table.remove(wire,i)
            if not drop then
                local q=peers[p.m.to]
                q.MP_Gifts.events[p.m.e](p.from,p.m)
                if twice then q.MP_Gifts.events[p.m.e](p.from,p.m) end
            end
        else i=i+1 end
    end
end
local function tick(p, dt)
    now=now+(dt or 0)
    refresh()
    p.MP_Trade.tick()
end
local function add(p,n,r,s)
    local t=copy(p.TraitData[n]); t.Rarity=r;t.StackNum=s
    table.insert(p.CurrentRun.Hero.Traits,t)
end
local function balances(a,b,g1,g2,h1,h2)
    assert(a.gold==g1 and b.gold==g2, "gold mismatch "..a.gold.."/"..b.gold)
    assert(a.CurrentRun.Hero.Health==h1 and b.CurrentRun.Hero.Health==h2,"health mismatch")
end

-- Recipient doesn't need to be in a shop. Offer and acceptance don't debit.
local a,b=reset()
assert(a.MP_Trade.propose(2,"g:20","h:10"))
pump("tradeOffer",true)
balances(a,b,100,100,70,70)
assert(b.MP_Trade.answer(true))
balances(a,b,100,100,70,70)
pump("tradeAccept",true)
balances(a,b,80,100,70,70)
pump("tradeCommit",true)
balances(a,b,80,120,70,60)
pump("tradeOutcome",true)
pump("tradeAck",true)
balances(a,b,80,120,80,60)
assert(not a.MP_Trade.propose(2,"g:1","-"))
b.shop=true
assert(not b.MP_Trade.propose(1,"g:1","-"))
a.dp,b.dp=6,6;refresh()
assert(a.MP_Trade.propose(2,"g:1","-"))

-- Before acceptance, cancellation/disconnection leaves both inventories unchanged.
a,b=reset()
assert(a.MP_Trade.propose(2,"g:25","-"))
pump("tradeOffer")
a.connected=false
tick(a,1)
assert(not a.CurrentRun.MPTrades.outgoing)
assert(not b.MP_Trade.answer(false) or true)
balances(a,b,100,100,70,70)

-- Receiver's assets become unavailable after accepting; explicit rejection refunds.
a,b=reset()
assert(a.MP_Trade.propose(2,"g:20","h:10"))
pump("tradeOffer"); assert(b.MP_Trade.answer(true)); pump("tradeAccept")
b.CurrentRun.Hero.Health=10
pump("tradeCommit",true);pump("tradeOutcome",true);pump("tradeAck",true)
balances(a,b,100,100,70,10)

-- Dropped outcome + duplicate commit (also reconnect) cannot refund/double-credit.
a,b=reset()
assert(a.MP_Trade.propose(2,"g:20","g:5"))
pump("tradeOffer"); assert(b.MP_Trade.answer(true)); pump("tradeAccept"); pump("tradeCommit")
pump("tradeOutcome",false,true)
balances(a,b,80,115,70,70)
a.connected=false
tick(a,100)
balances(a,b,80,115,70,70)
a.connected=true
tick(a,2); pump("tradeCommit",true); pump("tradeOutcome",true);pump("tradeAck",true)
balances(a,b,85,115,70,70)

-- Receiver accepted and disconnected before commit; on return explicit reject
-- returns escrow. No optimistic refund can race a delayed commit.
a,b=reset()
assert(a.MP_Trade.propose(2,"g:20","-"))
pump("tradeOffer");assert(b.MP_Trade.answer(true));pump("tradeAccept")
pump("tradeCommit",false,true)
b.connected=false; tick(b,100)
balances(a,b,80,100,70,70)
b.connected=true; tick(b,2);pump("tradeOutcome",true);pump("tradeAck",true)
balances(a,b,100,100,70,70)

-- Reject a full-health recipient, zero/oversized input, non-boons and missing items.
a,b=reset()
assert(not a.MP_Trade.propose(2,"h:70","-"))
assert(not a.MP_Trade.propose(2,"-","h:31"))
assert(not a.MP_Trade.propose(2,"g:0","-"))
assert(not a.MP_Trade.propose(2,"g:100000","-"))
assert(not a.MP_Trade.propose(2,"Arcana:Rare:1","-"))
assert(not a.MP_Trade.propose(2,"-","HermesOneShot:Common:1"))
assert(not a.MP_Trade.propose(2,"ZeusWeaponBoon:Rare:1","-"))

-- The existing slot may be replaced only when that exact boon is being traded away.
a,b=reset()
add(a,"ZeusWeaponBoon","Rare",3);add(b,"PoseidonWeaponBoon","Common",2)
assert(a.MP_Trade.propose(2,"ZeusWeaponBoon:Rare:3","PoseidonWeaponBoon:Common:2"))
pump("tradeOffer");assert(b.MP_Trade.answer(true));pump("tradeAccept",true)
assert(#a.CurrentRun.Hero.Traits==0)
pump("tradeCommit",true);pump("tradeOutcome",true);pump("tradeAck",true)
assert(#a.CurrentRun.Hero.Traits==1 and a.CurrentRun.Hero.Traits[1].Name=="PoseidonWeaponBoon" and a.CurrentRun.Hero.Traits[1].StackNum==2)
assert(#b.CurrentRun.Hero.Traits==1 and b.CurrentRun.Hero.Traits[1].Name=="ZeusWeaponBoon" and b.CurrentRun.Hero.Traits[1].StackNum==3)

a,b=reset()
add(a,"ZeusWeaponBoon","Rare",3);add(b,"PoseidonWeaponBoon","Common",2)
assert(a.MP_Trade.propose(2,"ZeusWeaponBoon:Rare:3","-"))
pump("tradeOffer");assert(not b.MP_Trade.answer(true));pump("tradeOutcome")
assert(#a.CurrentRun.Hero.Traits==1 and #b.CurrentRun.Hero.Traits==1)

-- Concurrent offers: lowest proposer slot wins.
a,b=reset(true)
assert(a.MP_Trade.propose(2,"g:20","-"))
assert(b.MP_Trade.propose(1,"g:5","-"))
pump("tradeOffer");pump("tradeCancel");pump("tradeOutcome")
assert(a.CurrentRun.MPTrades.outgoing and b.CurrentRun.MPTrades.incoming)
assert(not b.CurrentRun.MPTrades.outgoing)
assert(b.MP_Trade.answer(true));pump("tradeAccept");pump("tradeCommit");pump("tradeOutcome");pump("tradeAck")
balances(a,b,80,120,70,70)

-- A forged commit without an accepted offer cannot grant anything.
a,b=reset()
b.MP_Trade.receive(1,{e="tradeCommit", id="1.100.1",run="run",to=2,shop=5,offer="g:10",want="-"})
balances(a,b,100,100,70,70)
print("trade: two-party commit / replays / cancellation / compatibility / conflict passed")
-- A cancelled attempt consumes the room opportunity; the feature is opt-in.
a,b=reset()
assert(a.MP_Trade.propose(2,"g:1","-"))
assert(a.MP_Trade.cancel())
assert(not a.MP_Trade.propose(2,"g:1","-"))
a,b=reset()
a.config.ShopTrade=false
tick(a,1)
assert(a.CurrentRun.MPTrades==nil)

-- An engine can fail after zero mutation. Receiver must retain escrow until
-- its own refund succeeds; duplicate commits cannot discard that escrow.
a,b=reset()
assert(a.MP_Trade.propose(2,"g:20","g:5"))
pump("tradeOffer");assert(b.MP_Trade.answer(true));pump("tradeAccept")
local addGold=b.AddResource
b.AddResource=function() error("engine temporarily unavailable") end
pump("tradeCommit",true)
assert(b.CurrentRun.MPTrades.incoming.phase=="committed")
balances(a,b,80,95,70,70)
b.AddResource=addGold
tick(b,2);pump("tradeOutcome",true);pump("tradeAck")
balances(a,b,100,100,70,70)

-- If a native method changes assets only partially, never grant or refund an
-- uncertain transfer twice. Its escrow remains explicitly unresolved.
a,b=reset()
assert(a.MP_Trade.propose(2,"g:20","g:5"))
pump("tradeOffer");assert(b.MP_Trade.answer(true));pump("tradeAccept")
b.AddResource=function(_,n) b.gold=b.gold+n/2;error("partial") end
pump("tradeCommit",true);tick(b,100)
assert(b.CurrentRun.MPTrades.incoming.phase=="uncertain")
balances(a,b,80,105,70,70)

-- A terminal outcome from the same slot/name but a different identity must
-- not refund or credit the original transaction.
a,b=reset()
assert(a.MP_Trade.propose(2,"g:20","g:5"))
pump("tradeOffer");assert(b.MP_Trade.answer(true));pump("tradeAccept")
local rec=a.CurrentRun.MPTrades.outgoing
a.MP_Trade.receive(2,{e="tradeOutcome",id=rec.id,run="run",shop=5,to=1,
    sender="2.999",recipient=a.CurrentRun.MPTrades.identity,result="rejected"})
assert(rec.phase=="committed")
balances(a,b,80,100,70,70)
pump("tradeCommit");pump("tradeOutcome");pump("tradeAck")
balances(a,b,85,115,70,70)
print("trade: attempt limit / partial native failures / identity isolation passed")
