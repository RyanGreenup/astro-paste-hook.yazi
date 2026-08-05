.PHONY: all build test test-lua test-ts check clean

all: build test

# Rebuilds the bundle the plugin shells out to. Committed, so a clone needs no
# build step; bun is the only runtime requirement.
build:
	cd cli && bun install --frozen-lockfile && bun run build

test: test-ts test-lua

test-ts:
	cd cli && bun test

test-lua:
	luajit tests/test_astro_paste_hook.lua

check:
	cd cli && bunx tsc --noEmit

clean:
	rm -rf cli/node_modules astro-paste-hook.yazi/bin
