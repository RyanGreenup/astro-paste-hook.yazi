# astro-paste-hook.yazi

Keeps [Astro Starlight](https://starlight.astro.build/) links correct when you
move documents around in [Yazi](https://yazi-rs.github.io/).

Cut and paste a page, rename it with `r`, or bulk-rename a whole directory, and
every root-relative link pointing at it is rewritten in place. Delete one and
you are told which pages still link to it.

## How it works

Yazi performs the move; the plugin repairs the links afterwards.

Yazi's data distribution service reports the real source and destination of
every file operation, so there is no need to intercept anything, and no need to
reimplement Yazi's overwrite prompts, cross-filesystem copies or multi-select
semantics. The plugin subscribes to `move`, `rename`, `bulk`, `delete` and
`trash`, filters out anything that is not a document inside the Starlight
content root, and shells out to a small bundled CLI that does the rewriting.

```
yazi moves the file
  -> DDS event (move / rename / bulk / delete / trash)
    -> plugin queues the paths, emits a plugin call   [sync, no I/O]
      -> plugin resolves the project root, filters    [async]
        -> bun astro-links relink --pairs0            [child process]
          -> notification
```

## Requirements

- Yazi 25.x or newer (the `move`, `rename` and `bulk` events).
- [Bun](https://bun.sh/) on `PATH`, to run the bundled CLI.

The bundle is committed, so a clone works without a build step.

## Install

```sh
git clone https://github.com/RyanGreenup/astro-paste-hook.yazi \
  ~/.config/yazi/plugins/astro-paste-hook.yazi
```

Then in `~/.config/yazi/init.lua`:

```lua
require("astro-paste-hook"):setup()
```

Check it loaded:

```sh
ls ~/.config/yazi/plugins/astro-paste-hook.yazi/main.lua   # must exist
bun ~/.config/yazi/plugins/astro-paste-hook.yazi/bin/astro-links.mjs --help
```

`main.lua` must sit at the top of the plugin directory. If you see
`.../astro-paste-hook.yazi/astro-paste-hook.yazi/main.lua`, the clone went one
level too deep and Yazi will not load it.

Then, in a Starlight project, move a page that others link to. You should get a
notification like `Updated 4 links in 1 file`. With `YAZI_LOG=debug` the plugin
also logs each event it handles:

```
DEBUG yazi_plugin::utils::log: "[astro-paste-hook] relink root=/path/to/project"
```

## Configuration

```lua
require("astro-paste-hook"):setup {
  -- Files that mark a project root. Checked in order, cheapest first.
  markers = { "astro.config.ts", "astro.config.mjs", "astro.config.js", "astro.config.mts" },
  -- Starlight content collection root, relative to the project root.
  content = "src/content/docs",
  -- Seconds a resolved project root stays cached.
  ttl = 30,
  -- How far up the tree to walk before giving up.
  max_depth = 32,
  -- Cached directories before the cache is flushed.
  max_entries = 512,
  -- Raise a notification after each repair.
  notify = true,
  -- Seconds within which an identical repeat of the same batch is ignored.
  dedup = 1,
  -- Which operations trigger a repair. delete/trash only ever report.
  events = { move = true, rename = true, bulk = true, delete = true, trash = true },
  -- Override the interpreter or the bundle path.
  bun = "bun",
  cmd = nil,
  -- Called for every detected operation inside a project. See Hooks below.
  on_astro = function(ev) end,
}
```

`marker = "astro.config.ts"` is still accepted as a single-marker shorthand.

### Optional keymap

The plugin works entirely through events, so no keybinding is needed. If you
want the paste itself to go through the plugin, `astro-paste-hook.yazi` also
works as a wrapper that forwards the real command first:

```toml
[[manager.prepend_keymap]]
on   = "p"
run  = "plugin astro-paste-hook paste"
desc = "Paste, updating Astro links"
```

## Hooks

`on_astro` is the extension point. It fires whenever the plugin decides an
operation inside an Astro project is worth acting on, and it is the seam for
anything the plugin does not do itself: touching a sidebar config, regenerating
an index, kicking off a build.

```lua
require("astro-paste-hook"):setup {
  on_astro = function(ev)
    if ev.action == "relink" then
      for _, move in ipairs(ev.pairs) do
        ya.dbg(("astro: %s -> %s"):format(move.from, move.to))
      end
    elseif ev.action == "removed" then
      ya.notify { title = "docs", content = ("%d page(s) removed"):format(#ev.paths) }
    end
  end,
}
```

### The event

Every event carries `action` and `root` (the directory holding `astro.config.*`).
The rest depends on what happened:

| `action` | Fired by | Extra fields |
|---|---|---|
| `relink` | `move`, `rename`, `bulk` | `content` (content root), `pairs` (list of `{from, to}` absolute paths) |
| `removed` | `delete`, `trash` | `content`, `paths` (list of absolute paths) |
| `cut` | the `@yank` observer, or the keymap wrapper | `cwd` |
| `paste` | the keymap wrapper | `cwd` |

`ev.digest` is the string the deduplicator keys on. It is exposed for debugging
rather than for matching against.

### Rules

**It runs before the repair, not after.** The hook fires once the plugin has
resolved the project and decided to act, but before `astro-links` is spawned. So
`ev` describes the intent; it cannot tell you how many links were rewritten. If
you need the outcome, run `astro-links referrers` yourself afterwards.

**It runs in the sync context, so keep it cheap.** The callback executes on
Yazi's UI thread. Table lookups, `ya.dbg`, `ya.notify` and `ya.emit` are fine;
blocking work is not. To do something slow, emit a plugin command and do the
work in that plugin's async entry.

**Failures are contained.** The callback is wrapped in `pcall`, so an error is
logged through `ya.err` and the link repair still proceeds.

**It is deduplicated.** A cut-paste is seen twice, once by the keymap wrapper and
once by the `move` event. Identical batches within `dedup` seconds fire the hook
only once. Different batches always fire, even back to back.

**`relink` only fires when something relevant moved.** Pairs outside the content
root, or that are not documents, are filtered out first. Note that `ev.pairs`
still contains the whole batch Yazi reported, including the filtered entries, so
check the paths yourself if that matters.

## Performance

Nothing is subscribed to `cd` or `hover`, so plain navigation never touches the
filesystem. A single project-root walk memoises the whole ancestor chain, so
after the first lookup every other directory under that project resolves from
cache. Paths that are not documents inside the content root are filtered out in
Lua, so unrelated file operations never spawn a process.

The bundle starts in about 33 ms on a warm cache. Compiling it to bytecode
(`bun build --bytecode`) cuts that to about 28 ms but adds a 3.1 MB sidecar
file, which is not worth it: the crawl of the content root dominates the total
time, not startup. If you have a very large docs tree and want the last few
milliseconds, rebuild with `--compile --bytecode` and point `cmd` at the result.

## The CLI

The bundle is usable on its own:

```sh
bun bin/astro-links.mjs --help

# Move a page and fix the links to it.
astro-links move guides/old.mdx start/new.mdx --project .

# The move already happened; fix the links only. Pairs are alternating from/to.
astro-links relink guides/old.mdx start/new.mdx --project .

# Which pages link to a route that is going away?
astro-links referrers /guides/old --project .
```

`--project` points at the Astro project root and appends `src/content/docs`;
`--root` points straight at the content collection root. `--dry-run` reports
without writing. `--porcelain` emits tab-separated records for scripting.

## What gets rewritten

| Form | Example |
|---|---|
| Inline links | `[intro](/guides/intro)` |
| Reference definitions | `[i]: /guides/intro#top` |
| MDX `href` and `link` attributes | `<LinkCard href="/guides/intro/" />` |
| Starlight frontmatter `link:` | `hero.actions[].link` |

All four are verified end to end against a real Yazi session, for a cut/paste
move, an in-place rename (`r`), and a delete.

Query strings, hashes and trailing slashes are preserved. Files are edited by
splicing at source offsets rather than re-serialising, so formatting is
untouched.

Deliberately left alone: fragment-only links, external and protocol-relative
URLs, images, MDX expression attributes (`href={dynamic}`), inline code, and
fenced code blocks.

### Deleting is reported, never rewritten

`delete` and `trash` do not edit anything: there is no correct route to point a
link at once the page is gone. Instead you get a warning naming the damage, such
as `4 links still point to the removed page`, and the referring files are listed
by `astro-links referrers` if you want the detail.

The same applies when a document is moved *out* of the content root.

### Batches are applied in a single pass

A batch rewrites each URL at most once, which makes the awkward cases correct:

- A chain (`a -> b` and `b -> c` in one bulk rename) sends a link to `/a` to
  `/b`, not all the way to `/c`.
- A swap (`a -> b` and `b -> a`) exchanges the two links instead of cancelling
  itself out.
- Nested directory moves resolve most-specific-first, so `/guides/deep` wins
  over `/guides`.

## Limitations

- Only root-relative links (`/guides/intro`) are rewritten. Relative links
  (`../intro`) are not.
- Routes are derived from the file path, so a custom `slug:` in frontmatter is
  not honoured.
- In frontmatter, only keys literally named `link:` are rewritten.
- The `base` option from `astro.config` is not applied.
- Repairing links is not idempotent by design: running the same swap twice
  restores the original state. The plugin deduplicates identical batches within
  `dedup` seconds to prevent this.

## Development

The repository root *is* the plugin, which is what lets it be cloned straight
into `~/.config/yazi/plugins/astro-paste-hook.yazi`:

```
main.lua              the plugin Yazi loads
bin/astro-links.mjs   the committed bundle, built from cli/
cli/                  TypeScript source for the bundle
tests/                Lua suite and the Yazi API stub
```

```sh
make build     # rebuild bin/astro-links.mjs from cli/
make test      # TypeScript (bun test) and Lua (luajit) suites
make check     # tsc --noEmit
```

The Lua suite runs against a stub of Yazi's API in `tests/harness.lua`, which
records filesystem traffic, subscriptions and child-process argv, so the
performance contract and the command construction are both asserted directly.
