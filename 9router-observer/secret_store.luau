-- Optional OS keyring persistence through secret-tool (libsecret).
-- Entries use an Observer-only service name and a server-scoped attribute so
-- credentials are never shared with other plugins or other servers.

local M = {}

local SERVICE_NAME = "9router-observer"
local LOOKUP_TIMEOUT_MS = 5000
local STORE_TIMEOUT_MS = 10000
local ERASE_TIMEOUT_MS = 5000

local function trimTrailingNewline(value)
  local result = value:gsub("\n$", "")
  result = result:gsub("\r$", "")
  return result
end

function M.new(adapters)
  adapters = adapters or {}
  local run = adapters.run
  local writeFile = adapters.writeFile
  local removeFile = adapters.removeFile
  local dataDir = adapters.dataDir
  local clock = adapters.clock or adapters.now
  local counter = 0

  local self = { _methods_use_colon = true }

  local function now()
    if type(clock) == "function" then
      local ok, value = pcall(clock)
      if ok and type(value) == "number" then return value end
    end
    return os.time()
  end

  function self:load(scope, callback)
    local function finish(result)
      if type(callback) == "function" then callback(result) end
    end
    if type(scope) ~= "string" or scope == "" or type(run) ~= "function" then
      finish({ ok = false, error = "unavailable" })
      return false
    end
    local argv = { "secret-tool", "lookup", "service", SERVICE_NAME, "server", scope }
    local delivered = false
    local function deliver(result)
      if delivered then return end
      delivered = true
      finish(result)
    end
    local ok, accepted = pcall(run, argv, function(result)
      if type(result) ~= "table" or result.timedOut == true then
        deliver({ ok = false, error = "unavailable" })
        return
      end
      local exitCode = tonumber(result.exitCode)
      if exitCode == 1 then
        -- secret-tool uses exit 1 both for a missing item and for errors.
        -- Verified libsecret 0.21.8.2 behavior: a clean missing entry writes
        -- nothing to stdout or stderr; D-Bus/service failures print an error
        -- to stderr and return 1. Keep stderr private and fail closed on any
        -- output so execution errors retry instead of looking like absence.
        local cleanStdout = result.stdout == nil or result.stdout == ""
        local cleanStderr = result.stderr == nil or result.stderr == ""
        if cleanStdout and cleanStderr then
          deliver({ ok = true, secret = nil })
        else
          deliver({ ok = false, error = "unavailable" })
        end
        return
      end
      if exitCode ~= 0 then
        deliver({ ok = false, error = "unavailable" })
        return
      end
      local stdout = type(result.stdout) == "string" and result.stdout or ""
      local secret = trimTrailingNewline(stdout)
      if secret == "" then
        deliver({ ok = true, secret = nil })
        return
      end
      deliver({ ok = true, secret = secret })
    end, LOOKUP_TIMEOUT_MS)
    if not ok or accepted ~= true then
      deliver({ ok = false, error = "unavailable" })
      return false
    end
    return true
  end

  function self:store(scope, secret, callback)
    local function finish(result)
      if type(callback) == "function" then callback(result) end
    end
    if type(scope) ~= "string" or scope == "" or type(secret) ~= "string" or secret == ""
      or type(run) ~= "function" or type(writeFile) ~= "function"
      or type(removeFile) ~= "function" or type(dataDir) ~= "string" or dataDir == "" then
      finish({ ok = false, error = "unavailable" })
      return false
    end

    counter = counter + 1
    local path = dataDir .. "/.secret-" .. tostring(now()) .. "-" .. tostring(counter)
    local written = writeFile(path, secret)
    if not written then
      finish({ ok = false, error = "unavailable" })
      return false
    end

    local removed = false
    local function cleanup()
      if removed then return end
      removed = true
      pcall(removeFile, path)
    end

    local label = "9Router Observer password (" .. scope .. ")"
    local script = 'cleanup() { rm -f -- "$3"; }; '
      .. 'trap cleanup EXIT HUP INT TERM; '
      .. 'secret-tool store --label "$1" service "' .. SERVICE_NAME .. '" server "$2" < "$3"; '
      .. 'rc=$?; cleanup; trap - EXIT HUP INT TERM; exit $rc'
    local argv = { "sh", "-c", script, "sh", label, scope, path }

    local delivered = false
    local ok, accepted = pcall(run, argv, function(result)
      if delivered then return end
      delivered = true
      cleanup()
      if type(result) == "table" and result.timedOut ~= true and tonumber(result.exitCode) == 0 then
        finish({ ok = true })
      else
        finish({ ok = false, error = "unavailable" })
      end
    end, STORE_TIMEOUT_MS)
    if not ok or accepted ~= true then
      cleanup()
      if not delivered then
        delivered = true
        finish({ ok = false, error = "unavailable" })
      end
      return false
    end
    return true
  end

  function self:erase(scope, callback)
    local function finish(result)
      if type(callback) == "function" then callback(result) end
    end
    if type(scope) ~= "string" or scope == "" or type(run) ~= "function" then
      finish({ ok = false, error = "unavailable" })
      return false
    end
    local argv = { "secret-tool", "clear", "service", SERVICE_NAME, "server", scope }
    local delivered = false
    local function deliver(result)
      if delivered then return end
      delivered = true
      finish(result)
    end
    local function confirmAbsentWithSearch()
      local searchArgv = { "secret-tool", "search", "--all", "service", SERVICE_NAME, "server", scope }
      local settled = false
      local function settle(result)
        if settled then return end
        settled = true
        deliver(result)
      end
      local searchOk, searchAccepted = pcall(run, searchArgv, function(searchResult)
        if type(searchResult) ~= "table" or searchResult.timedOut == true then
          settle({ ok = false, error = "unavailable" })
          return
        end
        if tonumber(searchResult.exitCode) ~= 0 then
          settle({ ok = false, error = "unavailable" })
          return
        end
        local stdout = type(searchResult.stdout) == "string" and searchResult.stdout or ""
        if stdout:match("^%s*$") then
          settle({ ok = true })
        else
          settle({ ok = false, error = "unavailable" })
        end
      end, LOOKUP_TIMEOUT_MS)
      if (not searchOk or searchAccepted == false) and not settled then
        settle({ ok = false, error = "unavailable" })
      end
    end

    local ok, accepted = pcall(run, argv, function(result)
      if type(result) ~= "table" or result.timedOut == true then
        deliver({ ok = false, error = "unavailable" })
        return
      end
      local exitCode = tonumber(result.exitCode)
      if exitCode == 0 then
        deliver({ ok = true })
      elseif exitCode == 1 then
        -- secret-tool clear exits 1 for both an already-absent item and
        -- locked/unavailable Secret Service. Confirm true absence with a
        -- read-only query; if that cannot reliably confirm empty output, stay
        -- fail-safe and do not infer absence from clear alone.
        confirmAbsentWithSearch()
      else
        deliver({ ok = false, error = "unavailable" })
      end
    end, ERASE_TIMEOUT_MS)
    if not ok or accepted ~= true then
      deliver({ ok = false, error = "unavailable" })
      return false
    end
    return true
  end

  return self
end

M.SERVICE_NAME = SERVICE_NAME
return M
