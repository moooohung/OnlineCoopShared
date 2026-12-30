local env = setmetatable({ config = { Language = "auto" }, GetLanguage = function() return "ko" end }, { __index = _G })
local T = assert(load(files["game/texts.lua"], "@texts", "t", env))()
assert(T.language() == "ko")
assert(T.t("Room selected") == "방 선택 완료")
assert(T.t("Route vote - 2 of 4") == "경로 투표 - 2/4")
assert(T.t("Room selected - Zeus") == "방 선택 완료 - 제우스")
assert(T.t("Waiting for Ally to clear the room (use the door 3x to go anyway)"):find("세 번",1,true))
assert(T.t("Revive a friend instead of taking a boon (%s)", "P2") == "은혜 대신 친구 부활 (P2)")
assert(T.t("Unknown key") == "Unknown key")
assert(T.font() == "LatoMedium" and T.font("NumericP22UndergroundSCHeavy",true)=="NumericP22UndergroundSCHeavy")
assert(T.overlay("Room selected") == "Room selected")
for en, ko in pairs(T.KOREAN) do
    assert(type(en)=="string" and #en>0 and type(ko)=="string" and #ko>0)
    local count=function(s) local n=0; for _ in s:gmatch("%%[sdif]") do n=n+1 end; return n end
    assert(count(en)==count(ko),en)
end
env.config.Language="en"
assert(T.t("Room selected") == "Room selected" and T.font()=="P22UndergroundSCMedium")
env.config.Language="ko"
assert(T.language()=="ko")
env.config.Language="auto"; env.GetLanguage=function() return "en" end; T.refresh()
assert(T.language()=="en")
-- Native panel uses the game's Korean-mapped font and preserves player names.
local made, last = 0, nil
env.config.Language = "ko"
env.MP_Sync = {gen=1}
env.MP_Party = { PROMPT_SCALE=1, addPrompt=function() end, dropPrompts=function() end }
env.CreateScreenObstacle = function() made=made+1; return made end
for _,name in ipairs({"SetScaleX","SetScaleY","SetColor","SetAlpha","SetAnimation","SetScale","Destroy"}) do env[name]=function() end end
env.CreateTextBox=function(args) last=args end
local P=assert(load(files["game/panel.lua"],"@panel","t",env))()
local panel=P.open(100,100,400,300,"Revive Token")
assert(last.Text=="부활 토큰" and last.Font=="LatoMedium")
panel.text(0,0,"Gold",15,nil,nil,true)
assert(last.Text=="Gold" and last.Font=="LatoMedium")
P.close(panel)
env.config.Language="en"
panel=P.open(100,100,400,300,"Revive Token")
assert(last.Text=="Revive Token" and last.Font=="P22UndergroundSCMedium")
P.close(panel)
print("localization passed")