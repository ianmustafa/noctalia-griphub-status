-- Password login for 9Router via curl so Set-Cookie headers can be captured.
-- The password is written only to an owner-only temp file under the plugin's
-- data directory and is never placed in argv, state, logs, or user-facing text.

local M = {}

local LOGIN_TIMEOUT_MS = 20000
local LOGIN_TEMP_TTL_SECONDS = (LOGIN_TIMEOUT_MS / 1000) + 1
local ORPHAN_AGE_SECONDS = 60
local CURL_MAX_TIME_SECONDS = "15"

local function validAuthority(authority)
  if type(authority) ~= "string" or authority == "" then return false end
  if authority:find("[%s%c]") or authority:find("@", 1, true)
    or authority:find(",", 1, true) or authority:find("\\", 1, true) then
    return false
  end
  if authority:sub(1, 1) == "[" then
    local closeAt = authority:find("]", 2, true)
    if closeAt == nil then return false end
    local host = authority:sub(2, closeAt - 1)
    if host == "" or host:find(":", 1, true) == nil
      or host:find("[^%x:%.]") then
      return false
    end
    local rest = authority:sub(closeAt + 1)
    if rest ~= "" then
      local port = rest:match("^:(%d+)$")
      if port == nil then return false end
      local number = tonumber(port)
      if number == nil or number <= 0 or number > 65535 then return false end
    end
    return true
  end
  if authority:find("[%[%]{}]") then return false end
  local host, port = authority:match("^([^:]+):(%d+)$")
  if host == nil then
    if authority:find(":", 1, true) then return false end
    host = authority
  else
    local number = tonumber(port)
    if number == nil or number <= 0 or number > 65535 then return false end
  end
  return host ~= "" and host:find("[^%w%.%-_]") == nil
end

local function validLoginBaseUrl(baseUrl)
  if type(baseUrl) ~= "string" or baseUrl == "" then return false end
  if baseUrl:find("[%s%c]") or baseUrl:find("\\", 1, true)
    or baseUrl:find("?", 1, true) or baseUrl:find("#", 1, true) then
    return false
  end
  local scheme, rest = baseUrl:match("^(%a[%w+%-%.]*)://(.*)$")
  if scheme == nil or rest == nil or rest == "" then return false end
  scheme = scheme:lower()
  if scheme ~= "http" and scheme ~= "https" then return false end
  local authority = rest:match("^([^/]+)")
  if authority == nil then return false end
  return validAuthority(authority)
end
local MONTHS = {
  Jan = 1, Feb = 2, Mar = 3, Apr = 4, May = 5, Jun = 6,
  Jul = 7, Aug = 8, Sep = 9, Oct = 10, Nov = 11, Dec = 12,
}

local function jsonString(value)
  local escaped = tostring(value)
  escaped = escaped:gsub("\\", "\\\\")
  escaped = escaped:gsub('"', '\\"')
  escaped = escaped:gsub("\n", "\\n")
  escaped = escaped:gsub("\r", "\\r")
  escaped = escaped:gsub("\t", "\\t")
  escaped = escaped:gsub("[%z\1-\8\11\12\14-\31]", function(char)
    return string.format("\\u%04x", string.byte(char))
  end)
  return '"' .. escaped .. '"'
end

local function parseResponse(stdout)
  local status = nil
  local inBody = false
  local authCookie, sessionCookie = nil, nil
  local retryAfter = nil
  local bodyLines = {}

  for rawLine in (stdout .. "\n"):gmatch("(.-)\n") do
    local line = rawLine:gsub("\r$", "")
    if line:sub(1, 5) == "HTTP/" then
      local code = line:match("^HTTP/[%d%.]+%s+(%d+)") or line:match("^HTTP/%d+%s+(%d+)")
      if code then
        status = tonumber(code)
        inBody = false
        authCookie, sessionCookie = nil, nil
        retryAfter = nil
        bodyLines = {}
      end
    elseif not inBody then
      if line == "" and status ~= nil then
        inBody = true
      else
        local lower = line:lower()
        if lower:sub(1, 11) == "set-cookie:" then
          local pair = line:sub(12):match("^%s*([^;]+)")
          if pair then
            pair = pair:match("^%s*(.-)%s*$")
            local name, value = pair:match("^([^=]+)=(.*)$")
            if name ~= nil and name ~= "" and value ~= nil and value ~= "" then
              local lowerName = name:lower()
              if lowerName == "auth_token" then
                authCookie = pair
              elseif lowerName == "session" then
                sessionCookie = pair
              end
            end
          end
        elseif lower:sub(1, 12) == "retry-after:" then
          retryAfter = line:sub(13):match("^%s*(.-)%s*$")
        end
      end
    else
      bodyLines[#bodyLines + 1] = line
    end
  end

  return status, authCookie or sessionCookie, table.concat(bodyLines, "\n"), retryAfter
end

local function daysFromCivil(year, month, day)
  if month <= 2 then year = year - 1 end
  local era = math.floor(year / 400)
  local yearOfEra = year - era * 400
  local monthShift = month > 2 and -3 or 9
  local dayOfYear = math.floor((153 * (month + monthShift) + 2) / 5) + day - 1
  local dayOfEra = yearOfEra * 365 + math.floor(yearOfEra / 4)
    - math.floor(yearOfEra / 100) + dayOfYear
  return era * 146097 + dayOfEra - 719468
end

local function parseRetryAfterValue(value, currentTime)
  if type(value) ~= "string" then return nil end
  local trimmed = value:match("^%s*(.-)%s*$")
  if trimmed == "" then return nil end
  local seconds = tonumber(trimmed)
  if seconds ~= nil and seconds == seconds and seconds >= 0 and seconds < math.huge then
    return math.min(seconds, 3600)
  end
  local day, monthName, year, hour, minute, second = trimmed:match(
    "^%a+,%s+(%d+)%s+(%a+)%s+(%d+)%s+(%d+):(%d+):(%d+)%s+GMT$"
  )
  local month = monthName and MONTHS[monthName:sub(1, 1):upper() .. monthName:sub(2):lower()] or nil
  if day == nil or month == nil then return nil end
  local epoch = daysFromCivil(tonumber(year), month, tonumber(day)) * 86400
    + tonumber(hour) * 3600 + tonumber(minute) * 60 + tonumber(second)
  local current = tonumber(currentTime) or os.time()
  local delta = epoch - current
  if delta < 0 then delta = 0 end
  return math.min(delta, 3600)
end

local function parseBodyRetryAfter(body)
  if type(body) ~= "string" or body == "" then return nil end
  local match = body:match('"retryAfter"%s*:%s*(%d+)')
    or body:match('"retry_after"%s*:%s*(%d+)')
  if match ~= nil then
    return math.min(tonumber(match) or 0, 3600)
  end
  local millis = body:match('"retryAfterMs"%s*:%s*(%d+)')
    or body:match('"retry_after_ms"%s*:%s*(%d+)')
  if millis ~= nil then
    return math.min(math.ceil((tonumber(millis) or 0) / 1000), 3600)
  end
  return nil
end

local function classify(result, currentTime)
  if type(result) ~= "table" then
    return { outcome = "connection_error", reason = "Unable to reach 9Router" }
  end
  if result.timedOut == true then
    return { outcome = "connection_error", reason = "Login request timed out" }
  end
  if type(result.exitCode) ~= "number" or result.exitCode ~= 0 then
    return { outcome = "connection_error", reason = "Unable to reach 9Router" }
  end
  local stdout = type(result.stdout) == "string" and result.stdout or ""
  local status, cookie, body, retryAfterHeader = parseResponse(stdout)
  if status == nil then
    return { outcome = "connection_error", reason = "Unexpected response from 9Router" }
  end
  if status >= 200 and status < 300 then
    if cookie == nil or cookie == "" then
      return { outcome = "connection_error", reason = "Login response did not include a session cookie" }
    end
    return { outcome = "success", cookie = cookie }
  end
  if status == 401 then
    return { outcome = "rejected", reason = "Password rejected" }
  end
  if status == 403 then
    local lowerBody = body:lower()
    if body:find('"mustChangePassword"%s*:%s*true') or body:find('"mustchangepassword"%s*:%s*true') then
      return { outcome = "policy_denied", reason = "Change the default password on the 9Router host first" }
    end
    if lowerBody:find("tunnel", 1, true) and lowerBody:find("disabled", 1, true) then
      return { outcome = "policy_denied", reason = "Dashboard access through the tunnel is disabled on 9Router" }
    end
    return { outcome = "policy_denied", reason = "Login blocked by 9Router policy" }
  end
  if status == 429 then
    local retryAfter = parseRetryAfterValue(retryAfterHeader, currentTime)
    if retryAfter == nil then retryAfter = parseBodyRetryAfter(body) end
    return {
      outcome = "connection_error",
      reason = "Too many login attempts; try again later",
      rate_limited = true,
      retry_after = retryAfter,
    }
  end
  if status >= 300 and status < 400 then
    return { outcome = "connection_error", reason = "9Router redirected the login request" }
  end
  if status == 404 or status == 405 then
    return { outcome = "connection_error", reason = "9Router login endpoint was not found" }
  end
  if status >= 500 and status < 600 then
    return { outcome = "connection_error", reason = "9Router server error (HTTP " .. tostring(status) .. ")" }
  end
  if status >= 400 and status < 500 then
    return { outcome = "rejected", reason = "Login failed (HTTP " .. tostring(status) .. ")" }
  end
  return { outcome = "connection_error", reason = "Unexpected response from 9Router" }
end

function M.new(adapters)
  adapters = adapters or {}
  local run = adapters.run
  local writeFile = adapters.writeFile
  local removeFile = adapters.removeFile
  local fileExists = adapters.fileExists
  local allocateExclusive = adapters.allocateExclusive
  local listDir = adapters.listDir
  local fileInfo = adapters.fileInfo
  local dataDir = adapters.dataDir
  local clock = adapters.clock or adapters.now
  local pendingTemps = {}
  local counter = 0

  local self = {}

  local function now()
    if type(clock) == "function" then
      local ok, value = pcall(clock)
      if ok and type(value) == "number" then return value end
    end
    return os.time()
  end

  local function removeTempFile(temp)
    if temp == nil or temp.removed then return true end
    local ok, result = pcall(removeFile, temp.path)
    if ok and result ~= false then
      temp.removed = true
      pendingTemps[temp.path] = nil
      return true
    end
    if type(fileExists) == "function" then
      local okExists, exists = pcall(fileExists, temp.path)
      if okExists and exists == false then
        temp.removed = true
        pendingTemps[temp.path] = nil
        return true
      end
    end
    local current = now()
    if temp.expiresAt == nil or current < temp.expiresAt then
      temp.expiresAt = current
    end
    return false
  end

  local function safeToken(value)
    return (tostring(value or ""):gsub("[^%w]", ""))
  end

  local function makeInstanceToken()
    local clockPart = ""
    local okClock, clockValue = pcall(function()
      if type(os.clock) == "function" then return os.clock() end
      return 0
    end)
    if okClock then
      local numeric = tonumber(clockValue) or 0
      clockPart = tostring(math.floor(numeric * 1000000))
    end
    local token = safeToken(tostring({})) .. safeToken(clockPart) .. safeToken(now())
    if token == "" then token = "login" end
    if #token > 72 then token = token:sub(-72) end
    return token
  end

  local instanceToken = makeInstanceToken()

  local function allocateUniquePath()
    for _ = 1, 64 do
      counter = counter + 1
      local path = dataDir .. "/.login-" .. instanceToken .. "-" .. tostring(counter)
      local exists = false
      if type(fileExists) == "function" then
        local ok, value = pcall(fileExists, path)
        exists = ok and value == true
      end
      if not exists then return path end
    end
    return nil
  end

  function self:cleanupOrphans(currentTime)
    if type(listDir) ~= "function" or type(fileInfo) ~= "function" then return 0 end
    local current = tonumber(currentTime)
    if current == nil then current = now() end
    local okDir, entries = pcall(listDir, dataDir)
    if not okDir or type(entries) ~= "table" then return 0 end
    local removed = 0
    for _, name in ipairs(entries) do
      if type(name) == "string" and name:sub(1, 7) == ".login-" then
        local path = dataDir .. "/" .. name
        if pendingTemps[path] == nil then
          local okInfo, info = pcall(fileInfo, path)
          if okInfo and type(info) == "table" and info.isDir ~= true
            and type(info.mtime) == "number" and current - info.mtime >= ORPHAN_AGE_SECONDS then
            local temp = { path = path, expiresAt = current, removed = false }
            pendingTemps[path] = temp
            if removeTempFile(temp) then removed = removed + 1 end
          end
        end
      end
    end
    return removed
  end

  function self:cleanupExpired(currentTime)
    local current = tonumber(currentTime)
    if current == nil then current = now() end
    local pending = {}
    for _, temp in pairs(pendingTemps) do
      if current >= temp.expiresAt then pending[#pending + 1] = temp end
    end
    local removed = 0
    for _, temp in ipairs(pending) do
      if removeTempFile(temp) then removed = removed + 1 end
    end
    removed = removed + self:cleanupOrphans(current)
    return removed
  end

  function self:cleanupAll()
    local pending = {}
    for _, temp in pairs(pendingTemps) do pending[#pending + 1] = temp end
    local removed = 0
    for _, temp in ipairs(pending) do
      if removeTempFile(temp) then removed = removed + 1 end
    end
    return removed
  end

  function self:login(baseUrl, password, callback, isValid, getRateLimitDeadline)
    local delivered = false
    local function stillValid()
      if type(isValid) ~= "function" then return true end
      local ok, value = pcall(isValid)
      return ok and value == true
    end
    local function activeRateLimit()
      if type(getRateLimitDeadline) ~= "function" then return nil end
      local ok, value = pcall(getRateLimitDeadline)
      if not ok then return nil end
      local deadline = tonumber(value)
      if deadline == nil or deadline ~= deadline or deadline == math.huge then return nil end
      local current = now()
      if deadline <= current then return nil end
      return {
        deadline = deadline,
        retry_after = math.max(1, math.ceil(deadline - current)),
      }
    end
    local function finish(outcome)
      if delivered then return end
      delivered = true
      if type(callback) == "function" then callback(outcome) end
    end
    local function finishDeferred(defer)
      finish({
        outcome = "connection_error",
        reason = "Too many login attempts; try again later",
        rate_limited = true,
        retry_after = defer.retry_after,
        deferred = true,
      })
    end
    if not validLoginBaseUrl(baseUrl) or type(password) ~= "string" then
      finish({ outcome = "connection_error", reason = "Login could not be started" })
      return true
    end
    if type(run) ~= "function" or type(writeFile) ~= "function" or type(removeFile) ~= "function"
      or type(dataDir) ~= "string" or dataDir == "" then
      finish({ outcome = "connection_error", reason = "Login could not be started" })
      return true
    end

    if not stillValid() then
      finish({ outcome = "connection_error", reason = "Login cancelled" })
      return true
    end
    self:cleanupExpired()

    local payload = "{\"password\":" .. jsonString(password) .. "}"
    local allocationAttempts = 0

    local function releasePlaceholder(path, temp)
      local cleanupTemp = temp or { path = path, expiresAt = now(), removed = false }
      cleanupTemp.expiresAt = now()
      pendingTemps[path] = cleanupTemp
      removeTempFile(cleanupTemp)
    end

    local function launchCurl(path, temp)
      local function cleanup()
        removeTempFile(temp)
      end
      if not stillValid() then
        cleanup()
        finish({ outcome = "connection_error", reason = "Login cancelled" })
        return false
      end
      local defer = activeRateLimit()
      if defer ~= nil then
        cleanup()
        finishDeferred(defer)
        return false
      end
      local argv = {
        "curl", "--disable", "--globoff", "-s", "-i",
        "--max-time", CURL_MAX_TIME_SECONDS,
        "-X", "POST",
        baseUrl .. "/api/auth/login",
        "-H", "Content-Type: application/json",
        "--data-binary", "@" .. path,
      }
      local callbackDelivered = false
      local function onResult(result)
        if callbackDelivered then return end
        callbackDelivered = true
        cleanup()
        local classified = classify(result, now())
        if not stillValid() then
          if classified.rate_limited == true then
            -- Preserve only the generic classified rate-limit metadata so
            -- the controller can record a late 429 from this dispatched curl
            -- before a pending login resumes. Never expose response details.
            finish(classified)
          else
            finish({ outcome = "connection_error", reason = "Login cancelled" })
          end
          return
        end
        finish(classified)
      end
      local ok, accepted = pcall(run, argv, onResult, LOGIN_TIMEOUT_MS)
      if not ok or accepted ~= true then
        cleanup()
        if not callbackDelivered then
          callbackDelivered = true
          finish({ outcome = "connection_error", reason = "Could not start login request" })
        end
        return false
      end
      return true
    end

    local function writeAndLaunch(path, temp)
      if not stillValid() then
        releasePlaceholder(path, temp)
        finish({ outcome = "connection_error", reason = "Login cancelled" })
        return
      end
      local defer = activeRateLimit()
      if defer ~= nil then
        releasePlaceholder(path, temp)
        finishDeferred(defer)
        return
      end
      temp.expiresAt = now() + LOGIN_TEMP_TTL_SECONDS
      pendingTemps[path] = temp
      local writeOk, written = pcall(writeFile, path, payload)
      if not writeOk or not written then
        removeTempFile(temp)
        finish({ outcome = "connection_error", reason = "Could not prepare login request" })
        return
      end
      if not stillValid() then
        removeTempFile(temp)
        finish({ outcome = "connection_error", reason = "Login cancelled" })
        return
      end
      launchCurl(path, temp)
    end

    local tryAllocate
    tryAllocate = function()
      if not stillValid() then
        finish({ outcome = "connection_error", reason = "Login cancelled" })
        return
      end
      allocationAttempts = allocationAttempts + 1
      if allocationAttempts > 8 then
        finish({ outcome = "connection_error", reason = "Could not prepare login request" })
        return
      end
      local path = allocateUniquePath()
      if path == nil then
        finish({ outcome = "connection_error", reason = "Could not prepare login request" })
        return
      end
      local temp = {
        path = path,
        expiresAt = nil,
        removed = false,
      }
      if type(allocateExclusive) == "function" then
        local callbackFired = false
        local okCall, accepted = pcall(allocateExclusive, path, function(result)
          callbackFired = true
          local success = result == true
            or (type(result) == "table" and result.timedOut ~= true and tonumber(result.exitCode) == 0)
          if not stillValid() or delivered then
            if success then releasePlaceholder(path, temp) end
            if not delivered then
              finish({ outcome = "connection_error", reason = "Login cancelled" })
            end
            return
          end
          if success then
            writeAndLaunch(path, temp)
          elseif type(result) == "table" and result.timedOut == true then
            finish({ outcome = "connection_error", reason = "Could not prepare login request" })
          else
            tryAllocate()
          end
        end)
        if (not okCall or accepted == false) and not callbackFired then
          finish({ outcome = "connection_error", reason = "Could not prepare login request" })
        end
        return
      end
      writeAndLaunch(path, temp)
    end

    tryAllocate()
    return true
  end

  return self
end

M.classify = classify
M.parseResponse = parseResponse
M.LOGIN_TIMEOUT_MS = LOGIN_TIMEOUT_MS
M.LOGIN_TEMP_TTL_SECONDS = LOGIN_TEMP_TTL_SECONDS
return M
