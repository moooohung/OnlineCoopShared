---@meta _
---@diagnostic disable: lowercase-global
-- Runs once when the game's scripts are loaded.

import 'game/texts.lua'
import 'net/steam.lua'
import 'game/patterns.lua'
import 'game/combat.lua'
import 'game/guard.lua'
import 'game/playerfx.lua'
import 'game/avatar.lua'
import 'game/pet.lua'
import 'game/raised.lua'
import 'game/party.lua'
import 'game/panel.lua'
import 'game/together.lua'
import 'game/effects.lua'
import 'game/builds.lua'
import 'game/gifts.lua'
import 'game/trade.lua'
import 'game/stats.lua'
import 'game/signal.lua'
import 'game/ring.lua'
import 'game/contract.lua'
import 'game/vows.lua'
import 'game/trials.lua'
import 'game/sync.lua'
import 'ui.lua'

MP_Sync.installHooks()

-- hosting, joining and why a join failed, in the log the players send us
MP_Net.onLog = function(text) MP_Sync.logLine('net: ' .. text) end
MP_Sync.logLine(('net: Online Co-op %s loaded (protocol %d)'):format(MP_Net.MOD_VERSION, MP_Net.PROTOCOL))
if MP_Net.steamFrom or MP_Net.steamProblem then
	MP_Sync.logLine('net: ' .. (MP_Net.steamProblem or ('Steam bridge from the ' .. MP_Net.steamFrom)))
end

if config.EnableOverlayUI ~= false then
	MP_UI.install()
else
	-- without the overlay the socket is only pumped while the game is unpaused
	MP_Net.TIMEOUT = 90
end

if config.AutoConnect == 'host' then
	MP_Net.host(config.HostPort, config.PlayerName)
elseif config.AutoConnect == 'join' then
	MP_Net.join(config.JoinAddress, config.HostPort, config.PlayerName)
end

public.Net = MP_Net
public.Sync = MP_Sync
