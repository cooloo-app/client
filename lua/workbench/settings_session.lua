-- Fixed private paths only. Unlike a folder scan, FREAD is authoritative for
-- each file, including tombstones; an interrupted LIST cannot imply deletion.
local Session=require 'workbench.file_session'
local Folder=require 'workbench.folder_sync'
local M={}
function M.new(fs,root,room,send,finish,hooks)
  local s={}
  local name='settings.lua'
  local prefix,folder,path,stage,upload
  local function start(id)
    prefix=id and 'rooms/'..id..'/' or ''
    local dir=id and root..'/'..prefix:sub(1,-2) or root
    folder=Folder.new(fs,dir,prefix)
    path=dir..'/'..name
    stage='read'
    assert(s.wire:request('FREAD',prefix..name))
  end
  local function advance()
    if prefix=='' and room then start(room) else finish() end
  end
  local function received(result,err)
    if err then
      if stage=='read' and err:match('^ERR not%-found ') then result={revision=0}
      else finish(err);return end
    end
    if stage=='write' then
      folder:remember(name,result.revision,upload)
      advance();return
    end
    if hooks.busy(path) then advance();return end
    local action,data=folder:reconcile(name,result.data,result.revision,true,function(rev,current)
      return hooks.resolve(path,rev,current)
    end)
    hooks.result(path,prefix~='' and room or nil,action,data,result.revision)
    if action=='upload' or action=='delete' then
      upload=data;stage='write'
      assert(s.wire:request(data and 'FBEGIN' or 'FDELETE',prefix..name,result.revision,data))
    else advance() end
  end
  s.wire=Session.new(send,function(result,err)
    local ok,message=pcall(received,result,err)
    if not ok then finish(tostring(message)) end
  end)
  function s:start() start() end
  function s:line(line) self.wire:line(line) end
  return s
end
return M
