--!strict
local M = {}

export type Field = { text: string, cursor: number, anchor: number }

local function normalize(text: string, multiline: boolean?): string
	if multiline then return (text:gsub("\r\n", "\n"):gsub("\r", "\n")) end
	return (text:gsub("[\r\n]+", " "))
end

function M.length(text: string): number
	local units = 0
	for _, cp in utf8.codes(text) do
		units += if cp > 65535 then 2 else 1
	end
	return units
end

function M.snap(text: string, at: number?, forward: boolean?): (number, number)
	local desired = math.max(0, at or 0)
	local units = 0
	for byte, cp in utf8.codes(text) do
		if units == desired then
			return units, byte
		end
		local next_units = units + (if cp > 65535 then 2 else 1)
		if next_units > desired then
			if forward then return next_units, byte + #utf8.char(cp) end
			return units, byte
		end
		units = next_units
	end
	return units, #text + 1
end

function M.replace(
	field: Field,
	from: number,
	to: number,
	insert: any,
	cursor: number?,
	multiline: boolean?
): boolean
	if type(insert) ~= "string" then
		return false
	end
	if not utf8.len(insert) then
		return false
	end
	local clean = normalize(insert, multiline)
	local a, b = math.min(from, to), math.max(from, to)
	local start, byte_a = M.snap(field.text, a, false)
	local _, byte_b = M.snap(field.text, b, b > a)
	if cursor and cursor > start and clean ~= insert then
		local units, offset = M.snap(insert, cursor - start, false)
		cursor += M.length(normalize(insert:sub(1, offset - 1), multiline)) - units
	end
	field.text = field.text:sub(1, byte_a - 1) .. clean .. field.text:sub(byte_b)
	field.cursor = M.snap(field.text, cursor or (start + M.length(clean)), false)
	field.anchor = field.cursor
	return true
end

function M.edit(field: Field, ev: UiEvent, multiline: boolean?): boolean
	local len = M.length(field.text)
	local from, to, cursor = ev.from, ev.to, ev.cursor
	if ev.len ~= len or type(from) ~= "number" or type(to) ~= "number" or type(cursor) ~= "number"
		or from % 1 ~= 0 or to % 1 ~= 0 or cursor % 1 ~= 0 or from < 0 or to < from or to > len or cursor < 0 then
		return false
	end
	return M.replace(field, from, to, ev.text, cursor, multiline)
end

local function move_vertical(text: string, unit_pos: number, dir: number): number
	-- Build list of lines with their UTF-16 start & end units
	local lines: { { s: number, e: number } } = {}
	local unit = 0
	local line_start = 0
	for _, cp in utf8.codes(text) do
		local w = if cp > 65535 then 2 else 1
		if cp == 10 then
			table.insert(lines, { s = line_start, e = unit })
			unit += w
			line_start = unit
		else
			unit += w
		end
	end
	table.insert(lines, { s = line_start, e = unit })

	local cur_line = 1
	for i, ln in ipairs(lines) do
		if unit_pos >= ln.s and unit_pos <= ln.e then
			cur_line = i
			break
		end
	end
	local target_line = cur_line + dir
	if target_line < 1 then
		return 0
	elseif target_line > #lines then
		return unit
	end
	local col = unit_pos - lines[cur_line].s
	local dst = lines[target_line]
	local desired = math.min(dst.e, dst.s + col)
	local snapped, _ = M.snap(text, desired, false)
	return snapped
end

function M.key(field: Field, key: Key, multiline: boolean?): boolean
	local name = key.name
	local anchor = field.anchor or field.cursor
	if (key.meta or key.ctrl) and name == "a" then
		field.anchor, field.cursor = 0, M.length(field.text)
		return true
	end
	if multiline and name == "enter" and key.shift then
		return M.replace(field, anchor, field.cursor, "\n", nil, true)
	end
	if multiline and (name == "up" or name == "down") then
		local next_cursor = move_vertical(field.text, field.cursor, if name == "up" then -1 else 1)
		field.cursor = next_cursor
		if not key.shift then
			field.anchor = next_cursor
		end
		return true
	end
	if name == "left" or name == "right" or name == "home" or name == "end" then
		local next_cursor: number
		if name == "home" then
			next_cursor = 0
		elseif name == "end" then
			next_cursor = M.length(field.text)
		elseif anchor ~= field.cursor and not key.shift then
			next_cursor = if name == "left" then math.min(anchor, field.cursor) else math.max(anchor, field.cursor)
		else
			next_cursor = M.snap(field.text, field.cursor + (if name == "left" then -1 else 1), name == "right")
		end
		field.cursor = next_cursor
		if not key.shift then
			field.anchor = next_cursor
		end
		return true
	end
	if name == "paste" and type(key.text) == "string" and key.text ~= "" then
		return M.replace(field, anchor, field.cursor, key.text, nil, multiline)
	end
	if key.meta or key.ctrl or key.alt then
		return false
	end
	if name == "backspace" or name == "delete" then
		local from, to = math.min(anchor, field.cursor), math.max(anchor, field.cursor)
		if from == to then
			if name == "backspace" then
				from = M.snap(field.text, from - 1, false)
			else
				to = M.snap(field.text, to + 1, true)
			end
		end
		return M.replace(field, from, to, "", nil, multiline)
	end
	if type(key.text) == "string" and key.text ~= "" then
		return M.replace(field, anchor, field.cursor, key.text, nil, multiline)
	end
	return false
end

return M
