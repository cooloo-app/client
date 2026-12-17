package.path='lua/editor/?.lua;lua/editor/?/init.lua;lua/?.lua;lua/?/init.lua;'..package.path
cooloo={settings_vm=assert(native_settings_vm),renderer=native_renderer,offline=true,time=os.clock,screen=function()return 960,640 end,
 poll_event=function()end,clear_ime=function()end,set_ime_rect=function()end,
 clipboard={get=function()return ''end,set=function()end},quit=function()end,
 platform={exedir='.',exefile='',userdir='.',set_fps=function()end,focus=function()return true end,
 cursor=function()end,title=function()end,mode=function()end,confirm=function()return false end,
 list_dir=function()return {}end,info=native_platform.info,absolute_path=native_platform.absolute_path}}
require 'platform.lite'
local host=require 'core.host';host.init()
local State=require 'core.ui_state'
local fs={get_file_info=function()end,make_dir=function()return true end,write_file=function()return true end}
host.state=State.new('/unused/state','cooloo-workbench',fs)
local core=require 'core'
local ctx={server_fp='server',identity_id='one'}
local entry=host.state:workspace(ctx,'workbench')
entry.browser={room_id='b',collapsed_groups={'group'}}
entry.layout={type='split',axis='x',ratio=0.7,
 a={type='leaf',active_tab=1,tabs={{resource={kind='chat',room_id='a'}}}},
 b={type='leaf',active_tab=1,tabs={{resource={kind='chat',room_id='b'}},{resource={kind='chat',room_id='deleted'}}}}}
entry.active_pane={'a'}
local ready=false
local provider={list=function()return {{id='a',name='a'},{id='b',name='b'}}end,
 state_context=function()return ctx,ready end,
 open=function()return {}end,send=function()return true end,poll=function()end}
local disk={}
system.read_file=function(path) return disk[path],nil,2 end
system.write_file=function(path,value) disk[path]=value;return true end
system.resolve_path=function(path) return path end
provider.settings_root=function() return '/unused' end
provider.directory=function(_,id) return '/unused/'..id end
provider.open=function() return {{id='1',ts=0,from='user',text='body'}} end
provider.revision=function() return 1 end
local workspace=require('plugins.workspace').install(provider)
local Chat=require 'plugins.workspace.chatview'
local function chats()
 local count=0
 for _,view in ipairs(core.root_view.root_node:get_children())do if view:is(Chat)then count=count+1 end end
 return count
end
workspace.poll({});assert(chats()==0,'must wait for room listing')
ready=true;workspace.poll({});assert(chats()==2,'restore valid rooms, skip deleted room')
assert(core.active_view:is(Chat))
local history=core.active_view.history.doc
assert(history.chat_dates[1] and history.lines[2]==os.date('%H:%M',0)..'  user\n')
local command=require 'core.command'
assert(command.perform('chat:set-timezone'))
core.command_view:set_text('UTC');core.command_view:submit()
assert(disk['/unused/a/settings.lua']:find('"utc"') and not disk['/unused/b/settings.lua'])
assert(history.lines[1]=='1970-01-01 · d4\n' and history.lines[2]=='00:00  user\n')
local edited={filename='/unused/a/settings.lua',is_dirty=function() return true end}
core.docs[#core.docs+1]=edited
assert(command.perform('chat:set-timezone'))
core.command_view:set_text('Local');core.command_view:submit()
assert(disk[edited.filename]:find('"utc"'),'do not overwrite unsaved edits')
table.remove(core.docs)
disk['/unused/settings.lua']="settings.chat.time_format='%H:%M:%S'"
assert(command.perform('settings:reload'))
assert(history.lines[2]=='00:00:00  user\n','settings alone invalidate projection')
local sync=provider.settings_hooks
local path='/unused/a/settings.lua'
core.docs[#core.docs+1]=edited
assert(sync.busy(path),'dirty settings must delay reconciliation')
table.remove(core.docs)
assert(not sync.busy(path))
sync.result(path,'a','conflict','/unused/a/.cooloo-conflicts/settings.lua.remote.2',2)
assert(command.perform('settings:resolve-conflict'))
core.command_view:set_text('Keep local');core.command_view:submit()
assert(sync.resolve(path,2,disk[path])=='local')
assert(not sync.resolve(path,3,disk[path]) and not sync.resolve(path,2,'newer edit'))
disk[path]=[[settings.chat.timezone='custom';settings.chat.custom_time=function(ts,fmt)
  if fmt=='%Y-%m-%d %w' then return os.date('!'..fmt,ts+86400) end
  return 'child '..ts end]]
sync.result(path,'a','download');workspace.poll({})
assert(history.lines[1]=='1970-01-02 · d5\n' and history.lines[2]=='child 0  user\n')
disk[path]='local huge=string.rep("a", 8000000)'
sync.result(path,'a','download');workspace.poll({})
assert(history.lines[2]=='child 0  user\n','VM memory cap must retain last good settings')
disk[path]='while true do end'
sync.result(path,'a','download');workspace.poll({})
assert(history.lines[2]=='child 0  user\n','VM instruction cap')
disk[path]=nil;sync.result(path,'a','remove');workspace.poll({})
assert(history.lines[2]==os.date('%H:%M:%S',0)..'  user\n')
host.snapshot()
assert(entry.layout.type=='split' and entry.layout.ratio==0.7)
assert(entry.active_pane[1]=='a' and entry.browser.room_id=='b','browser is independent of active chat')
workspace.poll({});assert(chats()==2,'restore once, not every poll')
ctx={server_fp='server',identity_id='two'};ready=false
workspace.poll({});assert(chats()==0,'identity boundary closes old views')
ready=true;workspace.poll({});assert(chats()==1,'new identity defaults to first room')
host.snapshot()
assert(#host.state.data.workspaces==2)
assert(entry.browser.room_id=='b','new identity must not overwrite previous workspace')
print('Workspace state: async readiness, mixed layout, missing rooms, browser/focus and identity isolation OK')
