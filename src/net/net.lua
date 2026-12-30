-- UDP transport for Hades II Online Co-op.
--
-- Topology: host-relayed star. The host owns slot 1 and accepts up to 3
-- clients (slots 2..4). Clients talk only to the host; the host forwards
-- everything to the other clients and stamps the sender's slot in `from`.
--
-- Two channels:
--   * state  (unreliable, high rate)  - positions / hp, newest wins
--   * events (reliable, ordered)      - damage, kills, doors, deaths...
--
-- The transport never touches game objects. Received data is queued in
-- Net.inbox and drained by the game-thread tick (see game/sync.lua), so it is
-- safe to pump from the ImGui render callback.
--
-- A client that stops hearing from the host doesn't give up: it says hello
-- again for up to REJOIN_GIVEUP seconds and gets its old slot back. Every
-- handshake starts a new session; reliable messages carry its number, so
-- leftovers from before a reconnect are ignored.
--
-- Hosting, joining, refusals, timeouts and give-ups go to Net.onLog, so a
-- player's log says why a join failed.

local Net = {}

Net.PROTOCOL = 628          -- bump when peers on different versions can't play together
Net.MOD_VERSION = "0.9.41"
Net.MAX_PLAYERS = 4
Net.DEFAULT_PORT = 27777
Net.TIMEOUT = 30          -- seconds of silence before a peer is dropped
Net.RESEND = 0.25         -- reliable resend interval
Net.HELLO_INTERVAL = 0.5
Net.HELLO_GIVEUP = 20
Net.REJOIN_GIVEUP = 120   -- a client that lost the host keeps trying this long
Net.TAKEOVER_SILENCE = 10 -- a player rejoining from a new address may take over their silent old slot
Net.HEARTBEAT = 1.0
Net.MAX_BUFFERED = 1024   -- out-of-order reliable messages kept per link

local socket, Codec

Net.role = nil            -- nil | "host" | "client"
Net.status = "Offline"
Net.mySlot = nil
Net.players = {}          -- slot -> { name = string, ping = ms|nil }
Net.inbox = {}            -- { kind = "ev"|"st"|"join"|"leave", from = slot, msg = table }
Net.version = 0           -- bumps whenever the roster changes
Net.reconnecting = false  -- client: lost the host and saying hello again
Net.addresses = {}        -- host: this PC's IPv4 addresses, for friends to type
Net.onLog = nil           -- function(text), called for each network event worth keeping

local udp
local links = {}          -- host: slot -> link ; client: [1] -> host link
local addrToSlot = {}
local myName = "Player"
local helloStarted, lastHello, lastBeat = 0, 0, 0
local lastSendError       -- last sendto failure, shown if the handshake gives up
local sendErrorLogged     -- client: this handshake's first send failure is in the log
local prevSlot            -- client: the slot it had before it lost the host
local goneSent = {}       -- host: address -> when it was last told it isn't in the lobby
local logged = {}         -- key -> when that line was last logged

function Net.init(socketLib, codecLib)
	socket = socketLib
	Codec = codecLib
end

local function now()
	return socket.gettime()
end
Net.now = now

function Net.redactLog(text)
    local cleaned = tostring(text):gsub("%d+%.%d+%.%d+%.%d+", "[address]")
    cleaned = cleaned:gsub("%d%d%d%d%d%d%d%d%d%d%d%d%d%d%d%d%d+", "[id]")
    return (cleaned:gsub("[%c]", " "))
end

local function log(text)
    if Net.onLog then pcall(Net.onLog, Net.redactLog(text)) end
end

-- A refused hello comes back twice a second: log each kind once a minute.
local function logEvery(key, text)
	local t = now()
	if logged[key] and t - logged[key] < 60 then return end
	logged[key] = t
	log(text)
end

local function copy(t)
	local c = {}
	for k, v in pairs(t) do c[k] = v end
	return c
end

-- A client picks a new session number for every handshake.
local function newSession()
	local jitter = type(math.random) == "function" and math.random(0, 999) or 0
	return (math.floor(now() * 1000) + jitter) % 2147483647
end

local function newLink(ip, port, slot, sid)
	return {
		ip = ip, port = port, slot = slot, sid = sid,
		lastHeard = now(),
		sendSeq = 0, out = {}, outCount = 0,
		expect = 1, buf = {},
		ping = nil,
	}
end

local function push(kind, from, msg)
	Net.inbox[#Net.inbox + 1] = { kind = kind, from = from, msg = msg }
end

local function rawSend(link, msg)
	if udp and link then
		local ok, err = udp:sendto(Codec.encode(msg), link.ip, link.port)
		if not ok then lastSendError = err end
	end
end

local function relSend(link, msg)
	link.sendSeq = link.sendSeq + 1
	msg.r = link.sendSeq
	msg.sn = link.sid
	local data = Codec.encode(msg)
	link.out[link.sendSeq] = { data = data, t = now(), n = 0 }
	link.outCount = link.outCount + 1
	udp:sendto(data, link.ip, link.port)
end

local function relRecv(link, msg, deliver)
	-- sent before a reconnect, in a session that's over
	if msg.sn ~= link.sid then return end
	local seq = msg.r
	-- Out-of-window events must be retried after the missing prefix arrives.
    if type(seq) ~= "number" or seq >= link.expect + Net.MAX_BUFFERED then return end
    rawSend(link, { t = "ack", a = seq, sn = link.sid })
    if seq < link.expect then return end
	if seq == link.expect then
		msg.r, msg.sn = nil, nil
		deliver(msg)
		link.expect = link.expect + 1
		while link.buf[link.expect] do
			local m = link.buf[link.expect]
			link.buf[link.expect] = nil
			m.r, m.sn = nil, nil
			deliver(m)
			link.expect = link.expect + 1
		end
	elseif seq - link.expect < Net.MAX_BUFFERED then
		link.buf[seq] = msg
	end
end

local function setPlayers(p)
	Net.players = p
	Net.version = Net.version + 1
end

function Net.count()
	local n = 0
	for _ in pairs(Net.players) do n = n + 1 end
	return n
end

function Net.isActive()
	return Net.role ~= nil and Net.mySlot ~= nil
end

function Net.isHost()
	return Net.role == "host"
end

function Net.isReconnecting()
	return Net.role == "client" and Net.reconnecting == true
end

-- ---------------------------------------------------------------- host side

local function rosterMsg()
	local m = { t = "ev", e = "roster", from = 1 }
	for slot, p in pairs(Net.players) do
		m["n" .. slot] = p.name
		if p.ping then m["p" .. slot] = math.floor(p.ping) end
	end
	return m
end

local function broadcastRoster()
	Net.version = Net.version + 1
	for _, link in pairs(links) do
		relSend(link, rosterMsg())
	end
end

local function forget(slot)
	local link = links[slot]
	if link then addrToSlot[link.ip .. ":" .. link.port] = nil end
	links[slot] = nil
end

local function dropSlot(slot, why)
	if not links[slot] then return end
	forget(slot)
	local name = Net.players[slot] and Net.players[slot].name or ("P" .. slot)
	Net.players[slot] = nil
	push("leave", slot, { name = name, why = why })
	broadcastRoster()
	log(("P%d %s %s"):format(slot, name,
		why == "timed out" and ("timed out (nothing heard for " .. Net.TIMEOUT .. " s)") or why))
end

local function welcome(slot, cn)
	rawSend(links[slot], { t = "welcome", slot = slot, v = Net.PROTOCOL, c = cn })
end

-- The slot for a hello from a new address: the one the client says it had,
-- if that's free; a silent player's of the same name (their game restarted);
-- else the first free one.
local function pickSlot(msg, name)
	local want = tonumber(msg.ps)
	if want and want >= 2 and want <= Net.MAX_PLAYERS and not links[want] then return want, true end
	local t = now()
	for s, l in pairs(links) do
		if not Net.viaSteam and Net.players[s] and Net.players[s].name == name and t - l.lastHeard > Net.TAKEOVER_SILENCE then
			forget(s)
			return s, true
		end
	end
	for s = 2, Net.MAX_PLAYERS do
		if not links[s] then return s, false end
	end
	return nil
end

local function hostForwardState(fromSlot, msg)
	for slot, link in pairs(links) do
		if slot ~= fromSlot then rawSend(link, msg) end
	end
end

local function hostForwardEvent(fromSlot, msg)
	for slot, link in pairs(links) do
		if slot ~= fromSlot then relSend(link, copy(msg)) end
	end
end

local function hostHandle(msg, ip, port)
	local key = ip .. ":" .. port
	local slot = addrToSlot[key]

	if msg.t == "hello" then
		local name = tostring(msg.name or "Player"):sub(1, 24)
		if msg.v ~= Net.PROTOCOL then
			local theirs = msg.mv and tostring(msg.mv):sub(1, 16)
			local why = ("Different mod versions: the host has Online Co-op %s, you have %s. Everyone needs the same version")
				:format(Net.MOD_VERSION, theirs or "an older one")
			udp:sendto(Codec.encode({ t = "reject", why = why }), ip, port)
			logEvery("v" .. key, ("turned away %s at %s: they have Online Co-op %s (protocol %s), this lobby needs protocol %d")
				:format(name, key, theirs or "0.1.4 or older", tostring(msg.v), Net.PROTOCOL))
			return
		end
		local blocked = Net.partyBlock and Net.partyBlock()
		if blocked then
			udp:sendto(Codec.encode({ t = "reject", why = blocked }), ip, port)
			return
		end
		local cn = tonumber(msg.cn)
		if slot then
			if links[slot].sid == cn then
				welcome(slot, cn) -- our welcome got lost
				return
			end
			-- the same address started over (it lost us): new session, same slot
			links[slot] = newLink(ip, port, slot, cn)
			Net.players[slot] = { name = name }
			push("join", slot, { name = name, again = true })
			welcome(slot, cn)
			broadcastRoster()
			log(("%s reconnected from %s as P%d"):format(name, key, slot))
			return
		end
		local again
		slot, again = pickSlot(msg, name)
		if not slot then
			udp:sendto(Codec.encode({ t = "reject", why = "Lobby is full (4 players)" }), ip, port)
			logEvery("f" .. key, ("turned away %s at %s: the lobby is full"):format(name, key))
			return
		end
		links[slot] = newLink(ip, port, slot, cn)
		addrToSlot[key] = slot
		Net.players[slot] = { name = name }
		push("join", slot, { name = name, again = again or nil })
		welcome(slot, cn)
		broadcastRoster()
		log(("%s %s from %s as P%d"):format(name, again and "rejoined" or "joined", key, slot))
		return
	end

	if not slot then
		-- someone we dropped is still talking: tell them, so they say hello again at once
		if msg.t ~= "bye" and msg.t ~= "gone" and msg.t ~= "reject" then
			local t = now()
			if not goneSent[key] or t - goneSent[key] > 1 then
				goneSent[key] = t
				udp:sendto(Codec.encode({ t = "gone" }), ip, port)
				logEvery("g" .. key, key .. " isn't in the lobby but still sends; told it to say hello again")
			end
		end
		return
	end
	local link = links[slot]
	link.lastHeard = now()

	local t = msg.t
	if t == "ack" then
		if msg.sn == link.sid and link.out[msg.a] then
			link.out[msg.a] = nil
			link.outCount = link.outCount - 1
		end
	elseif t == "st" then
		msg.from = slot
		push("st", slot, msg)
		hostForwardState(slot, msg)
	elseif t == "ev" then
		relRecv(link, msg, function(m)
			m.from = slot
			push("ev", slot, m)
			hostForwardEvent(slot, m)
		end)
	elseif t == "hb" then
		rawSend(link, { t = "hbr", ts = msg.ts })
	elseif t == "hbr" then
		if msg.ts then
			link.ping = (now() - msg.ts) * 1000
			if Net.players[slot] then Net.players[slot].ping = link.ping end
		end
	elseif t == "bye" then
		dropSlot(slot, "left")
	end
end

-- -------------------------------------------------------------- client side

-- Lost the host (silence, or it says it dropped us): keep the socket and the
-- roster, and say hello again with the old slot in a new session.
local function startRejoin(why)
	local old = links[1]
	if not old then return end
	prevSlot = Net.mySlot or prevSlot
	Net.mySlot = nil
	Net.reconnecting = true
	links = { [1] = newLink(old.ip, old.port, 1, newSession()) }
	helloStarted, lastHello = now(), 0
	lastSendError, sendErrorLogged = nil, nil
	Net.status = "Reconnecting to host..."
	push("lost", 1, { why = why, name = Net.players[1] and Net.players[1].name })
	log(("lost the host (%s); trying to get back in for %d s"):format(
		why == "dropped" and "it had dropped us" or ("nothing heard for " .. Net.TIMEOUT .. " s"), Net.REJOIN_GIVEUP))
end

local function clientHandle(msg, ip, port)
	local link = links[1]
	if not link then return end
	if ip ~= link.ip or port ~= link.port then
		-- a host with several network cards can answer from another address
		logEvery("x" .. tostring(ip) .. ":" .. tostring(port), ("ignored a packet from %s:%s; the host is %s:%d")
			:format(tostring(ip), tostring(port), link.ip, link.port))
		return
	end
	link.lastHeard = now()

	local t = msg.t
	if t == "welcome" then
		-- a late welcome from an earlier hello has another session's number
		if not Net.mySlot and tonumber(msg.c) == link.sid then
			Net.mySlot = msg.slot
			local again = Net.reconnecting or nil
			Net.reconnecting = false
			prevSlot = nil
			Net.status = "Connected (P" .. msg.slot .. ")"
			push("join", msg.slot, { name = myName, self = true, again = again })
			log(("%s %s:%d as P%s after %.1f s"):format(again and "back in at" or "connected to",
				link.ip, link.port, tostring(msg.slot), now() - helloStarted))
		end
	elseif t == "gone" then
		if Net.mySlot then startRejoin("dropped") end
	elseif t == "reject" then
		Net.stop(true)
		local why = tostring(msg.why):sub(1, 200)
		-- 0.1.4 and older hosts only name their protocol number
		if why:find("host protocol", 1, true) then
			why = why .. ". You have Online Co-op " .. Net.MOD_VERSION .. ". Everyone needs the same version"
		end
		Net.status = "Rejected: " .. why
		log(("%s:%d turned us away: %s"):format(link.ip, link.port, why))
	elseif t == "ack" then
		if msg.sn == link.sid and link.out[msg.a] then
			link.out[msg.a] = nil
			link.outCount = link.outCount - 1
		end
	elseif t == "st" then
		push("st", msg.from, msg)
	elseif t == "ev" then
		relRecv(link, msg, function(m)
			if m.e == "roster" then
				local p = {}
				for s = 1, Net.MAX_PLAYERS do
					if m["n" .. s] then p[s] = { name = m["n" .. s], ping = m["p" .. s] } end
				end
				local old = Net.players
				setPlayers(p)
				for s, pl in pairs(old) do
					if not p[s] then push("leave", s, { name = pl.name, why = "left" }) end
				end
				for s, pl in pairs(p) do
					if not old[s] and s ~= Net.mySlot then push("join", s, { name = pl.name }) end
				end
			else
				push("ev", m.from, m)
			end
		end)
	elseif t == "hb" then
		rawSend(link, { t = "hbr", ts = msg.ts })
	elseif t == "hbr" then
		if msg.ts then link.ping = (now() - msg.ts) * 1000 end
	elseif t == "bye" then
		Net.stop(true)
		Net.status = "Host closed the session"
		log(("%s:%d closed the session"):format(link.ip, link.port))
	end
end

-- ------------------------------------------------------------------ public

local function openSocket(bindPort)
	-- IPv4 on purpose. On Windows, socket.udp() bound to "*" picks "::" first
	-- and LuaSocket makes IPv6 sockets IPv6-only, so a host never heard IPv4
	-- peers (LAN, Radmin, Tailscale, 127.0.0.1) and a client couldn't send to them.
	local s, err = (socket.udp4 or socket.udp)()
	if not s then return nil, err end
	s:settimeout(0)
	local ok, berr = s:setsockname("0.0.0.0", bindPort or 0)
	if not ok then
		s:close()
		return nil, berr
	end
	return s
end

local function isIPv4(s)
	return type(s) == "string" and s:match("^%d+%.%d+%.%d+%.%d+$") ~= nil
end

-- VPN addresses first: those are the ones friends elsewhere can reach.
local function addressRank(a)
	if a:match("^26%.") or a:match("^25%.") then return 1 end -- Radmin VPN, Hamachi
	local b = tonumber(a:match("^100%.(%d+)%."))
	if b and b >= 64 and b <= 127 then return 1 end -- Tailscale
	local c = tonumber(a:match("^172%.(%d+)%."))
	if a:match("^192%.168%.") or a:match("^10%.") or (c and c >= 16 and c <= 31) then return 2 end
	return 3
end

-- This PC's IPv4 addresses (all network cards, VPNs included), best first.
function Net.localAddresses()
	local list = {}
	local dns = socket and socket.dns
	if not (dns and dns.gethostname and dns.toip) then return list end
	local ok, hostname = pcall(dns.gethostname)
	if not ok or type(hostname) ~= "string" then return list end
	local ok2, ip, info = pcall(dns.toip, hostname)
	if not ok2 or not ip then return list end
	local all = type(info) == "table" and type(info.ip) == "table" and info.ip or { ip }
	local seen = {}
	for _, a in ipairs(all) do
		if isIPv4(a) and not a:match("^127%.") and not a:match("^169%.254%.") and not seen[a] then
			seen[a] = true
			list[#list + 1] = a
		end
	end
	table.sort(list, function(x, y)
		local rx, ry = addressRank(x), addressRank(y)
		if rx ~= ry then return rx < ry end
		return x < y
	end)
	return list
end

function Net.host(port, name, transport)
	local blocked = Net.partyBlock and Net.partyBlock()
	if blocked then
		if transport then transport:close() end
		Net.status = blocked
		log(blocked)
		return false, blocked
	end
	Net.stop()
	logged = {}
	port = tonumber(port) or Net.DEFAULT_PORT
	local s, err = transport, nil
 if not s then s,err=openSocket(port) end
	if not s then
		Net.status = "Could not open UDP port " .. port .. ": " .. tostring(err)
		log(Net.status)
		return false, Net.status
	end
	udp = s
	myName = tostring(name or "Host"):sub(1, 24)
	Net.role = "host"
	Net.mySlot = 1
	links, addrToSlot, goneSent = {}, {}, {}
	setPlayers({ [1] = { name = myName } })
	Net.viaSteam = transport ~= nil
 Net.status = transport and "Hosting on Steam" or "Hosting on UDP port " .. port
	push("join", 1, { name = myName, self = true })
	if transport then log(Net.status); return true end
 Net.addresses = Net.localAddresses()
	log(("hosting on UDP port %d (Online Co-op %s, protocol %d); this PC's addresses: %s"):format(port,
		Net.MOD_VERSION, Net.PROTOCOL, #Net.addresses > 0 and table.concat(Net.addresses, ", ") or "none found"))
	return true
end

function Net.join(address, port, name, transport)
	local blocked = Net.partyBlock and Net.partyBlock()
	if blocked then
		if transport then transport:close() end
		Net.status = blocked
		log(blocked)
		return false, blocked
	end
	Net.stop()
	logged = {}
	port = tonumber(port) or Net.DEFAULT_PORT
	address = tostring(address or ""):match("^%s*(.-)%s*$")
	-- "192.0.2.3:27777" pasted whole
	local a, p = address:match("^([^:]+):(%d+)$")
	if a then address, port = a, tonumber(p) end
	if address == "" then
		Net.status = "Type the host's address first (like 26.x.x.x on Radmin)"
		log(Net.status)
		return false, Net.status
	end
	local ip = address
	if not transport and not isIPv4(address) and socket.dns and socket.dns.toip then
		local resolved, err = socket.dns.toip(address)
		if not resolved then
			Net.status = "Could not find " .. address .. (err and (": " .. tostring(err)) or "")
			log(Net.status)
			return false, Net.status
		end
		ip = resolved
	end
	local s,err=transport,nil
 if not s then s,err=openSocket(0) end
	if not s then
		Net.status = "Could not open UDP socket: " .. tostring(err)
		log(Net.status)
		return false, Net.status
	end
	udp = s
	myName = tostring(name or "Player"):sub(1, 24)
	Net.role = "client"
	Net.mySlot = nil
	links = { [1] = newLink(ip, port, 1, newSession()) }
	setPlayers({})
	lastSendError, sendErrorLogged = nil, nil
	helloStarted = now()
	lastHello = 0
	Net.viaSteam = transport ~= nil
 if transport then Net.status="Connecting via Steam...";log(Net.status);return true end
 Net.status = "Connecting to " .. ip .. ":" .. port .. "..."
	log(("connecting to %s%s:%d (Online Co-op %s, protocol %d)"):format(ip == address and "" or (address .. " = "),
		ip, port, Net.MOD_VERSION, Net.PROTOCOL))
	return true
end

function Net.stop(silent)
	Net.viaSteam = false
 local was = Net.role
	if udp then
		if not silent then
			for _, link in pairs(links) do rawSend(link, { t = "bye" }) end
		end
		udp:close()
	end
	udp = nil
	Net.role = nil
	Net.mySlot = nil
	Net.reconnecting = false
	prevSlot = nil
	links, addrToSlot, goneSent = {}, {}, {}
	Net.addresses = {}
	setPlayers({})
	Net.status = "Offline"
	if was and Net.onPartyStop then Net.onPartyStop() end
	if was and not silent then log(was == "host" and "closed the lobby" or "disconnected") end
end

function Net.sendState(msg)
	if not Net.isActive() then return end
	msg.t = "st"
	if Net.role == "host" then
		msg.from = 1
		for _, link in pairs(links) do rawSend(link, msg) end
	else
		rawSend(links[1], msg)
	end
end

function Net.sendEvent(msg)
	if not Net.isActive() then return end
	msg.t = "ev"
	if Net.role == "host" then
		msg.from = 1
		for _, link in pairs(links) do relSend(link, copy(msg)) end
	else
		relSend(links[1], msg)
	end
end

function Net.pending()
	local n = 0
	for _, link in pairs(links) do n = n + link.outCount end
	return n
end

function Net.hostPing()
	return links[1] and links[1].ping
end

function Net.pump()
 if Net.steam then Net.steam.tick() end
	if not udp then return end
	local t = now()

	for _ = 1, 1024 do
		local data, ip, port = udp:receivefrom()
		if not data then
			-- "timeout" means the queue is empty. Windows reports ICMP
			-- "port unreachable" as a receive error; just keep draining.
			if ip == "timeout" or ip == nil then break end
		else
			local msg = Codec.decode(data)
			if msg and msg.t then
				if Net.role == "host" then
					hostHandle(msg, ip, port)
				elseif Net.role == "client" then
					clientHandle(msg, ip, port)
				end
				if not udp then return end
			end
		end
	end

	-- client handshake
	if Net.role == "client" and not Net.mySlot then
		local target = links[1].ip .. ":" .. links[1].port
		if t - helloStarted > (Net.reconnecting and Net.REJOIN_GIVEUP or Net.HELLO_GIVEUP) then
			local steam = Net.viaSteam
   local was = Net.reconnecting
			Net.stop(true)
			if was then
				Net.status = "Lost connection to host"
				log(("gave up getting back in to %s after %d s"):format(target, Net.REJOIN_GIVEUP))
			else
				Net.status = steam and "Steam host did not respond. Ask for a new invite." or "Could not reach host (check address, port forwarding or VPN)"
				if lastSendError then Net.status = Net.status .. "; send failed: " .. tostring(lastSendError) end
				log(("no answer from %s after %d s%s"):format(target, Net.HELLO_GIVEUP,
					lastSendError and ("; send failed: " .. tostring(lastSendError)) or ""))
			end
			return
		end
		if t - lastHello > Net.HELLO_INTERVAL then
			lastHello = t
			rawSend(links[1], { t = "hello", v = Net.PROTOCOL, mv = Net.MOD_VERSION, name = myName,
				cn = links[1].sid, ps = prevSlot })
			if lastSendError and not sendErrorLogged then
				sendErrorLogged = true
				log(("can't send to %s: %s"):format(target, tostring(lastSendError)))
			end
		end
		return
	end

	-- reliable resends (backing off while nothing comes back) + timeouts
	for slot, link in pairs(links) do
		for _, o in pairs(link.out) do
			if t - o.t > Net.RESEND * math.min(8, 1 + o.n) then
				o.t, o.n = t, o.n + 1
				udp:sendto(o.data, link.ip, link.port)
			end
		end
		if t - link.lastHeard > Net.TIMEOUT then
			if Net.role == "host" then
				dropSlot(slot, "timed out")
			else
				startRejoin("timed out")
				return
			end
		end
	end

	if t - lastBeat > Net.HEARTBEAT then
		lastBeat = t
		for _, link in pairs(links) do rawSend(link, { t = "hb", ts = t }) end
		if Net.role == "host" then
			local changed = false
			for slot, link in pairs(links) do
				if link.ping and Net.players[slot] then
					Net.players[slot].ping = link.ping
					changed = true
				end
			end
			if changed then broadcastRoster() end
		end
	end
end

function Net.drain()
	local q = Net.inbox
	Net.inbox = {}
	return q
end

MP_Net = Net
return Net
