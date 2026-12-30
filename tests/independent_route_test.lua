local src=io.open("test.lua"):read("*a")
local cut_at=src:find("for _,count in ipairs%({2,3,4}%) do")
assert(load(src:sub(1,cut_at-1)..[==[
local function init(count)
    queue,peers,loss={}, {}, 0
    for i=1,count do
        local p=peer(i) peers[i]=p
        if i==1 then assert(p.MP_Net.host(27777,"P1")) else assert(p.MP_Net.join("10.0.0.1",27777,"P"..i)) end
        advance(25)
    end
    for i,p in ipairs(peers) do
        p.config.IndependentDoorRewards=true
        p.config.FollowHostRoute=true
        p.config.RouteVote=true
        p.depth=3
        p.GetRunDepth=function() return p.depth end
        p.RoomData={F_Combat08={Name="F_Combat08"},F_Combat09={Name="F_Combat09"},
            F_Combat10={Name="F_Combat10"},F_Combat11={Name="F_Combat11"},
            F_Shop01={Name="F_Shop01",StoreDataName="WorldShop"},F_Story01={Name="F_Story01"},
            F_PreBoss01={Name="F_PreBoss01"},H_Combat01={Name="H_Combat01"}}
        p.CreateRoom=function(data,args)
            assert(args.SkipChooseReward and args.SkipChooseEncounter)
            return p.DeepCopyTable(data)
        end
        p.CheckRoomExitsReady=function() return true end
        p.ActiveScreens={}
        p.MapState.OfferedExitDoors={}
        p.CurrentRun.CurrentRoom={Name="F_Combat08"}
        p.MP_Sync.mapName="F_Combat08"
        p.MP_Sync.route.runId=99
        if i==1 then p.MP_Sync.route.start={independent=true} end
        p.MP_Sync.hostRoute.runId=99
        p.MP_Sync.hostRoute.start={independent=true}
        p.MP_Sync.indPlans,p.MP_Sync.indRounds={},{}
        p.MP_Sync.onStartRoom(p.CurrentRun.CurrentRoom)
        p.AttemptUseDoor=function(door)
            assert(p.MP_Sync.goingThrough==door)
            local s=p.MP_Sync
            s.leavingDoor={d=p.depth,door=door}
            s.onLeaveRoom(p.CurrentRun,door)
            local enc=s.chooseEncounter(function()
                return {Name="PlainEncounter",SpawnWaves={}}
            end,p.CurrentRun,door.Room,nil)
            door.Room.Encounter=enc
            p.depth=p.depth+1
            p.CurrentRun.CurrentRoom=door.Room
            s.mapName=door.Room.Name
            s.onStartRoom(door.Room)
            s.leavingDoor=nil
        end
        p.EncounterData={PlainEncounter={Name="PlainEncounter"}}
        p.SetupEncounter=function(data,room) return p.DeepCopyTable(data) end
    end
end
local function state()
    for _,p in ipairs(peers) do
        p.MP_Net.sendState({x=10,y=10,ir=true,dp=p.depth,fr="99",m=p.CurrentRun.CurrentRoom.Name,hp=100,mh=100})
    end
    advance(15)
end
local function choose(p,name,reward,god)
    local room=p.DeepCopyTable(p.RoomData[name])
    room.ChosenRewardType,room.ForceLootName,room.Reward=reward,god,{Name=reward}
    room.RewardOverrides={Source=p.slot}
    local door={ObjectId=500+p.slot,ReadyToUse=true,Room=room}
    p.MapState.OfferedExitDoors={[door.ObjectId]=door}
    assert(p.MP_Sync.independentPick(door))
end
local function proceed()
    for _=1,25 do
        state()
        for _,p in ipairs(peers) do p.MP_Sync.independentTick() end
        advance(3)
    end
end
init(4)
state()
local h,g,c,d=peers[1],peers[2],peers[3],peers[4]
choose(g,"F_Combat10","Boon","PoseidonUpgrade")
choose(c,"F_Combat11","WeaponUpgrade")
choose(d,"F_Combat09","MaxHealthDrop")
advance(15)
h.MP_Sync.independentTick()
assert(h.depth==3,"left before host chose")
choose(h,"F_Combat09","Boon","ZeusUpgrade")
proceed()
for i,p in ipairs(peers) do
    local r=p.CurrentRun.CurrentRoom
    assert(p.depth==4 and r.Name=="F_Combat09",i..": shared map "..r.Name)
    assert(r.RewardOverrides.Source==i,"local reward override")
    assert(r.Encounter.Name=="PlainEncounter" and r.Encounter.MPHost.roster==4,"shared encounter roster")
    assert(p.MP_Sync.roomLeader()==1)
end
assert(h.CurrentRun.CurrentRoom.ForceLootName=="ZeusUpgrade")
assert(g.CurrentRun.CurrentRoom.ForceLootName=="PoseidonUpgrade")
assert(c.CurrentRun.CurrentRoom.ChosenRewardType=="WeaponUpgrade")
assert(d.CurrentRun.CurrentRoom.ChosenRewardType=="MaxHealthDrop")
-- Lobby host visits the shop; a guest becomes leader of three combat worlds.
state()
choose(h,"F_Shop01","Shop")
choose(g,"F_Combat10","Boon","ApolloUpgrade")
choose(c,"F_Combat11","WeaponUpgrade")
choose(d,"F_Combat09","MaxManaDrop")
proceed()
assert(h.depth==5 and h.CurrentRun.CurrentRoom.Name=="F_Shop01",h.CurrentRun.CurrentRoom.Name)
assert(h.MP_Sync.partySize()==1 and h.MP_Sync.roomLeader()==1)
for i=2,4 do
    local p=peers[i]
    assert(p.depth==5 and p.CurrentRun.CurrentRoom.Name=="F_Combat10")
    assert(p.MP_Sync.partySize()==3 and p.MP_Sync.roomLeader()==2)
    assert(p.CurrentRun.CurrentRoom.Encounter.MPHost.roster==3)
    assert(not p.MP_Sync.groupContains(1),"shop player not in fight")
end
-- In-room leader can send to other guests; host's own room does not affect them.
assert(g.MP_Sync.isRoomLeader() and not c.MP_Sync.isRoomLeader())
-- A shop choice waits for the battle group at the next barrier, then everyone rejoins.
state()
choose(h,"F_Combat08","RoomMoneyDrop")
advance(15)
h.MP_Sync.independentTick()
assert(h.depth==5)
choose(d,"F_Combat09","MaxManaDrop")
choose(g,"F_Combat10","Boon","DemeterUpgrade")
choose(c,"F_Combat11","WeaponUpgrade")
proceed()
for _,p in ipairs(peers) do
    assert(p.depth==6 and p.CurrentRun.CurrentRoom.Name=="F_Combat08")
    assert(p.MP_Sync.partySize()==4 and p.MP_Sync.roomLeader()==1)
end
-- Forced legacy regions and bosses cannot create separate encounter groups.
local p=h.MP_Sync.routePlans({[1]={room="F_Combat08",fd=6},[2]={room="H_Combat01",fd=6}}, {[1]=true,[2]=true},false)
assert(#p==1 and p[1].special and p[1].lead==1)
-- Leader is deepest, then lowest slot, if a depth-differing set is supplied.
p=h.MP_Sync.routePlans({[1]={room="F_Combat08",fd=6},[2]={room="F_Combat09",fd=7},[3]={room="F_Combat10",fd=7}}, {[1]=true,[2]=true,[3]=true},false)
assert(p[1].lead==2 and p[1].room=="F_Combat09")
-- At the timeout, a silent player can still take their own reward from a
-- default local door. The party does not need the lobby host to choose first.
init(2)
state()
h,g=peers[1],peers[2]
choose(g,"F_Combat10","Boon","ApolloUpgrade")
h.MapState.OfferedExitDoors={[505]={ObjectId=505,ReadyToUse=true,Room={Name="F_Combat09",ChosenRewardType="MaxManaDrop",Reward={Name="MaxManaDrop"}}}}
advance(15)
h.MP_Sync.indRounds[3].at=now-121
proceed()
assert(h.depth==4 and g.depth==4)
assert(h.CurrentRun.CurrentRoom.ChosenRewardType=="MaxManaDrop" and g.CurrentRun.CurrentRoom.ForceLootName=="ApolloUpgrade")
-- A disconnected original combat leader is not a permanent authority.
init(3)
state()
h,g,c=peers[1],peers[2],peers[3]
choose(h,"F_Shop01","Shop")
choose(g,"F_Combat10","Boon","ApolloUpgrade")
choose(c,"F_Combat11","WeaponUpgrade")
proceed()
assert(c.MP_Sync.roomLeader()==2)
g.MP_Net.stop()
advance(50)
assert(c.MP_Sync.roomLeader()==3 and c.MP_Sync.partySize()==1 and c.MP_Sync.isRoomLeader())
print("independent routes: local rewards, guest authority, split/reunion, special fallback, timeout, leader loss")
]==],"@independent_route","t",_ENV))()
