/**
 * @file    orion_lua_bind.c
 * @brief   The app API as seen from Lua.
 *
 * Follows orion_api.h and adds no behaviour of its own. The conventions:
 * one global `orion`; output parameters become return values; enums become
 * strings; keys are in `orion.K`; errors are `nil` plus a message.
 */

#include "orion_api.h"
#include "lua.h"
#include "lauxlib.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>

static const orion_api_t *o;   /* the API vtable, set by orion_lua_bind() */

/* ==========================================================================
 *  Graphics
 * ========================================================================== */

/* Coordinates may have a fraction (a ball moving 3.5 px per frame) and are
   rounded down, not truncated, so -0.5 becomes -1 and not 0. */
static int coord(lua_State *Ls, int i)
{
    const lua_Number v = luaL_checknumber(Ls, i);

    return (int)floor((double)v);
}

static int coord_opt(lua_State *Ls, int i, int dflt)
{
    if (lua_isnoneornil(Ls, i)) return dflt;
    return coord(Ls, i);
}

static int l_clear(lua_State *L)
{
    o->gfx->clear((uint8_t)luaL_optinteger(L, 1, ORION_WHITE));
    return 0;
}

static int l_pixel(lua_State *L)
{
    o->gfx->pixel(coord(L, 1), coord(L, 2),
                  (uint8_t)luaL_optinteger(L, 3, ORION_BLACK));
    return 0;
}

static int l_line(lua_State *L)
{
    o->gfx->line(coord(L, 1), coord(L, 2),
                 coord(L, 3), coord(L, 4),
                 (uint8_t)luaL_optinteger(L, 5, ORION_BLACK));
    return 0;
}

static int l_rect(lua_State *L)
{
    o->gfx->rect(coord(L, 1), coord(L, 2),
                 coord(L, 3), coord(L, 4),
                 (uint8_t)luaL_optinteger(L, 5, ORION_BLACK));
    return 0;
}

static int l_fill_rect(lua_State *L)
{
    o->gfx->fill_rect(coord(L, 1), coord(L, 2),
                      coord(L, 3), coord(L, 4),
                      (uint8_t)luaL_optinteger(L, 5, ORION_BLACK));
    return 0;
}

static int l_text(lua_State *L)
{
    o->gfx->text(coord(L, 1), coord(L, 2),
                 luaL_checkstring(L, 3),
                 (uint8_t)luaL_optinteger(L, 4, ORION_BLACK),
                 coord_opt(L, 5, 1));
    return 0;
}

static int l_text_width(lua_State *L)
{
    lua_pushinteger(L, o->gfx->text_width(luaL_checkstring(L, 1),
                                          (int)luaL_optinteger(L, 2, 1)));
    return 1;
}

/* Fonts reach Lua as light userdata: opaque values that can only be passed
   back to the API. */
static int l_system_font(lua_State *L)
{
    lua_pushlightuserdata(L, (void *)o->gfx->system_font((int)luaL_optinteger(L, 1, 0)));
    return 1;
}

static int l_set_font(lua_State *L)
{
    o->gfx->set_font((const orion_font_t *)lua_touserdata(L, 1));
    return 0;
}

static int l_font_metrics(lua_State *L)
{
    /* zeroed, in case the implementation writes nothing */
    orion_font_metrics_t m = { 0, 0, 0, 0 };

    o->gfx->font_metrics((const orion_font_t *)lua_touserdata(L, 1), &m);

    lua_newtable(L);
    lua_pushinteger(L, m.cell_w);    lua_setfield(L, -2, "cell_w");
    lua_pushinteger(L, m.cell_h);    lua_setfield(L, -2, "cell_h");
    lua_pushinteger(L, m.advance_w); lua_setfield(L, -2, "advance_w");
    lua_pushinteger(L, m.advance_h); lua_setfield(L, -2, "advance_h");
    return 1;
}

/* return the result, like present_area */
static int l_present(lua_State *L)
{
    lua_pushboolean(L, o->gfx->present());
    return 1;
}

static int l_present_area(lua_State *L)
{
    lua_pushboolean(L, o->gfx->present_area(coord(L, 1), coord(L, 2),
                         coord(L, 3), coord(L, 4)));
    return 1;
}

static int l_set_clip(lua_State *L)
{
    o->gfx->set_clip(coord(L, 1), coord(L, 2),
                     coord(L, 3), coord(L, 4));
    return 0;
}

static int l_clear_clip(lua_State *L)   { (void)L; o->gfx->clear_clip(); return 0; }

/* ==========================================================================
 *  Input
 * ========================================================================== */
static void spingi_evento(lua_State *L, const orion_event_t *ev)
{
    lua_newtable(L);
    lua_pushstring(L, (ev->kind == ORION_KEY_DOWN) ? "down" : "up");
    lua_setfield(L, -2, "kind");
    lua_pushinteger(L, ev->key);   lua_setfield(L, -2, "key");

    /* ch is a one-character string, absent when the key produces none. */
    if (ev->ch != 0U)
    {
        const char c = (char)ev->ch;

        lua_pushlstring(L, &c, 1); lua_setfield(L, -2, "ch");
    }
    lua_pushboolean(L, ev->shift); lua_setfield(L, -2, "shift");
    lua_pushboolean(L, ev->fn);    lua_setfield(L, -2, "fn");
    lua_pushinteger(L, ev->ms);    lua_setfield(L, -2, "ms");
}

static int l_read(lua_State *L)
{
    orion_event_t ev;

    if (!o->input->read(&ev)) { lua_pushnil(L); return 1; }
    spingi_evento(L, &ev);
    return 1;
}

/* the iterator for `for ev in orion.input.events() do` */
static int l_events_iter(lua_State *L)  { return l_read(L); }
static int l_events(lua_State *L)       { lua_pushcfunction(L, l_events_iter); return 1; }

static int l_is_down(lua_State *L)
{
    lua_pushboolean(L, o->input->is_down((uint8_t)luaL_checkinteger(L, 1)));
    return 1;
}

/* ==========================================================================
 *  Files
 * ==========================================================================
 * A file is an object with methods (f:read, f:write, f:close). A missing
 * file is not an exception: functions return nil and a reason.
 */
#define MT_FILE   "orion.file"

typedef struct { orion_file_t *h; } file_box_t;

static file_box_t *box(lua_State *L)
{
    return (file_box_t *)luaL_checkudata(L, 1, MT_FILE);
}

static int l_f_read(lua_State *L)
{
    file_box_t *b = box(L);
    /* no argument: read everything that is left */
    const int   quanti = (int)luaL_optinteger(L, 2, 65536);
    char        buf[256];   /* small, it is on the stack */
    luaL_Buffer lb;
    int         tot = 0;

    if (b->h == NULL) { lua_pushnil(L); lua_pushstring(L, "file closed"); return 2; }

    luaL_buffinit(L, &lb);
    while (tot < quanti)
    {
        const int voluti = ((quanti - tot) < (int)sizeof buf) ? (quanti - tot)
                                                              : (int)sizeof buf;
        const int letti  = o->fs->read(b->h, buf, voluti);

        if (letti <= 0) break;
        luaL_addlstring(&lb, buf, (size_t)letti);
        tot += letti;
    }
    luaL_pushresult(&lb);
    if (tot == 0) { lua_pop(L, 1); lua_pushnil(L); }
    return 1;
}

static int l_f_write(lua_State *L)
{
    file_box_t *b = box(L);
    size_t      n = 0U;
    const char *s = luaL_checklstring(L, 2, &n);
    int         fatti;

    if (b->h == NULL) { lua_pushnil(L); lua_pushstring(L, "file closed"); return 2; }

    fatti = o->fs->write(b->h, s, (int)n);
    if (fatti < 0)
    {
        lua_pushnil(L);
        lua_pushstring(L, (fatti == ORION_ERR_NO_SPACE) ? "card full"
                                                        : "write failed");
        return 2;
    }
    lua_pushinteger(L, fatti);
    return 1;
}

/* f:seek(pos) and f:tell(). Positions are Lua integers, 32-bit signed on
   the device: a file read with seek must stay under 2 GB. */
static int l_f_seek(lua_State *L)
{
    file_box_t   *b   = box(L);
    const lua_Integer pos = luaL_checkinteger(L, 2);

    if (b->h == NULL) { lua_pushnil(L); lua_pushstring(L, "file closed"); return 2; }
    if ((pos < 0) || (o->version < 0x000300u) || (o->fs->seek == NULL))
    {
        lua_pushnil(L);
        lua_pushstring(L, (pos < 0) ? "negative position" : "seek not in this firmware");
        return 2;
    }
    if (o->fs->seek(b->h, (uint32_t)pos) != ORION_OK)
    {
        lua_pushnil(L); lua_pushstring(L, "seek failed"); return 2;
    }
    lua_pushboolean(L, 1);
    return 1;
}

static int l_f_tell(lua_State *L)
{
    file_box_t *b = box(L);

    if ((b->h == NULL) || (o->version < 0x000300u) || (o->fs->tell == NULL))
    {
        lua_pushnil(L); return 1;
    }
    lua_pushinteger(L, (lua_Integer)o->fs->tell(b->h));
    return 1;
}

static int l_f_close(lua_State *L)
{
    file_box_t *b = box(L);

    if (b->h != NULL) { (void)o->fs->close(b->h); b->h = NULL; }
    return 0;
}

static int l_fs_open(lua_State *L)
{
    const char  *path = luaL_checkstring(L, 1);
    const char  *m    = luaL_optstring(L, 2, "read");
    orion_mode_t modo;
    orion_file_t *h;
    file_box_t   *b;

    /* Lua's short modes are accepted too; an unknown mode is an error here,
       rather than a file opened for reading whose first write fails. */
    if      ((strcmp(m, "read") == 0)   || (strcmp(m, "r") == 0) || (strcmp(m, "rb") == 0)) modo = ORION_READ;
    else if ((strcmp(m, "write") == 0)  || (strcmp(m, "w") == 0) || (strcmp(m, "wb") == 0)) modo = ORION_WRITE;
    else if ((strcmp(m, "append") == 0) || (strcmp(m, "a") == 0) || (strcmp(m, "ab") == 0)) modo = ORION_APPEND;
    else
    {
        lua_pushnil(L);
        lua_pushfstring(L, "unknown mode '%s': use \"read\", \"write\" or \"append\"", m);
        return 2;
    }

    h = o->fs->open(path, modo);
    if (h == NULL)
    {
        lua_pushnil(L);
        lua_pushfstring(L, "cannot open %s", path);
        return 2;
    }

    b = (file_box_t *)lua_newuserdatauv(L, sizeof(file_box_t), 0);
    b->h = h;
    luaL_setmetatable(L, MT_FILE);
    return 1;
}

/* Whole files up to 64 KB, read into a Lua string of the right size.
   Past that the Lua heap (~95 KB) would run out anyway, so say so. */
#define READ_ALL_MAX  (64 * 1024)

static int l_fs_read_all(lua_State *L)
{
    const char *path = luaL_checkstring(L, 1);
    const int   size = o->fs->size(path);
    luaL_Buffer b;
    char       *p;
    int         n;

    if (size < 0) { lua_pushnil(L); lua_pushstring(L, "file not found"); return 2; }
    if (size == 0) { lua_pushliteral(L, ""); return 1; }
    if (size > READ_ALL_MAX)
    {
        lua_pushnil(L);
        lua_pushfstring(L, "file too large for read_all (%d bytes, max %d): "
                           "read it with open or orion.mem", size, READ_ALL_MAX);
        return 2;
    }

    p = luaL_buffinitsize(L, &b, (size_t)size);
    n = o->fs->read_all(path, p, size);
    if (n < 0)
    {
        luaL_pushresultsize(&b, 0U);
        lua_pop(L, 1);
        lua_pushnil(L);
        lua_pushstring(L, "cannot read");
        return 2;
    }
    luaL_pushresultsize(&b, (size_t)n);
    return 1;
}

static int l_fs_write_all(lua_State *L)
{
    size_t      n = 0U;
    const char *s = luaL_checklstring(L, 2, &n);
    const orion_result_t r = o->fs->write_all(luaL_checkstring(L, 1), s, (int)n);

    if (r != ORION_OK)
    {
        lua_pushnil(L);
        lua_pushstring(L, (r == ORION_ERR_NO_SPACE) ? "card full"
                                                    : "cannot write");
        return 2;
    }
    lua_pushboolean(L, 1);
    return 1;
}

static int l_fs_exists(lua_State *L)
{
    lua_pushboolean(L, o->fs->exists(luaL_checkstring(L, 1)));
    return 1;
}

static int l_fs_size(lua_State *L)
{
    const int n = o->fs->size(luaL_checkstring(L, 1));

    if (n < 0) { lua_pushnil(L); return 1; }
    lua_pushinteger(L, n);
    return 1;
}

static int l_fs_remove(lua_State *L)
{
    lua_pushboolean(L, o->fs->remove(luaL_checkstring(L, 1)) == ORION_OK);
    return 1;
}

static int l_fs_rename(lua_State *L)
{
    lua_pushboolean(L, o->fs->rename(luaL_checkstring(L, 1),
                                     luaL_checkstring(L, 2)) == ORION_OK);
    return 1;
}

static int l_fs_make_dir(lua_State *L)
{
    lua_pushboolean(L, o->fs->make_dir(luaL_checkstring(L, 1)) == ORION_OK);
    return 1;
}

static int l_fs_free_space(lua_State *L)
{
    lua_pushinteger(L, (lua_Integer)o->fs->free_space());
    return 1;
}

/* the iterator for `for e in orion.fs.list(dir) do` */
static int l_fs_list_iter(lua_State *L)
{
    const char   *dir = lua_tostring(L, lua_upvalueindex(1));
    const int     i   = (int)lua_tointeger(L, lua_upvalueindex(2));
    orion_entry_t e;

    if (!o->fs->list(dir, i, &e)) { lua_pushnil(L); return 1; }

    lua_pushinteger(L, i + 1);
    lua_replace(L, lua_upvalueindex(2));

    lua_newtable(L);
    lua_pushstring(L, e.name);        lua_setfield(L, -2, "name");
    lua_pushboolean(L, e.is_dir);     lua_setfield(L, -2, "is_dir");
    lua_pushinteger(L, e.size);       lua_setfield(L, -2, "size");
    lua_pushinteger(L, e.modified);   lua_setfield(L, -2, "modified");
    return 1;
}

static int l_fs_list(lua_State *L)
{
    lua_pushvalue(L, 1);
    lua_pushinteger(L, 0);
    lua_pushcclosure(L, l_fs_list_iter, 2);
    return 1;
}

/* ==========================================================================
 *  Preferences
 * ========================================================================== */
static int l_pref_get(lua_State *L)
{
    const char *chiave = luaL_checkstring(L, 1);

    /* One function for numbers and strings: the default decides the type. */
    if (lua_isnumber(L, 2))
    {
        lua_pushinteger(L, o->pref->get_int(chiave, (int)lua_tointeger(L, 2)));
    }
    else
    {
        char s[128];

        (void)o->pref->get_str(chiave, s, sizeof s, luaL_optstring(L, 2, ""));
        lua_pushstring(L, s);
    }
    return 1;
}

static int l_pref_set(lua_State *L)
{
    const char *chiave = luaL_checkstring(L, 1);

    if (lua_isnumber(L, 2)) o->pref->set_int(chiave, (int)lua_tointeger(L, 2));
    else                    o->pref->set_str(chiave, luaL_checkstring(L, 2));
    return 0;
}

/* ==========================================================================
 *  Sound and microphone
 * ==========================================================================
 * generate() from the C API is not available: its callback runs in an
 * interrupt, where Lua cannot be called.
 */
static int l_au_play(lua_State *L)
{
    const orion_result_t r = o->audio->play_file(luaL_checkstring(L, 1));

    if (r != ORION_OK)
    {
        lua_pushnil(L);
        lua_pushstring(L, (r == ORION_ERR_BUSY)
                          ? "audio busy (recording or video?)"
                          : "cannot play that file");
        return 2;
    }
    lua_pushboolean(L, 1);
    return 1;
}

static int l_au_stop(lua_State *L)       { (void)L; (void)o->audio->stop(); return 0; }
static int l_au_playing(lua_State *L)    { lua_pushboolean(L, o->audio->is_playing()); return 1; }
static int l_au_position(lua_State *L)   { lua_pushinteger(L, o->audio->position_ms()); return 1; }
static int l_au_duration(lua_State *L)   { lua_pushinteger(L, o->audio->duration_ms()); return 1; }
static int l_au_bluetooth(lua_State *L)  { lua_pushboolean(L, o->audio->is_bluetooth()); return 1; }

static int l_au_volume(lua_State *L)
{
    lua_pushboolean(L, o->audio->set_volume((int)luaL_checkinteger(L, 1)) == ORION_OK);
    return 1;
}

/* nil plus a reason rather than -1, so the failure shows where the file
   was loaded and not at the first sfx_play. */
static int l_au_sfx_load(lua_State *L)
{
    const int id = o->audio->sfx_load(luaL_checkstring(L, 1));

    if (id < 0)
    {
        lua_pushnil(L);
        lua_pushstring(L, "sound not loaded: missing, not a 48 kHz 16-bit WAV, "
                          "or out of memory");
        return 2;
    }
    lua_pushinteger(L, id);
    return 1;
}

static int l_au_sfx_play(lua_State *L)
{
    const int id  = (int)luaL_checkinteger(L, 1);
    const int vol = (int)luaL_optinteger(L, 2, 255);

    lua_pushboolean(L, o->audio->sfx_play(id, vol));
    return 1;
}

static int l_au_sfx_free(lua_State *L)
{
    o->audio->sfx_free((int)luaL_checkinteger(L, 1));
    return 0;
}

static int l_au_sfx_stop(lua_State *L) { (void)L; o->audio->sfx_stop(); return 0; }

/* wave_new(samples [, { rate =, loop =, bits = }]): samples is a table of
   signed numbers, or a string of them packed (little endian). */
static int l_au_wave_new(lua_State *L)
{
    const bool  str = (lua_type(L, 1) == LUA_TSTRING);
    int         rate = 48000, bits = 16, n, id;
    bool        loop = false;
    size_t      len = 0U;
    const char *s = NULL;
    int16_t    *pcm = NULL;

    if (!str) luaL_checktype(L, 1, LUA_TTABLE);
    if (!lua_isnoneornil(L, 2))
    {
        luaL_checktype(L, 2, LUA_TTABLE);
        lua_getfield(L, 2, "rate"); rate = (int)luaL_optnumber(L, -1, 48000); lua_pop(L, 1);
        lua_getfield(L, 2, "bits"); bits = (int)luaL_optnumber(L, -1, 16);    lua_pop(L, 1);
        lua_getfield(L, 2, "loop"); loop = lua_toboolean(L, -1);              lua_pop(L, 1);
    }
    luaL_argcheck(L, (rate >= 1000) && (rate <= 48000), 2, "rate 1000..48000");
    luaL_argcheck(L, (bits == 8) || (bits == 16), 2, "bits 8 or 16");
    if (str) { s = lua_tolstring(L, 1, &len); n = (int)(len / (size_t)(bits / 8)); }
    else n = (int)luaL_len(L, 1);
    luaL_argcheck(L, (n >= 2) && (n <= ORION_WAVE_FRAMES), 1, "2..240000 samples");
    /* the numbers are checked first: an error below would keep the slot */
    if (!str)
        for (int i = 1; i <= n; i++)
        {
            if (lua_rawgeti(L, 1, i) != LUA_TNUMBER) return luaL_error(L, "sample %d is not a number", i);
            lua_pop(L, 1);
        }

    id = o->audio->wave_new(n, rate, loop, &pcm);
    if (id < 0)
    {
        lua_pushnil(L);
        lua_pushstring(L, "no room: 16 waves at most, or out of memory");
        return 2;
    }
    for (int i = 0; i < n; i++)
    {
        const int top = (bits == 8) ? 127 : 32767;
        float     v;

        if (str && (bits == 8)) v = (float)(int8_t)s[i];
        else if (str) v = (float)(int16_t)((uint8_t)s[i * 2] | ((uint16_t)(uint8_t)s[i * 2 + 1] << 8));
        else { lua_rawgeti(L, 1, i + 1); v = (float)lua_tonumber(L, -1); lua_pop(L, 1); }
        if (!(v > (float)(-top - 1))) v = (float)(-top - 1);      /* NaN too */
        if (v > (float)top) v = (float)top;
        pcm[i] = (int16_t)((int)v * ((bits == 8) ? 256 : 1));
    }
    lua_pushinteger(L, id);
    return 1;
}

/* { freq =, pitch =, volume =, attack = } at `i`; a missing field keeps `n` */
static void au_note(lua_State *L, int i, orion_wave_note_t *n)
{
    if (lua_isnoneornil(L, i)) return;
    luaL_checktype(L, i, LUA_TTABLE);
    lua_getfield(L, i, "freq");   n->freq = (float)luaL_optnumber(L, -1, 0.0);
    lua_getfield(L, i, "pitch");  n->pitch = (float)luaL_optnumber(L, -1, n->pitch);
    lua_getfield(L, i, "volume"); n->volume = (int)luaL_optnumber(L, -1, n->volume);
    lua_getfield(L, i, "attack"); n->attack_ms = (int)luaL_optnumber(L, -1, n->attack_ms);
    lua_pop(L, 4);
}

static int l_au_wave_play(lua_State *L)          /* wave_play(id [, note]) -> voice */
{
    orion_wave_note_t n = { 0.0f, 1.0f, 128, 2, -1 };
    int v;
    au_note(L, 2, &n);
    if (n.volume < 0) n.volume = 0;
    v = o->audio->wave_play((int)luaL_checkinteger(L, 1), &n);
    if (v > 0) { lua_pushinteger(L, v); return 1; }
    lua_pushnil(L);
    lua_pushstring(L, "no such wave, or the audio is busy");
    return 2;
}

static int l_au_wave_set(lua_State *L)           /* wave_set(voice, note) -> bool */
{
    orion_wave_note_t n = { 0.0f, 0.0f, -1, 0, -1 };
    luaL_checktype(L, 2, LUA_TTABLE);
    au_note(L, 2, &n);
    lua_pushboolean(L, o->audio->wave_set((int)luaL_checkinteger(L, 1), &n));
    return 1;
}

static int l_au_wave_stop(lua_State *L)          /* wave_stop([voice [, release_ms]]) */
{
    orion_wave_note_t n = { 0.0f, 0.0f, -1, 0, 5 };
    if (lua_isnoneornil(L, 1)) { o->audio->wave_stop(0); return 0; }
    n.release_ms = (int)luaL_optnumber(L, 2, 5);
    if (n.release_ms < 0) n.release_ms = 0;
    (void)o->audio->wave_set((int)luaL_checkinteger(L, 1), &n);
    return 0;
}

static int l_au_wave_free(lua_State *L) { o->audio->wave_free((int)luaL_checkinteger(L, 1)); return 0; }

static int l_mi_rec(lua_State *L)
{
    const char *path = luaL_checkstring(L, 1);
    const char *src  = luaL_optstring(L, 2, "internal");
    const orion_result_t r =
        o->mic->rec_file(path, (strcmp(src, "headset") == 0) ? ORION_MIC_HEADSET
                                                             : ORION_MIC_INTERNAL);

    if (r != ORION_OK)
    {
        lua_pushnil(L);
        lua_pushstring(L, "cannot record (busy, or no headset?)");
        return 2;
    }
    lua_pushboolean(L, 1);
    return 1;
}

static int l_mi_stop(lua_State *L)     { (void)L; (void)o->mic->rec_stop(); return 0; }

/* rec_auto([src]): the system's name in /records */
static int l_mi_rec_auto(lua_State *L)
{
    const char *src = luaL_optstring(L, 1, "internal");
    const orion_result_t r =
        o->mic->rec_auto((strcmp(src, "headset") == 0) ? ORION_MIC_HEADSET : ORION_MIC_INTERNAL);
    if (r != ORION_OK)
    {
        orion_rec_info_t in;
        o->mic->rec_info(&in);
        lua_pushnil(L);
        lua_pushstring(L, (in.status != NULL) ? in.status : "cannot record");
        return 2;
    }
    lua_pushboolean(L, 1);
    return 1;
}

static int l_mi_rec_info(lua_State *L)
{
    orion_rec_info_t in;
    o->mic->rec_info(&in);
    lua_createtable(L, 0, 11);
    lua_pushboolean(L, in.recording);   lua_setfield(L, -2, "recording");
    lua_pushinteger(L, in.elapsed_ms);  lua_setfield(L, -2, "ms");
    lua_pushinteger(L, in.peak);        lua_setfield(L, -2, "peak");
    lua_pushinteger(L, in.lost);        lua_setfield(L, -2, "lost");
    lua_pushinteger(L, in.clipped);     lua_setfield(L, -2, "clipped");
    lua_pushinteger(L, in.gain);        lua_setfield(L, -2, "gain");
    lua_pushstring(L, (in.source == ORION_MIC_HEADSET) ? "headset" : "internal");
    lua_setfield(L, -2, "source");
    lua_pushboolean(L, in.headset);     lua_setfield(L, -2, "headset");
    lua_pushstring(L, (in.file != NULL) ? in.file : "");     lua_setfield(L, -2, "file");
    lua_pushstring(L, (in.status != NULL) ? in.status : ""); lua_setfield(L, -2, "status");
    lua_pushinteger(L, in.errors);      lua_setfield(L, -2, "errors");
    return 1;
}

/* --------------------------------------------------------------------------
   orion.music: the system queue (orion_music.c). Lua indexes are 1-based.
   -------------------------------------------------------------------------- */
static int l_mu_res(lua_State *L, orion_result_t r, const char *why)
{
    if (r == ORION_OK) { lua_pushboolean(L, 1); return 1; }
    lua_pushnil(L);
    lua_pushstring(L, why);
    return 2;
}

/* set_queue({paths}, [start]) : clear, add every path, play `start` (1) */
static int l_mu_set_queue(lua_State *L)
{
    luaL_checktype(L, 1, LUA_TTABLE);
    const lua_Integer start = luaL_optinteger(L, 2, 1);
    const lua_Integer n = (lua_Integer)lua_rawlen(L, 1);
    (void)o->music->clear();
    for (lua_Integer i = 1; i <= n; i++)
    {
        lua_rawgeti(L, 1, i);
        const char *p = lua_tostring(L, -1);
        const orion_result_t r = (p != NULL) ? o->music->add(p) : ORION_ERR_ARG;
        lua_pop(L, 1);
        if (r == ORION_ERR_MEMORY) break;      /* the queue is full: play what fits */
        if (r == ORION_ERR_MEMORY) return luaL_error(L, "music.set_queue: queue full at item %d", (int)i);
        if (r != ORION_OK) return luaL_error(L, "music.set_queue: item %d must be a \"shared/\" path", (int)i);
    }
    if (o->music->count() == 0) return l_mu_res(L, ORION_ERR_ARG, "empty queue");
    const orion_result_t r = o->music->play((int)start - 1);
    return l_mu_res(L, r, o->music->error());
}

static int l_mu_play(lua_State *L)
{
    const orion_result_t r = o->music->play((int)luaL_checkinteger(L, 1) - 1);
    return l_mu_res(L, r, (r == ORION_ERR_ARG) ? "no such track" : o->music->error());
}
static int l_mu_add(lua_State *L)
{
    const orion_result_t r = o->music->add(luaL_checkstring(L, 1));
    return l_mu_res(L, r, (r == ORION_ERR_MEMORY) ? "queue full" : "not a \"shared/\" path");
}
static int l_mu_clear(lua_State *L)  { (void)L; (void)o->music->clear(); return 0; }
static int l_mu_pause(lua_State *L)  { (void)L; o->music->pause();  return 0; }
static int l_mu_resume(lua_State *L) { (void)L; o->music->resume(); return 0; }
static int l_mu_toggle(lua_State *L) { (void)L; o->music->toggle(); return 0; }
static int l_mu_stop(lua_State *L)   { (void)L; o->music->stop();   return 0; }
static int l_mu_next(lua_State *L)   { lua_pushboolean(L, o->music->next() == ORION_OK); return 1; }
static int l_mu_prev(lua_State *L)   { lua_pushboolean(L, o->music->prev() == ORION_OK); return 1; }
/* seek(ms) -> true, or false when the track's format cannot (only FLAC can) */
static int l_mu_seek(lua_State *L)
{
    lua_pushboolean(L, o->music->seek_ms((int)luaL_checkinteger(L, 1)) == ORION_OK);
    return 1;
}

/* info() -> {state, index, count, path, pos, len} */
static int l_mu_info(lua_State *L)
{
    static const char *const ST[] = { "stopped", "playing", "paused" };
    const int st = o->music->state();
    const int i  = o->music->index();
    const char *p = o->music->path(i);
    lua_createtable(L, 0, 6);
    lua_pushstring(L, ST[(st >= 0 && st <= 2) ? st : 0]); lua_setfield(L, -2, "state");
    lua_pushinteger(L, i + 1);                  lua_setfield(L, -2, "index");
    lua_pushinteger(L, o->music->count());      lua_setfield(L, -2, "count");
    if (p != NULL) { lua_pushstring(L, p);      lua_setfield(L, -2, "path"); }
    lua_pushinteger(L, o->music->position_ms()); lua_setfield(L, -2, "pos");
    lua_pushinteger(L, o->music->duration_ms()); lua_setfield(L, -2, "len");
    return 1;
}

static int l_mu_path(lua_State *L)
{
    const char *p = o->music->path((int)luaL_checkinteger(L, 1) - 1);
    if (p == NULL) return 0;
    lua_pushstring(L, p);
    return 1;
}

static int l_mu_levels(lua_State *L)
{
    int l = 0, r = 0;
    (void)o->music->levels(&l, &r);
    lua_pushinteger(L, l); lua_pushinteger(L, r);
    return 2;
}

/* spectrum() -> a table of dB per band, or nil when silent or not available */
static int l_mu_spectrum(lua_State *L)
{
    float db[32];
    const int n = o->music->spectrum(db, 32);
    if (n <= 0) return 0;
    lua_createtable(L, n, 0);
    for (int i = 0; i < n; i++) { lua_pushnumber(L, (lua_Number)db[i]); lua_rawseti(L, -2, i + 1); }
    return 1;
}
static int l_mi_recording(lua_State *L){ lua_pushboolean(L, o->mic->is_recording()); return 1; }
static int l_mi_seconds(lua_State *L)  { lua_pushinteger(L, o->mic->rec_seconds()); return 1; }
static int l_mi_gain(lua_State *L)
{
    lua_pushboolean(L, o->mic->set_gain((int)luaL_checkinteger(L, 1)) == ORION_OK);
    return 1;
}

static int l_mi_level(lua_State *L)
{
    const int v = o->mic->level();

    /* -1 means "not listening": nil in Lua */
    if (v < 0) lua_pushnil(L); else lua_pushinteger(L, v);
    return 1;
}

static int l_mi_listen(lua_State *L)
{
    const char *src = luaL_optstring(L, 1, "internal");
    const int   hz  = (int)luaL_optinteger(L, 2, 8000);
    const orion_result_t r =
        o->mic->listen((strcmp(src, "headset") == 0) ? ORION_MIC_HEADSET
                                                     : ORION_MIC_INTERNAL, hz);

    if (r != ORION_OK)
    {
        lua_pushnil(L);
        /* the two usual reasons */
        lua_pushstring(L, "listen refused: hz must divide 48000, "
                          "and the microphone must not be recording");
        return 2;
    }
    lua_pushboolean(L, 1);
    return 1;
}

static int l_mi_listen_stop(lua_State *L) { (void)L; (void)o->mic->listen_stop(); return 0; }

static int l_mi_rate(lua_State *L) { lua_pushinteger(L, o->mic->rate()); return 1; }

/* Samples as a table of numbers, because apps do arithmetic on them.
 * At most 512 per call: 64 ms at 8 kHz, enough for a guitar note. */
static int l_mi_read(lua_State *L)
{
    /* Read in pieces of 64: a 1 KB array on the stack, at the bottom of
       the Lua call chain, is too much. */
    int16_t   pezzo[64];
    const int tetto  = 512;
    int       voluti = (int)luaL_optinteger(L, 1, 256);
    int       tot    = 0;

    if (voluti > tetto) voluti = tetto;
    if (voluti < 0)     voluti = 0;

    lua_createtable(L, voluti, 0);
    while (tot < voluti)
    {
        const int n = ((voluti - tot) < (int)(sizeof pezzo / sizeof pezzo[0]))
                        ? (voluti - tot)
                        : (int)(sizeof pezzo / sizeof pezzo[0]);
        const int letti = o->mic->read_pcm(pezzo, n);

        if (letti <= 0) break;      /* ring empty: return what there is */
        for (int i = 0; i < letti; i++)
        {
            lua_pushinteger(L, pezzo[i]);
            lua_rawseti(L, -2, tot + i + 1);
        }
        tot += letti;
    }
    return 1;
}

/* ==========================================================================
 *  System
 * ========================================================================== */
static int l_ms(lua_State *L)          { lua_pushinteger(L, o->sys->ms()); return 1; }
static int l_battery(lua_State *L)     { lua_pushinteger(L, o->sys->battery()); return 1; }
static int l_is_charging(lua_State *L) { lua_pushboolean(L, o->sys->is_charging()); return 1; }
static int l_version(lua_State *L)     { lua_pushstring(L, o->sys->version()); return 1; }
static int l_exit(lua_State *L)        { (void)L; o->sys->exit(); return 0; }

static int l_date_time(lua_State *L)
{
    int a, me, g, h, mi, s;

    o->sys->date_time(&a, &me, &g, &h, &mi, &s);
    lua_pushinteger(L, a);  lua_pushinteger(L, me); lua_pushinteger(L, g);
    lua_pushinteger(L, h);  lua_pushinteger(L, mi); lua_pushinteger(L, s);
    return 6;
}

/* orion.sys.alarm(id, year, month, day, hour, minute, title) -> true, or
   nil and a reason. Alarms are 0.4.0: older firmware says so. */
static bool alarm_c(lua_State *L)
{
    if ((o->version >= 0x000400u) && (o->sys->alarm_set != NULL)) return true;
    lua_pushnil(L);
    lua_pushstring(L, "alarms not in this firmware");
    return false;
}

static int l_alarm(lua_State *L)
{
    orion_result_t r;

    if (!alarm_c(L)) return 2;
    r = o->sys->alarm_set(luaL_checkstring(L, 1),
                          (int)luaL_checkinteger(L, 2), (int)luaL_checkinteger(L, 3),
                          (int)luaL_checkinteger(L, 4), (int)luaL_checkinteger(L, 5),
                          (int)luaL_checkinteger(L, 6), luaL_optstring(L, 7, ""));
    if (r == ORION_OK) { lua_pushboolean(L, 1); return 1; }
    lua_pushnil(L);
    lua_pushstring(L, (r == ORION_ERR_ARG)      ? "no such date, or not in the future" :
                      (r == ORION_ERR_NO_SPACE) ? "32 alarms already" : "card error");
    return 2;
}

static int l_alarm_clear(lua_State *L)
{
    if (!alarm_c(L)) return 2;
    lua_pushboolean(L, o->sys->alarm_clear(luaL_optstring(L, 1, NULL)) == ORION_OK);
    return 1;
}

static int l_alarms(lua_State *L)
{
    orion_alarm_t a;

    if (!alarm_c(L)) return 2;
    lua_newtable(L);
    for (int i = 0; o->sys->alarm_get(i, &a); i++)
    {
        lua_createtable(L, 0, 7);
        lua_pushstring(L, a.id);     lua_setfield(L, -2, "id");
        lua_pushinteger(L, a.year);  lua_setfield(L, -2, "year");
        lua_pushinteger(L, a.month); lua_setfield(L, -2, "month");
        lua_pushinteger(L, a.day);   lua_setfield(L, -2, "day");
        lua_pushinteger(L, a.hour);  lua_setfield(L, -2, "hour");
        lua_pushinteger(L, a.minute);lua_setfield(L, -2, "minute");
        lua_pushstring(L, a.title);  lua_setfield(L, -2, "title");
        lua_rawseti(L, -2, i + 1);
    }
    return 1;
}

static int l_content_area(lua_State *L)
{
    int x, y, w, h;

    o->sys->content_area(&x, &y, &w, &h);
    lua_pushinteger(L, x); lua_pushinteger(L, y);
    lua_pushinteger(L, w); lua_pushinteger(L, h);
    return 4;
}

static int l_log(lua_State *L)
{
    o->sys->log("%s", luaL_checkstring(L, 1));
    return 0;
}

/* ==========================================================================
 *  Registration
 * ========================================================================== */
/* luaL_newlib() needs an array, not a pointer: count the entries here. */
static void tabella(lua_State *L, const char *nome, const luaL_Reg *f)
{
    int n = 0;

    while (f[n].name != NULL) n++;
    lua_createtable(L, 0, n);
    luaL_setfuncs(L, f, 0);
    lua_setfield(L, -2, nome);
}


/* ==========================================================================
 *  Images
 * ========================================================================== */
#define MT_IMG  "orion.image"

typedef struct { orion_bitmap_t *b; } img_box_t;

static img_box_t *ibox(lua_State *Ls)
{
    return (img_box_t *)luaL_checkudata(Ls, 1, MT_IMG);
}

static int l_img_size(lua_State *Ls)
{
    img_box_t *x = ibox(Ls);
    int        w = 0, h = 0;

    if (x->b != NULL) o->gfx->bitmap_size(x->b, &w, &h);
    lua_pushinteger(Ls, w); lua_pushinteger(Ls, h);
    return 2;
}

static int l_img_draw(lua_State *Ls)
{
    img_box_t *x = ibox(Ls);

    if (x->b != NULL)
        o->gfx->bitmap_draw(coord(Ls, 2), coord(Ls, 3), x->b);
    return 0;
}

static int l_img_free(lua_State *Ls)
{
    img_box_t *x = ibox(Ls);

    if (x->b != NULL) { o->gfx->bitmap_free(x->b); x->b = NULL; }
    return 0;
}

static const luaL_Reg IMGMT[] = {
    {"size", l_img_size}, {"draw", l_img_draw}, {"free", l_img_free},
    {NULL, NULL}
};

/* orion.gfx.blit(x, y, w, h, data [, mode]) since 0.5.0: a 1-bit picture
   from a string, rows of ceil(w/8) bytes. A short string is an error here
   rather than a silent nothing in the firmware. */
static int l_gfx_blit(lua_State *Ls)
{
    size_t      len;
    const int   x = (int)luaL_checkinteger(Ls, 1), y = (int)luaL_checkinteger(Ls, 2);
    const int   w = (int)luaL_checkinteger(Ls, 3), h = (int)luaL_checkinteger(Ls, 4);
    const char *d = luaL_checklstring(Ls, 5, &len);
    const int   mode = (int)luaL_optinteger(Ls, 6, ORION_BLIT_INK);

    if ((w <= 0) || (h <= 0)) return 0;
    if (len < (size_t)((w + 7) / 8) * (size_t)h)
        return luaL_error(Ls, "blit: %d bytes for %dx%d, %d needed",
                          (int)len, w, h, ((w + 7) / 8) * h);
    if (o->gfx->blit != NULL)
        o->gfx->blit(x, y, w, h, (const uint8_t *)d, len, mode);
    return 0;
}

/* Returns nil and a message on failure, like the other loaders. */
static int l_gfx_image(lua_State *Ls)
{
    const char     *path = luaL_checkstring(Ls, 1);
    orion_bitmap_t *b;
    img_box_t      *x;

    if (o->gfx->bitmap_load == NULL)
    {
        lua_pushnil(Ls);
        lua_pushstring(Ls, "images are not available in this firmware");
        return 2;
    }

    b = o->gfx->bitmap_load(path);
    if (b == NULL)
    {
        lua_pushnil(Ls);
        lua_pushstring(Ls, "not loaded: path outside the sandbox, "
                           "missing file, not an .obm, or out of memory");
        return 2;
    }

    x    = (img_box_t *)lua_newuserdatauv(Ls, sizeof(img_box_t), 0);
    x->b = b;
    luaL_setmetatable(Ls, MT_IMG);
    return 1;
}

/* The common patterns by name: ordered and symmetric, so 50% is a
   checkerboard and not lines. */
static const struct { const char *nome; uint8_t pat[8]; } RETINI[] = {
    /* 1 = white, fewer bits = darker */
    { "black",   { 0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x00 } },
    { "dark",    { 0x88,0x00,0x22,0x00,0x88,0x00,0x22,0x00 } },  /* 1 white in 8 */
    { "gray",    { 0xAA,0x55,0xAA,0x55,0xAA,0x55,0xAA,0x55 } },  /* checkerboard */
    { "light",   { 0x77,0xFF,0xDD,0xFF,0x77,0xFF,0xDD,0xFF } },  /* 1 black in 8 */
    { "white",   { 0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF } },
    { "hlines",  { 0xFF,0x00,0xFF,0x00,0xFF,0x00,0xFF,0x00 } },
    { "vlines",  { 0xAA,0xAA,0xAA,0xAA,0xAA,0xAA,0xAA,0xAA } },
    { "grid",    { 0xFF,0xAA,0xFF,0xAA,0xFF,0xAA,0xFF,0xAA } },
};

/* set_pattern(name), set_pattern({8 bytes}) or set_pattern(nil) for solid. */
static int l_set_pattern(lua_State *Ls)
{
    uint8_t pat[8];

    if (lua_isnoneornil(Ls, 1)) { o->gfx->set_pattern(NULL); return 0; }

    if (lua_type(Ls, 1) == LUA_TSTRING)
    {
        const char *n = lua_tostring(Ls, 1);

        for (size_t i = 0; i < (sizeof RETINI / sizeof RETINI[0]); i++)
        {
            if (strcmp(n, RETINI[i].nome) == 0)
            {
                o->gfx->set_pattern(RETINI[i].pat);
                return 0;
            }
        }
        return luaL_error(Ls, "unknown pattern: %s", n);
    }

    luaL_checktype(Ls, 1, LUA_TTABLE);
    for (int i = 0; i < 8; i++)
    {
        lua_rawgeti(Ls, 1, i + 1);
        pat[i] = (uint8_t)luaL_optinteger(Ls, -1, 0xFF);
        lua_pop(Ls, 1);
    }
    o->gfx->set_pattern(pat);
    return 0;
}

static const luaL_Reg GFX[] = {
    {"clear", l_clear}, {"pixel", l_pixel}, {"line", l_line},
    {"rect", l_rect},   {"fill_rect", l_fill_rect},
    {"set_pattern", l_set_pattern},
    {"text", l_text},   {"text_width", l_text_width},
    {"system_font", l_system_font}, {"set_font", l_set_font},
    {"font_metrics", l_font_metrics},
    {"image", l_gfx_image}, {"blit", l_gfx_blit},
    {"present", l_present}, {"present_area", l_present_area},
    {"set_clip", l_set_clip}, {"clear_clip", l_clear_clip},
    {NULL, NULL}
};

static const luaL_Reg INPUT[] = {
    {"read", l_read}, {"events", l_events}, {"is_down", l_is_down},
    {NULL, NULL}
};

static const luaL_Reg FS[] = {
    {"open", l_fs_open}, {"read_all", l_fs_read_all}, {"write_all", l_fs_write_all},
    {"exists", l_fs_exists}, {"size", l_fs_size}, {"remove", l_fs_remove},
    {"rename", l_fs_rename}, {"make_dir", l_fs_make_dir},
    {"list", l_fs_list}, {"free_space", l_fs_free_space},
    {NULL, NULL}
};

static const luaL_Reg PREF[] = {
    {"get", l_pref_get}, {"set", l_pref_set},
    {NULL, NULL}
};

static const luaL_Reg FILEMT[] = {
    {"read", l_f_read}, {"write", l_f_write}, {"close", l_f_close},
    {"seek", l_f_seek}, {"tell", l_f_tell},
    {NULL, NULL}
};

static const luaL_Reg AUDIO[] = {
    {"play_file", l_au_play}, {"stop", l_au_stop}, {"is_playing", l_au_playing},
    {"set_volume", l_au_volume}, {"position_ms", l_au_position},
    {"duration_ms", l_au_duration}, {"is_bluetooth", l_au_bluetooth},
    {"sfx_load", l_au_sfx_load}, {"sfx_play", l_au_sfx_play},
    {"sfx_free", l_au_sfx_free}, {"sfx_stop", l_au_sfx_stop},
    {"wave_new", l_au_wave_new}, {"wave_play", l_au_wave_play}, {"wave_set", l_au_wave_set},
    {"wave_stop", l_au_wave_stop}, {"wave_free", l_au_wave_free},
    {NULL, NULL}
};

/* ==========================================================================
 *  Maths
 * ==========================================================================
 * Only what the chip does better than Lua's math library.
 */
static int l_mt_sincos(lua_State *L)
{
    float s = 0.0f, c = 0.0f;

    o->math->sincos((float)luaL_checknumber(L, 1), &s, &c);
    /* sine and cosine together, the coprocessor computes both */
    lua_pushnumber(L, (lua_Number)s);
    lua_pushnumber(L, (lua_Number)c);
    return 2;
}

static int l_mt_atan2(lua_State *L)
{
    lua_pushnumber(L, (lua_Number)o->math->atan2((float)luaL_checknumber(L, 1),
                                                 (float)luaL_checknumber(L, 2)));
    return 1;
}

static int l_mt_dist(lua_State *L)
{
    lua_pushnumber(L, (lua_Number)o->math->dist((float)luaL_checknumber(L, 1),
                                                (float)luaL_checknumber(L, 2)));
    return 1;
}

static const luaL_Reg MATH[] = {
    {"sincos", l_mt_sincos}, {"atan2", l_mt_atan2}, {"dist", l_mt_dist},
    {NULL, NULL}
};

static const luaL_Reg MIC[] = {
    {"rec_file", l_mi_rec}, {"rec_stop", l_mi_stop},
    {"is_recording", l_mi_recording}, {"rec_seconds", l_mi_seconds},
    {"set_gain", l_mi_gain}, {"level", l_mi_level},
    {"listen", l_mi_listen}, {"listen_stop", l_mi_listen_stop},
    {"read", l_mi_read}, {"rate", l_mi_rate},
    {"rec_auto", l_mi_rec_auto}, {"rec_info", l_mi_rec_info},
    {NULL, NULL}
};

/* --------------------------------------------------------------------------
   orion.gps (0.7.0): the GPS of boards without the radio module.
   -------------------------------------------------------------------------- */
static int l_gp_available(lua_State *L) { lua_pushboolean(L, o->gps->available()); return 1; }

static int l_gp_on(lua_State *L)
{
    const orion_result_t r = o->gps->on();
    if (r == ORION_OK) { lua_pushboolean(L, 1); return 1; }
    lua_pushnil(L);
    lua_pushstring(L, (r == ORION_ERR_NOT_FOUND) ? "no GPS on this board" : "the GPS did not start");
    return 2;
}

static int l_gp_off(lua_State *L) { (void)L; o->gps->off(); return 0; }

/* lat/lon in degrees for arithmetic, and lat_e7/lon_e7 exact: Lua numbers
   are 32-bit floats here, and the sixth decimal of a float latitude is
   noise. */
static int l_gp_info(lua_State *L)
{
    orion_gps_info_t g;
    o->gps->info(&g);
    lua_createtable(L, 0, 24);
    lua_pushboolean(L, g.on);              lua_setfield(L, -2, "on");
    lua_pushinteger(L, g.on_s);            lua_setfield(L, -2, "on_s");
    lua_pushinteger(L, (lua_Integer)g.bytes);     lua_setfield(L, -2, "bytes");
    lua_pushinteger(L, (lua_Integer)g.sentences); lua_setfield(L, -2, "sentences");
    lua_pushinteger(L, (lua_Integer)g.errors);    lua_setfield(L, -2, "errors");
    if (g.quiet_ms >= 0) { lua_pushinteger(L, g.quiet_ms); lua_setfield(L, -2, "quiet_ms"); }
    lua_pushboolean(L, g.fix);             lua_setfield(L, -2, "fix");
    lua_pushinteger(L, g.mode);            lua_setfield(L, -2, "mode");
    if (g.pos_ok)
    {
        lua_pushnumber(L, (lua_Number)g.lat_e7 / 1e7);  lua_setfield(L, -2, "lat");
        lua_pushnumber(L, (lua_Number)g.lon_e7 / 1e7);  lua_setfield(L, -2, "lon");
        lua_pushinteger(L, (lua_Integer)g.lat_e7);      lua_setfield(L, -2, "lat_e7");
        lua_pushinteger(L, (lua_Integer)g.lon_e7);      lua_setfield(L, -2, "lon_e7");
        lua_pushinteger(L, g.pos_age_s);                lua_setfield(L, -2, "age");
    }
    if (g.alt_ok)  { lua_pushnumber(L, (lua_Number)g.alt_dm / 10);  lua_setfield(L, -2, "alt"); }
    lua_pushinteger(L, g.used);            lua_setfield(L, -2, "used");
    lua_pushinteger(L, g.in_view);         lua_setfield(L, -2, "in_view");
    if (g.hdop_ok) { lua_pushnumber(L, (lua_Number)g.hdop / 100);   lua_setfield(L, -2, "hdop"); }
    if (g.utc_ok)
    {
        lua_createtable(L, 0, 6);
        lua_pushinteger(L, g.year);  lua_setfield(L, -2, "year");
        lua_pushinteger(L, g.month); lua_setfield(L, -2, "month");
        lua_pushinteger(L, g.day);   lua_setfield(L, -2, "day");
        lua_pushinteger(L, g.hour);  lua_setfield(L, -2, "hour");
        lua_pushinteger(L, g.min);   lua_setfield(L, -2, "min");
        lua_pushinteger(L, g.sec);   lua_setfield(L, -2, "sec");
        lua_setfield(L, -2, "utc");
    }
    lua_pushinteger(L, g.signal);          lua_setfield(L, -2, "signal");
    return 1;
}

static int l_gp_satellites(lua_State *L)
{
    orion_gps_sat_t s[24];
    const int n = o->gps->satellites(s, 24);
    lua_createtable(L, (n > 0) ? n : 0, 0);
    for (int i = 0; i < n; i++)
    {
        char sys[2] = { s[i].sys, '\0' };
        lua_createtable(L, 0, 3);
        lua_pushstring(L, sys);       lua_setfield(L, -2, "sys");
        lua_pushinteger(L, s[i].prn); lua_setfield(L, -2, "prn");
        lua_pushinteger(L, s[i].snr); lua_setfield(L, -2, "snr");
        lua_rawseti(L, -2, i + 1);
    }
    return 1;
}

/* --------------------------------------------------------------------------
   orion.video (0.7.0): blocking playback, then the app redraws.
   -------------------------------------------------------------------------- */
static int l_vi_available(lua_State *L) { lua_pushboolean(L, o->video->available()); return 1; }

static int l_vi_play(lua_State *L)
{
    const int r = o->video->play(luaL_checkstring(L, 1));
    if (r >= 0) { lua_pushboolean(L, 1); return 1; }
    lua_pushnil(L);
    lua_pushstring(L, o->video->error());
    return 2;
}

static int l_vi_stats(lua_State *L)
{
    int f = 0, ms = 0, sk = 0, g = 0;
    o->video->stats(&f, &ms, &sk, &g);
    lua_createtable(L, 0, 4);
    lua_pushinteger(L, f);  lua_setfield(L, -2, "frames");
    lua_pushinteger(L, ms); lua_setfield(L, -2, "ms");
    lua_pushinteger(L, sk); lua_setfield(L, -2, "skipped");
    lua_pushinteger(L, g);  lua_setfield(L, -2, "gaps");
    return 1;
}

static const luaL_Reg VIDEO[] = {
    {"available", l_vi_available}, {"play", l_vi_play}, {"stats", l_vi_stats},
    {NULL, NULL}
};

/* --------------------------------------------------------------------------
   orion.gb (0.14.0): blocking, as orion.video.
   -------------------------------------------------------------------------- */
static int l_gb_available(lua_State *L) { lua_pushboolean(L, o->gb->available()); return 1; }

static int l_gb_play(lua_State *L)
{
    const int r = o->gb->play(luaL_checkstring(L, 1), lua_toboolean(L, 2));
    if (r >= 0) { lua_pushboolean(L, 1); return 1; }
    lua_pushnil(L);
    lua_pushstring(L, o->gb->error());
    return 2;
}

static int l_gb_stats(lua_State *L)
{
    int f = 0, ms = 0, sh = 0, cpu = 0, g = 0;
    o->gb->stats(&f, &ms, &sh, &cpu, &g);
    lua_createtable(L, 0, 5);
    lua_pushinteger(L, f);   lua_setfield(L, -2, "frames");
    lua_pushinteger(L, ms);  lua_setfield(L, -2, "ms");
    lua_pushinteger(L, sh);  lua_setfield(L, -2, "shown");
    lua_pushinteger(L, cpu); lua_setfield(L, -2, "cpu");
    lua_pushinteger(L, g);   lua_setfield(L, -2, "gaps");
    return 1;
}

static int l_gb_size(lua_State *L) { lua_pushinteger(L, o->gb->size((int)luaL_optinteger(L, 1, -1))); return 1; }

static const luaL_Reg GB[] = {
    {"size", l_gb_size},
    {"available", l_gb_available}, {"play", l_gb_play}, {"stats", l_gb_stats},
    {NULL, NULL}
};


static const luaL_Reg GPS[] = {
    {"available", l_gp_available}, {"on", l_gp_on}, {"off", l_gp_off},
    {"info", l_gp_info}, {"satellites", l_gp_satellites},
    {NULL, NULL}
};

static const luaL_Reg MUSIC[] = {
    {"set_queue", l_mu_set_queue}, {"add", l_mu_add}, {"clear", l_mu_clear},
    {"play", l_mu_play}, {"pause", l_mu_pause}, {"resume", l_mu_resume},
    {"toggle", l_mu_toggle}, {"stop", l_mu_stop}, {"next", l_mu_next},
    {"prev", l_mu_prev}, {"info", l_mu_info}, {"path", l_mu_path},
    {"levels", l_mu_levels}, {"spectrum", l_mu_spectrum}, {"seek", l_mu_seek},
    {NULL, NULL}
};


/* ==========================================================================
 *  Dialogs
 * ==========================================================================
 * orion_ui.c answers with a callback. The Lua function opens the dialog and
 * yields; app_lua.c resumes the coroutine with the answer, so for the app
 * `local ok = orion.ui.confirm("...")` simply returns.
 */
#define SCELTA_MAX_N  16
#define SCELTA_MAX_L  32

static bool ui_pronta = false;
static int  ui_kind   = 0;          /* 1 yes/no, 2 text, 3 choice */
static bool ui_si     = false;
static bool ui_annull = false;
static char ui_testo[64];
static int  ui_indice = -1;

/* copied: the dialog outlives the Lua strings */
static char        scelta_buf[SCELTA_MAX_N][SCELTA_MAX_L];
static const char *scelta_ptr[SCELTA_MAX_N];

static void cb_si(bool yes, void *c)
{
    (void)c; ui_kind = 1; ui_si = yes; ui_pronta = true;
}
static void cb_testo(const char *t, void *c)
{
    (void)c; ui_kind = 2; ui_annull = (t == NULL);
    if (t != NULL) snprintf(ui_testo, sizeof ui_testo, "%s", t);
    ui_pronta = true;
}
static void cb_scelta(int i, void *c)
{
    (void)c; ui_kind = 3; ui_indice = i; ui_pronta = true;
}

bool orion_lua_ui_pronta(void) { return ui_pronta; }

int orion_lua_ui_spingi(lua_State *Ls)
{
    ui_pronta = false;
    switch (ui_kind)
    {
        case 1: lua_pushboolean(Ls, ui_si); break;
        case 2: if (ui_annull) lua_pushnil(Ls);
                else           lua_pushstring(Ls, ui_testo);
                break;
        /* 1-based index for Lua; cancel stays nil. */
        case 3: if (ui_indice < 0) lua_pushnil(Ls);
                else               lua_pushinteger(Ls, ui_indice + 1);
                break;
        default: lua_pushnil(Ls); break;
    }
    return 1;
}

/* continuation: the answer is already on the stack */
static int ui_ripresa(lua_State *Ls, int status, lua_KContext kc)
{
    (void)Ls; (void)status; (void)kc;
    return 1;
}

static int l_ui_confirm(lua_State *Ls)
{
    o->ui->confirm(luaL_checkstring(Ls, 1), cb_si, NULL);
    return lua_yieldk(Ls, 0, 0, ui_ripresa);
}

static int l_ui_ask_text(lua_State *Ls)
{
    o->ui->ask_text(luaL_checkstring(Ls, 1),
                    luaL_optstring(Ls, 2, ""), cb_testo, NULL);
    return lua_yieldk(Ls, 0, 0, ui_ripresa);
}

static int l_ui_choose(lua_State *Ls)
{
    const char *tit = luaL_checkstring(Ls, 1);
    int         n, i;

    luaL_checktype(Ls, 2, LUA_TTABLE);
    n = (int)luaL_len(Ls, 2);
    if (n > SCELTA_MAX_N) n = SCELTA_MAX_N;

    for (i = 0; i < n; i++)
    {
        const char *v;

        lua_rawgeti(Ls, 2, i + 1);
        v = lua_tostring(Ls, -1);
        snprintf(scelta_buf[i], SCELTA_MAX_L, "%s", (v != NULL) ? v : "?");
        lua_pop(Ls, 1);
        scelta_ptr[i] = scelta_buf[i];
    }

    o->ui->choose(tit, scelta_ptr, n, cb_scelta, NULL);
    return lua_yieldk(Ls, 0, 0, ui_ripresa);
}

/* notice() yields too, so the app always redraws after any dialog. */
static int l_ui_notice(lua_State *Ls)
{
    o->ui->notice(luaL_checkstring(Ls, 1));
    return lua_yieldk(Ls, 0, 0, ui_ripresa);
}

static const luaL_Reg UI[] = {
    {"confirm", l_ui_confirm}, {"ask_text", l_ui_ask_text},
    {"choose",  l_ui_choose},  {"notice",   l_ui_notice},
    {NULL, NULL}
};


/* ==========================================================================
 *  Memory blocks
 * ==========================================================================
 * A pointer means nothing in Lua and byte-by-byte access to PSRAM is slow,
 * so a block is an object that moves data in large pieces:
 *
 *     local b = orion.mem.alloc(2 * 1024 * 1024)
 *     b:load("data/track.raw")          -- file to block, without Lua strings
 *     local s = b:read(0, 512)          -- a piece, as a string
 *     b:free()
 */
#define MT_MEM  "orion.mem"

/* Transit buffer between card and block. Static, too big for the stack;
   16 KB pieces, because pieces smaller than a sector make FatFs read,
   modify and write the sector on every call. */
#define TRANSITO  (16U * 1024U)
static uint8_t transito[TRANSITO];

typedef struct { uint8_t *p; uint32_t n; } mem_box_t;

static mem_box_t *mbox(lua_State *Ls)
{
    return (mem_box_t *)luaL_checkudata(Ls, 1, MT_MEM);
}

/* bounds checked here: a wrong offset into PSRAM gives no error */
static bool estremi(lua_State *Ls, const mem_box_t *b, lua_Integer off,
                    lua_Integer n)
{
    if (b->p == NULL)                         { lua_pushnil(Ls); lua_pushstring(Ls, "block freed");   return false; }
    if ((off < 0) || (n < 0))                 { lua_pushnil(Ls); lua_pushstring(Ls, "negative offset");   return false; }
    if (((lua_Integer)b->n - off) < n)        { lua_pushnil(Ls); lua_pushstring(Ls, "outside the block");  return false; }
    return true;
}

static int l_m_size(lua_State *Ls)
{
    lua_pushinteger(Ls, mbox(Ls)->n); return 1;
}

static int l_m_is_fast(lua_State *Ls)
{
    const mem_box_t *b = mbox(Ls);

    lua_pushboolean(Ls, (b->p != NULL) && o->mem->is_fast(b->p));
    return 1;
}

static int l_m_free(lua_State *Ls)
{
    mem_box_t *b = mbox(Ls);

    if (b->p != NULL) { o->mem->free(b->p); b->p = NULL; b->n = 0U; }
    return 0;
}

static int l_m_write(lua_State *Ls)
{
    mem_box_t  *b   = mbox(Ls);
    lua_Integer off = luaL_checkinteger(Ls, 2);
    size_t      n   = 0U;
    const char *s   = luaL_checklstring(Ls, 3, &n);

    if (!estremi(Ls, b, off, (lua_Integer)n)) return 2;
    memcpy(b->p + off, s, n);
    lua_pushinteger(Ls, (lua_Integer)n);
    return 1;
}

static int l_m_read(lua_State *Ls)
{
    mem_box_t  *b   = mbox(Ls);
    lua_Integer off = luaL_checkinteger(Ls, 2);
    lua_Integer n   = luaL_checkinteger(Ls, 3);

    if (!estremi(Ls, b, off, n)) return 2;

    /* At most 4 KB per call: the string goes into the Lua heap. */
    if (n > 4096) n = 4096;
    lua_pushlstring(Ls, (const char *)(b->p + off), (size_t)n);
    return 1;
}

/* b:load(path [, off [, n]]): file into block */
static int l_m_load(lua_State *Ls)
{
    mem_box_t    *b    = mbox(Ls);
    const char   *path = luaL_checkstring(Ls, 2);
    lua_Integer   off  = luaL_optinteger(Ls, 3, 0);
    lua_Integer   max  = luaL_optinteger(Ls, 4, -1);
    orion_file_t *f;
    lua_Integer   tot  = 0;

    if (b->p == NULL) { lua_pushnil(Ls); lua_pushstring(Ls, "block freed"); return 2; }
    if (max < 0) max = (lua_Integer)b->n - off;
    if (!estremi(Ls, b, off, max)) return 2;

    f = o->fs->open(path, ORION_READ);
    if (f == NULL) { lua_pushnil(Ls); lua_pushstring(Ls, "cannot open file"); return 2; }

    while (tot < max)
    {
        const int voluti = ((max - tot) < (lua_Integer)TRANSITO)
                             ? (int)(max - tot) : (int)TRANSITO;
        const int letti  = o->fs->read(f, transito, voluti);

        if (letti <= 0) break;
        memcpy(b->p + off + tot, transito, (size_t)letti);
        tot += letti;
    }
    o->fs->close(f);

    lua_pushinteger(Ls, tot);
    return 1;
}

/* b:save(path [, off [, n]]): block into file */
static int l_m_save(lua_State *Ls)
{
    mem_box_t    *b    = mbox(Ls);
    const char   *path = luaL_checkstring(Ls, 2);
    lua_Integer   off  = luaL_optinteger(Ls, 3, 0);
    lua_Integer   n    = luaL_optinteger(Ls, 4, -1);
    orion_file_t *f;
    lua_Integer   tot  = 0;

    if (b->p == NULL) { lua_pushnil(Ls); lua_pushstring(Ls, "block freed"); return 2; }
    if (n < 0) n = (lua_Integer)b->n - off;
    if (!estremi(Ls, b, off, n)) return 2;

    f = o->fs->open(path, ORION_WRITE);
    if (f == NULL) { lua_pushnil(Ls); lua_pushstring(Ls, "cannot open file"); return 2; }

    while (tot < n)
    {
        const int quanti = ((n - tot) < (lua_Integer)TRANSITO)
                             ? (int)(n - tot) : (int)TRANSITO;
        int       scritti;

        /* Through the transit buffer, so the SDMMC DMA never reads from
           PSRAM. */
        memcpy(transito, b->p + off + tot, (size_t)quanti);
        scritti = o->fs->write(f, transito, quanti);

        if (scritti <= 0) break;
        tot += scritti;
    }
    o->fs->close(f);

    lua_pushinteger(Ls, tot);
    return 1;
}

static const luaL_Reg MEMMT[] = {
    {"size", l_m_size}, {"is_fast", l_m_is_fast}, {"free", l_m_free},
    {"read", l_m_read}, {"write",   l_m_write},
    {"load", l_m_load}, {"save",    l_m_save},
    {NULL, NULL}
};

static int l_mem_alloc(lua_State *Ls)
{
    const lua_Integer  byte = luaL_checkinteger(Ls, 1);
    const char        *dove = luaL_optstring(Ls, 2, "any");
    mem_box_t         *b;
    void              *p;

    if (byte <= 0) { lua_pushnil(Ls); lua_pushstring(Ls, "invalid size"); return 2; }

    p = o->mem->alloc((int)byte, (strcmp(dove, "fast") == 0) ? ORION_MEM_FAST
                                                             : ORION_MEM_ANY);
    if (p == NULL)
    {
        lua_pushnil(Ls);
        lua_pushstring(Ls, "out of memory");
        return 2;
    }

    b    = (mem_box_t *)lua_newuserdatauv(Ls, sizeof(mem_box_t), 0);
    b->p = (uint8_t *)p;
    b->n = (uint32_t)byte;
    luaL_setmetatable(Ls, MT_MEM);
    return 1;
}

static int l_mem_free_fast(lua_State *Ls)
{
    lua_pushinteger(Ls, o->mem->free_fast()); return 1;
}
static int l_mem_free_large(lua_State *Ls)
{
    lua_pushinteger(Ls, o->mem->free_large()); return 1;
}

static const luaL_Reg MEM[] = {
    {"alloc", l_mem_alloc},
    {"free_fast", l_mem_free_fast}, {"free_large", l_mem_free_large},
    {NULL, NULL}
};

static int l_set_fps(lua_State *Ls)
{
    o->sys->set_fps((int)luaL_checkinteger(Ls, 1));
    return 0;
}

/* since 0.5.0; on an older firmware the fields are NULL and these do
   nothing, which is the right fallback for both. */
static int l_status_bar(lua_State *Ls)
{
    o->sys->status_bar(lua_toboolean(Ls, 1));
    return 0;
}

static int l_sleep_after(lua_State *Ls)
{
    if (o->sys->sleep_after != NULL)
        o->sys->sleep_after((int)luaL_checkinteger(Ls, 1));
    return 0;
}

static int l_fps(lua_State *Ls)
{
    lua_pushinteger(Ls, o->sys->fps());
    return 1;
}

static const luaL_Reg SYS[] = {
    {"ms", l_ms}, {"set_fps", l_set_fps}, {"fps", l_fps}, {"battery", l_battery}, {"is_charging", l_is_charging},
    {"alarm", l_alarm}, {"alarm_clear", l_alarm_clear}, {"alarms", l_alarms},
    {"date_time", l_date_time}, {"content_area", l_content_area},
    {"status_bar", l_status_bar}, {"sleep_after", l_sleep_after},
    {"version", l_version}, {"exit", l_exit}, {"log", l_log},
    {NULL, NULL}
};

/* the keys: orion.K */
static const struct { const char *n; int v; } TASTI[] = {
    {"ESC", ORION_K_ESC}, {"ENTER", ORION_K_ENTER}, {"DEL", ORION_K_DEL},
    {"BACK", ORION_K_BACK}, {"UP", ORION_K_UP}, {"DOWN", ORION_K_DOWN},
    {"LEFT", ORION_K_LEFT}, {"RIGHT", ORION_K_RIGHT}, {"MENU", ORION_K_MENU},
    {"SAVE", ORION_K_SAVE}, {"SEARCH", ORION_K_SEARCH}, {"PLAY", ORION_K_PLAY},
    {"NEXT", ORION_K_NEXT}, {"PREV", ORION_K_PREV},
    {"VOL_UP", ORION_K_VOL_UP}, {"VOL_DOWN", ORION_K_VOL_DOWN},
    {"MUTE", ORION_K_MUTE}, {"SHIFT", ORION_K_SHIFT}, {"FN", ORION_K_FN},
};

/* ==========================================================================
 *  Serial port on J4
 * ==========================================================================
 * Bytes travel as Lua strings; parse them with string.byte / string.unpack.
 */
#define SERIALE_PEZZO  512

static int l_se_open(lua_State *L)
{
    const orion_result_t r = o->serial->open((int)luaL_optinteger(L, 1, 115200));

    if (r == ORION_OK) { lua_pushboolean(L, 1); return 1; }
    lua_pushnil(L);
    lua_pushstring(L, (r == ORION_ERR_BUSY) ? "busy" :
                      (r == ORION_ERR_ARG)  ? "bad baud" : "rail or uart failed");
    return 2;
}

static int l_se_close(lua_State *L)     { (void)L; o->serial->close(); return 0; }
static int l_se_is_open(lua_State *L)   { lua_pushboolean(L, o->serial->is_open()); return 1; }
static int l_se_available(lua_State *L) { lua_pushinteger(L, o->serial->available()); return 1; }
static int l_se_lost(lua_State *L)      { lua_pushinteger(L, o->serial->lost()); return 1; }

static int l_se_write(lua_State *L)
{
    size_t n;
    const char *s = luaL_checklstring(L, 1, &n);

    lua_pushinteger(L, o->serial->write(s, (int)n));
    return 1;
}

/* read([max]): what has arrived, up to max (default 512). Returns "" when
   nothing has, never nil. */
static int l_se_read(lua_State *L)
{
    char buf[SERIALE_PEZZO];
    lua_Integer max = luaL_optinteger(L, 1, SERIALE_PEZZO);
    int n;

    if (max > SERIALE_PEZZO) max = SERIALE_PEZZO;
    if (max < 0) max = 0;
    n = o->serial->read(buf, (int)max);
    lua_pushlstring(L, buf, (n > 0) ? (size_t)n : 0U);
    return 1;
}

static const luaL_Reg SERIAL[] = {
    {"open", l_se_open}, {"close", l_se_close}, {"is_open", l_se_is_open},
    {"write", l_se_write}, {"read", l_se_read},
    {"available", l_se_available}, {"lost", l_se_lost},
    {NULL, NULL}
};

/* shared "nil, reason" for J4 and Bluetooth */
static int esito_errore(lua_State *L, int r)
{
    lua_pushnil(L);
    lua_pushstring(L, (r == ORION_ERR_NOT_FOUND)  ? "no answer" :
                      (r == ORION_ERR_BUSY)       ? "busy" :
                      (r == ORION_ERR_ARG)        ? "bad argument" :
                      (r == ORION_ERR_FILE)       ? "bus error" :
                      (r == ORION_ERR_PERMISSION) ? "not open, or rail failed" :
                                                    "failed");
    return 2;
}

static int esito(lua_State *L, int r)
{
    if (r >= 0) { lua_pushboolean(L, 1); return 1; }
    return esito_errore(L, r);
}

/* ==========================================================================
 *  GPIO on J4
 * ==========================================================================
 * Pins 1..4 (EXT_GPIO1..4); modes are strings; levels read as 0/1 and are
 * written as a boolean or a number.
 */
static int l_gp_mode(lua_State *L)
{
    /* same order as orion_gpio_mode_t */
    static const char *const MODI[] = {
        "off", "in", "in_pullup", "in_pulldown", "out", "out_od", NULL
    };
    const int pin = (int)luaL_checkinteger(L, 1);
    const int m   = luaL_checkoption(L, 2, NULL, MODI);

    return esito(L, o->gpio->mode(pin, (orion_gpio_mode_t)m));
}

static int l_gp_write(lua_State *L)
{
    const int pin = (int)luaL_checkinteger(L, 1);
    bool      alto;

    int       r;

    if (lua_isboolean(L, 2)) alto = lua_toboolean(L, 2);
    else                     alto = (luaL_checkinteger(L, 2) != 0);
    r = o->gpio->write(pin, alto);
    if (r == ORION_ERR_PERMISSION)
    {
        lua_pushnil(L);
        lua_pushstring(L, "pin is not an output");
        return 2;
    }
    return esito(L, r);
}

static int l_gp_read(lua_State *L)
{
    const int v = o->gpio->read((int)luaL_checkinteger(L, 1));

    if (v == ORION_ERR_PERMISSION)
    {
        lua_pushnil(L);
        lua_pushstring(L, "pin is off: set a mode first");
        return 2;
    }
    if (v < 0) return esito_errore(L, v);
    lua_pushinteger(L, v);
    return 1;
}

static int l_gp_close(lua_State *L) { (void)L; o->gpio->close(); return 0; }

static const luaL_Reg GPIO[] = {
    {"mode", l_gp_mode}, {"write", l_gp_write}, {"read", l_gp_read},
    {"close", l_gp_close},
    {NULL, NULL}
};

/* ==========================================================================
 *  I2C on J4
 * ==========================================================================
 * Bytes as strings, at most 255 per call (one transaction).
 */
#define I2C_PEZZO 255

static int l_i2c_open(lua_State *L)
{
    return esito(L, o->i2c->open((int)luaL_optinteger(L, 1, 100)));
}

static int l_i2c_close(lua_State *L)   { (void)L; o->i2c->close(); return 0; }
static int l_i2c_is_open(lua_State *L) { lua_pushboolean(L, o->i2c->is_open()); return 1; }

static int l_i2c_write(lua_State *L)
{
    size_t      n;
    const int   addr = (int)luaL_checkinteger(L, 1);
    const char *s    = luaL_checklstring(L, 2, &n);

    if (n > I2C_PEZZO) return esito_errore(L, ORION_ERR_ARG);
    return esito(L, o->i2c->write(addr, s, (int)n));
}

/* the bytes, or nil and a reason: never a short answer */
static int l_i2c_read(lua_State *L)
{
    char      buf[I2C_PEZZO];
    const int addr = (int)luaL_checkinteger(L, 1);
    const int n    = (int)luaL_checkinteger(L, 2);
    int       r;

    if ((n < 1) || (n > I2C_PEZZO)) return esito_errore(L, ORION_ERR_ARG);
    r = o->i2c->read(addr, buf, n);
    if (r < 0) return esito_errore(L, r);
    lua_pushlstring(L, buf, (size_t)r);
    return 1;
}

static int l_i2c_write_read(lua_State *L)
{
    char        buf[I2C_PEZZO];
    size_t      wn;
    const int   addr = (int)luaL_checkinteger(L, 1);
    const char *w    = luaL_checklstring(L, 2, &wn);
    const int   rn   = (int)luaL_checkinteger(L, 3);
    int         r;

    if ((wn > I2C_PEZZO) || (rn < 1) || (rn > I2C_PEZZO))
        return esito_errore(L, ORION_ERR_ARG);
    r = o->i2c->write_read(addr, w, (int)wn, buf, rn);
    if (r < 0) return esito_errore(L, r);
    lua_pushlstring(L, buf, (size_t)r);
    return 1;
}

static int l_i2c_probe(lua_State *L)
{
    lua_pushboolean(L, o->i2c->probe((int)luaL_checkinteger(L, 1)));
    return 1;
}

/* every 7-bit address that answers */
static int l_i2c_scan(lua_State *L)
{
    int k = 0;

    lua_newtable(L);
    for (int a = 0x08; a <= 0x77; a++)
    {
        if (o->i2c->probe(a))
        {
            lua_pushinteger(L, a);
            lua_rawseti(L, -2, ++k);
        }
    }
    return 1;
}

static const luaL_Reg I2C[] = {
    {"open", l_i2c_open}, {"close", l_i2c_close}, {"is_open", l_i2c_is_open},
    {"write", l_i2c_write}, {"read", l_i2c_read},
    {"write_read", l_i2c_write_read}, {"probe", l_i2c_probe},
    {"scan", l_i2c_scan},
    {NULL, NULL}
};

/* ==========================================================================
 *  Bluetooth data
 * ==========================================================================
 * Messages as strings. receive() returns nil when the queue is empty,
 * unlike serial.read() which returns "": a message is there or it is not.
 */
static int l_bl_open(lua_State *L)         { return esito(L, o->ble->open()); }
static int l_bl_close(lua_State *L)        { (void)L; o->ble->close(); return 0; }
static int l_bl_is_open(lua_State *L)      { lua_pushboolean(L, o->ble->is_open()); return 1; }
static int l_bl_is_connected(lua_State *L) { lua_pushboolean(L, o->ble->is_connected()); return 1; }
static int l_bl_lost(lua_State *L)         { lua_pushinteger(L, o->ble->lost()); return 1; }
static int l_bl_name(lua_State *L)         { lua_pushstring(L, o->ble->name()); return 1; }

static int l_bl_send(lua_State *L)
{
    size_t      n;
    const char *s = luaL_checklstring(L, 1, &n);
    const int   r = o->ble->send(s, (int)n);

    if (r == ORION_ERR_NOT_FOUND)
    {
        lua_pushnil(L);
        lua_pushstring(L, "not connected");
        return 2;
    }
    if (r == ORION_ERR_ARG)
    {
        lua_pushnil(L);
        lua_pushstring(L, "text only (no CR, LF, NUL), 1..492 bytes");
        return 2;
    }
    return esito(L, r);
}

static int l_bl_receive(lua_State *L)
{
    /* The buffer lives on the Lua heap, not on the C stack. */
    luaL_Buffer b;
    char       *p = luaL_buffinitsize(L, &b, ORION_BLE_MSG_MAX);
    const int   n = o->ble->receive(p, ORION_BLE_MSG_MAX);

    if (n <= 0)
    {
        luaL_pushresultsize(&b, 0U);
        lua_pop(L, 1);
        lua_pushnil(L);
        return 1;
    }
    luaL_pushresultsize(&b, (size_t)n);
    return 1;
}

static const luaL_Reg BLE[] = {
    {"open", l_bl_open}, {"close", l_bl_close}, {"is_open", l_bl_is_open},
    {"is_connected", l_bl_is_connected},
    {"send", l_bl_send}, {"receive", l_bl_receive},
    {"lost", l_bl_lost}, {"name", l_bl_name},
    {NULL, NULL}
};

/* ==========================================================================
 *  LoRa radio (Meshtastic)
 * ==========================================================================
 * Node numbers are 32-bit and Lua integers here are 32-bit signed, so a
 * number above 0x7FFFFFFF is negative in Lua. It still round-trips and
 * formats right with %08x; every node also carries `id`, the "!a1b2c3d4"
 * string Meshtastic shows, and send() takes either.
 */
static void mesh_id(char *out, uint32_t num) { snprintf(out, 12, "!%08lx", (unsigned long)num); }

/* `leggero` (nodes(true, true), API 0.10.0): only what a map draws, the
   number, the short name, when it was heard and where it is. A full node
   is three times the memory, and 80 of them with the map module were over
   the 128 KB of an app on the board (6/12/2026). */
static void mesh_nodo(lua_State *L, const orion_mesh_node_t *n, bool pos, bool leggero)
{
    char id[12];

    lua_pushinteger(L, (lua_Integer)(int32_t)n->num); lua_setfield(L, -2, "num");
    lua_pushstring(L, n->short_name);                 lua_setfield(L, -2, "short_name");
    if (leggero)
    {
        if (n->heard_s >= 0) { lua_pushinteger(L, n->heard_s); lua_setfield(L, -2, "heard"); }
        if (n->pos_ok)
        {
            lua_pushinteger(L, n->lat_e7); lua_setfield(L, -2, "lat_e7");
            lua_pushinteger(L, n->lon_e7); lua_setfield(L, -2, "lon_e7");
            if (n->pos_age_s >= 0) { lua_pushinteger(L, n->pos_age_s); lua_setfield(L, -2, "pos_age"); }
            lua_pushinteger(L, n->pos_err_m); lua_setfield(L, -2, "pos_err");
        }
        return;
    }
    mesh_id(id, n->num);
    lua_pushstring(L, id);                            lua_setfield(L, -2, "id");
    lua_pushstring(L, n->long_name);                  lua_setfield(L, -2, "long_name");
    if (n->snr_ok)       { lua_pushnumber(L, n->snr);         lua_setfield(L, -2, "snr"); }
    if (n->last_heard)   { lua_pushinteger(L, (lua_Integer)n->last_heard); lua_setfield(L, -2, "last_heard"); }
    if (n->hops >= 0)    { lua_pushinteger(L, n->hops);       lua_setfield(L, -2, "hops"); }
    if (n->battery >= 0) { lua_pushinteger(L, n->battery);    lua_setfield(L, -2, "battery"); }
    if (o->version < 0x000800u) return;
    if (n->heard_s >= 0) { lua_pushinteger(L, n->heard_s);    lua_setfield(L, -2, "heard"); }
    if (o->version >= 0x000B00u)
    {
        lua_pushboolean(L, n->key);      lua_setfield(L, -2, "key");
        lua_pushboolean(L, n->favorite); lua_setfield(L, -2, "favorite");
        if (n->mqtt)  { lua_pushboolean(L, 1); lua_setfield(L, -2, "mqtt"); }
        if (n->no_dm) { lua_pushboolean(L, 1); lua_setfield(L, -2, "no_dm"); }
    }
    /* The node card (0.12.0): only with the position, i.e. node(num), never
       in the list of all nodes. */
    if (pos && (o->version >= 0x000C00u))
    {
        if (n->hw_model >= 0)     { lua_pushinteger(L, n->hw_model);     lua_setfield(L, -2, "hw_model"); }
        if (n->role >= 0)         { lua_pushinteger(L, n->role);         lua_setfield(L, -2, "role"); }
        if (n->voltage_mv > 0)    { lua_pushinteger(L, n->voltage_mv);   lua_setfield(L, -2, "voltage_mv"); }
        if (n->ch_util_x10 >= 0)  { lua_pushnumber(L, n->ch_util_x10 / 10.0);  lua_setfield(L, -2, "ch_util"); }
        if (n->air_util_x10 >= 0) { lua_pushnumber(L, n->air_util_x10 / 10.0); lua_setfield(L, -2, "air_util"); }
        if (n->uptime_s >= 0)     { lua_pushinteger(L, n->uptime_s);     lua_setfield(L, -2, "uptime"); }
    }
    /* Positions only when asked, and as integers only: 80 nodes are most
       of a 128 KB heap, and only the map needs where they are. */
    if (pos && n->pos_ok)
    {
        lua_pushinteger(L, n->lat_e7); lua_setfield(L, -2, "lat_e7");
        lua_pushinteger(L, n->lon_e7); lua_setfield(L, -2, "lon_e7");
        if (n->pos_age_s >= 0) { lua_pushinteger(L, n->pos_age_s); lua_setfield(L, -2, "pos_age"); }
        lua_pushinteger(L, n->pos_err_m); lua_setfield(L, -2, "pos_err");
    }
}

/* nodes(false, "list") (API 0.11.0): what a list of destinations shows, and
   no more. 79 full nodes took the Mesh app's "all nodes" view over the
   128 KB on the board (26/12/2026): a full node is 16 hash slots, this one
   at most 8. `key` only when false, `favorite`, `mqtt` and `no_dm` only when
   true: absent reads as the common case. */
static void mesh_nodo_lista(lua_State *L, const orion_mesh_node_t *n)
{
    lua_pushinteger(L, (lua_Integer)(int32_t)n->num); lua_setfield(L, -2, "num");
    lua_pushstring(L, n->short_name);                 lua_setfield(L, -2, "short_name");
    lua_pushstring(L, n->long_name);                  lua_setfield(L, -2, "long_name");
    if (n->heard_s >= 0) { lua_pushinteger(L, n->heard_s); lua_setfield(L, -2, "heard"); }
    if (n->hops >= 0)    { lua_pushinteger(L, n->hops);    lua_setfield(L, -2, "hops"); }
    if (n->snr_ok && (n->hops == 0)) { lua_pushnumber(L, n->snr); lua_setfield(L, -2, "snr"); }
    if (!n->key)    { lua_pushboolean(L, 0); lua_setfield(L, -2, "key"); }
    if (n->favorite){ lua_pushboolean(L, 1); lua_setfield(L, -2, "favorite"); }
    if (n->mqtt)    { lua_pushboolean(L, 1); lua_setfield(L, -2, "mqtt"); }
    if (n->no_dm)   { lua_pushboolean(L, 1); lua_setfield(L, -2, "no_dm"); }
}

static int l_me_present(lua_State *L) { lua_pushboolean(L, o->mesh->present()); return 1; }

static int l_me_state(lua_State *L)
{
    static const char *const S[] = { "off", "connecting", "ready", "no answer" };
    const int s = o->mesh->state();

    lua_pushstring(L, ((s >= 0) && (s <= 3)) ? S[s] : "off");
    return 1;
}

static int l_me_on(lua_State *L)
{
    const orion_result_t r = o->mesh->on();

    if (r == ORION_ERR_NOT_FOUND) { lua_pushnil(L); lua_pushstring(L, "no radio"); return 2; }
    return esito(L, r);
}

static int l_me_me(lua_State *L)
{
    orion_mesh_node_t n;

    if (!o->mesh->me(&n)) { lua_pushnil(L); return 1; }
    lua_newtable(L);
    mesh_nodo(L, &n, true, false);
    return 1;
}

static int l_me_nodes(lua_State *L)
{
    const int         tot = o->mesh->node_count();
    orion_mesh_node_t n;
    int               k = 0;
    const bool        pos = lua_toboolean(L, 1);
    const bool        leggero = pos && lua_toboolean(L, 2);
    const bool        lista = !pos && (o->version >= 0x000B00u) && (lua_type(L, 2) == LUA_TSTRING) &&
                              (strcmp(lua_tostring(L, 2), "list") == 0);

    lua_createtable(L, pos ? 0 : tot, 0);
    for (int i = 0; i < tot; i++)
    {
        if (!o->mesh->node(i, &n)) continue;
        /* nodes(true): the map, which needs only those with a position */
        if (pos && !n.pos_ok) continue;
        if (lista)
        {
            lua_createtable(L, 0, 7);
            mesh_nodo_lista(L, &n);
            lua_rawseti(L, -2, ++k);
            continue;
        }
        lua_createtable(L, 0, leggero ? 7 : 14);
        mesh_nodo(L, &n, pos, leggero);
        lua_rawseti(L, -2, ++k);
    }
    return 1;
}

static int l_me_channels(lua_State *L)
{
    int k = 0;

    lua_newtable(L);
    for (int i = 0; i < 8; i++)
    {
        const char *nm = o->mesh->channel(i);
        if (nm == NULL) continue;
        lua_newtable(L);
        lua_pushinteger(L, i); lua_setfield(L, -2, "index");
        lua_pushstring(L, nm); lua_setfield(L, -2, "name");
        lua_rawseti(L, -2, ++k);
    }
    return 1;
}

/* `to` as a number, or as "!a1b2c3d4" */
static uint32_t mesh_dest(lua_State *L, int idx)
{
    if (lua_type(L, idx) == LUA_TSTRING)
    {
        const char *s = lua_tostring(L, idx);
        if (*s == '!') s++;
        return (uint32_t)strtoul(s, NULL, 16);
    }
    return (uint32_t)(int32_t)luaL_checkinteger(L, idx);
}

static int l_me_send(lua_State *L)
{
    size_t         n;
    const char    *s  = luaL_checklstring(L, 1, &n);
    uint32_t       to = ORION_MESH_BROADCAST, id = 0U;
    int            ch = 0;
    bool           ack = false;
    orion_result_t r;

    if (lua_istable(L, 2))
    {
        if (lua_getfield(L, 2, "to") != LUA_TNIL) to = mesh_dest(L, -1);
        lua_pop(L, 1);
        if (lua_getfield(L, 2, "channel") != LUA_TNIL) ch = (int)luaL_checkinteger(L, -1);
        lua_pop(L, 1);
        lua_getfield(L, 2, "ack");
        ack = lua_toboolean(L, -1);
        lua_pop(L, 1);
    }
    r = o->mesh->send(s, (int)n, to, ch, ack, &id);
    if (r != ORION_OK)
    {
        lua_pushnil(L);
        lua_pushstring(L, (r == ORION_ERR_ARG)       ? "1..233 bytes of text" :
                          (r == ORION_ERR_BUSY)      ? "too soon (one text every 2 s)" :
                          (r == ORION_ERR_NOT_FOUND) ? "not ready" : "send failed");
        return 2;
    }
    lua_pushinteger(L, (lua_Integer)(int32_t)id);
    return 1;
}

static int l_me_receive(lua_State *L)
{
    static const char *const D[] = { "sent", "relayed", "delivered", "failed" };
    /* ~280 bytes: off the C stack, which Lua shares with the firmware */
    static orion_mesh_event_t e;
    char id[12];

    if (!o->mesh->receive(&e)) { lua_pushnil(L); return 1; }
    lua_newtable(L);
    if (e.type == ORION_MESH_EV_TEXT)
    {
        lua_pushstring(L, "text");                         lua_setfield(L, -2, "type");
        lua_pushinteger(L, (lua_Integer)(int32_t)e.from);  lua_setfield(L, -2, "from");
        mesh_id(id, e.from);
        lua_pushstring(L, id);                             lua_setfield(L, -2, "from_id");
        lua_pushinteger(L, (lua_Integer)(int32_t)e.to);    lua_setfield(L, -2, "to");
        lua_pushboolean(L, e.to != ORION_MESH_BROADCAST);  lua_setfield(L, -2, "direct");
        lua_pushinteger(L, e.channel);                     lua_setfield(L, -2, "channel");
        lua_pushinteger(L, (lua_Integer)(int32_t)e.id);    lua_setfield(L, -2, "id");
        lua_pushstring(L, e.text);                         lua_setfield(L, -2, "text");
        if (e.snr_ok) { lua_pushnumber(L, e.snr);          lua_setfield(L, -2, "snr"); }
    }
    else if (e.type == ORION_MESH_EV_ACK)
    {
        lua_pushstring(L, "ack");                          lua_setfield(L, -2, "type");
        lua_pushinteger(L, (lua_Integer)(int32_t)e.id);    lua_setfield(L, -2, "id");
        lua_pushstring(L, ((e.delivery >= 0) && (e.delivery <= 3)) ? D[e.delivery] : "sent");
        lua_setfield(L, -2, "state");
    }
    else
    {
        orion_mesh_node_t n;
        lua_pushstring(L, "node");                         lua_setfield(L, -2, "type");
        /* the node as it is now, found by number */
        for (int i = 0; i < o->mesh->node_count(); i++)
        {
            if (o->mesh->node(i, &n) && (n.num == e.from)) { mesh_nodo(L, &n, true, false); break; }
        }
    }
    return 1;
}

static int l_me_lost(lua_State *L) { lua_pushinteger(L, o->mesh->lost()); return 1; }

/* {lat, lon, alt?, source, age, fix_age?, sats?, hdop?}, or nil. Lua numbers are
   32-bit floats here: lat and lon carry about 0.5 m of rounding. */
static int l_me_position(lua_State *L)
{
    static const char *const SRC[] = { "unknown", "fixed", "gps", "external" };
    orion_mesh_position_t p;

    if ((o->mesh->position == NULL) || !o->mesh->position(&p)) { lua_pushnil(L); return 1; }
    lua_newtable(L);
    lua_pushnumber(L, (lua_Number)p.lat_e7 / 1e7);  lua_setfield(L, -2, "lat");
    lua_pushnumber(L, (lua_Number)p.lon_e7 / 1e7);  lua_setfield(L, -2, "lon");
    lua_pushinteger(L, p.lat_e7);                   lua_setfield(L, -2, "lat_e7");
    lua_pushinteger(L, p.lon_e7);                   lua_setfield(L, -2, "lon_e7");
    if (p.alt_ok)        { lua_pushinteger(L, p.alt);  lua_setfield(L, -2, "alt"); }
    lua_pushstring(L, ((p.source >= 0) && (p.source <= 3)) ? SRC[p.source] : "unknown");
    lua_setfield(L, -2, "source");
    lua_pushinteger(L, (lua_Integer)p.age_s);       lua_setfield(L, -2, "age");
    if (p.fix_age_s >= 0) { lua_pushinteger(L, (lua_Integer)p.fix_age_s); lua_setfield(L, -2, "fix_age"); }
    if (p.sats >= 0)     { lua_pushinteger(L, p.sats); lua_setfield(L, -2, "sats"); }
    if (p.hdop_x100 >= 0){ lua_pushnumber(L, (lua_Number)p.hdop_x100 / 100); lua_setfield(L, -2, "hdop"); }
    return 1;
}

static int l_me_keep_on(lua_State *L)
{
    (void)L;
    if (o->mesh->keep_on != NULL) o->mesh->keep_on();
    return 0;
}

/* --- 0.8.0 ------------------------------------------------------------- */
static int l_me_off(lua_State *L) { (void)L; o->mesh->off(); return 0; }
static int l_me_changed(lua_State *L) { lua_pushinteger(L, (lua_Integer)(int32_t)o->mesh->changed()); return 1; }

/* a conversation: (to [, channel]); to = nil means a channel */
static void mesh_conv(lua_State *L, int idx, uint32_t *to, int *ch)
{
    *to = lua_isnoneornil(L, idx) ? ORION_MESH_BROADCAST : mesh_dest(L, idx);
    *ch = (int)luaL_optinteger(L, idx + 1, 0);
}

static int l_me_messages(lua_State *L)
{
    static const char *const D[] = { "sent", "relayed", "delivered", "failed" };
    static orion_mesh_msg_t m;           /* 500 bytes: not on the Lua stack */
    const int tot = o->mesh->msg_count();
    const int da  = (int)luaL_optinteger(L, 1, 1) - 1;
    char      id[12];
    int       k = 0;
    /* messages(from, to, channel): only one conversation, filtered here so
       that the other conversations' texts never reach the heap.
       messages(from, to, channel, last) (API 0.10.0): only the newest `last`
       of them. 64 messages of 200 characters are half of an app's 128 KB on
       the board, and a chat shows a dozen lines: the Mesh app ran out of
       memory with a full history (6/12/2026). */
    const bool filtro = (lua_gettop(L) >= 2);
    const int  ultimi = (int)luaL_optinteger(L, 4, 0);
    uint32_t   conv_to = ORION_MESH_BROADCAST;
    int        conv_ch = 0;
    int        salta = 0;

    if (filtro)
    {
        if (!lua_isnoneornil(L, 2)) mesh_conv(L, 2, &conv_to, &conv_ch);
        else conv_ch = (int)luaL_optinteger(L, 3, 0);
    }
#define MESH_MIA(mm) ((conv_to == ORION_MESH_BROADCAST) \
        ? (((mm).to == ORION_MESH_BROADCAST) && ((mm).channel == conv_ch)) \
        : (((mm).to != ORION_MESH_BROADCAST) && (((mm).from == conv_to) || ((mm).to == conv_to))))
    if (ultimi > 0)
    {
        /* a first pass counts, the second skips the oldest */
        int n = 0;
        for (int i = (da < 0) ? 0 : da; i < tot; i++)
            if (o->mesh->msg(i, &m) && (!filtro || MESH_MIA(m))) n++;
        salta = (n > ultimi) ? (n - ultimi) : 0;
    }
    lua_createtable(L, (filtro || (ultimi > 0)) ? 0 : tot, 0);
    for (int i = (da < 0) ? 0 : da; i < tot; i++)
    {
        if (!o->mesh->msg(i, &m)) continue;
        if (filtro && !MESH_MIA(m)) continue;
        if (salta > 0) { salta--; continue; }
        lua_createtable(L, 0, 12);
        lua_pushinteger(L, (lua_Integer)(int32_t)m.from); lua_setfield(L, -2, "from");
        mesh_id(id, m.from); lua_pushstring(L, id);       lua_setfield(L, -2, "from_id");
        lua_pushinteger(L, (lua_Integer)(int32_t)m.to);   lua_setfield(L, -2, "to");
        lua_pushinteger(L, (lua_Integer)(int32_t)m.id);   lua_setfield(L, -2, "id");
        lua_pushinteger(L, m.channel);                    lua_setfield(L, -2, "channel");
        lua_pushboolean(L, m.outgoing);                   lua_setfield(L, -2, "outgoing");
        lua_pushboolean(L, m.read);                       lua_setfield(L, -2, "read");
        if (m.outgoing)
        {
            lua_pushstring(L, ((m.delivery >= 0) && (m.delivery <= 3)) ? D[m.delivery] : "sent");
            lua_setfield(L, -2, "delivery");
            if (m.delivery == ORION_MESH_FAILED) { lua_pushinteger(L, m.error); lua_setfield(L, -2, "error"); }
        }
        if (m.utc) { lua_pushinteger(L, (lua_Integer)m.utc); lua_setfield(L, -2, "utc"); }
        lua_pushinteger(L, (lua_Integer)m.age_s);         lua_setfield(L, -2, "age");
        if (m.snr_ok) { lua_pushnumber(L, m.snr); lua_setfield(L, -2, "snr"); }
        lua_pushstring(L, m.text);                        lua_setfield(L, -2, "text");
        lua_rawseti(L, -2, ++k);
    }
#undef MESH_MIA
    return 1;
}

/* The nodes we have a direct chat with, newest first: what the list of
   conversations needs, without bringing every text into the heap. */
static int l_me_conversations(lua_State *L)
{
    static orion_mesh_msg_t m;
    orion_mesh_node_t io;
    uint32_t  visti[32];
    int       n = 0;
    const uint32_t me = o->mesh->me(&io) ? io.num : 0U;

    lua_newtable(L);
    for (int i = o->mesh->msg_count() - 1; (i >= 0) && (n < 32); i--)
    {
        if (!o->mesh->msg(i, &m) || (m.to == ORION_MESH_BROADCAST)) continue;
        const uint32_t chi = m.outgoing ? m.to : m.from;
        bool gia = (chi == 0U) || (chi == me);
        for (int j = 0; (j < n) && !gia; j++) gia = (visti[j] == chi);
        if (gia) continue;
        visti[n++] = chi;
        lua_pushinteger(L, (lua_Integer)(int32_t)chi);
        lua_rawseti(L, -2, n);
    }
    return 1;
}

/* One node by number or "!id", or nil: the chat needs the names of those
   who write, not 80 tables. */
static int l_me_node(lua_State *L)
{
    const uint32_t    num = mesh_dest(L, 1);
    orion_mesh_node_t n;

    for (int i = o->mesh->node_count() - 1; i >= 0; i--)
    {
        if (o->mesh->node(i, &n) && (n.num == num))
        {
            lua_newtable(L);
            mesh_nodo(L, &n, true, false);
            return 1;
        }
    }
    lua_pushnil(L);
    return 1;
}

/* How many nodes were heard in the last `s` seconds (us excluded). */
static int l_me_heard(lua_State *L)
{
    const int         s = (int)luaL_checkinteger(L, 1);
    orion_mesh_node_t n, io;
    const uint32_t    me = o->mesh->me(&io) ? io.num : 0U;
    int               k = 0;

    for (int i = o->mesh->node_count() - 1; i >= 0; i--)
    {
        if (o->mesh->node(i, &n) && (n.num != me) && (n.heard_s >= 0) && (n.heard_s <= s)) k++;
    }
    lua_pushinteger(L, k);
    return 1;
}

static int l_me_unread(lua_State *L)
{
    uint32_t to = 0U; int ch = 0;
    if (!lua_isnoneornil(L, 1)) mesh_conv(L, 1, &to, &ch);
    else if (!lua_isnoneornil(L, 2)) { to = ORION_MESH_BROADCAST; ch = (int)luaL_checkinteger(L, 2); }
    lua_pushinteger(L, o->mesh->unread(to, ch));
    return 1;
}

static int l_me_mark_read(lua_State *L)
{
    uint32_t to; int ch;
    mesh_conv(L, 1, &to, &ch);
    o->mesh->mark_read(to, ch);
    return 0;
}

static int l_me_radio(lua_State *L)
{
    orion_mesh_radio_t r;
    if (!o->mesh->radio(&r)) { lua_pushnil(L); return 1; }
    lua_createtable(L, 0, 9);
    lua_pushboolean(L, r.known);        lua_setfield(L, -2, "known");
    lua_pushstring(L, r.region);        lua_setfield(L, -2, "region");
    lua_pushstring(L, r.preset);        lua_setfield(L, -2, "preset");
    lua_pushboolean(L, r.region_unset); lua_setfield(L, -2, "region_unset");
    lua_pushinteger(L, r.hop);          lua_setfield(L, -2, "hop");
    lua_pushboolean(L, r.tx);           lua_setfield(L, -2, "tx");
    if (r.ble_known) { lua_pushboolean(L, r.ble_on); lua_setfield(L, -2, "bluetooth"); }
    lua_pushstring(L, r.firmware);      lua_setfield(L, -2, "firmware");
    return 1;
}

static int l_me_set_hop(lua_State *L)
{
    const int h = (int)luaL_checkinteger(L, 1);
    luaL_argcheck(L, (h >= 1) && (h <= 7), 1, "hop 1..7");
    lua_pushboolean(L, o->mesh->set_hop(h));
    return 1;
}

static int l_me_set_bluetooth(lua_State *L)
{
    lua_pushboolean(L, o->mesh->set_bluetooth(lua_toboolean(L, 1)));
    return 1;
}

static int l_me_sound(lua_State *L)
{
    lua_pushboolean(L, o->mesh->sound(lua_isnoneornil(L, 1) ? -1 : (lua_toboolean(L, 1) ? 1 : 0)));
    return 1;
}

static int l_me_request_info(lua_State *L)
{
    lua_pushboolean(L, o->mesh->request_info(mesh_dest(L, 1)));
    return 1;
}

static int l_me_favorite(lua_State *L)
{
    const uint32_t num = mesh_dest(L, 1);
    lua_pushboolean(L, o->mesh->favorite(num, lua_isnoneornil(L, 2) || lua_toboolean(L, 2)));
    return 1;
}

static int l_me_traceroute(lua_State *L)
{
    static const char *const perche[] = { NULL, "not ready", "too soon", "error" };
    const int rc = o->mesh->traceroute(mesh_dest(L, 1));
    lua_pushboolean(L, rc == 0);
    if (rc == 0) return 1;
    lua_pushstring(L, perche[(rc > 0 && rc < 4) ? rc : 3]);
    return 2;
}

/* One way of a traceroute: {{num=, snr=}, ...}, the relays then the end
   (`to` going, us coming back), snr absent when unknown. */
static void trace_via(lua_State *L, const uint32_t *nodi, int n, const int8_t *snr, int ns, uint32_t fine)
{
    lua_createtable(L, n + 1, 0);
    for (int i = 0; i <= n; i++)
    {
        lua_createtable(L, 0, 2);
        lua_pushinteger(L, (lua_Integer)(int32_t)((i < n) ? nodi[i] : fine)); lua_setfield(L, -2, "num");
        if ((i < ns) && (snr[i] != -128)) { lua_pushnumber(L, snr[i] / 4.0); lua_setfield(L, -2, "snr"); }
        lua_rawseti(L, -2, i + 1);
    }
}

static int l_me_trace(lua_State *L)
{
    static const char *const stati[] = { "none", "waiting", "done", "failed" };
    orion_mesh_trace_t t;
    orion_mesh_node_t  io;

    if (!o->mesh->trace(&t)) { lua_pushnil(L); return 1; }
    const uint32_t me = o->mesh->me(&io) ? io.num : 0u;
    lua_createtable(L, 0, 6);
    lua_pushinteger(L, (lua_Integer)(int32_t)t.to); lua_setfield(L, -2, "to");
    lua_pushstring(L, stati[(t.state >= 0 && t.state < 4) ? t.state : 0]); lua_setfield(L, -2, "state");
    lua_pushinteger(L, t.age_s); lua_setfield(L, -2, "age");
    if (t.state == 3) { lua_pushinteger(L, t.error); lua_setfield(L, -2, "error"); }
    if (t.state == 2)
    {
        trace_via(L, t.towards, t.n_towards, t.snr_towards, t.n_snr_towards, t.to);
        lua_setfield(L, -2, "towards");
        /* a firmware before 2.5 at the other end sends no way back */
        if ((t.n_back > 0) || (t.n_snr_back > 0))
        {
            trace_via(L, t.back, t.n_back, t.snr_back, t.n_snr_back, me);
            lua_setfield(L, -2, "back");
        }
    }
    return 1;
}

static const luaL_Reg MESH12[] = {
    {"traceroute", l_me_traceroute}, {"trace", l_me_trace},
    {NULL, NULL}
};

static const luaL_Reg MESH11[] = {
    {"request_info", l_me_request_info}, {"favorite", l_me_favorite},
    {NULL, NULL}
};

static const luaL_Reg MESH8[] = {
    {"off", l_me_off}, {"changed", l_me_changed}, {"messages", l_me_messages}, {"conversations", l_me_conversations}, {"node", l_me_node}, {"heard", l_me_heard},
    {"unread", l_me_unread}, {"mark_read", l_me_mark_read}, {"radio", l_me_radio},
    {"set_hop", l_me_set_hop}, {"set_bluetooth", l_me_set_bluetooth}, {"sound", l_me_sound},
    {NULL, NULL}
};

static const luaL_Reg MESH[] = {
    {"present", l_me_present}, {"state", l_me_state}, {"on", l_me_on},
    {"me", l_me_me}, {"nodes", l_me_nodes}, {"channels", l_me_channels},
    {"send", l_me_send}, {"receive", l_me_receive}, {"lost", l_me_lost},
    {"position", l_me_position}, {"keep_on", l_me_keep_on},
    {NULL, NULL}
};

/* ==========================================================================
 *  Looper (0.4.0). Tracks are 1..4 in Lua.
 * ========================================================================== */
static int lo_track(lua_State *L, int i)
{
    const int t = (int)luaL_checkinteger(L, i);
    luaL_argcheck(L, (t >= 1) && (t <= ORION_LOOP_TRACKS), i, "track 1..4");
    return t - 1;
}

static int lo_esito(lua_State *L, orion_result_t r)
{
    if (r == ORION_OK) { lua_pushboolean(L, 1); return 1; }
    lua_pushnil(L);
    lua_pushstring(L, (r == ORION_ERR_MEMORY) ? "not enough large memory" :
                      (r == ORION_ERR_BUSY)   ? "the microphone or the audio is busy" :
                      (r == ORION_ERR_NOT_FOUND) ? "nothing to undo" : "not possible now");
    return 2;
}

static int l_lo_open(lua_State *L)
{
    const char *src = luaL_optstring(L, 1, "internal");
    return lo_esito(L, o->looper->open((strcmp(src, "headset") == 0) ? ORION_MIC_HEADSET
                                                                      : ORION_MIC_INTERNAL,
                                       (int)luaL_optinteger(L, 2, 14)));
}
static int l_lo_close(lua_State *L)  { (void)L; o->looper->close(); return 0; }
static int l_lo_record(lua_State *L) { return lo_esito(L, o->looper->record(lo_track(L, 1))); }
static int l_lo_stop(lua_State *L)   { (void)L; o->looper->stop_record(); return 0; }
static int l_lo_play(lua_State *L)   { o->looper->play(lua_toboolean(L, 1)); return 0; }
static int l_lo_volume(lua_State *L) { o->looper->volume(lo_track(L, 1), (int)luaL_checkinteger(L, 2)); return 0; }
static int l_lo_mute(lua_State *L)   { o->looper->mute(lo_track(L, 1), lua_toboolean(L, 2)); return 0; }
static int l_lo_undo(lua_State *L)   { return lo_esito(L, o->looper->undo()); }
static int l_lo_clear(lua_State *L)
{
    o->looper->clear(lua_isnoneornil(L, 1) ? -1 : lo_track(L, 1));
    return 0;
}
static int l_lo_latency(lua_State *L)
{
    o->looper->latency((int)(luaL_checknumber(L, 1) * 48));      /* ms -> frames */
    return 0;
}

static void lo_campo_i(lua_State *L, const char *k, int v) { lua_pushinteger(L, v); lua_setfield(L, -2, k); }
static void lo_campo_b(lua_State *L, const char *k, bool v) { lua_pushboolean(L, v); lua_setfield(L, -2, k); }

/* status([t]) fills `t` if given, so an app asking every frame makes no
   garbage: a new table with four tracks of 32 points each is ~4 KB. */
static int l_lo_status(lua_State *L)
{
    static const char *const STATI[] = { "empty", "recording", "playing", "overdub" };
    static const char *const USCITE[] = { "headphones", "speaker", "bluetooth" };
    orion_loop_status_t st;

    o->looper->status(&st);
    if (lua_istable(L, 1)) lua_settop(L, 1); else { lua_settop(L, 0); lua_createtable(L, 0, 14); }

    lo_campo_b(L, "open", st.open);
    lo_campo_b(L, "playing", st.playing);
    lo_campo_i(L, "rate", st.rate);
    lo_campo_i(L, "master", st.master);
    lo_campo_i(L, "position", st.position);
    lo_campo_i(L, "elapsed", st.elapsed);
    lo_campo_i(L, "recording", st.recording + 1);      /* 0 = none */
    lo_campo_i(L, "recorded", st.recorded);
    lo_campo_i(L, "max", st.max_frames);
    lo_campo_i(L, "input", st.input_level);
    lua_pushstring(L, USCITE[(st.output >= 0 && st.output <= 2) ? st.output : 0]);
    lua_setfield(L, -2, "output");
    lo_campo_i(L, "latency", st.latency / 48);
    lo_campo_i(L, "bar", st.bar);
    lo_campo_i(L, "beat", st.beat);
    lo_campo_i(L, "beats", st.beats);
    lo_campo_i(L, "phase", st.phase);
    lo_campo_i(L, "armed", st.armed + 1);              /* 0 = none */
    lo_campo_b(L, "stopping", st.stopping);

    if (lua_getfield(L, -1, "tracks") != LUA_TTABLE)
    {
        lua_pop(L, 1);
        lua_createtable(L, ORION_LOOP_TRACKS, 0);
        lua_pushvalue(L, -1);
        lua_setfield(L, -3, "tracks");
    }
    for (int t = 0; t < ORION_LOOP_TRACKS; t++)
    {
        const orion_loop_track_t *k = &st.track[t];

        if (lua_rawgeti(L, -1, t + 1) != LUA_TTABLE)
        {
            lua_pop(L, 1);
            lua_createtable(L, 0, 6);
            lua_pushvalue(L, -1);
            lua_rawseti(L, -3, t + 1);
        }
        lua_pushstring(L, STATI[(k->state >= 0 && k->state <= 3) ? k->state : 0]);
        lua_setfield(L, -2, "state");
        lo_campo_i(L, "length", k->length);
        lo_campo_i(L, "volume", k->volume);
        lo_campo_b(L, "muted", k->muted);
        lo_campo_i(L, "level", k->level);
        if (lua_getfield(L, -1, "wave") != LUA_TTABLE)
        {
            lua_pop(L, 1);
            lua_createtable(L, ORION_LOOP_WAVE, 0);
            lua_pushvalue(L, -1);
            lua_setfield(L, -3, "wave");
        }
        for (int w = 0; w < ORION_LOOP_WAVE; w++) { lua_pushinteger(L, k->wave[w]); lua_rawseti(L, -2, w + 1); }
        lua_pop(L, 2);                     /* wave, track */
    }
    lua_pop(L, 1);                         /* tracks */
    return 1;
}

/* the looper 2: tempo(bpm, beats, bars, count_in), click(mode, vol),
   arm(track, threshold), stop(at_end), merge(dst, src), save(path), load(path) */
static int l_lo_tempo(lua_State *L)
{
    const double bpm = luaL_optnumber(L, 1, 0);
    return lo_esito(L, o->looper->tempo((int)(bpm * 10.0 + 0.5), (int)luaL_optinteger(L, 2, 4),
                                        (int)luaL_optinteger(L, 3, 0), lua_isnoneornil(L, 4) || lua_toboolean(L, 4)));
}
static int l_lo_click(lua_State *L) { o->looper->click((int)luaL_checkinteger(L, 1), (int)luaL_optinteger(L, 2, 60)); return 0; }
static int l_lo_arm(lua_State *L)   { return lo_esito(L, o->looper->arm(lo_track(L, 1), (int)luaL_optinteger(L, 2, 60))); }
static int l_lo_stop2(lua_State *L) { o->looper->stop(lua_toboolean(L, 1)); return 0; }
static int l_lo_merge(lua_State *L) { return lo_esito(L, o->looper->merge(lo_track(L, 1), lo_track(L, 2))); }
static int l_lo_save(lua_State *L)  { return lo_esito(L, o->looper->save(luaL_checkstring(L, 1))); }
static int l_lo_load(lua_State *L)  { return lo_esito(L, o->looper->load(luaL_checkstring(L, 1))); }

static const luaL_Reg LOOPER[] = {
    {"open", l_lo_open}, {"close", l_lo_close}, {"record", l_lo_record},
    {"stop_record", l_lo_stop}, {"play", l_lo_play}, {"volume", l_lo_volume},
    {"mute", l_lo_mute}, {"undo", l_lo_undo}, {"clear", l_lo_clear},
    {"latency", l_lo_latency}, {"status", l_lo_status},
    {"tempo", l_lo_tempo}, {"click", l_lo_click}, {"arm", l_lo_arm}, {"stop", l_lo_stop2},
    {"merge", l_lo_merge}, {"save", l_lo_save}, {"load", l_lo_load},
    {NULL, NULL}
};


void orion_lua_bind(lua_State *L, const orion_api_t *api)
{
    o = api;

    lua_newtable(L);                       /* orion */

    /* A module the firmware does not have is not exposed, so using it
       gives a normal Lua error with a line number. */
    tabella(L, "gfx",   GFX);
    tabella(L, "input", INPUT);
    tabella(L, "sys",   SYS);
    if (api->ui    != NULL) tabella(L, "ui",    UI);
    if (api->mem   != NULL) tabella(L, "mem",   MEM);
    if (api->fs    != NULL) tabella(L, "fs",    FS);
    if (api->pref  != NULL) tabella(L, "pref",  PREF);
    if (api->audio != NULL) tabella(L, "audio", AUDIO);
    if (api->math  != NULL) tabella(L, "math",  MATH);
    if (api->mic   != NULL) tabella(L, "mic",   MIC);
    if (api->serial != NULL) tabella(L, "serial", SERIAL);
    if (api->gpio   != NULL) tabella(L, "gpio",   GPIO);
    if (api->i2c    != NULL) tabella(L, "i2c",    I2C);
    if (api->ble    != NULL) tabella(L, "ble",    BLE);
    if ((api->version >= 0x000300u) && (api->mesh != NULL)) tabella(L, "mesh", MESH);
    if ((api->version >= 0x000800u) && (api->mesh != NULL))
    {
        lua_getfield(L, -1, "mesh");
        luaL_setfuncs(L, MESH8, 0);
        lua_pop(L, 1);
    }
    if ((api->version >= 0x000B00u) && (api->mesh != NULL) && (api->mesh->request_info != NULL))
    {
        lua_getfield(L, -1, "mesh");
        luaL_setfuncs(L, MESH11, 0);
        lua_pop(L, 1);
    }
    if ((api->version >= 0x000C00u) && (api->mesh != NULL) && (api->mesh->traceroute != NULL))
    {
        lua_getfield(L, -1, "mesh");
        luaL_setfuncs(L, MESH12, 0);
        lua_pop(L, 1);
    }
    if ((api->version >= 0x000400u) && (api->looper != NULL)) tabella(L, "looper", LOOPER);
    if ((api->version >= 0x000600u) && (api->music != NULL)) tabella(L, "music", MUSIC);
    if ((api->version >= 0x000700u) && (api->gps   != NULL)) tabella(L, "gps",   GPS);
    if ((api->version >= 0x000700u) && (api->video != NULL)) tabella(L, "video", VIDEO);
    if ((api->version >= 0x000E00u) && (api->gb    != NULL)) tabella(L, "gb",    GB);

    /* File objects: methods in a metatable; __gc closes forgotten files
       (the firmware closes them on exit as well). */
    luaL_newmetatable(L, MT_FILE);
    luaL_newlib(L, FILEMT);
    lua_setfield(L, -2, "__index");
    lua_pushcfunction(L, l_f_close);
    lua_setfield(L, -2, "__gc");
    lua_pop(L, 1);

    /* Memory blocks: same idea, __gc frees forgotten blocks. */
    /* Images: __gc frees forgotten images. */
    luaL_newmetatable(L, MT_IMG);
    lua_createtable(L, 0, 3);
    luaL_setfuncs(L, IMGMT, 0);
    lua_setfield(L, -2, "__index");
    lua_pushcfunction(L, l_img_free);
    lua_setfield(L, -2, "__gc");
    lua_pop(L, 1);

    luaL_newmetatable(L, MT_MEM);
    lua_createtable(L, 0, 7);
    luaL_setfuncs(L, MEMMT, 0);
    lua_setfield(L, -2, "__index");
    lua_pushcfunction(L, l_m_free);
    lua_setfield(L, -2, "__gc");
    lua_pop(L, 1);

    lua_newtable(L);                       /* orion.K */
    for (size_t i = 0U; i < (sizeof TASTI / sizeof TASTI[0]); i++)
    {
        lua_pushinteger(L, TASTI[i].v);
        lua_setfield(L, -2, TASTI[i].n);
    }
    lua_setfield(L, -2, "K");

    lua_pushinteger(L, ORION_WHITE);     lua_setfield(L, -2, "WHITE");
    lua_pushinteger(L, ORION_BLACK);     lua_setfield(L, -2, "BLACK");
    lua_pushinteger(L, ORION_BLIT_INK);    lua_setfield(L, -2, "BLIT_INK");
    lua_pushinteger(L, ORION_BLIT_OPAQUE); lua_setfield(L, -2, "BLIT_OPAQUE");
    lua_pushinteger(L, ORION_BLIT_PANEL);  lua_setfield(L, -2, "BLIT_PANEL");
    lua_pushinteger(L, ORION_SCREEN_W);  lua_setfield(L, -2, "W");
    lua_pushinteger(L, ORION_SCREEN_H);  lua_setfield(L, -2, "H");

    lua_setglobal(L, "orion");
}
