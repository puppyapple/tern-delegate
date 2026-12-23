--!strict
local direct_prompt = require("./direct_prompt")
local text_input = require("./text_input")

local runtime = require("./runtime")
local t = require("./i18n").text

local FAVORITES_KEY = "favorites-v1"
local NOTE_ID = "main.shell.deck.c4.body.note"
local FAV_ID = "main.shell.favbar.fav_name"
local M = {}

type Field = text_input.Field
type Result = { [string]: any }
type ContextMode = "brief" | "handoff" | "direct"
type Favorite = {
	id: string,
	name: string,
	role: string,
	preset: string?,
	model: string?,
	effort: string,
	context_mode: ContextMode,
	via_main: boolean,
	notify_parent: boolean,
	readonly: boolean,
	no_subagents: boolean,
	goal: boolean,
}
type Choices = {
	family: string,
	caps: Result,
	models: { string },
	presets: { Result },
	default_model: string?,
	default_preset: string?,
}
type PickerState = {
	locale: string,
	runtime_dir: string?,
	choices: { [string]: Choices },
	nonce: string,
	ready: boolean,
	parent_state: string,
	cwd: string,
	work_allowed: boolean,
	catalog: Result,
	files: { string },
	warm_workers: { Result },
	target: string,
	is_warm: boolean,
	worker_pane: number?,
	warm_state: string,
	warm_goal: boolean?,
	on_busy: "queue" | "interrupt",
	role: string,
	family: string,
	scope: string,
	preset: string?,
	model: string?,
	effort: string,
	context_mode: ContextMode,
	notify_parent: boolean,
	readonly: boolean,
	no_subagents: boolean,
	goal: boolean,
	work_confirmed: boolean,
	active_fav_id: string?,
	note_field: Field,
	fav_field: Field,
	mention_idx: number,
	mention_dismissed_at: number?,
	naming_fav: boolean,
	renaming_fav_id: string?,
	focused_field: string,
	status_msg: string?,
	modal_file: boolean,
	loading: boolean,
	user_picked_ctx: boolean,
	done: boolean,
	stopped: boolean,
}

local function normalize_context_mode(raw_mode: any, raw_via_main: any): ContextMode
	if raw_mode == "brief" or raw_mode == "handoff" or raw_mode == "direct" then
		return raw_mode
	end
	if raw_via_main == false then
		return "direct"
	end
	return "brief"
end

local function active_mention(field: Field): (number?, number?, string?)
	if field.anchor ~= field.cursor then return nil, nil, nil end
	local cur, byte_cur = text_input.snap(field.text, field.cursor, false)
	local prefix = field.text:sub(1, byte_cur - 1)
	local before, query = prefix:match("^(.*)@([^%s@]*)$")
	if not before or not query then
		return nil, nil, nil
	end
	if before ~= "" then
		local last_byte = before:sub(-1)
		if last_byte:match("[%w_%-%.]") then
			return nil, nil, nil
		end
	end
	return text_input.length(before), cur, query
end

local function is_subseq(hay: string, needle: string): boolean
	local pos = 1
	for i = 1, #needle do
		local ch = needle:sub(i, i)
		local found = hay:find(ch, pos, true)
		if not found then
			return false
		end
		pos = found + 1
	end
	return true
end

local function match_files(files: { string }, query: string, limit: number): { string }
	local out: { string } = {}
	if #files == 0 then
		return out
	end
	local q = query:lower()
	if q == "" then
		for i = 1, math.min(#files, limit) do
			table.insert(out, files[i])
		end
		return out
	end
	local scored: { { path: string, score: number } } = {}
	for _, path in ipairs(files) do
		local lp = path:lower()
		local base = lp:match("([^/]+)$") or lp
		local score = 0
		if base:sub(1, #q) == q then
			score = 100
		elseif base:find(q, 1, true) then
			score = 80
		elseif lp:find(q, 1, true) then
			score = 60
		elseif is_subseq(lp, q) then
			score = 40
		end
		if score > 0 then
			table.insert(scored, { path = path, score = score })
		end
	end
	table.sort(scored, function(a, b)
		if a.score ~= b.score then
			return a.score > b.score
		end
		if #a.path ~= #b.path then
			return #a.path < #b.path
		end
		return a.path < b.path
	end)
	for i = 1, math.min(#scored, limit) do
		table.insert(out, scored[i].path)
	end
	return out
end

local function get_mention_state(s: PickerState): (boolean, number?, string?, { string })
	if s.naming_fav and s.focused_field == "fav" then
		return false, nil, nil, {}
	end
	local at_unit, _, query = active_mention(s.note_field)
	if not at_unit or not query then
		return false, nil, nil, {}
	end
	if s.mention_dismissed_at == at_unit then
		return false, nil, nil, {}
	end
	local matches = match_files(s.files, query, 5)
	if #matches == 0 then
		s.mention_idx = 1
	elseif s.mention_idx < 1 or s.mention_idx > #matches then
		s.mention_idx = 1
	end
	return true, at_unit, query, matches
end

local function insert_mention(s: PickerState, path: string): boolean
	local at_unit, cur_unit = active_mention(s.note_field)
	if not at_unit or not cur_unit then
		return false
	end
	local _, caret = text_input.snap(s.note_field.text, cur_unit, false)
	local suffix = s.note_field.text:sub(caret):match("^[^%s@]*") or ""
	local ending = cur_unit + text_input.length(suffix)
	local encoded = if path:find('[%s@"\\]') then tern.json.encode(path) else path
	local ok = text_input.replace(s.note_field, at_unit, ending, "@" .. encoded .. " ", nil, true)
	if ok then
		s.mention_idx = 1
		s.mention_dismissed_at = nil
		s.status_msg = nil
	end
	return ok
end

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

local function short_model_label(route: string): string
	local clean = route:match("^([^:]+)") or route
	local tail = clean:match("([^/]+)$")
	return tail or clean
end

local function find_role_def(catalog: Result, role_id: string): Result?
	if type(catalog.roles) == "table" then
		for _, r in ipairs(catalog.roles :: { Result }) do
			if r.id == role_id then
				return r
			end
		end
	end
	return nil
end

local function nonempty(value: any): string?
	return if type(value) == "string" and value ~= "" then value else nil
end

local function choices_for(catalog: Result, role: Result): Choices
	local family = tostring(role.driver or role.family or "")
	local caps: Result = role.capabilities or {}
	local source: Result = {}
	local presets: { Result } = {}
	if family == "omp" and caps.preset ~= false then
		local groups = catalog.omp_presets or {}
		local bucket = if catalog.guards_enabled == true then groups[role.scope] or groups.all else groups.all
		for _, row in ipairs(bucket or {}) do
			local entry = if type(row) == "string" then { id = row } else row
			if type(entry) == "table" and nonempty(entry.id) then table.insert(presets, entry) end
		end
	elseif caps.models == true then
		if family == "codex" then
			source = catalog.codex_models or {}
		elseif family == "pi" then
			source = (catalog.pi_models or {})[role.pi_profile] or {}
		elseif family == "acp" then
			source = (catalog.acp_models or {})[role.id] or {}
		end
	end

	local models: { string } = {}
	local available: { [string]: boolean } = {}
	for _, id in ipairs(source.models or {}) do
		if nonempty(id) then available[id] = true end
	end
	local function append(ids: { string }?)
		if not ids then return end
		for _, id in ipairs(ids) do
			if available[id] then
				table.insert(models, id)
				available[id] = false
			end
		end
	end
	if family == "codex" and nonempty(role.default_model) then
		available[role.default_model] = true
		append({ role.default_model })
	end
	append(role.pinned_models)
	append(source.pinned)
	append(source.models)

	local default_model = nonempty(role.default_model) or nonempty(source.default)
	local default_preset = nonempty(role.omp_preset)
	return {
		family = family,
		caps = caps,
		models = models,
		presets = presets,
		default_model = if default_model and table.find(models, default_model) then default_model else nil,
		default_preset = if family == "omp" and caps.preset ~= false then default_preset else nil,
	}
end

local function supports(s: PickerState, key: string): boolean
	if key == "goal" and s.is_warm and not s.warm_goal then return false end
	local c = s.choices[s.role]
	return c ~= nil and c.caps[key] == true
end

local function efforts_for(catalog: Result, c: Choices, model: string?): { string }
	if c.caps.effort ~= true then return {} end
	local list = catalog.efforts
	if c.family == "codex" then
		local cm = catalog.codex_models or {}
		local specific = model and (cm.supported_efforts or {})[model]
		list = specific or catalog.codex_efforts or cm.efforts or list
	end
	local out = { "default" }
	for _, effort in ipairs(list or {}) do
		if effort ~= "default" then table.insert(out, effort) end
	end
	return out
end

local function has_preset(c: Choices, id: string): boolean
	for _, row in ipairs(c.presets) do
		if row.id == id then return true end
	end
	return id == c.default_preset
end

local function valid_favorite(s: PickerState, fav: Favorite): boolean
	local c = s.choices[fav.role]
	if not c then return false end
	if fav.model and not table.find(c.models, fav.model) then return false end
	if fav.preset and not has_preset(c, fav.preset) then return false end
	if fav.effort ~= "default" and not table.find(efforts_for(s.catalog, c, fav.model or c.default_model), fav.effort) then
		return false
	end
	return (not fav.goal or c.caps.goal == true)
		and (not fav.readonly or c.caps.readonly == true)
		and (not fav.no_subagents or c.caps.no_subagents == true)
end

local function load_favorites(): ({ Favorite }, boolean)
	local out: { Favorite } = {}
	local ok, raw = pcall(tern.kv.get, FAVORITES_KEY)
	if not ok then return out, false end
	if raw == nil then return out, true end
	if type(raw) ~= "table" then return out, false end
	local entries = 0
	for index in pairs(raw) do
		if type(index) ~= "number" or index < 1 or index % 1 ~= 0 then return out, false end
		entries += 1
	end
	if entries ~= #raw then return out, false end
	local valid = true
	local seen: { [string]: boolean } = {}
	for _, row in ipairs(raw :: { any }) do
		if type(row) == "table" and type(row.id) == "string" and type(row.name) == "string" and type(row.role) == "string"
			and utf8.len(row.name) and not seen[row.id] then
			seen[row.id] = true
			local cm: ContextMode = normalize_context_mode(row.context_mode, row.via_main)
			table.insert(out, {
				id = row.id,
				name = row.name,
				role = row.role,
				preset = nonempty(row.preset),
				model = nonempty(row.model),
				effort = if type(row.effort) == "string" and row.effort ~= "" then row.effort else "default",
				context_mode = cm :: ContextMode,
				via_main = cm ~= "direct",
				notify_parent = row.notify_parent ~= false,
				readonly = row.readonly == true,
				no_subagents = row.no_subagents == true,
				goal = row.goal == true,
			})
		else
			valid = false
		end
	end
	return out, valid
end

local function save_favorites(s: PickerState, cx: BlockCx, list: { Favorite }): boolean
	local ok, err = pcall(function() tern.kv.set(FAVORITES_KEY, tern.json.array(list)) end)
	if ok then return true end
	tern.log.warn("tern-delegate picker favorites:", err)
	s.status_msg = t(s.locale, "Could not save favorites. Previous entries kept.")
	cx:render()
	return false
end

local function favorites_for_write(s: PickerState, cx: BlockCx): { Favorite }?
	local list, valid = load_favorites()
	if valid then return list end
	s.status_msg = t(s.locale, "Could not read favorites. Previous entries kept.")
	cx:render()
	return nil
end

local function capture_favorite(s: PickerState, id: string, name: string): Favorite
	return {
		id = id, name = name, role = s.role,
		preset = if s.family == "omp" then s.preset else nil,
		model = s.model,
		effort = s.effort, context_mode = s.context_mode, via_main = s.context_mode ~= "direct",
		notify_parent = s.notify_parent,
		readonly = s.readonly, no_subagents = s.no_subagents,
		goal = s.goal and supports(s, "goal"),
	}
end

local function find_favorite(list: { Favorite }, id: string?): Favorite?
	if not id then
		return nil
	end
	for _, fav in ipairs(list) do
		if fav.id == id then
			return fav
		end
	end
	return nil
end

local function favorite_matches(s: PickerState, fav: Favorite): boolean
	if s.is_warm or s.role ~= fav.role then
		return false
	end
	local c = s.choices[fav.role]
	if not c or s.preset ~= (fav.preset or c.default_preset) or s.model ~= (fav.model or c.default_model) then
		return false
	end
	return s.effort == fav.effort
		and s.context_mode == fav.context_mode
		and s.notify_parent == fav.notify_parent
		and s.readonly == fav.readonly
		and s.no_subagents == fav.no_subagents
		and s.goal == fav.goal
end

local function active_fav_dirty(s: PickerState, favorites: { Favorite }): (Favorite?, boolean)
	if s.is_warm or not s.active_fav_id then
		return nil, false
	end
	local fav = find_favorite(favorites, s.active_fav_id)
	if not fav then
		return nil, false
	end
	return fav, not favorite_matches(s, fav)
end

local function select_preset(s: PickerState, preset: string?)
	s.preset = preset
	local def = find_role_def(s.catalog, s.role)
	s.scope = if def then tostring(def.scope or "") else ""
	local presets = s.catalog.omp_presets
	if type(presets) == "table" and type(presets.work) == "table" then
		for _, row in ipairs(presets.work) do
			if row == preset or (type(row) == "table" and row.id == preset) then
				s.scope = "work"
				break
			end
		end
	end
	s.work_confirmed = false
end

local function needs_work_confirmation(s: PickerState): boolean
	return s.catalog.guards_enabled == true and s.scope == "work" and not s.work_allowed
end

local function can_launch(s: PickerState): boolean
	if not s.ready or s.done then return false end
	if needs_work_confirmation(s) and not s.work_confirmed then
		return false
	end
	if s.context_mode ~= "direct" and s.parent_state == "none" then
		return false
	end
	if s.context_mode == "direct" and not s.note_field.text:match("%S") then
		return false
	end
	return true
end

local function select_role(s: PickerState, role_id: string)
	local def = find_role_def(s.catalog, role_id)
	if not def then
		return
	end
	local was_warm = s.is_warm
	s.is_warm = false
	s.worker_pane = nil
	s.warm_state = "idle"
	s.on_busy = "queue"
	s.target = role_id
	s.role = role_id
	local c = s.choices[role_id]
	s.family = c.family
	s.scope = tostring(def.scope or "")
	s.preset = c.default_preset
	if s.family == "omp" then select_preset(s, s.preset) end
	s.model = c.default_model
	s.effort = "default"
	if s.parent_state == "none" then
		s.context_mode = "direct"
	elseif was_warm then
		s.context_mode = "brief"
	end
	s.work_confirmed = false
	s.status_msg = nil
	if not supports(s, "readonly") then s.readonly = false end
	if not supports(s, "no_subagents") then
		s.no_subagents = false
	end
	if not supports(s, "goal") then
		s.goal = false
	end
end

local function select_warm(s: PickerState, name: string)
	for _, w in ipairs(s.warm_workers) do
		if w.name == name then
			s.is_warm = true
			s.worker_pane = if type(w.pane) == "number" then w.pane else nil
			s.warm_state = tostring(w.state or "idle")
			s.warm_goal = w.goal_capable == true
			s.on_busy = "queue"
			s.active_fav_id = nil
			s.target = tostring(w.name)
			s.role = tostring(w.role)
			s.family = s.choices[s.role].family
			local role = find_role_def(s.catalog, s.role)
			s.scope = if (role and role.scope == "work") then "work" else tostring(w.scope or "")
			s.preset = if type(w.preset_override) == "string" then w.preset_override else nil
			s.model = if type(w.model_override) == "string" then w.model_override else nil
			s.effort = if type(w.effort_override) == "string" and w.effort_override ~= "" then w.effort_override else "default"
			-- Warm workers already retain their own conversation history; default to direct follow-up.
			s.context_mode = "direct"
			s.readonly = w.readonly == true
			s.no_subagents = w.no_subagents == true
			s.goal = false
			s.work_confirmed = false
			s.naming_fav = false
			s.renaming_fav_id = nil
			s.status_msg = nil
			return
		end
	end
end

local function apply_favorite(s: PickerState, fav: Favorite): boolean
	if not valid_favorite(s, fav) then
		return false
	end
	select_role(s, fav.role)
	if s.family == "omp" and fav.preset then
		select_preset(s, fav.preset)
	elseif fav.model then
		s.model = fav.model
	end
	s.effort = fav.effort
	s.context_mode = if s.parent_state == "none" then "direct" else fav.context_mode
	s.notify_parent = fav.notify_parent and s.parent_state ~= "none"
	s.readonly = fav.readonly
	s.no_subagents = fav.no_subagents
	s.goal = fav.goal and supports(s, "goal")
	s.work_confirmed = false
	s.active_fav_id = fav.id
	s.status_msg = nil
	return true
end

local function focus_input(cx: BlockCx, key_id: string)
	pcall(function()
		cx:frame({ { "focus", key_id } })
	end)
end

local function start_rename_favorite(s: PickerState, fav: Favorite, cx: BlockCx)
	s.naming_fav = true
	s.renaming_fav_id = fav.id
	local len = text_input.length(fav.name)
	s.fav_field = { text = fav.name, cursor = len, anchor = 0 }
	s.focused_field = "fav"
	s.status_msg = nil
	cx:render()
	focus_input(cx, FAV_ID)
end

local function update_active_favorite(s: PickerState, cx: BlockCx): boolean
	if not s.active_fav_id or s.is_warm then
		return false
	end
	local list = favorites_for_write(s, cx)
	if not list then return false end
	for i, existing in ipairs(list) do
		if existing.id == s.active_fav_id then
			list[i] = capture_favorite(s, existing.id, existing.name)
			if not save_favorites(s, cx, list) then return false end
			s.status_msg = t(s.locale, "★ Updated · ") .. existing.name
			cx:render()
			focus_input(cx, NOTE_ID)
			return true
		end
	end
	return false
end

local function commit_favorite(s: PickerState, cx: BlockCx): boolean
	if not s.naming_fav or (s.is_warm and not s.renaming_fav_id) then return false end
	local cleaned = clean_title(s.fav_field.text)
	if not cleaned then
		s.status_msg = t(s.locale, "Enter a favorite name")
		cx:render()
		focus_input(cx, FAV_ID)
		return false
	end
	local list = favorites_for_write(s, cx)
	if not list then return false end
	for _, existing in ipairs(list) do
		if existing.name == cleaned and existing.id ~= s.renaming_fav_id then
			s.status_msg = t(s.locale, "That name is already in use")
			cx:render()
			focus_input(cx, FAV_ID)
			return false
		end
	end
	if s.renaming_fav_id then
		local existing = find_favorite(list, s.renaming_fav_id)
		if existing then
			existing.name = cleaned
			if not save_favorites(s, cx, list) then return false end
			s.status_msg = t(s.locale, "★ Renamed to ") .. cleaned
		else
			s.status_msg = t(s.locale, "This favorite no longer exists")
		end
	else
		local id = tern.sha256(s.nonce .. ":" .. cleaned .. ":" .. tostring(tern.now()) .. ":" .. tostring(math.random())):sub(1, 24)
		table.insert(list, capture_favorite(s, id, cleaned))
		if not save_favorites(s, cx, list) then return false end
		s.active_fav_id = id
		s.status_msg = t(s.locale, "★ Saved · ") .. cleaned
	end
	s.naming_fav = false
	s.renaming_fav_id = nil
	s.fav_field = { text = "", cursor = 0, anchor = 0 }
	s.focused_field = "note"
	cx:render()
	focus_input(cx, NOTE_ID)
	return true
end

local function modal_file_paths(s: PickerState): (string, string)
	assert(runtime.valid_token(s.nonce))
	local base = assert(s.runtime_dir) .. "/modal/" .. s.nonce
	return base .. ".ctx.json", base .. ".res.json"
end

local function finish(s: PickerState, cx: BlockCx, payload: Result)
	if s.done then return end
	if not runtime.valid_token(s.nonce) then
		s.done = true
		cx:exit(0)
		return
	end
	local cancel = payload.action == "cancel"
	local suffix = if cancel then "modal-cancel/" else "modal-done/"
	if not cancel then
		local ok, err = pcall(function()
			if s.modal_file then
				local _, res_path = modal_file_paths(s)
				tern.fs.write(res_path, tern.json.encode(payload))
			else
				tern.kv.set("modal-result:" .. s.nonce, payload)
			end
		end)
		if not ok then
			tern.log.warn("tern-delegate picker result:", err)
			s.status_msg = t(s.locale, "Could not save the request. Your draft is still here.")
			cx:render()
			return
		end
	end
	s.done = true
	pcall(function()
		cx:open("tern-tern-delegate://" .. suffix .. s.nonce)
	end)
	if cancel then
		cx:exit(0)
	else
		s.status_msg = t(s.locale, "Sending…")
		cx:render()
		tern.timer(1500, function()
			if s.stopped then return end
			local still_waiting: boolean
			if s.modal_file then
				local ctx_path = modal_file_paths(s)
				local ok, exists = pcall(tern.fs.exists, ctx_path)
				still_waiting = (not ok) or exists == true
			else
				local ok, ctx = pcall(tern.kv.get, "modal-ctx:" .. s.nonce)
				still_waiting = (not ok) or ctx ~= nil
			end
			if still_waiting then
				s.done = false
				s.status_msg = t(s.locale, "Waiting for the window. You can retry.")
				cx:render()
			end
		end)
	end
end

local function trigger_launch(s: PickerState, cx: BlockCx)
	if not s.ready then return end
	if needs_work_confirmation(s) and not s.work_confirmed then
		s.status_msg = t(s.locale, "Confirm this is a work task (--scope work)")
		cx:render()
		return
	end
	if s.context_mode ~= "direct" and s.parent_state == "none" then return end
	if s.context_mode == "direct" and not s.note_field.text:match("%S") then
		s.status_msg = t(s.locale, "Enter a task to send directly")
		cx:render()
		focus_input(cx, NOTE_ID)
		return
	end
	if s.context_mode == "direct" then
		local _, _, _, err = direct_prompt.parse(s.note_field.text, s.family, s.goal,
			nil, supports(s, "goal"), s.locale)
		if err then
			s.status_msg = err
			cx:render()
			return
		end
	end
	finish(s, cx, {
		action = "launch",
		target = s.target,
		is_warm = s.is_warm,
		worker_pane = s.worker_pane,
		on_busy = if s.is_warm then s.on_busy else nil,
		role = s.role,
		family = s.family,
		scope = s.scope,
		preset = s.preset,
		model = s.model,
		effort = s.effort,
		context_mode = s.context_mode,
		via_main = s.context_mode ~= "direct",
		notify_parent = s.notify_parent and s.parent_state ~= "none",
		readonly = s.readonly,
		no_subagents = s.no_subagents,
		goal = s.goal and supports(s, "goal"),
		work_confirmed = s.work_confirmed,
		note = s.note_field.text,
	})
end

local function read_modal_context(s: PickerState, try_file: boolean): (Result?, boolean)
	if try_file then
		local ctx_path = modal_file_paths(s)
		local read_ok, raw = pcall(tern.fs.read, ctx_path, 1024 * 1024)
		if read_ok and type(raw) == "string" and raw ~= "" then
			local decoded, data = pcall(tern.json.decode, raw)
			if decoded and type(data) == "table" then
				return data, true
			end
		end
	end
	local ok, data = pcall(tern.kv.get, "modal-ctx:" .. s.nonce)
	return (if ok and type(data) == "table" then data else nil), false
end

local function apply_modal_context(s: PickerState, data: Result, use_file: boolean, opened_from_window: boolean)
	s.loading = false
	s.modal_file = use_file
	local catalog: Result = if type(data.catalog) == "table" then data.catalog else {}
	s.locale = if (catalog.locale or data.locale or s.locale) == "zh" then "zh" else "en"
	if type(data.error) == "string" then
		s.status_msg = data.error
		return
	end
	if type(catalog.roles) ~= "table" or #catalog.roles == 0 then
		s.status_msg = t(s.locale, "Picker unavailable. Close it and try again.")
		return
	end
	s.catalog = catalog
	for _, role in ipairs(catalog.roles :: { Result }) do
		s.choices[role.id] = choices_for(catalog, role)
	end
	s.ready = true
	s.status_msg = nil
	s.cwd = tostring(data.cwd or catalog.cwd or s.cwd)
	s.work_allowed = data.work_allowed == true or catalog.work_allowed == true
	s.parent_state = if type(data.parent_state) == "string" and data.parent_state ~= "" then data.parent_state else "none"
	s.notify_parent = s.parent_state ~= "none"
	if s.parent_state ~= "none" and (opened_from_window or (not s.user_picked_ctx and not s.note_field.text:match("%S"))) then
		s.context_mode = "brief"
	end
	if type(catalog.files) == "table" then
		for _, f in ipairs(catalog.files :: { any }) do
			if type(f) == "string" and f ~= "" then
				table.insert(s.files, f)
			end
		end
	end
	if type(data.warm_workers) == "table" then
		for _, w in ipairs(data.warm_workers :: { Result }) do
			local c = s.choices[w.role]
			if c and type(w.name) == "string" and (not w.family or w.family == c.family) then
				table.insert(s.warm_workers, w)
			end
		end
	end
	local first_worker = s.warm_workers[1]
	if opened_from_window and first_worker and type(first_worker.name) == "string" then
		select_warm(s, first_worker.name)
	else
		select_role(s, tostring(catalog.roles[1].id))
	end
end

function M.init(cx: BlockCx, args: { string }): PickerState
	local opened_from_window = args[1] ~= nil
	local nonce = if opened_from_window then args[1] else tern.sha256(
		tostring(cx.pane) .. ":" .. tostring(tern.now()) .. ":" .. tostring(math.random())
	):sub(1, 32)
	local s: PickerState = {
		nonce = nonce,
		locale = if args[3] == "zh" then "zh" else "en",
		choices = {},
		ready = false,
		parent_state = "none",
		cwd = cx.cwd or "",
		work_allowed = false,
		catalog = {},
		files = {},
		warm_workers = {},
		target = "",
		is_warm = false,
		warm_state = "idle",
		on_busy = "queue",
		role = "",
		family = "",
		scope = "",
		effort = "default",
		context_mode = "direct",
		notify_parent = false,
		readonly = false,
		no_subagents = false,
		goal = false,
		work_confirmed = false,
		note_field = { text = "", cursor = 0, anchor = 0 },
		fav_field = { text = "", cursor = 0, anchor = 0 },
		mention_idx = 1,
		naming_fav = false,
		focused_field = "note",
		modal_file = false,
		loading = true,
		user_picked_ctx = false,
		done = false,
		stopped = false,
	}
	if not runtime.valid_token(nonce) then
		s.loading = false
		s.status_msg = t(s.locale, "Invalid picker token")
		return s
	end

	local function start(dir: string)
		if s.stopped or s.done then return end
		s.runtime_dir = dir
		if opened_from_window then
			local data, use_file = read_modal_context(s, args[2] == "file")
			apply_modal_context(s, data or {}, use_file, true)
			cx:render()
			return
		end
		local attach_uri = "tern-tern-delegate://modal-attach/" .. nonce .. "/" .. tostring(cx.pane)
		local deadline = tern.now() + 20000
		local function poll()
			if s.done or s.stopped then return end
			local data, use_file = read_modal_context(s, true)
			if data then
				apply_modal_context(s, data, use_file, false)
			elseif tern.now() >= deadline then
				s.loading = false
				s.status_msg = t(s.locale, "Could not connect to the window. Reopen the picker.")
			else
				tern.timer(150, poll)
				return
			end
			cx:render()
		end
		tern.timer(40, function()
			if s.done or s.stopped then return end
			local ok = pcall(function() cx:open(attach_uri) end)
			if ok then
				poll()
			else
				s.loading = false
				s.status_msg = t(s.locale, "Could not connect to the window. Reopen the picker.")
				cx:render()
			end
		end)
	end

	local cached = runtime.dir("local")
	if cached then
		start(cached)
	else
		runtime.bootstrap("local", function(info, _fresh_cx)
			start(info.runtime_dir)
		end, function(message, _fresh_cx)
			if s.stopped or s.done then return end
			s.loading = false
			s.status_msg = t(s.locale, "Failed to initialize picker · ") .. tostring(message)
			cx:render()
		end)
	end

	tern.timer(40, function()
		if not s.done and not s.stopped then
			focus_input(cx, NOTE_ID)
		end
	end)
	return s
end

function M.title(s: PickerState): string
	local folder = s.cwd:match("([^/]+)$") or s.cwd
	return t(s.locale, "Delegate · ") .. short_text(folder, 40)
end

local function col_header(bar_cls: string, title: string, meta: string?): Node
	return tern.ui.el("div", { class = "td-col-bar " .. bar_cls }, {
		tern.ui.el("span", { class = "td-col-bar-t", text = title }),
		if meta and meta ~= "" then tern.ui.el("span", { class = "td-col-bar-m", text = short_text(meta, 24) }) else tern.ui.el("span", { text = "" }),
	})
end

function M.view(s: PickerState, cx: BlockCx): BlockView
	local catalog = s.catalog
	local choice = s.choices[s.role]
	local guarded = catalog.guards_enabled == true
	local favorites: { Favorite } = {}
	local stored = load_favorites()
	for _, fav in ipairs(stored) do
		if valid_favorite(s, fav) then table.insert(favorites, fav) end
	end
	local active_fav, is_dirty = active_fav_dirty(s, favorites)
	local cols = if cx and type(cx.cols) == "number" and cx.cols > 0 then cx.cols else 120
	local rows = if cx and type(cx.rows) == "number" and cx.rows > 0 then cx.rows else 32
	local is_narrow = cols < 56
	local is_compact = (not is_narrow) and cols < 108
	local is_short = rows < 24
	local layout_cls = (if is_narrow then " td-narrow" elseif is_compact then " td-compact" else "")
		.. (if is_short then " td-short" else "")

	-- ==================== TOP FAVORITES BAR ====================
	local fav_row_nodes: { Node } = {
		tern.ui.el("span", { class = "td-m-tag td-m-tag-fav", text = t(s.locale, "★ Favorites") }),
	}
	if #favorites > 0 then
		for _, fav in ipairs(favorites) do
			local selected = (s.active_fav_id == fav.id) and not s.is_warm
			local modified = selected and is_dirty
			local sub_label = fav.preset or (if fav.model then short_model_label(fav.model) else fav.role)
			if fav.effort ~= "default" then
				sub_label ..= ":" .. fav.effort
			end
			local chip_cls = "td-fav-chip"
				.. (if selected then " td-on" else "")
				.. (if modified then " td-dirty" else "")
			table.insert(fav_row_nodes, tern.ui.el("div", { class = chip_cls }, {
				tern.ui.el("div", {
					class = "td-fav-main",
					title = (if selected then t(s.locale, "Click again to deselect and keep these settings") else t(s.locale, "Apply this favorite"))
						.. " · " .. fav.name .. " (" .. fav.role .. " · " .. sub_label .. ")",
					actions = { click = "m_fav_apply=" .. fav.id },
				}, {
					tern.ui.el("span", { text = fav.name .. (if modified then " ●" else "") }),
					tern.ui.el("span", { class = "td-pill-sub", text = short_text(sub_label, 18) }),
				}),
				tern.ui.el("span", {
					class = "td-fav-edit",
					text = "✎",
					title = t(s.locale, "Rename ") .. fav.name,
					actions = { click = "m_fav_rename=" .. fav.id },
				}),
				tern.ui.el("span", {
					class = "td-fav-del",
					text = "×",
					title = t(s.locale, "Delete ") .. fav.name,
					actions = { click = "m_fav_del=" .. fav.id },
				}),
			}))
		end
	else
		table.insert(fav_row_nodes, tern.ui.el("span", {
			class = "td-fav-hint",
			text = t(s.locale, "Choose settings below and click ★ Favorites to save them."),
		}))
	end

	local fav_bar_children: { Node } = {
		tern.ui.el("div", { class = "td-fav-strip" }, fav_row_nodes),
	}
	if s.naming_fav then
		local rename_target = find_favorite(favorites, s.renaming_fav_id)
		local prompt_lbl = if rename_target
			then (t(s.locale, "Rename ") .. rename_target.name)
			else t(s.locale, "★ New favorite")
		table.insert(fav_bar_children, tern.ui.el("div", { class = "td-fav-edit-head" }, {
			tern.ui.el("span", { class = "td-sublbl td-sublbl-fav", text = prompt_lbl }),
			tern.ui.el("div", { class = "td-m-acts" }, {
				tern.ui.button(t(s.locale, "Cancel"), { actions = { click = "m_fav_cancel" }, size = "sm", variant = "quiet" }),
				tern.ui.button(t(s.locale, "Save"), { actions = { click = "m_fav_confirm" }, size = "sm", variant = "primary" }),
			}),
		}))
		table.insert(fav_bar_children, tern.ui.node("input", {
			key = "fav_name",
			text = s.fav_field.text,
			cursor = s.fav_field.cursor,
			anchor = s.fav_field.anchor,
			placeholder = if rename_target then t(s.locale, "New name · Enter to save · Esc to cancel") else t(s.locale, "Favorite name · Enter to save"),
			aria = t(s.locale, "Favorite name"),
		}))
	end
	local fav_bar = tern.ui.el("div", { key = "favbar", class = "td-fav-bar" }, fav_bar_children)

	-- ==================== COLUMN 1: Engine & Warm Slots ====================
	local col1_items: { Node } = {}
	if #s.warm_workers > 0 then
		table.insert(col1_items, tern.ui.el("div", { class = "td-sublbl td-sublbl-warm", text = t(s.locale, "⚡ Existing workers") }))
		local warm_list: { Node } = {}
		for _, snap in ipairs(s.warm_workers) do
			local wname = tostring(snap.name)
			local on = s.is_warm and s.target == wname
			local dot = if snap.state == "waiting_input" then "td-dot-warn" elseif snap.state == "working" then "td-dot-work" else "td-dot-ok"
			local model_label = short_model_label(tostring(snap.model or snap.role))
			if type(snap.queue_len) == "number" and snap.queue_len > 0 then
				model_label ..= t(s.locale, " · Queued ") .. snap.queue_len
			end
			local disp = if type(snap.title) == "string" and snap.title ~= "" then short_text(snap.title, 16) else wname
			table.insert(warm_list, tern.ui.el("div", {
				class = "td-item" .. (if on then " td-on" else "") .. (if guarded and snap.scope == "work" then " td-work" else ""),
				title = t(s.locale, "Continue worker · ") .. wname .. " · " .. tostring(snap.model or snap.role),
				actions = { click = "m_warm=" .. wname },
			}, {
				tern.ui.el("span", { class = "td-item-l" }, {
					tern.ui.el("span", { class = dot, text = "●" }),
					tern.ui.el("span", { text = disp }),
				}),
				tern.ui.el("span", { class = "td-pill-sub", text = model_label }),
			}))
		end
		table.insert(col1_items, tern.ui.el("div", { class = "td-stack" }, warm_list))
	end

	local personal_nodes: { Node } = {}
	local work_nodes: { Node } = {}
	if type(catalog.roles) == "table" then
		for _, r in ipairs(catalog.roles :: { Result }) do
			local rid = tostring(r.id)
			local is_work = guarded and r.scope == "work"
			local on = (not s.is_warm) and (s.role == rid)
			local item = tern.ui.el("div", {
				class = "td-item" .. (if on then " td-on" else "") .. (if is_work then " td-work" else ""),
				title = rid .. (if nonempty(r.notes) then " · " .. r.notes else ""),
				actions = { click = "m_role=" .. rid },
			}, {
				tern.ui.el("span", { class = "td-item-l", text = nonempty(r.label) or rid }),
				tern.ui.el("span", { class = "td-pill-sub", text = tostring(r.driver or r.family or "") }),
			})
			if is_work then
				table.insert(work_nodes, item)
			else
				table.insert(personal_nodes, item)
			end
		end
	end

	if #personal_nodes > 0 then
		table.insert(col1_items, tern.ui.el("div", { class = "td-sublbl td-sublbl-p", text = if guarded then t(s.locale, "Personal") else t(s.locale, "Roles") }))
		table.insert(col1_items, tern.ui.el("div", { class = "td-stack" }, personal_nodes))
	end
	if #work_nodes > 0 then
		table.insert(col1_items, tern.ui.el("div", { class = "td-sublbl td-sublbl-w", text = t(s.locale, "🔒 Work") }))
		table.insert(col1_items, tern.ui.el("div", { class = "td-stack" }, work_nodes))
	end

	local col1 = tern.ui.el("div", { key = "c1", class = "td-col" }, {
		col_header("td-bar-1", t(s.locale, "1 · Worker"), if guarded then (if s.scope == "work" then t(s.locale, "Work") else t(s.locale, "Personal")) else nil),
		tern.ui.el("div", { class = "td-col-body" }, col1_items),
	})

	-- ==================== COLUMN 2: OMP Preset / Model ====================
	local col2_items: { Node } = {}
	local col2_title = if s.is_warm or not choice then t(s.locale, "2 · Configuration")
		elseif #choice.presets > 0 then t(s.locale, "2 · Presets")
		elseif #choice.models > 0 then t(s.locale, "2 · Models")
		else t(s.locale, "2 · Configuration")
	local col2_meta = ""
	if s.is_warm then
		table.insert(col2_items, tern.ui.el("div", {
			class = "td-m-info",
			text = t(s.locale, "Continuing this worker with its existing settings · ") .. s.target,
		}))
	elseif choice and #choice.presets > 0 then
		local bucket = choice.presets
		local active_preset = s.preset
		local list_nodes: { Node } = {}
		local breakdown_lines: { Node } = {}
		for _, p in ipairs(bucket) do
			local pid = tostring(p.id)
			local on = (active_preset == pid)
			local def_m = tostring(p.default_model or "")
			local plan_m = tostring(p.plan_model or "")
			local task_m = tostring(p.task_model or "")
			if on then
				col2_meta = short_model_label(def_m)
				if def_m ~= "" then
					table.insert(breakdown_lines, tern.ui.el("div", { class = "td-kv-line", text = t(s.locale, "Default → ") .. short_model_label(def_m) }))
				end
				if plan_m ~= "" then
					table.insert(breakdown_lines, tern.ui.el("div", { class = "td-kv-line", text = t(s.locale, "Plan → ") .. short_model_label(plan_m) }))
				end
				if task_m ~= "" then
					table.insert(breakdown_lines, tern.ui.el("div", { class = "td-kv-line", text = t(s.locale, "Task → ") .. short_model_label(task_m) }))
				end
			end
			table.insert(list_nodes, tern.ui.el("div", {
				class = "td-item" .. (if on then " td-on" else "") .. (if guarded and s.scope == "work" then " td-work" else ""),
				title = pid .. (if def_m ~= "" then (" (" .. def_m .. ")") else ""),
				actions = { click = "m_preset=" .. pid },
			}, {
				tern.ui.el("span", { class = "td-item-l", text = pid }),
				tern.ui.el("span", { class = "td-pill-sub", text = tostring(p.thinking or "") }),
			}))
		end
		table.insert(col2_items, tern.ui.el("div", { class = "td-stack" }, list_nodes))
		if #breakdown_lines > 0 then
			table.insert(col2_items, tern.ui.el("div", { class = "td-col-foot-box" }, breakdown_lines))
		end
	elseif choice and #choice.models > 0 then
		col2_meta = s.model or ""
		local list_nodes: { Node } = {}
		for _, id in ipairs(choice.models) do
			table.insert(list_nodes, tern.ui.el("div", {
				class = "td-item" .. (if s.model == id then " td-on" else ""),
				title = id,
				actions = { click = "m_model=" .. id },
			}, {
				tern.ui.el("span", { class = "td-item-l", text = id }),
			}))
		end
		table.insert(col2_items, tern.ui.el("div", { class = "td-stack" }, list_nodes))
	elseif s.ready then
		table.insert(col2_items, tern.ui.el("div", {
			class = "td-m-info",
			text = t(s.locale, "This role uses its configured settings."),
		}))
	end

	local col2 = tern.ui.el("div", { key = "c2", class = "td-col" }, {
		col_header("td-bar-2", col2_title, col2_meta),
		tern.ui.el("div", { class = "td-col-body" }, col2_items),
	})

	-- ==================== COLUMN 3: Effort, Mode & Guardrails ====================
	local effort_supported = not s.is_warm and supports(s, "effort")
	local efforts = if choice and effort_supported then efforts_for(catalog, choice, s.model) else {}
	local effort_pills: { Node } = {}
	for _, ef in ipairs(efforts) do
		local on = (s.effort == ef)
		local cls = "td-pill td-pill-sm" .. (if on then " td-on" else "")
		table.insert(effort_pills, tern.ui.el("div", {
			class = cls,
			title = t(s.locale, "Reasoning effort · ") .. ef,
			actions = if effort_supported then { click = "m_effort=" .. ef } else nil,
		}, { tern.ui.el("span", { text = if ef == "default" then t(s.locale, "Default") else ef }) }))
	end

	local can_no_sub = not s.is_warm and supports(s, "no_subagents")
	local can_goal = supports(s, "goal")
	local can_parent_ctx = s.parent_state ~= "none"
	local can_notify_parent = can_parent_ctx
	local warm_busy = s.is_warm and s.warm_state ~= "idle"
	local col3_items: { Node } = {
		tern.ui.el("div", { class = "td-sublbl", text = t(s.locale, "Context") }),
		tern.ui.el("div", { class = "td-m-seg td-seg-full" }, {
			tern.ui.el("span", {
				class = "td-seg-item td-seg-eq" .. (if s.context_mode == "brief" then " td-on" else "") .. (if not can_parent_ctx then " td-dim" else ""),
				text = t(s.locale, "Brief"),
				title = if can_parent_ctx then t(s.locale, "The parent summarizes the task, files, constraints and acceptance criteria.") else t(s.locale, "No parent session. Use Direct."),
				actions = if can_parent_ctx then { click = "m_ctx=brief" } else nil,
			}),
			tern.ui.el("span", {
				class = "td-seg-item td-seg-eq" .. (if s.context_mode == "handoff" then " td-on" else "") .. (if not can_parent_ctx then " td-dim" else ""),
				text = t(s.locale, "Handoff"),
				title = if can_parent_ctx then t(s.locale, "The parent shares progress, decisions and approaches already ruled out.") else t(s.locale, "No parent session. Use Direct."),
				actions = if can_parent_ctx then { click = "m_ctx=handoff" } else nil,
			}),
			tern.ui.el("span", {
				class = "td-seg-item td-seg-eq" .. (if s.context_mode == "direct" then " td-on" else ""),
				text = t(s.locale, "Direct"),
				title = t(s.locale, "Send the instructions directly to a new or existing worker."),
				actions = { click = "m_ctx=direct" },
			}),
		}),
		tern.ui.el("div", { class = "td-sublbl", text = t(s.locale, "Results") }),
		tern.ui.el("div", { class = "td-m-seg td-seg-full" }, {
			tern.ui.el("span", {
				class = "td-seg-item td-seg-eq" .. (if s.notify_parent then " td-on" else "") .. (if not can_notify_parent then " td-dim" else ""),
				text = t(s.locale, "Notify parent"),
				title = if can_notify_parent then t(s.locale, "Send results back to the parent when the task finishes.") else t(s.locale, "No parent session. Check the worker panel for results."),
				actions = if can_notify_parent then { click = "m_notify=async" } else nil,
			}),
			tern.ui.el("span", {
				class = "td-seg-item td-seg-eq" .. (if not s.notify_parent then " td-on" else ""),
				text = t(s.locale, "Panel"),
				title = t(s.locale, "View results in the worker panel"),
				actions = { click = "m_notify=wait" },
			}),
		}),
	}
	if effort_supported then
		table.insert(col3_items, 1, tern.ui.el("div", { class = "td-sublbl", text = t(s.locale, "Reasoning effort") }))
		table.insert(col3_items, 2, tern.ui.el("div", { class = "td-m-row" }, effort_pills))
	end
	local flags: { Node } = {}
	local function toggle(key: string, on: boolean, label: string, title: string)
		table.insert(flags, tern.ui.el("div", {
			class = "td-pill td-pill-sm" .. (if on then " td-on" else ""),
			title = title,
			actions = { click = "m_toggle=" .. key },
		}, { tern.ui.el("span", { text = (if on then "✓ " else "") .. label }) }))
	end
	if not s.is_warm and supports(s, "readonly") then
		toggle("readonly", s.readonly, t(s.locale, "Read only"), t(s.locale, "Request read-only analysis"))
	end
	if can_no_sub then
		toggle("no_subagents", s.no_subagents, t(s.locale, "No subagents"), t(s.locale, "Disable nested agents"))
	end
	if can_goal then
		toggle("goal", s.goal, t(s.locale, "Goal"), t(s.locale, "Work toward a persistent goal"))
	end
	if #flags > 0 then
		table.insert(col3_items, tern.ui.el("div", { class = "td-sublbl", text = t(s.locale, "Options") }))
		table.insert(col3_items, tern.ui.el("div", { class = "td-m-row" }, flags))
	end
	if warm_busy then
		table.insert(col3_items, tern.ui.el("div", { class = "td-sublbl", text = t(s.locale, "When busy") }))
		table.insert(col3_items, tern.ui.el("div", { class = "td-m-seg td-seg-full" }, {
			tern.ui.el("span", {
				class = "td-seg-item td-seg-eq" .. (if s.on_busy == "queue" then " td-on" else ""),
				text = t(s.locale, "Queue"),
				title = t(s.locale, "Send after the current turn ends"),
				actions = { click = "m_busy=queue" },
			}),
			tern.ui.el("span", {
				class = "td-seg-item td-seg-eq" .. (if s.on_busy == "interrupt" then " td-on" else ""),
				text = t(s.locale, "Interrupt"),
				title = t(s.locale, "Clear queued tasks, interrupt the current turn and send."),
				actions = { click = "m_busy=interrupt" },
			}),
		}))
	end
	if s.context_mode == "brief" and s.readonly and not s.is_warm then
		table.insert(col3_items, tern.ui.el("div", {
			class = "td-advisor-tip",
			text = t(s.locale, "The parent will share neutral questions, facts and file paths without its own conclusions."),
		}))
	end
	if s.context_mode ~= "direct" and s.parent_state ~= "idle" then
		table.insert(col3_items, tern.ui.el("div", {
			class = "td-advisor-tip",
			text = if s.parent_state == "none"
				then t(s.locale, "No active parent agent. Use Direct.")
				else t(s.locale, "The parent is busy. Your request will queue. Use Direct to send immediately."),
		}))
	end

	local col3 = tern.ui.el("div", { key = "c3", class = "td-col" }, {
		col_header("td-bar-3", t(s.locale, "3 · Settings"), if effort_supported then (if s.effort == "default" then t(s.locale, "Default") else s.effort) else t(s.locale, "Configured")),
		tern.ui.el("div", { class = "td-col-body" }, col3_items),
	})

	-- ==================== COLUMN 4: Multi-line Input, @ Mentions, Guard & Actions ====================
	local note_label = if s.context_mode == "direct"
		then (if s.is_warm then t(s.locale, "Follow-up (required)") else t(s.locale, "Task (required)"))
		elseif s.context_mode == "handoff" then t(s.locale, "Handoff notes (optional)")
		else t(s.locale, "Notes (optional)")
	local note_placeholder = if s.context_mode == "direct"
		then (if s.is_warm
			then t(s.locale, "Write a follow-up. Use @ for files and ⇧↵ for a new line.")
			else t(s.locale, "Describe the task or use /skill task. Use @ for files."))
		elseif s.context_mode == "handoff"
		then t(s.locale, "Add handoff notes or leave blank for the parent. Use @ for files.")
		else t(s.locale, "Add goals or constraints, or leave blank for the parent. Use @ for files.")

	local col4_items: { Node } = {
		tern.ui.el("div", { class = "td-sublbl-row" }, {
			tern.ui.el("span", { class = "td-sublbl", text = note_label }),
			tern.ui.el("span", { class = "td-m-meta", text = if is_narrow then t(s.locale, "@ Files") else t(s.locale, "@ Files · ⇧↵ New line · ↵ Send") }),
		}),
		tern.ui.node("editor", {
			key = "note",
			text = s.note_field.text,
			cursor = s.note_field.cursor,
			anchor = s.note_field.anchor,
			placeholder = note_placeholder,
			aria = t(s.locale, "Task instructions"),
		}),
	}

	local mention_open, _, mention_q, mention_matches = get_mention_state(s)
	local mention_overlay: Node? = nil
	if mention_open then
		local m_nodes: { Node } = {
			tern.ui.el("div", { class = "td-mention-head" }, {
				tern.ui.el("span", { text = t(s.locale, "@ Workspace files") .. (if mention_q and mention_q ~= "" then (" · " .. mention_q) else "") }),
				tern.ui.el("span", { class = "td-m-meta", text = t(s.locale, "↑↓ Select · Tab/↵ Insert · Esc Close") }),
			}),
		}
		if #s.files == 0 then
			table.insert(m_nodes, tern.ui.el("div", {
				class = "td-mention-empty",
				text = t(s.locale, "No files listed. You can type @path manually."),
			}))
		elseif #mention_matches == 0 then
			table.insert(m_nodes, tern.ui.el("div", {
				class = "td-mention-empty",
				text = t(s.locale, "No match for @") .. tostring(mention_q or "") .. t(s.locale, " · Esc to dismiss"),
			}))
		else
			for idx, rel in ipairs(mention_matches) do
				local base = rel:match("([^/]+)$") or rel
				local dir = rel:match("^(.+)/[^/]+$") or ""
				table.insert(m_nodes, tern.ui.el("div", {
					class = "td-mention-row" .. (if idx == s.mention_idx then " td-on" else ""),
					title = t(s.locale, "Insert @") .. rel,
					actions = { click = "m_mention=" .. rel },
				}, {
					tern.ui.el("span", { class = "td-mention-name", text = base }),
					tern.ui.el("span", { class = "td-mention-dir", text = dir }),
				}))
			end
		end
		mention_overlay = tern.ui.node("overlay", { key = "mentions", anchor = { caret = NOTE_ID }, size = "sm" }, {
			tern.ui.el("div", { class = "td-mention-box" }, m_nodes),
		})
	end

	if s.status_msg and s.status_msg ~= "" then
		table.insert(col4_items, tern.ui.el("div", { class = "td-m-status", text = s.status_msg }))
	end

	-- Work Scope Guard
	if needs_work_confirmation(s) then
		table.insert(col4_items, tern.ui.el("div", {
			class = "td-m-guard" .. (if s.work_confirmed then " td-ok" else ""),
			title = t(s.locale, "Confirm this task is for work. Favorites do not save this confirmation."),
			actions = { click = "m_toggle=work_confirmed" },
		}, {
			tern.ui.el("span", {
				class = "td-m-guard-l",
				text = (if s.work_confirmed then t(s.locale, "[✓] Work task confirmed (--scope work)") else t(s.locale, "[ ] Confirm this is a work task (--scope work)")),
			}),
		}))
	end

	-- Live CLI Preview + Bottom Actions pinned at bottom of Column 4
	local preview_flags = { "tern-delegate send", s.target }
	if not s.is_warm then
		if s.preset then table.insert(preview_flags, "--preset " .. s.preset) end
		if s.model then table.insert(preview_flags, "--model " .. s.model) end
		if effort_supported and s.effort ~= "default" then
			table.insert(preview_flags, "--effort " .. s.effort)
		end
	end
	if s.readonly and supports(s, "readonly") then table.insert(preview_flags, "--readonly") end
	if s.no_subagents and can_no_sub then table.insert(preview_flags, "--no-subagents") end
	if s.goal and can_goal then table.insert(preview_flags, "--goal") end
	if guarded and s.scope == "work" and s.work_confirmed then table.insert(preview_flags, "--scope work") end
	if warm_busy then table.insert(preview_flags, "--on-busy " .. s.on_busy) end
	if s.notify_parent then table.insert(preview_flags, "--notify-parent") end

	local launch_ok = can_launch(s)
	local disabled_reason: (boolean | string)? = nil
	if not launch_ok then
		disabled_reason = if s.loading
			then t(s.locale, "Loading workers…")
			elseif s.done
			then t(s.locale, "Sending…")
			elseif not s.ready
			then t(s.locale, "Picker unavailable. Close it and try again.")
			elseif (needs_work_confirmation(s) and not s.work_confirmed)
			then t(s.locale, "Confirm this is a work task")
			elseif (s.context_mode ~= "direct" and s.parent_state == "none")
			then t(s.locale, "No active parent agent. Use Direct.")
			else t(s.locale, "Enter a task above")
	end

	local act_buttons: { Node } = {
		tern.ui.button(t(s.locale, "Cancel"), { actions = { click = "m_cancel" }, size = "md", variant = "quiet" }),
	}
	if s.ready and not s.is_warm then
		if active_fav then
			if is_dirty then
				table.insert(act_buttons, tern.ui.button(t(s.locale, "Save changes"), {
					actions = { click = "m_fav_save_changes" }, size = "md", variant = "danger",
					title = t(s.locale, "Update “") .. active_fav.name .. t(s.locale, "”. Sending without saving keeps the original favorite."),
				}))
			else
				table.insert(act_buttons, tern.ui.button(t(s.locale, "Save changes"), {
					actions = { click = "m_fav_save_changes" }, size = "md", variant = "quiet",
					disabled = t(s.locale, "Settings match “") .. active_fav.name .. t(s.locale, "”. Change settings to save or click the favorite again to deselect."),
				}))
			end
		else
			table.insert(act_buttons, tern.ui.button(if s.naming_fav and not s.renaming_fav_id then t(s.locale, "Close") else t(s.locale, "★ Favorites"), {
				actions = { click = "m_fav_toggle" }, size = "md", variant = "quiet",
				title = t(s.locale, "Save these settings as a new favorite"),
			}))
		end
	end
	if s.is_warm then
		table.insert(act_buttons, tern.ui.button(t(s.locale, "Split"), {
			actions = { click = "m_show_warm" }, size = "md", variant = "quiet",
			disabled = if (needs_work_confirmation(s) and not s.work_confirmed) then t(s.locale, "Confirm this is a work task") else nil,
		}))
	end
	local has_note = s.note_field.text:match("%S") ~= nil
	local primary_label = if s.done then t(s.locale, "Sending…")
		elseif s.loading then t(s.locale, "Loading…")
		elseif warm_busy then (if s.on_busy == "queue" then t(s.locale, "Queue ↵") else t(s.locale, "Interrupt & send ↵"))
		elseif s.is_warm then t(s.locale, "Follow up ↵")
		elseif s.context_mode == "direct" then t(s.locale, "Send directly ↵")
		elseif s.context_mode == "handoff"
		then (if has_note then t(s.locale, "Handoff with notes") else t(s.locale, "Handoff ↵"))
		else (if has_note then t(s.locale, "Delegate with notes") else t(s.locale, "Delegate ↵"))
	table.insert(act_buttons, tern.ui.button(primary_label, {
		actions = { click = "m_launch" }, size = "md", variant = "primary", disabled = disabled_reason,
	}))

	table.insert(col4_items, tern.ui.el("div", { class = "td-c4-foot" }, {
		tern.ui.el("div", { class = "td-m-note-cmd", title = table.concat(preview_flags, " "), text = table.concat(preview_flags, " ") }),
		tern.ui.el("div", { class = "td-c4-acts" }, act_buttons),
	}))

	local col4 = tern.ui.el("div", { key = "c4", class = "td-col" }, {
		col_header("td-bar-4", t(s.locale, "4 · Task"), short_text(s.cwd:match("([^/]+)$") or s.cwd, 18)),
		tern.ui.el("div", { key = "body", class = "td-col-body" }, col4_items),
	})

	local deck = tern.ui.el("div", { key = "deck", class = "td-deck" }, { col1, col2, col3, col4 })
	return {
		main = tern.ui.col({
			tern.ui.el("div", { key = "shell", class = "td-shell" .. layout_cls }, { fav_bar, deck }),
		}),
		layer = if mention_overlay then tern.ui.col({ mention_overlay }) else nil,
	}
end

function M.key(s: PickerState, key: Key, cx: BlockCx): boolean?
	if s.done then
		return false
	end
	local mention_open, mention_at, _, mention_matches = get_mention_state(s)
	if key.name == "escape" then
		if mention_open and mention_at then
			s.mention_dismissed_at = mention_at
			cx:render()
			focus_input(cx, NOTE_ID)
			return true
		end
		if s.naming_fav then
			s.naming_fav = false
			s.renaming_fav_id = nil
			s.focused_field = "note"
			cx:render()
			focus_input(cx, NOTE_ID)
			return true
		end
		finish(s, cx, { action = "cancel" })
		return true
	end
	if mention_open and #mention_matches > 0 then
		if key.name == "up" or key.name == "down" then
			local delta = if key.name == "up" then -1 else 1
			s.mention_idx = ((s.mention_idx - 1 + delta) % #mention_matches) + 1
			cx:render()
			focus_input(cx, NOTE_ID)
			return true
		end
		if (key.name == "tab" or key.name == "enter") and not (key.shift or key.ctrl or key.alt or key.meta) then
			local chosen = mention_matches[s.mention_idx]
			if chosen and insert_mention(s, chosen) then
				cx:render()
				focus_input(cx, NOTE_ID)
			end
			return true
		end
	end
	if key.name == "enter" then
		if s.naming_fav and s.focused_field == "fav" then
			commit_favorite(s, cx)
			return true
		end
		if key.shift then
			if text_input.key(s.note_field, key, true) then
				s.mention_idx = 1
				s.mention_dismissed_at = nil
				s.status_msg = nil
				cx:render()
				focus_input(cx, NOTE_ID)
			end
			return true
		end
		trigger_launch(s, cx)
		return true
	end
	local is_fav = (s.naming_fav and s.focused_field == "fav")
	local field = if is_fav then s.fav_field else s.note_field
	local target_id = if is_fav then FAV_ID else NOTE_ID
	if not text_input.key(field, key, not is_fav) then
		return false
	end
	if not is_fav then
		s.mention_idx = 1
		local new_at = active_mention(s.note_field)
		if new_at ~= s.mention_dismissed_at then
			s.mention_dismissed_at = nil
		end
	end
	s.status_msg = nil
	cx:render()
	focus_input(cx, target_id)
	return true
end

function M.event(s: PickerState, ev: UiEvent, cx: BlockCx)
	if s.done then
		return
	end
	if ev.ev == "focus" then
		if ev.id == FAV_ID and s.naming_fav then
			s.focused_field = "fav"
			focus_input(cx, FAV_ID)
		elseif ev.id == NOTE_ID then
			s.focused_field = "note"
			focus_input(cx, NOTE_ID)
		end
		return
	end
	if ev.ev == "edit" then
		local is_fav = ev.id == FAV_ID and s.naming_fav
		if not is_fav and ev.id ~= NOTE_ID then return end
		local field = if is_fav then s.fav_field else s.note_field
		s.focused_field = if is_fav then "fav" else "note"
		if text_input.edit(field, ev, not is_fav) then
			if not is_fav then
				s.mention_idx = 1
				local new_at = active_mention(s.note_field)
				if new_at ~= s.mention_dismissed_at then
					s.mention_dismissed_at = nil
				end
			end
			s.status_msg = nil
			cx:render()
		end
		return
	end
	if ev.ev ~= "action" then
		return
	end
	local act, value = ev.act, ev.value
	if not value and type(act) == "string" then
		local a, v = act:match("^([^=]+)=(.+)$")
		if a then act, value = a, v end
	end
	if act == "m_cancel" then
		finish(s, cx, { action = "cancel" })
		return
	elseif not s.ready then
		return
	elseif act == "m_launch" then
		trigger_launch(s, cx)
		return
	elseif act == "m_show_warm" and s.is_warm then
		if needs_work_confirmation(s) and not s.work_confirmed then
			s.status_msg = t(s.locale, "Confirm this is a work task (--scope work)")
			cx:render()
			return
		end
		if s.ready then
			finish(s, cx, {
				action = "show_warm",
				target = s.target,
				worker_pane = s.worker_pane,
				work_confirmed = s.work_confirmed,
			})
		end
		return
	elseif act == "m_fav_save_changes" and not s.is_warm then
		update_active_favorite(s, cx)
		return
	elseif act == "m_fav_toggle" and not s.is_warm then
		if s.naming_fav and not s.renaming_fav_id then
			s.naming_fav = false
			s.focused_field = "note"
			cx:render()
			focus_input(cx, NOTE_ID)
		else
			s.naming_fav = true
			s.renaming_fav_id = nil
			s.status_msg = nil
			s.fav_field = { text = "", cursor = 0, anchor = 0 }
			s.focused_field = "fav"
			cx:render()
			focus_input(cx, FAV_ID)
		end
		return
	elseif act == "m_fav_cancel" then
		s.naming_fav = false
		s.renaming_fav_id = nil
		s.focused_field = "note"
		cx:render()
		focus_input(cx, NOTE_ID)
		return
	elseif act == "m_fav_confirm" then
		commit_favorite(s, cx)
		return
	elseif act == "m_fav_rename" and type(value) == "string" then
		local fav = find_favorite(load_favorites(), value)
		if fav then
			start_rename_favorite(s, fav, cx)
		end
		return
	elseif act == "m_fav_apply" and type(value) == "string" then
		s.naming_fav, s.renaming_fav_id, s.focused_field = false, nil, "note"
		if s.active_fav_id == value and not s.is_warm then
			s.active_fav_id = nil
			s.status_msg = nil
		else
			local fav = find_favorite(load_favorites(), value)
			if fav and not apply_favorite(s, fav) then
				s.status_msg = t(s.locale, "These saved settings are no longer available")
			end
		end
	elseif act == "m_fav_del" and type(value) == "string" then
		local list = favorites_for_write(s, cx)
		if not list or not find_favorite(list, value) then return end
		local next_favs: { Favorite } = {}
		for _, fav in ipairs(list) do
			if fav.id ~= value then
				table.insert(next_favs, fav)
			end
		end
		if not save_favorites(s, cx, next_favs) then return end
		if s.active_fav_id == value then
			s.active_fav_id = nil
		end
		if s.renaming_fav_id == value then
			s.naming_fav = false
			s.renaming_fav_id = nil
			s.focused_field = "note"
		end
	elseif act == "m_warm" and type(value) == "string" then
		select_warm(s, value)
	elseif act == "m_role" and type(value) == "string" then
		select_role(s, value)
	elseif act == "m_preset" and type(value) == "string" and not s.is_warm then
		if s.choices[s.role] and has_preset(s.choices[s.role], value) then select_preset(s, value) end
	elseif act == "m_model" and type(value) == "string" and not s.is_warm then
		local c = s.choices[s.role]
		if not c or not table.find(c.models, value) then return end
		s.model = value
		if not table.find(efforts_for(s.catalog, c, value), s.effort) then s.effort = "default" end
	elseif act == "m_effort" and type(value) == "string" and not s.is_warm and supports(s, "effort") then
		if table.find(efforts_for(s.catalog, s.choices[s.role], s.model), value) then s.effort = value end
	elseif act == "m_ctx" and type(value) == "string" then
		if value == "direct" then
			s.context_mode = "direct"
			s.user_picked_ctx = true
		elseif s.parent_state ~= "none" and (value == "brief" or value == "handoff") then
			s.context_mode = value
			s.user_picked_ctx = true
		end
	elseif act == "m_mention" and type(value) == "string" then
		local mention_open, _, _, mention_matches = get_mention_state(s)
		if mention_open and table.find(mention_matches, value) then
			insert_mention(s, value)
		end
	elseif act == "m_busy" and s.is_warm and s.warm_state ~= "idle" then
		if value == "queue" or value == "interrupt" then s.on_busy = value end
	elseif act == "m_notify" and type(value) == "string" then
		s.notify_parent = value == "async" and s.parent_state ~= "none"
	elseif act == "m_toggle" and type(value) == "string" then
		if value == "readonly" and not s.is_warm and supports(s, "readonly") then
			s.readonly = not s.readonly
		elseif value == "no_subagents" and not s.is_warm and supports(s, "no_subagents") then
			s.no_subagents = not s.no_subagents
		elseif value == "goal" and supports(s, "goal") then
			s.goal = not s.goal
		elseif value == "work_confirmed" and needs_work_confirmation(s) then
			s.work_confirmed = not s.work_confirmed
		end
	else
		return
	end
	cx:render()
	focus_input(cx, if s.naming_fav and s.focused_field == "fav" then FAV_ID else NOTE_ID)
end

local block: BlockDef<PickerState> = {
	init = M.init, title = M.title, view = M.view, key = M.key, event = M.event,
	features = { "edit" } :: { "edit" | "undo" | "send" }, font = "sans",
	unmount = function(s: PickerState, cx: BlockCx)
		s.stopped = true
	end,
}
return block
