-- Trusted bootstrap shared by the native settings VM and headless tests.
-- Only the text chunks passed to load below come from user files.
return [=[
local id,name,kind=...
local settings={chat={timezone='local',time_format='%H:%M'}}
local function copy(t)
  local out={}
  for k,v in pairs(t) do out[k]=v end
  return out
end
local env={settings=settings,room=setmetatable({}, {__index={id=id,name=name,kind=kind},
  __newindex=function() error('room is read-only') end}),
  string=copy(string),table=copy(table),utf8=copy(utf8),math=copy(math),
  os={date=os.date,time=os.time,difftime=os.difftime},
  pairs=pairs,ipairs=ipairs,next=next,type=type,tonumber=tonumber,tostring=tostring,
  assert=assert,error=error,select=select}
env.math.randomseed=nil;env.math.random=nil
for i=4,select('#',...),2 do
  local path,text=select(i,...)
  local chunk,err=load(text,'@'..path,'t',env)
  if not chunk then error(err,0) end
  chunk()
  local chat=settings.chat
  assert(env.settings==settings and type(chat)=='table',path..': modify settings.chat fields')
  local mode,fmt=chat.timezone,chat.time_format
  assert(mode=='local' or mode=='utc' or mode=='custom',path..': invalid chat.timezone')
  assert(type(fmt)=='string' and #fmt<=128 and not fmt:match('^!') and not fmt:find('%z'),path..': invalid time_format')
  local sample=os.date(fmt,0)
  assert(sample and #sample>0 and #sample<=256 and not sample:find('%c') and utf8.len(sample),path..': invalid time label')
  assert(chat.custom_time==nil or type(chat.custom_time)=='function',path..': expected custom_time function')
  assert(mode~='custom' or chat.custom_time,path..': define settings.chat.custom_time first')
end
local chat=settings.chat
local custom,fmt=chat.custom_time,chat.time_format
return chat.timezone,fmt,chat.timezone=='custom' and function(ts,calendar)
  return custom(ts,calendar and '%Y-%m-%d %w' or fmt)
end or nil
]=]
