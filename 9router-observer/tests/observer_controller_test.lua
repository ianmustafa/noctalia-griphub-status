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

local function replacementMarkerCount(files)
  local count = 0
  for path in pairs(files) do
    if type(path) == "string" and path:find(".superseded-", 1, true) then count = count + 1 end
  end
  return count
end

local function findUpvalue(fn, target)
  local index = 1
  while true do
    local name, value = debug.getupvalue(fn, index)
    if name == nil then return nil end
    if name == target then return value end
    index = index + 1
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
  local secretStoreCalls = { load = {}, store = {}, erase = {} }
  local files = options.files or {}
  local readFile = options.readFile or function(path)
    if files[path] == nil then return nil, "not found" end
    return files[path]
  end
  local fileExists = options.fileExists or function(path)
    return files[path] ~= nil
  end
  local writeFile = options.writeFile or function(path, content)
    files[path] = content
    return true
  end
  local removeFile = options.removeFile or function(path)
    files[path] = nil
    return true
  end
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
    erase = function(scope, callback)
      secretStoreCalls.erase[#secretStoreCalls.erase + 1] = { scope = scope }
      if options.eraseHandler then return options.eraseHandler(scope, callback) end
      callback(options.eraseResult or { ok = true })
    end,
  }
  controller = Controller.new({
    host = {
      getConfig = function(key) return settings[key] end,
      readFile = readFile,
      fileExists = fileExists,
      expandPath = function(path) return path end,
      pluginDataDir = function() return options.dataDir or "/data/observer-controller-test" end,
      writeFile = writeFile,
      removeFile = removeFile,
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
    publish = function(state)
      emits[#emits + 1] = state
      if options.onPublish then options.onPublish(state) end
    end,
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
  assertEqual(initial.status, "storage_error", "lookup failure reports storage state")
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
  assertEqual(h.controller:login("second-password"), true,
    "manual validated login supersedes in-flight automatic login")
  assertEqual(#h.loginCalls, 2, "manual replacement starts immediately")
  assertEqual(h.loginCalls[2].password, "second-password", "manual replacement uses entered password")
  h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=old-server-cookie" })
  assertEqual(h.controller:getState().status, "connecting", "stale auto callback cannot complete manual login")
  assertEqual(h.controller:getState().reason, "Signing in", "manual login remains the active attempt")

  settings.base_url = "https://second.example:20128"
  settings.remember_password = false
  h.controller:onConfigChanged()
  assertEqual(h.controller:getState().status, "unconfigured", "changed server waits for fresh setup")
  assertEqual(h.controller:getState().base_url, "https://second.example:20128", "state reports new server")

  h.loginCalls[2].callback({ outcome = "success", cookie = "auth_token=superseded-manual-cookie" })
  local state = h.controller:getState()
  assertEqual(state.status, "unconfigured", "superseded login callback is ignored")
  assertEqual(#h.secretStoreCalls.store, 0, "superseded login does not save any password")
  assertSecretsAbsent(h.emits, {
    "first-server-secret", "old-server-cookie", "second-password", "superseded-manual-cookie",
  }, "config change state")
end

-- 16. An explicit server-address change tries the current remembered password on
-- the new server and stores it under the new server's separate scope.
do
  local settings = config({ remember_password = true, base_url = "http://first.example:20128" })
  local loadCalls = {}
  local storeCalls = {}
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
    storeHandler = function(scope, secret, callback)
      storeCalls[#storeCalls + 1] = { scope = scope, secret = secret, callback = callback }
    end,
  })
  h.controller:start()
  assertEqual(loadCalls[1], "http://first.example:20128", "first server secret lookup")
  assertEqual(#h.loginCalls, 1, "first server login started")
  settings.base_url = "http://second.example:20128"
  h.controller:onConfigChanged()
  assertEqual(h.controller:getState().status, "connecting", "new server login starts with remembered password")
  assertEqual(#h.loginCalls, 2, "explicit server change authorizes one login on new address")
  assertEqual(h.loginCalls[2].base_url, "http://second.example:20128", "login targets newly configured server")
  assertEqual(h.loginCalls[2].password, "first-secret", "current remembered password tried on new server")
  h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=old-cookie" })
  assertEqual(h.controller:getState().status, "connecting", "old server callback cannot connect new server")
  h.loginCalls[2].callback({ outcome = "success", cookie = "auth_token=new-cookie" })
  assertEqual(h.controller:getState().status, "connected", "new server login connects")
  assertEqual(h.controller:getState().storage_status, "pending", "new server save scoped separately")
  assertEqual(#storeCalls, 1, "credentials saved for new server scope")
  assertEqual(storeCalls[1].scope, "http://second.example:20128", "stored under new server scope")
  assertEqual(storeCalls[1].secret, "first-secret", "new server scope receives remembered password")
  storeCalls[1].callback({ ok = true })
  assertEqual(h.controller:getState().storage_status, "saved", "new server credential saved")
  assertSecretsAbsent(h.emits, { "first-secret", "old-cookie", "new-cookie" }, "server change state")
end

-- 16b. Without a current remembered password, the new server's own scoped secret is loaded.
do
  local settings = config({ remember_password = true, base_url = "http://first.example:20128" })
  local loadCalls = {}
  local h = newHarness({
    config = settings,
    loadHandler = function(scope, callback)
      loadCalls[#loadCalls + 1] = scope
      if scope == "http://second.example:20128" then
        callback({ ok = true, secret = "second-only-secret" })
      else
        callback({ ok = true, secret = nil })
      end
    end,
  })
  h.controller:start()
  assertEqual(h.controller:getState().status, "unconfigured", "first server has no stored credential")
  settings.base_url = "http://second.example:20128"
  h.controller:onConfigChanged()
  assertEqual(loadCalls[2], "http://second.example:20128", "new server secret lookup is separately scoped")
  assertEqual(#h.loginCalls, 1, "new server stored credential starts login")
  assertEqual(h.loginCalls[1].password, "second-only-secret", "only new server scoped secret is used")
  assertEqual(h.loginCalls[1].base_url, "http://second.example:20128", "login targets new server")
end

-- 17. Empty password is not submitted.
do
  local h = newHarness({ config = config({ remember_password = false }) })
  h.controller:start()
  assertEqual(h.controller:login(""), false, "empty password is rejected")
  assertEqual(#h.loginCalls, 0, "empty password makes no login request")
  assertEqual(h.controller:getState().status, "unconfigured", "empty password leaves setup unconfigured")
end

-- 18. Session rejection renews with a remembered password; without one it asks for login.
do
  local stored = "remembered-session-secret"
  local h = newHarness({
    config = config({ remember_password = true }),
    loadResult = { ok = true, secret = stored },
  })
  h.controller:start()
  h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=first-cookie" })
  assertEqual(h.controller:getState().status, "connected", "remembered login connected")
  h.controller:handleSessionRejected("Session expired")
  assertEqual(h.controller:getState().status, "connecting", "session rejection starts remembered login")
  assertEqual(#h.loginCalls, 2, "session rejection triggers one remembered login")
  assertEqual(h.loginCalls[2].base_url, "http://localhost:20128", "renewal targets configured server")
  assertEqual(h.loginCalls[2].password, stored, "renewal uses remembered password")
  h.loginCalls[2].callback({ outcome = "success", cookie = "auth_token=renewed-cookie" })
  assertEqual(h.controller:getState().status, "connected", "renewed session is connected")
  assertEqual(#h.secretStoreCalls.store, 0, "already remembered password is not stored again")
  assertSecretsAbsent(h.emits, { stored, "first-cookie", "renewed-cookie" }, "session renewal state")

  local fresh = newHarness({ config = config({ remember_password = false }) })
  fresh.controller:start()
  fresh.controller:handleSessionRejected("Session expired")
  local rejected = fresh.controller:getState()
  assertEqual(rejected.status, "authentication_required", "no remembered password requires login")
  assertEqual(#fresh.loginCalls, 0, "no credentials are invented for session renewal")
end

-- 19. Connectivity failures retry automatically without showing login needed.
do
  local h = newHarness({ config = config({ remember_password = false }) })
  h.controller:start()
  h.controller:login("connectivity-secret")
  h.loginCalls[1].callback({ outcome = "connection_error", reason = "Unable to reach 9Router" })
  assertEqual(h.controller:getState().status, "connection_error", "transport failure stays a connection problem")
  assertEqual(#h.loginCalls, 1, "no immediate duplicate submission")
  h.controller:tick()
  assertEqual(#h.loginCalls, 1, "same-time tick does not resubmit immediately")
  h.setNow(220)
  h.controller:tick()
  assertEqual(#h.loginCalls, 2, "due tick retries the login")
  assertEqual(h.loginCalls[2].password, "connectivity-secret", "retry reuses the current replacement password")
  assertEqual(h.loginCalls[2].base_url, "http://localhost:20128", "retry uses configured server")
  assertEqual(h.controller:getState().status, "connecting", "retry reports connecting")
  h.loginCalls[2].callback({ outcome = "connection_error", reason = "Unable to reach 9Router" })
  assertEqual(h.controller:getState().status, "connection_error", "second failure remains a connection problem")
  h.controller:tick()
  assertEqual(#h.loginCalls, 2, "same-time tick after second failure is gated")
  h.setNow(400)
  h.controller:tick()
  assertEqual(#h.loginCalls, 3, "later tick retries again")
  h.loginCalls[3].callback({ outcome = "success", cookie = "auth_token=recovered-cookie" })
  assertEqual(h.controller:getState().status, "connected", "retry recovers connection")
  h.setNow(700)
  h.controller:tick()
  assertEqual(#h.loginCalls, 3, "connected session is not retried")
  assertSecretsAbsent(h.emits, { "connectivity-secret", "recovered-cookie" }, "connectivity retry state")

  local stored = "renew-after-outage-secret"
  local session = newHarness({
    config = config({ remember_password = true }),
    loadResult = { ok = true, secret = stored },
  })
  session.controller:start()
  session.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=live-cookie" })
  session.controller:handleSessionRejected("Session expired")
  session.loginCalls[2].callback({ outcome = "connection_error", reason = "Unable to reach 9Router" })
  assertEqual(session.controller:getState().status, "connection_error", "failed renewal is a connection problem")
  session.setNow(220)
  session.controller:tick()
  assertEqual(#session.loginCalls, 3, "failed renewal retries automatically")
  assertEqual(session.loginCalls[3].password, stored, "renewal retry keeps remembered password")
  session.loginCalls[3].callback({ outcome = "success", cookie = "auth_token=renewed-cookie" })
  assertEqual(session.controller:getState().status, "connected", "renewal retry succeeds")

  local rejected = newHarness({ config = config({ remember_password = true }), loadResult = { ok = true, secret = "bad-stored" } })
  rejected.controller:start()
  rejected.loginCalls[1].callback({ outcome = "rejected", reason = "Password rejected" })
  rejected.setNow(500)
  rejected.controller:tick()
  assertEqual(#rejected.loginCalls, 1, "rejected credentials are not retried by ticks")
end

-- 20. A replacement password does fresh login and rejected replacement never falls back.
do
  local oldPassword = "old-remembered-password"
  local h = newHarness({
    config = config({ remember_password = true }),
    loadResult = { ok = true, secret = oldPassword },
  })
  h.controller:start()
  h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=old-cookie" })
  assertEqual(h.controller:getState().status, "connected", "old remembered password connected")
  assertEqual(h.controller:login("replacement-wrong"), true, "replacement login starts")
  assertEqual(h.loginCalls[2].password, "replacement-wrong", "replacement submitted instead of old password")
  h.loginCalls[2].callback({ outcome = "rejected", reason = "Password rejected" })
  assertEqual(h.controller:getState().status, "authentication_required", "rejected replacement requires correction")
  assertEqual(#h.secretStoreCalls.store, 0, "rejected replacement is not saved")
  assertEqual(#h.secretStoreCalls.erase, 1, "rejected replacement clears the stale stored credential")
  assertEqual(h.secretStoreCalls.erase[1].scope, "http://localhost:20128", "stale credential cleared only for its server")
  h.setNow(500)
  h.controller:tick()
  assertEqual(#h.loginCalls, 2, "rejected replacement is not retried automatically")
  h.controller:handleSessionRejected("Session expired")
  assertEqual(#h.loginCalls, 2, "rejected replacement cannot be auto-used for session renewal")
  assertEqual(#h.secretStoreCalls.store, 0, "old password is not resubmitted to storage")

  assertEqual(h.controller:login("replacement-good"), true, "corrected password can be submitted explicitly")
  assertEqual(h.loginCalls[3].password, "replacement-good", "corrected password submitted")
  h.loginCalls[3].callback({ outcome = "success", cookie = "auth_token=new-cookie" })
  assertEqual(h.controller:getState().status, "connected", "corrected password connects")
  assertEqual(#h.secretStoreCalls.store, 1, "corrected password is saved once")
  assertEqual(h.secretStoreCalls.store[1].secret, "replacement-good", "saved replacement password")
  assertEqual(h.secretStoreCalls.store[1].scope, "http://localhost:20128", "saved under server scope")
  h.controller:handleSessionRejected("Session expired")
  assertEqual(#h.loginCalls, 4, "session renewal uses current password")
  assertEqual(h.loginCalls[4].password, "replacement-good", "renewal uses replacement not old password")
  h.loginCalls[4].callback({ outcome = "success", cookie = "auth_token=renewed-cookie" })
  assertEqual(h.controller:getState().status, "connected", "replacement session renewed")
  assertSecretsAbsent(h.emits, { oldPassword, "replacement-wrong", "replacement-good", "old-cookie", "new-cookie" }, "replacement state")

  -- An explicit session-only login also replaces the previous remembered credential in memory.
  local storedOnly = "stored-session-old"
  local explicit = newHarness({
    config = config({ remember_password = false }),
    loadResult = { ok = true, secret = storedOnly },
  })
  explicit.controller:start()
  explicit.controller:login("manual-replacement")
  assertEqual(explicit.loginCalls[1].password, "manual-replacement", "explicit login replaces remembered credential")
end

-- 20b. Connected password update reuses login, replaces the session and stored credential, and never logs out.
do
  local oldPassword = "connected-old-password"
  local newPassword = "connected-new-password"
  local storeCallbacks = {}
  local h = newHarness({
    config = config({ remember_password = true }),
    loadResult = { ok = true, secret = oldPassword },
    storeHandler = function(scope, secret, callback)
      storeCallbacks[#storeCallbacks + 1] = { scope = scope, secret = secret, callback = callback }
    end,
  })
  h.controller:start()
  h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=connected-old-cookie" })
  assertEqual(h.controller:getState().status, "connected", "old remembered password connected")

  assertEqual(h.controller:login(""), false, "empty update is rejected")
  assertEqual(h.controller:getState().status, "connected", "empty update keeps the connected session")
  assertEqual(#h.loginCalls, 1, "empty update makes no login request")

  assertEqual(h.controller:login(newPassword), true, "connected password update starts")
  local connecting = h.controller:getState()
  assertEqual(connecting.status, "connecting", "connected update reports connecting")
  assertTrue(connecting.reason ~= "Signed out", "connected update is not a logout")
  assertEqual(#h.loginCalls, 2, "connected update submits one fresh login")
  assertEqual(h.loginCalls[2].base_url, "http://localhost:20128", "connected update targets configured server")
  assertEqual(h.loginCalls[2].password, newPassword, "connected update submits replacement password")
  assertEqual(#h.secretStoreCalls.erase, 0, "connected update does not erase before trying replacement")

  h.loginCalls[2].callback({ outcome = "success", cookie = "auth_token=connected-new-cookie" })
  local connected = h.controller:getState()
  assertEqual(connected.status, "connected", "successful connected update stays connected")
  assertEqual(connected.storage_status, "pending", "successful connected update saves the replacement")
  assertEqual(#h.secretStoreCalls.store, 1, "replacement credential stored once")
  assertEqual(h.secretStoreCalls.store[1].scope, "http://localhost:20128", "replacement scoped to server")
  assertEqual(storeCallbacks[1].scope, "http://localhost:20128", "replacement save scoped to server")
  assertEqual(storeCallbacks[1].secret, newPassword, "replacement password saved")
  storeCallbacks[1].callback({ ok = true })
  local saved = h.controller:getState()
  assertEqual(saved.storage_status, "saved", "replacement save recorded")
  assertEqual(saved.remembered, true, "replacement credential remembered")

  h.controller:handleSessionRejected("Session expired")
  assertEqual(#h.loginCalls, 3, "renewal after update submits fresh login")
  assertEqual(h.loginCalls[3].password, newPassword, "renewal uses replacement, not old password")
  h.loginCalls[3].callback({ outcome = "success", cookie = "auth_token=connected-renewed-cookie" })
  assertEqual(h.controller:getState().status, "connected", "renewed replacement session connects")
  assertEqual(#h.secretStoreCalls.store, 1, "renewal does not save replacement again")
  assertEqual(#h.secretStoreCalls.erase, 0, "successful connected update never erases the stored credential")
  for _, event in ipairs(h.emits) do
    assertTrue(event.reason ~= "Signed out", "connected update never emits signed out")
  end
  assertSecretsAbsent(h.emits, { oldPassword, newPassword, "connected-old-cookie", "connected-new-cookie", "connected-renewed-cookie" }, "connected update state")
end

-- 20c. A connected replacement persists its replacement guard before
-- publishing connecting; an injected publication abort does not leave it stuck.
do
  local abortNextConnecting = false
  local h = newHarness({
    config = config({ remember_password = true }),
    now = 100,
    loadResult = { ok = true, secret = "abort-recovery-old-secret" },
    onPublish = function(state)
      if abortNextConnecting and state.status == "connecting" then
        abortNextConnecting = false
        error("injected publish abort")
      end
    end,
  })
  h.controller:start()
  h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=abort-recovery-old-cookie" })
  assertEqual(h.controller:getState().status, "connected", "abort recovery setup connected")
  assertEqual(replacementMarkerCount(h.files), 0, "stored startup login writes no replacement guard")

  abortNextConnecting = true
  local ok = pcall(function() h.controller:login("abort-recovery-new-secret") end)
  assertEqual(ok, false, "injected publication abort propagates")
  assertEqual(h.emits[#h.emits].status, "connecting", "connecting state is published before dispatch")
  assertEqual(h.emits[#h.emits].reason, "Signing in", "connecting publication uses signing-in reason")
  assertEqual(replacementMarkerCount(h.files), 1, "replacement guard persists before publication abort")
  assertEqual(#h.loginCalls, 1, "aborted publication does not dispatch replacement login")

  h.setNow(135)
  h.controller:update()
  assertTrue(contains(h.controller:getState().reason or "", "Signing in"),
    "recovery watchdog is armed before publication")
  h.setNow(136)
  h.controller:update()
  local timedOut = h.controller:getState()
  assertEqual(timedOut.status, "connection_error", "armed watchdog recovers interrupted replacement")
  assertTrue(contains(timedOut.reason or "", "timed out"), "interrupted replacement reports timeout recovery")
  assertEqual(#h.loginCalls, 1, "timeout recovery waits for paced retry")
  assertEqual(replacementMarkerCount(h.files), 1, "replacement guard survives timeout recovery")

  h.setNow(138)
  h.controller:update()
  assertEqual(#h.loginCalls, 2, "interrupted replacement retries after backoff")
  assertEqual(h.loginCalls[2].password, "abort-recovery-new-secret",
    "interrupted replacement keeps the new password")
  assertEqual(replacementMarkerCount(h.files), 1, "replacement guard remains persisted on retry")
  h.loginCalls[2].callback({ outcome = "success", cookie = "auth_token=abort-recovery-new-cookie" })
  assertEqual(h.controller:getState().status, "connected", "interrupted replacement recovers to connected")
  assertSecretsAbsent(h.emits, {
    "abort-recovery-old-secret", "abort-recovery-new-secret",
    "auth_token=abort-recovery-old-cookie", "auth_token=abort-recovery-new-cookie",
  }, "abort recovery emits")
end

-- 20e. Same-server config reload honors an unfinished replacement guard and
-- preserves the original policy-denial fallback.
do
  local A = "http://a.example:20128"
  local abortGuard = false
  local h = newHarness({
    config = config({ remember_password = true, base_url = A }),
    now = 100,
    loadResult = { ok = true, secret = "reconfig-guard-old-secret" },
  })
  h.controller:start()
  h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=reconfig-guard-old-cookie" })
  assertEqual(h.controller:getState().remembered, true, "reconfig guard setup remembered")
  assertEqual(h.controller:getState().storage_status, "saved", "reconfig guard setup saved")
  local originalEnsure = h.controller.ensureSupersededGuard
  h.controller.ensureSupersededGuard = function(self, scope, token)
    if abortGuard then
      abortGuard = false
      error("injected guard abort")
    end
    return originalEnsure(self, scope, token)
  end
  abortGuard = true
  local ok = pcall(function() h.controller:login("reconfig-guard-new-secret") end)
  assertEqual(ok, false, "injected replacement guard abort propagates")
  assertEqual(replacementMarkerCount(h.files), 0, "aborted guard writes no marker yet")
  assertEqual(#h.loginCalls, 1, "aborted guard does not dispatch replacement")
  h.settings.refresh_seconds = 30
  h.controller:onConfigChanged()
  assertEqual(replacementMarkerCount(h.files), 1, "same-server reload persists unfinished replacement guard")
  assertEqual(#h.loginCalls, 2, "same-server reload dispatches replacement only after guard")
  assertEqual(h.loginCalls[2].password, "reconfig-guard-new-secret", "reload keeps replacement password")
  assertEqual(h.controller:getState().status, "connecting", "reloaded replacement reports connecting")
  h.loginCalls[2].callback({
    outcome = "policy_denied",
    reason = "Login blocked by 9Router policy",
  })
  local restored = h.controller:getState()
  assertEqual(restored.remembered, true, "reconfig guard abort preserves 403 fallback remembered")
  assertEqual(restored.storage_status, "saved", "reconfig guard abort preserves 403 fallback saved")
  assertEqual(#h.secretStoreCalls.erase, 0, "reconfig guard abort preserves old keyring on 403")
  assertSecretsAbsent(h.emits, {
    "reconfig-guard-old-secret", "reconfig-guard-new-secret",
    "auth_token=reconfig-guard-old-cookie",
  }, "reconfig guard abort emits")
end

-- 20f. A replacement guard persisted before a publication abort blocks old
-- keyring auto-loading in a recreated controller.
do
  local A = "http://a.example:20128"
  local sharedFiles = {}
  local sharedDir = "/data/observer-two-controller-keyring-test"
  local stored = { [A] = "two-controller-old-secret" }
  local abortsA, abortsB = 0, 0
  local abortPublish = false
  local first = newHarness({
    config = config({ remember_password = true, base_url = A }),
    now = 100,
    files = sharedFiles,
    dataDir = sharedDir,
    loadHandler = function(scope, callback)
      abortsA = abortsA + 1
      callback({ ok = true, secret = stored[scope] })
      return true
    end,
    onPublish = function(state)
      if abortPublish and state.status == "connecting" then
        abortPublish = false
        error("injected publication abort")
      end
    end,
  })
  first.controller:start()
  first.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=two-controller-old-cookie" })
  assertEqual(first.controller:getState().status, "connected", "two-controller setup connected")
  assertEqual(abortsA, 1, "two-controller setup loaded old keyring once")
  abortPublish = true
  local ok = pcall(function() first.controller:login("two-controller-new-secret") end)
  assertEqual(ok, false, "two-controller publication abort propagates")
  assertEqual(replacementMarkerCount(sharedFiles), 1, "two-controller guard persists before publication abort")
  assertEqual(#first.loginCalls, 1, "two-controller aborted publication does not dispatch")
  first.settings.refresh_seconds = 30
  first.controller:onConfigChanged()
  assertEqual(replacementMarkerCount(sharedFiles), 1, "same-server reload keeps persisted replacement guard")
  assertEqual(#first.loginCalls, 2, "same-server reload resumes guarded replacement")
  assertEqual(first.loginCalls[2].password, "two-controller-new-secret",
    "same-server reload keeps replacement password")

  local second = newHarness({
    config = config({ remember_password = true, base_url = A }),
    now = 200,
    files = sharedFiles,
    dataDir = sharedDir,
    loadHandler = function(scope, callback)
      abortsB = abortsB + 1
      callback({ ok = true, secret = stored[scope] })
      return true
    end,
  })
  second.controller:start()
  assertEqual(abortsB, 0, "recreated controller does not load old keyring under guard")
  assertEqual(#second.loginCalls, 0, "recreated controller does not auto-login old keyring")
  assertEqual(second.controller:getState().status, "unconfigured",
    "recreated controller asks for explicit password under guard")
  assertTrue(contains(second.controller:getState().storage_warning or "", "save password"),
    "recreated controller surfaces replacement guard warning")
  assertEqual(stored[A], "two-controller-old-secret", "old keyring entry remains preserved")
  assertSecretsAbsent(second.emits, { "two-controller-old-secret", "two-controller-new-secret" },
    "recreated controller emits")
end

-- 20g. Watchdog recovery resumes the original replacement attempt with its
-- 403 policy-denial fallback intact instead of starting a fresh login.
do
  local A = "http://a.example:20128"
  local abortGuard = false
  local h = newHarness({
    config = config({ remember_password = true, base_url = A }),
    now = 100,
    loadResult = { ok = true, secret = "watchdog-fallback-old-secret" },
  })
  h.controller:start()
  h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=watchdog-fallback-old-cookie" })
  assertEqual(h.controller:getState().remembered, true, "watchdog fallback setup remembered")
  local originalEnsure = h.controller.ensureSupersededGuard
  h.controller.ensureSupersededGuard = function(self, scope, token)
    if abortGuard then
      abortGuard = false
      error("injected guard abort")
    end
    return originalEnsure(self, scope, token)
  end
  abortGuard = true
  local ok = pcall(function() h.controller:login("watchdog-fallback-new-secret") end)
  assertEqual(ok, false, "watchdog fallback guard abort propagates")
  assertEqual(#h.loginCalls, 1, "watchdog fallback abort does not dispatch")
  h.setNow(136)
  h.controller:update()
  assertEqual(h.controller:getState().status, "connection_error", "watchdog fallback timeout recovered")
  assertEqual(#h.loginCalls, 1, "watchdog fallback waits for backoff")
  h.setNow(138)
  h.controller:update()
  assertEqual(#h.loginCalls, 2, "watchdog fallback resumes original replacement")
  assertEqual(h.loginCalls[2].password, "watchdog-fallback-new-secret", "resumed replacement keeps password")
  assertEqual(replacementMarkerCount(h.files), 1, "resumed replacement persists guard")
  h.loginCalls[2].callback({
    outcome = "policy_denied",
    reason = "Login blocked by 9Router policy",
  })
  local denied = h.controller:getState()
  assertEqual(denied.status, "authentication_required", "resumed 403 requires authentication")
  assertEqual(denied.remembered, true, "resumed 403 restores old remembered state")
  assertEqual(denied.storage_status, "saved", "resumed 403 restores old saved state")
  assertEqual(denied.storage_warning, nil, "resumed 403 clears guard warning")
  assertEqual(#h.secretStoreCalls.erase, 0, "resumed 403 preserves old keyring")
  assertSecretsAbsent(h.emits, {
    "watchdog-fallback-old-secret", "watchdog-fallback-new-secret",
    "auth_token=watchdog-fallback-old-cookie",
  }, "watchdog fallback emits")
end

-- 20h. Timeout schedules retry before publishing connection_error, so a
-- second publication abort cannot disable automatic recovery.
do
  local abortConnecting, abortTimeout = false, false
  local h = newHarness({
    config = config({ remember_password = false }),
    now = 100,
    onPublish = function(state)
      if abortConnecting and state.status == "connecting" and state.reason == "Signing in" then
        abortConnecting = false
        error("injected connecting publication abort")
      elseif abortTimeout and state.status == "connection_error" then
        abortTimeout = false
        error("injected timeout publication abort")
      end
    end,
  })
  h.controller:start()
  abortConnecting = true
  local ok = pcall(function() h.controller:login("second-interruption-secret") end)
  assertEqual(ok, false, "first publication abort propagates")
  assertEqual(#h.loginCalls, 0, "first publication abort does not dispatch")
  h.setNow(136)
  abortTimeout = true
  local okTimeout = pcall(function() h.controller:update() end)
  assertEqual(okTimeout, false, "second timeout publication abort propagates")
  assertEqual(h.emits[#h.emits].status, "connection_error", "timeout state emitted before second abort")
  assertEqual(#h.loginCalls, 0, "timeout publication abort does not dispatch immediately")
  h.setNow(138)
  h.controller:update()
  assertEqual(#h.loginCalls, 1, "retry stays scheduled after timeout publication abort")
  assertEqual(h.loginCalls[1].password, "second-interruption-secret",
    "scheduled retry keeps the replacement password")
  h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=second-interruption-cookie" })
  assertEqual(h.controller:getState().status, "connected", "second interruption recovers to connected")
  assertSecretsAbsent(h.emits, { "second-interruption-secret", "auth_token=second-interruption-cookie" },
    "second interruption emits")
end

-- 20d. Automatic login publication also arms watchdog recovery before
-- publishing connecting; an injected abort recovers through updates.
do
  local abortPublishing = false
  local h = newHarness({
    config = config({ remember_password = false }),
    now = 100,
    onPublish = function(state)
      if abortPublishing and state.status == "connecting" and state.reason == "Signing in" then
        abortPublishing = false
        error("injected automatic publish abort")
      end
    end,
  })
  h.controller:start()
  assertTrue(h.controller:login("auto-abort-secret"), "automatic abort setup login accepted")
  h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=auto-abort-old-cookie" })
  assertEqual(h.controller:getState().status, "connected", "automatic abort setup connected")

  abortPublishing = true
  local ok = pcall(function() h.controller:onConfigChanged() end)
  assertEqual(ok, false, "injected automatic publication abort propagates")
  assertEqual(h.emits[#h.emits].status, "connecting", "automatic connecting state published before abort")
  assertEqual(#h.loginCalls, 1, "aborted automatic publication does not dispatch login")
  h.setNow(135)
  h.controller:update()
  assertEqual(h.controller:getState().status, "connecting", "automatic recovery deadline is inclusive")
  h.setNow(136)
  h.controller:update()
  assertEqual(h.controller:getState().status, "connection_error", "automatic interrupted login recovers")
  assertEqual(#h.loginCalls, 1, "automatic timeout waits for backoff")
  h.setNow(138)
  h.controller:update()
  assertEqual(#h.loginCalls, 2, "automatic interrupted login retries after backoff")
  assertEqual(h.loginCalls[2].password, "auto-abort-secret", "automatic retry uses current password")
  h.loginCalls[2].callback({ outcome = "success", cookie = "auth_token=auto-abort-new-cookie" })
  assertEqual(h.controller:getState().status, "connected", "automatic interrupted login connects")
  assertSecretsAbsent(h.emits, {
    "auto-abort-secret", "auth_token=auto-abort-old-cookie", "auth_token=auto-abort-new-cookie",
  }, "automatic abort emits")
end

-- 20i. Resuming a replacement keeps its attempt identity, awaits an
-- outstanding fallback erase, and records the erase before 403 restoration.
do
  local A = "http://a.example:20128"
  local files = {}
  local dataDir = "/data/observer-resume-fallback-erase-test"
  local stored = { [A] = "resume-erase-old-secret" }
  local eraseCallbacks = {}
  local markerWritesAllowed = false
  local abortAfterGuard = false
  local h = newHarness({
    config = config({ remember_password = true, base_url = A }),
    now = 100,
    files = files,
    dataDir = dataDir,
    writeFile = function(path, content)
      if not markerWritesAllowed then return false end
      files[path] = content
      return true
    end,
    readFile = function(path)
      if files[path] == nil then return nil, "not found" end
      return files[path]
    end,
    fileExists = function(path) return files[path] ~= nil end,
    removeFile = function(path) files[path] = nil; return true end,
    loadResult = { ok = true, secret = "resume-erase-old-secret" },
    eraseHandler = function(scope, callback)
      eraseCallbacks[#eraseCallbacks + 1] = { scope = scope, callback = callback }
      return true
    end,
  })
  local originalEnsure = h.controller.ensureSupersededGuard
  h.controller.ensureSupersededGuard = function(self, scope, token)
    local settled = originalEnsure(self, scope, token)
    if abortAfterGuard then
      abortAfterGuard = false
      error("injected guard abort after fallback erase enqueue")
    end
    return settled
  end
  h.controller:start()
  h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=resume-erase-old-cookie" })
  assertEqual(h.controller:getState().status, "connected", "resume erase setup connected")
  abortAfterGuard = true
  local ok = pcall(function() h.controller:login("resume-erase-new-secret") end)
  assertEqual(ok, false, "resume erase guard abort propagates")
  assertEqual(#eraseCallbacks, 1, "fallback erase queued during aborted guard")
  assertEqual(#h.loginCalls, 1, "aborted guard did not dispatch replacement")
  markerWritesAllowed = true
  h.setNow(136)
  h.controller:update()
  assertEqual(h.controller:getState().status, "connection_error", "resume erase timeout recovered")
  h.setNow(138)
  h.controller:update()
  assertEqual(#h.loginCalls, 1, "resume awaits outstanding fallback erase before dispatch")
  assertEqual(replacementMarkerCount(files), 0, "resume cannot bypass pending erase with a new guard")
  stored[A] = nil
  eraseCallbacks[1].callback({ ok = true })
  assertEqual(#h.loginCalls, 2, "fallback erase completion resumes original replacement")
  assertEqual(h.loginCalls[2].password, "resume-erase-new-secret", "resumed replacement keeps password")
  assertEqual(replacementMarkerCount(files), 0, "confirmed erase needs no replacement marker")
  h.loginCalls[2].callback({
    outcome = "policy_denied",
    reason = "Login blocked by 9Router policy",
  })
  local denied = h.controller:getState()
  assertEqual(denied.status, "authentication_required", "erased attempt 403 requires authentication")
  assertEqual(denied.remembered, false, "erased attempt 403 does not restore remembered state")
  assertEqual(denied.storage_status, "not_requested", "erased attempt 403 does not restore saved state")
  assertEqual(#h.secretStoreCalls.erase, 1, "only original fallback erase touched keyring")
  assertSecretsAbsent(h.emits, {
    "resume-erase-old-secret", "resume-erase-new-secret",
    "auth_token=resume-erase-old-cookie",
  }, "resume fallback erase emits")
end

-- 20l. Same-server reload while a fallback erase is outstanding awaits the
-- erase and records it before dispatch/403 fallback restoration.
do
  local A = "http://a.example:20128"
  local files = {}
  local stored = { [A] = "reload-erase-old-secret" }
  local eraseCallbacks = {}
  local markerWritesAllowed = false
  local h = newHarness({
    config = config({ remember_password = true, base_url = A, refresh_seconds = 5 }),
    now = 100,
    files = files,
    dataDir = "/data/observer-reload-pending-erase-test",
    writeFile = function(path, content)
      if not markerWritesAllowed then return false end
      files[path] = content
      return true
    end,
    readFile = function(path)
      if files[path] == nil then return nil, "not found" end
      return files[path]
    end,
    fileExists = function(path) return files[path] ~= nil end,
    removeFile = function(path) files[path] = nil; return true end,
    loadResult = { ok = true, secret = "reload-erase-old-secret" },
    eraseHandler = function(scope, callback)
      eraseCallbacks[#eraseCallbacks + 1] = { scope = scope, callback = callback }
      return true
    end,
  })
  h.controller:start()
  h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=reload-erase-old-cookie" })
  assertTrue(h.controller:login("reload-erase-new-secret"), "reload erase replacement starts")
  assertEqual(#eraseCallbacks, 1, "reload erase fallback erase queued")
  assertEqual(#h.loginCalls, 1, "reload erase replacement gated before erase")
  markerWritesAllowed = true
  h.settings.refresh_seconds = 30
  h.controller:onConfigChanged()
  assertEqual(#h.loginCalls, 1, "reload awaits outstanding fallback erase before dispatch")
  assertEqual(replacementMarkerCount(files), 1, "reload persists durable marker while awaiting pending erase")
  stored[A] = nil
  eraseCallbacks[1].callback({ ok = true })
  assertEqual(#h.loginCalls, 2, "erase completion resumes reloaded replacement")
  assertEqual(h.loginCalls[2].password, "reload-erase-new-secret", "reloaded replacement keeps password")
  h.loginCalls[2].callback({
    outcome = "policy_denied",
    reason = "Login blocked by 9Router policy",
  })
  local denied = h.controller:getState()
  assertEqual(denied.remembered, false, "reloaded erased attempt 403 does not restore remembered")
  assertEqual(denied.storage_status, "not_requested", "reloaded erased attempt 403 does not restore saved")
  assertEqual(#h.secretStoreCalls.erase, 1, "reload erase touched keyring once")
  assertSecretsAbsent(h.emits, {
    "reload-erase-old-secret", "reload-erase-new-secret",
    "auth_token=reload-erase-old-cookie",
  }, "reload pending erase emits")
end

-- 20j. Wake and manual refresh on an unconfigured screen prioritize an
-- unfinished replacement guard instead of dropping pending auth work.
do
  local function interruptedUnconfiguredReplacement(password)
    local abortGuard = false
    local h = newHarness({
      config = config({ remember_password = false }),
      now = 100,
    })
    h.controller:start()
    local originalEnsure = h.controller.ensureSupersededGuard
    h.controller.ensureSupersededGuard = function(self, scope, token)
      if abortGuard then
        abortGuard = false
        error("injected guard abort on unconfigured")
      end
      return originalEnsure(self, scope, token)
    end
    abortGuard = true
    local ok = pcall(function() h.controller:login(password) end)
    assertEqual(ok, false, "unconfigured guard abort propagates")
    assertEqual(h.controller:getState().status, "unconfigured", "unconfigured guard abort keeps setup state")
    assertEqual(#h.loginCalls, 0, "unconfigured guard abort does not dispatch")
    return h
  end

  local wake = interruptedUnconfiguredReplacement("unconfigured-wake-secret")
  wake.controller:onResume()
  assertEqual(replacementMarkerCount(wake.files), 1, "onResume persists unfinished replacement guard")
  assertEqual(#wake.loginCalls, 1, "onResume dispatches interrupted replacement")
  assertEqual(wake.loginCalls[1].password, "unconfigured-wake-secret", "onResume keeps replacement password")
  assertEqual(wake.controller:getState().status, "connecting", "onResume reports connecting")

  local refresh = interruptedUnconfiguredReplacement("unconfigured-refresh-secret")
  refresh.controller:refresh()
  assertEqual(replacementMarkerCount(refresh.files), 1, "manual refresh persists unfinished replacement guard")
  assertEqual(#refresh.loginCalls, 1, "manual refresh dispatches interrupted replacement")
  assertEqual(refresh.loginCalls[1].password, "unconfigured-refresh-secret",
    "manual refresh keeps replacement password")
  assertEqual(refresh.controller:getState().status, "connecting", "manual refresh reports connecting")
end

-- 20k. Marker persistence confirms present markers and retries absent ones
-- before destructive fallback erase; read errors fail closed without erasing.
do
  local A = "http://a.example:20128"

  local function markerConnectionSetup(writeFile, readFile, eraseCounter)
    local files = {}
    local h = newHarness({
      config = config({ remember_password = true, base_url = A }),
      now = 100,
      files = files,
      dataDir = "/data/observer-marker-persistence-fault-test",
      writeFile = writeFile(files),
      readFile = readFile(files),
      fileExists = function(path) return files[path] ~= nil end,
      removeFile = function(path) files[path] = nil; return true end,
      loadResult = { ok = true, secret = "marker-persistence-old-secret" },
      eraseHandler = function(_, callback)
        eraseCounter.count = eraseCounter.count + 1
        callback({ ok = true })
        return true
      end,
    })
    h.controller:start()
    h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=marker-persistence-old-cookie" })
    return h
  end

  local interruptErase = { count = 0 }
  local interruptedWrite = false
  local interrupted = markerConnectionSetup(
    function(files)
      return function(path, content)
        files[path] = content
        if not interruptedWrite and path:find(".superseded-", 1, true) then
          interruptedWrite = true
          error("injected VM interrupt after marker write")
        end
        return true
      end
    end,
    function(files)
      return function(path)
        if files[path] == nil then return nil, "not found" end
        return files[path]
      end
    end,
    interruptErase
  )
  assertTrue(interrupted.controller:login("marker-interrupt-new-secret"), "marker interrupt replacement starts")
  assertEqual(interruptErase.count, 0, "confirmed marker presence avoids destructive fallback erase")
  assertEqual(replacementMarkerCount(interrupted.files), 1, "marker remains durable after write interrupt")
  assertEqual(#interrupted.loginCalls, 2, "replacement dispatches after confirmed marker")
  assertEqual(interrupted.loginCalls[2].password, "marker-interrupt-new-secret", "interrupt keeps password")
  assertEqual(interrupted.controller:getState().status, "connecting", "interrupt replacement reports connecting")
  assertSecretsAbsent(interrupted.emits, {
    "marker-persistence-old-secret", "marker-interrupt-new-secret",
    "auth_token=marker-persistence-old-cookie",
  }, "marker interrupt emits")

  local retryErase = { count = 0 }
  local markerAttempts = 0
  local retried = markerConnectionSetup(
    function(files)
      return function(path, content)
        if path:find(".superseded-", 1, true) then
          markerAttempts = markerAttempts + 1
          if markerAttempts == 1 then return false end
        end
        files[path] = content
        return true
      end
    end,
    function(files)
      return function(path)
        if files[path] == nil then return nil, "not found" end
        return files[path]
      end
    end,
    retryErase
  )
  assertTrue(retried.controller:login("marker-retry-new-secret"), "marker retry replacement starts")
  assertEqual(markerAttempts, 2, "confirmed-absent marker write is retried once")
  assertEqual(retryErase.count, 0, "successful marker retry avoids fallback erase")
  assertEqual(replacementMarkerCount(retried.files), 1, "retried marker is durable")
  assertEqual(#retried.loginCalls, 2, "replacement dispatches after marker retry")
  assertEqual(retried.loginCalls[2].password, "marker-retry-new-secret", "retry keeps password")

  local readErrorErase = { count = 0 }
  local readErrorActive = false
  local readError = markerConnectionSetup(
    function(files)
      return function(_, _) return false end
    end,
    function(files)
      return function(path)
        if readErrorActive then error("raw-marker-read-error") end
        if files[path] == nil then return nil, "not found" end
        return files[path]
      end
    end,
    readErrorErase
  )
  readErrorActive = true
  assertTrue(readError.controller:login("marker-read-error-new-secret"), "marker read-error replacement starts")
  assertEqual(readErrorErase.count, 0, "unreadable marker state avoids destructive fallback erase")
  assertEqual(#readError.loginCalls, 1, "unreadable marker state keeps replacement gated")
  assertEqual(readError.controller:getState().status, "connecting", "unreadable marker waits for guard storage")
  assertTrue(contains(readError.controller:getState().storage_warning or "", "save password"),
    "unreadable marker state surfaces save warning")
  assertSecretsAbsent(readError.emits, {
    "marker-persistence-old-secret", "marker-read-error-new-secret",
    "auth_token=marker-persistence-old-cookie", "raw-marker-read-error",
  }, "marker read error emits")
end

-- 20m. A replacement allocates a unique attempt token before any interruptible
-- guard work; resuming only reuses that attempt's own token.
do
  local seenTokens = {}
  local h = newHarness({
    config = config({ remember_password = true }),
    now = 100,
    loadResult = { ok = true, secret = "token-identity-old-secret" },
  })
  h.controller:start()
  h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=token-identity-old-cookie" })
  local originalEnsure = h.controller.ensureSupersededGuard
  h.controller.ensureSupersededGuard = function(self, scope, token)
    seenTokens[#seenTokens + 1] = token
    return originalEnsure(self, scope, token)
  end
  assertTrue(h.controller:login("token-identity-first-secret"), "token identity first replacement starts")
  assertEqual(#h.loginCalls, 2, "token identity first replacement dispatched")
  assertEqual(#seenTokens, 1, "token identity first replacement allocated token")
  local firstToken = seenTokens[1]
  h.loginCalls[2].callback({ outcome = "connection_error", reason = "Unable to reach 9Router" })
  assertEqual(h.controller:getState().status, "connection_error", "token identity first replacement failed")

  local originalAccept = h.controller.acceptReplacementGuard
  local interruptBeforeGuard = true
  h.controller.acceptReplacementGuard = function(self, scope, options)
    if interruptBeforeGuard then
      interruptBeforeGuard = false
      error("injected interrupt before guard token allocation")
    end
    return originalAccept(self, scope, options)
  end
  local ok = pcall(function() h.controller:login("token-identity-second-secret") end)
  assertEqual(ok, false, "second replacement interrupted before guard allocation")
  assertEqual(#h.loginCalls, 2, "interrupted second replacement not dispatched")
  h.setNow(136)
  h.controller:update()
  assertEqual(h.controller:getState().status, "connection_error", "token identity timeout recovered")
  h.setNow(138)
  h.controller:update()
  assertEqual(#h.loginCalls, 3, "interrupted second replacement retries after backoff")
  assertEqual(h.loginCalls[3].password, "token-identity-second-secret", "retry keeps second password")
  assertEqual(#seenTokens, 2, "retried replacement invokes guard allocation")
  assertTrue(seenTokens[2] ~= firstToken, "retried replacement uses fresh attempt token")
  assertSecretsAbsent(h.emits, {
    "token-identity-old-secret", "token-identity-first-secret", "token-identity-second-secret",
    "auth_token=token-identity-old-cookie",
  }, "token identity emits")
end

-- 20n. Secret queue completion settles active/bookkeeping state before calling
-- a publishing callback, so an abort cannot wedge queued work.
do
  local loadCalls = {}
  local abortNextPublish = false
  local h = newHarness({
    config = config({ remember_password = true, refresh_seconds = 5 }),
    now = 100,
    loadHandler = function(scope, callback)
      loadCalls[#loadCalls + 1] = { scope = scope, callback = callback }
      return true
    end,
    onPublish = function()
      if abortNextPublish then
        abortNextPublish = false
        error("injected queue completion publish abort")
      end
    end,
  })
  h.controller:start()
  assertEqual(#loadCalls, 1, "queue abort initial lookup active")
  abortNextPublish = true
  local ok = pcall(function()
    loadCalls[1].callback({ ok = true, secret = "queue-completion-secret" })
  end)
  assertEqual(ok, false, "queue completion publication abort propagates")
  h.settings.refresh_seconds = 30
  h.controller:onConfigChanged()
  assertEqual(#loadCalls, 2, "queue remains usable after completion callback abort")
  assertSecretsAbsent(h.emits, { "queue-completion-secret" }, "queue completion abort emits")
end

-- 20o. Unreadable marker persistence retries automatically with bounded
-- backoff after filesystem recovery, while erase-in-flight never marker-retries.
do
  local A = "http://a.example:20128"

  local files = {}
  local writeAllowed = false
  local readError = false
  local writeAttempts = 0
  local eraseCalls = {}
  local h = newHarness({
    config = config({ remember_password = true, base_url = A }),
    now = 100,
    files = files,
    dataDir = "/data/observer-marker-read-retry-test",
    writeFile = function(path, content)
      if path:find(".superseded-", 1, true) then writeAttempts = writeAttempts + 1 end
      if not writeAllowed then return false end
      files[path] = content
      return true
    end,
    readFile = function(path)
      if readError then error("raw-marker-read-error") end
      if files[path] == nil then return nil, "not found" end
      return files[path]
    end,
    fileExists = function(path) return files[path] ~= nil end,
    removeFile = function(path) files[path] = nil; return true end,
    loadResult = { ok = true, secret = "marker-retry-old-secret" },
    eraseHandler = function(scope, callback)
      eraseCalls[#eraseCalls + 1] = { scope = scope, callback = callback }
      return true
    end,
  })
  h.controller:start()
  h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=marker-retry-old-cookie" })
  readError = true
  assertTrue(h.controller:login("marker-retry-new-secret"), "marker retry replacement starts")
  assertEqual(#eraseCalls, 0, "unreadable marker avoids destructive erase")
  assertEqual(#h.loginCalls, 1, "unreadable marker gated initially")
  local initialAttempts = writeAttempts
  assertTrue(initialAttempts >= 2, "initial marker persistence attempts performed")
  assertEqual(h.controller:getState().status, "connecting", "unreadable marker waits in connecting state")
  h.setNow(101)
  h.controller:update()
  assertEqual(writeAttempts, initialAttempts, "marker retry waits for initial backoff")
  h.setNow(102)
  h.controller:update()
  assertTrue(writeAttempts > initialAttempts, "marker retry rechecks after initial backoff")
  local retriedAttempts = writeAttempts
  assertEqual(#eraseCalls, 0, "still-unreadable marker retry avoids erase")
  assertEqual(#h.loginCalls, 1, "still-unreadable marker retry remains gated")
  h.setNow(103)
  h.controller:update()
  assertEqual(writeAttempts, retriedAttempts, "marker retry backoff grows")
  readError = false
  writeAllowed = true
  h.setNow(106)
  h.controller:update()
  assertEqual(#h.loginCalls, 2, "marker retry dispatches after filesystem recovery")
  assertEqual(h.loginCalls[2].password, "marker-retry-new-secret", "marker retry keeps replacement password")
  assertEqual(replacementMarkerCount(files), 1, "recovered marker persistence writes marker")
  assertEqual(#eraseCalls, 0, "recovered marker needs no fallback erase")
  h.loginCalls[2].callback({ outcome = "success", cookie = "auth_token=marker-retry-new-cookie" })
  assertEqual(h.controller:getState().status, "connected", "marker retry replacement connects")

  local files2 = {}
  local writeAllowed2 = false
  local stored2 = { [A] = "erase-flight-old-secret" }
  local eraseCalls2 = {}
  local h2 = newHarness({
    config = config({ remember_password = true, base_url = A }),
    now = 200,
    files = files2,
    dataDir = "/data/observer-erase-flight-no-marker-retry-test",
    writeFile = function(path, content)
      if not writeAllowed2 then return false end
      files2[path] = content
      return true
    end,
    readFile = function(path)
      if files2[path] == nil then return nil, "not found" end
      return files2[path]
    end,
    fileExists = function(path) return files2[path] ~= nil end,
    removeFile = function(path) files2[path] = nil; return true end,
    loadResult = { ok = true, secret = "erase-flight-old-secret" },
    eraseHandler = function(scope, callback)
      eraseCalls2[#eraseCalls2 + 1] = { scope = scope, callback = callback }
      return true
    end,
  })
  h2.controller:start()
  h2.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=erase-flight-old-cookie" })
  assertTrue(h2.controller:login("erase-flight-new-secret"), "erase flight replacement starts")
  assertEqual(#eraseCalls2, 1, "erase flight fallback erase queued")
  assertEqual(#h2.loginCalls, 1, "erase flight replacement gated")
  writeAllowed2 = true
  h2.setNow(202)
  h2.controller:update()
  h2.setNow(206)
  h2.controller:update()
  assertEqual(#h2.loginCalls, 1, "erase-in-flight does not marker-retry or dispatch")
  assertEqual(replacementMarkerCount(files2), 0, "erase-in-flight writes no marker")
  assertEqual(#eraseCalls2, 1, "erase-in-flight does not duplicate erase")
  stored2[A] = nil
  eraseCalls2[1].callback({ ok = true })
  assertEqual(#h2.loginCalls, 2, "erase completion resumes original replacement")
  assertEqual(h2.loginCalls[2].password, "erase-flight-new-secret", "erase completion keeps password")
end

-- 20p. Erase metadata confirmation failure is an unknown erase outcome; a
-- later 403 must fail closed and retain durable guards across reload/restart.
do
  local A = "http://a.example:20128"
  local files = {}
  local dataDir = "/data/observer-unknown-erase-403-test"
  local failSuperseded = true
  local eraseCallbacks = {}
  local loadCount = 0
  local h = newHarness({
    config = config({ remember_password = true, base_url = A, refresh_seconds = 5 }),
    now = 100,
    files = files,
    dataDir = dataDir,
    writeFile = function(path, content)
      if failSuperseded and path:find(".superseded-", 1, true) then return false end
      files[path] = content
      return true
    end,
    readFile = function(path)
      if files[path] == nil then return nil, "not found" end
      return files[path]
    end,
    fileExists = function(path) return files[path] ~= nil end,
    removeFile = function(path) files[path] = nil; return true end,
    loadHandler = function(_, callback)
      loadCount = loadCount + 1
      callback({ ok = true, secret = "unknown-erase-old-secret" })
      return true
    end,
    eraseHandler = function(scope, callback)
      eraseCallbacks[#eraseCallbacks + 1] = { scope = scope, callback = callback }
      return true
    end,
  })
  local function durableGuardCount()
    local count = 0
    for path in pairs(files) do
      if path:find(".superseded-", 1, true) or path:find(".erase-pending-", 1, true) then
        count = count + 1
      end
    end
    return count
  end
  h.controller:start()
  h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=unknown-erase-old-cookie" })
  assertTrue(h.controller:login("unknown-erase-new-secret"), "unknown erase replacement starts")
  assertEqual(#eraseCallbacks, 1, "unknown erase fallback erase queued")
  assertEqual(#h.loginCalls, 1, "unknown erase replacement gated")
  eraseCallbacks[1].callback({ ok = false, error = "raw-metadata-confirmation-failure" })
  assertEqual(h.controller:getState().status, "storage_error", "metadata failure surfaces storage error")
  failSuperseded = false
  h.settings.refresh_seconds = 30
  h.controller:onConfigChanged()
  assertEqual(#h.loginCalls, 2, "reload resumes replacement after marker recovers")
  assertEqual(h.loginCalls[2].password, "unknown-erase-new-secret", "reload keeps replacement password")
  h.loginCalls[2].callback({
    outcome = "policy_denied",
    reason = "Login blocked by 9Router policy",
  })
  local denied = h.controller:getState()
  assertEqual(denied.status, "authentication_required", "unknown erase 403 requires authentication")
  assertEqual(denied.remembered, false, "unknown erase 403 does not restore remembered state")
  assertEqual(denied.storage_status, "failed", "unknown erase 403 keeps failed storage state")
  assertTrue(contains(denied.storage_warning or "", "password"),
    "unknown erase 403 keeps fail-closed warning")
  assertEqual(#h.secretStoreCalls.erase, 1, "unknown erase attempted erase once")
  assertTrue(durableGuardCount() >= 1, "unknown erase 403 retains durable guards")
  local loadsBeforeReload = loadCount
  local loginsBeforeReload = #h.loginCalls
  h.controller:onConfigChanged()
  assertEqual(loadCount, loadsBeforeReload, "same-server reload honors retained unknown-erase guard")
  assertEqual(#h.loginCalls, loginsBeforeReload, "same-server reload does not dispatch old entry")
  local restartLoads = 0
  local restart = newHarness({
    config = config({ remember_password = true, base_url = A }),
    now = 200,
    files = files,
    dataDir = dataDir,
    loadHandler = function(_, callback)
      restartLoads = restartLoads + 1
      callback({ ok = true, secret = "unknown-erase-old-secret" })
      return true
    end,
  })
  restart.controller:start()
  assertEqual(restartLoads, 0, "restart with retained unknown-erase guard skips old keyring load")
  assertEqual(#restart.loginCalls, 0, "restart does not auto-login old keyring")
  assertEqual(restart.controller:getState().status, "unconfigured", "restart asks for explicit password")
  assertSecretsAbsent(h.emits, {
    "unknown-erase-old-secret", "unknown-erase-new-secret",
    "auth_token=unknown-erase-old-cookie", "raw-metadata-confirmation-failure",
  }, "unknown erase 403 emits")
  assertSecretsAbsent(restart.emits, { "unknown-erase-old-secret" }, "unknown erase restart emits")
end

-- 20q. Queue completion keeps the same registered queue through callbacks so
-- reentrant operations cannot replace the registry and let a stale drain erase
-- a newer password store.
do
  local loadCalls = {}
  local storeCallbacks = {}
  local eraseCalls = {}
  local deferLoads = false
  local hook = nil
  local inHook = false
  local h = newHarness({
    config = config({ remember_password = true }),
    now = 100,
    loadHandler = function(scope, callback)
      loadCalls[#loadCalls + 1] = { scope = scope, callback = callback }
      if deferLoads then return true end
      callback({ ok = true, secret = "queue-reentrant-old-secret" })
      return true
    end,
    storeHandler = function(scope, secret, callback)
      storeCallbacks[#storeCallbacks + 1] = { scope = scope, secret = secret, callback = callback }
      return true
    end,
    eraseHandler = function(scope, callback)
      eraseCalls[#eraseCalls + 1] = { scope = scope }
      callback({ ok = true })
      return true
    end,
    onPublish = function()
      if inHook or hook == nil then return end
      local fn = hook
      hook = nil
      inHook = true
      fn()
      inHook = false
    end,
  })
  h.controller:start()
  assertEqual(#loadCalls, 1, "queue reentrant startup lookup")
  h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=queue-reentrant-old-cookie" })
  assertEqual(h.controller:getState().status, "connected", "queue reentrant setup connected")
  assertTrue(h.controller:login("queue-reentrant-new-secret"), "queue reentrant replacement starts")
  assertEqual(#h.loginCalls, 2, "queue reentrant replacement dispatched")
  h.loginCalls[2].callback({ outcome = "success", cookie = "auth_token=queue-reentrant-new-cookie" })
  assertEqual(#storeCallbacks, 1, "queue reentrant replacement store pending")
  deferLoads = true
  hook = function()
    h.controller:logout()
    h.controller:onConfigChanged()
  end
  storeCallbacks[1].callback({ ok = true })
  assertEqual(#loadCalls, 2, "reentrant lookup starts once after erase completion")
  assertEqual(#eraseCalls, 1, "reentrant erase completed once")
  h.controller:logout()
  assertEqual(#eraseCalls, 1, "later erase stays queued behind active reentrant lookup")
  assertSecretsAbsent(h.emits, {
    "queue-reentrant-old-secret", "queue-reentrant-new-secret",
    "auth_token=queue-reentrant-old-cookie", "auth_token=queue-reentrant-new-cookie",
  }, "queue reentrant emits")
end

-- 20r. Starting a second replacement invalidates a stale pending record from
-- the first, so an interruption cannot resurrect the old token or password.
do
  local A = "http://a.example:20128"
  local files = {}
  local writeAllowed = false
  local readError = false
  local h = newHarness({
    config = config({ remember_password = true, base_url = A }),
    now = 100,
    files = files,
    dataDir = "/data/observer-stale-pending-replacement-test",
    writeFile = function(path, content)
      if not writeAllowed then return false end
      files[path] = content
      return true
    end,
    readFile = function(path)
      if readError then error("raw-stale-pending-read-error") end
      if files[path] == nil then return nil, "not found" end
      return files[path]
    end,
    fileExists = function(path) return files[path] ~= nil end,
    removeFile = function(path) files[path] = nil; return true end,
    loadResult = { ok = true, secret = "stale-pending-old-secret" },
  })
  h.controller:start()
  h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=stale-pending-old-cookie" })
  readError = true
  assertTrue(h.controller:login("stale-pending-first-secret"), "stale pending first replacement starts")
  assertEqual(#h.loginCalls, 1, "stale pending first replacement gated")
  local originalAccept = h.controller.acceptReplacementGuard
  local interruptSecond = true
  h.controller.acceptReplacementGuard = function(self, scope, options)
    if interruptSecond then
      interruptSecond = false
      error("injected second replacement interrupt")
    end
    return originalAccept(self, scope, options)
  end
  local ok = pcall(function() h.controller:login("stale-pending-second-secret") end)
  assertEqual(ok, false, "stale pending second replacement interrupted")
  readError = false
  writeAllowed = true
  h.setNow(136)
  h.controller:update()
  assertEqual(h.controller:getState().status, "connection_error", "stale pending timeout recovered")
  h.setNow(138)
  h.controller:update()
  assertEqual(#h.loginCalls, 2, "interrupted second replacement dispatches after backoff")
  assertEqual(h.loginCalls[2].password, "stale-pending-second-secret",
    "stale pending record cannot resurrect old password/token")
  assertEqual(replacementMarkerCount(files), 1, "second replacement persists its own guard")
  assertSecretsAbsent(h.emits, {
    "stale-pending-old-secret", "stale-pending-first-secret", "stale-pending-second-secret",
    "auth_token=stale-pending-old-cookie", "raw-stale-pending-read-error",
  }, "stale pending emits")
end

-- 20s. Marker retry arms its next retry before interruptible guard work; an
-- abort during that work does not leave automatic retry disabled.
do
  local A = "http://a.example:20128"
  local files = {}
  local writeAllowed = false
  local readError = false
  local writeAttempts = 0
  local h = newHarness({
    config = config({ remember_password = true, base_url = A }),
    now = 100,
    files = files,
    dataDir = "/data/observer-marker-retry-interrupt-test",
    writeFile = function(path, content)
      if path:find(".superseded-", 1, true) then writeAttempts = writeAttempts + 1 end
      if not writeAllowed then return false end
      files[path] = content
      return true
    end,
    readFile = function(path)
      if readError then error("raw-marker-retry-interrupt-read") end
      if files[path] == nil then return nil, "not found" end
      return files[path]
    end,
    fileExists = function(path) return files[path] ~= nil end,
    removeFile = function(path) files[path] = nil; return true end,
    loadResult = { ok = true, secret = "marker-retry-interrupt-old-secret" },
  })
  h.controller:start()
  h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=marker-retry-interrupt-old-cookie" })
  readError = true
  assertTrue(h.controller:login("marker-retry-interrupt-new-secret"), "marker retry interrupt starts")
  assertEqual(#h.loginCalls, 1, "marker retry interrupt initially gated")
  local originalEnsure = h.controller.ensureSupersededGuard
  local interruptRetry = true
  h.controller.ensureSupersededGuard = function(self, scope, token)
    if interruptRetry then
      interruptRetry = false
      error("injected marker retry interrupt")
    end
    return originalEnsure(self, scope, token)
  end
  readError = false
  writeAllowed = true
  h.setNow(102)
  local ok = pcall(function() h.controller:update() end)
  assertEqual(ok, false, "interrupted marker retry propagates")
  assertEqual(#h.loginCalls, 1, "interrupted marker retry does not dispatch directly")
  assertEqual(replacementMarkerCount(files), 0, "interrupted marker retry wrote no marker")
  h.setNow(106)
  h.controller:update()
  assertEqual(#h.loginCalls, 2, "marker retry resumes after armed backoff")
  assertEqual(h.loginCalls[2].password, "marker-retry-interrupt-new-secret",
    "marker retry interrupt keeps replacement password")
  assertEqual(replacementMarkerCount(files), 1, "recovered marker retry persists marker")
  assertSecretsAbsent(h.emits, {
    "marker-retry-interrupt-old-secret", "marker-retry-interrupt-new-secret",
    "auth_token=marker-retry-interrupt-old-cookie", "raw-marker-retry-interrupt-read",
  }, "marker retry interrupt emits")
end

-- 20t. A second submission abort after token change still installs its new
-- password/token/recovery before interruptible work and disarms stale timers.
do
  local A = "http://a.example:20128"
  local files = {}
  local writeAllowed = false
  local readError = false
  local eraseCalls = 0
  local h = newHarness({
    config = config({ remember_password = true, base_url = A }),
    now = 100,
    files = files,
    dataDir = "/data/observer-second-submit-atomic-test",
    writeFile = function(path, content)
      if not writeAllowed then return false end
      files[path] = content
      return true
    end,
    readFile = function(path)
      if readError then error("raw-atomic-read-error") end
      if files[path] == nil then return nil, "not found" end
      return files[path]
    end,
    fileExists = function(path) return files[path] ~= nil end,
    removeFile = function(path) files[path] = nil; return true end,
    loadResult = { ok = true, secret = "atomic-old-secret" },
    eraseHandler = function(_, callback)
      eraseCalls = eraseCalls + 1
      callback({ ok = false })
      return true
    end,
  })
  h.controller:start()
  h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=atomic-old-cookie" })
  readError = true
  assertTrue(h.controller:login("atomic-first-secret"), "atomic first replacement starts")
  assertEqual(#h.loginCalls, 1, "atomic first replacement gated with marker retry timer")
  assertEqual(#h.emits > 0, true, "atomic first replacement published waiting state")
  local originalStop = h.controller.stopDataSession
  local abortStop = true
  h.controller.stopDataSession = function(self, silent)
    if abortStop then
      abortStop = false
      error("injected abort after attempt state install")
    end
    return originalStop(self, silent)
  end
  local ok = pcall(function() h.controller:login("atomic-second-secret") end)
  assertEqual(ok, false, "second submission abort propagates")
  readError = false
  writeAllowed = true
  h.setNow(102)
  h.controller:update()
  assertEqual(#h.loginCalls, 1, "stale first timer does not send first password")
  h.setNow(136)
  h.controller:update()
  assertEqual(h.controller:getState().status, "connection_error", "second submission watchdog recovers")
  h.setNow(138)
  h.controller:update()
  assertEqual(#h.loginCalls, 2, "second submission recovers after abort")
  assertEqual(h.loginCalls[2].password, "atomic-second-secret",
    "second submission password installed before abort")
  assertEqual(replacementMarkerCount(files), 1, "recovered second submission persists marker")
  assertEqual(eraseCalls, 0, "atomic recovery does not run destructive erase")
  assertSecretsAbsent(h.emits, {
    "atomic-old-secret", "atomic-first-secret", "atomic-second-secret",
    "auth_token=atomic-old-cookie", "raw-atomic-read-error",
  }, "second submission atomic emits")
end

-- 20u. A fallback erase reservation aborted before enqueue must not become a
-- phantom pending erase that blocks resuming the replacement attempt.
do
  local A = "http://a.example:20128"
  local files = {}
  local writeAllowed = false
  local eraseCalls = 0
  local h = newHarness({
    config = config({ remember_password = true, base_url = A }),
    now = 100,
    files = files,
    dataDir = "/data/observer-phantom-fallback-erase-test",
    writeFile = function(path, content)
      if not writeAllowed then return false end
      files[path] = content
      return true
    end,
    readFile = function(path)
      if files[path] == nil then return nil, "not found" end
      return files[path]
    end,
    fileExists = function(path) return files[path] ~= nil end,
    removeFile = function(path) files[path] = nil; return true end,
    loadResult = { ok = true, secret = "phantom-erase-old-secret" },
    eraseHandler = function(_, callback)
      eraseCalls = eraseCalls + 1
      callback({ ok = true })
      return true
    end,
  })
  h.controller:start()
  h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=phantom-erase-old-cookie" })
  local sourceHandle = assert(io.open("observer_controller.luau", "r"))
  local source = sourceHandle:read("*a")
  sourceHandle:close()
  local guardLine, enqueueLine = nil, nil
  local lineNumber = 0
  for line in (source .. "\n"):gmatch("(.-)\n") do
    lineNumber = lineNumber + 1
    if line:find("guardFallbackEraseTokens[scope] = eraseToken", 1, true) then
      guardLine = lineNumber
    elseif guardLine ~= nil and lineNumber > guardLine
      and line:find('enqueueSecretOp("erase", scope, nil, function', 1, true) then
      enqueueLine = lineNumber
      break
    end
  end
  assertTrue(enqueueLine ~= nil, "phantom erase fault hook line located")
  local injected = false
  debug.sethook(function(_, line)
    if not injected and line == enqueueLine then
      injected = true
      error("injected abort before fallback erase enqueue")
    end
  end, "l")
  local ok = pcall(function() h.controller:login("phantom-erase-new-secret") end)
  debug.sethook()
  assertEqual(ok, false, "phantom fallback erase reservation abort propagates")
  assertEqual(eraseCalls, 0, "phantom abort queued no erase")
  writeAllowed = true
  h.setNow(136)
  h.controller:update()
  assertEqual(h.controller:getState().status, "connection_error", "phantom erase timeout recovers")
  h.setNow(138)
  h.controller:update()
  assertEqual(#h.loginCalls, 2, "phantom reservation does not block replacement resume")
  assertEqual(h.loginCalls[2].password, "phantom-erase-new-secret",
    "phantom reservation keeps replacement password")
  assertEqual(replacementMarkerCount(files), 1, "resumed replacement persists marker")
  assertEqual(eraseCalls, 0, "phantom reservation never runs destructive erase")
  assertSecretsAbsent(h.emits, {
    "phantom-erase-old-secret", "phantom-erase-new-secret",
    "auth_token=phantom-erase-old-cookie",
  }, "phantom erase emits")
end

-- 20v. Lookup timeout arms retry and cancels queued lookup before publishing;
-- a publication abort cannot wedge the queue or disable lookup retry.
do
  local loadCalls = {}
  local abortLookupTimeout = false
  local h = newHarness({
    config = config({ remember_password = true }),
    now = 100,
    loadHandler = function(scope, callback)
      loadCalls[#loadCalls + 1] = { scope = scope, callback = callback }
      return true
    end,
    onPublish = function(state)
      if abortLookupTimeout and state.status == "storage_error" then
        abortLookupTimeout = false
        error("injected lookup timeout publish abort")
      end
    end,
  })
  h.controller:start()
  assertEqual(#loadCalls, 1, "lookup timeout initial lookup active")
  abortLookupTimeout = true
  h.setNow(113)
  local ok = pcall(function() h.controller:update() end)
  assertEqual(ok, false, "lookup timeout publication abort propagates")
  assertEqual(h.emits[#h.emits].status, "storage_error", "lookup timeout state emitted before abort")
  assertEqual(h.controller:getState().status, "storage_error", "lookup timeout state retained")
  h.setNow(114)
  h.controller:update()
  assertEqual(#loadCalls, 1, "lookup retry waits backoff after publication abort")
  h.setNow(115)
  h.controller:update()
  assertEqual(#loadCalls, 2, "lookup retry dispatches after publication abort")
  assertSecretsAbsent(h.emits, { "lookup-timeout-secret" }, "lookup timeout abort emits")
end

-- 20w. Interrupting at the generation commit line must not leave a stale
-- timer able to send the previous password; committed new attempt recovers.
do
  local A = "http://a.example:20128"
  local files = {}
  local writeAllowed = false
  local readError = false
  local h = newHarness({
    config = config({ remember_password = true, base_url = A }),
    now = 100,
    files = files,
    dataDir = "/data/observer-generation-commit-test",
    writeFile = function(path, content)
      if not writeAllowed then return false end
      files[path] = content
      return true
    end,
    readFile = function(path)
      if readError then error("raw-generation-read-error") end
      if files[path] == nil then return nil, "not found" end
      return files[path]
    end,
    fileExists = function(path) return files[path] ~= nil end,
    removeFile = function(path) files[path] = nil; return true end,
    loadResult = { ok = true, secret = "generation-old-secret" },
  })
  h.controller:start()
  h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=generation-old-cookie" })
  readError = true
  assertTrue(h.controller:login("generation-first-secret"), "generation first replacement starts")
  assertEqual(#h.loginCalls, 1, "generation first replacement gated with marker retry")
  local sourceHandle = assert(io.open("observer_controller.luau", "r"))
  local source = sourceHandle:read("*a")
  sourceHandle:close()
  local loginLine, resumeLine, generationLine = nil, nil, nil
  local lineNumber = 0
  for line in (source .. "\n"):gmatch("(.-)\n") do
    lineNumber = lineNumber + 1
    if line:find("function self:login(password)", 1, true) then
      loginLine = lineNumber
    elseif loginLine ~= nil and line:find("function self:resumeReplacementAttempt()", 1, true) then
      resumeLine = lineNumber
    elseif loginLine ~= nil and resumeLine == nil
      and line:find("self.generation = self.generation + 1", 1, true) then
      generationLine = lineNumber
    end
  end
  assertTrue(generationLine ~= nil, "generation commit fault line located")
  local injected = false
  debug.sethook(function(_, line)
    if not injected and line == generationLine then
      injected = true
      error("injected abort at generation commit")
    end
  end, "l")
  local ok = pcall(function() h.controller:login("generation-second-secret") end)
  debug.sethook()
  assertEqual(ok, false, "generation commit abort propagates")
  readError = false
  writeAllowed = true
  h.setNow(102)
  h.controller:update()
  assertEqual(#h.loginCalls, 1, "generation abort stale timer cannot send first password")
  h.setNow(136)
  h.controller:update()
  assertEqual(h.controller:getState().status, "connection_error", "generation abort watchdog recovers")
  h.setNow(138)
  h.controller:update()
  assertEqual(#h.loginCalls, 2, "generation abort recovers new attempt")
  assertEqual(h.loginCalls[2].password, "generation-second-secret",
    "generation abort keeps second password")
  assertEqual(replacementMarkerCount(files), 1, "generation abort persists new marker")
  assertSecretsAbsent(h.emits, {
    "generation-old-secret", "generation-first-secret", "generation-second-secret",
    "auth_token=generation-old-cookie", "raw-generation-read-error",
  }, "generation commit abort emits")
end

-- 20x. Fallback erase marked queued before its initial drain is resumed by
-- pumping the registered idle queue after interrupt.
do
  local A = "http://a.example:20128"
  local files = {}
  local writeAllowed = false
  local eraseCallbacks = {}
  local h = newHarness({
    config = config({ remember_password = true, base_url = A }),
    now = 100,
    files = files,
    dataDir = "/data/observer-idle-fallback-queue-test",
    writeFile = function(path, content)
      if not writeAllowed then return false end
      files[path] = content
      return true
    end,
    readFile = function(path)
      if files[path] == nil then return nil, "not found" end
      return files[path]
    end,
    fileExists = function(path) return files[path] ~= nil end,
    removeFile = function(path) files[path] = nil; return true end,
    loadResult = { ok = true, secret = "idle-fallback-old-secret" },
    eraseHandler = function(scope, callback)
      eraseCallbacks[#eraseCallbacks + 1] = { scope = scope, callback = callback }
      return true
    end,
  })
  h.controller:start()
  h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=idle-fallback-old-cookie" })
  local sourceHandle = assert(io.open("observer_controller.luau", "r"))
  local source = sourceHandle:read("*a")
  sourceHandle:close()
  local enqueueStart, enqueueEnd, drainLine = nil, nil, nil
  local lineNumber = 0
  for line in (source .. "\n"):gmatch("(.-)\n") do
    lineNumber = lineNumber + 1
    if line:find("local function enqueueSecretOp(", 1, true) then
      enqueueStart = lineNumber
    elseif enqueueStart ~= nil and line:find("local function invalidateQueuedStores(", 1, true) then
      enqueueEnd = lineNumber
    elseif enqueueStart ~= nil and (enqueueEnd == nil or lineNumber < enqueueEnd)
      and line:find("drainSecretQueue(scope, queue)", 1, true) then
      drainLine = lineNumber
    end
  end
  assertTrue(drainLine ~= nil, "idle fallback queue fault line located")
  local injected = false
  debug.sethook(function(_, line)
    if not injected and line == drainLine then
      injected = true
      error("injected abort after fallback erase queued before drain")
    end
  end, "l")
  local ok = pcall(function() h.controller:login("idle-fallback-new-secret") end)
  debug.sethook()
  assertEqual(ok, false, "idle fallback queue abort propagates")
  assertEqual(#eraseCallbacks, 0, "idle fallback erase not dispatched before abort")
  assertEqual(#h.loginCalls, 1, "idle fallback replacement gated")
  h.setNow(136)
  h.controller:update()
  assertEqual(h.controller:getState().status, "connection_error", "idle fallback timeout recovers")
  h.setNow(138)
  h.controller:update()
  assertEqual(#eraseCallbacks, 1, "resume pumps registered idle fallback erase queue")
  assertEqual(#h.loginCalls, 1, "pumped fallback erase keeps replacement gated")
  eraseCallbacks[1].callback({ ok = true })
  assertEqual(#h.loginCalls, 2, "pumped fallback erase completion resumes replacement")
  assertEqual(h.loginCalls[2].password, "idle-fallback-new-secret",
    "pumped fallback erase keeps replacement password")
  assertSecretsAbsent(h.emits, {
    "idle-fallback-old-secret", "idle-fallback-new-secret",
    "auth_token=idle-fallback-old-cookie",
  }, "idle fallback queue emits")
end

-- 20y. Lookup timeout cancellation survives an interrupt before execution and
-- is processed on a later tick so the secret queue is not wedged.
do
  local loadCalls = {}
  local h = newHarness({
    config = config({ remember_password = true }),
    now = 100,
    loadHandler = function(scope, callback)
      loadCalls[#loadCalls + 1] = { scope = scope, callback = callback }
      return true
    end,
  })
  h.controller:start()
  assertEqual(#loadCalls, 1, "cancel interrupt initial lookup active")
  local sourceHandle = assert(io.open("observer_controller.luau", "r"))
  local source = sourceHandle:read("*a")
  sourceHandle:close()
  local cancelLine = nil
  local lineNumber = 0
  for line in (source .. "\n"):gmatch("(.-)\n") do
    lineNumber = lineNumber + 1
    if line:find("pcall(cancel)", 1, true) then
      cancelLine = lineNumber
      break
    end
  end
  assertTrue(cancelLine ~= nil, "lookup cancellation fault line located")
  local injected = false
  debug.sethook(function(_, line)
    if not injected and line == cancelLine then
      injected = true
      error("injected abort before lookup cancellation execution")
    end
  end, "l")
  h.setNow(113)
  local ok = pcall(function() h.controller:update() end)
  debug.sethook()
  assertEqual(ok, false, "lookup cancellation interrupt propagates")
  assertEqual(#loadCalls, 1, "lookup cancellation interrupt does not dispatch yet")
  h.setNow(114)
  h.controller:update()
  h.setNow(115)
  h.controller:update()
  assertEqual(#loadCalls, 2, "lookup cancellation recovers on later tick and retry dispatches")
  assertSecretsAbsent(h.emits, { "lookup-cancel-secret" }, "lookup cancellation emits")
end

-- 20z. A late remembered-lookup callback cannot override a replacement that
-- installed its attempt state before generation commit was interrupted.
do
  local loadCalls = {}
  local h = newHarness({
    config = config({ remember_password = true }),
    now = 100,
    loadHandler = function(scope, callback)
      loadCalls[#loadCalls + 1] = { scope = scope, callback = callback }
      return true
    end,
  })
  h.controller:start()
  assertEqual(#loadCalls, 1, "late lookup ownership initial lookup active")
  local sourceHandle = assert(io.open("observer_controller.luau", "r"))
  local source = sourceHandle:read("*a")
  sourceHandle:close()
  local loginLine, resumeLine, generationLine = nil, nil, nil
  local lineNumber = 0
  for line in (source .. "\n"):gmatch("(.-)\n") do
    lineNumber = lineNumber + 1
    if line:find("function self:login(password)", 1, true) then
      loginLine = lineNumber
    elseif loginLine ~= nil and line:find("function self:resumeReplacementAttempt()", 1, true) then
      resumeLine = lineNumber
    elseif loginLine ~= nil and resumeLine == nil
      and line:find("self.generation = self.generation + 1", 1, true) then
      generationLine = lineNumber
    end
  end
  assertTrue(generationLine ~= nil, "late lookup ownership generation line located")
  local injected = false
  debug.sethook(function(_, line)
    if not injected and line == generationLine then
      injected = true
      error("injected abort at generation commit")
    end
  end, "l")
  local ok = pcall(function() h.controller:login("late-lookup-new-secret") end)
  debug.sethook()
  assertEqual(ok, false, "late lookup ownership commit abort propagates")
  loadCalls[1].callback({ ok = true, secret = "late-lookup-old-secret" })
  assertEqual(#h.loginCalls, 0, "late lookup callback cannot dispatch old password")
  h.setNow(136)
  h.controller:update()
  assertEqual(h.controller:getState().status, "connection_error", "late lookup replacement timeout recovers")
  h.setNow(138)
  h.controller:update()
  assertEqual(#h.loginCalls, 1, "late lookup rejection recovers new attempt")
  assertEqual(h.loginCalls[1].password, "late-lookup-new-secret",
    "late lookup rejection keeps new password")
  assertEqual(replacementMarkerCount(h.files), 1, "late lookup rejection persists new marker")
  assertSecretsAbsent(h.emits, { "late-lookup-old-secret", "late-lookup-new-secret" },
    "late lookup ownership emits")
end

-- 20aa. Same-server init pumping a synchronous fallback erase must notice the
-- finished continuation and not start the pending login twice.
do
  local A = "http://a.example:20128"
  local files = {}
  local writeAllowed = false
  local readError = false
  local eraseCalls = 0
  local h = newHarness({
    config = config({ remember_password = true, base_url = A }),
    now = 100,
    files = files,
    dataDir = "/data/observer-init-pump-duplicate-test",
    writeFile = function(path, content)
      if not writeAllowed then return false end
      files[path] = content
      return true
    end,
    readFile = function(path)
      if readError then error("raw-init-pump-read-error") end
      if files[path] == nil then return nil, "not found" end
      return files[path]
    end,
    fileExists = function(path) return files[path] ~= nil end,
    removeFile = function(path) files[path] = nil; return true end,
    loadResult = { ok = true, secret = "init-pump-old-secret" },
    eraseHandler = function(_, callback)
      eraseCalls = eraseCalls + 1
      callback({ ok = true })
      return true
    end,
  })
  h.controller:start()
  h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=init-pump-old-cookie" })
  readError = true
  assertTrue(h.controller:login("init-pump-new-secret"), "init pump replacement starts")
  assertEqual(#h.loginCalls, 1, "init pump replacement gated with marker retry")
  local sourceHandle = assert(io.open("observer_controller.luau", "r"))
  local source = sourceHandle:read("*a")
  sourceHandle:close()
  local enqueueStart, drainLine = nil, nil
  local lineNumber = 0
  for line in (source .. "\n"):gmatch("(.-)\n") do
    lineNumber = lineNumber + 1
    if line:find("local function enqueueSecretOp(", 1, true) then
      enqueueStart = lineNumber
    elseif enqueueStart ~= nil and line:find("local function invalidateQueuedStores(", 1, true) then
      break
    elseif enqueueStart ~= nil and line:find("drainSecretQueue(scope, queue)", 1, true) then
      drainLine = lineNumber
    end
  end
  assertTrue(drainLine ~= nil, "init pump enqueue drain fault line located")
  readError = false
  writeAllowed = false
  local injected = false
  debug.sethook(function(_, line)
    if not injected and line == drainLine then
      injected = true
      error("injected abort before fallback erase drain")
    end
  end, "l")
  h.setNow(102)
  local ok = pcall(function() h.controller:update() end)
  debug.sethook()
  assertEqual(ok, false, "init pump enqueue abort propagates")
  assertEqual(eraseCalls, 0, "init pump fallback erase remains idle after abort")
  h.settings.refresh_seconds = 30
  h.controller:onConfigChanged()
  assertEqual(eraseCalls, 1, "same-server init pumps idle fallback erase")
  assertEqual(#h.loginCalls, 2, "synchronous erase callback starts pending login only once")
  assertEqual(h.loginCalls[2].password, "init-pump-new-secret", "pumped continuation keeps password")
  assertSecretsAbsent(h.emits, {
    "init-pump-old-secret", "init-pump-new-secret", "auth_token=init-pump-old-cookie",
    "raw-init-pump-read-error",
  }, "init pump duplicate emits")
end

-- 20ab. Draining must not lose a popped erase item if interrupted before the
-- active flag is recorded; recovery pumps the still-reachable item.
do
  local A = "http://a.example:20128"
  local files = {}
  local eraseCallbacks = {}
  local h = newHarness({
    config = config({ remember_password = true, base_url = A }),
    now = 100,
    files = files,
    dataDir = "/data/observer-drain-pop-abort-test",
    writeFile = function() return false end,
    readFile = function(path)
      if files[path] == nil then return nil, "not found" end
      return files[path]
    end,
    fileExists = function(path) return files[path] ~= nil end,
    removeFile = function(path) files[path] = nil; return true end,
    loadResult = { ok = true, secret = "drain-pop-old-secret" },
    eraseHandler = function(scope, callback)
      eraseCallbacks[#eraseCallbacks + 1] = { scope = scope, callback = callback }
      return true
    end,
  })
  h.controller:start()
  h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=drain-pop-old-cookie" })
  local sourceHandle = assert(io.open("observer_controller.luau", "r"))
  local source = sourceHandle:read("*a")
  sourceHandle:close()
  local drainStart, activeLine = nil, nil
  local lineNumber = 0
  for line in (source .. "\n"):gmatch("(.-)\n") do
    lineNumber = lineNumber + 1
    if line:find("local function drainSecretQueue(", 1, true) then
      drainStart = lineNumber
    elseif drainStart ~= nil and line:find("local function clearUnqueuedFallbackErase(", 1, true) then
      break
    elseif drainStart ~= nil and line:find("queue.active = true", 1, true) then
      activeLine = lineNumber
    end
  end
  assertTrue(activeLine ~= nil, "drain active fault line located")
  local injected = false
  debug.sethook(function(_, line)
    if not injected and line == activeLine then
      injected = true
      error("injected abort before queue active recorded")
    end
  end, "l")
  local ok = pcall(function() h.controller:login("drain-pop-new-secret") end)
  debug.sethook()
  assertEqual(ok, false, "drain active abort propagates")
  assertEqual(#eraseCallbacks, 0, "popped erase was not dispatched before abort")
  h.setNow(136)
  h.controller:update()
  assertEqual(h.controller:getState().status, "connection_error", "drain active timeout recovers")
  h.setNow(138)
  h.controller:update()
  assertEqual(#eraseCallbacks, 1, "recovery drains recoverable idle erase item")
  assertEqual(#h.loginCalls, 1, "recovered erase keeps replacement gated")
  eraseCallbacks[1].callback({ ok = true })
  assertEqual(#h.loginCalls, 2, "recovered erase completion resumes replacement")
  assertEqual(h.loginCalls[2].password, "drain-pop-new-secret", "drain recovery keeps new password")
  assertSecretsAbsent(h.emits, { "drain-pop-old-secret", "drain-pop-new-secret" }, "drain active emits")
end

-- 20ac. A timeout cancellation interrupted inside completion stays persisted
-- and can finalize on a later tick without wedging the secret queue.
do
  local loadCalls = {}
  local h = newHarness({
    config = config({ remember_password = true }),
    now = 100,
    loadHandler = function(scope, callback)
      loadCalls[#loadCalls + 1] = { scope = scope, callback = callback }
      return true
    end,
  })
  h.controller:start()
  assertEqual(#loadCalls, 1, "cancel-finalize initial lookup active")
  local sourceHandle = assert(io.open("observer_controller.luau", "r"))
  local source = sourceHandle:read("*a")
  sourceHandle:close()
  local drainStart, releaseLine = nil, nil
  local lineNumber = 0
  for line in (source .. "\n"):gmatch("(.-)\n") do
    lineNumber = lineNumber + 1
    if line:find("local function drainSecretQueue(", 1, true) then
      drainStart = lineNumber
    elseif drainStart ~= nil and line:find("local function clearUnqueuedFallbackErase(", 1, true) then
      break
    elseif drainStart ~= nil and line:find("queue.active = false", 1, true) then
      releaseLine = lineNumber
    end
  end
  assertTrue(releaseLine ~= nil, "cancel finalize fault line located")
  local injected = false
  debug.sethook(function(_, line)
    if not injected and line == releaseLine then
      injected = true
      error("injected abort before queue release")
    end
  end, "l")
  h.setNow(113)
  local ok = pcall(function() h.controller:update() end)
  debug.sethook()
  assertEqual(ok, false, "interrupted cancel completion propagates")
  h.setNow(114)
  h.controller:update()
  h.setNow(115)
  h.controller:update()
  assertEqual(#loadCalls, 2, "persisted cancellation finalizes and lookup retries")
  assertSecretsAbsent(h.emits, { "cancel-finalize-secret" }, "cancel finalize emits")
end

-- 20ad. Interruption after finishAuthOp but before scheduleRetry still arms a
-- lookup timeout retry because retry is prepared before finishing auth ops.
do
  local loadCalls = {}
  local h = newHarness({
    config = config({ remember_password = true }),
    now = 100,
    loadHandler = function(scope, callback)
      loadCalls[#loadCalls + 1] = { scope = scope, callback = callback }
      return true
    end,
  })
  h.controller:start()
  assertEqual(#loadCalls, 1, "finish retry initial lookup active")
  local sourceHandle = assert(io.open("observer_controller.luau", "r"))
  local source = sourceHandle:read("*a")
  sourceHandle:close()
  local timeoutLine = nil
  local lineNumber = 0
  for line in (source .. "\n"):gmatch("(.-)\n") do
    lineNumber = lineNumber + 1
    if line:find("local timedOutLookup = currentSecretTimedOut", 1, true) then
      timeoutLine = lineNumber
      break
    end
  end
  assertTrue(timeoutLine ~= nil, "finish retry fault line located")
  local injected = false
  debug.sethook(function(_, line)
    if not injected and line == timeoutLine then
      injected = true
      error("injected abort after finish before retry arm")
    end
  end, "l")
  h.setNow(113)
  local ok = pcall(function() h.controller:update() end)
  debug.sethook()
  assertEqual(ok, false, "finish retry interruption propagates")
  h.setNow(114)
  h.controller:update()
  h.setNow(115)
  h.controller:update()
  assertEqual(#loadCalls, 1, "timeout retry waits armed backoff after interruption")
  h.setNow(116)
  h.controller:update()
  assertEqual(#loadCalls, 2, "timeout retry remains armed after finish interruption")
  assertSecretsAbsent(h.emits, { "finish-retry-secret" }, "finish retry emits")
end

-- 20ae. Interrupting at the clearSaveAttempt call in login must not happen
-- before new password ownership and watchdog are committed, so a late old
-- lookup cannot override the replacement.
do
  local loadCalls = {}
  local h = newHarness({
    config = config({ remember_password = true }),
    now = 100,
    loadHandler = function(scope, callback)
      loadCalls[#loadCalls + 1] = { scope = scope, callback = callback }
      return true
    end,
  })
  h.controller:start()
  assertEqual(#loadCalls, 1, "login call commit initial lookup active")
  local sourceHandle = assert(io.open("observer_controller.luau", "r"))
  local source = sourceHandle:read("*a")
  sourceHandle:close()
  local loginStart, resumeStart, clearSaveLine = nil, nil, nil
  local lineNumber = 0
  for line in (source .. "\n"):gmatch("(.-)\n") do
    lineNumber = lineNumber + 1
    if line:find("function self:login(password)", 1, true) then
      loginStart = lineNumber
    elseif loginStart ~= nil and line:find("function self:resumeReplacementAttempt()", 1, true) then
      resumeStart = lineNumber
    elseif loginStart ~= nil and (resumeStart == nil or lineNumber < resumeStart)
      and clearSaveLine == nil and line:find("clearSaveAttempt(", 1, true) then
      clearSaveLine = lineNumber
    end
  end
  assertTrue(clearSaveLine ~= nil, "login clearSaveAttempt call line located")
  local injected = false
  debug.sethook(function(event)
    if not injected and event == "call" then
      for level = 2, 4 do
        local info = debug.getinfo(level, "Sl")
        if info ~= nil and info.currentline == clearSaveLine
          and tostring(info.source or ""):find("observer_controller.luau", 1, true) then
          injected = true
          error("injected abort at clearSaveAttempt call")
        end
      end
    end
  end, "c")
  local ok = pcall(function() h.controller:login("login-call-new-secret") end)
  debug.sethook()
  assertEqual(ok, false, "clearSaveAttempt call abort propagates")
  assertTrue(injected, "clearSaveAttempt call checkpoint injected")
  loadCalls[1].callback({ ok = true, secret = "login-call-old-secret" })
  assertEqual(#h.loginCalls, 0, "late lookup cannot dispatch old password after call abort")
  h.setNow(136)
  h.controller:update()
  assertEqual(h.controller:getState().status, "connection_error", "call commit watchdog recovers timeout")
  h.setNow(138)
  h.controller:update()
  assertEqual(#h.loginCalls, 1, "call commit watchdog retries replacement")
  assertEqual(h.loginCalls[1].password, "login-call-new-secret",
    "call commit recovery keeps new password")
  assertEqual(replacementMarkerCount(h.files), 1, "call commit recovery persists marker")
  assertSecretsAbsent(h.emits, { "login-call-old-secret", "login-call-new-secret" },
    "login call commit emits")
end

-- 20af. An async erase completion interrupted at the completion call checkpoint
-- persists its result and resumes on a later tick without re-dispatching the
-- erase or repeating the callback.
do
  local A = "http://a.example:20128"
  local files = {}
  local eraseCallbacks = {}
  local h = newHarness({
    config = config({ remember_password = true, base_url = A }),
    now = 100,
    files = files,
    dataDir = "/data/observer-erase-completion-resume-test",
    writeFile = function() return false end,
    readFile = function(path)
      if files[path] == nil then return nil, "not found" end
      return files[path]
    end,
    fileExists = function(path) return files[path] ~= nil end,
    removeFile = function(path) files[path] = nil; return true end,
    loadResult = { ok = true, secret = "erase-completion-old-secret" },
    eraseHandler = function(scope, callback)
      eraseCallbacks[#eraseCallbacks + 1] = { scope = scope, callback = callback }
      return true
    end,
  })
  h.controller:start()
  h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=erase-completion-old-cookie" })
  assertTrue(h.controller:login("erase-completion-new-secret"),
    "erase completion replacement starts")
  assertEqual(#eraseCallbacks, 1, "erase completion fallback erase dispatched")
  local sourceHandle = assert(io.open("observer_controller.luau", "r"))
  local source = sourceHandle:read("*a")
  sourceHandle:close()
  local resumeCompletionLine = nil
  local lineNumber = 0
  for line in (source .. "\n"):gmatch("(.-)\n") do
    lineNumber = lineNumber + 1
    if line:find("resumeQueueCompletion = function(scope, queue)", 1, true) then
      resumeCompletionLine = lineNumber
      break
    end
  end
  assertTrue(resumeCompletionLine ~= nil, "resumeQueueCompletion function line located")
  local injected = false
  debug.sethook(function(event)
    if not injected and event == "call" then
      local info = debug.getinfo(2, "Sl")
      if info ~= nil and info.linedefined == resumeCompletionLine
        and tostring(info.source or ""):find("observer_controller.luau", 1, true) then
        injected = true
        error("injected budget interrupt at erase completion resume call")
      end
    end
  end, "c")
  local ok = pcall(function() eraseCallbacks[1].callback({ ok = true }) end)
  debug.sethook()
  assertEqual(ok, false, "erase completion interrupt propagates")
  assertTrue(injected, "erase completion resume fault injected")
  assertEqual(#h.loginCalls, 1, "interrupted erase completion waits for recovery")
  h.controller:update()
  assertEqual(#eraseCallbacks, 1, "recovery does not re-dispatch erase")
  assertEqual(#h.loginCalls, 2, "recovery resumes persisted erase completion")
  assertEqual(h.loginCalls[2].password, "erase-completion-new-secret",
    "erase completion recovery keeps replacement password")
  h.controller:update()
  assertEqual(#eraseCallbacks, 1, "settled erase completion remains idempotent")
  assertEqual(#h.loginCalls, 2, "settled erase completion resumes once")
  assertSecretsAbsent(h.emits, {
    "erase-completion-old-secret", "erase-completion-new-secret",
    "auth_token=erase-completion-old-cookie",
  }, "erase completion recovery emits")
end

-- 20ag. Interrupting an async erase completion at release must keep its
-- callback consumed: recovery releases the queue without repeating the erase
-- or resuming the replacement twice.
do
  local A = "http://a.example:20128"
  local files = {}
  local eraseCallbacks = {}
  local h = newHarness({
    config = config({ remember_password = true, base_url = A }),
    now = 100,
    files = files,
    dataDir = "/data/observer-erase-release-resume-test",
    writeFile = function() return false end,
    readFile = function(path)
      if files[path] == nil then return nil, "not found" end
      return files[path]
    end,
    fileExists = function(path) return files[path] ~= nil end,
    removeFile = function(path) files[path] = nil; return true end,
    loadResult = { ok = true, secret = "erase-release-old-secret" },
    eraseHandler = function(scope, callback)
      eraseCallbacks[#eraseCallbacks + 1] = { scope = scope, callback = callback }
      return true
    end,
  })
  h.controller:start()
  h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=erase-release-old-cookie" })
  assertTrue(h.controller:login("erase-release-new-secret"), "erase release replacement starts")
  assertEqual(#eraseCallbacks, 1, "erase release fallback erase dispatched")
  local sourceHandle = assert(io.open("observer_controller.luau", "r"))
  local source = sourceHandle:read("*a")
  sourceHandle:close()
  local drainStart, releaseLine = nil, nil
  local lineNumber = 0
  for line in (source .. "\n"):gmatch("(.-)\n") do
    lineNumber = lineNumber + 1
    if line:find("local function drainSecretQueue(", 1, true) then
      drainStart = lineNumber
    elseif drainStart ~= nil and line:find("local function clearUnqueuedFallbackErase(", 1, true) then
      break
    elseif drainStart ~= nil and releaseLine == nil and line:find("queue.active = false", 1, true) then
      releaseLine = lineNumber
    end
  end
  assertTrue(releaseLine ~= nil, "erase completion release line located")
  local injected = false
  debug.sethook(function(_, line)
    if not injected and line == releaseLine then
      injected = true
      error("injected abort before erase completion release")
    end
  end, "l")
  local ok = pcall(function() eraseCallbacks[1].callback({ ok = true }) end)
  debug.sethook()
  assertEqual(ok, false, "erase completion release interrupt propagates")
  assertTrue(injected, "erase completion release fault injected")
  assertEqual(#h.loginCalls, 2, "erase completion callback consumed before release")
  h.controller:update()
  h.controller:update()
  assertEqual(#eraseCallbacks, 1, "release recovery does not repeat erase")
  assertEqual(#h.loginCalls, 2, "release recovery does not resume replacement twice")
  assertEqual(h.loginCalls[2].password, "erase-release-new-secret",
    "release recovery keeps replacement password")
  assertSecretsAbsent(h.emits, {
    "erase-release-old-secret", "erase-release-new-secret",
    "auth_token=erase-release-old-cookie",
  }, "erase release recovery emits")
end

-- 20ah. A budget interrupt at the CALL checkpoint into resumePendingReplacement
-- during fallback erase completion is caught by the completion pcall; the
-- persisted login handoff must still dispatch the replacement once on retry.
do
  local A = "http://a.example:20128"
  local files = {}
  local eraseCallbacks = {}
  local h = newHarness({
    config = config({ remember_password = true, base_url = A }),
    now = 100,
    files = files,
    dataDir = "/data/observer-handoff-call-resume-test",
    writeFile = function() return false end,
    readFile = function(path)
      if files[path] == nil then return nil, "not found" end
      return files[path]
    end,
    fileExists = function(path) return files[path] ~= nil end,
    removeFile = function(path) files[path] = nil; return true end,
    loadResult = { ok = true, secret = "handoff-call-old-secret" },
    eraseHandler = function(scope, callback)
      eraseCallbacks[#eraseCallbacks + 1] = { scope = scope, callback = callback }
      return true
    end,
  })
  h.controller:start()
  h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=handoff-call-old-cookie" })
  assertTrue(h.controller:login("handoff-call-new-secret"), "handoff call replacement starts")
  assertEqual(#eraseCallbacks, 1, "handoff call fallback erase dispatched")
  local sourceHandle = assert(io.open("observer_controller.luau", "r"))
  local source = sourceHandle:read("*a")
  sourceHandle:close()
  local resumeLine = nil
  local lineNumber = 0
  for line in (source .. "\n"):gmatch("(.-)\n") do
    lineNumber = lineNumber + 1
    if line:find("function self:resumePendingReplacement(", 1, true) then
      resumeLine = lineNumber
      break
    end
  end
  assertTrue(resumeLine ~= nil, "handoff call resume function line located")
  local injected = false
  debug.sethook(function(event)
    if not injected and event == "call" then
      local info = debug.getinfo(2, "Sl")
      if info ~= nil and info.linedefined == resumeLine
        and tostring(info.source or ""):find("observer_controller.luau", 1, true) then
        injected = true
        error("injected budget interrupt at resumePendingReplacement call")
      end
    end
  end, "c")
  local ok = pcall(function() eraseCallbacks[1].callback({ ok = true }) end)
  debug.sethook()
  assertEqual(ok, false, "handoff call interrupt propagates")
  assertTrue(injected, "handoff call checkpoint injected")
  assertEqual(#h.loginCalls, 1, "interrupted handoff waits for recovery")
  h.controller:update()
  assertEqual(#eraseCallbacks, 1, "handoff recovery does not repeat erase")
  assertEqual(#h.loginCalls, 2, "persisted handoff dispatches replacement on retry")
  assertEqual(h.loginCalls[2].password, "handoff-call-new-secret",
    "handoff retry keeps replacement password")
  h.controller:update()
  assertEqual(#h.loginCalls, 2, "handoff retry does not duplicate login dispatch")
  assertSecretsAbsent(h.emits, {
    "handoff-call-old-secret", "handoff-call-new-secret",
    "auth_token=handoff-call-old-cookie",
  }, "handoff call emits")
end

-- 20ai. A budget interrupt at the RETURN checkpoint from clearFailedErase
-- inside the fallback erase completion callback must leave the login handoff
-- recoverable rather than permanently waiting.
do
  local A = "http://a.example:20128"
  local files = {}
  local eraseCallbacks = {}
  local h = newHarness({
    config = config({ remember_password = true, base_url = A }),
    now = 100,
    files = files,
    dataDir = "/data/observer-handoff-return-cleanup-test",
    writeFile = function() return false end,
    readFile = function(path)
      if files[path] == nil then return nil, "not found" end
      return files[path]
    end,
    fileExists = function(path) return files[path] ~= nil end,
    removeFile = function(path) files[path] = nil; return true end,
    loadResult = { ok = true, secret = "handoff-return-old-secret" },
    eraseHandler = function(scope, callback)
      eraseCallbacks[#eraseCallbacks + 1] = { scope = scope, callback = callback }
      return true
    end,
  })
  h.controller:start()
  h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=handoff-return-old-cookie" })
  assertTrue(h.controller:login("handoff-return-new-secret"), "handoff return replacement starts")
  assertEqual(#eraseCallbacks, 1, "handoff return fallback erase dispatched")
  local sourceHandle = assert(io.open("observer_controller.luau", "r"))
  local source = sourceHandle:read("*a")
  sourceHandle:close()
  local clearLine = nil
  local lineNumber = 0
  for line in (source .. "\n"):gmatch("(.-)\n") do
    lineNumber = lineNumber + 1
    if line:find("function self:clearFailedErase(", 1, true) then
      clearLine = lineNumber
      break
    end
  end
  assertTrue(clearLine ~= nil, "handoff return clearFailedErase function line located")
  local injected = false
  debug.sethook(function(event)
    if not injected and event == "return" then
      local info = debug.getinfo(2, "Sl")
      if info ~= nil and info.linedefined == clearLine
        and tostring(info.source or ""):find("observer_controller.luau", 1, true) then
        injected = true
        error("injected budget interrupt at clearFailedErase return")
      end
    end
  end, "r")
  local ok = pcall(function() eraseCallbacks[1].callback({ ok = true }) end)
  debug.sethook()
  assertEqual(ok, false, "handoff return interrupt propagates")
  assertTrue(injected, "handoff return checkpoint injected")
  assertEqual(#h.loginCalls, 1, "handoff return leaves replacement waiting")
  h.controller:update()
  assertEqual(#eraseCallbacks, 1, "handoff return recovery does not repeat erase")
  assertEqual(#h.loginCalls, 2, "persisted handoff recovers after cleanup return interrupt")
  assertEqual(h.loginCalls[2].password, "handoff-return-new-secret",
    "handoff return recovery keeps replacement password")
  h.controller:update()
  assertEqual(#h.loginCalls, 2, "handoff return recovery dispatches once")
  assertSecretsAbsent(h.emits, {
    "handoff-return-old-secret", "handoff-return-new-secret",
    "auth_token=handoff-return-old-cookie",
  }, "handoff return emits")
end

-- 20aj. A budget interrupt at the RETURN checkpoint from decPendingErase on
-- erase completion accounting must not double-decrement the pending erase
-- count on retry; accounting and its phase flag settle in one no-call block.
do
  local A = "http://a.example:20128"
  local files = {}
  local eraseCallbacks = {}
  local h = newHarness({
    config = config({ remember_password = true, base_url = A }),
    now = 100,
    files = files,
    dataDir = "/data/observer-erase-accounting-return-test",
    writeFile = function() return false end,
    readFile = function(path)
      if files[path] == nil then return nil, "not found" end
      return files[path]
    end,
    fileExists = function(path) return files[path] ~= nil end,
    removeFile = function(path) files[path] = nil; return true end,
    loadResult = { ok = true, secret = "erase-accounting-old-secret" },
    eraseHandler = function(scope, callback)
      eraseCallbacks[#eraseCallbacks + 1] = { scope = scope, callback = callback }
      return true
    end,
  })
  h.controller:start()
  h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=erase-accounting-old-cookie" })
  assertTrue(h.controller:login("erase-accounting-new-secret"), "erase accounting replacement starts")
  assertEqual(#eraseCallbacks, 1, "erase accounting fallback erase dispatched")
  assertTrue(h.controller:logout(), "erase accounting queues second erase")
  assertEqual(#eraseCallbacks, 1, "second erase queues behind active erase")
  local pendingEraseCounts = findUpvalue(h.controller.initialize, "pendingEraseCounts")
  assertTrue(type(pendingEraseCounts) == "table", "pending erase count upvalue located")
  assertEqual(pendingEraseCounts[A], 2, "two pending erases counted")
  local sourceHandle = assert(io.open("observer_controller.luau", "r"))
  local source = sourceHandle:read("*a")
  sourceHandle:close()
  local decLine = nil
  local lineNumber = 0
  for line in (source .. "\n"):gmatch("(.-)\n") do
    lineNumber = lineNumber + 1
    if line:find("local function decPendingErase(", 1, true) then
      decLine = lineNumber
      break
    end
  end
  assertTrue(decLine ~= nil, "decPendingErase function line located")
  local injected = false
  debug.sethook(function(event)
    if not injected and event == "return" then
      local info = debug.getinfo(2, "Sl")
      if info ~= nil and info.linedefined == decLine
        and tostring(info.source or ""):find("observer_controller.luau", 1, true) then
        injected = true
        error("injected budget interrupt at decPendingErase return")
      end
    end
  end, "r")
  local ok = pcall(function() eraseCallbacks[1].callback({ ok = true }) end)
  debug.sethook()
  if not ok then h.controller:update() end
  h.controller:update()
  assertEqual(pendingEraseCounts[A], 1,
    "pending erase accounting decrements exactly once across retry")
  assertEqual(#eraseCallbacks, 2, "queued erase dispatches after accounted completion")
  assertSecretsAbsent(h.emits, {
    "erase-accounting-old-secret", "erase-accounting-new-secret",
    "auth_token=erase-accounting-old-cookie",
  }, "erase accounting emits")
end

-- 20ak. A budget interrupt at the RETURN checkpoint from startLogin after the
-- handoff dispatched login must retire the persisted handoff on retry without
-- dispatching a duplicate login request.
do
  local A = "http://a.example:20128"
  local files = {}
  local eraseCallbacks = {}
  local h = newHarness({
    config = config({ remember_password = true, base_url = A }),
    now = 100,
    files = files,
    dataDir = "/data/observer-handoff-dispatch-once-test",
    writeFile = function() return false end,
    readFile = function(path)
      if files[path] == nil then return nil, "not found" end
      return files[path]
    end,
    fileExists = function(path) return files[path] ~= nil end,
    removeFile = function(path) files[path] = nil; return true end,
    loadResult = { ok = true, secret = "handoff-once-old-secret" },
    eraseHandler = function(scope, callback)
      eraseCallbacks[#eraseCallbacks + 1] = { scope = scope, callback = callback }
      return true
    end,
  })
  h.controller:start()
  h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=handoff-once-old-cookie" })
  assertTrue(h.controller:login("handoff-once-new-secret"), "handoff once replacement starts")
  assertEqual(#eraseCallbacks, 1, "handoff once fallback erase dispatched")
  local sourceHandle = assert(io.open("observer_controller.luau", "r"))
  local source = sourceHandle:read("*a")
  sourceHandle:close()
  local startLoginLine = nil
  local lineNumber = 0
  for line in (source .. "\n"):gmatch("(.-)\n") do
    lineNumber = lineNumber + 1
    if line:find("function self:startLogin(", 1, true) then
      startLoginLine = lineNumber
      break
    end
  end
  assertTrue(startLoginLine ~= nil, "handoff once startLogin function line located")
  local injected = false
  debug.sethook(function(event)
    if not injected and event == "return" then
      local info = debug.getinfo(2, "Sl")
      if info ~= nil and info.linedefined == startLoginLine
        and tostring(info.source or ""):find("observer_controller.luau", 1, true) then
        injected = true
        error("injected budget interrupt at startLogin return")
      end
    end
  end, "r")
  local ok = pcall(function() eraseCallbacks[1].callback({ ok = true }) end)
  debug.sethook()
  assertEqual(ok, false, "handoff startLogin return interrupt propagates")
  assertTrue(injected, "handoff startLogin return checkpoint injected")
  assertEqual(#h.loginCalls, 2, "handoff dispatches login before return interrupt")
  assertEqual(h.loginCalls[2].password, "handoff-once-new-secret",
    "handoff dispatch keeps replacement password")
  h.controller:update()
  h.controller:update()
  assertEqual(#eraseCallbacks, 1, "handoff dispatch recovery does not repeat erase")
  assertEqual(#h.loginCalls, 2, "handoff dispatch recovery does not duplicate login")
  assertSecretsAbsent(h.emits, {
    "handoff-once-old-secret", "handoff-once-new-secret",
    "auth_token=handoff-once-old-cookie",
  }, "handoff dispatch once emits")
end

-- 21. Rotation with failed or pending storage keeps the session usable and the warning accurate.
do
  local rotated = "rotated-secret-with-broken-keyring"
  local storeCallbacks = {}
  local failed = newHarness({
    config = config({ remember_password = true }),
    loadResult = { ok = true, secret = nil },
    storeHandler = function(scope, secret, callback)
      storeCallbacks[#storeCallbacks + 1] = { scope = scope, secret = secret, callback = callback }
    end,
  })
  failed.controller:start()
  failed.controller:login(rotated)
  failed.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=rotated-cookie" })
  assertEqual(failed.controller:getState().storage_status, "pending", "replacement save pending")
  storeCallbacks[1].callback({ ok = false, error = "keyring locked" })
  local failedState = failed.controller:getState()
  assertEqual(failedState.status, "connected", "storage failure keeps session connected")
  assertEqual(failedState.storage_status, "failed", "storage failure visible")
  assertEqual(failedState.remembered, false, "failed save not claimed as remembered")
  assertTrue(failedState.storage_warning ~= nil and failedState.storage_warning ~= "", "storage warning shown")
  failed.controller:handleSessionRejected("Session expired")
  assertEqual(#failed.loginCalls, 2, "session renewal still uses in-run password")
  assertEqual(failed.loginCalls[2].password, rotated, "renewal uses rotated password")
  failed.loginCalls[2].callback({ outcome = "success", cookie = "auth_token=renewed-cookie" })
  local renewed = failed.controller:getState()
  assertEqual(renewed.status, "connected", "renewal succeeds despite failed storage")
  assertEqual(renewed.storage_status, "failed", "failed storage stays visible after renewal")
  assertEqual(renewed.remembered, false, "renewal does not claim unsaved password is remembered")
  assertEqual(#storeCallbacks, 1, "failed storage is not hammered again by renewal")
  assertSecretsAbsent(failed.emits, { rotated, "rotated-cookie", "renewed-cookie", "keyring locked" }, "rotation storage state")

  local pendingCallbacks = {}
  local pending = newHarness({
    config = config({ remember_password = true }),
    loadResult = { ok = true, secret = nil },
    storeHandler = function(scope, secret, callback)
      pendingCallbacks[#pendingCallbacks + 1] = { scope = scope, secret = secret, callback = callback }
    end,
  })
  pending.controller:start()
  pending.controller:login(rotated)
  pending.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=pending-cookie" })
  pending.controller:handleSessionRejected("Session expired")
  pending.loginCalls[2].callback({ outcome = "success", cookie = "auth_token=renewed-pending-cookie" })
  pendingCallbacks[1].callback({ ok = true })
  local settled = pending.controller:getState()
  assertEqual(settled.status, "connected", "pending renewal remains connected")
  assertEqual(settled.storage_status, "saved", "pending save result still applies after renewal")
  assertEqual(settled.remembered, true, "remembered set when pending save settles")
  assertEqual(settled.storage_warning, nil, "no warning after successful save")
end

-- 21b. Logout's asynchronous secret erase completes before a replacement credential is stored.
do
  local eraseCallbacks = {}
  local storeCallbacks = {}
  local h = newHarness({
    config = config({ remember_password = true }),
    loadResult = { ok = true, secret = "race-old-stored-password" },
    eraseHandler = function(scope, callback)
      eraseCallbacks[#eraseCallbacks + 1] = { scope = scope, callback = callback }
      return true
    end,
    storeHandler = function(scope, secret, callback)
      storeCallbacks[#storeCallbacks + 1] = { scope = scope, secret = secret, callback = callback }
      return true
    end,
  })
  h.controller:start()
  h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=race-old-cookie" })
  assertEqual(h.controller:getState().status, "connected", "race setup connected")

  h.controller:logout()
  assertEqual(h.controller:getState().status, "authentication_required", "logout starts sign out")
  assertEqual(#eraseCallbacks, 1, "logout launches async erase")
  assertEqual(eraseCallbacks[1].scope, "http://localhost:20128", "logout erase uses server scope")

  assertEqual(h.controller:login("race-new-password"), true, "replacement login starts while erase pending")
  h.loginCalls[2].callback({ outcome = "success", cookie = "auth_token=race-new-cookie" })
  local waiting = h.controller:getState()
  assertEqual(waiting.status, "connected", "replacement session connects")
  assertEqual(waiting.storage_status, "pending", "replacement credential waits to save")
  assertEqual(#storeCallbacks, 0, "replacement store does not race the pending logout erase")

  eraseCallbacks[1].callback({ ok = true })
  assertEqual(#storeCallbacks, 1, "replacement store starts after logout erase completes")
  assertEqual(storeCallbacks[1].scope, "http://localhost:20128", "replacement store uses server scope")
  assertEqual(storeCallbacks[1].secret, "race-new-password", "replacement store receives new password")
  storeCallbacks[1].callback({ ok = true })
  local settled = h.controller:getState()
  assertEqual(settled.status, "connected", "settled replacement remains connected")
  assertEqual(settled.storage_status, "saved", "settled replacement saved")
  assertEqual(settled.remembered, true, "settled replacement remembered")
  assertEqual(settled.storage_warning, nil, "settled replacement has no warning")
  assertSecretsAbsent(h.emits, { "race-old-stored-password", "race-new-password", "race-old-cookie", "race-new-cookie" }, "race replacement emits")
end

-- 21c. Logout erase waits for a pending credential save, so the credential cannot land after sign out.
do
  local storeCallbacks = {}
  local eraseCallbacks = {}
  local h = newHarness({
    config = config({ remember_password = true }),
    loadResult = { ok = true, secret = nil },
    storeHandler = function(scope, secret, callback)
      storeCallbacks[#storeCallbacks + 1] = { scope = scope, secret = secret, callback = callback }
      return true
    end,
    eraseHandler = function(scope, callback)
      eraseCallbacks[#eraseCallbacks + 1] = { scope = scope, callback = callback }
      return true
    end,
  })
  h.controller:start()
  h.controller:login("pending-before-logout-secret")
  h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=pending-before-logout-cookie" })
  assertEqual(#storeCallbacks, 1, "initial credential save pending")
  assertEqual(h.controller:getState().storage_status, "pending", "initial save pending in state")

  h.controller:logout()
  assertEqual(h.controller:getState().status, "authentication_required", "logout signs out while save pending")
  assertEqual(#eraseCallbacks, 0, "logout erase waits for pending save")
  storeCallbacks[1].callback({ ok = true })
  assertEqual(#eraseCallbacks, 1, "logout erase starts after pending save completes")
  assertEqual(eraseCallbacks[1].scope, "http://localhost:20128", "logout erase keeps server scope")
  eraseCallbacks[1].callback({ ok = true })
  local final = h.controller:getState()
  assertEqual(final.status, "authentication_required", "logout remains signed out")
  assertEqual(final.storage_status, "not_requested", "stale save result cannot mark signed-out state saved")
  assertEqual(final.remembered, false, "logout remains not remembered")
  assertEqual(final.storage_warning, nil, "successful ordered erase has no warning")
  assertSecretsAbsent(h.emits, { "pending-before-logout-secret", "auth_token=pending-before-logout-cookie" }, "ordered save then logout emits")
end

-- 21d. A rejected replacement's async erase completes before a corrected credential is stored.
do
  local eraseCallbacks = {}
  local storeCallbacks = {}
  local h = newHarness({
    config = config({ remember_password = true }),
    loadResult = { ok = true, secret = "rejected-old-stored-secret" },
    eraseHandler = function(scope, callback)
      eraseCallbacks[#eraseCallbacks + 1] = { scope = scope, callback = callback }
      return true
    end,
    storeHandler = function(scope, secret, callback)
      storeCallbacks[#storeCallbacks + 1] = { scope = scope, secret = secret, callback = callback }
      return true
    end,
  })
  h.controller:start()
  h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=rejected-old-cookie" })
  assertEqual(h.controller:login("rejected-wrong-secret"), true, "rejected replacement starts")
  h.loginCalls[2].callback({ outcome = "rejected", reason = "Password rejected" })
  assertEqual(#eraseCallbacks, 1, "rejected replacement starts async erase of old credential")
  assertEqual(h.controller:getState().status, "authentication_required", "rejected replacement asks for correction")

  assertEqual(h.controller:login("corrected-replacement-secret"), true, "corrected replacement starts")
  h.loginCalls[3].callback({ outcome = "success", cookie = "auth_token=corrected-cookie" })
  assertEqual(h.controller:getState().status, "connected", "corrected replacement connects")
  assertEqual(#storeCallbacks, 0, "corrected save waits for rejected erase")
  eraseCallbacks[1].callback({ ok = true })
  assertEqual(#storeCallbacks, 1, "corrected save starts after rejected erase completes")
  assertEqual(storeCallbacks[1].secret, "corrected-replacement-secret", "corrected save uses corrected password")
  storeCallbacks[1].callback({ ok = true })
  assertEqual(h.controller:getState().storage_status, "saved", "corrected save settles")
  assertSecretsAbsent(h.emits, { "rejected-old-stored-secret", "rejected-wrong-secret", "corrected-replacement-secret", "rejected-old-cookie", "corrected-cookie" }, "rejected then corrected emits")
end

-- 21e. A failed logout erase still releases the queue so a later replacement save runs and settles cleanly.
do
  local storeCallbacks = {}
  local h = newHarness({
    config = config({ remember_password = true }),
    loadResult = { ok = true, secret = "failed-erase-old-secret" },
    eraseResult = { ok = false, error = "keyring locked" },
    storeHandler = function(scope, secret, callback)
      storeCallbacks[#storeCallbacks + 1] = { scope = scope, secret = secret, callback = callback }
      return true
    end,
  })
  h.controller:start()
  h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=failed-erase-old-cookie" })
  h.controller:logout()
  assertEqual(h.controller:getState().storage_status, "failed", "logout erase failure is visible")
  assertEqual(#storeCallbacks, 0, "no replacement save before logout")
  h.controller:login("failed-erase-new-secret")
  h.loginCalls[2].callback({ outcome = "success", cookie = "auth_token=failed-erase-new-cookie" })
  assertEqual(#storeCallbacks, 1, "replacement save runs after failed logout erase")
  assertEqual(storeCallbacks[1].secret, "failed-erase-new-secret", "replacement save uses new password")
  storeCallbacks[1].callback({ ok = true })
  local settled = h.controller:getState()
  assertEqual(settled.status, "connected", "replacement remains connected after previous erase failure")
  assertEqual(settled.storage_status, "saved", "replacement save settles")
  assertEqual(settled.storage_warning, nil, "previous erase failure warning is cleared by new session")
  assertSecretsAbsent(h.emits, { "failed-erase-old-secret", "failed-erase-new-secret", "failed-erase-old-cookie", "failed-erase-new-cookie", "keyring locked" }, "failed erase queue emits")
end

-- 21f. Same-scope loads wait behind a pending logout erase on reload and switch-back.
do
  local A = "http://a.example:20128"
  local B = "http://b.example:20128"
  local function newDelayedLogout()
    local stored = { [A] = "logout-stale-secret" }
    local settings = config({ remember_password = true, base_url = A })
    local loadCalls = {}
    local eraseCalls = {}
    local h = newHarness({
      config = settings,
      loadHandler = function(scope, callback)
        loadCalls[#loadCalls + 1] = { scope = scope, callback = callback }
        callback({ ok = true, secret = stored[scope] })
        return true
      end,
      eraseHandler = function(scope, callback)
        eraseCalls[#eraseCalls + 1] = { scope = scope, callback = callback }
        return true
      end,
    })
    h.controller:start()
    h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=logout-stale-cookie" })
    assertEqual(h.controller:getState().status, "connected", "logout load race setup connected")
    h.controller:logout()
    assertEqual(#eraseCalls, 1, "logout starts delayed erase")
    return h, settings, stored, loadCalls, eraseCalls
  end

  local h, _, stored, loadCalls, eraseCalls = newDelayedLogout()
  h.controller:onConfigChanged()
  assertEqual(h.controller:getState().status, "connecting", "reload reports password check")
  assertEqual(#loadCalls, 1, "same-scope reload load waits behind pending logout erase")
  assertEqual(#h.loginCalls, 1, "reload does not submit stale password")
  stored[A] = nil
  eraseCalls[1].callback({ ok = true })
  assertEqual(#loadCalls, 2, "reload load starts after logout erase completes")
  assertEqual(h.controller:getState().status, "unconfigured", "reload finds no stale credential")
  assertEqual(#h.loginCalls, 1, "reload never re-submits stale password")
  assertSecretsAbsent(h.emits, { "logout-stale-secret", "auth_token=logout-stale-cookie" }, "logout reload race emits")

  local h2, settings2, stored2, loadCalls2, eraseCalls2 = newDelayedLogout()
  settings2.base_url = B
  h2.controller:onConfigChanged()
  assertEqual(#loadCalls2, 2, "switching away loads new server scope")
  assertEqual(loadCalls2[2].scope, B, "switching away load targets new server")
  assertEqual(h2.controller:getState().status, "unconfigured", "new server has no credential")
  settings2.base_url = A
  h2.controller:onConfigChanged()
  assertEqual(#loadCalls2, 2, "switching back waits behind pending old-scope erase")
  assertEqual(#h2.loginCalls, 1, "switching back does not submit stale password")
  stored2[A] = nil
  eraseCalls2[1].callback({ ok = true })
  assertEqual(#loadCalls2, 3, "switching back load starts after erase completes")
  assertEqual(loadCalls2[3].scope, A, "switching back load targets original server")
  assertEqual(h2.controller:getState().status, "unconfigured", "switching back finds no stale credential")
  assertEqual(#h2.loginCalls, 1, "switching back never re-submits stale password")
  assertSecretsAbsent(h2.emits, { "logout-stale-secret", "auth_token=logout-stale-cookie" }, "logout switch race emits")
end

-- 21g. Same-scope loads wait behind a pending rejection erase on reload and switch-back.
do
  local A = "http://a.example:20128"
  local B = "http://b.example:20128"
  local function newDelayedRejection()
    local stored = { [A] = "rejection-stale-secret" }
    local settings = config({ remember_password = true, base_url = A })
    local loadCalls = {}
    local eraseCalls = {}
    local h = newHarness({
      config = settings,
      loadHandler = function(scope, callback)
        loadCalls[#loadCalls + 1] = { scope = scope, callback = callback }
        callback({ ok = true, secret = stored[scope] })
        return true
      end,
      eraseHandler = function(scope, callback)
        eraseCalls[#eraseCalls + 1] = { scope = scope, callback = callback }
        return true
      end,
    })
    h.controller:start()
    h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=rejection-old-cookie" })
    assertEqual(h.controller:login("rejection-wrong-secret"), true, "rejected replacement starts")
    h.loginCalls[2].callback({ outcome = "rejected", reason = "Password rejected" })
    assertEqual(h.controller:getState().status, "authentication_required", "rejected replacement requires correction")
    assertEqual(#eraseCalls, 1, "rejected replacement starts delayed erase")
    return h, settings, stored, loadCalls, eraseCalls
  end

  local h, _, stored, loadCalls, eraseCalls = newDelayedRejection()
  h.controller:onConfigChanged()
  assertEqual(h.controller:getState().status, "connecting", "rejection reload reports password check")
  assertEqual(#loadCalls, 1, "rejection reload load waits behind pending erase")
  assertEqual(#h.loginCalls, 2, "rejection reload does not submit stale password")
  stored[A] = nil
  eraseCalls[1].callback({ ok = true })
  assertEqual(#loadCalls, 2, "rejection reload load starts after erase completes")
  assertEqual(h.controller:getState().status, "unconfigured", "rejection reload finds no stale credential")
  assertEqual(#h.loginCalls, 2, "rejection reload never re-submits stale password")
  assertSecretsAbsent(h.emits, { "rejection-stale-secret", "rejection-wrong-secret", "auth_token=rejection-old-cookie" }, "rejection reload race emits")

  local h2, settings2, stored2, loadCalls2, eraseCalls2 = newDelayedRejection()
  settings2.base_url = B
  h2.controller:onConfigChanged()
  assertEqual(#loadCalls2, 2, "rejection switching away loads new server scope")
  assertEqual(loadCalls2[2].scope, B, "rejection switching away load targets new server")
  settings2.base_url = A
  h2.controller:onConfigChanged()
  assertEqual(#loadCalls2, 2, "rejection switching back waits behind pending erase")
  assertEqual(#h2.loginCalls, 2, "rejection switching back does not submit stale password")
  stored2[A] = nil
  eraseCalls2[1].callback({ ok = true })
  assertEqual(#loadCalls2, 3, "rejection switching back load starts after erase completes")
  assertEqual(loadCalls2[3].scope, A, "rejection switching back load targets original server")
  assertEqual(h2.controller:getState().status, "unconfigured", "rejection switching back finds no stale credential")
  assertEqual(#h2.loginCalls, 2, "rejection switching back never re-submits stale password")
  assertSecretsAbsent(h2.emits, { "rejection-stale-secret", "rejection-wrong-secret", "auth_token=rejection-old-cookie" }, "rejection switch race emits")
end

-- 21h. Rejection erase failure is visible as a generic warning for callback and immediate failures.
do
  local function rejectedWithEraseHandler(eraseHandler)
    local h = newHarness({
      config = config({ remember_password = true }),
      loadResult = { ok = true, secret = "rejection-failure-old-secret" },
      eraseHandler = eraseHandler,
    })
    h.controller:start()
    h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=rejection-failure-old-cookie" })
    h.controller:login("rejection-failure-wrong-secret")
    h.loginCalls[2].callback({ outcome = "rejected", reason = "Password rejected" })
    return h
  end

  local callbackFailure = rejectedWithEraseHandler(function(scope, callback)
    callback({ ok = false, error = "raw-keyring-callback-detail" })
    return true
  end)
  local callbackState = callbackFailure.controller:getState()
  assertEqual(callbackState.status, "authentication_required", "callback erase failure keeps rejection state")
  assertEqual(callbackState.storage_status, "failed", "callback erase failure is classified")
  assertTrue(callbackState.storage_warning ~= nil and callbackState.storage_warning ~= "",
    "callback erase failure shows warning")
  assertTrue(not contains(callbackState.storage_warning, "raw-keyring-callback-detail"),
    "callback erase warning is generic")
  assertSecretsAbsent(callbackFailure.emits, {
    "rejection-failure-old-secret", "rejection-failure-wrong-secret",
    "auth_token=rejection-failure-old-cookie", "raw-keyring-callback-detail",
  }, "rejection callback erase failure emits")

  local immediateFailure = rejectedWithEraseHandler(function(scope, callback)
    return false
  end)
  local immediateState = immediateFailure.controller:getState()
  assertEqual(immediateState.status, "authentication_required", "immediate erase failure keeps rejection state")
  assertEqual(immediateState.storage_status, "failed", "immediate erase failure is classified")
  assertTrue(immediateState.storage_warning ~= nil and immediateState.storage_warning ~= "",
    "immediate erase failure shows warning")
  assertSecretsAbsent(immediateFailure.emits, {
    "rejection-failure-old-secret", "rejection-failure-wrong-secret",
    "auth_token=rejection-failure-old-cookie",
  }, "rejection immediate erase failure emits")
end

-- 21i. A delayed erase beyond the lookup timeout keeps the queued lookup waiting;
-- its timeout starts at dispatch, late results are ignored, and later work proceeds.
do
  local A = "http://a.example:20128"
  local stored = { [A] = "late-erase-old-secret" }
  local loadCalls = {}
  local eraseCalls = {}
  local storeCalls = {}
  local queuedLoadCallback = nil
  local h = newHarness({
    config = config({ remember_password = true, base_url = A }),
    loadHandler = function(scope, callback)
      loadCalls[#loadCalls + 1] = { scope = scope, callback = callback }
      if #loadCalls == 1 then
        callback({ ok = true, secret = stored[scope] })
      elseif #loadCalls == 2 then
        queuedLoadCallback = callback
      else
        callback({ ok = true, secret = nil })
      end
      return true
    end,
    eraseHandler = function(scope, callback)
      eraseCalls[#eraseCalls + 1] = { scope = scope, callback = callback }
      return true
    end,
    storeHandler = function(scope, secret, callback)
      storeCalls[#storeCalls + 1] = { scope = scope, secret = secret, callback = callback }
      return true
    end,
  })
  h.controller:start()
  assertEqual(#loadCalls, 1, "initial remembered lookup started")
  h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=late-erase-old-cookie" })
  assertEqual(h.controller:getState().status, "connected", "late erase setup connected")

  h.controller:logout()
  assertEqual(#eraseCalls, 1, "logout starts delayed erase")
  h.controller:onConfigChanged()
  assertEqual(#loadCalls, 1, "reload lookup waits behind pending erase")
  assertEqual(h.controller:getState().status, "connecting", "reload reports connecting")
  assertEqual(h.controller:getState().reason, "Checking remembered password", "reload reason shows lookup wait")

  h.setNow(200)
  h.controller:tick()
  assertEqual(h.controller:getState().status, "connecting", "elapsed time does not expire queued lookup")
  assertEqual(h.controller:getState().reason, "Checking remembered password", "queued lookup keeps wait reason")
  h.setNow(250)
  h.controller:tick()
  assertEqual(h.controller:getState().status, "connecting", "long delayed erase still does not expire queued lookup")
  assertEqual(#loadCalls, 1, "queued lookup is not dispatched while erase pending")
  assertEqual(#h.loginCalls, 1, "no stale password submitted while erase pending")

  stored[A] = nil
  h.setNow(250)
  eraseCalls[1].callback({ ok = true })
  assertEqual(#loadCalls, 2, "queued lookup dispatches after erase completes")
  assertEqual(h.controller:getState().status, "connecting", "dispatched lookup reports connecting")

  h.setNow(261)
  h.controller:tick()
  assertEqual(h.controller:getState().status, "connecting", "lookup timeout starts at dispatch, not enqueue")
  h.setNow(263)
  h.controller:tick()
  assertEqual(h.controller:getState().status, "storage_error", "dispatched lookup times out as storage state")
  assertEqual(h.controller:getState().reason, "Remembered password lookup timed out", "lookup timeout reason shown")
  queuedLoadCallback({ ok = true, secret = "late-timed-out-secret" })
  assertEqual(h.controller:getState().status, "storage_error", "late timed-out lookup result is ignored")
  assertEqual(#h.loginCalls, 1, "late timed-out lookup cannot submit stale password")

  h.setNow(266)
  h.controller:tick()
  assertEqual(#loadCalls, 3, "one paced retry lookup starts after timeout")
  assertEqual(h.controller:getState().status, "unconfigured", "retry finds no stale credential")
  assertTrue(h.controller:login("after-timeout-new-secret"), "new login starts after delayed lookup")
  h.loginCalls[2].callback({ outcome = "success", cookie = "auth_token=after-timeout-cookie" })
  assertEqual(#storeCalls, 1, "subsequent credential store proceeds after delayed lookup")
  assertEqual(storeCalls[1].secret, "after-timeout-new-secret", "subsequent store receives new password")
  storeCalls[1].callback({ ok = true })
  assertEqual(h.controller:getState().storage_status, "saved", "subsequent store settles")
  assertSecretsAbsent(h.emits, {
    "late-erase-old-secret", "late-timed-out-secret", "after-timeout-new-secret",
    "auth_token=late-erase-old-cookie", "auth_token=after-timeout-cookie",
  }, "delayed erase timeout emits")
end

-- 21j. Queued stale lookups are skipped after a delayed erase, retries stay bounded,
-- and the queue then accepts new operations.
do
  local A = "http://a.example:20128"
  local stored = { [A] = "cancel-queued-old-secret" }
  local loadCalls = {}
  local eraseCalls = {}
  local storeCalls = {}
  local h = newHarness({
    config = config({ remember_password = true, base_url = A }),
    loadHandler = function(scope, callback)
      loadCalls[#loadCalls + 1] = { scope = scope, callback = callback }
      callback({ ok = true, secret = stored[scope] })
      return true
    end,
    eraseHandler = function(scope, callback)
      eraseCalls[#eraseCalls + 1] = { scope = scope, callback = callback }
      return true
    end,
    storeHandler = function(scope, secret, callback)
      storeCalls[#storeCalls + 1] = { scope = scope, secret = secret, callback = callback }
      return true
    end,
  })
  h.controller:start()
  h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=cancel-queued-old-cookie" })
  h.controller:logout()
  assertEqual(#eraseCalls, 1, "cancelled lookup setup has delayed erase")

  h.controller:onConfigChanged()
  h.controller:onConfigChanged()
  h.controller:onConfigChanged()
  assertEqual(h.controller:getState().status, "connecting", "bounded auth wait stays connecting")
  assertEqual(h.controller:getState().reason, "Checking remembered password", "reload replaces stale queued lookup")
  assertEqual(#loadCalls, 1, "queued cancelled lookups are not dispatched")
  for _ = 1, 5 do h.controller:refresh() end
  h.setNow(1000)
  for _ = 1, 5 do h.controller:tick() end
  assertEqual(h.controller:getState().status, "connecting", "repeated refreshes and ticks do not expire queued lookups")
  assertEqual(#loadCalls, 1, "repeated refreshes do not dispatch queued stale lookups")
  assertEqual(#h.loginCalls, 1, "repeated refreshes do not submit stale password")

  stored[A] = nil
  eraseCalls[1].callback({ ok = true })
  assertEqual(#loadCalls, 2, "only one fresh lookup runs after skipping cancelled queued lookups")
  assertEqual(loadCalls[2].scope, A, "fresh lookup uses configured scope")
  assertEqual(h.controller:getState().status, "unconfigured", "fresh lookup finds no stale credential")
  assertEqual(#h.loginCalls, 1, "no stale password submitted after cancelled lookup cleanup")
  assertTrue(h.controller:login("after-cancelled-new-secret"), "login starts after queue drains")
  h.loginCalls[2].callback({ outcome = "success", cookie = "auth_token=after-cancelled-cookie" })
  assertEqual(#storeCalls, 1, "store runs after stale queued lookups are skipped")
  storeCalls[1].callback({ ok = true })
  assertEqual(h.controller:getState().storage_status, "saved", "store settles after queue cleanup")
  assertEqual(#loadCalls, 2, "no extra stale lookup dispatches after cleanup")
  assertSecretsAbsent(h.emits, {
    "cancel-queued-old-secret", "after-cancelled-new-secret",
    "auth_token=cancel-queued-old-cookie", "auth_token=after-cancelled-cookie",
  }, "cancelled lookup emits")
end

-- 21k. A timed-out remembered lookup whose callback never arrives releases the scope queue for logout erase.
do
  local A = "http://a.example:20128"
  local loadCalls = {}
  local eraseCalls = {}
  local h = newHarness({
    config = config({ remember_password = true, base_url = A }),
    loadHandler = function(scope, callback)
      loadCalls[#loadCalls + 1] = { scope = scope, callback = callback }
      return true
    end,
    eraseHandler = function(scope, callback)
      eraseCalls[#eraseCalls + 1] = { scope = scope, callback = callback }
      return true
    end,
  })
  h.controller:start()
  assertEqual(#loadCalls, 1, "lost lookup started")
  h.setNow(113)
  h.controller:tick()
  assertEqual(h.controller:getState().status, "storage_error", "lost lookup times out after dispatch deadline")
  assertEqual(h.controller:getState().reason, "Remembered password lookup timed out", "lost lookup timeout reason")

  h.controller:logout()
  assertEqual(h.controller:getState().status, "authentication_required", "logout accepted after lost lookup")
  assertEqual(#eraseCalls, 1, "timed-out lost lookup releases queue for logout erase")
  assertEqual(eraseCalls[1].scope, A, "logout erase targets configured scope")
  loadCalls[1].callback({ ok = true, secret = "lost-callback-stale-secret" })
  assertEqual(#h.loginCalls, 0, "late lost lookup result cannot submit stale password")
  assertEqual(h.controller:getState().status, "authentication_required", "late lost lookup result cannot override logout")
  eraseCalls[1].callback({ ok = true })
  local final = h.controller:getState()
  assertEqual(final.status, "authentication_required", "logout remains signed out after erase completes")
  assertEqual(final.storage_warning, nil, "successful late erase has no warning")
  assertSecretsAbsent(h.emits, { "lost-callback-stale-secret" }, "lost lookup logout emits")
end

-- 21l. A timed-out remembered lookup whose callback never arrives releases the scope queue for a rotation save.
do
  local A = "http://a.example:20128"
  local loadCalls = {}
  local storeCalls = {}
  local h = newHarness({
    config = config({ remember_password = true, base_url = A }),
    loadHandler = function(scope, callback)
      loadCalls[#loadCalls + 1] = { scope = scope, callback = callback }
      return true
    end,
    storeHandler = function(scope, secret, callback)
      storeCalls[#storeCalls + 1] = { scope = scope, secret = secret, callback = callback }
      return true
    end,
  })
  h.controller:start()
  assertEqual(#loadCalls, 1, "lost lookup started before rotation")
  h.setNow(113)
  h.controller:tick()
  assertEqual(h.controller:getState().status, "storage_error", "lost lookup timed out before rotation")

  assertTrue(h.controller:login("lost-callback-rotated-secret"), "rotation login starts after lookup timeout")
  assertEqual(#h.loginCalls, 1, "rotation submits login")
  h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=lost-callback-rotated-cookie" })
  assertEqual(#storeCalls, 1, "timed-out lost lookup releases queue for rotation save")
  assertEqual(storeCalls[1].secret, "lost-callback-rotated-secret", "rotation save uses new password")
  loadCalls[1].callback({ ok = true, secret = "lost-callback-stale-secret" })
  assertEqual(h.controller:getState().status, "connected", "late lost lookup cannot override rotation session")
  assertEqual(#h.loginCalls, 1, "late lost lookup does not start another login")
  storeCalls[1].callback({ ok = true })
  assertEqual(h.controller:getState().storage_status, "saved", "rotation save settles")
  assertSecretsAbsent(h.emits, {
    "lost-callback-stale-secret", "lost-callback-rotated-secret", "auth_token=lost-callback-rotated-cookie",
  }, "lost lookup rotation emits")
end

-- 21m. Stale queued lookups behind a blocked scope do not block a different server switch.
do
  local A = "http://a.example:20128"
  local B = "http://b.example:20128"
  local stored = { [A] = "blocked-a-old-secret", [B] = "blocked-b-secret" }
  local settings = config({ remember_password = true, base_url = A })
  local loadCalls = {}
  local eraseCalls = {}
  local h = newHarness({
    config = settings,
    loadHandler = function(scope, callback)
      loadCalls[#loadCalls + 1] = { scope = scope, callback = callback }
      callback({ ok = true, secret = stored[scope] })
      return true
    end,
    eraseHandler = function(scope, callback)
      eraseCalls[#eraseCalls + 1] = { scope = scope, callback = callback }
      return true
    end,
  })
  h.controller:start()
  h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=blocked-a-cookie" })
  h.controller:logout()
  assertEqual(#eraseCalls, 1, "blocked switch setup has delayed erase")
  h.controller:onConfigChanged()
  h.controller:onConfigChanged()
  h.controller:onConfigChanged()
  assertEqual(#loadCalls, 1, "same-scope reloads stay queued behind blocked erase")

  settings.base_url = B
  h.controller:onConfigChanged()
  local bLoad = nil
  for _, call in ipairs(loadCalls) do
    if call.scope == B then bLoad = call end
  end
  assertTrue(bLoad ~= nil, "server switch dispatches new-scope lookup while old scope blocked")
  assertEqual(#h.loginCalls, 2, "new-scope lookup starts login without waiting for old erase")
  assertEqual(h.loginCalls[2].base_url, B, "new-scope login targets switched server")
  assertEqual(h.loginCalls[2].password, "blocked-b-secret", "new-scope login uses new-scope secret")
  assertEqual(h.controller:getState().status, "connecting", "new-scope login reports connecting")
  assertSecretsAbsent(h.emits, { "blocked-a-old-secret", "blocked-b-secret", "auth_token=blocked-a-cookie" }, "blocked scope switch emits")
end

-- 21n. Stale queued lookups behind a blocked scope do not block a manual password update.
do
  local A = "http://a.example:20128"
  local stored = { [A] = "blocked-manual-old-secret" }
  local loadCalls = {}
  local eraseCalls = {}
  local storeCalls = {}
  local h = newHarness({
    config = config({ remember_password = true, base_url = A }),
    loadHandler = function(scope, callback)
      loadCalls[#loadCalls + 1] = { scope = scope, callback = callback }
      callback({ ok = true, secret = stored[scope] })
      return true
    end,
    eraseHandler = function(scope, callback)
      eraseCalls[#eraseCalls + 1] = { scope = scope, callback = callback }
      return true
    end,
    storeHandler = function(scope, secret, callback)
      storeCalls[#storeCalls + 1] = { scope = scope, secret = secret, callback = callback }
      return true
    end,
  })
  h.controller:start()
  h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=blocked-manual-old-cookie" })
  h.controller:logout()
  assertEqual(#eraseCalls, 1, "blocked manual setup has delayed erase")
  h.controller:onConfigChanged()
  h.controller:onConfigChanged()
  h.controller:onConfigChanged()
  assertEqual(#loadCalls, 1, "same-scope reloads stay queued behind blocked erase")

  assertTrue(h.controller:login("blocked-manual-new-secret"), "manual update accepted while old scope blocked")
  assertEqual(#h.loginCalls, 2, "manual update starts without waiting for stale queued lookups")
  assertEqual(h.loginCalls[2].password, "blocked-manual-new-secret", "manual update uses replacement password")
  assertEqual(h.controller:getState().status, "connecting", "manual update reports connecting")
  assertEqual(h.controller:getState().reason, "Signing in", "manual update is not waiting on auth slots")
  h.loginCalls[2].callback({ outcome = "success", cookie = "auth_token=blocked-manual-new-cookie" })
  assertEqual(h.controller:getState().status, "connected", "manual update connects before old erase completes")
  assertEqual(h.controller:getState().storage_status, "pending", "manual replacement save waits for erase order")
  assertEqual(#storeCalls, 0, "replacement save waits behind old-scope erase")
  eraseCalls[1].callback({ ok = true })
  assertEqual(#storeCalls, 1, "replacement save starts after old-scope erase completes")
  assertEqual(storeCalls[1].secret, "blocked-manual-new-secret", "replacement save uses new password")
  storeCalls[1].callback({ ok = true })
  assertEqual(h.controller:getState().storage_status, "saved", "replacement save settles")
  assertSecretsAbsent(h.emits, {
    "blocked-manual-old-secret", "blocked-manual-new-secret",
    "auth_token=blocked-manual-old-cookie", "auth_token=blocked-manual-new-cookie",
  }, "blocked manual update emits")
end

-- 21o. Failed erasure guards the scope across reloads/generation changes until erase succeeds or explicit replacement.
do
  local A = "http://a.example:20128"
  local function guardHarness(options)
    options = options or {}
    local stored = { [A] = options.stored or "guard-old-secret" }
    local loadCalls = {}
    local eraseCalls = {}
    local storeCalls = {}
    local eraseShouldFail = options.eraseShouldFail ~= false
    local delayedErase = options.delayedErase == true
    local h
    h = newHarness({
      config = config({ remember_password = true, base_url = A }),
      loadHandler = function(scope, callback)
        loadCalls[#loadCalls + 1] = { scope = scope, callback = callback }
        callback({ ok = true, secret = stored[scope] })
        return true
      end,
      eraseHandler = function(scope, callback)
        eraseCalls[#eraseCalls + 1] = { scope = scope, callback = callback }
        if delayedErase then return true end
        if eraseShouldFail then
          callback({ ok = false, error = "raw-guard-erase-detail" })
        else
          stored[scope] = nil
          callback({ ok = true })
        end
        return true
      end,
      storeHandler = function(scope, secret, callback)
        storeCalls[#storeCalls + 1] = { scope = scope, secret = secret, callback = callback }
        stored[scope] = secret
        callback({ ok = true })
        return true
      end,
    })
    h.stored = stored
    h.loadCalls = loadCalls
    h.eraseCalls = eraseCalls
    h.storeCalls = storeCalls
    h.setEraseShouldFail = function(value) eraseShouldFail = value end
    return h
  end

  local h = guardHarness()
  h.controller:start()
  h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=guard-old-cookie" })
  h.controller:logout()
  local signedOut = h.controller:getState()
  assertEqual(signedOut.status, "authentication_required", "failed erase logout state")
  assertEqual(signedOut.storage_status, "failed", "failed erase logout classification")
  assertTrue(signedOut.storage_warning ~= nil and signedOut.storage_warning ~= "", "failed erase logout warning")

  h.controller:onConfigChanged()
  assertEqual(#h.loadCalls, 1, "failed erase guard blocks reload auto-load of old saved password")
  assertEqual(#h.loginCalls, 1, "failed erase guard blocks reload auto-login")
  local reloaded = h.controller:getState()
  assertEqual(reloaded.status, "unconfigured", "guarded reload asks for explicit password")
  assertEqual(reloaded.storage_status, "failed", "guarded reload preserves failed storage status")
  assertTrue(reloaded.storage_warning ~= nil and reloaded.storage_warning ~= "", "guarded reload surfaces warning")
  assertTrue(not contains(reloaded.storage_warning, "raw-guard-erase-detail"), "guarded reload warning is generic")

  assertTrue(h.controller:login("guard-replacement-secret"), "explicit replacement starts while guarded")
  h.loginCalls[2].callback({ outcome = "success", cookie = "auth_token=guard-replacement-cookie" })
  assertEqual(#h.storeCalls, 1, "explicit replacement saves new credential")
  assertEqual(h.controller:getState().storage_status, "saved", "explicit replacement clears guard state")
  assertEqual(h.controller:getState().storage_warning, nil, "explicit replacement clears guard warning")
  h.controller:onConfigChanged()
  assertEqual(#h.loadCalls, 2, "reload after explicit replacement loads saved credential")
  assertEqual(h.loginCalls[3].password, "guard-replacement-secret", "reload uses replacement, not old password")

  -- Rejection erase failure also guards the scope, and a later successful erase clears it.
  local rejected = guardHarness({ stored = "guard-reject-old-secret" })
  rejected.controller:start()
  rejected.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=guard-reject-old-cookie" })
  assertTrue(rejected.controller:login("guard-reject-wrong-secret"), "rejected guard setup login starts")
  rejected.loginCalls[2].callback({ outcome = "rejected", reason = "Password rejected" })
  rejected.controller:onConfigChanged()
  assertEqual(#rejected.loadCalls, 1, "rejected erase guard blocks reload auto-load")
  assertEqual(#rejected.loginCalls, 2, "rejected erase guard blocks stale auto-login")
  local rejectedReload = rejected.controller:getState()
  assertEqual(rejectedReload.status, "unconfigured", "rejected guard reload asks for explicit password")
  assertTrue(rejectedReload.storage_warning ~= nil and rejectedReload.storage_warning ~= "", "rejected guard reload shows warning")
  rejected.setEraseShouldFail(false)
  rejected.controller:logout()
  rejected.controller:onConfigChanged()
  assertEqual(#rejected.loadCalls, 2, "successful erase clears guard and permits reload lookup")
  assertEqual(rejected.controller:getState().status, "unconfigured", "lookup after successful erase finds no credential")
  assertEqual(rejected.controller:getState().storage_warning, nil, "successful erase clears guard warning")

  -- A failed erase completing after a generation change still guards the queued same-scope lookup.
  local delayed = guardHarness({ delayedErase = true })
  delayed.controller:start()
  delayed.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=guard-delayed-cookie" })
  delayed.controller:logout()
  delayed.controller:onConfigChanged()
  assertEqual(#delayed.loadCalls, 1, "delayed erase keeps reload lookup queued")
  delayed.eraseCalls[1].callback({ ok = false, error = "raw-delayed-guard-detail" })
  assertEqual(#delayed.loadCalls, 1, "failed delayed erase prevents queued lookup dispatch")
  assertEqual(#delayed.loginCalls, 1, "failed delayed erase prevents stale password submission")
  local delayedState = delayed.controller:getState()
  assertEqual(delayedState.status, "unconfigured", "failed delayed erase stops guarded lookup")
  assertTrue(delayedState.storage_warning ~= nil and delayedState.storage_warning ~= "", "failed delayed erase surfaces warning")
  assertTrue(not contains(delayedState.storage_warning, "raw-delayed-guard-detail"), "failed delayed erase detail not shown")
  assertSecretsAbsent(delayed.emits, {
    "guard-old-secret", "auth_token=guard-delayed-cookie", "raw-delayed-guard-detail",
  }, "delayed guard emits")
end

-- 21p. Lost lookup callbacks keep bounded physical auth operations and release only when a late callback arrives.
do
  local A = "http://a.example:20128"
  local loadCalls = {}
  local activePhysicalLoads = 0
  local maxPhysicalLoads = 0
  local h = newHarness({
    config = config({ remember_password = true, base_url = A }),
    loadHandler = function(scope, callback)
      loadCalls[#loadCalls + 1] = { scope = scope }
      local call = loadCalls[#loadCalls]
      activePhysicalLoads = activePhysicalLoads + 1
      if activePhysicalLoads > maxPhysicalLoads then maxPhysicalLoads = activePhysicalLoads end
      local done = false
      call.respond = function(result)
        if done then return end
        done = true
        activePhysicalLoads = activePhysicalLoads - 1
        callback(result)
      end
      return true
    end,
  })
  h.controller:start()
  assertEqual(#loadCalls, 1, "first physical lookup started")
  h.setNow(113)
  h.controller:tick()
  assertEqual(h.controller:getState().status, "storage_error", "first lost lookup timed out")
  assertEqual(activePhysicalLoads, 1, "first lost lookup is still physically unconfirmed")
  h.setNow(116)
  h.controller:tick()
  assertEqual(#loadCalls, 2, "retry starts second lookup within physical cap")
  assertEqual(activePhysicalLoads, 2, "second lookup occupies second physical slot")
  h.setNow(130)
  h.controller:tick()
  assertEqual(h.controller:getState().status, "storage_error", "second lost lookup timed out")
  h.setNow(133)
  h.controller:tick()
  assertEqual(#loadCalls, 2, "paced retry waits after second lost lookup")
  assertEqual(h.controller:getState().status, "storage_error", "paced retry has not fired before 4s backoff")
  h.setNow(134)
  h.controller:tick()
  assertEqual(#loadCalls, 2, "physical cap prevents third lookup after lost callbacks")
  assertEqual(h.controller:getState().status, "connecting", "retry waits for physical auth capacity")
  for _ = 1, 4 do
    h.setNow(h.controller:getState().updated_at + 50)
    h.controller:tick()
    h.controller:refresh()
  end
  assertEqual(#loadCalls, 2, "repeated retries cannot exceed physical operation cap")
  assertTrue(maxPhysicalLoads <= 2, "physical lookup concurrency stays bounded at 2")
  assertTrue(h.controller:login("physical-cap-manual-secret"), "manual login accepted while background slots are occupied")
  assertEqual(#h.loginCalls, 1, "manual login uses the reserved auth slot")
  assertEqual(h.controller:getState().status, "connecting", "manual login reports connecting")
  assertEqual(h.controller:getState().reason, "Signing in", "manual login starts despite unconfirmed lookups")

  loadCalls[1].respond({ ok = true, secret = "physical-late-stale-secret" })
  assertEqual(activePhysicalLoads, 1, "late callback releases one physical slot")
  assertEqual(#h.loginCalls, 1, "manual login remains the single active login")
  assertEqual(h.loginCalls[1].password, "physical-cap-manual-secret", "manual login uses entered password")
  assertEqual(h.controller:getState().reason, "Signing in", "late stale lookup does not disturb manual login")
  assertEqual(#loadCalls, 2, "late stale lookup does not start another lookup")
  assertSecretsAbsent(h.emits, { "physical-late-stale-secret", "physical-cap-manual-secret" }, "physical cap emits")
end

-- 21q. Pending stores behind a blocked mutation coalesce to the newest credential only.
do
  local A = "http://a.example:20128"
  local storeCalls = {}
  local h = newHarness({
    config = config({ remember_password = true, base_url = A }),
    loadResult = { ok = true, secret = nil },
    storeHandler = function(scope, secret, callback)
      storeCalls[#storeCalls + 1] = { scope = scope, secret = secret, callback = callback }
      return true
    end,
  })
  h.controller:start()
  h.controller:login("coalesce-store-1")
  h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=coalesce-store-1-cookie" })
  assertEqual(#storeCalls, 1, "first store is active and pending")
  for index = 2, 5 do
    local secret = "coalesce-store-" .. tostring(index)
    assertTrue(h.controller:login(secret), "rotation starts " .. tostring(index))
    h.loginCalls[index].callback({ outcome = "success", cookie = "auth_token=coalesce-store-" .. tostring(index) .. "-cookie" })
    assertEqual(#storeCalls, 1, "blocked scope does not launch queued store " .. tostring(index))
  end
  assertEqual(h.controller:getState().storage_status, "pending", "latest replacement remains pending")
  storeCalls[1].callback({ ok = true })
  assertEqual(#storeCalls, 2, "only newest queued store runs after active store completes")
  assertEqual(storeCalls[2].secret, "coalesce-store-5", "newest replacement password is stored")
  storeCalls[2].callback({ ok = true })
  local final = h.controller:getState()
  assertEqual(final.status, "connected", "coalesced store keeps session connected")
  assertEqual(final.storage_status, "saved", "coalesced store settles saved")
  assertEqual(final.storage_warning, nil, "dropped obsolete stores do not warn")
  assertSecretsAbsent(h.emits, {
    "coalesce-store-1", "coalesce-store-2", "coalesce-store-3", "coalesce-store-4", "coalesce-store-5",
    "auth_token=coalesce-store-1-cookie", "auth_token=coalesce-store-5-cookie",
  }, "coalesced stores emit")
end

-- 21r. Pending erase followed by stores coalesces to one erase plus newest store in safe final order.
do
  local A = "http://a.example:20128"
  local eraseCalls = {}
  local storeCalls = {}
  local h = newHarness({
    config = config({ remember_password = true, base_url = A }),
    loadResult = { ok = true, secret = "coalesce-order-old-secret" },
    eraseHandler = function(scope, callback)
      eraseCalls[#eraseCalls + 1] = { scope = scope, callback = callback }
      return true
    end,
    storeHandler = function(scope, secret, callback)
      storeCalls[#storeCalls + 1] = { scope = scope, secret = secret, callback = callback }
      return true
    end,
  })
  h.controller:start()
  h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=coalesce-order-old-cookie" })
  h.controller:logout()
  assertEqual(#eraseCalls, 1, "active logout erase pending")
  local nextLogin = 2
  local function loginSuccess(secret)
    assertTrue(h.controller:login(secret), "login starts " .. secret)
    h.loginCalls[nextLogin].callback({ outcome = "success", cookie = "auth_token=" .. secret .. "-cookie" })
    nextLogin = nextLogin + 1
  end
  loginSuccess("coalesce-order-1")
  loginSuccess("coalesce-order-2")
  assertEqual(#storeCalls, 0, "pending stores wait behind active erase")
  h.controller:logout()
  loginSuccess("coalesce-order-3")
  loginSuccess("coalesce-order-4")
  assertEqual(#storeCalls, 0, "coalesced stores stay behind pending erase")
  assertEqual(#eraseCalls, 1, "pending erase is coalesced behind active erase")
  eraseCalls[1].callback({ ok = true })
  assertEqual(#eraseCalls, 2, "one coalesced erase runs after active erase")
  assertEqual(#storeCalls, 0, "final store waits for coalesced erase ordering")
  eraseCalls[2].callback({ ok = true })
  assertEqual(#storeCalls, 1, "only newest store runs after erase completes")
  assertEqual(storeCalls[1].secret, "coalesce-order-4", "final store uses newest password")
  storeCalls[1].callback({ ok = true })
  local final = h.controller:getState()
  assertEqual(final.status, "connected", "coalesced order keeps latest session connected")
  assertEqual(final.storage_status, "saved", "coalesced order store saved")
  assertEqual(final.storage_warning, nil, "coalesced order has no warning")
  assertSecretsAbsent(h.emits, {
    "coalesce-order-old-secret", "coalesce-order-1", "coalesce-order-2", "coalesce-order-3", "coalesce-order-4",
    "auth_token=coalesce-order-old-cookie", "auth_token=coalesce-order-4-cookie",
  }, "coalesced order emits")
end

-- 21s. Erase tombstones persist across controller recreation and clear on success/replacement.
do
  local A = "http://a.example:20128"
  local files = {}
  local dataDir = "/data/observer-tombstone-test"
  local stored = { [A] = "tombstone-old-secret" }
  local function persistentHarness(options)
    options = options or {}
    local loadCalls = {}
    local eraseCalls = {}
    local storeCalls = {}
    local writeCalls = {}
    local defaultWrite = function(path, content)
      files[path] = content
      return true
    end
    local h = newHarness({
      config = config({ remember_password = true, base_url = A }),
      files = files,
      dataDir = dataDir,
      writeFile = options.writeFile or defaultWrite,
      removeFile = options.removeFile,
      readFile = options.readFile,
      fileExists = options.fileExists,
      loadHandler = function(scope, callback)
        loadCalls[#loadCalls + 1] = { scope = scope, callback = callback }
        callback({ ok = true, secret = stored[scope] })
        return true
      end,
      eraseHandler = function(scope, callback)
        eraseCalls[#eraseCalls + 1] = { scope = scope, callback = callback }
        if options.eraseImmediate then
          stored[scope] = nil
          callback({ ok = true })
        end
        return true
      end,
      storeHandler = function(scope, secret, callback)
        storeCalls[#storeCalls + 1] = { scope = scope, secret = secret, callback = callback }
        stored[scope] = secret
        callback({ ok = true })
        return true
      end,
    })
    h.loadCalls = loadCalls
    h.eraseCalls = eraseCalls
    h.storeCalls = storeCalls
    h.writeCalls = writeCalls
    return h
  end
  local function tombstonePaths()
    local paths = {}
    for path, content in pairs(files) do
      if path:find(".erase-pending-", 1, true) then
        paths[#paths + 1] = { path = path, content = content }
      end
    end
    return paths
  end

  local first = persistentHarness()
  first.controller:start()
  first.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=tombstone-old-cookie" })
  first.controller:logout()
  assertEqual(#first.eraseCalls, 1, "first logout erase pending")
  local paths = tombstonePaths()
  assertEqual(#paths, 1, "non-secret tombstone written before erase completion")
  assertEqual(paths[1].content, "1", "tombstone contains only non-secret marker")
  assertTrue(not paths[1].path:find("tombstone-old-secret", 1, true), "tombstone path contains no secret")
  assertTrue(not paths[1].path:find(A, 1, true), "tombstone path hashes server scope")

  local restarted = persistentHarness()
  restarted.controller:start()
  assertEqual(#restarted.loadCalls, 0, "restart sees tombstone and blocks old credential load")
  assertEqual(#restarted.loginCalls, 0, "restart does not auto-login with stale credential")
  local blocked = restarted.controller:getState()
  assertEqual(blocked.status, "unconfigured", "tombstone restart requires explicit password")
  assertEqual(blocked.storage_status, "failed", "tombstone restart reports failed storage")
  assertTrue(blocked.storage_warning ~= nil and blocked.storage_warning ~= "", "tombstone restart surfaces warning")
  assertSecretsAbsent(restarted.emits, { "tombstone-old-secret", "auth_token=tombstone-old-cookie" }, "tombstone restart emits")

  assertTrue(restarted.controller:login("tombstone-new-secret"), "explicit replacement starts from tombstone state")
  restarted.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=tombstone-new-cookie" })
  assertEqual(#restarted.storeCalls, 1, "replacement store runs")
  assertEqual(restarted.controller:getState().storage_status, "saved", "replacement clears tombstone guard")
  assertEqual(#tombstonePaths(), 0, "successful replacement removes tombstone")
  local afterReplacement = persistentHarness()
  afterReplacement.controller:start()
  assertEqual(#afterReplacement.loadCalls, 1, "restart after replacement loads saved credential")
  assertEqual(afterReplacement.loginCalls[1].password, "tombstone-new-secret", "restart uses replacement credential")

  local erased = persistentHarness({ eraseImmediate = true })
  erased.controller:start()
  erased.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=tombstone-erased-cookie" })
  erased.controller:logout()
  assertEqual(#tombstonePaths(), 0, "successful erase removes tombstone")
  assertEqual(erased.controller:getState().storage_warning, nil, "successful erase has no warning")
  local afterErase = persistentHarness()
  afterErase.controller:start()
  assertEqual(#afterErase.loadCalls, 1, "restart after erase attempts normal lookup")
  assertEqual(afterErase.controller:getState().status, "unconfigured", "normal lookup finds erased credential")
  assertEqual(afterErase.controller:getState().storage_warning, nil, "normal lookup after erase has no warning")

  -- Persistence failure is handled without crashing: current-run guard remains fail-closed.
  stored[A] = "tombstone-write-old-secret"
  local attemptedWrites = {}
  local failedWrite = persistentHarness({
    writeFile = function(path, content)
      attemptedWrites[#attemptedWrites + 1] = { path = path, content = content }
      return false
    end,
  })
  failedWrite.controller:start()
  assertEqual(#failedWrite.loginCalls, 1, "failed tombstone write setup loads old credential")
  failedWrite.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=tombstone-write-fail-cookie" })
  failedWrite.controller:logout()
  assertEqual(#attemptedWrites, 1, "tombstone write attempted before erase")
  assertTrue(not attemptedWrites[1].path:find("tombstone-write-old-secret", 1, true), "failed tombstone write path contains no secret")
  assertEqual(attemptedWrites[1].content, "1", "failed tombstone write contains no secret")
  assertEqual(#tombstonePaths(), 0, "failed tombstone write leaves no persisted marker")
  failedWrite.eraseCalls[1].callback({ ok = false, error = "raw-tombstone-write-fail" })
  assertEqual(failedWrite.controller:getState().storage_status, "failed", "failed persistence still keeps in-memory guard")
  failedWrite.controller:onConfigChanged()
  assertEqual(#failedWrite.loadCalls, 1, "in-memory guard still blocks reload after persistence failure")
  assertTrue(failedWrite.controller:getState().storage_warning ~= nil, "in-memory guard still surfaces warning after persistence failure")
  assertSecretsAbsent(failedWrite.emits, {
    "tombstone-write-old-secret", "auth_token=tombstone-write-fail-cookie", "raw-tombstone-write-fail",
  }, "failed tombstone persistence emits")

  -- A failed tombstone removal keeps the barrier fail-closed across recreation.
  stored[A] = "tombstone-remove-fail-old-secret"
  local removeFail = persistentHarness({
    eraseImmediate = true,
    removeFile = function(path) return false end,
  })
  removeFail.controller:start()
  removeFail.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=tombstone-remove-fail-cookie" })
  removeFail.controller:logout()
  assertEqual(#tombstonePaths(), 1, "failed tombstone removal leaves marker in place")
  assertTrue(removeFail.controller:getState().storage_warning ~= nil, "failed tombstone removal keeps warning visible")
  local afterRemoveFail = persistentHarness()
  afterRemoveFail.controller:start()
  assertEqual(#afterRemoveFail.loadCalls, 0, "remaining tombstone remains fail-closed after recreation")
  assertEqual(afterRemoveFail.controller:getState().status, "unconfigured", "remaining tombstone requires explicit password")
end

-- 21t. Failed replacement save preserves/combines the outstanding erase warning until a success.
do
  local A = "http://a.example:20128"
  local storeCalls = {}
  local h = newHarness({
    config = config({ remember_password = true, base_url = A }),
    loadResult = { ok = true, secret = "combined-old-secret" },
    eraseResult = { ok = false, error = "raw-combined-erase-detail" },
    storeHandler = function(scope, secret, callback)
      storeCalls[#storeCalls + 1] = { scope = scope, secret = secret, callback = callback }
      return true
    end,
  })
  h.controller:start()
  h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=combined-old-cookie" })
  h.controller:logout()
  local eraseWarning = h.controller:getState().storage_warning
  assertTrue(eraseWarning ~= nil and eraseWarning ~= "", "failed erase warning present")

  assertTrue(h.controller:login("combined-replacement-secret"), "replacement starts with failed erase guard")
  h.loginCalls[2].callback({ outcome = "success", cookie = "auth_token=combined-replacement-cookie" })
  assertEqual(h.controller:getState().storage_warning, eraseWarning, "pending replacement preserves erase warning")
  assertEqual(#storeCalls, 1, "replacement save pending")
  storeCalls[1].callback({ ok = false, error = "raw-combined-save-detail" })
  local combined = h.controller:getState()
  assertEqual(combined.storage_status, "failed", "failed replacement save remains failed")
  assertTrue(contains(combined.storage_warning, "remove the remembered password"), "failed save preserves erase warning")
  assertTrue(contains(combined.storage_warning, "save password"), "failed save includes save warning")
  assertTrue(not contains(combined.storage_warning, "raw-combined"), "combined warning has no adapter detail")

  local loadsBefore = #h.secretStoreCalls.load
  h.controller:onConfigChanged()
  local reloaded = h.controller:getState()
  assertEqual(#h.secretStoreCalls.load, loadsBefore, "combined guard blocks reload auto-load")
  assertEqual(reloaded.status, "connecting", "combined guard reload preserves the replacement login")
  assertEqual(h.loginCalls[3].password, "combined-replacement-secret", "reload reuses replacement password")
  assertTrue(contains(reloaded.storage_warning, "remove the remembered password"), "reload preserves erase warning")
  assertTrue(contains(reloaded.storage_warning, "save password"), "reload preserves save warning")
  h.loginCalls[3].callback({ outcome = "success", cookie = "auth_token=combined-reload-cookie" })
  assertEqual(h.controller:getState().status, "connected", "preserved replacement reload connects")
  assertTrue(contains(h.controller:getState().storage_warning, "save password"),
    "failed replacement save remains visible after reload")

  assertTrue(h.controller:login("combined-replacement-retry"), "replacement retry starts")
  h.loginCalls[4].callback({ outcome = "success", cookie = "auth_token=combined-retry-cookie" })
  assertEqual(#storeCalls, 2, "retry save runs")
  storeCalls[2].callback({ ok = true })
  local final = h.controller:getState()
  assertEqual(final.status, "connected", "retry replacement connects")
  assertEqual(final.storage_status, "saved", "successful replacement save settles")
  assertEqual(final.storage_warning, nil, "successful replacement clears combined warning")
  assertSecretsAbsent(h.emits, {
    "combined-old-secret", "combined-replacement-secret",
    "auth_token=combined-old-cookie", "auth_token=combined-replacement-cookie",
    "auth_token=combined-reload-cookie", "auth_token=combined-retry-cookie",
    "raw-combined-erase-detail", "raw-combined-save-detail",
  }, "combined warning emits")
end

-- 21u. Tombstone checks distinguish confirmed absence from unreadable/unavailable and fail closed.
do
  local A = "http://a.example:20128"
  local files = {}
  local dataDir = "/data/observer-unreadable-tombstone-test"
  local seed = newHarness({
    config = config({ remember_password = true, base_url = A }),
    files = files,
    dataDir = dataDir,
    loadResult = { ok = true, secret = "unreadable-old-secret" },
    eraseHandler = function(scope, callback) return true end,
  })
  seed.controller:start()
  seed.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=unreadable-seed-cookie" })
  seed.controller:logout()
  local tombstonePath = nil
  for path in pairs(files) do
    if path:find(".erase-pending-", 1, true) then tombstonePath = path end
  end
  assertTrue(tombstonePath ~= nil, "seed tombstone exists")

  local unreadable = newHarness({
    config = config({ remember_password = true, base_url = A }),
    files = files,
    dataDir = dataDir,
    readFile = function(path)
      if path == tombstonePath then return nil, "permission denied" end
      if files[path] == nil then return nil, "not found" end
      return files[path]
    end,
    fileExists = function(path) return files[path] ~= nil end,
    loadResult = { ok = true, secret = "unreadable-old-secret" },
  })
  unreadable.controller:start()
  assertEqual(#unreadable.secretStoreCalls.load, 0, "existing-but-unreadable tombstone fails closed")
  assertEqual(#unreadable.loginCalls, 0, "unreadable tombstone blocks stale auto-login")
  assertEqual(unreadable.controller:getState().status, "unconfigured", "unreadable tombstone requires explicit password")
  assertTrue(unreadable.controller:getState().storage_warning ~= nil, "unreadable tombstone surfaces warning")

  local readErrorFiles = {}
  local readError = newHarness({
    config = config({ remember_password = true, base_url = A }),
    files = readErrorFiles,
    dataDir = dataDir,
    readFile = function(path) error("raw-read-error-detail") end,
    fileExists = function(path) return false end,
    loadResult = { ok = true, secret = "read-error-old-secret" },
  })
  readError.controller:start()
  assertEqual(#readError.secretStoreCalls.load, 0, "tombstone read error fails closed")
  assertEqual(readError.controller:getState().status, "unconfigured", "tombstone read error requires explicit password")
  assertTrue(readError.controller:getState().storage_warning ~= nil, "tombstone read error surfaces warning")
  assertTrue(not contains(readError.controller:getState().storage_warning, "raw-read-error-detail"), "read error detail not shown")

  local unavailableFiles = {}
  local unavailable = newHarness({
    config = config({ remember_password = true, base_url = A }),
    files = unavailableFiles,
    dataDir = dataDir,
    fileExists = function(path) return nil end,
    loadResult = { ok = true, secret = "unavailable-old-secret" },
  })
  unavailable.controller:start()
  assertEqual(#unavailable.secretStoreCalls.load, 0, "unavailable tombstone stat fails closed")
  assertEqual(unavailable.controller:getState().status, "unconfigured", "unavailable tombstone stat requires explicit password")
  assertTrue(unavailable.controller:getState().storage_warning ~= nil, "unavailable tombstone stat surfaces warning")

  local confirmedFiles = {}
  local confirmedAbsent = newHarness({
    config = config({ remember_password = true, base_url = A }),
    files = confirmedFiles,
    dataDir = dataDir,
    fileExists = function(path) return false end,
    loadResult = { ok = true, secret = "confirmed-absent-secret" },
  })
  confirmedAbsent.controller:start()
  assertEqual(#confirmedAbsent.secretStoreCalls.load, 1, "confirmed absent tombstone permits normal lookup")
  assertEqual(#confirmedAbsent.loginCalls, 1, "confirmed absent tombstone permits remembered login")
  assertEqual(confirmedAbsent.loginCalls[1].password, "confirmed-absent-secret", "confirmed absence uses stored credential")

  -- clearFailedErase must not clear when unreadable tombstone cannot be confirmed removed.
  local clearFiles = {}
  local clearPath = nil
  do
    local seed2 = newHarness({
      config = config({ remember_password = true, base_url = A }),
      files = clearFiles,
      dataDir = dataDir,
      loadResult = { ok = true, secret = "clear-unreadable-old-secret" },
      eraseHandler = function(scope, callback) return true end,
    })
    seed2.controller:start()
    seed2.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=clear-unreadable-seed-cookie" })
    seed2.controller:logout()
    for path in pairs(clearFiles) do
      if path:find(".erase-pending-", 1, true) then clearPath = path end
    end
  end
  assertTrue(clearPath ~= nil, "clear guard setup tombstone exists")
  local clearUnreadable = newHarness({
    config = config({ remember_password = true, base_url = A }),
    files = clearFiles,
    dataDir = dataDir,
    readFile = function(path)
      if path == clearPath then return nil, "permission denied" end
      if clearFiles[path] == nil then return nil, "not found" end
      return clearFiles[path]
    end,
    fileExists = function(path)
      if path == clearPath then return true end
      return clearFiles[path] ~= nil
    end,
    removeFile = function(path)
      if path == clearPath then return true end
      clearFiles[path] = nil
      return true
    end,
    storeHandler = function(scope, secret, callback)
      callback({ ok = true })
      return true
    end,
  })
  clearUnreadable.controller:start()
  assertEqual(#clearUnreadable.secretStoreCalls.load, 0, "unreadable tombstone blocks start before replacement")
  assertTrue(clearUnreadable.controller:login("clear-unreadable-new-secret"), "replacement starts from guarded state")
  clearUnreadable.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=clear-unreadable-new-cookie" })
  assertEqual(clearUnreadable.controller:getState().storage_status, "failed", "unconfirmed tombstone removal keeps failed guard")
  assertTrue(clearUnreadable.controller:getState().storage_warning ~= nil, "unconfirmed tombstone removal keeps warning")
  clearUnreadable.controller:onConfigChanged()
  assertEqual(#clearUnreadable.secretStoreCalls.load, 0, "unconfirmed tombstone removal still blocks reload lookup")
  assertEqual(clearUnreadable.controller:getState().status, "connecting", "unconfirmed removal preserves replacement login")
  assertEqual(clearUnreadable.loginCalls[2].password, "clear-unreadable-new-secret", "reload reuses replacement credential")
end

-- 21v. Ordinary failed save does not claim an erase warning; guarded failed save still combines.
do
  local h = newHarness({
    config = config({ remember_password = true }),
    loadResult = { ok = true, secret = nil },
    storeHandler = function(scope, secret, callback)
      callback({ ok = false, error = "raw-ordinary-save-detail" })
      return true
    end,
  })
  h.controller:start()
  assertTrue(h.controller:login("ordinary-save-secret"), "ordinary save login starts")
  h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=ordinary-save-cookie" })
  local state = h.controller:getState()
  assertEqual(state.storage_status, "failed", "ordinary save failure classified")
  assertTrue(contains(state.storage_warning, "save password"), "ordinary save warning shown")
  assertTrue(not contains(state.storage_warning, "remove the remembered password"),
    "ordinary save failure does not claim erase warning")
  assertTrue(not contains(state.storage_warning, "raw-ordinary-save-detail"), "ordinary save detail not shown")
  assertSecretsAbsent(h.emits, { "ordinary-save-secret", "auth_token=ordinary-save-cookie", "raw-ordinary-save-detail" }, "ordinary save warning emits")
end

-- 21w. Guarded erase warning survives replacement login transport failure until success.
do
  local A = "http://a.example:20128"
  local storeCalls = {}
  local h = newHarness({
    config = config({ remember_password = true, base_url = A }),
    loadResult = { ok = true, secret = "guarded-transport-old-secret" },
    eraseResult = { ok = false, error = "raw-guarded-transport-erase" },
    storeHandler = function(scope, secret, callback)
      storeCalls[#storeCalls + 1] = { scope = scope, secret = secret, callback = callback }
      return true
    end,
  })
  h.controller:start()
  h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=guarded-transport-old-cookie" })
  h.controller:logout()
  local guardedWarning = h.controller:getState().storage_warning
  assertTrue(guardedWarning ~= nil and guardedWarning ~= "", "guarded warning exists after failed erase")
  assertTrue(contains(guardedWarning, "remove the remembered password"), "guarded warning is erase warning")

  assertTrue(h.controller:login("guarded-transport-new-secret"), "guarded replacement login starts")
  assertEqual(h.controller:getState().storage_warning, guardedWarning, "replacement login keeps guarded warning while connecting")
  h.loginCalls[2].callback({ outcome = "connection_error", reason = "Unable to reach 9Router" })
  local failed = h.controller:getState()
  assertEqual(failed.status, "connection_error", "replacement transport failure state")
  assertTrue(failed.storage_warning ~= nil and failed.storage_warning ~= "", "transport failure keeps guarded warning visible")
  assertTrue(contains(failed.storage_warning, "remove the remembered password"), "transport failure keeps erase warning")
  assertTrue(not contains(failed.storage_warning, "raw-guarded-transport-erase"), "transport failure warning has no detail")

  h.setNow(103)
  h.controller:tick()
  assertEqual(#h.loginCalls, 3, "guarded replacement retries after backoff")
  assertEqual(h.loginCalls[3].password, "guarded-transport-new-secret", "retry keeps replacement password")
  assertTrue(h.controller:getState().storage_warning ~= nil, "guarded warning remains during retry")
  h.loginCalls[3].callback({ outcome = "success", cookie = "auth_token=guarded-transport-new-cookie" })
  assertEqual(#storeCalls, 1, "successful guarded replacement saves credential")
  assertEqual(storeCalls[1].secret, "guarded-transport-new-secret", "guarded replacement saves new password")
  assertTrue(contains(h.controller:getState().storage_warning, "remove the remembered password"),
    "guarded warning stays until replacement store succeeds")
  storeCalls[1].callback({ ok = true })
  local final = h.controller:getState()
  assertEqual(final.status, "connected", "guarded replacement connects")
  assertEqual(final.storage_status, "saved", "guarded replacement store settles")
  assertEqual(final.storage_warning, nil, "successful replacement store clears guarded warning")
  assertSecretsAbsent(h.emits, {
    "guarded-transport-old-secret", "guarded-transport-new-secret",
    "auth_token=guarded-transport-old-cookie", "auth_token=guarded-transport-new-cookie",
    "raw-guarded-transport-erase",
  }, "guarded transport replacement emits")
end

-- 22. Server changes retry when unreachable, stop on rejection, and never follow redirects.
do
  local function changedServer(loadSecret)
    local settings = config({ remember_password = true, base_url = "http://first.example:20128" })
    local h = newHarness({
      config = settings,
      loadHandler = function(scope, callback)
        if scope == "http://first.example:20128" then
          callback({ ok = true, secret = loadSecret })
        else
          callback({ ok = true, secret = nil })
        end
        return true
      end,
    })
    h.controller:start()
    h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=first-cookie" })
    settings.base_url = "https://second.example:20128"
    h.controller:onConfigChanged()
    return h, settings
  end

  local retrying = changedServer("remembered-for-new-server")
  assertEqual(retrying.controller:getState().status, "connecting", "second server login started")
  retrying.loginCalls[2].callback({ outcome = "connection_error", reason = "Unable to reach 9Router" })
  assertEqual(retrying.controller:getState().status, "connection_error", "unreachable new server is a connection problem")
  retrying.setNow(220)
  retrying.controller:tick()
  assertEqual(#retrying.loginCalls, 3, "new server attempt retried automatically")
  assertEqual(retrying.loginCalls[3].base_url, "https://second.example:20128", "retry stays on new configured server")
  assertEqual(retrying.loginCalls[3].password, "remembered-for-new-server", "retry uses current remembered password")
  retrying.loginCalls[3].callback({ outcome = "success", cookie = "auth_token=second-cookie" })
  assertEqual(retrying.controller:getState().status, "connected", "new server connects after retry")

  local rejected = changedServer("stale-password")
  rejected.loginCalls[2].callback({ outcome = "rejected", reason = "Password rejected" })
  assertEqual(rejected.controller:getState().status, "authentication_required", "new server rejection asks for new password")
  assertEqual(rejected.controller:getState().reason, "Password rejected", "new server rejection reason shown")
  assertEqual(#rejected.secretStoreCalls.erase, 0, "rejected carried password does not touch either server's stored scope")
  rejected.setNow(500)
  rejected.controller:tick()
  rejected.controller:handleSessionRejected("Session expired")
  assertEqual(#rejected.loginCalls, 2, "rejected new server password is not resubmitted or restored")
  assertEqual(rejected.controller:getState().reason, "Password rejected", "rejection reason is preserved")

  local redirected = changedServer("redirect-password")
  redirected.loginCalls[2].callback({ outcome = "connection_error", reason = "9Router redirected the login request" })
  assertEqual(redirected.controller:getState().status, "connection_error", "redirect is not treated as login success")
  redirected.setNow(220)
  redirected.controller:tick()
  assertEqual(redirected.loginCalls[3].base_url, "https://second.example:20128", "retry never follows redirect location")
  assertEqual(redirected.loginCalls[3].password, "redirect-password", "redirect retry uses only configured server")
  redirected.loginCalls[3].callback({ outcome = "success", cookie = "auth_token=redirect-retry-cookie" })
  assertSecretsAbsent(redirected.emits, { "redirect-password", "redirect-retry-cookie" }, "redirect server change state")
end

-- 23. CLI-token connectivity failures retry automatically; rejected tokens do not.
do
  local files = {
    ["/cli/machine-id"] = "observer-machine",
    ["/cli/auth/cli-secret"] = "local-cli-secret",
  }
  local h = newHarness({
    config = config({ auth_mode = "cli_token", cli_token_path = "/cli" }),
    files = files,
  })
  h.controller:start()
  assertEqual(#h.httpCalls, 1, "initial CLI probe started")
  h.httpCalls[1].callback({ ok = false, status = 0 })
  assertEqual(h.controller:getState().status, "connection_error", "CLI outage stays connection problem")
  h.controller:tick()
  assertEqual(#h.httpCalls, 1, "same-time CLI tick does not retry")
  h.setNow(220)
  h.controller:tick()
  assertEqual(#h.httpCalls, 2, "CLI probe retries after backoff")
  assertEqual(h.controller:getState().status, "connecting", "CLI retry reports connecting")
  h.httpCalls[2].callback({ ok = true, status = 200, body = "{}" })
  assertEqual(h.controller:getState().status, "connected", "CLI retry recovers")
  h.setNow(400)
  h.controller:tick()
  assertEqual(#h.httpCalls, 2, "connected CLI probe is not retried")

  local rejected = newHarness({
    config = config({ auth_mode = "cli_token", cli_token_path = "/cli" }),
    files = files,
  })
  rejected.controller:start()
  rejected.httpCalls[1].callback({ ok = true, status = 401 })
  assertEqual(rejected.controller:getState().status, "authentication_required", "CLI rejection requires action")
  rejected.setNow(500)
  rejected.controller:tick()
  assertEqual(#rejected.httpCalls, 1, "rejected CLI token is never retried automatically")
end

-- 24. Manual retry immediately retries the current credential after connectivity failure.
do
  local stored = "old-stored-retry-secret"
  local h = newHarness({
    config = config({ remember_password = true }),
    loadResult = { ok = true, secret = stored },
  })
  h.controller:start()
  h.loginCalls[1].callback({ outcome = "connection_error", reason = "Unable to reach 9Router" })
  assertEqual(h.controller:getState().status, "connection_error", "startup stored login offline")
  h.controller:retry()
  assertEqual(#h.loginCalls, 2, "manual retry starts immediately without waiting for backoff")
  assertEqual(h.loginCalls[2].password, stored, "manual retry uses remembered password")
  assertEqual(#h.secretStoreCalls.load, 1, "manual retry does not reload secret store")
  h.loginCalls[2].callback({ outcome = "connection_error", reason = "Unable to reach 9Router" })

  assertEqual(h.controller:login("replacement-retry-secret"), true, "replacement password accepted after connectivity failure")
  assertEqual(h.loginCalls[3].password, "replacement-retry-secret", "replacement submitted")
  h.loginCalls[3].callback({ outcome = "connection_error", reason = "Unable to reach 9Router" })
  h.controller:retry()
  assertEqual(#h.loginCalls, 4, "manual retry starts after replacement connectivity failure")
  assertEqual(h.loginCalls[4].password, "replacement-retry-secret", "manual retry keeps replacement, not old password")
  h.loginCalls[4].callback({ outcome = "success", cookie = "auth_token=retry-cookie" })
  assertEqual(h.controller:getState().status, "connected", "manual retry connects")
  assertSecretsAbsent(h.emits, { stored, "replacement-retry-secret", "retry-cookie" }, "manual retry state")
end

-- 25. Stalled authentication requests are bounded by a watchdog, replaced with
-- paced retries, and late responses from superseded attempts are ignored.
do
  local h = newHarness({ config = config({ remember_password = false }), now = 100 })
  h.controller:start()
  assertTrue(h.controller:login("stalled-login-secret"), "login accepted")
  assertEqual(#h.loginCalls, 1, "login request started")
  local firstCallback = h.loginCalls[1].callback
  h.setNow(135)
  h.controller:tick()
  assertEqual(h.controller:getState().status, "connecting", "login watchdog deadline is inclusive")
  assertEqual(#h.loginCalls, 1, "login at deadline is still in flight")
  h.setNow(136)
  h.controller:tick()
  local timedOut = h.controller:getState()
  assertEqual(timedOut.status, "connection_error", "stalled login becomes connection error")
  assertTrue(contains(timedOut.reason, "timed out"), "stalled login reason mentions timeout")
  assertEqual(#h.loginCalls, 1, "watchdog waits paced retry after timeout")
  h.setNow(138)
  h.controller:tick()
  assertEqual(#h.loginCalls, 2, "stalled login retried after initial backoff")
  assertEqual(h.loginCalls[2].password, "stalled-login-secret", "retry uses current password")
  firstCallback({ outcome = "success", cookie = "auth_token=late-old-cookie" })
  assertEqual(h.controller:getState().status, "connecting", "late superseded login response ignored")
  h.loginCalls[2].callback({ outcome = "success", cookie = "auth_token=recovered-login-cookie" })
  assertEqual(h.controller:getState().status, "connected", "retry recovers login")
  assertSecretsAbsent(h.emits, { "stalled-login-secret", "late-old-cookie", "recovered-login-cookie" }, "stalled login emits")

  local files = {
    ["/cli/machine-id"] = "observer-machine",
    ["/cli/auth/cli-secret"] = "local-cli-secret",
  }
  local cli = newHarness({
    config = config({ auth_mode = "cli_token", cli_token_path = "/cli", remember_password = false }),
    files = files,
    now = 100,
  })
  cli.controller:start()
  assertEqual(#cli.httpCalls, 1, "CLI probe started")
  local firstProbe = cli.httpCalls[1].callback
  cli.setNow(135)
  cli.controller:tick()
  assertEqual(cli.controller:getState().status, "connecting", "CLI watchdog deadline is inclusive")
  cli.setNow(136)
  cli.controller:tick()
  local cliTimedOut = cli.controller:getState()
  assertEqual(cliTimedOut.status, "connection_error", "stalled CLI probe becomes connection error")
  assertTrue(contains(cliTimedOut.reason, "timed out"), "stalled CLI probe reason mentions timeout")
  assertEqual(#cli.httpCalls, 1, "stalled CLI probe waits paced retry")
  cli.setNow(138)
  cli.controller:tick()
  assertEqual(#cli.httpCalls, 2, "stalled CLI probe retried after initial backoff")
  firstProbe({ ok = true, status = 200, body = "{}" })
  assertEqual(cli.controller:getState().status, "connecting", "late superseded CLI probe response ignored")
  cli.httpCalls[2].callback({ ok = true, status = 200, body = "{}" })
  assertEqual(cli.controller:getState().status, "connected", "CLI probe retry connects")

  -- A user refresh restarts a stuck auth request immediately.
  local manual = newHarness({ config = config({ remember_password = false }), now = 200 })
  manual.controller:start()
  manual.controller:login("manual-stalled-secret")
  assertEqual(#manual.loginCalls, 1, "manual stalled login started")
  assertTrue(manual.controller:refresh(), "refresh accepted while connecting")
  assertEqual(#manual.loginCalls, 2, "refresh restarts stuck login immediately")
  manual.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=manual-old-cookie" })
  assertEqual(manual.controller:getState().status, "connecting", "old login ignored after manual refresh")
  manual.loginCalls[2].callback({ outcome = "success", cookie = "auth_token=manual-new-cookie" })
  assertEqual(manual.controller:getState().status, "connected", "manual refreshed login connects")
end

-- 26. Failed remembered-password lookups retry with paced backoff and recover
-- when the secret store becomes available after cold boot.
do
  local A = "http://a.example:20128"
  local loadCalls = {}
  local attempt = 0
  local h = newHarness({
    config = config({ remember_password = true, base_url = A }),
    now = 100,
    loadHandler = function(scope, callback)
      attempt = attempt + 1
      loadCalls[#loadCalls + 1] = { scope = scope }
      if attempt < 7 then
        callback({ ok = false, error = "raw-cold-boot-keyring-detail" })
      else
        callback({ ok = true, secret = "cold-boot-remembered-secret" })
      end
      return true
    end,
  })
  h.controller:start()
  assertEqual(#loadCalls, 1, "cold boot attempts remembered lookup once")
  local initial = h.controller:getState()
  assertEqual(initial.status, "storage_error", "failed lookup initially reports storage state")
  assertEqual(initial.reason, "Waiting for the system secret store", "failed lookup explains retry wait")
  assertEqual(initial.storage_status, "failed", "failed lookup is classified")
  assertTrue(contains(initial.storage_warning, "read the remembered password"), "read warning is visible")
  assertEqual(#h.loginCalls, 0, "failed lookup does not submit credentials")

  local retryTimes = { 102, 106, 114, 130, 150, 170 }
  local lastAttempt = 100
  for index, retryAt in ipairs(retryTimes) do
    h.setNow(retryAt - 1)
    h.controller:tick()
    assertEqual(#loadCalls, index, "lookup retry waits for backoff before " .. tostring(retryAt))
    h.setNow(retryAt)
    h.controller:tick()
    assertEqual(#loadCalls, index + 1, "lookup retries at paced deadline " .. tostring(retryAt))
    assertEqual(loadCalls[index + 1].scope, A, "lookup retry stays scoped to configured server")
    if index < #retryTimes then
      local failed = h.controller:getState()
      assertEqual(failed.status, "storage_error", "failed retry remains a storage state")
      assertTrue(contains(failed.storage_warning, "read the remembered password"), "warning persists after failed retry")
      assertEqual(failed.storage_status, "failed", "failed retry remains classified")
    else
      lastAttempt = h.controller:getState().updated_at
    end
  end
  assertEqual(#h.loginCalls, 1, "recovered remembered credential starts login")
  assertEqual(h.loginCalls[1].password, "cold-boot-remembered-secret", "recovered password used")
  assertEqual(h.controller:getState().status, "connecting", "recovered login reports connecting")
  assertEqual(h.controller:getState().storage_warning, nil, "recovered lookup clears read warning")
  h.setNow(lastAttempt + 1)
  h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=cold-boot-cookie" })
  local connected = h.controller:getState()
  assertEqual(connected.status, "connected", "recovered remembered login connects")
  assertEqual(connected.remembered, true, "recovered credential is remembered")
  assertEqual(connected.storage_status, "saved", "recovered credential remains saved")
  assertEqual(connected.storage_warning, nil, "recovered connection has no warning")
  h.setNow(lastAttempt + 30)
  h.controller:tick()
  assertEqual(#loadCalls, 7, "connected session stops lookup retries")
  assertSecretsAbsent(h.emits, {
    "cold-boot-remembered-secret", "auth_token=cold-boot-cookie", "raw-cold-boot-keyring-detail",
  }, "cold boot lookup retry emits")
end

-- 27. A manual login cancels a pending failed-lookup retry.
do
  local h = newHarness({
    config = config({ remember_password = true }),
    now = 100,
    loadResult = { ok = false, error = "unavailable" },
  })
  h.controller:start()
  assertTrue(contains(h.controller:getState().storage_warning, "read the remembered password"), "lookup failure warns")
  assertTrue(h.controller:login("manual-cancel-secret"), "manual login starts after lookup failure")
  h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=manual-cancel-cookie" })
  assertEqual(h.controller:getState().status, "connected", "manual login connects")
  h.setNow(200)
  h.controller:tick()
  assertEqual(#h.secretStoreCalls.load, 1, "manual login cancels pending lookup retry")
  assertEqual(h.controller:getState().status, "connected", "cancelled lookup retry does not disturb session")
  assertSecretsAbsent(h.emits, { "manual-cancel-secret", "auth_token=manual-cancel-cookie" }, "manual cancel emits")
end

-- 28. Lost remembered-lookup timeouts preserve paced backoff across retries.
do
  local A = "http://a.example:20128"
  local loadCalls = {}
  local h = newHarness({
    config = config({ remember_password = true, base_url = A }),
    now = 100,
    loadHandler = function(scope, callback)
      loadCalls[#loadCalls + 1] = { scope = scope, callback = callback }
      return true
    end,
  })
  h.controller:start()
  assertEqual(#loadCalls, 1, "initial lookup starts")
  h.setNow(113)
  h.controller:tick()
  assertEqual(h.controller:getState().status, "storage_error", "first lost lookup times out")
  assertTrue(contains(h.controller:getState().reason or "", "Remembered password lookup timed out"), "timeout reason")
  h.setNow(114)
  h.controller:tick()
  assertEqual(#loadCalls, 1, "first lookup retry waits for initial backoff")
  h.setNow(115)
  h.controller:tick()
  assertEqual(#loadCalls, 2, "second lookup starts after 2s backoff")
  h.setNow(128)
  h.controller:tick()
  assertEqual(h.controller:getState().status, "storage_error", "second lost lookup times out")
  h.setNow(130)
  h.controller:tick()
  assertEqual(#loadCalls, 2, "backoff after second timeout is 4s, not reset to 2s")
  assertEqual(h.controller:getState().status, "storage_error", "second timeout stays in storage error")
  h.setNow(131)
  h.controller:tick()
  assertEqual(#loadCalls, 2, "backoff still waits at 3s")
  assertEqual(h.controller:getState().status, "storage_error", "backoff deadline remains 4s")
  h.setNow(132)
  h.controller:tick()
  assertEqual(#loadCalls, 2, "retry waits for physical capacity at paced deadline")
  assertEqual(h.controller:getState().status, "connecting", "retry enters waiting state at 4s deadline")
  loadCalls[1].callback({ ok = true, secret = "late-timeout-stale-secret" })
  assertEqual(#loadCalls, 3, "late callback frees slot for the queued lookup")
  assertEqual(#h.loginCalls, 0, "late stale lookup result is never submitted")
  assertSecretsAbsent(h.emits, { "late-timeout-stale-secret" }, "lost timeout backoff emits")
end

-- 29. The reserved manual-login slot is itself bounded and frees on a late callback.
do
  local A = "http://a.example:20128"
  local loadCalls = {}
  local h = newHarness({
    config = config({ remember_password = true, base_url = A }),
    now = 100,
    loadHandler = function(scope, callback)
      loadCalls[#loadCalls + 1] = { scope = scope, callback = callback }
      return true
    end,
  })
  h.controller:start()
  h.setNow(113)
  h.controller:tick()
  h.setNow(115)
  h.controller:tick()
  h.setNow(128)
  h.controller:tick()
  assertEqual(#loadCalls, 2, "two lookups occupy the normal auth cap")
  h.setNow(129)
  h.controller:tick()
  assertTrue(h.controller:login("first-manual-secret"), "first manual login accepted")
  assertEqual(#h.loginCalls, 1, "manual login starts in reserved slot")
  h.setNow(165)
  h.controller:tick()
  assertEqual(h.controller:getState().status, "connection_error", "lost manual login times out")
  assertTrue(contains(h.controller:getState().reason or "", "Login request timed out"), "manual login timeout reason")
  assertTrue(h.controller:login("second-manual-secret"), "replacement manual login accepted after timeout")
  assertEqual(#h.loginCalls, 1, "lost manual callback keeps reserved slot occupied")
  assertEqual(h.controller:getState().status, "connecting", "replacement manual login waits")
  assertEqual(h.controller:getState().reason, "Waiting to retry sign in", "waiting state is reported")
  h.setNow(200)
  h.controller:tick()
  h.controller:refresh()
  h.controller:tick()
  assertEqual(#h.loginCalls, 1, "ticks and refresh cannot bypass the three-operation bound")
  assertEqual(#loadCalls, 2, "ticks and refresh launch no extra lookup or login work")
  h.loginCalls[1].callback({ outcome = "connection_error", reason = "Unable to reach 9Router" })
  assertEqual(#h.loginCalls, 2, "late callback frees reserved slot for pending manual login")
  assertEqual(h.loginCalls[2].password, "second-manual-secret", "pending manual login uses newest password")
  assertEqual(h.controller:getState().status, "connecting", "pending manual login reports connecting")
  assertEqual(h.controller:getState().reason, "Signing in", "pending manual login starts after slot release")
  assertSecretsAbsent(h.emits, { "first-manual-secret", "second-manual-secret" }, "reserved manual slot emits")
end

-- 30. Transient keyring failures are storage states, not fresh setup.
do
  local calls = 0
  local h = newHarness({
    config = config({ remember_password = true }),
    now = 100,
    loadHandler = function(scope, callback)
      calls = calls + 1
      if calls < 3 then
        callback({ ok = false, error = "unavailable" })
      else
        callback({ ok = true, secret = "storage-state-recovered-secret" })
      end
      return true
    end,
  })
  h.controller:start()
  local failed = h.controller:getState()
  assertEqual(failed.status, "storage_error", "failed remembered lookup is a storage state")
  assertEqual(failed.reason, "Waiting for the system secret store", "storage state explains retry wait")
  assertEqual(failed.storage_status, "failed", "failed remembered lookup is classified")
  assertTrue(contains(failed.storage_warning, "read the remembered password"), "read warning remains visible")
  h.setNow(102)
  h.controller:tick()
  assertEqual(h.controller:getState().status, "storage_error", "failed retry remains a storage state")
  h.setNow(106)
  h.controller:tick()
  assertEqual(h.controller:getState().status, "connecting", "successful lookup moves to connecting")
  assertEqual(h.controller:getState().storage_warning, nil, "recovery clears read warning")
  assertEqual(h.loginCalls[1].password, "storage-state-recovered-secret", "recovered secret is used")
  assertEqual(#h.loginCalls, 1, "recovered lookup starts login once")
end

do
  local loadCall = nil
  local h = newHarness({
    config = config({ remember_password = true }),
    now = 100,
    loadHandler = function(scope, callback)
      loadCall = callback
      return true
    end,
  })
  h.controller:start()
  assertEqual(h.controller:getState().status, "connecting", "lost lookup starts connecting")
  h.setNow(113)
  h.controller:tick()
  assertEqual(h.controller:getState().status, "storage_error", "timed-out remembered lookup is a storage state")
  assertEqual(h.controller:getState().reason, "Remembered password lookup timed out", "timeout reason remains")
  assertTrue(loadCall ~= nil, "lookup callback remained pending")
end

do
  local h = newHarness({
    config = config({ remember_password = true }),
    loadResult = { ok = true, secret = nil },
  })
  h.controller:start()
  assertEqual(h.controller:getState().status, "unconfigured", "missing remembered entry remains fresh setup")
  assertEqual(h.controller:getState().storage_warning, nil, "missing remembered entry has no warning")
end

do
  local calls = 0
  local h = newHarness({
    config = config({ remember_password = true }),
    now = 100,
    loadHandler = function(scope, callback)
      calls = calls + 1
      if calls == 1 then callback({ ok = false, error = "unavailable" }) end
      return true
    end,
  })
  h.controller:start()
  assertEqual(h.controller:getState().status, "storage_error", "lookup failure before resume")
  h.setNow(101)
  h.controller:onResume()
  assertEqual(calls, 2, "resume retries storage lookup immediately")
  assertEqual(h.controller:getState().status, "connecting", "resume retry reports connecting")

  local wallCalls = 0
  local w = newHarness({
    config = config({ remember_password = true }),
    now = 100,
    loadHandler = function(scope, callback)
      wallCalls = wallCalls + 1
      if wallCalls == 1 then callback({ ok = false, error = "unavailable" }) end
      return true
    end,
  })
  w.controller:start()
  assertEqual(w.controller:getState().status, "storage_error", "lookup failure before wall-clock wake")
  w.setNow(200)
  w.controller:update()
  assertEqual(wallCalls, 2, "wall-clock wake retries storage lookup immediately")
  assertEqual(w.controller:getState().status, "connecting", "wake retry reports connecting")
end

-- 31. Same-server reinit preserves a replacement credential, and a failed
-- replacement save guards the superseded keyring entry durably across recreation.
do
  local A = "http://a.example:20128"
  local dataDir = "/data/observer-superseded-test"
  local files = {}
  local stored = { [A] = "superseded-old-keyring-secret" }

  local function markerPaths()
    local paths = {}
    for path, content in pairs(files) do
      if path:find(".superseded-", 1, true) then
        paths[#paths + 1] = { path = path, content = content }
      end
    end
    return paths
  end

  local function makeHarness(options)
    options = options or {}
    local loadCalls, storeCalls, eraseCalls = {}, {}, {}
    local h = newHarness({
      config = config({ remember_password = true, base_url = A, refresh_seconds = 5 }),
      files = files,
      dataDir = dataDir,
      writeFile = options.writeFile,
      removeFile = options.removeFile,
      readFile = options.readFile,
      fileExists = options.fileExists,
      loadHandler = function(scope, callback)
        loadCalls[#loadCalls + 1] = { scope = scope }
        callback({ ok = true, secret = stored[scope] })
        return true
      end,
      storeHandler = function(scope, secret, callback)
        storeCalls[#storeCalls + 1] = { scope = scope, secret = secret, callback = callback }
        if options.storeHandler then return options.storeHandler(scope, secret, callback) end
        stored[scope] = secret
        callback({ ok = true })
        return true
      end,
      eraseHandler = function(scope, callback)
        eraseCalls[#eraseCalls + 1] = { scope = scope, callback = callback }
        stored[scope] = nil
        callback({ ok = true })
        return true
      end,
    })
    h.loadCalls = loadCalls
    h.storeCalls = storeCalls
    h.eraseCalls = eraseCalls
    return h
  end

  local first = makeHarness({
    storeHandler = function(scope, secret, callback)
      if secret == "superseded-replacement-secret" then
        callback({ ok = false, error = "raw-superseded-save-secret-detail" })
        return true
      end
      stored[scope] = secret
      callback({ ok = true })
      return true
    end,
  })
  first.controller:start()
  first.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=superseded-old-cookie" })
  assertTrue(first.controller:login("superseded-replacement-secret"), "replacement login starts")
  first.loginCalls[2].callback({ outcome = "success", cookie = "auth_token=superseded-new-cookie" })
  local failed = first.controller:getState()
  assertEqual(failed.status, "connected", "failed replacement save keeps session usable")
  assertEqual(failed.storage_status, "failed", "failed replacement save classified")
  assertTrue(contains(failed.storage_warning, "save password"), "failed replacement save warns")
  assertTrue(not contains(failed.storage_warning, "raw-superseded-save-secret-detail"), "save detail not exposed")
  local markers = markerPaths()
  assertEqual(#markers, 1, "non-secret superseded marker written before replacement save failure")
  assertEqual(markers[1].content, "1", "superseded marker contains no secret")
  assertTrue(not markers[1].path:find("superseded-old-keyring-secret", 1, true), "marker path has no secret")
  assertTrue(not markers[1].path:find(A, 1, true), "marker path hashes server scope")

  first.settings.refresh_seconds = 30
  first.controller:onConfigChanged()
  assertEqual(#first.loadCalls, 1, "same-server reinit does not reload superseded keyring credential")
  assertEqual(#first.loginCalls, 3, "same-server reinit reuses preserved replacement credential")
  assertEqual(first.loginCalls[3].password, "superseded-replacement-secret", "replacement preserved on same-server reinit")
  first.loginCalls[3].callback({ outcome = "success", cookie = "auth_token=superseded-reinit-cookie" })
  local reinitialized = first.controller:getState()
  assertEqual(reinitialized.status, "connected", "preserved replacement reconnects")
  assertEqual(reinitialized.storage_status, "failed", "failed save remains visible after same-server reinit")
  assertTrue(contains(reinitialized.storage_warning, "save password"), "failed save warning persists after reinit")

  local restarted = makeHarness()
  restarted.controller:start()
  assertEqual(#restarted.loadCalls, 0, "recreation with failed replacement save does not load old keyring")
  assertEqual(#restarted.loginCalls, 0, "recreation does not auto-login with superseded credential")
  local blocked = restarted.controller:getState()
  assertEqual(blocked.status, "unconfigured", "superseded marker asks for explicit password")
  assertEqual(blocked.storage_status, "failed", "superseded marker reports failed storage")
  assertTrue(contains(blocked.storage_warning, "save password"), "superseded marker surfaces save warning")
  assertSecretsAbsent(first.emits, {
    "superseded-old-keyring-secret", "superseded-replacement-secret",
    "auth_token=superseded-old-cookie", "auth_token=superseded-new-cookie",
    "auth_token=superseded-reinit-cookie", "raw-superseded-save-secret-detail",
  }, "superseded same-server emits")
  assertSecretsAbsent(restarted.emits, { "superseded-old-keyring-secret", "superseded-replacement-secret" },
    "superseded restart emits")

  assertTrue(restarted.controller:login("superseded-corrected-secret"), "explicit replacement accepted from guard")
  restarted.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=superseded-corrected-cookie" })
  assertEqual(restarted.controller:getState().storage_status, "saved", "replacement save clears superseded guard")
  assertEqual(#markerPaths(), 0, "successful replacement removes superseded marker")
  local afterReplacement = makeHarness()
  afterReplacement.controller:start()
  assertEqual(#afterReplacement.loadCalls, 1, "recreation after replacement load resumes")
  assertEqual(afterReplacement.loginCalls[1].password, "superseded-corrected-secret",
    "recreation uses saved replacement credential")

  -- Pending replacement save keeps its queue placement and result across same-server reinit.
  local pendingCallback = nil
  local pending = makeHarness({
    storeHandler = function(_, _, callback)
      pendingCallback = callback
      return true
    end,
  })
  pending.controller:start()
  pending.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=pending-old-cookie" })
  assertTrue(pending.controller:login("superseded-pending-secret"), "pending replacement starts")
  pending.loginCalls[2].callback({ outcome = "success", cookie = "auth_token=pending-new-cookie" })
  assertEqual(#pending.storeCalls, 1, "pending replacement store started once")
  pending.controller:onConfigChanged()
  assertEqual(#pending.loadCalls, 1, "pending replacement same-server reinit skips keyring load")
  assertEqual(pending.loginCalls[3].password, "superseded-pending-secret", "pending replacement preserved")
  pending.loginCalls[3].callback({ outcome = "success", cookie = "auth_token=pending-reinit-cookie" })
  assertEqual(#pending.storeCalls, 1, "pending save is not duplicated or superseded by reinit")
  pendingCallback({ ok = true })
  local pendingSaved = pending.controller:getState()
  assertEqual(pendingSaved.storage_status, "saved", "pending replacement save still settles")
  assertEqual(pendingSaved.remembered, true, "pending replacement save records remembered")
  assertEqual(#markerPaths(), 0, "successful pending replacement clears marker")

  -- If marker persistence fails, the current run still fails closed in memory.
  stored[A] = "superseded-write-fail-old-secret"
  local attemptedWrites = {}
  local writeFail = makeHarness({
    writeFile = function(path, content)
      attemptedWrites[#attemptedWrites + 1] = { path = path, content = content }
      return false
    end,
    storeHandler = function(_, _, callback)
      callback({ ok = false, error = "raw-superseded-write-fail" })
      return true
    end,
  })
  writeFail.controller:start()
  writeFail.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=write-fail-old-cookie" })
  writeFail.controller:login("superseded-write-fail-new-secret")
  writeFail.loginCalls[2].callback({ outcome = "success", cookie = "auth_token=write-fail-new-cookie" })
  assertTrue(#attemptedWrites >= 1, "superseded marker write attempted before save")
  assertTrue(not attemptedWrites[1].path:find("superseded-write-fail-old-secret", 1, true),
    "failed marker write path has no secret")
  assertEqual(attemptedWrites[1].content, "1", "failed marker write has no secret")
  assertEqual(#markerPaths(), 0, "failed marker write leaves no durable marker")
  writeFail.settings.refresh_seconds = 40
  writeFail.controller:onConfigChanged()
  assertEqual(#writeFail.loadCalls, 1, "in-memory superseded guard blocks same-run keyring reload")
  assertEqual(writeFail.loginCalls[3].password, "superseded-write-fail-new-secret",
    "replacement preserved even when marker write fails")
  assertEqual(writeFail.controller:getState().storage_warning, nil,
    "confirmed old erasure clears stale save warning on recovery")
  assertSecretsAbsent(writeFail.emits, {
    "superseded-write-fail-old-secret", "superseded-write-fail-new-secret",
    "raw-superseded-write-fail", "auth_token=write-fail-old-cookie", "auth_token=write-fail-new-cookie",
  }, "superseded write failure emits")
end

-- 32. Login rate limiting preserves credentials and paces retries by server Retry-After.
do
  local remembered = "rate-limited-remembered-secret"
  local h = newHarness({
    config = config({ remember_password = true }),
    now = 100,
    loadResult = { ok = true, secret = remembered },
  })
  h.controller:start()
  assertEqual(h.loginCalls[1].password, remembered, "remembered login attempted")
  h.loginCalls[1].callback({
    outcome = "connection_error",
    reason = "Too many login attempts; try again later",
    rate_limited = true,
    retry_after = 30,
  })
  local limited = h.controller:getState()
  assertEqual(limited.status, "connection_error", "429 rate limit is a connection problem")
  assertTrue(not contains(limited.reason, "Password"), "429 is not reported as rejected credentials")
  assertEqual(#h.secretStoreCalls.erase, 0, "429 preserves the remembered stored credential")
  assertEqual(#h.secretStoreCalls.store, 0, "429 does not resave credentials")
  h.setNow(129)
  h.controller:tick()
  assertEqual(#h.loginCalls, 1, "retry waits for server Retry-After")
  h.setNow(130)
  h.controller:tick()
  assertEqual(#h.loginCalls, 2, "retry starts at server Retry-After deadline")
  assertEqual(h.loginCalls[2].password, remembered, "retry preserves the current credential")
  h.loginCalls[2].callback({ outcome = "success", cookie = "auth_token=rate-limited-cookie" })
  assertEqual(h.controller:getState().status, "connected", "rate-limit retry can connect")
  assertSecretsAbsent(h.emits, { remembered, "auth_token=rate-limited-cookie" }, "rate limit emits")

  -- An explicit replacement that encounters rate limiting remains the active
  -- credential instead of turning into a rejected-password prompt.
  local replacement = newHarness({ config = config({ remember_password = false }), now = 200 })
  replacement.controller:start()
  assertTrue(replacement.controller:login("rate-limited-replacement-secret"), "replacement starts")
  replacement.loginCalls[1].callback({
    outcome = "connection_error",
    reason = "Too many login attempts; try again later",
    rate_limited = true,
    retry_after = 5,
  })
  assertEqual(replacement.controller:getState().status, "connection_error",
    "replacement rate limit is a connection problem")
  replacement.setNow(205)
  replacement.controller:tick()
  assertEqual(#replacement.loginCalls, 2, "replacement retry honored Retry-After")
  assertEqual(replacement.loginCalls[2].password, "rate-limited-replacement-secret",
    "replacement credential preserved across rate limit")
  replacement.loginCalls[2].callback({ outcome = "success", cookie = "auth_token=rate-limited-replacement-cookie" })
  assertEqual(replacement.controller:getState().status, "connected", "replacement rate-limit retry connects")
end

-- 33. Accepting an explicit replacement marks the superseded stored-credential
-- guard before login and keeps it until a store or erase is confirmed.
do
  local A = "http://a.example:20128"
  local function markersIn(files)
    local out = {}
    for path, content in pairs(files) do
      if path:find(".superseded-", 1, true) then out[#out + 1] = { path = path, content = content } end
    end
    return out
  end
  local function sharedHarness(options)
    options = options or {}
    local files = options.files or {}
    local stored = options.stored or {}
    local loadCalls, storeCalls, eraseCalls = {}, {}, {}
    local h = newHarness({
      config = config({ remember_password = options.remember ~= false, base_url = A }),
      files = files,
      dataDir = options.dataDir or "/data/observer-superseded-accept-test",
      writeFile = options.writeFile,
      removeFile = options.removeFile,
      readFile = options.readFile,
      fileExists = options.fileExists,
      now = options.now or 100,
      loadHandler = function(scope, callback)
        loadCalls[#loadCalls + 1] = { scope = scope }
        callback({ ok = true, secret = stored[scope] })
        return true
      end,
      storeHandler = function(scope, secret, callback)
        storeCalls[#storeCalls + 1] = { scope = scope, secret = secret, callback = callback }
        if options.storeHandler then return options.storeHandler(scope, secret, callback) end
        stored[scope] = secret
        callback({ ok = true })
        return true
      end,
      eraseHandler = function(scope, callback)
        eraseCalls[#eraseCalls + 1] = { scope = scope, callback = callback }
        if options.eraseHandler then return options.eraseHandler(scope, callback) end
        stored[scope] = nil
        callback({ ok = true })
        return true
      end,
    })
    h.loadCalls, h.storeCalls, h.eraseCalls = loadCalls, storeCalls, eraseCalls
    h.files, h.stored = files, stored
    return h
  end

  -- Guard is written before login outcome, survives 429/timeout and reload, and
  -- blocks the old keyring password until confirmed storage or erasure.
  local files = {}
  local stored = { [A] = "accept-guard-old-secret" }
  local h = sharedHarness({ files = files, stored = stored })
  h.controller:start()
  h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=accept-old-cookie" })
  assertEqual(#markersIn(files), 0, "stored login does not mark a superseded guard")
  assertTrue(h.controller:login("accept-guard-replacement-secret"), "replacement accepted")
  assertEqual(#markersIn(files), 1, "superseded guard is marked before login completes")
  assertEqual(markersIn(files)[1].content, "1", "acceptance marker has no secret")
  h.loginCalls[2].callback({
    outcome = "connection_error",
    reason = "Too many login attempts; try again later",
    rate_limited = true,
    retry_after = 30,
  })
  assertEqual(#markersIn(files), 1, "429 keeps superseded guard marked")
  assertEqual(#h.eraseCalls, 0, "429 does not erase old keyring entry")

  local reloaded = sharedHarness({ files = files, stored = stored })
  reloaded.controller:start()
  assertEqual(#reloaded.loadCalls, 0, "reloaded guard blocks old keyring load after 429")
  assertEqual(#reloaded.loginCalls, 0, "reloaded guard blocks old password login")
  assertEqual(reloaded.controller:getState().status, "unconfigured", "guarded reload asks for password")
  assertSecretsAbsent(reloaded.emits, { "accept-guard-old-secret", "accept-guard-replacement-secret" },
    "guard after 429 reload emits")

  -- A timeout keeps the marker too; recreation still blocks the old credential.
  assertTrue(reloaded.controller:login("accept-timeout-replacement-secret"), "timeout replacement starts")
  assertEqual(#markersIn(files), 1, "timeout replacement keeps guard marked")
  reloaded.setNow(136)
  reloaded.controller:tick()
  assertEqual(reloaded.controller:getState().status, "connection_error", "replacement login times out")
  assertEqual(#markersIn(files), 1, "guard survives login timeout")
  local afterTimeout = sharedHarness({ files = files, stored = stored })
  afterTimeout.controller:start()
  assertEqual(#afterTimeout.loadCalls, 0, "timeout guard survives reload")
  assertEqual(#afterTimeout.loginCalls, 0, "timeout guard blocks stale auto-login")

  -- Remember-off replacement marks the old stored credential; re-enabling
  -- remember keeps the replacement and does not load the old keyring until a
  -- confirmed replacement save.
  local offFiles = {}
  local offStored = { [A] = "remember-off-old-stored-secret" }
  local storeCallbacks = {}
  local off = sharedHarness({
    files = offFiles,
    stored = offStored,
    remember = false,
    storeHandler = function(scope, secret, callback)
      storeCallbacks[#storeCallbacks + 1] = { scope = scope, secret = secret, callback = callback }
      return true
    end,
  })
  off.controller:start()
  assertEqual(#off.loadCalls, 0, "remember-off start skips keyring load")
  assertTrue(off.controller:login("remember-off-replacement-secret"), "remember-off replacement accepted")
  assertEqual(#markersIn(offFiles), 1, "remember-off acceptance still guards old stored credential")
  off.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=off-cookie" })
  assertEqual(off.controller:getState().status, "connected", "remember-off replacement connects")
  assertEqual(#storeCallbacks, 0, "remember-off does not store replacement")
  assertEqual(#markersIn(offFiles), 1, "remember-off guard remains until store or erase")
  off.settings.remember_password = true
  off.controller:onConfigChanged()
  assertEqual(#off.loadCalls, 0, "re-enabling remember does not load superseded old keyring")
  assertEqual(#off.loginCalls, 2, "re-enabling remember reuses replacement login")
  assertEqual(off.loginCalls[2].password, "remember-off-replacement-secret", "replacement preserved across remember re-enable")
  off.loginCalls[2].callback({ outcome = "success", cookie = "auth_token=off-remember-cookie" })
  assertEqual(#storeCallbacks, 1, "remember-enabled replacement starts save")
  assertEqual(#markersIn(offFiles), 1, "marker waits for confirmed store result")
  storeCallbacks[1].callback({ ok = true })
  assertEqual(#markersIn(offFiles), 0, "confirmed store clears superseded guard")

  -- Confirmed erasure clears the guard; a failed erase retains it.
  local eraseFiles = {}
  local eraseStored = { [A] = "rejected-guard-old-secret" }
  local rejected = sharedHarness({
    files = eraseFiles,
    stored = eraseStored,
    eraseHandler = function(_, callback)
      callback({ ok = false, error = "raw-rejected-erase-failure" })
      return true
    end,
  })
  rejected.controller:start()
  rejected.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=rejected-old-cookie" })
  rejected.controller:login("rejected-replacement-secret")
  assertEqual(#markersIn(eraseFiles), 1, "rejected candidate marks guard before login")
  rejected.loginCalls[2].callback({ outcome = "rejected", reason = "Password rejected" })
  assertEqual(#markersIn(eraseFiles), 1, "failed erase keeps superseded guard marked")
  local afterEraseFail = sharedHarness({ files = eraseFiles, stored = eraseStored })
  afterEraseFail.controller:start()
  assertEqual(#afterEraseFail.loadCalls, 0, "failed erase guard survives reload")

  local erasedFiles = {}
  local erased = sharedHarness({
    files = erasedFiles,
    stored = { [A] = "erased-guard-old-secret" },
    eraseHandler = function(scope, callback)
      callback({ ok = true })
      return true
    end,
  })
  erased.controller:start()
  erased.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=erased-old-cookie" })
  erased.controller:login("erased-replacement-secret")
  assertEqual(#markersIn(erasedFiles), 1, "erase scenario guard marked")
  erased.loginCalls[2].callback({ outcome = "rejected", reason = "Password rejected" })
  assertEqual(#markersIn(erasedFiles), 0, "confirmed erase clears superseded guard")

  -- Successful store whose marker removal cannot be confirmed keeps the guard.
  local removalFiles = {}
  local removeFails = true
  local removal = sharedHarness({
    files = removalFiles,
    stored = { [A] = "removal-old-secret" },
    removeFile = function(path)
      if removeFails then return false end
      removalFiles[path] = nil
      return true
    end,
  })
  removal.controller:start()
  removal.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=removal-old-cookie" })
  removal.controller:login("removal-new-secret")
  removal.loginCalls[2].callback({ outcome = "success", cookie = "auth_token=removal-new-cookie" })
  assertEqual(#markersIn(removalFiles), 1, "unconfirmed marker removal leaves guard")
  assertEqual(removal.controller:getState().storage_status, "failed", "unconfirmed marker removal stays failed")
  local afterRemovalFail = sharedHarness({ files = removalFiles, stored = { [A] = "removal-new-secret" } })
  afterRemovalFail.controller:start()
  assertEqual(#afterRemovalFail.loadCalls, 0, "unconfirmed removal guard survives reload")
end

-- 34. Per-server 429 deadlines survive wake, clock-gap and config paths while
-- preserving legitimate manual replacement changes.
do
  local A = "http://a.example:20128"
  local B = "http://b.example:20128"
  local function rateLimited(harness, retryAfter)
    harness.loginCalls[#harness.loginCalls].callback({
      outcome = "connection_error",
      reason = "Too many login attempts; try again later",
      rate_limited = true,
      retry_after = retryAfter,
    })
  end

  local resumed = newHarness({
    config = config({ remember_password = true }),
    now = 100,
    loadResult = { ok = true, secret = "resume-rate-secret" },
  })
  resumed.controller:start()
  rateLimited(resumed, 30)
  resumed.setNow(110)
  resumed.controller:onResume()
  assertEqual(#resumed.loginCalls, 1, "resume does not bypass 429 deadline")
  assertEqual(resumed.controller:getState().status, "connection_error", "resume keeps rate-limit state")
  assertTrue(not contains(resumed.controller:getState().reason, "Password"), "resume reason is not rejection")
  resumed.setNow(130)
  resumed.controller:tick()
  assertEqual(#resumed.loginCalls, 2, "resume deadline retry waits until Retry-After")
  assertEqual(resumed.loginCalls[2].password, "resume-rate-secret", "deadline retry keeps credential")
  resumed.loginCalls[2].callback({ outcome = "success", cookie = "auth_token=resume-rate-cookie" })

  local gap = newHarness({
    config = config({ remember_password = true }),
    now = 100,
    loadResult = { ok = true, secret = "gap-rate-secret" },
  })
  gap.controller:start()
  rateLimited(gap, 120)
  gap.setNow(190)
  gap.controller:update()
  assertEqual(#gap.loginCalls, 1, "clock-gap wake does not bypass 429 deadline")
  assertEqual(gap.controller:getState().status, "connection_error", "clock gap keeps rate-limit state")
  gap.setNow(219)
  gap.controller:tick()
  assertEqual(#gap.loginCalls, 1, "clock gap tick still before deadline")
  gap.setNow(220)
  gap.controller:tick()
  assertEqual(#gap.loginCalls, 2, "clock-gap retry starts at deadline")
  assertEqual(gap.loginCalls[2].password, "gap-rate-secret", "clock-gap retry keeps credential")

  local clear = newHarness({
    config = config({ remember_password = true }),
    now = 100,
    loadResult = { ok = true, secret = "clear-rate-secret" },
  })
  clear.controller:start()
  rateLimited(clear, 120)
  clear.setNow(220)
  clear.controller:tick()
  clear.loginCalls[2].callback({ outcome = "success", cookie = "auth_token=clear-rate-cookie" })
  assertEqual(clear.controller:getState().status, "connected", "rate-limited retry connected")
  clear.controller:handleSessionRejected("Session expired")
  assertEqual(#clear.loginCalls, 3, "successful login clears the old 429 deadline")

  local settings = config({ remember_password = true, base_url = A, refresh_seconds = 5 })
  local configH = newHarness({
    config = settings,
    now = 100,
    loadHandler = function(scope, callback)
      if scope == A then
        callback({ ok = true, secret = "config-old-secret" })
      else
        callback({ ok = true, secret = nil })
      end
      return true
    end,
  })
  configH.controller:start()
  configH.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=config-old-cookie" })
  assertTrue(configH.controller:login("config-replacement-429-secret"), "config replacement accepted")
  rateLimited(configH, 120)
  configH.setNow(110)
  settings.refresh_seconds = 30
  configH.controller:onConfigChanged()
  assertEqual(#configH.secretStoreCalls.load, 1, "rate-limited config reload does not load old keyring")
  assertEqual(#configH.loginCalls, 2, "config reload respects per-server 429 deadline")
  assertEqual(configH.controller:getState().status, "connection_error", "config reload keeps rate-limit state")

  assertTrue(configH.controller:login("config-manual-during-429"), "manual replacement accepted during deadline")
  assertEqual(#configH.loginCalls, 2, "manual replacement preserves deadline instead of launching early")
  assertEqual(configH.controller:getState().status, "connection_error", "manual change stays rate-limited")

  settings.base_url = B
  configH.setNow(120)
  configH.controller:onConfigChanged()
  assertEqual(#configH.secretStoreCalls.load, 2, "switching server loads new scope only")
  assertEqual(#configH.loginCalls, 2, "unconfirmed manual password not forwarded to new server")
  assertEqual(configH.controller:getState().status, "unconfigured",
    "new server asks for its own stored password")

  settings.base_url = A
  configH.setNow(130)
  configH.controller:onConfigChanged()
  assertEqual(#configH.secretStoreCalls.load, 2, "switch back blocked by unconfirmed replacement guard")
  assertEqual(#configH.loginCalls, 2, "switch-back does not submit unconfirmed manual credential")
  local guardedSwitch = configH.controller:getState()
  assertEqual(guardedSwitch.status, "unconfigured", "switch-back asks for explicit replacement")
  assertTrue(contains(guardedSwitch.storage_warning or "", "save password"),
    "switch-back surfaces superseded guard warning")
  configH.setNow(220)
  configH.controller:tick()
  assertEqual(#configH.loginCalls, 2, "guarded switch-back still does not auto-submit old credential")
end

-- 35. Guard persistence failures confirm old entries gone or warn visibly,
-- legacy deterministic auth files clean separately, stale 429 callbacks record
-- per-scope cooldowns, and a successful store for another scope settles its
-- guard without touching the current server UI.
do
  local A = "http://a.example:20128"
  local B = "http://b.example:20128"

  local function markerCount(files)
    local count = 0
    for path in pairs(files) do
      if path:find(".superseded-", 1, true) then count = count + 1 end
    end
    return count
  end

  -- Marker write failure + confirmed fallback erase removes the old keyring
  -- entry so recreation cannot auto-login stale credentials.
  local filesA = {}
  local dataDirA = "/data/observer-guard-write-fail-a"
  local storedA = { [A] = "guard-write-fail-old-secret" }
  local loadCallsA = 0
  local function makeWriteFailHarness(options)
    options = options or {}
    return newHarness({
      config = config({ remember_password = true, base_url = A }),
      files = options.files or filesA,
      dataDir = options.dataDir or dataDirA,
      now = options.now or 100,
      writeFile = options.writeFile or function() return false end,
      readFile = options.readFile,
      fileExists = options.fileExists,
      loadHandler = function(scope, callback)
        loadCallsA = loadCallsA + 1
        callback({ ok = true, secret = (options.stored or storedA)[scope] })
        return true
      end,
      storeHandler = function(_, _, callback)
        callback({ ok = false, error = "raw-marker-fail-store" })
        return true
      end,
      eraseHandler = options.eraseHandler or function(scope, callback)
        (options.stored or storedA)[scope] = nil
        callback({ ok = true })
        return true
      end,
    })
  end

  local fallback = makeWriteFailHarness()
  fallback.controller:start()
  fallback.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=guard-write-fail-old-cookie" })
  assertTrue(fallback.controller:login("guard-write-fail-replacement"), "marker-failing replacement accepted")
  assertEqual(storedA[A], nil, "fallback erase confirms old stored credential gone")
  assertEqual(markerCount(filesA), 0, "failed marker write leaves no marker but old is erased")
  local restartedA = makeWriteFailHarness({ stored = storedA })
  restartedA.controller:start()
  assertEqual(restartedA.loginCalls and #restartedA.loginCalls or 0, 0,
    "recreation cannot auto-login old credential after fallback erase")
  assertEqual(restartedA.controller:getState().status, "unconfigured",
    "recreation asks for explicit replacement after fallback erase")

  -- Marker write failure + failed erase warns persistently; retrying marker
  -- persistence on reload creates a durable guard without stale reuse.
  local filesB = {}
  local dataDirB = "/data/observer-guard-write-fail-b"
  local storedB = { [A] = "guard-write-fail-erase-fail-old" }
  local failWritesB = true
  local localLoadsB = 0
  -- writeFile must still persist marker content when toggled back on.
  local function makeEraseFailHarness2(options)
    options = options or {}
    local files = options.files or filesB
    local h = newHarness({
      config = config({ remember_password = true, base_url = A, refresh_seconds = 5 }),
      files = files,
      dataDir = options.dataDir or dataDirB,
      now = options.now or 100,
      writeFile = function(path, content)
        if failWritesB then return false end
        files[path] = content
        return true
      end,
      readFile = function(path)
        local content = files[path]
        if content == nil then return nil, "not found" end
        return content
      end,
      fileExists = function(path) return files[path] ~= nil end,
      loadHandler = function(scope, callback)
        localLoadsB = localLoadsB + 1
        callback({ ok = true, secret = (options.stored or storedB)[scope] })
        return true
      end,
      storeHandler = function(_, _, callback)
        callback({ ok = false, error = "raw-erase-fail-store" })
        return true
      end,
      eraseHandler = function(_, callback)
        callback({ ok = false, error = "raw-erase-fail" })
        return true
      end,
    })
    return h
  end
  local eraseFail = makeEraseFailHarness2()
  eraseFail.controller:start()
  eraseFail.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=guard-erase-fail-old-cookie" })
  eraseFail.controller:login("guard-erase-fail-replacement")
  local eraseFailState = eraseFail.controller:getState()
  assertTrue(contains(eraseFailState.storage_warning or "", "save password"),
    "marker write failure with failed erase shows explicit save warning")
  assertEqual(#eraseFail.secretStoreCalls.erase, 1, "fallback erase was attempted")
  failWritesB = false
  eraseFail.settings.refresh_seconds = 30
  eraseFail.controller:onConfigChanged()
  local reloadedState = eraseFail.controller:getState()
  assertTrue(contains(reloadedState.storage_warning or "", "save password"),
    "marker failure warning persists across same-server reload")
  assertEqual(#eraseFail.secretStoreCalls.load, 1, "same-server reload preserves replacement without keyring load")
  assertTrue(markerCount(filesB) >= 1, "reload retries marker persistence once filesystem recovers")
  local recovery = makeEraseFailHarness2()
  recovery.controller:start()
  assertEqual(#recovery.secretStoreCalls.load, 0, "durable guard from retry blocks old keyring on recreation")
  assertEqual(#recovery.loginCalls, 0, "recreation cannot auto-login old credential after guard recovery")

  -- Stale 429 callback after switching servers records the old scope cooldown
  -- without mutating the current server's state.
  local staleSettings = config({ remember_password = true, base_url = A })
  local stale = newHarness({
    config = staleSettings,
    now = 100,
    loadResult = { ok = true, secret = "stale-callback-a-secret" },
  })
  stale.controller:start()
  assertEqual(#stale.loginCalls, 1, "initial A login dispatched")
  staleSettings.base_url = B
  staleSettings.remember_password = false
  stale.controller:onConfigChanged()
  local beforeStale = stale.controller:getState()
  stale.setNow(110)
  stale.loginCalls[1].callback({
    outcome = "connection_error",
    reason = "Too many login attempts; try again later",
    rate_limited = true,
    retry_after = 120,
  })
  local afterStale = stale.controller:getState()
  assertEqual(afterStale.base_url, B, "stale callback keeps current configured server")
  assertEqual(afterStale.status, "unconfigured", "stale callback does not mutate current status")
  assertEqual(afterStale.reason, beforeStale.reason, "stale callback does not overwrite current reason")
  assertEqual(afterStale.storage_warning, beforeStale.storage_warning, "stale callback does not mutate current storage UI")
  assertEqual(#stale.loginCalls, 1, "stale callback does not dispatch credentials")
  staleSettings.base_url = A
  staleSettings.remember_password = true
  stale.controller:onConfigChanged()
  assertEqual(#stale.loginCalls, 1, "recorded A cooldown blocks early switch-back login")
  assertEqual(stale.controller:getState().status, "connection_error", "switch-back shows A cooldown")
  stale.setNow(229)
  stale.controller:tick()
  assertEqual(#stale.loginCalls, 1, "switch-back still waits for stale callback cooldown")
  stale.setNow(230)
  stale.controller:tick()
  assertEqual(#stale.loginCalls, 2, "switch-back retries after recorded A cooldown")

  -- Successful A store callback after switching to B settles A's marker/guard
  -- but leaves B's UI state untouched.
  local storeSettings = config({ remember_password = true, base_url = A })
  local filesStore = {}
  local dataDirStore = "/data/observer-cross-scope-store-test"
  local storedStore = { [A] = "cross-scope-old-a-secret" }
  local storeCallbacks = {}
  local cross = newHarness({
    config = storeSettings,
    now = 100,
    files = filesStore,
    dataDir = dataDirStore,
    loadHandler = function(scope, callback)
      callback({ ok = true, secret = storedStore[scope] })
      return true
    end,
    storeHandler = function(scope, secret, callback)
      storeCallbacks[#storeCallbacks + 1] = { scope = scope, secret = secret, callback = callback }
      return true
    end,
  })
  cross.controller:start()
  cross.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=cross-old-a-cookie" })
  assertTrue(cross.controller:login("cross-new-a-secret"), "A replacement accepted")
  cross.loginCalls[2].callback({ outcome = "success", cookie = "auth_token=cross-new-a-cookie" })
  assertEqual(#storeCallbacks, 1, "A replacement store pending")
  assertEqual(storeCallbacks[1].scope, A, "A replacement store scoped to A")
  assertEqual(markerCount(filesStore), 1, "A replacement guard marked before store")

  storeSettings.base_url = B
  cross.setNow(110)
  cross.controller:onConfigChanged()
  local bBeforeStore = cross.controller:getState()
  local markersBeforeStore = markerCount(filesStore)
  storedStore[A] = "cross-new-a-secret"
  storeCallbacks[1].callback({ ok = true })
  assertEqual(markerCount(filesStore), markersBeforeStore - 1,
    "successful A store settles A guard after switching to B")
  local bAfterStore = cross.controller:getState()
  assertEqual(bAfterStore.base_url, B, "current server remains B after A store success")
  assertEqual(bAfterStore.status, bBeforeStore.status, "A store success does not update B status")
  assertEqual(bAfterStore.storage_status, bBeforeStore.storage_status, "A store success does not update B storage status")
  assertEqual(bAfterStore.storage_warning, bBeforeStore.storage_warning, "A store success does not update B warning")
  assertEqual(bAfterStore.remembered, bBeforeStore.remembered, "A store success does not update B remembered state")
  assertEqual(bAfterStore.updated_at, bBeforeStore.updated_at, "A store success does not emit a B state update")
end

-- 36. Guard settlement tokens and gating for fallback erases/queued stores,
-- remember-off late stores, maximum cooldowns, and truthful guard failures.
do
  local A = "http://a.example:20128"

  -- Fallback erase for B must not clear a newer C guard, and a queued B store
  -- must skip once C has become the latest replacement for that scope.
  local files = {}
  local dataDir = "/data/observer-token-guard-test"
  local stored = { [A] = "token-old-stored-secret" }
  local storeCalls = {}
  local eraseCallbacks = {}
  local writeFailuresLeft = 2
  local h = newHarness({
    config = config({ remember_password = true, base_url = A }),
    now = 100,
    files = files,
    dataDir = dataDir,
    writeFile = function(path, content)
      if writeFailuresLeft > 0 then
        writeFailuresLeft = writeFailuresLeft - 1
        return false
      end
      files[path] = content
      return true
    end,
    readFile = function(path)
      if files[path] == nil then return nil, "not found" end
      return files[path]
    end,
    fileExists = function(path) return files[path] ~= nil end,
    removeFile = function(path)
      files[path] = nil
      return true
    end,
    loadHandler = function(scope, callback)
      callback({ ok = true, secret = stored[scope] })
      return true
    end,
    storeHandler = function(scope, secret, callback)
      storeCalls[#storeCalls + 1] = { scope = scope, secret = secret, callback = callback }
      return true
    end,
    eraseHandler = function(scope, callback)
      eraseCallbacks[#eraseCallbacks + 1] = { scope = scope, callback = callback }
      return true
    end,
  })
  h.controller:start()
  h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=token-old-cookie" })
  -- B marker write fails -> fallback erase B remains pending and gates B login.
  assertTrue(h.controller:login("token-b-replacement"), "B replacement accepted")
  assertEqual(#eraseCallbacks, 1, "B fallback erase queued")
  assertEqual(#h.loginCalls, 1, "B login gated while guard erase pending")
  assertEqual(h.controller:getState().status, "connecting", "B gated waiting state")
  -- C accepted while B fallback erase still pending; marker write now succeeds.
  assertTrue(h.controller:login("token-c-replacement"), "C replacement accepted during B guard erase")
  assertEqual(#h.loginCalls, 2, "C login starts after durable C marker")
  assertEqual(h.loginCalls[2].password, "token-c-replacement", "C login uses C password")
  local function markerCount()
    local count = 0
    for path in pairs(files) do
      if path:find(".superseded-", 1, true) then count = count + 1 end
    end
    return count
  end
  assertEqual(markerCount(), 1, "C durable guard marker present")
  eraseCallbacks[1].callback({ ok = true })
  assertEqual(markerCount(), 1, "stale B fallback erase does not clear newer C guard")
  h.loginCalls[2].callback({ outcome = "success", cookie = "auth_token=token-c-cookie" })
  assertEqual(#storeCalls, 1, "C store runs")
  assertEqual(storeCalls[1].secret, "token-c-replacement", "only C store dispatched, stale B skipped")
  storeCalls[1].callback({ ok = true })
  assertEqual(markerCount(), 0, "confirmed C store clears C guard")

  -- Queued B store behind an active erase is skipped after C becomes latest,
  -- and the stale erase cannot clear C's guard.
  local files2 = {}
  local dataDir2 = "/data/observer-skip-stale-store-test"
  local stored2 = { [A] = "skip-old-secret" }
  local storeCalls2 = {}
  local eraseCallbacks2 = {}
  local h2 = newHarness({
    config = config({ remember_password = true, base_url = A }),
    now = 200,
    files = files2,
    dataDir = dataDir2,
    loadHandler = function(scope, callback)
      callback({ ok = true, secret = stored2[scope] })
      return true
    end,
    storeHandler = function(scope, secret, callback)
      storeCalls2[#storeCalls2 + 1] = { scope = scope, secret = secret, callback = callback }
      return true
    end,
    eraseHandler = function(scope, callback)
      eraseCallbacks2[#eraseCallbacks2 + 1] = { scope = scope, callback = callback }
      return true
    end,
  })
  h2.controller:start()
  h2.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=skip-old-cookie" })
  h2.controller:logout()
  assertEqual(#eraseCallbacks2, 1, "logout erase active")
  assertTrue(h2.controller:login("skip-b-secret"), "B replacement accepted during logout erase")
  h2.loginCalls[2].callback({ outcome = "success", cookie = "auth_token=skip-b-cookie" })
  assertEqual(#storeCalls2, 0, "B store queued behind active erase")
  assertTrue(h2.controller:login("skip-c-secret"), "C replacement accepted while B store queued")
  assertEqual(#h2.loginCalls, 3, "C login dispatched")
  eraseCallbacks2[1].callback({ ok = true })
  assertEqual(#storeCalls2, 0, "queued stale B store skipped once C is latest")
  h2.loginCalls[3].callback({ outcome = "success", cookie = "auth_token=skip-c-cookie" })
  assertEqual(#storeCalls2, 1, "C store dispatched")
  assertEqual(storeCalls2[1].secret, "skip-c-secret", "C store uses C credential")
  local markerCount2 = 0
  for path in pairs(files2) do
    if path:find(".superseded-", 1, true) then markerCount2 = markerCount2 + 1 end
  end
  assertEqual(markerCount2, 1, "stale logout erase does not clear C guard")
  storeCalls2[1].callback({ ok = true })
  local markersAfterC = 0
  for path in pairs(files2) do
    if path:find(".superseded-", 1, true) then markersAfterC = markersAfterC + 1 end
  end
  assertEqual(markersAfterC, 0, "C store clears C guard")

  -- Marker failure gates replacement while fallback erase is pending; confirmed
  -- erase resumes the preserved replacement login. Failed erase surfaces a
  -- truthful persistent warning and remains gated.
  local gatedFiles = {}
  local gatedDir = "/data/observer-guard-gated-test"
  local gatedStored = { [A] = "gated-old-secret" }
  local gatedEraseCallbacks = {}
  local gated = newHarness({
    config = config({ remember_password = true, base_url = A }),
    now = 300,
    files = gatedFiles,
    dataDir = gatedDir,
    writeFile = function() return false end,
    readFile = function(path)
      if gatedFiles[path] == nil then return nil, "not found" end
      return gatedFiles[path]
    end,
    fileExists = function(path) return gatedFiles[path] ~= nil end,
    loadHandler = function(scope, callback)
      callback({ ok = true, secret = gatedStored[scope] })
      return true
    end,
    storeHandler = function(scope, secret, callback)
      gatedStored[scope] = secret
      callback({ ok = true })
      return true
    end,
    eraseHandler = function(scope, callback)
      gatedEraseCallbacks[#gatedEraseCallbacks + 1] = { scope = scope, callback = callback }
      return true
    end,
  })
  gated.controller:start()
  gated.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=gated-old-cookie" })
  assertTrue(gated.controller:login("gated-replacement-secret"), "gated replacement accepted")
  assertEqual(#gated.loginCalls, 1, "replacement login waits for guard confirmation")
  assertEqual(#gatedEraseCallbacks, 1, "fallback erase started")
  local gatedState = gated.controller:getState()
  assertEqual(gatedState.status, "connecting", "pending guard reports connecting wait")
  assertTrue(contains(gatedState.storage_warning or "", "save password"), "pending guard warning visible")
  gated.controller:onResume()
  gated.controller:refresh()
  assertEqual(#gated.loginCalls, 1, "wake and refresh cannot bypass pending guard gate")
  gatedStored[A] = nil
  gatedEraseCallbacks[1].callback({ ok = true })
  assertEqual(#gated.loginCalls, 2, "confirmed erase resumes preserved replacement login")
  assertEqual(gated.loginCalls[2].password, "gated-replacement-secret", "resumed login uses replacement")
  gated.loginCalls[2].callback({ outcome = "success", cookie = "auth_token=gated-new-cookie" })
  assertEqual(gated.controller:getState().status, "connected", "resumed replacement connects")

  local failFiles = {}
  local failStored = { [A] = "guard-fail-old-secret" }
  local failEraseCallback = nil
  local failWrites = true
  local failH = newHarness({
    config = config({ remember_password = true, base_url = A }),
    now = 400,
    files = failFiles,
    dataDir = "/data/observer-guard-fail-gated-test",
    writeFile = function(path, content)
      if failWrites then return false end
      failFiles[path] = content
      return true
    end,
    readFile = function(path)
      if failFiles[path] == nil then return nil, "not found" end
      return failFiles[path]
    end,
    fileExists = function(path) return failFiles[path] ~= nil end,
    loadHandler = function(scope, callback)
      callback({ ok = true, secret = failStored[scope] })
      return true
    end,
    storeHandler = function(scope, secret, callback)
      failStored[scope] = secret
      callback({ ok = true })
      return true
    end,
    eraseHandler = function(_, callback)
      failEraseCallback = callback
      return true
    end,
  })
  failH.controller:start()
  failH.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=fail-old-cookie" })
  failH.controller:login("guard-fail-replacement")
  assertEqual(#failH.loginCalls, 1, "failed guard blocks replacement login")
  failEraseCallback({ ok = false, error = "raw-guard-erase-fail" })
  local failedGuardState = failH.controller:getState()
  assertEqual(failedGuardState.status, "storage_error", "impossible guard reports storage error")
  assertTrue(contains(failedGuardState.storage_warning or "", "save password"),
    "impossible guard warning includes save failure")
  assertTrue(contains(failedGuardState.storage_warning or "", "remove the remembered password"),
    "impossible guard warning includes erase failure")
  assertTrue(not contains(failedGuardState.storage_warning or "", "raw-guard-erase-fail"),
    "impossible guard warning hides adapter detail")
  assertEqual(#failH.loginCalls, 1, "failed guard does not submit replacement")
  failWrites = false
  failH.settings.refresh_seconds = 30
  failH.controller:onConfigChanged()
  assertEqual(#failH.loginCalls, 2, "durable marker retry unblocks preserved replacement login")
  assertEqual(failH.loginCalls[2].password, "guard-fail-replacement", "unblocked login uses replacement")

  -- Late store success after remember is turned off settles the scope guard but
  -- does not update current UI state as remembered/saved.
  local uiFiles = {}
  local uiStoreCallback = nil
  local ui = newHarness({
    config = config({ remember_password = true, base_url = A }),
    now = 500,
    files = uiFiles,
    dataDir = "/data/observer-late-store-ui-test",
    loadHandler = function(scope, callback)
      callback({ ok = true, secret = "late-ui-old-secret" })
      return true
    end,
    storeHandler = function(_, _, callback)
      uiStoreCallback = callback
      return true
    end,
  })
  ui.controller:start()
  ui.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=late-ui-old-cookie" })
  ui.controller:login("late-ui-replacement-secret")
  ui.loginCalls[2].callback({ outcome = "success", cookie = "auth_token=late-ui-pending-cookie" })
  assertTrue(uiStoreCallback ~= nil, "late-ui store pending")
  ui.settings.remember_password = false
  ui.controller:onConfigChanged()
  if #ui.loginCalls >= 3 then
    ui.loginCalls[3].callback({ outcome = "success", cookie = "auth_token=late-ui-off-cookie" })
  end
  local beforeLateStore = ui.controller:getState()
  local emitsBefore = #ui.emits
  uiStoreCallback({ ok = true })
  local afterLateStore = ui.controller:getState()
  local uiMarkerCount = 0
  for path in pairs(uiFiles) do
    if path:find(".superseded-", 1, true) then uiMarkerCount = uiMarkerCount + 1 end
  end
  assertEqual(uiMarkerCount, 0, "late store still settles scope guard with remember off")
  assertEqual(afterLateStore.remembered, beforeLateStore.remembered, "late store does not mark remembered with remember off")
  assertEqual(afterLateStore.storage_status, beforeLateStore.storage_status, "late store does not update storage status with remember off")
  assertEqual(afterLateStore.storage_warning, beforeLateStore.storage_warning, "late store does not update warning with remember off")
  assertEqual(afterLateStore.updated_at, beforeLateStore.updated_at, "late store does not emit B/settings UI update")
  assertEqual(#ui.emits, emitsBefore, "late store with gated UI emits no state update")

  -- Current 429 cannot shorten a longer cooldown recorded from a stale callback.
  local rateSettings = config({ remember_password = true, base_url = A, refresh_seconds = 5 })
  local rateH = newHarness({
    config = rateSettings,
    now = 100,
    loadResult = { ok = true, secret = "max-cooldown-secret" },
  })
  rateH.controller:start()
  assertEqual(#rateH.loginCalls, 1, "first rate-limit login dispatched")
  rateSettings.refresh_seconds = 30
  rateH.controller:onConfigChanged()
  assertEqual(#rateH.loginCalls, 2, "reinit dispatches second login")
  rateH.loginCalls[1].callback({
    outcome = "connection_error",
    reason = "Too many login attempts; try again later",
    rate_limited = true,
    retry_after = 120,
  })
  rateH.loginCalls[2].callback({
    outcome = "connection_error",
    reason = "Too many login attempts; try again later",
    rate_limited = true,
    retry_after = 30,
  })
  assertEqual(rateH.controller:getState().status, "connection_error", "shorter current 429 stays limited")
  rateH.setNow(150)
  rateH.controller:tick()
  assertEqual(#rateH.loginCalls, 2, "current shorter 429 does not overwrite longer stale cooldown")
  rateH.setNow(220)
  rateH.controller:tick()
  assertEqual(#rateH.loginCalls, 3, "retry starts at longest recorded cooldown")
end

-- 37. Login validity callbacks, same-token fallback erase coalescing, and
-- remember-off prevention of queued stores.
do
  local A = "http://a.example:20128"

  -- Controller supplies an is-valid predicate to login adapters that becomes
  -- false after logout/generation changes.
  local capturedIsValid = nil
  local validityHarness = newHarness({
    config = config({ remember_password = false }),
    now = 100,
    login = function(_, _, _, isValid)
      capturedIsValid = isValid
      return true
    end,
  })
  validityHarness.controller:start()
  assertTrue(validityHarness.controller:login("validity-secret"), "validity login accepted")
  assertTrue(type(capturedIsValid) == "function", "login adapter receives is-valid callback")
  assertTrue(capturedIsValid(), "current login is valid while active")
  validityHarness.controller:logout()
  assertEqual(capturedIsValid(), false, "logout invalidates pending login generation")

  -- A same-token fallback erase preserves a queued replacement store, runs it
  -- after erase confirmation, and never leaves storage pending.
  local files = {}
  local stored = { [A] = "coalesce-guard-old-secret" }
  local storeCalls = {}
  local eraseCalls = {}
  local failMarkers = false
  local h = newHarness({
    config = config({ remember_password = true, base_url = A, refresh_seconds = 5 }),
    now = 100,
    files = files,
    dataDir = "/data/observer-same-token-coalesce-test",
    writeFile = function(path, content)
      if failMarkers and path:find(".superseded-", 1, true) then return false end
      files[path] = content
      return true
    end,
    readFile = function(path)
      if files[path] == nil then return nil, "not found" end
      return files[path]
    end,
    fileExists = function(path) return files[path] ~= nil end,
    loadHandler = function(scope, callback)
      callback({ ok = true, secret = stored[scope] })
      return true
    end,
    storeHandler = function(scope, secret, callback)
      storeCalls[#storeCalls + 1] = { scope = scope, secret = secret, callback = callback }
      stored[scope] = secret
      callback({ ok = true })
      return true
    end,
    eraseHandler = function(scope, callback)
      eraseCalls[#eraseCalls + 1] = { scope = scope, callback = callback }
      return true
    end,
  })
  h.controller:start()
  h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=coalesce-old-cookie" })
  h.controller:logout()
  assertEqual(#eraseCalls, 1, "logout erase pending")
  assertTrue(h.controller:login("coalesce-replacement-secret"), "queued replacement accepted")
  h.loginCalls[2].callback({ outcome = "success", cookie = "auth_token=coalesce-new-cookie" })
  assertEqual(#storeCalls, 0, "replacement store queued behind active erase")
  failMarkers = true
  for path in pairs(files) do
    if path:find(".superseded-", 1, true) then files[path] = nil end
  end
  h.settings.refresh_seconds = 30
  h.controller:onConfigChanged()
  assertEqual(#eraseCalls, 1, "fallback erase waits behind active logout erase")
  eraseCalls[1].callback({ ok = true })
  assertEqual(#eraseCalls, 2, "fallback erase starts after logout erase")
  assertEqual(#storeCalls, 0, "preserved replacement store waits for fallback erase")
  eraseCalls[2].callback({ ok = false, error = "raw-coalesce-erase-fail" })
  assertEqual(#storeCalls, 1, "preserved replacement store still runs after erase outcome")
  assertEqual(storeCalls[1].secret, "coalesce-replacement-secret", "queued replacement store kept")
  local finalCoalesce = h.controller:getState()
  assertEqual(finalCoalesce.storage_status, "saved", "dropped/coalesced store does not leave pending status")
  assertTrue(not contains(finalCoalesce.storage_warning or "", "raw-coalesce-erase-fail"),
    "erase failure detail not exposed")

  -- Disabling remember invalidates queued non-dispatched stores so they never
  -- execute after the active erase completes.
  local filesOff = {}
  local storedOff = { [A] = "remember-off-queue-old-secret" }
  local storeCallsOff = {}
  local eraseCallsOff = {}
  local off = newHarness({
    config = config({ remember_password = true, base_url = A, refresh_seconds = 5 }),
    now = 200,
    files = filesOff,
    dataDir = "/data/observer-remember-off-queue-test",
    loadHandler = function(scope, callback)
      callback({ ok = true, secret = storedOff[scope] })
      return true
    end,
    storeHandler = function(scope, secret, callback)
      storeCallsOff[#storeCallsOff + 1] = { scope = scope, secret = secret, callback = callback }
      callback({ ok = true })
      return true
    end,
    eraseHandler = function(scope, callback)
      eraseCallsOff[#eraseCallsOff + 1] = { scope = scope, callback = callback }
      return true
    end,
  })
  off.controller:start()
  off.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=off-queue-old-cookie" })
  off.controller:logout()
  assertEqual(#eraseCallsOff, 1, "logout erase pending before queued store test")
  off.controller:login("remember-off-queued-secret")
  off.loginCalls[2].callback({ outcome = "success", cookie = "auth_token=off-queue-new-cookie" })
  assertEqual(#storeCallsOff, 0, "replacement store queued behind erase")
  off.settings.remember_password = false
  off.settings.refresh_seconds = 30
  off.controller:onConfigChanged()
  eraseCallsOff[1].callback({ ok = true })
  assertEqual(#storeCallsOff, 0, "queued store invalidated after remember disabled")
  local offState = off.controller:getState()
  assertTrue(offState.storage_status ~= "pending", "remember-off invalidation clears pending storage state")
  assertEqual(offState.remembered, false, "remember-off invalidation keeps remembered false")
end

-- 38. Guard recheck/retention across reloads, rate-limit recording before a
-- pending login, and saving replacement credentials despite erase warnings.
do
  local A = "http://a.example:20128"

  -- Pending stale erase + CLI mode switch/back must not clear a superseded
  -- guard or let a queued load submit the old stored password.
  local files = {}
  local stored = { [A] = "guard-reload-old-secret" }
  local loadCalls, eraseCalls = {}, {}
  local settings = config({ remember_password = true, base_url = A, refresh_seconds = 5 })
  local h = newHarness({
    config = settings,
    now = 100,
    files = files,
    dataDir = "/data/observer-guard-reload-test",
    writeFile = function(path, content) files[path] = content; return true end,
    readFile = function(path)
      if files[path] == nil then return nil, "not found" end
      return files[path]
    end,
    fileExists = function(path) return files[path] ~= nil end,
    removeFile = function(path) files[path] = nil; return true end,
    loadHandler = function(scope, callback)
      loadCalls[#loadCalls + 1] = { scope = scope }
      callback({ ok = true, secret = stored[scope] })
      return true
    end,
    eraseHandler = function(scope, callback)
      eraseCalls[#eraseCalls + 1] = { scope = scope, callback = callback }
      return true
    end,
    storeHandler = function(scope, secret, callback)
      stored[scope] = secret
      callback({ ok = true })
      return true
    end,
  })
  h.controller:start()
  assertEqual(#loadCalls, 1, "guard reload initial lookup started")
  h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=guard-reload-old-cookie" })
  assertEqual(h.controller:getState().status, "connected", "guard reload baseline connected")
  h.controller:logout()
  assertEqual(#eraseCalls, 1, "guard reload logout erase pending")
  assertTrue(h.controller:login("guard-reload-replacement-secret"), "guard reload replacement accepted")
  assertEqual(#h.loginCalls, 2, "guard reload replacement login dispatched")
  local markerCount = 0
  for path in pairs(files) do
    if path:find(".superseded-", 1, true) then markerCount = markerCount + 1 end
  end
  assertEqual(markerCount, 1, "durable superseded marker written before reload")
  settings.auth_mode = "cli_token"
  h.controller:onConfigChanged()
  settings.auth_mode = "password"
  h.controller:onConfigChanged()
  assertEqual(#loadCalls, 1, "reload lookup waits behind pending erase")
  eraseCalls[1].callback({ ok = false, error = "raw-stale-guard-erase-failure" })
  assertEqual(#loadCalls, 1, "stale erase failure cannot dispatch guarded lookup")
  assertEqual(#h.loginCalls, 2, "guarded reload never submits old stored password")
  assertEqual(h.loginCalls[2].password, "guard-reload-replacement-secret",
    "only the accepted replacement login remains")
  local guardedState = h.controller:getState()
  assertEqual(guardedState.status, "unconfigured", "guarded reload asks for explicit password")
  assertEqual(guardedState.storage_status, "failed", "guarded reload preserves failed storage state")
  assertTrue(contains(guardedState.storage_warning or "", "save password"),
    "guarded reload surfaces save warning")
  assertSecretsAbsent(h.emits, {
    "guard-reload-old-secret", "guard-reload-replacement-secret",
    "auth_token=guard-reload-old-cookie", "raw-stale-guard-erase-failure",
  }, "guard reload emits")

  -- A durable marker appearing after a lookup was enqueued is rechecked at
  -- actual load dispatch instead of submitting the old stored password.
  local markerFiles = {}
  local markerDataDir = "/data/observer-marker-dispatch-test"
  local markerLoadCalls = {}
  local markerH = newHarness({
    config = config({ remember_password = true, base_url = A, refresh_seconds = 5 }),
    now = 150,
    files = markerFiles,
    dataDir = markerDataDir,
    writeFile = function(path, content) markerFiles[path] = content; return true end,
    readFile = function(path)
      if markerFiles[path] == nil then return nil, "not found" end
      return markerFiles[path]
    end,
    fileExists = function(path) return markerFiles[path] ~= nil end,
    removeFile = function(path) markerFiles[path] = nil; return true end,
    loadHandler = function(scope, callback)
      markerLoadCalls[#markerLoadCalls + 1] = { scope = scope, callback = callback }
      return true
    end,
  })
  markerH.controller:start()
  assertEqual(#markerLoadCalls, 1, "first lookup active before marker appears")
  markerH.settings.refresh_seconds = 30
  markerH.controller:onConfigChanged()
  assertEqual(#markerLoadCalls, 1, "second lookup queues behind active lookup")
  local sha256 = require("./sha256.luau")
  markerFiles[markerDataDir .. "/.superseded-" .. sha256.hex(A)] = "1"
  markerLoadCalls[1].callback({ ok = true, secret = "marker-dispatch-old-secret" })
  assertEqual(#markerLoadCalls, 1, "queued lookup skips when durable marker appears before dispatch")
  assertEqual(#markerH.loginCalls, 0, "old stored password not submitted after marker dispatch check")
  local markerState = markerH.controller:getState()
  assertEqual(markerState.status, "unconfigured", "marker dispatch guard asks for explicit password")
  assertTrue(contains(markerState.storage_warning or "", "save password"),
    "marker dispatch guard surfaces save warning")
  assertSecretsAbsent(markerH.emits, { "marker-dispatch-old-secret" }, "marker dispatch emits")

  -- A late 429 from an expired dispatched login is recorded before a pending
  -- login can be resumed or launched.
  local pendingRate = newHarness({
    config = config({ remember_password = true, base_url = A }),
    now = 100,
    loadResult = { ok = true, secret = "pending-rate-secret" },
  })
  pendingRate.controller:start()
  assertEqual(#pendingRate.loginCalls, 1, "initial remembered login dispatched")
  pendingRate.setNow(136)
  pendingRate.controller:tick()
  assertEqual(pendingRate.controller:getState().status, "connection_error",
    "first login timeout reports connection error")
  pendingRate.setNow(138)
  pendingRate.controller:tick()
  assertEqual(#pendingRate.loginCalls, 2, "second remembered login retries after backoff")
  pendingRate.setNow(174)
  pendingRate.controller:tick()
  assertEqual(#pendingRate.loginCalls, 2, "second login timeout does not launch a third")
  assertTrue(pendingRate.controller:retry(), "retry enters pending auth wait")
  assertEqual(#pendingRate.loginCalls, 2, "pending auth waits for a free auth slot")
  pendingRate.loginCalls[1].callback({
    outcome = "connection_error",
    reason = "Too many login attempts; try again later",
    rate_limited = true,
    retry_after = 30,
  })
  assertEqual(#pendingRate.loginCalls, 2, "late 429 is recorded before pending login launches")
  local rateState = pendingRate.controller:getState()
  assertEqual(rateState.status, "connection_error", "late 429 blocks pending login")
  assertTrue(contains(rateState.reason or "", "Too many"), "late 429 surfaces safe rate-limit reason")
  pendingRate.setNow(200)
  pendingRate.controller:tick()
  assertEqual(#pendingRate.loginCalls, 2, "late 429 cooldown holds pending login")
  pendingRate.setNow(204)
  pendingRate.controller:tick()
  assertEqual(#pendingRate.loginCalls, 3, "pending login starts after late 429 cooldown")
  assertSecretsAbsent(pendingRate.emits, { "pending-rate-secret" }, "pending rate emits")

  -- A same-server reload with an existing erase warning still attempts saving a
  -- successful replacement login.
  local saveFiles = {}
  local saveStored = { [A] = "save-attempt-old-secret" }
  local storeCalls = {}
  local saveH = newHarness({
    config = config({ remember_password = true, base_url = A, refresh_seconds = 5 }),
    now = 200,
    files = saveFiles,
    dataDir = "/data/observer-save-attempt-test",
    writeFile = function(path, content) saveFiles[path] = content; return true end,
    readFile = function(path)
      if saveFiles[path] == nil then return nil, "not found" end
      return saveFiles[path]
    end,
    fileExists = function(path) return saveFiles[path] ~= nil end,
    removeFile = function(path) saveFiles[path] = nil; return true end,
    loadHandler = function(scope, callback)
      callback({ ok = true, secret = saveStored[scope] })
      return true
    end,
    eraseHandler = function(_, callback)
      callback({ ok = false, error = "raw-save-attempt-erase-failure" })
      return true
    end,
    storeHandler = function(scope, secret, callback)
      storeCalls[#storeCalls + 1] = { scope = scope, secret = secret }
      saveStored[scope] = secret
      callback({ ok = true })
      return true
    end,
  })
  saveH.controller:start()
  saveH.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=save-attempt-old-cookie" })
  saveH.controller:logout()
  assertEqual(saveH.controller:getState().storage_status, "failed",
    "failed logout erase establishes erase warning")
  assertTrue(saveH.controller:login("save-attempt-replacement-secret"),
    "replacement login accepted while erase warning exists")
  assertEqual(#saveH.loginCalls, 2, "replacement login dispatched before reload")
  saveH.settings.refresh_seconds = 30
  saveH.controller:onConfigChanged()
  assertEqual(#saveH.loginCalls, 3, "same-server reload resumes replacement login")
  saveH.loginCalls[3].callback({ outcome = "success", cookie = "auth_token=save-attempt-new-cookie" })
  assertEqual(#storeCalls, 1, "successful replacement login still attempts save after reload")
  assertEqual(storeCalls[1].secret, "save-attempt-replacement-secret", "save uses replacement password")
  local savedState = saveH.controller:getState()
  assertEqual(savedState.storage_status, "saved", "replacement save clears erase warning state")
  assertEqual(savedState.remembered, true, "replacement save records remembered")
  assertEqual(savedState.storage_warning, nil, "replacement save clears storage warning")
  local remainingMarkers = 0
  for path in pairs(saveFiles) do
    if path:find(".superseded-", 1, true) or path:find(".erase-pending-", 1, true) then
      remainingMarkers = remainingMarkers + 1
    end
  end
  assertEqual(remainingMarkers, 0, "replacement save removes guards and tombstones")
  assertSecretsAbsent(saveH.emits, {
    "save-attempt-old-secret", "save-attempt-replacement-secret",
    "auth_token=save-attempt-old-cookie", "auth_token=save-attempt-new-cookie",
    "raw-save-attempt-erase-failure",
  }, "save attempt emits")
end

-- 39. Scope rate-limit recheck across dispatch, overlapping success cooldown,
-- token-scoped save attempts after reload, and marker cleanup retries.
do
  local A = "http://a.example:20128"

  local deadlineGetter = nil
  local loginCalls = {}
  local getterH = newHarness({
    config = config({ remember_password = false }),
    now = 100,
    login = function(baseUrl, password, callback, isValid, getDeadline)
      loginCalls[#loginCalls + 1] = {
        base_url = baseUrl, password = password, callback = callback, isValid = isValid,
      }
      deadlineGetter = getDeadline
      return true
    end,
  })
  getterH.controller:start()
  assertTrue(getterH.controller:login("deadline-getter-secret"), "deadline getter login starts")
  assertTrue(type(deadlineGetter) == "function", "login adapter receives scope deadline getter")
  assertEqual(deadlineGetter(), nil, "scope deadline getter has no deadline initially")
  loginCalls[1].callback({
    outcome = "connection_error",
    reason = "Too many login attempts; try again later",
    rate_limited = true,
    retry_after = 30,
  })
  assertEqual(deadlineGetter(), 130, "scope deadline getter reflects recorded cooldown")
  getterH.setNow(140)
  assertTrue(getterH.controller:login("deferred-result-secret"), "deferred result login accepted")
  assertEqual(#loginCalls, 2, "deferred test login dispatched")
  loginCalls[2].callback({
    outcome = "connection_error",
    reason = "Too many login attempts; try again later",
    rate_limited = true,
    retry_after = 30,
    deferred = true,
  })
  assertEqual(#loginCalls, 2, "deferred result does not launch another login immediately")
  assertEqual(getterH.controller:getState().status, "connection_error", "deferred result reports rate limit")
  getterH.setNow(169)
  getterH.controller:tick()
  assertEqual(#loginCalls, 2, "deferred result waits until its cooldown deadline")
  getterH.setNow(170)
  getterH.controller:tick()
  assertEqual(#loginCalls, 3, "deferred result retries at cooldown deadline")

  -- Overlapping success must preserve an unexpired cooldown recorded by the
  -- other concurrent login attempt.
  local overlap = newHarness({
    config = config({ remember_password = true, base_url = A, refresh_seconds = 5 }),
    now = 100,
    loadResult = { ok = true, secret = "overlap-rate-secret" },
  })
  overlap.controller:start()
  assertEqual(#overlap.loginCalls, 1, "overlap initial login dispatched")
  overlap.settings.refresh_seconds = 30
  overlap.controller:onConfigChanged()
  assertEqual(#overlap.loginCalls, 2, "overlap reload dispatches second login")
  overlap.loginCalls[1].callback({
    outcome = "connection_error",
    reason = "Too many login attempts; try again later",
    rate_limited = true,
    retry_after = 120,
  })
  overlap.loginCalls[2].callback({
    outcome = "success",
    cookie = "auth_token=overlap-rate-cookie",
  })
  assertEqual(overlap.controller:getState().status, "connected", "overlapping success connects")
  overlap.controller:handleSessionRejected("Session expired")
  assertEqual(#overlap.loginCalls, 2, "renewal respects unexpired overlapping cooldown")
  assertEqual(overlap.controller:getState().status, "connection_error",
    "renewal waits in rate-limit state")
  overlap.setNow(219)
  overlap.controller:tick()
  assertEqual(#overlap.loginCalls, 2, "renewal waits before preserved cooldown deadline")
  overlap.setNow(220)
  overlap.controller:tick()
  assertEqual(#overlap.loginCalls, 3, "renewal starts at preserved cooldown deadline")

  -- A scope-wide previous failed save must not mark a new credential as already
  -- attempted after same-server reload.
  local tokenFiles = {}
  local tokenDir = "/data/observer-token-save-attempt-test"
  local tokenStored = { [A] = "token-old-secret" }
  local storeCalls = {}
  local tokenH = newHarness({
    config = config({ remember_password = true, base_url = A, refresh_seconds = 5 }),
    now = 200,
    files = tokenFiles,
    dataDir = tokenDir,
    writeFile = function(path, content) tokenFiles[path] = content; return true end,
    readFile = function(path)
      if tokenFiles[path] == nil then return nil, "not found" end
      return tokenFiles[path]
    end,
    fileExists = function(path) return tokenFiles[path] ~= nil end,
    removeFile = function(path) tokenFiles[path] = nil; return true end,
    loadHandler = function(scope, callback)
      callback({ ok = true, secret = tokenStored[scope] })
      return true
    end,
    storeHandler = function(scope, secret, callback)
      storeCalls[#storeCalls + 1] = { scope = scope, secret = secret }
      if secret == "failed-prior-credential" then
        callback({ ok = false, error = "raw-prior-save-failure" })
        return true
      end
      tokenStored[scope] = secret
      callback({ ok = true })
      return true
    end,
  })
  tokenH.controller:start()
  tokenH.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=token-old-cookie" })
  assertTrue(tokenH.controller:login("failed-prior-credential"), "prior credential login starts")
  tokenH.loginCalls[2].callback({ outcome = "success", cookie = "auth_token=token-failed-cookie" })
  assertEqual(#storeCalls, 1, "prior credential save attempt recorded")
  assertEqual(tokenH.controller:getState().storage_status, "failed", "prior credential save failed")
  assertTrue(tokenH.controller:login("current-replacement-credential"), "current replacement starts")
  assertEqual(#tokenH.loginCalls, 3, "current replacement login dispatched")
  tokenH.settings.refresh_seconds = 30
  tokenH.controller:onConfigChanged()
  assertEqual(#tokenH.loginCalls, 4, "reload resumes current replacement login")
  tokenH.loginCalls[4].callback({
    outcome = "success",
    cookie = "auth_token=token-current-cookie",
  })
  assertEqual(#storeCalls, 2, "current replacement attempts its own save after reload")
  assertEqual(storeCalls[2].secret, "current-replacement-credential",
    "current replacement save uses its own password")
  local tokenState = tokenH.controller:getState()
  assertEqual(tokenState.storage_status, "saved", "current replacement save succeeds")
  assertEqual(tokenState.storage_warning, nil, "current replacement save clears prior warning")

  -- Successful keyring write with failed marker removal must not claim saved on
  -- renewal; retry cleanup without rewriting the password.
  local cleanupFiles = {}
  local cleanupDir = "/data/observer-cleanup-retry-test"
  local cleanupStored = { [A] = "cleanup-old-secret" }
  local cleanupStores = {}
  local failMarkerRemove = true
  local cleanupH = newHarness({
    config = config({ remember_password = true, base_url = A, refresh_seconds = 5 }),
    now = 300,
    files = cleanupFiles,
    dataDir = cleanupDir,
    writeFile = function(path, content) cleanupFiles[path] = content; return true end,
    readFile = function(path)
      if cleanupFiles[path] == nil then return nil, "not found" end
      return cleanupFiles[path]
    end,
    fileExists = function(path) return cleanupFiles[path] ~= nil end,
    removeFile = function(path)
      if failMarkerRemove and path:find(".superseded-", 1, true) then return false end
      cleanupFiles[path] = nil
      return true
    end,
    loadHandler = function(scope, callback)
      callback({ ok = true, secret = cleanupStored[scope] })
      return true
    end,
    storeHandler = function(scope, secret, callback)
      cleanupStores[#cleanupStores + 1] = { scope = scope, secret = secret }
      cleanupStored[scope] = secret
      callback({ ok = true })
      return true
    end,
  })
  cleanupH.controller:start()
  cleanupH.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=cleanup-old-cookie" })
  assertTrue(cleanupH.controller:login("cleanup-replacement-secret"), "cleanup replacement starts")
  cleanupH.loginCalls[2].callback({ outcome = "success", cookie = "auth_token=cleanup-new-cookie" })
  assertEqual(#cleanupStores, 1, "cleanup keyring write succeeded once")
  local afterFailedCleanup = cleanupH.controller:getState()
  assertEqual(afterFailedCleanup.storage_status, "failed", "failed marker cleanup preserves failed status")
  assertTrue(contains(afterFailedCleanup.storage_warning or "", "save password"),
    "failed marker cleanup preserves warning")
  assertEqual(afterFailedCleanup.remembered, false, "unconfirmed cleanup does not claim remembered")
  cleanupH.controller:handleSessionRejected("Session expired")
  assertEqual(#cleanupH.loginCalls, 3, "first renewal login starts")
  cleanupH.loginCalls[3].callback({ outcome = "success", cookie = "auth_token=cleanup-renew1-cookie" })
  assertEqual(#cleanupStores, 1, "renewal retries cleanup without rewriting password")
  local afterFailedRenewal = cleanupH.controller:getState()
  assertEqual(afterFailedRenewal.storage_status, "failed", "renewal preserves failed cleanup status")
  assertTrue(contains(afterFailedRenewal.storage_warning or "", "save password"),
    "renewal preserves cleanup warning")
  assertEqual(afterFailedRenewal.remembered, false, "renewal does not claim saved before cleanup")
  failMarkerRemove = false
  cleanupH.controller:handleSessionRejected("Session expired")
  assertEqual(#cleanupH.loginCalls, 4, "second renewal login starts")
  cleanupH.loginCalls[4].callback({ outcome = "success", cookie = "auth_token=cleanup-renew2-cookie" })
  assertEqual(#cleanupStores, 1, "cleanup retry still does not rewrite password")
  local afterCleanup = cleanupH.controller:getState()
  assertEqual(afterCleanup.storage_status, "saved", "confirmed marker removal reports saved")
  assertEqual(afterCleanup.storage_warning, nil, "confirmed marker removal clears warning")
  assertEqual(afterCleanup.remembered, true, "confirmed marker removal reports remembered")
  local remainingCleanupMarkers = 0
  for path in pairs(cleanupFiles) do
    if path:find(".superseded-", 1, true) then remainingCleanupMarkers = remainingCleanupMarkers + 1 end
  end
  assertEqual(remainingCleanupMarkers, 0, "cleanup retry removes marker")
  assertSecretsAbsent(cleanupH.emits, {
    "cleanup-old-secret", "cleanup-replacement-secret",
    "auth_token=cleanup-old-cookie", "auth_token=cleanup-new-cookie",
    "auth_token=cleanup-renew1-cookie", "auth_token=cleanup-renew2-cookie",
  }, "cleanup retry emits")
end

-- 40. Server-change forwarding gate, policy-denial credential preservation,
-- and guard-cleanup reload continuation.
do
  local A = "http://a.example:20128"
  local B = "http://b.example:20128"

  -- Server change must not forward a session-only password whose save failed.
  local files = {}
  local dataDir = "/data/observer-server-gate-test"
  local loadCalls = {}
  local gate = newHarness({
    config = config({ remember_password = true, base_url = A, refresh_seconds = 5 }),
    now = 100,
    files = files,
    dataDir = dataDir,
    writeFile = function(path, content) files[path] = content; return true end,
    readFile = function(path)
      if files[path] == nil then return nil, "not found" end
      return files[path]
    end,
    fileExists = function(path) return files[path] ~= nil end,
    removeFile = function(path) files[path] = nil; return true end,
    loadHandler = function(scope, callback)
      loadCalls[#loadCalls + 1] = scope
      if scope == A then
        callback({ ok = true, secret = "server-gate-stored-secret" })
      else
        callback({ ok = true, secret = nil })
      end
      return true
    end,
    storeHandler = function(_, _, callback)
      callback({ ok = false, error = "raw-server-gate-save-failure" })
      return true
    end,
  })
  gate.controller:start()
  gate.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=server-gate-old-cookie" })
  assertTrue(gate.controller:login("session-only-failed-secret"), "failed-save password accepted")
  gate.loginCalls[2].callback({ outcome = "success", cookie = "auth_token=server-gate-new-cookie" })
  assertEqual(#gate.secretStoreCalls.store, 1, "failed-save credential attempted once")
  assertEqual(gate.controller:getState().storage_status, "failed", "failed-save credential not remembered")
  gate.settings.base_url = B
  gate.controller:onConfigChanged()
  assertEqual(#loadCalls, 2, "new server loads its own remembered scope")
  assertEqual(loadCalls[2], B, "new server lookup targets B scope")
  assertEqual(#gate.loginCalls, 2, "failed-save password not forwarded to new server")
  assertEqual(gate.controller:getState().status, "unconfigured", "new server waits for setup/own credential")
  for _, call in ipairs(gate.loginCalls) do
    assertTrue(call.password ~= "session-only-failed-secret" or call.base_url == A,
      "session-only failed password never sent to B")
  end
  assertSecretsAbsent(gate.emits, { "session-only-failed-secret", "raw-server-gate-save-failure" },
    "server gate emits")

  -- Policy denial keeps the saved credential intact for automatic and manual logins.
  local policyHarness = newHarness({
    config = config({ remember_password = true, base_url = A }),
    now = 200,
    loadResult = { ok = true, secret = "policy-old-stored-secret" },
  })
  policyHarness.controller:start()
  policyHarness.loginCalls[1].callback({
    outcome = "policy_denied",
    reason = "Dashboard access through the tunnel is disabled on 9Router",
  })
  local blocked = policyHarness.controller:getState()
  assertEqual(blocked.status, "authentication_required", "policy denial requires attention")
  assertTrue(contains(blocked.reason or "", "tunnel"), "policy reason kept")
  assertEqual(blocked.remembered, true, "policy denial preserves remembered flag")
  assertEqual(blocked.storage_status, "saved", "policy denial preserves saved status")
  assertEqual(#policyHarness.secretStoreCalls.erase, 0, "policy denial erases no stored credential")
  assertEqual(#policyHarness.secretStoreCalls.store, 0, "policy denial stores nothing")

  local manualFiles = {}
  local manualPolicy = newHarness({
    config = config({ remember_password = true, base_url = A }),
    now = 300,
    files = manualFiles,
    dataDir = "/data/observer-policy-manual-test",
    writeFile = function(path, content) manualFiles[path] = content; return true end,
    readFile = function(path)
      if manualFiles[path] == nil then return nil, "not found" end
      return manualFiles[path]
    end,
    fileExists = function(path) return manualFiles[path] ~= nil end,
    removeFile = function(path) manualFiles[path] = nil; return true end,
    loadResult = { ok = true, secret = "manual-policy-old-secret" },
  })
  manualPolicy.controller:start()
  manualPolicy.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=manual-policy-old-cookie" })
  assertTrue(manualPolicy.controller:login("manual-policy-blocked-secret"), "manual replacement starts")
  manualPolicy.loginCalls[2].callback({
    outcome = "policy_denied",
    reason = "Change the default password on the 9Router host first",
  })
  local manualBlocked = manualPolicy.controller:getState()
  assertEqual(manualBlocked.status, "authentication_required", "manual policy denial requires attention")
  assertTrue(contains(manualBlocked.reason or "", "default password"), "manual policy reason kept")
  assertEqual(manualBlocked.remembered, true, "manual policy denial preserves old remembered state")
  assertEqual(manualBlocked.storage_status, "saved", "manual policy denial preserves old saved state")
  assertEqual(#manualPolicy.secretStoreCalls.erase, 0, "manual policy denial erases no saved credential")
  for path in pairs(manualFiles) do
    assertTrue(not path:find(".superseded-", 1, true) and not path:find(".erase-pending-", 1, true),
      "manual policy denial clears replacement guard markers")
  end
  assertSecretsAbsent(manualPolicy.emits, {
    "manual-policy-old-secret", "manual-policy-blocked-secret", "manual-policy-old-cookie",
  }, "manual policy emits")

  -- Same-server reload during guard cleanup preserves pending cleanup and retries
  -- marker removal without rewriting the password.
  local cleanupFiles = {}
  local cleanupDir = "/data/observer-cleanup-reload-test"
  local cleanupStored = { [A] = "cleanup-reload-old-secret" }
  local cleanupStoreCalls = {}
  local failMarkerRemove = true
  local cleanupReload = newHarness({
    config = config({ remember_password = true, base_url = A, refresh_seconds = 5 }),
    now = 400,
    files = cleanupFiles,
    dataDir = cleanupDir,
    writeFile = function(path, content) cleanupFiles[path] = content; return true end,
    readFile = function(path)
      if cleanupFiles[path] == nil then return nil, "not found" end
      return cleanupFiles[path]
    end,
    fileExists = function(path) return cleanupFiles[path] ~= nil end,
    removeFile = function(path)
      if failMarkerRemove and path:find(".superseded-", 1, true) then return false end
      cleanupFiles[path] = nil
      return true
    end,
    loadHandler = function(scope, callback)
      callback({ ok = true, secret = cleanupStored[scope] })
      return true
    end,
    storeHandler = function(scope, secret, callback)
      cleanupStoreCalls[#cleanupStoreCalls + 1] = { scope = scope, secret = secret }
      cleanupStored[scope] = secret
      callback({ ok = true })
      return true
    end,
  })
  cleanupReload.controller:start()
  cleanupReload.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=cleanup-reload-old-cookie" })
  assertTrue(cleanupReload.controller:login("cleanup-reload-replacement-secret"),
    "cleanup reload replacement starts")
  cleanupReload.loginCalls[2].callback({
    outcome = "success", cookie = "auth_token=cleanup-reload-new-cookie",
  })
  assertEqual(#cleanupStoreCalls, 1, "cleanup reload initial store write succeeded")
  local beforeReload = cleanupReload.controller:getState()
  assertEqual(beforeReload.storage_status, "failed", "failed marker cleanup waits for reload")
  assertTrue(contains(beforeReload.storage_warning or "", "save password"),
    "failed marker cleanup warns before reload")
  failMarkerRemove = false
  cleanupReload.settings.refresh_seconds = 30
  cleanupReload.controller:onConfigChanged()
  assertEqual(#cleanupReload.loginCalls, 3, "same-server reload resumes replacement login")
  cleanupReload.loginCalls[3].callback({
    outcome = "success", cookie = "auth_token=cleanup-reload-reinit-cookie",
  })
  assertEqual(#cleanupStoreCalls, 1, "reload cleanup retries marker removal without password rewrite")
  local afterReload = cleanupReload.controller:getState()
  assertEqual(afterReload.storage_status, "saved", "reload cleanup confirms saved state")
  assertEqual(afterReload.storage_warning, nil, "reload cleanup clears warning")
  assertEqual(afterReload.remembered, true, "reload cleanup confirms remembered")
  local cleanupMarkers = 0
  for path in pairs(cleanupFiles) do
    if path:find(".superseded-", 1, true) then cleanupMarkers = cleanupMarkers + 1 end
  end
  assertEqual(cleanupMarkers, 0, "reload cleanup removes superseded marker")
  assertSecretsAbsent(cleanupReload.emits, {
    "cleanup-reload-old-secret", "cleanup-reload-replacement-secret",
    "auth_token=cleanup-reload-old-cookie", "auth_token=cleanup-reload-new-cookie",
    "auth_token=cleanup-reload-reinit-cookie",
  }, "cleanup reload emits")
end

-- 41. Policy restoration guards, transient/stale replacement fallback, and
-- server-change keyring preference/rollback safety.
do
  local A = "http://a.example:20128"
  local B = "http://b.example:20128"

  -- Fallback erase succeeded before a 403 policy denial: old entry is gone, so
  -- do not restore it as remembered/saved.
  local eraseFiles = {}
  local erasedStored = { [A] = "policy-fallback-old-secret" }
  local eraseCallbacks = {}
  local fallbackErase = newHarness({
    config = config({ remember_password = true, base_url = A }),
    now = 100,
    files = eraseFiles,
    dataDir = "/data/observer-policy-fallback-erased-test",
    writeFile = function(path, content)
      if path:find(".superseded-", 1, true) then return false end
      eraseFiles[path] = content
      return true
    end,
    readFile = function(path)
      if eraseFiles[path] == nil then return nil, "not found" end
      return eraseFiles[path]
    end,
    fileExists = function(path) return eraseFiles[path] ~= nil end,
    removeFile = function(path) eraseFiles[path] = nil; return true end,
    loadHandler = function(scope, callback)
      callback({ ok = true, secret = erasedStored[scope] })
      return true
    end,
    eraseHandler = function(scope, callback)
      eraseCallbacks[#eraseCallbacks + 1] = { scope = scope, callback = callback }
      erasedStored[scope] = nil
      callback({ ok = true })
      return true
    end,
    storeHandler = function(scope, secret, callback)
      erasedStored[scope] = secret
      callback({ ok = true })
      return true
    end,
  })
  fallbackErase.controller:start()
  fallbackErase.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=policy-fallback-old-cookie" })
  assertTrue(fallbackErase.controller:login("policy-fallback-replacement"), "fallback policy login accepted")
  assertEqual(#eraseCallbacks, 1, "fallback erase ran for policy replacement")
  assertEqual(#fallbackErase.loginCalls, 2, "replacement login resumed after fallback erase")
  fallbackErase.loginCalls[2].callback({
    outcome = "policy_denied",
    reason = "Dashboard access through the tunnel is disabled on 9Router",
  })
  local erasedPolicy = fallbackErase.controller:getState()
  assertEqual(erasedPolicy.status, "authentication_required", "policy denial after erased old entry requires action")
  assertEqual(erasedPolicy.remembered, false, "erased old entry is not restored as remembered")
  assertEqual(erasedPolicy.storage_status, "not_requested", "erased old entry is not restored as saved")
  assertEqual(#fallbackErase.secretStoreCalls.erase, 1, "only fallback erase touched keyring")
  local markerAfterErasedPolicy = 0
  for path in pairs(eraseFiles) do
    if path:find(".superseded-", 1, true) then markerAfterErasedPolicy = markerAfterErasedPolicy + 1 end
  end
  assertEqual(markerAfterErasedPolicy, 0, "policy denial leaves no replacement guard marker")

  -- Marker cleanup failure during policy denial must not report the old entry
  -- as restored/saved.
  local cleanupFiles = {}
  local cleanupFail = newHarness({
    config = config({ remember_password = true, base_url = A }),
    now = 150,
    files = cleanupFiles,
    dataDir = "/data/observer-policy-cleanup-fail-test",
    writeFile = function(path, content) cleanupFiles[path] = content; return true end,
    readFile = function(path)
      if cleanupFiles[path] == nil then return nil, "not found" end
      return cleanupFiles[path]
    end,
    fileExists = function(path) return cleanupFiles[path] ~= nil end,
    removeFile = function(path)
      if path:find(".superseded-", 1, true) then return false end
      cleanupFiles[path] = nil
      return true
    end,
    loadResult = { ok = true, secret = "policy-cleanup-old-secret" },
  })
  cleanupFail.controller:start()
  cleanupFail.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=policy-cleanup-old-cookie" })
  cleanupFail.controller:login("policy-cleanup-replacement")
  cleanupFail.loginCalls[2].callback({
    outcome = "policy_denied",
    reason = "Login blocked by 9Router policy",
  })
  local unconfirmedPolicy = cleanupFail.controller:getState()
  assertEqual(unconfirmedPolicy.remembered, false, "unconfirmed guard cleanup is not remembered")
  assertEqual(unconfirmedPolicy.storage_status, "failed", "unconfirmed guard cleanup keeps failed status")
  assertTrue(contains(unconfirmedPolicy.storage_warning or "", "save password"),
    "unconfirmed guard cleanup keeps warning")
  assertEqual(#cleanupFail.secretStoreCalls.erase, 0, "policy denial erases no old entry")

  -- Replacement fallback survives a transient 429 retry and restores old state
  -- if the retried login is policy-denied.
  local transientFiles = {}
  local transient = newHarness({
    config = config({ remember_password = true, base_url = A, refresh_seconds = 5 }),
    now = 200,
    files = transientFiles,
    dataDir = "/data/observer-policy-transient-429-test",
    writeFile = function(path, content) transientFiles[path] = content; return true end,
    readFile = function(path)
      if transientFiles[path] == nil then return nil, "not found" end
      return transientFiles[path]
    end,
    fileExists = function(path) return transientFiles[path] ~= nil end,
    removeFile = function(path) transientFiles[path] = nil; return true end,
    loadResult = { ok = true, secret = "transient-old-stored-secret" },
  })
  transient.controller:start()
  transient.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=transient-old-cookie" })
  transient.controller:login("transient-replacement-secret")
  transient.loginCalls[2].callback({
    outcome = "connection_error",
    reason = "Too many login attempts; try again later",
    rate_limited = true,
    retry_after = 2,
  })
  assertEqual(transient.controller:getState().status, "connection_error", "replacement 429 waits")
  transient.setNow(202)
  transient.controller:tick()
  assertEqual(#transient.loginCalls, 3, "replacement retries after transient 429")
  assertEqual(transient.loginCalls[3].password, "transient-replacement-secret",
    "retry keeps replacement credential")
  transient.loginCalls[3].callback({
    outcome = "policy_denied",
    reason = "Dashboard access through the tunnel is disabled on 9Router",
  })
  local transientPolicy = transient.controller:getState()
  assertEqual(transientPolicy.remembered, true, "transient retry preserves old remembered state")
  assertEqual(transientPolicy.storage_status, "saved", "transient retry preserves old saved state")
  assertEqual(transientPolicy.storage_warning, nil, "restored old state clears guard warning")
  assertEqual(#transient.secretStoreCalls.erase, 0, "policy denial retains old stored credential")

  -- A stale callback from an older generation must not clear a newer attempt's
  -- fallback snapshot.
  local staleFiles = {}
  local stale = newHarness({
    config = config({ remember_password = true, base_url = A, refresh_seconds = 5 }),
    now = 300,
    files = staleFiles,
    dataDir = "/data/observer-policy-stale-callback-test",
    writeFile = function(path, content) staleFiles[path] = content; return true end,
    readFile = function(path)
      if staleFiles[path] == nil then return nil, "not found" end
      return staleFiles[path]
    end,
    fileExists = function(path) return staleFiles[path] ~= nil end,
    removeFile = function(path) staleFiles[path] = nil; return true end,
    loadResult = { ok = true, secret = "stale-old-stored-secret" },
  })
  stale.controller:start()
  stale.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=stale-old-cookie" })
  stale.controller:login("stale-replacement-secret")
  assertEqual(#stale.loginCalls, 2, "stale test first replacement login pending")
  stale.settings.refresh_seconds = 30
  stale.controller:onConfigChanged()
  assertEqual(#stale.loginCalls, 3, "reload starts newer replacement login generation")
  stale.loginCalls[2].callback({
    outcome = "policy_denied",
    reason = "stale old generation policy callback",
  })
  assertEqual(stale.controller:getState().status, "connecting",
    "stale policy callback cannot mutate newer generation")
  stale.loginCalls[3].callback({
    outcome = "policy_denied",
    reason = "Dashboard access through the tunnel is disabled on 9Router",
  })
  local stalePolicy = stale.controller:getState()
  assertEqual(stalePolicy.remembered, true, "stale callback did not clear fallback snapshot")
  assertEqual(stalePolicy.storage_status, "saved", "newer policy denial restores remembered state")
  assertEqual(#stale.secretStoreCalls.erase, 0, "stale policy denial does not erase old stored credential")

  -- Server change tries remembered A credentials first even when B has its
  -- own saved keyring entry; a successful trial then saves under B's scope.
  local preferFiles = {}
  local preferStored = { [A] = "server-a-secret", [B] = "server-b-keyring-secret" }
  local preferLoads = {}
  local preferStores = {}
  local prefer = newHarness({
    config = config({ remember_password = true, base_url = A }),
    now = 400,
    files = preferFiles,
    dataDir = "/data/observer-server-prefer-b-test",
    writeFile = function(path, content) preferFiles[path] = content; return true end,
    readFile = function(path)
      if preferFiles[path] == nil then return nil, "not found" end
      return preferFiles[path]
    end,
    fileExists = function(path) return preferFiles[path] ~= nil end,
    removeFile = function(path) preferFiles[path] = nil; return true end,
    loadHandler = function(scope, callback)
      preferLoads[#preferLoads + 1] = scope
      callback({ ok = true, secret = preferStored[scope] })
      return true
    end,
    storeHandler = function(scope, secret, callback)
      preferStores[#preferStores + 1] = { scope = scope, secret = secret }
      preferStored[scope] = secret
      callback({ ok = true })
      return true
    end,
  })
  prefer.controller:start()
  prefer.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=prefer-a-cookie" })
  prefer.settings.base_url = B
  prefer.controller:onConfigChanged()
  assertEqual(#preferLoads, 1, "server change does not consult B keyring before A trial")
  assertEqual(#prefer.loginCalls, 2, "remembered A trial starts on server change")
  assertEqual(prefer.loginCalls[2].base_url, B, "trial-first login targets new server")
  assertEqual(prefer.loginCalls[2].password, "server-a-secret",
    "trial-first uses remembered A credential, not B keyring entry")
  assertEqual(preferStored[B], "server-b-keyring-secret",
    "B stored entry remains unchanged before trial outcome")
  local preferMarkers = 0
  for path in pairs(preferFiles) do
    if path:find(".superseded-", 1, true) or path:find(".erase-pending-", 1, true) then
      preferMarkers = preferMarkers + 1
    end
  end
  assertEqual(preferMarkers, 0, "trial-first login writes no replacement guard marker")
  prefer.loginCalls[2].callback({ outcome = "success", cookie = "auth_token=prefer-b-cookie" })
  assertEqual(#preferStores, 1, "successful A trial saves remembered credential under B")
  assertEqual(preferStores[1].scope, B, "A trial success stores under B scope")
  assertEqual(preferStores[1].secret, "server-a-secret", "B scope receives A remembered credential")
  assertEqual(preferStored[B], "server-a-secret", "B entry updated only after trial success")
  assertEqual(prefer.controller:getState().storage_status, "saved", "trial-first login stays saved")

  -- When B has no keyring entry, forwarding A must not write B guards or strand
  -- a later B saved credential on 401/403.
  local carryFiles = {}
  local carryStored = { [A] = "server-a-carry-secret" }
  local carry = newHarness({
    config = config({ remember_password = true, base_url = A }),
    now = 500,
    files = carryFiles,
    dataDir = "/data/observer-server-carry-fallback-test",
    writeFile = function(path, content) carryFiles[path] = content; return true end,
    readFile = function(path)
      if carryFiles[path] == nil then return nil, "not found" end
      return carryFiles[path]
    end,
    fileExists = function(path) return carryFiles[path] ~= nil end,
    removeFile = function(path) carryFiles[path] = nil; return true end,
    loadHandler = function(scope, callback)
      callback({ ok = true, secret = carryStored[scope] })
      return true
    end,
  })
  carry.controller:start()
  carry.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=carry-a-cookie" })
  carry.settings.base_url = B
  carry.controller:onConfigChanged()
  assertEqual(#carry.loginCalls, 2, "missing B keyring falls back to confirmed A credential")
  assertEqual(carry.loginCalls[2].password, "server-a-carry-secret", "fallback forwards A password")
  local carryMarkers = 0
  for path in pairs(carryFiles) do
    if path:find(".superseded-", 1, true) or path:find(".erase-pending-", 1, true) then
      carryMarkers = carryMarkers + 1
    end
  end
  assertEqual(carryMarkers, 0, "forwarded A trial writes no new-server guard marker")
  carry.loginCalls[2].callback({ outcome = "rejected", reason = "Password rejected" })
  assertEqual(#carry.secretStoreCalls.erase, 0, "rejected forwarded A password erases no new-server entry")
  assertEqual(carry.controller:getState().status, "authentication_required",
    "rejected forwarded credential requires new password")
  carryStored[B] = "server-b-later-saved-secret"
  carry.controller:onConfigChanged()
  assertEqual(#carry.loginCalls, 2, "rejected forwarded trial stays correction-required on reload")
  assertEqual(carry.controller:getState().status, "authentication_required",
    "reload keeps correction-required state")
  assertTrue(carry.controller:refresh(), "refresh accepted in correction-required state")
  assertEqual(#carry.loginCalls, 2, "refresh does not resubmit forwarded trial or load B keyring")
  assertEqual(carryStored[B], "server-b-later-saved-secret", "B stored entry preserved")
  assertEqual(#carry.secretStoreCalls.erase, 0, "preserved B entry is not erased")
  assertTrue(carry.controller:login("server-b-corrected-secret"), "explicit correction login accepted")
  assertEqual(#carry.loginCalls, 3, "explicit correction starts one login")
  assertEqual(carry.loginCalls[3].base_url, B, "corrected login targets B")
  assertEqual(carry.loginCalls[3].password, "server-b-corrected-secret",
    "correction uses manually entered password")
end

-- 42. Trial-first server-change lifecycle, remember-off gating, guarded save
-- return with remembered A, B-keyring preservation, and remember-off policy.
do
  local A = "http://a.example:20128"
  local B = "http://b.example:20128"
  local C = "http://c.example:20128"

  -- Trial-first A->B login preserves escalated retry backoff across transient
  -- connection failures and never consults B's keyring before the trial.
  do
    local stored = { [A] = "trial-a-secret", [B] = "trial-b-keyring-secret" }
    local loads = {}
    local h = newHarness({
      config = config({ remember_password = true, base_url = A, refresh_seconds = 5 }),
      now = 100,
      files = {},
      dataDir = "/data/observer-forward-trial-retry-test",
      loadHandler = function(scope, callback)
        loads[#loads + 1] = scope
        if scope == A then
          callback({ ok = true, secret = stored[A] })
          return true
        end
        callback({ ok = true, secret = stored[scope] })
        return true
      end,
    })
    h.controller:start()
    h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=trial-a-cookie" })
    assertEqual(h.controller:getState().storage_status, "saved", "trial source A saved")
    h.settings.base_url = B
    h.controller:onConfigChanged()
    assertEqual(#loads, 1, "server change starts A trial before B keyring lookup")
    assertEqual(#h.loginCalls, 2, "server change starts A trial login")
    assertEqual(h.loginCalls[2].base_url, B, "trial login targets B")
    assertEqual(h.loginCalls[2].password, "trial-a-secret", "trial login uses A credential")
    h.loginCalls[2].callback({ outcome = "connection_error", reason = "Unable to reach 9Router" })
    assertEqual(h.controller:getState().status, "connection_error", "trial transport failure is connection error")
    h.setNow(102)
    h.controller:tick()
    assertEqual(#h.loginCalls, 3, "trial retries at initial backoff")
    assertEqual(h.loginCalls[3].password, "trial-a-secret", "retry keeps A trial")
    h.loginCalls[3].callback({ outcome = "connection_error", reason = "Unable to reach 9Router" })
    h.setNow(104)
    h.controller:tick()
    assertEqual(#h.loginCalls, 3, "trial retry waits escalated backoff")
    h.setNow(106)
    h.controller:tick()
    assertEqual(#h.loginCalls, 4, "trial retry resumes after escalated backoff")
    assertEqual(h.loginCalls[4].password, "trial-a-secret", "escalated retry keeps A trial")
    h.loginCalls[4].callback({ outcome = "success", cookie = "auth_token=trial-b-cookie" })
    assertEqual(h.controller:getState().status, "connected", "forwarded trial connects")
    assertSecretsAbsent(h.emits, { "trial-a-secret", "trial-b-keyring-secret" }, "trial retry emits")
  end

  -- Switching away discards the scoped trial permanently, including when later
  -- returning to B.
  do
    local stored = { [A] = "switch-trial-a-secret" }
    local pending = {}
    local h = newHarness({
      config = config({ remember_password = true, base_url = A, refresh_seconds = 5 }),
      now = 200,
      files = {},
      dataDir = "/data/observer-forward-trial-switch-test",
      loadHandler = function(scope, callback)
        if scope == A then
          callback({ ok = true, secret = stored[A] })
          return true
        end
        pending[#pending + 1] = { scope = scope, callback = callback }
        return true
      end,
    })
    h.controller:start()
    h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=switch-a-cookie" })
    h.settings.base_url = B
    h.controller:onConfigChanged()
    assertEqual(#pending, 0, "trial-first switch to B does not lookup B keyring")
    assertEqual(#h.loginCalls, 2, "trial to B starts")
    local oldBCallback = h.loginCalls[2].callback
    h.settings.base_url = C
    h.controller:onConfigChanged()
    assertEqual(pending[#pending].scope, C, "switch to C discards B trial and starts C lookup")
    pending[#pending].callback({ ok = true, secret = nil })
    assertEqual(#h.loginCalls, 2, "switching away never forwards A password to C")
    assertEqual(h.controller:getState().status, "unconfigured", "C has no credential after discarded trial")
    oldBCallback({ outcome = "success", cookie = "auth_token=stale-b-cookie" })
    assertEqual(h.controller:getState().status, "unconfigured", "stale B trial callback cannot connect C")
    h.settings.base_url = B
    h.controller:onConfigChanged()
    assertEqual(pending[#pending].scope, B, "returning to B performs fresh B lookup")
    pending[#pending].callback({ ok = true, secret = nil })
    assertEqual(#h.loginCalls, 2, "returning to B does not resurrect discarded A trial")
    assertEqual(h.controller:getState().status, "unconfigured", "B asks for setup after trial discard")
  end

  -- Manual login and logout each discard a trial.
  do
    local stored = { [A] = "manual-trial-a-secret" }
    local pending = {}
    local h = newHarness({
      config = config({ remember_password = true, base_url = A, refresh_seconds = 5 }),
      now = 300,
      files = {},
      dataDir = "/data/observer-forward-trial-manual-test",
      loadHandler = function(scope, callback)
        if scope == A then
          callback({ ok = true, secret = stored[A] })
          return true
        end
        pending[#pending + 1] = { scope = scope, callback = callback }
        return true
      end,
    })
    h.controller:start()
    h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=manual-a-cookie" })
    h.settings.base_url = B
    h.controller:onConfigChanged()
    assertEqual(#h.loginCalls, 2, "trial to B starts before manual replacement")
    h.loginCalls[2].callback({ outcome = "connection_error", reason = "Unable to reach 9Router" })
    assertTrue(h.controller:login("manual-b-secret"), "manual login replaces retained trial")
    assertEqual(h.loginCalls[3].base_url, B, "manual login targets B")
    assertEqual(h.loginCalls[3].password, "manual-b-secret", "manual login uses entered password")
    h.loginCalls[3].callback({ outcome = "rejected", reason = "Password rejected" })
    h.controller:retry()
    assertEqual(pending[#pending].scope, B, "post-manual retry consults B keyring")
    pending[#pending].callback({ ok = true, secret = nil })
    assertEqual(#h.loginCalls, 3, "manual login discards A trial")
    assertEqual(h.controller:getState().status, "unconfigured", "B awake without forwarded A after manual")
  end

  do
    local stored = { [A] = "logout-trial-a-secret" }
    local pending = {}
    local h = newHarness({
      config = config({ remember_password = true, base_url = A, refresh_seconds = 5 }),
      now = 400,
      files = {},
      dataDir = "/data/observer-forward-trial-logout-test",
      loadHandler = function(scope, callback)
        if scope == A then
          callback({ ok = true, secret = stored[A] })
          return true
        end
        pending[#pending + 1] = { scope = scope, callback = callback }
        return true
      end,
    })
    h.controller:start()
    h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=logout-a-cookie" })
    h.settings.base_url = B
    h.controller:onConfigChanged()
    assertEqual(#h.loginCalls, 2, "trial to B starts before logout")
    h.loginCalls[2].callback({ outcome = "connection_error", reason = "Unable to reach 9Router" })
    h.controller:logout()
    assertEqual(h.controller:getState().base_url, B, "logout stays scoped to B")
    h.controller:retry()
    assertEqual(pending[#pending].scope, B, "post-logout retry consults B keyring")
    pending[#pending].callback({ ok = true, secret = nil })
    assertEqual(#h.loginCalls, 2, "logout discards retained A trial")
    assertEqual(h.controller:getState().status, "unconfigured", "no A password forwarded after logout")
  end

  -- Remember-off during a forwarded trial same-server reload must not re-send
  -- the revoked trial or touch B's own keyring entry.
  do
    local stored = { [A] = "gate-trial-a-secret", [B] = "gate-trial-b-keyring-secret" }
    local loads = {}
    local h = newHarness({
      config = config({ remember_password = true, base_url = A, refresh_seconds = 5 }),
      now = 450,
      files = {},
      dataDir = "/data/observer-forward-trial-remember-off-test",
      loadHandler = function(scope, callback)
        loads[#loads + 1] = scope
        callback({ ok = true, secret = stored[scope] })
        return true
      end,
    })
    h.controller:start()
    h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=gate-trial-a-cookie" })
    h.settings.base_url = B
    h.controller:onConfigChanged()
    assertEqual(#h.loginCalls, 2, "A trial starts for B before remember changes")
    assertEqual(h.loginCalls[2].password, "gate-trial-a-secret", "trial uses A credential")
    h.settings.remember_password = false
    h.controller:onConfigChanged()
    assertEqual(#h.loginCalls, 2, "remember-off same-server reload does not reuse revoked trial")
    assertEqual(#loads, 1, "remember-off reload does not consult B keyring")
    local gated = h.controller:getState()
    assertEqual(gated.status, "unconfigured", "remember-off discards trial and asks for password")
    assertEqual(gated.remembered, false, "remember-off trial gate has no remembered claim")
    assertEqual(gated.storage_status, "not_requested", "remember-off trial gate has no saved claim")
    h.loginCalls[2].callback({ outcome = "success", cookie = "auth_token=late-trial-cookie" })
    assertEqual(h.controller:getState().status, "unconfigured", "stale trial callback cannot connect after gate")
    assertEqual(stored[B], "gate-trial-b-keyring-secret", "B keyring entry untouched by trial and gate")
    assertEqual(#h.secretStoreCalls.store, 0, "remember-off trial gate stores nothing")
    assertEqual(#h.secretStoreCalls.erase, 0, "remember-off trial gate erases nothing")
  end

  -- A pending guarded B save that succeeds after returning to B from a
  -- remembered A automatically resumes B's guard-blocked lookup/login.
  do
    local files = {}
    local stored = {
      [A] = "guarded-return-a-remembered-secret",
      [B] = "guarded-return-old-secret",
    }
    local pendingStore = nil
    local loadScopes = {}
    local h = newHarness({
      config = config({ remember_password = true, base_url = B, refresh_seconds = 5 }),
      now = 500,
      files = files,
      dataDir = "/data/observer-guarded-return-save-test",
      loadHandler = function(scope, callback)
        loadScopes[#loadScopes + 1] = scope
        callback({ ok = true, secret = stored[scope] })
        return true
      end,
      storeHandler = function(scope, secret, callback)
        stored[scope] = secret
        pendingStore = { scope = scope, secret = secret, callback = callback }
        return true
      end,
    })
    h.controller:start()
    h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=guarded-return-old-cookie" })
    assertTrue(h.controller:login("guarded-return-new-secret"), "guarded replacement starts on B")
    assertEqual(#h.loginCalls, 2, "replacement login dispatched")
    h.loginCalls[2].callback({ outcome = "success", cookie = "auth_token=guarded-return-new-cookie" })
    assertTrue(pendingStore ~= nil, "replacement guarded save pending")
    assertEqual(h.controller:getState().storage_status, "pending", "guarded save pending state")
    h.settings.base_url = A
    h.controller:onConfigChanged()
    assertEqual(#loadScopes, 2, "switching to A loads remembered A credential")
    assertEqual(loadScopes[2], A, "A lookup targets A")
    assertEqual(#h.loginCalls, 3, "remembered A login starts after switch")
    assertEqual(h.loginCalls[3].password, "guarded-return-a-remembered-secret", "A login uses A credential")
    h.loginCalls[3].callback({ outcome = "success", cookie = "auth_token=guarded-return-a-cookie" })
    assertEqual(h.controller:getState().storage_status, "saved", "remembered A confirmed saved")
    local loadsBeforeReturn = #loadScopes
    h.settings.base_url = B
    h.controller:onConfigChanged()
    local returnState = h.controller:getState()
    assertEqual(returnState.status, "unconfigured", "guarded return with remembered A waits for pending B save")
    assertTrue(contains(returnState.storage_warning or "", "save password"),
      "guarded return shows truthful save warning")
    assertEqual(#loadScopes, loadsBeforeReturn, "guarded return does not start B lookup yet")
    assertEqual(#h.loginCalls, 3, "guarded return does not forward remembered A trial")
    pendingStore.callback({ ok = true })
    assertTrue(#loadScopes > loadsBeforeReturn, "successful pending save resumes B lookup automatically")
    assertEqual(loadScopes[#loadScopes], B, "resumed lookup targets B")
    assertEqual(#h.loginCalls, 4, "resumed lookup logs in with newly saved B credential")
    assertEqual(h.loginCalls[4].base_url, B, "resumed login targets B")
    assertEqual(h.loginCalls[4].password, "guarded-return-new-secret",
      "resumed login uses saved replacement password")
    h.loginCalls[4].callback({ outcome = "success", cookie = "auth_token=guarded-return-resumed-cookie" })
    local final = h.controller:getState()
    assertEqual(final.status, "connected", "resumed guarded lookup connects")
    assertEqual(final.storage_status, "saved", "resumed guarded save stays saved")
    assertEqual(final.remembered, true, "resumed guarded save remembered")
    local markerCount = 0
    for path in pairs(files) do
      if path:find(".superseded-", 1, true) or path:find(".erase-pending-", 1, true) then
        markerCount = markerCount + 1
      end
    end
    assertEqual(markerCount, 0, "resumed guarded save removes markers")
  end

  -- A forwarded credential denied by 403 discards the trial while preserving
  -- B's existing keyring entry; the next retry consults B's keyring.
  do
    local stored = {
      [A] = "forward-403-a-secret",
      [B] = "forward-403-b-keyring-secret",
    }
    local loadScopes = {}
    local h = newHarness({
      config = config({ remember_password = true, base_url = A, refresh_seconds = 5 }),
      now = 600,
      files = {},
      dataDir = "/data/observer-forward-403-test",
      loadHandler = function(scope, callback)
        loadScopes[#loadScopes + 1] = scope
        callback({ ok = true, secret = stored[scope] })
        return true
      end,
    })
    h.controller:start()
    h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=forward-403-a-cookie" })
    h.settings.base_url = B
    h.controller:onConfigChanged()
    assertEqual(#loadScopes, 1, "trial-first 403 scenario does not load B before trial")
    assertEqual(#h.loginCalls, 2, "trial A credential is sent to B first")
    assertEqual(h.loginCalls[2].password, "forward-403-a-secret", "forwarded trial uses A credential")
    h.loginCalls[2].callback({
      outcome = "policy_denied",
      reason = "Dashboard access through the tunnel is disabled on 9Router",
    })
    assertEqual(stored[B], "forward-403-b-keyring-secret", "B keyring entry survives trial 403")
    assertEqual(#h.secretStoreCalls.erase, 0, "trial 403 erases no B keyring entry")
    assertEqual(#h.secretStoreCalls.store, 0, "trial 403 stores nothing")
    local blocked = h.controller:getState()
    assertEqual(blocked.status, "authentication_required", "forwarded 403 requires attention")
    assertEqual(blocked.remembered, false, "forwarded 403 does not claim remembered")
    assertEqual(blocked.storage_status, "not_requested", "forwarded 403 leaves no saved state")
    h.controller:retry()
    assertEqual(loadScopes[#loadScopes], B, "post-403 retry consults B keyring")
    assertEqual(#h.loginCalls, 3, "post-403 retry starts B saved credential login")
    assertEqual(h.loginCalls[3].base_url, B, "post-403 retry login targets B")
    assertEqual(h.loginCalls[3].password, "forward-403-b-keyring-secret",
      "post-403 retry uses preserved B keyring credential, not discarded A trial")
    h.loginCalls[3].callback({ outcome = "success", cookie = "auth_token=forward-403-b-cookie" })
    assertEqual(h.controller:getState().storage_status, "saved", "B keyring login keeps saved state")
  end

  -- Turning remember off during a replacement attempt must not restore the
  -- previously remembered credential as saved/remembered on a later 403.
  do
    local stored = { [A] = "remember-off-old-saved-secret" }
    local h = newHarness({
      config = config({ remember_password = true, base_url = A, refresh_seconds = 5 }),
      now = 700,
      files = {},
      dataDir = "/data/observer-policy-remember-off-test",
      loadHandler = function(scope, callback)
        callback({ ok = true, secret = stored[scope] })
        return true
      end,
    })
    h.controller:start()
    h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=remember-off-old-cookie" })
    assertEqual(h.controller:getState().storage_status, "saved", "old A credential saved baseline")
    assertTrue(h.controller:login("remember-off-replacement-secret"), "replacement accepted before remember off")
    h.settings.remember_password = false
    h.controller:onConfigChanged()
    assertEqual(h.controller:getState().remember_password, false, "remember is off after reload")
    assertEqual(#h.loginCalls, 3, "reload resumes replacement login with remember off")
    assertEqual(h.loginCalls[3].password, "remember-off-replacement-secret", "replacement preserved")
    h.loginCalls[3].callback({
      outcome = "policy_denied",
      reason = "Login blocked by 9Router policy",
    })
    local blocked = h.controller:getState()
    assertEqual(blocked.status, "authentication_required", "remember-off replacement 403 requires attention")
    assertEqual(blocked.remembered, false, "remember-off 403 does not restore remembered fallback")
    assertEqual(blocked.storage_status, "not_requested", "remember-off 403 does not restore saved fallback")
    assertEqual(blocked.storage_warning, nil, "remember-off 403 does not restore saved warning")
    assertSecretsAbsent(h.emits, { "remember-off-old-saved-secret", "remember-off-replacement-secret" },
      "remember-off policy denial emits")
  end
end

-- 43. Forwarded-trial persistence tokens, correction-required rejection,
-- and manual validated replacement superseding automatic login.
do
  local A = "http://a.example:20128"
  local B = "http://b.example:20128"
  local C = "http://c.example:20128"

  -- Each forwarded successful trial gets a unique persistence token: a delayed
  -- old A->B save cannot mark a newer C->B trial saved or suppress its store.
  do
    local stored = { [A] = "old-a-secret", [C] = "old-c-secret" }
    local storeCalls = {}
    local loadScopes = {}
    local h = newHarness({
      config = config({ remember_password = true, base_url = A, refresh_seconds = 5 }),
      now = 100,
      files = {},
      dataDir = "/data/observer-forward-trial-token-test",
      loadHandler = function(scope, callback)
        loadScopes[#loadScopes + 1] = scope
        callback({ ok = true, secret = stored[scope] })
        return true
      end,
      storeHandler = function(scope, secret, callback)
        storeCalls[#storeCalls + 1] = { scope = scope, secret = secret, callback = callback }
        return true
      end,
    })
    h.controller:start()
    h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=token-a-cookie" })
    h.settings.base_url = B
    h.controller:onConfigChanged()
    assertEqual(#h.loginCalls, 2, "A trial starts on B")
    assertEqual(h.loginCalls[2].password, "old-a-secret", "A trial uses A credential")
    h.loginCalls[2].callback({ outcome = "success", cookie = "auth_token=token-b-a-cookie" })
    assertEqual(#storeCalls, 1, "A trial success starts pending B store")
    assertEqual(storeCalls[1].secret, "old-a-secret", "A password save is pending")
    assertEqual(h.controller:getState().storage_status, "pending", "A->B save pending")

    h.settings.base_url = C
    h.controller:onConfigChanged()
    assertEqual(loadScopes[#loadScopes], C, "switching to C loads remembered C")
    assertEqual(#h.loginCalls, 3, "C remembered login starts")
    h.loginCalls[3].callback({ outcome = "success", cookie = "auth_token=token-c-cookie" })
    assertEqual(h.controller:getState().storage_status, "saved", "C credential confirmed saved")

    h.settings.base_url = B
    h.controller:onConfigChanged()
    assertEqual(#h.loginCalls, 4, "returning to B starts C->B forwarded trial")
    assertEqual(h.loginCalls[4].base_url, B, "C trial targets B")
    assertEqual(h.loginCalls[4].password, "old-c-secret", "C->B trial uses C remembered credential")
    h.loginCalls[4].callback({ outcome = "success", cookie = "auth_token=token-b-c-cookie" })
    local afterC = h.controller:getState()
    assertEqual(afterC.storage_status, "pending", "C->B success queues its own save")
    assertTrue(#storeCalls <= 1, "newer C->B store waits behind old active store")

    -- The old A->B store callback now completes; it must be stale and then the
    -- queued C->B store must dispatch rather than being suppressed.
    storeCalls[1].callback({ ok = true })
    assertEqual(#storeCalls, 2, "newer C->B store dispatches after old completion")
    assertEqual(storeCalls[2].scope, B, "newer store scope is B")
    assertEqual(storeCalls[2].secret, "old-c-secret", "newer store keeps C credential")
    local stillPending = h.controller:getState()
    assertEqual(stillPending.storage_status, "pending",
      "stale A->B save cannot mark newer C->B trial saved")
    assertEqual(stillPending.remembered, false, "stale A->B save cannot claim remembered")
    storeCalls[2].callback({ ok = true })
    local final = h.controller:getState()
    assertEqual(final.storage_status, "saved", "C->B own save marks saved")
    assertEqual(final.remembered, true, "C->B saved credential remembered")
    storeCalls[1].callback({ ok = true })
    assertEqual(h.controller:getState().storage_status, "saved",
      "late duplicate old save callback remains ignored")
  end

  -- Explicit rejection of forwarded trial is correction-required across
  -- same-server reload and refresh, preserving even an identical B keyring
  -- value without resubmitting it.
  do
    local sameSecret = "same-forwarded-b-secret"
    local stored = { [A] = sameSecret, [B] = sameSecret }
    local loadScopes = {}
    local h = newHarness({
      config = config({ remember_password = true, base_url = A, refresh_seconds = 5 }),
      now = 200,
      files = {},
      dataDir = "/data/observer-forward-rejected-correction-test",
      loadHandler = function(scope, callback)
        loadScopes[#loadScopes + 1] = scope
        callback({ ok = true, secret = stored[scope] })
        return true
      end,
    })
    h.controller:start()
    h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=reject-a-cookie" })
    h.settings.base_url = B
    h.controller:onConfigChanged()
    assertEqual(#loadScopes, 1, "trial-first server change does not load B keyring")
    assertEqual(#h.loginCalls, 2, "forwarded trial login starts")
    assertEqual(h.loginCalls[2].password, sameSecret, "forwarded trial uses A credential")
    h.loginCalls[2].callback({ outcome = "rejected", reason = "Password rejected" })
    local rejected = h.controller:getState()
    assertEqual(rejected.status, "authentication_required", "forwarded rejection requires correction")
    assertEqual(rejected.reason, "Password rejected", "rejection reason preserved")
    assertEqual(stored[B], sameSecret, "B keyring entry with same value remains")
    assertEqual(#h.secretStoreCalls.erase, 0, "forwarded rejection erases no B entry")
    assertEqual(#h.secretStoreCalls.store, 0, "forwarded rejection stores nothing")

    h.settings.refresh_seconds = 30
    h.controller:onConfigChanged()
    assertEqual(h.controller:getState().status, "authentication_required",
      "same-server settings reload stays correction-required")
    assertEqual(h.controller:getState().reason, "Password rejected", "reload keeps rejection reason")
    assertEqual(#h.loginCalls, 2, "reload does not resubmit rejected trial")
    assertEqual(#loadScopes, 1, "reload does not load/resubmit same-valued B keyring")
    assertTrue(h.controller:refresh(), "refresh accepted in rejected state")
    assertEqual(h.controller:getState().status, "authentication_required",
      "refresh stays correction-required")
    assertEqual(#h.loginCalls, 2, "refresh does not resubmit rejected credential")
    assertEqual(#loadScopes, 1, "refresh does not consult B keyring")
    assertEqual(stored[B], sameSecret, "B keyring value remains unchanged")
    assertEqual(#h.secretStoreCalls.erase, 0, "reload/refresh never erase preserved B entry")

    assertTrue(h.controller:login("manual-correction-secret"), "explicit correction login accepted")
    assertEqual(#h.loginCalls, 3, "explicit correction resubmits manually entered password")
    assertEqual(h.loginCalls[3].password, "manual-correction-secret", "correction uses manual password")
  end

  -- Manual validated replacement supersedes an automatic in-flight login and
  -- stale automatic callbacks remain harmless after the replacement connects.
  do
    local h = newHarness({
      config = config({ remember_password = true }),
      now = 300,
      loadResult = { ok = true, secret = "stored-lifecycle-secret" },
      storeHandler = function(scope, secret, callback)
        callback({ ok = true })
        return true
      end,
    })
    h.controller:start()
    assertEqual(#h.loginCalls, 1, "automatic remembered login starts in flight")
    assertEqual(h.loginCalls[1].password, "stored-lifecycle-secret", "automatic password comes from keyring")
    assertTrue(h.controller:login("manual-validated-replacement-secret"),
      "manual validated replacement supersedes automatic login")
    assertEqual(#h.loginCalls, 2, "manual replacement dispatches a second login")
    assertEqual(h.loginCalls[2].password, "manual-validated-replacement-secret",
      "manual replacement password submitted")
    h.loginCalls[2].callback({ outcome = "success", cookie = "auth_token=manual-supersede-cookie" })
    local connected = h.controller:getState()
    assertEqual(connected.status, "connected", "manual replacement connects")
    assertEqual(connected.storage_status, "saved", "manual replacement saved")
    local storeCount = #h.secretStoreCalls.store
    assertEqual(storeCount, 1, "only manual replacement is stored")

    -- Delayed automatic login callbacks (success or rejection) cannot mutate
    -- the connected manual replacement state or save old credentials.
    h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=stale-auto-cookie" })
    h.loginCalls[1].callback({ outcome = "rejected", reason = "stale rejection" })
    local afterStaleAuto = h.controller:getState()
    assertEqual(afterStaleAuto.status, "connected", "stale auto callbacks cannot change connected state")
    assertEqual(afterStaleAuto.storage_status, "saved", "stale auto callbacks cannot change storage state")
    assertEqual(#h.secretStoreCalls.store, storeCount, "stale auto callbacks do not store credentials")
    assertSecretsAbsent(h.emits, {
      "stored-lifecycle-secret", "manual-validated-replacement-secret",
      "stale-auto-cookie", "auth_token=manual-supersede-cookie",
    }, "manual supersede emits")
  end
end

-- 44. Forwarded-trial saved-state identity starts at trial start, and
-- automatic renewal of a manual-provenance password remains automatic origin.
do
  local A = "http://a.example:20128"
  local B = "http://b.example:20128"
  local C = "http://c.example:20128"

  -- Older A->B store completing after C->B login starts but before its result
  -- must not mark the newer trial credential stored or suppress its save.
  do
    local stored = { [A] = "order-a-secret", [C] = "order-c-secret" }
    local storeCalls = {}
    local h = newHarness({
      config = config({ remember_password = true, base_url = A, refresh_seconds = 5 }),
      now = 100,
      files = {},
      dataDir = "/data/observer-forward-trial-identity-order-test",
      loadHandler = function(scope, callback)
        callback({ ok = true, secret = stored[scope] })
        return true
      end,
      storeHandler = function(scope, secret, callback)
        storeCalls[#storeCalls + 1] = { scope = scope, secret = secret, callback = callback }
        return true
      end,
    })
    h.controller:start()
    h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=order-a-cookie" })
    h.settings.base_url = B
    h.controller:onConfigChanged()
    h.loginCalls[2].callback({ outcome = "success", cookie = "auth_token=order-b-a-cookie" })
    assertEqual(#storeCalls, 1, "A->B pending store started")
    assertEqual(storeCalls[1].secret, "order-a-secret", "A->B pending store holds A credential")

    h.settings.base_url = C
    h.controller:onConfigChanged()
    h.loginCalls[3].callback({ outcome = "success", cookie = "auth_token=order-c-cookie" })
    assertEqual(h.controller:getState().storage_status, "saved", "C remembered confirmed")

    h.settings.base_url = B
    h.controller:onConfigChanged()
    assertEqual(#h.loginCalls, 4, "C->B trial login starts")
    assertEqual(h.loginCalls[4].password, "order-c-secret", "C->B trial uses C credential")
    -- Old A->B save completes before the newer trial login result arrives.
    storeCalls[1].callback({ ok = true })
    local duringTrial = h.controller:getState()
    assertEqual(duringTrial.status, "connecting", "newer C->B trial remains connecting")
    assertEqual(duringTrial.storage_status, "not_requested",
      "old A->B completion cannot mark newer trial credential stored")
    assertEqual(duringTrial.remembered, false, "old A->B completion cannot mark newer trial remembered")

    h.loginCalls[4].callback({ outcome = "success", cookie = "auth_token=order-b-c-cookie" })
    assertEqual(#storeCalls, 2, "newer C->B success still starts its own save")
    assertEqual(storeCalls[2].scope, B, "newer save scope B")
    assertEqual(storeCalls[2].secret, "order-c-secret", "newer save stores C credential")
    local pendingNewer = h.controller:getState()
    assertEqual(pendingNewer.storage_status, "pending", "newer C->B save remains pending")
    storeCalls[2].callback({ ok = true })
    assertEqual(h.controller:getState().storage_status, "saved", "newer C->B save completes")
  end

  -- Automatic renewal of a password originally entered manually is still an
  -- automatic request origin; an explicit validated replacement supersedes it.
  do
    local h = newHarness({
      config = config({ remember_password = true }),
      now = 200,
      files = {},
      dataDir = "/data/observer-manual-provenance-renewal-test",
      storeHandler = function(scope, secret, callback)
        callback({ ok = true })
        return true
      end,
    })
    h.controller:start()
    assertTrue(h.controller:login("manual-origin-secret"), "manual login accepted")
    assertEqual(#h.loginCalls, 1, "manual login dispatched")
    h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=manual-origin-cookie" })
    assertEqual(h.controller:getState().status, "connected", "manual login connects")
    -- Session rejection starts automatic renewal using the manual-provenance
    -- password; this request origin is automatic.
    assertTrue(h.controller:handleSessionRejected("Session expired"), "automatic renewal starts")
    assertEqual(#h.loginCalls, 2, "renewal login dispatched")
    assertEqual(h.loginCalls[2].password, "manual-origin-secret", "renewal reuses manual-provenance password")
    assertTrue(h.controller:login("validated-replacement-secret"),
      "explicit validated replacement supersedes automatic renewal")
    assertEqual(#h.loginCalls, 3, "replacement login dispatched over renewal")
    assertEqual(h.loginCalls[3].password, "validated-replacement-secret", "replacement uses new password")
    -- Stale renewal callback cannot mutate the superseded replacement attempt.
    h.loginCalls[2].callback({ outcome = "rejected", reason = "stale renewal rejection" })
    assertEqual(h.controller:getState().status, "connecting",
      "stale automatic renewal rejection cannot refuse replacement")
    h.loginCalls[3].callback({ outcome = "success", cookie = "auth_token=renewal-replacement-cookie" })
    local final = h.controller:getState()
    assertEqual(final.status, "connected", "replacement connects")
    assertEqual(final.storage_status, "saved", "replacement credential saved")
    assertEqual(#h.secretStoreCalls.store, 2, "original manual and replacement saves only")
    assertEqual(h.secretStoreCalls.store[2].secret, "validated-replacement-secret",
      "replacement password stored, not stale renewal")
  end
end

-- 45. A started forwarded trial does not invalidate a previously committed
-- queued write until authentication succeeds; explicit manual continuation
-- origin survives same-server reload/auth restart while renewals stay automatic.
do
  local S0 = "http://p.example:20128"
  local C = "http://c.example:20128"
  local D = "http://d.example:20128"
  local B = "http://b.example:20128"

  -- C->B authenticated queued write survives starting D->B trial and D policy
  -- denial; old active store completion drains C write instead of dropping it.
  do
    local stored = {
      [S0] = "p-secret",
      [C] = "c-secret",
      [D] = "d-secret",
    }
    local storeCalls = {}
    local h = newHarness({
      config = config({ remember_password = true, base_url = S0, refresh_seconds = 5 }),
      now = 100,
      files = {},
      dataDir = "/data/observer-trial-ui-identity-order-test",
      loadHandler = function(scope, callback)
        callback({ ok = true, secret = stored[scope] })
        return true
      end,
      storeHandler = function(scope, secret, callback)
        stored[scope] = secret
        storeCalls[#storeCalls + 1] = { scope = scope, secret = secret, callback = callback }
        return true
      end,
    })
    h.controller:start()
    h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=p-cookie" })
    -- S0->B trial starts active write; C->B trial queues behind it.
    h.settings.base_url = B
    h.controller:onConfigChanged()
    assertEqual(#h.loginCalls, 2, "S0->B trial login starts")
    h.loginCalls[2].callback({ outcome = "success", cookie = "auth_token=b-p-cookie" })
    assertEqual(#storeCalls, 1, "S0->B write active/pending")
    h.settings.base_url = C
    h.controller:onConfigChanged()
    assertEqual(#h.loginCalls, 3, "C login starts")
    h.loginCalls[3].callback({ outcome = "success", cookie = "auth_token=c-cookie" })
    h.settings.base_url = B
    h.controller:onConfigChanged()
    assertEqual(#h.loginCalls, 4, "C->B trial login starts")
    h.loginCalls[4].callback({ outcome = "success", cookie = "auth_token=b-c-cookie" })
    assertEqual(#storeCalls, 1, "C->B write queued behind active S0->B write")
    h.settings.base_url = D
    h.controller:onConfigChanged()
    assertEqual(#h.loginCalls, 5, "D login starts")
    h.loginCalls[5].callback({ outcome = "success", cookie = "auth_token=d-cookie" })

    -- Starting D->B trial must not invalidate queued C->B write before D auth.
    h.settings.base_url = B
    h.controller:onConfigChanged()
    assertEqual(#h.loginCalls, 6, "D->B trial login starts")
    assertEqual(h.loginCalls[6].password, "d-secret", "D->B trial uses D credential")
    h.loginCalls[6].callback({
      outcome = "policy_denied",
      reason = "Dashboard access through the tunnel is disabled on 9Router",
    })
    assertEqual(h.controller:getState().status, "authentication_required",
      "D policy denial requires attention")
    -- Complete old active S0->B write; C->B queued write must still run.
    storeCalls[1].callback({ ok = true })
    assertEqual(#storeCalls, 2, "queued C->B write is not lost after D trial denial")
    assertEqual(storeCalls[2].scope, B, "drained C write scope B")
    assertEqual(storeCalls[2].secret, "c-secret", "drained C write persists C credential")
    storeCalls[2].callback({ ok = true })
    local preserved = h.controller:getState()
    assertEqual(stored[B], "c-secret", "B keyring preserves previously authenticated C credential")
    assertEqual(preserved.storage_status, "saved", "preserved C credential reports saved")
    assertEqual(preserved.remembered, true, "preserved C credential remains remembered")
  end

  -- Explicit manual replacement pending due auth-slot capacity keeps its
  -- explicit request origin across same-server settings reload and auth restart,
  -- refusing a second manual login until continuation resolves.
  do
    local loadCalls = {}
    local h = newHarness({
      config = config({ remember_password = true, base_url = A, refresh_seconds = 5 }),
      now = 100,
      loadHandler = function(scope, callback)
        loadCalls[#loadCalls + 1] = { scope = scope, callback = callback }
        return true
      end,
    })
    h.controller:start()
    h.setNow(113)
    h.controller:tick()
    h.setNow(115)
    h.controller:tick()
    h.setNow(128)
    h.controller:tick()
    assertEqual(#loadCalls, 2, "two lookups occupy normal auth slots")
    h.setNow(129)
    assertTrue(h.controller:login("first-manual-secret"), "first explicit login accepted")
    h.setNow(165)
    h.controller:tick()
    assertEqual(h.controller:getState().status, "connection_error", "first manual login timed out")
    assertTrue(h.controller:login("second-pending-manual"), "second explicit login pending accepted")
    assertEqual(#h.loginCalls, 1, "second explicit login waits for physical auth slot")
    assertEqual(h.controller:getState().reason, "Waiting to retry sign in",
      "pending explicit continuation reported")

    -- Same-server settings reload must preserve explicit origin.
    h.settings.refresh_seconds = 30
    h.controller:onConfigChanged()
    assertEqual(h.controller:getState().reason, "Waiting to retry sign in",
      "reload keeps pending explicit continuation")
    assertEqual(h.controller:login("third-blocked-manual"), false,
      "reload cannot turn pending explicit replacement automatic")
    -- Auth restart must also preserve explicit origin.
    assertTrue(h.controller:refresh(), "refresh triggers auth restart")
    assertEqual(h.controller:login("fourth-blocked-manual"), false,
      "auth restart cannot turn pending explicit replacement automatic")
    assertEqual(h.controller:getState().reason, "Waiting to retry sign in",
      "restart keeps pending explicit continuation")

    -- Release the old timed-out physical operation; preserved pending manual
    -- starts with explicit origin, so another manual login is still refused.
    h.loginCalls[1].callback({ outcome = "connection_error", reason = "Unable to reach 9Router" })
    assertEqual(#h.loginCalls, 2, "preserved pending explicit replacement starts after slot frees")
    assertEqual(h.loginCalls[2].password, "second-pending-manual", "pending replacement preserves its password")
    assertEqual(h.controller:login("fifth-blocked-manual"), false,
      "continuation remains explicit origin while in flight")
  end

  -- Automatic renewal of a manually-provenance password remains automatic
  -- across same-server reload, so explicit replacement can supersede it.
  do
    local h = newHarness({
      config = config({ remember_password = false, base_url = A, refresh_seconds = 5 }),
      now = 300,
    })
    h.controller:start()
    assertTrue(h.controller:login("manual-origin-reload-secret"), "manual login accepted")
    h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=manual-reload-cookie" })
    assertTrue(h.controller:handleSessionRejected("Session expired"), "automatic renewal starts")
    assertEqual(#h.loginCalls, 2, "renewal login dispatched")
    h.settings.refresh_seconds = 30
    h.controller:onConfigChanged()
    assertEqual(#h.loginCalls, 3, "same-server reload dispatches renewal continuation")
    assertEqual(h.loginCalls[3].password, "manual-origin-reload-secret",
      "renewal continuation reuses manual-provenance password")
    assertTrue(h.controller:login("explicit-over-renewal-reload"), "explicit replacement supersedes renewal continuation")
    assertEqual(#h.loginCalls, 4, "explicit replacement dispatched after renewal continuation")
    assertEqual(h.loginCalls[4].password, "explicit-over-renewal-reload", "explicit replacement uses new password")
  end
end

-- 46. A previous credential's save that completes during a newer forwarded
-- trial must restore truthfully on forwarded rejection without erasing the
-- preserved B keyring entry.
do
  local P = "http://p-reject.example:20128"
  local C = "http://c-reject.example:20128"
  local D = "http://d-reject.example:20128"
  local B = "http://b-reject.example:20128"
  local stored = {
    [P] = "p-reject-secret",
    [C] = "c-reject-secret",
    [D] = "d-reject-secret",
  }
  local storeCalls = {}
  local h = newHarness({
    config = config({ remember_password = true, base_url = P, refresh_seconds = 5 }),
    now = 100,
    files = {},
    dataDir = "/data/observer-forward-reject-preserve-keyring-test",
    loadHandler = function(scope, callback)
      callback({ ok = true, secret = stored[scope] })
      return true
    end,
    storeHandler = function(scope, secret, callback)
      stored[scope] = secret
      storeCalls[#storeCalls + 1] = { scope = scope, secret = secret, callback = callback }
      return true
    end,
  })
  h.controller:start()
  h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=p-reject-cookie" })
  -- P->B write active, C->B write queued behind it.
  h.settings.base_url = B
  h.controller:onConfigChanged()
  h.loginCalls[2].callback({ outcome = "success", cookie = "auth_token=b-p-reject-cookie" })
  assertEqual(#storeCalls, 1, "P->B write active")
  h.settings.base_url = C
  h.controller:onConfigChanged()
  h.loginCalls[3].callback({ outcome = "success", cookie = "auth_token=c-reject-cookie" })
  h.settings.base_url = B
  h.controller:onConfigChanged()
  h.loginCalls[4].callback({ outcome = "success", cookie = "auth_token=b-c-reject-cookie" })
  assertEqual(#storeCalls, 1, "C->B write queued behind active P write")
  -- Switch to D and start D->B trial while C write remains queued.
  h.settings.base_url = D
  h.controller:onConfigChanged()
  h.loginCalls[5].callback({ outcome = "success", cookie = "auth_token=d-reject-cookie" })
  h.settings.base_url = B
  h.controller:onConfigChanged()
  assertEqual(h.loginCalls[6].password, "d-reject-secret", "D->B trial starts with D credential")

  -- Drain P finish and let C save complete while D trial is still in flight.
  storeCalls[1].callback({ ok = true })
  assertEqual(#storeCalls, 2, "queued C->B write dispatches")
  assertEqual(storeCalls[2].secret, "c-reject-secret", "C write stores C credential")
  storeCalls[2].callback({ ok = true })
  local during = h.controller:getState()
  assertEqual(during.status, "connecting", "D trial remains in flight")
  assertEqual(during.storage_status, "not_requested", "completed prior write does not update active trial UI")
  assertEqual(during.remembered, false, "active trial does not claim prior remembered state yet")
  assertEqual(stored[B], "c-reject-secret", "B keyring holds completed C credential")

  h.loginCalls[6].callback({ outcome = "rejected", reason = "Password rejected" })
  local after = h.controller:getState()
  assertEqual(after.status, "authentication_required", "forwarded rejection requires correction")
  assertEqual(after.remembered, true, "prior completed credential restored as remembered")
  assertEqual(after.storage_status, "saved", "prior completed credential restored as saved")
  assertEqual(after.storage_warning, nil, "restored saved state has no storage warning")
  assertEqual(stored[B], "c-reject-secret", "B keyring entry remains preserved after rejection")
  assertEqual(#h.secretStoreCalls.erase, 0, "forwarded rejection skips erasing preserved B keyring entry")
end

-- 47. Same-server reload retains an authorized forwarded trial while keeping a
-- prior B keyring guard; suppressed save-failure warning returns on rejection
-- without resubmitting; refresh after forwarded rejection restores known saved
-- state without loading or submitting.
do
  local P = "http://p-guard.example:20128"
  local D = "http://d-guard.example:20128"
  local B = "http://b-guard.example:20128"

  -- Older B save fails during newer authorized trial transport failure.
  do
    local files = {}
    local stored = { [P] = "p-guard-secret", [D] = "d-guard-secret" }
    local storeCalls = {}
    local h = newHarness({
      config = config({ remember_password = true, base_url = P, refresh_seconds = 5 }),
      now = 100,
      files = files,
      dataDir = "/data/observer-trial-guard-retain-test",
      writeFile = function(path, content) files[path] = content; return true end,
      readFile = function(path)
        if files[path] == nil then return nil, "not found" end
        return files[path]
      end,
      fileExists = function(path) return files[path] ~= nil end,
      removeFile = function(path) files[path] = nil; return true end,
      loadHandler = function(scope, callback)
        callback({ ok = true, secret = stored[scope] })
        return true
      end,
      storeHandler = function(scope, secret, callback)
        stored[scope] = secret
        storeCalls[#storeCalls + 1] = { scope = scope, secret = secret, callback = callback }
        return true
      end,
    })
    h.controller:start()
    h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=p-guard-cookie" })
    -- P->B pending save, then D remembered, then authorized D->B trial.
    h.settings.base_url = B
    h.controller:onConfigChanged()
    h.loginCalls[2].callback({ outcome = "success", cookie = "auth_token=b-p-guard-cookie" })
    assertEqual(#storeCalls, 1, "older P->B save pending")
    h.settings.base_url = D
    h.controller:onConfigChanged()
    h.loginCalls[3].callback({ outcome = "success", cookie = "auth_token=d-guard-cookie" })
    h.settings.base_url = B
    h.controller:onConfigChanged()
    assertEqual(#h.loginCalls, 4, "D->B authorized trial starts")
    assertEqual(h.loginCalls[4].password, "d-guard-secret", "trial uses D remembered password")
    h.loginCalls[4].callback({ outcome = "connection_error", reason = "Unable to reach 9Router" })
    assertEqual(h.controller:getState().status, "connection_error", "trial transport failure reported")

    -- Older B save fails while trial is in transport failure.
    storeCalls[1].callback({ ok = false, error = "raw-old-save-failure" })
    local failedDuringTrial = h.controller:getState()
    assertEqual(failedDuringTrial.status, "connection_error", "trial remains in transport failure")
    assertEqual(failedDuringTrial.storage_warning, nil, "save failure warning suppressed during active trial")
    local markerCount = 0
    for path in pairs(files) do
      if path:find(".superseded-", 1, true) then markerCount = markerCount + 1 end
    end
    assertEqual(markerCount, 1, "older save failure writes B keyring guard")

    -- Same-server settings reload must retain trial, not cancel due guard.
    h.settings.refresh_seconds = 30
    h.controller:onConfigChanged()
    assertEqual(#h.loginCalls, 5, "same-server reload retains authorized trial despite B guard")
    assertEqual(h.loginCalls[5].base_url, B, "retained trial targets B")
    assertEqual(h.loginCalls[5].password, "d-guard-secret", "retained trial keeps D password")
    assertEqual(h.controller:getState().status, "connecting", "retained trial reports connecting")
    local markersAfterReload = 0
    for path in pairs(files) do
      if path:find(".superseded-", 1, true) then markersAfterReload = markersAfterReload + 1 end
    end
    assertEqual(markersAfterReload, 1, "B keyring guard remains while trial is retained")

    -- Forwarded rejection restores the suppressed save-failure warning without
    -- resubmitting the failed older save.
    h.loginCalls[5].callback({ outcome = "rejected", reason = "Password rejected" })
    local rejected = h.controller:getState()
    assertEqual(rejected.status, "authentication_required", "forwarded rejection requires correction")
    assertEqual(rejected.remembered, false, "failed prior save is not reported saved")
    assertEqual(rejected.storage_status, "failed", "suppressed save failure restored on rejection")
    assertTrue(contains(rejected.storage_warning or "", "save password"),
      "save-failure warning restored on rejection")
    assertEqual(#storeCalls, 1, "failed older save is not resubmitted")
    assertEqual(#h.secretStoreCalls.store, 1, "only original save attempt reached store")
    assertEqual(#h.secretStoreCalls.erase, 0, "forwarded rejection erases no preserved keyring")
  end

  -- Prior B save completed while D trial active; rejection restores saved UI
  -- and refresh keeps that known state without loading/submitting.
  do
    local stored = { [P] = "p-known-secret", [D] = "d-known-secret" }
    local storeCalls = {}
    local loadScopes = {}
    local h = newHarness({
      config = config({ remember_password = true, base_url = P, refresh_seconds = 5 }),
      now = 200,
      files = {},
      dataDir = "/data/observer-reject-refresh-known-saved-test",
      loadHandler = function(scope, callback)
        loadScopes[#loadScopes + 1] = scope
        callback({ ok = true, secret = stored[scope] })
        return true
      end,
      storeHandler = function(scope, secret, callback)
        stored[scope] = secret
        storeCalls[#storeCalls + 1] = { scope = scope, secret = secret, callback = callback }
        return true
      end,
    })
    h.controller:start()
    h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=p-known-cookie" })
    h.settings.base_url = B
    h.controller:onConfigChanged()
    h.loginCalls[2].callback({ outcome = "success", cookie = "auth_token=b-p-known-cookie" })
    assertEqual(#storeCalls, 1, "prior B save pending")
    h.settings.base_url = D
    h.controller:onConfigChanged()
    h.loginCalls[3].callback({ outcome = "success", cookie = "auth_token=d-known-cookie" })
    h.settings.base_url = B
    h.controller:onConfigChanged()
    assertEqual(#h.loginCalls, 4, "D->B trial starts")
    -- Prior B save completes while D trial is in flight.
    storeCalls[1].callback({ ok = true })
    h.loginCalls[4].callback({ outcome = "rejected", reason = "Password rejected" })
    local afterReject = h.controller:getState()
    assertEqual(afterReject.status, "authentication_required", "D rejection correction required")
    assertEqual(afterReject.remembered, true, "known prior B saved corrected remembered state")
    assertEqual(afterReject.storage_status, "saved", "known prior B saved restored after rejection")
    local loginsBefore = #h.loginCalls
    local loadsBefore = #loadScopes
    local storesBefore = #storeCalls

    assertTrue(h.controller:refresh(), "refresh accepted in correction-required state")
    local refreshed = h.controller:getState()
    assertEqual(refreshed.status, "authentication_required", "refresh stays correction-required")
    assertEqual(refreshed.remembered, true, "refresh restores known remembered state")
    assertEqual(refreshed.storage_status, "saved", "refresh restores known saved state")
    assertEqual(refreshed.storage_warning, nil, "restored known state has no warning")
    assertEqual(#h.loginCalls, loginsBefore, "refresh does not submit/log in")
    assertEqual(#loadScopes, loadsBefore, "refresh does not load B keyring")
    assertEqual(#storeCalls, storesBefore, "refresh does not resubmit save")
    assertEqual(#h.secretStoreCalls.store, 1, "no additional store operation")
    assertEqual(#h.secretStoreCalls.erase, 0, "no erase operation")
    assertEqual(stored[B], "p-known-secret", "preserved B keyring entry remains")
  end
end

-- 48. Retained forwarded trial policy denial restores prior-save guard warning
-- without keyring access; durable superseded markers override cached saved
-- state on refresh while keeping correction-required and no load/submit.
do
  local P = "http://p-policy-guard.example:20128"
  local D = "http://d-policy-guard.example:20128"
  local B = "http://b-policy-guard.example:20128"
  local sha256 = require("./sha256.luau")

  -- Policy denial after retained trial with prior save-failure guard.
  do
    local files = {}
    local stored = { [P] = "p-policy-secret", [D] = "d-policy-secret" }
    local storeCalls = {}
    local loadScopes = {}
    local h = newHarness({
      config = config({ remember_password = true, base_url = P, refresh_seconds = 5 }),
      now = 100,
      files = files,
      dataDir = "/data/observer-trial-policy-warning-test",
      writeFile = function(path, content) files[path] = content; return true end,
      readFile = function(path)
        if files[path] == nil then return nil, "not found" end
        return files[path]
      end,
      fileExists = function(path) return files[path] ~= nil end,
      removeFile = function(path) files[path] = nil; return true end,
      loadHandler = function(scope, callback)
        loadScopes[#loadScopes + 1] = scope
        callback({ ok = true, secret = stored[scope] })
        return true
      end,
      storeHandler = function(scope, secret, callback)
        stored[scope] = secret
        storeCalls[#storeCalls + 1] = { scope = scope, secret = secret, callback = callback }
        return true
      end,
    })
    h.controller:start()
    h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=p-policy-cookie" })
    h.settings.base_url = B
    h.controller:onConfigChanged()
    h.loginCalls[2].callback({ outcome = "success", cookie = "auth_token=b-p-policy-cookie" })
    assertEqual(#storeCalls, 1, "older P->B save pending")
    h.settings.base_url = D
    h.controller:onConfigChanged()
    h.loginCalls[3].callback({ outcome = "success", cookie = "auth_token=d-policy-cookie" })
    h.settings.base_url = B
    h.controller:onConfigChanged()
    assertEqual(#h.loginCalls, 4, "D->B trial starts")
    h.loginCalls[4].callback({ outcome = "connection_error", reason = "Unable to reach 9Router" })
    storeCalls[1].callback({ ok = false, error = "raw-policy-prior-save-failure" })
    h.settings.refresh_seconds = 30
    h.controller:onConfigChanged()
    assertEqual(#h.loginCalls, 5, "reload retains trial with active guard")
    local loadsBeforeDenial = #loadScopes
    h.loginCalls[5].callback({
      outcome = "policy_denied",
      reason = "Dashboard access through the tunnel is disabled on 9Router",
    })
    local blocked = h.controller:getState()
    assertEqual(blocked.status, "authentication_required", "policy denial requires correction")
    assertEqual(blocked.remembered, false, "failed prior save is not reported remembered")
    assertEqual(blocked.storage_status, "failed", "active guard restores failed storage status")
    assertTrue(contains(blocked.storage_warning or "", "save password"),
      "active B guard restores save-failure warning on policy denial")
    assertEqual(#loadScopes, loadsBeforeDenial, "policy denial warning restoration reads no keyring")
    assertEqual(#storeCalls, 1, "policy denial does not resubmit prior save")
    assertEqual(#h.secretStoreCalls.store, 1, "only original store reached secret store")
    assertEqual(#h.secretStoreCalls.erase, 0, "policy denial erases no preserved keyring")
    assertEqual(#h.secretStoreCalls.load, loadsBeforeDenial, "suite secret load count unchanged")
  end

  -- Durable superseded marker appears before refresh after forwarded rejection;
  -- early correction gate must not restore cached saved state.
  do
    local files = {}
    local dataDir = "/data/observer-reject-durable-marker-refresh-test"
    local stored = { [P] = "p-marker-secret", [D] = "d-marker-secret" }
    local storeCalls = {}
    local loadScopes = {}
    local h = newHarness({
      config = config({ remember_password = true, base_url = P, refresh_seconds = 5 }),
      now = 200,
      files = files,
      dataDir = dataDir,
      writeFile = function(path, content) files[path] = content; return true end,
      readFile = function(path)
        if files[path] == nil then return nil, "not found" end
        return files[path]
      end,
      fileExists = function(path) return files[path] ~= nil end,
      removeFile = function(path) files[path] = nil; return true end,
      loadHandler = function(scope, callback)
        loadScopes[#loadScopes + 1] = scope
        callback({ ok = true, secret = stored[scope] })
        return true
      end,
      storeHandler = function(scope, secret, callback)
        stored[scope] = secret
        storeCalls[#storeCalls + 1] = { scope = scope, secret = secret, callback = callback }
        return true
      end,
    })
    h.controller:start()
    h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=p-marker-cookie" })
    h.settings.base_url = B
    h.controller:onConfigChanged()
    h.loginCalls[2].callback({ outcome = "success", cookie = "auth_token=b-p-marker-cookie" })
    assertEqual(#storeCalls, 1, "prior B save pending")
    h.settings.base_url = D
    h.controller:onConfigChanged()
    h.loginCalls[3].callback({ outcome = "success", cookie = "auth_token=d-marker-cookie" })
    h.settings.base_url = B
    h.controller:onConfigChanged()
    assertEqual(#h.loginCalls, 4, "D->B trial starts")
    storeCalls[1].callback({ ok = true })
    h.loginCalls[4].callback({ outcome = "rejected", reason = "Password rejected" })
    assertEqual(h.controller:getState().remembered, true, "cached prior save restored before marker")
    assertEqual(h.controller:getState().storage_status, "saved", "cached prior save marked saved")

    -- Durable superseded guard appears before refresh.
    local markerPath = dataDir .. "/.superseded-" .. sha256.hex(B)
    files[markerPath] = "1"
    local loginsBefore = #h.loginCalls
    local loadsBefore = #loadScopes
    local storesBefore = #storeCalls
    assertTrue(h.controller:refresh(), "refresh accepted with durable guard present")
    local refreshed = h.controller:getState()
    assertEqual(refreshed.status, "authentication_required", "durable guard keeps correction-required")
    assertEqual(refreshed.remembered, false, "durable guard blocks cached remembered restore")
    assertEqual(refreshed.storage_status, "failed", "durable guard reports failed storage status")
    assertTrue(contains(refreshed.storage_warning or "", "save password"),
      "durable guard restores truthful save warning")
    assertEqual(#h.loginCalls, loginsBefore, "durable guard refresh does not submit login")
    assertEqual(#loadScopes, loadsBefore, "durable guard refresh does not load keyring")
    assertEqual(#storeCalls, storesBefore, "durable guard refresh does not resubmit store")
    assertEqual(#h.secretStoreCalls.store, 1, "no extra secret store access")
    assertEqual(#h.secretStoreCalls.erase, 0, "no erase access")
    assertEqual(files[markerPath], "1", "durable marker remains fail-closed")
    assertEqual(stored[B], "p-marker-secret", "preserved B keyring entry remains")
  end
end

-- 49. Policy denial and rejection with a cached committed identity must check
-- durable guards before restoring saved/remembered UI state, keeping guarded
-- scopes correction-required without keyring access.
do
  local P = "http://p-guarded-restore.example:20128"
  local D = "http://d-guarded-restore.example:20128"
  local B = "http://b-guarded-restore.example:20128"
  local sha256 = require("./sha256.luau")
  local function runOutcome(outcome, label, markerPrefix, warningNeedle)
    local files = {}
    local dataDir = "/data/observer-guarded-restore-" .. label
    local stored = { [P] = "p-" .. label .. "-secret", [D] = "d-" .. label .. "-secret" }
    local storeCalls = {}
    local loadScopes = {}
    local h = newHarness({
      config = config({ remember_password = true, base_url = P, refresh_seconds = 5 }),
      now = 300,
      files = files,
      dataDir = dataDir,
      loadHandler = function(scope, callback)
        loadScopes[#loadScopes + 1] = scope
        callback({ ok = true, secret = stored[scope] })
        return true
      end,
      storeHandler = function(scope, secret, callback)
        stored[scope] = secret
        storeCalls[#storeCalls + 1] = { scope = scope, secret = secret, callback = callback }
        return true
      end,
    })
    h.controller:start()
    h.loginCalls[1].callback({ outcome = "success", cookie = "auth_token=p-" .. label })
    h.settings.base_url = B
    h.controller:onConfigChanged()
    h.loginCalls[2].callback({ outcome = "success", cookie = "auth_token=b-p-" .. label })
    assertEqual(#storeCalls, 1, label .. ": prior P->B save pending")
    h.settings.base_url = D
    h.controller:onConfigChanged()
    h.loginCalls[3].callback({ outcome = "success", cookie = "auth_token=d-" .. label })
    h.settings.base_url = B
    h.controller:onConfigChanged()
    assertEqual(#h.loginCalls, 4, label .. ": D->B trial starts")
    -- Prior save completes during D trial, caching a committed identity.
    storeCalls[1].callback({ ok = true })
    -- Durable guard appears before trial outcome.
    local markerPath = dataDir .. "/" .. markerPrefix .. sha256.hex(B)
    files[markerPath] = "1"
    local loadsBefore = #loadScopes
    local storesBefore = #storeCalls
    local secretStoresBefore = #h.secretStoreCalls.store
    local erasesBefore = #h.secretStoreCalls.erase
    h.loginCalls[4].callback({
      outcome = outcome,
      reason = outcome == "policy_denied" and "Login blocked by 9Router policy" or "Password rejected",
    })
    local state = h.controller:getState()
    assertEqual(state.status, "authentication_required", label .. ": requires correction")
    assertEqual(state.remembered, false,
      label .. ": guarded scope does not restore cached remembered state")
    assertEqual(state.storage_status, "failed", label .. ": guarded scope reports failed storage")
    assertTrue(contains(state.storage_warning or "", warningNeedle),
      label .. ": guarded scope reports truthful guard warning")
    assertEqual(#loadScopes, loadsBefore, label .. ": no keyring load access")
    assertEqual(#storeCalls, storesBefore, label .. ": no keyring store access")
    assertEqual(#h.secretStoreCalls.store, secretStoresBefore, label .. ": no secret store write")
    assertEqual(#h.secretStoreCalls.erase, erasesBefore, label .. ": no keyring erase access")
    assertEqual(files[markerPath], "1", label .. ": durable marker remains")
    assertEqual(stored[B], "p-" .. label .. "-secret", label .. ": preserved prior keyring value")
  end
  runOutcome("policy_denied", "policy", ".superseded-", "save password")
  runOutcome("rejected", "rejected", ".superseded-", "save password")
  runOutcome("policy_denied", "policy-erase", ".erase-pending-", "remove the remembered password")
  runOutcome("rejected", "rejected-erase", ".erase-pending-", "remove the remembered password")
end

print("observer controller setup and auth state tests passed")
