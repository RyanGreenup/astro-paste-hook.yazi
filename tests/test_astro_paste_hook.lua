-- Test suite for astro-paste-hook.yazi
--
-- Run with: lua tests/test_astro_paste_hook.lua   (or luajit)

local here = arg[0]:match("^(.*)/[^/]+$") or "."
package.path = here .. "/?.lua;" .. package.path

local H = require("harness")
H.plugin_path = here .. "/../astro-paste-hook.yazi/main.lua"

-- === tiny assertion framework =============================================

local passed, failed = 0, 0
local failures = {}

local function check(ok, msg)
	if ok then
		passed = passed + 1
	else
		failed = failed + 1
		failures[#failures + 1] = msg
	end
end

local function eq(actual, expected, msg)
	check(actual == expected, string.format("%s (expected %s, got %s)", msg, tostring(expected), tostring(actual)))
end

local function test(name, fn)
	local ok, err = pcall(fn)
	if not ok then
		failed = failed + 1
		failures[#failures + 1] = name .. ": raised " .. tostring(err)
	else
		io.write(".")
	end
end

-- === helpers ==============================================================

-- Builds the injected io table the pure lookup uses, backed by the harness.
local function make_io(plugin, overrides)
	local opts = {}
	for k, v in pairs(plugin._defaults) do
		opts[k] = v
	end
	for k, v in pairs(overrides or {}) do
		opts[k] = v
	end

	-- Use the plugin's *real* sync-backed cache, not a reimplementation. The
	-- harness makes ya.sync a passthrough onto H.state, so these are exactly
	-- the code paths that run inside Yazi.
	H.state.opts = opts
	H.state.cache = {}
	H.state.count = 0

	return {
		opts = opts,
		now = function()
			return H.clock
		end,
		exists = function(path)
			return _G.fs.cha(_G.Url(path)) ~= nil
		end,
		lookup = plugin._cache.lookup,
		store = plugin._cache.store,
	}
end

-- === path helpers =========================================================

test("parent() walks up to the filesystem root and stops", function()
	H.reset {}
	local p = H.load()._path
	eq(p.parent("/a/b/c"), "/a/b", "parent of nested dir")
	eq(p.parent("/a/b/"), "/a", "parent tolerates a trailing slash")
	eq(p.parent("/a"), "/", "parent of a top-level dir is root")
	eq(p.parent("/"), nil, "parent of root is nil")
	eq(p.join("/a/b", "astro.config.ts"), "/a/b/astro.config.ts", "join")
	eq(p.join("/", "astro.config.ts"), "/astro.config.ts", "join at root")
end)

-- === core detection =======================================================

test("finds astro.config.ts in an ancestor directory", function()
	H.reset { files = { ["/proj/astro.config.ts"] = true } }
	local plugin = H.load()
	local root = plugin.find_root("/proj/src/pages/blog", make_io(plugin))
	eq(root, "/proj", "resolves the project root from a deep subdirectory")
end)

test("detects the marker in the directory itself", function()
	H.reset { files = { ["/proj/astro.config.ts"] = true } }
	local plugin = H.load()
	eq(plugin.find_root("/proj", make_io(plugin)), "/proj", "root dir resolves to itself")
end)

test("returns nil when no ancestor has the marker", function()
	H.reset { files = { ["/elsewhere/astro.config.ts"] = true } }
	local plugin = H.load()
	eq(plugin.find_root("/home/ryan/notes", make_io(plugin)), nil, "unrelated tree is not a project")
end)

test("does not match a marker in a sibling or child directory", function()
	H.reset { files = { ["/proj/sub/astro.config.ts"] = true } }
	local plugin = H.load()
	eq(plugin.find_root("/proj", make_io(plugin)), nil, "only ancestors count")
end)

-- === performance: this is the part the requirement is about ===============

test("PERF: a repeat lookup from the same directory does zero filesystem work", function()
	H.reset { files = { ["/proj/astro.config.ts"] = true } }
	local plugin = H.load()
	local io = make_io(plugin)

	plugin.find_root("/proj/src/pages", io)
	local after_first = H.stats
	check(after_first > 0, "first lookup must actually stat something")

	H.stats = 0
	eq(plugin.find_root("/proj/src/pages", io), "/proj", "cached lookup still correct")
	eq(H.stats, 0, "second lookup performs no stat calls")
end)

test("PERF: one walk memoises the whole ancestor chain", function()
	H.reset { files = { ["/proj/astro.config.ts"] = true } }
	local plugin = H.load()
	local io = make_io(plugin)

	plugin.find_root("/proj/a/b/c/d", io)

	-- Every ancestor visited during that walk is now warm.
	for _, dir in ipairs { "/proj/a/b/c/d", "/proj/a/b/c", "/proj/a/b", "/proj/a", "/proj" } do
		H.stats = 0
		eq(plugin.find_root(dir, io), "/proj", "ancestor " .. dir .. " resolves")
		eq(H.stats, 0, "ancestor " .. dir .. " needs no stat after the first walk")
	end

	-- A brand new sibling only needs to check its own marker before hitting the
	-- warm parent entry.
	H.stats = 0
	eq(plugin.find_root("/proj/a/b/c/other", io), "/proj", "new sibling resolves")
	eq(H.stats, 1, "new sibling costs exactly one stat")
end)

test("PERF: negative results are cached too", function()
	H.reset { files = {} }
	local plugin = H.load()
	local io = make_io(plugin)

	eq(plugin.find_root("/home/ryan/notes", io), nil, "not a project")
	check(H.stats > 0, "first negative lookup stats the chain")

	H.stats = 0
	eq(plugin.find_root("/home/ryan/notes", io), nil, "still not a project")
	eq(H.stats, 0, "repeated negative lookup performs no stat calls")
end)

test("PERF: the walk is bounded by max_depth", function()
	H.reset { files = {} }
	local plugin = H.load()
	local io = make_io(plugin, { max_depth = 4 })

	local deep = "/a/b/c/d/e/f/g/h/i/j/k"
	eq(plugin.find_root(deep, io), nil, "gives up rather than walking forever")
	eq(H.stats, 4, "stat calls are capped at max_depth")

	-- A give-up is not a real answer, so it must not be cached as a negative.
	H.stats = 0
	plugin.find_root(deep, io)
	eq(H.stats, 4, "an aborted walk is not cached as a false negative")
end)

test("PERF: the cache is bounded and stays correct after eviction", function()
	H.reset { files = { ["/proj/astro.config.ts"] = true } }
	local plugin = H.load()
	local io = make_io(plugin, { max_entries = 8 })

	for i = 1, 50 do
		eq(plugin.find_root("/proj/dir" .. i, io), "/proj", "lookup " .. i .. " stays correct")
	end

	local n = 0
	for _ in pairs(H.state.cache) do
		n = n + 1
	end
	check(n <= 8, "cache never exceeds max_entries (got " .. n .. ")")
end)

test("PERF: cached entries expire after ttl", function()
	H.reset { files = {} }
	local plugin = H.load()
	local io = make_io(plugin, { ttl = 30 })

	plugin.find_root("/proj/src", io)
	H.stats = 0

	H.clock = H.clock + 10
	plugin.find_root("/proj/src", io)
	eq(H.stats, 0, "still cached inside the ttl window")

	H.clock = H.clock + 100
	H.files["/proj/astro.config.ts"] = true
	eq(plugin.find_root("/proj/src", io), "/proj", "a newly created config is picked up after the ttl")
	check(H.stats > 0, "expired entry is re-checked")
end)

test("PERF: setup subscribes only to cut/paste events, never to cd or hover", function()
	H.reset {}
	local plugin = H.load()
	plugin.setup({}, {})

	local kinds = {}
	for k in pairs(H.subs) do
		kinds[#kinds + 1] = k
	end
	table.sort(kinds)
	eq(table.concat(kinds, ","), "@yank,move", "subscribed kinds")
	eq(H.subs["cd"], nil, "no cd subscription: navigation stays free")
	eq(H.subs["hover"], nil, "no hover subscription: cursor movement stays free")

	-- Merely navigating must not cause any filesystem work.
	eq(H.stats, 0, "setup itself performs no stat calls")
end)

-- === end to end behaviour =================================================

test("check() fires the callback with the project root when inside a project", function()
	H.reset { files = { ["/proj/astro.config.ts"] = true }, cwd = "/proj/src/pages" }
	local plugin = H.load()

	local seen = {}
	plugin.setup(H.state, {
		on_astro = function(ev)
			seen[#seen + 1] = ev
		end,
	})

	local root = plugin.check("paste")
	eq(root, "/proj", "check returns the root")
	eq(#seen, 1, "callback fired once")
	eq(seen[1].action, "paste", "callback received the action")
	eq(seen[1].root, "/proj", "callback received the root")
	eq(seen[1].cwd, "/proj/src/pages", "callback received the cwd")
	eq(#H.notifications, 1, "a notification was raised")
end)

test("check() does not fire the callback outside an Astro project", function()
	H.reset { files = {}, cwd = "/home/ryan/notes" }
	local plugin = H.load()

	local fired = 0
	plugin.setup(H.state, {
		on_astro = function()
			fired = fired + 1
		end,
	})

	eq(plugin.check("paste"), nil, "no root outside a project")
	eq(fired, 0, "callback not fired")
	eq(#H.notifications, 0, "no notification raised")
end)

test("check() reports cut and paste as distinct actions", function()
	H.reset { files = { ["/proj/astro.config.ts"] = true }, cwd = "/proj" }
	local plugin = H.load()

	local actions = {}
	plugin.setup(H.state, {
		on_astro = function(ev)
			actions[#actions + 1] = ev.action
		end,
	})

	plugin.check("cut")
	plugin.check("paste")
	eq(table.concat(actions, ","), "cut,paste", "both actions reach the callback")
end)

test("the move subscription defers work to the async context", function()
	H.reset { files = { ["/proj/astro.config.ts"] = true }, cwd = "/proj" }
	local plugin = H.load()
	plugin.setup(H.state, {})

	H.subs["move"]({})

	eq(H.stats, 0, "the sync DDS callback performs no filesystem work")
	eq(#H.emits, 1, "it emits a plugin call instead")
	eq(H.emits[1].cmd, "plugin", "emitted command")
	eq(H.emits[1].args[1], "astro-paste-hook", "emitted plugin name")
	eq(H.emits[1].args[2], "observe-paste", "emitted action is an observation, not a command")
end)

test("the @yank subscription ignores copies and reacts to cuts", function()
	H.reset {
		files = { ["/proj/astro.config.ts"] = true },
		cwd = "/proj",
		yanked = { cut = false, urls = { "/proj/a.md" } },
	}
	local plugin = H.load()
	plugin.setup(H.state, {})

	H.subs["@yank"]({})
	eq(#H.emits, 0, "a copy does not trigger the hook")

	H.reset {
		files = { ["/proj/astro.config.ts"] = true },
		cwd = "/proj",
		yanked = { cut = true, urls = { "/proj/a.md" } },
	}
	plugin = H.load()
	plugin.setup(H.state, {})

	H.subs["@yank"]({})
	eq(#H.emits, 1, "a cut triggers the hook")
	eq(H.emits[1].args[2], "observe-cut", "emitted action is an observation, not a command")
	eq(H.stats, 0, "the sync DDS callback performs no filesystem work")
end)

test("entry() runs the real command before doing any of its own work", function()
	H.reset { files = { ["/proj/astro.config.ts"] = true }, cwd = "/proj" }
	local plugin = H.load()
	plugin.setup(H.state, {})

	plugin.entry(nil, { args = { "paste" } })
	eq(H.emits[1].cmd, "paste", "paste is forwarded first")

	H.reset { files = { ["/proj/astro.config.ts"] = true }, cwd = "/proj" }
	plugin = H.load()
	plugin.setup(H.state, {})
	plugin.entry(nil, { args = { "cut" } })
	eq(H.emits[1].cmd, "yank", "cut is forwarded as yank")
	eq(H.emits[1].args.cut, true, "with --cut")
end)

-- Regression: the @yank subscription used to emit "cut", which entry() then
-- forwarded as a fresh `yank` command, which fired @yank again, forever.
test("REGRESSION: observing a DDS event never re-issues the command", function()
	H.reset {
		files = { ["/proj/astro.config.ts"] = true },
		cwd = "/proj",
		yanked = { cut = true, urls = { "/proj/a.md" } },
	}
	local plugin = H.load()
	plugin.setup(H.state, {})

	-- Feed the DDS callback's own emit straight back into entry(), which is
	-- exactly what Yazi does, and check the loop does not re-arm.
	H.subs["@yank"]({})
	eq(#H.emits, 1, "the subscription emitted one plugin call")
	local action = H.emits[1].args[2]

	H.emits = {}
	plugin.entry(nil, { args = { action } })

	for _, e in ipairs(H.emits) do
		check(e.cmd ~= "yank", "entry must not re-emit yank while observing")
		check(e.cmd ~= "paste", "entry must not re-emit paste while observing")
		check(e.cmd ~= "plugin", "entry must not re-emit itself while observing")
	end
	eq(#H.emits, 0, "observing emits no commands at all")
end)

test("REGRESSION: the move subscription does not re-issue paste", function()
	H.reset { files = { ["/proj/astro.config.ts"] = true }, cwd = "/proj" }
	local plugin = H.load()
	plugin.setup(H.state, {})

	H.subs["move"]({})
	local action = H.emits[1].args[2]

	H.emits = {}
	plugin.entry(nil, { args = { action } })
	eq(#H.emits, 0, "observing a move emits no further commands")
end)

test("observed events still reach the callback under their plain name", function()
	H.reset { files = { ["/proj/astro.config.ts"] = true }, cwd = "/proj" }
	local plugin = H.load()

	local actions = {}
	plugin.setup(H.state, {
		dedup = 0,
		on_astro = function(ev)
			actions[#actions + 1] = ev.action
		end,
	})

	plugin.entry(nil, { args = { "observe-cut" } })
	plugin.entry(nil, { args = { "observe-paste" } })
	eq(table.concat(actions, ","), "cut,paste", "the observe- prefix is stripped for the callback")
end)

test("a cut-paste seen by both the wrapper and the move event fires once", function()
	H.reset { files = { ["/proj/astro.config.ts"] = true }, cwd = "/proj" }
	local plugin = H.load()

	local fired = 0
	plugin.setup(H.state, {
		on_astro = function()
			fired = fired + 1
		end,
	})

	plugin.check("paste") -- keymap wrapper
	plugin.check("paste") -- the move event for the same operation
	eq(fired, 1, "duplicate notifications are collapsed")

	H.clock = H.clock + 60
	plugin.check("paste")
	eq(fired, 2, "a genuinely later paste still fires")
end)

test("a throwing user callback does not break the plugin", function()
	H.reset { files = { ["/proj/astro.config.ts"] = true }, cwd = "/proj" }
	local plugin = H.load()
	plugin.setup(H.state, {
		on_astro = function()
			error("boom")
		end,
	})

	local ok = pcall(plugin.check, "paste")
	check(ok, "check survived a failing callback")
end)

test("a custom marker filename is honoured", function()
	H.reset { files = { ["/proj/astro.config.mjs"] = true } }
	local plugin = H.load()
	local io = make_io(plugin, { marker = "astro.config.mjs" })
	eq(plugin.find_root("/proj/src", io), "/proj", "custom marker resolves")
end)

-- === report ===============================================================

io.write("\n")
if failed == 0 then
	print(string.format("ok: %d assertions passed", passed))
	os.exit(0)
else
	print(string.format("FAILED: %d passed, %d failed", passed, failed))
	for _, f in ipairs(failures) do
		print("  - " .. f)
	end
	os.exit(1)
end
