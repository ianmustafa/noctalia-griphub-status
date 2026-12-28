-- Password login for 9Router via curl so Set-Cookie headers can be captured.
-- The password is written only to an owner-only temp file under the plugin's
-- data directory and is never placed in argv, state, logs, or user-facing text.

local M = {}

local LOGIN_TIMEOUT_MS = 20000
local CURL_MAX_TIME_SECONDS = "15"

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
  local bodyLines = {}

  for rawLine in (stdout .. "\n"):gmatch("(.-)\n") do
    local line = rawLine:gsub("\r$", "")
    if line:sub(1, 5) == "HTTP/" then
      local code = line:match("^HTTP/[%d%.]+%s+(%d+)") or line:match("^HTTP/%d+%s+(%d+)")
      if code then
        status = tonumber(code)
        inBody = false
        authCookie, sessionCookie = nil, nil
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
        end
      end
    else
      bodyLines[#bodyLines + 1] = line
    end
  end

  return status, authCookie or sessionCookie, table.concat(bodyLines, "\n")
end

local function classify(result)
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
  local status, cookie, body = parseResponse(stdout)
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
      return { outcome = "rejected", reason = "Change the default password on the 9Router host first" }
    end
    if lowerBody:find("tunnel", 1, true) and lowerBody:find("disabled", 1, true) then
      return { outcome = "rejected", reason = "Dashboard access through the tunnel is disabled on 9Router" }
    end
    return { outcome = "rejected", reason = "Login blocked by 9Router" }
  end
  if status == 429 then
    return { outcome = "rejected", reason = "Too many login attempts; try again later" }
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
  local dataDir = adapters.dataDir
  local clock = adapters.clock or adapters.now
  local counter = 0

  local self = {}

  local function now()
    if type(clock) == "function" then
      local ok, value = pcall(clock)
      if ok and type(value) == "number" then return value end
    end
    return os.time()
  end

  function self:login(baseUrl, password, callback)
    local function finish(outcome)
      if type(callback) == "function" then callback(outcome) end
    end
    if type(baseUrl) ~= "string" or baseUrl == "" or type(password) ~= "string" then
      finish({ outcome = "connection_error", reason = "Login could not be started" })
      return true
    end
    if type(run) ~= "function" or type(writeFile) ~= "function" or type(removeFile) ~= "function"
      or type(dataDir) ~= "string" or dataDir == "" then
      finish({ outcome = "connection_error", reason = "Login could not be started" })
      return true
    end

    counter = counter + 1
    local path = dataDir .. "/.login-" .. tostring(now()) .. "-" .. tostring(counter)
    local payload = "{\"password\":" .. jsonString(password) .. "}"
    local written = writeFile(path, payload)
    if not written then
      finish({ outcome = "connection_error", reason = "Could not prepare login request" })
      return true
    end

    local removed = false
    local function cleanup()
      if removed then return end
      removed = true
      pcall(removeFile, path)
    end

    local argv = {
      "curl", "-s", "-i",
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
      finish(classify(result))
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

  return self
end

M.classify = classify
M.parseResponse = parseResponse
M.LOGIN_TIMEOUT_MS = LOGIN_TIMEOUT_MS
return M
