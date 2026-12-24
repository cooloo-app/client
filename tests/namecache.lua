package.path='lua/editor/?.lua;lua/editor/?/init.lua;lua/?.lua;lua/?/init.lua;'..package.path
local NameCache=require 'adapters.cooloo.namecache'

local function make_id(n) return ('%064x'):format(n) end
local A,B,C,D=make_id(1),make_id(2),make_id(3),make_id(4)
local now=1000
local files,dirs={},{}

local nc=NameCache.new{
  clock=function() return now end,
  read_file=function(p) return files[p] end,
  write_file=function(p,v) files[p]=v; return true end,
  make_dir=function(d) dirs[d]=true; return true end,
  ttl=100, timeout=10, max_inflight=2, max_entries=3,
}

-- Initial resolve falls back to raw ID; invalid IDs are ignored.
assert(nc:resolve(A)==A and nc:revision()==0)
nc:observe('not-an-id')
nc:observe(A)
nc:observe(B)
nc:observe(C)
assert(nc:resolve(A)==A)

-- flush caps in-flight requests to max_inflight (2) in sorted order.
local sent={}
nc:flush(now, function(id) sent[#sent+1]=id; return true end)
assert(#sent==2 and sent[1]==A and sent[2]==B)

-- Subsequent flush while inflight sends nothing; A/B still inflight.
nc:observe(A)
nc:flush(now+5, function(id) sent[#sent+1]=id; return true end)
assert(#sent==2)

-- on_info updates name, bumps revision, clears inflight, and lets C flush.
nc:on_info(A, 'alice', now+5)
assert(nc:resolve(A)=='alice' and nc:revision()==1)
-- Unchanged nick on re-query does not bump revision.
nc:on_info(A, 'alice', now+6)
assert(nc:revision()==1)
-- Changed nick bumps revision.
nc:on_info(A, 'alice-2', now+7)
assert(nc:resolve(A)=='alice-2' and nc:revision()==2)

nc:flush(now+7, function(id) sent[#sent+1]=id; return true end)
assert(#sent==3 and sent[3]==C)

-- Disconnect moves in-flight (B, C) back to wanted and retries on next flush.
nc:on_disconnect()
local retry_sent={}
nc:flush(now+8, function(id) retry_sent[#retry_sent+1]=id; return true end)
assert(#retry_sent==2 and retry_sent[1]==B and retry_sent[2]==C)

-- Timeout + exponential backoff (5s first retry).
now=now+20
nc:flush(now, function(id) retry_sent[#retry_sent+1]=id; return true end)
assert(#retry_sent==2) -- backed off until now+5
now=now+5
nc:flush(now, function(id) retry_sent[#retry_sent+1]=id; return true end)
assert(#retry_sent==4 and retry_sent[3]==B and retry_sent[4]==C)

-- TTL expiration re-queues stale entries.
nc:on_info(B, 'bob', now)
nc:on_info(C, 'charlie', now)
nc:observe(A, now+50) -- 1075 - 1007 = 68 < 100: fresh
local ttl_sent={}
nc:flush(now+50, function(id) ttl_sent[#ttl_sent+1]=id; return true end)
assert(#ttl_sent==0)
nc:observe(A, now+200)
nc:flush(now+200, function(id) ttl_sent[#ttl_sent+1]=id; return true end)
assert(#ttl_sent==1 and ttl_sent[1]==A)

-- Persistence round-trip (bind + save) including UTF-8 nick and corrupt-line tolerance.
nc:on_info(B, '张三 (bob)', now+200)
nc:on_info(C, 'charlie', now+201)
nc:on_info(D, 'dave', now+202)
nc:bind('/tmp/cache/srv/self')
assert(nc:save())
assert(dirs['/tmp/cache/srv/self'])
assert(files['/tmp/cache/srv/self/names.v1'])

-- Inject a corrupt line and reload in a fresh NameCache instance; max_entries=3 keeps newest 3 (B, C, D).
files['/tmp/cache/srv/self/names.v1']=files['/tmp/cache/srv/self/names.v1']..'badline\nshort 123 nope\n'
local nc2=NameCache.new{
  clock=function() return now end,
  read_file=function(p) return files[p] end,
  write_file=function(p,v) files[p]=v; return true end,
  ttl=100,
}
nc2:bind('/tmp/cache/srv/self')
assert(nc2:resolve(B)=='张三 (bob)' and nc2:resolve(C)=='charlie' and nc2:resolve(D)=='dave')
assert(nc2:resolve(A)==A) -- evicted by max_entries=3 (oldest updated_at)
assert(nc2:revision()==1)

-- reset() clears entries and bumps revision.
local rev_before=nc2:revision()
nc2:reset()
assert(nc2:resolve(B)==B and nc2:revision()==rev_before+1)

-- Fractional float clock (like monotonic cooloo.time) must still persist valid integer timestamps.
local float_files={}
local nc_float=NameCache.new{
  clock=function() return 1700000000.75 end,
  read_file=function(p) return float_files[p] end,
  write_file=function(p,v) float_files[p]=v; return true end,
  make_dir=function() return true end,
}
nc_float:bind('/tmp/cache/float')
nc_float:observe(A)
local float_sent={}
nc_float:flush(nil, function(id) float_sent[#float_sent+1]=id; return true end)
assert(#float_sent==1 and float_sent[1]==A)
nc_float:on_info(A, 'float-nick')
assert(nc_float:save())
local nc_float_reload=NameCache.new{
  clock=function() return 1700000005.25 end,
  read_file=function(p) return float_files[p] end,
  write_file=function(p,v) float_files[p]=v; return true end,
}
nc_float_reload:bind('/tmp/cache/float')
assert(nc_float_reload:resolve(A)=='float-nick')

print('namecache: observe/resolve/flush/backoff/ttl/persistence/reset OK')
