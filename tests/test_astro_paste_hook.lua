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

-- The default marker list length: each unresolved directory costs this many
-- stats, since every candidate has to be ruled out.
local MARKERS = 4

-- A project with a Starlight content root, ready for the relink tests.
local function project_files(extra)
	local files = {
		["/proj/astro.config.ts"] = true,
		["/proj/src/content/docs"] = true,
	}
	for _, path in ipairs(extra or {}) do
		files[path] = true
	end
	return files
end

-- Loads the plugin, runs setup, and hands back the resolved options table.
local function setup(plugin, opts)
	plugin.setup(H.state, opts or {})
	return H.state.opts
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

test("dirname() and is_within() classify paths", function()
	H.reset {}
	local p = H.load()._path
	eq(p.dirname("/a/b/c.md"), "/a/b", "dirname of a file")
	eq(p.dirname("/a"), "/", "dirname at the top level")
	check(p.is_within("/a/b", "/a/b/c.md"), "a child is within")
	check(p.is_within("/a/b", "/a/b"), "a directory is within itself")
	check(not p.is_within("/a/b", "/a/bc.md"), "a sibling sharing a prefix is not within")
	check(not p.is_within("/a/b", "/a"), "a parent is not within")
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

test("any of the default astro.config extensions marks a root", function()
	for _, marker in ipairs { "astro.config.ts", "astro.config.mjs", "astro.config.js", "astro.config.mts" } do
		H.reset { files = { ["/proj/" .. marker] = true } }
		local plugin = H.load()
		eq(plugin.find_root("/proj/src", make_io(plugin)), "/proj", marker .. " is recognised")
	end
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

	-- A brand new sibling only needs to rule out its own markers before hitting
	-- the warm parent entry.
	H.stats = 0
	eq(plugin.find_root("/proj/a/b/c/other", io), "/proj", "new sibling resolves")
	eq(H.stats, MARKERS, "new sibling costs one stat per marker, then hits the cache")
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
	eq(H.stats, 4 * MARKERS, "stat calls are capped at max_depth directories")

	-- A give-up is not a real answer, so it must not be cached as a negative.
	H.stats = 0
	plugin.find_root(deep, io)
	eq(H.stats, 4 * MARKERS, "an aborted walk is not cached as a false negative")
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

test("PERF: setup subscribes only to file operations, never to cd or hover", function()
	H.reset {}
	local plugin = H.load()
	plugin.setup({}, {})

	local kinds = {}
	for k in pairs(H.subs) do
		kinds[#kinds + 1] = k
	end
	table.sort(kinds)
	eq(table.concat(kinds, ","), "@yank,bulk,delete,move,rename,trash", "subscribed kinds")
	eq(H.subs["cd"], nil, "no cd subscription: navigation stays free")
	eq(H.subs["hover"], nil, "no hover subscription: cursor movement stays free")

	-- Merely navigating must not cause any filesystem work.
	eq(H.stats, 0, "setup itself performs no stat calls")
end)

test("individual events can be switched off", function()
	H.reset {}
	local plugin = H.load()
	plugin.setup({}, { events = { move = true, rename = false, bulk = false, delete = false, trash = false } })

	check(H.subs["move"] ~= nil, "move stays subscribed")
	eq(H.subs["rename"], nil, "rename can be disabled")
	eq(H.subs["trash"], nil, "trash can be disabled")
end)

-- === DDS callbacks stay in the sync context ===============================

test("the move subscription defers work to the async context", function()
	H.reset { files = project_files() }
	local plugin = H.load()
	setup(plugin)

	H.subs["move"] {
		items = { { from = H.url("/proj/src/content/docs/a.md"), to = H.url("/proj/src/content/docs/b.md") } },
	}

	eq(H.stats, 0, "the sync DDS callback performs no filesystem work")
	eq(#H.commands, 0, "and spawns no process")
	eq(#H.emits, 1, "it emits a plugin call instead")
	eq(H.emits[1].cmd, "plugin", "emitted command")
	eq(H.emits[1].args[1], "astro-paste-hook", "emitted plugin name")
	eq(H.emits[1].args[2], "observe-drain", "emitted action is an observation, not a command")
end)

test("the rename and bulk subscriptions queue their pairs", function()
	H.reset { files = project_files() }
	local plugin = H.load()
	setup(plugin)

	H.subs["rename"] { from = H.url("/proj/src/content/docs/a.md"), to = H.url("/proj/src/content/docs/b.md") }
	eq(#H.emits, 1, "rename queued one batch")
	eq(H.state.pending[1].pairs[1].from, "/proj/src/content/docs/a.md", "rename recorded the source")
	eq(H.state.pending[1].pairs[1].to, "/proj/src/content/docs/b.md", "rename recorded the destination")

	H.subs["bulk"] {
		["/proj/src/content/docs/c.md"] = H.url("/proj/src/content/docs/d.md"),
	}
	eq(#H.state.pending, 2, "bulk queued a second batch")
	eq(H.state.pending[2].pairs[1].to, "/proj/src/content/docs/d.md", "bulk recorded the destination")
	eq(H.stats, 0, "no filesystem work in the sync context")
end)

test("delete and trash queue a removal batch", function()
	H.reset { files = project_files() }
	local plugin = H.load()
	setup(plugin)

	H.subs["delete"] { urls = { H.url("/proj/src/content/docs/gone.md") } }
	eq(H.state.pending[1].kind, "removed", "delete queues a removal, not a relink")
	eq(H.state.pending[1].paths[1], "/proj/src/content/docs/gone.md", "the removed path is recorded")

	H.subs["trash"] { urls = { H.url("/proj/src/content/docs/binned.md") } }
	eq(H.state.pending[2].kind, "removed", "trash queues a removal too")
end)

-- === relink ===============================================================

test("relink resolves the project root from the event paths, not the cwd", function()
	-- The cwd is nowhere near the project: only the moved paths can locate it.
	H.reset {
		files = project_files(),
		cwd = "/home/ryan/notes",
		spawn_result = { stdout = "summary\t3\t1\t2\t0\n", success = true },
	}
	local plugin = H.load()
	local opts = setup(plugin)

	local root = plugin.relink({
		{ from = "/proj/src/content/docs/a.md", to = "/proj/src/content/docs/b.md" },
	}, opts)

	eq(root, "/proj", "root came from the moved paths")
	eq(#H.commands, 1, "the CLI was invoked once")
end)

test("relink builds the expected command and stdin payload", function()
	H.reset {
		files = project_files(),
		spawn_result = { stdout = "summary\t3\t1\t2\t0\n", success = true },
	}
	local plugin = H.load()
	local opts = setup(plugin, { bun = "bun", cmd = "/opt/astro-links.mjs" })

	plugin.relink({
		{ from = "/proj/src/content/docs/a.md", to = "/proj/src/content/docs/b.md" },
	}, opts)

	local record = H.commands[1]
	eq(record.program, "bun", "runs bun")
	eq(record.args[1], "/opt/astro-links.mjs", "runs the configured bundle")
	check(H.command_has(1, "relink"), "uses the relink subcommand")
	check(H.command_has(1, "--pairs0"), "reads pairs from stdin")
	check(H.command_has(1, "--porcelain"), "asks for machine-readable output")
	check(H.command_has(1, "/proj/src/content/docs"), "passes the content root")
	eq(
		record.stdin,
		"/proj/src/content/docs/a.md\0/proj/src/content/docs/b.md\0",
		"pairs are NUL separated on stdin"
	)
end)

test("relink filters out paths that are not documents in the content root", function()
	H.reset { files = project_files(), spawn_result = { stdout = "summary\t0\t0\t0\t0\n" } }
	local plugin = H.load()
	local opts = setup(plugin)

	local root = plugin.relink({
		-- Outside the content root entirely.
		{ from = "/proj/src/components/A.astro", to = "/proj/src/components/B.astro" },
		-- Inside, but not a document.
		{ from = "/proj/src/content/docs/logo.png", to = "/proj/src/content/docs/icon.png" },
	}, opts)

	eq(root, "/proj", "still inside the project")
	eq(#H.commands, 0, "nothing relevant moved, so no process is spawned")
end)

test("relink warns when a document leaves the content root", function()
	H.reset { files = project_files() }
	local plugin = H.load()
	local opts = setup(plugin)

	plugin.relink({
		{ from = "/proj/src/content/docs/a.md", to = "/proj/archive/a.md" },
	}, opts)

	eq(#H.commands, 0, "there is no correct rewrite, so the CLI is not run")
	eq(#H.notifications, 1, "the user is told instead")
	eq(H.notifications[1].level, "warn", "raised as a warning")
	check(
		H.notifications[1].content:match("left the content root") ~= nil,
		"explains that inbound links cannot be repaired"
	)
end)

test("relink does nothing outside an Astro project", function()
	H.reset { files = {}, cwd = "/home/ryan/notes" }
	local plugin = H.load()
	local opts = setup(plugin)

	eq(plugin.relink({ { from = "/home/ryan/a.md", to = "/home/ryan/b.md" } }, opts), nil, "no root")
	eq(#H.commands, 0, "no process spawned")
end)

test("relink does nothing when the content root is missing", function()
	-- An Astro project that is not a Starlight docs site.
	H.reset { files = { ["/proj/astro.config.ts"] = true } }
	local plugin = H.load()
	local opts = setup(plugin)

	plugin.relink({
		{ from = "/proj/src/content/docs/a.md", to = "/proj/src/content/docs/b.md" },
	}, opts)
	eq(#H.commands, 0, "no content root means nothing to do")
end)

test("relink reports the link count from the porcelain summary", function()
	H.reset {
		files = project_files(),
		spawn_result = {
			stdout = table.concat({
				"version\t1",
				"mode\trelink",
				"edit\t/proj/src/content/docs/x.md\t3\t5\t/a\t/b",
				"edit\t/proj/src/content/docs/y.md\t1\t1\t/a\t/b",
				"summary\t7\t2\t2\t0",
			}, "\n") .. "\n",
			success = true,
		},
	}
	local plugin = H.load()
	local opts = setup(plugin)

	plugin.relink({
		{ from = "/proj/src/content/docs/a.md", to = "/proj/src/content/docs/b.md" },
	}, opts)

	eq(#H.notifications, 1, "one notification")
	eq(H.notifications[1].content, "Updated 2 links in 2 files", "summarises the edits")
end)

test("relink surfaces a failing CLI as an error notification", function()
	H.reset {
		files = project_files(),
		spawn_result = {
			stdout = "error\tfailed\tDestination already exists\n",
			stderr = "boom",
			success = false,
		},
	}
	local plugin = H.load()
	local opts = setup(plugin)

	plugin.relink({
		{ from = "/proj/src/content/docs/a.md", to = "/proj/src/content/docs/b.md" },
	}, opts)

	eq(H.notifications[1].level, "error", "raised as an error")
	check(
		H.notifications[1].content:match("Destination already exists") ~= nil,
		"includes the reported message"
	)
end)

test("relink survives a command that cannot be spawned", function()
	H.reset {
		files = project_files(),
		spawn_result = { spawn_error = "bun: not found" },
	}
	local plugin = H.load()
	local opts = setup(plugin)

	local ok = pcall(plugin.relink, {
		{ from = "/proj/src/content/docs/a.md", to = "/proj/src/content/docs/b.md" },
	}, opts)

	check(ok, "a missing bun does not break the plugin")
	eq(H.notifications[1].level, "error", "the failure is reported")
end)

-- === removal reporting ====================================================

test("a removal runs referrers and never relink", function()
	H.reset {
		files = project_files(),
		spawn_result = {
			stdout = "ref\t/proj/src/content/docs/x.md\t2\t4\t/gone\t/gone\nsummary\t5\t0\t1\t0\n",
			success = true,
		},
	}
	local plugin = H.load()
	local opts = setup(plugin)

	plugin.report_removed({ "/proj/src/content/docs/gone.md" }, opts)

	check(H.command_has(1, "referrers"), "uses the read-only subcommand")
	check(not H.command_has(1, "relink"), "never rewrites on a delete")
	eq(H.commands[1].stdin, "/proj/src/content/docs/gone.md\0", "targets go over stdin")
	eq(H.notifications[1].level, "warn", "the dangling links are a warning")
	check(H.notifications[1].content:match("1 link") ~= nil, "reports the referrer count")
end)

test("a removal with no referrers stays quiet", function()
	H.reset {
		files = project_files(),
		spawn_result = { stdout = "summary\t5\t0\t0\t0\n", success = true },
	}
	local plugin = H.load()
	local opts = setup(plugin)

	plugin.report_removed({ "/proj/src/content/docs/gone.md" }, opts)
	eq(#H.notifications, 0, "nothing to say when nothing linked to it")
end)

-- === porcelain parsing ====================================================

test("parse_output counts records and ignores unknown kinds", function()
	H.reset {}
	local plugin = H.load()

	local report = plugin.parse_output(table.concat({
		"version\t1",
		"mode\trelink",
		"something-new\twhatever",
		"edit\t/a.md\t1\t1\t/x\t/y",
		"ref\t/b.md\t2\t1\t/x\t/x",
		"skip\t/c.md\t/d.md\toutside-root",
		"summary\t9\t3\t1\t0",
	}, "\n"))

	eq(report.edits, 1, "counted the edit")
	eq(report.refs, 1, "counted the referrer")
	eq(report.skipped, 1, "counted the skip")
	eq(report.scanned, 9, "read filesScanned from the summary")
	eq(report.files, 3, "read filesUpdated from the summary")
	eq(report.error, nil, "no error reported")
end)

test("parse_output unescapes tabs and newlines in fields", function()
	H.reset {}
	local plugin = H.load()

	-- A filename containing a literal tab, escaped by the CLI.
	local report = plugin.parse_output("edit\t/we\\tird.md\t1\t1\t/x\t/y\nsummary\t1\t1\t1\t0")
	eq(report.edits, 1, "the escaped tab did not split the record into extra fields")
	eq(report.scanned, 1, "summary still parsed")
end)

test("parse_output reports an error record", function()
	H.reset {}
	local plugin = H.load()
	local report = plugin.parse_output("error\tfailed\tSource does not exist\n")
	eq(report.error, "Source does not exist", "error message extracted")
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
	H.reset { files = project_files(), spawn_result = { stdout = "summary\t0\t0\t0\t0\n" } }
	local plugin = H.load()
	setup(plugin)

	H.subs["move"] {
		items = { { from = H.url("/proj/src/content/docs/a.md"), to = H.url("/proj/src/content/docs/b.md") } },
	}
	local action = H.emits[1].args[2]

	H.emits = {}
	plugin.entry(nil, { args = { action } })
	eq(#H.emits, 0, "observing a move emits no further commands")
end)

test("entry() drains the queue and relinks in the async context", function()
	H.reset {
		files = project_files(),
		spawn_result = { stdout = "edit\t/x.md\t1\t1\t/a\t/b\nsummary\t4\t1\t1\t0\n", success = true },
	}
	local plugin = H.load()
	setup(plugin)

	H.subs["move"] {
		items = { { from = H.url("/proj/src/content/docs/a.md"), to = H.url("/proj/src/content/docs/b.md") } },
	}
	eq(#H.commands, 0, "nothing ran in the sync callback")

	plugin.entry(nil, { args = { "observe-drain" } })

	eq(#H.commands, 1, "draining ran the CLI")
	eq(#H.state.pending, 0, "the queue was emptied")
	eq(H.notifications[1].content, "Updated 1 link in 1 file", "singular wording")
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

-- Regression: the dedup key used to be action plus root only, so two different
-- batches inside the window collapsed and the second went unrepaired.
test("REGRESSION: two different batches inside the dedup window both run", function()
	H.reset { files = project_files(), spawn_result = { stdout = "summary\t4\t1\t1\t0\n" } }
	local plugin = H.load()
	local opts = setup(plugin)

	plugin.relink({
		{ from = "/proj/src/content/docs/a.md", to = "/proj/src/content/docs/b.md" },
	}, opts)
	plugin.relink({
		{ from = "/proj/src/content/docs/c.md", to = "/proj/src/content/docs/d.md" },
	}, opts)

	eq(#H.commands, 2, "a different payload is not a duplicate")

	-- The same payload within the window still collapses.
	plugin.relink({
		{ from = "/proj/src/content/docs/c.md", to = "/proj/src/content/docs/d.md" },
	}, opts)
	eq(#H.commands, 2, "an identical repeat is still collapsed")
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
	local io = make_io(plugin, { markers = { "astro.config.mjs" } })
	eq(plugin.find_root("/proj/src", io), "/proj", "custom marker resolves")
	eq(H.stats, 2, "only the configured marker is checked, in each of two directories")
end)

test("setup still accepts a single marker option", function()
	H.reset { files = { ["/proj/custom.config.js"] = true } }
	local plugin = H.load()
	local opts = setup(plugin, { marker = "custom.config.js" })
	eq(#opts.markers, 1, "the single marker replaced the default list")
	eq(opts.markers[1], "custom.config.js", "and is the one configured")
end)

test("a custom content root is honoured", function()
	H.reset {
		files = { ["/proj/astro.config.ts"] = true, ["/proj/docs"] = true },
		spawn_result = { stdout = "summary\t1\t0\t0\t0\n" },
	}
	local plugin = H.load()
	local opts = setup(plugin, { content = "docs" })

	plugin.relink({ { from = "/proj/docs/a.md", to = "/proj/docs/b.md" } }, opts)
	check(H.command_has(1, "/proj/docs"), "the configured content root is passed through")
end)

test("the bundle path defaults to the copy shipped beside the plugin", function()
	H.reset {}
	local plugin = H.load()
	local cmd = plugin.default_cmd()
	check(
		cmd:match("astro%-paste%-hook%.yazi/bin/astro%-links%.mjs$") ~= nil,
		"resolved next to main.lua (got " .. tostring(cmd) .. ")"
	)
end)

test("the bundle path falls back to the yazi config directory", function()
	H.reset {}
	local plugin = H.load()

	-- Stand in for a Lua build with no `debug` library, where the plugin cannot
	-- see its own source path.
	local real_debug = _G.debug
	_G.debug = nil

	local env = { YAZI_CONFIG_HOME = "/cfg/yazi" }
	local ok, cmd = pcall(plugin.default_cmd, function(name)
		return env[name]
	end)
	_G.debug = real_debug

	check(ok, "resolving the path without debug must not raise")
	eq(cmd, "/cfg/yazi/plugins/astro-paste-hook.yazi/bin/astro-links.mjs", "uses YAZI_CONFIG_HOME")
end)

test("the bundle path honours XDG_CONFIG_HOME and HOME in turn", function()
	H.reset {}
	local plugin = H.load()
	local real_debug = _G.debug
	_G.debug = nil

	local xdg = { XDG_CONFIG_HOME = "/xdg" }
	local _, from_xdg = pcall(plugin.default_cmd, function(name)
		return xdg[name]
	end)

	local home = { HOME = "/home/ryan" }
	local _, from_home = pcall(plugin.default_cmd, function(name)
		return home[name]
	end)
	_G.debug = real_debug

	eq(from_xdg, "/xdg/yazi/plugins/astro-paste-hook.yazi/bin/astro-links.mjs", "XDG_CONFIG_HOME")
	eq(
		from_home,
		"/home/ryan/.config/yazi/plugins/astro-paste-hook.yazi/bin/astro-links.mjs",
		"falls back to HOME"
	)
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
