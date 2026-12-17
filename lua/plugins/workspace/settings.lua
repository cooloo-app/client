local Settings=require 'workbench.settings'
local M={}
function M.new(provider,fs,report)
  local self={entries={}}
  function self:path(id,local_only)
    local root,err
    if id then root,err=provider:directory(id)
    else root,err=provider:settings_root() end
    assert(root,err)
    return root..(local_only and '/settings.local.lua' or '/settings.lua')
  end
  local function read(path)
    if fs.get_file_info then
      local info=fs.get_file_info(path)
      if info then
        assert(info.type=='file' and info.size<=1024*1024,'Invalid settings file: '..path)
        local resolved=assert(fs.resolve_path(path))
        local function norm(p)
          if package.config:sub(1,1)=='\\' then return p:gsub('\\','/'):lower() end
          return p
        end
        assert(norm(resolved)==norm(path),'Refusing linked settings: '..path)
      end
    end
    local text,err,code=fs.read_file(path)
    if not text and code~=2 then error(path..': '..tostring(err),0) end
    return {path=path,text=text or ''}
  end
  local function load_layers(id,layers)
    if not provider.settings_root then return end
    for _,local_only in ipairs{false,true} do
      layers[#layers+1]=read(self:path(nil,local_only))
      layers[#layers+1]=read(self:path(id,local_only))
    end
  end
  local function context(id)
    if provider.settings_context then
      local name,kind=provider:settings_context(id)
      return {id=id,name=name,kind=kind}
    end
    for _,r in ipairs(provider:list()) do
      if r.id==id then return {name=r.name or id,id=id,kind=r.kind} end
    end
    return {name=id,id=id}
  end
  local function install(room,settings)
    local id=room.id
    local function warn(err) report(id..': '..err) end
    local entry={room=room,settings=settings,format_time=Settings.formatter(settings.chat,warn),
      calendar=Settings.calendar(settings.chat,warn)}
    self.entries[id]=entry
    return entry
  end
  function self:reload(id)
    local room,layers=context(id),{}
    local ok,value=pcall(function()
      load_layers(id,layers)
      return Settings.evaluate(room,layers)
    end)
    if ok then return install(room,value),true end
    report(id..': '..tostring(value))
    if self.entries[id] then
      self.entries[id].room=room
      return self.entries[id],false
    end
    -- Retry shorter prefixes in fresh environments; never keep partial mutations.
    for i=#layers,0,-1 do
      local valid,upper=pcall(Settings.evaluate,room,layers,i)
      if valid then return install(room,upper),false end
    end
  end
  function self:get(id)
    local entry=self.entries[id]
    if entry and provider.settings_context then
      local name,kind=provider:settings_context(id)
      if name~=entry.room.name or kind~=entry.room.kind then return self:reload(id) end
    end
    return entry or self:reload(id)
  end
  function self:set_timezone(id,mode)
    local layers,room={},context(id)
    load_layers(id,layers)
    local personal=layers[2]
    local candidate={path=personal.path,text=Settings.override(personal.text,mode)}
    layers[2]=candidate
    local shared=Settings.evaluate(room,layers,2)
    if mode~='inherit' then assert(shared.chat.timezone==mode,'managed timezone not applied') end
    if mode=='custom' then Settings.check_custom(shared.chat) end
    local settings=Settings.evaluate(room,layers)
    if candidate.text~=personal.text then assert(fs.write_file(personal.path,candidate.text)) end
    return install(room,settings)
  end
  return self
end
return M
