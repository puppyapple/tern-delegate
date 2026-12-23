--!strict
local M = {}

export type Mode = "off" | "snapshot" | "summarize"

function M.normalize(mode: any, via_main: any): Mode
	if mode == "off" or mode == "direct" then return "off" end
	if mode == "snapshot" then return "snapshot" end
	if mode == "summarize" or mode == "brief" or mode == "handoff" then return "summarize" end
	return if via_main == false then "off" else "summarize"
end

function M.defaults(has_parent: boolean, is_warm: boolean): (Mode, boolean)
	if not has_parent then return "off", false end
	return if is_warm then "off" else "snapshot", true
end

return M
