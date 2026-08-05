-- astro-paste-hook.yazi
--
-- Keeps Astro Starlight links correct when documents are moved, renamed or
-- bulk-renamed inside Yazi, and warns about inbound links when one is removed.
--
-- Design:
--   * Yazi performs the move; this plugin only repairs the links afterwards.
--     The DDS events report the real source and destination, so there is no
--     need to intercept anything and no need to reimplement Yazi's overwrite
--     prompts, cross-filesystem copies or multi-select semantics.
--   * All filesystem work and the child process live in the async context. The
--     sync (UI) context only ever does table lookups and string conversions.
--
-- Performance contract:
--   * Nothing is subscribed to `cd` or `hover`, so plain navigation never
--     touches the filesystem.
--   * A single walk memoises the whole ancestor chain, so once any directory
--     under a project has been resolved, every other directory under it
--     resolves with at most one stat (its own marker check).
--   * Irrelevant paths are filtered out in Lua before the CLI is spawned, so
--     moving files outside a docs tree costs nothing beyond the root lookup.
--   * Results expire after `ttl` seconds so a newly created or deleted
--     `astro.config.*` is picked up without restarting Yazi.

local M = {}

local DEFAULTS = {
	-- Any one of these marks a project root.
	markers = { "astro.config.ts", "astro.config.mjs", "astro.config.js", "astro.config.mts" },
	-- Starlight content collection root, relative to the project root.
	content = "src/content/docs",
	ttl = 30,
	max_depth = 32,
	max_entries = 512,
	notify = true,
	dedup = 1,
	-- Command used to run the bundle. `cmd` defaults to the bundle shipped
	-- next to this file.
	bun = "bun",
	cmd = nil,
	-- Which events repair links. `delete`/`trash` only ever report.
	events = { move = true, rename = true, bulk = true, delete = true, trash = true },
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

-- Strips the final component, so a file path yields the directory holding it.
local function dirname(path)
	return parent(path) or "/"
end

-- True when `path` is `dir` itself or sits underneath it.
local function is_within(dir, path)
	if path == dir then
		return true
	end
	local prefix = dir:sub(-1) == "/" and dir or dir .. "/"
	return path:sub(1, #prefix) == prefix
end

local function is_document(path)
	return path:match("%.mdx?$") ~= nil
end

-- A path with no extension in its last component may well be a directory. The
-- CLI resolves the ambiguity properly; this only avoids spawning it for things
-- that are obviously not documents, such as `logo.png`.
local function may_be_document(path)
	if is_document(path) then
		return true
	end
	local last = path:match("[^/]+$") or ""
	return last:match("%.") == nil
end

-- === core lookup (pure apart from the injected `io` table) =================

-- `io` is injected so the algorithm can be tested without Yazi:
--   io.exists(path) -> boolean      stat a candidate marker file
--   io.lookup(dir, now) -> hit, root   memo read; root is a string or false
--   io.store(chain, root, now)      memo write for every dir in `chain`
--   io.now() -> number              monotonic-ish seconds
--   io.opts                         resolved options table
--
-- Returns the project root as a string, or nil when `dir` is not inside one.
function M.find_root(dir, io)
	local opts = io.opts
	local now = io.now()

	local chain = {}
	local cur = dir
	local root = nil
	local conclusive = false

	while cur do
		local hit, cached = io.lookup(cur, now)
		if hit then
			-- `cached` is the resolved root, or false for "not in a project".
			root = cached or nil
			conclusive = true
			break
		end

		chain[#chain + 1] = cur
		for _, marker in ipairs(opts.markers) do
			if io.exists(join(cur, marker)) then
				root = cur
				conclusive = true
				break
			end
		end
		if conclusive then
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
		io.store(chain, root or false, now)
	end
	return root
end

-- === porcelain parsing (pure) =============================================

local UNESCAPE = { n = "\n", t = "\t", r = "\r" }

local function unescape(field)
	return (field:gsub("\\(.)", function(char)
		return UNESCAPE[char] or char
	end))
end

-- Splits one tab-separated record. `[^\t]*` keeps empty fields, and the
-- appended tab stops the final field being dropped.
local function parse_record(line)
	local fields = {}
	for field in (line .. "\t"):gmatch("([^\t]*)\t") do
		fields[#fields + 1] = unescape(field)
	end
	local kind = table.remove(fields, 1)
	return kind, fields
end

-- Reduces the record stream to what the notification needs. Unknown record
-- kinds are ignored on purpose, so new ones are not a breaking change.
function M.parse_output(text)
	local report = { edits = 0, refs = 0, files = 0, scanned = 0, skipped = 0, error = nil }
	for line in (text or ""):gmatch("[^\n]+") do
		local kind, fields = parse_record(line)
		if kind == "edit" then
			report.edits = report.edits + 1
		elseif kind == "ref" then
			report.refs = report.refs + 1
		elseif kind == "skip" then
			report.skipped = report.skipped + 1
		elseif kind == "summary" then
			report.scanned = tonumber(fields[1]) or 0
			report.files = tonumber(fields[2]) or 0
		elseif kind == "error" then
			report.error = fields[2] or "unknown error"
		end
	end
	return report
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

-- The DDS callbacks run in the sync context, where doing real work would block
-- the UI. They only stringify the payload and queue it; the async entry drains
-- the queue.
local push_batch = ya.sync(function(st, batch)
	st.pending = st.pending or {}
	st.pending[#st.pending + 1] = batch
end)

local drain_batches = ya.sync(function(st)
	local pending = st.pending or {}
	st.pending = {}
	return pending
end)

-- Runs the user callback in the sync context, where the function registered by
-- `setup()` actually lives. Callbacks must stay cheap.
local fire = ya.sync(function(st, ev)
	local opts = st.opts or DEFAULTS

	-- A cut-paste is seen twice: once by the keymap wrapper and once by the
	-- `move` event. Collapse repeats of the same action on the same payload.
	-- The payload must be part of the key: two genuinely different batches
	-- inside the window are not duplicates, and dropping one would leave its
	-- links unrepaired.
	local key = ev.action .. "\0" .. ev.root .. "\0" .. (ev.digest or "")
	local now = ya.time()
	if st.last and st.last.key == key and now - st.last.at < opts.dedup then
		return false
	end
	st.last = { key = key, at = now }

	ya.dbg(string.format("[astro-paste-hook] %s root=%s cwd=%s", ev.action, ev.root, ev.cwd or "?"))
	if st.on_astro then
		local ok, err = pcall(st.on_astro, ev)
		if not ok then
			ya.err("[astro-paste-hook] callback error: " .. tostring(err))
		end
	end
	return true
end)

local function notify(content, level)
	ya.notify {
		title = "astro-paste-hook",
		content = content,
		level = level or "info",
		timeout = 4,
	}
end

-- === the async side: the only place that touches the filesystem ============

local function make_io(opts)
	return {
		opts = opts,
		now = function()
			return ya.time()
		end,
		exists = function(path)
			return fs.cha(Url(path)) ~= nil
		end,
		lookup = cache_lookup,
		store = cache_store,
	}
end

-- Resolves the project root for a batch from the paths that actually moved,
-- not from the current directory: a paste can land in another tab, and a moved
-- directory need not be anywhere near the cwd.
local function root_for(paths, io)
	for _, path in ipairs(paths) do
		local root = M.find_root(dirname(path), io)
		if root then
			return root
		end
	end
	return nil
end

local PLUGIN_DIR = "astro-paste-hook.yazi"
local BUNDLE = "bin/astro-links.mjs"

-- Path to the bundled CLI, resolved next to this file.
--
-- `debug` is not guaranteed to exist in Yazi's Lua, so fall back to the
-- configuration directory rather than erroring. Setting `cmd` in setup()
-- bypasses all of this.
function M.default_cmd(env)
	env = env or os.getenv

	local ok, info = pcall(function()
		return debug.getinfo(1, "S")
	end)
	if ok and info and type(info.source) == "string" and info.source:sub(1, 1) == "@" then
		return join(dirname(info.source:sub(2)), BUNDLE)
	end

	local config = env("YAZI_CONFIG_HOME")
	if config == nil or config == "" then
		local xdg = env("XDG_CONFIG_HOME")
		if xdg == nil or xdg == "" then
			xdg = join(env("HOME") or "", ".config")
		end
		config = join(xdg, "yazi")
	end
	return join(join(config, "plugins"), join(PLUGIN_DIR, BUNDLE))
end

-- Runs the bundled CLI. Pairs go over stdin as NUL-separated tokens because
-- paths may contain spaces, tabs and newlines, and a bulk rename can be large.
local function run_cli(opts, args, stdin)
	local cmd = Command(opts.bun):arg(opts.cmd or M.default_cmd())
	for _, arg in ipairs(args) do
		cmd = cmd:arg(arg)
	end

	local child, err = cmd
		:stdin(stdin and Command.PIPED or Command.NULL)
		:stdout(Command.PIPED)
		:stderr(Command.PIPED)
		:spawn()

	if not child then
		return nil, tostring(err)
	end
	if stdin then
		child:write_all(stdin)
		child:flush()
	end

	local output, wait_err = child:wait_with_output()
	if not output then
		return nil, tostring(wait_err)
	end
	return output, nil
end

-- Builds the NUL-separated payload the CLI reads from stdin.
local function nul_join(tokens)
	return table.concat(tokens, "\0") .. "\0"
end

local function plural(count)
	return count == 1 and "" or "s"
end

-- Repairs links for a batch of moves that already happened.
function M.relink(pairs_, opts)
	local paths = {}
	for _, pair in ipairs(pairs_) do
		paths[#paths + 1] = pair.to
		paths[#paths + 1] = pair.from
	end

	local io = make_io(opts)
	local root = root_for(paths, io)
	if root == nil then
		return nil
	end

	local content = join(root, opts.content)
	if not io.exists(content) then
		return nil
	end

	-- Yazi reports every move it performs, so most batches have nothing to do
	-- with the docs. Filtering here keeps unrelated file operations free.
	local tokens, kept, left_root = {}, 0, 0
	for _, pair in ipairs(pairs_) do
		local from_in = is_within(content, pair.from)
		local to_in = is_within(content, pair.to)
		if from_in and to_in and may_be_document(pair.to) then
			tokens[#tokens + 1] = pair.from
			tokens[#tokens + 1] = pair.to
			kept = kept + 1
		elseif from_in and not to_in then
			left_root = left_root + 1
		end
	end

	if kept == 0 then
		if left_root > 0 and opts.notify then
			notify(
				string.format(
					"%d document%s left the content root; inbound links cannot be repaired",
					left_root,
					plural(left_root)
				),
				"warn"
			)
		end
		return root
	end

	local ev = {
		action = "relink",
		root = root,
		content = content,
		digest = table.concat(tokens, "|"),
		pairs = pairs_,
	}
	if not fire(ev) then
		return root
	end

	local output, err =
		run_cli(opts, { "relink", "--pairs0", "--porcelain", "--root", content }, nul_join(tokens))
	if not output then
		notify("Could not run astro-links: " .. tostring(err), "error")
		return root
	end

	local report = M.parse_output(output.stdout)
	if report.error == nil and output.status and not output.status.success then
		report.error = (output.stderr ~= "" and output.stderr) or "non-zero exit"
	end

	if opts.notify then
		if report.error then
			notify("Link update failed: " .. report.error, "error")
		elseif report.edits == 0 then
			notify(string.format("No links needed updating (%d files scanned)", report.scanned))
		else
			notify(
				string.format(
					"Updated %d link%s in %d file%s",
					report.edits,
					plural(report.edits),
					report.files,
					plural(report.files)
				)
			)
		end
	end
	return root
end

-- Reports inbound links to documents that were removed. Never writes.
function M.report_removed(paths, opts)
	local io = make_io(opts)
	local root = root_for(paths, io)
	if root == nil then
		return nil
	end

	local content = join(root, opts.content)
	if not io.exists(content) then
		return nil
	end

	local targets = {}
	for _, path in ipairs(paths) do
		if is_within(content, path) and may_be_document(path) then
			targets[#targets + 1] = path
		end
	end
	if #targets == 0 then
		return root
	end

	local ev = {
		action = "removed",
		root = root,
		content = content,
		digest = table.concat(targets, "|"),
		paths = targets,
	}
	if not fire(ev) then
		return root
	end

	local output, err =
		run_cli(opts, { "referrers", "--paths0", "--porcelain", "--root", content }, nul_join(targets))
	if not output then
		notify("Could not run astro-links: " .. tostring(err), "error")
		return root
	end

	local report = M.parse_output(output.stdout)
	if opts.notify and report.refs > 0 then
		notify(
			string.format(
				"%d link%s still point to the removed page%s",
				report.refs,
				plural(report.refs),
				plural(#targets)
			),
			"warn"
		)
	end
	return root
end

-- Kept for backwards compatibility: reports a cut/paste inside a project.
function M.check(action, extra)
	local opts = peek_opts()
	local cwd = current_cwd()
	local root = M.find_root(cwd, make_io(opts))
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

	if action == "drain" then
		local opts = peek_opts()
		for _, batch in ipairs(drain_batches()) do
			if batch.kind == "removed" then
				M.report_removed(batch.paths, opts)
			else
				M.relink(batch.pairs, opts)
			end
		end
		return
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
	-- A single `marker` string stays supported.
	if type(resolved.markers) == "string" then
		resolved.markers = { resolved.markers }
	end
	if opts.marker then
		resolved.markers = { opts.marker }
	end

	local st = self or {}
	st.opts = resolved
	st.on_astro = opts.on_astro
	st.cache = {}
	st.count = 0
	st.pending = {}

	local events = resolved.events or DEFAULTS.events

	local function queue(batch)
		push_batch(batch)
		ya.emit("plugin", { "astro-paste-hook", OBSERVE .. "drain" })
	end

	-- None of these fire during navigation, which is what keeps the day-to-day
	-- cost at zero.
	if events.move ~= false then
		ps.sub("move", function(body)
			local moved = {}
			for _, item in ipairs((body or {}).items or {}) do
				moved[#moved + 1] = { from = tostring(item.from), to = tostring(item.to) }
			end
			if #moved > 0 then
				queue { kind = "relink", pairs = moved }
			end
		end)
	end

	if events.rename ~= false then
		ps.sub("rename", function(body)
			if body and body.from and body.to then
				queue {
					kind = "relink",
					pairs = { { from = tostring(body.from), to = tostring(body.to) } },
				}
			end
		end)
	end

	if events.bulk ~= false then
		ps.sub("bulk", function(body)
			local moved = {}
			for from, to in pairs(body or {}) do
				moved[#moved + 1] = { from = tostring(from), to = tostring(to) }
			end
			if #moved > 0 then
				queue { kind = "relink", pairs = moved }
			end
		end)
	end

	local function removal(body)
		local paths = {}
		for _, url in ipairs((body or {}).urls or {}) do
			paths[#paths + 1] = tostring(url)
		end
		if #paths > 0 then
			queue { kind = "removed", paths = paths }
		end
	end

	if events.delete ~= false then
		ps.sub("delete", removal)
	end
	if events.trash ~= false then
		ps.sub("trash", removal)
	end

	-- `@yank` fires on both copy and cut. It repairs nothing on its own; it is
	-- kept so an `on_astro` callback still sees cuts.
	ps.sub("@yank", function()
		local y = yanked_state()
		if not y.cut or y.count == 0 then
			return
		end
		ya.emit("plugin", { "astro-paste-hook", OBSERVE .. "cut" })
	end)

	return st
end

return {
	setup = M.setup,
	entry = M.entry,
	-- Exposed for the test suite.
	find_root = M.find_root,
	check = M.check,
	relink = M.relink,
	report_removed = M.report_removed,
	parse_output = M.parse_output,
	default_cmd = M.default_cmd,
	_path = { join = join, parent = parent, dirname = dirname, is_within = is_within },
	_defaults = DEFAULTS,
	_cache = { lookup = cache_lookup, store = cache_store },
}
