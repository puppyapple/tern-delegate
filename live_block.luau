--!strict

local t = require("./i18n").text
local runtime = require("./runtime")
local view = require("./live_view")

type State = {
	token: string,
	locale: string,
	runtime_dir: string?,
	window: string?,
	raw: string?,
	frame: view.Frame?,
	cols: number,
	rows: number,
	reported_size: string?,
	geometry_timer: TimerHandle?,
	next_attach: number,
	deadline: number,
	polling: boolean,
	stopped: boolean,
}

local POLL_MS = 120
local ATTACH_MS = 3000
local TIMEOUT_MS = 20000
local FRAME_LIMIT = 1048576
local GEOMETRY_DEBOUNCE_MS = 30
local function send(state: State, cx: BlockCx, request: { [string]: any }, done: (boolean) -> ())
	local window = state.window
	local locale = state.locale
	if window == nil or not state.runtime_dir or not runtime.valid_token(state.token) then done(false); return end
	request.op = request.op or "panel.action"
	request.pane = cx.pane
	request.token = state.token
	local ok = pcall(tern.process.run, runtime.argv("local", "bridge.py", { "--live-call", window }),
		{ stdin = tern.json.encode(request), timeout_ms = 4500 }, function(result: ProcessResult)
			if state.stopped then return end
			local decoded, response = pcall(tern.json.decode, result.stdout)
			local success = result.status == 0 and decoded and type(response) == "table" and response.ok == true
			done(success)
			if not success and request.act then
				cx:toast("error", t(locale, "Live Panel action failed"),
					if decoded and type(response) == "table" then response.error else nil)
			end
		end)
	if not ok then
		if state.stopped then return end
		done(false)
		if request.act then cx:toast("error", t(locale, "Live Panel could not reach its window"), nil) end
	end
end

local report_size: (State, BlockCx, boolean?) -> ()

local function read_frame(state: State, cx: BlockCx): boolean
	local dir = state.runtime_dir
	if not dir or not runtime.valid_token(state.token) then return false end
	local ok, raw = pcall(tern.fs.read, dir .. "/live-frames/" .. state.token .. ".json", FRAME_LIMIT)
	if not ok then return false end
	if raw == state.raw then return true end
	local decoded, payload = pcall(tern.json.decode, raw)
	if not decoded or type(payload) ~= "table" or payload.pane ~= cx.pane or type(payload.window) ~= "string"
		or (state.window ~= nil and state.window ~= payload.window) or type(payload.frame) ~= "table" then
		return false
	end
	local first = state.frame == nil
	local was_floating = state.frame ~= nil and state.frame.floating
	local frame: view.Frame = payload.frame
	state.locale = if frame.locale == "zh" then "zh" else "en"
	state.window, state.raw, state.frame = payload.window, raw, frame
	state.deadline = tern.now() + TIMEOUT_MS
	if first or was_floating ~= frame.floating or state.reported_size == nil then report_size(state, cx, true) end
	return true
end

local function refresh_now(state: State, cx: BlockCx)
	if state.stopped then return end
	local last = state.raw
	if read_frame(state, cx) and state.raw ~= last then
		cx:render()
	end
end

local function push_size(state: State, cx: BlockCx)
	if not state.frame or state.frame.floating or state.cols < 1 or state.rows < 1 then return end
	local size = tostring(state.cols) .. "x" .. tostring(state.rows)
	if size == state.reported_size then return end
	state.reported_size = size
	send(state, cx, { cols = state.cols, rows = state.rows }, function(ok)
		if not ok then
			if state.reported_size == size then state.reported_size = nil end
		else
			refresh_now(state, cx)
		end
	end)
end

report_size = function(state: State, cx: BlockCx, immediate: boolean?)
	if state.geometry_timer then
		state.geometry_timer:cancel()
		state.geometry_timer = nil
	end
	if immediate then
		push_size(state, cx)
		return
	end
	state.geometry_timer = tern.timer(GEOMETRY_DEBOUNCE_MS, function()
		state.geometry_timer = nil
		if state.stopped then return end
		push_size(state, cx)
	end)
end

local function likely_flipped(state: State): boolean
	local frame = state.frame
	if not frame or frame.floating or frame.mode ~= "auto" then return false end
	if frame.direction == "down" then
		return state.cols >= 93
	end
	return state.cols <= 22 or state.rows > state.cols
end

local function poll(state: State, cx: BlockCx)
	if state.polling or state.stopped then return end
	state.polling = true
	local function tick()
		if state.stopped then
			state.polling = false
			return
		end
		local now = tern.now()
		local last = state.raw
		if read_frame(state, cx) then
			state.deadline = now + TIMEOUT_MS
			if state.raw ~= last then cx:render() end
			if state.frame and not state.frame.floating and not state.reported_size and not state.geometry_timer then
				report_size(state, cx)
			end
		elseif now >= state.deadline then
			state.polling = false
			state.raw, state.frame, state.reported_size = nil, nil, nil
			cx:render()
			return
		elseif now >= state.next_attach then
			state.next_attach = now + ATTACH_MS
			if state.window ~= nil then
				send(state, cx, { op = "panel.bind" }, function() end)
			else
				-- Like the picker, resolve a palette launch in the window showing this pane.
				pcall(function() cx:open("tern-tern-delegate://live-attach/" .. state.token .. "/" .. tostring(cx.pane)) end)
			end
		end
		tern.timer(POLL_MS, tick)
	end
	runtime.bootstrap("local", function(info, _fresh_cx)
		if state.stopped then return end
		state.runtime_dir = info.runtime_dir
		state.locale = if info.locale == "zh" then "zh" else "en"
		state.deadline = tern.now() + TIMEOUT_MS
		tern.timer(10, tick)
	end, function(message, _fresh_cx)
		if state.stopped then return end
		state.polling = false
		local locale = state.locale
		cx:toast("error", t(locale, "Live Panel could not start"), message)
		cx:render()
	end)
end

local block: BlockDef<State> = {
	init = function(cx, args)
		local token = args[1]
		local locale = if args[3] == "zh" then "zh" else "en"
		if token ~= nil and not runtime.valid_token(token) then
			error(t(locale, "Invalid Live Panel token"))
		end
		local from_window = token ~= nil
		local now = tern.now()
		local state: State = {
			locale = locale,
			token = token or tern.sha256(tostring(cx.pane) .. ":" .. tostring(now)
				.. ":" .. tostring(math.random())):sub(1, 32),
			window = if from_window then args[2] else nil,
			cols = cx.cols, rows = cx.rows, next_attach = now + (if from_window then ATTACH_MS else 0),
			deadline = now + TIMEOUT_MS, polling = false, stopped = false,
		}
		poll(state, cx)
		return state
	end,
	title = function(state)
		local locale = state.locale
		return t(locale, "Delegate Live")
	end,
	view = function(state)
		if state.frame then
			local main, dock = view.render(state.frame)
			return { main = main, dock = dock }
		end
		local locale = state.locale
		local message = if state.polling then t(locale, "Connecting to Delegate Live…")
			else t(locale, "Reconnect Live Panel")
		local props = if state.polling then {} else { actions = { click = "connect" } }
		return { main = tern.ui.col({ tern.ui.button(message, props) }) }
	end,
	resize = function(state, cols, rows, cx)
		state.cols, state.rows = cols, rows
		report_size(state, cx, likely_flipped(state))
	end,
	event = function(state, ev, cx)
		if state.stopped then return end
		if ev.ev ~= "action" or not ev.act then return end
		if ev.act == "connect" then
			state.next_attach, state.deadline = tern.now(), tern.now() + TIMEOUT_MS
			poll(state, cx)
			return
		end
		local frame = state.frame
		if not frame then return end
		send(state, cx, { act = ev.act, value = ev.value }, function(ok)
			if ok then refresh_now(state, cx) end
		end)
	end,
	unmount = function(state: State, cx: BlockCx)
		state.stopped = true
		state.polling = false
		if state.geometry_timer then
			state.geometry_timer:cancel()
			state.geometry_timer = nil
		end
	end,
}

return block
