--!strict

local t = require("./i18n").text
local layout = require("./live_layout")

export type Scope = "tab" | "all"
export type ToolKind = "read" | "search" | "edit" | "run" | "error" | "other"
export type Tool = {
	pane: number, hue: number, kind: ToolKind, name: string, target: string, path: string?,
	running: boolean, ms: number?, seen: number,
}
export type Worker = {
	name: string, title: string, parent: number, pane: number, cwd: string, scope: string,
	guards_enabled: boolean?, placement: string, queued: number, queue_preview: string?, in_slot: boolean, legacy: boolean?,
	fault: string?, wait_prompt: string?, state: string?,
}
export type AgentRow = {
	pane: number, title: string, state: string, hue: number, cwd: string, worker: Worker?,
	tools: { Tool }?, private: boolean?, telemetry: string?,
}
export type File = {
	path: string, name: string, code: string, ins: number, del: number, hues: { number }, id: number,
}
export type Repo = { title: string, files: { File }, hidden: number }
export type Frame = {
	locale: string,
	scope: Scope, floating: boolean, compact: boolean?, root: number, anchor: number, agents: { AgentRow },
	repos: { Repo }, feed: { Tool }, popouts: boolean, limit: number, health: string, lite: boolean,
	mode: layout.Mode, direction: layout.Direction,
}

-- Live Panel styles are declared in plugin.toml (`delegate-live.css`) for local + remote clients.

local function el(tag: string, class: string?, children: { Node }?, props: { [string]: any }?): Node
	local p: { [string]: any } = props or {}
	p.tag, p.class = tag, class
	return { k = "el", p = p, c = children }
end

local function txt(class: string?, label: string, props: { [string]: any }?): Node
	local p: { [string]: any } = props or {}
	p.text = label
	return el("span", class, nil, p)
end

local function button(class: string?, act: string?, label: string, children: { Node }?, attrs: { [string]: any }?): Node
	if not act then return el("span", class, children, { title = label, attrs = attrs }) end
	local a: { [string]: any } = attrs or {}
	a["aria-label"] = label
	return el("button", class, children, { title = label, actions = { click = act }, attrs = a })
end

local function icon(name: string, act: string, label: string): Node
	return button("td-live-icon", act, label, { { k = "icon", p = { name = name } } }, nil)
end

local function chip(label: string, tone: string?, act: string?, tip: string?): Node
	return button("td-live-chip", act, tip or label, { txt(nil, label) }, { ["data-t"] = tone })
end

local function hue(n: number): Node
	return el("span", "td-live-hue", nil, { attrs = { ["data-td-hue"] = tostring(n), ["aria-hidden"] = "true" } })
end

local function duration(ms: number?, locale: string): string
	if not ms then return "" end
	if ms < 1000 then return string.format(t(locale, "%.0fms"), ms) end
	if ms < 60000 then return string.format(t(locale, "%.1fs"), ms / 1000) end
	return string.format(t(locale, "%dm%02ds"), math.floor(ms / 60000), math.floor(ms / 1000) % 60)
end

local function status(agent: AgentRow): string
	return if agent.worker and agent.worker.fault then "fault" else agent.state
end

local function diff_bucket(value: number, total: number): string?
	if value <= 0 or total <= 0 then return nil end
	local share = value / total
	if share >= 0.85 then return "6"
	elseif share >= 0.65 then return "5"
	elseif share >= 0.45 then return "4"
	elseif share >= 0.28 then return "3"
	elseif share >= 0.12 then return "2"
	else return "1" end
end

local function agent_block(agent: AgentRow, frame: Frame): Node
	local locale = frame.locale
	local wrk = agent.worker
	local target = tostring(agent.pane)
	local state = status(agent)
	local hit_act = if wrk then (if wrk.legacy then nil else "worker:tab=" .. wrk.name) else "focus=" .. target
	local state_labels: { [string]: string } = {
		working = t(locale, "Working"), waiting_input = t(locale, "Waiting for input"), idle = t(locale, "Idle"), exited = t(locale, "Exited"),
		legacy = t(locale, "Legacy"), fault = t(locale, "Fault"), starting = t(locale, "Starting"),
	}
	local label = state_labels[state] or state
	local scope = if wrk and wrk.scope == "work" then t(locale, "WORK") elseif wrk and wrk.scope == "personal" then t(locale, "PERSONAL") else ""
	local tip = if wrk and wrk.guards_enabled then string.format("%s (%s · %s)", agent.title, scope, label)
		else string.format("%s (%s)", agent.title, label)
	local hit_props: { [string]: any } = { title = tip }
	if hit_act then hit_props.actions = { click = hit_act } end
	local hit = el("div", "td-live-hit", {
		el("span", "td-live-dot", nil, { title = label, attrs = { ["data-s"] = state } }),
		txt("td-live-name td-live-ellipsis", agent.title, { attrs = { ["data-focused"] = tostring(agent.pane == frame.anchor) } }),
	}, hit_props)

	local row_nodes: { Node } = { hit }
	local acts: { Node } = {}
	if wrk then
		if wrk.queued > 0 then
			table.insert(row_nodes, chip(t(locale, "⏳ Q:") .. wrk.queued .. " ×", "queue", "worker:clear_queue=" .. wrk.name,
				t(locale, "Clear queued prompts") .. (if wrk.queue_preview then "\n" .. wrk.queue_preview else "")))
		end
		if not wrk.legacy then
			table.insert(acts, icon("split", "worker:slot=" .. wrk.name, if wrk.in_slot then t(locale, "Return worker to its tab") else t(locale, "Show worker in right split")))
			if state == "working" or state == "waiting_input" then
				table.insert(acts, icon("stop", "worker:interrupt=" .. wrk.name, t(locale, "Interrupt worker")))
			end
			if state == "waiting_input" then
				table.insert(acts, chip(t(locale, "Answer"), "work", "worker:answer=" .. wrk.name,
					if wrk.wait_prompt then t(locale, "Answer worker") .. "\n" .. wrk.wait_prompt else t(locale, "Answer worker")))
			elseif wrk.fault then
				table.insert(acts, icon("refresh", "worker:retry=" .. wrk.name, if agent.private then t(locale, "Retry worker") else t(locale, "Retry: ") .. wrk.fault))
			end
		end
		table.insert(acts, icon("x", "worker:stop=" .. wrk.name, t(locale, "Stop and close worker")))
	else
		table.insert(acts, icon("plus", "delegate=" .. target, t(locale, "Delegate from ") .. agent.title))
	end
	if #acts > 0 then table.insert(row_nodes, el("div", "td-live-acts", acts)) end

	return el("div", if wrk then "td-live-wm" else "td-live-agent", { el("div", "td-live-row", row_nodes) }, { key = "ag" .. target })
end

local function stage(frame: Frame): Node
	local locale = frame.locale
	local counts = { working = 0, waiting_input = 0, queued = 0, fault = 0 }
	for _, a in ipairs(frame.agents) do
		local s = status(a)
		if s == "working" or s == "waiting_input" or s == "fault" then counts[s] += 1 end
		counts.queued += if a.worker then a.worker.queued else 0
	end
	local function tile(n: number, kind: string, label: string): Node
		return el("div", "td-live-metric", {
			txt("td-live-count", tostring(n)), txt("td-live-label", label),
		}, { attrs = { ["data-k"] = kind, ["data-zero"] = tostring(n == 0) } })
	end
	local function segment(value: Scope, label: string): Node
		return button(nil, "scope=" .. value, label, { txt(nil, label) }, { ["aria-pressed"] = tostring(frame.scope == value) })
	end
	local mood = if counts.fault > 0 then "fault" elseif counts.waiting_input > 0 then "waiting_input"
		elseif counts.working > 0 then "working" else "idle"
	local next_mode = if frame.mode == "auto" then "right" elseif frame.mode == "right" then "bottom" else "auto"
	local modes = { auto = t(locale, "Auto"), right = t(locale, "Right"), bottom = t(locale, "Bottom") }
	return el("header", "td-live-stage", {
		el("div", "td-live-head", {
			txt("td-live-title", t(locale, "DELEGATE · LIVE")), el("span", "td-live-spacer"),
			el("div", "td-live-segment", { segment("tab", t(locale, "Tab")), segment("all", t(locale, "All")) }),
			button("td-live-icon td-live-orientation", "layout=" .. next_mode,
				string.format(t(locale, "Layout: %s. Switch to %s"), modes[frame.mode], modes[next_mode]),
				{ { k = "icon", p = { name = "split" } } }, { ["data-mode"] = frame.mode, ["data-dir"] = frame.direction }),
			icon("plus", "delegate=" .. frame.root, t(locale, "New delegation")),
			icon(if frame.floating then "sidebar" else "pip", "placement", if frame.floating then t(locale, "Dock") else t(locale, "PiP")),
		}),
		el("div", "td-live-metrics", {
			tile(counts.working, "working", t(locale, "WORKING")),
			tile(counts.waiting_input, "waiting", t(locale, "WAITING")),
			tile(counts.queued, "queued", t(locale, "QUEUED")),
			tile(counts.fault, "fault", t(locale, "FAULTS")),
		}),
	}, { attrs = { ["data-s"] = mood } })
end

local function section_head(label: string, meta: string?): Node
	local kids: { Node } = { el("h3", nil, nil, { text = label }) }
	if meta and meta ~= "" then table.insert(kids, txt("td-live-meta", meta)) end
	return el("div", "td-live-sh", kids)
end

local function file_row(file: File): Node
	local nodes: { Node } = {
		txt("td-live-code", if file.code ~= "" then file.code else "·", { attrs = { ["data-t"] = file.code } }),
		txt("td-live-file-name td-live-ellipsis", file.name),
	}
	if #file.hues > 0 then
		local dots: { Node } = {}
		for _, h in ipairs(file.hues) do table.insert(dots, hue(h)) end
		table.insert(nodes, el("span", "td-live-who", dots))
	end
	local total = file.ins + file.del
	if total > 0 then
		local bar_kids: { Node } = {}
		local wa = diff_bucket(file.ins, total)
		local wd = diff_bucket(file.del, total)
		if wa then table.insert(bar_kids, el("span", "td-live-a", nil, { attrs = { ["data-w"] = wa } })) end
		if wd then table.insert(bar_kids, el("span", "td-live-d", nil, { attrs = { ["data-w"] = wd } })) end
		local diff_kids: { Node } = { el("span", "td-live-diffbar", bar_kids) }
		if file.ins > 0 then table.insert(diff_kids, txt("td-live-add", "+" .. file.ins)) end
		if file.del > 0 then table.insert(diff_kids, txt("td-live-del", "−" .. file.del)) end
		table.insert(nodes, el("span", "td-live-diff", diff_kids))
	end
	return el("div", "td-live-files", nodes, {
		title = file.path,
		actions = { click = "file=" .. file.id },
		attrs = { ["data-read"] = tostring(file.code == "") },
	})
end

local function render(frame: Frame): (Node, Node)
	local locale = frame.locale
	local children: { [number]: { AgentRow } } = {}
	local parents: { [number]: boolean } = {}
	for _, a in ipairs(frame.agents) do parents[a.pane] = true end
	for _, a in ipairs(frame.agents) do
		local w = a.worker
		if w and parents[w.parent] then
			local list = children[w.parent] or {}
			table.insert(list, a)
			children[w.parent] = list
		end
	end

	local cards: { Node } = {}
	for _, a in ipairs(frame.agents) do
		if not a.worker or not parents[a.worker.parent] then
			local card_kids: { Node } = { agent_block(a, frame) }
			local kids = children[a.pane]
			if kids and #kids > 0 then
				local kid_nodes: { Node } = {}
				for _, child in ipairs(kids) do table.insert(kid_nodes, agent_block(child, frame)) end
				table.insert(card_kids, el("div", "td-live-kids", kid_nodes))
			end
			table.insert(cards, el("div", "td-live-card", card_kids, { key = "card" .. a.pane }))
		end
	end
	local agents_sec: { Node } = { section_head(t(locale, "Agents"), tostring(#frame.agents)), el("div", "td-live-cards", cards) }

	local file_count = 0
	for _, repo in ipairs(frame.repos) do file_count += #repo.files end
	local files_sec: { Node } = { section_head(t(locale, "Living Files"), if file_count > 0 then tostring(file_count) else nil) }
	for _, repo in ipairs(frame.repos) do
		table.insert(files_sec, txt("td-live-repo td-live-ellipsis", repo.title, { title = repo.title }))
		local list_kids: { Node } = {}
		for _, f in ipairs(repo.files) do table.insert(list_kids, file_row(f)) end
		if repo.hidden > 0 then table.insert(list_kids, txt("td-live-empty", string.format(t(locale, "… %d more"), repo.hidden))) end
		table.insert(files_sec, el("div", "td-live-filelist", list_kids))
	end
	if #frame.repos == 0 then table.insert(files_sec, txt("td-live-empty", t(locale, "No recent files"))) end

	local feed_sec: { Node } = { section_head(t(locale, "Activity"), if #frame.feed > 0 then string.format(t(locale, "last %d"), #frame.feed) else nil) }
	for _, tool in ipairs(frame.feed) do
		local name = if tool.name == "tool" then t(locale, "Tool") else tool.name
		local label = if tool.target ~= "" then tool.target else name
		table.insert(feed_sec, el("div", "td-live-feed", {
			hue(tool.hue), chip(name, tool.kind),
			txt("td-live-feed-target td-live-ellipsis", label, { title = name .. " · " .. label }),
			txt("td-live-muted", if tool.running then t(locale, "running") else duration(tool.ms, locale)),
		}))
	end
	if #frame.feed == 0 then table.insert(feed_sec, txt("td-live-empty", t(locale, "No recent tool calls"))) end

	local sections = {
		el("section", "td-live-section", agents_sec),
		el("section", "td-live-section", files_sec),
		el("section", "td-live-section", feed_sec),
	}
	local bottom = not frame.floating and frame.direction == "down"
	local content = if bottom then { stage(frame), el("div", "td-live-columns", sections) }
		else { stage(frame), sections[1], sections[2], sections[3] }
	local body: Node = { k = "col", p = { role = "tern-delegate.live" }, c = {
		el("div", if frame.compact then "td-live-root td-live-compact" else "td-live-root", content,
			{ actions = { click = "refocus" }, attrs = { ["data-layout"] = if bottom then "bottom" else "right" } }),
	} }
	local dock: Node = { k = "col", c = { el("div", "td-live-dock", {
		button(nil, "clear_reads", t(locale, "Clear reads"), { txt(nil, t(locale, "Clear reads")) }, nil),
		button(nil, "popouts", t(locale, "Toggle subagent popouts"), { txt(nil, if frame.popouts then t(locale, "Popouts: On") else t(locale, "Popouts: Off")) },
			{ ["aria-pressed"] = tostring(frame.popouts) }),
		button("td-live-limit", "limit", t(locale, "Cycle subagent pane limit"), { txt(nil, if frame.limit == 0 then "∞" else tostring(frame.limit)) }, nil),
		el("span", "td-live-health", nil, { title = frame.health, attrs = { ["data-lite"] = tostring(frame.lite), ["aria-label"] = frame.health } }),
	}) } }
	return body, dock
end

return { render = render }
