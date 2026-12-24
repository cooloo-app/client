local core=require 'core'
local command=require 'core.command'
local json=require 'core.state_json'
local M={}

function M.install()
  local state={running=false,check_only=false,stdout={},stderr={}}

  local function start_task(check_only)
    if state.running then
      core.error('Update already in progress')
      return
    end
    if not (cooloo and cooloo.runtime and cooloo.runtime.upgrade_start) then
      core.error('Self-update is unavailable in this build')
      return
    end
    local ok,err=cooloo.runtime.upgrade_start(check_only)
    if not ok then
      core.error('Update failed to start: %s',err or 'unknown error')
      return
    end
    state.running=true
    state.check_only=check_only
    state.stdout={}
    state.stderr={}
    core.log(check_only and 'Checking for updates...' or 'Downloading update...')
  end

  command.add(nil,{
    ['app:check-for-updates']=function() start_task(true) end,
    ['app:upgrade']=function() start_task(false) end,
  })

  return {
    poll=function()
      if not state.running then return end
      if not (cooloo and cooloo.runtime and cooloo.runtime.upgrade_poll) then
        state.running=false
        return
      end
      local result=cooloo.runtime.upgrade_poll()
      if result.stdout and #result.stdout>0 then state.stdout[#state.stdout+1]=result.stdout end
      if result.stderr and #result.stderr>0 then state.stderr[#state.stderr+1]=result.stderr end
      if result.exitcode==nil then return end
      state.running=false
      local raw=table.concat(state.stdout)
      local parsed
      for line in raw:gmatch('[^\r\n]+') do
        local ok,obj=pcall(json.decode,line)
        if ok and type(obj)=='table' then parsed=obj;break end
      end
      if parsed and parsed.type=='result' then
        if parsed.updated then
          core.log('Upgraded cooloo to %s. Restart cooloo to use the new version.',parsed.tag or parsed.latest_version or 'latest')
        elseif parsed.update_available then
          core.log('Update available: %s -> %s (run App: Upgrade)',parsed.current_version or '',parsed.tag or parsed.latest_version or '')
        else
          core.log('cooloo %s is up to date',parsed.current_version or '')
        end
        return
      end
      if parsed and parsed.type=='error' then
        core.error('Update failed: %s',parsed.message or parsed.code or 'unknown error')
        return
      end
      local err=result.output_error or table.concat(state.stderr):gsub('^%s+',''):gsub('%s+$','')
      core.error('Update failed%s',#err>0 and (': '..err) or (' (exit '..tostring(result.exitcode)..')'))
    end,
  }
end

return M
