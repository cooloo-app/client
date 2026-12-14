-- Each evaluation owns its environment, including closures and library tables.
local M={}
local function copy(t)
  local out={}
  for k,v in pairs(t) do out[k]=v end
  return out
end

-- Bound Lua loops, including callbacks run during history projection. This is
-- not a memory or wall-clock sandbox; only local user files may be loaded.
local function run(fn,...)
  local hook,mask,count=debug.gethook()
  debug.sethook(function() error('settings instruction limit exceeded',0) end,'',100000)
  local ok,result=pcall(fn,...)
  debug.sethook(hook,mask,count)
  if not ok then error(result,0) end
  return result
end

local function execute(layer,env)
  if not layer then return end
  local chunk,err=load(layer.text,'@'..layer.path,'t',env)
  if not chunk then error(err,0) end
  run(chunk)
end

local function label(s)
  assert(type(s)=='string' and #s>0 and #s<=256 and not s:find('%c') and utf8.len(s),
    'expected a single-line UTF-8 time label')
  return s
end

local function validate(settings)
  local chat=settings.chat
  assert(type(chat)=='table','expected settings.chat table')
  local mode,format=chat.timezone,chat.time_format
  assert(mode=='local' or mode=='utc' or mode=='custom','invalid chat.timezone')
  assert(type(format)=='string' and #format<=128 and not format:match('^!') and not format:find('%z'),
    'invalid chat.time_format')
  label(os.date(format,0))
  assert(chat.custom_time==nil or type(chat.custom_time)=='function','expected chat.custom_time function')
  assert(mode~='custom' or chat.custom_time,'define settings.chat.custom_time first')
end

function M.evaluate(room,global,personal)
  local settings={chat={timezone='local',time_format='%H:%M'}}
  local env={settings=settings,room=setmetatable({}, {__index=room,
    __newindex=function() error('room is read-only') end}),
    string=copy(string),table=copy(table),utf8=copy(utf8),math=copy(math),
    os={date=os.date,time=os.time,difftime=os.difftime},
    pairs=pairs,ipairs=ipairs,next=next,type=type,tonumber=tonumber,tostring=tostring,
    assert=assert,error=error,select=select}
  env.math.randomseed=nil;env.math.random=nil
  for _,layer in ipairs({global or false,personal or false}) do
    if layer then
      execute(layer,env)
      assert(env.settings==settings,'modify settings fields instead of replacing settings')
      validate(settings)
    end
  end
  return settings
end

function M.check_custom(chat)
  label(run(chat.custom_time,os.time(),chat.time_format))
end

function M.formatter(chat,report)
  local mode,format,custom=chat.timezone,chat.time_format,chat.custom_time
  if mode=='utc' then format='!'..format end
  local function render(ts)
    if mode=='custom' then return label(run(custom,ts,format)) end
    return label(os.date(format,ts))
  end
  local failed=false
  return function(ts)
    if not failed then
      local ok,value=pcall(render,ts)
      if ok then return value end
      failed=true
      report('Time formatting failed; using local time: '..tostring(value))
    end
    return os.date('%H:%M',ts) or '--:--'
  end
end

-- Only rewrite a complete trailing block in our own grammar. Never try to
-- serialize functions, or infer the meaning of arbitrary user Lua statements.
local first='-- BEGIN COOLOO MANAGED SETTINGS'
local last='-- END COOLOO MANAGED SETTINGS'
function M.override(text,mode)
  local nl=text:find('\r\n',1,true) and '\r\n' or '\n'
  local start=text:find(first,1,true)
  if start or text:find(last,1,true) then
    assert(start and (start==1 or text:sub(start-1,start-1)=='\n'),'broken settings markers')
    local block=text:sub(start):gsub('\r\n','\n')
    local old=block:match('^%-%- BEGIN COOLOO MANAGED SETTINGS\nsettings%.chat%.timezone = "(%a+)"\n%-%- END COOLOO MANAGED SETTINGS%s*$')
    assert(old=='local' or old=='utc' or old=='custom','edited or misplaced managed settings block')
    text=text:sub(1,start-1)
  end
  if mode=='inherit' then return text end
  assert(mode=='local' or mode=='utc' or mode=='custom','invalid timezone')
  if #text>0 and text:sub(-1)~='\n' then text=text..nl end
  return text..first..nl..'settings.chat.timezone = "'..mode..'"'..nl..last..nl
end
return M
