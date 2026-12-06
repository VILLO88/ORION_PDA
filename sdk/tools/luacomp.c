/* luacomp: compiles a Lua module into bytecode for the device.
     luacomp in.lua out.luac
   Next to out.luac it writes out.stamp with the size of in.lua: the
   loader of an app (examples/system/mesh.lua) uses the bytecode only while
   the source still has that size, so an edited module is compiled again
   instead of running stale code.
   Without debug information (line numbers and local names), as
   string.dump(f, true): about a third smaller once loaded. Built from the
   same Lua sources and the same luaconf.h as the device (32-bit integers
   and floats), so the file loads there with load(..., "b").
   Why on the PC: for a big module the device cannot do it itself. On the
   board the compiled code of the Mesh app took 66 KB of the 128 KB heap,
   and string.dump's growing buffer did not fit next to it. */
#include <stdio.h>
#include <string.h>
#include "lua.h"
#include "lauxlib.h"

static int writer(lua_State *L, const void *p, size_t sz, void *ud)
{
    (void)L;
    return fwrite(p, 1, sz, (FILE *)ud) != sz;
}

int main(int argc, char **argv)
{
    lua_State *L;
    FILE      *out;
    int        rc;

    if (argc != 3) { fprintf(stderr, "usage: luacomp in.lua out.luac\n"); return 2; }
    L = luaL_newstate();
    if (luaL_loadfile(L, argv[1]) != LUA_OK)
    {
        fprintf(stderr, "%s\n", lua_tostring(L, -1));
        return 1;
    }
    out = fopen(argv[2], "wb");
    if (out == NULL) { perror(argv[2]); return 1; }
    rc = lua_dump(L, writer, out, 1);
    if (fclose(out) != 0) rc = 1;
    lua_close(L);
    if (rc != 0) { fprintf(stderr, "%s: write failed\n", argv[2]); return 1; }

    {
        const size_t n = strlen(argv[2]);
        char   stamp[1024];
        FILE  *in = fopen(argv[1], "rb");
        long   size = -1;

        if (in != NULL) { fseek(in, 0, SEEK_END); size = ftell(in); fclose(in); }
        if ((n > 5) && (strcmp(&argv[2][n - 5], ".luac") == 0) && (n < sizeof stamp) && (size >= 0))
        {
            snprintf(stamp, sizeof stamp, "%.*s.stamp", (int)(n - 5), argv[2]);
            out = fopen(stamp, "wb");
            if (out == NULL) { perror(stamp); return 1; }
            fprintf(out, "%ld", size);
            fclose(out);
        }
    }
    return 0;
}

/* The hooks the firmware provides on the device (see luaconf.h). */
void     orion_lua_scrivi(const char *s, size_t n) { fwrite(s, 1, n, stdout); }
void     orion_lua_errore(const char *fmt, const char *arg) { fprintf(stderr, fmt, arg); }
unsigned orion_lua_seed(void) { return 0u; }
