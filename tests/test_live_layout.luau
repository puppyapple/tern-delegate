local geometry = require("../live_layout")
local view = require("../live_view")

local function controls(mode, dir, locale, floating)
	local body = view.render({
		locale = locale, root = 1, anchor = 1, scope = "tab", mode = mode, direction = dir, floating = floating,
		agents = {}, repos = {}, feed = {}, popouts = false, limit = 3, health = "", lite = false,
	})
	local buttons = {}
	local function visit(node)
		local click = node.p and node.p.actions and node.p.actions.click
		if click and click:match("^layout=") then buttons[click] = node.p.attrs end
		for _, child in ipairs(node.c or {}) do visit(child) end
	end
	visit(body)
	for _, option in ipairs({ "auto", "right", "bottom" }) do
		local attrs = assert(buttons["layout=" .. option], "missing one-click layout=" .. option .. " from " .. mode)
		assert(attrs["aria-pressed"] == tostring(not floating and mode == option))
	end
	return buttons
end

assert(controls("auto", "right", "en", false)["layout=bottom"]["aria-label"] == "Bottom")
assert(controls("auto", "down", "zh", false)["layout=right"]["aria-label"] == "右侧")
controls("right", "right", "en", false)
controls("bottom", "down", "en", false)
controls("auto", "right", "en", true)

assert(geometry.direction(80, 30, false) == "down")
assert(geometry.direction(90, 30, true) == "down")
assert(geometry.direction(120, 35, true) == "right")

local live = require("../live_panel")
local function empty() return {} end
local token = string.rep("a", 32)
local saved
getfenv(live.new).tern = {
	now = function() return 100 end,
	timer = function() return { cancel = function() end } end,
	kv = {
		get = function(key) if key == "live_panel_v1:test" then return saved end end,
		set = function(_, value) saved = value end,
	},
	sha256 = function() return token end,
	json = { encode = function(frame) return frame.mode .. frame.direction end },
	log = { warn = function(_, err) error(err) end },
}

local anchor = { pane = 1, tab = 7, title = "Session" }
local panel = { pane = 2, tab = 7, block = "tern-delegate.live" }
local tree = anchor
local cx = {
	window_key = function() return "test" end,
	canvas = { list = empty },
	agents = { list = empty, transcript = empty },
	hosts = { current = function() return { kind = "local" } end },
	session = {
		focused = function() return 1 end,
		tab_of = function() return 7 end,
		layout = function(_, tab) assert(tab == 7) return { root = tree, floats = {} } end,
		pane = function(_, id) return if id == 1 then anchor else panel end,
		panes = function() return { anchor, panel } end,
	},
	new_block = function(_, _, _, _, opts)
		panel.floating = false
		tree = { id = 8, split = opts.dir, ratio = 1 - opts.ratio, anchor, panel }
		return 2
	end,
	layout = {
		float = function()
			panel.floating = true
			tree = anchor
			return true
		end,
		move = function(_, pane, target, dir)
			assert(pane == 2 and target == 1)
			tree = { id = tree.id + 1, split = dir, ratio = 0.5, anchor, panel }
			return true
		end,
		set_ratio = function(_, tab, id, ratio)
			assert(tab == 7 and id == tree.id)
			tree.ratio = ratio
			return true
		end,
		close = function() tree = anchor end,
	},
}
local bridge = {
	root_at = function() return 1 end, locale = function() return "en" end,
	modal_active = function() return false end, workers = empty, host_panes = function() return { 1 } end,
	frame_writer = function() return function() return true end end,
}
local function start()
	local controller = live.new(bridge)
	controller.init(cx)
	controller.toggle(cx, 1, "show")
	return controller
end
local controller = start()
local function expect(dir, ratio)
	assert(tree.split == dir and math.abs(tree.ratio - ratio) < 0.00001,
		"expected " .. dir .. " " .. ratio .. ", got " .. tostring(tree.split) .. " " .. tostring(tree.ratio))
end
local function click(mode)
	assert(controller.action(cx, 2, token, "layout=" .. mode))
end

expect("right", 0.76)
tree.ratio = 0.69
controller.split_resized(cx, 7, tree.id, tree.ratio)
click("bottom")
expect("down", 0.65)
tree.ratio = 0.72
controller.split_resized(cx, 7, tree.id, tree.ratio)
click("right")
expect("right", 0.69)
assert(controller.action(cx, 2, token, nil, nil, 22, 36))
expect("right", 0.69)
click("auto")
expect("down", 0.72)
assert(controller.action(cx, 2, token, nil, nil, 130, 10))
expect("right", 0.69)
controller.toggle(cx, 1, "hide")
controller = start()
expect("right", 0.69)
click("bottom")
expect("down", 0.72)
controller.toggle(cx, 1, "pip")
assert(panel.floating)
click("right")
expect("right", 0.69)
controller.toggle(cx, 1, "pip")
panel.floating = false
tree = { id = 10, split = "right", ratio = 0.5, anchor, panel }
controller.float_moved({ pane = 2, tab = 7, over = 1, docked = "right" })
controller.sync(cx)
expect("right", 0.69)

controller.toggle(cx, 1, "hide")
tree = { id = 11, split = "right", ratio = 0.5, anchor, panel }
assert(controller.attach(cx, 2, token))
controller.sync(cx)
expect("right", 0.69)

tree = { id = 12, split = "right", ratio = 0.8, { pane = 3 },
	{ id = 13, split = "right", ratio = 0.25, anchor, panel } }
controller.sync(cx)
controller.split_resized(cx, 7, 12, 0.8)
controller.toggle(cx, 1, "hide")
controller = start()
expect("right", 0.69)

cx.layout.set_ratio = function() return false end
click("bottom")
expect("down", 0.72)
click("right")
expect("right", 0.69)

local nested = { id = 17, split = "right", ratio = 0.5, anchor, panel }
tree = { id = 11, split = "right", ratio = 0.4, { pane = 3 }, nested }
cx.layout.set_ratio = function(_, tab, id, ratio)
	assert(tab == 7 and id == 17)
	nested.ratio = ratio
	return true
end
assert(geometry.restore(cx, 7, 2, "right", 0.24))
assert(math.abs(nested.ratio - 0.60) < 0.00001)
assert(geometry.restore(cx, 7, 1, "right", 0.24))
assert(math.abs(nested.ratio - 0.40) < 0.00001)
assert(not geometry.restore(cx, 7, 2, "down", 0.35))
assert(not geometry.restore(cx, 7, 42, "right", 0.24))
tree.split, nested.split = "down", "down"
assert(geometry.restore(cx, 7, 2, "down", 0.21))
assert(math.abs(nested.ratio - 0.65) < 0.00001)
