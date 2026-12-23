local context = require("../context_mode")
local prompt = require("../direct_prompt")

assert(context.normalize("direct", true) == "off")
assert(context.normalize("brief", false) == "summarize")
assert(context.normalize("handoff", false) == "summarize")
assert(context.normalize(nil, false) == "off")
assert(context.normalize(nil, true) == "summarize")
assert(context.normalize(nil, nil) == "summarize")
for _, mode in { "off", "snapshot", "summarize" } do
	assert(context.normalize(mode, false) == mode)
	assert(context.normalize(mode, true) == mode)
end

local mode, notify = context.defaults(true, false)
assert(mode == "snapshot" and notify == true)
mode, notify = context.defaults(true, true)
assert(mode == "off" and notify == true)
for _, warm in { false, true } do
	mode, notify = context.defaults(false, warm)
	assert(mode == "off" and notify == false)
end

local task = "Find the regression"
local body = assert(prompt.with_snapshot(task, "recent discussion"))
assert(body:find("<context_snapshot>\nrecent discussion\n</context_snapshot>", 1, true))
assert(body:sub(-#task) == task)
local goal = assert(prompt.with_snapshot(task, "old" .. string.rep("甲", 5000) .. "末", 4000))
assert(utf8.len(goal) == 4000 and not goal:find("old"))
assert(goal:find("末\n</context_snapshot>", 1, true))
assert(goal:sub(-#task) == task)
assert(prompt.with_snapshot(string.rep("x", 3999), "context", 4000) == nil)
