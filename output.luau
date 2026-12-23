--!strict

export type Output = { last_message: string?, lines: { string }?, truncated: boolean?, source: string? }
export type Tap = { ok: boolean, error: string?, stop_reason: string?, seq: number, text: string, truncated: boolean?, result_path: string? }
export type Cursor = { surface_user: string?, message: string?, screen: { string }?, prompt: string, native_count: number?, native_text: string? }

local function agent_message(agent: AgentBlock?): string?
	if agent and type(agent.last_message) == "string" and agent.last_message ~= "" then
		return agent.last_message
	end
	return nil
end

local function screen_lines(cx: WindowCx, pane: number, limit: number, max_chars: number?): ({ string }?, number)
	local ok, block = pcall(function()
		return cx.session:read(pane, { lines = limit, max_chars = max_chars, scrollback = true })
	end)
	if ok and type(block) == "table" and (block.kind == "agent" or block.kind == "terminal") then
		return block.lines, block.more or 0
	end
	return nil, 0
end

local function text_parts(node: TspNode, parts: { string })
	local props = node.p
	if props then
		local roles = props.role
		if roles == "omp.assistant.abort" or roles == "omp.assistant.rewound-tag"
			or roles == "omp.thinking" or roles == "omp.turn.usage" or roles == "omp.tool.ask" then
			return
		end
		for _, key in ipairs({ "md", "markdown", "text", "t" }) do
			local value = props[key]
			if type(value) == "string" and value ~= "" then
				table.insert(parts, value)
				return
			end
		end
		local spans = props.spans or props.s
		if type(spans) == "table" then
			local line: { string } = {}
			for _, span in ipairs(spans) do
				if type(span) == "string" then
					table.insert(line, span)
				elseif type(span) == "table" and type(span.t or span.text) == "string" then
					table.insert(line, span.t or span.text)
				end
			end
			if #line > 0 then
				table.insert(parts, table.concat(line))
			end
		end
	end
	for _, child in ipairs(node.c or {}) do
		text_parts(child, parts)
	end
end

local function surface_turn(cx: WindowCx, pane: number): (string?, string?, boolean, boolean, TspNode?)
	local ok, tree = pcall(function()
		return cx.session:surface(pane, { nodes = 5000 })
	end)
	if not ok or type(tree) ~= "table" or not tree.main then
		return nil, nil, false, false, nil
	end
	local user: string? = nil
	local parts: { string } = {}
	local clipped = (tree.more or 0) > 0
	local after_ask = false
	local assistant: TspNode? = nil
	local function walk(node: TspNode)
		if (node.more or 0) > 0 then
			clipped = true
		end
		local role = node.p and node.p.role
		if role == "omp.user" then
			user = node.id
			assistant = nil
			after_ask = false
			table.clear(parts)
			return
		elseif role == "omp.tool.ask" or role == "omp.ask.card" then
			after_ask = true
			table.clear(parts)
			return
		elseif role == "omp.assistant" then
			assistant = node
			text_parts(node, parts)
			return
		end
		for _, child in ipairs(node.c or {}) do
			walk(child)
		end
	end
	walk(tree.main)
	return user, #parts > 0 and table.concat(parts, "\n\n") or nil, clipped, after_ask, assistant
end

-- Registered ACP has no tap. Tern can report "done" with a terminal warning before usage.
local function acp_stop(cx: WindowCx, pane: number, cursor: Cursor?): { [string]: any }?
	local user, text, _, _, assistant = surface_turn(cx, pane)
	if not assistant or not user or (cursor and user == cursor.surface_user) then return nil end
	local children = assistant.c or {}
	local last = children[#children]
	if last and last.p and last.p.role == "omp.turn.usage" then last = children[#children - 1] end
	if not last or not last.p then return nil end
	if last.p.role == "omp.assistant.abort" then
		return { ok = false, result = "interrupted", error = "worker interrupted", stop_reason = "cancelled",
			last_message = text, source = "surface" }
	end
	if last.p.role == "omp.notice.warning" and last.p.key == "warning" then
		local parts = {}
		text_parts(last, parts)
		return { ok = false, result = "failed", error = parts[1] or "ACP turn stopped with a warning",
			last_message = text, source = "surface" }
	end
	return nil
end

local function native_turn(cx: WindowCx, pane: number, cursor: Cursor?): (string?, number?, boolean?)
	local ok, messages = pcall(function()
		return cx.agents:transcript(pane, { last = 60 })
	end)
	if not ok then
		return nil
	end
	local parts: { string } = {}
	local after_ask = false
	for i = #messages, 1, -1 do
		local message = messages[i]
		if message.role == "user" then
			if cursor and message.text ~= cursor.prompt then
				return nil
			end
			local text = if #parts > 0 then table.concat(parts, "\n\n") else nil
			if cursor and cursor.native_count == #messages and cursor.native_text == text then
				return nil, #messages, after_ask
			end
			return text, #messages, after_ask
		end
		if message.role == "assistant" and not after_ask then
			for _, tool in ipairs(message.tools or {}) do
				if tool.role == "omp.tool.ask" or tool.name == "ask" then
					after_ask = true
					break
				end
			end
			if not after_ask and message.text ~= "" then
				table.insert(parts, 1, message.text)
			end
		end
	end
	return nil
end

local function added_lines(before: { string }, after: { string }): { string }
	-- Ignore changing composer and blank terminal padding when aligning consecutive captures.
	local function last_content(lines: { string }): number
		local index = #lines
		while index > 0 and lines[index]:match("^%s*$") do
			index -= 1
		end
		return index
	end
	local last_before = last_content(before)
	local last_after = last_content(after)
	local best = 0
	for start = math.max(1, last_before - last_after + 1), last_before do
		local count = last_before - start + 1
		if count > best then
			local same = true
			for i = 1, count do
				if before[start + i - 1] ~= after[i] then
					same = false
					break
				end
			end
			if same then
				best = count
				break
			end
		end
	end
	if last_before > 0 and best == 0 then
		-- Agent surfaces can redraw the visible footer. Match their common prefix.
		while best < math.min(last_before, last_after) and before[best + 1] == after[best + 1] do
			best += 1
		end
		if best == 0 then
			return {}
		end
	end
	local added: { string } = {}
	for i = best + 1, last_after do
		table.insert(added, after[i])
	end
	return added
end

local function prompt_position(lines: { string }, prompt: string): (number?, number)
	local prompt_lines = string.split(prompt:gsub("\r", ""):gsub("\n+$", ""), "\n")
	local position, count = nil, 0
	for first = 1, #lines - #prompt_lines + 1 do
		local matches = true
		for offset, line in ipairs(prompt_lines) do
			if lines[first + offset - 1] ~= line then
				matches = false
				break
			end
		end
		if matches then
			position = first + #prompt_lines
			count += 1
		end
	end
	return position, count
end

local function turn_lines(lines: { string }, cursor: Cursor): { string }
	if cursor.screen then
		local _, previous_count = prompt_position(cursor.screen, cursor.prompt)
		local next_index, next_count = prompt_position(lines, cursor.prompt)
		if next_index and next_count > previous_count then
			return { table.unpack(lines, next_index) }
		end
		lines = added_lines(cursor.screen, lines)
	end
	local next_index = prompt_position(lines, cursor.prompt)
	return if next_index then { table.unpack(lines, next_index) } else lines
end

-- The second result identifies a current ask even while its follow-up reply is pending.
local function read(cx: WindowCx, pane: number, family: string, agent: AgentBlock?, cursor: Cursor?, limit: number, raw_lines: boolean?): (Output, boolean?)
	if raw_lines then
		local lines, more = screen_lines(cx, pane, limit)
		return { lines = lines, truncated = more > 0, source = "scrollback" }
	end
	local message = agent_message(agent)
	if cursor and message == cursor.message then
		message = nil
	end
	local after_ask = false
	if family == "omp" then
		local transcript, _, transcript_ask = native_turn(cx, pane, cursor)
		after_ask = transcript_ask == true
		if transcript then
			return { last_message = transcript, source = "transcript" }, after_ask
		end
	end
	local needs_scrollback = not message or #message >= 1000 or message:match("…%s*$") ~= nil
	local user, full, clipped, surface_ask = surface_turn(cx, pane)
	local current_surface = not cursor or (user ~= nil and user ~= cursor.surface_user)
	if family == "omp" and (after_ask or (current_surface and surface_ask)) then
		if current_surface and surface_ask and not clipped and full then
			return { last_message = full, source = "surface" }, true
		end
		return {}, true
	end
	if full and current_surface and (family ~= "omp" or needs_scrollback)
		and (not message or #full > #message) and not clipped then
		return { last_message = full, source = "surface" }
	end
	if needs_scrollback then
		local lines, more = screen_lines(cx, pane, limit)
		if lines then
			if cursor then
				lines = turn_lines(lines, cursor)
			end
			local screen = table.concat(lines, "\n")
			if screen ~= "" and (not message or #screen > #message) then
				return { lines = lines, truncated = more > 0, source = "scrollback" }
			end
		end
	end
	return { last_message = message, truncated = message ~= nil and message:match("…%s*$") ~= nil, source = message and "agent" or nil }
end

local function decode_tap(raw: string): Tap?
	local parsed, record = pcall(tern.json.decode, raw)
	if parsed and type(record) == "table" and type(record.seq) == "number" and record.seq > 0
		and record.seq % 1 == 0 and type(record.text) == "string" then
		local reason = if type(record.stop_reason) == "string" then record.stop_reason else nil
		local success = record.ok == true and reason == "end_turn" and record.error == nil
		local err = if type(record.error) == "table" then record.error.message else record.error
		return { ok = success, stop_reason = reason, error = if success then nil else tostring(err or reason or "ACP turn failed"),
			seq = record.seq, text = record.text, truncated = record.truncated == true,
			result_path = if type(record.result_path) == "string" then record.result_path else nil }
	end
	return nil
end

local function read_tap(path: string): Tap?
	local ok, raw = pcall(tern.fs.read, path, 256 * 1024)
	return if ok then decode_tap(raw) else nil
end

return {
	read = read,
	acp_stop = acp_stop,
	screen_lines = screen_lines,
	read_tap = read_tap,
	decode_tap = decode_tap,
	capture = function(text: string, cursor: Cursor?): Output
		if not cursor then
			return {}
		end
		local lines = string.split(text:gsub("\r\n", "\n"):gsub("\n+$", ""), "\n")
		if not cursor.screen and not prompt_position(lines, cursor.prompt) then
			return {}
		end
		lines = turn_lines(lines, cursor)
		return if #lines > 0 then { lines = lines, source = "capture" } else {}
	end,
	cursor = function(cx: WindowCx, pane: number, family: string, agent: AgentBlock?, prompt: string): Cursor
		local user = surface_turn(cx, pane)
		local lines = screen_lines(cx, pane, 2000)
		local native, count
		if family == "omp" then
			native, count = native_turn(cx, pane, nil)
		end
		return { surface_user = user, message = agent_message(agent), screen = lines, prompt = prompt, native_count = count, native_text = native }
	end,
}
