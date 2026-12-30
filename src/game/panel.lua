-- Drawing for the mod's own panels: the game's fonts, icons and frame.
local Panel = {}
MP_Panel = Panel
Panel.mint, Panel.gold, Panel.grey = { 0.54, 1, 0.84, 1 }, { 1, 0.84, 0.52, 1 }, { 0.72, 0.76, 0.8, 1 }

-- A framed box centered on x, y. Everything drawn on it goes away with close().
function Panel.open(x, y, w, h, title, group)
	local p = { ids = {}, x = x, y = y, w = w, h = h, gen = MP_Sync.gen, room = CurrentRun and CurrentRun.CurrentRoom }
	local function node(name, dx, dy)
		local id = CreateScreenObstacle({ Name = name, Group = group or "HUD_Main", X = x + dx, Y = y + dy })
		p.ids[#p.ids + 1] = id
		return id
	end
	function p.rect(dx, dy, width, height, color, alpha)
		local id = node("rectangle01", dx, dy)
		SetScaleX({ Id = id, Fraction = width / 480 })
		SetScaleY({ Id = id, Fraction = height / 270 })
		SetColor({ Id = id, Color = color })
		SetAlpha({ Id = id, Fraction = alpha or 1 })
		return id
	end
	function p.text(dx, dy, value, size, color, align, raw)
        if MP_Texts and not raw then value = MP_Texts.t(value) end
		local id = node("BlankObstacle", dx, dy)
		CreateTextBox({ Id = id, Text = value, Font = MP_Texts and MP_Texts.font() or "P22UndergroundSCMedium", FontSize = size or 15, TextSymbolScale = MP_Party.PROMPT_SCALE,
			Color = color or { 1, 1, 1, 1 }, Justification = align or "Center", OutlineColor = { 0.02, 0.04, 0.06, 1 }, OutlineThickness = 2,
			ShadowColor = { 0, 0, 0, 1 }, ShadowOffset = { 0, 2 } })
		MP_Party.addPrompt(id, value)
		return id
	end
	function p.icon(dx, dy, animation, scale)
		local id = node("BlankObstacle", dx, dy)
		SetAnimation({ DestinationId = id, Name = animation })
		SetScale({ Id = id, Fraction = scale })
		return id
	end
	p.rect(0, 0, w, h, { 0.021, 0.052, 0.078, 1 }, 0.92)
	for _, v in ipairs({ -1, 1 }) do p.rect(0, v * h / 2, w, 2, Panel.gold, 0.88) end
	if title then
		p.icon(0, 32 - h / 2, "LocationBackingIrisDeathIn", 0.31 * w / 484)
		p.text(0, 35 - h / 2, title, 21, Panel.gold)
	end
	return p
end

function Panel.close(p)
	if not p then return end
	MP_Party.dropPrompts(p.ids)
	-- objects of an earlier map are gone, and their ids may be in use again
	if p.gen ~= MP_Sync.gen then return end
	for _, id in ipairs(p.ids) do pcall(Destroy, { Id = id }) end
end

-- True once per press of a control, for each panel that asks.
local held = {}
function Panel.pressed(who, control)
	local ok, down = pcall(IsControlDown, { Name = control })
	down = ok and down == true
	local hit = down and held[who .. control] == false
	held[who .. control] = down
	return hit
end

return Panel
