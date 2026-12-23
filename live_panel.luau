--!strict

local t = require("./i18n").text
local runtime = require("./runtime")
local tsp = require("./tsp")
local view = require("./live_view")
local geometry = require("./live_layout")
local subagents = require("./subagents")
local subview = require("./subagents_view")

type Worker = view.Worker
type AgentRow = view.AgentRow
type Tool = view.Tool
type PaneMap = { [number]: PaneInfo }
type Root = { enabled: boolean, scope: view.Scope, floating: boolean?, mode: geometry.Mode? }
type FrameActions = { panes: { [number]: boolean }, workers: { [string]: number }, files: { [number]: FileRef } }
type FrameWriter = (token: string, payload: any) -> boolean
type Panel = {
	pane: number, root: number, anchor: number, tab: number, token: string, floating: boolean,
	dir: geometry.Direction, write_frame: FrameWriter, sig: string?, actions: FrameActions?,
	needs_size: boolean?,
}
type Sample = { tools: { Tool }, by_key: { [string]: Tool }, keys: { [Tool]: string }, last: number, dirty: boolean, depth: number, telemetry: string? }
type GitEntry = { code: string, ins: number, del: number }
type Repo = { root: string, branch: string?, files: { [string]: GitEntry }, next_poll: number, busy: boolean }
type Clock = { start: number, native: number }
type FileRef = { path: string, root: number, work: boolean }

export type Bridge = {
	policy_digest: (cx: WindowCx, root: number) -> string?,
	locale: (cx: WindowCx, root: number) -> string,
	frame_writer: (cx: WindowCx, pane: number) -> FrameWriter,
	root_at: (cx: WindowCx, pane: number?) -> number?,
	host_panes: (cx: WindowCx, root: number?) -> { number },
	workers: (cx: WindowCx, root: number?, allow_work: boolean) -> { Worker },
	authorize: (cx: WindowCx, root: number, done: (WindowCx?, boolean) -> ()) -> (),
	delegate: (cx: WindowCx, pane: number) -> (),
	worker_action: (cx: WindowCx, pane: number, action: string) -> (),
	focus_pane: ((cx: WindowCx, pane: number) -> ())?,
	modal_active: () -> boolean,
}

local KIND = "tern-delegate.live"
local ABOUT = "Tern Delegate Live Panel"
local function sub_about(locale: string): string
	return t(locale, "Tern Delegate subagent activity")
end

local function sub_title(locale: string): string
	return t(locale, "Delegate Subagent")
end
local CORNERS: { Corner } = { "br", "tr", "bl", "tl" }
local ACTIVE_TICK, IDLE_TICK = 450, 1200
local WORK_REFRESH_MS = 3000
local GIT_DUTY = 0.06
local MAX_MESSAGES, MAX_TOOLS = 24, 48
local GIT_FILE_CAP = 256
local TOOL_KINDS: { [string]: view.ToolKind } = {
	read = "read", read_file = "read", view_file = "read", read_notebook = "read",
	grep = "search", rg = "search", glob = "search", find = "search", search = "search", list_dir = "search",
	find_by_name = "search", grep_search = "search", list_directory = "search", search_files = "search",
	ast_grep = "search", search_code = "search", lsp = "search",
	edit = "edit", write = "edit", edit_file = "edit", write_file = "edit", write_to_file = "edit",
	replace_file_content = "edit", multi_replace_file_content = "edit", apply_patch = "edit",
	create_file = "edit", replace = "edit", notebook_edit = "edit",
	bash = "run", shell = "run", exec = "run", exec_command = "run", run_command = "run",
	terminal = "run", terminal_exec = "run", execute = "run",
}
local CHANGES = { modified = "M", added = "A", deleted = "D", renamed = "R", copied = "C",
	conflicted = "U", untracked = "?", typechange = "M", type_changed = "M" }

local function one_line(s: string, limit: number): string
	return tsp.clip_utf8_bytes((s:gsub("%s+", " ")), limit)
end

local function basename(path: string): string
	return path:match("([^/]+)/?$") or path
end

local function short_external(path: string): string
	local dir, base = path:match("([^/]+)/([^/]+)$")
	if not dir or not base then return basename(path) end
	if #dir <= 18 then return dir .. "/" .. base end
	return "…/" .. base
end

local function abs_path(path: string, cwd: string): string?
	if path == "" or path:find("[%z\r\n]") then return nil end
	if path:sub(1, 2) == "~/" then
		local home = tern.getenv("HOME")
		if not home then return nil end
		path = home .. path:sub(2)
	elseif path:sub(1, 1) ~= "/" then
		if cwd:sub(1, 1) ~= "/" or path:find("://", 1, true) then return nil end
		path = cwd .. "/" .. path
	end
	local parts: { string } = {}
	for part in path:gmatch("[^/]+") do
		if part == ".." then
			if #parts > 0 then table.remove(parts) end
		elseif part ~= "." then
			table.insert(parts, part)
		end
	end
	return if #parts > 0 then "/" .. table.concat(parts, "/") else nil
end

local function path_of(tool: { [string]: any }, cwd: string, target: string): string?
	local href = tool.href
	if type(href) == "string" and href:sub(1, 8) == "file:///" then
		local path = (href:sub(8):match("^[^#?]*") or ""):gsub("%%(%x%x)", function(hex)
			return string.char(tonumber(hex, 16) :: number)
		end)
		return abs_path(path, cwd)
	end
	local path_target = target:gsub(":[%d,%-+]+$", "")
	if tool.targetKind == "path" or tool.target_kind == "path" then return abs_path(path_target, cwd) end
	for _, data in ipairs({ tool, tool.metadata or false, tool.args or tool.arguments or tool.input or false }) do
		if type(data) == "table" then
			local path = data.path or data.file_path or data.filePath or data.AbsolutePath or data.TargetFile
			if type(path) == "string" then return abs_path(path, cwd) end
		end
	end
	if target:sub(1, 1) == "/" or target:sub(1, 2) == "./" or target:sub(1, 2) == "~/" then
		return abs_path(path_target, cwd)
	end
	return nil
end

local function tool_of(r: AgentRow, raw: { [string]: any }, seen: number): (Tool, string)
	local name = if type(raw.name) == "string" and raw.name ~= "tool" then raw.name
		elseif type(raw.title) == "string" then raw.title else "tool"
	local normalized = (name:lower():match("([%w_%-]+)$") or name:lower()):gsub("%-", "_")
	local state = if type(raw.status) == "string" then raw.status:lower() else ""
	local kind: view.ToolKind = TOOL_KINDS[normalized] or "other"
	local target = tsp.spans_to_text(raw.target)
	if target == "" then target = tsp.spans_to_text(raw.intent or raw.title) end
	target = target:match('toolSummary="([^"]+)"') or target
	local path = if kind == "read" or kind == "search" or kind == "edit" then path_of(raw, r.cwd, target) else nil
	if state == "error" or state == "failed" then kind = "error" end
	local ms = raw.took or raw.duration_ms
	local label = one_line(name, 48)
	local key = if type(raw.key) == "string" and raw.key ~= "" then raw.key
		elseif type(raw.id) == "string" and raw.id ~= "" then raw.id
		else label .. "|" .. one_line(target, 200) .. "|" .. tostring(path or "")
	return {
		pane = r.pane, hue = r.hue, kind = kind, name = label, target = one_line(target, 160),
		path = path, running = state == "running" or state == "pending",
		ms = if type(ms) == "number" and ms >= 0 and ms < math.huge then ms else nil, seen = seen,
	}, key
end

local function ingest(r: AgentRow, sample: Sample, messages: { AgentMessage }, now: number): { AgentMessage }
	local kept: { AgentMessage } = {}
	local tools: { Tool } = {}
	local by_key: { [string]: Tool } = {}
	local keys: { [Tool]: string } = {}
	local budget = MAX_TOOLS
	local oldest_running = 0
	for mi = #messages, 1, -1 do
		local message = messages[mi]
		local calls = message.tools
		local retained: { { [string]: any } } = {}
		for i = #calls, math.max(1, #calls - budget + 1), -1 do
			local raw = calls[i]
			local t, key = tool_of(r, raw, now - (#messages - mi) * MAX_TOOLS - (#calls - i))
			if t.running then oldest_running = #messages - mi + 1 end
			table.insert(retained, raw)
			if not by_key[key] then
				local old = sample.by_key[key]
				if old then t.seen = if old.running and not t.running then now else old.seen end
				by_key[key], keys[t] = t, key
				table.insert(tools, t)
			end
		end
		if #retained > 0 then
			local ordered: { { [string]: any } } = {}
			for i = #retained, 1, -1 do table.insert(ordered, retained[i]) end
			table.insert(kept, 1, { text = "", role = message.role, tools = ordered })
			budget -= #retained
		else
			table.insert(kept, 1, { text = "", role = message.role, tools = {} })
		end
		if budget <= 0 then break end
	end
	-- Keep previously seen tools for the loom and Living Files when the transcript tail advances.
	for i = #sample.tools, 1, -1 do
		if #tools >= MAX_TOOLS then break end
		local previous = sample.tools[i]
		local key = sample.keys[previous]
		if not by_key[key] then
			local retained: Tool = if previous.running then table.clone(previous) else previous
			retained.running = false
			by_key[key], keys[retained] = retained, key
			table.insert(tools, retained)
		end
	end
	table.sort(tools, function(a, b)
		if a.seen ~= b.seen then return a.seen < b.seen end
		if a.name ~= b.name then return a.name < b.name end
		return a.target < b.target
	end)
	sample.tools, sample.by_key, sample.keys, sample.depth = tools, by_key, keys, oldest_running
	return kept
end

local function rightmost(tree: TabTree, width: number): (number?, number)
	if tree.pane then return tree.pane, width end
	local left, right = tree[1], tree[2]
	if tree.split == "right" and right then
		return rightmost(right, width * (1 - (tree.ratio or 0.5)))
	elseif left then
		return rightmost(left, width)
	elseif right then
		return rightmost(right, width)
	end
	return nil, width
end

local function elapsed(clock: Clock): (number, number)
	local wall = tern.now() - clock.start
	return math.max(0, wall - clock.native), wall
end

local function near_budget(clock: Clock): boolean
	local lua, wall = elapsed(clock)
	return lua >= 32 or wall >= 80
end

local function git_entries(status: GitStatus): { [string]: GitEntry }
	local files: { [string]: GitEntry } = {}
	for _, side in ipairs({ "staged", "unstaged", "conflicts" }) do
		for i, f in ipairs(status[side] :: { GitFile }) do
			local entry: GitEntry = files[f.path] or { code = "", ins = 0, del = 0 }
			if side == "conflicts" then
				entry.code = "U"
			else
				local change = if side == "staged" then f.staged else f.unstaged
				local stat = if side == "staged" then f.staged_stat else f.unstaged_stat
				local code = if change then CHANGES[change:lower()] or change:sub(1, 1):upper() else "M"
				if entry.code == "" or code == "D" or (entry.code == "M" and code ~= "M") then entry.code = code end
				if stat then
					entry.ins += stat[1] or 0
					entry.del += stat[2] or 0
				end
			end
			files[f.path] = entry
			if i >= GIT_FILE_CAP then break end
		end
	end
	return files
end

local function new(bridge: Bridge)
	local roots: { [number]: Root } = {}
	local sizes: { [geometry.Direction]: number } = { right = 0.24, down = 0.35 }
	local preferred_corner: Corner? = nil
	local sub = subagents.new(nil)
	local key: string? = nil
	local subkey: string? = nil
	local panels: { [number]: Panel } = {}
	local auto_dirs: { [number]: geometry.Direction } = {}
	local panels_by_pane: { [number]: Panel } = {}
	local closing: { [number]: boolean } = {}
	local popout_parents: { [number]: number } = {}
	local samples: { [number]: Sample } = {}
	local finished: { [number]: "done" | "error" } = {}
	local snapshot: { root: number, cwd: string, at: number, digest: string?, workers: { [number]: Worker } }? = nil
	local guarded: { [number]: boolean } = {}
	local pending_auth: { root: number, cwd: string }? = nil
	local repos: { [string]: Repo } = {}
	local repo_paths: { [string]: string } = {}
	local repo_lookup: { [string]: number } = {}
	local file_ids: { [string]: number } = {}
	local last_file_id = 0
	local tick: TimerHandle? = nil
	local bounce: TimerHandle? = nil
	local stopped, syncing = false, false
	local wants_tick = false
	local last_cleared = -math.huge
	local lite_until, cooldown, sample_start = 0, 0, 1
	local last_lua, last_wall = 0, 0
	local tick_delay = ACTIVE_TICK
	local window_key = ""
	local last_anchor_pane: number? = nil
	local last_anchor_tab: number? = nil

	local sync: (WindowCx, boolean?) -> ()
	local schedule: (number) -> ()

	local function enter_lite(minimum: number?)
		cooldown = math.clamp(cooldown * 2, 3000, 30000)
		lite_until = tern.now() + math.max(cooldown, minimum or 0)
	end

	local function is_root_floating(root: number): boolean
		local prefs = roots[root]
		return prefs ~= nil and prefs.floating == true
	end

	local function set_root_floating(root: number, value: boolean)
		local prefs = roots[root]
		if prefs then
			prefs.floating = if value then true else nil
		end
	end

	local function save()
		if not key then return end
		local saved: { [string]: Root } = {}
		for id, prefs in pairs(roots) do saved[tostring(id)] = prefs end
		tern.kv.set(key, { roots = saved, sidebar_share = sizes.right, bottom_share = sizes.down, corner = preferred_corner })
	end

	local function sync_floating(cx: WindowCx, active: Panel)
		local info = cx.session:pane(active.pane)
		if not info then return end
		local live = info.floating == true
		if live ~= active.floating or live ~= is_root_floating(active.root) then
			if active.floating and not live then active.needs_size = true end
			active.floating = live
			set_root_floating(active.root, live)
			active.sig = nil
			save()
		end
	end

	local function close_pane(cx: WindowCx, pane: number)
		closing[pane] = true
		local ok, err = pcall(function() cx.layout:close(pane) end)
		if not ok then
			closing[pane] = nil
			tern.log.warn("tern-delegate close panel pane:", err)
		end
	end

	local function split_resized(cx: WindowCx, tab: number, split: number, ratio: number)
		local active = panels[tab]
		if not active or active.floating or active.needs_size then return end
		local layout = cx.session:layout(tab)
		if not layout then return end
		local _, _, divider = geometry.shares(layout.root, active.pane, 1, 1)
		if not divider or divider.id ~= split or divider.dir ~= active.dir then return end
		local share = divider.span * (if divider.first then ratio else 1 - ratio)
		if share <= 0 or share >= 1 or math.abs(sizes[active.dir] - share) < 0.003 then return end
		sizes[active.dir] = share
		save()
	end

	local function register_panel(entry: Panel)
		panels[entry.tab] = entry
		panels_by_pane[entry.pane] = entry
	end

	local function close_one(cx: WindowCx, active: Panel)
		if panels[active.tab] == active then panels[active.tab] = nil end
		if panels_by_pane[active.pane] == active then panels_by_pane[active.pane] = nil end
		active.write_frame(active.token, false)
		if next(panels) == nil then table.clear(file_ids) end
		if cx.session:pane(active.pane) then close_pane(cx, active.pane) end
	end

	local function close_root_panels(cx: WindowCx, root: number)
		local doomed: { Panel } = {}
		for _, entry in pairs(panels) do
			if entry.root == root then table.insert(doomed, entry) end
		end
		for _, entry in ipairs(doomed) do close_one(cx, entry) end
	end

	local function close_panel(cx: WindowCx)
		local doomed: { Panel } = {}
		for _, entry in pairs(panels) do table.insert(doomed, entry) end
		for _, entry in ipairs(doomed) do close_one(cx, entry) end
	end

	local function init(cx: WindowCx, legacy: any)
		local suffix = cx:window_key()
		window_key = suffix
		key = "live_panel_v1:" .. suffix
		subkey = if suffix == "" then "subagent_panes_v1" else "subagent_panes_v1:" .. suffix
		local raw = tern.kv.get(key :: string)
		if type(raw) == "table" then
			if type(raw.sidebar_share) == "number" and raw.sidebar_share > 0 and raw.sidebar_share < 1 then sizes.right = raw.sidebar_share end
			if type(raw.bottom_share) == "number" and raw.bottom_share > 0 and raw.bottom_share < 1 then sizes.down = raw.bottom_share end
			if table.find(CORNERS, raw.corner) then preferred_corner = raw.corner end
			if type(raw.roots) == "table" then
				for id, entry in pairs(raw.roots) do
					local root = tonumber(id)
					if root and type(entry) == "table" and cx.session:pane(root) then
						roots[root] = {
							enabled = entry.enabled == true,
							scope = if entry.scope == "all" then "all" else "tab",
							floating = if entry.floating == true then true else nil,
							mode = geometry.mode(entry.mode),
						}
					end
				end
			end
		elseif type(legacy) == "table" then
			for id, enabled in pairs(legacy) do
				local root = tonumber(id)
				if root and enabled == true and cx.session:pane(root) then roots[root] = { enabled = true, scope = "tab" } end
			end
			save()
		end
		sub = subagents.new(tern.kv.get(subkey :: string))
		for _, info in ipairs(cx.canvas:list()) do
			if info.owner == tern.plugin.id and (info.about == ABOUT or info.about == sub_about("en") or info.about == sub_about("zh")) then
				close_pane(cx, info.pane)
			end
		end
	end

	local function refocus(cx: WindowCx, explicit: boolean?)
		if bridge.modal_active() then return end
		local focused = cx.session:focused()
		local active = focused and panels_by_pane[focused]
		local parent: number? = nil
		if active then
			parent = if cx.session:tab_of(active.anchor) == active.tab then active.anchor else active.root
		elseif focused then
			parent = popout_parents[focused]
		end
		if parent and focused and cx.session:pane(parent) then
			local tab = cx.session:tab_of(focused)
			if explicit or (tab and cx.session:tab_of(parent) == tab) then cx.layout:focus(parent) end
		end
	end

	local function focus_event(cx: WindowCx, pane: number?)
		if bounce then bounce:cancel() end
		bounce = nil
		if pane and (panels_by_pane[pane] ~= nil or popout_parents[pane] ~= nil) then
			bounce = tern.timer(500, function(later)
				bounce = nil
				if later and later.session:focused() == pane then refocus(later) end
			end)
		else
			local tab = pane and cx.session:tab_of(pane)
			if pane ~= nil and pane == last_anchor_pane and tab ~= nil and tab == last_anchor_tab and panels[tab] ~= nil then
				return
			end
			sync(cx)
		end
	end

	local function refresh_work(cx: WindowCx, root: number?, panes: PaneMap, has_work: boolean, now: number)
		local cwd = root and panes[root] and panes[root].cwd
		if not root or not cwd or cwd == "" or not has_work then
			snapshot, pending_auth = nil, nil
			return
		end
		local previous = snapshot
		if previous and (previous.root ~= root or previous.cwd ~= cwd or previous.digest ~= bridge.policy_digest(cx, root)
			or now - previous.at >= WORK_REFRESH_MS * 2) then
			snapshot = nil
		end
		if snapshot and now - snapshot.at < WORK_REFRESH_MS then return end
		local pending = pending_auth
		if pending and pending.root == root and pending.cwd == cwd then return end
		local request = { root = root, cwd = cwd }
		pending_auth = request
		bridge.authorize(cx, root, function(later, allowed)
			if stopped or pending_auth ~= request then return end
			pending_auth = nil
			local visible: { [number]: Worker } = {}
			if later and allowed and bridge.root_at(later, later.session:focused()) == root then
				for _, worker in ipairs(bridge.workers(later, root, true)) do
					if worker.scope == "work" then visible[worker.pane] = worker end
				end
			end
			snapshot = { root = root, cwd = cwd, at = tern.now(), workers = visible,
				digest = if later then bridge.policy_digest(later, root) else nil }
			if later then sync(later, allowed) end
		end)
	end

	local function agents_for(cx: WindowCx, panes: PaneMap, root: number?, scope: view.Scope): ({ AgentRow }, { AgentRow })
		local locale = if root then bridge.locale(cx, root) else "en"
		local members: { [number]: boolean } = {}
		for _, pane in ipairs(bridge.host_panes(cx, root)) do members[pane] = true end
		local workers = bridge.workers(cx, root, false)
		local agents = cx.agents:list()
		local working: { [number]: boolean } = {}
		for _, a in ipairs(agents) do working[a.pane] = a.state == "working" end
		local has_work = false
		for _, w in ipairs(workers) do
			if w.scope == "work" and ((root and roots[root] and roots[root].enabled) or working[w.pane] or next(popout_parents)) then
				has_work = true
				break
			end
		end
		refresh_work(cx, root, panes, has_work, tern.now())
		local visible = snapshot and snapshot.workers
		local hidden: { [number]: boolean } = {}
		table.clear(guarded)
		for _, w in ipairs(workers) do
			if w.scope == "work" then
				guarded[w.pane] = true
				local cached = visible and visible[w.pane]
				if cached and cached.name == w.name and cached.cwd == w.cwd and cached.parent == w.parent then
					w.title = cached.title
					if w.queued == cached.queued then w.queue_preview = cached.queue_preview end
					w.wait_prompt = cached.wait_prompt
					if w.fault and cached.fault then w.fault = cached.fault end
				else
					hidden[w.pane] = true
					w.cwd = ""
					w.title = w.name
					w.queue_preview, w.wait_prompt = nil, nil
				end
			end
		end
		local all: { AgentRow } = {}
		local by_id: { [number]: AgentRow } = {}
		local function add(pane: number, title: string, cwd: string, state: string, w: Worker?)
			local row: AgentRow = { pane = pane, title = one_line(title, 120), cwd = if hidden[pane] then "" else cwd,
				state = state, worker = w, hue = pane % 6, private = hidden[pane] }
			by_id[pane] = row
			table.insert(all, row)
		end
		local by_worker: { [number]: Worker } = {}
		for _, w in ipairs(workers) do by_worker[w.pane] = w end
		for _, a in ipairs(agents) do
			local p, w = panes[a.pane], by_worker[a.pane]
			if p and members[a.pane] then
				add(a.pane, if w then w.title elseif p.title ~= "" then p.title else t(locale, "Agent"),
					a.cwd, if w and w.legacy then "legacy" else a.state, w)
			end
		end
		for _, w in ipairs(workers) do
			if not by_id[w.pane] and panes[w.pane] and members[w.pane] then
				add(w.pane, w.title, w.cwd, w.state or "starting", w)
			end
			local p = panes[w.parent]
			if p and members[w.parent] and not by_id[w.parent] then
				add(w.parent, p.title, p.cwd or "", if p.busy then "working" else "idle", nil)
			end
		end
		if root and members[root] and not by_id[root] and panes[root] then
			local p = panes[root]
			add(root, p.title, p.cwd or "", if p.busy then "working" else "idle", nil)
		end
		table.sort(all, function(a, b)
			if a.pane == root or b.pane == root then return a.pane == root end
			return a.pane < b.pane
		end)
		local selected: { AgentRow } = {}
		for _, r in ipairs(all) do
			if scope == "all" or r.pane == root or (r.worker and r.worker.parent == root) then
				table.insert(selected, r)
			end
		end
		return all, selected
	end

	local function driver(cx: WindowCx, now: number, clock: Clock?, deny_work: boolean?): subagents.Driver
		local function charge(started: number)
			if clock then clock.native += tern.now() - started end
		end
		return {
			open = function(record, previous, unlimited, overflow)
				local parent = record.parent_pane
				local tab = cx.session:tab_of(parent)
				if not tab then return nil end
				if previous and cx.session:tab_of(previous) ~= tab then previous = nil end
				local layout = cx.session:layout(tab)
				local width = layout and geometry.shares(layout.root, previous or parent, 1, 1)
				if not width then return nil end
				local target, dir, ratio = subagents.placement(parent, previous, width, unlimited)
				local locale = bridge.locale(cx, bridge.root_at(cx, parent) or parent)
				local body, dock = subview.render(record, false, overflow, now, locale)
				local started = tern.now()
				local opened, pane, why = pcall(function(): (number?, string?)
					return cx.canvas:open({ title = sub_title(locale), about = sub_about(locale), target = target,
						dir = dir :: Dir, ratio = ratio, focus = false, view = body, dock = dock })
				end)
				charge(started)
				if opened and pane then
					popout_parents[pane] = parent
				elseif why then
					tern.log.warn("tern-delegate Subagent Popout:", why)
				end
				return if opened then pane :: number? else nil
			end,
			update = function(pane, record, pinned, overflow)
				if cx.session:focused() == pane then return false end
				local parent = record.parent_pane
				if deny_work and guarded[parent] then return false end
				local locale = bridge.locale(cx, bridge.root_at(cx, parent) or parent)
				local body, dock = subview.render(record, pinned, overflow, now, locale)
				local started = tern.now()
				local ok, applied = pcall(function(): boolean
					if parent ~= popout_parents[pane] then
						local parent_info = cx.session:pane(parent)
						if not parent_info or parent_info.parked or parent_info.floating then return false end
						-- Clear the old tool content before the slot crosses to another parent.
						cx.canvas:set(pane, { view = { k = "col", c = {} }, dock = { k = "col", c = {} } })
						if not cx.layout:move(pane, parent, "down", { focus = false }) then return false end
					end
					cx.canvas:set(pane, { title = sub_title(locale), about = sub_about(locale), view = body, dock = dock })
					return true
				end)
				charge(started)
				if ok and applied then popout_parents[pane] = parent end
				return ok and applied == true
			end,
			close = function(pane)
				popout_parents[pane] = nil
				local started = tern.now()
				if cx.session:pane(pane) then close_pane(cx, pane) end
				charge(started)
			end,
			focus = function(parent)
				if guarded[parent] then
					bridge.worker_action(cx, parent, "tab")
				elseif cx.session:pane(parent) then
					cx.layout:focus(parent)
				end
			end,
		}
	end

	local function sample(cx: WindowCx, rows: { AgentRow }, shown: { [number]: boolean }, enabled: boolean, clock: Clock, now: number, fresh_work: boolean?)
		local sampled = 0
		for offset = 0, #rows - 1 do
			local i = (sample_start - 1 + offset) % #rows + 1
			local r = rows[i]
			local cache = samples[r.pane]
			local changed = cache and cache.dirty
			local due = not cache or now - cache.last >= (if r.state == "working" then 850 else 7000)
			local wants = shown[r.pane] or (enabled and (r.state == "working" or changed))
			if not r.private and (not guarded[r.pane] or fresh_work) and wants and (due or changed) and r.state ~= "exited" and r.state ~= "legacy" then
				local read_at = tern.now()
				local messages_read, messages = pcall(function()
					return cx.agents:transcript(r.pane, { last = if cache then math.clamp(cache.depth + 6, 8, MAX_MESSAGES) else 12 })
				end)
				clock.native += tern.now() - read_at
				local entry: Sample = cache or { tools = {}, by_key = {}, keys = {}, last = 0, depth = 0, dirty = false }
				entry.last, entry.dirty = now, false
				samples[r.pane] = entry
				if messages_read and type(messages) == "table" then
					local kept = ingest(r, entry, messages, now)
					if enabled then entry.depth = math.max(entry.depth, sub.observe(r.pane, r.title, r.hue, kept, now)) end
				end
				if shown[r.pane] and r.state == "working" and sampled == 0 and not near_budget(clock) then
					local before = tern.now()
					local context, effort = tsp.read_composer_telemetry(cx, r.pane)
					clock.native += tern.now() - before
					local locale = bridge.locale(cx, r.pane)
					entry.telemetry = if context or effort then table.concat({
						if context then context .. t(locale, " context") else "", if effort then " " .. effort .. t(locale, " thinking") else "",
					}) else nil
				end
				sampled += 1
				if sampled >= 6 or near_budget(clock) then
					sample_start = i % #rows + 1
					return
				end
			end
		end
		sample_start = 1
	end

	local function git(cx: WindowCx, agents: { AgentRow }, now: number, clock: Clock, fresh_work: boolean?)
		local started = 0
		local visited: { [string]: boolean } = {}
		for _, a in ipairs(agents) do
			local cwd = a.cwd
			if not a.private and (not guarded[a.pane] or fresh_work) and cwd:sub(1, 1) == "/" and not visited[cwd] then
				visited[cwd] = true
				local root = repo_paths[cwd]
				local repo = root and repos[root]
				if (repo_lookup[cwd] or 0) <= now then
					repo_lookup[cwd] = now + 60000
					local n = tern.now()
					local ok = pcall(function()
						cx.git:repo(cwd):next(function(found: GitRepo?, _err: string?, _later: WindowCx?)
							if stopped then return end
							repo_paths[cwd] = if found then found.root else nil :: any
							if found then
								local cached: Repo = repos[found.root] or { root = found.root, files = {}, next_poll = 0, busy = false }
								cached.branch = found.branch or (found.head and found.head:sub(1, 8))
								repos[found.root] = cached
							end
							schedule(0)
						end)
					end)
					clock.native += tern.now() - n
					if not ok then repo_lookup[cwd] = now + 60000 end
					started += 1
				end
				if repo and not repo.busy and repo.next_poll <= now then
					repo.busy = true
					local n = tern.now()
					local ok = pcall(function()
						cx.git:status(repo.root):next(function(status: GitStatus?, _err: string?, _later: WindowCx?)
							if stopped then return end
							repo.busy = false
							local done = tern.now()
							repo.next_poll = done + math.max(3500, (done - n) / GIT_DUTY)
							if status then repo.files = git_entries(status) end
							schedule(0)
						end)
					end)
					clock.native += tern.now() - n
					if not ok then repo.busy, repo.next_poll = false, now + 15000 end
					started += 1
				end
				if started >= 2 or near_budget(clock) then return end
			end
		end
	end

	local function living_files(rows: { AgentRow }, lite: boolean, root_pane: number, clock: Clock): ({ view.Repo }, { [number]: FileRef })
		local buckets: { [string]: { [string]: view.File } } = {}
		local workspace_scope: { [string]: boolean } = {}
		local files: { [number]: FileRef } = {}
		local function workspace(a: AgentRow): string
			return repo_paths[a.cwd] or a.cwd
		end
		local function file(bucket: { [string]: view.File }, path: string, root: string): view.File
			local found = bucket[path]
			if found then return found end
			local name = if path:sub(1, #root + 1) == root .. "/" then path:sub(#root + 2) else short_external(path)
			local created = { path = path, name = name, code = "", ins = 0, del = 0, hues = {}, id = 0 }
			bucket[path] = created
			return created
		end
		for _, a in ipairs(rows) do
			if near_budget(clock) then break end
			if not a.private and a.cwd ~= "" then
				local root = workspace(a)
				local old_bucket = buckets[root]
				local bucket: { [string]: view.File } = old_bucket or {}
				if not old_bucket then
					buckets[root] = bucket
					local repo = repos[root]
					if repo then
						for path, entry in pairs(repo.files) do
							local full = abs_path(path, root)
							if full then
								local f = file(bucket, full, root)
								f.code, f.ins, f.del = entry.code, entry.ins, entry.del
							end
						end
					end
				end
				if a.worker and a.worker.scope == "work" then workspace_scope[root] = true end
				for _, tool in ipairs(a.tools or {}) do
					local path = tool.path
					local read = tool.kind == "read" or tool.kind == "search"
					if path and (not read or tool.seen > last_cleared) then
						local f = file(bucket, path, root)
						if not table.find(f.hues, a.hue) and #f.hues < 4 then table.insert(f.hues, a.hue) end
					end
				end
			end
		end
		local order: { string } = {}
		for root in pairs(buckets) do table.insert(order, root) end
		table.sort(order)
		local sections: { view.Repo } = {}
		local remaining = if lite then 12 else 35
		local reads = if lite then 4 else 14
		for _, root in ipairs(order) do
			if near_budget(clock) then break end
			local rows_in_repo: { view.File } = {}
			for _, f in pairs(buckets[root]) do table.insert(rows_in_repo, f) end
			if #rows_in_repo == 0 and not repos[root] then continue end
			table.sort(rows_in_repo, function(a, b)
				if (a.code == "") ~= (b.code == "") then return a.code ~= "" end
				if #a.hues ~= #b.hues then return #a.hues > #b.hues end
				return a.name < b.name
			end)
			local selected: { view.File } = {}
			for _, f in ipairs(rows_in_repo) do
				if remaining == 0 then break end
				if f.code == "" then
					if reads == 0 then break end
					reads -= 1
				end
				local id = file_ids[f.path]
				if not id then
					last_file_id += 1
					id = last_file_id
				end
				f.id = id
				local existing = files[id]
				files[id] = { path = f.path, root = root_pane,
					work = workspace_scope[root] == true or (existing ~= nil and existing.work) }
				table.insert(selected, f)
				remaining -= 1
			end
			local repo = repos[root]
			table.insert(sections, { title = basename(root) .. (if repo and repo.branch then " · " .. repo.branch else ""),
				files = selected, hidden = #rows_in_repo - #selected })
			if #sections >= (if lite then 3 else 8) then break end
		end
		return sections, files
	end

	local function float_panel(cx: WindowCx, active: Panel, layout: TabLayout): boolean
		local occupied: { [Corner]: boolean } = {}
		for _, f in ipairs(layout.floats) do
			if f.pane ~= active.pane then occupied[f.corner] = true end
		end
		local corner: Corner? = preferred_corner
		if not corner or occupied[corner] then
			corner = CORNERS[1]
			for _, candidate in ipairs(CORNERS) do
				if not occupied[candidate :: Corner] then
					corner = candidate :: Corner
					break
				end
			end
		end
		local over: number? = active.anchor
		local width = geometry.shares(layout.root, active.anchor, 1, 1)
		if not width then over, width = rightmost(layout.root, 1) end
		if over == active.pane then over = active.anchor end
		local ok, err = cx.layout:float(active.pane, over, corner, {
			focus = false, size = { math.clamp(sizes.right / math.max(width or 1, 0.25), 0.32, 0.66), 0.82 },
		})
		if not ok then
			local locale = bridge.locale(cx, active.root)
			cx:toast("error", t(locale, "Could not float Live Panel"), err)
		end
		if ok and preferred_corner == nil then
			preferred_corner = corner
			save()
		end
		return ok
	end

	local function direction(root: number, tab: number): geometry.Direction
		local prefs = roots[root]
		if not prefs or prefs.floating or prefs.mode == "right" then return "right" end
		if prefs.mode == "bottom" then return "down" end
		return auto_dirs[tab] or "right"
	end

	local function restore_size(cx: WindowCx, active: Panel, dir: geometry.Direction): boolean
		if not geometry.restore(cx, active.tab, active.pane, dir, sizes[dir]) then return false end
		active.dir, active.sig, active.needs_size = dir, nil, nil
		return true
	end

	local function move_panel_dir(cx: WindowCx, active: Panel, dir: geometry.Direction): boolean
		if active.needs_size and restore_size(cx, active, dir) then return true end
		local layout = cx.session:layout(active.tab)
		if not layout then return false end
		local target: number? = nil
		if dir == "down" and geometry.shares(layout.root, active.anchor, 1, 1) then
			target = active.anchor
		else
			local function rightmost_other(tree: TabTree): number?
				if tree.pane then
					return if tree.pane ~= active.pane then tree.pane else nil
				end
				if tree.split == "right" then
					return rightmost_other(tree[2]) or rightmost_other(tree[1])
				end
				return rightmost_other(tree[1]) or rightmost_other(tree[2])
			end
			target = rightmost_other(layout.root)
		end
		if not target or target == active.pane then return false end
		local moved = cx.layout:move(active.pane, target, dir, { focus = false })
		if not moved then return false end
		active.needs_size = true
		return restore_size(cx, active, dir)
	end

	local function open_panel(cx: WindowCx, root: number, tab: number, anchor: number, dir: geometry.Direction): Panel?
		local layout = cx.session:layout(tab)
		if not layout then return nil end
		local target = rightmost(layout.root, 1)
		if dir == "down" and geometry.shares(layout.root, anchor, 1, 1) then target = anchor end
		if not target then return nil end
		local width, height = geometry.shares(layout.root, target, 1, 1)
		if not width or not height then return nil end
		local token = tern.sha256(window_key .. ":" .. tostring(tab) .. ":" .. tostring(tern.now())
			.. ":" .. tostring(math.random())):sub(1, 32)
		local pane = cx:new_block(KIND, { token, window_key, bridge.locale(cx, root) }, "beside", {
			target = target, dir = dir, focus = false,
			ratio = geometry.local_share(sizes[dir], if dir == "right" then width else height),
		})
		if not pane then
			tern.log.warn("tern-delegate could not open Delegate Live block")
			return nil
		end
		local opened: Panel = { pane = pane, root = root, tab = tab, anchor = anchor, token = token, dir = dir,
			floating = false, write_frame = bridge.frame_writer(cx, anchor) }
		register_panel(opened)
		if is_root_floating(root) then
			opened.floating = float_panel(cx, opened, layout)
			if not opened.floating then
				set_root_floating(root, false)
				save()
			end
		end
		return opened
	end

	local function render(cx: WindowCx, root: number, tab: number, anchor: number, scope: view.Scope, rows: { AgentRow },
		config: subagents.Config, lite: boolean, clock: Clock)
		local local_host = cx.hosts:current().kind == "local"
		local files: { view.Repo } = {}
		local refs: { [number]: FileRef } = {}
		if local_host then files, refs = living_files(rows, lite, root, clock) end
		if near_budget(clock) then return end
		local feed: { Tool } = {}
		for _, r in ipairs(rows) do
			local tools = r.tools
			if tools then
				local recent: { Tool } = {}
				for i = math.max(1, #tools - (if lite then 5 else 11)), #tools do
					table.insert(recent, tools[i])
					table.insert(feed, tools[i])
				end
				r.tools = recent
			end
		end
		table.sort(feed, function(x, y)
			if x.seen ~= y.seen then return x.seen > y.seen end
			if x.pane ~= y.pane then return x.pane < y.pane end
			return x.name < y.name
		end)
		for i = #feed, (if lite then 6 else 15), -1 do feed[i] = nil :: any end
		local dir = direction(root, tab) :: geometry.Direction
		local active: Panel? = panels[tab]
		if active and active.root ~= root then
			close_one(cx, active)
			active = nil
		elseif active and cx.session:tab_of(active.pane) == tab
			and (active.dir ~= dir or active.needs_size) and not active.floating then
			if not move_panel_dir(cx, active, dir :: geometry.Direction) then
				close_one(cx, active)
				active = nil
			end
		end
		active = active or open_panel(cx, root, tab, anchor, dir :: geometry.Direction)
		if not active then return end

		local actions: FrameActions = { panes = {}, workers = {}, files = refs }
		table.clear(file_ids)
		for id, file in pairs(refs) do file_ids[file.path] = id end
		for _, row in ipairs(rows) do
			if row.worker then
				actions.workers[row.worker.name] = row.pane
			else
				actions.panes[row.pane] = true
			end
		end

		local function publish(entry: Panel)
			local locale = bridge.locale(cx, root)
			local frame: view.Frame = {
				locale = locale,
				root = root, anchor = entry.anchor, scope = scope, mode = roots[root].mode or "auto",
				direction = entry.dir, floating = entry.floating,
				compact = entry.floating or (entry.dir == "right" and sizes.right <= 0.21),
				agents = rows, repos = files, feed = feed, popouts = config.enabled, limit = config.limit,
				health = "", lite = lite,
			}
			local signature = tern.json.encode(frame)
			if entry.sig == signature then return end
			frame.health = string.format(t(locale, "%.1f ms Lua · %.1f ms wall · %s"),
				last_lua, last_wall, if lite then t(locale, "lite") else t(locale, "rich"))
			if entry.write_frame(entry.token, { window = window_key, pane = entry.pane, frame = frame }) then
				entry.actions, entry.sig = actions, signature
			end
		end

		publish(active)
		for _, sibling in pairs(panels) do
			if sibling ~= active and sibling.root == root and not near_budget(clock) then publish(sibling) end
		end
	end

	local function prune_stale(cx: WindowCx, panes: PaneMap)
		local doomed: { Panel } = {}
		local closed_roots: { [number]: boolean } = {}
		for _, entry in pairs(panels) do
			local prefs = roots[entry.root]
			local alive = panes[entry.pane] ~= nil
			local root_alive = panes[entry.root] ~= nil
			local anchor_here = panes[entry.anchor] ~= nil and panes[entry.anchor].tab == entry.tab
			if not alive and root_alive and anchor_here and prefs and prefs.enabled and not closing[entry.pane] then
				prefs.enabled = false
				closed_roots[entry.root] = true
			end
			if not alive or not root_alive or not prefs or not prefs.enabled or not anchor_here then
				table.insert(doomed, entry)
			end
		end
		for _, entry in ipairs(doomed) do close_one(cx, entry) end
		if next(closed_roots) ~= nil then
			for closed_root in pairs(closed_roots) do
				close_root_panels(cx, closed_root)
			end
			save()
		end
	end

	local function update(cx: WindowCx, fresh_work: boolean?)
		local now = tern.now()
		local clock: Clock = { start = now, native = 0 }
		local focused = cx.session:focused()
		local focused_panel = focused and panels_by_pane[focused]
		local anchor = if focused_panel then focused_panel.anchor
			elseif focused and popout_parents[focused] then popout_parents[focused] else focused
		local root = bridge.root_at(cx, anchor)
		local tab = anchor and cx.session:tab_of(anchor)
		if root and anchor and tab then
			last_anchor_pane, last_anchor_tab = anchor, tab
		end
		local current = focused_panel or (tab and panels[tab])
		local preferences = root and roots[root]
		local want_panel = root ~= nil and tab ~= nil and anchor ~= nil and preferences ~= nil and preferences.enabled
		local config = sub.config()
		wants_tick = want_panel or next(panels) ~= nil or config.enabled or next(popout_parents) ~= nil
		if bridge.modal_active() then return end
		if current then sync_floating(cx, current) end
		local n = tern.now()
		local panes: PaneMap = {}
		for _, p in ipairs(cx.session:panes()) do panes[p.pane] = p end
		clock.native += tern.now() - n
		prune_stale(cx, panes)
		preferences = root and roots[root]
		want_panel = root ~= nil and tab ~= nil and anchor ~= nil and preferences ~= nil and preferences.enabled
		wants_tick = want_panel or next(panels) ~= nil or config.enabled or next(popout_parents) ~= nil
		if not wants_tick then return end
		local scope: view.Scope = if preferences then preferences.scope else "tab"
		local all, rows = agents_for(cx, panes, root, scope)
		tick_delay = IDLE_TICK
		for _, r in ipairs(all) do
			if r.private and samples[r.pane] then
				samples[r.pane], finished[r.pane] = nil, nil
				sub.parent_closed(r.pane, driver(cx, now, clock))
			end
			if r.state == "working" then tick_delay = ACTIVE_TICK end
		end
		local shown: { [number]: boolean } = {}
		if want_panel then
			for _, r in ipairs(rows) do shown[r.pane] = true end
		end
		local lite = now < lite_until
		if not lite and not near_budget(clock) then
			sample(cx, all, shown, config.enabled, clock, now, fresh_work)
		end
		if config.enabled or next(popout_parents) then
			local eligible: { [number]: boolean } = {}
			for _, a in ipairs(all) do
				local p = panes[a.pane]
				if a.state == "working" and p and p.tab and not p.floating and not p.parked
					and not a.private and not lite then eligible[a.pane] = true end
				if a.state ~= "working" and finished[a.pane] then
					sub.finish_parent(a.pane, finished[a.pane] :: "done" | "error", now)
					finished[a.pane] = nil
				end
			end
			sub.reconcile(now, eligible, driver(cx, now, clock), function() return near_budget(clock) end)
		end
		if want_panel and root and tab and anchor then
			local active = panels[tab]
			if active and active.root == root then active.anchor = anchor end
			if not lite and not near_budget(clock) and cx.hosts:current().kind == "local" then git(cx, rows, now, clock, fresh_work) end
			for _, r in ipairs(rows) do
				local s = samples[r.pane]
				if s and not r.private then r.tools, r.telemetry = s.tools, s.telemetry end
			end
			if near_budget(clock) and not lite then
				lite = true
			elseif not near_budget(clock) then
				render(cx, root, tab, anchor, scope, rows, config, lite, clock)
			end
		end
		last_lua, last_wall = elapsed(clock)
		if (not lite and near_budget(clock)) or (lite and now >= lite_until) then
			enter_lite(nil)
		elseif not lite then
			cooldown = 0
		end
	end

	schedule = function(delay)
		if stopped then return end
		if tick then
			if delay ~= 0 then return end
			tick:cancel()
		end
		tick = tern.timer(delay, function(cx)
			tick = nil
			if cx then sync(cx) end
		end)
	end

	sync = function(cx, fresh_work)
		if stopped or syncing or not key then return end
		syncing = true
		local ok, err = pcall(update, cx, fresh_work)
		syncing = false
		if not ok then
			enter_lite(nil)
			tern.log.warn("tern-delegate Live Panel:", err)
		end
		if wants_tick then
			local expires = sub.next_expiry()
			schedule(if expires then math.min(tick_delay, math.max(1, expires - tern.now())) else tick_delay)
		end
	end

	local function toggle(cx: WindowCx, root: number?, mode: string?): (boolean, boolean)
		if not root then return false, false end
		local existing = roots[root]
		local layout_mode = geometry.mode(mode) :: geometry.Mode?
		if layout_mode then
			roots[root] = { enabled = true, scope = if existing then existing.scope else "tab", mode = layout_mode :: geometry.Mode }
			if existing and existing.floating then close_root_panels(cx, root) end
			save()
			sync(cx)
			return true, false
		end
		if mode == "pip" or mode == "dock" then
			local want_float = mode == "pip"
			local was_float = existing ~= nil and existing.floating == true
			roots[root] = {
				enabled = true,
				scope = if existing then existing.scope else "tab",
				floating = if want_float then true else nil,
				mode = existing and existing.mode,
			}
			local has_mismatch = was_float ~= want_float
			if not has_mismatch then
				for _, entry in pairs(panels) do
					if entry.root == root and entry.floating ~= want_float then
						has_mismatch = true
						break
					end
				end
			end
			if has_mismatch then close_root_panels(cx, root) end
			save()
			sync(cx)
			return true, is_root_floating(root)
		end
		local enabled = if mode == "show" then true elseif mode == "hide" then false else not (existing and existing.enabled)
		roots[root] = {
			enabled = enabled,
			scope = if existing then existing.scope else "tab",
			floating = if existing and existing.floating == true then true else nil,
			mode = existing and existing.mode,
		}
		if not enabled then close_root_panels(cx, root) end
		save()
		sync(cx)
		return enabled, is_root_floating(root)
	end

	local function popouts(cx: WindowCx, mode: string?): subagents.Config
		local was_enabled = sub.config().enabled
		if mode == "limit" then
			sub.cycle_limit()
		elseif mode == "toggle" or mode == nil or (mode == "on" and not sub.config().enabled)
			or (mode == "off" and sub.config().enabled) then
			sub.toggle()
		end
		local config = sub.config()
		if config.enabled and not was_enabled then
			for _, entry in pairs(samples) do entry.dirty = true end
		end
		if subkey then tern.kv.set(subkey, config) end
		sync(cx)
		return config
	end

	local function attach(cx: WindowCx, pane: number, token: string): boolean
		if not runtime.valid_token(token) then return false end
		local info = cx.session:pane(pane)
		if not info or info.block ~= KIND then return false end
		local bound = panels_by_pane[pane]
		if bound then
			if bound.token ~= token then return false end
			bound.sig = nil
			schedule(0)
			return true
		end
		local tab = info.tab
		local layout = tab and cx.session:layout(tab)
		if not tab or not layout then return false end
		local anchor: number? = nil
		local focused = cx.session:focused()
		local host_panes = bridge.host_panes(cx, pane)
		local function try(candidate: number?)
			if candidate and table.find(host_panes, candidate) and cx.session:tab_of(candidate) == tab
				and bridge.root_at(cx, candidate) then anchor = candidate end
		end
		try(last_anchor_pane)
		if not anchor then try(focused) end
		if not anchor then
			for _, candidate in ipairs(host_panes) do
				try(candidate)
				if anchor then break end
			end
		end
		local root = anchor and bridge.root_at(cx, anchor)
		if not anchor or not root then
			-- Palette launches can create a tab containing only the block.
			local previous = last_anchor_pane
			local previous_root = previous and bridge.root_at(cx, previous)
			if not previous or not previous_root or not table.find(host_panes, previous) then return false end
			local destination = cx.session:tab_of(previous)
			local dir = destination and direction(previous_root, destination) :: geometry.Direction?
			if not dir or not cx.layout:move(pane, previous, dir :: geometry.Direction, { focus = false }) then return false end
			if cx.session:tab_of(pane) ~= destination then return false end
			return attach(cx, pane, token)
		end
		local prefs: Root = roots[root] or { enabled = true, scope = "tab" }
		roots[root] = prefs
		prefs.enabled = true
		if panels[tab] then close_one(cx, panels[tab]) end
		local current = cx.session:layout(tab) or layout
		local _, _, divider = geometry.shares(current.root, pane, 1, 1)
		local entry: Panel = { pane = pane, root = root, anchor = anchor, tab = tab, token = token,
			dir = if divider then divider.dir else "right", floating = info.floating == true, needs_size = true,
			write_frame = bridge.frame_writer(cx, pane) }
		register_panel(entry)
		if prefs.floating and not entry.floating then entry.floating = float_panel(cx, entry, current) end
		save()
		refocus(cx)
		schedule(0)
		return true
	end

	local function action(cx: WindowCx, panel_pane: number, token: string, act: string?, value: any,
		cols: number?, rows: number?): boolean
		if not runtime.valid_token(token) then return false end
		local active = panels_by_pane[panel_pane]
		if not active or active.token ~= token or not cx.session:pane(panel_pane) then return false end
		if cols and rows then
			if not active.floating then
				local layout = cx.session:layout(active.tab)
				if layout then
					local x, y = geometry.shares(layout.root, panel_pane, 1, 1)
					if x and y and x > 0 and y > 0 then
						local total_cols = math.round(cols / x)
						local total_rows = math.round(rows / y)
						local previous = auto_dirs[active.tab]
						auto_dirs[active.tab] = geometry.direction(total_cols, total_rows, previous == "down")
						local target_dir = direction(active.root, active.tab) :: geometry.Direction
						if auto_dirs[active.tab] ~= previous and target_dir ~= active.dir then
							sync(cx)
						end
					end
				end
			end
			return true
		end
		local actions = active.actions
		if not act or not actions then return false end
		if not value then
			local name, arg = act:match("^([^=]+)=(.+)$")
			if name then act, value = name, arg end
		end
		local pane = tonumber(value)
		if act == "focus" and pane and actions.panes[pane] then
			if pane == active.anchor then
				refocus(cx, true)
			elseif bridge.focus_pane then
				bridge.focus_pane(cx, pane)
			else
				cx.layout:focus(pane)
			end
			return true
		end
		local worker_pane = if type(value) == "string" then actions.workers[value] else nil
		if act == "worker:tab" and worker_pane then
			bridge.worker_action(cx, worker_pane, "tab")
			return true
		end
		if cx.session:focused() == panel_pane then refocus(cx) end
		if act == "refocus" then
			return true
		elseif act == "hide" then
			toggle(cx, active.root, "hide")
			return true
		elseif act == "scope" and (value == "tab" or value == "all") then
			roots[active.root].scope = value :: view.Scope
			save()
		elseif act == "placement" then
			sync_floating(cx, active)
			return toggle(cx, active.root, if active.floating then "dock" else "pip")
		elseif act == "layout" or act == "orientation" then
			local mode = geometry.mode(value)
			if not mode then return false end
			if cx.session:tab_of(active.pane) ~= active.tab then
				local dir = if mode == "auto" then auto_dirs[active.tab] or "right" elseif mode == "bottom" then "down" else "right"
				if not move_panel_dir(cx, active, dir :: geometry.Direction) then return false end
				cx.layout:focus(active.anchor)
			end
			return toggle(cx, active.root, mode)
		elseif act == "clear_reads" then
			last_cleared = tern.now()
		elseif act == "popouts" or act == "limit" then
			popouts(cx, if act == "limit" then "limit" else "toggle")
			return true
		elseif act == "delegate" and pane and (pane == active.root or actions.panes[pane]) then
			bridge.delegate(cx, pane)
		elseif act == "file" and pane and actions.files[pane] then
			local file = actions.files[pane]
			local function open(later: WindowCx)
				local current = active.actions
				local latest = current and current.files[pane]
				if panels_by_pane[active.pane] == active and active.token == token and latest and latest.path == file.path
					and latest.work == file.work and later.hosts:current().kind == "local"
					and bridge.root_at(later, later.session:focused()) == file.root then
					later:open(file.path, "beside", { focus = false })
				end
			end
			if file.work then
				bridge.authorize(cx, file.root, function(later, allowed) if later and allowed then open(later) end end)
			else
				open(cx)
			end
		elseif worker_pane then
			local verb = act:match("^worker:(%a[%a_]*)$")
			if not verb then return false end
			bridge.worker_action(cx, worker_pane, verb)
		else
			return false
		end
		sync(cx)
		return true
	end

	return {
		init = init, sync = function(cx: WindowCx) sync(cx) end, toggle = toggle, action = action, attach = attach, popouts = popouts,
		bridge_ready = function()
			for _, entry in pairs(panels) do entry.sig = nil end
			schedule(0)
		end,
		popout_action = function(cx: WindowCx, ev: CanvasAction): boolean
			if not popout_parents[ev.pane] then return false end
			if ev.act ~= "parent" then refocus(cx) end
			if ev.act == "more" and next(guarded) then
				local parent = popout_parents[ev.pane]
				local root = bridge.root_at(cx, parent)
				if not root then return false end
				bridge.authorize(cx, root, function(later, allowed)
					if not stopped and later and popout_parents[ev.pane] == parent
						and bridge.root_at(later, later.session:focused()) == root then
						sub.action(ev.pane, ev.act, tern.now(), driver(later, tern.now(), nil, not allowed))
					end
				end)
				return true
			end
			return sub.action(ev.pane, ev.act, tern.now(), driver(cx, tern.now()))
		end,
		refocus = refocus, focus_event = focus_event, close = close_panel,
		pane = function(pane_id: number?): Panel?
			if pane_id then return panels_by_pane[pane_id] end
			local _, first = next(panels)
			return first
		end,
		owner = function(pane: number?): number?
			local a = pane and panels_by_pane[pane]
			return if a then a.root else (pane and popout_parents[pane] or nil)
		end,
		aux_on_tab = function(cx: WindowCx, tab: number): number
			local count = 0
			for pane in pairs(panels_by_pane) do
				if cx.session:tab_of(pane) == tab then count += 1 end
			end
			for pane in pairs(popout_parents) do
				if cx.session:tab_of(pane) == tab then count += 1 end
			end
			return count
		end,
		before_move = function(cx: WindowCx, pane: number, destination: number?)
			local from_tab = cx.session:tab_of(pane)
			local a = from_tab and panels[from_tab]
			if a and a.tab ~= destination and a.anchor == pane then close_one(cx, a) end
		end,
		budget = function(ev: BudgetEvent)
			-- Tern can unwind the hook before it gets to reset its reentrancy guard.
			if ev.state == "paused" then
				syncing = false
				enter_lite(ev.paused_ms)
			else
				schedule(0)
			end
		end,
		split_resized = split_resized,
		float_moved = function(ev: FloatMovedEvent)
			local a = panels_by_pane[ev.pane]
			if not a then return end
			if ev.corner then preferred_corner = ev.corner end
			if ev.docked then
				a.floating = false
				a.needs_size = true
				set_root_floating(a.root, false)
			else
				a.floating = true
				set_root_floating(a.root, true)
			end
			a.sig = nil
			save()
			schedule(0)
		end,
		auto_open = function(root: number)
			if not roots[root] then
				roots[root] = { enabled = true, scope = "tab" }
				save()
			end
		end,
		is_open = function(root: number?): boolean
			for _, entry in pairs(panels) do
				if root == nil or entry.root == root then return true end
			end
			return false
		end,
		changed = function(pane: number, result: ("done" | "error")?)
			local entry = samples[pane]
			if entry then entry.dirty = true end
			if result and sub.config().enabled then finished[pane] = result end
			if next(panels) ~= nil or sub.config().enabled then schedule(0) end
		end,
		pane_closed = function(cx: WindowCx, pane: number): boolean
			if closing[pane] then
				closing[pane] = nil
				return true
			end
			if sub.pane_closed(pane) then
				popout_parents[pane] = nil
				schedule(0)
				return true
			end
			local a = panels_by_pane[pane]
			if a then
				close_one(cx, a)
				if roots[a.root] then roots[a.root].enabled = false end
				close_root_panels(cx, a.root)
				save()
				return true
			end
			samples[pane], finished[pane] = nil, nil
			sub.parent_closed(pane, driver(cx, tern.now()))
			local doomed: { Panel } = {}
			for _, entry in pairs(panels) do
				if entry.root == pane or entry.anchor == pane then table.insert(doomed, entry) end
			end
			for _, entry in ipairs(doomed) do close_one(cx, entry) end
			if roots[pane] then
				roots[pane] = nil
				save()
			end
			return false
		end,
		shutdown = function(cx: WindowCx?)
			stopped = true
			if tick then tick:cancel() end
			if bounce then bounce:cancel() end
			if not cx then return end
			close_panel(cx)
			for pane in pairs(popout_parents) do
				if cx.session:pane(pane) then close_pane(cx, pane) end
			end
		end,
	}
end

return { new = new }
