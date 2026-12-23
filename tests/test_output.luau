local output = require("../output")

local user = { id = "prompt", p = { role = "omp.user" } }
local message = { p = { text = "partial answer" } }
local usage = { p = { role = "omp.turn.usage" } }
local warning = { p = { role = "omp.notice.warning", key = "warning" }, c = {
	{ p = { spans = { { t = "limit reached" } } } },
} }
local abort = { p = { role = "omp.assistant.abort" } }
local reply = { p = { role = "omp.assistant" }, c = { message, warning, usage } }
local cx = { session = { surface = function()
	return { main = { c = { user, reply } } }
end } }

local failed = assert(output.acp_stop(cx, 1, nil))
assert(failed.ok == false and failed.error == "limit reached")
assert(output.acp_stop(cx, 1, { surface_user = "prompt" }) == nil)
reply.c = { message, abort, usage }
local cancelled = assert(output.acp_stop(cx, 1, nil))
assert(cancelled.ok == false and cancelled.stop_reason == "cancelled")
reply.c = { warning, message, usage }
assert(output.acp_stop(cx, 1, nil) == nil)
reply.c = { message, usage }
assert(output.acp_stop(cx, 1, nil) == nil)
