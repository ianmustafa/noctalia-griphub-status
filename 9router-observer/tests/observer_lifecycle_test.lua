local function assertEqual(actual, expected, message)
  if actual ~= expected then
    error((message or "values differ") .. ": got " .. tostring(actual) .. ", expected " .. tostring(expected), 2)
  end
end
local function assertTrue(value, message) assertEqual(value, true, message) end
local function assertNil(value, message) assertEqual(value, nil, message) end
local function contains(haystack, needle)
  if type(haystack) ~= "string" or type(needle) ~= "string" then return false end
  return haystack:find(needle, 1, true) ~= nil
end
local function assertSecretsAbsent(value, secrets, label)
  local encoded = ""
  local function walk(v)
    local kind = type(v)
    if kind == "string" then encoded = encoded .. v .. "\n"
    elseif kind == "number" or kind == "boolean" then encoded = encoded .. tostring(v) .. "\n"
    elseif kind == "table" then
      for key, nested in pairs(v) do walk(key); walk(nested) end
    end
  end
  walk(value)
  for _, secret in ipairs(secrets) do
    assertTrue(not contains(encoded, secret), (label or "state") .. " leaked secret")
  end
end

package.path = "./?.lua;./?.luau;" .. package.path
package.preload["./sha256.luau"] = function() return dofile("sha256.luau") end
package.preload["./auth_client.luau"] = function() return dofile("auth_client.luau") end
package.preload["./secret_store.luau"] = function() return dofile("secret_store.luau") end
package.preload["./observer_data.luau"] = function() return dofile("observer_data.luau") end
local Controller = require("observer_controller")
local ObserverData = require("./observer_data.luau")

local WAKE_GAP_SECONDS = Controller.WAKE_GAP_SECONDS or 10
local AUTH_CONCURRENCY_LIMIT = Controller.MAX_CONCURRENT_AUTH_OPERATIONS or 2
local HTTP_CONCURRENCY_LIMIT = 6

local function usagePayload(requests)
  return {
    totalRequests = requests or 1,
    totalCost = 0.1,
    totalPromptTokens = 10,
    totalCompletionTokens = 5,
    totalCachedTokens = 0,
    activeRequests = {},
    recentRequests = {},
    byModel = {},
  }
end

local function newHarness(options)
  options = options or {}
  local settings = {
    auth_mode = "password",
    base_url = "http://localhost:20128",
    remember_password = options.remember ~= false,
    cli_token_path = "/cli",
    refresh_seconds = options.refresh_seconds or 5,
    show_model_label = true,
    busy_hold_seconds = 12,
  }
  for key, value in pairs(options.config or {}) do settings[key] = value end
  local files = options.files or {}
  local now = options.now or 1000
  local decoded = {}
  local httpCalls = {}
  local streamCalls = {}
  local loginCalls = {}
  local secretCalls = { load = {}, store = {}, erase = {} }
  local emits = {}
  local activeHttp = 0
  local maxActiveHttp = 0
  local activeStreams = 0
  local maxActiveStreams = 0
  local activeLogins = 0
  local maxActiveLogins = 0
  local activeSecret = 0
  local maxActiveSecret = 0
  local h = {
    settings = settings,
    files = files,
    decoded = decoded,
    httpCalls = httpCalls,
    streamCalls = streamCalls,
    loginCalls = loginCalls,
    secretCalls = secretCalls,
    emits = emits,
    setNow = function(value) now = value end,
    getNow = function() return now end,
    getActiveHttp = function() return activeHttp end,
    getMaxActiveHttp = function() return maxActiveHttp end,
    getActiveStreams = function() return activeStreams end,
    getMaxActiveStreams = function() return maxActiveStreams end,
    getActiveLogins = function() return activeLogins end,
    getMaxActiveLogins = function() return maxActiveLogins end,
    getActiveSecret = function() return activeSecret end,
    getMaxActiveSecret = function() return maxActiveSecret end,
  }

  local function readSecret(scope, callback)
    secretCalls.load[#secretCalls.load + 1] = { scope = scope, done = false }
    local call = secretCalls.load[#secretCalls.load]
    activeSecret = activeSecret + 1
    if activeSecret > maxActiveSecret then maxActiveSecret = activeSecret end
    local function finish(result)
      if call.done then return end
      call.done = true
      activeSecret = activeSecret - 1
      callback(result)
    end
    call.respond = finish
    if options.pendingLoads then
      call.callback = callback
      return true
    end
    finish(options.loadResult or { ok = true, secret = "stored-lifecycle-secret" })
    return true
  end

  local function storeSecret(scope, secret, callback)
    secretCalls.store[#secretCalls.store + 1] = { scope = scope, secret = secret, done = false }
    local call = secretCalls.store[#secretCalls.store]
    activeSecret = activeSecret + 1
    if activeSecret > maxActiveSecret then maxActiveSecret = activeSecret end
    call.respond = function(result)
      if call.done then return end
      call.done = true
      activeSecret = activeSecret - 1
      callback(result)
    end
    call.respond({ ok = true })
    return true
  end

  local function eraseSecret(scope, callback)
    secretCalls.erase[#secretCalls.erase + 1] = { scope = scope, done = false }
    local call = secretCalls.erase[#secretCalls.erase]
    activeSecret = activeSecret + 1
    if activeSecret > maxActiveSecret then maxActiveSecret = activeSecret end
    call.respond = function(result)
      if call.done then return end
      call.done = true
      activeSecret = activeSecret - 1
      callback(result)
    end
    call.respond({ ok = true })
    return true
  end

  local function httpAdapter(request, callback)
    local call = { request = request, callback = callback, done = false }
    httpCalls[#httpCalls + 1] = call
    activeHttp = activeHttp + 1
    if activeHttp > maxActiveHttp then maxActiveHttp = activeHttp end
    function call.respond(response)
      if call.done then return end
      call.done = true
      activeHttp = activeHttp - 1
      callback(response)
    end
    return true
  end

  local function streamAdapter(request, onLine, onClose)
    local call = {
      request = request,
      onLine = onLine,
      onClose = onClose,
      stopped = false,
      closed = false,
      snapshot_sent = false,
    }
    streamCalls[#streamCalls + 1] = call
    activeStreams = activeStreams + 1
    if activeStreams > maxActiveStreams then maxActiveStreams = activeStreams end
    function call.stop()
      if call.stopped then return end
      call.stopped = true
      activeStreams = activeStreams - 1
    end
    function call.close(result)
      if call.closed then return end
      call.closed = true
      activeStreams = activeStreams - 1
      onClose(result or { ok = true, status = 200 })
    end
    return { stop = call.stop }
  end

  local function loginAdapter(baseUrl, password, callback)
    local call = {
      base_url = baseUrl,
      password = password,
      callback = callback,
      done = false,
    }
    loginCalls[#loginCalls + 1] = call
    activeLogins = activeLogins + 1
    if activeLogins > maxActiveLogins then maxActiveLogins = activeLogins end
    function call.respond(result)
      if call.done then return end
      call.done = true
      activeLogins = activeLogins - 1
      callback(result)
    end
    return true
  end

  h.data = ObserverData.new({
    host = {
      getConfig = function(key) return settings[key] end,
      decode = function(body)
        if type(body) == "table" then return body end
        return decoded[body]
      end,
    },
    clock = function() return now end,
    http = httpAdapter,
    httpStream = streamAdapter,
    onChange = function() end,
  })

  h.controller = Controller.new({
    host = {
      getConfig = function(key) return settings[key] end,
      readFile = function(path) return files[path] end,
      expandPath = function(path) return path end,
      pluginDataDir = function() return "/data/observer-lifecycle-test" end,
      fileExists = function(path) return files[path] ~= nil end,
      writeFile = function(path, content) files[path] = content; return true end,
      removeFile = function(path) files[path] = nil; return true end,
    },
    clock = function() return now end,
    http = httpAdapter,
    login = loginAdapter,
    secretStore = {
      load = readSecret,
      store = storeSecret,
      erase = eraseSecret,
    },
    data = h.data,
    publish = function(state) emits[#emits + 1] = state end,
  })

  function h.latestPending(predicate)
    for index = #httpCalls, 1, -1 do
      local call = httpCalls[index]
      if not call.done and predicate(call.request) then return call end
    end
    return nil
  end

  function h.pendingStats(period)
    return h.latestPending(function(request)
      return request.url == "http://localhost:20128/api/usage/stats?period=" .. period
    end)
  end

  function h.pendingProviders()
    return h.latestPending(function(request)
      return request.url == "http://localhost:20128/api/providers"
    end)
  end

  function h.latestStream()
    for index = #streamCalls, 1, -1 do
      local call = streamCalls[index]
      if not call.stopped and not call.closed then return call end
    end
    return nil
  end

  function h.latestLogin()
    for index = #loginCalls, 1, -1 do
      local call = loginCalls[index]
      if not call.done then return call end
    end
    return nil
  end

  function h.sendSnapshot(streamCall, payload)
    if streamCall == nil or streamCall.snapshot_sent then return end
    streamCall.snapshot_sent = true
    local key = "snapshot-" .. tostring(#streamCalls) .. "-" .. tostring(#httpCalls) .. "-" .. tostring(now)
    decoded[key] = payload or {
      activeRequests = {},
      recentRequests = {
        { model = "lifecycle-model", provider = "openai", timestamp = "2026-12-28T10:00:00Z" },
      },
    }
    streamCall.onLine("data: " .. key)
    streamCall.onLine("")
  end

  function h.processOnline(loginResult)
    if loginResult == nil then loginResult = { outcome = "success", cookie = "auth_token=lifecycle-cookie" } end
    local guard = 0
    while true do
      guard = guard + 1
      assertTrue(guard < 80, "online response loop converged")
      local progressed = false
      local login = h.latestLogin()
      if login ~= nil then
        login.respond(loginResult)
        progressed = true
      else
        local stream = h.latestStream()
        if stream ~= nil and not stream.snapshot_sent then
          h.sendSnapshot(stream)
          progressed = true
        else
          local pending = h.pendingStats("today")
            or h.pendingStats("24h") or h.pendingStats("7d")
            or h.pendingStats("30d") or h.pendingStats("60d")
          if pending ~= nil then
            pending.respond({ ok = true, status = 200, body = usagePayload(1) })
            progressed = true
          else
            local providers = h.pendingProviders()
            if providers ~= nil then
              providers.respond({ ok = true, status = 200, body = { connections = {} } })
              progressed = true
            end
          end
        end
      end
      if not progressed then break end
    end
  end

  function h.processOffline()
    local guard = 0
    while true do
      guard = guard + 1
      assertTrue(guard < 80, "offline response loop converged")
      local progressed = false
      local pending = h.latestPending(function()
        return true
      end)
      if pending ~= nil then
        pending.respond({ ok = false, status = 0, body = "" })
        progressed = true
      else
        local stream = h.latestStream()
        if stream ~= nil then
          stream.close({ ok = false, status = 0 })
          progressed = true
        end
      end
      if not progressed then break end
    end
  end

  function h.isFresh()
    local state = h.controller:getState()
    return state.status == "connected"
      and state.activity_freshness == "fresh"
      and state.usage_freshness == "fresh"
      and state.quotas_freshness == "fresh"
      and state.reconnecting ~= true
  end

  return h
end

-- 1. Boot with delayed connectivity keeps the transport failure as a
-- connection problem, retries automatically, and restores fresh status
-- within one minute of the server becoming reachable.
do
  local h = newHarness({ now = 1000 })
  h.controller:start()
  assertEqual(#h.loginCalls, 1, "boot starts remembered-password login")
  h.loginCalls[1].respond({ outcome = "connection_error", reason = "Unable to reach 9Router" })
  assertEqual(h.controller:getState().status, "connection_error", "boot outage is a connection problem")
  assertTrue(not contains(h.controller:getState().reason or "", "login needed"), "boot outage is not login-needed")

  for _, at in ipairs({ 1002, 1006, 1014, 1030 }) do
    h.setNow(at)
    h.controller:update()
    local call = h.latestLogin()
    assertTrue(call ~= nil, "offline retry starts at " .. tostring(at))
    call.respond({ outcome = "connection_error", reason = "Unable to reach 9Router" })
  end
  assertEqual(h.controller:getState().status, "connection_error", "sustained outage stays connection error")

  local reachableAt = 1031
  h.setNow(reachableAt)
  local freshAt = nil
  for at = reachableAt, reachableAt + 60 do
    h.setNow(at)
    h.controller:update()
    h.processOnline()
    if h.isFresh() then freshAt = at break end
    assertEqual(h.controller:getState().status ~= "authentication_required", true, "outage recovery never asks for login")
  end
  assertTrue(freshAt ~= nil, "fresh status restored within 60s of reachability")
  assertTrue(freshAt - reachableAt <= 60, "fresh status target is within one minute")
  assertSecretsAbsent(h.emits, { "stored-lifecycle-secret", "lifecycle-cookie" }, "boot recovery emits")
end

-- 2. A delivered resume callback immediately restarts stuck or healthy data
-- work, and a stuck authentication attempt is retried without waiting for
-- the backoff deadline.
do
  local h = newHarness({ now = 2000 })
  h.controller:start()
  h.processOnline()
  assertTrue(h.isFresh(), "connected session starts fresh")

  local streamBefore = #h.streamCalls
  local todayBefore = 0
  for _, call in ipairs(h.httpCalls) do
    if call.request.url:find("/api/usage/stats%?period=today") then todayBefore = todayBefore + 1 end
  end
  local providersBefore = 0
  for _, call in ipairs(h.httpCalls) do
    if call.request.url == "http://localhost:20128/api/providers" then providersBefore = providersBefore + 1 end
  end

  h.setNow(2300)
  assertTrue(type(h.controller.onResume) == "function", "controller exposes onResume")
  assertTrue(type(h.controller.onSuspend) == "function", "controller exposes onSuspend")
  h.controller:onSuspend()
  h.controller:onResume()
  assertEqual(#h.streamCalls, streamBefore + 1, "resume replaces the data stream immediately")
  assertEqual(h.streamCalls[streamBefore].stopped, true, "resume stops the old stream")
  local todayAfter, providersAfter = 0, 0
  for _, call in ipairs(h.httpCalls) do
    if call.request.url:find("/api/usage/stats%?period=today") then todayAfter = todayAfter + 1 end
    if call.request.url == "http://localhost:20128/api/providers" then providersAfter = providersAfter + 1 end
  end
  assertEqual(todayAfter, todayBefore + 1, "resume starts a fresh usage check immediately")
  assertEqual(providersAfter, providersBefore + 1, "resume starts a fresh quota check immediately")
  h.processOnline()
  assertTrue(h.isFresh(), "resume checks restore fresh status")

  local resumeOffline = newHarness({ now = 2500 })
  resumeOffline.controller:start()
  resumeOffline.processOnline()
  assertTrue(resumeOffline.isFresh(), "baseline fresh before offline resume")
  resumeOffline.setNow(2600)
  resumeOffline.controller:onResume()
  resumeOffline.processOffline()
  assertEqual(resumeOffline.controller:getState().reconnecting, true, "resume before network is ready reports reconnecting")
  assertTrue(resumeOffline.controller:getState().status ~= "authentication_required",
    "resume transport failure is not a login requirement")
  local resumeReachableAt = 2601
  local resumeFreshAt = nil
  for at = resumeReachableAt, resumeReachableAt + 60 do
    resumeOffline.setNow(at)
    resumeOffline.controller:update()
    resumeOffline.processOnline()
    if resumeOffline.isFresh() then resumeFreshAt = at break end
  end
  assertTrue(resumeFreshAt ~= nil, "resumed delayed connectivity recovers within 60s")
  assertTrue(resumeFreshAt - resumeReachableAt <= 60, "delayed resume connectivity meets one-minute target")

  local auth = newHarness({ now = 3000 })
  auth.controller:start()
  auth.loginCalls[1].respond({ outcome = "connection_error", reason = "Unable to reach 9Router" })
  auth.setNow(3001)
  auth.controller:onResume()
  assertEqual(#auth.loginCalls, 2, "resume retries failed authentication immediately")
  auth.processOnline()
  assertEqual(auth.controller:getState().status, "connected", "resume authentication retry connects")
  assertTrue(auth.isFresh(), "resume auth recovery restores fresh data")
end

-- 3. Without a resume callback, a wall-clock gap across update ticks is
-- treated as a wake trigger; short ordinary update gaps leave healthy streams alone.
do
  local h = newHarness({ now = 4000 })
  h.controller:start()
  h.processOnline()
  assertTrue(h.isFresh(), "baseline fresh before no-callback wake")

  local streamBefore = #h.streamCalls
  local shortAt = 4000 + math.max(1, math.min(WAKE_GAP_SECONDS - 1, 5))
  local stream = h.latestStream()
  h.setNow(shortAt)
  stream.onLine(": ping")
  stream.onLine("")
  h.controller:update()
  assertEqual(#h.streamCalls, streamBefore, "short update gap leaves healthy idle stream alone")

  h.setNow(4120)
  h.controller:update()
  assertEqual(#h.streamCalls, streamBefore + 1, "wall-clock wake gap immediately restarts stream")
  assertEqual(h.streamCalls[streamBefore].stopped, true, "wake gap stops stale stream")
  assertTrue(h.latestPending(function(request)
    return request.url == "http://localhost:20128/api/usage/stats?period=today"
  end) ~= nil, "wake gap starts immediate usage check")
  assertTrue(h.latestPending(function(request)
    return request.url == "http://localhost:20128/api/providers"
  end) ~= nil, "wake gap starts immediate quota check")
  h.processOnline()
  assertTrue(h.isFresh(), "no-resume wake recovers fresh status")
end

-- 4. Sustained network interruption recovers within one minute, and a silent
-- stalled stream with no close is replaced within the one-minute target.
do
  local h = newHarness({ now = 5000 })
  h.controller:start()
  h.processOnline()
  assertTrue(h.isFresh(), "baseline fresh before network interruption")

  for at = 5001, 5100 do
    h.setNow(at)
    h.controller:update()
    h.processOffline()
    local state = h.controller:getState()
    assertEqual(state.status ~= "authentication_required", true, "network outage never becomes login needed")
  end
  assertEqual(h.controller:getState().reconnecting, true, "sustained outage reports reconnecting")

  local reachableAt = 5100
  local freshAt = nil
  for at = reachableAt, reachableAt + 60 do
    h.setNow(at)
    h.controller:update()
    h.processOnline()
    if h.isFresh() then freshAt = at break end
  end
  assertTrue(freshAt ~= nil, "sustained outage recovers fresh status within 60s")
  assertTrue(freshAt - reachableAt <= 60, "sustained outage meets one-minute target")

  local silent = newHarness({ now = 6000 })
  silent.controller:start()
  silent.processOnline()
  assertTrue(silent.isFresh(), "baseline fresh before silent stream stall")
  local initialUpdatedAt = silent.controller:getState().activity_updated_at
  assertEqual(initialUpdatedAt, 6000, "initial stream fresh at baseline")

  local silentReachableAt = 6001
  local silentFreshAt = nil
  for at = silentReachableAt, silentReachableAt + 60 do
    silent.setNow(at)
    silent.controller:update()
    silent.processOnline()
    local state = silent.controller:getState()
    if state.activity_freshness == "fresh"
      and (state.activity_updated_at or 0) >= silentReachableAt then
      silentFreshAt = at
      break
    end
  end
  assertTrue(silentFreshAt ~= nil, "silent stream replaced and refreshed within 60s of reachability")
  assertTrue(silentFreshAt - silentReachableAt <= 60, "silent stream meets one-minute target")
end

-- 4b. An initial stream that never sends any line is replaced safely within
-- one minute of reachability, instead of waiting for a 75 s start timeout.
do
  local h = newHarness({ now = 6000 + 100 })
  h.controller:start()
  h.loginCalls[1].respond({ outcome = "success", cookie = "auth_token=initial-stream-cookie" })
  local initialStream = h.streamCalls[1]
  assertTrue(initialStream ~= nil, "initial silent stream starts")
  local guard = 0
  while true do
    guard = guard + 1
    assertTrue(guard < 20, "initial usage and quota responses converge")
    local pending = h.pendingStats("today")
      or h.pendingStats("24h") or h.pendingStats("7d")
      or h.pendingStats("30d") or h.pendingStats("60d")
    if pending ~= nil then
      pending.respond({ ok = true, status = 200, body = {
        totalRequests = 1, totalCost = 0.1, totalPromptTokens = 10,
        totalCompletionTokens = 5, totalCachedTokens = 0, byModel = {},
      } })
    else
      local providers = h.pendingProviders()
      if providers == nil then break end
      providers.respond({ ok = true, status = 200, body = { connections = {} } })
    end
  end
  local reachableAt = 6100
  local freshAt = nil
  for at = reachableAt, reachableAt + 60 do
    h.setNow(at)
    h.controller:update()
    local stream = h.latestStream()
    if stream ~= nil and stream ~= initialStream then
      h.sendSnapshot(stream)
    end
    local state = h.controller:getState()
    if state.activity_freshness == "fresh"
      and (state.activity_updated_at or 0) >= reachableAt then
      freshAt = at
      break
    end
  end
  assertTrue(freshAt ~= nil, "initial silent stream replaced within one minute of reachability")
  assertTrue(freshAt - reachableAt <= 60,
    "initial stream start timeout meets one-minute target, recovered at " .. tostring(freshAt))
  assertEqual(initialStream.stopped, true, "silent initial stream stopped before replacement")
end

-- 4c. A retry delay escalated by earlier failures does not stack with the 35 s
-- start deadline of a silently accepted replacement stream across reachability,
-- while the replacement still waits a paced delay after the start timeout.
do
  local h = newHarness({ now = 6500, config = { refresh_seconds = 120 } })
  h.controller:start()
  h.processOnline()
  assertTrue(h.isFresh(), "baseline fresh before escalated silent stream")

  for _, at in ipairs({ 6500, 6502, 6506, 6514, 6530 }) do
    h.setNow(at)
    h.controller:update()
    local stream = h.latestStream()
    assertTrue(stream ~= nil, "stream active before failure at " .. tostring(at))
    stream.close({ ok = false, status = 0 })
  end

  local reachableAt = 6550
  h.setNow(reachableAt)
  h.controller:update()
  local silent = h.latestStream()
  assertTrue(silent ~= nil, "accepted silent stream starts at reachability")
  assertEqual(#h.streamCalls, 6, "escalated retry chain accepts sixth stream at reachability")

  local replacementAt = nil
  local freshAt = nil
  for at = reachableAt, reachableAt + 60 do
    h.setNow(at)
    h.controller:update()
    local stream = h.latestStream()
    if stream ~= nil and stream ~= silent then
      replacementAt = replacementAt or at
      h.sendSnapshot(stream)
    end
    local state = h.controller:getState()
    if state.activity_freshness == "fresh"
      and (state.activity_updated_at or 0) >= reachableAt then
      freshAt = at
      break
    end
  end
  assertTrue(freshAt ~= nil, "escalated silent stream recovers within one minute of reachability")
  assertTrue(freshAt - reachableAt <= 60,
    "escalated retry delay plus start timeout stays within one minute, recovered at "
      .. tostring(freshAt))
  assertTrue(replacementAt ~= nil and replacementAt - reachableAt >= 37,
    "silent stream replacement keeps a paced start deadline plus initial retry")
  assertEqual(silent.stopped, true, "escalated silent stream stopped before replacement")
end

-- 4d. Worst bounded request path: a request that stalls across reachability at
-- the capped retry delay is replaced by the 35 s watchdog on the next 1 s tick
-- and retried 20 s later, still reaching fresh status within one minute.
do
  local h = newHarness({ now = 9000 })
  h.controller:start()
  h.processOnline()
  assertTrue(h.isFresh(), "baseline fresh before worst-case request stall")
  assertTrue(h.data:refresh(), "refresh starts isolated request cycle")
  local stream = h.latestStream()
  assertTrue(stream ~= nil, "refresh starts a stream for the stall scenario")
  h.sendSnapshot(stream)
  local initialProviders = h.pendingProviders()
  assertTrue(initialProviders ~= nil, "refresh starts quota request")
  initialProviders.respond({ ok = true, status = 200, body = { connections = {} } })

  local function heartbeat()
    local currentStream = h.latestStream()
    assertTrue(currentStream ~= nil, "healthy stream remains active")
    currentStream.onLine(": ping")
    currentStream.onLine("")
  end
  local function respondProvidersIfPending()
    local providers = h.pendingProviders()
    if providers ~= nil then
      providers.respond({ ok = true, status = 200, body = { connections = {} } })
    end
  end
  local function failUsageAt(at)
    h.setNow(at)
    heartbeat()
    h.controller:update()
    respondProvidersIfPending()
    local call = h.pendingStats("today")
    assertTrue(call ~= nil, "pending usage request at " .. tostring(at))
    call.respond({ ok = false, status = 0, body = "" })
  end

  failUsageAt(9000)
  for _, at in ipairs({ 9002, 9006, 9014, 9030 }) do
    failUsageAt(at)
  end

  h.setNow(9050)
  heartbeat()
  h.controller:update()
  respondProvidersIfPending()
  local stalledRequest = h.pendingStats("today")
  assertTrue(stalledRequest ~= nil, "capped-delay retry starts at 9050")
  local stalledAt = 9050
  local reachableAt = stalledAt
  local freshAt = nil
  for at = reachableAt, reachableAt + 60 do
    h.setNow(at)
    heartbeat()
    h.controller:update()
    respondProvidersIfPending()
    if at >= stalledAt + 36 and not stalledRequest.done then
      stalledRequest.respond({ ok = false, status = 0, body = "" })
    end
    if stalledRequest.done then
      local guard = 0
      while true do
        guard = guard + 1
        assertTrue(guard < 10, "usage retry cycle completes")
        local call = h.pendingStats("today") or h.pendingStats("24h")
          or h.pendingStats("7d") or h.pendingStats("30d") or h.pendingStats("60d")
        if call == nil then break end
        call.respond({ ok = true, status = 200, body = usagePayload(2) })
      end
    end
    local state = h.controller:getState()
    if h.isFresh() and (state.usage_updated_at or 0) > stalledAt then
      freshAt = at
      break
    end
  end
  assertTrue(freshAt ~= nil, "stalled request recovers fresh status")
  assertTrue(freshAt - reachableAt <= 60,
    "worst bounded watchdog plus tick plus capped backoff stays within one minute")
end

-- 4e. Connectivity returning immediately after the capped stream retry is
-- scheduled must still honor the paced wait, and the silent replacement stream's
-- start deadline plus retry must fit the combined one-minute budget including
-- the one-second update tick.
do
  local h = newHarness({ now = 9500, config = { refresh_seconds = 120 } })
  h.controller:start()
  h.processOnline()
  assertTrue(h.isFresh(), "baseline fresh before capped retry across reachability")

  local failureAt = 9530
  for _, at in ipairs({ 9500, 9502, 9506, 9514, failureAt }) do
    h.setNow(at)
    h.controller:update()
    local stream = h.latestStream()
    assertTrue(stream ~= nil, "stream active before failure at " .. tostring(at))
    stream.close({ ok = false, status = 0 })
  end
  assertEqual(#h.streamCalls, 5, "escalated failures reached capped retry chain")

  local retryDueAt = failureAt + 20
  -- Connectivity returns immediately after the failure callback scheduled the
  -- capped retry; the next tick must still honor the full paced wait.
  local reachableAt = failureAt
  h.setNow(reachableAt)
  h.controller:update()
  assertEqual(#h.streamCalls, 5, "reachability just after capped schedule keeps paced wait")
  assertNil(h.latestStream(), "no stream starts before capped retry deadline")

  local silent = nil
  local startedAt = nil
  local replacementAt = nil
  local freshAt = nil
  for at = reachableAt + 1, reachableAt + 60 do
    h.setNow(at)
    h.controller:update()
    local stream = h.latestStream()
    if silent == nil then
      if at < retryDueAt then
        assertNil(stream, "capped retry stays paced before " .. tostring(retryDueAt))
      elseif stream ~= nil then
        silent = stream
        startedAt = at
      end
    elseif stream ~= nil and stream ~= silent then
      replacementAt = replacementAt or at
      h.sendSnapshot(stream)
    end
    local state = h.controller:getState()
    if state.activity_freshness == "fresh"
      and (state.activity_updated_at or 0) >= reachableAt then
      freshAt = at
      break
    end
  end
  assertEqual(startedAt, retryDueAt, "capped retry starts on its scheduled deadline")
  assertTrue(silent ~= nil, "silent stream accepted at capped retry deadline")
  assertTrue(freshAt ~= nil, "silent stream after capped retry recovers within one minute")
  assertTrue(freshAt - reachableAt <= 60,
    "capped backoff plus silent start deadline plus retry stays within one minute, recovered at "
      .. tostring(freshAt))
  assertTrue(replacementAt ~= nil and replacementAt - startedAt >= 37,
    "silent stream replacement keeps the paced start deadline and retry")
  assertEqual(silent.stopped, true, "silent stream after capped retry stopped before replacement")
end

-- 4f. A heartbeat-only replacement after the capped retry wait still hits the
-- bounded initial snapshot deadline, then retries with initial backoff inside
-- the one-minute target even though line liveness never stalled.
do
  local h = newHarness({ now = 10500, config = { refresh_seconds = 120 } })
  h.controller:start()
  h.processOnline()
  assertTrue(h.isFresh(), "baseline fresh before snapshot deadline scenario")

  local failureAt = 10530
  for _, at in ipairs({ 10500, 10502, 10506, 10514, failureAt }) do
    h.setNow(at)
    h.controller:update()
    local stream = h.latestStream()
    assertTrue(stream ~= nil, "stream active before failure at " .. tostring(at))
    stream.close({ ok = false, status = 0 })
  end
  assertEqual(#h.streamCalls, 5, "escalated failures reached capped retry chain")

  local retryDueAt = failureAt + 20
  local reachableAt = failureAt
  local heartbeatStream = nil
  local startedAt = nil
  local replacementAt = nil
  local freshAt = nil
  for at = reachableAt + 1, reachableAt + 60 do
    h.setNow(at)
    h.controller:update()
    local stream = h.latestStream()
    if heartbeatStream == nil then
      if at == retryDueAt then
        assertTrue(stream ~= nil, "capped retry starts heartbeat-only stream")
        heartbeatStream = stream
        startedAt = at
      elseif at < retryDueAt then
        assertNil(stream, "capped retry stays paced before " .. tostring(retryDueAt))
      end
    elseif stream == heartbeatStream then
      if (at - startedAt) % 25 == 0 and at > startedAt then
        stream.onLine(": ping")
        stream.onLine("")
      end
    elseif stream ~= nil then
      replacementAt = replacementAt or at
      h.sendSnapshot(stream)
    end
    local state = h.controller:getState()
    if state.activity_freshness == "fresh"
      and (state.activity_updated_at or 0) >= reachableAt then
      freshAt = at
      break
    end
  end
  assertEqual(startedAt, retryDueAt, "heartbeat-only stream starts at capped retry deadline")
  assertTrue(replacementAt ~= nil and replacementAt - startedAt >= 37,
    "heartbeat-only stream waits snapshot deadline plus initial retry")
  assertTrue(freshAt ~= nil, "heartbeat-only replacement recovers within one minute")
  assertTrue(freshAt - reachableAt <= 60,
    "capped backoff plus snapshot deadline plus tick plus retry stays within one minute, recovered at "
      .. tostring(freshAt))
  assertEqual(heartbeatStream.stopped, true, "heartbeat-only stream stopped at snapshot deadline")
end

-- 4g. Capped reconnect retry plus silent start deadline and initial retry still
-- reaches all three fresh kinds within one minute under nonzero 2 s stream/HTTP
-- response latency (not only instantaneous activity freshness).
do
  local h = newHarness({ now = 11500, config = { refresh_seconds = 120 } })
  h.controller:start()
  h.processOnline()
  assertTrue(h.isFresh(), "baseline all-kind fresh before capped latency scenario")

  local failureAt = 11530
  for _, at in ipairs({ 11500, 11502, 11506, 11514, failureAt }) do
    h.setNow(at)
    h.controller:update()
    -- Simulate offline HTTP during failures.
    while true do
      local pending = h.latestPending(function() return true end)
      if pending == nil then break end
      pending.respond({ ok = false, status = 0, body = "" })
    end
    local stream = h.latestStream()
    assertTrue(stream ~= nil, "stream active before failure at " .. tostring(at))
    stream.close({ ok = false, status = 0 })
  end
  assertEqual(#h.streamCalls, 5, "escalated failures reached capped retry chain")
  local retryDueAt = failureAt + 20
  local reachableAt = failureAt
  local latency = 2
  local httpDue = {}
  local streamDue = {}
  local silentStream = nil
  local startedAt = nil
  local replacementStream = nil
  local replacementStartedAt = nil
  local replacementSnapshotAt = nil
  local lastStatsResponseAt = nil
  local lastQuotaResponseAt = nil
  local freshAt = nil
  local function scheduleHttp(at)
    for _, call in ipairs(h.httpCalls) do
      if not call.done and httpDue[call] == nil then httpDue[call] = at + latency end
    end
  end
  local function respondHttpDue(at)
    local progressed = true
    while progressed do
      progressed = false
      for _, call in ipairs(h.httpCalls) do
        if not call.done and httpDue[call] ~= nil and httpDue[call] <= at then
          local url = call.request.url
          local response
          if url:find("/api/usage/stats?period=", 1, true) ~= nil then
            response = { ok = true, status = 200, body = usagePayload(3) }
            lastStatsResponseAt = at
          elseif url:find("/api/providers", 1, true) ~= nil then
            response = { ok = true, status = 200, body = { connections = {} } }
            lastQuotaResponseAt = at
          else
            response = { ok = false, status = 0, body = "" }
          end
          call.respond(response)
          progressed = true
        end
      end
      scheduleHttp(at)
    end
  end
  for at = reachableAt + 1, reachableAt + 60 do
    h.setNow(at)
    h.controller:update()
    local stream = h.latestStream()
    if silentStream == nil and stream ~= nil then
      assertEqual(at, retryDueAt, "capped retry starts silent replacement at deadline")
      silentStream = stream
      startedAt = at
    elseif stream ~= nil and stream ~= silentStream and stream ~= replacementStream then
      replacementStream = stream
      replacementStartedAt = at
    end
    if replacementStream ~= nil and replacementStream == stream and not stream.snapshot_sent
      and streamDue[stream] == nil then
      streamDue[stream] = at + latency
    end
    scheduleHttp(at)
    respondHttpDue(at)
    for dueStream, due in pairs(streamDue) do
      if due <= at and not dueStream.stopped and not dueStream.closed
        and not dueStream.snapshot_sent then
        h.sendSnapshot(dueStream)
        if dueStream == replacementStream then replacementSnapshotAt = at end
      end
    end
    local state = h.controller:getState()
    if h.isFresh()
      and (state.activity_updated_at or 0) >= reachableAt
      and (state.usage_updated_at or 0) >= reachableAt
      and (state.quota_fetched_at or 0) >= reachableAt then
      freshAt = at
      break
    end
  end
  assertTrue(silentStream ~= nil, "capped retry silent stream started")
  assertTrue(replacementStream ~= nil, "silent stream replaced within deadline")
  assertEqual(silentStream.stopped, true, "silent stream stopped before replacement")
  assertTrue(freshAt ~= nil, "all three fresh kinds recover with nonzero latency")
  assertTrue(freshAt - reachableAt <= 60,
    "capped retry + silent start + retry + 2s latency fits one minute, recovered at "
      .. tostring(freshAt and freshAt - reachableAt))
  local final = h.controller:getState()
  assertEqual(final.activity_freshness, "fresh", "nonzero-latency challenge: activity fresh")
  assertEqual(final.usage_freshness, "fresh", "nonzero-latency challenge: usage fresh")
  assertEqual(final.quotas_freshness, "fresh", "nonzero-latency challenge: quotas fresh")
  assertTrue(replacementStartedAt ~= nil and replacementSnapshotAt ~= nil,
    "replacement snapshot latency was scheduled")
  assertTrue(replacementSnapshotAt >= replacementStartedAt + latency,
    "replacement snapshot observed after nonzero response latency")
  assertTrue(lastStatsResponseAt ~= nil and final.usage_updated_at >= lastStatsResponseAt,
    "usage success time reflects nonzero response latency")
  assertTrue(lastQuotaResponseAt ~= nil and final.quota_fetched_at >= lastQuotaResponseAt,
    "quota success time reflects nonzero response latency")
  assertEqual(final.activity_updated_at, replacementSnapshotAt,
    "activity success time reflects delayed replacement snapshot")
end

-- 4h. Request-watchdog recovery with nonzero 2 s HTTP/snapshot latency and all
-- kinds updated after reachability: capped backoff, 35 s watchdog + 1 s tick,
-- bounded post-timeout retry, then five sequential 2 s stats periods must fit
-- the one-minute fresh-status target.
do
  local h = newHarness({ now = 12000, config = { refresh_seconds = 120 } })
  h.controller:start()
  h.processOnline()
  assertTrue(h.isFresh(), "baseline fresh before nonzero-latency watchdog scenario")
  assertTrue(h.data:refresh(), "isolated request cycle starts for watchdog latency test")
  local stream = h.latestStream()
  assertTrue(stream ~= nil, "refreshed stream active for latency scenario")
  local function heartbeat()
    stream.onLine(": ping")
    stream.onLine("")
  end
  h.decoded["watchdog-latency-base"] = { activeRequests = {}, recentRequests = {} }
  stream.onLine("data: watchdog-latency-base")
  stream.onLine("")
  local initialProviders = h.pendingProviders()
  assertTrue(initialProviders ~= nil, "initial quota provider request active")
  initialProviders.respond({ ok = true, status = 200, body = { connections = {} } })

  local function failUsageAt(at)
    h.setNow(at)
    heartbeat()
    h.controller:update()
    local providers = h.pendingProviders()
    if providers ~= nil then
      providers.respond({ ok = true, status = 200, body = { connections = {} } })
    end
    local call = h.pendingStats("today")
    assertTrue(call ~= nil, "pending usage request at " .. tostring(at))
    call.respond({ ok = false, status = 0, body = "" })
  end
  for _, at in ipairs({ 12000, 12002, 12006, 12014, 12030 }) do
    failUsageAt(at)
  end

  local reachableAt = 12050
  h.setNow(reachableAt)
  heartbeat()
  h.controller:update()
  assertTrue(h.data:refreshQuotas(), "quota refresh starts at reachability")
  local stalledRequest = h.pendingStats("today")
  assertTrue(stalledRequest ~= nil, "capped-delay usage retry starts stalled at reachability")
  local stalledProvider = h.pendingProviders()
  assertTrue(stalledProvider ~= nil, "quota provider request starts at reachability")

  local due = {}
  due[stalledRequest] = math.huge
  local latency = 2
  local stalledResponded = false
  local function schedulePending(at)
    for _, call in ipairs(h.httpCalls) do
      if not call.done and due[call] == nil then due[call] = at + latency end
    end
  end
  local function respondPair(call, at)
    local url = call.request.url
    if url:find("/api/usage/stats?period=", 1, true) ~= nil then
      call.respond({ ok = true, status = 200, body = usagePayload(4) })
    elseif url:find("/api/providers", 1, true) ~= nil then
      call.respond({ ok = true, status = 200, body = { connections = {} } })
    else
      call.respond({ ok = false, status = 0, body = "" })
    end
  end
  local function respondDue(at)
    local progressed = true
    while progressed do
      progressed = false
      for _, call in ipairs(h.httpCalls) do
        if not call.done and due[call] ~= nil and due[call] <= at then
          respondPair(call, at)
          progressed = true
        end
      end
      schedulePending(at)
    end
  end

  local freshAt = nil
  for at = reachableAt, reachableAt + 60 do
    h.setNow(at)
    heartbeat()
    h.controller:update()
    if at == reachableAt + latency then
      h.decoded["watchdog-latency-late"] = { activeRequests = {}, recentRequests = {} }
      stream.onLine("data: watchdog-latency-late")
      stream.onLine("")
    end
    if at >= reachableAt + 36 and not stalledResponded then
      stalledResponded = true
      stalledRequest.done = true
      stalledRequest.callback({ ok = false, status = 0, body = "" })
    end
    schedulePending(at)
    respondDue(at)
    local state = h.controller:getState()
    if h.isFresh()
      and (state.activity_updated_at or 0) >= reachableAt
      and (state.usage_updated_at or 0) >= reachableAt
      and (state.quota_fetched_at or 0) >= reachableAt then
      freshAt = at
      break
    end
  end
  assertTrue(stalledResponded, "stalled request was aborted by watchdog at reachability + 36 s")
  assertTrue(freshAt ~= nil, "nonzero-latency all-kind watchdog recovery reaches fresh")
  assertTrue(freshAt - reachableAt <= 60,
    "watchdog + tick + bounded timeout retry + 5x2 s stats latency fits one minute, got "
      .. tostring(freshAt and freshAt - reachableAt))
  local final = h.controller:getState()
  assertEqual(final.activity_freshness, "fresh", "latency watchdog activity fresh")
  assertEqual(final.usage_freshness, "fresh", "latency watchdog usage fresh")
  assertEqual(final.quotas_freshness, "fresh", "latency watchdog quotas fresh")
  assertTrue((final.activity_updated_at or 0) >= reachableAt + latency,
    "delayed snapshot activity freshness counted")
  assertTrue((final.quota_fetched_at or 0) >= reachableAt + latency,
    "delayed provider response quota freshness counted")
  assertTrue((final.usage_updated_at or 0) >= reachableAt + 44,
    "five sequential 2 s stats responses after timeout are counted")
end

-- 5. Repeated manual refreshes bound real authentication operations, not just
-- ignored callbacks; late completions release slots for the pending restart.
do
  local h = newHarness({ now = 7000, remember = false })
  h.controller:start()
  assertTrue(h.controller:login("concurrent-auth-secret"), "manual login accepted")
  assertEqual(#h.loginCalls, 1, "first login operation started")
  for _ = 1, 6 do
    assertTrue(h.controller:refresh(), "auth refresh accepted")
  end
  assertTrue(h.getMaxActiveLogins() <= AUTH_CONCURRENCY_LIMIT,
    "real login concurrency stays bounded, got " .. tostring(h.getMaxActiveLogins()))
  assertTrue(h.getActiveLogins() <= AUTH_CONCURRENCY_LIMIT,
    "active login operations stay bounded")
  local launched = #h.loginCalls
  assertTrue(launched <= AUTH_CONCURRENCY_LIMIT, "repeated refresh does not launch unbounded logins")

  local first = h.loginCalls[1]
  first.respond({ outcome = "success", cookie = "auth_token=late-old-cookie" })
  assertEqual(h.controller:getState().status, "connecting", "late superseded login cannot connect")
  assertTrue(#h.loginCalls > launched, "pending refresh starts after a real slot is released")
  h.processOnline({ outcome = "success", cookie = "auth_token=newest-cookie" })
  assertEqual(h.controller:getState().status, "connected", "latest bounded refresh connects")
  assertTrue(h.getMaxActiveLogins() <= AUTH_CONCURRENCY_LIMIT, "login concurrency remained bounded")
  assertSecretsAbsent(h.emits, { "concurrent-auth-secret", "late-old-cookie", "newest-cookie" }, "refresh auth emits")

  local cli = newHarness({
    now = 7500,
    remember = false,
    config = { auth_mode = "cli_token" },
    files = {
      ["/cli/machine-id"] = "observer-machine",
      ["/cli/auth/cli-secret"] = "local-cli-secret",
    },
  })
  cli.controller:start()
  assertEqual(#cli.httpCalls, 1, "CLI probe starts")
  for _ = 1, 6 do
    assertTrue(cli.controller:refresh(), "CLI refresh accepted")
  end
  assertTrue(cli.getMaxActiveHttp() <= AUTH_CONCURRENCY_LIMIT,
    "real CLI probe concurrency stays bounded, got " .. tostring(cli.getMaxActiveHttp()))
  assertTrue(#cli.httpCalls <= AUTH_CONCURRENCY_LIMIT, "repeated CLI refresh does not launch unbounded probes")
  cli.httpCalls[1].respond({ ok = true, status = 200, body = {} })
  assertTrue(#cli.httpCalls > 1, "pending CLI refresh starts after slot release")
  cli.processOnline()
  assertEqual(cli.controller:getState().status, "connected", "latest CLI probe connects")
  assertTrue(cli.getMaxActiveHttp() <= HTTP_CONCURRENCY_LIMIT, "combined data and auth HTTP stays bounded")

  local load = newHarness({ now = 7600, pendingLoads = true })
  load.controller:start()
  assertEqual(#load.secretCalls.load, 1, "remembered lookup starts")
  for _ = 1, 6 do
    assertTrue(load.controller:refresh(), "lookup refresh accepted")
  end
  assertTrue(load.getMaxActiveSecret() <= AUTH_CONCURRENCY_LIMIT,
    "real secret-store lookup concurrency stays bounded, got " .. tostring(load.getMaxActiveSecret()))
  assertTrue(#load.secretCalls.load <= AUTH_CONCURRENCY_LIMIT, "repeated refresh does not launch unbounded lookups")
  load.secretCalls.load[1].respond({ ok = true, secret = "stored-lifecycle-secret" })
  assertTrue(#load.secretCalls.load >= 2, "pending lookup starts after slot release")
  local guard = 0
  while load.controller:getState().status ~= "connected" and guard < 10 do
    guard = guard + 1
    local pendingLoad = nil
    for index = #load.secretCalls.load, 1, -1 do
      local call = load.secretCalls.load[index]
      if not call.done then pendingLoad = call break end
    end
    if pendingLoad ~= nil then
      pendingLoad.respond({ ok = true, secret = "stored-lifecycle-secret" })
    end
    load.processOnline()
  end
  assertEqual(load.controller:getState().status, "connected", "latest lookup login connects")
  assertTrue(load.getMaxActiveSecret() <= AUTH_CONCURRENCY_LIMIT, "secret lookup concurrency stayed bounded")
end

-- 6. Repeated data refreshes and session restarts keep actual in-flight HTTP
-- requests bounded; old callbacks release slots without overwriting latest data.
do
  local h = newHarness({ now = 8000, remember = false })
  h.controller:start()
  assertTrue(h.controller:login("data-concurrency-secret"), "data session login accepted")
  h.loginCalls[1].respond({ outcome = "success", cookie = "auth_token=data-concurrency-cookie" })
  assertEqual(h.getActiveHttp(), 2, "initial usage and quota requests are in flight")
  assertEqual(h.getActiveStreams(), 1, "initial stream is active")

  for index = 1, 4 do
    h.setNow(8000 + index)
    h.data:stop()
    h.data:setSession("http://localhost:20128", function(accept)
      return { "Accept: " .. accept, "Cookie: auth_token=data-concurrency-cookie" }
    end)
    assertTrue(h.getActiveHttp() <= HTTP_CONCURRENCY_LIMIT,
      "real data HTTP concurrency stays bounded at restart " .. tostring(index)
      .. ", got " .. tostring(h.getActiveHttp()))
    assertTrue(h.getActiveStreams() <= 1,
      "only one real stream stays active at restart " .. tostring(index)
      .. ", got " .. tostring(h.getActiveStreams()))
  end
  assertTrue(h.getMaxActiveHttp() <= HTTP_CONCURRENCY_LIMIT,
    "peak real data HTTP concurrency stays bounded, got " .. tostring(h.getMaxActiveHttp()))

  -- Advancing past the plugin request watchdog must not free slots while the
  -- host operations are still physically live, and recovery must wait for real
  -- host completions instead of overrunning the physical concurrency cap.
  local beforeWatchdog = #h.httpCalls
  -- Advance past the watchdog for the oldest live requests, but stay inside
  -- the 35 s queue deadline of the latest generation's queued provider list.
  h.setNow(8036)
  h.controller:update()
  assertEqual(#h.httpCalls, beforeWatchdog,
    "request watchdog does not launch work while physical slots remain occupied")
  assertTrue(h.getActiveHttp() <= HTTP_CONCURRENCY_LIMIT,
    "watchdog keeps real in-flight count bounded, got " .. tostring(h.getActiveHttp()))
  assertTrue(h.getMaxActiveHttp() <= HTTP_CONCURRENCY_LIMIT,
    "watchdog never raises peak real concurrency, got " .. tostring(h.getMaxActiveHttp()))

  -- Complete older physical requests; queued work for the latest generation
  -- starts only as real slots become available.
  local oldPending = {}
  for _, call in ipairs(h.httpCalls) do
    if not call.done then oldPending[#oldPending + 1] = call end
  end
  assertTrue(#oldPending > 0, "old physical requests remain pending")
  local responded = 0
  for _, call in ipairs(oldPending) do
    call.respond({ ok = false, status = 0, body = "" })
    responded = responded + 1
    if responded >= 4 then break end
  end
  assertTrue(h.getActiveHttp() <= HTTP_CONCURRENCY_LIMIT, "late callbacks keep real concurrency bounded")
  h.processOnline()
  local final = h.data:snapshot()
  assertEqual(final.usage_freshness, "fresh", "latest generation usage eventually completes")
  assertEqual(final.quotas_freshness, "fresh", "latest generation quotas eventually complete")
  assertEqual(final.activity_freshness, "fresh", "latest generation stream eventually completes")
  assertTrue(h.getMaxActiveHttp() <= HTTP_CONCURRENCY_LIMIT, "real data HTTP concurrency never exceeded bound")
end

print("observer lifecycle tests passed")
