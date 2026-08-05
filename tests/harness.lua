-- Minimal stand-in for the Yazi Lua API so main.lua can be loaded and driven
-- by plain luajit/lua. Everything the plugin touches is recorded so tests can
-- assert on filesystem traffic and on which events were subscribed.

local H = {}

H.state = {}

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
					return i,
						setmetatable({}, {
							__tostring = function()
								return u
							end,
						})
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

return H
