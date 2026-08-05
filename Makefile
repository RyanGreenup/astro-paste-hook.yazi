LUA ?= $(shell command -v luajit 2>/dev/null || command -v lua 2>/dev/null)

.PHONY: test
test:
	@$(LUA) tests/test_astro_paste_hook.lua

.PHONY: install
install:
	@mkdir -p $(HOME)/.config/yazi/plugins
	@cp -r astro-paste-hook.yazi $(HOME)/.config/yazi/plugins/
	@echo "installed to $(HOME)/.config/yazi/plugins/astro-paste-hook.yazi"
