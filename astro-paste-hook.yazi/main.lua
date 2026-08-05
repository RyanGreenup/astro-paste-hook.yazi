-- astro-paste-hook.yazi
--
-- Detects whether the current directory sits inside an Astro project (that is,
-- some ancestor directory contains `astro.config.ts`) and runs a callback when
-- files are cut or pasted there.
--
-- Performance contract:
--   * Nothing is subscribed to `cd` or `hover`, so plain navigation never
--     touches the filesystem. The walk only runs on a cut/paste, which is rare.
--   * A single walk memoises the whole ancestor chain, so once any directory
--     under a project has been resolved, every other directory under it
--     resolves with at most one stat (its own marker check).
--   * The walk itself runs in the async context. The sync (UI) context only
--     ever does table lookups.
--   * Results expire after `ttl` seconds so a newly created or deleted
--     `astro.config.ts` is picked up without restarting Yazi.

local M = {}

local DEFAULTS = {
	marker = "astro.config.ts",
	ttl = 30,
	max_depth = 32,
	max_entries = 512,
	notify = true,
	dedup = 1,
}

-- An action prefixed with this is an observation of something that already
-- happened, so the plugin must NOT re-issue the underlying command. Without
-- this the `@yank` subscription would emit `yank`, which fires `@yank` again,
-- and the plugin would spin forever.
local OBSERVE = "observe-"

-- === path helpers (pure, no I/O) ==========================================

local function join(dir, name)
	if dir:sub(-1) == "/" then
		return dir .. name
	end
	return dir .. "/" .. name
end

-- Returns the parent of `path`, or nil once `path` is the filesystem root.
local function parent(path)
	if path == "/" or path == "" then
		return nil
	end
	local up = path:match("^(.*)/[^/]+/?$")
	if up == nil then
		return nil
	elseif up == "" then
		return "/"
	end
	return up
end

-- === core lookup (pure apart from the injected `io` table) =================

-- `env` is injected so the algorithm can be tested without Yazi:
--   env.exists(path) -> boolean      stat a candidate marker file
--   env.lookup(dir, now) -> hit, root   memo read; root is a string or false
--   env.store(chain, root, now)      memo write for every dir in `chain`
--   env.now() -> number              monotonic-ish seconds
--   env.opts                         resolved options table
--
-- Returns the project root as a string, or nil when `dir` is not inside one.
function M.find_root(dir, env)
	local opts = env.opts
	local now = env.now()

	local chain = {}
	local cur = dir
	local root = nil
	local conclusive = false

	while cur do
		local hit, cached = env.lookup(cur, now)
		if hit then
			-- `cached` is the resolved root, or false for "not in a project".
			root = cached or nil
			conclusive = true
			break
		end

		chain[#chain + 1] = cur
		if env.exists(join(cur, opts.marker)) then
			root = cur
			conclusive = true
			break
		end

		if #chain >= opts.max_depth then
			-- Bail out rather than walking an unbounded path on a slow mount.
			-- Deliberately not cached: it is a give-up, not a real answer.
			break
		end

		cur = parent(cur)
		if cur == nil then
			conclusive = true
		end
	end

	if conclusive and #chain > 0 then
		env.store(chain, root or false, now)
	end
	return root
end

-- === Yazi bindings =========================================================

local peek_opts = ya.sync(function(st)
	return st.opts or DEFAULTS
end)

local cache_lookup = ya.sync(function(st, dir, now)
	local entry = st.cache and st.cache[dir]
	if entry == nil then
		return false, nil
	end
	if now - entry.at > (st.opts or DEFAULTS).ttl then
		return false, nil
	end
	return true, entry.root
end)

local cache_store = ya.sync(function(st, chain, root, now)
	st.cache = st.cache or {}
	st.count = st.count or 0

	local limit = (st.opts or DEFAULTS).max_entries
	if st.count + #chain > limit then
		-- Cheapest safe eviction: drop everything. The cache refills lazily and
		-- this only happens after hundreds of distinct directories.
		st.cache, st.count = {}, 0
	end

	for _, dir in ipairs(chain) do
		if st.cache[dir] == nil then
			st.count = st.count + 1
		end
		st.cache[dir] = { root = root, at = now }
	end
end)

local current_cwd = ya.sync(function()
	return tostring(cx.active.current.cwd)
end)

local yanked_state = ya.sync(function()
	local urls = {}
	for _, url in pairs(cx.yanked) do
		urls[#urls + 1] = tostring(url)
	end
	return { cut = cx.yanked.is_cut, count = #urls, urls = urls }
end)

-- Runs the user callback in the sync context, where the function registered by
-- `setup()` actually lives. Callbacks must stay cheap.
local fire = ya.sync(function(st, ev)
	local opts = st.opts or DEFAULTS

	-- A cut-paste is seen twice: once by the keymap wrapper and once by the
	-- `move` event. Collapse repeats of the same action in the same project.
	local key = ev.action .. "\0" .. ev.root
	local now = ya.time()
	if st.last and st.last.key == key and now - st.last.at < opts.dedup then
		return
	end
	st.last = { key = key, at = now }

	if opts.notify then
		ya.notify {
			title = "astro-paste-hook",
			content = string.format("%s inside Astro project: %s", ev.action, ev.root),
			timeout = 3,
		}
	end
	ya.dbg(string.format("[astro-paste-hook] %s root=%s cwd=%s", ev.action, ev.root, ev.cwd))
	if st.on_astro then
		local ok, err = pcall(st.on_astro, ev)
		if not ok then
			ya.err("[astro-paste-hook] callback error: " .. tostring(err))
		end
	end
end)

-- The async side: the only place that touches the filesystem.
function M.check(action, extra)
	local cwd = current_cwd()
	local env = {
		opts = peek_opts(),
		now = function()
			return ya.time()
		end,
		exists = function(path)
			return fs.cha(Url(path)) ~= nil
		end,
		lookup = cache_lookup,
		store = cache_store,
	}

	local root = M.find_root(cwd, env)
	if root == nil then
		return nil
	end

	local ev = { action = action, cwd = cwd, root = root }
	if extra then
		for k, v in pairs(extra) do
			ev[k] = v
		end
	end
	fire(ev)
	return root
end

function M.entry(_, job)
	local raw = job.args[1] or "paste"
	local observing = raw:sub(1, #OBSERVE) == OBSERVE
	local action = observing and raw:sub(#OBSERVE + 1) or raw

	-- When used as a keymap wrapper, run the real command first so the plugin
	-- never adds latency to the operation the user asked for. When merely
	-- observing a DDS event, the command has already run: re-issuing it here
	-- would loop.
	if not observing then
		if action == "paste" then
			local args = {}
			if job.args.force then
				args.force = true
			end
			if job.args.follow then
				args.follow = true
			end
			ya.emit("paste", args)
		elseif action == "cut" then
			ya.emit("yank", { cut = true })
		end
	end

	M.check(action)
end

function M.setup(self, opts)
	opts = opts or {}

	local resolved = {}
	for k, v in pairs(DEFAULTS) do
		resolved[k] = v
	end
	for k, v in pairs(opts) do
		if k ~= "on_astro" then
			resolved[k] = v
		end
	end

	local st = self or {}
	st.opts = resolved
	st.on_astro = opts.on_astro
	st.cache = {}
	st.count = 0

	-- `@yank` fires on both copy and cut; `move` fires when a cut-paste
	-- actually relocates files. Neither fires during navigation, which is what
	-- keeps the day-to-day cost at zero.
	ps.sub("@yank", function()
		local y = yanked_state()
		if not y.cut or y.count == 0 then
			return
		end
		ya.emit("plugin", { "astro-paste-hook", OBSERVE .. "cut" })
	end)

	ps.sub("move", function()
		ya.emit("plugin", { "astro-paste-hook", OBSERVE .. "paste" })
	end)

	return st
end

return {
	setup = M.setup,
	entry = M.entry,
	-- Exposed for the test suite.
	find_root = M.find_root,
	check = M.check,
	_path = { join = join, parent = parent },
	_defaults = DEFAULTS,
	_cache = { lookup = cache_lookup, store = cache_store },
}
