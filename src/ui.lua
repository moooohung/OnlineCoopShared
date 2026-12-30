---@meta _
---@diagnostic disable: lowercase-global
-- Lobby window and connection notices. The native HUD runs on the game thread.
-- Only queue work or update config and the transport here. Never change game
-- objects, because ImGui callbacks run on the render thread.
--
-- Hell2Modding turns V-Sync off while its menu is open (gui::toggle), and
-- some graphics drivers hang after about a minute of that. So the menu
-- closes itself after Host or Join, and after config.MenuAutoCloseSeconds.

local Net, Sync = MP_Net, MP_Sync
-- Hell2Modding keeps the ImGui bindings and their enums under rom, not in _G.
local rawImGui = rom.ImGui
-- Translate display labels only. Preserve widget IDs and value buffers.
local function overlay(s) return MP_Texts and MP_Texts.overlay(s) or s end
local ImGui = setmetatable({}, { __index = rawImGui })
for _, method in ipairs({"Text", "TextWrapped", "Button", "Checkbox", "InputText", "InputInt", "SliderFloat", "CollapsingHeader", "Begin", "BeginMenu"}) do
    local name = method
    ImGui[name] = function(label, ...)
        return rawImGui[name](overlay(label), ...)
    end
end
function ImGui.InputTextWithHint(label, hint, ...)
    return rawImGui.InputTextWithHint(overlay(label), overlay(hint), ...)
end
local ImGuiCond = rom.ImGuiCond
local ImGuiWindowFlags = rom.ImGuiWindowFlags

local UI = {}
MP_UI = UI


-- The Hell2Modding menu. Our lobby callback only runs while it is open.
-- canClose: this Hell2Modding wires gui.is_open/gui.toggle (builds without
-- them return false and do nothing); nil until the lobby has drawn once.
local menu = { open = false, seenAt = nil, openedAt = nil, canClose = nil, closing = false, closeNow = false }
UI.menu = menu
local hud = { status = nil, since = 0 }

local function autoCloseSeconds()
	return tonumber(config.MenuAutoCloseSeconds) or 40
end

local function menuIsOpen(t)
	if menu.canClose then
		local ok, open = pcall(rom.gui.is_open)
		if ok then return open == true end
	end
	return menu.seenAt ~= nil and t - menu.seenAt < 0.5
end

-- Every frame, before the menu draws: close it after Host or Join, or once
-- it has been open too long.
local function watchMenu(t)
	local open = menuIsOpen(t)
	if open and not menu.open then menu.openedAt, menu.closing = t, false end
	if menu.open and not open then menu.closedAt = t end
	menu.open = open
	-- a friend is in: there is nothing left to do here
	local here = Net.isHost() and Net.count() or 0
	if open and here > (menu.party or 0) and here > 1 then menu.closeNow = true end
	menu.party = here
	if not open then
		menu.closeNow = false
		return
	end
	if not menu.canClose or menu.closing then return end
	local limit = autoCloseSeconds()
	local late = limit > 0 and t - menu.openedAt >= limit
	if menu.closeNow or late then
		menu.closing, menu.closeNow, menu.closedAt = true, false, t
		pcall(rom.gui.toggle)
		-- so reopening it, even on the next frame, starts a new count
		menu.open = false
		if late then
			Sync.logLine(("menu: closed the Hell2Modding menu after %d s, since it turns V-Sync off"):format(limit))
		end
	end
end

local function addressLabel(a)
	if a:match("^26%.") then return a .. " (Radmin)" end
	if a:match("^25%.") then return a .. " (Hamachi)" end
	local b = tonumber(a:match("^100%.(%d+)%."))
	if b and b >= 64 and b <= 127 then return a .. " (Tailscale)" end
	local c = tonumber(a:match("^172%.(%d+)%."))
	if a:match("^192%.168%.") or a:match("^10%.") or (c and c >= 16 and c <= 31) then return a .. " (same network)" end
	return a
end

-- "192.0.2.3 (Radmin), 192.0.2.20 (same network)", or nil when unknown
local function friendAddresses(max)
	local list = {}
	for i, a in ipairs(Net.addresses or {}) do
		if i > max then break end
		list[#list + 1] = addressLabel(a)
	end
	if #list == 0 then return nil end
	return table.concat(list, ", ")
end

local function checkbox(label, key)
	local v, pressed = ImGui.Checkbox(label, config[key] ~= false)
	if pressed then config[key] = v end
end

local function partyLines()
	local lines = {}
	for slot = 1, Net.MAX_PLAYERS do
		local p = Net.players[slot]
		if p then
			local line = ("P%d  %s"):format(slot, p.name)
			if slot == Net.mySlot then
				line = line .. "  (you)"
			else
				local r = Sync.remote[slot]
				if r then
					if r.dead or r.dn then
						line = line .. "  fallen"
					elseif r.mh and r.mh > 0 then
						line = line .. ("  %d/%d HP"):format(r.hp or 0, r.mh)
					end
					if r.p then line = line .. "  paused" elseif r.bz then line = line .. "  choosing" end
					if r.m then line = line .. "  @" .. tostring(r.m) end
				end
				local ping = (Net.isHost() and p.ping) or (slot == 1 and Net.hostPing()) or p.ping
				if ping then line = line .. ("  %dms"):format(ping) end
			end
			lines[#lines + 1] = line
		end
	end
	return lines
end

local function anyoneFallen()
	for slot, r in pairs(Sync.remote) do
		if Net.players[slot] and r.ir and r.dn and not r.dead then return true end
	end
	return false
end

-- A paused game runs no scripts, so nobody heard of this player and their body
-- vanished from the others' screens. While paused the last state goes on here.
local pausedAt = 0
local function keepStanding(t)
	local st, at = Sync.lastState, Sync.lastStateAt
	if not st or not at or Sync.loading or Sync.hold or not Net.isActive() then return end
	local clock = Net.now()
	if clock - at < 0.35 or t - pausedAt < 0.2 then return end
	if t - pausedAt > 3 then Sync.logLine("paused, still connected") end
	pausedAt = t
	local m = {}
	for k, v in pairs(st) do m[k] = v end
	m.p, m.ut, m.action, m.lg, m.sf, m.an = true, true, nil, nil, nil, "idle"
	Net.sendState(m)
end

local function menuNote()
	if not menu.canClose then
		return "Close this menu (your menu key) soon after Host or Join: Hell2Modding turns V-Sync off"
			.. " while it's open, which can crash some graphics drivers."
	end
	local limit = autoCloseSeconds()
	if limit <= 0 then
		return "This menu closes when you click Host or Join: Hell2Modding turns V-Sync off while it's open,"
			.. " which can crash some graphics drivers."
	end
	local left = math.max(0, math.ceil(limit - (Net.now() - (menu.openedAt or Net.now()))))
	return ("This menu closes in %d s, or when you click Host or Join: Hell2Modding turns V-Sync off"
		.. " while it's open, which can crash some graphics drivers."):format(left)
end

local function lobbyBody()
		ImGui.Text("Status: " .. Net.status)
		if Net.isHost() then
			local addrs = friendAddresses(3)
			if addrs then ImGui.Text("Friends join: " .. addrs) end
		end
		ImGui.TextWrapped(menuNote())
		ImGui.Separator()
		local hold = Sync.hold
		if hold then
			for _, line in ipairs(Sync.holdLines() or {}) do ImGui.TextWrapped(line) end
			if Net.isHost() then
				local _, ready, ahead = Sync.holdParty()
				if not ahead and ImGui.Button(ready > 0 and "Start without the others" or "Start now, others can join later") then
					hold.choice, menu.closeNow = "start", true
				end
			end
			if ImGui.Button("Play this run alone") then hold.choice, menu.closeNow = "alone", true end
			ImGui.Separator()
		end

		local name, nameChanged = ImGui.InputText("Your name", config.PlayerName or "Melinoe", 24)
		if nameChanged then config.PlayerName = name end

		if Net.steam and Net.steam.pending then
            if ImGui.Button("Cancel Steam request") then Net.steam.cancel() end
        elseif not Net.role then
            if Net.steam then
                if ImGui.Button("Host private Steam lobby") then Net.steam.start("host") end
                if ImGui.Button("Listen for Steam invites") then Net.steam.enable() end
                ImGui.TextWrapped("Guests: accept the host's Steam invite in the Crossroads, or after loading the saved run you share.")
            else
                ImGui.TextWrapped(Net.steamProblem or "Steam unavailable")
            end
            ImGui.Separator()
            ImGui.Text("Direct IP / LAN")
            local port, portChanged = ImGui.InputInt("Port", config.HostPort or Net.DEFAULT_PORT)
			if portChanged then config.HostPort = port end
			if ImGui.Button("Host game") then
				if Net.host(config.HostPort, config.PlayerName) then menu.closeNow = true end
			end
			ImGui.Separator()
			local addr, addrChanged = ImGui.InputTextWithHint("Host address", "host's IP, like 26.x.x.x on Radmin", config.JoinAddress or "", 64)
			if addrChanged then config.JoinAddress = addr end
			if ImGui.Button("Join game") then
				if Net.join(config.JoinAddress, config.HostPort, config.PlayerName) then menu.closeNow = true end
			end
		else
			if Net.viaSteam and Net.isHost() then
                if ImGui.Button("Invite Steam friends") then menu.closeNow = Net.steam.invite() end
                if ImGui.Button(menu.friends and "Hide friend list" or "Show online Steam friends") then
                    if menu.friends then menu.friends=nil else menu.friends=Net.steam.friends() end
                    menu.confirmInvite=nil
                end
                if menu.friends then
                    if #menu.friends==0 then ImGui.Text("No online friends available") end
                    for _,friend in ipairs(menu.friends) do
                        if menu.confirmInvite==friend.id then
                            if ImGui.Button("Confirm invite to "..friend.name.."##"..friend.id) then
                                Net.steam.sendInvite(friend.id)
                                menu.confirmInvite=nil
                                menu.friends=nil
                                break
                            end
                            if ImGui.Button("Cancel invite") then menu.confirmInvite=nil end
                        elseif ImGui.Button("Select "..friend.name.."##"..friend.id) then
                            menu.confirmInvite=friend.id
                        end
                    end
                end
            else
                menu.friends=nil
                menu.confirmInvite=nil
            end
            if ImGui.Button(Net.isHost() and "Close lobby" or "Disconnect") then
				Net.stop()
                menu.friends=nil
                menu.confirmInvite=nil
			end
		end

		if Sync.route.runId and ImGui.Button("Recover sync") then Sync.requestRecovery=true end
        -- the same as the buttons in the game, for whoever can't use those
		if MP_Party.watching() then
			if ImGui.Button("Watch next player") then MP_Party.press = 1 end
		elseif anyoneFallen() and MP_Party.tokens() > 0 then
			if ImGui.Button("Choose player to revive") then MP_Party.pressToken = true end
		end
		ImGui.Separator()
		ImGui.Text(("Party (%d/%d)"):format(Net.count(), Net.MAX_PLAYERS))
		for _, line in ipairs(partyLines()) do ImGui.Text("  " .. line) end
		if Sync.route.runId then
			local host = Net.players[1] and Net.players[1].name or "the host"
			ImGui.Text(Net.isHost() and "Run sync: on"
				or ("Run sync: following " .. host .. "'s route"))
			local stats = Sync.roomStatsLine and Sync.roomStatsLine()
			if stats then ImGui.Text(stats) end
		elseif Net.isActive() then
			ImGui.Text("Run sync: off until the host heads out or clears the current room")
		end

		ImGui.Separator()
		ImGui.Text("Party rules (host's settings drive the route)")
		checkbox("Follow host's route", "FollowHostRoute")
        local independent, changed = ImGui.Checkbox("Independent door rewards / split rooms", config.IndependentDoorRewards == true)
        if changed then config.IndependentDoorRewards = independent end
        local boon, boonChanged = ImGui.Checkbox("Revive instead of a boon", config.ReviveOnBoon == true)
        if boonChanged then config.ReviveOnBoon = boon end
        local trade, tradeChanged = ImGui.Checkbox("Shop trade", config.ShopTrade == true)
        if tradeChanged then config.ShopTrade = trade end
        local language = config.Language or "auto"
        if ImGui.Button("Language: " .. language) then
            config.Language = language == "auto" and "ko" or language == "ko" and "en" or "auto"
        end
        if MP_Texts and MP_Texts.language() == "ko" and not MP_Texts.overlayKorean then
            ImGui.TextWrapped("Korean is enabled in the game. This overlay uses English because the mod loader offers no Korean font loading API.")
        end
        if MP_Trade and MP_Trade.overlayAvailable and ImGui.Button("Open shop trade") then MP_Trade.requestOpen = true end
		checkbox("Host waits for party at doors", "WaitForParty")
		checkbox("Without voting: any player can pick the door", "AnyonePicksDoor")
		local vote, voteUsed = ImGui.Checkbox("Host: vote on the next door", config.RouteVote == true)
		if voteUsed then config.RouteVote = vote end
		if config.RouteVote == true then
			local rules = { "most", "all", "host" }
			local names = { most = "Most votes win, a tie is drawn", all = "Everyone has to agree", host = "The host has the last word" }
			local at = 1
			for i, r in ipairs(rules) do if r == config.RouteVoteRule then at = i end end
			if ImGui.Button("Vote: " .. names[rules[at]]) then config.RouteVoteRule = rules[at % #rules + 1] end
		end
		checkbox("Go through doors together", "MoveTogether")
		checkbox("Fallen players stay and can be revived", "ReviveTokens")
		checkbox("Share enemy damage and kills", "ShareEnemyDamage")
		checkbox("Scale enemy HP by party size", "ScaleEnemyHealth")
		local per, perUsed = ImGui.SliderFloat("HP per extra player", config.EnemyHealthPerExtraPlayer or 0.75, 0, 2, "+%.2fx")
		if perUsed then config.EnemyHealthPerExtraPlayer = per end
		checkbox("Host: more enemies and faster attacks per player", "PartyPressure")
		checkbox("Roll my own boons and relics", "IndependentLoot")
		local other, otherUsed = ImGui.Checkbox("Offer me boons my friends don't have", config.PreferDifferentBoons == true)
		if otherUsed then config.PreferDifferentBoons = other end
		checkbox("Share Weak, Daze and Freeze", "ShareEffects")
		checkbox("Show the party's results after a run", "ShowResults")
		checkbox("Show other players", "ShowOtherPlayers")
		checkbox("Show their shots and effects", "ShowOtherShots")
		checkbox("Party HUD", "ShowHud")

		if ImGui.CollapsingHeader("Log") then
			for _, line in ipairs(Sync.log) do ImGui.Text(line) end
		end
end

-- Hell2Modding's Begin(name) ends a collapsed window itself and skips one
-- closed from its Windows menu, so End() pairs only with a Begin that
-- returned true. Sizing happens inside so nothing leaks to another window.
function UI.lobbyWindow()
	menu.seenAt = Net.now()
	if menu.canClose == nil then
		-- this callback only runs while the menu is open, so is_open must say so
		local ok, open = pcall(rom.gui.is_open)
		menu.canClose = ok and open == true and type(rom.gui.toggle) == "function"
		local limit = autoCloseSeconds()
		Sync.logLine(menu.canClose and ("menu: closes by itself after Host or Join"
			.. (limit > 0 and (", and after " .. limit .. " s") or ""))
			or "menu: this Hell2Modding can't close its menu for the mod; close it after Host or Join")
	end
	if ImGui.Begin("Online Co-op") then
		ImGui.SetWindowSize(460, 520, ImGuiCond.FirstUseEver)
		local ok, err = pcall(lobbyBody)
		if not ok then ImGui.Text("UI error: " .. tostring(err)) end
		ImGui.End()
	end
end

UI.QUIET = 0.5
-- Pictures drawn, for the log: how fluid each room was, and whether the picture
-- went on while the scripts stood still (a pause) or not (a stutter).
local fps = { ring = {}, n = 0, sec = 0, secN = 0, sum = 0, secs = 0, low = nil, map = nil }
local function countFrame(t)
	fps.n = fps.n + 1
	-- single long pictures: a second's average hides them
	local gap = t - (fps.last or t)
	fps.last = t
	if fps.map == Sync.mapName and t > fps.sec and gap > 0.04 and gap < 5 then
		fps.long, fps.worst = (fps.long or 0) + 1, math.max(fps.worst or 0, gap)
		if fps.long <= 12 then
			local list, sum = {}, 0
			for name, e in pairs(Sync.spent or {}) do
				sum = sum + e[1]
				list[#list + 1] = { name, e[1], e[2] }
			end
			table.sort(list, function(a, b) return a[2] > b[2] end)
			for i = 1, #list do list[i] = i <= 4 and ("%s %.1f ms/%d"):format(list[i][1], list[i][2] * 1000, list[i][3]) or nil end
			Sync.logLine(("hitch of %.0f ms%s"):format(gap * 1000, Sync.spent and (", %.1f ms of it ours: "):format(sum * 1000) .. table.concat(list, ", ") or ""))
		end
	end
	if Sync.spent then Sync.spent = {} end
	fps.ring[fps.n % 600] = t
	if fps.map ~= Sync.mapName then
		if fps.secs >= 10 then
			Sync.logLine(("%s ran at %.0f pictures a second, %d at the slowest; %d hitches, the longest %.0f ms"):format(tostring(fps.map), fps.sum / fps.secs, fps.low,
				fps.long or 0, (fps.worst or 0) * 1000))
		end
		fps.long, fps.worst = 0, 0
		fps.map, fps.sum, fps.secs, fps.low, fps.sec, fps.secN = Sync.mapName, 0, 0, nil, t + 3, 0 -- (loading doesn't count)
	end
	if t < fps.sec then return end
	fps.secN = fps.secN + 1
	if t - fps.sec >= 1 then
		local rate = fps.secN / (t - fps.sec)
		fps.sum, fps.secs, fps.low = fps.sum + rate, fps.secs + 1, math.floor(math.min(fps.low or rate, rate) + 0.5)
		fps.sec, fps.secN = t, 0
	end
end
if MP_Party then
	function MP_Party.frames(since)
		local n = 0
		for _, t in pairs(fps.ring) do if t >= since then n = n + 1 end end
		return n
	end
end

function UI.alwaysDraw()
	local t = Net.now()
	pcall(countFrame, t)
	pcall(watchMenu, t)
	-- While the menu closes, Hell2Modding switches V-Sync back, often in the very
	-- moment the game pauses. A host's picture froze for good right there, twice:
	-- nothing else is done on this thread until that is over.
	if t - (menu.closedAt or -9) < UI.QUIET then return end
	-- Keep the socket drained during menus and loading screens so nobody
	-- times out. Received data is only queued here.
	pcall(Net.pump)
	t = Net.now()
	pcall(keepStanding, t)

    -- This callback can run while maps are being torn down. Only queue notices.
    if Net.status~=hud.status then
        hud.status=Net.status
        if not Net.isActive() and Net.status~="Offline" and config.ShowHud~=false then
            Sync.connectionNotice={at=t,body=Net.status}
        else Sync.connectionNotice=nil end
    end
end

function UI.install()
	rom.gui.add_imgui(UI.lobbyWindow)
	rom.gui.add_always_draw_imgui(UI.alwaysDraw)
	rom.gui.add_to_menu_bar(function()
		if ImGui.BeginMenu("Online Co-op") then
			ImGui.Text(Net.status)
			if Net.role and ImGui.Button("Disconnect") then Net.stop() end
			ImGui.EndMenu()
		end
	end)
end

return UI
