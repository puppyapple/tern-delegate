--!strict
local runtime = {}
type Info = { [string]: any }
type Ready = (Info, WindowCx?) -> ()
type Failed = (string, WindowCx?) -> ()
type Callback = (ProcessResult, WindowCx?) -> ()
type Waiter = { ready: Ready, fail: Failed }
local hosts: { [string]: Info } = {}
local pending: { [string]: { Waiter } } = {}
local discoveryPython: string? = nil

function runtime.valid_token(value: any): boolean
	return type(value) == "string" and #value == 32 and value:match("^[0-9a-f]+$") ~= nil
end

function runtime.info(host: string): Info?
	return hosts[host]
end

function runtime.dir(host: string): string?
	local info = hosts[host]
	return info and info.runtime_dir
end

local function absolute(path: any): boolean
	return type(path) == "string" and path:match("^/.") ~= nil and not path:find("%c")
		and not (path .. "/"):find("/../", 1, true)
end

local function remote_alias(host: string): boolean
	return host ~= "local" and #host <= 64 and host:match("^[A-Za-z0-9][A-Za-z0-9._%-]*$") ~= nil
end

local function route(host: string): Info
	local info = hosts["local"]
	return (info and info.remote_hosts and info.remote_hosts[host]) or {}
end

local function same_route(a: Info, b: Info): boolean
	return a.python == b.python and a.plugin_dir == b.plugin_dir
end

local function update_display_metadata(info: Info, result: Info)
	if absolute(result.runtime_dir) then info.runtime_dir = result.runtime_dir end
	for _, key in ipairs({ "locale", "default_placement", "config_digest", "guards_enabled", "guards_mode" }) do
		if result[key] ~= nil then info[key] = result[key] end
	end
end

function runtime.update(host: string, result: Info)
	local info = hosts[host]
	if not info or result.ok ~= true then return end
	if result.config_digest and result.config_digest ~= info.config_digest then
		info.refresh = true
	end
	update_display_metadata(info, result)
end

local function quote(value: string): string
	assert(not value:find("\0", 1, true), "NUL in argument")
	return "'" .. value:gsub("'", "'\\''") .. "'"
end

local function script_path(script: string): string
	assert(script:match("^[A-Za-z0-9_%-]+%.py$"), "invalid Python script name")
	return "/py/" .. script
end

function runtime.ssh_args(host: string): { string }
	assert(remote_alias(host), "invalid SSH alias")
	local dir = assert(runtime.dir("local"), "local bootstrap required")
	local argv = { "/usr/bin/ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=6" }
	-- OpenSSH expands tokens and parses quoting even for a single -o argument.
	if dir:match("^/[%w_./%-]+$") then
		for _, option in ipairs({ "ControlMaster=auto", "ControlPersist=300", "ControlPath=" .. dir .. "/ssh-%C" }) do
			table.insert(argv, "-o")
			table.insert(argv, option)
		end
	else
		table.insert(argv, "-o")
		table.insert(argv, "ControlPath=none")
	end
	return argv
end

local probe = [=[
root=$(tern plugin dir </dev/null 2>/dev/null) || root=$("$HOME/.local/bin/tern" plugin dir </dev/null) || exit 1
case "$root" in /*) ;; *) exit 1 ;; esac
dir="$root/tern-delegate"
if [ -f "$dir.path" ]; then dir=$(sed 's/^[[:space:]]*//;s/[[:space:]]*$//' "$dir.path") || exit 1; fi
case "$dir" in /*) ;; *) exit 1 ;; esac
]=]

local function configured_python(host: string, discovering: boolean?): string?
	if discovering then return nil end
	local info = hosts[host]
	return info and info.python
end

function runtime.remote_command(host: string, script: string, args: { string }, discovering: boolean?): string
	assert(remote_alias(host), "invalid SSH alias")
	assert(runtime.dir("local"), "local bootstrap required")
	local config = route(host)
	local python = config.python or configured_python(host, discovering) or "python3"
	local dir = config.plugin_dir or ""
	local setup = probe
	if dir ~= "" then
		assert(absolute(dir), "invalid remote plugin directory")
		setup = "dir=" .. quote(dir) .. "\n"
	end
	local parts = { "exec", quote(python), "-B", '"$dir' .. script_path(script) .. '"' }
	for _, arg in ipairs(args) do table.insert(parts, quote(arg)) end
	return "exec /bin/sh -c " .. quote(setup .. table.concat(parts, " "))
end

function runtime.argv(host: string, script: string, args: { string }, discovering: boolean?): { string }
	if host ~= "local" then
		local argv = runtime.ssh_args(host)
		table.insert(argv, host)
		table.insert(argv, runtime.remote_command(host, script, args, discovering))
		return argv
	end
	local python = configured_python(host, discovering) or discoveryPython or "python3"
	local argv: { string } = { python, "-B", tern.plugin.dir .. script_path(script) }
	for _, arg in ipairs(args) do table.insert(argv, arg) end
	return argv
end

local function error_result(message: string): ProcessResult
	return { status = -1, stdout = "", stderr = message, timed_out = false }
end

local function launch(host: string, script: string, args: { string }, opts: ProcessOptions?, cb: Callback, discovering: boolean?)
	local options: ProcessOptions = opts and table.clone(opts) or {}
	if host ~= "local" then options.timeout_ms = math.max(options.timeout_ms or 0, 12000) end
	local ok, err = pcall(function()
		tern.process.run(runtime.argv(host, script, args, discovering), options, cb)
	end)
	if not ok then
		tern.timer(0, function(cx) cb(error_result(tostring(err)), cx) end)
	end
end

local function read_json(host: string, script: string, args: { string }, stdin: string, ready: Ready, fail: Failed, discovering: boolean?)
	launch(host, script, args, { stdin = stdin, timeout_ms = 8000 }, function(res, cx)
		local ok, result = pcall(tern.json.decode, res.stdout)
		if ok and type(result) == "table" and result.ok == false and type(result.error) == "string" then
			fail(result.error, cx)
		elseif res.status ~= 0 or not ok or type(result) ~= "table" or result.ok ~= true then
			local reason = res.stderr:sub(1, 400)
			if res.timed_out then reason = "timed out" end
			if reason == "" then reason = "invalid bootstrap response" end
			fail(host .. " " .. script .. ": " .. reason, cx)
		else
			ready(result, cx)
		end
	end, discovering)
end

local candidates = { "python3", "/opt/homebrew/bin/python3", "/usr/local/bin/python3", "/usr/bin/python3" }
local function discover(index: number, ready: () -> (), fail: Failed)
	local python = candidates[index]
	if not python then
		tern.timer(0, function(cx) fail("Python 3.10+ is required", cx) end)
		return
	end
	local ok = pcall(function()
		tern.process.run({ python, "-B", "-c", "import sys; sys.exit(sys.version_info < (3, 10))" },
			{ timeout_ms = 3000 }, function(res)
				if res.status == 0 then
					discoveryPython = python
					ready()
				else
					discover(index + 1, ready, fail)
				end
			end)
	end)
	if not ok then discover(index + 1, ready, fail) end
end

local function request(host: string, ready: Ready, fail: Failed)
	local config = route(host)
	read_json(host, "policy.py", {}, tern.json.encode({ op = "bootstrap" }), function(result, cx)
		local info: Info = {}
		update_display_metadata(info, result)
		if result.python and result.python ~= "auto" and result.python ~= "python3" then
			if not absolute(result.python) then fail("invalid Python path", cx) return end
			info.python = result.python
		end
		if host == "local" then
			info.remote_hosts = result.remote_hosts or {}
			if type(info.remote_hosts) ~= "table" then fail("invalid SSH configuration", cx) return end
			for name, entry in pairs(info.remote_hosts) do
				if type(name) ~= "string" or not remote_alias(name) or type(entry) ~= "table" then
					fail("invalid SSH configuration", cx)
					return
				end
			end
		end
		local function finish(reply: Info, next_cx: WindowCx?)
			if not absolute(reply.runtime_dir) then fail("invalid runtime directory", next_cx) return end
			if host ~= "local" and (not hosts["local"] or not same_route(config, route(host))) then
				fail("SSH configuration changed during bootstrap", next_cx)
				return
			end
			info.runtime_dir = reply.runtime_dir
			ready(info, next_cx)
		end
		if result.runtime_dir == nil then
			read_json(host, "delegate_transport.py", { "--print-runtime-dir" }, "", finish, fail)
		else
			finish(result, cx)
		end
	end, fail, true)
end

local function bootstrap_host(host: string, ready: Ready, fail: Failed)
	local waiter = { ready = ready, fail = fail }
	local active = pending[host]
	if active then table.insert(active, waiter) return end
	local waiters = { waiter }
	pending[host] = waiters
	local function finish(info: Info?, err: string?, cx: WindowCx?)
		pending[host] = nil
		if host == "local" then
			for alias in pairs(hosts) do
				if alias ~= "local" then
					if not info or not same_route(route(alias), info.remote_hosts[alias] or {}) then
						hosts[alias] = nil
					end
				end
			end
		end
		hosts[host] = info
		for _, w in ipairs(waiters) do
			local ok, problem = pcall(function()
				if info then w.ready(info, cx) else w.fail(err or "bootstrap failed", cx) end
			end)
			if not ok then tern.log.warn("tern-delegate bootstrap callback:", problem) end
		end
	end
	local function failed(message: string, cx: WindowCx?) finish(nil, message, cx) end
	local function start()
		request(host, function(info, cx) finish(info, nil, cx) end, failed)
	end
	if host == "local" and not discoveryPython then discover(1, start, failed) else start() end
end

function runtime.bootstrap(host: string, ready: Ready, fail: Failed)
	if host == "local" or pending[host] then
		bootstrap_host(host, ready, fail)
	elseif remote_alias(host) then
		bootstrap_host("local", function() bootstrap_host(host, ready, fail) end, fail)
	else
		tern.timer(0, function(cx) fail("invalid SSH alias", cx) end)
	end
end

function runtime.run(host: string, script: string, args: { string }, opts: ProcessOptions?, cb: Callback)
	local function start() launch(host, script, args, opts, cb) end
	local info = hosts[host]
	local base = hosts["local"]
	if info and base and not info.refresh and not base.refresh and not pending[host] and not pending["local"] then
		start()
	else
		runtime.bootstrap(host, start, function(message, cx) cb(error_result(message), cx) end)
	end
end

return runtime
