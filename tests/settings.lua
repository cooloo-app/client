package.path='lua/?.lua;lua/?/init.lua;'..package.path
local manager=require 'plugins.workspace.settings'
local project=require('workbench.messages').project
local files,errors={},{}
local fs={read_file=function(path) return files[path],nil,2 end,
  write_file=function(path,text) files[path]=text;return true end}
local provider={directory=function(_,id) return '/rooms/'..id end,
  settings_root=function() return '/root' end,
  list=function() return {{id='a',name='dev',kind='room'},{id='b',name='inbox'}} end}
local function new() return manager.new(provider,fs,function(e) errors[#errors+1]=e end) end
local s=new()
local a,g='/rooms/a/settings.lua','/root/settings.lua'
assert(s:get('a').format_time(0)==os.date('%H:%M',0) and not next(files))
files[g]=[[
assert(not io and not debug and not require and not os.execute)
if room.name=='dev' and room.kind=='room' then
  settings.chat.timezone='utc'
  settings.chat.time_format='%H:%M:%S'
end
]]
local user='-- keep this\r\nsettings.chat.custom_time=function(ts,fmt) return os.date("!"..fmt,ts+28800) end\r\n'
files[a]=user
assert(s:reload('a').format_time(0)=='00:00:00')
assert(s:get('b').format_time(0)==os.date('%H:%M',0))
assert(s:set_timezone('a','custom').format_time(0)=='08:00:00')
assert(s:get('a').calendar(16*3600)=='1970-01-02 5')
assert(files[a]:sub(1,#user)==user and new():get('a').format_time(0)=='08:00:00')
assert(s:set_timezone('a','local').format_time(0)==os.date('%H:%M:%S',0))
assert(s:set_timezone('a','inherit').format_time(0)=='00:00:00' and files[a]==user)
local il,rl=s:path(nil,true),s:path('a',true)
assert(il=='/root/settings.local.lua' and rl=='/rooms/a/settings.local.lua')
files[il]="settings.chat.time_format='identity-local'"
files[rl]="settings.chat.time_format='room-local'; settings.chat.timezone='local'"
assert(s:set_timezone('a','utc').format_time(0)=='room-local')
assert(files[a]:find('"utc"') and s:get('a').settings.chat.timezone=='local')
assert(new():get('b').format_time(0)=='identity-local')
files[rl]=nil
assert(s:reload('a').format_time(0)=='identity-local')
files[il]=nil
assert(s:set_timezone('a','inherit').format_time(0)=='00:00:00' and files[a]==user)
assert(not pcall(s.set_timezone,s,'b','custom') and not files['/rooms/b/settings.lua'])
local kind
provider.settings_context=function(_,id) return id=='a' and 'dev' or id,kind end
local late=new()
assert(late:get('a').settings.chat.timezone=='local')
kind='room'
assert(late:get('a').settings.chat.timezone=='utc')
local good=s:get('a')
for _,bad in ipairs({'!!!','room.id="b"','settings.chat.timezone="invalid"','while true do end'}) do
  files[a]=bad
  assert(s:reload('a')==good and new():get('a').format_time(0)=='00:00:00')
end
files[a]=user..'-- BEGIN COOLOO MANAGED SETTINGS'
assert(not pcall(s.set_timezone,s,'a','utc'))
files[a]=user
fs.write_file=function() return nil,'disk full' end
assert(not pcall(s.set_timezone,s,'a','local') and s:get('a')==good)
files[a]=[[settings.chat.timezone='custom';settings.chat.custom_time=function() return 'bad\nlabel' end]]
assert(not pcall(s.set_timezone,s,'a','custom') and s:get('a')==good)
local fmt=s:reload('a').format_time
local n=#errors
assert(fmt(0)==os.date('%H:%M',0) and fmt(1)==os.date('%H:%M',1) and #errors==n+1)
local msgs={{id='1',from='name',ts=0,text='body'}}
assert(project(msgs).text:match('^00:00  name'))
assert(project(msgs,{format_time=good.format_time}).text:match('^00:00:00  name'))
local days=project({{id='a',ts=86399,text='a'},{id='b',ts=86400,text='b'},
  {id='c',ts=86401,text='c'}},{today='1970-01-02 5',calendar=good.calendar})
assert(days.dates[1] and days.dates[5] and days.anchors.c==9)
local ny=project(msgs,{today='2027-01-01 5',calendar=function() return '2026-12-31 4' end})
assert(ny.text:find('yesterday · 2026-12-31 · d4',1,true)==1)
print('Room settings: layers, overrides, persistence, callbacks and failure recovery OK')
