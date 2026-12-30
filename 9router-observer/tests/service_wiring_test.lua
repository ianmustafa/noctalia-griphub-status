local function assertEqual(actual, expected, message)
  if actual ~= expected then
    error((message or "values differ") .. ": got " .. tostring(actual) .. ", expected " .. tostring(expected), 2)
  end
end
local function assertTrue(value, message) assertEqual(value, true, message) end
local function contains(haystack, needle)
  return type(haystack) == "string" and type(needle) == "string" and haystack:find(needle, 1, true) ~= nil
end

-- Load the real service entry against an injected Noctalia host. This checks the
-- entry wiring (settings, command channel, state publication and subprocess
-- adapter) without touching a real keyring, HTTP server or 9Router instance.
local realSha256 = dofile("sha256.luau")
local shaCalls = 0
package.preload["./observer_controller.luau"] = function() return dofile("observer_controller.luau") end
package.preload["./observer_data.luau"] = function() return dofile("observer_data.luau") end
package.preload["./auth_client.luau"] = function() return dofile("auth_client.luau") end
package.preload["./secret_store.luau"] = function() return dofile("secret_store.luau") end
package.preload["./sha256.luau"] = function()
  return {
    hex = function(message)
      shaCalls = shaCalls + 1
      return realSha256.hex(message)
    end,
  }
end
package.preload["./login_handoff.luau"] = function() return dofile("login_handoff.luau") end

local settings = {
  auth_mode = "password",
  base_url = "http://localhost:20128",
  remember_password = false,
  cli_token_path = "~/.9router",
}
local state = {}
local watches = {}
local files = {}
local runCalls = {}
local httpRequests = {}
local streamRequests = {}
local intervalMs = nil

noctalia = {
  getConfig = function(key) return settings[key] end,
  pluginDataDir = function() return "/tmp/opencode/observer-fake-data" end,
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
  http = function(request, _callback)
    httpRequests[#httpRequests + 1] = request
    return true
  end,
  httpStream = function(request, _onLine, _onClose)
    streamRequests[#streamRequests + 1] = request
    return { stop = function() end }
  end,
  json = { decode = function() return nil end },
  setUpdateInterval = function(ms) intervalMs = ms end,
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
    if type(callback) ~= "function" then return true end
    if argv[1] == "/bin/sh" and argv[2] == "-c" then
      if type(argv[5]) == "string" then files[argv[5]] = "" end
      callback({ exitCode = 0, timedOut = false, stdout = "", stderr = "" })
    elseif argv[1] == "sh" and argv[2] == "-c"
      and contains(argv[3] or "", "secret-tool lookup") then
      callback({ exitCode = 0, timedOut = false, stdout = "", stderr = "" })
    elseif argv[1] == "curl" then
      callback({
        exitCode = 0,
        timedOut = false,
        stdout = "HTTP/1.1 200 OK\r\nSet-Cookie: auth_token=wired-cookie; Path=/\r\n\r\n{}",
      })
    elseif argv[1] == "secret-tool" then
      callback({ exitCode = 1, timedOut = false, stdout = "" })
    else
      callback({ exitCode = 0, timedOut = false, stdout = "" })
    end
    return true
  end,
  notify = function() end,
}

dofile("service.luau")

local initial = state["9router-observer.status"]
assertTrue(type(initial) == "table", "service publishes initial status")
assertEqual(initial.status, "unconfigured", "service starts unconfigured")
assertEqual(initial.reason, "Enter a password to connect", "initial reason")
assertEqual(initial.base_url, "http://localhost:20128", "initial status publishes configured server URL")
assertEqual(shaCalls, 1, "startup computes one marker digest per server scope")

-- Legacy shared-state plaintext password commands are ignored.
noctalia.state.set("9router-observer.command", { action = "login", password = "wiring-secret-password" })
assertEqual(state["9router-observer.status"].status, "unconfigured",
  "plaintext password command is not accepted")
assertEqual(#runCalls, 0, "plaintext password command starts no process")

local wiringDir = "/tmp/opencode/observer-fake-data"
local wiringNow = os.time()
-- A handoff bound to a server other than the active one is discarded.
local staleHandoff = ".login-handoff-stale-1-100"
files[wiringDir .. "/" .. staleHandoff] = "http://old.example:20128\nstale-server-password"
noctalia.state.set("9router-observer.command", {
  action = "login",
  handoff = staleHandoff,
  issued_at = wiringNow,
  expires_at = wiringNow + 15,
})
assertEqual(state["9router-observer.status"].status, "unconfigured",
  "stale server handoff cannot log in to active server")
assertEqual(#runCalls, 0, "stale server handoff starts no login process")
assertEqual(files[wiringDir .. "/" .. staleHandoff], nil, "stale server handoff file removed")
local staleReason = tostring(state["9router-observer.status"].reason or "")
assertTrue(not contains(staleReason, "old.example"), "stale address not logged in reason")
assertTrue(not contains(staleReason, "stale-server-password"), "stale password not logged")
local wiringHandoff = ".login-handoff-service-wiring-1-101"
files[wiringDir .. "/" .. wiringHandoff] = "http://localhost:20128\nwiring-secret-password"
noctalia.state.set("9router-observer.command", {
  action = "login",
  handoff = wiringHandoff,
  issued_at = wiringNow,
  expires_at = wiringNow + 15,
})
local final = state["9router-observer.status"]
assertEqual(final.status, "connected", "service handles panel login command")
assertEqual(shaCalls, 1, "connected password replacement reuses cached marker digest")
assertEqual(#runCalls, 2, "service runs exclusive allocation then one login process")
assertEqual(runCalls[1].argv[1], "/bin/sh", "service allocates temp file with shell noclobber")
assertTrue(contains(runCalls[1].argv[3] or "", "set -C"), "allocation uses no-clobber exclusive create")
assertEqual(runCalls[2].argv[1], "curl", "service launches curl")
assertTrue(runCalls[2].timeout ~= nil, "service passes a bounded timeout")
for _, call in ipairs(runCalls) do
  assertTrue(not contains(table.concat(call.argv, " "), "wiring-secret-password"), "password absent from argv")
  assertTrue(not contains(table.concat(call.argv, " "), "wired-cookie"), "cookie absent from argv")
end
assertEqual(state["9router-observer.command"].action, "idle", "login command is consumed")
assertEqual(files[wiringDir .. "/" .. wiringHandoff], nil, "login handoff file is consumed one-shot")
assertEqual(state["9router-observer.command"].password, nil, "shared command state never holds password")
local published = table.concat({
  final.status or "",
  final.reason or "",
  final.base_url or "",
  final.storage_warning or "",
}, " ")
assertTrue(not contains(published, "wiring-secret-password"), "password absent from published state")
assertTrue(not contains(published, "wired-cookie"), "cookie absent from published state")
for path in pairs(files) do
  assertTrue(not contains(path, "wiring-secret-password"), "password absent from temp path")
end

-- Connected service starts data with session authorization and does not publish secrets.
assertEqual(intervalMs, 1000, "service sets a one second update interval")
assertEqual(#streamRequests, 1, "service starts one data stream")
assertTrue(contains(table.concat(streamRequests[1].headers, "\n"), "Accept: text/event-stream"), "stream accepts SSE")
assertTrue(contains(table.concat(streamRequests[1].headers, "\n"), "Cookie: auth_token=wired-cookie"), "stream sends session cookie")
local sawStats, sawProviders = false, false
for _, request in ipairs(httpRequests) do
  if request.url == "http://localhost:20128/api/usage/stats?period=today" then sawStats = true end
  if request.url == "http://localhost:20128/api/providers" then sawProviders = true end
  assertTrue(contains(table.concat(request.headers or {}, "\n"), "Cookie: auth_token=wired-cookie"), "data request sends session cookie")
end
assertTrue(sawStats, "service requests initial usage snapshot")
assertTrue(sawProviders, "service requests initial quotas")
assertEqual(final.activity_available, false, "data starts unavailable")
assertEqual(final.period_totals.today, nil, "usage starts unavailable")
assertTrue(final.quotas_available == false, "quotas start unavailable")

-- Commands and IPC control refresh, tabs, dashboard and logout with bounded state.
local httpCountBefore = #httpRequests
local streamCountBefore = #streamRequests
noctalia.state.set("9router-observer.command", { action = "refresh" })
assertTrue(#httpRequests > httpCountBefore, "refresh command requests fresh data")
assertEqual(#streamRequests, streamCountBefore + 1, "refresh command restarts stream")
assertEqual(state["9router-observer.command"].action, "idle", "refresh command consumed")

local providersBefore = 0
for _, request in ipairs(httpRequests) do
  if request.url == "http://localhost:20128/api/providers" then providersBefore = providersBefore + 1 end
end
noctalia.state.set("9router-observer.command", { action = "refresh_quotas" })
local providersAfter = 0
for _, request in ipairs(httpRequests) do
  if request.url == "http://localhost:20128/api/providers" then providersAfter = providersAfter + 1 end
end
assertEqual(providersAfter, providersBefore + 1, "quota refresh only refreshes quota data")

onIpc("set-tab", "models")
assertEqual(state["9router-observer.active_tab"], "models", "IPC set-tab selects models")
onIpc("next-tab", nil)
assertEqual(state["9router-observer.active_tab"], "quotas", "IPC next-tab cycles forward")
onIpc("prev-tab", nil)
assertEqual(state["9router-observer.active_tab"], "models", "IPC prev-tab cycles backward")
onIpc("activity", nil)
assertEqual(state["9router-observer.active_tab"], "activity", "IPC direct tab selection")

local openBefore = #runCalls
onIpc("open-dashboard", nil)
assertEqual(#runCalls, openBefore + 1, "open-dashboard launches browser")
local openCall = runCalls[#runCalls].argv
assertEqual(openCall[1], "xdg-open", "open-dashboard uses xdg-open")
assertEqual(openCall[2], "http://localhost:20128/dashboard/usage", "open-dashboard targets configured server")

assertTrue(type(update) == "function", "service exposes periodic update")
update()
assertEqual(state["9router-observer.command"].action, "idle", "update keeps command channel idle")

assertTrue(type(onResume) == "function", "service exposes onResume lifecycle hook")
assertTrue(type(onSuspend) == "function", "service exposes onSuspend lifecycle hook")
local streamsBeforeResume = #streamRequests
onResume()
assertEqual(#streamRequests, streamsBeforeResume + 1, "onResume initiates fresh checks")
onSuspend()

noctalia.state.set("9router-observer.command", { action = "logout" })
local loggedOut = state["9router-observer.status"]
assertEqual(loggedOut.status, "authentication_required", "logout command signs out")
assertEqual(loggedOut.reason, "Signed out", "logout reason")
assertTrue(loggedOut.activity_available == false, "logout clears activity")

print("service wiring tests passed")
