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

local function newHarness(options)
  options = options or {}
  local settings = {
    auth_mode = "password",
    base_url = "http://localhost:20128",
    remember_password = false,
    cli_token_path = "~/.9router",
    refresh_seconds = 5,
    show_model_label = true,
    busy_hold_seconds = 12,
  }
  for key, value in pairs(options.config or {}) do settings[key] = value end
  local files = options.files or {}
  local decoded = options.decodeTable or {}
  local now = options.now or 100
  local httpCalls = {}
  local streamCalls = {}
  local loginCalls = {}
  local secretCalls = { load = {}, store = {}, erase = {} }
  local emits = {}
  local eraseHandler = options.eraseHandler
  local data = ObserverData.new({
    host = {
      getConfig = function(key) return settings[key] end,
      decode = function(body)
        if type(body) == "table" then return body end
        return decoded[body]
      end,
    },
    clock = function() return now end,
    http = function(request, callback)
      httpCalls[#httpCalls + 1] = { request = request, callback = callback }
      return options.httpAcceptReturn == nil and true or options.httpAcceptReturn
    end,
    httpStream = function(request, onLine, onClose)
      local call = { request = request, onLine = onLine, onClose = onClose }
      streamCalls[#streamCalls + 1] = call
      return { stop = function() call.stopped = true end }
    end,
  })
  local controller = Controller.new({
    host = {
      getConfig = function(key) return settings[key] end,
      readFile = function(path) return files[path], files[path] == nil and "not found" or nil end,
      expandPath = function(path) return path end,
      pluginDataDir = function() return "/data/observer-controller-data-test" end,
      fileExists = function(path) return files[path] ~= nil end,
      writeFile = function(path, content) files[path] = content; return true end,
      removeFile = function(path) files[path] = nil; return true end,
    },
    clock = function() return now end,
    http = function(request, callback)
      httpCalls[#httpCalls + 1] = { request = request, callback = callback }
      return options.httpAcceptReturn == nil and true or options.httpAcceptReturn
    end,
    login = function(baseUrl, password, callback)
      loginCalls[#loginCalls + 1] = { base_url = baseUrl, password = password, callback = callback }
      return true
    end,
    secretStore = {
      load = function(scope, callback)
        secretCalls.load[#secretCalls.load + 1] = { scope = scope }
        if options.loadHandler then return options.loadHandler(scope, callback) end
        callback(options.loadResult or { ok = true, secret = nil })
      end,
      store = function(scope, secret, callback)
        secretCalls.store[#secretCalls.store + 1] = { scope = scope, secret = secret }
        if options.storeHandler then return options.storeHandler(scope, secret, callback) end
        callback(options.storeResult or { ok = true })
      end,
      erase = function(scope, callback)
        secretCalls.erase[#secretCalls.erase + 1] = { scope = scope }
        if eraseHandler then return eraseHandler(scope, callback) end
        callback(options.eraseResult or { ok = true })
      end,
    },
    data = data,
    publish = function(state) emits[#emits + 1] = state end,
  })
  return {
    controller = controller,
    data = data,
    settings = settings,
    httpCalls = httpCalls,
    streamCalls = streamCalls,
    loginCalls = loginCalls,
    secretCalls = secretCalls,
    emits = emits,
    decoded = decoded,
    files = files,
    setNow = function(value) now = value end,
  }
end

local function headerText(request)
  return table.concat(request.headers or {}, "\n")
end

local function findHttp(h, predicate)
  for index, call in ipairs(h.httpCalls) do
    if predicate(call.request) then return call, index end
  end
  return nil
end

-- 1. Successful password login starts data with session auth but never publishes secrets.
do
  local h = newHarness({ decodeTable = {
    stats = {
      totalRequests = 4, totalCost = 0.5, totalPromptTokens = 12,
      totalCompletionTokens = 6, totalCachedTokens = 2,
      activeRequests = {}, recentRequests = {}, byModel = {},
    },
  } })
  h.controller:start()
  assertEqual(#h.httpCalls, 0, "fresh setup starts no data requests")
  assertEqual(#h.streamCalls, 0, "fresh setup starts no stream")
  assertTrue(h.controller:login("login-password-secret"), "login accepted")
  h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=session-cookie-secret" })
  assertEqual(h.controller:getState().status, "connected", "login connected")
  assertEqual(#h.streamCalls, 1, "connected login starts live stream")
  local stats = findHttp(h, function(request) return contains(request.url, "/api/usage/stats?period=today") end)
  assertTrue(stats ~= nil, "connected login starts usage fetch")
  assertTrue(contains(headerText(h.streamCalls[1].request), "Cookie: auth_token=session-cookie-secret"), "stream gets session cookie")
  assertTrue(contains(headerText(stats.request), "Cookie: auth_token=session-cookie-secret"), "usage gets session cookie")

  local initial = h.emits[#h.emits]
  assertEqual(initial.activity_available, false, "data starts unavailable")
  assertNil(initial.period_totals.today, "usage totals start unavailable")
  assertSecretsAbsent(h.emits, { "login-password-secret", "session-cookie-secret" }, "connected login emits")

  stats.callback({ ok = true, status = 200, body = "stats" })
  local updated = h.controller:getState()
  assertEqual(updated.status, "connected", "data update keeps connected auth")
  assertEqual(updated.period_totals.today.requests, 4, "data update is merged into published state")
  assertEqual(updated.period_totals.today.cost, 0.5, "usage cost merged")
  assertSecretsAbsent(h.emits, { "login-password-secret", "session-cookie-secret" }, "data emits")

  assertEqual(h.controller:refresh(), true, "refresh delegates to data controller while connected")
  assertEqual(#h.streamCalls, 2, "manual refresh restarts stream")
  assertTrue(h.streamCalls[1].stopped == true, "manual refresh stops old stream")
end

-- 2. Data layer session rejection renews with the current in-run password and
-- stops old data work; CLI-token rejection asks for action instead.
do
  local h = newHarness()
  h.controller:start()
  h.controller:login("session-password")
  h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=expired-cookie" })
  local firstStats = findHttp(h, function(request) return contains(request.url, "/api/usage/stats?period=today") end)
  assertTrue(firstStats ~= nil, "first session starts data")
  firstStats.callback({ ok = true, status = 401, body = "expired" })
  local state = h.controller:getState()
  assertEqual(state.status, "connecting", "session rejection starts fresh login")
  assertEqual(#h.loginCalls, 2, "session rejection renews once with current password")
  assertEqual(h.loginCalls[2].password, "session-password", "renewal uses in-run password")
  assertTrue(h.streamCalls[1].stopped == true, "old data stream stops on rejection")
  assertEqual(state.activity_available, false, "session rejection does not keep stale active data")
  h.loginCalls[2].callback({ outcome = "success", cookie = "auth_token=renewed-cookie" })
  assertEqual(h.controller:getState().status, "connected", "renewed session connects")
  assertEqual(#h.streamCalls, 2, "renewed session starts fresh stream")
  local todayRequests = {}
  for _, call in ipairs(h.httpCalls) do
    if contains(call.request.url, "/api/usage/stats?period=today") then todayRequests[#todayRequests + 1] = call end
  end
  assertTrue(#todayRequests >= 2, "renewed session requests fresh usage data")
  assertTrue(contains(headerText(todayRequests[#todayRequests].request), "Cookie: auth_token=renewed-cookie"), "renewed session uses new cookie")
  assertSecretsAbsent(h.emits, { "session-password", "expired-cookie", "renewed-cookie" }, "renewed session emits")

  local token = "b2239f2cb0eea829"
  local cli = newHarness({
    config = { auth_mode = "cli_token", cli_token_path = "/cli" },
    files = {
      ["/cli/machine-id"] = "observer-machine\n",
      ["/cli/auth/cli-secret"] = "local-cli-secret\n",
    },
  })
  cli.controller:start()
  cli.httpCalls[1].callback({ ok = true, status = 200, body = "{}" })
  assertEqual(cli.controller:getState().status, "connected", "CLI token connected")
  local cliStats = findHttp(cli, function(request) return contains(request.url, "/api/usage/stats?period=today") end)
  assertTrue(cliStats ~= nil, "CLI data request starts")
  cliStats.callback({ ok = true, status = 401, body = "denied" })
  local cliState = cli.controller:getState()
  assertEqual(cliState.status, "authentication_required", "CLI data rejection requires action")
  assertEqual(cliState.reason, "Session expired", "CLI data rejection reason")
  assertEqual(#cli.loginCalls, 0, "CLI mode does not submit password login")
  assertSecretsAbsent(cli.emits, { token, "observer-machine", "local-cli-secret" }, "CLI rejection emits")
end

-- 3. Logout clears session/data and removes the remembered password; storage failure stays visible.
do
  local h = newHarness({
    config = { remember_password = true },
    decodeTable = {
      stats = { totalRequests = 2, totalCost = 0, totalPromptTokens = 1, totalCompletionTokens = 1, totalCachedTokens = 0, activeRequests = {}, recentRequests = {}, byModel = {} },
    },
  })
  h.controller:start()
  h.controller:login("remembered-logout-password")
  h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=logout-cookie" })
  local stats = findHttp(h, function(request) return contains(request.url, "/api/usage/stats?period=today") end)
  stats.callback({ ok = true, status = 200, body = "stats" })
  assertEqual(h.controller:getState().period_totals.today.requests, 2, "data present before logout")
  assertTrue(h.controller:logout(), "logout accepted")
  local state = h.controller:getState()
  assertEqual(state.status, "authentication_required", "logout needs fresh sign-in")
  assertEqual(state.reason, "Signed out", "logout reason")
  assertEqual(#h.secretCalls.erase, 1, "logout clears remembered password")
  assertEqual(h.secretCalls.erase[1].scope, "http://localhost:20128", "logout clears only this server scope")
  assertNil(state.period_totals.today, "logout clears fetched data")
  assertEqual(state.activity_available, false, "logout clears activity")
  assertSecretsAbsent(h.emits, { "remembered-logout-password", "logout-cookie" }, "logout emits")
end

do
  local h = newHarness({
    config = { remember_password = true },
    eraseResult = { ok = false, error = "secret-tool unavailable" },
  })
  h.controller:start()
  h.controller:login("logout-failure-password")
  h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=logout-failure-cookie" })
  h.controller:logout()
  local state = h.controller:getState()
  assertEqual(state.status, "authentication_required", "logout still succeeds when clear fails")
  assertEqual(state.storage_status, "failed", "clear failure classified")
  assertTrue(state.storage_warning ~= nil and state.storage_warning ~= "", "clear failure warning visible")
  assertTrue(not contains(state.storage_warning, "secret-tool unavailable"), "adapter detail not shown")
  assertSecretsAbsent(h.emits, { "logout-failure-password", "logout-failure-cookie" }, "logout failure emits")
end

-- 3b. Connected password update stops the old session data and starts fresh with the new cookie.
do
  local h = newHarness({ config = { remember_password = true } })
  h.controller:start()
  h.controller:login("initial-data-password")
  h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=initial-data-cookie" })
  assertEqual(h.controller:getState().status, "connected", "initial session connected")
  local initialStream = h.streamCalls[1]
  assertTrue(initialStream ~= nil, "initial session stream started")

  assertTrue(h.controller:login("rotated-data-password"), "connected data update starts")
  assertEqual(h.controller:getState().status, "connecting", "connected data update reports connecting")
  assertTrue(initialStream.stopped == true, "connected update stops old stream before replacement")
  assertEqual(#h.loginCalls, 2, "connected data update submits replacement login")
  assertEqual(h.loginCalls[2].password, "rotated-data-password", "connected data update uses replacement password")

  h.loginCalls[2].callback({ outcome = "success", cookie = "auth_token=rotated-data-cookie" })
  assertEqual(h.controller:getState().status, "connected", "replacement session connected")
  assertEqual(#h.streamCalls, 2, "connected update starts a fresh stream")
  local replacementStreamHeaders = table.concat(h.streamCalls[2].request.headers or {}, "\n")
  assertTrue(contains(replacementStreamHeaders, "Cookie: auth_token=rotated-data-cookie"),
    "replacement stream uses new cookie")
  assertTrue(not contains(replacementStreamHeaders, "initial-data-cookie"),
    "replacement stream never uses old cookie")
  local replacementStats = nil
  for index = #h.httpCalls, 1, -1 do
    local call = h.httpCalls[index]
    if contains(call.request.url, "/api/usage/stats?period=today") then
      replacementStats = call
      break
    end
  end
  assertTrue(replacementStats ~= nil, "connected update starts fresh usage fetch")
  assertTrue(contains(headerText(replacementStats.request), "Cookie: auth_token=rotated-data-cookie"),
    "replacement usage uses new cookie")
  assertTrue(not contains(headerText(replacementStats.request), "initial-data-cookie"),
    "replacement usage never uses old cookie")
  for _, event in ipairs(h.emits) do
    assertTrue(event.reason ~= "Signed out", "connected data update never logs out")
  end
  assertSecretsAbsent(h.emits, { "initial-data-password", "rotated-data-password", "initial-data-cookie", "rotated-data-cookie" }, "connected data update emits")
end

-- 3c. A connected password replacement does not publish an intermediate
-- connected/stale snapshot before reporting the replacement sign-in state.
do
  local h = newHarness({ config = { remember_password = true } })
  h.controller:start()
  h.controller:login("initial-replacement-password")
  h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=initial-replacement-cookie" })
  assertEqual(h.controller:getState().status, "connected", "initial session connected")

  local emittedBefore = #h.emits
  local snapshots = 0
  local original = h.data.snapshot
  h.data.snapshot = function(self)
    snapshots = snapshots + 1
    return original(self)
  end
  assertTrue(h.controller:login("updated-replacement-password"), "connected replacement starts")
  assertEqual(#h.emits, emittedBefore + 1, "connected replacement publishes one transition state")
  assertEqual(h.emits[#h.emits].status, "connecting", "connected replacement first publishes connecting")
  assertEqual(snapshots, 1, "connected replacement snapshots the transition once")
  assertSecretsAbsent(h.emits, {
    "initial-replacement-password", "updated-replacement-password",
    "auth_token=initial-replacement-cookie",
  }, "connected replacement transition emits")
end

-- 3d. Cheap URL lookup returns the configured server without building a snapshot.
do
  local h = newHarness({ config = { remember_password = true } })
  h.controller:start()
  local snapshots = 0
  local original = h.data.snapshot
  h.data.snapshot = function(self)
    snapshots = snapshots + 1
    return original(self)
  end
  assertEqual(h.controller:getBaseUrl(), "http://localhost:20128", "cheap base URL lookup")
  assertEqual(snapshots, 0, "cheap base URL lookup builds no data snapshot")
end

-- 4. CLI-token mode uses the derived token for data requests and keeps it out of published state.
do
  local token = "b2239f2cb0eea829"
  local h = newHarness({
    config = { auth_mode = "cli_token", cli_token_path = "/cli" },
    files = {
      ["/cli/machine-id"] = "observer-machine\n",
      ["/cli/auth/cli-secret"] = "local-cli-secret\n",
    },
  })
  h.controller:start()
  local probe = h.httpCalls[1].callback
  probe({ ok = true, status = 200, body = "{}" })
  assertEqual(h.controller:getState().status, "connected", "CLI probe connects")
  assertEqual(#h.streamCalls, 1, "CLI connection starts stream")
  local stats = findHttp(h, function(request) return contains(request.url, "/api/usage/stats?period=today") end)
  assertTrue(contains(headerText(h.streamCalls[1].request), "x-9r-cli-token: " .. token), "stream uses CLI token header")
  assertTrue(contains(headerText(stats.request), "x-9r-cli-token: " .. token), "usage uses CLI token header")
  assertSecretsAbsent(h.emits, { token, "observer-machine", "local-cli-secret" }, "CLI data emits")
end

-- 5. Changing server resets data from the previous server and update delegates to data.
do
  local h = newHarness({
    config = { remember_password = true },
    decodeTable = {
      stats = { totalRequests = 9, totalCost = 1, totalPromptTokens = 9, totalCompletionTokens = 9, totalCachedTokens = 0, activeRequests = {}, recentRequests = {}, byModel = {} },
    },
  })
  h.controller:start() -- no stored password -> unconfigured
  h.controller:login("first-server-password")
  h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=first-cookie" })
  local stats = findHttp(h, function(request) return contains(request.url, "http://localhost:20128/api/usage/stats?period=today") end)
  stats.callback({ ok = true, status = 200, body = "stats" })
  assertEqual(h.controller:getState().period_totals.today.requests, 9, "first server data loaded")
  h.settings.base_url = "https://second.example:20128"
  h.settings.remember_password = false
  h.controller:onConfigChanged()
  local state = h.controller:getState()
  assertEqual(state.status, "unconfigured", "changed server requires fresh setup")
  assertNil(state.period_totals.today, "changed server clears old server data")
  assertEqual(state.activity_available, false, "changed server clears old activity")
  assertEqual(h.controller:refresh(), true, "refresh while not connected retries auth")
end

-- 6. Recovery state is published through the controller, periodic updates
-- replace stalled requests, and refresh restarts stuck work without letting
-- superseded responses overwrite newer results.
do
  local h = newHarness({ now = 500, decodeTable = {} })
  h.settings.refresh_seconds = 120
  local function append(name, value) h.decoded[name] = value end
  append("stream-recovery-1", {
    activeRequests = { { model = "claude-sonnet", provider = "antigravity", count = 1 } },
    recentRequests = { { model = "claude-sonnet", provider = "antigravity", timestamp = "2026-12-28T10:00:00Z" } },
  })
  append("stream-recovery-2", {
    activeRequests = { { model = "gpt-5", provider = "openai", count = 1 } },
    recentRequests = { { model = "gpt-5", provider = "openai", timestamp = "2026-12-28T10:01:00Z" } },
  })
  local function payload(requests)
    return {
      totalRequests = requests, totalCost = 0.2, totalPromptTokens = 10,
      totalCompletionTokens = 5, totalCachedTokens = 0, activeRequests = {},
      recentRequests = {}, byModel = {},
    }
  end
  local function pendingStats(period)
    for _, call in ipairs(h.httpCalls) do
      if call.request.url == "http://localhost:20128/api/usage/stats?period=" .. period
        and not call.done then return call end
    end
    return nil
  end
  local function respondStats(requests)
    for _, period in ipairs({ "today", "24h", "7d", "30d", "60d" }) do
      local call = pendingStats(period)
      assertTrue(call ~= nil, "pending stats request for " .. period)
      call.done = true
      call.callback({ ok = true, status = 200, body = payload(requests) })
    end
  end
  local function respondProvidersEmpty()
    local call = nil
    for _, candidate in ipairs(h.httpCalls) do
      if candidate.request.url == "http://localhost:20128/api/providers"
        and not candidate.done then call = candidate end
    end
    assertTrue(call ~= nil, "pending providers request")
    call.done = true
    call.callback({ ok = true, status = 200, body = { connections = {} } })
  end

  h.controller:start()
  h.controller:login("recovery-password-secret")
  h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=recovery-cookie" })
  respondProvidersEmpty()
  respondStats(3)
  local stream1 = h.streamCalls[1]
  stream1.onLine("data: stream-recovery-1")
  stream1.onLine("")
  local live = h.controller:getState()
  assertEqual(live.activity_freshness, "fresh", "controller publishes activity freshness")
  assertEqual(live.usage_freshness, "fresh", "controller publishes usage freshness")
  assertEqual(live.busy, true, "fresh stream is busy")

  stream1.onClose({ ok = true, status = 200 })
  local stale = h.controller:getState()
  assertEqual(stale.activity_freshness, "stale", "stream close marks published activity stale")
  assertEqual(stale.busy, false, "stale activity not published busy")
  assertEqual(stale.reconnecting, true, "controller publishes reconnecting")
  assertEqual(stale.last_model, "claude-sonnet", "controller keeps last model")

  h.setNow(510)
  h.controller:update()
  assertEqual(#h.streamCalls, 2, "controller update reconnects stream")
  local stream2 = h.streamCalls[2]
  stream2.onLine("data: stream-recovery-2")
  stream2.onLine("")
  assertEqual(h.controller:getState().activity_freshness, "fresh", "reconnected stream fresh")
  -- The stream outage forces usage and quota refresh even with a long poll interval.
  h.setNow(515)
  respondProvidersEmpty()
  respondStats(3)
  assertEqual(h.controller:getState().usage_freshness, "fresh", "forced refresh restores usage")

  -- Advance to the next usage poll with bounded heartbeat evidence, then let
  -- the request stall past its watchdog while the stream stays healthy.
  for at = 545, 1205, 30 do
    h.setNow(at)
    stream2.onLine(": ping")
    stream2.onLine("")
  end
  h.setNow(1235)
  stream2.onLine(": ping")
  stream2.onLine("")
  h.controller:update()
  respondProvidersEmpty()
  local stalled = pendingStats("today")
  assertTrue(stalled ~= nil, "periodic usage poll starts")
  h.setNow(1260)
  stream2.onLine(": ping")
  stream2.onLine("")
  h.setNow(1273)
  stream2.onLine(": ping")
  stream2.onLine("")
  h.controller:update()
  local stalledState = h.controller:getState()
  assertEqual(stalledState.usage_freshness, "stale", "watchdog stale usage published")
  assertEqual(stalledState.period_totals.today.requests, 3, "last-known usage preserved")
  assertTrue(stalledState.usage_reason ~= nil and stalledState.usage_reason ~= "", "published stale reason")
  assertEqual(stalledState.activity_freshness, "fresh", "healthy stream unaffected by usage stall")

  -- Refresh restarts stuck work and ignores the superseded response.
  assertTrue(h.controller:refresh(), "connected refresh accepted")
  assertEqual(stream2.stopped, true, "refresh stops old stream")
  assertEqual(#h.streamCalls, 3, "refresh starts a fresh stream")
  assertTrue(stalled.callback ~= nil, "stalled callback still referenceable")
  stalled.done = true
  stalled.callback({ ok = true, status = 200, body = payload(99) })
  respondProvidersEmpty()
  respondStats(8)
  local stream3 = h.streamCalls[3]
  stream3.onLine("data: stream-recovery-1")
  stream3.onLine("")
  local recovered = h.controller:getState()
  assertEqual(recovered.period_totals.today.requests, 8, "late old response cannot overwrite refreshed data")
  assertEqual(recovered.usage_freshness, "fresh", "refresh recovered usage")
  assertEqual(recovered.activity_freshness, "fresh", "refresh recovered activity")
  assertEqual(recovered.reconnecting, false, "refresh cleared reconnecting")
  assertSecretsAbsent(h.emits, { "recovery-password-secret", "recovery-cookie" }, "recovery emits")
end

-- 6b. A partial recentRequests-only stream frame publishes its cleared active
-- state and recent update to the controller's published UI state.
do
  local h = newHarness({
    now = 800,
    config = { refresh_seconds = 120 },
    decodeTable = {
      initial = {
        activeRequests = { { model = "live-model", provider = "openai", count = 1 } },
        recentRequests = {
          { model = "live-model", provider = "openai", timestamp = "2026-12-28T10:00:00Z" },
        },
      },
      partial = {
        recentRequests = {
          { model = "partial-model", provider = "openai", timestamp = "2026-12-28T10:01:00Z" },
        },
      },
    },
  })
  h.controller:start()
  h.controller:login("publication-password")
  h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=publication-cookie" })
  local stream = h.streamCalls[1]
  stream.onLine("data: initial")
  stream.onLine("")
  local before = h.emits[#h.emits]
  assertEqual(before.active_requests[1].model, "live-model", "initial stream publish has active activity")
  local emittedBefore = #h.emits
  stream.onLine("data: partial")
  stream.onLine("")
  assertTrue(#h.emits > emittedBefore, "partial recentRequests frame publishes a state update")
  local published = h.emits[#h.emits]
  assertEqual(#published.active_requests, 0, "published state clears stale active requests")
  assertEqual(published.busy, false, "published partial frame does not trigger busy hold")
  assertEqual(published.last_model, "partial-model", "published state carries recent-only update")
  assertEqual(#published.recent_requests, 1, "published state carries recent request list")
end

-- 7. Unsupported provider quota responses stay per-account unavailable and do
-- not publish reconnecting state while other usage, activity and quotas work.
do
  local h = newHarness({
    decodeTable = {
      stats = {
        totalRequests = 4, totalCost = 0.5, totalPromptTokens = 12,
        totalCompletionTokens = 6, totalCachedTokens = 2,
        activeRequests = {}, recentRequests = {}, byModel = {},
      },
      providers = {
        connections = {
          { id = "custom", provider = "openai-compatible-chat", name = "Custom", isActive = true },
        },
      },
      unsupported = { message = "Usage not available for this connection" },
    },
  })
  h.controller:start()
  h.controller:login("unsupported-quota-password")
  h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=unsupported-quota-cookie" })
  h.streamCalls[1].onLine(": ping")
  h.streamCalls[1].onLine("")
  for _, period in ipairs({ "today", "24h", "7d", "30d", "60d" }) do
    local call = findHttp(h, function(request)
      return request.url == "http://localhost:20128/api/usage/stats?period=" .. period
    end)
    call.callback({ ok = true, status = 200, body = "stats" })
  end
  local providers = findHttp(h, function(request)
    return request.url == "http://localhost:20128/api/providers"
  end)
  providers.callback({ ok = true, status = 200, body = "providers" })
  local quota = findHttp(h, function(request)
    return request.url == "http://localhost:20128/api/usage/custom"
  end)
  quota.callback({ ok = true, status = 200, body = "unsupported" })
  local state = h.controller:getState()
  assertEqual(state.quotas_freshness, "fresh", "published quotas stay fresh with unsupported account")
  assertEqual(state.quotas[1].available, false, "published unsupported account is unavailable")
  assertEqual(state.reconnecting, false, "published state is not reconnecting")
  assertEqual(state.usage_freshness, "fresh", "usage remains fresh")
  assertSecretsAbsent(h.emits, { "unsupported-quota-password", "unsupported-quota-cookie" }, "unsupported quota emits")
end

-- 7b. A connected idle Observer keeps healthy activity/usage and a Codex
-- success→401 account locally stale (without global reconnecting), preserves
-- its last-known rows/timestamp, and recovers on the paced retry.
do
  local base = "http://localhost:20128"
  local providersUrl = base .. "/api/providers"
  local h = newHarness({
    now = 1000,
    decodeTable = {
      idleSnapshot = {
        activeRequests = {},
        recentRequests = {
          { model = "gpt-5", provider = "codex", timestamp = "2026-12-28T10:00:00Z" },
        },
      },
      stats = {
        totalRequests = 4, totalCost = 0.5, totalPromptTokens = 12,
        totalCompletionTokens = 6, totalCachedTokens = 2,
        activeRequests = {}, recentRequests = {}, byModel = {},
      },
      providers = {
        connections = {
          { id = "codex-good", provider = "codex", name = "Codex A", isActive = true },
          { id = "codex-bad", provider = "codex", name = "Codex B", isActive = true },
        },
      },
      codexGood = {
        plan = "Pro",
        quotas = {
          session = { displayName = "Session", used = 12, total = 100, remainingPercentage = 88 },
        },
      },
      codexBadInitial = {
        plan = "Team",
        quotas = {
          weekly = { displayName = "Weekly", used = 25, total = 50, remainingPercentage = 50 },
        },
      },
      codexBadDown = { message = "Codex connected. Usage API temporarily unavailable (401)." },
      codexBadRecovered = {
        plan = "Team",
        quotas = {
          weekly = { displayName = "Weekly", used = 35, total = 50, remainingPercentage = 30 },
        },
      },
    },
  })
  local function nextPending(url)
    for index = #h.httpCalls, 1, -1 do
      local call = h.httpCalls[index]
      if call.request.url == url and not call.done then return call end
    end
    return nil
  end
  local function respondQuotaCycle(goodBody, badBody)
    local providers = nextPending(providersUrl)
    assertTrue(providers ~= nil, "pending providers request")
    providers.done = true
    providers.callback({ ok = true, status = 200, body = "providers" })
    local good = nextPending(base .. "/api/usage/codex-good")
    local bad = nextPending(base .. "/api/usage/codex-bad")
    assertTrue(good ~= nil and bad ~= nil, "pending Codex account quota requests")
    good.done = true
    bad.done = true
    good.callback({ ok = true, status = 200, body = goodBody })
    bad.callback({ ok = true, status = 200, body = badBody })
  end

  h.controller:start()
  h.controller:login("codex-401-password")
  h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=codex-401-cookie" })
  local stream = h.streamCalls[1]
  stream.onLine("data: idleSnapshot")
  stream.onLine("")
  for _, period in ipairs({ "today", "24h", "7d", "30d", "60d" }) do
    local call = nextPending(base .. "/api/usage/stats?period=" .. period)
    assertTrue(call ~= nil, "pending stats request for " .. period)
    call.done = true
    call.callback({ ok = true, status = 200, body = "stats" })
  end
  respondQuotaCycle("codexGood", "codexBadInitial")
  local baseline = h.controller:getState()
  assertEqual(baseline.status, "connected", "initial Codex session connected")
  assertEqual(baseline.busy, false, "user idle with no active requests")
  assertEqual(baseline.activity_freshness, "fresh", "idle stream activity fresh")
  assertEqual(baseline.usage_freshness, "fresh", "usage fresh before quota failure")
  assertEqual(baseline.quotas_freshness, "fresh", "both Codex accounts start fresh")
  assertEqual(baseline.reconnecting, false, "baseline not reconnecting")
  assertEqual(baseline.quota_fetched_at, 1000, "baseline quota timestamp")
  assertEqual(baseline.quotas[2].quotas[1].used, 25, "Codex B baseline rows")
  assertEqual(baseline.quotas[2].updated_at, 1000, "Codex B baseline timestamp")

  h.setNow(1010)
  assertTrue(h.controller:refreshQuotas(), "manual quota refresh accepted")
  respondQuotaCycle("codexGood", "codexBadDown")
  local stale = h.controller:getState()
  assertEqual(stale.status, "connected", "Codex 401 quota account does not disturb auth status")
  assertEqual(stale.busy, false, "idle state stays idle with no active requests")
  assertEqual(stale.activity_freshness, "fresh", "healthy idle activity remains fresh")
  assertEqual(stale.usage_freshness, "fresh", "healthy usage remains fresh")
  assertEqual(stale.quotas_freshness, "stale", "Codex 401 account makes quota snapshot stale")
  assertTrue(stale.quotas_reason ~= nil, "Codex 401 account records quota reason")
  assertEqual(stale.quota_fetched_at, 1000, "Codex 401 preserves quota timestamp")
  assertEqual(stale.reconnecting, false, "healthy idle Observer is not reconnecting")
  assertEqual(stale.quotas[1].available, true, "healthy Codex account stays available")
  assertEqual(stale.quotas[1].freshness, "fresh", "healthy Codex account stays fresh")
  assertEqual(stale.quotas[2].available, true, "Codex 401 preserves last-known availability")
  assertEqual(stale.quotas[2].freshness, "stale", "Codex 401 account is stale")
  assertEqual(stale.quotas[2].quotas[1].used, 25, "Codex 401 preserves last-known rows")
  assertEqual(stale.quotas[2].updated_at, 1000, "Codex 401 preserves account timestamp")
  assertSecretsAbsent(h.emits, { "codex-401-password", "codex-401-cookie" }, "codex quota emits")

  local providersBeforeRetry = 0
  for _, call in ipairs(h.httpCalls) do
    if call.request.url == providersUrl then providersBeforeRetry = providersBeforeRetry + 1 end
  end
  h.setNow(1011)
  stream.onLine(": ping")
  stream.onLine("")
  h.controller:update()
  local providersAfterOneSecond = 0
  for _, call in ipairs(h.httpCalls) do
    if call.request.url == providersUrl then providersAfterOneSecond = providersAfterOneSecond + 1 end
  end
  assertEqual(providersAfterOneSecond, providersBeforeRetry, "Codex 401 retry is paced")

  h.setNow(1012)
  stream.onLine(": ping")
  stream.onLine("")
  h.controller:update()
  local providersAfterRetry = 0
  for _, call in ipairs(h.httpCalls) do
    if call.request.url == providersUrl then providersAfterRetry = providersAfterRetry + 1 end
  end
  assertEqual(providersAfterRetry, providersBeforeRetry + 1, "Codex 401 retries after backoff")
  respondQuotaCycle("codexGood", "codexBadRecovered")
  local recovered = h.controller:getState()
  assertEqual(recovered.quotas_freshness, "fresh", "Codex 401 recovery restores fresh quotas")
  assertEqual(recovered.quotas_reason, nil, "Codex 401 recovery clears quota reason")
  assertEqual(recovered.quota_fetched_at, 1012, "Codex 401 recovery advances quota timestamp")
  assertEqual(recovered.reconnecting, false, "Codex 401 recovery remains not reconnecting")
  assertEqual(recovered.quotas[2].available, true, "Codex 401 recovery restores availability")
  assertEqual(recovered.quotas[2].freshness, "fresh", "Codex 401 recovery restores freshness")
  assertEqual(recovered.quotas[2].quotas[1].used, 35, "Codex 401 recovery updates rows")
  assertEqual(recovered.quotas[2].updated_at, 1012, "Codex 401 recovery updates account timestamp")
end

-- 7. Each emit builds one data snapshot instead of snapshotting twice.
do
  local h = newHarness()
  h.controller:start()
  local original = h.data.snapshot
  local snapshots = 0
  h.data.snapshot = function(self)
    snapshots = snapshots + 1
    return original(self)
  end
  local emittedBefore = #h.emits
  h.controller:emit()
  assertEqual(snapshots, 1, "emit builds one data snapshot")
  assertEqual(#h.emits, emittedBefore + 1, "emit publishes one state")
end

print("observer controller data integration tests passed")
