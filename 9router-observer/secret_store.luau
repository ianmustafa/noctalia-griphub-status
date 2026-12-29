-- Optional OS keyring persistence through secret-tool (libsecret).
-- Entries use an Observer-only service name and a server-scoped attribute so
-- credentials are never shared with other plugins or other servers.

local M = {}

local SERVICE_NAME = "9router-observer"
local LOOKUP_TIMEOUT_MS = 5000
local STORE_TIMEOUT_MS = 10000
local ERASE_TIMEOUT_MS = 5000

-- Noctalia strips trailing CR/LF from captured stdout (and secret-tool adds a
-- newline of its own), so lookup frames the raw bytes as lowercase hex with a
-- fixed-width exit-code footer. The secret travels only through the subprocess
-- pipe; the scope is passed as a positional argv value.
local LOOKUP_FOOTER_LEN = 9
local LOOKUP_SCRIPT = '{ secret-tool lookup service "' .. SERVICE_NAME
  .. '" server "$1"; rc=$?; printf "__RC__%03d" "$rc"; } | od -An -v -tx1'

local function decodeHex(hex)
  if type(hex) ~= "string" or hex == "" or #hex % 2 ~= 0
    or hex:find("[^0-9a-fA-F]") ~= nil then
    return nil
  end
  return (hex:gsub("%x%x", function(pair)
    return string.char(tonumber(pair, 16))
  end))
end

local function trimTrailingNewline(value)
  local result = value:gsub("\n$", "")
  result = result:gsub("\r$", "")
  return result
end

local function gvariantString(value)
  local escaped = tostring(value or "")
  escaped = escaped:gsub("\\", "\\\\")
  escaped = escaped:gsub("'", "\\'")
  escaped = escaped:gsub("\r", "\\r")
  escaped = escaped:gsub("\n", "\\n")
  return "'" .. escaped .. "'"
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
    local argv = { "sh", "-c", LOOKUP_SCRIPT, "sh", scope }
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
      if tonumber(result.exitCode) ~= 0 then
        deliver({ ok = false, error = "unavailable" })
        return
      end
      local stdout = type(result.stdout) == "string" and result.stdout or ""
      local decoded = decodeHex(stdout:gsub("%s+", ""))
      if decoded == nil or #decoded < LOOKUP_FOOTER_LEN then
        deliver({ ok = false, error = "unavailable" })
        return
      end
      local footer = decoded:sub(-LOOKUP_FOOTER_LEN)
      local rcText = footer:match("^__RC__(%d%d%d)$")
      local rc = rcText ~= nil and tonumber(rcText) or nil
      if rc == nil then
        deliver({ ok = false, error = "unavailable" })
        return
      end
      local rawSecret = decoded:sub(1, -LOOKUP_FOOTER_LEN - 1)
      local stderrText = type(result.stderr) == "string" and result.stderr or ""
      if rc == 1 then
        if rawSecret == "" and stderrText == "" then
          deliver({ ok = true, secret = nil })
        else
          deliver({ ok = false, error = "unavailable" })
        end
        return
      end
      if rc ~= 0 then
        deliver({ ok = false, error = "unavailable" })
        return
      end
      local secret = rawSecret
      -- Strip only the single newline secret-tool itself appends; any trailing
      -- newlines/CR that belong to the stored password remain intact.
      if secret:sub(-1) == "\n" then secret = secret:sub(1, -2) end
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
    local function confirmAbsent()
      -- secret-tool clear can exit 0 while leaving locked matches, and exit 1
      -- is ambiguous. Query only item metadata through Secret Service
      -- SearchItems so neither secret values nor secret-tool search --all
      -- output are involved. Require a bounded, successful, exactly-empty
      -- unlocked+locked result; anything else stays fail-closed.
      local attributes = "{'service':" .. gvariantString(SERVICE_NAME)
        .. ",'server':" .. gvariantString(scope) .. "}"
      local queryArgv = {
        "gdbus", "call", "--session",
        "--dest", "org.freedesktop.secrets",
        "--object-path", "/org/freedesktop/secrets",
        "--method", "org.freedesktop.Secret.Service.SearchItems",
        attributes,
      }
      local settled = false
      local function settle(result)
        if settled then return end
        settled = true
        deliver(result)
      end
      local queryOk, queryAccepted = pcall(run, queryArgv, function(queryResult)
        if type(queryResult) ~= "table" or queryResult.timedOut == true then
          settle({ ok = false, error = "unavailable" })
          return
        end
        if tonumber(queryResult.exitCode) ~= 0 then
          settle({ ok = false, error = "unavailable" })
          return
        end
        local stdout = type(queryResult.stdout) == "string" and queryResult.stdout or ""
        local trimmed = stdout:match("^%s*(.-)%s*$")
        if trimmed == "(@ao [], @ao [])" then
          settle({ ok = true })
        else
          settle({ ok = false, error = "unavailable" })
        end
      end, LOOKUP_TIMEOUT_MS)
      if (not queryOk or queryAccepted == false) and not settled then
        settle({ ok = false, error = "unavailable" })
      end
    end

    local ok, accepted = pcall(run, argv, function(result)
      if type(result) ~= "table" or result.timedOut == true then
        deliver({ ok = false, error = "unavailable" })
        return
      end
      local exitCode = tonumber(result.exitCode)
      if exitCode == 0 or exitCode == 1 then
        confirmAbsent()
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
