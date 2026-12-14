local core=require 'core'
local command=require 'core.command'
local M={}
local choices={
  {text='Local (System)',mode='local'}, {text='UTC',mode='utc'},
  {text='Custom (Lua)',mode='custom'}, {text='Inherit',mode='inherit'},
}
local function key(path)
  local name=system.resolve_path(path)
  if name and package.config:sub(1,1)=='\\' then name=name:lower():gsub('\\','/') end
  return name
end
local function editable(path)
  local target=assert(key(path),'Cannot resolve '..path)
  local docs={}
  for _,doc in ipairs(core.docs) do
    if not doc.virtual and doc.filename and key(doc.filename)==target then
      assert(not doc:is_dirty(),'Save or close unsaved changes to '..path..' first')
      docs[#docs+1]=doc
    end
  end
  return docs
end
function M.install(settings,workspace,current,open_file,provider)
  local conflicts={}
  provider.settings_hooks={
    busy=function(path)
      return not pcall(editable,path)
    end,
    resolve=function(path,revision,current)
      local c=conflicts[path]
      if c and c.revision==revision and c.current==current then return c.choice end
    end,
    result=function(path,id,action,saved,revision)
      if action=='conflict' then
        if not conflicts[path] or conflicts[path].saved~=saved or conflicts[path].choice then
          core.error('Settings conflict: kept %s; review remote copy at %s',path,saved)
          conflicts[path]={saved=saved,revision=revision,id=id}
        end
        return
      end
      conflicts[path]=nil
      if action~='download' and action~='remove' then return end
      for room in pairs(workspace.opened) do
        if not id or id==room then settings:reload(room) end
      end
      for _,doc in ipairs(editable(path)) do
        if action=='download' then doc:load(doc.filename) else doc:reset() end
      end
    end,
  }
  local function edit(id,local_only)
    local path=settings:path(id,local_only)
    if not id then assert(system.make_dir(provider:settings_root())) end
    local info,err,missing=system.get_file_info(path)
    if not info then
      assert(missing,err)
      editable(path)
      assert(system.write_file(path,'',true))
    end
    open_file{path=path,room=id}
  end
  local function scoped_conflicts()
    local items={}
    local root=assert(provider:settings_root())..'/'
    for path,c in pairs(conflicts) do
      if path:sub(1,#root)==root then items[#items+1]={text=path:sub(#root+1),path=path,conflict=c} end
    end
    return items
  end
  command.add(nil,{
    ['settings:open-identity']=function() edit() end,
    ['settings:open-identity-local']=function() edit(nil,true) end,
    ['settings:sync-status']=function()
      local messages={}
      for _,item in ipairs(scoped_conflicts()) do
        messages[#messages+1]=item.text..' conflicts with '..item.conflict.saved
      end
      if #messages>0 then core.error('%s',table.concat(messages,'; '))
      else core.log('%s',provider.sync_status or 'No known settings conflicts') end
    end,
    ['settings:resolve-conflict']=function()
      local options={}
      for _,item in ipairs(scoped_conflicts()) do
        for _,choice in ipairs{'local','remote'} do
          options[#options+1]={text='Keep '..choice..': '..item.text,choice=choice,item=item}
        end
      end
      if #options==0 then core.log('No known settings conflicts');return end
      core.command_view:enter('Resolve Settings Conflict',function(_,option)
        if not option then return end
        core.try(function()
          local item=option.item
          local c,path=item.conflict,item.path
          assert(conflicts[path]==c and settings:path(c.id)==path,'Settings conflict changed')
          editable(path)
          local current,err,code=system.read_file(path)
          assert(current or code==2,err)
          c.current=current;c.choice=option.choice
          core.log('Resolution queued for next settings sync')
        end)
      end,function(text)
        local matches={}
        for _,opt in ipairs(options) do
          if opt.text:lower():find(text:lower(),1,true) then matches[#matches+1]=opt end
        end
        return matches
      end)
    end,
    ['settings:reload']=function()
      local success=true
      for id in pairs(workspace.opened) do
        local _,ok=settings:reload(id)
        success=success and ok
      end
      workspace:refresh()
      if success then core.log('Settings reloaded') end
    end,
  })
  command.add(function() return current()~=nil end,{
    ['settings:open-room']=function() edit(current()) end,
    ['settings:open-room-local']=function() edit(current(),true) end,
    ['chat:set-timezone']=function()
      local id=current()
      local path=settings:path(id)
      core.command_view:enter('Set Timezone',function(_,item)
        if not item then return end
        core.try(function()
          assert(workspace.opened[id] and settings:path(id)==path,'Conversation changed')
          local docs=editable(path)
          local entry=settings:set_timezone(id,item.mode)
          workspace:refresh()
          for _,doc in ipairs(docs) do doc:load(doc.filename) end
          local effective=entry.settings.chat.timezone
          if item.mode~='inherit' and item.mode~=effective then
            core.log('Saved %s; local override uses %s',item.mode,effective)
          else core.log('Chat timezone: %s',effective) end
        end)
      end,function(text)
        local items={}
        for _,item in ipairs(choices) do
          if item.text:lower():find(text:lower(),1,true) then items[#items+1]=item end
        end
        return items
      end)
    end,
  })
end
return M
