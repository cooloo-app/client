-- Composition adapter: protocol offsets and durable cache jobs never escape here.
global{chat=false}
local chat=require 'client.chat'
local ReadState=require 'workbench.readstate'
local FileSync=require 'workbench.filesync'
local FolderSession=require 'workbench.folder_session'
local SettingsSession=require 'workbench.settings_session'
local M={}
function M.new()
  local p={status='connecting',trust={},jobs={},blocked={},deferred={},subscriptions={},epoch=0,
    deliveries={},permissions={},health={},closed=false,clock=cooloo.time}
  assert(cooloo.ensure_identity())
  -- Bound streams independently of the number of listed conversations. Only
  -- explicit subscribers consume sockets; selected conversation has priority.
  chat.subscriptions={}
  local function close_room(r)
    for c,s in pairs(chat.sent_conns or {}) do
      if s.room==r then cooloo.net.close(c);chat.sent_conns[c]=nil end
    end
    if r and r.conn then
      local c=r.conn;cooloo.net.close(c);chat.by_conn[c]=nil
      chat.on_closed(c,'unsubscribed')
      r.conn=nil;r.pending=nil;r.following=false;r.phase='idle';r.lease_started=nil
      p.blocked[c]=nil;p.deferred[c]=nil;p.trust[c]=nil;p.health[c]=nil
    end
  end
  local function job(kind,r,a,b,callback)
    local id,err=cooloo.cache_async.submit(kind,r.server_fp,r.self_id,r.name,a,b)
    if not id then callback(false,{},-1);return false,err end
    p.jobs[id]={epoch=p.epoch,callback=callback};return true
  end
  local NameCache=require 'adapters.cooloo.namecache'
  local namecache=NameCache.new{clock=function() return p.clock() end,
    read_file=system and system.read_file,write_file=system and system.write_file,
    make_dir=system and system.make_dir}
  local threadcache=require('adapters.cooloo.threadcache').new(chat,job,cooloo.record,
    function(sid) namecache:observe(sid) end)
  function p:thread_index(id) return threadcache:get(id) end
  function p:resolve_name(id) return namecache:resolve(id) end
  function p:names_revision() return namecache:revision() end
  chat.observe_sender=function(sid) namecache:observe(sid) end
  chat.on_info=function(id,nick) namecache:on_info(id,nick) end
  chat.on_ctrl_closed=function() namecache:on_disconnect() end
  chat.sent_added=function(r,m) threadcache:add(r.name,m) end
  local function state_error(err)
    p.read_error='Read state: '..tostring(err)
  end
  chat.message_added=function(r,m)
    threadcache:add(r.name,m)
    r.model_at=p.clock()
    local s=r.read_state
    if s and s:observe(m.endoff,m.from,chat.identity()) and r.following and not r.loading_state then
      if not s.muted then p.attention_serial=(p.attention_serial or 0)+1 end
    end
    r.unread=s and s.unread or 0
  end
  local function load_cache(r,done)
    local c=r.conn;p.blocked[c]=true;cooloo.net.pause(c,true)
    local function finish(ok,records,offset)
      if r.conn~=c then return end
      r.loading_state=false
      done(ok,records,offset);p.blocked[c]=nil;cooloo.net.pause(c,false)
    end
    r.loading_state=true
    job('read',r,nil,2000,function(ok,records,offset)
      if r.conn~=c then return end
      if not ok then finish(false,{},-1);return end
      local root,err=p:directory(r.name)
      local s=r.read_state
      if s and (not root or s.path~=root..'/read-state.json') then s=nil end
      if not s and root then s,err=ReadState.new(root..'/read-state.json',system.write_file) end
      if not s then state_error(err);finish(false,{},-1);return end
      if r.generation then
        local bound,message=s:bind(r.generation)
        if not bound then state_error(message);finish(false,{},-1);return end
      end
      local saved,message=s:baseline(offset)
      if not saved then state_error(message);finish(false,{},-1);return end
      r.read_state=s
      -- Count all unread cached records, including those beyond the display cap.
      -- Page backwards on the worker; never scan a JSONL file on the UI thread.
      local function scan(page)
        if r.conn~=c then return end
        for _,v in ipairs(page) do
          local m=cooloo.record(v.json)
          if m then s:observe(v.offset,m.from,chat.identity()) end
        end
        local first=page[1] and page[1].offset
        if #page==2000 and first>s.watermark then
          job('read',r,first,2000,function(success,older)
            if success then scan(older) else finish(false,{},-1) end
          end)
        else r.unread=s.unread;finish(true,records,offset) end
      end
      scan(records)
    end)
  end
  chat.load_cache=function(r,done)
    r.generation_wait={done=done,deadline=p.clock()+20}
    cooloo.net.send(r.conn,'STREAM '..r.name..'\n')
  end
  chat.persist=function(r,offset,json,done)
    local c=r.conn;p.blocked[c]=true;cooloo.net.pause(c,true)
    job('append',r,offset,json,function(ok)
      if ok then r.persisted_at=p.clock() end
      done(ok);p.blocked[c]=nil;cooloo.net.pause(c,false)
    end)
  end
  chat.metadata=function(meta)
    -- Parse only canonical structural fields, not nickname text or executable Lua.
    local id,kind=meta:match('^%{"id":"([0-9a-f]+)","type":"([a-z]+)"')
    if not id then return end
    local r=chat.rooms[id]
    if r then r.kind=kind;r.mirror=meta:match(',"mirror":1}')~=nil end
    job('meta',{server_fp=cooloo.net.fp(chat.ctrl),self_id=chat.identity(),name=id},0,meta,function(ok)
      if not ok then chat.status='metadata cache failure' end
    end)
  end
  chat.init(cooloo.server());chat.connect_ctrl()
  -- Match cfg_dir/cache_path without exposing credentials or changing cache formats.
  function p:state_context()
    if not chat.ctrl_up or not chat.identity_confirmed then return end
    local fp=cooloo.net.fp(chat.ctrl)
    local identity=chat.identity()
    if type(fp)=='string' and #fp==64 and type(identity)=='string' and #identity==64 then
      return {server_fp=fp,identity_id=identity},chat.rooms_loaded==true
    end
  end
  local function valid(value) return type(value)=='string' and #value==64 and value:match('^[0-9a-f]+$') end
  function p:directory(id)
    local r=chat.rooms[id]
    local server=r and r.server_fp or (chat.ctrl_up and cooloo.net.fp(chat.ctrl))
    local identity=chat.identity()
    if not valid(server) or not valid(identity) or not valid(id) then
      return nil,'Waiting for authenticated conversation directory'
    end
    local root,err=self:settings_root(server)
    if not root then return nil,err end
    return root..'/rooms/'..id
  end
  function p:settings_context(id)
    local room=chat.rooms[id]
    return room and room.nickname or id,room and room.kind
  end
  function p:settings_root(server)
    local identity=chat.identity()
    if not server then
      local context=self:state_context()
      if context then self.settings_server=context.server_fp end
      server=self.settings_server
    end
    if not valid(server) or not valid(identity) then return nil,'Waiting for authenticated identity' end
    local base=os.getenv('COOLOO_CONFIG')
    if not base or base=='' then
      local home=os.getenv('HOME') or (package.config:sub(1,1)=='\\' and os.getenv('USERPROFILE'))
      if not home then return nil,'Configuration directory unavailable' end
      base=home..'/.cooloo'
    end
    return base:gsub('[/\\]+$','')..'/cache/'..server..'/'..identity
  end
  function p:prepare_directory(id)
    local root=self:directory(id)
    if not root then return end
    self.directory_jobs=self.directory_jobs or {}
    if self.directory_jobs[root]==self.epoch then return end
    local server,identity=root:match('/cache/([0-9a-f]+)/([0-9a-f]+)/rooms/[^/]+$')
    self.directory_jobs[root]=self.epoch
    -- The existing cache reader creates missing room directories on its worker.
    -- This also supports an addressed send-only conversation without METAFILE.
    job('read',{server_fp=server,self_id=identity,name=id},nil,1,function()
      self.directory_jobs[root]=nil
    end)
  end
  function p:capabilities(id)
    local r=chat.rooms[id]
    local permission=self.permissions[id] or {}
    local online=not self.closed and chat.ctrl_up and chat.registered and not chat.auth_failed
    local readable=r and not r.denied and not chat.read_denied -- ROOMS lists readable rooms / own inbox
    return {can_read=not not readable,can_send=not not (r and online and not r.mirror and not permission.write_denied),
      can_history=not not (readable and r.server_fp),
      write_state=permission.write_denied and 'denied' or (chat.effective and not permission.write_verified and 'unverified' or 'allowed'),
      reason=(r and r.mirror and 'mirror credential: use parent inbox') or permission.reason or (not online and 'offline or unregistered' or nil)}
  end
  function p:refresh_rooms() return chat.refresh_rooms() end
  function p:diagnostics()
    local r=self.selected and chat.rooms[self.selected]
    local h=r and r.conn and self.health[r.conn]
    return {rooms_refreshed_at=chat.rooms_refreshed_at,
      phase=r and (r.denied and 'read denied' or r.phase) or 'no selection',
      last_receive=h and h.received,last_persist=r and r.persisted_at,
      last_model=r and r.model_at,cache_pending=r and r.conn and self.blocked[r.conn] or false}
  end
  function p:list()
    local rooms={}
    for _,id in ipairs(chat.order) do
      local r=chat.rooms[id];local caps=self:capabilities(id)
      rooms[#rooms+1]={id=id,name=r.nickname or id,can_send=caps.can_send,can_read=caps.can_read,
        capabilities=caps,unread=r.unread,muted=r.read_state and r.read_state.muted or false,
        subscribed=self.subscriptions[id]~=nil}
    end
    return rooms
  end
  function p:reading(id,focused)
    local r=focused and id and chat.rooms[id]
    if r and r.read_state and not r.loading_state then
      local ok,err=r.read_state:mark(r.newest_end)
      if not ok then state_error(err) else r.unread=r.read_state.unread end
    end
  end
  function p:toggle_mute(id)
    local r=chat.rooms[id];local s=r and r.read_state
    if not s then return false,'Waiting for synchronized conversation' end
    local ok,err=s:mute(not s.muted)
    if not ok then state_error(err) end
    return ok,err
  end
  function p:notifications()
    local count=0
    for _,r in pairs(chat.rooms) do
      if r.read_state and not r.read_state.muted then count=count+r.read_state.unread end
    end
    return count,self.attention_serial or 0
  end
  function p:schedule()
    if self.closed or chat.read_denied then
      for _,r in pairs(chat.rooms) do close_room(r) end
      chat.subscriptions={};return
    end
    local wanted={};local count=0
    local now=self.clock()
    if self.selected and self.subscriptions[self.selected] and not chat.rooms[self.selected].denied then wanted[self.selected]=true;count=1 end
    for id,r in pairs(chat.rooms) do
      if id~=self.selected and r.conn and r.lease_started and now-r.lease_started>=30 then
        self.subscriptions[id]=now;close_room(r)
      end
    end
    -- Do not evict a partially synchronized stream. Initial catch-up must reach
    -- its durable checkpoint before a lease rotates; selection still preempts.
    for id,r in pairs(chat.rooms) do
      if count<12 and self.subscriptions[id] and r.conn and not wanted[id] and
          (r.phase~='following' or self.blocked[r.conn] or #(self.deferred[r.conn] or {})>0) and
          now-(r.lease_started or now)<30 then wanted[id]=true;count=count+1 end
    end
    -- FIFO subscriptions; overflow rotates after a completed five-second lease.
    local ids={};for id,stamp in pairs(self.subscriptions) do
      if chat.rooms[id] and not chat.rooms[id].denied then ids[#ids+1]={id=id,stamp=stamp} end
    end
    table.sort(ids,function(a,b)return a.stamp==b.stamp and a.id<b.id or a.stamp<b.stamp end)
    for _,entry in ipairs(ids) do
      if count>=12 then break end
      local id=entry.id
      if not wanted[id] then wanted[id]=true;count=count+1 end
    end
    for id,r in pairs(chat.rooms) do if not wanted[id] or r.denied then close_room(r) end end
    for id in pairs(wanted) do
      local r=chat.rooms[id]
      if r and not r.metadata_requested and chat.ctrl_up then
        r.metadata_requested=true;cooloo.net.send(chat.ctrl,'METAFILE '..id..'\n')
      end
    end
    chat.subscriptions=wanted;chat.start_follows()
    for id in pairs(wanted) do
      local r=chat.rooms[id];if r and r.conn and not r.lease_started then r.lease_started=now end
    end
  end
  function p:subscribe(id)
    if self.closed or not chat.rooms[id] then return false,'unknown conversation' end
    if not chat.rooms[id].metadata_requested and chat.ctrl_up and not chat.read_denied then
      chat.rooms[id].metadata_requested=true;cooloo.net.send(chat.ctrl,'METAFILE '..id..'\n')
    end
    self.suppressed=self.suppressed or {};self.suppressed[id]=nil
    self.subscriptions[id]=self.subscriptions[id] or self.clock()
    self.selected=id;chat.select(id);self:schedule();return true
  end
  function p:unsubscribe(id)
    -- Closing a view releases its foreground lease, but listed rooms remain
    -- eligible for background synchronization and unread notifications.
    self.suppressed=self.suppressed or {};self.suppressed[id]=nil
    self.subscriptions[id]=nil
    if self.selected==id then self.selected=nil end
    local current=self.selected
    close_room(chat.rooms[id]);self:schedule()
    if current then chat.select(current) end
  end
  function p:revision(id) local r=chat.rooms[id];return r and (r.revision or 0) or 0 end
  function p:address(id)
    if #id~=64 or not id:match('^[0-9a-f]+$') then return false,'invalid address ID' end
    chat.ensure_room(id);return true
  end
  function p:open(id)
    local r=chat.rooms[id];local messages={}
    for _,m in ipairs(r and r.buf or {}) do
      messages[#messages+1]=threadcache:message(id,m)
    end
    return messages
  end
  local function finish(state,detail)
    local s=p.sending;if not s then return end
    p.deliveries[s.room]={state=state,detail=detail,text=s.text,message_id=s.uuid}
    if state=='sent' and s.path then
      local ok=system.write_file(s.path,'')
      if not ok then p.deliveries[s.room].detail=detail..'; pending cleanup failed (retry remains idempotent)' end
    end
    if s.conn then cooloo.net.close(s.conn);p.trust[s.conn]=nil end
    p.sending=nil
  end
  function p:send(id,text)
    if self.sending then return false,'previous send still awaiting acknowledgment' end
    local caps=self:capabilities(id)
    if not caps.can_send then return false,caps.reason or 'send unavailable' end
    if #text==0 or #text>65536 or text:find('%z') or not utf8.len(text) then return false,'message must contain 1..65536 UTF-8 bytes without NUL' end
    local root,err=self:directory(id)
    if not root then return false,err end
    local path=root..'/pending-message-v1';local previous,readerr,code=system.read_file(path)
    if not previous and code~=2 then return false,readerr end
    local uuid,identity,target,body
    if previous and previous~='' then
      uuid,identity,target,body=previous:match('^([0-9a-f]+)\n([0-9a-f]+)\n([0-9a-f]+)\n(.*)$')
      if not uuid or #uuid~=32 then return false,'invalid persisted pending message; manual recovery required' end
      if identity~=chat.identity() or target~=id or body~=text then uuid=nil end
    end
    uuid=uuid or cooloo.message_id()
    local ok,why=system.write_file(path,uuid..'\n'..chat.identity()..'\n'..id..'\n'..text)
    if not ok then return false,why end
    local c; c,err=cooloo.net.connect(chat.host,chat.port)
    if not c then return false,err end
    self.sending={conn=c,room=id,text=text,uuid=uuid,path=path,phase='connecting',deadline=self.clock()+20}
    self.deliveries[id]={state='pending',detail='connecting; not delivered',text=text,message_id=uuid}
    return true,'pending; draft retained until acknowledgment'
  end
  function p:delivery(id) return self.deliveries[id] end
  function p:earlier(id)
    local r=chat.rooms[id]
    if r and r.conn and (self.blocked[r.conn] or #(self.deferred[r.conn] or {})>0) then return {},'history waits for current cache write' end
    if not self:capabilities(id).can_history then return {},'history unavailable' end
    if r.history_pending then return {},'history already loading' end
    if #r.buf>=10000 then return {},'history display limit: 10000 messages; use CLI for full history' end
    local before=math.huge
    for _,m in ipairs(r.buf) do if not m.sent then before=math.min(before,m.endoff) end end
    if before==math.huge then before=nil end
    r.history_pending=true
    job('read',r,before,math.min(200,10000-#r.buf),function(ok,records)
      r.history_pending=false
      if not ok then self.history_status='history cache read failed';return end
      local all={}
      for _,v in ipairs(records) do
        local m=cooloo.record(v.json)
        if m and not r.ends[v.offset] then
          namecache:observe(m.from)
          all[#all+1]={id=m.id,endoff=v.offset,ts=m.ts,nick=(chat.names or {})[m.from] or m.from,from=m.from,text=m.content}
          r.ends[v.offset]=true
        end
      end
      for _,m in ipairs(r.buf) do all[#all+1]=m end
      table.sort(all,function(a,b)
        if id~=chat.identity() then return a.endoff<b.endoff end
        if a.ts~=b.ts then return a.ts<b.ts end
        if (a.to or id)~=(b.to or id) then return (a.to or id)<(b.to or id) end
        return a.endoff<b.endoff
      end)
      r.buf=all;r.revision=(r.revision or 0)+1;r.display_cap=math.min(10000,math.max(2000,#all+200))
      self.history_status=#records==0 and 'no earlier cached messages' or 'earlier cached messages loaded'
    end)
    return {},'loading earlier cached messages'
  end
  -- Dedicated short-lived file connection: no interleaving with MSG/metadata.
  -- GET each room in round-robin order, merge locally, CAS, retry next cycle.
  local function sync_close(message)
    local s=p.file_sync
    if s then cooloo.net.close(s.conn);p.trust[s.conn]=nil;p.health[s.conn]=nil end
    p.file_sync=nil
    if message then p.sync_status=message end
  end
  local function sync_event(e)
    local s=p.file_sync
    if not s or e.conn~=s.conn then return false end
    local function request(op,revision,data)
      s.phase=op;s.result=nil;s.error=nil
      if not FileSync.request(cooloo.net,s.conn,op,s.path,revision,data) then sync_close('file write queue unavailable') end
    end
    if e.type=='net_ready' then
      if cooloo.net.fp(s.conn)~=s.server then sync_close('file server identity mismatch');return true end
      s.phase='as';cooloo.net.send(s.conn,'AS '..s.identity..'\n')
    elseif e.type=='net_tofu' then p.trust[s.conn]=e.fp
    elseif e.type=='net_closed' then sync_close(e.reason)
    elseif e.type=='net_line' then
      local line=e.line
      if s.folder then s.deadline=p.clock()+30;s.folder:line(line);return true end
      if s.phase=='as' then
        if line=='OK' then
          if s.settings then
            local root=p:settings_root()
            if root~=s.settings or chat.identity()~=s.identity or not chat.identity_confirmed then
              sync_close('Settings identity changed');return true
            end
            local ok,err=system.make_dir(root)
            if not ok then sync_close(err);return true end
            s.folder=SettingsSession.new(system,root,s.settings_room,
              function(bytes) s.deadline=p.clock()+30;return cooloo.net.send(s.conn,bytes) end,
              function(err) sync_close(err) end,p.settings_hooks)
            s.folder:start()
          elseif s.folders then
            s.folder=FolderSession.new(system,p:directory(s.room.name),s.room.name,
              function(bytes) s.deadline=p.clock()+30;return cooloo.net.send(s.conn,bytes) end,
              function(err) sync_close(err) end)
            s.folder:start()
          else request('FGET') end
        elseif line:match('^ERR ') then sync_close(line) end
      elseif line:match('^ERR ') then
        if s.phase=='FGET' and line:match('^ERR not%-found ') then
          request('FPUT',0,ReadState.encode(s.state.watermark,s.state.generation))
        else
          if line:match('^ERR unknown%-command ') or (s.phase=='FGET' and line:match('^ERR bad%-request ')) then
            p.sync_disabled=true -- pre-file servers resolve "self" as a message ID
          end
          sync_close(line)
        end
      elseif line=='END' then
        local result=s.result
        if not result or result.path~=s.path then sync_close('invalid file response');return true end
        if s.phase=='FGET' then
          local remote,generation=ReadState.decode(result.data)
          if remote and generation~=s.state.generation then
            if s.state.generation then request('FPUT',result.revision,ReadState.encode(s.state.watermark,s.state.generation))
            else sync_close('read-state generation requires upgraded server') end
            return true
          end
          if not remote then sync_close('invalid remote read-state (not overwritten)');return true end
          local ok,err=s.state:mark(remote)
          if not ok then state_error(err);sync_close(err);return true end
          s.room.unread=s.state.unread
          if s.state.watermark>remote then request('FPUT',result.revision,ReadState.encode(s.state.watermark,s.state.generation))
          else sync_close();p.sync_status=nil end
        else sync_close();p.sync_status=nil end
      else s.result=FileSync.parse(line) end
    end
    return true
  end
  local function sync_tick(now)
    if p.file_sync then
      if now>p.file_sync.deadline then sync_close('file sync timeout; retry by GET') end
      return
    end
    if p.sync_disabled or not chat.ctrl_up or not chat.registered or chat.auth_failed or now<(p.sync_at or 0) then return end
    p.sync_at=now+1
    local ids={}
    for id,r in pairs(chat.rooms) do if r.read_state and not r.loading_state and not r.denied then ids[#ids+1]=id end end
    table.sort(ids)
    -- Reserve alternating slots for read-state/folders. Settings can also
    -- synchronize an identity with no readable rooms or a send-only chat.
    if p.settings_hooks and chat.identity_confirmed and now>=(p.settings_at or 0) and not p.settings_yield then
      local root=p:settings_root()
      if not root then return end
      local first,room
      for id,r in pairs(chat.rooms) do
        if valid(id) and (r.read_state or p.subscriptions[id]) then
          if not first or id<first then first=id end
          if id>(p.settings_last or '') and (not room or id<room) then room=id end
        end
      end
      room=room or first
      p.settings_last=room
      if room then
        local dir=root..'/rooms/'..room
        local info=system.get_file_info(dir)
        if not info or info.type~='dir' or p:directory(room)~=dir then room=nil end
      end
      local c=cooloo.net.connect(chat.host,chat.port)
      if not c then return end
      p.settings_at=now+3;p.settings_yield=#ids>0
      p.file_sync={conn=c,settings=root,settings_room=room,identity=chat.identity(),
        server=cooloo.net.fp(chat.ctrl),deadline=now+20,phase='connecting'}
      return
    end
    p.settings_yield=nil
    if #ids==0 then return end
    local id=ids[1]
    for _,v in ipairs(ids) do if v>(p.sync_last or '') then id=v;break end end
    p.sync_last=id
    local r=chat.rooms[id];local c=cooloo.net.connect(chat.host,chat.port)
    if not c then return end
    r.sync_turn=not r.sync_turn
    p.file_sync={conn=c,room=r,state=r.read_state,folders=r.sync_turn and system.make_dir~=nil,
      path=r.generation and ('read/'..r.generation..'/read-state.json') or ('rooms/'..id..'/read-state.json'),
      identity=chat.identity(),server=cooloo.net.fp(chat.ctrl),deadline=now+20,phase='connecting'}
  end
  local function process(e)
    if e.type=='net_closed' then p.health[e.conn]=nil end
    if e.type=='net_ready' then p.health[e.conn]={received=p.clock(),ping_at=p.clock()} end
    if e.type=='net_line' and p.health[e.conn] then
      local h=p.health[e.conn];h.received=p.clock()
      if e.line=='PONG' then h.waiting=nil;return end
    end
    local room=chat.by_conn[e.conn]
    if room and room.generation_wait and e.type=='net_line' then
      local wait=room.generation_wait
      local id,generation=e.line:match('^STREAM ([0-9a-f]+) ([0-9a-f]+)$')
      if id==room.name and generation and #generation==64 then
        room.generation_wait=nil;room.generation=generation
        job('generation',room,0,generation,function(ok,_,changed)
          if room.conn~=e.conn then return end
          if not ok then wait.done(false,{},-1);return end
          if changed==1 then threadcache:reset(room.name);room.buf={};room.ends={};room.newest_end=0;room.read_state=nil;room.revision=(room.revision or 0)+1 end
          load_cache(room,wait.done)
        end)
      elseif e.line:match('^ERR unknown%-command ') then
        room.generation_wait=nil;load_cache(room,wait.done)
      elseif e.line:match('^ERR ') then room.generation_wait=nil;wait.done(false,{},-1) end
      return
    end
    if sync_event(e) then return end
    local s=p.sending
    if s and e.conn==s.conn then
      if e.type=='net_ready' then
        s.phase='as';cooloo.net.send(s.conn,'AS '..chat.identity()..'\n')
      elseif e.type=='net_line' then
        if s.phase=='as' and e.line=='OK' then s.phase='ready'
        elseif s.phase=='sent' and e.line:match('^OK %d+ '..s.uuid..' %d+$') then
          p.permissions[s.room]={write_verified=true};finish('sent',e.line)
        elseif e.line:match('^ERR ') then
          if e.line:match('^ERR forbidden') then p.permissions[s.room]={write_denied=true,reason=e.line} end
          finish('rejected',e.line)
        end
      elseif e.type=='net_closed' then finish(s.phase=='sent' and 'unknown' or 'rejected',e.reason)
      elseif e.type=='net_tofu' then p.trust[e.conn]=e.fp end
      if p.sending and s.phase=='ready' then
        s.phase='sent'
        if not cooloo.net.send(s.conn,('SEND %s %s %d\n'):format(s.room,s.uuid,#s.text)..s.text) then
          finish('unknown','transport write failed; do not blindly retry')
        end
      end
      return
    end
    if e.conn~=chat.ctrl and not chat.by_conn[e.conn] and not (chat.sent_conns or {})[e.conn] then return end
    if e.type=='net_ready' then chat.on_ready(e.conn,e.nick)
    elseif e.type=='net_line' then
      local sent=(chat.sent_conns or {})[e.conn]
      chat.on_line(e.conn,e.line)
      -- SENT completion closes locally, without a net_closed event. Retire
      -- its health record here so idle polling cannot grow with past queries.
      if sent and not (chat.sent_conns or {})[e.conn] then p.health[e.conn]=nil end
    elseif e.type=='net_closed' then
      p.trust[e.conn]=nil;p.blocked[e.conn]=nil;p.deferred[e.conn]=nil
      chat.on_closed(e.conn,e.reason)
    elseif e.type=='net_tofu' then p.trust[e.conn]=e.fp end
  end
  function p:poll(events)
    if self.closed then return end
    if chat.ctrl_up and chat.identity_confirmed then
      namecache:bind(p:settings_root())
    end
    if chat.ctrl_up and chat.registered and not chat.auth_failed and chat.ctrl then
      namecache:flush(self.clock(),function(id) return cooloo.net.send(chat.ctrl,'META '..id..'\n') end)
    end
    for _,result in ipairs(cooloo.cache_async.poll()) do
      local j=self.jobs[result.id];self.jobs[result.id]=nil
      if j and j.epoch==self.epoch then j.callback(result.ok,result.records,result.offset) end
    end
    -- Drain at most one cached frame's deferred lines per stream; a durable
    -- append pauses the stream again. END/FOLLOW cannot overtake persistence.
    for c,q in pairs(self.deferred) do
      local q=self.deferred[c] or {}
      while not self.blocked[c] and #q>0 do process(table.remove(q,1)) end
      if #q==0 then self.deferred[c]=nil end
    end
    for _,e in ipairs(events or {}) do
      if e.type:match('^net_') then
        if self.blocked[e.conn] and e.type~='net_closed' then
          local q=self.deferred[e.conn] or {};self.deferred[e.conn]=q;q[#q+1]=e
        else process(e) end
      end
    end
    if self.sending and self.clock()>self.sending.deadline then
      finish(self.sending.phase=='sent' and 'unknown' or 'rejected','request timed out; no automatic resend')
    end
    local now=self.clock()
    for _,room in pairs(chat.rooms) do
      if room.generation_wait and now>room.generation_wait.deadline then
        local wait=room.generation_wait;room.generation_wait=nil;wait.done(false,{},-1)
      end
    end
    sync_tick(now)
    if chat.ctrl_up and chat.registered and not chat.read_denied and
        now-(chat.rooms_requested_at or -5)>=5 then chat.refresh_rooms() end
    if chat.rooms_pending and now-(chat.rooms_requested_at or now)>30 then
      local c=chat.ctrl;cooloo.net.close(c);process{type='net_closed',conn=c,reason='room refresh timed out'}
    end
    -- PONG is a protocol line, never inserted inside a MSG record. Cache
    -- backpressure delays processing it, so do not time out a paused stream.
    for c,h in pairs(self.health) do
      local r=chat.by_conn[c]
      local ready=(c==chat.ctrl and chat.ctrl_up) or (r and r.following)
      if (chat.sent_conns or {})[c] and now-h.received>=60 then
        cooloo.net.close(c);process{type='net_closed',conn=c,reason='sent history timed out'}
      elseif ready and (self.blocked[c] or self.deferred[c]) then
        if h.waiting then h.waiting=now end
      elseif ready then
        if h.waiting and now-h.waiting>=60 then
          cooloo.net.close(c);process{type='net_closed',conn=c,reason='heartbeat timed out'}
        elseif not h.waiting and now-h.ping_at>=30 then
          cooloo.net.send(c,'PING\n');h.ping_at=now;h.waiting=now
        end
      end
    end
    if now>=(self.sent_refresh_at or 0) and not next(chat.sent_conns or {}) then
      self.sent_refresh_at=now+5
      chat.sent_seen={}
      local inbox=chat.rooms[chat.identity()]
      if inbox and inbox.following then chat.fetch_sent(inbox) end
    end
    -- One bounded background subscription per listed conversation, admitted
    -- incrementally, including rooms whose last view was closed.
    if chat.rooms_loaded and not chat.read_denied then
      self.suppressed=self.suppressed or {}
      for _,id in ipairs(chat.order) do
        if not self.subscriptions[id] and not self.suppressed[id] then self.subscriptions[id]=now;break end
      end
    end
    for id,stamp in pairs(self.subscriptions) do
      local r=chat.rooms[id]
      if id~=self.selected and now-stamp>=5 and r and r.phase=='following' then
        self.subscriptions[id]=now
        if r.lease_started and now-r.lease_started>=5 then r.lease_started=now end
      end
    end
    if now>=(self.retry_at or 0) then
      self.retry_at=now+2
      if not chat.auth_failed and not chat.ctrl then chat.connect_ctrl() end
      self:schedule()
    end
    local d=self:diagnostics()
    self.status=(self.read_error or self.sync_status or self.history_status or '')..' '..chat.status..
      ' | '..d.phase..(d.cache_pending and ' (persisting)' or '')
    if chat.read_denied then self.status=self.status..' | read denied; explicit destination may still allow send' end
    if not chat.registered and chat.ctrl_up then self.status=self.status..' | Workspace: Register' end
    if next(self.trust) then self.status='Trust required: Workspace: Trust Server' end
    self.identity_label='effective '..tostring(chat.identity())..' / login '..tostring(cooloo.public_id())
    if chat.ctrl_up and chat.identity_confirmed then
      namecache:bind(p:settings_root())
      namecache:save()
    end
  end
  function p:trust_server()
    for c,fp in pairs(self.trust) do
      if system.show_confirm_dialog('Trust server?', 'Verify fingerprint before trusting:\n'..fp) then cooloo.net.trust(c)
      else cooloo.net.close(c);process{type='net_closed',conn=c,reason='trust declined'} end
      self.trust[c]=nil
    end
  end
  function p:register(nick)
    if #nick<1 or #nick>64 or nick:find('[\r\n%z]') or not utf8.len(nick) then return false,'invalid nickname' end
    if not chat.ctrl_up then return false,'not connected' end
    chat.register(nick);return true
  end
  local function reset()
    threadcache:reset()
    sync_close();p.sync_disabled=nil;p.sync_at=nil;p.sync_last=nil;p.sync_status=nil
    p.settings_server=nil;p.settings_at=nil;p.settings_last=nil;p.settings_yield=nil
    if p.sending then finish(p.sending.phase=='sent' and 'unknown' or 'rejected','connection reset') end
    p.epoch=p.epoch+1;p.jobs={};p.blocked={};p.deferred={};p.trust={};p.health={};p.permissions={};p.history_status=nil
    p.sent_refresh_at=nil
    for _,r in pairs(chat.rooms) do r.history_pending=false;r.metadata_requested=false;r.lease_started=nil end
  end
  function p:identity(id)
    if id and (#id~=64 or not id:match('^[0-9a-f]+$')) then return false end
    reset();namecache:reset();self.read_error=nil;self.attention_serial=0
    self.deliveries={};self.subscriptions={};self.suppressed={};self.selected=nil;chat.subscriptions={}
    return chat.use_identity(id)
  end
  function p:reconnect() reset();namecache:on_disconnect();self.read_error=nil;chat.reconnect();self:schedule() end
  function p:close()
    namecache:save()
    reset();chat.close_all();self.closed=true;self.subscriptions={};chat.subscriptions={}
  end
  return p
end
return M
