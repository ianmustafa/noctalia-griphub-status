local function assertEqual(actual, expected, message)
  if actual ~= expected then
    error((message or "values differ") .. ": got " .. tostring(actual) .. ", expected " .. tostring(expected), 2)
  end
end
local function assertTrue(value, message) assertEqual(value, true, message) end
local function contains(haystack, needle)
  return type(haystack) == "string" and type(needle) == "string" and haystack:find(needle, 1, true) ~= nil
end

-- Exercise the real service, controller, and secret-store adapters together with
-- an injected Noctalia host: startup remembered login fails due to transport,
-- periodic update() retries after backoff, and the stored password is not re-saved.
package.preload["./observer_controller.luau"] = function() return dofile("observer_controller.luau") end
package.preload["./observer_data.luau"] = function() return dofile("observer_data.luau") end
package.preload["./auth_client.luau"] = function() return dofile("auth_client.luau") end
package.preload["./secret_store.luau"] = function() return dofile("secret_store.luau") end
package.preload["./sha256.luau"] = function() return dofile("sha256.luau") end
package.preload["./login_handoff.luau"] = function() return dofile("login_handoff.luau") end

local storedPassword = "stored-wiring-secret-password"
local realOsTime = os.time
local fakeNow = 1000
os.time = function(value)
  if value ~= nil then return realOsTime(value) end
  return fakeNow
end

local settings = {
  auth_mode = "password",
  base_url = "http://observer-vps.example:20128",
  remember_password = true,
  cli_token_path = "~/.9router",
}
local state = {}
local watches = {}
local files = {}
local runCalls = {}
local curlCount = 0

local function encodeLookupFrame(secret, rc)
  local bytes = (secret or "") .. string.format("__RC__%03d", rc or 0)
  return (bytes:gsub(".", function(char)
    return string.format("%02x", string.byte(char))
  end))
end

noctalia = {
  getConfig = function(key) return settings[key] end,
  pluginDataDir = function() return "/tmp/opencode/observer-auth-wiring-data" end,
  writeFile = function(path, content)
    files[path] = content
    return true
  end,
  readFile = function(path) return files[path] end,
  fileExists = function(path) return files[path] ~= nil end,
  removeFile = function(path)
    files[path] = nil
    return true
  end,
  expandPath = function(path) return path end,
  http = function() return true end,
  state = {
    set = function(key, value)
      state[key] = value
      for _, fn in ipairs(watches[key] or {}) do fn(value) end
    end,
    get = function(key) return state[key] end,
    watch = function(key, fn)
      watches[key] = watches[key] or {}
      table.insert(watches[key], fn)
    end,
  },
  runAsync = function(argv, callback, timeoutMs)
    runCalls[#runCalls + 1] = { argv = argv, timeout = timeoutMs }
    if argv[1] == "/bin/sh" and argv[2] == "-c" then
      if type(argv[5]) == "string" then files[argv[5]] = "" end
      callback({ exitCode = 0, timedOut = false, stdout = "", stderr = "" })
    elseif argv[1] == "sh" and argv[2] == "-c"
      and contains(argv[3] or "", "secret-tool lookup") then
      callback({
        exitCode = 0, timedOut = false,
        stdout = encodeLookupFrame(storedPassword .. "\n", 0), stderr = "",
      })
    elseif argv[1] == "curl" then
      curlCount = curlCount + 1
      if curlCount == 1 then
        callback({ exitCode = 7, timedOut = false, stdout = "", stderr = "unreachable" })
      else
        callback({
          exitCode = 0,
          timedOut = false,
          stdout = "HTTP/1.1 200 OK\r\nSet-Cookie: auth_token=wired-renewed-cookie; Path=/\r\n\r\n{}",
          stderr = "",
        })
      end
    else
      callback({ exitCode = 0, timedOut = false, stdout = "", stderr = "" })
    end
    return true
  end,
  notify = function() end,
}

dofile("service.luau")

local initial = state["9router-observer.status"]
assertEqual(initial.status, "connection_error", "startup transport failure is a connection problem")
assertTrue(not contains(initial.reason or "", "login needed"), "startup outage does not say login needed")
assertEqual(curlCount, 1, "startup remembered login attempted once")
assertTrue(not contains(table.concat(runCalls[1].argv, " "), storedPassword), "stored password never in argv")

update()
assertEqual(curlCount, 1, "same-time update tick waits for backoff")
fakeNow = fakeNow + 120
update()
assertEqual(curlCount, 2, "update tick retries after backoff")
local connected = state["9router-observer.status"]
assertEqual(connected.status, "connected", "periodic update recovers remembered login")
assertEqual(connected.storage_status, "saved", "stored password remains saved")
assertEqual(connected.remembered, true, "remembered remains set")
assertEqual(#runCalls, 5, "lookup plus allocation and curl for two login attempts")
for _, call in ipairs(runCalls) do
  assertTrue(not contains(table.concat(call.argv, " "), "secret-tool store"),
    "remembered password is not saved again")
  assertTrue(not contains(table.concat(call.argv, " "), storedPassword), "stored password never in argv")
end

local published = table.concat({
  connected.status or "",
  connected.reason or "",
  connected.base_url or "",
  connected.storage_warning or "",
}, " ")
assertTrue(not contains(published, storedPassword), "stored password absent from published state")
assertTrue(not contains(published, "wired-renewed-cookie"), "cookie absent from published state")
for path in pairs(files) do
  assertTrue(not contains(path, storedPassword), "stored password absent from temp paths")
end

print("service auth wiring tests passed")
