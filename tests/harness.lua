-- Minimal stand-in for the Yazi Lua API so main.lua can be loaded and driven
-- by plain luajit/lua. Everything the plugin touches is recorded so tests can
-- assert on filesystem traffic, on which events were subscribed, and on how the
-- external CLI was invoked.

local H = {}

H.state = {}

-- Builds a stand-in for Yazi's Url userdata: the plugin only ever calls
-- tostring() on these.
function H.url(path)
	return setmetatable({}, {
		__tostring = function()
			return path
		end,
	})
end

function H.reset(opts)
	opts = opts or {}

	H.files = opts.files or {} -- set of existing paths
	H.cwd = opts.cwd or "/"
	H.clock = opts.clock or 1000
	H.stats = 0 -- number of fs.cha calls
	H.stat_log = {}
	H.notifications = {}
	H.logs = {}
	H.emits = {}
	H.subs = {}
	H.yanked = opts.yanked or { cut = false, urls = {} }

	-- Recorded child processes, and the canned result the next spawn returns.
	H.commands = {}
	H.spawn_result = opts.spawn_result or { stdout = "", stderr = "", success = true }

	H.state = {}

	_G.ya = {
		sync = function(fn)
			return function(...)
				return fn(H.state, ...)
			end
		end,
		time = function()
			return H.clock
		end,
		emit = function(cmd, args)
			H.emits[#H.emits + 1] = { cmd = cmd, args = args }
		end,
		notify = function(t)
			H.notifications[#H.notifications + 1] = t
		end,
		dbg = function(msg)
			H.logs[#H.logs + 1] = msg
		end,
		err = function(msg)
			H.logs[#H.logs + 1] = msg
		end,
	}

	_G.Url = function(path)
		return { path = path, __url = true }
	end

	_G.fs = {
		cha = function(url)
			H.stats = H.stats + 1
			H.stat_log[#H.stat_log + 1] = url.path
			if H.files[url.path] then
				return { len = 0 }
			end
			return nil
		end,
	}

	-- Command builder stand-in. Records the argv and the bytes written to stdin,
	-- then hands back whatever H.spawn_result says.
	local Command = {}
	Command.PIPED = "piped"
	Command.NULL = "null"
	setmetatable(Command, {
		__call = function(_, program)
			local record = { program = program, args = {}, stdin = nil }
			H.commands[#H.commands + 1] = record

			local builder = {}
			function builder:arg(value)
				record.args[#record.args + 1] = value
				return self
			end
			function builder:stdin(mode)
				record.stdin_mode = mode
				return self
			end
			function builder:stdout(mode)
				record.stdout_mode = mode
				return self
			end
			function builder:stderr(mode)
				record.stderr_mode = mode
				return self
			end
			function builder:spawn()
				if H.spawn_result.spawn_error then
					return nil, H.spawn_result.spawn_error
				end
				local child = {}
				function child:write_all(data)
					record.stdin = (record.stdin or "") .. data
				end
				function child:flush() end
				function child:wait_with_output()
					return {
						stdout = H.spawn_result.stdout or "",
						stderr = H.spawn_result.stderr or "",
						status = { success = H.spawn_result.success ~= false },
					}, nil
				end
				return child, nil
			end
			return builder
		end,
	})
	_G.Command = Command

	_G.ps = {
		sub = function(kind, cb)
			H.subs[kind] = cb
		end,
		unsub = function(kind)
			H.subs[kind] = nil
		end,
	}

	_G.cx = {
		active = {
			current = {
				cwd = setmetatable({}, {
					__tostring = function()
						return H.cwd
					end,
				}),
			},
		},
		yanked = setmetatable({
			is_cut = H.yanked.cut,
		}, {
			__pairs = function(t)
				local i = 0
				return function()
					i = i + 1
					local u = H.yanked.urls[i]
					if u == nil then
						return nil
					end
					return i, H.url(u)
				end,
					t
			end,
		}),
	}
end

-- Loads a fresh copy of the plugin against the current stubs.
function H.load()
	package.loaded["main"] = nil
	local chunk = assert(loadfile(H.plugin_path))
	return chunk()
end

-- The argv of the nth recorded command, program included.
function H.command_argv(index)
	local record = H.commands[index or 1]
	if record == nil then
		return nil
	end
	local argv = { record.program }
	for _, arg in ipairs(record.args) do
		argv[#argv + 1] = arg
	end
	return argv
end

-- True when the nth recorded command contains `needle` in its argv.
function H.command_has(index, needle)
	local argv = H.command_argv(index) or {}
	for _, arg in ipairs(argv) do
		if arg == needle then
			return true
		end
	end
	return false
end

return H
