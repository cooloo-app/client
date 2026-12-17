/* A private, memory-bounded Lua state per evaluated chat. Never share the
 * editor's globals, hooks, registry, allocator or userdata with settings. */
#include <lua.h>
#include <lauxlib.h>
#include <lualib.h>
#include <stdlib.h>

#define VM_LIMIT (4u * 1024u * 1024u)
typedef struct { lua_State *state; size_t used; } SettingsVM;

static void *allocate(void *opaque, void *ptr, size_t old, size_t size) {
    SettingsVM *vm=opaque;
    if (!ptr) old=0;
    if (!size) { vm->used-=old; free(ptr); return NULL; }
    if (size>VM_LIMIT-vm->used+old) return NULL;
    void *next=realloc(ptr,size);
    if (next) vm->used=vm->used-old+size;
    return next;
}
static int dispose(lua_State *L) {
    SettingsVM *vm=lua_touserdata(L,1);
    if (vm->state) lua_close(vm->state);
    vm->state=NULL;
    return 0;
}
static void stop(lua_State *S, lua_Debug *ar) {
    (void)ar;
    luaL_error(S,"settings instruction limit exceeded");
}
static int evaluate(lua_State *S) {
    lua_State *L=lua_touserdata(S,1);
    const luaL_Reg libs[]={{"_G",luaopen_base},{"string",luaopen_string},{"math",luaopen_math},
        {"utf8",luaopen_utf8},{"table",luaopen_table},{"os",luaopen_os},{NULL,NULL}};
    for (const luaL_Reg *lib=libs;lib->name;lib++) {
        luaL_requiref(S,lib->name,lib->func,1); lua_pop(S,1);
    }
    size_t len;
    const char *src=lua_tolstring(L,1,&len);
    if (luaL_loadbufferx(S,src,len,"@settings_runtime","t")) return lua_error(S);
    int n=lua_gettop(L)-1; /* exclude VM owner */
    for (int i=2;i<=n;i++) {
        const char *arg=lua_tolstring(L,i,&len);
        if (arg) lua_pushlstring(S,arg,len); else lua_pushnil(S);
    }
    lua_call(S,n-1,3);
    return 3;
}
static void call(lua_State *L,lua_State *S,int args,int results) {
    lua_sethook(S,stop,LUA_MASKCOUNT,100000);
    if (lua_pcall(S,args,results,0)!=LUA_OK) {
        const char *msg=lua_type(S,-1)==LUA_TSTRING?lua_tostring(S,-1):"settings evaluation failed";
        lua_pushstring(L,msg); lua_pop(S,1); lua_error(L);
    }
}
static int format_time(lua_State *L) {
    SettingsVM *vm=lua_touserdata(L,lua_upvalueindex(1));
    lua_State *S=vm->state;
    lua_Integer ts=luaL_checkinteger(L,1);
    lua_pushvalue(S,1);
    lua_pushinteger(S,ts);
    lua_pushboolean(S,lua_toboolean(L,2));
    call(L,S,2,1);
    size_t len=0;
    const char *label=lua_type(S,-1)==LUA_TSTRING?lua_tolstring(S,-1,&len):NULL;
    if (label && len<=256) lua_pushlstring(L,label,len); else lua_pushnil(L);
    lua_pop(S,1);
    return 1;
}
int cooloo_settings_vm(lua_State *L) {
    luaL_checktype(L,1,LUA_TSTRING);
    luaL_argcheck(L,lua_gettop(L)<=12,1,"too many settings layers");
    SettingsVM *vm=lua_newuserdatauv(L,sizeof *vm,0);
    vm->used=0;vm->state=NULL;
    if (luaL_newmetatable(L,"cooloo.settings")) {
        lua_pushcfunction(L,dispose);lua_setfield(L,-2,"__gc");
    }
    lua_setmetatable(L,-2);
    lua_State *S=vm->state=lua_newstate(allocate,vm);
    if (!S) return luaL_error(L,"cannot create settings VM");
    lua_pushcfunction(S,evaluate);lua_pushlightuserdata(S,L);
    call(L,S,1,3);
    lua_pushstring(L,lua_tostring(S,1));lua_pushstring(L,lua_tostring(S,2));
    if (lua_isfunction(S,3)) {
        lua_replace(S,1);lua_settop(S,1);
        lua_pushvalue(L,-3);lua_pushcclosure(L,format_time,1);
    } else {
        lua_close(S);vm->state=NULL;lua_pushnil(L);
    }
    return 3;
}
