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
local function assertSecretsAbsent(events, secrets, label)
  for _, event in ipairs(events) do
    local encoded = ""
    local function walk(value)
      local kind = type(value)
      if kind == "string" then encoded = encoded .. value .. "\n"
      elseif kind == "number" or kind == "boolean" then encoded = encoded .. tostring(value) .. "\n"
      elseif kind == "table" then
        for key, nested in pairs(value) do
          walk(key)
          walk(nested)
        end
      end
    end
    walk(event)
    for _, secret in ipairs(secrets) do
      assertTrue(not contains(encoded, secret), (label or "state") .. " leaked secret")
    end
  end
end

package.path = "./?.lua;./?.luau;" .. package.path
package.preload["./sha256.luau"] = function() return dofile("sha256.luau") end
package.preload["./auth_client.luau"] = function() return dofile("auth_client.luau") end
package.preload["./secret_store.luau"] = function() return dofile("secret_store.luau") end
local Controller = require("observer_controller")

local function config(overrides)
  local result = {
    auth_mode = "password",
    base_url = "http://localhost:20128",
    remember_password = false,
    cli_token_path = "~/.9router",
  }
  for key, value in pairs(overrides or {}) do result[key] = value end
  return result
end

local function newHarness(options)
  options = options or {}
  local settings = options.config or config()
  local now = options.now or 100
  local emits = {}
  local loginCalls = {}
  local httpCalls = {}
  local secretStoreCalls = { load = {}, store = {} }
  local files = options.files or {}
  local controller
  local harness = {
    settings = settings,
    emits = emits,
    loginCalls = loginCalls,
    httpCalls = httpCalls,
    secretStoreCalls = secretStoreCalls,
    setNow = function(value) now = value end,
    files = files,
  }
  local secretStore = options.secretStore or {
    load = function(scope, callback)
      secretStoreCalls.load[#secretStoreCalls.load + 1] = { scope = scope }
      if options.loadHandler then return options.loadHandler(scope, callback) end
      callback(options.loadResult or { ok = true, secret = nil })
    end,
    store = function(scope, secret, callback)
      secretStoreCalls.store[#secretStoreCalls.store + 1] = { scope = scope, secret = secret }
      if options.storeHandler then return options.storeHandler(scope, secret, callback) end
      callback(options.storeResult or { ok = true })
    end,
  }
  controller = Controller.new({
    host = {
      getConfig = function(key) return settings[key] end,
      readFile = function(path)
        if files[path] == nil then return nil, "not found" end
        return files[path]
      end,
      expandPath = function(path) return path end,
    },
    clock = function() return now end,
    http = options.http or function(request, callback)
      httpCalls[#httpCalls + 1] = { request = request, callback = callback }
      return options.httpAccepted ~= false
    end,
    login = options.login or function(baseUrl, password, callback)
      loginCalls[#loginCalls + 1] = { base_url = baseUrl, password = password, callback = callback }
      return true
    end,
    secretStore = secretStore,
    publish = function(state) emits[#emits + 1] = state end,
  })
  harness.controller = controller
  return harness
end

-- 1. Fresh password setup starts unconfigured, makes no credentials or requests,
-- and uses only its own fresh state/settings.
do
  local h = newHarness({ config = config({ base_url = "http://vps.example:20128", remember_password = false }) })
  h.controller:start()
  local state = h.controller:getState()
  assertEqual(state.status, "unconfigured", "fresh password setup is unconfigured")
  assertEqual(state.auth_mode, "password", "password auth mode is reported")
  assertEqual(state.base_url, "http://vps.example:20128", "configured base URL is reported")
  assertTrue(state.reason ~= nil and state.reason ~= "", "unconfigured state has a reason")
  assertEqual(#h.loginCalls, 0, "fresh setup does not submit credentials")
  assertEqual(#h.httpCalls, 0, "fresh setup does not probe HTTP")
  assertEqual(#h.emits > 0, true, "state is published")
  assertEqual(h.emits[#h.emits].status, "unconfigured", "published initial state")
  assertEqual(state.remembered, false, "fresh setup has no remembered password")
  assertEqual(state.storage_warning, nil, "fresh setup has no storage warning")
end

-- 2. Password login moves through connecting to connected and keeps secrets out of state.
do
  local password = "observer-secret-password"
  local h = newHarness({ config = config({ remember_password = false }) })
  h.controller:start()
  assertTrue(h.controller:login(password), "login accepted")
  local connecting = h.controller:getState()
  assertEqual(connecting.status, "connecting", "login reports connecting state")
  assertEqual(#h.loginCalls, 1, "login submits one request")
  assertEqual(h.loginCalls[1].base_url, "http://localhost:20128", "login target base URL")
  assertEqual(h.loginCalls[1].password, password, "login passes entered password")
  assertTrue(#h.emits >= 2, "connecting state was published")
  h.setNow(110)
  h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=session-cookie-secret" })
  local state = h.controller:getState()
  assertEqual(state.status, "connected", "successful login is connected")
  assertEqual(state.reason, nil, "connected state has no error reason")
  assertEqual(state.updated_at, 110, "success updates timestamp")
  assertEqual(state.storage_status, "not_requested", "session-only login does not request storage")
  assertEqual(#h.secretStoreCalls.store, 0, "session-only login does not store password")
  assertSecretsAbsent(h.emits, { password, "session-cookie-secret" }, "login state")
end

-- 3. Explicitly rejected password is an authentication state and is not retried automatically.
do
  local h = newHarness({ config = config({ remember_password = true }) })
  h.controller:start()
  assertTrue(h.controller:login("wrong-password"))
  h.loginCalls[1].callback({ outcome = "rejected", reason = "Password rejected" })
  local state = h.controller:getState()
  assertEqual(state.status, "authentication_required", "rejected password requires authentication")
  assertEqual(state.reason, "Password rejected", "safe rejection reason is shown")
  assertEqual(#h.loginCalls, 1, "rejected password is not resubmitted")
  assertEqual(#h.secretStoreCalls.store, 0, "rejected password is not stored")
  assertEqual(h.controller:login("new-password"), true, "a new explicit login action is allowed after rejection")
  assertEqual(#h.loginCalls, 2, "a new explicit login action submits once")
  h.loginCalls[2].callback({ outcome = "rejected", reason = "Password rejected" })
  assertEqual(#h.loginCalls, 2, "no automatic repeated submission")
  assertSecretsAbsent(h.emits, { "wrong-password" }, "rejected login state")
end

-- 4. Transport failure is a connection state, distinguishable from rejected credentials.
do
  local h = newHarness({ config = config({ remember_password = false }) })
  h.controller:start()
  h.controller:login("any-password")
  h.loginCalls[1].callback({ outcome = "connection_error", reason = "Unable to reach 9Router" })
  local state = h.controller:getState()
  assertEqual(state.status, "connection_error", "unreachable server is a connection error")
  assertEqual(state.reason, "Unable to reach 9Router", "connection reason is shown")
  assertEqual(#h.loginCalls, 1, "connection failure does not submit again automatically")
  assertSecretsAbsent(h.emits, { "any-password" }, "connection error state")
end

-- 5. Optional remembering saves the password and reports success without exposing it.
do
  local password = "remember-secret-password"
  local storedCallbacks = {}
  local h = newHarness({
    config = config({ remember_password = true }),
    loadResult = { ok = true, secret = nil },
    storeHandler = function(scope, secret, callback)
      storedCallbacks[#storedCallbacks + 1] = { scope = scope, secret = secret, callback = callback }
    end,
  })
  h.controller:start()
  assertEqual(#h.secretStoreCalls.load, 1, "remember enabled checks stored password at startup")
  assertEqual(h.secretStoreCalls.load[1].scope, "http://localhost:20128", "stored password is scoped by server")
  assertEqual(h.controller:getState().status, "unconfigured", "no stored password leaves fresh setup unconfigured")
  h.controller:login(password)
  h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=cookie-remember" })
  local pending = h.controller:getState()
  assertEqual(pending.status, "connected", "session works immediately while saving is pending")
  assertEqual(pending.storage_status, "pending", "saving is reported as pending")
  assertEqual(pending.remembered, false, "not yet remembered while save is pending")
  assertEqual(#h.secretStoreCalls.store, 1, "password save requested once")
  assertEqual(h.secretStoreCalls.store[1].scope, "http://localhost:20128", "saved password is scoped by server")
  assertEqual(h.secretStoreCalls.store[1].secret, password, "save receives the entered password")
  assertEqual(#h.secretStoreCalls.load, 1, "login does not re-run startup secret lookup")
  storedCallbacks[1].callback({ ok = true })
  local saved = h.controller:getState()
  assertEqual(saved.status, "connected", "successful save keeps session connected")
  assertEqual(saved.storage_status, "saved", "successful save is reported")
  assertEqual(saved.remembered, true, "remembered flag set after save")
  assertEqual(saved.storage_warning, nil, "successful save has no warning")
  assertSecretsAbsent(h.emits, { password, "cookie-remember" }, "remembered login state")
end

-- 6. Secret-store save failure is visible and does not prevent session-only login.
do
  local password = "unsavable-secret"
  local storeCallbacks = {}
  local h = newHarness({
    config = config({ remember_password = true }),
    storeHandler = function(_, _, callback)
      storeCallbacks[#storeCallbacks + 1] = callback
    end,
  })
  h.controller:start()
  h.controller:login(password)
  h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=cookie-session" })
  local beforeFailure = h.controller:getState()
  assertEqual(beforeFailure.status, "connected", "login succeeds before storage result")
  storeCallbacks[1]({ ok = false, error = "secret-tool unavailable" })
  local failed = h.controller:getState()
  assertEqual(failed.status, "connected", "storage failure keeps successful session login")
  assertEqual(failed.storage_status, "failed", "storage failure is classified")
  assertEqual(failed.remembered, false, "failed save is not remembered")
  assertTrue(failed.storage_warning ~= nil and failed.storage_warning ~= "", "storage failure warning is visible")
  assertTrue(not contains(failed.storage_warning, "secret-tool unavailable"), "adapter detail is not required in UI")
  assertSecretsAbsent(h.emits, { password, "cookie-session", "secret-tool unavailable" }, "storage failure state")
end

-- 7. Remembering is optional: session-only login never calls secret storage.
do
  local password = "session-only-secret"
  local h = newHarness({ config = config({ remember_password = false }) })
  h.controller:start()
  h.controller:login(password)
  h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=session-only-cookie" })
  local state = h.controller:getState()
  assertEqual(state.status, "connected", "session-only login succeeds")
  assertEqual(state.storage_status, "not_requested", "session-only records no storage request")
  assertEqual(state.storage_warning, nil, "session-only has no storage warning")
  assertEqual(#h.secretStoreCalls.store, 0, "session-only does not store password")
  assertEqual(#h.secretStoreCalls.load, 0, "session-only does not look up stored password")
  assertSecretsAbsent(h.emits, { password, "session-only-cookie" }, "session-only state")
end

-- 8. A remembered password is tried automatically at startup and not stored again.
do
  local storedPassword = "stored-secret-password"
  local h = newHarness({
    config = config({ remember_password = true }),
    loadResult = { ok = true, secret = storedPassword },
  })
  h.controller:start()
  assertEqual(#h.secretStoreCalls.load, 1, "startup reads remembered password")
  assertEqual(#h.loginCalls, 1, "remembered password triggers login automatically")
  assertEqual(h.loginCalls[1].password, storedPassword, "remembered password used for login")
  assertEqual(h.controller:getState().status, "connecting", "remembered login reports connecting")
  h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=remembered-cookie" })
  local state = h.controller:getState()
  assertEqual(state.status, "connected", "remembered login connects")
  assertEqual(state.remembered, true, "remembered flag is reported")
  assertEqual(state.storage_status, "saved", "remembered credential remains saved")
  assertEqual(#h.secretStoreCalls.store, 0, "stored password is not saved again")
  assertSecretsAbsent(h.emits, { storedPassword, "remembered-cookie" }, "stored login state")
end

-- 9. Secret-store lookup failure is visible, and session login still works.
do
  local h = newHarness({
    config = config({ remember_password = true }),
    loadResult = { ok = false, error = "no keyring" },
    storeResult = { ok = false, error = "no keyring" },
  })
  h.controller:start()
  local initial = h.controller:getState()
  assertEqual(initial.status, "unconfigured", "lookup failure leaves fresh setup unconfigured")
  assertEqual(initial.storage_status, "failed", "lookup failure is classified")
  assertTrue(initial.storage_warning ~= nil and initial.storage_warning ~= "", "lookup failure warning is visible")
  assertEqual(#h.loginCalls, 0, "lookup failure does not fabricate credentials")
  assertSecretsAbsent(h.emits, { "no keyring" }, "lookup failure state")

  h.controller:login("manual-secret")
  assertEqual(#h.loginCalls, 1, "session login can still start")
  h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=manual-cookie" })
  local connected = h.controller:getState()
  assertEqual(connected.status, "connected", "session login works after lookup failure")
  assertEqual(connected.storage_status, "failed", "save failure is visible after session login")
  assertTrue(connected.storage_warning ~= nil and connected.storage_warning ~= "", "save failure warning shown")
  assertSecretsAbsent(h.emits, { "manual-secret", "manual-cookie" }, "manual login after lookup failure")
end

-- 10. Stored credentials that are rejected or unreachable use distinct states without retries.
for _, case in ipairs({
  { outcome = "rejected", reason = "Password rejected", status = "authentication_required" },
  { outcome = "connection_error", reason = "Unable to reach 9Router", status = "connection_error" },
}) do
  local h = newHarness({
    config = config({ remember_password = true }),
    loadResult = { ok = true, secret = "old-stored-secret" },
  })
  h.controller:start()
  h.loginCalls[1].callback(case)
  local state = h.controller:getState()
  assertEqual(state.status, case.status, "stored login classifies " .. case.outcome)
  assertEqual(state.reason, case.reason, "stored login reason for " .. case.outcome)
  assertEqual(#h.loginCalls, 1, "stored login is not repeatedly submitted after " .. case.outcome)
  assertSecretsAbsent(h.emits, { "old-stored-secret" }, "stored failure state")
end

-- 11. CLI-token mode reads local 9Router secrets, probes with the derived header,
-- and never publishes the token.
do
  local token = "b2239f2cb0eea829" -- sha256("observer-machine" .. "9r-cli-auth" .. "local-cli-secret")[1..16]
  local h = newHarness({
    config = config({
      auth_mode = "cli_token",
      base_url = "https://vps.example:20128/sub/",
      cli_token_path = "/cli",
      remember_password = true,
    }),
    files = {
      ["/cli/machine-id"] = "  observer-machine\n",
      ["/cli/auth/cli-secret"] = "local-cli-secret\n",
    },
  })
  h.controller:start()
  local connecting = h.controller:getState()
  assertEqual(connecting.status, "connecting", "CLI token probe reports connecting")
  assertEqual(#h.httpCalls, 1, "CLI token probe makes one HTTP request")
  local request = h.httpCalls[1].request
  assertEqual(request.url, "https://vps.example:20128/sub/api/usage/stats?period=24h", "CLI token probe URL")
  assertEqual(request.method, "GET", "CLI token probe method")
  local joined = table.concat(request.headers, "\n")
  assertTrue(contains(joined, "x-9r-cli-token: " .. token), "CLI token header is derived")
  assertTrue(contains(joined, "Accept: application/json"), "CLI token probe accepts JSON")
  assertEqual(#h.loginCalls, 0, "CLI token mode does not submit password login")
  assertSecretsAbsent(h.emits, { token, "observer-machine", "local-cli-secret" }, "CLI token connecting state")
  h.setNow(140)
  h.httpCalls[1].callback({ ok = true, status = 200, body = "{}" })
  local connected = h.controller:getState()
  assertEqual(connected.status, "connected", "CLI token probe success connects")
  assertEqual(connected.reason, nil, "connected CLI token has no reason")
  assertEqual(connected.updated_at, 140, "CLI token success updates timestamp")
  assertEqual(connected.remembered, false, "CLI token mode does not report remembered password")
  assertEqual(connected.storage_status, "not_requested", "CLI token mode does not use password storage")
  assertEqual(#h.secretStoreCalls.load, 0, "CLI token mode ignores remembered password")
  assertSecretsAbsent(h.emits, { token, "observer-machine", "local-cli-secret" }, "CLI token state")
end

-- 12. CLI-token probe distinguishes rejection, transport failure, server failure and missing files.
do
  local files = {
    ["/cli/machine-id"] = "observer-machine",
    ["/cli/auth/cli-secret"] = "local-cli-secret",
  }
  local function cliHarness(response)
    local h = newHarness({
      config = config({ auth_mode = "cli_token", base_url = "http://vps.example:20128", cli_token_path = "/cli" }),
      files = files,
    })
    h.controller:start()
    h.httpCalls[1].callback(response)
    return h
  end

  local rejected = cliHarness({ ok = true, status = 401, body = "no" })
  assertEqual(rejected.controller:getState().status, "authentication_required", "401 rejects CLI token")
  assertTrue(contains(rejected.controller:getState().reason, "CLI token"), "CLI rejection reason names token")
  assertEqual(#rejected.httpCalls, 1, "rejected CLI token is not automatically retried")

  local forbidden = cliHarness({ ok = true, status = 403 })
  assertEqual(forbidden.controller:getState().status, "authentication_required", "403 rejects CLI token")

  local offline = cliHarness({ ok = false, status = 0, body = "" })
  assertEqual(offline.controller:getState().status, "connection_error", "transport failure is connection error")
  assertEqual(offline.controller:getState().reason, "Unable to reach 9Router", "transport failure reason")
  assertTrue(not contains(offline.controller:getState().reason, "Login"), "outage does not say login needed")

  local serverError = cliHarness({ ok = true, status = 503 })
  assertEqual(serverError.controller:getState().status, "connection_error", "503 is connection error")
  assertTrue(contains(serverError.controller:getState().reason, "503"), "server failure reason includes status")

  local rateLimited = cliHarness({ ok = true, status = 429 })
  assertEqual(rateLimited.controller:getState().status, "connection_error", "429 is a connection-side state")
  assertTrue(not contains(rateLimited.controller:getState().reason, "Password"), "rate limit is not a password error")

  local missing = newHarness({
    config = config({ auth_mode = "cli_token", cli_token_path = "/cli" }),
    files = { ["/cli/machine-id"] = "observer-machine" },
  })
  missing.controller:start()
  assertEqual(missing.controller:getState().status, "unconfigured", "missing CLI token files are unconfigured")
  assertTrue(contains(missing.controller:getState().reason, "CLI token"), "missing file reason names CLI token")
  assertEqual(#missing.httpCalls, 0, "missing CLI token files make no request")
end

-- 13. Retrying a connection failure can recover and remains bounded.
do
  local h = newHarness({
    config = config({ auth_mode = "cli_token", cli_token_path = "/cli" }),
    files = {
      ["/cli/machine-id"] = "observer-machine",
      ["/cli/auth/cli-secret"] = "local-cli-secret",
    },
  })
  h.controller:start()
  h.httpCalls[1].callback({ ok = false, status = 0 })
  assertEqual(h.controller:getState().status, "connection_error", "first CLI probe failed")
  h.controller:retry()
  assertEqual(h.controller:getState().status, "connecting", "retry probes again")
  assertEqual(#h.httpCalls, 2, "retry issues a second probe")
  h.httpCalls[2].callback({ ok = true, status = 200 })
  assertEqual(h.controller:getState().status, "connected", "retry recovers connection")
end

-- 14. Server URL normalization accepts HTTP and HTTPS, preserves subpaths, and rejects unsafe forms.
do
  local cases = {
    { raw = "https://vps.example:20128/", expected = "https://vps.example:20128" },
    { raw = "http://vps.example:20128/base/", expected = "http://vps.example:20128/base" },
    { raw = "vps.example:20128", expected = "http://vps.example:20128" },
  }
  for _, case in ipairs(cases) do
    local h = newHarness({ config = config({ base_url = case.raw, remember_password = false }) })
    h.controller:start()
    h.controller:login("secret")
    assertEqual(h.loginCalls[1].base_url, case.expected, "URL normalization for " .. case.raw)
    local reason = tostring(h.controller:getState().reason or "") .. tostring(h.controller:getState().storage_warning or "")
    assertTrue(not contains(reason:lower(), "insecure") and not contains(reason:lower(), "warning"), "no HTTP security warning for " .. case.raw)
  end

  for _, raw in ipairs({ "", "ftp://vps.example", "http://user:pass@vps.example", "http://vps.example:20128?x=1" }) do
    local h = newHarness({ config = config({ base_url = raw, remember_password = false }) })
    h.controller:start()
    assertEqual(h.controller:getState().status, "unconfigured", "invalid URL is unconfigured: " .. raw)
    assertEqual(#h.loginCalls, 0, "invalid URL makes no login request: " .. raw)
    local secrets = { "user:pass" }
    if raw ~= "" then secrets[#secrets + 1] = raw end
    assertSecretsAbsent(h.emits, secrets, "invalid URL state")
  end
end

-- 15. A config change invalidates superseded callbacks and scopes credentials to the new server.
do
  local settings = config({ remember_password = true })
  local h = newHarness({ config = settings, loadResult = { ok = true, secret = "first-server-secret" } })
  h.controller:start()
  assertEqual(#h.loginCalls, 1, "first server login started")
  assertEqual(h.secretStoreCalls.load[1].scope, "http://localhost:20128", "first stored secret scope")
  assertEqual(h.controller:login("second-password"), false, "login while in flight is rejected")
  assertEqual(#h.loginCalls, 1, "duplicate login while connecting is ignored")

  settings.base_url = "https://second.example:20128"
  settings.remember_password = false
  h.controller:onConfigChanged()
  assertEqual(h.controller:getState().status, "unconfigured", "changed server waits for fresh setup")
  assertEqual(h.controller:getState().base_url, "https://second.example:20128", "state reports new server")

  h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=old-server-cookie" })
  local state = h.controller:getState()
  assertEqual(state.status, "unconfigured", "superseded login callback is ignored")
  assertEqual(#h.secretStoreCalls.store, 0, "superseded login does not save old password")
  assertSecretsAbsent(h.emits, { "first-server-secret", "old-server-cookie", "second-password" }, "config change state")
end

-- 16. Changing to another server never reuses the previous server's stored secret scope.
do
  local settings = config({ remember_password = true, base_url = "http://first.example:20128" })
  local loadCalls = {}
  local h = newHarness({
    config = settings,
    loadHandler = function(scope, callback)
      loadCalls[#loadCalls + 1] = scope
      if scope == "http://first.example:20128" then
        callback({ ok = true, secret = "first-secret" })
      else
        callback({ ok = true, secret = nil })
      end
    end,
  })
  h.controller:start()
  assertEqual(loadCalls[1], "http://first.example:20128", "first server secret lookup")
  settings.base_url = "http://second.example:20128"
  h.controller:onConfigChanged()
  assertEqual(loadCalls[2], "http://second.example:20128", "new server secret lookup is separately scoped")
  assertEqual(h.controller:getState().status, "unconfigured", "new server without stored secret needs setup")
  assertEqual(#h.loginCalls, 1, "new server does not reuse first server login")
  h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=first-cookie" })
  assertEqual(h.controller:getState().status, "unconfigured", "first server callback cannot connect second server")
end

-- 17. Empty password is not submitted.
do
  local h = newHarness({ config = config({ remember_password = false }) })
  h.controller:start()
  assertEqual(h.controller:login(""), false, "empty password is rejected")
  assertEqual(#h.loginCalls, 0, "empty password makes no login request")
  assertEqual(h.controller:getState().status, "unconfigured", "empty password leaves setup unconfigured")
end

print("observer controller setup and auth state tests passed")
