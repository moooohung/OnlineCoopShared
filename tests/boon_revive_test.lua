local function fixture(slot)
    local env=setmetatable({}, {__index=_G})
    env.game=env
    env.config={ReviveTokens=true,ReviveOnBoon=true}
    local t=100
    env.rom={socket={gettime=function()return t end}}
    env.CurrentRun={Hero={ObjectId=1, Health=100, MaxHealth=100}, CurrentRoom={}, MPTokens=1}
    env.ActiveScreens={}
    env.MapState={RoomRequiredObjects={}}
    env.ScreenCenterX,env.ScreenCenterY=960,540
    local sent, calls, hooks, props={},{},{},{}
    env.MP_Net={players={[1]=true,[2]=true,[3]=true},isActive=function()return true end}
    env.MP_Sync={remote={},route={runId=1},lost={},guard=function(_,f,...)return f(...)end,notify=function()end,
        own={online=function()return true end,inRun=function()return true end,runTag=function()return 'r' end,
        settingUp=function()return false end,me=function()return slot end,
        send=function(m)sent[#sent+1]=m end,playerName=function(s)return tostring(s)end}}
    env.MP_Stats={add=function()end}
    env.CreateScreenComponent=function(a)calls[#calls+1]='create' return {Id=100+#calls}end
    env.SetInteractProperty=function(a)props[a.Property]=a.Value end
    env.AttachLua=function()end
    env.CreateTextBox=function()end
    env.UseableOff=function()end
    env.Destroy=function(a) calls[#calls+1]=a.Id end
    env.TeleportCursor=function()end
    env.thread=function(fn,...)fn(...)end
    env.CheckRoomExitsReady=function()return true end
    env.UnlockRoomExits=function()calls[#calls+1]='unlock'end
    env.CloseUpgradeChoiceScreen=function(s) calls[#calls+1]='close' env.ActiveScreens.UpgradeChoice=nil end
    assert(load(files['game/party.lua'],'party','t',env))()
    local P=env.MP_Party
    P.installBoon(function(name,fn)hooks[name]=fn end)
    function env.open(name)
        local source={Name=name,ObjectId=12,DestroyOnPickup=true}
        local screen={Name='UpgradeChoice',KeepOpen=true,Source=source,Components={PurchaseButton1={Id=9}}}
        env.ActiveScreens.UpgradeChoice=screen
        env.MapState.RoomRequiredObjects[12]=true
        hooks.CreateBoonLootButtons(function()end,screen)
        return screen
    end
    return env,P,sent,calls,hooks,props,function(dt)t=t+dt end
end
local function button(s)
    for _,b in pairs(s.Components) do if b.OnPressedFunctionName=='OnlineCoop_ReviveBoon' then return b end end
end
local e,P,sent,calls,hooks,props,elapsed=fixture(1)
e.MP_Sync.remote[2]={ir=true,fr='r',dn=true,fall=4}
for _,name in ipairs({'AphroditeUpgrade','ApolloUpgrade','AresUpgrade','DemeterUpgrade','HephaestusUpgrade','HeraUpgrade','HermesUpgrade','HestiaUpgrade','PoseidonUpgrade','ZeusUpgrade'}) do
    assert(button(e.open(name)),name)
end
for _,name in ipairs({'StackUpgrade','WeaponUpgrade','TrialUpgrade','ChaosUpgrade','TalentUpgrade'}) do
    assert(not button(e.open(name)),name)
end
local s=e.open('ZeusUpgrade')
local b=assert(button(s))
assert(props.FreeFormSelectable==true)
e.OnlineCoop_ReviveBoon(s,b)
assert(P.asked and not button(s) and sent[#sent].fall==4 and sent[#sent].rq==1)
local normal=0
hooks.HandleUpgradeChoiceSelection(function()normal=normal+1 end,s)
assert(normal==0)
-- The recipient may rise before the ACK arrives. Never grant a free boon.
e.MP_Sync.remote[2].dn=nil
e.MP_Net.isActive=function()return false end
elapsed(60) P.boonTick() assert(P.asked)
e.MP_Net.isActive=function()return true end
P.boonTick() assert(sent[#sent].rq==1)
P.receive(2,{e='risen',run='r',fall=4,by=1,rq=1})
assert(not P.asked and s.ChoiceMade and not e.MapState.RoomRequiredObjects[12])
local closes=0
for _,v in ipairs(calls)do if v=='close'then closes=closes+1 end end
assert(closes==1)
P.receive(2,{e='risen',run='r',fall=4,by=1,rq=1})
for _,v in ipairs(calls)do if v=='close'then closes=closes-1 end end
assert(closes==0)
hooks.HandleUpgradeChoiceSelection(function()normal=normal+1 end,s)
assert(normal==0)
-- New fall, token wins instead: boon remains available for ordinary selection.
P.receive(2,{e='down',run='r',fall=5})
s=e.open('ApolloUpgrade')
e.OnlineCoop_ReviveBoon(s,assert(button(s)))
P.receive(2,{e='risen',run='r',fall=5,by=3})
assert(not P.asked and not s.ChoiceMade and e.MapState.RoomRequiredObjects[12])
hooks.HandleUpgradeChoiceSelection(function()normal=normal+1 end,s)
assert(normal==1)
P.receive(2,{e='down',run='r',fall=6})
s=e.open('AresUpgrade')
e.OnlineCoop_ReviveBoon(s,assert(button(s)))
local old=P.asked.rq
P.receive(2,{e='down',run='r',fall=7})
P.receive(2,{e='risen',run='r',fall=6,by=1,rq=old})
assert(s.ChoiceMade and P.isFallen(2,e.MP_Sync.remote[2]))
-- Recipient selects only the first competing request and can repeat its outcome.
local r,R,reply=fixture(2)
R.down={id=5}
R.receive(1,{e='revive',run='r',to=2,fall=5,rq=2})
R.receive(3,{e='revive',run='r',to=2,fall=5})
assert(R.down.revive==1 and R.down.reviveRequest==2)
R.down=nil r.CurrentRun.MPReviveOutcomes={[5]={by=1,fall=5,rq=2}}
R.receive(1,{e='revive',run='r',to=2,fall=5,rq=2})
assert(reply[#reply].e=='risen' and reply[#reply].rq==2)
R.down={id=6}
R.receive(1,{e='revive',run='r',to=2,fall=5,rq=2})
assert(not R.down.revive and reply[#reply].e=='risen')
print('boon revive: all gods, controller, exact-once selection, token race, reconnect passed')
