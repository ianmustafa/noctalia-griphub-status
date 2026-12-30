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
local realObserverData = dofile("observer_data.luau")
local shaCalls = 0
local snapshotCount = 0
package.preload["./observer_controller.luau"] = function() return dofile("observer_controller.luau") end
package.preload["./observer_data.luau"] = function()
  local wrapper = setmetatable({}, { __index = realObserverData })
  wrapper.new = function(adapters)
    local data = realObserverData.new(adapters)
    local original = data.snapshot
    data.snapshot = function(self)
      snapshotCount = snapshotCount + 1
      return original(self)
    end
    return data
  end
  return wrapper
end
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
local deferAsync = false
local deferredQueue = {}
local curlCookie = "wired-cookie"

local function flushDeferred()
  while #deferredQueue > 0 do
    local callback = table.remove(deferredQueue, 1)
    callback()
  end
end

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
  http = function(request, callback)
    request._callback = callback
    httpRequests[#httpRequests + 1] = request
    return true
  end,
  httpStream = function(request, onLine, onClose)
    request._onLine = onLine
    request._onClose = onClose
    request._stopped = false
    streamRequests[#streamRequests + 1] = request
    return {
      stop = function() request._stopped = true end,
    }
  end,
  json = {
    decode = function(body)
      if body == "stats-populated" then
        return {
          totalRequests = 3, totalCost = 0.75, totalPromptTokens = 30,
          totalCompletionTokens = 15, totalCachedTokens = 0,
          activeRequests = {}, recentRequests = {}, byModel = {},
        }
      elseif body == "stream-populated" then
        return {
          activeRequests = {
            { model = "wiring-model", provider = "wiring-provider", account = "wiring-account", count = 1 },
          },
          recentRequests = {},
        }
      end
      return nil
    end,
  },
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
    local function finish(result)
      if deferAsync then
        deferredQueue[#deferredQueue + 1] = function() callback(result) end
      else
        callback(result)
      end
    end
    if argv[1] == "/bin/sh" and argv[2] == "-c" then
      local path = argv[5]
      local function allocationComplete()
        if type(path) == "string" then files[path] = "" end
        callback({ exitCode = 0, timedOut = false, stdout = "", stderr = "" })
      end
      if deferAsync then
        deferredQueue[#deferredQueue + 1] = allocationComplete
      else
        allocationComplete()
      end
    elseif argv[1] == "sh" and argv[2] == "-c"
      and contains(argv[3] or "", "secret-tool lookup") then
      finish({ exitCode = 0, timedOut = false, stdout = "", stderr = "" })
    elseif argv[1] == "curl" then
      finish({
        exitCode = 0,
        timedOut = false,
        stdout = "HTTP/1.1 200 OK\r\nSet-Cookie: auth_token=" .. curlCookie .. "; Path=/\r\n\r\n{}",
      })
    elseif argv[1] == "secret-tool" then
      finish({ exitCode = 1, timedOut = false, stdout = "" })
    else
      finish({ exitCode = 0, timedOut = false, stdout = "" })
    end
    return true
  end,
  notify = function() end,
}

dofile("service.luau")

local statusKey = "9router-observer.status"
local commandKey = "9router-observer.command"
local initial = state[statusKey]
assertTrue(type(initial) == "table", "service publishes initial status")
assertEqual(initial.status, "unconfigured", "service starts unconfigured")
assertEqual(initial.reason, "Enter a password to connect", "initial reason")
assertEqual(initial.base_url, "http://localhost:20128", "initial status publishes configured server URL")
assertEqual(shaCalls, 1, "startup computes one marker digest per server scope")

-- Legacy shared-state plaintext password commands are ignored.
noctalia.state.set(commandKey, { action = "login", password = "wiring-secret-password" })
assertEqual(state[statusKey].status, "unconfigured",
  "plaintext password command is not accepted")
assertEqual(#runCalls, 0, "plaintext password command starts no process")

local wiringDir = "/tmp/opencode/observer-fake-data"
local wiringNow = os.time()
-- A handoff bound to a server other than the active one is discarded.
local staleHandoff = ".login-handoff-stale-1-100"
files[wiringDir .. "/" .. staleHandoff] = "http://old.example:20128\nstale-server-password"
noctalia.state.set(commandKey, {
  action = "login",
  handoff = staleHandoff,
  issued_at = wiringNow,
  expires_at = wiringNow + 15,
})
assertEqual(state[statusKey].status, "unconfigured",
  "stale server handoff cannot log in to active server")
assertEqual(#runCalls, 0, "stale server handoff starts no login process")
assertEqual(files[wiringDir .. "/" .. staleHandoff], nil, "stale server handoff file removed")
local staleReason = tostring(state[statusKey].reason or "")
assertTrue(not contains(staleReason, "old.example"), "stale address not logged in reason")
assertTrue(not contains(staleReason, "stale-server-password"), "stale password not logged")
local wiringHandoff = ".login-handoff-service-wiring-1-101"
files[wiringDir .. "/" .. wiringHandoff] = "http://localhost:20128\nwiring-secret-password"
noctalia.state.set(commandKey, {
  action = "login",
  handoff = wiringHandoff,
  issued_at = wiringNow,
  expires_at = wiringNow + 15,
})
local final = state[statusKey]
assertEqual(final.status, "connected", "service handles panel login command")
assertEqual(shaCalls, 1, "first login reuses cached marker digest")
assertEqual(#runCalls, 2, "service runs exclusive allocation then one login process")
assertEqual(runCalls[1].argv[1], "/bin/sh", "service allocates temp file with shell noclobber")
assertTrue(contains(runCalls[1].argv[3] or "", "set -C"), "allocation uses no-clobber exclusive create")
assertEqual(runCalls[2].argv[1], "curl", "service launches curl")
assertTrue(runCalls[2].timeout ~= nil, "service passes a bounded timeout")
for _, call in ipairs(runCalls) do
  assertTrue(not contains(table.concat(call.argv, " "), "wiring-secret-password"), "password absent from argv")
  assertTrue(not contains(table.concat(call.argv, " "), "wired-cookie"), "cookie absent from argv")
end
assertEqual(state[commandKey].action, "idle", "login command is consumed")
assertEqual(files[wiringDir .. "/" .. wiringHandoff], nil, "login handoff file is consumed one-shot")
assertEqual(state[commandKey].password, nil, "shared command state never holds password")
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

local function findLatestHttp(url)
  for index = #httpRequests, 1, -1 do
    if httpRequests[index].url == url then return httpRequests[index] end
  end
  return nil
end

local function drainHttpRequests()
  for _, request in ipairs(httpRequests) do
    if not request._responded and type(request._callback) == "function" then
      request._responded = true
      if contains(request.url, "/api/usage/stats") then
        request._callback({ ok = true, status = 200, body = "stats-populated" })
      elseif contains(request.url, "/api/providers") then
        request._callback({ ok = true, status = 200, body = { connections = {} } })
      end
    end
  end
end

-- Populate the first connected session with activity and usage before replacement.
local initialStream = streamRequests[1]
local initialStats = findLatestHttp("http://localhost:20128/api/usage/stats?period=today")
assertTrue(type(initialStream._onLine) == "function", "stream line callback captured")
assertTrue(initialStats ~= nil and type(initialStats._callback) == "function", "stats callback captured")
initialStream._onLine("data: stream-populated")
initialStream._onLine("")
initialStats._responded = true
initialStats._callback({ ok = true, status = 200, body = "stats-populated" })
local populated = state[statusKey]
assertEqual(populated.status, "connected", "populated session stays connected")
assertEqual(populated.busy, true, "populated session is busy")
assertEqual(#populated.active_requests, 1, "populated session has active request")
assertEqual(populated.period_totals.today.requests, 3, "populated session has usage totals")

-- Connected password replacement uses deferred subprocess callbacks, reuses the
-- cached digest, publishes connecting with cleared activity, and starts fresh
-- data requests with the replacement cookie.
local replacementNow = os.time()
local replacementHandoff = ".login-handoff-service-wiring-2-102"
files[wiringDir .. "/" .. replacementHandoff] = "http://localhost:20128\nwiring-replacement-password"
local runBeforeReplacement = #runCalls
local streamBeforeReplacement = #streamRequests
local httpBeforeReplacement = #httpRequests
snapshotCount = 0
curlCookie = "wired-replacement-cookie"
deferAsync = true
noctalia.state.set(commandKey, {
  action = "login",
  handoff = replacementHandoff,
  issued_at = replacementNow,
  expires_at = replacementNow + 15,
})
assertEqual(state[commandKey].action, "idle", "replacement command consumed before async callback")
assertEqual(files[wiringDir .. "/" .. replacementHandoff], nil, "replacement handoff consumed one-shot")
assertEqual(#runCalls, runBeforeReplacement + 1, "replacement holds deferred allocation callback")
assertEqual(snapshotCount, 1, "replacement login builds one snapshot for its connecting transition")
assertEqual(shaCalls, 1, "connected replacement reuses cached marker digest")
local connecting = state[statusKey]
assertEqual(connecting.status, "connecting", "connected replacement publishes connecting")
assertEqual(connecting.reason, "Signing in", "connected replacement publishes signing-in reason")
assertEqual(connecting.busy, false, "connected replacement clears busy state")
assertEqual(#connecting.active_requests, 0, "connected replacement clears active requests")
assertEqual(connecting.activity_freshness, "stale", "connected replacement marks populated activity stale")
assertEqual(connecting.activity_reason, "Data updates stopped", "connected replacement records stopped activity")
assertTrue(initialStream._stopped == true, "connected replacement stops old stream before dispatch")

flushDeferred()
deferAsync = false
assertEqual(#runCalls, runBeforeReplacement + 2, "deferred replacement runs allocation then curl")
local replacement = state[statusKey]
assertEqual(replacement.status, "connected", "deferred replacement connects")
assertEqual(shaCalls, 1, "deferred replacement still reuses marker digest")
assertEqual(#streamRequests, streamBeforeReplacement + 1, "replacement starts one fresh stream")
local replacementStream = streamRequests[#streamRequests]
assertTrue(replacementStream ~= initialStream, "replacement starts a different stream")
assertTrue(contains(table.concat(replacementStream.headers, "\n"), "Cookie: auth_token=wired-replacement-cookie"),
  "replacement stream uses replacement cookie")
assertTrue(not contains(table.concat(replacementStream.headers, "\n"), "Cookie: auth_token=wired-cookie"),
  "replacement stream never uses old cookie")
local replacementStats = nil
for index = #httpRequests, httpBeforeReplacement + 1, -1 do
  local request = httpRequests[index]
  if request.url == "http://localhost:20128/api/usage/stats?period=today" then
    replacementStats = request
    break
  end
end
assertTrue(replacementStats ~= nil, "replacement starts fresh usage request")
assertTrue(contains(table.concat(replacementStats.headers or {}, "\n"), "Cookie: auth_token=wired-replacement-cookie"),
  "replacement usage uses replacement cookie")
assertTrue(not contains(table.concat(replacementStats.headers or {}, "\n"), "Cookie: auth_token=wired-cookie"),
  "replacement usage never uses old cookie")
for path in pairs(files) do
  assertTrue(not contains(path, "/.login-"), "replacement cleans login temp and handoff files")
end
drainHttpRequests()

-- Commands and IPC control refresh, tabs, dashboard and logout with bounded state.
local httpCountBefore = #httpRequests
local streamCountBefore = #streamRequests
noctalia.state.set(commandKey, { action = "refresh" })
assertTrue(#httpRequests > httpCountBefore, "refresh command requests fresh data")
assertEqual(#streamRequests, streamCountBefore + 1, "refresh command restarts stream")
assertEqual(state[commandKey].action, "idle", "refresh command consumed")

local providersBefore = 0
for _, request in ipairs(httpRequests) do
  if request.url == "http://localhost:20128/api/providers" then providersBefore = providersBefore + 1 end
end
noctalia.state.set(commandKey, { action = "refresh_quotas" })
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
assertEqual(state[commandKey].action, "idle", "update keeps command channel idle")

assertTrue(type(onResume) == "function", "service exposes onResume lifecycle hook")
assertTrue(type(onSuspend) == "function", "service exposes onSuspend lifecycle hook")
local streamsBeforeResume = #streamRequests
onResume()
assertEqual(#streamRequests, streamsBeforeResume + 1, "onResume initiates fresh checks")
onSuspend()

noctalia.state.set(commandKey, { action = "logout" })
local loggedOut = state[statusKey]
assertEqual(loggedOut.status, "authentication_required", "logout command signs out")
assertEqual(loggedOut.reason, "Signed out", "logout reason")
assertTrue(loggedOut.activity_available == false, "logout clears activity")

-- onExit stops the data session with a non-silent stop publish so shared state
-- is not left busy when the service exits or hot-reloads.
local exitNow = os.time()
local exitHandoff = ".login-handoff-service-wiring-exit-103"
files[wiringDir .. "/" .. exitHandoff] = "http://localhost:20128\nwiring-exit-password"
curlCookie = "wired-exit-cookie"
noctalia.state.set(commandKey, {
  action = "login",
  handoff = exitHandoff,
  issued_at = exitNow,
  expires_at = exitNow + 15,
})
assertEqual(state[statusKey].status, "connected", "exit setup login connects")
local exitStream = streamRequests[#streamRequests]
exitStream._onLine("data: stream-populated")
exitStream._onLine("")
local busyBeforeExit = state[statusKey]
assertEqual(busyBeforeExit.busy, true, "exit setup session is busy")
assertEqual(#busyBeforeExit.active_requests, 1, "exit setup has active request")
onExit()
local exited = state[statusKey]
assertTrue(exited ~= busyBeforeExit, "onExit publishes a cleared state")
assertEqual(exited.busy, false, "onExit cleared publish is not busy")
assertEqual(#exited.active_requests, 0, "onExit cleared publish has no active requests")
assertEqual(exited.activity_freshness, "stale", "onExit cleared publish marks activity stale")
assertEqual(exited.activity_reason, "Data updates stopped", "onExit cleared publish records stopped data")

print("service wiring tests passed")
