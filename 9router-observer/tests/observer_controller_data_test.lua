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

print("observer controller data integration tests passed")
