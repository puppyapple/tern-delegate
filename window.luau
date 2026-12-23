--!strict

local host_runtime = require("./runtime")
local i18n = require("./i18n")
local Service = {}
local output = require("./output")
local tsp = require("./tsp")
local direct_prompt = require("./direct_prompt")
local context = require("./context_mode")
local live_panel = require("./live_panel")
local live_view = require("./live_view")
local live_layout = require("./live_layout")

type Placement = "child_tab" | "tab" | "slot" | "park" | "float" | "split"
type ParentTarget = { host: string, session: number, cwd: string, command: string, pane_cwd: string? }
type CarlyOrigin = { host: string, session: number, pane: number }
type Worker = {
	name: string, title: string?, role: string, scope: string, family: string, cwd: string,
	pane: number, parent: number, session: number, command: string, fingerprint: string,
	placement: Placement, child_tab: number?, deferred: boolean?, skill: string?, active_turn: string?, legacy: boolean?,
	model_override: string?, preset_override: string?, effort_override: string?, readonly: boolean?, readonly_enforced: boolean?, no_subagents: boolean?,
	notify_parent: boolean?, turn_started_at: number?, last_elapsed_s: number?,
	tap_file: string?, tap_seq: number?, host_key: string?, goal_capable: boolean?, notify_target: ParentTarget?, notify_work_confirmed: boolean?,
}
type Result = { [string]: any }
type QueuedTurn = { request: Result, parent: number?, queued_at: number, notify_target: ParentTarget?, snapshot: string?, carly_session: number? }
type Responder = {
	done: (Result, WindowCx?) -> (),
	current: (WindowCx) -> boolean,
	wait_id: string?,
}
type DispatchOptions = {
	queued: QueuedTurn?, targeted: boolean?, notify_target: ParentTarget?, remote_seq: number?,
	responder: Responder, snapshot: string?, carly_session: number?,
}
type WaitingEpisode = {
	turn_id: string, timer: TimerHandle?, snippet: string?, parent_message: string?, sending: boolean?,
	answered: boolean?, answered_snippet: string?, recheck_timer: TimerHandle?,
}
type Fault = { summary: string, parent_message: string?, sending: boolean?, notify: boolean? }
type WorkerRuntime = {
	fault: Fault?, fault_timer: TimerHandle?, suppressed_fault: boolean?, answering: boolean?,
	wait_epoch: number?,
	pending_queue: { QueuedTurn }, interrupt_pending: QueuedTurn?, interrupt_timer: TimerHandle?,
	dispatching: QueuedTurn?, interrupted_turn: string?, idle_timer: TimerHandle?, waiting: WaitingEpisode?,
}
type Waiter = { timer: TimerHandle, return_on_waiting: boolean }
type Turn = {
	id: string, worker: Worker, cursor: output.Cursor?, waiters: { [string]: Waiter },
	complete: boolean, result: Result?, observed_idle: boolean?, native_text: string?, observing: boolean?, capturing: boolean?,
	notify_parent: boolean?, notify_target: ParentTarget?, notify_work_confirmed: boolean?, notified: boolean?,
	started_at: number?, first_turn: boolean?, tap_prev_seq: number?, recovered: boolean?,
}
type ParentNotice = {
	kind: "completion" | "delegation",
	worker: string,
	scope: string,
	parent: number,
	target: ParentTarget,
	cwd: string,
	work_confirmed: boolean?,
	turn_id: string,
	elapsed: string?,
	result_path: string?,
	message: string,
	created_at: number,
	attempts: number?,
}
type Snapshot = {
	queue_len: number,
	name: string, title: string?, role: string, scope: string, family: string, cwd: string, pane: number,
	state: string, parked: boolean, in_slot: boolean, model: string?, skill: string?,
	turn_id: string?, placement: Placement, readonly: boolean?, preset_override: string?, model_override: string?, effort_override: string?, no_subagents: boolean?,
}

local PREFIX = "↳ "
local LEGACY_TRAY_ABOUT = "Warm worker controls for this Tern window."
local MODAL_ABOUT = "Single-screen warm worker delegate modal for this Tern window."
local TERN_EXE = (function(): string
	local env_exe = tern.getenv("TERN_EXE")
	if type(env_exe) == "string" and env_exe ~= "" and tern.fs.exists(env_exe) then
		return env_exe
	end
	local home = tern.getenv("HOME")
	if type(home) == "string" and home ~= "" and tern.fs.exists(home .. "/.local/bin/tern") then
		return home .. "/.local/bin/tern"
	end
	return "tern"
end)()
local remote_sockets: { [string]: string } = {}
local tunnel_pending: { [string]: boolean } = {}
local DEFAULT_MS = 900000
local MAX_MS = 3600000
local placements = { child_tab = true, tab = true, slot = true, park = true, float = true, split = true }
local workers: { [string]: Worker } = {}
local runtime: { [number]: WorkerRuntime } = {}
local pump_worker: (WindowCx, Worker) -> ()
local MAX_QUEUE = 8
local MAX_PARENT_NOTICES = 16
local MAX_PARENT_DELIVERY_RETRIES = 3
local busy_modes = { reject = true, queue = true, interrupt = true }
local turns: { [number]: Turn } = {}
local completed: { [number]: { Turn } } = {}
local pending_notices: { [number]: { ParentNotice }? } = {}
local notice_retry_timers: { [number]: TimerHandle } = {}
local unbound_notices: { Result } = {}
local restoring: { [number]: boolean } = {}
local restore_checks: { [Worker]: string } = {}
local flushing_parent: { [number]: boolean } = {}
local reloaded_finished_turns: { Turn } = {}
local reloaded_active_turns: { Turn } = {}
local snapshots: { Snapshot } = {}
local snapshot_host: string? = nil
local slot: number? = nil
local panel: typeof(live_panel.new(nil :: any))
local acp_starting: { [number]: boolean } = {}
type Modal = {
	pane: number?,
	anchor: number,
	anchor_session: number,
	parent_cwd: string,
	nonce: string,
	parent: number,
	session: number,
	cwd: string,
	catalog: Result,
	host_key: string,
	host_ssh: string?,
	attached: boolean?, submitting: boolean?,
}
local modal: Modal? = nil
local modal_generation = 0
local pending_modal: number? = nil
local tree_collapsed = false
local state_key: string? = nil
local bridge: Child? = nil
local bridge_requests: { [string]: boolean } = {}
local bridge_rebind = false
local bridge_window_key = ""
local remote_tunnels: { [string]: Child } = {}
local remote_tunnel_timers: { [string]: TimerHandle } = {}
local remote_tunnel_delay: { [string]: number } = {}
local retry: TimerHandle? = nil
local restart_delay = 500
local unloading = false
local turn_number = 0

function Service.locale(host: string?): string
	local info = host_runtime.info(host or snapshot_host or "local")
	return if info and info.locale == "zh" then "zh" else "en"
end

local function tr(key: string, host: string?): string
	return i18n.text(Service.locale(host), key)
end

function Service.placement(value: any): Placement?
	if value == "right_slot" then return "slot" end
	if value == "parked" then return "park" end
	return if placements[value] then value :: Placement else nil
end

local function valid_ssh_alias(alias: any): boolean
	return type(alias) == "string" and alias ~= "local" and #alias <= 64 and alias:match("^[A-Za-z0-9][A-Za-z0-9._%-]*$") ~= nil
end

local function host_alias_for(host: ManagedHost?): (string, string?)
	if not host or host.kind ~= "remote" then
		return "local", nil
	end
	if valid_ssh_alias(host.name) then
		return host.name, host.name
	end
	return "remote:" .. tostring(host.id), nil
end

local function current_host(cx: WindowCx): (string, string?)
	local ok, host = pcall(function() return cx.hosts:current() end)
	if ok and type(host) == "table" then
		return host_alias_for(host :: ManagedHost)
	end
	return "remote:unknown", nil
end

local function worker_host_key(worker: Worker): string
	return if type(worker.host_key) == "string" and worker.host_key ~= "" then worker.host_key else "local"
end

local function supported_host(host_key: string): boolean
	return host_key == "local" or valid_ssh_alias(host_key)
end

local function worker_key(host: string, name: string): string
	return if host == "local" then name else host .. ":" .. name
end

local function worker_registered(worker: Worker): boolean
	return workers[worker_key(worker_host_key(worker), worker.name)] == worker
end

local function panes_for_host(cx: WindowCx, host_key: string): { number }?
	for _, host in ipairs(cx.hosts:list()) do
		if host_alias_for(host) == host_key and (host.kind == "local" or host.state == "connected") then
			return host.panes
		end
	end
	return nil
end

local function pane_on_host(cx: WindowCx, pane: number, host: string): boolean
	local panes = panes_for_host(cx, host)
	return panes ~= nil and table.find(panes, pane) ~= nil
end

local function host_for_pane(cx: WindowCx, pane: number): string?
	for _, host in ipairs(cx.hosts:list()) do
		if (host.kind == "local" or host.state == "connected") and table.find(host.panes, pane) then
			return (host_alias_for(host))
		end
	end
	return nil
end

local function posix_quote(value: string): string
	if value:match("^[%w_%-./:@+]+$") then
		return value
	end
	return "'" .. value:gsub("'", "'\\''") .. "'"
end

local run_host_python = host_runtime.run

local function save_state(): boolean
	if state_key then
		local persisted_queues: { [string]: Result } = {}
		local persisted_faults: { [string]: Result } = {}
		local persisted_notices: { [string]: any } = {}
		for name, worker in pairs(workers) do
			local st = runtime[worker.pane]
			if st and (#st.pending_queue > 0 or st.interrupt_pending) then
				persisted_queues[name] = {
					pane = worker.pane,
					turn_id = worker.active_turn,
					items = tern.json.array(st.pending_queue),
					replacement = st.interrupt_pending,
				}
			end
			if st and st.fault then
				persisted_faults[name] = { pane = worker.pane, summary = st.fault.summary, notify = st.fault.notify }
			end
		end
		for parent_pane, list in pairs(pending_notices) do
			if list and #list > 0 then
				persisted_notices[tostring(parent_pane)] = tern.json.array(list)
			end
		end
		local ok, err = pcall(function()
			tern.kv.set(state_key :: string, {
				workers = workers, slot = slot,
				tree_collapsed = tree_collapsed, queues = persisted_queues, faults = persisted_faults,
				notices = persisted_notices, unbound_notices = tern.json.array(unbound_notices),
			})
		end)
		if not ok then
			tern.log.warn("tern-delegate persist:", err)
		end
		return ok
	end
	return false
end

local function worker_runtime(worker: Worker): WorkerRuntime
	local state = runtime[worker.pane]
	if not state then
		state = { pending_queue = {} }
		runtime[worker.pane] = state
	end
	return state
end

local function queue_len(worker: Worker): number
	local state = runtime[worker.pane]
	return if state then #state.pending_queue + (if state.interrupt_pending then 1 else 0) else 0
end

local function clear_queue(worker: Worker): number
	local state = runtime[worker.pane]
	local count = queue_len(worker)
	if state then
		table.clear(state.pending_queue)
		state.interrupt_pending, state.dispatching = nil, nil
		if state.interrupt_timer then state.interrupt_timer:cancel() end
		state.interrupt_timer = nil
	end
	if count > 0 then
		save_state()
	end
	return count
end

local function clear_interrupt_settle(worker: Worker)
	local state = runtime[worker.pane]
	if state then
		state.interrupted_turn = nil
		if state.idle_timer then state.idle_timer:cancel() end
		state.idle_timer = nil
	end
end

local function clear_waiting(worker: Worker)
	local state = runtime[worker.pane]
	local episode = state and state.waiting
	if state and episode then
		state.waiting = nil
		if episode.timer then episode.timer:cancel() end
		if episode.recheck_timer then episode.recheck_timer:cancel() end
	end
end

local function agent_at(cx: WindowCx, pane: number): AgentBlock?
	for _, agent in ipairs(cx.agents:list()) do
		if agent.pane == pane then
			return agent
		end
	end
	return nil
end

local function worker_at(pane: number?): Worker?
	for _, worker in pairs(workers) do
		if worker.pane == pane then
			return worker
		end
	end
	return nil
end

local function tab_at(cx: WindowCx, id: number?): TabInfo?
	if id then
		for _, tab in ipairs(cx.session:tabs()) do
			if tab.id == id then
				return tab
			end
		end
	end
	return nil
end

local function parent_at(cx: WindowCx, pane: number?): number?
	if modal and pane == modal.pane then
		pane = modal.parent
	end
	pane = panel.owner(pane) or pane
	local worker = worker_at(pane)
	if worker then
		pane = worker.parent
	end
	local info = pane and cx.session:pane(pane)
	if info and not info.parked and not worker_at(pane) and not panel.owner(pane)
		and info.block ~= "tern-delegate.picker" and info.block ~= "tern-delegate.live" then
		return pane
	end
	return nil
end

local function parent_for(cx: WindowCx, worker: Worker): TabInfo?
	local tab = tab_at(cx, cx.session:tab_of(worker.parent))
	if tab and tab.session == worker.session then
		return tab
	end
	return nil
end

local function normalize_cwd(path: string?): string?
	if type(path) ~= "string" then return nil end
	local clean = path:gsub("/+$", "")
	if clean == "" then return "/" end
	if clean == "/private/tmp" or clean:sub(1, 13) == "/private/tmp/" then
		return clean:sub(9)
	end
	if clean == "/private/var" or clean:sub(1, 13) == "/private/var/" then
		return clean:sub(9)
	end
	return clean
end

function Service.bound_agent(cx: WindowCx, worker: Worker): AgentBlock?
	if not worker_registered(worker) or not pane_on_host(cx, worker.pane, worker_host_key(worker)) then return nil end
	local pane = cx.session:pane(worker.pane)
	if not pane or pane.kind ~= "agent" then return nil end
	local tab = tab_at(cx, cx.session:tab_of(worker.pane))
	if (tab and tab.session ~= worker.session) or (not tab and not pane.parked and not pane.floating) then return nil end
	local agent = agent_at(cx, worker.pane)
	return if agent and agent.command == worker.command and normalize_cwd(agent.cwd) == normalize_cwd(worker.cwd) then agent else nil
end

function Service.session_agent(cx: WindowCx, worker: Worker, host: string, session: number): AgentBlock?
	if worker.session ~= session or worker_host_key(worker) ~= host or worker.legacy or restoring[worker.pane] then
		return nil
	end
	local agent = Service.bound_agent(cx, worker)
	return if agent and agent.state ~= "exited" then agent else nil
end

function Service.has_layout_parent(cx: WindowCx, worker: Worker, host: string): boolean
	return pane_on_host(cx, worker.parent, host) and parent_at(cx, worker.parent) == worker.parent
		and parent_for(cx, worker) ~= nil
end

function Service.matches_launch(cx: WindowCx, worker: Worker, decision: Result): boolean
	local agent = Service.bound_agent(cx, worker)
	return agent ~= nil and agent.state ~= "exited" and agent.model == decision.observed_model
		and not worker.legacy and not restoring[worker.pane] and worker.scope == decision.scope
		and worker.role == decision.role and worker.cwd == decision.cwd and worker.fingerprint == decision.fingerprint
end

local function parent_target(cx: WindowCx, pane: number, host: string): ParentTarget?
	if not pane_on_host(cx, pane, host) then return nil end
	local agent = agent_at(cx, pane)
	local tab = tab_at(cx, cx.session:tab_of(pane))
	if not agent or agent.state == "exited" or not tab then return nil end
	local info = cx.session:pane(pane)
	return { host = host, session = tab.session, cwd = agent.cwd, command = agent.command or "", pane_cwd = info and info.cwd }
end

local function same_parent(a: ParentTarget?, b: ParentTarget): boolean
	return a ~= nil and a.host == b.host and a.session == b.session and a.cwd == b.cwd
		and a.command == b.command and a.pane_cwd == b.pane_cwd
end

local function valid_parent_target(target: any): boolean
	return type(target) == "table" and type(target.host) == "string" and supported_host(target.host)
		and type(target.session) == "number" and type(target.cwd) == "string" and type(target.command) == "string"
		and (target.pane_cwd == nil or type(target.pane_cwd) == "string")
end

local function valid_tap_path(host: string, path: any): boolean
	local dir = host_runtime.dir(host)
	if not dir or type(path) ~= "string" then return false end
	local leaf = path:match("/([a-f0-9]+)%.json$")
	return host_runtime.valid_token(leaf) and path == dir .. "/turns/" .. tostring(leaf) .. ".json"
end

local function remove_tap(worker: Worker)
	local path = worker.tap_file
	if not path or not valid_tap_path(worker_host_key(worker), path) then return end
	worker.tap_file = nil
	local host = worker_host_key(worker)
	if host == "local" then
		pcall(tern.fs.remove, path)
		-- The ACP process can still be publishing its last response while the pane closes.
		tern.timer(250, function()
			pcall(tern.fs.remove, path)
		end)
		return
	end
	local function remove_remote()
		pcall(function()
			run_host_python(host, "acp_tap.py", { "--remove", path }, { timeout_ms = 5000 }, function() end)
		end)
	end
	remove_remote()
	tern.timer(300, remove_remote)
end

local function reconcile_workers(cx: WindowCx): boolean
	local changed = false
	local active_host = current_host(cx)
	for key, worker in pairs(workers) do
		if not restoring[worker.pane] then continue end
		local host = worker_host_key(worker)
		local host_panes = panes_for_host(cx, host)
		if not host_panes then continue end
		local pane = cx.session:pane(worker.pane)
		local agent = agent_at(cx, worker.pane)
		local tab = tab_at(cx, cx.session:tab_of(worker.pane))
		local member = table.find(host_panes, worker.pane)
		local parent_member = table.find(host_panes, worker.parent)
		-- The window and agent inventories can arrive on different ticks at startup.
		if not member or not pane or not pane.kind or (pane.kind == "agent" and (not agent or not agent.command))
			or (parent_member and not cx.session:pane(worker.parent)) then continue end
		local valid = pane.kind == "agent"
			and agent and agent.command == worker.command and normalize_cwd(agent.cwd) == normalize_cwd(worker.cwd) and (not tab or tab.session == worker.session)
		if valid and not tab and not pane.parked and not pane.floating then continue end
		if valid and (not parent_member or not cx.session:tab_of(worker.parent)) then continue end
		if valid and parent_member and parent_for(cx, worker) then
			assert(agent)
			if worker.legacy then
				worker.active_turn, worker.notify_parent, worker.notify_target, worker.tap_file = nil, nil, nil, nil
				runtime[worker.pane] = nil
			elseif restore_checks[worker] ~= "verified" then
				if not restore_checks[worker] then Service.verify_restore(cx, worker) end
				continue
			end
			restore_checks[worker] = nil
			if not valid_tap_path(host, worker.tap_file) then worker.tap_file = nil end
			restoring[worker.pane] = nil
			changed = true
			local active_id = worker.active_turn
			if type(active_id) == "string" then
				if agent.state == "exited" then
					local result = { ok = false, result = "exited", error = "worker exited while the plugin reloaded",
						pane = worker.pane, name = worker.name, turn_id = active_id }
					local exited_turn: Turn = {
						id = active_id, worker = worker, waiters = {}, complete = true, result = result,
						notify_parent = worker.notify_parent == true, notify_target = worker.notify_target,
						notify_work_confirmed = worker.notify_work_confirmed == true, started_at = worker.turn_started_at,
						tap_prev_seq = worker.tap_seq, recovered = true,
					}
					turns[worker.pane] = exited_turn
					worker.active_turn = nil
					worker.notify_parent, worker.notify_target, worker.notify_work_confirmed = nil, nil, nil
					if exited_turn.notify_parent then
						table.insert(reloaded_finished_turns, exited_turn)
					end
				elseif agent.state == "idle" then
					local finished_turn: Turn = {
						id = active_id, worker = worker, waiters = {}, complete = true, result = nil,
						notify_parent = worker.notify_parent == true, notify_target = worker.notify_target,
						notify_work_confirmed = worker.notify_work_confirmed == true, started_at = worker.turn_started_at,
						tap_prev_seq = worker.tap_seq, recovered = true,
					}
					turns[worker.pane] = finished_turn
					table.insert(reloaded_finished_turns, finished_turn)
				else
					local active_turn: Turn = {
						id = active_id, worker = worker, waiters = {}, complete = false, result = nil,
						notify_parent = worker.notify_parent == true, notify_target = worker.notify_target,
						notify_work_confirmed = worker.notify_work_confirmed == true, started_at = worker.turn_started_at,
						tap_prev_seq = worker.tap_seq, recovered = true,
					}
					turns[worker.pane] = active_turn
					table.insert(reloaded_active_turns, active_turn)
				end
			end
			local st = runtime[worker.pane]
			if st and agent.state == "exited" then
				if queue_len(worker) > 0 then
					cx:toast("error", tr("Worker exited. Queued prompts cleared."), worker.name)
				end
				runtime[worker.pane] = nil
			end
		elseif host == active_host then
			restoring[worker.pane] = nil
			changed = true
			restore_checks[worker] = nil
			if slot == worker.pane then slot = nil end
			if queue_len(worker) > 0 then
				cx:toast("error", tr("Could not restore queued prompts"), worker.name)
			end
			runtime[worker.pane] = nil
			if valid then
				worker.legacy = true
				worker.active_turn, worker.notify_parent, worker.notify_target, worker.tap_file = nil, nil, nil, nil
			else
				workers[key] = nil
			end
		end
	end
	return changed
end

local function load_state(cx: WindowCx)
	local key = "window-v2:" .. cx:window_key()
	state_key = key
	local legacy_enabled: { [string]: boolean } = {}
	local active_host_key = current_host(cx)
	local ok, saved = pcall(tern.kv.get, key)
	if ok and type(saved) == "table" then
		for key_on_disk, row in pairs(if type(saved.workers) == "table" then saved.workers else {}) do
			if type(key_on_disk) == "string" and type(row) == "table" and type(row.name) == "string"
				and type(row.pane) == "number" and type(row.parent) == "number"
				and type(row.fingerprint) == "string" and type(row.command) == "string" and type(row.cwd) == "string"
				and type(row.role) == "string" and type(row.family) == "string" and type(row.session) == "number"
				and (row.scope == "personal" or row.scope == "work") and placements[row.placement]
			then
				local worker = row :: Worker
				local qualified_host, qualified_name = key_on_disk:match("^([^:]+):(.+)$")
				local host = if (not worker.host_key or worker.host_key == "") and qualified_host and qualified_name == worker.name
					then qualified_host else worker_host_key(worker)
				local key_for_host = worker_key(host, worker.name)
				local qualified_key = host .. ":" .. worker.name
				if (key_on_disk ~= worker.name and key_on_disk ~= qualified_key) or not supported_host(host) then continue end
				local previous = workers[key_for_host]
				if previous then
					if key_on_disk ~= key_for_host then continue end
					restoring[previous.pane], runtime[previous.pane] = nil, nil
				end
				worker.host_key = host
				worker.notify_work_confirmed = nil
				if not valid_parent_target(worker.notify_target) then worker.notify_target = nil end
				if type(worker.tap_seq) ~= "number" then worker.tap_seq = nil end
				workers[key_for_host] = worker
				restoring[worker.pane] = true
				local function saved_for_worker(entries: any): any
					if type(entries) ~= "table" then return nil end
					for _, candidate in ipairs({ key_on_disk, key_for_host, qualified_key, worker.name }) do
						local entry = entries[candidate]
						if type(entry) == "table" and entry.pane == worker.pane then return entry end
					end
					return nil
				end
				local fault = saved_for_worker(saved.faults)
				if type(fault) == "table" and fault.pane == worker.pane and type(fault.summary) == "string" then
					worker_runtime(worker).fault = { summary = tsp.clip_utf8_bytes(fault.summary, 1800), notify = fault.notify == true }
				end
				local queue = saved_for_worker(saved.queues)
				if type(queue) == "table" and queue.pane == worker.pane and queue.turn_id == worker.active_turn then
					local function restore_item(item: any): QueuedTurn?
						if type(item) ~= "table" or type(item.request) ~= "table" or item.request.name ~= worker.name
							or type(item.request.prompt) ~= "string" then return nil end
						local request: Result = table.clone(item.request)
						request._host = host
						request.work_confirmed = nil
						return { request = request, parent = worker.parent,
							snapshot = if type(item.snapshot) == "string" then item.snapshot else nil,
							carly_session = if item.carly_session == worker.session then worker.session else nil,
							notify_target = if valid_parent_target(item.notify_target) then item.notify_target else nil,
							queued_at = if type(item.queued_at) == "number" then item.queued_at else os.time() }
					end
					local st = worker_runtime(worker)
					st.interrupt_pending = restore_item(queue.replacement)
					for _, item in ipairs(if type(queue.items) == "table" then queue.items :: { any } else {}) do
						if #st.pending_queue >= MAX_QUEUE then break end
						local restored = restore_item(item)
						if restored then table.insert(st.pending_queue, restored) end
					end
				end
			end
		end
		reconcile_workers(cx)

		local previous_slot = type(saved.slot) == "number" and worker_at(saved.slot) or nil
		if previous_slot then
			local parent = parent_for(cx, previous_slot)
			if parent and cx.session:tab_of(previous_slot.pane) == parent.id then
				slot = previous_slot.pane
			end
		end
		if type(saved.tray_enabled_by_parent) == "table" then
			for raw_parent, on in pairs(saved.tray_enabled_by_parent :: { [any]: any }) do
				local parent_id = tonumber(raw_parent)
				if parent_id and on == true and cx.session:pane(parent_id) then
					legacy_enabled[tostring(parent_id)] = true
				end
			end
		elseif saved.tray_enabled == true then
			for _, worker in pairs(workers) do
				legacy_enabled[tostring(worker.parent)] = true
			end
		end
		tree_collapsed = next(workers) ~= nil and saved.tree_collapsed == true
		if type(saved.unbound_notices) == "table" then
			unbound_notices = saved.unbound_notices
		end
		if type(saved.notices) == "table" then
			for raw_parent, raw_list in pairs(saved.notices :: { [any]: any }) do
				local parent_pane = tonumber(raw_parent)
				if parent_pane and type(raw_list) == "table" then
					local restored: { ParentNotice } = {}
					for _, item in ipairs(raw_list :: { any }) do
						if #restored >= MAX_PARENT_NOTICES then break end
						if type(item) == "table" and (item.kind == "completion" or item.kind == "delegation")
							and type(item.worker) == "string" and (item.scope == "personal" or item.scope == "work")
							and type(item.turn_id) == "string" and type(item.cwd) == "string"
							and type(item.message) == "string" and item.message ~= "" and item.parent == parent_pane
							and valid_parent_target(item.target) then
							local restored_notice: ParentNotice = {
								kind = item.kind, worker = item.worker, scope = item.scope,
								parent = parent_pane, target = item.target, cwd = item.cwd,
								work_confirmed = false, turn_id = item.turn_id,
								elapsed = if type(item.elapsed) == "string" then item.elapsed else nil,
								result_path = if type(item.result_path) == "string" then item.result_path else nil,
								message = item.message,
								created_at = if type(item.created_at) == "number" then item.created_at else os.time(),
							}
							table.insert(restored, restored_notice)
						elseif type(item) == "table" and type(item.worker) == "string" then
							table.insert(unbound_notices, item)
							cx:toast("error", tr("Manually restore the main agent notification · ") .. item.worker, tr("Original session details missing"))
						end
					end
					if #restored > 0 then pending_notices[parent_pane] = restored end
				end
			end
		end
	end
	-- Canvas panes persist independently of the VM.
	local tray_prefix = LEGACY_TRAY_ABOUT .. cx:window_key()
	for _, canvas in ipairs(cx.canvas:list()) do
		if canvas.owner == "tern-delegate"
			and (canvas.about:sub(1, #tray_prefix) == tray_prefix or canvas.about == MODAL_ABOUT .. cx:window_key())
		then
			cx.layout:close(canvas.pane)
		end
	end
	local legacy_workers = tern.kv.get("workers")
	if type(legacy_workers) == "table" then
		for name, row in pairs(legacy_workers) do
			if type(name) == "string" and not workers[worker_key(active_host_key, name)] and type(row) == "table" and type(row.pane) == "number"
				and type(row.parent_pane) == "number" and type(row.command) == "string" and row.command ~= "" then
				local pane = cx.session:pane(row.pane)
				local agent = agent_at(cx, row.pane)
				local parent = tab_at(cx, cx.session:tab_of(row.parent_pane))
				local own_tab = tab_at(cx, cx.session:tab_of(row.pane))
				if pane and pane.kind == "agent" and agent and agent.command == row.command and parent
					and (not own_tab or own_tab.session == parent.session) and not worker_at(row.pane) then
					-- Older metadata predates scope authorization. Allow explicit cleanup only.
					workers[worker_key(active_host_key, name)] = {
						name = name, host_key = active_host_key, role = "legacy", scope = "work", family = "legacy", cwd = agent.cwd,
						command = row.command, fingerprint = "legacy", pane = row.pane, parent = row.parent_pane,
						session = parent.session, placement = "split", legacy = true,
					}
				end
			end
		end
	end
	local legacy = tern.kv.get("tray_pane")
	local canvas = if type(legacy) == "number" then cx.canvas:get(legacy) else nil
	if canvas and canvas.owner == "tern-delegate" and canvas.about == "Horizontal Warm Workers Tray docked below the main agent pane." then
		cx.layout:close(canvas.pane)
	end
	panel.init(cx, legacy_enabled)
end

-- Picker, worker-tabs, live-panel, and subagent styles live in manifest `styles` (plugin.toml)
-- so they sync to remote clients (including iOS and web tabs) as well as local desktop windows.


local function short_text(value: string, limit: number): string
	local one = value:gsub("%s+", " ")
	local boundary = utf8.offset(one, limit + 1)
	return if boundary then one:sub(1, boundary - 1) .. "…" else one
end

local function clean_title(value: any): string?
	if type(value) ~= "string" then
		return nil
	end
	local trimmed = value:gsub("[%c]+", " "):gsub("%s+", " "):match("^%s*(.-)%s*$")
	if not trimmed or trimmed == "" then
		return nil
	end
	return short_text(trimmed, 24)
end

local function worker_display_name(name: string, title: string?): string
	if type(title) == "string" and title ~= "" then
		return short_text(title, 20)
	end
	return name
end

local function name_tab(cx: WindowCx, tab: number, label: string, position: number)
	cx.layout:name_tab(tab, PREFIX .. label)
	cx.layout:color_tab(tab, nil)
	cx.layout:order_tab(tab, position)
end

local function observed_placement(cx: WindowCx, worker: Worker): Placement
	local pane = cx.session:pane(worker.pane)
	if not pane or worker.deferred then return worker.placement end
	if pane.parked then return "park" end
	if pane.floating then return "float" end
	if worker.placement == "child_tab" or worker.placement == "tab" then return worker.placement end
	local tab = tab_at(cx, pane.tab)
	if tab and tab.panes == 1 + panel.aux_on_tab(cx, tab.id) then return "child_tab" end
	return if slot == worker.pane then "slot" else "split"
end

local function tab_workers(cx: WindowCx, parent: number, tab: TabInfo): { Worker }?
	local members: { Worker } = {}
	for _, worker in pairs(workers) do
		if cx.session:tab_of(worker.pane) == tab.id then
			if restoring[worker.pane] or worker.legacy or worker.parent ~= parent or worker.pane == slot or worker.deferred
				or (worker.placement ~= "child_tab" and worker.placement ~= "tab") then
				return nil
			end
			table.insert(members, worker)
		end
	end
	return if #members + panel.aux_on_tab(cx, tab.id) == tab.panes then members else nil
end

local function place_tab(cx: WindowCx, worker: Worker, focus: boolean): (boolean, string?)
	local parent = parent_for(cx, worker)
	local current = tab_at(cx, cx.session:tab_of(worker.pane))
	local members = if current and current.id ~= (parent and parent.id) then tab_workers(cx, worker.parent, current) else nil
	if members and current and (#members == 1 or tree_collapsed) then
		worker.child_tab = current.id
	else
		panel.before_move(cx, worker.pane, nil)
		local tab, why = cx.layout:move_to_new_tab(worker.pane, worker.session, { focus = focus })
		if not tab then
			return false, why or "could not open worker tab"
		end
		worker.child_tab = tab
	end
	if worker.child_tab then
		name_tab(cx, worker.child_tab, worker_display_name(worker.name, worker.title), if parent then parent.position + 1 else (current and current.position or 1))
	end
	if focus then
		cx.layout:focus(worker.pane)
	end
	return true, nil
end

local function sync_tree(cx: WindowCx, parent_pane: number)
	local candidates: { Worker } = {}
	for _, worker in pairs(workers) do
		if worker.parent == parent_pane and not restoring[worker.pane] and not worker.legacy and not worker.deferred and worker.pane ~= slot
			and (worker.placement == "child_tab" or worker.placement == "tab") then
			local info = cx.session:pane(worker.pane)
			if not info or info.parked or info.floating or not info.tab then continue end
			table.insert(candidates, worker)
		end
	end
	table.sort(candidates, function(a, b) return a.name < b.name end)
	local group: number? = nil
	local first: Worker? = nil
	local count = 0
	for i, worker in ipairs(candidates) do
		local parent = parent_for(cx, worker)
		local ok, why = true, nil :: string?
		if tree_collapsed and group then
			if cx.session:tab_of(worker.pane) ~= group then
				panel.before_move(cx, worker.pane, group)
				ok, why = cx.layout:move_to_tab(worker.pane, group, { focus = false })
			end
			if ok then
				worker.child_tab = group
			end
		else
			ok, why = place_tab(cx, worker, false)
			if ok then
				group = worker.child_tab
				first = first or worker
				if group and not tree_collapsed and parent then
					name_tab(cx, group, worker_display_name(worker.name, worker.title), parent.position + i)
				end
			end
		end
		if ok then
			count += 1
		else
			tern.log.warn("tern-delegate child tab:", worker.name, why)
		end
	end
	if tree_collapsed and group and first then
		local parent = parent_for(cx, first)
		local info = tab_at(cx, group)
		if info then
			local label = worker_display_name(first.name, first.title)
			if count > 1 then label ..= " +" .. tostring(count - 1) end
			name_tab(cx, group, label, if parent then parent.position + 1 else info.position)
		end
	end
end

local function place(cx: WindowCx, worker: Worker, placement: Placement, focus: boolean, slot_anchor: number?): (boolean, string?)
	local pane = worker.pane
	local old: Placement = worker.placement
	local old_slot = slot
	local was_deferred = worker.deferred
	worker.deferred = nil
	worker.placement = placement
	if slot == pane and placement ~= "slot" then
		slot = nil
	end
	local ok, why = false, nil :: string?
	if placement == "child_tab" or placement == "tab" then
		ok, why = place_tab(cx, worker, focus)
	elseif placement == "park" then
		local pinfo = cx.session:pane(pane)
		if pinfo and pinfo.parked then
			ok = true
		else
			panel.before_move(cx, pane, nil)
			ok, why = cx.layout:park(pane)
		end
	elseif not slot_anchor and not parent_for(cx, worker) then
		why = "worker's parent pane is unavailable"
	elseif placement == "float" then
		panel.before_move(cx, pane, cx.session:tab_of(worker.parent))
		ok, why = cx.layout:float(pane, worker.parent, "br", { focus = focus, size = { .46, .60 } })
	else
		local previous = if placement == "slot" and slot ~= pane then worker_at(slot) else nil
		if previous and observed_placement(cx, previous) == "slot"
			and previous.session == worker.session and worker_host_key(previous) == worker_host_key(worker)
			and not restoring[previous.pane] and not previous.legacy and Service.bound_agent(cx, previous) then
			previous.placement = "child_tab"
			slot = nil
			local returned, reason = place_tab(cx, previous, false)
			if not returned then
				previous.placement = "slot"
				worker.placement, worker.deferred, slot = old, was_deferred, old_slot
				return false, reason
			end
			old_slot = nil
			sync_tree(cx, previous.parent)
		end
		local anchor = slot_anchor or worker.parent
		panel.before_move(cx, pane, cx.session:tab_of(anchor))
		ok = cx.layout:move(pane, anchor, "right", { focus = focus })
		if ok and placement == "slot" then
			slot = pane
		end
	end
	if not ok then
		worker.placement, worker.deferred, slot = old, was_deferred, old_slot
		return false, why or "Tern refused the layout change"
	end
	sync_tree(cx, worker.parent)
	save_state()
	return true, nil
end

local function format_elapsed(seconds: number?): string
	if not seconds or seconds <= 0 then
		return ""
	end
	local s = math.floor(seconds)
	if s < 60 then
		return tostring(s) .. "s"
	end
	local m = math.floor(s / 60)
	local rem = s % 60
	return string.format("%dm%02ds", m, rem)
end

local function worker_elapsed_label(worker_snap: Snapshot): string
	local rec = worker_at(worker_snap.pane)
	if not rec then
		return ""
	end
	if worker_snap.state == "working" and rec.turn_started_at then
		return format_elapsed(os.time() - rec.turn_started_at)
	end
	if rec.last_elapsed_s then
		return format_elapsed(rec.last_elapsed_s)
	end
	return ""
end

local function snapshots_for_host(cx: WindowCx, host: string): { Snapshot }
	local list: { Snapshot } = {}
	local members = panes_for_host(cx, host)
	if not members then return list end
	local host_panes: { [number]: boolean } = {}
	for _, pane in ipairs(members) do host_panes[pane] = true end
	local agents: { [number]: AgentBlock } = {}
	for _, agent in ipairs(cx.agents:list()) do
		agents[agent.pane] = agent
	end
	for _, worker in pairs(workers) do
		if worker_host_key(worker) ~= host or not host_panes[worker.pane] or restoring[worker.pane] then
			continue
		end
		local pane = cx.session:pane(worker.pane)
		local agent = agents[worker.pane]
		local turn = turns[worker.pane]
		if pane or agent then
			local placement = observed_placement(cx, worker)
			table.insert(list, {
				name = worker.name, title = worker.title, role = worker.role, scope = worker.scope, family = worker.family,
				cwd = worker.cwd, pane = worker.pane, queue_len = queue_len(worker),
				state = if worker.legacy then "legacy" elseif agent then tostring(agent.state) else (if pane and pane.exited ~= nil then "exited" else "starting"),
				parked = pane ~= nil and pane.parked == true, in_slot = placement == "slot",
				model = agent and type(agent.model) == "string" and agent.model or nil,
				turn_id = turn and turn.id or nil, skill = worker.skill, placement = placement,
				readonly = worker.readonly, preset_override = worker.preset_override,
				model_override = worker.model_override, effort_override = worker.effort_override, no_subagents = worker.no_subagents,
			})
		end
	end
	table.sort(list, function(a, b) return a.name < b.name end)
	return list
end

local function collect_snapshots(cx: WindowCx)
	local host = current_host(cx)
	snapshot_host = host
	snapshots = snapshots_for_host(cx, host)
end

local function refresh(cx: WindowCx)
	collect_snapshots(cx)
	panel.sync(cx)
	tern.chrome.refresh()
end

local function utf8_tail(text: string, max_bytes: number): string
	local start = math.max(1, #text - max_bytes + 1)
	local byte = text:byte(start)
	while byte and byte >= 128 and byte < 192 do
		start += 1
		byte = text:byte(start)
	end
	return text:sub(start)
end

local function bound_output(payload: Result)
	local byte_limit = 150000

	if type(payload.last_message) == "string" and #payload.last_message > byte_limit then
		payload.last_message = utf8_tail(payload.last_message, byte_limit)
		payload.truncated = true
	elseif type(payload.lines) == "table" then
		local lines = payload.lines :: { string }
		local remaining = byte_limit
		for i = #lines, 1, -1 do
			local line = lines[i]
			if #line + 1 > remaining then
				local clipped = { utf8_tail(line, remaining) }
				for j = i + 1, #lines do
					table.insert(clipped, lines[j])
				end
				payload.lines, payload.truncated = clipped, true
				break
			end
			remaining -= #line + 1
		end
	end
end

function Service.rebind_if_idle()
	local current = bridge
	if not current or not bridge_rebind or next(bridge_requests) or unloading then return end
	tern.timer(150, function()
		if current == bridge and bridge_rebind and not next(bridge_requests) and not unloading then
			bridge_rebind = false
			pcall(function() current:close_stdin() end)
		end
	end)
end

local function reply(id: string, payload: Result)
	bridge_requests[id] = nil
	if bridge then
		bound_output(payload)
		payload.req_id = id
		local ok, err = pcall(function()
			local encoded = tern.json.encode(payload)
			if #encoded > 1048575 then
				encoded = tern.json.encode({ req_id = id, ok = false, error = "response exceeds the bridge frame limit" })
			end
			(bridge :: Child):write(encoded .. "\n")
		end)
		if not ok then
			tern.log.warn("tern-delegate reply:", err)
		end
		if bridge_rebind then Service.rebind_if_idle() end
	end
end

local function call_policy(host: string, input: Result, callback: (Result, WindowCx) -> (), on_error: (string, WindowCx?) -> ())
	if not supported_host(host) then
		tern.timer(0, function(ready) on_error("unsupported Tern host: " .. host, ready) end)
		return
	end
	local ok, process_err = pcall(function()
		run_host_python(host, "policy.py", {}, {
			stdin = tern.json.encode(input), timeout_ms = if host ~= "local" then 15000 else 8000,
		}, function(res: ProcessResult, cx: WindowCx?)
			if unloading or not cx then
				return
			end
			local parsed, decision = pcall(tern.json.decode, res.stdout)
			if not parsed or type(decision) ~= "table" or (res.status ~= 0 and decision.ok ~= false) then
				tern.log.warn("tern-delegate policy exited:", host, res.status, short_text(res.stderr, 400))
				on_error("launch policy unavailable", cx)
			elseif decision.ok ~= true then
				on_error(if type(decision.error) == "string" then decision.error else "request denied", cx)
			else
				local success, err = pcall(function()
					host_runtime.update(host, decision)
					Service.sync_locale(cx)
					callback(decision, cx)
				end)
				if not success then
					tern.log.warn("tern-delegate request:", err)
					on_error(tostring(err), cx)
				end
			end
		end)
	end)
	if not ok then
		tern.log.warn("tern-delegate policy start:", process_err)
		tern.timer(0, function(ready) on_error("could not start launch policy", ready) end)
	end
end

local function authorize_parent(cx: WindowCx, worker: Worker, deliver: (WindowCx) -> (), denied: (WindowCx) -> ())
	local host = worker_host_key(worker)
	local target = parent_target(cx, worker.parent, host)
	if unloading or not worker_registered(worker) or not target or target.session ~= worker.session then
		denied(cx)
		return
	end
	if worker.scope == "personal" then
		deliver(cx)
		return
	end
	call_policy(host, { op = "context", cwd = target.cwd }, function(decision, next_cx)
		if not unloading and worker_registered(worker) and decision.work_allowed == true
			and same_parent(parent_target(next_cx, worker.parent, host), target) then
			deliver(next_cx)
		else
			denied(next_cx)
		end
	end, function(_, next_cx)
		if next_cx then denied(next_cx) end
	end)
end

local function persist_result(cx: WindowCx, turn: Turn, input: string, written_result: (WindowCx, string?) -> ())
	local worker = turn.worker
	local started = pcall(function()
		run_host_python(worker_host_key(worker), "acp_tap.py", { "--write-result", worker.scope, worker.name, turn.id },
			{ stdin = input, timeout_ms = 2500 }, function(written, next_cx)
				if next_cx and not unloading then
					local path = if written.status == 0 then written.stdout:match("^([^\r\n]+)") else nil
					tern.timer(0, function(ready_cx)
						if ready_cx and not unloading then written_result(ready_cx, path) end
					end)
				end
			end)
	end)
	if not started then written_result(cx, nil) end
end

local function preview_text(body: string, max_chars: number): string
	local len = utf8.len(body)
	if not len or len <= max_chars then
		return body
	end
	local head_chars = math.floor(max_chars / 2)
	local tail_chars = max_chars - head_chars
	local head_end = utf8.offset(body, head_chars + 1)
	local tail_start = utf8.offset(body, -tail_chars)
	if not head_end or not tail_start or head_end >= tail_start then
		return body:sub(utf8.offset(body, -max_chars) or 1)
	end
	return body:sub(1, head_end - 1) .. "\n…\n" .. body:sub(tail_start)
end

local function clear_notice_retry(parent_pane: number)
	local timer = notice_retry_timers[parent_pane]
	if timer then
		timer:cancel()
		notice_retry_timers[parent_pane] = nil
	end
end

local function clear_parent_notices(parent_pane: number?, closed_session: number?)
	local changed = false
	if parent_pane ~= nil then
		clear_notice_retry(parent_pane)
		if pending_notices[parent_pane] ~= nil then
			pending_notices[parent_pane] = nil
			changed = true
		end
		flushing_parent[parent_pane] = nil
	end
	if closed_session ~= nil then
		for pane_id, list in pairs(pending_notices) do
			if not list then continue end
			local kept: { ParentNotice } = {}
			for _, item in ipairs(list) do
				if item.target.session ~= closed_session then
					table.insert(kept, item)
				else
					changed = true
				end
			end
			if #kept == 0 then
				clear_notice_retry(pane_id)
			end
			pending_notices[pane_id] = if #kept > 0 then kept else nil
		end
	end
	if changed then
		save_state()
	end
end

local function has_pending_notices(parent_pane: number): boolean
	local list = pending_notices[parent_pane]
	return flushing_parent[parent_pane] == true or (list ~= nil and #list > 0)
end

local function notice_fallback(cx: WindowCx, notice: ParentNotice, reason: string?)
	tern.log.warn("tern-delegate notice fallback:", notice.kind, notice.worker, reason or "unknown", notice.result_path or "")
	if notice.kind == "completion" then
		cx:toast("info", tr("Worker finished · ") .. notice.worker, notice.result_path)
	else
		cx:toast("error", tr("Could not delegate via the main agent · ") .. notice.worker, tr("Session or permissions changed"))
	end
end

local function flush_parent_notices(cx: WindowCx, parent_pane: number): boolean
	local list = pending_notices[parent_pane]
	local head = list and list[1]
	if unloading or flushing_parent[parent_pane] or not list or not head then return false end
	local target = head.target
	if not panes_for_host(cx, target.host) then return false end
	local function source(item: ParentNotice): Worker?
		return if item.kind == "completion" then workers[worker_key(item.target.host, item.worker)] else nil
	end
	local sender = source(head)
	if sender and restoring[sender.pane] then return false end
	local agent = agent_at(cx, parent_pane)
	if not agent and current_host(cx) ~= target.host then return false end
	if agent and agent.state ~= "exited" and agent.state ~= "idle" then return false end

	local batch: { ParentNotice } = { head }
	if head.kind == "completion" then
		for i = 2, #list do
			local item = list[i]
			local other = source(item)
			if (sender and sender.legacy) or (other and (other.legacy or restoring[other.pane])) then break end
			if item.kind ~= "completion" or item.scope ~= head.scope or item.cwd ~= head.cwd
				or item.work_confirmed ~= head.work_confirmed or not same_parent(item.target, target) then break end
			table.insert(batch, item)
		end
	end

	local function drop(ready_cx: WindowCx, fallback: boolean, reason: string?)
		if pending_notices[parent_pane] ~= list then return end
		clear_notice_retry(parent_pane)
		for _, item in ipairs(batch) do
			table.remove(list, 1)
			if fallback then notice_fallback(ready_cx, item, reason) end
		end
		if #list == 0 then pending_notices[parent_pane] = nil end
		save_state()
		if fallback and #list > 0 then
			tern.timer(0, function(next_cx)
				if next_cx then flush_parent_notices(next_cx, parent_pane) end
			end)
		end
	end

	if sender and sender.legacy then
		drop(cx, true, "worker_changed")
		return false
	end
	if not same_parent(parent_target(cx, parent_pane, target.host), target) then
		drop(cx, true, "parent_changed")
		return false
	end
	clear_notice_retry(parent_pane)
	flushing_parent[parent_pane] = true
	local function deliver(ready_cx: WindowCx, allowed: boolean)
		flushing_parent[parent_pane] = nil
		if unloading or pending_notices[parent_pane] ~= list then return end
		if not panes_for_host(ready_cx, target.host) then return end
		if not allowed or not same_parent(parent_target(ready_cx, parent_pane, target.host), target) then
			drop(ready_cx, true, if not allowed then "unauthorized" else "parent_changed")
			return
		end
		local live = agent_at(ready_cx, parent_pane)
		if not live or live.state ~= "idle" then return end
		local msg = head.message
		if #batch > 1 then
			local sections = { string.format("[tern-delegate] %d workers finished while the main session was busy:", #batch) }
			for _, item in ipairs(batch) do table.insert(sections, item.message) end
			msg = table.concat(sections, "\n\n---\n\n")
		end
		local ok, ask_err = pcall(function() ready_cx.agents:ask(parent_pane, msg) end)
		if not ok then
			local err_text = tostring(ask_err)
			tern.log.warn("tern-delegate parent ask failed:", parent_pane, head.worker, err_text)
			local after = agent_at(ready_cx, parent_pane)
			if after and after.state ~= "exited" and after.state ~= "idle" then return end
			local attempts = (head.attempts or 0) + 1
			if after and after.state == "idle" and attempts <= MAX_PARENT_DELIVERY_RETRIES then
				head.attempts = attempts
				local delay_ms = 1000 * (2 ^ (attempts - 1))
				clear_notice_retry(parent_pane)
				notice_retry_timers[parent_pane] = tern.timer(delay_ms, function(retry_cx)
					notice_retry_timers[parent_pane] = nil
					if retry_cx and not unloading then
						flush_parent_notices(retry_cx, parent_pane)
					end
				end)
				return
			end
			drop(ready_cx, true, "ask_failed: " .. err_text)
			return
		end
		drop(ready_cx, false)
		if head.kind == "delegation" then
			ready_cx:toast("success", tr("Sent to the main agent for delegation · ") .. head.worker, nil)
		else
			local names: { string } = {}
			for _, item in ipairs(batch) do table.insert(names, item.worker) end
			ready_cx:toast("success", tr("Delivered to the main session · ") .. table.concat(names, ", "), nil)
		end
	end

	if head.scope == "personal" then
		deliver(cx, true)
	else
		local function deny(_: string, next_cx: WindowCx?)
			if next_cx then deliver(next_cx, false) end
		end
		local function authorize_target(next_cx: WindowCx, confirmed: boolean)
			call_policy(target.host, { op = "context", cwd = target.cwd, work_confirmed = confirmed }, function(decision, ready_cx)
				deliver(ready_cx, decision.work_allowed == true)
			end, deny)
		end
		if head.kind == "delegation" and head.cwd ~= target.cwd then
			call_policy(target.host, { op = "context", cwd = head.cwd, work_confirmed = head.work_confirmed }, function(decision, next_cx)
				if decision.work_allowed == true then authorize_target(next_cx, false) else deliver(next_cx, false) end
			end, deny)
		else
			authorize_target(cx, head.cwd == target.cwd and head.work_confirmed == true)
		end
	end
	return true
end

local function enqueue_parent_notice(cx: WindowCx, notice: ParentNotice): boolean
	local parent = agent_at(cx, notice.parent)
	if not parent or not same_parent(parent_target(cx, notice.parent, notice.target.host), notice.target) then
		if notice.kind == "completion" then notice_fallback(cx, notice) end
		return false
	end
	local list: { ParentNotice } = pending_notices[notice.parent] or {}
	for _, existing in ipairs(list) do
		if existing.kind == notice.kind and existing.worker == notice.worker and existing.turn_id == notice.turn_id then
			return true
		end
	end
	if #list >= MAX_PARENT_NOTICES then
		if notice.kind == "completion" then notice_fallback(cx, notice) end
		return false
	end
	table.insert(list, notice)
	pending_notices[notice.parent] = list
	if not save_state() then
		table.remove(list)
		if #list == 0 then pending_notices[notice.parent] = nil end
		if notice.kind == "completion" then notice_fallback(cx, notice) end
		return false
	end

	if parent.state == "idle" then
		flush_parent_notices(cx, notice.parent)
	elseif notice.kind == "completion" then
		cx:toast("info", tr("Worker finished. Delivery pending · ") .. notice.worker, notice.result_path)
	else
		cx:toast("info", tr("Main agent busy. Delegation queued · ") .. notice.worker, nil)
	end
	return true
end

local function deliver_parent_notification(cx: WindowCx?, turn: Turn, result: Result)
	if not turn.notify_parent or turn.notified then
		return
	end
	turn.notified = true

	local body = ""
	if type(result.last_message) == "string" and result.last_message ~= "" then
		body = result.last_message
	elseif type(result.lines) == "table" then
		body = table.concat(result.lines :: { string }, "\n")
	elseif type(result.error) == "string" then
		body = "Error: " .. result.error
	end

	local worker = turn.worker
	local target = turn.notify_target
	local elapsed = format_elapsed(worker.last_elapsed_s)
	local function notify(next_cx: WindowCx, result_path: string?)
		local header = string.format(
			"[tern-delegate] Worker `%s` finished (result=%s, scope=%s%s, turn_id=%s).",
			worker.name,
			tostring(result.result or (if result.ok then "done" else "error")),
			worker.scope,
			if elapsed ~= "" then (", elapsed=" .. elapsed) else "",
			turn.id
		)
		local parts = { header }
		if result_path then table.insert(parts, "Full output: " .. result_path) end
		if body ~= "" then
			table.insert(parts, "\nPreview:\n" .. preview_text(body, 900))
		end
		local msg = table.concat(parts, "\n")
		if not target then
			next_cx:toast("info", tr("Worker finished · ") .. worker.name, result_path)
			return
		end
		enqueue_parent_notice(next_cx, {
			kind = "completion",
			worker = worker.name,
			scope = worker.scope,
			parent = worker.parent,
			target = target, cwd = worker.cwd, work_confirmed = turn.notify_work_confirmed,
			turn_id = turn.id,
			elapsed = elapsed,
			result_path = result_path,
			message = msg,
			created_at = os.time(),
		})
	end

	if not cx then return end
	if type(result.result_path) == "string" then
		notify(cx, result.result_path)
		return
	end
	local input = if result.source == "acp_tap" then body else body .. "\n"
	persist_result(cx, turn, input, notify)
end

local function settle_turn(turn: Turn, result: Result, cx: WindowCx?)
	if turn.result then
		return
	end
	turn.complete = true
	clear_interrupt_settle(turn.worker)
	clear_waiting(turn.worker)
	if turn.started_at then
		turn.worker.last_elapsed_s = math.max(1, os.time() - turn.started_at)
	end
	if result.source ~= "acp_tap" then bound_output(result) end
	turn.result = result
	result.name, result.pane, result.turn_id = turn.worker.name, turn.worker.pane, turn.id
	result.readonly_enforced = turn.worker.readonly_enforced == true
	local history = completed[turn.worker.pane]
	if not history then
		history = {}
		completed[turn.worker.pane] = history
	end
	table.insert(history, turn)
	if #history > 4 then
		table.remove(history, 1)
	end
	turn.cursor, turn.native_text = nil, nil
	turn.worker.active_turn = nil
	turn.worker.notify_parent = nil
	turn.worker.notify_target = nil
	turn.worker.notify_work_confirmed = nil
	if cx and turn.notify_parent then
		tern.timer(0, function(next_cx)
			if not unloading and next_cx then deliver_parent_notification(next_cx, turn, result) end
		end)
	end
	save_state()
	for id, waiter in pairs(turn.waiters) do
		waiter.timer:cancel()
		reply(id, table.clone(result))
	end
	table.clear(turn.waiters)
	if cx and queue_len(turn.worker) > 0 then
		tern.timer(0, function(next_cx)
			if next_cx then pump_worker(next_cx, turn.worker) end
		end)
	end
end

local still_waiting: (WindowCx, Worker, WaitingEpisode) -> boolean
local waiting_snippet: (WindowCx, Turn) -> string
local debounce_waiting: (Worker, Turn) -> ()

local function waiting_waiter_result(worker: Worker, turn: Turn, snippet: string): Result
	return {
		ok = true, waiting_input = true, state = "waiting_input",
		name = worker.name, pane = worker.pane, turn_id = turn.id, scope = worker.scope, snippet = snippet,
		hint = 'Answer with `tern-delegate answer <N|--approve|--deny|--other "..."> '
			.. worker.name .. '`, or open the Worker tab.',
	}
end

local function notify_waiting_waiters(turn: Turn, snippet: string)
	for id, waiter in pairs(turn.waiters) do
		if waiter.return_on_waiting then
			waiter.timer:cancel()
			turn.waiters[id] = nil
			reply(id, waiting_waiter_result(turn.worker, turn, snippet))
		end
	end
end

local function attach_waiter(cx: WindowCx?, turn: Turn, id: string, deadline: number, return_on_waiting: boolean?)
	if turn.result then
		reply(id, table.clone(turn.result))
		return
	end
	local worker = turn.worker
	if return_on_waiting == true and cx and turns[worker.pane] == turn and not turn.complete then
		local state = runtime[worker.pane]
		local episode = state and state.waiting
		if episode then
			if not episode.answered and type(episode.snippet) == "string" and still_waiting(cx, worker, episode) then
				reply(id, waiting_waiter_result(worker, turn, episode.snippet))
				return
			end
		elseif not worker.legacy and not (state and state.suppressed_fault) then
			local agent = agent_at(cx, worker.pane)
			if agent and agent.state == "waiting_input" then
				debounce_waiting(worker, turn)
			end
		end
	end
	turn.waiters[id] = {
		timer = tern.timer(deadline, function()
			if turn.waiters[id] then
				turn.waiters[id] = nil
				reply(id, { ok = false, error = "wait timed out", name = worker.name, pane = worker.pane, turn_id = turn.id })
			end
		end),
		return_on_waiting = return_on_waiting == true,
	}
end

local function drop_waiters()
	for _, turn in pairs(turns) do
		for _, waiter in pairs(turn.waiters) do
			waiter.timer:cancel()
		end
		table.clear(turn.waiters)
	end
end

local function stop_worker(cx: WindowCx, worker: Worker, reason: string): (boolean, string?)
	local pane = worker.pane
	if restoring[pane] or not Service.bound_agent(cx, worker) then
		return false, "worker pane, parent, or launch identity changed"
	end
	clear_queue(worker)
	clear_interrupt_settle(worker)
	clear_waiting(worker)
	acp_starting[pane] = nil
	panel.before_move(cx, pane, nil)
	panel.pane_closed(cx, pane)
	local ok, err = pcall(function()
		local agent = agent_at(cx, pane)
		if agent and agent.state ~= "exited" then
			local stopped, stop_err = pcall(function()
				cx.agents:stop(pane)
			end)
			if not stopped and Service.bound_agent(cx, worker) then
				cx.layout:close(pane)
				tern.log.warn("tern-delegate agents:stop fallback:", worker.name, stop_err)
			end
		elseif cx.session:pane(pane) then
			cx.layout:close(pane)
		end
	end)
	if not ok then
		return false, tostring(err)
	end
	local state = runtime[pane]
	if state and state.fault_timer then state.fault_timer:cancel() end
	remove_tap(worker)
	local turn = turns[pane]
	if turn then
		settle_turn(turn, { ok = false, result = "closed", error = reason })
		turns[pane] = nil
	end
	completed[pane] = nil
	workers[worker_key(worker_host_key(worker), worker.name)] = nil
	runtime[pane] = nil
	if slot == pane then
		slot = nil
	end
	save_state()
	return true, nil
end

local function close_orphaned_workers(cx: WindowCx, closed_parent: number?, closed_session: number?, reason: string): boolean
	local active_host_key = current_host(cx)
	local doomed: { Worker } = {}
	for _, worker in pairs(workers) do
		if worker_host_key(worker) ~= active_host_key or restoring[worker.pane] or worker.legacy then
			continue
		end
		local matches_parent = closed_parent ~= nil and worker.parent == closed_parent
		local matches_session = closed_session ~= nil and worker.session == closed_session
		local parent_gone = cx.session:pane(worker.parent) == nil
		if matches_parent or matches_session or parent_gone then
			table.insert(doomed, worker)
		end
	end
	if #doomed == 0 then
		return false
	end
	table.sort(doomed, function(a, b) return a.name < b.name end)
	for _, worker in ipairs(doomed) do
		if Service.bound_agent(cx, worker) then
			local ok, err = stop_worker(cx, worker, reason)
			if not ok then
				tern.log.warn("tern-delegate close child worker:", worker.name, err)
			end
		end
	end
	refresh(cx)
	return true
end

local function cwd_at(cx: WindowCx, pane: number?): string?
	local info = pane and cx.session:pane(pane)
	if info and type(info.cwd) == "string" and info.cwd ~= "" then
		return info.cwd
	end
	return nil
end

local function finish_placement(cx: WindowCx, worker: Worker)
	if worker.deferred then
		local placement: Placement = worker.placement
		local focused = cx.session:focused()
		if placement == "park" and focused == worker.pane then
			-- A user who opened this worker keeps it visible.
			placement = "child_tab"
		end
		local ok, err = place(cx, worker, placement, focused == worker.pane and placement == "child_tab")
		if not ok then
			worker.deferred = nil
			worker.placement = "split"
			save_state()
			tern.log.warn("tern-delegate deferred placement:", worker.name, err)
		end
	end
end

local function read_tap_async(host: string, path: string, previous: number, turn: Turn?,
	callback: (output.Tap?, WindowCx) -> ()): boolean
	if not valid_tap_path(host, path) then return false end
	local args: { string } = { "--read", path, tostring(previous) }
	if turn then
		table.insert(args, turn.worker.scope)
		table.insert(args, turn.worker.name)
		table.insert(args, turn.id)
	end
	local ok = pcall(function()
		run_host_python(host, "acp_tap.py", args, { timeout_ms = 2500 }, function(result, next_cx)
			if next_cx and not unloading then
				callback(if result.status == 0 then output.decode_tap(result.stdout) else nil, next_cx)
			end
		end)
	end)
	return ok
end

local function settle_tap(cx: WindowCx, turn: Turn, tap: output.Tap)
	turn.worker.tap_seq = tap.seq
	settle_turn(turn, { ok = tap.ok, result = if tap.ok then "done" else "failed", error = tap.error,
		stop_reason = tap.stop_reason, last_message = tap.text, source = "acp_tap",
		truncated = tap.truncated, result_path = tap.result_path }, cx)
	tern.timer(0, function(next_cx)
		if next_cx and not unloading then
			if worker_registered(turn.worker) then finish_placement(next_cx, turn.worker) end
			refresh(next_cx)
		end
	end)
end

local function finish_output(cx: WindowCx, turn: Turn, retried_tap: boolean?, tried_async: boolean?)
	local worker, pane = turn.worker, turn.worker.pane
	if turns[pane] ~= turn or turn.result or turn.capturing then
		return
	end
	local host = worker_host_key(worker)
	local tap_file = if valid_tap_path(host, worker.tap_file) then worker.tap_file else nil
	if tap_file and not tried_async then
		local previous = turn.tap_prev_seq or 0
		if host ~= "local" then
			turn.capturing = true
			if read_tap_async(host, tap_file, previous, turn, function(record, next_cx)
				turn.capturing = nil
				if turns[pane] ~= turn or turn.result then return end
				if record and record.seq > previous and (not record.ok or record.text ~= "") then
					settle_tap(next_cx, turn, record)
				elseif not retried_tap then
					turn.capturing = true
					tern.timer(250, function(retry_cx)
						turn.capturing = nil
						if retry_cx and not unloading then finish_output(retry_cx, turn, true) end
					end)
				else
					finish_output(next_cx, turn, true, true)
				end
			end) then
				return
			end
			turn.capturing = nil
		else
			local tap = output.read_tap(tap_file)
			if tap and tap.seq > previous and (not tap.ok or tap.text ~= "") then
				settle_tap(cx, turn, tap)
				return
			elseif not retried_tap and (not tap or tap.seq <= previous) then
				turn.capturing = true
				tern.timer(120, function(next_cx)
					turn.capturing = nil
					if next_cx and not unloading then finish_output(next_cx, turn, true) end
				end)
				return
			elseif not tap and tern.fs.exists(tap_file) then
				turn.capturing = true
				if read_tap_async("local", tap_file, previous, turn, function(record, next_cx)
					turn.capturing = nil
					if turns[pane] ~= turn or turn.result then return end
					if record and record.seq > previous and (not record.ok or (record.text ~= "" and record.result_path ~= nil)) then
						settle_tap(next_cx, turn, record)
					else
						finish_output(next_cx, turn, true, true)
					end
				end) then
					return
				end
				turn.capturing = nil
			end
		end
	end
	if worker.family == "acp" or tap_file then
		local stop = output.acp_stop(cx, pane, turn.cursor)
		if stop then
			settle_turn(turn, stop, cx)
			finish_placement(cx, worker)
			refresh(cx)
			return
		end
	end
	local function read(next_cx: WindowCx): (Result, boolean)
		local ok, result, after_ask = pcall(output.read, next_cx, pane, worker.family, agent_at(next_cx, pane), turn.cursor, 2000)
		return if ok then result else {}, ok and after_ask == true
	end
	local function size(result: Result): number
		if type(result.last_message) == "string" then
			return #result.last_message
		end
		local bytes = 0
		for _, line in ipairs(result.lines or {}) do
			bytes += #line
		end
		return bytes
	end
	local initial, initial_after_ask = read(cx)
	local function finish(next_cx: WindowCx, extra: Result?, ask_reads_left: number?)
		if unloading or turns[pane] ~= turn or turn.result then
			return
		end
		local latest, latest_after_ask = read(next_cx)
		local best: Result
		if initial_after_ask or latest_after_ask or ask_reads_left ~= nil then
			-- The idle notification can arrive before the reply after the ask is readable.
			if latest_after_ask and latest.last_message then
				best = latest
			elseif initial_after_ask and initial.last_message then
				best = initial
			else
				local reads_left = ask_reads_left or 8
				if reads_left > 0 then
					turn.capturing = true
					tern.timer(250, function(later)
						if later then finish(later, nil, reads_left - 1) end
					end)
					return
				end
				best = { ok = false, result = "error", error = "worker ended without a readable reply after ask" }
			end
		else
			best = if size(latest) >= size(initial) then latest else initial
			if turn.native_text and #turn.native_text > size(best) then
				best = { last_message = turn.native_text, source = "agent" }
			end
			if extra and size(extra) > size(best) then
				best = extra
			end
			if turn.recovered and size(best) == 0 then
				best = { ok = false, result = "error", error = "worker ended while the plugin reloaded" }
			end
		end
		if best.ok == nil then
			best.ok, best.result = true, "done"
		end
		settle_turn(turn, best, next_cx)
		finish_placement(next_cx, worker)
		refresh(next_cx)
	end
	if worker.family == "omp" and (initial_after_ask or initial.source == "transcript") then
		finish(cx, nil)
		return
	end

	-- ACP can report idle before its final surface chunk is readable. Give that
	-- chunk one chance to flush, then capture scrollback through the owning window.
	turn.capturing = true
	local started = pcall(function()
		run_host_python("local", "capture_tail.py", {
			tostring(pane), "--window", cx:window_key(), "--scrollback", "--surfaces",
		}, { timeout_ms = 2500 }, function(result, next_cx)
			if next_cx then
				local extra: Result? = nil
				if result.status == 0 and result.stdout ~= "" then
					local ok, captured = pcall(output.capture, result.stdout, turn.cursor)
					if ok then extra = captured end
					-- A capped first-turn capture can omit the prompt, but has no prior turn to mix in.
					if turn.first_turn and #result.stdout >= 200 * 1024 - 3 and (not extra or not extra.lines) then
						extra = { last_message = result.stdout, source = "capture", truncated = true }
					end
				end
				finish(next_cx, extra)
			end
		end)
	end)
	if not started then
		finish(cx, nil)
	end
end

local function observe_turn(cx: WindowCx, turn: Turn)
	if turn.observing then
		return
	end
	turn.observing = true
	local worker, pane = turn.worker, turn.worker.pane
	local ok, err = pcall(function()
		cx.agents:wait(pane, { timeout = MAX_MS }):next(function(text, failure, next_cx)
			if not next_cx or turns[pane] ~= turn or turn.result then
				return
			end
			turn.observing = false
			if not failure then
				turn.observed_idle = true
				if type(text) == "string" and text ~= (turn.cursor and turn.cursor.message) then
					turn.native_text = text
				end
				if turn.complete or ((worker.family == "acp" or worker.tap_file) and output.acp_stop(next_cx, pane, turn.cursor)) then
					finish_output(next_cx, turn)
				end
				return
			end
			local agent = agent_at(next_cx, pane)
			if agent and type(agent.delivery_error) == "string" and agent.delivery_error ~= "" then
				settle_turn(turn, { ok = false, result = "delivery_error", error = agent.delivery_error })
				finish_placement(next_cx, turn.worker)
				refresh(next_cx)
			elseif turn.complete then
				finish_output(next_cx, turn)
			end
		end)
	end)
	if not ok then
		turn.observing = false
		tern.log.warn("tern-delegate delivery observer:", err)
		if turn.complete then
			finish_output(cx, turn)
		end
	end
end

local function request_timeout(req: Result): number
	local timeout = if type(req.timeout_ms) == "number" then req.timeout_ms else DEFAULT_MS
	if timeout ~= timeout or timeout < 1000 or timeout > MAX_MS then
		error("timeout must be between 1 and 3600 seconds", 0)
	end
	return math.floor(timeout)
end

local function valid_name(name: any): boolean
	return type(name) == "string" and #name <= 64 and name:match("^[%w][%w_.%-]*$") ~= nil
end

local function restore_after_acp_start(cx: WindowCx, worker: Worker, previous_focus: number)
	-- Tern 0.9.33 needs the cold ACP tab mounted until the first prompt reaches its surface.
	local started = tern.now()
	acp_starting[worker.pane] = true
	local function has_user_prompt(node: TspNode?): boolean
		if not node then return false end
		if node.p and node.p.role == "omp.user" then return true end
		for _, child in ipairs(node.c or {}) do
			if has_user_prompt(child) then return true end
		end
		return false
	end
	local function restore(next_cx: WindowCx?)
		if not next_cx or unloading or next_cx.session:focused() ~= worker.pane
			or not next_cx.session:pane(previous_focus) then
			acp_starting[worker.pane] = nil
			if next_cx and not unloading then panel.sync(next_cx) end
			return
		end
		local ok, surface = pcall(function()
			return next_cx.session:surface(worker.pane, { depth = 5, nodes = 200 })
		end)
		local agent = agent_at(next_cx, worker.pane)
		local turn = turns[worker.pane]
		if (ok and type(surface) == "table" and has_user_prompt(surface.main))
			or (turn and turn.complete)
			or (agent and (agent.state == "exited" or type(agent.delivery_error) == "string")) then
			acp_starting[worker.pane] = nil
			pcall(function() next_cx.layout:focus(previous_focus) end)
			refresh(next_cx)
			return
		end
		tern.timer(if tern.now() - started < 2000 then 40 else 200, restore)
	end
	if cx.session:focused() ~= worker.pane then
		pcall(function() cx.layout:focus(worker.pane) end)
	end
	tern.timer(40, restore)
end

local function clear_fault(worker: Worker)
	local state = runtime[worker.pane]
	if state then
		state.fault = nil
		if state.fault_timer then state.fault_timer:cancel() end
		state.fault_timer = nil
		state.suppressed_fault = nil
	end
end

local function tap_cursor(worker: Worker): number?
	local path = worker.tap_file
	if not path or not valid_tap_path("local", path) then return nil end
	local tap = output.read_tap(path)
	return math.max(worker.tap_seq or 0, if tap then tap.seq else 0)
end

local function remote_tap_cursor(worker: Worker, callback: (WindowCx, number?) -> ()): boolean
	local path = worker.tap_file
	if not path or not valid_tap_path(worker_host_key(worker), path) then return false end
	return pcall(function()
		run_host_python(worker_host_key(worker), "acp_tap.py", { "--sequence", path }, { timeout_ms = 2500 }, function(result, cx)
			if not cx or unloading then return end
			local seq = if result.status == 0 then tonumber(result.stdout:match("^%s*(%d+)%s*$") or "") else nil
			callback(cx, if seq then math.max(worker.tap_seq or 0, seq) else nil)
		end)
	end)
end

local function begin_turn(cx: WindowCx, worker: Worker, cursor: output.Cursor?, tap_seq: number?, notify: boolean, first: boolean,
	work_confirmed: boolean?, target: ParentTarget?): Turn
	turn_number += 1
	local started = os.time()
	local pane = worker.pane
	local turn: Turn = {
		id = tern.sha256(cx:window_key() .. ":" .. tostring(tern.now()) .. ":" .. tostring(pane) .. ":" .. tostring(turn_number)):sub(1, 24),
		worker = worker, cursor = cursor, waiters = {}, complete = false, notify_parent = notify, notify_target = target,
		notify_work_confirmed = work_confirmed == true,
		started_at = started, first_turn = first, tap_prev_seq = tap_seq,
	}
	turns[pane] = turn
	worker.active_turn, worker.notify_parent, worker.turn_started_at = turn.id, if notify then true else nil, started
	worker.tap_seq, worker.notify_target = tap_seq, target
	worker.notify_work_confirmed = turn.notify_work_confirmed
	return turn
end

local function interrupt_worker(cx: WindowCx, worker: Worker): (boolean, string?)
	local state = worker_runtime(worker)
	local active = turns[worker.pane]
	local previous, suppressed = state.interrupted_turn, state.suppressed_fault
	state.suppressed_fault = true
	if active and not active.complete then state.interrupted_turn = active.id end
	local ok, err = pcall(function() cx.agents:interrupt(worker.pane) end)
	if not ok then
		state.interrupted_turn, state.suppressed_fault = previous, suppressed
		return false, tostring(err)
	end
	clear_waiting(worker)
	pump_worker(cx, worker)
	return true, nil
end

local function interrupt_timeout(cx: WindowCx?, worker: Worker, item: QueuedTurn)
	local state = runtime[worker.pane]
	if unloading or not cx or not worker_registered(worker) or not state or state.interrupt_pending ~= item then
		return
	end
	state.interrupt_timer = nil
	local agent = agent_at(cx, worker.pane)
	if agent and agent.state == "idle" then
		pump_worker(cx, worker)
		return
	end
	state.interrupt_pending = nil
	state.dispatching = nil
	save_state()
	cx:toast("error", tr("Interrupt timed out. Check the worker before resending."), worker.name)
	refresh(cx)
end

local function char_len(s: string): number
	return utf8.len(s) or #s
end

local function compose_prompt(req: Result, decision: Result, is_new_worker: boolean, snapshot: string?): (string?, string?)
	local locale = Service.locale(req._host)
	local receipt = i18n.text(locale, "\n\nSummarize the result, files changed, verification and remaining risks.")
	local readonly = i18n.text(locale, "\n\nAnalysis only. Do not edit, create, or delete files.")
	local syntax = decision.skill_syntax
	local prefix = if syntax == "dollar" or (not syntax and decision.family == "codex") then "$"
		elseif syntax == "pi_skill" or (not syntax and decision.family == "pi") then "/skill:" else "/"
	local raw_prompt = if type(req.prompt) == "string" then req.prompt else ""
	if direct_prompt.is_goal_control(raw_prompt) then
		if not direct_prompt.supports_goal(decision.family, decision.capabilities and decision.capabilities.goal) then return nil, tostring(decision.family) .. tr(" does not support --goal") end
		return raw_prompt:match("^%s*(.-)%s*$"), nil
	end
	if req.goal == true then
		local objective = raw_prompt:gsub("^%s*/goal%s+", ""):gsub("^%s*/goal%s*$", "")
		objective = objective:match("^%s*(.-)%s*$") or ""
		if objective == "" then
			return nil, tr("Goal objective must not be empty")
		end
		if type(req.skill) == "string" and req.skill ~= "" then
			objective = i18n.text(locale, "Use skill ") .. prefix .. req.skill .. i18n.text(locale, " (load its instructions first).\n\n") .. objective
		end
		if req.readonly == true then
			objective ..= readonly
		end
		local max_chars: number? = if type(decision.goal_max_chars) == "number" then decision.goal_max_chars else nil
		if is_new_worker and (not max_chars or (char_len(objective) + char_len(receipt)) <= max_chars) then
			objective ..= receipt
		end
		if max_chars and char_len(objective) > max_chars then
			return nil, tr("Goal objective exceeds the ") .. tostring(max_chars) .. tr("-character limit for ") .. tostring(decision.family) .. tr(". Shorten the prompt.")
		end
		if snapshot then
			local combined = direct_prompt.with_snapshot(objective, snapshot, max_chars)
			if not combined then return nil, tr("No room for a snapshot. Shorten the goal or choose Off.") end
			objective = combined
		end
		return "/goal " .. objective, nil
	end
	local prompt = if snapshot then assert(direct_prompt.with_snapshot(raw_prompt, snapshot)) else raw_prompt
	if type(req.skill) == "string" and req.skill ~= "" then
		prompt = prefix .. req.skill .. i18n.text(locale, "\n\nRead the skill instructions before starting.\n\n") .. prompt
	end
	if req.readonly == true then
		prompt ..= readonly
	end
	if is_new_worker then
		prompt ..= receipt
	end
	return prompt, nil
end

function Service.toast(cx: WindowCx, req: Result, result: Result)
	local label = worker_display_name(req.name, clean_title(req.title))
	local message = if result.queued then tr("Queued · ") .. label .. tr(" (position ") .. result.queue_len .. tr(")")
		elseif result.interrupting then tr("Interrupting and sending a new prompt · ") .. label
		elseif result.ok then tr("Sent to ") .. req.name else tr(tostring(result.error), req._host)
	cx:toast(if result.ok then "success" else "error", message, result.warning)
end

local function dispatch(cx: WindowCx, req: Result, decision: Result, parent: number?, opts: DispatchOptions)
	if not opts.responder.current(cx) then return end
	local from_queue = opts.queued ~= nil
	local remote_seq = opts.remote_seq
	local function respond(result: Result)
		opts.responder.done(result, cx)
	end
	local function fail(message: string)
		respond({ ok = false, error = message })
	end
	if remote_seq == -1 then
		fail("could not verify the remote ACP sequence before sending")
		return
	end
	if decision.role ~= req.role or type(decision.command) ~= "string" or type(decision.cwd) ~= "string"
		or type(decision.fingerprint) ~= "string" or (decision.scope ~= "personal" and decision.scope ~= "work")
		or (decision.scope == "work" and decision.work_allowed ~= true) then
		fail("invalid or unauthorized launch policy decision")
		return
	end
	local active_host_key = current_host(cx)
	local target_host_key = if type(req._host) == "string" then req._host else active_host_key
	local key = worker_key(target_host_key, req.name)
	local previous_worker = workers[key]
	if req.new_worker == true and previous_worker then
		fail("worker name is already in use")
		return
	end
	if req.worker_pane ~= nil and (not previous_worker or previous_worker.pane ~= req.worker_pane) then
		fail("the selected warm worker changed")
		return
	end
	if previous_worker and (restoring[previous_worker.pane] or not pane_on_host(cx, previous_worker.pane, target_host_key)) then
		fail("the worker's host or pane is unavailable")
		return
	end
	local existing = previous_worker and agent_at(cx, previous_worker.pane)
	if opts.carly_session and req.notify_parent and (not parent or not opts.notify_target
		or opts.notify_target.session ~= opts.carly_session
		or not same_parent(parent_target(cx, parent, target_host_key), opts.notify_target)) then
		fail("notification target is no longer available")
		return
	end
	if previous_worker then
		if previous_worker.legacy then
			fail("this name belongs to a legacy worker. Stop it before using the name")
			return
		end
		if opts.carly_session then
			existing = Service.session_agent(cx, previous_worker, target_host_key, opts.carly_session)
			if not existing or (req.notify_parent and previous_worker.parent ~= parent) then
				fail("worker or notification target is no longer available")
				return
			end
		elseif not parent_for(cx, previous_worker) or not pane_on_host(cx, previous_worker.parent, target_host_key)
			or not Service.bound_agent(cx, previous_worker) then
			fail("worker pane, parent, or launch identity changed")
			return
		end
		local origin_tab = if parent then tab_at(cx, cx.session:tab_of(parent)) else nil
		if origin_tab and origin_tab.session ~= previous_worker.session then
			fail("worker belongs to another Tern session. Choose a different --name")
			return
		end
		if previous_worker.role ~= decision.role or previous_worker.scope ~= decision.scope or previous_worker.cwd ~= decision.cwd
			or previous_worker.fingerprint ~= decision.fingerprint
		then
			fail("worker name already belongs to a different scope, workspace or launch configuration. Choose a different --name")
			return
		end
		if existing and existing.state ~= "exited" then
			if normalize_cwd(existing.cwd) ~= normalize_cwd(previous_worker.cwd) then
				fail("worker changed its working directory. Start a worker with a different name")
				return
			end
			if existing.command ~= previous_worker.command then
				fail("worker launch command changed")
				return
			end
			if (if type(existing.model) == "string" then existing.model else nil) ~= decision.observed_model then
				fail("worker's model changed while the request was being authorized")
				return
			end
			local expected = if type(decision.model) == "string" then decision.model:lower() else nil
			local model = if type(existing.model) == "string" then existing.model:lower():match("^[^:]+") else nil
			if expected and model and (decision.family == "codex" or model:find("/", 1, true)) then
				local matches = (model == expected)
				if not matches and decision.family == "codex" then
					local norm_exp = expected:gsub("^gpt%-", ""):gsub("%-", " "):gsub("%s+", " ")
					local norm_obs = model:gsub("^gpt[%s%-]+", ""):gsub("%-", " "):gsub("%s+", " ")
					matches = (norm_exp == norm_obs)
				end
				if not matches then
					fail("worker's active model differs from the requested launch model")
					return
				end
			end
		end
	end

	if req.worker_pane ~= nil and (not existing or existing.state == "exited") then
		fail("the selected warm worker exited")
		return
	end
	local replacing = previous_worker ~= nil and (req.fresh == true or not existing or existing.state == "exited")
	local new_worker = previous_worker == nil or replacing
	local placement: Placement = if req.placement then req.placement :: Placement
		elseif previous_worker then observed_placement(cx, previous_worker) else Service.placement(decision.default_placement) or "child_tab"
	local wait = req.wait == true
	local timeout = request_timeout(req)
	local focus = req.focus == true
	local current_focus = cx.session:focused()
	local active_panel = panel.pane(current_focus)
	if active_panel and current_focus == active_panel.pane then current_focus = active_panel.anchor end
	local selected_parent = if previous_worker then previous_worker.parent else parent
	local parent_tab = if selected_parent then tab_at(cx, cx.session:tab_of(selected_parent)) else nil
	if new_worker and (not selected_parent or not pane_on_host(cx, selected_parent, target_host_key) or not parent_tab
		or (parent_tab.session ~= cx.sessions:current().id and not opts.targeted) or active_host_key ~= target_host_key) then
		fail(if active_host_key ~= target_host_key
			then "switch Tern to host '" .. target_host_key .. "' before starting a new worker there"
			else "the originating workspace is no longer active")
		return
	end

	local prompt, prompt_err = compose_prompt(req, decision, new_worker, opts.snapshot)
	if not prompt then
		fail(prompt_err or "invalid prompt")
		return
	end

	if not opts.responder.current(cx) then return end
	if replacing and previous_worker then
		local active = turns[previous_worker.pane]
		if existing and existing.state ~= "exited" and ((active and not active.result) or existing.state ~= "idle") then
			fail("worker is busy. Wait for the current turn before replacing it")
			return
		end
		local stopped, why = stop_worker(cx, previous_worker, "worker replaced")
		if not stopped then
			fail(why or "could not replace worker")
			return
		end
	end

	local worker: Worker? = if replacing then nil else previous_worker
	if worker and existing then
		local state = worker_runtime(worker)
		local active = turns[worker.pane]
		local active_busy = (active and not active.result) or existing.state ~= "idle"
		if active_busy or (not from_queue and queue_len(worker) > 0) then
			local mode = req.on_busy
			if from_queue or mode == nil or mode == "reject" then
				fail(if state and state.fault then "worker has a retryable fault. Retry it or clear its queue before sending a new task"
					else "worker is busy. Wait for the current turn or interrupt it")
				return
			end
			local pending_worker = worker
			local item: QueuedTurn = {
				request = {
					name = worker.name, prompt = req.prompt, skill = req.skill, readonly = req.readonly,
					title = clean_title(req.title), notify_parent = req.notify_parent, work_confirmed = req.work_confirmed,
					personal_only = req.personal_only, cwd = req.cwd, role = req.role, preset = req.preset,
					model = req.model, effort = req.effort, no_subagents = req.no_subagents, goal = req.goal,
					on_busy = "reject", _host = target_host_key, worker_pane = worker.pane,
				},
				parent = parent, queued_at = os.time(), notify_target = opts.notify_target, snapshot = opts.snapshot, carly_session = opts.carly_session,
			}
			if mode == "queue" then
				if #state.pending_queue >= MAX_QUEUE then
					fail("worker queue is full (maximum 8 pending messages)")
					return
				end
				table.insert(state.pending_queue, item)
				save_state()
				respond({ ok = true, queued = true, queue_len = queue_len(worker), name = worker.name, pane = worker.pane })
				pump_worker(cx, worker)
			else
				clear_queue(worker)
				state.fault = nil
				state.interrupt_pending = item
				save_state()
				if existing.state ~= "idle" then
					state.interrupt_timer = tern.timer(10000, function(next_cx)
						interrupt_timeout(next_cx, pending_worker, item)
					end)
					local ok, err = interrupt_worker(cx, pending_worker)
					if not ok then
						clear_queue(worker)
						fail("could not interrupt worker: " .. tostring(err))
						refresh(cx)
						return
					end
				end
				respond({ ok = true, interrupting = true, queue_len = queue_len(worker), name = worker.name, pane = worker.pane })
				pump_worker(cx, worker)
			end
			refresh(cx)
			return
		end
	end

	local cursor: output.Cursor? = nil
	local tap_prev_seq: number? = nil
	local warning: string? = nil
	local title_changed = false
	if worker and existing then
		cursor = output.cursor(cx, worker.pane, worker.family, existing, prompt)
		if worker.tap_file and target_host_key ~= "local" then
			if remote_seq == nil then
				local captured_worker = worker
				local st = worker_runtime(worker)
				local epoch = st.wait_epoch
				if not remote_tap_cursor(worker, function(next_cx, seq)
					if not opts.responder.current(next_cx) then return end
					opts.remote_seq = if seq and worker_registered(captured_worker) and st.wait_epoch == epoch then seq else -1
					dispatch(next_cx, req, decision, parent, opts)
				end) then fail("could not read the remote ACP sequence before sending") end
				return
			end
			tap_prev_seq = remote_seq
		else
			tap_prev_seq = tap_cursor(worker)
		end
		local pinfo = cx.session:pane(worker.pane)
		if worker.family ~= "omp" and pinfo and pinfo.parked == true then
			local anchor = worker.parent
			if opts.carly_session and not req.notify_parent and parent and not Service.has_layout_parent(cx, worker, target_host_key) then
				anchor = parent
			end
			local tab = tab_at(cx, cx.session:tab_of(anchor))
			if tab and tab.session == worker.session and current_focus and tab.id == cx.session:tab_of(current_focus)
				and pane_on_host(cx, anchor, target_host_key) and cx.session:pane(anchor) then
				local moved = cx.layout:move(worker.pane, anchor, "right", { focus = false })
				if not moved then
					fail("could not mount the ACP worker beside its parent")
					return
				end
				worker.deferred = placement ~= "split"
				worker.placement = placement
			else
				fail("open the worker's parent tab to wake this parked ACP worker")
				return
			end
		end
		if not opts.responder.current(cx) then return end
		local delivered, ask_error = pcall(function()
			cx.agents:ask((worker :: Worker).pane, prompt)
		end)
		if not delivered then
			finish_placement(cx, worker)
			fail(tostring(ask_error))
			return
		end
		local title = clean_title(req.title)
		if title and title ~= worker.title then
			worker.title = title
			title_changed = true
		end
	else
		assert(selected_parent and parent_tab)
		local tap_file = if valid_tap_path(target_host_key, decision.tap_file) then decision.tap_file else nil
		local command = decision.launch_command or decision.command
		if decision.launch_command and not tap_file then
			fail("invalid ACP tap launch decision")
			return
		end
		local cross_session = parent_tab.session ~= cx.sessions:current().id
		if cross_session then
			cx.layout:focus(selected_parent)
			if cx.sessions:current().id ~= parent_tab.session or current_host(cx) ~= target_host_key then
				if current_focus then cx.layout:focus(current_focus) end
				fail("the target workspace is unavailable")
				return
			end
		end
		local split_here = (placement == "slot" or placement == "split") and cx.session:focused() == selected_parent
		if not opts.responder.current(cx) then return end
		local launched, pane = pcall(function(): number
			return cx.agents:start({ prompt = prompt, cwd = decision.cwd, command = command, how = if split_here then "split" else "tab" })
		end)
		if not launched then
			if current_focus and cx.session:pane(current_focus) then cx.layout:focus(current_focus) end
			fail(tostring(pane))
			return
		end
		if tap_file then tap_prev_seq = 0 end
		local started: Worker = {
			name = req.name, title = clean_title(req.title), role = decision.role, scope = decision.scope, family = decision.family, cwd = decision.cwd,
			pane = pane, parent = selected_parent, session = parent_tab.session, command = command, fingerprint = decision.fingerprint,
			tap_file = tap_file, tap_seq = tap_prev_seq, host_key = target_host_key, goal_capable = decision.goal_capable == true,
			placement = placement, skill = req.skill, readonly = req.readonly == true, readonly_enforced = decision.readonly_enforced == true,
			model_override = req.model, preset_override = req.preset, effort_override = decision.effort or req.effort, no_subagents = req.no_subagents == true,
			deferred = placement == "park",
		}
		workers[key] = started
		worker = started
		cursor = { prompt = prompt }
	end

	assert(worker)
	if worker.goal_capable == nil then worker.goal_capable = decision.goal_capable == true end
	local pane = worker.pane
	local binding = opts.notify_target
	local notify_parent = req.notify_parent == true and binding ~= nil
		and same_parent(parent_target(cx, worker.parent, target_host_key), binding)
	clear_fault(worker)
	local turn = begin_turn(cx, worker, cursor, tap_prev_seq, notify_parent, new_worker, req.work_confirmed, if notify_parent then binding else nil)
	local placed, place_error = pcall(function()
		if title_changed then sync_tree(cx, worker.parent) end
		if not worker.deferred and (new_worker or (req.placement and placement ~= observed_placement(cx, worker)) or focus) then
			if placement == "park" and worker.family ~= "omp" then
				worker.deferred = true
				worker.placement = placement
			else
				local placed, why = place(cx, worker, placement, focus)
				warning = if not placed then (why or "could not place worker") else nil
			end
		end
		if not focus and current_focus and current_focus ~= pane and cx.session:pane(current_focus) then
			if new_worker and worker.family ~= "omp" and cx.session:tab_of(pane) ~= cx.session:tab_of(current_focus) then
				restore_after_acp_start(cx, worker, current_focus)
			elseif cx.session:focused() ~= current_focus then
				pcall(function() cx.layout:focus(current_focus) end)
			end
		end
		if new_worker then
			panel.auto_open(worker.parent)
		end
	end)
	if not placed then warning = tostring(place_error) end
	if wait and not notify_parent then
		attach_waiter(cx, turn, assert(opts.responder.wait_id), timeout, req.return_on_waiting == true)
	else
		respond({ ok = true, name = worker.name, role = worker.role, scope = worker.scope, pane = pane,
			reused = not new_worker, placement = placement, turn_id = turn.id, warning = warning,
			notify_parent = notify_parent, readonly_enforced = worker.readonly_enforced == true })
	end
	save_state()
	observe_turn(cx, turn)
	refresh(cx)
end

local open_delegate_picker: (WindowCx, number?) -> ()
local close_modal: (WindowCx, boolean?) -> ()
local short_model_label: (string) -> string
local build_main_delegation_prompt: (string, Result, Result, Worker?, string) -> string

local function focus_pane_synced(cx: WindowCx, pane: number)
	local focused = cx.session:focused()
	local same_tab = focused ~= nil and cx.session:tab_of(pane) == cx.session:tab_of(focused)
	cx.layout:focus(pane)
	if current_host(cx) == "local" and not (same_tab and focused == pane) then
		pcall(tern.process.run, { TERN_EXE, "focus", "--window", cx:window_key(), tostring(pane) },
			{ timeout_ms = 2000 }, function() end)
	end
end

local function worker_action(cx: WindowCx, worker: Worker, op: string, req: Result, slot_anchor: number?): Result
	local ok, why = true, nil :: string?
	if restoring[worker.pane] or not Service.bound_agent(cx, worker) then
		return { ok = false, error = "worker pane, parent, or launch identity changed" }
	elseif op == "stop" then
		ok, why = stop_worker(cx, worker, "worker stopped")
	elseif worker.legacy then
		return { ok = false, error = "legacy worker is available for cleanup only" }
	elseif op == "focus" then
		local pane = cx.session:pane(worker.pane)
		if pane and not pane.parked then
			focus_pane_synced(cx, worker.pane)
		else
			ok, why = place(cx, worker, "child_tab", true)
			if ok then focus_pane_synced(cx, worker.pane) end
		end
	elseif op == "show" then
		ok, why = place(cx, worker, if req.tab == true or slot_anchor == worker.pane then "child_tab" else "slot",
			req.focus ~= false, slot_anchor)
	elseif op == "hide" then
		ok, why = place(cx, worker, "child_tab", false)
	elseif op == "park" then
		ok, why = place(cx, worker, "park", false)
	elseif op == "float" then
		ok, why = place(cx, worker, "float", req.focus == true)
	elseif op == "clear_queue" then
		local cleared = clear_queue(worker)
		refresh(cx)
		return { ok = true, name = worker.name, pane = worker.pane, cleared = cleared, queue_len = 0 }
	elseif op == "interrupt" then
		clear_queue(worker)
		ok, why = interrupt_worker(cx, worker)
	end
	if ok and req.focus_parent == true then
		pcall(function() cx.layout:focus(worker.parent) end)
	end
	refresh(cx)
	return { ok = ok, error = why, name = worker.name, pane = worker.pane }
end

local function toggle_tree(cx: WindowCx, mode: any)
	tree_collapsed = if mode == "collapse" then true elseif mode == "expand" then false else not tree_collapsed
	local parents: { [number]: boolean } = {}
	for _, worker in pairs(workers) do
		parents[worker.parent] = true
	end
	for parent in pairs(parents) do
		sync_tree(cx, parent)
	end
	save_state()
	refresh(cx)
end

local function authorize_send(cx: WindowCx, req: Result, callback: (Result, WindowCx) -> (), on_error: (string, WindowCx?) -> ())
	local host = if type(req._host) == "string" then req._host else current_host(cx)
	local worker = if type(req.name) == "string" then workers[worker_key(host, req.name)] else nil
	local agent = if worker and not restoring[worker.pane] then agent_at(cx, worker.pane) else nil
	local goal = req.goal == true and not (type(req.prompt) == "string" and direct_prompt.is_goal_control(req.prompt))
	local policy = {
		op = "send", role = req.role, cwd = req.cwd, preset = req.preset, model = req.model, effort = req.effort,
		live_model = if agent and type(agent.model) == "string" then agent.model else nil,
		tap_launch = req.prompt ~= nil and (not agent or agent.state == "exited" or req.fresh == true),
		work_confirmed = req.work_confirmed, personal_only = req.personal_only, readonly = req.readonly, no_subagents = req.no_subagents,
		goal = goal, goal_capable = if worker and worker.goal_capable ~= nil and req.fresh ~= true then worker.goal_capable else goal,
	}
	call_policy(host, policy, callback, on_error)
end

pump_worker = function(cx: WindowCx, worker: Worker)
	if unloading or not worker_registered(worker) or restoring[worker.pane]
		or not pane_on_host(cx, worker.pane, worker_host_key(worker)) then return end
	local state = runtime[worker.pane]
	if not state or state.dispatching or state.fault or state.fault_timer then return end
	local replacement = state.interrupt_pending
	local item = replacement or state.pending_queue[1]
	if not item and not state.interrupted_turn then return end
	local agent = agent_at(cx, worker.pane)
	if not agent or agent.state ~= "idle" then return end
	local active = turns[worker.pane]
	if active and not active.result then
		if state.interrupted_turn == active.id and not active.complete and not state.idle_timer then
			state.idle_timer = tern.timer(100, function(next_cx)
				state.idle_timer = nil
				if not next_cx or unloading or not worker_registered(worker) or state.interrupted_turn ~= active.id
					or turns[worker.pane] ~= active or active.complete then return end
				local live = agent_at(next_cx, worker.pane)
				if live and live.state == "idle" then
					settle_turn(active, { ok = false, result = "interrupted", error = "worker interrupted" }, next_cx)
				end
			end)
		end
		return
	end
	if not item then return end
	if state.interrupt_timer then
		state.interrupt_timer:cancel()
		state.interrupt_timer = nil
	end
	item.request._host = worker_host_key(worker)
	item.request.worker_pane = worker.pane
	state.dispatching = item

	local function current(): boolean
		return worker_registered(worker) and state.dispatching == item
	end
	local function remove()
		state.dispatching = nil
		if state.interrupt_pending == item then
			state.interrupt_pending = nil
		else
			table.remove(state.pending_queue, 1)
		end
		save_state()
	end
	local function advance()
		tern.timer(0, function(next_cx)
			if next_cx then pump_worker(next_cx, worker) end
		end)
	end
	local function failed(message: string, ready_cx: WindowCx)
		state.dispatching = nil
		ready_cx:toast("error", tr("Queued prompt not sent · ") .. worker.name, message)
		refresh(ready_cx)
	end
	authorize_send(cx, item.request, function(decision, next_cx)
		if not current() then return end
		local live, turn = agent_at(next_cx, worker.pane), turns[worker.pane]
		if not live or live.state == "exited" then
			failed(tr("Worker unavailable"), next_cx)
		elseif live.state ~= "idle" or (turn and not turn.result) or state.fault or state.fault_timer then
			state.dispatching = nil
		else
			dispatch(next_cx, item.request, decision, item.parent, {
				queued = item, notify_target = item.notify_target, snapshot = item.snapshot, carly_session = item.carly_session,
				responder = { current = current, done = function(result, ready_cx)
					if not ready_cx or not current() then return end
					Service.toast(ready_cx, item.request, result)
					if result.ok then
						remove()
						advance()
					else
						state.dispatching = nil
					end
					refresh(ready_cx)
				end },
			})
		end
	end, function(message, error_cx)
		if current() and error_cx then failed(message, error_cx) end
	end)
end

local function recovery_agent(cx: WindowCx, worker: Worker): AgentBlock?
	if unloading or worker.legacy or not parent_for(cx, worker) then return nil end
	return Service.bound_agent(cx, worker)
end

local function authorize_recovery(cx: WindowCx, worker: Worker, confirmed: boolean, callback: (WindowCx, AgentBlock) -> (),
	fail: (string, WindowCx?) -> (), carly: CarlyOrigin?)
	local function resolve(ready: WindowCx): AgentBlock?
		if carly then return Service.session_agent(ready, worker, carly.host, carly.session) end
		if not pane_on_host(ready, worker.parent, worker_host_key(worker)) then return nil end
		return recovery_agent(ready, worker)
	end
	local agent = resolve(cx)
	if not agent then
		fail("worker pane, parent, or launch identity changed", cx)
		return
	end
	local live_model = if type(agent.model) == "string" then agent.model else nil
	call_policy(worker_host_key(worker), {
		op = "send", cwd = worker.cwd, role = worker.role, preset = worker.preset_override,
		model = worker.model_override, effort = worker.effort_override, live_model = live_model,
		readonly = worker.readonly == true, no_subagents = worker.no_subagents == true,
		work_confirmed = confirmed, personal_only = worker.scope == "personal",
		goal_capable = worker.goal_capable,
	}, function(decision, later)
		local live = resolve(later)
		local model = if live and type(live.model) == "string" then live.model else nil
		if not live or model ~= live_model
			or decision.scope ~= worker.scope or decision.role ~= worker.role
			or decision.cwd ~= worker.cwd or decision.fingerprint ~= worker.fingerprint
			or (worker.scope == "work" and decision.work_allowed ~= true) then
			fail("[SCOPE BLOCKED] Worker authorization changed. Stop it and create a new worker.", later)
			return
		end
		callback(later, live)
	end, fail)
end

local function answer_worker(cx: WindowCx, worker: Worker, req: Result, respond: (Result) -> (), still_connected: (() -> boolean)?)
	local state = worker_runtime(worker)
	local turn, epoch = turns[worker.pane], state.wait_epoch
	local function fail(err: string)
		respond({ ok = false, error = err, name = worker.name, pane = worker.pane })
	end
	authorize_recovery(cx, worker, req.work_confirmed == true, function(later, agent)
		if still_connected and not still_connected() then return end
		if agent.state ~= "waiting_input" or turns[worker.pane] ~= turn or state.wait_epoch ~= epoch then
			fail("worker is no longer waiting on this input")
			return
		end
		if state.answering then
			fail("an answer is already being sent to this worker")
			return
		end
		state.answering = true
		local function active(ready: WindowCx): boolean
			if still_connected and not still_connected() then return false end
			local live = recovery_agent(ready, worker)
			return live ~= nil and live.state == "waiting_input" and live.model == agent.model
				and state.wait_epoch == epoch and turns[worker.pane] == turn
		end
		-- Sample before sending so a fast chained prompt cannot become the baseline.
		local episode = state.waiting
		local snippet = if episode and not episode.answered then episode.snippet else nil
		local answered_snippet = if turn and not turn.complete
			then snippet or tsp.waiting_summary(later, worker.pane) or waiting_snippet(later, turn) else nil
		tsp.answer(later, worker.pane, req, active, function(result)
			state.answering = nil
			local waiting = state.waiting
			if result.ok and turn and waiting and waiting.turn_id == turn.id and turns[worker.pane] == turn and state.wait_epoch == epoch then
				waiting.parent_message = nil
				waiting.answered = true
				waiting.answered_snippet = answered_snippet
				if waiting.recheck_timer then waiting.recheck_timer:cancel() end
				waiting.recheck_timer = tern.timer(2200, function(ready)
					waiting.recheck_timer = nil
					if not ready or not waiting.answered or not still_waiting(ready, worker, waiting) then return end
					local fresh = tsp.waiting_summary(ready, worker.pane) or waiting_snippet(ready, turn)
					if fresh ~= waiting.answered_snippet then
						waiting.answered = nil
						waiting.snippet = fresh
						notify_waiting_waiters(turn, fresh)
						refresh(ready)
					end
				end)
			end
			respond({ ok = result.ok, error = result.error, results = result.results, name = worker.name, pane = worker.pane })
		end)
	end, fail)
end

local function retry_worker(cx: WindowCx, worker: Worker, req: Result, id: string?, respond: (Result) -> (),
	still_connected: (() -> boolean)?)
	local state = worker_runtime(worker)
	local previous = turns[worker.pane]
	local fault = state.fault
	local function fail(err: string)
		respond({ ok = false, error = err, name = worker.name, pane = worker.pane })
	end
	if req.return_on_waiting == true and req.wait ~= true then
		fail("--return-on-waiting requires --wait")
		return
	end
	if req.wait == true and req.notify_parent == true then
		fail("choose --wait or --notify-parent")
		return
	end
	local timeout = request_timeout(req)
	authorize_recovery(cx, worker, req.work_confirmed == true, function(later, agent)
		local function check(ready: WindowCx): AgentBlock?
			if still_connected and not still_connected() then return nil end
			local live = recovery_agent(ready, worker)
			return if live and live.model == agent.model and live.state == "idle" and not live.delivery_error
				and turns[worker.pane] == previous and state.fault == fault and not state.suppressed_fault
				and not state.dispatching and not (previous and not previous.result) then live else nil
		end
		if not check(later) then
			fail("worker changed or is busy")
			return
		end
		if not fault then
			local retryable = tsp.inspect_fault_surface(later, worker.pane)
			if not retryable then
				fail("worker has no retryable fault")
				return
			end
		end
		local notify = req.notify_parent == true
		local function start(ready: WindowCx, seq: number?)
			local live = check(ready)
			if not live then
				fail("worker changed while preparing retry")
				return
			end
			local pane = worker.pane
			local info = ready.session:pane(pane)
			local mounted = false
			if info and info.parked and worker.family ~= "omp" then
				local focused = ready.session:focused()
				if not focused or ready.session:tab_of(focused) ~= ready.session:tab_of(worker.parent)
					or not ready.layout:move(pane, worker.parent, "right", { focus = false }) then
					fail("open the worker's parent tab to wake this parked ACP worker")
					return
				end
				worker.deferred = true
				mounted = true
			end
			local tap_seq, old_started, old_target, old_confirmed =
				worker.tap_seq, worker.turn_started_at, worker.notify_target, worker.notify_work_confirmed
			local cursor = output.cursor(ready, pane, worker.family, live, "/retry")
			local target = if notify then parent_target(ready, worker.parent, worker_host_key(worker)) else nil
			local turn = begin_turn(ready, worker, cursor, seq, notify, false, req.work_confirmed, target)
			local ok, reason = pcall(function()
				local sent, err = tsp.retry(ready, pane)
				if err then error(err, 0) end
				if not sent then ready.agents:ask(pane, "/retry") end
			end)
			if not ok then
				turns[pane] = previous
				worker.active_turn, worker.notify_parent = nil, nil
				worker.tap_seq, worker.turn_started_at, worker.notify_target = tap_seq, old_started, old_target
				worker.notify_work_confirmed = old_confirmed
				if mounted then finish_placement(ready, worker) end
				fail("could not retry worker: " .. tostring(reason))
				return
			end
			clear_fault(worker)
			if id and req.wait == true then
				attach_waiter(ready, turn, id, timeout, req.return_on_waiting == true)
			else
				respond({ ok = true, name = worker.name, pane = pane, turn_id = turn.id, notify_parent = notify, scope = worker.scope })
			end
			save_state()
			observe_turn(ready, turn)
			refresh(ready)
		end
		local path = worker.tap_file
		if path and not valid_tap_path(worker_host_key(worker), path) then fail("invalid ACP tap launch decision") return end
		if path and worker_host_key(worker) ~= "local" then
			local epoch = state.wait_epoch
			if not remote_tap_cursor(worker, function(ready, seq)
				if seq and state.wait_epoch == epoch then start(ready, seq)
				else fail("could not verify the remote ACP sequence before retry") end
			end) then fail("could not read ACP capture before retry") end
			return
		end
		local tap = if path then output.read_tap(path) else nil
		if path and not tap and tern.fs.exists(path) then
			if not read_tap_async("local", path, 0, nil, function(record, ready)
				if record then start(ready, math.max(worker.tap_seq or 0, record.seq))
				else fail("could not read ACP capture before retry") end
			end) then fail("could not read ACP capture before retry") end
			return
		end
		start(later, if path then math.max(worker.tap_seq or 0, if tap then tap.seq else 0) else nil)
	end, fail)
end

local function restore_runtime(cx: WindowCx, initial: boolean?)
	if not reconcile_workers(cx) and not initial then return end
	for _, turn in ipairs(reloaded_finished_turns) do
		if turn.result then
			if turn.notify_parent then
				deliver_parent_notification(cx, turn, turn.result)
			end
		else
			finish_output(cx, turn)
		end
	end
	table.clear(reloaded_finished_turns)
	for _, turn in ipairs(reloaded_active_turns) do
		observe_turn(cx, turn)
	end
	table.clear(reloaded_active_turns)
	for parent_pane in pairs(pending_notices) do
		flush_parent_notices(cx, parent_pane)
	end
	for _, worker in pairs(workers) do
		pump_worker(cx, worker)
	end
	save_state()
end

local function find_main_parent(cx: WindowCx, host: string, req_cwd: string?, origin_pane: number?): (number?, string, string?)
	local panes = panes_for_host(cx, host)
	if not panes then return nil, "none", nil end
	local origin_session: number? = nil
	local origin_cwd = req_cwd
	local function live_parent_agent(p: number?): (number?, string, string?)
		local candidate = parent_at(cx, p)
		if candidate and table.find(panes, candidate) then
			local ag = agent_at(cx, candidate)
			if ag and ag.state ~= "exited" then
				local info = cx.session:pane(candidate)
				return candidate, tostring(ag.state), if info then info.title else nil
			end
		end
		return nil, "none", nil
	end
	if origin_pane and table.find(panes, origin_pane) then
		local p, st, title = live_parent_agent(origin_pane)
		if p then return p, st, title end
		local origin_tab = cx.session:tab_of(origin_pane)
		local tab = tab_at(cx, origin_tab)
		if tab then origin_session = tab.session end
		origin_cwd = cwd_at(cx, origin_pane) or origin_cwd
		if origin_tab then
			for _, ag in ipairs(cx.agents:list()) do
				if ag.pane ~= origin_pane and table.find(panes, ag.pane) and ag.state ~= "exited"
					and cx.session:tab_of(ag.pane) == origin_tab and parent_at(cx, ag.pane) == ag.pane then
					local info = cx.session:pane(ag.pane)
					return ag.pane, tostring(ag.state), if info then info.title else nil
				end
			end
		end
	end
	local function matches(pane: number): boolean
		local tab = tab_at(cx, cx.session:tab_of(pane))
		return (not origin_session or (tab ~= nil and tab.session == origin_session))
			and (not origin_cwd or origin_cwd == "" or cwd_at(cx, pane) == origin_cwd)
	end
	local fp, fst, ftitle = live_parent_agent(cx.session:focused())
	if fp and matches(fp) then return fp, fst, ftitle end
	local cur_session = cx.sessions:current().id
	local best_pane: number? = nil
	local best_state = "none"
	local best_title: string? = nil
	local best_score = -1
	for _, ag in ipairs(cx.agents:list()) do
		if table.find(panes, ag.pane) and ag.state ~= "exited" and parent_at(cx, ag.pane) == ag.pane and matches(ag.pane) then
			local score = 0
			local t = tab_at(cx, cx.session:tab_of(ag.pane))
			if t and t.session == cur_session then
				score += 2
			end
			if score > best_score or (score == best_score and (best_pane == nil or ag.pane > best_pane)) then
				local info = cx.session:pane(ag.pane)
				best_pane = ag.pane
				best_state = tostring(ag.state)
				best_title = if info then info.title else nil
				best_score = score
			end
		end
	end
	return best_pane, best_state, best_title
end

function Service.verify_restore(cx: WindowCx, worker: Worker)
	restore_checks[worker] = "pending"
	authorize_recovery(cx, worker, false, function(ready)
		restore_checks[worker] = "verified"
		restore_runtime(ready)
		refresh(ready)
	end, function(message, later)
		restore_checks[worker] = nil
		if unloading or not worker_registered(worker) then return end
		worker.legacy = true
		worker.active_turn, worker.notify_parent, worker.notify_target = nil, nil, nil
		runtime[worker.pane] = nil
		tern.log.warn("tern-delegate restore denied:", worker.name, message)
		if later then
			later:toast("error", tr("Worker needs to be recreated"), worker.name)
			restore_runtime(later)
			refresh(later)
		end
	end)
end

function Service.list_workers(cx: WindowCx, host: string, work_allowed: boolean, session: number?): ({ Snapshot }, number?)
	local visible: { Snapshot } = {}
	local visible_slot: number? = nil
	for _, snap in ipairs(snapshots_for_host(cx, host)) do
		local worker = workers[worker_key(host, snap.name)]
		if (snap.scope == "personal" or work_allowed) and worker
			and (not session or Service.session_agent(cx, worker, host, session)) then
			table.insert(visible, snap)
			if snap.in_slot then visible_slot = snap.pane end
		end
	end
	return visible, visible_slot
end

function Service.list(cx: WindowCx, req: Result, responder: Responder, session: number?)
	local host = req._host
	local function collect(later: WindowCx, allowed: boolean)
		if not responder.current(later) then return end
		local rows, visible_slot = Service.list_workers(later, host, allowed, session)
		responder.done({ ok = true, workers = tern.json.array(rows), slot_pane = visible_slot }, later)
	end
	if req.cwd == nil then collect(cx, false) return end
	call_policy(host, { op = "context", cwd = req.cwd, work_confirmed = req.work_confirmed,
		personal_only = req.personal_only }, function(decision, later)
		collect(later, decision.work_allowed == true)
	end, function(message, later) responder.done({ ok = false, error = message }, later) end)
end

function Service.show_worker(cx: WindowCx, worker: Worker, req: Result, responder: Responder, carly: CarlyOrigin?)
	local function fail(message: string, later: WindowCx?)
		responder.done({ ok = false, error = message }, later)
	end
	local host = worker_host_key(worker)
	call_policy(host, { op = "context", cwd = req.cwd, work_confirmed = req.work_confirmed,
		personal_only = req.personal_only }, function(decision, later)
		if not responder.current(later) then return end
		if worker.scope == "work" and decision.work_allowed ~= true then
			fail("[SCOPE BLOCKED] Work authorization required", later)
			return
		end
		authorize_recovery(later, worker, req.work_confirmed == true, function(ready)
			if responder.current(ready) then
				local anchor = if carly and not Service.has_layout_parent(ready, worker, host) then carly.pane else nil
				responder.done(worker_action(ready, worker, if req.focus_only then "focus" else "show", req, anchor), ready)
			end
		end, fail, carly)
	end, fail)
end

function Service.send_task(cx: WindowCx, req: Result, parent: number?, opts: DispatchOptions)
	local responder = opts.responder
	local function fail(message: string, later: WindowCx?)
		responder.done({ ok = false, error = message }, later)
	end
	if req.return_on_waiting == true and (req.wait ~= true or req.notify_parent == true) then
		fail("--return-on-waiting requires --wait without --notify-parent", cx)
		return
	end
	if not valid_name(req.name) or type(req.prompt) ~= "string" or not req.prompt:match("%S")
		or (req.placement ~= nil and not Service.placement(req.placement)) or (req.skill ~= nil and not valid_name(req.skill))
		or type(req.role) ~= "string" or req.command ~= nil or req.scope ~= nil
		or req.backend ~= nil or req.host ~= nil or req.env ~= nil or req.guards ~= nil or req.launch_command ~= nil
		or (req.on_busy ~= nil and not busy_modes[req.on_busy])
		or (req.wait == true and (not responder.wait_id or req.on_busy == "queue" or req.on_busy == "interrupt"))
	then
		fail("invalid send request", cx)
		return
	end
	req.placement = Service.placement(req.placement)
	if req.prompt:match("^%s*/goal%s+") and not direct_prompt.is_goal_control(req.prompt) then req.goal = true end
	request_timeout(req)
	local worker = workers[worker_key(req._host, req.name)]
	local notify_pane = if worker then worker.parent else parent
	if notify_pane and req.notify_parent == true then opts.notify_target = parent_target(cx, notify_pane, req._host) end
	authorize_send(cx, req, function(decision, later)
		if not responder.current(later) then return end
		if workers[worker_key(req._host, req.name)] ~= worker then
			fail("worker changed while authorizing request", later)
			return
		end
		dispatch(later, req, decision, parent, opts)
	end, fail)
end

local function handle_rpc(req: Result, cx: WindowCx)
	local id = req.req_id
	local op = req.op
	local req_host = if type(req._host) == "string" and req._host ~= "" then req._host else "local"
	req._host = req_host
	local transport = bridge
	local function respond(result: Result)
		if bridge == transport then
			reply(id, result)
		end
	end
	local function fail(message: string)
		respond({ ok = false, error = message })
	end
	if req.host ~= nil or req.command ~= nil or req.env ~= nil or req.backend ~= nil or req.guards ~= nil
		or req.launch_command ~= nil or (req.nonce ~= nil and not host_runtime.valid_token(req.nonce))
		or (req.token ~= nil and not host_runtime.valid_token(req.token)) then
		fail("invalid request fields")
		return
	end
	if not supported_host(req_host) or not panes_for_host(cx, req_host) then
		fail("unsupported or disconnected Tern host: " .. req_host)
		return
	end
	if op == "panel.action" or op == "panel.bind" then
		local pane, token = req.pane, req.token
		if type(pane) ~= "number" or pane <= 0 or pane % 1 ~= 0 or not pane_on_host(cx, pane, req_host)
			or not host_runtime.valid_token(token) then
			fail("invalid Live Panel binding")
			return
		end
		local handled: boolean
		if op == "panel.bind" then
			handled = panel.attach(cx, pane, token)
		elseif type(req.cols) == "number" and type(req.rows) == "number"
			and req.cols >= 1 and req.cols <= 10000 and req.rows >= 1 and req.rows <= 10000 then
			handled = panel.action(cx, pane, token, nil, nil, req.cols, req.rows)
		elseif type(req.act) == "string" and #req.act <= 256
			and (req.value == nil or type(req.value) == "string" or type(req.value) == "number") then
			handled = panel.action(cx, pane, token, req.act, req.value, nil, nil)
		else
			handled = false
		end
		if handled then respond({ ok = true }) else fail("Live Panel action or pane is no longer available") end
		return
	end
	restore_runtime(cx)
	if (op == "pick" or op == "panel" or op == "tray" or op == "tree" or op == "popouts") and current_host(cx) ~= req_host then
		fail("switch Tern to the requesting host first")
		return
	end
	if op == "ping" then
		local cur_host = current_host(cx)
		respond({ ok = true, window = cx:window_key(), focused = if cur_host == req_host then cx.session:focused() else nil, host = req_host, active_host = cur_host, protocol = 2 })
	elseif op == "ls" then
		Service.list(cx, req, {
			current = function() return bridge == transport end,
			done = function(result, next_cx)
				if result.ok and next_cx then
					local main, state, title = find_main_parent(next_cx, req_host, req.cwd, req.parent_pane)
					local root = if current_host(next_cx) == req_host then parent_at(next_cx, next_cx.session:focused()) else main
					local opened = root ~= nil and panel.is_open(root)
					result.tray_open, result.panel_open, result.tree_collapsed = opened, opened, tree_collapsed
					result.parent_pane, result.parent_state, result.parent_title = main, state, title
					result.parent_cwd = if main then cwd_at(next_cx, main) else nil
				end
				respond(result)
			end,
		})
	elseif op == "pick" then
		if req.close == true then
			close_modal(cx, true)
		else
			open_delegate_picker(cx)
		end
		respond({ ok = true })
	elseif op == "panel" or op == "tray" then
		if req.mode ~= nil and req.mode ~= "show" and req.mode ~= "hide" and req.mode ~= "toggle"
			and req.mode ~= "pip" and req.mode ~= "dock" and not live_layout.mode(req.mode) then
			fail("panel mode must be show, hide, toggle, pip, dock, auto, right or bottom")
			return
		end
		local parent = parent_at(cx, cx.session:focused())
		local enabled, is_floating = panel.toggle(cx, parent, req.mode)
		local opened = parent ~= nil and panel.is_open(parent)
		respond({ ok = true, panel_enabled = enabled, panel_open = opened, floating = is_floating,
			tray_enabled = enabled, tray_open = opened, parent = parent })
	elseif op == "popouts" then
		if req.mode ~= nil and req.mode ~= "on" and req.mode ~= "off" and req.mode ~= "toggle" and req.mode ~= "limit" then
			fail("popouts mode must be on, off, toggle or limit")
			return
		end
		local config = panel.popouts(cx, req.mode)
		respond({ ok = true, enabled = config.enabled, limit = config.limit })
	elseif op == "tree" then
		toggle_tree(cx, req.mode)
		respond({ ok = true, tree_collapsed = tree_collapsed })
	elseif op == "send" then
		local origin = if type(req.parent_pane) == "number" then req.parent_pane else cx.session:focused()
		local parent = if origin and pane_on_host(cx, origin, req_host) then parent_at(cx, origin) else nil
		Service.send_task(cx, req, parent, {
			responder = { current = function() return bridge == transport end, done = respond, wait_id = id },
		})
	elseif op == "delegate_main" then
		local context_mode = tostring(req.context_mode or "")
		if (context_mode ~= "brief" and context_mode ~= "handoff")
			or (req.placement ~= nil and not Service.placement(req.placement))
			or (req.skill ~= nil and not valid_name(req.skill))
			or type(req.role) ~= "string" or req.command ~= nil or req.scope ~= nil
			or (req.on_busy ~= nil and not busy_modes[req.on_busy])
		then
			fail("invalid delegate_main request")
			return
		end
		local parent = find_main_parent(cx, req_host, if type(req.cwd) == "string" then req.cwd else nil, if type(req.parent_pane) == "number" then req.parent_pane else nil)
		local binding = if parent then parent_target(cx, parent, req_host) else nil
		if not parent or not binding then
			fail(tr("No active main agent found. Use direct send."))
			return
		end
		local warm_worker: Worker? = nil
		if req.is_warm == true then
			local w = if type(req.name) == "string" then workers[worker_key(req_host, req.name)] else nil
			local live = w and agent_at(cx, w.pane)
			if w and not w.legacy and not restoring[w.pane] and w.session == binding.session
				and pane_on_host(cx, w.pane, req_host) and live and live.state ~= "exited"
				and (req.worker_pane == nil or req.worker_pane == w.pane) then
				warm_worker = w
			else
				fail(tr("Selected worker changed or disappeared"))
				return
			end
		end
		local request: Result = {
			_host = req_host,
			name = if warm_worker then warm_worker.name else nil,
			title = if warm_worker then warm_worker.title else nil,
			role = req.role,
			cwd = if type(req.cwd) == "string" and req.cwd ~= "" then req.cwd else binding.cwd,
			skill = req.skill,
			work_confirmed = req.work_confirmed == true,
			personal_only = req.personal_only == true,
			placement = req.placement,
			preset = req.preset, model = req.model, effort = req.effort,
			readonly = req.readonly, no_subagents = req.no_subagents,
			goal = req.goal == true,
			notify_parent = req.notify_parent ~= false,
			on_busy = if warm_worker then req.on_busy or "reject" else "reject",
		}
		local note = if type(req.note) == "string" then req.note else ""
		authorize_send(cx, request, function(decision, ready_cx)
			if bridge ~= transport then return end
			local live_agent = agent_at(ready_cx, parent)
			if not live_agent or not same_parent(parent_target(ready_cx, parent, req_host), binding) then
				fail(tr("Main session or directory changed. Use direct send."))
				return
			end
			if warm_worker and not Service.matches_launch(ready_cx, warm_worker, decision) then
				fail(tr("Selected worker or permissions changed"))
				return
			end
			local mode = if context_mode == "brief" and request.readonly and not warm_worker then "advisor" else context_mode
			local label = if warm_worker then warm_worker.name
				else (if type(request.model) == "string" and request.model ~= "" then short_model_label(request.model)
					elseif type(request.preset) == "string" and request.preset ~= "" then request.preset
					else tostring(decision.role))
			local prompt_msg = build_main_delegation_prompt(mode, request, decision, warm_worker, note)
			local turn_id = tern.sha256(ready_cx:window_key() .. ":" .. tostring(tern.now()) .. ":" .. tostring(parent) .. ":" .. tostring(math.random())):sub(1, 24)
			local enqueued = enqueue_parent_notice(ready_cx, {
				kind = "delegation",
				worker = label,
				scope = decision.scope,
				parent = parent, target = binding, cwd = decision.cwd, work_confirmed = request.work_confirmed,
				turn_id = turn_id,
				message = prompt_msg,
				created_at = os.time(),
			})
			if not enqueued then
				fail(tr("Main session changed or notification queue full"))
				return
			end
			respond({ ok = true, parent = parent, parent_state = tostring(live_agent.state), mode = mode, worker = label, turn_id = turn_id })
		end, fail)
	elseif op == "read" or op == "wait" or op == "show" or op == "hide" or op == "park" or op == "float"
		or op == "interrupt" or op == "stop" or op == "clear_queue" or op == "retry" or op == "answer" then
		local all = req.all == true or req.name == "--all"
		local collective = all and (op == "stop" or op == "park")
		if all and op ~= "stop" and op ~= "park" and op ~= "hide" then
			fail("this operation requires one worker name")
			return
		end
		local worker = if op == "hide" and all then worker_at(slot) else workers[worker_key(req_host, tostring(req.name))]
		if worker and (worker_host_key(worker) ~= req_host or restoring[worker.pane] or not pane_on_host(cx, worker.pane, req_host)) then
			worker = nil
		end
		if op == "hide" and all and not worker then
			respond({ ok = true })
			return
		end
		if not worker and (not all or op == "hide") then
			fail("unknown worker: " .. tostring(req.name))
			return
		end
		if op == "show" and worker then
			Service.show_worker(cx, worker, { cwd = req.cwd, work_confirmed = req.work_confirmed,
				personal_only = req.personal_only, tab = req.tab, focus = req.focus }, {
				current = function() return bridge == transport end, done = respond,
			})
			return
		end
		local function execute(work_allowed: boolean, next_cx: WindowCx)
			if bridge ~= transport then
				return
			end
			if collective then
				local list: { Worker } = {}
				for _, w in pairs(workers) do
					if worker_host_key(w) ~= req_host or restoring[w.pane] or not pane_on_host(next_cx, w.pane, req_host) then
						continue
					end
					if w.scope == "work" and not work_allowed then
						fail("[SCOPE BLOCKED] this operation includes work-only workers")
						return
					end
					table.insert(list, w)
				end
				local names: { string } = {}
				for _, w in ipairs(list) do
					local result = worker_action(next_cx, w, op, req)
					if not result.ok then
						fail(tostring(result.error))
						return
					end
					table.insert(names, w.name)
				end
				respond(if op == "stop" then { ok = true, stopped = tern.json.array(names) } else { ok = true, parked = #names })
				return
			end
			local w = worker :: Worker
			if not Service.bound_agent(next_cx, w) or restoring[w.pane] then
				fail("worker changed while authorizing request")
				return
			end
			if w.scope == "work" and not work_allowed then
				fail("[SCOPE BLOCKED] require --scope work or a configured work root")
				return
			end
			local verb = tostring(op)
			if w.legacy then
				if verb == "stop" then
					respond(worker_action(next_cx, w, verb, req))
				else
					fail("legacy worker is available for cleanup only")
				end
				return
			end
			local turn: Turn? = turns[w.pane]
			if req.turn_id ~= nil and (not turn or turn.id ~= req.turn_id) then
				turn = nil
				for _, candidate in ipairs(completed[w.pane] or {}) do
					if candidate.id == req.turn_id then
						turn = candidate
						break
					end
				end
			end
			if req.turn_id ~= nil and not turn then
				fail("turn is no longer available")
			elseif verb == "wait" then
				if turn then
					attach_waiter(next_cx, turn, id, request_timeout(req), req.return_on_waiting == true)
				else
					fail("there is no tracked turn for this worker")
				end
			elseif verb == "answer" then
				answer_worker(next_cx, w, req, respond, function() return bridge == transport end)
			elseif verb == "retry" then
				retry_worker(next_cx, w, req, id, respond, function() return bridge == transport end)
			elseif verb == "read" then
				local previous = if turn then turn.tap_prev_seq or 0 else 0
				local function read_reply(tap: output.Tap?, ready_cx: WindowCx)
					if not Service.bound_agent(ready_cx, w) or restoring[w.pane]
						or (req.turn_id == nil and turns[w.pane] ~= turn) then
						fail("worker changed while reading output")
						return
					end
					local agent = agent_at(ready_cx, w.pane)
					local result: Result
					if tap and tap.seq > previous and (not tap.ok or tap.text ~= "")
						and not (tap.ok and turn and turn.result and turn.result.ok == false) then
						local saved = if w.tap_seq == tap.seq and turn then turn.result else nil
						result = { ok = tap.ok, last_message = tap.text, error = tap.error, stop_reason = tap.stop_reason,
							source = "acp_tap", truncated = tap.truncated,
							result_path = saved and saved.result_path }
					elseif turn and turn.result and req.lines == nil and req.raw_lines ~= true then
						result = table.clone(turn.result)
					else
						local limit = if type(req.lines) == "number" then math.clamp(math.floor(req.lines), 1, 2000) else 2000
						result = output.read(ready_cx, w.pane, w.family, agent, turn and turn.cursor or nil, limit, req.raw_lines == true)
					end
					result.ok, result.name, result.pane = result.ok ~= false, w.name, w.pane
					result.state = if agent then agent.state else "exited"
					respond(result)
				end
				local tap_file = if req.turn_id == nil and req.lines == nil and req.raw_lines ~= true then w.tap_file else nil
				if tap_file and not valid_tap_path(req_host, tap_file) then fail("invalid ACP tap launch decision") return end
				local local_tap = req_host == "local"
				local tap = if tap_file and local_tap then output.read_tap(tap_file) else nil
				if tap_file and (not local_tap or (not tap and tern.fs.exists(tap_file)))
					and read_tap_async(req_host, tap_file, previous, nil, read_reply) then return end
				read_reply(tap, next_cx)
			else
				respond(worker_action(next_cx, w, verb, req))
			end
		end
		if all or (worker and worker.scope == "work") then
			call_policy(req_host, { op = "context", cwd = req.cwd, work_confirmed = req.work_confirmed, personal_only = req.personal_only }, function(decision, next_cx)
				execute(decision.work_allowed == true, next_cx)
			end, fail)
		else
			execute(false, cx)
		end
	else
		fail("unknown op: " .. tostring(op))
	end
end

if tern.carly and tern.carly.export then
	local options = {
		name = "string", title = "string", model = "string", preset = "string", effort = "string",
		readonly = "boolean", no_subagents = "boolean", goal = "boolean", on_busy = "string", notify_parent = "boolean",
	}
	local function carly(op: string, target: any, prompt: any, opts: any, cx: WindowCx, call: ExportCall)
		local host = current_host(cx)
		local session = cx.sessions:current().id
		local function caller(ready: WindowCx): number?
			local focus = ready.session:focused()
			local parent = parent_at(ready, focus)
			local worker = worker_at(focus)
			if worker and not Service.has_layout_parent(ready, worker, host) then
				return if Service.session_agent(ready, worker, host, session) then worker.pane else nil
			end
			return parent
		end
		local parent = caller(cx)
		local cwd = cwd_at(cx, parent)
		local origin = parent and tab_at(cx, cx.session:tab_of(parent))
		local notify_target = if op == "send" and parent and type(opts) == "table" and rawget(opts, "notify_parent") == true
			then parent_target(cx, parent, host) else nil
		local answered = false
		local function fail(message: string)
			if answered or call.cancelled then return end
			answered = true
			call:fail(message)
		end
		local function current(ready: WindowCx): boolean
			if unloading or answered or call.cancelled then return false end
			if not parent or not cwd or not origin or origin.session ~= session or ready.session:tab_of(parent) ~= origin.id
				or not supported_host(host) or current_host(ready) ~= host
				or ready.sessions:current().id ~= session or caller(ready) ~= parent
				or not pane_on_host(ready, parent, host) or cwd_at(ready, parent) ~= cwd then
				fail("The active session or workspace changed")
				return false
			end
			return true
		end
		local function done(result: Result)
			if answered or call.cancelled then return end
			if result.ok ~= true then
				fail(if op == "send" then "Task rejected. Check the role, permissions, launch settings and worker state."
					else "Worker unavailable or access denied")
				return
			end
			local response: Result = { ok = true }
			if op == "list" then
				local rows: { Result } = {}
				for _, row in ipairs(result.workers) do
					table.insert(rows, { name = row.name, role = row.role, state = row.state,
						title = row.title or "", placement = row.placement, host = host })
				end
				response = { workers = tern.json.array(rows) }
			elseif op == "send" then
				response = { ok = true, accepted = true, worker = result.name, turn_id = result.turn_id,
					status = if result.queued then "queued" elseif result.interrupting then "interrupting" else "accepted" }
			end
			answered = true
			call:reply(response)
		end
		local responder: Responder = { current = current, done = done }
		local function run(ready: WindowCx)
			if not current(ready) then return end
			local req: Result = { _host = host, cwd = cwd }
			if op == "list" then
				Service.list(ready, req, responder, session)
				return
			end
			if type(target) ~= "string" or #target > 128 or not target:match("^[%w][%w_.%-]*$") then
				fail("Invalid worker name or role")
				return
			end
			local worker = workers[worker_key(host, target)]
			if op == "show" then
				if opts ~= nil and opts ~= "slot" and opts ~= "right_slot" and opts ~= "tab" and opts ~= "child_tab" then
					fail("Use slot or tab")
					return
				end
				if not worker or not parent or not Service.session_agent(ready, worker, host, session) then
					fail("Unknown worker in this session")
					return
				end
				req.tab, req.focus = opts == "tab" or opts == "child_tab", true
				Service.show_worker(ready, worker, req, responder, { host = host, session = session, pane = parent })
				return
			end
			if type(prompt) ~= "string" or not prompt:match("%S") or (opts ~= nil and type(opts) ~= "table") then
				fail("Expected a nonempty prompt and optional settings table")
				return
			end
			for key, value in pairs(opts or {}) do
				if type(key) ~= "string" or options[key] ~= type(value)
					or (type(value) == "string" and (#value > 256 or value:find("%c"))) then
					fail("Unsupported option or value")
					return
				end
				req[key] = value
			end
			req.prompt = prompt
			if req.name ~= nil then
				if not valid_name(req.name) then fail("Invalid worker name") return end
				worker = workers[worker_key(host, req.name)]
				if worker and worker.role ~= target then fail("Worker name is already in use") return end
			end
			if req.notify_parent and (not parent or not notify_target
				or not same_parent(parent_target(ready, parent, host), notify_target)) then
				fail("A live main session is required for notifications")
				return
			end
			if worker then
				if not Service.session_agent(ready, worker, host, session) or (req.notify_parent and worker.parent ~= parent) then
					fail("Unknown worker in this session")
					return
				end
				req.name, req.worker_pane, req.role = worker.name, worker.pane, worker.role
				req.preset = req.preset or worker.preset_override
				req.model = req.model or worker.model_override
				req.effort = req.effort or worker.effort_override
				if req.readonly == nil then req.readonly = worker.readonly end
				if req.no_subagents == nil then req.no_subagents = worker.no_subagents end
			else
				if worker_at(parent) then fail("Choose a workspace pane to start a worker") return end
				req.name, req.role, req.new_worker = req.name or target, target, true
			end
			Service.send_task(ready, req, parent, { responder = responder, carly_session = session })
		end
		tern.timer(0, function(ready)
			if not ready then fail("Window unavailable") return end
			local ok = pcall(run, ready)
			if not ok then fail("Could not process the worker request") end
		end)
		return call:wait(30000)
	end

	tern.carly.export("list", {
		sig = "() -> { workers: { { name: string, role: string, state: string, title: string, placement: string, host: string } } }",
		doc = "List visible workers on the active host in this session.",
	}, function(cx, call)
		return carly("list", nil, nil, nil, cx, call)
	end)
	tern.carly.export("show", {
		sig = "(name: string, mode: string?) -> { ok: boolean }",
		doc = "Show a worker in the right slot (default) or its tab. Use mode slot or tab.",
	}, function(name, mode, cx, call)
		return carly("show", name, nil, mode, cx, call)
	end)
	tern.carly.export("send", {
		sig = "(target: string, prompt: string, opts: table?) -> { ok: boolean, accepted: boolean, worker: string, turn_id: string?, status: string }",
		doc = "Send to a worker name or role in the active workspace. Options: name, title, model, preset, effort, readonly, no_subagents, goal, on_busy, notify_parent. Returns acceptance only. Queued or interrupting work has no turn ID yet.",
	}, function(target, prompt, opts, cx, call)
		return carly("send", target, prompt, opts, cx, call)
	end)
end

local function focus_main(cx: WindowCx)
	local main_p = parent_at(cx, cx.session:focused())
	if main_p then
		pcall(function() cx.layout:focus(main_p) end)
		refresh(cx)
	end
end

local function confirm_work(cx: WindowCx, cwd: string, scope: string, proceed: (WindowCx, boolean) -> ())
	if scope == "personal" then
		proceed(cx, false)
		return
	end
	local host = current_host(cx)
	call_policy(host, { op = "context", cwd = cwd }, function(decision, next_cx)
		if decision.work_allowed then
			proceed(next_cx, false)
			return
		end
		next_cx:pick({
			placeholder = tr("This directory is outside the work roots. Confirm this is a work task."),
			items = {
				{ label = tr("Cancel"), approved = false },
				{ label = tr("Confirm work task"), detail = decision.cwd, approved = true },
			},
		}):next(function(choice: PickItem?, _err: string?, final_cx: WindowCx?)
			if not unloading and choice and choice.approved == true and final_cx then
				proceed(final_cx, true)
			end
		end)
	end, function(message, next_cx)
		if next_cx then
			next_cx:toast("error", tr(message), nil)
		else
			tern.log.warn("tern-delegate picker policy:", message)
		end
	end)
end

local function pick_answer(cx: WindowCx, worker: Worker, confirmed: boolean, reply_ui: (Result) -> ())
	local state = worker_runtime(worker)
	local turn, epoch = turns[worker.pane], state.wait_epoch
	local origin = parent_at(cx, cx.session:focused())
	local function current(later: WindowCx): boolean
		local agent = recovery_agent(later, worker)
		return agent ~= nil and agent.state == "waiting_input" and turns[worker.pane] == turn
			and state.wait_epoch == epoch and parent_at(later, later.session:focused()) == origin
	end
	local agent = recovery_agent(cx, worker)
	if not agent or agent.state ~= "waiting_input" then
		reply_ui({ ok = false, error = "Worker is no longer waiting for input" })
		return
	end
	local card = tsp.interactive_card(cx, worker.pane)
	if not card or (card.kind ~= "approval" and card.kind ~= "ask" and card.kind ~= "input") then
		reply_ui({ ok = false, error = "Open the Worker tab to answer this prompt" })
		return
	end
	if card.kind == "approval" then
		local items: { PickItem } = {}
		for _, action in ipairs({ "approve", "deny", "cancel" }) do
			if card.actions[action] then
				table.insert(items, { label = tr((action:gsub("^%l", string.upper))), detail = short_text(card.title, 160), decision = action })
			end
		end
		if #items == 0 then
			reply_ui({ ok = false, error = "Open the Worker tab to respond to this approval" })
			return
		end
		cx:pick({ items = items, placeholder = tr("Worker approval"), icon = "message-circle" }):next(function(choice, _err, later)
			if choice and later and current(later) then answer_worker(later, worker, { [choice.decision] = true, card_root = card.root_id, work_confirmed = confirmed }, reply_ui) end
		end)
		return
	end
	local function other(later: WindowCx, question: number?, choices: { number }?)
		later:prompt({ placeholder = tr("Your answer") }):next(function(text, _err, ready)
			if text and ready and current(ready) then
				answer_worker(ready, worker, { other = text, question = question, choices = choices, card_root = card.root_id, work_confirmed = confirmed }, reply_ui)
			end
		end)
	end
	if card.kind == "input" then
		other(cx, nil, nil)
		return
	end
	local choices: { number } = {}
	local function pick_question(later: WindowCx, index: number)
		local q = card.questions[index]
		if not q then
			answer_worker(later, worker, { choices = choices, card_root = card.root_id, work_confirmed = confirmed }, reply_ui)
			return
		end
		local items: { PickItem } = {}
		local count = math.min(q.option_count or #q.options, 32)
		for n = 1, count do
			local option = q.options[n]
			table.insert(items, { label = tostring(n) .. ". " .. (if option then option.label else tr("Option")),
				detail = option and option.detail, number = n })
		end
		if q.other and index == #card.questions then table.insert(items, { label = tr("Other…"), other = true }) end
		if #items == 0 then
			reply_ui({ ok = false, error = "Open the Worker tab to answer this question" })
			return
		end
		later:pick({ items = items, placeholder = short_text(q.prompt, 140), icon = "message-circle" }):next(function(choice, _err, ready)
			if not choice or not ready or not current(ready) then return end
			if choice.other then
				other(ready, index, if index == 1 then nil else choices)
			else
				table.insert(choices, choice.number)
				pick_question(ready, index + 1)
			end
		end)
	end
	pick_question(cx, 1)
end

local function ui_worker_action(cx: WindowCx, worker: Worker, op: string, req: Result)
	local origin = parent_at(cx, cx.session:focused())
	local cwd = cwd_at(cx, origin)
	local host = current_host(cx)
	if not origin or not cwd or worker_host_key(worker) ~= host or not pane_on_host(cx, origin, host) then
		cx:toast("error", tr("Cannot determine working directory"), nil)
		panel.refocus(cx)
		return
	end
	confirm_work(cx, cwd, worker.scope, function(next_cx, confirmed)
		if current_host(next_cx) ~= host or parent_at(next_cx, next_cx.session:focused()) ~= origin or cwd_at(next_cx, origin) ~= cwd then return end
		if not worker_registered(worker) or restoring[worker.pane] then
			next_cx:toast("error", tr("Worker changed"), worker.name)
			if op ~= "focus" then panel.refocus(next_cx) end
			return
		end
		if op == "show" or op == "focus" then
			Service.show_worker(next_cx, worker, {
				cwd = cwd, work_confirmed = confirmed, tab = req.tab, focus = req.focus, focus_only = op == "focus",
			}, {
				current = function(later)
					return current_host(later) == host and parent_at(later, later.session:focused()) == origin
						and cwd_at(later, origin) == cwd and worker_registered(worker)
				end,
				done = function(result, later)
					if not later then return end
					if not result.ok then later:toast("error", tr(tostring(result.error)), worker.name) end
					if op ~= "focus" then panel.refocus(later) end
				end,
			})
			return
		end
		if op == "retry" or op == "answer" then
			local function reply_ui(result: Result)
				tern.timer(0, function(ready)
					if not ready or unloading then return end
					ready:toast(if result.ok then "success" else "error",
						if result.ok then (if op == "retry" then tr("Retrying ") else tr("Answered ")) .. worker.name else tr(tostring(result.error)), nil)
				end)
			end
			if op == "retry" then
				local state = runtime[worker.pane]
				retry_worker(next_cx, worker, { notify_parent = state ~= nil and state.fault ~= nil and state.fault.notify == true,
					work_confirmed = confirmed }, nil, reply_ui)
			else
				pick_answer(next_cx, worker, confirmed, reply_ui)
			end
			return
		end
		local result = worker_action(next_cx, worker, op, req)
		if not result.ok then
			next_cx:toast("error", tr(tostring(result.error)), worker.name)
		elseif op == "clear_queue" then
			next_cx:toast("success", tr("Queue cleared · ") .. worker_display_name(worker.name, worker.title))
		end
		if op ~= "focus" then panel.refocus(next_cx) end
	end)
end

short_model_label = function(route: string): string
	local clean = route:match("^([^:]+)") or route
	local tail = clean:match("([^/]+)$")
	return tail or clean
end

local function derive_direct_name_and_title(base_role: string, prompt: string, skill: string?): (string, string?)
	local first_line = ""
	for line in prompt:gmatch("[^\r\n]+") do
		local trimmed = line:gsub("^[#*>`%-%d.%s]+", ""):match("^%s*(.-)%s*$")
		if trimmed and trimmed ~= "" then
			first_line = trimmed
			break
		end
	end
	local title = clean_title(first_line)
	local words: { string } = {}
	for w in first_line:gmatch("[A-Za-z0-9]+") do
		local lw = w:lower()
		if #lw >= 2 then
			table.insert(words, lw:sub(1, 14))
			if #words >= 3 then
				break
			end
		end
	end
	local short_base = base_role
	local slug = if #words > 0 then table.concat(words, "-") else tern.sha256(prompt .. ":" .. tostring(tern.now())):sub(1, 5)
	local candidate = short_base .. "-" .. slug
	if skill then
		candidate ..= "-" .. skill
	end
	candidate = candidate:sub(1, 48):gsub("[^%w_.%-]", "-"):gsub("%-+$", "")
	if not valid_name(candidate) then
		candidate = base_role
	end
	return candidate, title
end

close_modal = function(cx: WindowCx, restore_focus: boolean?)
	local current = modal
	modal, pending_modal = nil, nil
	if not current then return end
	local pane, parent_to_focus = current.pane, if current.attached then current.parent else current.anchor
	pcall(function()
		run_host_python(current.host_key, "acp_tap.py", { "--modal-clean", current.nonce }, { timeout_ms = 5000 }, function() end)
	end)
	if not current.host_ssh then
		pcall(tern.kv.set, "modal-ctx:" .. current.nonce, nil)
		pcall(tern.kv.set, "modal-result:" .. current.nonce, nil)
	end
	if pane and cx.session:pane(pane) then
		pcall(function()
			cx.layout:close(pane)
		end)
	end
	if restore_focus and cx.sessions:current().id == current.anchor_session and cx.session:pane(parent_to_focus) then
		pcall(function()
			cx.layout:focus(parent_to_focus)
		end)
	end
end

build_main_delegation_prompt = function(
	mode: string,
	req: Result,
	decision: Result,
	warm_worker: Worker?,
	note: string
): string
	local args: { string } = { "tern-delegate", "send", posix_quote(tostring(decision.role)), "-" }
	if not warm_worker then
		table.insert(args, "--name " .. (if req.name then posix_quote(req.name) else "<" .. tostring(decision.family) .. "-slug>"))
		table.insert(args, "--title '<short title>'")
		if type(req.preset) == "string" and req.preset ~= "" then
			table.insert(args, "--preset " .. posix_quote(req.preset))
		end
		if type(req.model) == "string" and req.model ~= "" then
			table.insert(args, "--model " .. posix_quote(req.model))
		end
		if type(req.effort) == "string" and req.effort ~= "" then
			table.insert(args, "--effort " .. posix_quote(req.effort))
		end
		if req.readonly == true then
			table.insert(args, "--readonly")
		end
		if req.no_subagents == true then
			table.insert(args, "--no-subagents")
		end
		if type(req.placement) == "string" and req.placement ~= "" then
			table.insert(args, "--placement " .. posix_quote(req.placement))
		end
	else
		table.insert(args, "--name " .. posix_quote(warm_worker.name))
		table.insert(args, "--worker-pane " .. tostring(warm_worker.pane))
		if type(req.on_busy) == "string" and req.on_busy ~= "reject" then
			table.insert(args, "--on-busy " .. posix_quote(req.on_busy))
		end
	end
	table.insert(args, "--cwd " .. posix_quote(tostring(decision.cwd)))
	if type(req.skill) == "string" and req.skill ~= "" then
		table.insert(args, "--skill " .. posix_quote(req.skill))
	end
	if req.personal_only == true then
		table.insert(args, "--scope personal")
	elseif req.work_confirmed == true then
		table.insert(args, "--scope work")
	end
	if req.notify_parent == true then
		table.insert(args, "--notify-parent")
	end
	if req.goal == true then
		table.insert(args, "--goal")
	end

	local mode_guide: string
	if mode == "advisor" then
		mode_guide = table.concat({
			"- Mode: **Advisor (independent second opinion, analysis only)**.",
			"- Structure the brief with: `## Question`, `## Observable facts`, `## Relevant files`.",
			"- Frame a strictly neutral question. **Exclude** your own hypotheses, preferences, opinions, conclusions, and recommendations.",
			"- Include only verifiable observations (error messages, exit codes, test outcomes, concrete facts) and relevant file paths.",
			"- End the brief with: `Analysis only. Do not edit, create, or delete files.`",
		}, "\n")
	elseif mode == "handoff" or mode == "summarize" then
		mode_guide = table.concat({
			"- Write a self-contained summary of the task.",
			"- Structure the brief with: `## Task`, `## Context & Current State`, `## Relevant files`, `## What was tried & ruled out`, `## Key decisions`, `## Acceptance criteria & Constraints`.",
			"- Be concise. Include verified findings, decisions, constraints and approaches already ruled out. Omit filler and large code blocks.",
		}, "\n")
	else
		mode_guide = table.concat({
			"- Mode: **Brief (self-contained task delegation)**.",
			"- Structure the brief with: `## Task`, `## Relevant files`, `## Acceptance criteria`, `## Constraints`.",
			"- Keep concrete requirements and file paths from our conversation; omit conversational filler and avoid pasting large source code blocks.",
		}, "\n")
	end
	if req.goal == true then
		local max_chars: number? = if type(decision.goal_max_chars) == "number" then decision.goal_max_chars else nil
		if max_chars then
			mode_guide ..= "\n- Goal mode is enabled: write a self-contained objective with concrete completion and verification criteria (strictly <= " .. tostring(max_chars - 200) .. " characters)."
		else
			mode_guide ..= "\n- Goal mode is enabled: write a self-contained objective with concrete completion and verification criteria."
		end
	end

	local parts: { string } = {
		"[tern-delegate] User requested a Picker delegation. **Do NOT execute the delegated task yourself.**",
		"Your ONLY job in this turn is to compose the self-contained brief from our conversation and run the exact `tern-delegate send` command below.",
		"",
		"### Brief requirements",
		mode_guide,
	}
	if note:match("%S") then
		table.insert(parts, "")
		table.insert(parts, "### User note / explicit focus")
		table.insert(parts, note)
	end
	table.insert(parts, "")
	table.insert(parts, "### Command to run (keep all locked flags unchanged)")
	if not warm_worker and not req.name then
		table.insert(parts, "Replace `<" .. tostring(decision.family) .. "-slug>` with a concise ASCII slug (<=48 chars), replace `<short title>` with a short descriptive title, and fill the heredoc body:")
	elseif not warm_worker then
		table.insert(parts, "Replace `<short title>` with a short descriptive title and fill the heredoc body:")
	else
		table.insert(parts, "Fill the heredoc body and run:")
	end
	table.insert(parts, "```bash")
	table.insert(parts, table.concat(args, " ") .. " <<'TERN_BRIEF_EOF'")
	table.insert(parts, "<brief content>")
	table.insert(parts, "TERN_BRIEF_EOF")
	table.insert(parts, "```")
	if req.notify_parent == true then
		table.insert(parts, "After running the command, briefly confirm the dispatched worker and end your turn immediately to wait for the async completion notification.")
	else
		table.insert(parts, "After running the command, briefly confirm the dispatched worker and end your turn.")
	end
	return table.concat(parts, "\n")
end

local function capture_context(cx: WindowCx, pane: number, done: (ProcessResult, WindowCx?) -> ())
	local ok, messages = pcall(function() return cx.agents:transcript(pane, { last = 40 }) end)
	if ok and messages then
		local parts: { string } = {}
		local remaining = 200 * 1024
		for i = #messages, 1, -1 do
			local message = messages[i]
			if message.role ~= "user" and message.role ~= "assistant" then continue end
			if type(message.text) ~= "string" or not message.text:match("%S") then continue end
			remaining -= #message.role + #message.text + 4
			if remaining < 0 then break end
			table.insert(parts, 1, message.role .. ":\n" .. message.text)
		end
		if #parts > 0 then
			run_host_python("local", "capture_tail.py", { "--snapshot-stdin" },
				{ stdin = table.concat(parts, "\n\n"), timeout_ms = 2500 }, done)
			return
		end
	end
	run_host_python("local", "capture_tail.py", {
		"--snapshot", tostring(pane), "--window", cx:window_key(), "--scrollback", "--surfaces",
	}, { timeout_ms = 2500 }, done)
end

local function execute_modal_result(cx: WindowCx, res: Result, current: Modal)
	local parent, cwd, catalog = current.parent, current.cwd, current.catalog
	local function retry(message: string, next_cx: WindowCx?)
		if modal ~= current then return end
		current.submitting = nil
		if next_cx then next_cx:toast("error", tr(message), nil) end
	end
	local function accepted(next_cx: WindowCx, restore_focus: boolean?)
		close_modal(next_cx, restore_focus ~= false)
	end
	local function origin_is_current(next_cx: WindowCx): boolean
		local target = tab_at(next_cx, next_cx.session:tab_of(parent))
		return target ~= nil and target.session == current.session and cwd_at(next_cx, parent) == current.parent_cwd
			and pane_on_host(next_cx, parent, current.host_key)
			and next_cx.sessions:current().id == current.anchor_session and current_host(next_cx) == current.host_key
	end
	if not origin_is_current(cx) then
		retry(tr("Original session changed"), cx)
		return
	end
	local function selected_worker(name: string): Worker?
		local w = workers[worker_key(current.host_key, name)]
		if w and w.pane == res.worker_pane and w.parent == parent and normalize_cwd(w.cwd) == normalize_cwd(cwd) and w.session == current.session
			and not w.legacy and not restoring[w.pane] and pane_on_host(cx, w.pane, current.host_key) then
			local live = agent_at(cx, w.pane)
			if live and live.state ~= "exited" then return w end
		end
		return nil
	end
	if res.action == "show_warm" and type(res.target) == "string" then
		local worker = selected_worker(res.target)
		if not worker then
			retry(tr("Selected worker changed"), cx)
			return
		end
		Service.show_worker(cx, worker, { cwd = cwd, work_confirmed = catalog.guards_enabled == true and res.work_confirmed == true, focus = true }, {
			current = function(later)
				if modal ~= current then return false end
				if origin_is_current(later) then return true end
				retry(tr("Session or worker changed"), later)
				return false
			end,
			done = function(result, later)
				if later and result.ok then accepted(later, false) else retry(tostring(result.error), later) end
			end,
		})
		return
	end
	if res.action ~= "launch" then
		retry(tr("Unknown picker action"), cx)
		return
	end

	local is_warm = res.is_warm == true
	local target = tostring(res.target or "")
	local role = tostring(res.role or "")
	local family = tostring(res.family or "")
	local scope = tostring(res.scope or "personal")
	local preset = if type(res.preset) == "string" then res.preset else nil
	local model = if type(res.model) == "string" then res.model else nil
	local effort = if type(res.effort) == "string" and res.effort ~= "" then res.effort else "default"
	local context_mode = context.normalize(res.context_mode, res.via_main)
	local binding = parent_target(cx, parent, current.host_key)
	if not binding and (context_mode ~= "off" or res.notify_parent == true) then
		retry(tr("Main session unavailable. Choose Off and Panel only."), cx)
		return
	end
	local notify_parent = res.notify_parent ~= false and binding ~= nil
	local work_confirmed = catalog.guards_enabled == true and res.work_confirmed == true
	local note = if type(res.note) == "string" then res.note else ""

	if catalog.guards_enabled == true and scope == "work" and catalog.work_allowed ~= true and not work_confirmed then
		retry(tr("[SCOPE BLOCKED] Confirm that this is a work task"), cx)
		return
	end
	local warm_worker = if is_warm then selected_worker(target) else nil
	if is_warm and not warm_worker then
		retry(tr("Selected worker changed"), cx)
		return
	end

	local target_family = if warm_worker then warm_worker.family else family
	local request: Result = {
		_host = current.host_key,
		new_worker = not is_warm, worker_pane = if warm_worker then warm_worker.pane else nil,
		name = if warm_worker then warm_worker.name else nil,
		title = if warm_worker then warm_worker.title else nil,
		role = if warm_worker then warm_worker.role else role,
		cwd = cwd,
		skill = nil,
		work_confirmed = work_confirmed,
		placement = if warm_worker then nil else Service.placement(catalog.default_placement or "child_tab"),
		preset = if warm_worker then warm_worker.preset_override elseif family == "omp" then preset else nil,
		model = if warm_worker then warm_worker.model_override else model,
		effort = if warm_worker then warm_worker.effort_override elseif effort ~= "default" then effort else nil,
		readonly = if warm_worker then warm_worker.readonly == true else res.readonly == true,
		no_subagents = if warm_worker then warm_worker.no_subagents == true else res.no_subagents == true,
		goal = res.goal == true,
		notify_parent = notify_parent, focus = current.attached == true and not notify_parent,
		on_busy = if warm_worker then (if res.on_busy == "interrupt" then "interrupt" else "queue") else "reject",
	}
	local function target_is_current(next_cx: WindowCx): boolean
		return not unloading and modal == current and origin_is_current(next_cx)
			and (not binding or same_parent(parent_target(next_cx, parent, current.host_key), binding))
			and (warm_worker == nil or (worker_registered(warm_worker) and pane_on_host(next_cx, warm_worker.pane, current.host_key)))
	end
	local origin_changed = tr("Original session or selected worker changed")

	if context_mode ~= "summarize" then
		if not note:match("%S") then
			retry(tr("Enter a task above"), cx)
			return
		end
		local supported = false
		for _, candidate in ipairs(catalog.roles or {}) do
			if candidate.id == request.role then
				supported = candidate.capabilities ~= nil and candidate.capabilities.goal == true
					and (not warm_worker or warm_worker.goal_capable == true)
				break
			end
		end
		local prompt, goal, skill, parse_error = direct_prompt.parse(note, target_family, request.goal, request.skill,
			supported, Service.locale(current.host_key))
		if not prompt then
			retry(parse_error or tr("Could not parse the prompt"), cx)
			return
		end
		request.prompt, request.goal, request.skill = prompt, goal, skill
		if not warm_worker then
			local base = if family == "omp" and preset then preset else role
			local name, title = derive_direct_name_and_title(base, prompt, skill)
			request.name, request.title = name .. "-" .. current.nonce:sub(1, 8), title
		end
		if not valid_name(request.name) or (request.skill and not valid_name(request.skill)) then
			retry(tr("Worker or skill name is too long or invalid"), cx)
			return
		end
		local options: DispatchOptions = {
			targeted = true,
			responder = {
				current = function(later)
					if target_is_current(later) then return true end
					retry(origin_changed, later)
					return false
				end,
				done = function(result, later)
					if modal ~= current then return end
					if later then Service.toast(later, request, result) end
					if later and result.ok then accepted(later, request.focus ~= true) else current.submitting = nil end
				end,
			},
		}
		if context_mode == "off" or direct_prompt.is_goal_control(prompt) then
			Service.send_task(cx, request, parent, options)
			return
		end
		capture_context(cx, parent, function(result, later)
			if not later then retry(origin_changed, nil) return end
			if not options.responder.current(later) then return end
			if result.status ~= 0 or #result.stdout > 16 * 1024 or not result.stdout:match("%S") then
				retry(tr("Snapshot unavailable. Retry or choose Off to send just your task."), later)
				return
			end
			options.snapshot = result.stdout
			Service.send_task(later, request, parent, options)
		end)
		return
	end

	assert(binding)
	if not warm_worker then
		local base = if family == "omp" and preset then preset else role
		local name = derive_direct_name_and_title(base, note, request.skill)
		request.name = name .. "-" .. current.nonce:sub(1, 8)
		if not valid_name(request.name) or workers[worker_key(current.host_key, request.name)] then
			retry(tr("Invalid or duplicate worker name"), cx)
			return
		end
	end
	authorize_send(cx, request, function(decision, ready_cx)
		if modal ~= current then return end
		if not target_is_current(ready_cx) then
			retry(origin_changed, ready_cx)
			return
		end
		if warm_worker and not Service.matches_launch(ready_cx, warm_worker, decision) then
			retry(tr("Worker authorization no longer matches"), ready_cx)
			return
		end
		if not warm_worker and workers[worker_key(current.host_key, request.name)] then
			retry(tr("Worker name is already in use"), ready_cx)
			return
		end
		local label = if warm_worker then warm_worker.name else (model and short_model_label(model) or preset or target)
		local prompt_msg = build_main_delegation_prompt(context_mode, request, decision, warm_worker, note)
		local enqueued = enqueue_parent_notice(ready_cx, {
			kind = "delegation",
			worker = label,
			scope = decision.scope,
			parent = parent, target = binding, cwd = decision.cwd, work_confirmed = work_confirmed,
			turn_id = current.nonce,
			message = prompt_msg,
			created_at = os.time(),
		})
		if enqueued then accepted(ready_cx)
		else retry(tr("Main session changed or notification queue full"), ready_cx) end
	end, retry)
end

local function consume_modal_result(cx: WindowCx, nonce: string?)
	local current = modal
	if not current or current.submitting or not nonce or not host_runtime.valid_token(nonce) or current.nonce ~= nonce then return end
	if true then
		current.submitting = true
		local started = pcall(function()
			run_host_python(current.host_key, "acp_tap.py", { "--modal-read", nonce }, { timeout_ms = 8000 }, function(res, next_cx)
				if unloading or modal ~= current then return end
				if not next_cx or res.status ~= 0 or res.stdout == "" then
					current.submitting = nil
					if next_cx then next_cx:toast("error", tr("Could not read picker result"), nil) end
					return
				end
				local ok, payload = pcall(tern.json.decode, res.stdout)
				if not ok or type(payload) ~= "table" then
					current.submitting = nil
					next_cx:toast("error", tr("Invalid remote picker result"), nil)
					return
				end
				local executed, error_msg = pcall(function() execute_modal_result(next_cx, payload :: Result, current) end)
				if not executed then
					current.submitting = nil
					next_cx:toast("error", tr("Could not send task"), tostring(error_msg))
				end
			end)
		end)
		if not started then
			current.submitting = nil
			cx:toast("error", tr("Could not read remote picker result"), nil)
		end
		return
	end
	local ok, result = pcall(tern.kv.get, "modal-result:" .. nonce)
	if ok and type(result) == "table" then
		if not pcall(tern.kv.set, "modal-result:" .. nonce, nil) then return end
		current.submitting = true
		local executed, error_msg = pcall(function() execute_modal_result(cx, result, current) end)
		if not executed then
			current.submitting = nil
			cx:toast("error", tr("Could not send task"), tostring(error_msg))
		end
	end
end

local function open_modal_with_catalog(cx: WindowCx, parent: number, anchor: number, parent_cwd: string, catalog: Result, host_key: string, host_ssh: string?, attach_nonce: string?)
	local origin = tab_at(cx, cx.session:tab_of(parent))
	if not origin or cx.session:focused() ~= anchor or cwd_at(cx, parent) ~= parent_cwd or current_host(cx) ~= host_key then
		cx:toast("error", tr("Original session changed"), nil)
		return
	end
	local eligible = Service.list_workers(cx, host_key, catalog.work_allowed == true, origin.session)
	local cwd = tostring(catalog.cwd or "")
	local warm_list: { Result } = {}
	for _, snap in ipairs(eligible) do
		local w = workers[worker_key(host_key, snap.name)]
		if (snap.state == "idle" or snap.state == "working" or snap.state == "waiting_input")
			and normalize_cwd(snap.cwd) == normalize_cwd(cwd) and w and w.parent == parent and not w.legacy and w.session == origin.session and worker_host_key(w) == host_key then
			table.insert(warm_list, {
				name = snap.name, pane = snap.pane,
				title = snap.title,
				state = snap.state,
				queue_len = snap.queue_len,
				role = snap.role,
				family = snap.family,
				scope = snap.scope,
				model = snap.model,
				preset_override = snap.preset_override,
				model_override = snap.model_override,
				effort_override = snap.effort_override,
				readonly = snap.readonly == true,
				no_subagents = snap.no_subagents == true,
				goal_capable = w.goal_capable == true,
			})
		end
	end

	local rank = { idle = 1, working = 2, waiting_input = 3 }
	table.sort(warm_list, function(a, b)
		if a.state == b.state then return a.name < b.name end
		return rank[a.state] < rank[b.state]
	end)
	local parent_agent = agent_at(cx, parent)
	local parent_state = if parent_agent and parent_agent.state ~= "exited" then tostring(parent_agent.state) else "none"
	local nonce = attach_nonce or tern.sha256(cx:window_key() .. ":" .. tostring(tern.now()) .. ":" .. tostring(modal_generation) .. ":" .. tostring(math.random())):sub(1, 32)
	if not host_runtime.valid_token(nonce) then return end
	local display: Result = {}
	for _, key in ipairs({ "roles", "locale", "guards_enabled", "work_allowed", "default_placement",
		"codex_models", "pi_models", "omp_presets", "acp_models", "efforts", "codex_efforts", "files" }) do
		display[key] = catalog[key]
	end
	local modal_payload = {
		locale = Service.locale(host_key),
		window_key = cx:window_key(),
		parent = parent,
		parent_state = parent_state,
		session = origin.session,
		cwd = cwd,
		work_allowed = catalog.work_allowed == true,
		catalog = display,
		warm_workers = tern.json.array(warm_list),
	}

	local function open_block(open_cx: WindowCx, block_args: { string })
		if current_host(open_cx) ~= host_key or open_cx.session:focused() ~= anchor then
			if host_ssh then
				pcall(function()
					run_host_python(host_key, "acp_tap.py", { "--modal-clean", nonce }, { timeout_ms = 5000 }, function() end)
				end)
			else
				pcall(tern.kv.set, "modal-ctx:" .. nonce, nil)
			end
			open_cx:toast("error", tr("Original session changed"), nil)
			return
		end
		local current: Modal = {
			pane = nil, anchor = anchor, anchor_session = open_cx.sessions:current().id, parent_cwd = parent_cwd,
			nonce = nonce, parent = parent, session = origin.session, cwd = cwd, catalog = catalog,
			host_key = host_key, host_ssh = host_ssh, attached = attach_nonce ~= nil,
		}
		modal = current
		if attach_nonce then
			current.pane = anchor
			return
		end
		local ok, pane = pcall(function()
			return open_cx:new_block("tern-delegate.picker", block_args, "glimpse", { focus = true })
		end)
		if ok and type(pane) == "number" then
			current.pane = pane
			pcall(function() open_cx.layout:focus(pane) end)
		else
			close_modal(open_cx, false)
			open_cx:toast("error", tr("Could not open picker"), tostring(pane))
		end
	end

	local encoded_ok, encoded = pcall(tern.json.encode, modal_payload)
	if not encoded_ok then
		cx:toast("error", tr("Could not encode picker context"), tostring(encoded))
		return
	end
	local generation = modal_generation
	pending_modal = generation
	local started = pcall(function()
		run_host_python(host_key, "acp_tap.py", { "--modal-write", nonce }, { stdin = encoded, timeout_ms = 8000 }, function(res, next_cx)
			if pending_modal ~= generation then return end
			pending_modal = nil
			if unloading or not next_cx then return end
			if res.status ~= 0 then
				next_cx:toast("error", tr("Could not write picker context"), short_text(res.stderr, 200))
				return
			end
			open_block(next_cx, { nonce, "file", Service.locale(host_key) })
		end)
	end)
	if not started then
		pending_modal = nil
		cx:toast("error", tr("Could not sync picker context"), nil)
	end
end

open_delegate_picker = function(cx: WindowCx, target: number?)
	if modal or pending_modal then
		close_modal(cx, true)
		return
	end
	local anchor = cx.session:focused()
	local parent = parent_at(cx, target or anchor)
	local cwd = cwd_at(cx, parent)
	if not anchor or not parent or not cwd then
		cx:toast("error", tr("Cannot determine working directory"), nil)
		return
	end
	local host_key, host_ssh = current_host(cx)
	if not supported_host(host_key) or not pane_on_host(cx, parent, host_key) then
		cx:toast("error", tr("Unsupported Tern host: ") .. host_key, nil)
		return
	end
	modal_generation += 1
	local generation = modal_generation
	pending_modal = generation
	call_policy(host_key, { op = "catalog", cwd = cwd, include_files = true }, function(catalog, next_cx)
		if pending_modal ~= generation then return end
		pending_modal = nil
		open_modal_with_catalog(next_cx, parent, anchor, cwd, catalog, host_key, host_ssh)
	end, function(message, next_cx)
		if pending_modal ~= generation then return end
		pending_modal = nil
		if next_cx then
			next_cx:toast("error", tr(message), nil)
		end
	end)
end

local function attach_picker(cx: WindowCx, pane: number, nonce: string)
	local host, ssh = current_host(cx)
	local info = cx.session:pane(pane)
	if not info or info.block ~= "tern-delegate.picker" or not pane_on_host(cx, pane, host) or cx.session:focused() ~= pane then return end
	local function failed(message: string, next_cx: WindowCx?)
		if next_cx then next_cx:toast("error", tr(message), nil) end
		local payload = { error = message, locale = Service.locale(host) }
		if ssh then
			pcall(function()
				run_host_python(host, "acp_tap.py", { "--modal-write", nonce },
					{ stdin = tern.json.encode(payload), timeout_ms = 5000 }, function() end)
			end)
		elseif host == "local" then
			pcall(tern.kv.set, "modal-ctx:" .. nonce, payload)
		end
	end
	if modal or pending_modal or not supported_host(host) then
		failed(tr("Cannot attach a new picker to this window"), cx)
		return
	end

	local parent = find_main_parent(cx, host, info.cwd, pane)
	if not parent then
		local session = cx.sessions:current().id
		local same_tab = cx.session:tab_of(pane)
		local panes: { number } = panes_for_host(cx, host) or {}
		for _, candidate in ipairs(panes) do
			local other = cx.session:pane(candidate)
			local tab = tab_at(cx, cx.session:tab_of(candidate))
			if other and other.kind == "terminal" and parent_at(cx, candidate) == candidate
				and cwd_at(cx, candidate) and tab and tab.session == session then
				if tab.id == same_tab then
					parent = candidate
					break
				elseif not parent or other.cwd == info.cwd then
					parent = candidate
				end
			end
		end
	end
	local cwd = cwd_at(cx, parent)
	if not parent or not cwd then
		failed(tr("Cannot determine working directory"), cx)
		return
	end
	modal_generation += 1
	local generation = modal_generation
	pending_modal = generation
	call_policy(host, { op = "catalog", cwd = cwd, include_files = true }, function(catalog, next_cx)
		if pending_modal ~= generation then return end
		pending_modal = nil
		if next_cx.session:focused() ~= pane or cwd_at(next_cx, parent) ~= cwd or current_host(next_cx) ~= host then
			failed(tr("Original session changed"), next_cx)
			return
		end
		open_modal_with_catalog(next_cx, parent, pane, cwd, catalog, host, ssh, nonce)
	end, function(message, next_cx)
		if pending_modal ~= generation then return end
		pending_modal = nil
		failed(message, next_cx)
	end)
end

local function bridge_socket(host: string, key: string): string
	local dir = assert(host_runtime.dir(host), "bootstrap required")
	return dir .. "/bridge" .. (if key == "" then "" else "-" .. key) .. ".sock"
end

local function stop_remote_tunnel(alias: string)
	local t = remote_tunnel_timers[alias]
	if t then
		t:cancel()
		remote_tunnel_timers[alias] = nil
	end
	local child = remote_tunnels[alias]
	if child then
		remote_tunnels[alias] = nil
		pcall(function() child:kill("terminate") end)
	end
end

local function stop_all_remote_tunnels()
	for alias in pairs(remote_tunnel_timers) do
		remote_tunnel_timers[alias]:cancel()
		remote_tunnel_timers[alias] = nil
	end
	for alias, child in pairs(remote_tunnels) do
		remote_tunnels[alias] = nil
		pcall(function() child:kill("terminate") end)
	end
end

local function start_remote_tunnel(cx: WindowCx, alias: string, prepared: boolean?)
	if unloading or not bridge or remote_tunnels[alias] or remote_tunnel_timers[alias]
		or not valid_ssh_alias(alias) or tunnel_pending[alias] or not panes_for_host(cx, alias) then return end
	local local_sock = remote_sockets[alias]
	if not local_sock or local_sock == "" then return end
	local function retry_tunnel()
		if unloading or not bridge or remote_tunnel_timers[alias] then return end
		local delay = remote_tunnel_delay[alias] or 1500
		remote_tunnel_delay[alias] = math.min(delay * 2, 30000)
		remote_tunnel_timers[alias] = tern.timer(delay, function(ready)
			remote_tunnel_timers[alias] = nil
			if ready then start_remote_tunnel(ready, alias) end
		end)
	end
	if not prepared then
		tunnel_pending[alias] = true
		host_runtime.bootstrap(alias, function(_, later)
			tunnel_pending[alias] = nil
			if later and not unloading then
				Service.sync_locale(later)
				start_remote_tunnel(later, alias, true)
			end
		end, function(message)
			tunnel_pending[alias] = nil
			tern.log.warn("tern-delegate remote bootstrap:", alias, message)
			retry_tunnel()
		end)
		return
	end
	local key = bridge_window_key
	local remote_sock = bridge_socket(alias, key)
	local started = tern.now()
	local token = tern.sha256(alias .. ":" .. key .. ":" .. tostring(started) .. ":" .. tostring(math.random())):sub(1, 32)
	local staging = assert(host_runtime.dir(alias)) .. "/forward-" .. token .. ".sock"
	if #staging >= 100 or #remote_sock >= 100 or staging:find(":", 1, true) or local_sock:find(":", 1, true) then
		tern.log.warn("tern-delegate invalid SSH socket path:", alias)
		return
	end
	local publish = host_runtime.remote_command(alias, "bridge.py", { "--publish-tunnel", staging, remote_sock })
	local argv = { "/usr/bin/ssh", "-T", "-o", "BatchMode=yes", "-o", "ExitOnForwardFailure=yes",
		"-o", "ConnectTimeout=8", "-o", "ServerAliveInterval=30", "-o", "ServerAliveCountMax=3",
		"-o", "ControlMaster=no", "-o", "ControlPath=none", "-R", staging .. ":" .. local_sock, alias, publish }
	local owned_child: Child? = nil
	local ok, child = pcall(function()
		return tern.process.spawn(argv, {
			exit = function(result, next_cx)
				if remote_tunnels[alias] ~= owned_child then return end
				remote_tunnels[alias] = nil
				if unloading then
					return
				end
				if tern.now() - started > 30000 then
					remote_tunnel_delay[alias] = 1500
				end
				tern.log.warn("tern-delegate remote tunnel exited:", alias, result.status, short_text(result.stderr, 200))
				retry_tunnel()
			end,
		})
	end)
	if ok then
		owned_child = child
		remote_tunnels[alias] = child
		panel.bridge_ready()
	else
		tern.log.warn("tern-delegate remote tunnel start:", alias, child)
		retry_tunnel()
	end
end

local function sync_remote_tunnels(cx: WindowCx)
	if unloading or not bridge then
		return
	end
	local wanted: { [string]: boolean } = {}
	local ok_list, hosts = pcall(function() return cx.hosts:list() end)
	if ok_list and type(hosts) == "table" then
		for _, h in ipairs(hosts :: { ManagedHost }) do
			if h.kind == "remote" and h.state == "connected" then
				local _, hssh = host_alias_for(h)
				if hssh then
					wanted[hssh] = true
				end
			end
		end
	end
	for alias in pairs(remote_tunnels) do
		if not wanted[alias] then
			stop_remote_tunnel(alias)
		end
	end
	for alias in pairs(wanted) do
		if not remote_tunnels[alias] and not remote_tunnel_timers[alias] then
			if not remote_sockets[alias] then
				remote_sockets[alias] = ""
				bridge_rebind = true
				Service.rebind_if_idle()
				continue
			end
			start_remote_tunnel(cx, alias)
		end
	end
end

local function initialize(cx: WindowCx)
	if bridge or unloading then
		sync_remote_tunnels(cx)
		return
	end
	local function restart()
		if unloading or retry then
			return
		end
		retry = tern.timer(restart_delay, function(next_cx)
			retry = nil
			if next_cx then
				initialize(next_cx)
			end
		end)
		restart_delay = math.min(restart_delay * 2, 30000)
	end
	if unloading or retry or tunnel_pending["local"] then return end
	if not host_runtime.dir("local") then
		tunnel_pending["local"] = true
		host_runtime.bootstrap("local", function(_, ready)
			tunnel_pending["local"] = nil
			if ready then initialize(ready) end
		end, function(message, ready)
			tunnel_pending["local"] = nil
			if unloading then return end
			tern.log.warn("tern-delegate bootstrap:", message)
			if ready and restart_delay == 500 then ready:toast("error", tr("Could not start Delegate"), message) end
			restart()
		end)
		return
	end
	Service.sync_locale(cx)
	if not state_key then
		load_state(cx)
		refresh(cx)
		restore_runtime(cx, true)
	end
	local key = cx:window_key()
	if key ~= "" and not key:match("^[%w_.-]+$") then
		tern.log.error("tern-delegate: invalid window key")
		return
	end
	bridge_window_key = key
	local path = bridge_socket("local", key)
	local bridge_argv = host_runtime.argv("local", "bridge.py", { path })
	local info = assert(host_runtime.info("local"))
	for alias in pairs(info.remote_hosts or {}) do
		if valid_ssh_alias(alias) then remote_sockets[alias] = "" end
	end
	for _, host in ipairs(cx.hosts:list()) do
		local _, alias = host_alias_for(host)
		if alias then remote_sockets[alias] = "" end
	end
	for alias in pairs(remote_sockets) do
		local suffix = tern.sha256(alias .. ":" .. key):sub(1, 32)
		local sock = info.runtime_dir .. "/r-" .. suffix .. ".sock"
		remote_sockets[alias] = sock
		table.insert(bridge_argv, "--host-socket")
		table.insert(bridge_argv, alias .. "=" .. sock)
	end
	local started = tern.now()
	local ok, child = pcall(function()
		return tern.process.spawn(bridge_argv, {
			split = "lines",
			stdout = function(line, next_cx)
				if unloading or not next_cx or line == "" then
					return
				end
				local decoded, request = pcall(tern.json.decode, line)
				if decoded and type(request) == "table" and type(request.req_id) == "string" and type(request.op) == "string" then
					bridge_requests[request.req_id] = true
					local handled, err = pcall(function() handle_rpc(request, next_cx) end)
					if not handled then
						tern.log.warn("tern-delegate RPC:", request.op, err)
						reply(request.req_id, { ok = false, error = tostring(err) })
					end
				end
			end,
			exit = function(result)
				bridge = nil
				bridge_rebind = false
				table.clear(bridge_requests)
				stop_all_remote_tunnels()
				drop_waiters()
				if not unloading then
					tern.log.warn("tern-delegate bridge exited:", result.status, short_text(result.stderr, 400))
					if tern.now() - started > 30000 then
						restart_delay = 500
					end
					restart()
				end
			end,
		})
	end)
	if ok then
		bridge = child
		panel.bridge_ready()
		tern.timer(300, function(next_cx)
			if next_cx and not unloading then
				sync_remote_tunnels(next_cx)
			end
		end)
	else
		tern.log.warn("tern-delegate bridge start:", child)
		restart()
	end
end

local function panel_workers(cx: WindowCx, root: number?, allow_work: boolean): { live_view.Worker }
	local rows: { live_view.Worker } = {}
	local host = if root then host_for_pane(cx, root) else current_host(cx)
	for _, worker in pairs(workers) do
		if worker_host_key(worker) ~= host or restoring[worker.pane] or worker.legacy then continue end
		local name = worker.name
		local state = runtime[worker.pane]
		local preview: string? = nil
		local queued = queue_len(worker)
		if queued > 0 and state and (worker.scope == "personal" or allow_work) then
			local lines: { string } = {}
			if state.interrupt_pending then
				table.insert(lines, short_text(state.interrupt_pending.request.prompt, 100))
			end
			for _, item in ipairs(state.pending_queue) do
				table.insert(lines, tostring(#lines + 1) .. ". " .. short_text(item.request.prompt, 100))
			end
			preview = table.concat(lines, "\n")
		end
		local placement = observed_placement(cx, worker)
		local label = if placement == "slot" or placement == "split" then "split"
			elseif placement == "float" then "pip" elseif placement == "park" then "park" else "tab"
		table.insert(rows, {
			name = name, title = worker_display_name(name, worker.title), parent = worker.parent,
			pane = worker.pane, cwd = worker.cwd, scope = worker.scope, placement = label,
			in_slot = placement == "slot", legacy = worker.legacy, queued = queued, queue_preview = preview,
			guards_enabled = (host_runtime.info(worker_host_key(worker)) or {}).guards_enabled == true,
			wait_prompt = if state and state.waiting and state.waiting.snippet and (worker.scope == "personal" or allow_work)
				then tsp.clip_utf8_bytes(state.waiting.snippet, 420) else nil,
			fault = state and state.fault and (if worker.scope == "personal" or allow_work then state.fault.summary else tr("Worker needs retry")),
		})
	end
	return rows
end

panel = live_panel.new({
	policy_digest = function(cx, root)
		local host = host_for_pane(cx, root)
		local info = host and host_runtime.info(host)
		return if info then info.config_digest else nil
	end,
	locale = function(cx, root)
		return Service.locale(if root then host_for_pane(cx, root) else current_host(cx))
	end,
	frame_writer = function(cx, pane)
		local host = host_for_pane(cx, pane) or current_host(cx)
		return function(token, payload)
			if not host_runtime.valid_token(token) then return false end
			local child = if host == "local" then bridge else remote_tunnels[host]
			if not child then return false end
			local encoded = tern.json.encode({ live_frame = token, payload = payload })
			if #encoded >= 1048576 then
				tern.log.warn("tern-delegate Live Panel frame exceeds the bridge limit")
				return false
			end
			local ok, err = pcall(function() child:write(encoded .. "\n") end)
			if not ok then tern.log.warn("tern-delegate Live Panel bridge:", err) end
			return ok
		end
	end,
	root_at = parent_at,
	host_panes = function(cx, root)
		local host = if root then host_for_pane(cx, root) else current_host(cx)
		local members: { number } = {}
		if host then
			for _, pane in ipairs(panes_for_host(cx, host) or {}) do
				local worker = worker_at(pane)
				if not restoring[pane] and not (worker and worker.legacy) then table.insert(members, pane) end
			end
		end
		return members
	end,
	workers = panel_workers,
	authorize = function(cx, root, done)
		local cwd = cwd_at(cx, root)
		if not cwd then
			done(cx, false)
			return
		end
		local host = host_for_pane(cx, root)
		if not host or not supported_host(host) then
			done(cx, false)
			return
		end
		call_policy(host, { op = "context", cwd = cwd }, function(decision, next_cx)
			done(next_cx, pane_on_host(next_cx, root, host) and cwd_at(next_cx, root) == cwd and decision.work_allowed == true)
		end, function(_, next_cx)
			done(next_cx, false)
		end)
	end,
	delegate = open_delegate_picker,
	worker_action = function(cx, pane, act)
		local worker = worker_at(pane)
		if not worker or worker_host_key(worker) ~= current_host(cx) then return end
		if act == "tab" then
			ui_worker_action(cx, worker, "focus", {})
		elseif act == "slot" then
			ui_worker_action(cx, worker, if observed_placement(cx, worker) == "slot" then "hide" else "show", { focus = false })
		elseif act == "interrupt" or act == "stop" or act == "clear_queue" or act == "retry" or act == "answer" then
			ui_worker_action(cx, worker, act, {})
		end
	end,
	focus_pane = focus_pane_synced,
	modal_active = function()
		return modal ~= nil or pending_modal ~= nil or (next(acp_starting) ~= nil)
	end,
})

tern.on("canvas_action", function(event: CanvasAction, cx: WindowCx): boolean?
	return if panel.popout_action(cx, event) then true else nil
end)

function Service.widget(locale: string)
	tern.chrome.widget("workers", {
		name = i18n.text(locale, "Warm Workers"),
		description = i18n.text(locale, "Click to delegate when idle or toggle Live Panel when active. Hover for worker controls."),
		icon = "sparkle",
		styles = { "text" } :: { WidgetStyle },
		render = function()
			if #snapshots == 0 then
				return {
					text = "",
					title = tr("Open Delegate (⌃⇧D)"),
					tone = "muted",
					command = "plugin.tern-delegate.delegate",
					card = {
						{
							id = "__controls__",
							text = tr("No workers running"),
							actions = {
								{ id = "delegate", label = tr("+ New task") },
							},
						},
					},
				}
			end
			local working = 0
			for _, worker in ipairs(snapshots) do
				if worker.state == "working" or worker.state == "waiting_input" then
					working += 1
				end
			end
			local rows: { WidgetCardRow } = {
				{
					id = "__controls__",
					text = string.format(tr("%d total · %d active"), #snapshots, working),
					actions = {
						{ id = "main", label = tr("Main") },
						{ id = "delegate", label = tr("+ Delegate") },
						{ id = "tray", label = if panel.is_open(nil) then tr("Hide Live") else tr("Open Live") },
					},
				},
			}
			local guards = (host_runtime.info(snapshot_host or "local") or {}).guards_enabled
			for _, worker in ipairs(snapshots) do
				if #rows >= 32 then
					break
				end
				local is_busy = (worker.state == "working" or worker.state == "waiting_input")
				local actions: { WidgetCardButton }
				if worker.state == "legacy" then
					actions = { { id = "stop", label = tr("Stop") } }
				elseif is_busy then
					actions = {
						{ id = "slot", label = if worker.in_slot then tr("Collapse") else tr("Split") },
						{ id = "interrupt", label = tr("Cancel run") },
						{ id = "stop", label = tr("Stop") },
					}
				else
					actions = {
						{ id = "tab", label = tr("Jump") },
						{ id = "slot", label = if worker.in_slot then tr("Collapse") else tr("Split") },
						{ id = "stop", label = tr("Stop") },
					}
				end
				local elapsed = worker_elapsed_label(worker)
				local model_txt = if worker.model then short_model_label(worker.model) else worker.role
				local state = if worker.state == "waiting_input" then "Waiting" else worker.state:gsub("^%l", string.upper)
				local parts = { tr(state) }
				if guards then table.insert(parts, tr(worker.scope)) end
				if elapsed ~= "" then
					table.insert(parts, elapsed)
				end
				table.insert(parts, short_text(model_txt, 22))
				local tone = if worker.state == "working" then "accent"
					elseif worker.state == "waiting_input" then "warn"
					elseif worker.state == "exited" or worker.state == "legacy" then "error"
					else "ok"
				table.insert(rows, {
					id = tostring(worker.pane),
					label = short_text(worker_display_name(worker.name, worker.title), 24),
					text = table.concat(parts, " · "),
					href = if worker.state ~= "legacy" then ("tern-tern-delegate://jump/@" .. tostring(worker.pane)) else nil,
					tone = tone,
					actions = actions,
				})
			end
			local label = if working > 0 then (tostring(working) .. "/" .. tostring(#snapshots)) else tostring(#snapshots)
			return {
				text = label,
				title = tr("Hover for worker controls · Toggle Live (⌘⇧Y) · Delegate (⌃⇧D)"),
				tone = if working > 0 then "accent" else "ok",
				command = "plugin.tern-delegate.toggle_tray",
				card = rows,
			}
		end,
	})
end

tern.route.link(function(req: LinkRequest, cx: WindowCx): RouteDecision?
	local live_token, live_pane = req.url:match("^tern%-tern%-delegate://live%-attach/([a-f0-9]+)/(%d+)$")
	if live_token and host_runtime.valid_token(live_token) then
		local pane = tonumber(live_pane)
		if pane then panel.attach(cx, pane, live_token) end
		return { handled = true }
	end
	local attach_nonce, attach_pane = req.url:match("^tern%-tern%-delegate://modal%-attach/([a-f0-9]+)/(%d+)$")
	if attach_nonce and host_runtime.valid_token(attach_nonce) then
		local source = cx.session:pane(req.pane)
		local pane = if source and source.block == "tern-delegate.picker" then req.pane else tonumber(attach_pane)
		if pane then attach_picker(cx, pane, attach_nonce) end
		return { handled = true }
	end
	local cancel_nonce = req.url:match("^tern%-tern%-delegate://modal%-cancel/(.+)$")
	if host_runtime.valid_token(cancel_nonce) then
		if modal and modal.nonce == cancel_nonce then close_modal(cx, true) end
		return { handled = true }
	end
	local done_nonce = req.url:match("^tern%-tern%-delegate://modal%-done/(.+)$")
	if host_runtime.valid_token(done_nonce) then
		consume_modal_result(cx, done_nonce)
		return { handled = true }
	end
	local target = req.url:match("^tern%-tern%-delegate://jump/(.+)$")
	if target then
		local pane = tonumber(target:match("^@(%d+)$") or "")
		local worker = if pane then worker_at(pane) else workers[worker_key(current_host(cx), target)]
		if worker then
			ui_worker_action(cx, worker, "show", { tab = true, focus = true })
		end
		return { handled = true }
	end
	return nil
end)

tern.on("widget_action", function(event: WidgetActionEvent, cx: WindowCx): boolean?
	if event.widget ~= "workers" then
		return nil
	end
	if event.row == "__controls__" then
		if event.act == "main" then
			local main_p = parent_at(cx, cx.session:focused())
			if main_p and cx.session:pane(main_p) then
				cx.layout:focus(main_p)
				panel.sync(cx)
			end
		elseif event.act == "delegate" then
			open_delegate_picker(cx)
		elseif event.act == "tray" then
			panel.toggle(cx, parent_at(cx, cx.session:focused()), "toggle")
		end
		return true
	end
	local worker = worker_at(tonumber(event.row))
	if worker then
		if event.act == "tab" then
			ui_worker_action(cx, worker, "show", { tab = true, focus = true })
		elseif event.act == "slot" then
			ui_worker_action(cx, worker, if observed_placement(cx, worker) == "slot" then "hide" else "show", { focus = false })
		elseif event.act == "stop" or event.act == "interrupt" then
			ui_worker_action(cx, worker, event.act, {})
		end
	end
	return true
end)

tern.on("window_start", initialize)
tern.timer(100, function(cx)
	if cx then
		initialize(cx)
	end
end)

local reordering_tabs = false

local function rebind_child_tabs(cx: WindowCx)
	if reordering_tabs then
		return
	end
	reordering_tabs = true
	local ok, err = pcall(function()
		local active_host_key = current_host(cx)
		local seen_parents: { [number]: boolean } = {}
		for _, worker in pairs(workers) do
			if worker_host_key(worker) == active_host_key and worker.parent and not seen_parents[worker.parent] then
				seen_parents[worker.parent] = true
				sync_tree(cx, worker.parent)
			end
		end
		-- Also keep legacy child tabs (pure visual ordering; scope remains fail-closed) glued under their parent
		local legacy_by_parent: { [number]: { Worker } } = {}
		for _, worker in pairs(workers) do
			if worker_host_key(worker) == active_host_key and worker.legacy and worker.parent
				and not restoring[worker.pane] and Service.bound_agent(cx, worker) then
				local bucket = legacy_by_parent[worker.parent]
				if not bucket then
					bucket = {}
					legacy_by_parent[worker.parent] = bucket
				end
				table.insert(bucket, worker)
			end
		end
		for parent_pane, list in pairs(legacy_by_parent) do
			local parent_tab = tab_at(cx, cx.session:tab_of(parent_pane))
			if parent_tab then
				table.sort(list, function(a, b) return a.name < b.name end)
				local offset = 1
				for _, worker in ipairs(list) do
					local own_tab = tab_at(cx, cx.session:tab_of(worker.pane))
					if own_tab and own_tab.id ~= parent_tab.id and own_tab.session == parent_tab.session and own_tab.panes == 1 then
						local target_pos = parent_tab.position + offset
						if own_tab.position ~= target_pos then
							pcall(function()
								cx.layout:order_tab(own_tab.id, target_pos)
							end)
						end
						offset += 1
					end
				end
			end
		end
	end)
	reordering_tabs = false
	if not ok then
		tern.log.warn("tern-delegate rebind_child_tabs:", tostring(err))
	end
end

local function schedule_rebind(cx: WindowCx)
	rebind_child_tabs(cx)
	-- Run once more after 60ms in case Tern finalizes the new tab's position after `tab_created` fires
	tern.timer(60, function(tcx: WindowCx?)
		if tcx then
			rebind_child_tabs(tcx)
		end
	end)
end

tern.on("pane_created", function(_event: PaneEvent, cx: WindowCx)
	if state_key and next(restoring) then restore_runtime(cx) end
end)

tern.on("tab_created", function(_event: TabEvent, cx: WindowCx)
	schedule_rebind(cx)
end)

tern.on("tab_closed", function(_event: TabEvent, cx: WindowCx)
	close_orphaned_workers(cx, nil, nil, "parent tab closed")
	schedule_rebind(cx)
end)

tern.on("session_ended", function(event: SessionEndedEvent, cx: WindowCx)
	for key, worker in pairs(workers) do
		if restoring[worker.pane] and worker.session == event.session then
			restoring[worker.pane], restore_checks[worker], runtime[worker.pane], workers[key] = nil, nil, nil, nil
			if slot == worker.pane then slot = nil end
		end
	end
	save_state()
	clear_parent_notices(nil, event.session)
	close_orphaned_workers(cx, nil, event.session, "parent session ended")
end)

tern.on("budget", function(event: BudgetEvent)
	panel.budget(event)
end)

tern.on("float_moved", function(event: FloatMovedEvent)
	panel.float_moved(event)
end)

tern.on("split_resized", function(event: { tab: number, split: number, ratio: number }, cx: WindowCx)
	panel.split_resized(cx, event.tab, event.split, event.ratio)
end)

tern.on("focus", function(event: FocusEvent, cx: WindowCx)
	if not state_key then initialize(cx) return end
	Service.sync_locale(cx)
	sync_remote_tunnels(cx)
	restore_runtime(cx)
	local host = current_host(cx)
	if snapshot_host ~= host then refresh(cx) end
	for _, worker in pairs(workers) do
		if worker_host_key(worker) == host and queue_len(worker) > 0 then pump_worker(cx, worker) end
	end
	for parent, notices in pairs(pending_notices) do
		if notices and notices[1] and notices[1].target.host == host then flush_parent_notices(cx, parent) end
	end
	if not modal and not pending_modal and not acp_starting[event.pane] then
		panel.focus_event(cx, event.pane)
	end
end)

still_waiting = function(cx: WindowCx, worker: Worker, episode: WaitingEpisode): boolean
	if unloading or not worker_registered(worker) then return false end
	local state, turn = runtime[worker.pane], turns[worker.pane]
	local agent = agent_at(cx, worker.pane)
	return state ~= nil and state.waiting == episode and turn ~= nil and turn.id == episode.turn_id
		and not turn.complete and agent ~= nil and agent.state == "waiting_input"
end

local function flush_waiting(cx: WindowCx, worker: Worker, episode: WaitingEpisode)
	if not episode.parent_message or episode.sending or has_pending_notices(worker.parent) then return end
	local parent = agent_at(cx, worker.parent)
	if not parent or parent.state ~= "idle" then return end
	episode.sending = true
	tern.timer(0, function(next_cx)
		if not next_cx or not still_waiting(next_cx, worker, episode) then return end
		authorize_parent(next_cx, worker, function(ready_cx)
			episode.sending = nil
			if not still_waiting(ready_cx, worker, episode) then return end
			local live = agent_at(ready_cx, worker.parent)
			local message = episode.parent_message
			if live and live.state == "idle" and message then
				episode.parent_message = nil
				local ok, ask_err = pcall(function() ready_cx.agents:ask(worker.parent, message) end)
				if not ok then
					tern.log.warn("tern-delegate waiting parent ask failed:", worker.parent, worker.name, tostring(ask_err))
				end
			end
		end, function(_ready_cx)
			episode.sending = nil
			episode.parent_message = nil
		end)
	end)
end

waiting_snippet = function(cx: WindowCx, turn: Turn): string
	local lines: { string } = {}
	local old_lines = turn.cursor and turn.cursor.screen
	local previous: { [string]: boolean } = {}
	if old_lines then
		for i = math.max(1, #old_lines - 29), #old_lines do
			local text = old_lines[i]:match("^%s*(.-)%s*$")
			if text then previous[text] = true end
		end
	end
	-- A short TSP text read can stop at the banner before reaching the question.
	local screen = output.screen_lines(cx, turn.worker.pane, 2000, 64000) or {}
	for i = #screen, 1, -1 do
		local text = screen[i]:match("^%s*(.-)%s*$")
		if text and text ~= "" and text ~= "·" and not previous[text]
			and not text:match("^Esc stops") and not text:match("^%d%d?:%d%d%s*[AP]M$")
			and not text:match("^Return a concise final receipt:") and not text:match("^This is analysis only%.") then
			table.insert(lines, 1, text)
			if #lines == 2 then break end
		end
	end
	return if #lines > 0 then short_text(table.concat(lines, " · "), 180) else tr("Open the worker to view the question or approval")
end

debounce_waiting = function(worker: Worker, turn: Turn)
	local state = worker_runtime(worker)
	if state.waiting and state.waiting.turn_id == turn.id then return end
	clear_waiting(worker)
	local episode: WaitingEpisode = { turn_id = turn.id }
	state.waiting = episode
	episode.timer = tern.timer(2000, function(cx)
		episode.timer = nil
		if not cx or episode.answered or not still_waiting(cx, worker, episode) then return end
		local snippet = tsp.waiting_summary(cx, worker.pane) or waiting_snippet(cx, turn)
		local label = worker_display_name(worker.name, worker.title)
		episode.snippet = snippet
		notify_waiting_waiters(turn, snippet)
		cx:toast("info", tr("Worker waiting for input · ") .. label, if worker.scope == "personal" then short_text(snippet, 140) else nil)
		if worker.notify_parent == true and agent_at(cx, worker.parent) then
			episode.parent_message = "[tern-delegate] Worker `" .. worker.name .. "` (" .. label .. ") is waiting for input/approval:\n"
				.. snippet .. '\nAnswer with `tern-delegate answer <N|--approve|--deny|--other "..."> ' .. worker.name
				.. '`, or open the Worker tab.'
			flush_waiting(cx, worker, episode)
		end
		refresh(cx)
	end)
end

local function flush_fault(cx: WindowCx, worker: Worker, fault: Fault)
	if not fault.parent_message or fault.sending or has_pending_notices(worker.parent) then return end
	local owner = agent_at(cx, worker.parent)
	if not owner or owner.state ~= "idle" then return end
	fault.sending = true
	authorize_parent(cx, worker, function(later)
		fault.sending = nil
		local state = runtime[worker.pane]
		if unloading or not worker_registered(worker) or not state or state.fault ~= fault or state.suppressed_fault then return end
		local parent = agent_at(later, worker.parent)
		local msg = fault.parent_message
		if parent and parent.state == "idle" and msg then
			local ok = pcall(function() later.agents:ask(worker.parent, msg) end)
			if ok then fault.parent_message = nil end
		end
	end, function()
		fault.sending, fault.parent_message = nil, nil
	end)
end

local function probe_fault(worker: Worker, turn: Turn?, finished: "done" | "failed" | "idle")
	local state = worker_runtime(worker)
	if state.fault_timer then state.fault_timer:cancel() end
	state.fault_timer = tern.timer(160, function(cx)
		state.fault_timer = nil
		if not cx or unloading or not worker_registered(worker) or turns[worker.pane] ~= turn then return end
		local live = agent_at(cx, worker.pane)
		if not live or live.state == "exited" then return end
		local interrupted = state.suppressed_fault == true or (turn ~= nil and state.interrupted_turn == turn.id)
		local summary: string? = nil
		if not interrupted and not worker.legacy and live.state == "idle" then
			local found, _, details = tsp.inspect_fault_surface(cx, worker.pane)
			if found then summary = tsp.clip_utf8_bytes(details or "Worker stalled", 1800) end
		end
		if finished == "failed" and not interrupted and not worker.legacy then
			summary = summary or "Worker reported a failed turn"
		end
		if summary then
			local hint = "Retry with `tern-delegate retry " .. worker.name .. "`."
			if not state.fault then
				local fault: Fault = { summary = summary, notify = turn ~= nil and turn.notify_parent == true }
				state.fault = fault
				-- The fault callback owns parent delivery while the worker is stalled.
				if turn and not turn.result then
					turn.notified = true
					settle_turn(turn, { ok = false, result = "failed", error = summary .. "\n" .. hint, retryable = true }, cx)
				end
				cx:toast("info", tr("Worker needs retry · ") .. worker.name, hint)
				if fault.notify and turn then
					local report = summary .. "\n" .. hint
					persist_result(cx, turn, report .. "\n", function(later, path)
						if not worker_registered(worker) or state.fault ~= fault then return end
						fault.parent_message = "[tern-delegate] Worker `" .. worker.name .. "` stalled.\n" .. report
							.. (if path then "\nFull output: " .. path else "")
						flush_fault(later, worker, fault)
					end)
				end
				save_state()
			end
			finish_placement(cx, worker)
		elseif finished == "failed" or (interrupted and finished == "done") then
			if turn and not turn.result then
				settle_turn(turn, { ok = false, result = "interrupted", error = "worker interrupted" }, cx)
			end
			finish_placement(cx, worker)
		elseif finished == "done" then
			if turn and not turn.result then
				turn.complete = true
				if turn.worker.family ~= "omp" or turn.observed_idle then
					finish_output(cx, turn)
				else
					observe_turn(cx, turn)
				end
			elseif not turn then
				finish_placement(cx, worker)
			end
		end
		pump_worker(cx, worker)
		refresh(cx)
	end)
end

tern.on("agent_state", function(event: AgentStateEvent, cx: WindowCx)
	panel.changed(event.pane, if event.new == "exited" then "error" else nil)
	if event.new == "idle" then
		local flushed = flush_parent_notices(cx, event.pane)
		if not flushed and not has_pending_notices(event.pane) then
			for _, child in pairs(workers) do
				local state = runtime[child.pane]
				if child.parent == event.pane and state and not restoring[child.pane] and not child.legacy then
					if state.waiting then flush_waiting(cx, child, state.waiting) end
					if state.fault then flush_fault(cx, child, state.fault) end
				end
			end
		end
	end
	local worker = worker_at(event.pane)
	if not worker or restoring[event.pane] or worker.legacy then
		return
	end
	local turn = turns[event.pane]
	local state = worker_runtime(worker)
	if event.new ~= event.old then state.wait_epoch = (state.wait_epoch or 0) + 1 end
	if event.new == "working" and event.old == "idle" and (not turn or turn.result) then clear_fault(worker) end
	if event.new == "waiting_input" then
		if turn and not turn.complete and not worker.legacy and not state.suppressed_fault then debounce_waiting(worker, turn) end
	else
		clear_waiting(worker)
	end
	if event.new == "exited" then
		clear_fault(worker)
		if clear_queue(worker) > 0 then cx:toast("error", tr("Worker exited. Queued prompts cleared."), worker.name) end
	end
	if turn and not turn.complete then
		local agent = agent_at(cx, event.pane)
		if agent and type(agent.delivery_error) == "string" and agent.delivery_error ~= "" then
			settle_turn(turn, { ok = false, result = "delivery_error", error = agent.delivery_error }, cx)
			finish_placement(cx, worker)
		elseif event.new == "exited" then
			settle_turn(turn, { ok = false, result = "exited", error = "worker exited" }, cx)
		end
	end
	if event.new == "idle" then
		if not worker.legacy and not state.fault_timer and not state.fault and not state.suppressed_fault
			and (event.old == "working" or event.old == "waiting_input") then
			probe_fault(worker, turn, "idle")
		else
			pump_worker(cx, worker)
		end
	end
	refresh(cx)
end)

tern.on("agent_finished", function(event: AgentFinishedEvent, cx: WindowCx)
	panel.changed(event.pane, if event.result == "done" then "done" else "error")
	local worker = worker_at(event.pane)
	if not worker or restoring[event.pane] or worker.legacy then return end
	local turn = turns[event.pane]
	if event.result == "done" or event.result == "failed" then
		probe_fault(worker, turn, event.result :: "done" | "failed")
	elseif turn and not turn.result then
		settle_turn(turn, { ok = false, result = event.result, error = "worker " .. event.result }, cx)
	end
	refresh(cx)
end)

tern.on("pane_closed", function(event: PaneEvent, cx: WindowCx)
	if panel.pane_closed(cx, event.pane) then return end
	local current = modal
	if current and event.pane == current.pane then
		close_modal(cx, false)
		return
	elseif current and event.pane == current.parent then
		close_modal(cx, false)
	end
	local worker = worker_at(event.pane)
	if worker then
		acp_starting[event.pane] = nil
		if not restoring[event.pane] and not worker.legacy then remove_tap(worker) end
		restoring[event.pane], restore_checks[worker] = nil, nil
		clear_queue(worker)
		clear_interrupt_settle(worker)
		clear_waiting(worker)
		clear_fault(worker)
		runtime[event.pane] = nil
		local turn = turns[event.pane]
		if turn then
			settle_turn(turn, { ok = false, result = "closed", error = "worker pane closed" })
			turns[event.pane] = nil
		end
		workers[worker_key(worker_host_key(worker), worker.name)] = nil
		completed[event.pane] = nil
		if slot == event.pane then
			slot = nil
		end
		sync_tree(cx, worker.parent)
		save_state()
		refresh(cx)
	end
	close_orphaned_workers(cx, event.pane, nil, "parent pane closed")
	clear_parent_notices(event.pane, nil)
end)

tern.on("unload", function(cx: WindowCx?)
	unloading = true
	save_state()
	for _, worker in pairs(workers) do
		local state = runtime[worker.pane]
		if state and state.interrupt_timer then state.interrupt_timer:cancel() end
		clear_fault(worker)
		clear_interrupt_settle(worker)
		clear_waiting(worker)
	end
	if retry then
		retry:cancel()
	end
	for _, turn in pairs(turns) do
		for id in pairs(turn.waiters) do
			reply(id, { ok = false, error = "tern-delegate is unloading", name = turn.worker.name, turn_id = turn.id })
		end
	end
	drop_waiters()
	stop_all_remote_tunnels()
	if bridge then
		pcall(function() (bridge :: Child):close_stdin() end)
		bridge = nil
	end
	if cx then
		close_modal(cx, false)
	end
	panel.shutdown(cx)
end)

local function toggle_live(cx: WindowCx)
	panel.toggle(cx, parent_at(cx, cx.session:focused()), "toggle")
end

local function pick_worker(cx: WindowCx, action: string)
	local items: { PickItem } = {}
	for _, worker in ipairs(snapshots) do
		local state = runtime[worker.pane]
		if (action == "answer" and worker.state == "waiting_input") or (action == "retry" and state and state.fault)
			or (action ~= "answer" and action ~= "retry") then
			table.insert(items, { label = worker.name, detail = tr(worker.state) .. (if (host_runtime.info(snapshot_host or "local") or {}).guards_enabled then " · " .. tr(worker.scope) else ""), worker_pane = worker.pane })
		end
	end
	if #items == 0 then
		cx:toast("info", tr("No matching warm workers"), nil)
		return
	end
	cx:pick({
		items = items, placeholder = if action == "stop" then tr("Stop a warm worker")
			elseif action == "retry" then tr("Retry a stalled worker") elseif action == "answer" then tr("Answer a waiting worker")
			else tr("Show a worker in the right split"),
	}):next(function(choice, _err, next_cx)
		if choice and next_cx then
			local worker = if type(choice.worker_pane) == "number" then worker_at(choice.worker_pane) else nil
			if worker then
				ui_worker_action(next_cx, worker, action, {})
			end
		end
	end)
end

function Service.commands(locale: string)
	tern.command({
		id = "delegate", title = i18n.text(locale, "Pick & Delegate to Worker…"), icon = "sparkle", group = i18n.text(locale, "Delegate"),
		keys = { "ctrl+shift+d" }, run = function(cx) open_delegate_picker(cx) end,
	})
	tern.command({
		id = "close_modal", title = i18n.text(locale, "Close Delegate Modal"), icon = "sparkle", group = i18n.text(locale, "Delegate"),
		available = function(cx: WindowCx): boolean
			return pending_modal ~= nil or (modal ~= nil and cx.session:focused() ~= modal.pane)
		end,
		run = function(cx: WindowCx)
			if modal or pending_modal then
				close_modal(cx, true)
			end
		end,
	})
	tern.command({
		id = "focus_main",
		title = i18n.text(locale, "Back to Main Agent Session"),
		icon = "sparkle",
		group = i18n.text(locale, "Delegate"),
		keys = { "cmd+shift+m" },
		run = focus_main,
	})


	tern.command({
		id = "toggle_tray", title = i18n.text(locale, "Toggle Delegate Live Panel"), icon = "sidebar", group = i18n.text(locale, "Delegate"),
		keys = { "cmd+shift+y" }, run = toggle_live,
	})
	tern.command({
		id = "panel", title = i18n.text(locale, "Show or Hide Delegate Live Panel"), icon = "sidebar", group = i18n.text(locale, "Delegate"), run = toggle_live,
	})
	tern.command({
		id = "popouts", title = i18n.text(locale, "Toggle Subagent Popouts"), icon = "pip", group = i18n.text(locale, "Delegate"),
		run = function(cx) panel.popouts(cx, "toggle") end,
	})
	tern.command({
		id = "popouts_limit", title = i18n.text(locale, "Cycle Subagent Popout Limit"), icon = "pip", group = i18n.text(locale, "Delegate"),
		run = function(cx) panel.popouts(cx, "limit") end,
	})
	tern.command({
		id = "toggle_tree", title = i18n.text(locale, "Expand / Collapse Worker Sub-tabs"), icon = "sparkle", group = i18n.text(locale, "Delegate"),
		run = function(cx) toggle_tree(cx, "toggle") end,
	})
	tern.command({
		id = "return_to_tree", title = i18n.text(locale, "Return Right Slot Worker to its Sub-tab"), icon = "sparkle", group = i18n.text(locale, "Delegate"),
		run = function(cx)
			local worker = worker_at(slot)
			if worker then
				ui_worker_action(cx, worker, "hide", {})
			end
		end,
	})


	tern.command({
		id = "switch", title = i18n.text(locale, "Show Warm Worker in Right Split"), icon = "sparkle", group = i18n.text(locale, "Delegate"),
		keys = { "cmd+shift+w" }, run = function(cx) pick_worker(cx, "show") end,
	})
	tern.command({
		id = "stop_worker", title = i18n.text(locale, "Stop a Warm Worker"), icon = "sparkle", group = i18n.text(locale, "Delegate"),
		run = function(cx) pick_worker(cx, "stop") end,
	})

	tern.command({
		id = "answer", title = i18n.text(locale, "Answer a Waiting Worker"), icon = "message-circle", group = i18n.text(locale, "Delegate"),
		run = function(cx) pick_worker(cx, "answer") end,
	})
	tern.command({
		id = "retry", title = i18n.text(locale, "Retry a Stalled Worker"), icon = "refresh", group = i18n.text(locale, "Delegate"),
		run = function(cx) pick_worker(cx, "retry") end,
	})
end

function Service.sync_locale(cx: WindowCx)
	local host = current_host(cx)
	local locale = Service.locale(host)
	if Service.command_locale == locale then return end
	Service.command_locale = locale
	Service.commands(locale)
	Service.widget(locale)
	tern.chrome.refresh()
end

Service.command_locale = "en"
Service.commands("en")
Service.widget("en")
