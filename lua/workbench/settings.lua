-- Each evaluation owns its environment, including closures and library tables.
local M={}
local runtime=require 'workbench.settings_runtime'
-- Headless tests have no native VM. The GUI also bounds the child VM itself.
local function run(fn,...)
  local hook,mask,count=debug.gethook()
  debug.sethook(function() error('settings instruction limit exceeded',0) end,'',100000)
  local ok,a,b,c=pcall(fn,...)
  debug.sethook(hook,mask,count)
  if not ok then error(a,0) end
  return a,b,c
end

local function label(s)
  assert(type(s)=='string' and #s>0 and #s<=256 and not s:find('%c') and utf8.len(s),
    'expected a single-line UTF-8 time label')
  return s
end

function M.evaluate(room,layers,limit)
  local args={}
  for i=1,limit or #layers do
    local layer=layers[i]
    if layer.text~='' then
      args[#args+1]=layer.path;args[#args+1]=layer.text
    end
  end
  local mode,fmt,custom='local','%H:%M'
  if #args>0 then
    if cooloo and cooloo.settings_vm then
      mode,fmt,custom=cooloo.settings_vm(runtime,room.id,room.name,room.kind,table.unpack(args))
    else
      mode,fmt,custom=run(assert(load(runtime)),room.id,room.name,room.kind,table.unpack(args))
    end
  end
  return {chat={timezone=mode,time_format=fmt,custom_time=custom}}
end

function M.check_custom(chat)
  label(run(chat.custom_time,os.time()))
end

function M.calendar(chat,report)
  local format='%Y-%m-%d %w'
  if chat.timezone=='utc' then format='!'..format end
  local custom=chat.timezone=='custom' and chat.custom_time
  return function(ts)
    if custom then
      local ok,key=pcall(run,custom,ts,true)
      if ok and type(key)=='string' and key:match('^%d%d%d%d%-%d%d%-%d%d [0-6]$') then return key end
      custom=nil
      report('Custom time does not support calendar dates; using local dates')
    end
    return os.date(format,ts)
  end
end

function M.formatter(chat,report)
  local mode,format,custom=chat.timezone,chat.time_format,chat.custom_time
  if mode=='utc' then format='!'..format end
  local function render(ts)
    if mode=='custom' then return label(run(custom,ts)) end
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
