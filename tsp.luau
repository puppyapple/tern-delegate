--!strict
-- Portions adapted from tern-wingman.
--[[
MIT License

Copyright (c) 2026 ninthcj

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
]]


-- Length in UTF-16 code units, the unit of TSP `edit` offsets: 4-byte UTF-8 scalars are surrogate pairs.
local function utf16_len(s: string): number
	local units = 0
	for i = 1, #s do
		local b = string.byte(s, i)
		if b < 0x80 or b >= 0xC0 then
			units += if b >= 0xF0 then 2 else 1
		end
	end
	return units
end

local function clip_utf8_bytes(s: string, max_bytes: number): string
	if #s <= max_bytes then
		return s
	end
	local cut = max_bytes
	-- Walk back past any UTF-8 continuation bytes (0x80..0xBF) so we never split a multi-byte character.
	while cut > 0 do
		local b = string.byte(s, cut + 1)
		if b == nil or b < 0x80 or b >= 0xC0 then
			break
		end
		cut -= 1
	end
	return string.sub(s, 1, cut)
end

local INTERACTIVE_ROLES = {
	["omp.ask.card"] = true,
	["omp.editor.ask.approval"] = true,
	["omp.overlay.approval"] = true,
	["omp.overlay.hook-input"] = true,
	["omp.overlay.hook-select"] = true,
}

local SURFACE_MAX_DEPTH = 64

local function walk_nodes(node: any, depth: number, visit: (any) -> boolean): boolean
	if type(node) ~= "table" or depth > SURFACE_MAX_DEPTH then
		return false
	end
	if visit(node) then
		return true
	end
	local children = node.c
	if type(children) == "table" then
		for _, child in ipairs(children) do
			if type(child) == "table" and walk_nodes(child, depth + 1, visit) then
				return true
			end
		end
	end
	return false
end

local function spans_to_text(v: any): string
	if type(v) == "string" then
		return v
	elseif type(v) == "table" then
		if type(v.t) == "string" then
			return v.t
		end
		local buf: { string } = {}
		for _, item in ipairs(v) do
			if type(item) == "string" then
				table.insert(buf, item)
			elseif type(item) == "table" and type(item.t) == "string" then
				table.insert(buf, item.t)
			end
		end
		return table.concat(buf, "")
	end
	return ""
end

local REGION_NAMES = { layer = true, main = true, dock = true }
local TAIL_HYDRATE_COUNT = 8

local function node_matches(n: any, id: string): boolean
	return type(n) == "table" and n.id ~= nil and tostring(n.id) == id
end

local function surface_table(cx: WindowCx, pane_id: number, opts: any): any
	local ok, r = pcall(function()
		return cx.session:surface(pane_id, opts)
	end)
	if ok and type(r) == "table" then
		return r
	end
	return nil
end

-- Native rooted reads return a node; some callers provide a wrapped surface tree.
local function read_root_node(cx: WindowCx, pane_id: number, id: string, opts: { depth: number?, nodes: number? }): any
	local r = surface_table(cx, pane_id, { as = "table", root = id, depth = opts.depth, nodes = opts.nodes })
	if r == nil then
		return nil
	end
	if node_matches(r, id) then
		return r
	end
	if REGION_NAMES[id] and type(r[id]) == "table" then
		return r[id]
	end
	local hit: any = nil
	local function visit(n: any): boolean
		if node_matches(n, id) then
			hit = n
			return true
		end
		return false
	end
	for _, key in ipairs({ "layer", "main", "dock" }) do
		if walk_nodes(r[key], 0, visit) then
			return hit
		end
	end
	return nil
end

local COMPOSER_NODE_READ = { depth = 0, nodes = 1 }

local function read_composer_nodes(cx: WindowCx, pane_id: number, prefix: string): (any, any)
	return read_root_node(cx, pane_id, prefix .. ".context", COMPOSER_NODE_READ),
		read_root_node(cx, pane_id, prefix .. ".bar/model/effort", COMPOSER_NODE_READ)
end

local function last_composer_editor(node: any, depth: number): string?
	if type(node) ~= "table" then
		return nil
	end
	if depth > 0 and type(node.c) == "table" then
		for i = #node.c, 1, -1 do
			local id = last_composer_editor(node.c[i], depth - 1)
			if id ~= nil then
				return id
			end
		end
	end
	if type(node.p) == "table" and node.p.role == "omp.editor" and type(node.id) == "string" and node.id ~= "" then
		return node.id
	end
	return nil
end

local function read_composer_telemetry(cx: WindowCx, pane_id: number): (string?, string?, string?)
	local meter, control = read_composer_nodes(cx, pane_id, "j")
	if meter == nil and control == nil then
		local dock = read_root_node(cx, pane_id, "dock", { depth = 2, nodes = 64 })
		local id = last_composer_editor(dock, 2)
		if id ~= nil and id ~= "j" then
			meter, control = read_composer_nodes(cx, pane_id, id)
		end
	end

	local context: string? = nil
	if meter ~= nil then
		local p = meter.p
		if type(p) == "table" and (meter.k == "meter" or p.role == "omp.composer.context") then
			local label = if type(p.label) == "string" then string.match(p.label, "^%s*(%d+%%)%s*$") else nil
			if label ~= nil then
				context = label
			elseif type(p.value) == "number" and p.value >= 0 and p.value < math.huge then
				context = string.format("%d%%", math.floor(p.value * 100 + 0.5))
			end
		end
	end

	if control ~= nil then
		local p = control.p
		if control.k == "effort" or (type(p) == "table" and p.role == "omp.composer.model.effort") then
			local level = if type(p) == "table" and type(p.level) == "string" then string.match(p.level, "^%s*(.-)%s*$") else nil
			return context, if level == "" then nil else level, tostring(control.id)
		end
	end
	return context, nil, nil
end

local function expand_child(cx: WindowCx, pane_id: number, child: any): any
	if type(child) == "table" and child.id ~= nil then
		return read_root_node(cx, pane_id, tostring(child.id), { nodes = 1500 }) or child
	end
	return child
end

-- Scoped native reads; one full-surface fallback only when every region read failed.
local function read_regions(cx: WindowCx, pane_id: number): any
	local layer = read_root_node(cx, pane_id, "layer", { nodes = 1500 })
	local main = read_root_node(cx, pane_id, "main", { depth = 2, nodes = 5000 })
	local dock = read_root_node(cx, pane_id, "dock", { nodes = 1500 })
	if layer == nil and main == nil and dock == nil then
		local full = surface_table(cx, pane_id, { as = "table", nodes = 5000 })
		if full == nil then
			return nil
		end
		layer, main, dock = full.layer, full.main, full.dock
	end
	return { layer = layer, main = main, dock = dock }
end

local function has_children(n: any): boolean
	return type(n) == "table" and type(n.c) == "table" and #n.c > 0
end

local function find_interactive(node: any): (any, boolean)
	local hit: any = nil
	local truncated = false
	walk_nodes(node, 0, function(n: any): boolean
		truncated = truncated or n.more ~= nil
		local p = n.p
		if type(p) == "table" and INTERACTIVE_ROLES[p.role] and n.id ~= nil then
			hit = n
			return true
		end
		return false
	end)
	return hit, truncated
end

local function find_interactive_in_main(cx: WindowCx, pane_id: number, main: any): any
	local c = if type(main) == "table" then main.c else nil
	if type(c) ~= "table" then
		return nil
	end
	for i = #c, math.max(1, #c - 31), -1 do
		local child = c[i]
		local hit, truncated = find_interactive(child)
		if hit == nil and truncated and i > #c - TAIL_HYDRATE_COUNT then
			hit = find_interactive(expand_child(cx, pane_id, child))
		end
		if hit ~= nil then
			return hit
		end
	end
	return nil
end

local function resolve_interactive_surface(cx: WindowCx, pane_id: number): (any, string?, string?)
	local regions = read_regions(cx, pane_id)
	if regions == nil then
		return nil, nil, nil
	end
	local found = find_interactive(regions.layer)
		or find_interactive(regions.dock)
		or find_interactive_in_main(cx, pane_id, regions.main)
	if found ~= nil then
		local id = tostring(found.id)
		return read_root_node(cx, pane_id, id, { nodes = 2000 }) or found, id, found.p.role
	end
	local layer = regions.layer
	if has_children(layer) then
		local role = if type(layer.p) == "table" and type(layer.p.role) == "string" then layer.p.role else "layer"
		local id = if layer.id ~= nil then tostring(layer.id) else "layer"
		return layer, id, role
	end
	return nil, nil, nil
end

type CardOption = { label: string, detail: string?, selected: boolean, id: string? }
type CardQuestion = {
	number: number,
	field: number,
	prompt: string,
	options: { CardOption },
	option_count: number?,
	other: boolean,
	folded: boolean,
	multi: boolean,
	list_id: string?,
	input_id: string?,
	fold_text: string?,
}
type CardActions = { submit: string?, cancel: string?, approve: string?, deny: string? }
type InteractiveCard = {
	kind: string,
	root_id: string,
	role: string,
	intro: { string },
	title: string,
	details: { string },
	questions: { CardQuestion },
	actions: CardActions,
	input_id: string?,
	text: string,
}

local APPROVAL_ROLES = { ["omp.editor.ask.approval"] = true, ["omp.overlay.approval"] = true }
local APPROVAL_DETAIL_LINES = 12
local APPROVAL_DETAIL_BYTES = 300

local function trim(s: string): string
	return string.match(s, "^%s*(.-)%s*$") or s
end

local function props(n: any): any
	if type(n) == "table" and type(n.p) == "table" then
		return n.p
	end
	return {}
end

local function kind_of(n: any): string
	return if type(n) == "table" and type(n.k) == "string" then n.k else ""
end

local function id_of(n: any): string?
	return if type(n) == "table" and n.id ~= nil then tostring(n.id) else nil
end

-- Last path component of a node id: `40.body/g0/q0/f0/o1` -> `o1`, `40.actions/submit` -> `submit`.
local function seg_of(n: any): string
	local id = id_of(n)
	if id == nil then
		return ""
	end
	return string.match(id, "[^/%.]+$") or id
end

local function click_of(n: any): string?
	local actions = props(n).actions
	if type(actions) == "table" and type(actions.click) == "string" then
		return actions.click
	end
	return nil
end

local function is_button(n: any): boolean
	return kind_of(n) == "button" or click_of(n) ~= nil
end

local function first_text(p: any, fields: { string }): string
	for _, field in ipairs(fields) do
		local s = trim(spans_to_text(p[field]))
		if s ~= "" then
			return s
		end
	end
	return ""
end

local function find_first(node: any, pred: (any) -> boolean): any
	local hit: any = nil
	walk_nodes(node, 0, function(n: any): boolean
		if pred(n) then
			hit = n
			return true
		end
		return false
	end)
	return hit
end

local function click_in(n: any, clicks: { string }): boolean
	local click = click_of(n)
	return click ~= nil and table.find(clicks, click) ~= nil
end

-- Button whose click action is one of `clicks`; native cards also name them `<root>.actions/<click>`.
local function find_action_node(node: any, clicks: { string }): any
	return find_first(node, function(n: any): boolean
		return click_in(n, clicks)
	end) or find_first(node, function(n: any): boolean
		local id = id_of(n)
		return id ~= nil and string.find(id, ".actions/", 1, true) ~= nil and table.find(clicks, seg_of(n)) ~= nil
	end)
end

-- Topmost question groups (`g0`, `g1`, ...) below `root`.
local function find_groups(node: any, root: any, depth: number, out: { any })
	if type(node) ~= "table" or depth > SURFACE_MAX_DEPTH then
		return
	end
	if node ~= root and string.match(seg_of(node), "^g%d+$") ~= nil then
		table.insert(out, node)
		return
	end
	for _, child in ipairs(if type(node.c) == "table" then node.c else {}) do
		find_groups(child, root, depth + 1, out)
	end
end

local function find_group(node: any, field: number): any
	local groups: { any } = {}
	find_groups(node, node, 0, groups)
	for _, g in ipairs(groups) do
		if seg_of(g) == "g" .. field then
			return g
		end
	end
	return nil
end

local function is_list(n: any): boolean
	return kind_of(n) == "list" or string.match(seg_of(n), "^f%d+$") ~= nil
end

-- The option list of question `field`: the `.../f<field>` node, else the question group's list, else the card's only list.
local function find_question_list(node: any, field: number): any
	local by_id = find_first(node, function(n: any): boolean
		return seg_of(n) == "f" .. field and is_list(n)
	end)
	if by_id ~= nil then
		return by_id
	end
	local group = find_group(node, field)
	if group ~= nil then
		return find_first(group, is_list)
	end
	local lists: { any } = {}
	walk_nodes(node, 0, function(n: any): boolean
		if kind_of(n) == "list" then
			table.insert(lists, n)
		end
		return false
	end)
	return if #lists == 1 then lists[1] else nil
end

local function is_text_input(n: any): boolean
	local kind = kind_of(n)
	return kind == "input" or kind == "editor"
end

local function find_input_node(node: any, field: number?): any
	local scope = node
	if field ~= nil then
		scope = find_group(node, field) or node
	end
	return find_first(scope, is_text_input)
end

-- Human text below `node`. Buttons and lists are chrome unless `chrome` (an option row read for its label).
local function collect_text_lines(node: any, out: { string }, skip: { [any]: boolean }?, chrome: boolean, depth: number)
	if type(node) ~= "table" or depth > SURFACE_MAX_DEPTH or #out >= 80 or (skip ~= nil and skip[node]) then
		return
	end
	local kind = kind_of(node)
	if kind == "spacer" or (not chrome and (kind == "list" or is_button(node))) then
		return
	end
	local own = first_text(props(node), if chrome then { "text", "spans", "label", "title" } else { "text", "spans" })
	if own ~= "" then
		table.insert(out, own)
	end
	for _, child in ipairs(if type(node.c) == "table" then node.c else {}) do
		collect_text_lines(child, out, skip, chrome, depth + 1)
	end
end

local function text_lines(node: any, skip: { [any]: boolean }?): { string }
	local out: { string } = {}
	collect_text_lines(node, out, skip, false, 0)
	return out
end

local function is_selected(n: any, picked: { [string]: boolean }): boolean
	local p = props(n)
	local key = if type(p.key) == "string" then p.key else seg_of(n)
	return p.on == true or p.checked == true or p.selected == true or p.icon == "check" or p.tone == "accent" or picked[key] == true
end

local function selected_keys(p: any): { [string]: boolean }
	local keys: { [string]: boolean } = {}
	for _, field in ipairs({ "selected", "value" }) do
		local v = p[field]
		if type(v) == "string" then
			keys[v] = true
		elseif type(v) == "table" then
			for _, item in ipairs(v) do
				if type(item) == "string" then
					keys[item] = true
				end
			end
		end
	end
	return keys
end

local function option_of(n: any, picked: { [string]: boolean }): CardOption?
	local p = props(n)
	local label = first_text(p, { "label", "text", "spans", "title" })
	local detail = first_text(p, { "detail", "description", "desc", "hint" })
	if label == "" then
		local lines: { string } = {}
		collect_text_lines(n, lines, nil, true, 0)
		label = lines[1] or ""
		if detail == "" then
			detail = lines[2] or ""
		end
	end
	if label == "" then
		return nil
	end
	return {
		label = label,
		detail = if detail ~= "" then detail else nil,
		selected = is_selected(n, picked),
		id = id_of(n),
	}
end

local function is_other_item(n: any): boolean
	return seg_of(n) == "other" or props(n).key == "other"
end

local function is_option_item(n: any): boolean
	return string.match(seg_of(n), "^o%d+$") ~= nil or is_other_item(n)
end

-- Topmost option rows below `container`: native `o<N>` / `other` rows, else any direct child.
local function option_rows(container: any): { any }
	local rows: { any } = {}
	local function gather(n: any, depth: number)
		if type(n) ~= "table" or depth > SURFACE_MAX_DEPTH then
			return
		end
		if n ~= container and is_option_item(n) then
			table.insert(rows, n)
			return
		end
		for _, child in ipairs(if type(n.c) == "table" then n.c else {}) do
			gather(child, depth + 1)
		end
	end
	gather(container, 0)
	if #rows == 0 and kind_of(container) == "list" and type(container.c) == "table" then
		for _, child in ipairs(container.c) do
			if type(child) == "table" and kind_of(child) ~= "spacer" then
				table.insert(rows, child)
			end
		end
	end
	return rows
end

local PICK_CLICKS = { "pick", "select", "choose" }

local function question_prompt(group: any, skip: { [any]: boolean }): string
	local declared = first_text(props(group), { "prompt", "question" })
	if declared ~= "" then
		return declared
	end
	-- Native groups carry the prompt as their `l1` line.
	local line = find_first(group, function(n: any): boolean
		return n ~= group and seg_of(n) == "l1" and kind_of(n) ~= "list"
	end)
	if line ~= nil then
		local lines = text_lines(line, skip)
		if #lines > 0 then
			return table.concat(lines, " ")
		end
	end
	return table.concat(text_lines(group, skip), " ")
end

local function parse_question(group: any, number: number, default_field: number): CardQuestion
	local list = find_first(group, is_list)
	local fold = find_first(group, function(n: any): boolean
		return props(n).role == "omp.ask.fold"
	end)
	local container = list or fold
	local skip: { [any]: boolean } = {}
	if container ~= nil then
		skip[container] = true
	end
	if fold ~= nil then
		skip[fold] = true
	end
	local prompt = question_prompt(group, skip)

	local options: { CardOption } = {}
	local other = false
	local unmounted = false
	local multi = false
	if container ~= nil then
		local cp = props(container)
		local picked = selected_keys(cp)
		multi = cp.multi == true or cp.multiple == true or cp.mode == "multi" or cp.mode == "multiple"
		unmounted = container.more ~= nil
		for _, row in ipairs(option_rows(container)) do
			if row.more ~= nil then
				unmounted = true
			end
			if is_other_item(row) then
				other = true
			else
				local option = option_of(row, picked)
				if option ~= nil then
					table.insert(options, option)
					multi = multi or props(row).checked ~= nil or props(row).role == "omp.ask.check"
				end
			end
		end
	else
		walk_nodes(group, 0, function(n: any): boolean
			if click_in(n, PICK_CLICKS) then
				local option = option_of(n, {})
				if option ~= nil then
					table.insert(options, option)
				end
			end
			return false
		end)
	end

	local fold_text: string? = nil
	if fold ~= nil and #options == 0 then
		local lines = text_lines(fold, nil)
		if prompt == "" and #lines > 0 then
			prompt = table.remove(lines, 1) or ""
		end
		local rest: { string } = {}
		for _, line in ipairs(lines) do
			if line ~= prompt then
				table.insert(rest, line)
			end
		end
		if #rest > 0 then
			fold_text = table.concat(rest, " ")
		end
	end
	local field = default_field
	if list ~= nil then
		local n = string.match(seg_of(list), "^f(%d+)$")
		if n ~= nil then
			field = tonumber(n) or default_field
		end
	end
	return {
		number = number,
		field = field,
		prompt = prompt,
		options = options,
		option_count = if #options > 0 and not unmounted then #options else nil,
		other = other or (fold ~= nil and #options == 0),
		folded = fold ~= nil,
		multi = multi,
		list_id = id_of(list),
		input_id = id_of(find_first(group, is_text_input)),
		fold_text = fold_text,
	}
end

local function parse_intro(node: any, skip: { [any]: boolean }): { string }
	local intro: { string } = {}
	local function gather(n: any, depth: number)
		if type(n) ~= "table" or depth > SURFACE_MAX_DEPTH or skip[n] then
			return
		end
		local id = id_of(n)
		if seg_of(n) == "intro" or (id ~= nil and string.find(id, "/intro/", 1, true) ~= nil) then
			for _, line in ipairs(text_lines(n, skip)) do
				table.insert(intro, line)
			end
			return
		end
		for _, child in ipairs(if type(n.c) == "table" then n.c else {}) do
			gather(child, depth + 1)
		end
	end
	gather(node, 0)
	return intro
end

-- Compact text of an overlay nobody modelled: only nodes that say something or can be acted on.
local function compact_lines(node: any, out: { string }, depth: number)
	if type(node) ~= "table" or depth > SURFACE_MAX_DEPTH or #out >= 40 or kind_of(node) == "spacer" then
		return
	end
	local p = props(node)
	if is_button(node) then
		local label = first_text(p, { "label", "text", "spans", "title" })
		if label ~= "" then
			table.insert(out, "[" .. label .. "]")
		end
		return
	end
	if kind_of(node) == "list" then
		local picked = selected_keys(p)
		for _, row in ipairs(option_rows(node)) do
			local option = option_of(row, picked)
			if option ~= nil then
				table.insert(out, "- " .. option.label .. (if option.selected then " (selected)" else ""))
			end
		end
		return
	end
	local own = first_text(p, { "text", "spans", "label", "title" })
	if own ~= "" then
		table.insert(out, own)
	end
	for _, child in ipairs(if type(node.c) == "table" then node.c else {}) do
		compact_lines(child, out, depth + 1)
	end
end

-- Overlay footers like "enter approve · esc deny" are key legends, not decision content.
local function looks_like_key_hint(line: string): boolean
	return string.find(line, "·", 1, true) ~= nil and (string.find(line, "approve", 1, true) ~= nil or string.find(line, "deny", 1, true) ~= nil)
end

local function parse_approval(node: any, card: InteractiveCard)
	local title_node = find_first(node, function(n: any): boolean
		return props(n).role == "omp.approval.title" or seg_of(n) == "title"
	end)
	local details_node = find_first(node, function(n: any): boolean
		return props(n).role == "omp.approval.details" or seg_of(n) == "details"
	end)
	local title = if title_node ~= nil then table.concat(text_lines(title_node, nil), " ") else ""
	local skip: { [any]: boolean } = {}
	if title_node ~= nil then
		skip[title_node] = true
	end
	local lines = text_lines(details_node or node, skip)
	if title == "" then
		title = first_text(props(node), { "title", "text", "spans" })
		if title == "" and details_node == nil then
			title = table.remove(lines, 1) or ""
		end
	end
	for _, line in ipairs(lines) do
		if line ~= title and not looks_like_key_hint(line) then
			table.insert(card.details, line)
		end
	end
	card.title = title
end

local function parse_interactive_card(node: any, root_id: string?, role: string?): InteractiveCard
	local role_name = role or ""
	local card: InteractiveCard = {
		kind = "unknown",
		root_id = root_id or "",
		role = role_name,
		intro = {},
		title = "",
		details = {},
		questions = {},
		actions = {},
		input_id = nil,
		text = "",
	}
	if type(node) ~= "table" then
		return card
	end
	local function action_id(clicks: { string }): string?
		return id_of(find_action_node(node, clicks))
	end
	card.actions = {
		submit = action_id({ "submit" }),
		cancel = action_id({ "cancel" }),
		approve = action_id({ "approve", "grant" }),
		deny = action_id({ "deny" }),
	}
	if role_name == "omp.ask.card" then
		local groups: { any } = {}
		find_groups(node, node, 0, groups)
		local skip: { [any]: boolean } = {}
		for _, g in ipairs(groups) do
			skip[g] = true
		end
		card.intro = parse_intro(node, skip)
		if #groups == 0 then
			table.insert(card.questions, parse_question(node, 1, 0))
		else
			for i, g in ipairs(groups) do
				local field = tonumber(string.match(seg_of(g), "^g(%d+)$")) or (i - 1)
				table.insert(card.questions, parse_question(g, i, field))
			end
		end
		card.kind = "ask"
	elseif role_name == "omp.overlay.hook-select" then
		table.insert(card.questions, parse_question(node, 1, 0))
		card.kind = "select"
	elseif role_name == "omp.overlay.hook-input" then
		card.title = table.concat(text_lines(node, nil), " ")
		card.input_id = id_of(find_first(node, is_text_input))
		card.kind = "input"
	elseif APPROVAL_ROLES[role_name] then
		parse_approval(node, card)
		card.kind = "approval"
	end
	local first = card.questions[1]
	local meaningful = if card.kind == "ask" or card.kind == "select"
		then first ~= nil and (first.prompt ~= "" or #first.options > 0 or first.folded)
		elseif card.kind == "input" or card.kind == "approval" then card.title ~= "" or #card.details > 0
		else false
	if not meaningful then
		card.kind = "unknown"
		local lines: { string } = {}
		compact_lines(node, lines, 0)
		card.text = table.concat(lines, "\n")
	end
	return card
end

local function format_question(q: CardQuestion, label: string, out: { string }, multi_question: boolean)
	table.insert(out, label .. ": " .. q.prompt .. (if q.multi then " [multi-select]" else ""))
	for i, option in ipairs(q.options) do
		table.insert(out, string.format(
			"  %d. %s%s%s",
			i,
			option.label,
			if option.detail ~= nil then " — " .. option.detail else "",
			if option.selected then " (selected)" else ""
		))
	end
	if #q.options == 0 and q.folded then
		table.insert(out, "  (options collapsed; answer by number" .. (if q.fold_text ~= nil then "; " .. q.fold_text else "") .. ")")
	end
	if q.other then
		table.insert(out, if multi_question
			then string.format('  (or --question %d --other "<text>")', q.number)
			else '  (or --other "<text>")')
	end
end

local function format_card_summary(card: InteractiveCard): string
	local out: { string } = {}
	if card.kind == "ask" then
		for _, line in ipairs(card.intro) do
			table.insert(out, line)
		end
		local multi_question = #card.questions > 1
		for _, q in ipairs(card.questions) do
			format_question(q, if multi_question then "Q" .. q.number else "Q", out, multi_question)
		end
	elseif card.kind == "approval" then
		table.insert(out, "Approval needed" .. (if card.title ~= "" then ": " .. card.title else ""))
		for i, line in ipairs(card.details) do
			if i > APPROVAL_DETAIL_LINES then
				table.insert(out, string.format("  … (%d more lines)", #card.details - APPROVAL_DETAIL_LINES))
				break
			end
			table.insert(out, "  " .. clip_utf8_bytes(line, APPROVAL_DETAIL_BYTES))
		end
	elseif card.kind == "input" then
		table.insert(out, "Input requested: " .. card.title)
	else
		if card.text ~= "" then
			table.insert(out, card.text)
		end
	end
	return table.concat(out, "\n")
end

local function node_text(node: any): string
	local lines: { string } = {}
	walk_nodes(node, 0, function(n: any): boolean
		local p = n.p
		if type(p) == "table" then
			for _, field in ipairs({ "text", "spans", "label", "detail", "value" }) do
				local s = spans_to_text(p[field])
				if s ~= "" then
					table.insert(lines, s)
				end
			end
		end
		return #lines >= 60
	end)
	return table.concat(lines, "\n")
end

local function inspect_fault_surface(cx: WindowCx, pane_id: number): (boolean, string?, string?, any)
	local dock = read_root_node(cx, pane_id, "dock", { nodes = 384 })
	local layer = read_root_node(cx, pane_id, "layer", { nodes = 192 })
	local main = read_root_node(cx, pane_id, "main", { depth = 2, nodes = 5000 })
	if dock == nil and main == nil then
		local full = surface_table(cx, pane_id, { as = "table", nodes = 5000 })
		if full == nil then
			return false, nil, nil
		end
		dock, main, layer = full.dock, full.main, full.layer
	end
	local has_retry_hint = false
	local banner_text: string? = nil
	local abort_text: string? = nil
	local error_text: string? = nil
	local has_retry_error = false
	local retry_button: any = nil
	local function scan_chrome(n: any): boolean
		local p = props(n)
		local text = first_text(p, { "text", "spans", "label" }):lower()
		if p.role == "omp.hint.retry" or text:find("f5 to retry", 1, true) then
			has_retry_hint = true
		elseif p.role == "omp.errorBanner" then
			banner_text = node_text(n)
		end
		if click_of(n) == "retry" and id_of(n) then retry_button = n end
		return false
	end
	walk_nodes(layer, 0, scan_chrome)
	walk_nodes(dock, 0, scan_chrome)
	local main_c = if type(main) == "table" then main.c else nil
	local tail = if type(main_c) == "table" then expand_child(cx, pane_id, main_c[#main_c]) else nil
	walk_nodes(tail, 0, function(n: any): boolean
		local role = type(n.p) == "table" and n.p.role or nil
		if role == "omp.error" then
			has_retry_error = true
			error_text = node_text(n)
			retry_button = find_action_node(n, { "retry" }) or retry_button
			return true
		elseif role == "omp.assistant.abort" then
			abort_text = node_text(n)
		end
		return false
	end)
	-- Strictly require a genuine takeover-needed state (`F5 to retry` in dock or `omp.error` Retry card at tail).
	-- Plain user `Esc` aborts (`omp.assistant.abort` without `omp.hint.retry`) and non-blocking warnings are ignored.
	if not has_retry_hint and not has_retry_error then
		return false, nil, nil
	end
	local parts: { string } = {}
	if error_text and error_text ~= "" then
		table.insert(parts, error_text)
	end
	if abort_text and abort_text ~= "" then
		table.insert(parts, abort_text)
	end
	if banner_text and banner_text ~= "" then
		table.insert(parts, banner_text)
	end
	local summary = table.concat(parts, "\n")
	if summary == "" then
		summary = "(omp stopped and is waiting on `F5 to retry`)"
	end
	local key = "fault:" .. tostring(tail and tail.id or "dock") .. ":" .. clip_utf8_bytes(summary, 120)
	return true, key, summary, retry_button
end

export type AnswerRequest = { [string]: any }
export type AnswerResult = { ok: boolean, pane: number, error: string?, results: any }

local function positive_integer(value: any): number?
	return if type(value) == "number" and value >= 1 and value < math.huge and value % 1 == 0 then value else nil
end

local function deliver_event(cx: WindowCx, tp: number, ev: any): string?
	if type(ev) ~= "table" or type(ev.ev) ~= "string" or ev.ev == "" then
		return "invalid event: expected an object with a non-empty 'ev' string"
	end
	local id = if type(ev.id) == "string" then ev.id else nil
	if id ~= nil and read_root_node(cx, tp, id, { depth = 0, nodes = 1 }) == nil then
		local _, active_root, role = resolve_interactive_surface(cx, tp)
		local hint = if active_root then string.format("active interactive root is %q, role %s", active_root, role or "unknown")
			else "no active interactive card"
		return string.format("surface node %q not found on pane %d (%s)", id, tp, hint)
	end
	-- Tern forwards the event verbatim. Native OMP dispatches it only to the named surface.
	local tree = surface_table(cx, tp, { as = "table", depth = 0, nodes = 1 })
	local surface = tree and tree.surface
	if type(surface) == "table" and type(surface.id) == "string" and surface.id ~= "" then
		ev = table.clone(ev)
		ev.sf = surface.id
	end
	local ok_e, err = pcall(function(): any
		cx.session:event(tp, ev)
		return nil
	end)
	if not ok_e then
		return tostring(err)
	end
	return nil
end

type AnswerRun = {
	cx: WindowCx,
	tp: number,
	active: (WindowCx) -> boolean,
	respond: (AnswerResult) -> (),
	root: string,
	role: string,
	results: { { index: number, ok: boolean, error: string? } },
}

local ANSWER_FREE_TEXT_SETTLE_MS = 60

local function conclude_answer(run: AnswerRun, failure: string?)
	run.respond({
		ok = failure == nil,
		pane = run.tp,
		error = failure,
		results = tern.json.array(run.results),
	})
end

-- Sends one event of the answer; a failure concludes the request and returns false.
local function answer_send(run: AnswerRun, ev: any): boolean
	local failure = if run.active(run.cx) then deliver_event(run.cx, run.tp, ev)
		else "worker is no longer waiting on this turn"
	table.insert(run.results, { index = #run.results + 1, ok = failure == nil, error = failure })
	if failure ~= nil then
		conclude_answer(run, failure)
		return false
	end
	return true
end

local function action_of(button: any, names: { string }): string
	local p = button.p
	if type(p) == "table" and type(p.actions) == "table" and type(p.actions.click) == "string" then
		return p.actions.click
	end
	local id = tostring(button.id)
	for _, name in names do
		local suffix = ".actions/" .. name
		if string.sub(id, -#suffix) == suffix then
			return name
		end
	end
	return names[1]
end

local function submit_target(node: any, root: string): string
	local button = find_action_node(node, { "submit" })
	if button ~= nil and button.id ~= nil then
		return tostring(button.id)
	end
	return root .. ".actions/submit"
end

local function reread_card(run: AnswerRun): any
	return read_root_node(run.cx, run.tp, run.root, { nodes = 2000 })
end

local function after_settle(run: AnswerRun, step: () -> ())
	tern.timer(ANSWER_FREE_TEXT_SETTLE_MS, function(later_cx: WindowCx?)
		if not later_cx or not run.active(later_cx) then
			conclude_answer(run, string.format("pane %d changed before the answer finished", run.tp))
			return
		end
		run.cx = later_cx
		step()
	end)
end

-- Free text: open the question, choose `other`, then edit and submit once Tern has mounted each step. A mounted
-- node is used at once; a missing one is awaited a single settle interval.
local function answer_other(run: AnswerRun, field: number, text: string)
	local text_len = utf16_len(text)
	local function edit_and_submit(node: any): boolean
		local input = find_input_node(node, field)
		if input == nil or input.id == nil then
			return false
		end
		local p = input.p
		local current_text = if type(p) == "table" then p.text or p.value else nil
		local current = if type(current_text) == "string" then utf16_len(current_text) else 0
		local edit = { ev = "edit", id = tostring(input.id), from = 0, to = current, text = text, cursor = text_len, len = current }
		if not answer_send(run, edit) then
			return true
		end
		local submit_id = submit_target(node, run.root)
		if answer_send(run, { ev = "action", id = submit_id, act = "submit" }) then
			conclude_answer(run, nil)
		end
		return true
	end
	local function input_stage(node: any, settled: boolean)
		if node ~= nil and edit_and_submit(node) then
			return
		elseif not settled then
			after_settle(run, function()
				input_stage(reread_card(run), true)
			end)
		else
			conclude_answer(run, string.format("question %d did not open a free-text Other input", field + 1))
		end
	end
	local function select_stage(node: any, settled: boolean)
		local list = if node ~= nil then find_question_list(node, field) else nil
		if list ~= nil and list.id ~= nil then
			if answer_send(run, { ev = "select", id = tostring(list.id), item = "other" }) then
				input_stage(reread_card(run), false)
			end
		elseif node ~= nil and find_input_node(node, field) ~= nil then
			input_stage(node, false)
		elseif not settled then
			after_settle(run, function()
				select_stage(reread_card(run), true)
			end)
		else
			conclude_answer(run, string.format("question %d has no free-text Other option", field + 1))
		end
	end
	local node = reread_card(run)
	local direct = node ~= nil and find_question_list(node, field) == nil and find_input_node(node, field) ~= nil
	if not direct and not answer_send(run, { ev = "action", id = run.root, act = string.format("open:%d", field) }) then
		return
	end
	select_stage(if direct then node else reread_card(run), false)
end

local APPROVAL_DECISION_ACTS: { [string]: { string } } = {
	approve = { "approve", "grant" },
	deny = { "deny", "cancel" },
	cancel = { "cancel", "deny" },
}

local function answer(cx: WindowCx, tp: number, req: AnswerRequest, active: (WindowCx) -> boolean, respond: (AnswerResult) -> ())
	local function reject(message: string)
		respond({ ok = false, pane = tp, error = message, results = tern.json.array() })
	end
	if not active(cx) then
		reject("worker is not waiting for input")
		return
	end
	local decision: string? = nil
	for _, name in { "approve", "deny", "cancel" } do
		if req[name] == true then
			if decision ~= nil then
				reject("choose only one of --approve, --deny and --cancel")
				return
			end
			decision = name
		end
	end
	local choices: { number } = {}
	if type(req.choices) == "table" then
		if #req.choices > 32 then
			reject("give at most 32 choices")
			return
		end
		for _, value in ipairs(req.choices) do
			local choice = positive_integer(value)
			if choice == nil then
				reject("answer choices must be positive integers (1-based option numbers)")
				return
			end
			table.insert(choices, choice)
		end
	elseif req.choices ~= nil then
		reject("answer choices must be a list of option numbers")
		return
	end
	local other: string? = nil
	if req.other ~= nil then
		if type(req.other) ~= "string" or #req.other > 16384 or not string.find(req.other, "%S") then
			reject("--other needs 1 to 16384 bytes of non-blank text")
			return
		end
		other = req.other
	end
	local question: number? = nil
	if req.question ~= nil then
		question = positive_integer(req.question)
		if question == nil then
			reject("--question must be a positive integer (1-based)")
			return
		end
	end
	if decision ~= nil and (#choices > 0 or other ~= nil or question ~= nil) then
		reject(string.format("--%s cannot be combined with choices, --other or --question", decision))
		return
	elseif decision == nil and #choices == 0 and other == nil then
		reject("nothing to answer: give option numbers, --other TEXT, --approve, --deny or --cancel")
		return
	end

	local node, root_id, role = resolve_interactive_surface(cx, tp)
	if node == nil or root_id == nil then
		reject(string.format("no active interactive prompt on pane %d", tp))
		return
	end
	local card = parse_interactive_card(node, root_id, role or "unknown")
	local questions = card.questions
	if req.card_root ~= nil and req.card_root ~= root_id then
		reject("the active prompt changed")
		return
	end
	if card.kind == "unknown" or card.kind == "select" then
		reject("open the Worker tab to answer this card")
		return
	end
	local run: AnswerRun = {
		cx = cx, tp = tp, active = active, respond = respond,
		root = root_id, role = role or "unknown", results = {},
	}

	if decision == nil and other == nil and card.kind == "approval" then
		if #choices ~= 1 or (choices[1] ~= 1 and choices[1] ~= 2) then
			reject("an approval prompt takes exactly one choice: 1 (approve) or 2 (deny)")
			return
		end
		decision = if choices[1] == 1 then "approve" else "deny"
	end
	if decision ~= nil then
		if card.kind ~= "approval" and decision ~= "cancel" then
			reject("the active prompt is not an approval")
			return
		end
		local names = APPROVAL_DECISION_ACTS[decision]
		local button = find_action_node(node, names)
		if button == nil or button.id == nil then
			reject(string.format("the active prompt on pane %d has no %s action", tp, decision))
			return
		end
		if answer_send(run, { ev = "action", id = tostring(button.id), act = action_of(button, names) }) then
			conclude_answer(run, nil)
		end
		return
	end

	if other and card.kind ~= "ask" and card.kind ~= "input" then
		reject("this prompt has no free-text answer")
		return
	end
	local other_field = (question or 1) - 1
	if other ~= nil and card.kind == "ask" and question == nil and #questions > 1 then
		reject("use --question N to choose the question for --other")
		return
	end
	if other ~= nil and #questions > 0 and other_field >= #questions then
		reject(string.format("question %d out of range (1..%d)", other_field + 1, #questions))
		return
	end
	if other and card.kind == "ask" then
		local q = questions[other_field + 1]
		if not q or not q.other then
			reject(string.format("question %d has no free-text Other option", other_field + 1))
			return
		end
	end
	local events: { any } = {}
	if #choices > 0 then
		if card.kind ~= "ask" then
			reject(string.format("option numbers are unavailable for %s; use the Worker tab", run.role))
			return
		end
		for index, choice in ipairs(choices) do
			local field = index - 1
			if other then
				if field >= other_field then field += 1 end
			elseif question then
				field = question - 1
			elseif #questions == 1 and questions[1].multi then
				field = 0
			end
			local q = questions[field + 1]
			if #questions > 0 and q == nil then
				reject(string.format("question %d out of range (1..%d)", field + 1, #questions))
				return
			end
			local count = if q ~= nil then q.option_count else nil
			if count ~= nil and choice > count then
				reject(string.format("choice %d out of range for question %d (1..%d); nothing was sent", choice, field + 1, count))
				return
			end
			table.insert(events, { ev = "action", id = root_id, act = string.format("pick:%d:%d", if q then q.field else field, choice - 1) })
		end
	end
	for _, ev in events do
		if not answer_send(run, ev) then
			return
		end
	end
	if other ~= nil then
		local q = questions[other_field + 1]
		answer_other(run, if q then q.field else other_field, other)
		return
	end
	local submit_id = submit_target(node, root_id)
	if answer_send(run, { ev = "action", id = submit_id, act = "submit" }) then
		conclude_answer(run, nil)
	end
end

local function retry(cx: WindowCx, pane: number): (boolean, string?)
	local found, _, _, button = inspect_fault_surface(cx, pane)
	local id = if found then id_of(button) else nil
	if not id then return false, nil end
	local err = deliver_event(cx, pane, { ev = "action", id = id, act = action_of(button, { "retry" }) })
	return err == nil, err
end

local function waiting_summary(cx: WindowCx, pane: number): string?
	local node, id, role = resolve_interactive_surface(cx, pane)
	if not node or not id then return nil end
	local card = parse_interactive_card(node, id, role)
	local summary = format_card_summary(card)
	return if summary ~= "" then clip_utf8_bytes(summary, 3500) else nil
end

return {
	spans_to_text = spans_to_text,
	clip_utf8_bytes = clip_utf8_bytes,
	utf16_len = utf16_len,
	read_composer_telemetry = read_composer_telemetry,
	waiting_summary = waiting_summary,
	interactive_card = function(cx: WindowCx, pane: number): InteractiveCard?
		local node, id, role = resolve_interactive_surface(cx, pane)
		return if node and id then parse_interactive_card(node, id, role) else nil
	end,
	inspect_fault_surface = inspect_fault_surface,
	retry = retry,
	answer = answer,
}
