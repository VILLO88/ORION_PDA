# Tools for app authors: lualint and the checks of the SDK itself.
# lualint is built from the same Lua sources the device runs.
LUA := ../runtime/lua/src

lualint: lualint.c $(wildcard $(LUA)/*.c)
	$(CC) -O1 -std=c99 -DLUA_USE_POSIX -I$(LUA) -o $@ lualint.c $(LUA)/*.c -lm

luacomp: luacomp.c $(wildcard $(LUA)/*.c)
	$(CC) -O1 -std=c99 -DLUA_USE_POSIX -I$(LUA) -o $@ luacomp.c $(LUA)/*.c -lm

# make check: lint the examples, check the image tools and the sound library
check: lualint images icons sounds panel stamps
	@ok=0; for f in ../examples/*.lua ../examples/system/*.lua ../examples/system/*/*.lua; do \
		[ -f "$$f" ] && { ./lualint "$$f" || ok=1; }; done; exit $$ok

# a module shipped as bytecode must match its source: luacomp writes the
# source size in the .stamp, and a different size means the .luac is old
stamps:
	@python3 check_stamps.py ../examples

images:
	@./check_images.sh

icons:
	@./check_icons.sh

panel:
	@$(MAKE) -s -C ../emulator
	@./check_panel.sh

sounds:
	@python3 sound_library.py --check

clean:
	rm -f lualint luacomp

.PHONY: check images icons panel sounds stamps clean

