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

-- Subagent pane view: pure functions from one `subagents.Record` to the two nodes of a physical pane, the body and
-- its dock. Nothing here reads controller state or calls a `tern.*` builder; the `sv` sheet below is installed by
-- the controller next to the Live Panel's. Colors come from Tern's tokens, motion is CSS only, so Reduce Motion stops it
-- and a pane costs no Lua between renders.

local subagents = require("./subagents")
local t = require("./i18n").text
local tsp = require("./tsp")

local ROLE = "tern-delegate.subagent"
local TEXT_CAP = 4000
local BADGE_CAP = 6

-- Subagent popout styles are declared in plugin.toml (`delegate-subagents.css`) for local + remote clients.

local function el(tag: string, class: string?, kids: { Node }?, props: { [string]: any }?): Node
	local p: { [string]: any } = props or {}
	p.tag, p.class = tag, class
	return { k = "el", p = p, c = kids }
end

local function txt(tag: string, class: string?, text: string, props: { [string]: any }?): Node
	local p: { [string]: any } = props or {}
	p.tag, p.class, p.text = tag, class, text
	return { k = "el", p = p }
end

local function button(class: string, act: string, tip: string, kids: { Node }, extra: { [string]: any }?): Node
	local attrs: { [string]: any } = { ["aria-label"] = tip }
	if extra then
		for k, v in extra do
			attrs[k] = v
		end
	end
	return el("button", class, kids, { actions = { click = act }, title = tip, attrs = attrs })
end

local function hue_of(hue: number): string
	return tostring(math.floor(hue) % 6)
end

local function elapsed_ms(r: subagents.Record, running: boolean, now: number): number
	if running then
		return math.max(0, now - r.started_ms)
	end
	return r.took or math.max(0, (r.finished_ms or now) - r.started_ms)
end

--- The pane body and its dock for one subagent. `overflow` is how many other subagents wait for a pane.
local function render(record: subagents.Record, pinned: boolean, overflow: number, now: number, locale: string): (Node, Node)
	local phase = record.status
	local running = phase == "running"
	local title = if record.title ~= "" then record.title else t(locale, "Subagent")
	local parent = if record.parent_title ~= "" then record.parent_title else t(locale, "Parent")
	local status = if running then t(locale, "Running") elseif phase == "done" then t(locale, "Done") else t(locale, "Failed")
	local hue = hue_of(record.parent_hue)
	local time = string.format(t(locale, "%.1fs"), elapsed_ms(record, running, now) / 1000)

	local meta: { Node } = { txt("span", "td-sub-chip", status, { attrs = { ["data-t"] = phase } }) }
	for i, badge in record.badges do
		if i > BADGE_CAP then
			break
		end
		local label = if badge == "lost" then t(locale, "lost") else badge
		table.insert(meta, txt("span", "td-sub-chip", tsp.clip_utf8_bytes(label, 24), { title = label }))
	end

	local empty = record.text == ""
	local body = if empty then (if running then t(locale, "Waiting for output…") else t(locale, "No output.")) else tsp.clip_utf8_bytes(record.text, TEXT_CAP)

	local view: Node = {
		k = "col",
		p = { role = ROLE },
		c = {
			el("div", "td-sub", {
				el("div", "td-sub-head", {
					el("span", "td-sub-dot", nil, { attrs = { ["data-s"] = phase, ["aria-hidden"] = "true" } }),
					txt("span", "td-sub-title", title, { title = title }),
					txt("span", "td-sub-time", time, { title = if running then t(locale, "Running for") else t(locale, "Took") }),
				}),
				el("div", "td-sub-meta", meta),
				txt("pre", "td-sub-text", body, { attrs = { ["data-empty"] = if empty then true else nil, tabindex = "0", ["aria-label"] = t(locale, "Subagent output") } }),
			}, {
				attrs = {
					["data-s"] = phase,
					["data-hue"] = hue,
					role = "region",
					["aria-label"] = string.format(t(locale, "Subagent %s, %s, %s"), title, string.lower(status), time),
				},
			}),
		},
	}

	local controls: { Node } = {
		button("td-sub-btn td-sub-parent", "parent", t(locale, "Focus the parent agent: ") .. parent, {
			el("span", "td-sub-hue", nil, { attrs = { ["aria-hidden"] = "true" } }),
			txt("span", nil, t(locale, "Parent · ") .. parent),
		}),
		button(
			"td-sub-btn",
			"pin",
			if pinned then t(locale, "Unpin: let this pane be replaced when others need room") else t(locale, "Pin: keep this pane open"),
			{ txt("span", nil, if pinned then t(locale, "Unpin") else t(locale, "Pin")) },
			{ ["aria-pressed"] = if pinned then "true" else "false", ["data-on"] = if pinned then true else nil }
		),
		button("td-sub-btn", "close", t(locale, "Close this pane"), { { k = "icon", p = { name = "x" } } }),
	}
	if overflow > 0 then
		local tip = string.format(t(locale, "Show next subagent (%d waiting)"), overflow)
		table.insert(controls, button("td-sub-btn", "more", tip, { txt("span", nil, string.format(t(locale, "+%d more"), overflow)) }))
	end

	local dock: Node = {
		k = "col",
		p = { role = ROLE .. ".dock" },
		c = { el("div", "td-sub-dock", controls, { attrs = { ["data-hue"] = hue, role = "toolbar", ["aria-label"] = t(locale, "Subagent pane controls") } }) },
	}
	return view, dock
end

return {
	render = render,
}
