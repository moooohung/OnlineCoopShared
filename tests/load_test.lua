-- The whole plugin loads through main.lua, and the lobby window draws in every state.
local T={clock=100}
local env={} for k,v in pairs(_G) do env[k]=v end
env._G=env
local function stub() return setmetatable({},{__index=function(t,k) return nil end}) end
local ui={buttons={},texts={},press=nil}
local ImGui={}
function ImGui.Begin() return true end
for _,n in ipairs({"End","SetWindowSize","Separator","EndMenu"}) do ImGui[n]=function() end end
function ImGui.Text(s) assert(type(s)=="string","text") ui.texts[#ui.texts+1]=s end
ImGui.TextWrapped=ImGui.Text
function ImGui.Button(s) assert(type(s)=="string") ui.buttons[s]=true local hit=ui.press==s if hit then ui.press=nil end return hit end
function ImGui.Checkbox(s,v) assert(type(v)=="boolean",s) ui.buttons[s]=true if ui.press==s then ui.press=nil return not v,true end return v,false end
function ImGui.InputText(_,v) return v,false end
function ImGui.InputTextWithHint(_,_,v) return v,false end
function ImGui.InputInt(_,v) assert(type(v)=="number") return v,false end
function ImGui.SliderFloat(_,v) return v,false end
function ImGui.CollapsingHeader() return true end
function ImGui.BeginMenu() return true end
local drawn={}
local sent={}
local socket={gettime=function() T.clock=T.clock+0.01 return T.clock end}
function socket.udp4() local s={} function s:settimeout() end function s:setsockname() return true end function s:close() end
 function s:receivefrom() return nil,"timeout" end function s:sendto(d) sent[#sent+1]=d return #d end function s:getsockname() return "0.0.0.0",1 end return s end
socket.udp=socket.udp4
local game={CurrentRun=nil}
game.OnAnyLoad=function() end game.OnControlPressed=function() end
local wrapped=0
local mods={
 ["LuaENVY-ENVY"]={auto=function() env.public={} env.import=function(n) return assert(load(assert(files[n],n.." is not in the package"),"@"..n,"t",env))() end end},
 ["SGG_Modding-ModUtil"]={once_loaded={game=function(f) f() end},mod={Mod={Register=function() return {} end},Path={Wrap=function() wrapped=wrapped+1 end}}},
 ["SGG_Modding-Chalk"]={auto=function(n) return env.import(n) end},
 ["SGG_Modding-ReLoad"]={auto_multiple=function() return {load=function(_,a,b) a() b() end} end},
}
env.rom={mods=mods,game=game,socket=nil,ImGui=ImGui,ImGuiCond={},ImGuiWindowFlags={},gui={is_open=function() return true end,toggle=function() end,
 add_imgui=function(f) drawn.lobby=f end,add_always_draw_imgui=function(f) drawn.always=f end,add_to_menu_bar=function(f) drawn.bar=f end}}
local calls={}
local function bridge(op,...) calls[#calls+1]=op if op=="enable" or op=="host" then return "ok" end end
env.require=function(n) if n=="CoopSteam" then return bridge end assert(n=="socket","asked for "..n) return socket end
env._PLUGIN={guid="Any-OnlineCoopShared"}
env.import_as_fallback=function(g) setmetatable(env,{__index=g}) end
env.print=function() end
assert(load(files["main.lua"],"@main.lua","t",env))()
assert(env.MP_Net.MOD_VERSION and env.public.Net==env.MP_Net and drawn.lobby and drawn.always)
assert(env.MP_Net.steam and not env.MP_Net.steamProblem)
local function frame()
 ui.texts,ui.buttons={},{}
 drawn.lobby() drawn.always() drawn.bar()
 for _,s in ipairs(ui.texts) do assert(not s:match("UI error"),s) end
end
frame() assert(ui.buttons["Host game"] and ui.buttons["Join game"])
assert(ui.buttons["Host private Steam lobby"] and ui.buttons["Listen for Steam invites"],"no Steam buttons")
assert(env.config.RouteVote==true)
assert(env.config.FollowHostRoute == true and env.config.IndependentDoorRewards == true)
assert(env.config.ReviveOnBoon == true and env.config.ShopTrade == true)
for _, item in ipairs({{"Independent door rewards / split rooms", "IndependentDoorRewards"}, {"Revive instead of a boon", "ReviveOnBoon"}, {"Shop trade", "ShopTrade"}}) do
    ui.press=item[1] frame() assert(env.config[item[2]] == false)
    ui.press=item[1] frame() assert(env.config[item[2]] == true)
end
ui.press="Language: auto" frame() assert(env.config.Language=="ko" and env.MP_Texts.language()=="ko")
ui.press="Language: ko" frame() assert(env.config.Language=="en")
ui.press="Language: en" frame() assert(env.config.Language=="auto")
ui.press="Host: vote on the next door" frame() assert(env.config.RouteVote==false)
ui.press="Host: vote on the next door" frame() assert(env.config.RouteVote==true)
ui.press="Host game" frame() frame()
assert(env.MP_Net.isHost() and ui.buttons["Close lobby"] and not ui.buttons["Host game"])
ui.press="Close lobby" frame() frame() assert(ui.buttons["Host game"])
env.config.JoinAddress="10.0.0.5" ui.press="Join game" frame() local quiet=#sent frame() assert(#sent==quiet,"busy while the menu closes") T.clock=T.clock+1 frame()
assert(env.MP_Net.role=="client" and ui.buttons["Disconnect"] and #sent>0)
ui.press="Disconnect" frame() frame() assert(ui.buttons["Host game"])
assert(not next(env.MP_Sync.errors),"guarded errors at load")
-- the menu closes by itself once a friend is in
do local U,N=env.MP_UI,env.MP_Net local shut,was,host,count=0,env.rom.gui.toggle,N.isHost,N.count
 env.rom.gui.toggle=function() shut=shut+1 end
 T.clock=T.clock+1 frame() shut=0
 local n=1 N.isHost=function() return true end N.count=function() return n end
 T.clock=T.clock+1 frame() assert(shut==0,"closed alone") n=2 frame() assert(shut==1,"still open") U.menu.closing=false frame() assert(shut==1,"closes again")
 N.isHost,N.count,env.rom.gui.toggle=host,count,was
end
ui.press="Host private Steam lobby" frame() frame()
local hosted for _,op in ipairs(calls) do hosted=hosted or op=="host" end assert(hosted,"bridge not asked to host")
assert(ui.buttons["Cancel Steam request"] or ui.buttons["Close lobby"],"no way back")
print("load and lobby passed")
