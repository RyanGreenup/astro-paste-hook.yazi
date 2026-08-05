# astro-paste-hook.yazi

A Yazi plugin that detects whether the current directory sits inside an Astro
project (some ancestor directory contains `astro.config.ts`) and runs a callback
when files are cut or pasted there.

Right now the callback just prints. It is the extension point for whatever you
actually want to do on a paste inside an Astro project, such as rewriting import
paths or updating content collections.

## Install

```sh
git clone <this-repo> ~/.config/yazi/plugins/astro-paste-hook.yazi
```

Or copy the `astro-paste-hook.yazi` directory into `~/.config/yazi/plugins/`.

## Setup

In `~/.config/yazi/init.lua`:

```lua
require("astro-paste-hook"):setup {}
```

With a custom callback:

```lua
require("astro-paste-hook"):setup {
  notify = true,
  on_astro = function(ev)
    -- ev.action is "cut" or "paste"
    -- ev.root   is the directory holding astro.config.ts
    -- ev.cwd    is the directory the operation happened in
    ya.dbg(("%s in %s"):format(ev.action, ev.root))
  end,
}
```

That alone covers **cut** and **cut-paste**, picked up from Yazi's DDS events.

Yazi emits no event for a *copy*-paste, so to cover that as well, bind the paste
key to the plugin in `keymap.toml`. The plugin forwards the real `paste`
command first, so the operation itself is not delayed:

```toml
[[mgr.prepend_keymap]]
on  = "p"
run = "plugin astro-paste-hook -- paste"
desc = "Paste (with Astro hook)"
```

A cut-paste is then seen twice, once by the wrapper and once by the `move`
event. The plugin collapses those into a single callback (see `dedup`).

## Options

| Option        | Default            | Meaning                                                       |
| ------------- | ------------------ | ------------------------------------------------------------- |
| `marker`      | `astro.config.ts`  | Filename that marks a project root                            |
| `ttl`         | `30`               | Seconds a lookup result stays valid                           |
| `max_depth`   | `32`               | Ancestors to walk before giving up                            |
| `max_entries` | `512`              | Cache size before it is dropped and refilled                  |
| `dedup`       | `1`                | Seconds within which a repeat of the same event is suppressed |
| `notify`      | `true`             | Show a notification on each hit                               |
| `on_astro`    | `nil`              | `function(ev)` called on each hit                             |

## Performance

The requirement was that the ancestor lookup must not affect day-to-day use.
Four things enforce that:

1. **Nothing subscribes to `cd` or `hover`.** Only `@yank` and `move` are
   subscribed, so moving the cursor and changing directory never trigger a
   lookup. This is asserted by a test.
2. **The sync (UI) context never does I/O.** The DDS callbacks only emit a
   plugin call; the walk itself runs in the async context. Everything the sync
   side does is a table lookup.
3. **One walk memoises the whole ancestor chain.** After the first lookup
   anywhere under a project, every ancestor is cached, so any other directory
   under that project resolves in at most one stat. Negative results are cached
   too, so directories outside a project do not re-walk either.
4. **The walk is bounded** by `max_depth`, so a deep path on a slow network
   mount cannot stall. A bailout is deliberately not cached, since it is a
   give-up rather than an answer.

Results expire after `ttl` seconds, so creating or deleting an
`astro.config.ts` is picked up without restarting Yazi.

## Tests

```sh
make test      # or: luajit tests/test_astro_paste_hook.lua
```

The suite stubs the Yazi API (`ya`, `fs`, `ps`, `cx`, `Url`) so it runs under
plain `lua`/`luajit` with no Yazi process. It counts stat calls to assert the
caching guarantees above, and covers the loop regression described below.

## Note on the observe- prefix

The DDS subscriptions emit `observe-cut` / `observe-paste` rather than
`cut` / `paste`. This matters: the entry point re-issues the underlying command
when used as a keymap wrapper, so if the `@yank` subscription emitted a plain
`cut`, the plugin would emit `yank`, which fires `@yank` again, and spin
forever. The prefix marks "this already happened, do not re-issue it". Two
regression tests cover it.
