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
function M.install(settings,workspace,current,open_file)
  local function edit(id)
    local path=settings:path(id)
    local info,err,missing=system.get_file_info(path)
    if not info then
      assert(missing,err)
      editable(path)
      assert(system.write_file(path,'',true))
    end
    open_file{path=path,room=id}
  end
  command.add(nil,{
    ['settings:open-global']=function() edit() end,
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
          core.log('Chat timezone: %s',entry.settings.chat.timezone)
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
