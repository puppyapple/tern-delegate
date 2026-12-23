--!strict
local M = {}
local t = require("./i18n").text

local goal_controls = { pause = true, clear = true, stop = true, status = true, resume = true }

function M.supports_goal(family: string, supported: boolean?): boolean
	if supported ~= nil then return supported end
	return family == "omp" or family == "codex" or family == "pi"
end

function M.is_goal_control(note: string): boolean
	if note:match("^%s*/goal%s*$") then return true end
	local command = note:match("^%s*/goal%s+(%S+)%s*$")
	return command ~= nil and goal_controls[command:lower()] == true
end

function M.parse(note: string, family: string, default_goal: boolean, default_skill: string?, supported: boolean?, locale: string?): (string?, boolean, string?, string?)
	local goal_args = note:match("^%s*/goal%s+(.+)$")
	if goal_args or M.is_goal_control(note) then
		if not M.supports_goal(family, supported) then
			return nil, false, nil, family .. t(locale, " does not support --goal")
		end
		if M.is_goal_control(note) then
			return note, false, default_skill, nil
		end
		local command = goal_args and goal_args:match("^(%S+)")
		if command and goal_controls[command:lower()] then
			return nil, false, nil, t(locale, "Usage: /goal ") .. command:lower()
		end
		return goal_args, true, default_skill, nil
	end
	local slash_skill, slash_task = note:match("^/([%w_.%-]+)%s+(.+)$")
	if slash_skill and slash_task then
		return slash_task, default_goal, slash_skill, nil
	end
	return note, default_goal, default_skill, nil
end

return M
