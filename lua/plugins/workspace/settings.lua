local Settings=require 'workbench.settings'
local M={}
function M.new(provider,fs,report)
  local self={entries={}}
  function self:path(id)
    local root,err
    if id then root,err=provider:directory(id)
    else root,err=provider:settings_root() end
    assert(root,err)
    return root..'/settings.lua'
  end
  local function read(path)
    local text,err,code=fs.read_file(path)
    if not text and code~=2 then error(path..': '..tostring(err),0) end
    return {path=path,text=text or ''}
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
    local entry={room=room,settings=settings,format_time=Settings.formatter(settings.chat,function(err)
      report(id..': '..err)
    end)}
    self.entries[id]=entry
    return entry
  end
  function self:reload(id)
    local room=context(id)
    local global,personal
    local ok,value=pcall(function()
      if provider.settings_root then
        global=read(self:path())
        personal=read(self:path(id))
      end
      return Settings.evaluate(room,global,personal)
    end)
    if ok then return install(room,value),true end
    report(id..': '..tostring(value))
    if self.entries[id] then
      self.entries[id].room=room
      return self.entries[id],false
    end
    -- A broken room script may already have mutated its environment.
    local valid,upper=pcall(Settings.evaluate,room,global)
    return install(room,valid and upper or Settings.evaluate(room)),false
  end
  function self:get(id)
    local entry=self.entries[id]
    -- METAFILE can arrive after the first projection. No disk I/O on stable frames.
    if entry and provider.settings_context then
      local name,kind=provider:settings_context(id)
      if name~=entry.room.name or kind~=entry.room.kind then return self:reload(id) end
    end
    return entry or self:reload(id)
  end
  function self:set_timezone(id,mode)
    local global,personal=read(self:path()),read(self:path(id))
    local room=context(id)
    local candidate={path=personal.path,text=Settings.override(personal.text,mode)}
    local settings=Settings.evaluate(room,global,candidate)
    if mode~='inherit' then assert(settings.chat.timezone==mode,'managed timezone not applied') end
    if mode=='custom' then Settings.check_custom(settings.chat) end
    if candidate.text~=personal.text then assert(fs.write_file(personal.path,candidate.text)) end
    return install(room,settings)
  end
  return self
end
return M
